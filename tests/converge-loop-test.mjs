// Behavioural tests for the converge loop, driven with stubbed agents.
//
// The script is a workflow body, not a module: it reads ambient globals and ends in a bare `return`.
// So it is wrapped in an async Function here, exactly as the runtime does, and every agent call is
// answered from a scripted table keyed by label. Nothing spawns, builds or touches a repo.
//
// Run: node tests/converge-loop-test.mjs

import fs from 'node:fs'
import path from 'node:path'
import { fileURLToPath } from 'node:url'

const HERE = path.dirname(fileURLToPath(import.meta.url))
const SRC = fs.readFileSync(path.join(HERE, '..', 'plugin', 'skills', 'converge', 'loop.js'), 'utf8').replace(/^export const meta/m, 'const meta')

const run = async ({ args, answer }) => {
  const calls = []
  const logs = []
  const agent = async (prompt, opts = {}) => {
    const label = opts.label || '?'
    calls.push({ label, prompt, opts })
    const reply = answer(label, prompt, calls)
    if (reply === undefined) throw new Error('test: no scripted answer for label ' + label)
    return reply
  }
  // Faithful enough for these tests: each item walks every stage independently, a stage sees
  // (previous, item, index), and a throwing stage drops its item to null. Stubbing this as a
  // no-op silently made `quick` and `deep` untestable — their finders run through it.
  const pipeline = async (items, ...stages) => {
    const out = []
    for (let i = 0; i < items.length; i++) {
      let v = items[i]
      try {
        for (const st of stages) v = await st(v, items[i], i)
        out.push(v)
      } catch {
        out.push(null)
      }
    }
    return out
  }
  const parallel = async (thunks) => {
    const out = []
    for (const t of thunks) {
      try {
        out.push(await t())
      } catch {
        out.push(null)
      }
    }
    return out
  }
  const body = new Function(
    'args',
    'agent',
    'parallel',
    'pipeline',
    'log',
    'phase',
    'workflow',
    '"use strict"; return (async () => {' + SRC + '})()'
  )
  const result = await body(
    args,
    agent,
    parallel,
    pipeline,
    (m) => logs.push(String(m)),
    () => {},
    async () => null
  )
  return { result, calls, logs, labels: calls.map((c) => c.label) }
}

const BASE_ARGS = {
  cwd: '/tmp/fake-worktree',
  runId: 'test-run',
  pluginRoot: '/tmp/fake-plugin',
  base: 'origin/dev',
  gate: 'make check',
  depth: 'standard',
  cycleCap: 5,
  ownerPid: 1,
}

const finding = (over = {}) => ({
  severity: 'critical',
  category: 'correctness',
  file: 'src/a.ts',
  line: 10,
  title: 'a defect',
  rationale: 'because',
  ...over,
})

const fixed = (over = {}) => ({
  addressed: [],
  skipped: [],
  commits: [],
  needsInput: [],
  touchedFiles: [],
  ...over,
})

const READY_VERDICT = {
  head: 'c0ffee',
  verdict: 'READY',
  summary: 'fine',
  blockers: [],
  whatThisDoes: 'x',
  versions: 'nothing bumped',
  whatToTest: 'y',
}

let failures = 0
const check = (name, cond, detail) => {
  if (cond) {
    console.log('  PASS  ' + name)
  } else {
    failures++
    console.log('  FAIL  ' + name + (detail ? '\n        ' + detail : ''))
  }
}

// ---------------------------------------------------------------------------

console.log('\n1. A gate failure the fixer could not fix in the tree re-gates, it does not re-review')
{
  let gateCalls = 0
  const { result, labels } = await run({
    args: BASE_ARGS,
    answer: (label) => {
      if (label === 'triage') return { trivial: false, why: 'w', nature: 'n' }
      if (label.startsWith('scan:')) return { findings: [] }
      if (label.startsWith('verdict:')) return READY_VERDICT
      if (label.startsWith('gate:')) {
        gateCalls++
        // First gate fails on infrastructure, the re-gate passes.
        return gateCalls === 1
          ? { passed: false, summary: 'sim-pool exhausted', failures: ['ios lane exit 2'] }
          : { passed: true, summary: 'green', failures: [] }
      }
      if (label.startsWith('fix:gate:')) {
        // The signature of an infrastructure failure: nothing addressed, nothing committed.
        return fixed({ skipped: [{ title: 'ios lane exit 2', reason: 'not a code defect' }] })
      }
      return undefined
    },
  })
  const afterFirstGate = labels.slice(labels.indexOf('fix:gate:1') + 1)
  check(
    'the result names the run that produced it and the commit its verdict covered',
    JSON.stringify(result.source) === JSON.stringify({ cwd: BASE_ARGS.cwd, ownerPid: BASE_ARGS.ownerPid, runId: BASE_ARGS.runId, head: READY_VERDICT.head }),
    JSON.stringify(result.source)
  )
  check('finished ready', result.stop === 'ready', 'stop=' + result.stop)
  check('ran the gate twice', gateCalls === 2, 'gateCalls=' + gateCalls)
  check('no second review round', !afterFirstGate.some((l) => l.startsWith('scan:')), afterFirstGate.join(','))
  check('no second verdict', !afterFirstGate.some((l) => l.startsWith('verdict:')), afterFirstGate.join(','))
  check('no judge re-run', !afterFirstGate.includes('judge'), afterFirstGate.join(','))
  check('a local gate is returned as local', result.gateKind === 'local', 'gateKind=' + result.gateKind)
}

console.log('\n2. A gate failure the fixer DID commit for still gets a full review lap')
{
  let gateCalls = 0
  const { result, labels } = await run({
    args: BASE_ARGS,
    answer: (label) => {
      if (label === 'triage') return { trivial: false, why: 'w', nature: 'n' }
      if (label.startsWith('scan:')) return { findings: [] }
      if (label.startsWith('verdict:')) return READY_VERDICT
      if (label.startsWith('gate:')) {
        gateCalls++
        return gateCalls === 1
          ? { passed: false, summary: 'a real test failed', failures: ['AssertionError'] }
          : { passed: true, summary: 'green', failures: [] }
      }
      if (label.startsWith('fix:gate:'))
        return fixed({ addressed: ['fixed the test'], commits: ['abc123'], touchedFiles: ['src/a.ts'] })
      return undefined
    },
  })
  const afterFix = labels.slice(labels.indexOf('fix:gate:1') + 1)
  check('finished ready', result.stop === 'ready', 'stop=' + result.stop)
  check('re-reviewed after a committed fix', afterFix.some((l) => l.startsWith('scan:')), afterFix.join(','))
  check('re-took the verdict', afterFix.some((l) => l.startsWith('verdict:')), afterFix.join(','))
}

console.log('\n3. The judge folds a duplicate, so the fixer gets one work item and it is corroborated')
{
  let fixPrompt = null
  const { labels } = await run({
    args: BASE_ARGS,
    answer: (label, prompt, calls) => {
      if (label === 'triage') return { trivial: false, why: 'w', nature: 'n' }
      if (label === 'scan:all:opus')
        return { findings: [finding({ title: '`lastStep` is clobbered by the transition' })] }
      if (label === 'scan:all:sonnet')
        return { findings: [finding({ title: '`lastStep` can never hold a step', line: 42 })] }
      if (label === 'judge')
        return {
          verdicts: [
            { index: 1, refuted: false, reason: 'real' },
            { index: 2, refuted: false, reason: 'real, same defect', duplicateOf: 1 },
          ],
        }
      if (label.startsWith('fix:review:')) {
        fixPrompt = prompt
        return fixed({ addressed: ['fixed it'], commits: ['abc'], touchedFiles: ['src/a.ts'] })
      }
      if (label.startsWith('scan:')) return { findings: [] }
      if (label.startsWith('verdict:')) return READY_VERDICT
      if (label.startsWith('gate:')) return { passed: true, summary: 'green', failures: [] }
      return undefined
    },
  })
  const items = (fixPrompt.match(/^\d+\. \[/gm) || []).length
  check('both finders ran', labels.includes('scan:all:opus') && labels.includes('scan:all:sonnet'))
  check('the fixer got ONE item, not two', items === 1, 'items=' + items)
  check(
    'the survivor is marked corroborated',
    /opus and sonnet|sonnet and opus/.test(fixPrompt) || /confirmed/i.test(fixPrompt),
    'fix prompt did not name both reviewers'
  )
}

console.log('\n3b. A group of duplicates survives when any member is upheld')
{
  for (const [name, root, copy, want, category = 'correctness'] of [
    ['a refuted root', { refuted: true }, {}, /^1\. \[warning.*the copy/m],
    ['a root graded below the bar', { severity: 'suggestion' }, {}, /^1\. \[warning.*the root/m],
    ['a copy graded higher', {}, { severity: 'critical' }, /^1\. \[critical.*the root/m],
    ['a root about a commit message', {}, {}, /^1\. \[warning.*the copy/m, 'commit'],
    ['a fully refuted group', { refuted: true }, { refuted: true }, null],
  ]) {
    let fixPrompt = null
    await run({
      args: BASE_ARGS,
      answer: (label, prompt) => {
        if (label === 'triage') return { trivial: false, why: 'w', nature: 'n' }
        if (fixPrompt === null && label === 'scan:all:opus') return { findings: [finding({ title: 'the root', severity: 'warning', category })] }
        if (fixPrompt === null && label === 'scan:all:sonnet') return { findings: [finding({ title: 'the copy', severity: 'warning' })] }
        if (label === 'judge')
          return {
            verdicts: [
              { index: 1, refuted: false, reason: 'r', ...root },
              { index: 2, refuted: false, reason: 'r', duplicateOf: 1, ...copy },
            ],
          }
        if (label.startsWith('fix:review:')) {
          fixPrompt = prompt
          return fixed({ addressed: ['a'], commits: ['abc'], touchedFiles: ['src/a.ts'] })
        }
        if (label.startsWith('scan:')) return { findings: [] }
        if (label.startsWith('verdict:')) return READY_VERDICT
        if (label.startsWith('gate:')) return { passed: true, summary: 'green', failures: [] }
        return undefined
      },
    })
    if (!want) {
      check(name + ' reaches no fixer', fixPrompt === null)
      continue
    }
    const items = ((fixPrompt || '').match(/^\d+\. \[/gm) || []).length
    check(name + ' leaves one item', items === 1 && want.test(fixPrompt), 'items=' + items)
  }
}

console.log('\n4. Two distinct findings in one file are NOT folded')
{
  let fixPrompt = null
  await run({
    args: BASE_ARGS,
    answer: (label, prompt) => {
      if (label === 'triage') return { trivial: false, why: 'w', nature: 'n' }
      if (label === 'scan:all:opus') return { findings: [finding({ title: 'defect one' })] }
      if (label === 'scan:all:sonnet') return { findings: [finding({ title: 'defect two', line: 99 })] }
      if (label === 'judge')
        return {
          verdicts: [
            { index: 1, refuted: false, reason: 'real' },
            { index: 2, refuted: false, reason: 'a different bug', duplicateOf: 0 },
          ],
        }
      if (label.startsWith('fix:review:')) {
        fixPrompt = prompt
        return fixed({ addressed: ['a', 'b'], commits: ['abc'], touchedFiles: ['src/a.ts'] })
      }
      if (label.startsWith('scan:')) return { findings: [] }
      if (label.startsWith('verdict:')) return READY_VERDICT
      if (label.startsWith('gate:')) return { passed: true, summary: 'green', failures: [] }
      return undefined
    },
  })
  const items = (fixPrompt.match(/^\d+\. \[/gm) || []).length
  check('the fixer got both items', items === 2, 'items=' + items)
}

console.log('\n5. A malformed duplicateOf cannot loop or drop the only finding')
{
  for (const [name, verdicts] of [
    ['self-reference', [{ index: 1, refuted: false, reason: 'r', duplicateOf: 1 }]],
    ['forward pointer', [{ index: 1, refuted: false, reason: 'r', duplicateOf: 2 }]],
    ['out of range', [{ index: 1, refuted: false, reason: 'r', duplicateOf: 99 }]],
  ]) {
    let fixPrompt = null
    await run({
      args: BASE_ARGS,
      answer: (label, prompt) => {
        if (label === 'triage') return { trivial: false, why: 'w', nature: 'n' }
        if (label === 'scan:all:opus') return { findings: [finding()] }
        if (label === 'scan:all:sonnet') return { findings: [] }
        if (label === 'judge') return { verdicts }
        if (label.startsWith('fix:review:')) {
          fixPrompt = prompt
          return fixed({ addressed: ['a'], commits: ['abc'], touchedFiles: ['src/a.ts'] })
        }
        if (label.startsWith('scan:')) return { findings: [] }
        if (label.startsWith('verdict:')) return READY_VERDICT
        if (label.startsWith('gate:')) return { passed: true, summary: 'green', failures: [] }
        return undefined
      },
    })
    const items = fixPrompt ? (fixPrompt.match(/^\d+\. \[/gm) || []).length : 0
    check(name + ' keeps the finding', items === 1, 'items=' + items)
  }
}

console.log('\n6. A dead judge keeps every finding and folds nothing')
{
  let fixPrompt = null
  await run({
    args: BASE_ARGS,
    answer: (label, prompt) => {
      if (label === 'triage') return { trivial: false, why: 'w', nature: 'n' }
      if (label === 'scan:all:opus') return { findings: [finding({ title: 'one' })] }
      if (label === 'scan:all:sonnet') return { findings: [finding({ title: 'two', line: 20 })] }
      if (label === 'judge') return null
      if (label.startsWith('fix:review:')) {
        fixPrompt = prompt
        return fixed({ addressed: ['a'], commits: ['abc'], touchedFiles: ['src/a.ts'] })
      }
      if (label.startsWith('scan:')) return { findings: [] }
      if (label.startsWith('verdict:')) return READY_VERDICT
      if (label.startsWith('gate:')) return { passed: true, summary: 'green', failures: [] }
      return undefined
    },
  })
  const items = (fixPrompt.match(/^\d+\. \[/gm) || []).length
  check('a dead judge keeps both', items === 2, 'items=' + items)
}

console.log('\n6a. Verdicts that disagree about one finding keep it')
for (const [name, args, by] of [
  ['the judge', {}, 'judge'],
  ['a refuter', { depth: 'deep', areas: ['spec'] }, 'verify:'],
]) {
  const said = (...refuted) => refuted.map((r) => ({ index: 1, refuted: r, reason: 'r' }))
  const fixes = async (verdicts) => {
    let found = false
    const { labels } = await run({
      args: { ...BASE_ARGS, ...args },
      answer: (label) => {
        if (label === 'triage') return { trivial: false, why: 'w', nature: 'n' }
        if (label.startsWith('scan:')) {
          const findings = found ? [] : [finding({ title: 'one' })]
          found = true
          return { findings }
        }
        if (label.startsWith(by)) return { verdicts }
        if (label.startsWith('fix:review:')) return fixed({ addressed: ['one'], commits: ['abc'], touchedFiles: ['src/a.ts'] })
        if (label.startsWith('verdict:')) return READY_VERDICT
        if (label.startsWith('gate:')) return { passed: true, summary: 'green', failures: [] }
        return undefined
      },
    })
    check(name + ' was asked', labels.some((x) => x.startsWith(by)), labels.join(','))
    return labels.some((x) => x.startsWith('fix:review:'))
  }
  check(name + ': refuted, then upheld', await fixes(said(true, false)))
  check(name + ': upheld, then refuted', await fixes(said(false, true)))
  check(name + ': refuted twice is still dropped', !(await fixes(said(true, true))))
  const lower = { index: 1, refuted: true, reason: 'r', severity: 'suggestion' }
  check(name + ': refuted with a lower grade, then upheld', await fixes([lower, ...said(false)]))
  check(name + ': upheld, then refuted with a lower grade', await fixes([...said(false), lower]))
  check(name + ': upheld with a lower grade, then with none', await fixes([{ ...lower, refuted: false }, ...said(false)]))
}

console.log('\n7. An identical gate failure twice still stops as not-converging')
{
  const { result } = await run({
    args: BASE_ARGS,
    answer: (label) => {
      if (label === 'triage') return { trivial: false, why: 'w', nature: 'n' }
      if (label.startsWith('scan:')) return { findings: [] }
      if (label.startsWith('verdict:')) return READY_VERDICT
      if (label.startsWith('gate:')) return { passed: false, summary: 'sim-pool exhausted', failures: ['x'] }
      if (label.startsWith('fix:gate:')) return fixed({ skipped: [{ title: 'x', reason: 'not ours' }] })
      return undefined
    },
  })
  check('stopped not-converging', result.stop === 'not-converging', 'stop=' + result.stop)
  check('did not burn the whole budget', result.cycles <= 3, 'cycles=' + result.cycles)
}

// ---------------------------------------------------------------------------
// The scope guard. Cases 8 to 12 pin the two directions that matter and the two that are silent:
// it fires on a real crossing, it stays quiet on in-area work, it disarms rather than inventing a
// scope, and an approved crossing does not re-ask. A guard tested only in the firing direction
// passes perfectly while firing on everything.

// An iOS-only branch, exactly the shape of the run that produced this guard.
const IOS_BRANCH = {
  ...BASE_ARGS,
  branchFiles: ['apps/ios/Rocket/Map/PinClusterStyle.swift', 'apps/ios/RocketTests/ClusterTests.swift'],
}

// Answers every label the same way, so each case varies only in what the fixer reports back.
const oneFixThenReady = (fixedResult, capture = {}) => (label, prompt) => {
  if (label === 'triage') return { trivial: false, why: 'w', nature: 'n' }
  if (label === 'judge') return { verdicts: [{ index: 1, refuted: false, reason: 'real' }] }
  if (label.startsWith('fix:review:')) {
    capture.prompt = prompt
    return fixedResult
  }
  if (label === 'scan:all:opus' && !capture.reviewed) {
    capture.reviewed = true
    return { findings: [finding()] }
  }
  if (label.startsWith('scan:')) return { findings: [] }
  if (label.startsWith('verdict:')) return READY_VERDICT
  if (label.startsWith('gate:')) return { passed: true, summary: 'green', failures: [] }
  return undefined
}

console.log('\n8. A fix crossing into a sibling app stops the run and names the territory')
{
  const cap = {}
  const { result } = await run({
    args: IOS_BRANCH,
    answer: oneFixThenReady(
      fixed({
        addressed: ['ported the predicate'],
        commits: ['abc123'],
        touchedFiles: ['apps/android/app/src/main/java/com/acme/rocket/map/marker/ClusterStyle.kt'],
      }),
      cap
    ),
  })
  const q = (result.needsInput || [])[0]
  check('stopped for input', result.stop === 'needs-input', 'stop=' + result.stop)
  check('raised exactly one question', (result.needsInput || []).length === 1)
  check('the title names the crossed territory', !!q && q.title === 'scope: apps/android is outside this branch', q && q.title)
  check('the question names the offending file', !!q && /ClusterStyle\.kt/.test(q.why), q && q.why)
  check('the question names the commit', !!q && /abc123/.test(q.why), q && q.why)
  check('dropping the work is an option', !!q && (q.options || []).some((o) => /drop that work/i.test(o.label)))
  check('the baseline was reported', (result.branchTerritories || []).join() === 'apps/ios', String(result.branchTerritories))
  check('the fixer was told what the branch covers', /What this branch covers[\s\S]*apps\/ios/.test(cap.prompt || ''))
}

console.log('\n9. A fix that stays inside the branch does not fire')
{
  const { result } = await run({
    args: IOS_BRANCH,
    answer: oneFixThenReady(
      fixed({
        addressed: ['fixed it'],
        commits: ['abc'],
        // A new test file inside the branch's own area, plus a shared crate and a doc. None of these
        // is a crossing: only sibling deliverables are guarded.
        touchedFiles: [
          'apps/ios/RocketTests/NewCaseTests.swift',
          'crates/rocket-core/src/cluster.rs',
          'docs/decisions/stacks.md',
          'Cargo.lock',
        ],
      })
    ),
  })
  check('reached ready', result.stop === 'ready', 'stop=' + result.stop)
  check('asked nothing', (result.needsInput || []).length === 0)
}

console.log('\n10. No branchFiles disarms the guard, loudly')
{
  const { result, logs } = await run({
    args: BASE_ARGS,
    answer: oneFixThenReady(
      fixed({ addressed: ['x'], commits: ['abc'], touchedFiles: ['apps/android/app/src/main/java/X.kt'] })
    ),
  })
  check('did not stop', result.stop === 'ready', 'stop=' + result.stop)
  check('reported no baseline', result.branchTerritories === null, String(result.branchTerritories))
  check('logged that it was unarmed', logs.some((l) => /guard: unarmed|unarmed/i.test(l)), logs.join(' | '))
  check('the summary says so', /guard unarmed/.test(result.summaryBlock), result.summaryBlock)
}

console.log('\n11. An approved crossing does not ask again')
{
  const { result } = await run({
    args: { ...IOS_BRANCH, decisions: { 'scope: apps/android is outside this branch': 'Keep it on this branch' } },
    answer: oneFixThenReady(
      fixed({ addressed: ['x'], commits: ['abc'], touchedFiles: ['apps/android/app/src/main/java/X.kt'] })
    ),
  })
  check('reached ready', result.stop === 'ready', 'stop=' + result.stop)
  check('asked nothing', (result.needsInput || []).length === 0)
  check('the territory joined the branch', (result.branchTerritories || []).includes('apps/android'), String(result.branchTerritories))
}

console.log('\n12. A rejected crossing is not re-asked, and does not join the branch')
{
  const { result } = await run({
    args: {
      ...IOS_BRANCH,
      decisions: { 'scope: apps/android is outside this branch': 'Leave it out, and drop that work' },
    },
    answer: oneFixThenReady(
      fixed({ addressed: ['x'], commits: ['abc'], touchedFiles: ['apps/android/app/src/main/java/X.kt'] })
    ),
  })
  check('did not stop again', result.stop === 'ready', 'stop=' + result.stop)
  check('asked nothing', (result.needsInput || []).length === 0)
  check(
    'the territory stayed out of the branch',
    !(result.branchTerritories || []).includes('apps/android'),
    String(result.branchTerritories)
  )
}

console.log('\n13. Every cycle reviews the whole diff, with a byte-identical finder prompt')
{
  // The clean-context rule in rubrics/finding-format.md rests on the finder prompt carrying no trace
  // of an earlier cycle. Narrowing cycles 2+ to the files a fix touched broke that literally — the
  // later prompt named those files — and measured no faster, so it is gone. This pins both halves:
  // the prompt cannot drift back to naming a scope, and it cannot start naming a cycle either.
  const { calls } = await run({
    args: BASE_ARGS,
    answer: (label, prompt, calls) => {
      if (label === 'triage') return { trivial: false, why: 'w', nature: 'n' }
      // One finding on the first lap, none on the second, so the loop runs exactly two review rounds.
      if (label.startsWith('scan:'))
        return { findings: calls.filter((c) => c.label === 'fix:review:1').length ? [] : [finding()] }
      if (label === 'judge') return { verdicts: [{ index: 1, real: true }] }
      if (label.startsWith('fix:review:'))
        return fixed({ addressed: ['a'], commits: ['abc'], touchedFiles: ['src/deep/nested.ts'] })
      if (label.startsWith('verdict:')) return READY_VERDICT
      if (label.startsWith('gate:')) return { passed: true, summary: 'green', failures: [] }
      return undefined
    },
  })
  const scans = calls.filter((c) => c.label === 'scan:all:opus')
  check('ran two review rounds', scans.length === 2, 'rounds=' + scans.length)
  check(
    'the second round prompt is byte-identical to the first',
    scans.length === 2 && scans[0].prompt === scans[1].prompt,
    scans.length === 2 ? 'differed by ' + Math.abs(scans[0].prompt.length - scans[1].prompt.length) + ' chars' : ''
  )
  check(
    'no round names a file scope',
    scans.every((c) => !/in scope for this review/i.test(c.prompt))
  )
  check(
    'no round names the file the fixer touched',
    scans.every((c) => !c.prompt.includes('src/deep/nested.ts'))
  )
}

console.log('\n14. A review fixer is told not to run tests, and only a gate fixer may run the failing one')
{
  const prompts = {}
  await run({
    args: BASE_ARGS,
    answer: (label, prompt, calls) => {
      if (label === 'triage') return { trivial: false, why: 'w', nature: 'n' }
      if (label.startsWith('scan:'))
        return { findings: calls.filter((c) => c.label === 'fix:review:1').length ? [] : [finding()] }
      if (label === 'judge') return { verdicts: [{ index: 1, real: true }] }
      if (label.startsWith('fix:')) {
        prompts[label] = prompt
        return fixed({ addressed: ['a'], commits: ['abc'], touchedFiles: ['src/a.ts'] })
      }
      if (label.startsWith('verdict:')) return READY_VERDICT
      if (label.startsWith('gate:'))
        return calls.filter((c) => c.label.startsWith('gate:')).length > 1
          ? { passed: true, summary: 'green', failures: [] }
          : { passed: false, summary: 'a test failed', failures: ['AssertionError'] }
      return undefined
    },
  })
  // Keyed by prefix, never by cycle number: the gate runs on the lap AFTER the one that fixed, so
  // its fixer is `fix:gate:2` here and hardcoding `1` silently tests nothing.
  const byPrefix = (p) => prompts[Object.keys(prompts).find((k) => k.startsWith(p))] || ''
  const review = byPrefix('fix:review:')
  const gateFix = byPrefix('fix:gate:')
  check('the review fixer was told to compile once', /COMPILE ONCE/.test(review))
  check('the review fixer was told not to run tests', /DO NOT RUN TESTS/.test(review))
  check('the review fixer got no licence to run one', !/MAY run the specific failing test/.test(review))
  check('the gate fixer may run the specific failing test', /MAY run the specific failing test/.test(gateFix), gateFix ? 'present' : 'no gate fix ran')
}

// ---------------------------------------------------------------------------
// Answered escalations. Cases 15 to 18 pin that an answer is delivered to the fixer holding its work
// item, that one reaching nobody cannot finish READY, and that answering a late question leaves the
// earlier prompts untouched — which is what keeps a resume replaying past them.

const ESCALATED = 'the empty case needs a product call'

console.log('\n15. An answered decision is delivered to the fixer holding its finding')
{
  let fixPrompt = null
  const { result } = await run({
    args: { ...BASE_ARGS, decisions: { [ESCALATED]: 'Treat it as an error' } },
    answer: (label, prompt, calls) => {
      if (label === 'triage') return { trivial: false, why: 'w', nature: 'n' }
      if (label.startsWith('scan:'))
        return calls.filter((c) => c.label === 'fix:review:1').length
          ? { findings: [] }
          : { findings: [finding({ title: ESCALATED })] }
      if (label === 'judge') return { verdicts: [{ index: 1, refuted: false, reason: 'real' }] }
      if (label.startsWith('fix:review:')) {
        fixPrompt = prompt
        return fixed({ addressed: [ESCALATED], commits: ['abc'], touchedFiles: ['src/a.ts'] })
      }
      if (label.startsWith('verdict:')) return READY_VERDICT
      if (label.startsWith('gate:')) return { passed: true, summary: 'green', failures: [] }
      return undefined
    },
  })
  check('the fixer was given the answer', /Treat it as an error/.test(fixPrompt || ''), 'no decision block')
  check('reached ready', result.stop === 'ready', 'stop=' + result.stop)
  check('reported it applied', (result.decisionsApplied || []).includes(ESCALATED), String(result.decisionsApplied))
  check('nothing left unapplied', (result.decisionsUnapplied || []).length === 0)
}

console.log('\n16. An answered decision that reaches no fixer cannot finish READY')
{
  // The reported failure: the reviewers are stateless, so a later cycle is under no obligation to
  // raise the finding again, and when it does not the answer lands nowhere. Every other signal reads
  // clean, so this is the only thing standing between it and a silent merge-ready verdict.
  const { result, logs } = await run({
    args: { ...BASE_ARGS, decisions: { [ESCALATED]: 'Treat it as an error' } },
    answer: (label) => {
      if (label === 'triage') return { trivial: false, why: 'w', nature: 'n' }
      if (label.startsWith('scan:')) return { findings: [] }
      if (label.startsWith('verdict:')) return READY_VERDICT
      if (label.startsWith('gate:')) return { passed: true, summary: 'green', failures: [] }
      return undefined
    },
  })
  check('did not report ready', result.stop === 'decision-unapplied', 'stop=' + result.stop)
  check('named the decision', (result.decisionsUnapplied || []).includes(ESCALATED), String(result.decisionsUnapplied))
  check('the summary says so', /answered but NOT applied/.test(result.summaryBlock), result.summaryBlock)
  check('the banner is not READY', /CONVERGE: BLOCKED/.test(result.summaryBlock))
  check('no ready report was composed', result.readyReport === null, String(result.readyReport))
  check('the outstanding list carries the answer', (result.pending || []).some((p) => /Treat it as an error/.test(p)))
  check('it is in the live log too', logs.some((l) => /answered but NOT applied/.test(l)))
}

console.log('\n17. A fixer re-asking an answered question stops instead of asking the user again')
{
  const { result } = await run({
    args: { ...BASE_ARGS, decisions: { [ESCALATED]: 'Treat it as an error' } },
    answer: (label) => {
      if (label === 'triage') return { trivial: false, why: 'w', nature: 'n' }
      if (label.startsWith('scan:')) return { findings: [finding({ title: ESCALATED })] }
      if (label === 'judge') return { verdicts: [{ index: 1, refuted: false, reason: 'real' }] }
      if (label.startsWith('fix:review:'))
        return fixed({
          needsInput: [
            { title: ESCALATED, question: 'which way?', why: 'because', options: [{ label: 'a', consequence: 'b' }] },
          ],
        })
      if (label.startsWith('verdict:')) return READY_VERDICT
      if (label.startsWith('gate:')) return { passed: true, summary: 'green', failures: [] }
      return undefined
    },
  })
  check('stopped as unapplied, not as a fresh question', result.stop === 'decision-unapplied', 'stop=' + result.stop)
  check('did not re-ask the user', (result.needsInput || []).length === 0, String((result.needsInput || []).length))
  check('named the decision', (result.decisionsUnapplied || []).includes(ESCALATED), String(result.decisionsUnapplied))

  // A fixer asking one answered question and one genuinely new one stops on the re-raise, which is
  // the more serious of the two, without dropping the new question on the floor.
  const mixed = await run({
    args: { ...BASE_ARGS, decisions: { [ESCALATED]: 'Treat it as an error' } },
    answer: (label) => {
      if (label === 'triage') return { trivial: false, why: 'w', nature: 'n' }
      if (label.startsWith('scan:')) return { findings: [finding({ title: ESCALATED })] }
      if (label === 'judge') return { verdicts: [{ index: 1, refuted: false, reason: 'real' }] }
      if (label.startsWith('fix:review:'))
        return fixed({
          needsInput: [
            { title: ESCALATED, question: 'which way?', why: 'b', options: [{ label: 'a', consequence: 'b' }] },
            { title: 'a wholly separate call', question: 'and this?', why: 'b', options: [{ label: 'a', consequence: 'b' }] },
          ],
        })
      if (label.startsWith('verdict:')) return READY_VERDICT
      if (label.startsWith('gate:')) return { passed: true, summary: 'green', failures: [] }
      return undefined
    },
  })
  check('a re-raise outranks a fresh question', mixed.result.stop === 'decision-unapplied', 'stop=' + mixed.result.stop)
  check(
    'the fresh question was kept',
    (mixed.result.needsInput || []).map((q) => q.title).join() === 'a wholly separate call',
    String((mixed.result.needsInput || []).map((q) => q.title))
  )
}

console.log("\n18. Answering a late question leaves the earlier fixer prompts byte-identical")
{
  // `resumeFromRunId` replays the longest unchanged PREFIX, so a decision rendered into cycle 1's
  // fixer would miss the cache there and re-run every stage after it — resuming the run into a stale
  // cycle 1 whose blocker list predates the escalation. Two runs of the same branch, one with the
  // late answer and one without, must produce the same cycle 1 prompt.
  const twoCycles = (label, prompt, calls) => {
    if (label === 'triage') return { trivial: false, why: 'w', nature: 'n' }
    if (label === 'judge') return { verdicts: [{ index: 1, refuted: false, reason: 'real' }] }
    const round = calls.filter((c) => c.label.startsWith('fix:review:')).length
    if (label.startsWith('scan:'))
      return { findings: round === 0 ? [finding({ title: 'an early defect in the parser' })] : round === 1 ? [finding({ title: ESCALATED })] : [] }
    if (label.startsWith('fix:review:')) return fixed({ addressed: ['a'], commits: ['abc'], touchedFiles: ['src/a.ts'] })
    if (label.startsWith('verdict:')) return READY_VERDICT
    if (label.startsWith('gate:')) return { passed: true, summary: 'green', failures: [] }
    return undefined
  }
  const without = await run({ args: BASE_ARGS, answer: twoCycles })
  const with_ = await run({
    args: { ...BASE_ARGS, decisions: { [ESCALATED]: 'Treat it as an error' } },
    answer: twoCycles,
  })
  const promptFor = (r, label) => (r.calls.find((c) => c.label === label) || {}).prompt
  check(
    "cycle 1's fixer prompt did not move",
    promptFor(without, 'fix:review:1') === promptFor(with_, 'fix:review:1'),
    'the decision leaked into the first fixer'
  )
  check(
    "cycle 2's fixer prompt carries the answer",
    /Treat it as an error/.test(promptFor(with_, 'fix:review:2') || ''),
    'the decision never reached the fixer that raised it'
  )
  check('and reached ready', with_.result.stop === 'ready', 'stop=' + with_.result.stop)
}

// ---------------------------------------------------------------------------
// The two triage axes. `trivial` sets how many readers, `subtle` sets how strong.
// Check that a non-trivial change can still use the lighter model.
// ---------------------------------------------------------------------------

// Reaches the finders and stops, which is all these cases need to see.
const depthRun = (triage, extra = {}) =>
  run({
    args: { ...BASE_ARGS, depth: undefined, ...extra },
    answer: (label) => {
      if (label === 'triage') return triage
      if (label.startsWith('scan:')) return { findings: [] }
      if (label.startsWith('verdict:')) return READY_VERDICT
      if (label.startsWith('gate:')) return { passed: true, summary: 'green', failures: [] }
      return undefined
    },
  })

const modelsOf = (calls, prefix) => calls.filter((c) => c.label.startsWith(prefix)).map((c) => c.opts.model)

console.log('\n19. Not trivial and not subtle buys two cheap readers, not one expensive one')
{
  const { calls, logs } = await depthRun({ trivial: false, subtle: false, why: 'logging', nature: 'diagnostics' })
  const finders = modelsOf(calls, 'scan:')
  check('one finder', finders.length === 1, 'finders=' + finders.join(','))
  check('and it is sonnet', finders[0] === 'sonnet', 'finders=' + finders.join(','))
  const reviewModels = calls
    .filter((c) => c.label.startsWith('scan:') || c.label === 'judge' || c.label.startsWith('refute:'))
    .map((c) => c.opts.model)
  check('no opus in the review phase', !reviewModels.includes('opus'), reviewModels.join(','))
  check(
    'the verdict stays opus regardless',
    (calls.find((c) => c.label.startsWith('verdict:')) || {}).opts.model === 'opus',
    'the last read before merge must not get cheaper'
  )
  check(
    'the log names the shape it actually ran',
    logs.some((l) => l.includes('standard/sonnet')),
    logs.join(' | ')
  )
}

console.log('\n20. Not trivial but subtle keeps both models and the opus judge')
{
  const { calls } = await depthRun({ trivial: false, subtle: true, why: 'a race', nature: 'concurrency' })
  const finders = modelsOf(calls, 'scan:')
  check('two finders', finders.length === 2, 'finders=' + finders.join(','))
  check('on different models', new Set(finders).size === 2, 'finders=' + finders.join(','))
  check('opus is one of them', finders.includes('opus'), 'finders=' + finders.join(','))
}

console.log('\n21. Trivial takes its strength from the second axis, not from a hardcoded opus')
{
  const plain = await depthRun({ trivial: true, subtle: false, why: 'a rename', nature: 'rename sweep' })
  const subtle = await depthRun({ trivial: true, subtle: true, why: 'a sweep over arithmetic', nature: 'sweep' })
  check('plain runs one sonnet', modelsOf(plain.calls, 'scan:').join() === 'sonnet', modelsOf(plain.calls, 'scan:').join())
  check('subtle runs one opus', modelsOf(subtle.calls, 'scan:').join() === 'opus', modelsOf(subtle.calls, 'scan:').join())
  check('neither spawns a judge', !plain.labels.includes('judge') && !subtle.labels.includes('judge'), plain.labels.join(','))
}

console.log('\n22. The judge takes the run strength, so it is never weaker than its finder')
{
  const judged = (triage) =>
    run({
      args: { ...BASE_ARGS, depth: undefined },
      answer: (label, _prompt, calls) => {
        if (label === 'triage') return triage
        if (label.startsWith('scan:')) return { findings: [finding()] }
        if (label === 'judge') return { verdicts: [{ index: 1, refuted: true, reason: 'no', duplicateOf: 0 }] }
        if (label.startsWith('verdict:')) return READY_VERDICT
        if (label.startsWith('gate:')) return { passed: true, summary: 'green', failures: [] }
        return undefined
      },
    })
  const cheap = await judged({ trivial: false, subtle: false, why: 'w', nature: 'n' })
  const dear = await judged({ trivial: false, subtle: true, why: 'w', nature: 'n' })
  check('a sonnet run judges on sonnet', modelsOf(cheap.calls, 'judge').join() === 'sonnet', modelsOf(cheap.calls, 'judge').join())
  check('an opus run judges on opus', modelsOf(dear.calls, 'judge').join() === 'opus', modelsOf(dear.calls, 'judge').join())
}

console.log('\n23. A single-finder judge is never told two reviewers agreed')
{
  const promptOf = (calls, label) => (calls.find((c) => c.label === label) || {}).prompt || ''
  const judged = (triage) =>
    run({
      args: { ...BASE_ARGS, depth: undefined },
      answer: (label) => {
        if (label === 'triage') return triage
        if (label.startsWith('scan:')) return { findings: [finding()] }
        if (label === 'judge') return { verdicts: [{ index: 1, refuted: true, reason: 'no', duplicateOf: 0 }] }
        if (label.startsWith('verdict:')) return READY_VERDICT
        if (label.startsWith('gate:')) return { passed: true, summary: 'green', failures: [] }
        return undefined
      },
    })
  const one = promptOf((await judged({ trivial: false, subtle: false, why: 'w', nature: 'n' })).calls, 'judge')
  const two = promptOf((await judged({ trivial: false, subtle: true, why: 'w', nature: 'n' })).calls, 'judge')
  check('one finder: no "two reviewers" framing', !/Two reviewers read this change/.test(one), one.slice(0, 300))
  check('one finder: no agreement-is-evidence rule', !/reaching the same defect independently/.test(one), one.slice(0, 300))
  check('one finder: no "Raised by" line', !/Raised by:/.test(one), one.slice(0, 300))
  check('two finders: keeps all three', /Two reviewers read this change/.test(two) && /reaching the same defect independently/.test(two) && /Raised by:/.test(two), two.slice(0, 300))
}

console.log('\n24. Both axes fail expensive when triage dies or answers malformed')
{
  const dead = await run({
    args: { ...BASE_ARGS, depth: undefined },
    answer: (label) => {
      if (label === 'triage') throw new Error('triage died')
      if (label.startsWith('scan:')) return { findings: [] }
      if (label.startsWith('verdict:')) return READY_VERDICT
      if (label.startsWith('gate:')) return { passed: true, summary: 'green', failures: [] }
      return undefined
    },
  })
  const junk = await depthRun({ why: 'w' })
  check('a dead triage reviews at two finders', modelsOf(dead.calls, 'scan:').length === 2, modelsOf(dead.calls, 'scan:').join())
  check('a dead triage reviews on opus', modelsOf(dead.calls, 'scan:').includes('opus'), modelsOf(dead.calls, 'scan:').join())
  check('a missing subtle is treated as subtle', modelsOf(junk.calls, 'scan:').includes('opus'), modelsOf(junk.calls, 'scan:').join())
  check(
    'the dead-triage log says what it fell back to',
    dead.logs.some((l) => l.includes('unavailable') && l.includes('standard/opus')),
    dead.logs.join(' | ')
  )
}

console.log('\n25. A caller can pin one axis and leave the other to triage')
{
  const pinned = await run({
    args: { ...BASE_ARGS, depth: 'standard', strength: 'sonnet' },
    answer: (label) => {
      if (label.startsWith('scan:')) return { findings: [] }
      if (label.startsWith('verdict:')) return READY_VERDICT
      if (label.startsWith('gate:')) return { passed: true, summary: 'green', failures: [] }
      return undefined
    },
  })
  const half = await depthRun({ trivial: false, subtle: true, why: 'w', nature: 'n' }, { depth: 'standard' })
  check('pinning both skips triage', !pinned.labels.includes('triage'), pinned.labels.join(','))
  check('pinning both is honoured', modelsOf(pinned.calls, 'scan:').join() === 'sonnet', modelsOf(pinned.calls, 'scan:').join())
  check('pinning only depth still asks triage', half.labels.includes('triage'), half.labels.join(','))
  check('and triage still sets the strength', modelsOf(half.calls, 'scan:').includes('opus'), modelsOf(half.calls, 'scan:').join())
}

console.log('\n26. Forcing deep cannot be talked down to a cheap tier')
{
  const deep = await run({
    args: { ...BASE_ARGS, depth: 'deep', strength: 'sonnet' },
    answer: (label) => {
      if (label === 'classify') return null
      if (label.startsWith('scan:')) return { findings: [] }
      if (label.startsWith('verdict:')) return READY_VERDICT
      if (label.startsWith('gate:')) return { passed: true, summary: 'green', failures: [] }
      return undefined
    },
  })
  check('correctness still runs on opus', modelsOf(deep.calls, 'scan:correctness').includes('opus'), modelsOf(deep.calls, 'scan:').join())
}

{
  // With no explicit strength, deep still gets its models from the area table alone.
  const classification = {
    areas: ['correctness', 'spec', 'tests'].map((key) => ({ key, include: true, why: 'changed' })),
    pairCorrectness: true,
    summary: 'New protocol with tests',
    size: { files: 5, lines: 150, allMechanical: false, kinds: ['logic', 'test'] },
  }
  const { calls, labels, logs, result } = await run({
    args: { ...BASE_ARGS, depth: 'deep' },
    answer: (label) => {
      if (label === 'classify') return classification
      if (label.startsWith('scan:')) return { findings: [] }
      if (label.startsWith('verdict:')) return READY_VERDICT
      if (label.startsWith('gate:')) return { passed: true, summary: 'green', failures: [] }
    },
  })
  check('deep opens with classification alone', labels[0] === 'classify' && !labels.includes('triage'), labels.join())
  check('no spurious triage failure', !logs.some((l) => l.includes('Triage: unavailable')))
  check('the classifier stamps the opening review', /--phase review --cycle 1/.test(calls.find((c) => c.label === 'classify')?.prompt))
  check('the classifier still sets coverage', result.classification === classification && result.areasReviewed.join() === 'correctness,spec,tests')
  check('both correctness readers remain', modelsOf(calls, 'scan:correctness').join() === 'opus,sonnet')
  check('areas retain their tiers', modelsOf(calls, 'scan:spec').join() === 'opus' && modelsOf(calls, 'scan:tests').join() === 'sonnet')
  check('deep still takes the verdict and gate', labels.slice(-2).join() === 'verdict:1,gate:1' && result.stop === 'ready')
}

console.log('\n27. An answer keyed by the QUESTION still reaches the fixer holding the finding')
{
  // The reported failure, and the expensive one: a caller can only key an answer on what it was
  // shown, which is the question. That title matches no work item, so the answer reached nobody and
  // the run stopped having done nothing with it. Handing the previous run's `needsInput` back as
  // `escalations` is what closes that, and the summary now prints the key either way.
  const QUESTION = 'How should the empty case behave?'
  let fixPrompt = null
  const { result } = await run({
    args: {
      ...BASE_ARGS,
      decisions: { [QUESTION]: 'Treat it as an error' },
      escalations: [{ title: QUESTION, finding: ESCALATED }],
    },
    answer: (label, prompt, calls) => {
      if (label === 'triage') return { trivial: false, why: 'w', nature: 'n' }
      if (label.startsWith('scan:'))
        return calls.filter((c) => c.label === 'fix:review:1').length
          ? { findings: [] }
          : { findings: [finding({ title: ESCALATED })] }
      if (label === 'judge') return { verdicts: [{ index: 1, refuted: false, reason: 'real' }] }
      if (label.startsWith('fix:review:')) {
        fixPrompt = prompt
        return fixed({ addressed: [ESCALATED], commits: ['abc'], touchedFiles: ['src/a.ts'] })
      }
      if (label.startsWith('verdict:')) return READY_VERDICT
      if (label.startsWith('gate:')) return { passed: true, summary: 'green', failures: [] }
      return undefined
    },
  })
  check('the fixer was given the answer', /Treat it as an error/.test(fixPrompt || ''), 'no decision block')
  check('the fixer was told which item it settles', /this settles: /.test(fixPrompt || ''), 'no item named')
  check('reached ready', result.stop === 'ready', 'stop=' + result.stop)
  check('reported it applied', (result.decisionsApplied || []).includes(QUESTION), String(result.decisionsApplied))
  check('nothing left unapplied', (result.decisionsUnapplied || []).length === 0)
}

console.log('\n28. A raised question names the key its answer must come back under')
{
  const { result } = await run({
    args: BASE_ARGS,
    answer: (label) => {
      if (label === 'triage') return { trivial: false, why: 'w', nature: 'n' }
      if (label.startsWith('scan:')) return { findings: [finding({ title: ESCALATED })] }
      if (label === 'judge') return { verdicts: [{ index: 1, refuted: false, reason: 'real' }] }
      if (label.startsWith('fix:review:'))
        return fixed({
          needsInput: [
            {
              title: 'How should the empty case behave?',
              finding: ESCALATED,
              question: 'q',
              why: 'w',
              options: [{ label: 'a', consequence: 'x' }],
            },
          ],
        })
      return undefined
    },
  })
  check('stopped for input', result.stop === 'needs-input', 'stop=' + result.stop)
  check('carried the finding back', (result.needsInput || [])[0].finding === ESCALATED, String((result.needsInput || [])[0]))
  check('printed the key in the summary', /answers: the empty case needs a product call/.test(result.summaryBlock), result.summaryBlock)
}

console.log('\n29. Running out of cycles names what is still outstanding')
{
  // Show the outstanding findings before asking the user for more cycles.
  const { result } = await run({
    args: { ...BASE_ARGS, cycleCap: 3 },
    answer: (label, prompt, calls) => {
      if (label === 'triage') return { trivial: false, subtle: true, why: 'w', nature: 'n' }
      if (label.startsWith('scan:'))
        return { findings: [finding({ title: 'defect ' + calls.filter((c) => c.label.startsWith('fix:')).length })] }
      if (label === 'judge') return { verdicts: [{ index: 1, refuted: false, reason: 'real' }] }
      if (label.startsWith('fix:review:'))
        return fixed({ addressed: ['x'], commits: ['abc'], touchedFiles: ['src/a.ts'] })
      return undefined
    },
  })
  check('ran out of cycles', result.stop === 'needs-approval', 'stop=' + result.stop)
  check('named the outstanding finding', /defect 2/.test((result.pending || []).join()), String(result.pending))
  check('did not fall back to the generic line', !/still had blockers/.test((result.pending || []).join()), String(result.pending))
  check('listed it in the summary', /src\/a\.ts:10 — defect 2/.test(result.summaryBlock), result.summaryBlock)
}

console.log('\n30. A stale gate failure is not reported as the current outstanding work')
{
  // A gate that failed in an earlier cycle and was fixed still sits in `gate` when the budget runs
  // out on a later review lap, and used to be reported as if it were the latest word.
  const { result } = await run({
    args: { ...BASE_ARGS, cycleCap: 3 },
    answer: (label, prompt, calls) => {
      const fixes = calls.filter((c) => c.label.startsWith('fix:')).length
      if (label === 'triage') return { trivial: false, subtle: true, why: 'w', nature: 'n' }
      if (label.startsWith('scan:'))
        return fixes === 0 ? { findings: [] } : { findings: [finding({ title: 'a later defect ' + fixes })] }
      if (label === 'judge') return { verdicts: [{ index: 1, refuted: false, reason: 'real' }] }
      if (label.startsWith('verdict:')) return READY_VERDICT
      if (label.startsWith('gate:'))
        return { passed: false, summary: 'the old gate failure', failures: ['stale'] }
      if (label.startsWith('fix:'))
        return fixed({ addressed: ['x'], commits: ['abc'], touchedFiles: ['src/a.ts'] })
      return undefined
    },
  })
  check('ran out of cycles', result.stop === 'needs-approval', 'stop=' + result.stop)
  check('reported the latest lap', /a later defect 2/.test((result.pending || []).join()), String(result.pending))
  check('not the fixed gate failure', !/the old gate failure/.test((result.pending || []).join()), String(result.pending))
}

console.log('\n31. A gate that could not run is re-gated, never handed to a fixer')
{
  // An unavailable build environment needs no code fix.
  let attempts = 0
  const { result, labels, logs } = await run({
    args: BASE_ARGS,
    answer: (label) => {
      if (label === 'triage') return { trivial: false, subtle: true, why: 'w', nature: 'n' }
      if (label.startsWith('scan:')) return { findings: [] }
      if (label.startsWith('verdict:')) return READY_VERDICT
      if (label.startsWith('gate:')) {
        attempts++
        return attempts === 1
          ? { passed: false, environment: true, summary: 'the simulator pool was exhausted', failures: [] }
          : { passed: true, summary: 'green', failures: [] }
      }
      return undefined
    },
  })
  check('no fixer was spawned', !labels.some((l) => l.startsWith('fix:')), labels.join(','))
  check('the gate ran twice', attempts === 2, 'attempts=' + attempts)
  check('reached ready on the retry', result.stop === 'ready', 'stop=' + result.stop)
  check('did not re-review an unchanged tree', labels.filter((l) => l.startsWith('scan:')).length === 2, labels.join(','))
  check('said why in the log', logs.some((l) => /could not run/.test(l)), logs.join('\n'))
}

console.log('\n32. A gate that could not run twice stops, and does not read as a code failure')
{
  const { result, labels } = await run({
    args: BASE_ARGS,
    answer: (label) => {
      if (label === 'triage') return { trivial: false, subtle: true, why: 'w', nature: 'n' }
      if (label.startsWith('scan:')) return { findings: [] }
      if (label.startsWith('verdict:')) return READY_VERDICT
      if (label.startsWith('gate:'))
        return { passed: false, environment: true, summary: 'the worktree is missing local.properties', failures: [] }
      return undefined
    },
  })
  check('stopped as blocked, not as a failure', result.stop === 'gate-blocked', 'stop=' + result.stop)
  check('still no fixer', !labels.some((l) => l.startsWith('fix:')), labels.join(','))
  check('the summary does not say FAILED', /COULD NOT RUN HERE/.test(result.summaryBlock), result.summaryBlock)
  check('and does not claim merge-ready', !/merge-ready/.test(result.summaryBlock), result.summaryBlock)
  check('named the blocker', /local\.properties/.test((result.pending || []).join()), String(result.pending))
}

console.log('\n33. A real gate failure still goes to a fixer')
{
  let attempts = 0
  const { result, labels } = await run({
    args: BASE_ARGS,
    answer: (label) => {
      if (label === 'triage') return { trivial: false, subtle: true, why: 'w', nature: 'n' }
      if (label.startsWith('scan:')) return { findings: [] }
      if (label.startsWith('verdict:')) return READY_VERDICT
      if (label.startsWith('gate:')) {
        attempts++
        return attempts === 1
          ? { passed: false, environment: false, summary: 'PaywallTests.testHero failed', failures: ['PaywallTests.testHero'] }
          : { passed: true, summary: 'green', failures: [] }
      }
      if (label.startsWith('fix:gate:'))
        return fixed({ addressed: ['the test'], commits: ['abc'], touchedFiles: ['src/a.ts'] })
      return undefined
    },
  })
  check('a fixer was spawned', labels.some((l) => l.startsWith('fix:gate:')), labels.join(','))
  check('reached ready', result.stop === 'ready', 'stop=' + result.stop)
}

console.log('\n34. A dead gate agent buys a retry, not an error')
{
  // A gate can succeed even after the agent waiting for it times out.
  let attempts = 0
  const { result, labels } = await run({
    args: BASE_ARGS,
    answer: (label) => {
      if (label === 'triage') return { trivial: false, subtle: true, why: 'w', nature: 'n' }
      if (label.startsWith('scan:')) return { findings: [] }
      if (label.startsWith('verdict:')) return READY_VERDICT
      if (label.startsWith('gate:')) {
        attempts++
        return attempts === 1 ? null : { passed: true, summary: 'green', failures: [] }
      }
      return undefined
    },
  })
  check('retried the gate', labels.includes('gate:1:retry'), labels.join(','))
  check('told the retry it was one', attempts === 2, 'attempts=' + attempts)
  check('reached ready', result.stop === 'ready', 'stop=' + result.stop)
}

console.log('\n35. A gate agent that dies twice still ends the run')
{
  const { result } = await run({
    args: BASE_ARGS,
    answer: (label) => {
      if (label === 'triage') return { trivial: false, subtle: true, why: 'w', nature: 'n' }
      if (label.startsWith('scan:')) return { findings: [] }
      if (label.startsWith('verdict:')) return READY_VERDICT
      if (label.startsWith('gate:')) return null
      return undefined
    },
  })
  check('ended as gate-failed', result.stop === 'gate-failed', 'stop=' + result.stop)
  check('says the tree may hold a partial run', /UNKNOWN/.test(result.summaryBlock), result.summaryBlock)
}

console.log('\n36. An ADDRESS_FIRST verdict naming no blocker still hands the fixer something')
{
  // Observed on a real run: a verdict whose summary read "One blocker." returned an empty blockers
  // array, and the fixer was handed an empty numbered list.
  let fixPrompt = null
  let verdicts = 0
  const { result } = await run({
    args: BASE_ARGS,
    answer: (label, prompt) => {
      if (label === 'triage') return { trivial: false, subtle: true, why: 'w', nature: 'n' }
      if (label.startsWith('scan:')) return { findings: [] }
      if (label.startsWith('verdict:')) {
        verdicts++
        return verdicts === 1
          ? { ...READY_VERDICT, verdict: 'ADDRESS_FIRST', summary: 'One blocker.', blockers: [] }
          : READY_VERDICT
      }
      if (label.startsWith('fix:verdict:')) {
        fixPrompt = prompt
        return fixed({ addressed: ['it'], commits: ['abc'], touchedFiles: ['src/a.ts'] })
      }
      if (label.startsWith('gate:')) return { passed: true, summary: 'green', failures: [] }
      return undefined
    },
  })
  check('the fixer got a numbered item', /^1\. One blocker\./m.test(fixPrompt || ''), fixPrompt || 'no fix ran')
  check('reached ready', result.stop === 'ready', 'stop=' + result.stop)
  check('counted one blocker, not zero', result.history.some((h) => /ADDRESS_FIRST, fixed 1$/.test(h)), result.history.join(' | '))
}

const claudeOnly = ['run_in_background', '.output', '__CONVERGE_', 'converge-wait', 'Monitor', 'StructuredOutput']

console.log('\n37. Both build waits keep the sentinel in the file they poll')
{
  // A gate agent added its own `> log 2>&1 &` on top of run_in_background, which sent the sentinel
  // to a file the wait never read. The gate passed in 8s; the run hung for 1h43m looking like a
  // slow gate, because __CONVERGE_STILL_RUNNING covers both cases and the retry is unbounded.
  const prompts = async (extra = {}) => {
    let gatePrompt = null
    let fixPrompt = null
    let verdicts = 0
    await run({
      args: { ...BASE_ARGS, ...extra },
      answer: (label, prompt) => {
        if (label === 'triage') return { trivial: false, subtle: true, why: 'w', nature: 'n' }
        if (label.startsWith('scan:')) return { findings: [] }
        if (label.startsWith('verdict:')) {
          verdicts++
          return verdicts === 1
            ? { ...READY_VERDICT, verdict: 'ADDRESS_FIRST', summary: 'One blocker.', blockers: ['b'] }
            : READY_VERDICT
        }
        if (label.startsWith('fix:')) {
          fixPrompt = prompt
          return fixed({ addressed: ['it'], commits: ['abc'], touchedFiles: ['src/a.ts'] })
        }
        if (label.startsWith('gate:')) {
          gatePrompt = prompt
          return { passed: true, summary: 'green', failures: [] }
        }
        return undefined
      },
    })
    return [
      ['gate', gatePrompt || ''],
      ['fixer', fixPrompt || ''],
    ]
  }

  for (const [who, p] of await prompts({ hostStamps: true, hostModel: 'Codex' })) {
    const named = claudeOnly.filter((tool) => p.includes(tool))
    check('hosted ' + who + ': names no Claude-only tool', p !== '' && named.length === 0, named.join(', '))
    // The fixer waits on its build and on its push.
    const waits = p.split('Never start it a second time while it runs').length - 1
    check('hosted ' + who + ': waits on one run of each command', waits === (who === 'fixer' ? 2 : 1), String(waits))
    check('hosted ' + who + ': sets no Bash timeout', !/timeout:? 600000/.test(p))
  }

  for (const [who, p] of await prompts()) {
    const missing = claudeOnly.filter((tool) => !p.includes(tool))
    check(who + ': names the tools Claude waits with', missing.length === 0, missing.join(', '))
    check(who + ': forbids a stdout redirect', p.includes('`>` redirect'))
    check(who + ': forbids a trailing ampersand', p.includes('trailing `&`'))
    check(who + ': carries the decoupled-stream branch', p.includes('__CONVERGE_STREAM_DECOUPLED'))
    check(who + ': waits through the wait script', p.includes('scripts/converge-wait "<'))
    // Without its own timeout the agent gives the background command the wait's ten minutes, which
    // kills a slow gate with no verdict.
    check(who + ': gives the background command its own timeout', /run_in_background[^{]*timeout:? 7200000/.test(p))
    // A nine-minute sleep outlived the five-minute prompt cache, so every wake-up rewrote the context.
    check(who + ': says the wait returns inside the cache lifetime', p.includes('about four and a half minutes') && !p.includes('nine minutes'))

    // The worked example must not demonstrate what the prose forbids. Anything after the closing
    // brace is a redirect or an `&`, which is exactly how the sentinel gets separated from the wait.
    const wrapped = p.match(/\{[^\n]*__CONVERGE_RC=\$\?[^\n]*/g) || []
    check(who + ': shows exactly one wrapped example', wrapped.length === 1, wrapped.join(' | '))
    if (wrapped.length === 1) {
      const t = wrapped[0].slice(wrapped[0].lastIndexOf('}') + 1)
      check(who + ': nothing follows the wrapper', t.trim() === '', JSON.stringify(t))
    }

    // A loop typed into the Bash call is what a repository's command guard may refuse once the same call also
    // reads the log, so no worked example may show one.
    const loops = p.match(/\b(while|until)\b[^\n]*;\s*do\b/g) || []
    check(who + ': shows no inline wait loop', loops.length === 0, loops.join(' | '))
  }
}

// ---------------------------------------------------------------------------
// The pairing axis. `subtle` sets how strong the readers are; `paired` sets whether a SECOND one
// runs at all. They were one decision until finder count fell out of `strength` alone, which left
// no way to say "reason about this properly, but a second model has nothing to add here" — the
// cell every test-only and pipeline-only branch actually wants. It must never reach `quick`: a
// reduced run gives up the second MODEL, never the independent judge.
// ---------------------------------------------------------------------------

// A judge only runs when something survives to be judged, so these return a finding.
const paired_ = (triage, extra = {}) =>
  run({
    args: { ...BASE_ARGS, depth: undefined, ...extra },
    answer: (label) => {
      if (label === 'triage') return triage
      if (label.startsWith('scan:')) return { findings: [finding()] }
      if (label === 'judge') return { verdicts: [{ index: 1, refuted: true, reason: 'no', duplicateOf: 0 }] }
      if (label.startsWith('verdict:')) return READY_VERDICT
      if (label.startsWith('gate:')) return { passed: true, summary: 'green', failures: [] }
      return undefined
    },
  })

console.log('\n38. Subtle but unpaired buys one OPUS finder and keeps the judge')
{
  const { calls, labels, logs } = await paired_({ trivial: false, subtle: true, paired: false, why: 'a test helper', nature: 'test-only' })
  const finders = modelsOf(calls, 'scan:')
  check('one finder', finders.length === 1, 'finders=' + finders.join(','))
  check('and it is opus, not a cheaper model', finders[0] === 'opus', 'finders=' + finders.join(','))
  check('the judge still runs', labels.includes('judge'), labels.join(','))
  check('and judges on opus', modelsOf(calls, 'judge').join() === 'opus', modelsOf(calls, 'judge').join())
  check('it never falls through to quick', !calls.some((c) => c.label.startsWith('refute:')), labels.join(','))
  check('the log names the unpaired shape', logs.some((l) => l.includes('standard/opus/unpaired')), logs.join(' | '))
  check(
    'the reported scope says one opus finder',
    logs.some((l) => l.includes('1 opus finder') && l.includes('1 opus judge')),
    logs.join(' | ')
  )
}

console.log('\n39. Pairing is the only thing that removes the second finder')
{
  const yes = await paired_({ trivial: false, subtle: true, paired: true, why: 'w', nature: 'n' })
  const absent = await paired_({ trivial: false, subtle: true, why: 'w', nature: 'n' })
  const junk = await paired_({ trivial: false, subtle: true, paired: 'no', why: 'w', nature: 'n' })
  check('paired: true runs two', modelsOf(yes.calls, 'scan:').length === 2, modelsOf(yes.calls, 'scan:').join())
  check('a missing paired runs two', modelsOf(absent.calls, 'scan:').length === 2, modelsOf(absent.calls, 'scan:').join())
  check('a non-boolean paired runs two', modelsOf(junk.calls, 'scan:').length === 2, modelsOf(junk.calls, 'scan:').join())
  check(
    'the log says paired when it is',
    yes.logs.some((l) => l.includes('standard/opus/paired')),
    yes.logs.join(' | ')
  )
  const hosted = await paired_({ trivial: false, subtle: true, paired: true, why: 'w', nature: 'n' }, { hostModel: 'Codex' })
  check('a hosted scope says paired when two finders ran', hosted.result.reviewScope === 'standard (triaged) on Codex (paired)', hosted.result.reviewScope)
}

console.log('\n40. Pairing cannot promote a sonnet run to two identical checklist scans')
{
  const { calls } = await paired_({ trivial: false, subtle: false, paired: true, why: 'w', nature: 'n' })
  const finders = modelsOf(calls, 'scan:')
  check('still one finder', finders.length === 1, 'finders=' + finders.join(','))
  check('still sonnet', finders[0] === 'sonnet', 'finders=' + finders.join(','))
  const hosted = await paired_({ trivial: false, subtle: false, paired: true, why: 'w', nature: 'n' }, { hostModel: 'Codex' })
  check('a hosted sonnet scope claims no pairing', hosted.result.reviewScope === 'standard (triaged) on Codex', hosted.result.reviewScope)
  const quick = await run({
    args: { ...BASE_ARGS, depth: 'quick', strength: 'opus', paired: true, hostModel: 'Codex' },
    answer: (label) => {
      if (label.startsWith('scan:')) return { findings: [] }
      if (label.startsWith('verdict:')) return READY_VERDICT
      if (label.startsWith('gate:')) return { passed: true, summary: 'green', failures: [] }
      return undefined
    },
  })
  check('a hosted quick scope claims no pairing', quick.result.reviewScope === 'quick on Codex', quick.result.reviewScope)
}

console.log('\n41. An unpaired judge is told it is the only other read, not that two agreed')
{
  const one = (await paired_({ trivial: false, subtle: true, paired: false, why: 'w', nature: 'n' })).calls
  const p = (one.find((c) => c.label === 'judge') || {}).prompt || ''
  check('no "two reviewers" framing', !/Two reviewers read this change/.test(p), p.slice(0, 200))
  check('no agreement-is-evidence rule', !/reaching the same defect independently/.test(p), p.slice(0, 200))
  check('no "Raised by" line', !/Raised by:/.test(p), p.slice(0, 200))
}

console.log('\n42. A caller can pin pairing, and a dead triage still pairs')
{
  const pinned = await paired_({ trivial: false, subtle: true, paired: true, why: 'w', nature: 'n' }, { paired: false })
  check('an explicit paired:false wins over triage', modelsOf(pinned.calls, 'scan:').length === 1, modelsOf(pinned.calls, 'scan:').join())
  const dead = await run({
    args: { ...BASE_ARGS, depth: undefined },
    answer: (label) => {
      if (label === 'triage') throw new Error('triage died')
      if (label.startsWith('scan:')) return { findings: [] }
      if (label.startsWith('verdict:')) return READY_VERDICT
      if (label.startsWith('gate:')) return { passed: true, summary: 'green', failures: [] }
      return undefined
    },
  })
  check('a dead triage still pairs', modelsOf(dead.calls, 'scan:').length === 2, modelsOf(dead.calls, 'scan:').join())
}

console.log('\n43. Triage is asked all three questions, each pinned to its own rule')
{
  const { calls } = await paired_({ trivial: false, subtle: true, paired: true, why: 'w', nature: 'n' })
  const p = (calls.find((c) => c.label === 'triage') || {}).prompt || ''
  check('asks for three answers', /THREE SEPARATE/.test(p), p.slice(0, 200))
  check('names the pairing question', /Question 3 — .paired.:/.test(p), 'question 3 missing')
  check('keys pairing on blast radius, not code shape', /could REACH/.test(p), 'no reach rule')
  check('pairing fails expensive when unsure', /not sure, answer .paired: true./.test(p), 'no tie-break')
  check('the schema requires it', /required.*paired|paired.*required/.test(JSON.stringify(calls.find((c) => c.label === 'triage').opts.schema)), 'schema missing paired')
}

// Upholds every finding a judge prompt numbers, optionally re-grading them by title.
const upholdAll = (prompt, grades = {}) => ({
  verdicts: (prompt.match(/^\d+\. \[.*$/gm) || []).map((line, i) => {
    const hit = Object.keys(grades).find((t) => line.includes(t))
    return { index: i + 1, refuted: false, reason: 'real', ...(hit ? { severity: grades[hit] } : {}) }
  }),
})
const fixesSoFar = (calls) => calls.filter((c) => c.label.startsWith('fix:')).length
const promptOf = (calls, label) => (calls.find((c) => c.label === label) || {}).prompt || ''
const GREEN = { passed: true, summary: 'green', failures: [] }
const SUBTLE = { trivial: false, subtle: true, paired: true, why: 'w', nature: 'n' }

console.log('\n44. From cycle 3 one sonnet agent reviews for criticals, a warning is a follow-up, a critical is fixed')
{
  const perCycle = [
    [finding({ severity: 'warning', title: 'warning one' })],
    [finding({ severity: 'warning', title: 'warning two', line: 20 })],
    [finding({ severity: 'warning', title: 'late warning', line: 30 }), finding({ title: 'late critical', line: 40 })],
    [finding({ severity: 'warning', title: 'later warning', line: 50 })],
  ]
  const { result, calls, labels } = await run({
    args: BASE_ARGS,
    answer: (label, prompt, calls) => {
      if (label === 'triage') return SUBTLE
      if (label.startsWith('scan:')) return { findings: perCycle[fixesSoFar(calls)] || [] }
      if (label === 'judge') return upholdAll(prompt)
      if (label.startsWith('fix:review:')) return fixed({ addressed: ['x'], commits: ['abc'], touchedFiles: ['src/a.ts'] })
      if (label.startsWith('verdict:')) return READY_VERDICT
      if (label.startsWith('gate:')) return GREEN
      return undefined
    },
  })
  check('finished ready', result.stop === 'ready', 'stop=' + result.stop)
  check('fixed the warnings in cycles 1 and 2', /warning one/.test(promptOf(calls, 'fix:review:1')) && /warning two/.test(promptOf(calls, 'fix:review:2')))
  const third = promptOf(calls, 'fix:review:3')
  check('fixed the late critical', /late critical/.test(third), third.slice(0, 300))
  check('did not fix the late warning', !/late warning/.test(third), third.slice(0, 300))
  check('no fixer ran on the warning-only lap', !labels.includes('fix:review:4'), labels.join())
  check('listed both late warnings as follow-ups', result.followUps.length === 2 && /late warning/.test(result.followUps[0]) && /later warning/.test(result.followUps[1]), JSON.stringify(result.followUps))
  check('the summary lists them', /Follow-ups: 2 left for you/.test(result.summaryBlock) && /src\/a\.ts:30 — \[warning\] late warning/.test(result.summaryBlock), result.summaryBlock)
  check('the ready report carries them for the PR body', /## Follow-ups[\s\S]*- src\/a\.ts:50 — \[warning\] later warning/.test(result.readyReport || ''), result.readyReport)
  check('the finder prompt never names a cycle or the bar', !/follow-up|cycle \d/i.test(promptOf(calls, 'scan:all:opus')))

  // From cycle 3 the review is one Sonnet agent that reports criticals only and refutes itself.
  const scans = calls.filter((c) => c.label.startsWith('scan:'))
  const reviewOf = (n) => {
    const fix = labels.indexOf('fix:review:' + (n - 1))
    const next = labels.indexOf('fix:review:' + n)
    return labels.slice(n === 1 ? 0 : fix + 1, next === -1 ? labels.length : next).filter((l) => l.startsWith('scan:') || l === 'judge')
  }
  check('cycles 1 and 2 keep both finders and the judge', ['scan:all:opus,scan:all:sonnet,judge'].includes(reviewOf(1).join()) && reviewOf(2).join() === reviewOf(1).join(), reviewOf(1).join() + ' / ' + reviewOf(2).join())
  check('cycle 3 runs one agent and no judge', reviewOf(3).join() === 'scan:critical', reviewOf(3).join())
  const late = calls.filter((c) => c.label === 'scan:critical')
  check('every late review is one sonnet agent', late.length === 2 && late.every((c) => c.opts.model === 'sonnet'), late.map((c) => c.opts.model).join())
  check('the late agent reports criticals only', /Report only `critical` defects/.test(late[0].prompt), late[0].prompt.slice(0, 600))
  check('and refutes its own findings', /REFUTE EACH OF YOUR OWN FINDINGS/.test(late[0].prompt))
  check('and still names no cycle', !/follow-up|cycle \d/i.test(late[0].prompt))
  check('the late agent carries every area', /correctness and spec and reuse and conventions and commits and tests areas/.test(late[0].prompt), late[0].prompt.slice(0, 200))
  check('no early finder is told to report criticals only', scans.filter((c) => c.label !== 'scan:critical').every((c) => !/Report only `critical`/.test(c.prompt)))
  const firstOpus = scans.filter((c) => c.label === 'scan:all:opus')
  check('the early finder prompts stay byte-identical', firstOpus.length === 2 && firstOpus[0].prompt === firstOpus[1].prompt)
  check('the verdict still runs after a clean late review', labels.includes('verdict:4'), labels.join())
}

console.log('\n45. A commit-message finding never blocks, even in cycle 1')
{
  // `/merge` squashes, and one run re-raised "the commit body credits an AI agent" six times.
  const { result, labels } = await run({
    args: BASE_ARGS,
    answer: (label, prompt) => {
      if (label === 'triage') return SUBTLE
      if (label.startsWith('scan:')) return { findings: [finding({ severity: 'warning', category: 'commit', title: 'body is hard-wrapped' })] }
      if (label === 'judge') return upholdAll(prompt)
      if (label.startsWith('verdict:')) return READY_VERDICT
      if (label.startsWith('gate:')) return GREEN
      return undefined
    },
  })
  check('no fixer ran', !labels.some((l) => l.startsWith('fix:')), labels.join())
  check('finished ready in one cycle', result.stop === 'ready' && result.cycles === 1, 'stop=' + result.stop + ' cycles=' + result.cycles)
  check('listed it as a follow-up', /body is hard-wrapped/.test(result.followUps.join()), JSON.stringify(result.followUps))
}

console.log('\n46. The judge re-grades: down to suggestion drops it, up to critical reaches the fixer as critical')
{
  const down = await run({
    args: BASE_ARGS,
    answer: (label, prompt) => {
      if (label === 'triage') return SUBTLE
      if (label.startsWith('scan:')) return { findings: [finding({ severity: 'warning', category: 'tests', title: 'no test covers the empty case' })] }
      if (label === 'judge') return upholdAll(prompt, { 'no test covers': 'suggestion' })
      if (label.startsWith('verdict:')) return READY_VERDICT
      if (label.startsWith('gate:')) return GREEN
      return undefined
    },
  })
  check('a test gap graded suggestion reaches no fixer', !down.labels.some((l) => l.startsWith('fix:')), down.labels.join())
  check('and is not a follow-up either', down.result.followUps.length === 0, JSON.stringify(down.result.followUps))
  check('the judge is told to re-grade against the rubric', /RE-GRADE every finding you uphold/.test(promptOf(down.calls, 'judge')) && /finding-format\.md/.test(promptOf(down.calls, 'judge')))
  check('the judge schema accepts a grade', /"severity"/.test(JSON.stringify(down.calls.find((c) => c.label === 'judge').opts.schema)))

  const perCycle = [
    [finding({ severity: 'warning', title: 'first' })],
    [finding({ severity: 'warning', title: 'really a crash', line: 30 })],
  ]
  const up = await run({
    args: BASE_ARGS,
    answer: (label, prompt, calls) => {
      if (label === 'triage') return SUBTLE
      if (label.startsWith('scan:')) return { findings: perCycle[fixesSoFar(calls)] || [] }
      if (label === 'judge') return upholdAll(prompt, { 'really a crash': 'critical' })
      if (label.startsWith('fix:review:')) return fixed({ addressed: ['x'], commits: ['abc'], touchedFiles: ['src/a.ts'] })
      if (label.startsWith('verdict:')) return READY_VERDICT
      if (label.startsWith('gate:')) return GREEN
      return undefined
    },
  })
  check('a warning re-graded critical reaches the fixer as critical', /\[critical\/.*really a crash/.test(promptOf(up.calls, 'fix:review:2')), up.labels.join())
  check('and is not a follow-up', up.result.followUps.length === 0, JSON.stringify(up.result.followUps))
}

console.log('\n47. Past cycle 2 a verdict blocker is fixed whatever its tag, and is never a follow-up')
{
  const verdictPrompts = []
  let verdicts = 0
  const { result, calls, labels } = await run({
    args: BASE_ARGS,
    answer: (label, prompt, calls) => {
      if (label === 'triage') return SUBTLE
      if (label.startsWith('scan:'))
        return fixesSoFar(calls) < 2 ? { findings: [finding({ title: 'early ' + fixesSoFar(calls), line: 10 + fixesSoFar(calls) })] } : { findings: [] }
      if (label === 'judge') return upholdAll(prompt)
      if (label.startsWith('fix:')) return fixed({ addressed: ['x'], commits: ['abc'], touchedFiles: ['src/a.ts'] })
      if (label.startsWith('verdict:')) {
        verdictPrompts.push(prompt)
        verdicts++
        return verdicts === 1
          ? { ...READY_VERDICT, verdict: 'ADDRESS_FIRST', summary: 's', blockers: ['[warning] the licence total is inflated', 'an untagged blocker'] }
          : READY_VERDICT
      }
      if (label.startsWith('gate:')) return GREEN
      return undefined
    },
  })
  const vfix = promptOf(calls, 'fix:verdict:3')
  check('the untagged blocker went to a fixer', /an untagged blocker/.test(vfix), labels.join())
  check('the warning-tagged blocker beside it went too', /the licence total is inflated/.test(vfix), vfix.slice(0, 300))
  check('the gate waited for the fix', !labels.includes('gate:3') && labels.includes('gate:4'), labels.join())
  check('finished ready', result.stop === 'ready', 'stop=' + result.stop)
  check('nothing from the verdict is a follow-up', result.followUps.length === 0, JSON.stringify(result.followUps))
  check('the verdict line reads READY', /Verdict:   READY/.test(result.summaryBlock), result.summaryBlock)
  check('the verdict is asked to tag its blockers', /\[critical\] . or .\[warning\] /.test(verdictPrompts[0]), verdictPrompts[0].slice(-900))
  check('and told every blocker it names is fixed', /Every blocker\nyou name is fixed before the branch merges/.test(verdictPrompts[0]))
  check('and told a commit message never blocks', /commit message is never a blocker/.test(verdictPrompts[0]))
}

console.log('\n48. In cycles 1 and 2 a warning-tagged verdict blocker is still fixed')
{
  let verdicts = 0
  const { result, labels } = await run({
    args: BASE_ARGS,
    answer: (label, prompt) => {
      if (label === 'triage') return SUBTLE
      if (label.startsWith('scan:')) return { findings: [] }
      if (label.startsWith('verdict:')) {
        verdicts++
        return verdicts === 1 ? { ...READY_VERDICT, verdict: 'ADDRESS_FIRST', summary: 's', blockers: ['[warning] fix me'] } : READY_VERDICT
      }
      if (label.startsWith('fix:verdict:')) return fixed({ addressed: ['x'], commits: ['abc'], touchedFiles: ['src/a.ts'] })
      if (label.startsWith('gate:')) return GREEN
      return undefined
    },
  })
  check('the fixer ran in cycle 1', labels.includes('fix:verdict:1'), labels.join())
  check('nothing was deferred', result.stop === 'ready' && result.followUps.length === 0, JSON.stringify(result.followUps))
}

// Review is clean and the verdict READY on every lap, so each case varies only in what the gate and the fixers report.
const cleanReview = (label) => {
  if (label === 'triage') return { trivial: false, why: 'w', nature: 'n' }
  if (label.startsWith('scan:')) return { findings: [] }
  if (label.startsWith('verdict:')) return READY_VERDICT
  return undefined
}

// ---------------------------------------------------------------------------
// The stepped gate. Cases 49 to 56 pin the order the steps run in, that one wait agent covers the
// whole run, that a refused start and a red half reach the loop like any other gate, that a dead step
// agent costs one retry and two end the run, and that a malformed plan falls back to the single gate.
// ---------------------------------------------------------------------------

const STEPS = {
  start: 'bash scripts/gate.sh start',
  wait: 'bash scripts/gate.sh wait',
  verdict: 'bash scripts/gate.sh verdict',
  halves: ['app', 'lint', 'api'],
}
const STEP_ARGS = { ...BASE_ARGS, gateSteps: STEPS }

const half = (label, state) => ({ label, state, finished: !state.startsWith('running') })

// One wait agent sees every half finish.
const WAITS_GREEN = [{ ending: 'done', halves: [half('app', 'PASS'), half('lint', 'PASS'), half('api', 'SKIPPED (nothing in scope)')] }]

// Each wait agent spends its repeats with a half still running: lint finishes first, then app, then api.
const WAITS_STAGGERED = [
  { ending: 'running', halves: [half('app', 'running 3m, build'), half('lint', 'PASS'), half('api', 'running 3m')] },
  { ending: 'running', halves: [half('app', 'PASS'), half('lint', 'PASS'), half('api', 'running 9m')] },
  ...WAITS_GREEN,
]

// `over` answers first, keyed by exact label or by a prefix ending in `*`.
const steppedAnswer = (waits, over = {}) => {
  let w = 0
  return (label, prompt, calls) => {
    const r = cleanReview(label)
    if (r !== undefined) return r
    const key = label in over ? label : Object.keys(over).find((k) => k.endsWith('*') && label.startsWith(k.slice(0, -1)))
    if (key !== undefined) return typeof over[key] === 'function' ? over[key](prompt, calls) : over[key]
    if (label.startsWith('gate:start:')) return { passed: true, summary: 'halves started', failures: [] }
    if (label.startsWith('gate:wait:')) return waits[Math.min(w++, waits.length - 1)]
    if (label.startsWith('gate:verdict:')) return GREEN
    return undefined
  }
}

console.log('\n49. The stepped gate runs start, one wait for every half, then the verdict')
{
  const { result, labels, calls, logs } = await run({ args: STEP_ARGS, answer: steppedAnswer(WAITS_GREEN) })
  const gateLabels = labels.filter((l) => l.startsWith('gate:'))
  check(
    'one wait agent covers a three-half gate',
    JSON.stringify(gateLabels) === JSON.stringify(['gate:start:1', 'gate:wait:app+lint+api:1', 'gate:verdict:1']),
    gateLabels.join()
  )
  check('a green stepped gate finishes ready', result.stop === 'ready', 'stop=' + result.stop)
  const waits = calls.filter((c) => c.label.startsWith('gate:wait:'))
  check('the first wait knows of no finished half', waits[0].prompt.includes('wait --known ""'), waits[0].prompt.slice(0, 400))
  check(
    'the wait agent keeps calling, naming the finished halves, until the run ends',
    /While the last line is `gate-wait: running`, run the command again, with `--known` naming every half\nwhose state no longer starts with `running`/.test(waits[0].prompt) &&
      /until the last line is `gate-wait: done` or `gate-wait: died`/.test(waits[0].prompt),
    waits[0].prompt
  )
  const modelOf = (l) => calls.find((c) => c.label === l).opts.model
  check('start and wait run on haiku', modelOf('gate:start:1') === 'haiku' && modelOf('gate:wait:app+lint+api:1') === 'haiku')
  check('the verdict step stays on sonnet', modelOf('gate:verdict:1') === 'sonnet')
  check('a wait agent may call the wait 28 times', /up to\s+28 calls in all/.test(waits[0].prompt) && waits[0].prompt.includes('about four\nand a half minutes'), waits[0].prompt)
  check(
    'each half is logged once when the wait returns',
    logs.filter((l) => / gate (app|lint|api): /.test(l)).length === 3 &&
      logs.some((l) => l.endsWith('gate api: SKIPPED (nothing in scope)')),
    logs.join(' | ')
  )
  const stamped = calls.filter((c) => c.label.startsWith('gate:') && c.prompt.includes('--phase gate'))
  check('only the start step stamps the gate phase', stamped.length === 1 && stamped[0].label === 'gate:start:1')
  check('the single gate agent never ran', !labels.includes('gate:1'))

  // A wait agent that spent its repeats with a half still running is followed by one that names
  // the halves already reported.
  const late = await run({ args: STEP_ARGS, answer: steppedAnswer(WAITS_STAGGERED) })
  const lateWaits = late.calls.filter((c) => c.label.startsWith('gate:wait:'))
  check(
    'a successor wait starts only for the halves still running',
    lateWaits.map((c) => c.label).join() === 'gate:wait:app+lint+api:1,gate:wait:app+api:1,gate:wait:api:1',
    lateWaits.map((c) => c.label).join()
  )
  check('a later wait names the halves already reported', lateWaits[2].prompt.includes('wait --known "lint app"'))
  check('each half is still logged once', late.logs.filter((l) => / gate (app|lint|api): /.test(l)).length === 3, late.logs.join(' | '))
  check('and the run finishes ready', late.result.stop === 'ready', 'stop=' + late.result.stop)
}

console.log('\n49a. A run the board hosts names no tool of Claude in any step')
{
  const { calls, result } = await run({ args: { ...STEP_ARGS, hostStamps: true, hostModel: 'Codex' }, answer: steppedAnswer(WAITS_GREEN) })
  const named = calls.filter((c) => c.label.startsWith('gate:') && claudeOnly.some((tool) => c.prompt.includes(tool)))
  check('no step names one', named.length === 0, named.map((c) => c.label).join())
  check('and the gate still finishes ready', result.stop === 'ready', 'stop=' + result.stop)
}

console.log('\n50. A start the machine refused re-gates once without a fixer, then stops gate-blocked')
{
  const { result, labels } = await run({
    args: STEP_ARGS,
    answer: steppedAnswer(WAITS_GREEN, {
      'gate:start:*': { passed: false, environment: true, summary: 'tree has uncommitted changes', failures: ['dirty'] },
    }),
  })
  check('no half was waited on', !labels.some((l) => l.startsWith('gate:wait:')), labels.join())
  check('no fixer ran', !labels.some((l) => l.startsWith('fix:gate:')), labels.join())
  check('stopped gate-blocked', result.stop === 'gate-blocked', 'stop=' + result.stop)
}

console.log('\n51. A red half reaches the gate fixer through the verdict step')
{
  let verdicts = 0
  let fixPrompt = null
  const { result, labels } = await run({
    args: STEP_ARGS,
    answer: steppedAnswer(
      [{ ending: 'done', halves: [half('app', 'stopped'), half('lint', 'FAIL (exit 1)'), half('api', 'stopped')] }],
      {
        'gate:verdict:1': () => {
          verdicts++
          return { passed: false, environment: false, summary: 'lint: a rule rejects src/a.rs', failures: ['src/a.rs:3 needless borrow'] }
        },
        'fix:gate:1': (prompt) => {
          fixPrompt = prompt
          return fixed({ addressed: ['borrow'], commits: ['abc'], touchedFiles: ['src/a.rs'] })
        },
      }
    ),
  })
  check('one wait covered every half finishing at once', labels.filter((l) => l.startsWith('gate:wait:')).length >= 1)
  check('the fixer got the failing half', fixPrompt && fixPrompt.includes('src/a.rs:3 needless borrow'))
  check('the next cycle gated again and passed', labels.includes('gate:verdict:2') && result.stop === 'ready', labels.join())
}

console.log('\n52. A dead wait agent is retried once and the run carries on')
{
  const { result, labels, calls } = await run({
    args: STEP_ARGS,
    answer: steppedAnswer(WAITS_GREEN, { 'gate:wait:app+lint+api:1': null }),
  })
  const retry = calls.find((c) => c.label === 'gate:wait:app+lint+api:1:retry')
  check('the dead wait was retried', Boolean(retry), labels.join())
  check('the retry says an earlier attempt died', retry && retry.prompt.includes('An earlier attempt at this identical gate died'))
  check('the run still finished ready', result.stop === 'ready', 'stop=' + result.stop)
}

console.log('\n53. A step agent dying twice ends the run gate-failed')
{
  const { result, labels } = await run({
    args: STEP_ARGS,
    answer: steppedAnswer(WAITS_GREEN, { 'gate:start:1': null, 'gate:start:1:retry': null }),
  })
  check('stopped gate-failed', result.stop === 'gate-failed', 'stop=' + result.stop)
  check('no wait ran after the start died', !labels.some((l) => l.startsWith('gate:wait:')), labels.join())
  check('pending names the step', JSON.stringify(result.pending).includes('gate step agent died twice'), JSON.stringify(result.pending))
}

console.log('\n54. A gate whose waits never see a half finish is capped as environment, not waited on forever')
{
  const STILL = { ending: 'running', halves: [half('app', 'running 9m'), half('lint', 'running 9m'), half('api', 'running 9m')] }
  const { result, labels } = await run({ args: STEP_ARGS, answer: steppedAnswer([STILL]) })
  const waits = labels.filter((l) => l.startsWith('gate:wait:')).length
  check('the waits are bounded per attempt', waits === 16, 'waits=' + waits)
  check('no verdict ran on an unfinished gate', !labels.some((l) => l.startsWith('gate:verdict:')), labels.join())
  check('stopped gate-blocked', result.stop === 'gate-blocked', 'stop=' + result.stop)
}

console.log('\n55. Malformed gate steps fall back to the single gate agent')
{
  const { result, labels, calls } = await run({
    args: { ...BASE_ARGS, gateSteps: { start: 'x', verdict: 'y', halves: ['app'] } },
    answer: (label) => cleanReview(label) ?? (label.startsWith('gate:') ? GREEN : undefined),
  })
  check('the single gate agent ran', labels.includes('gate:1'), labels.join())
  check('and runs on sonnet', calls.find((c) => c.label === 'gate:1').opts.model === 'sonnet')
  check('no step ran', !labels.some((l) => l.startsWith('gate:start:')), labels.join())
  check('and the history says why', result.history.some((h) => /gate plan could not be read/.test(h)), result.history.join(' | '))
  check('finished ready', result.stop === 'ready', 'stop=' + result.stop)
}

console.log('\n56. Gate steps passed as a JSON string are read the same way')
{
  const { labels } = await run({
    args: { ...BASE_ARGS, gateSteps: JSON.stringify(STEPS) },
    answer: steppedAnswer(WAITS_GREEN),
  })
  check('the stepped gate ran', labels.includes('gate:start:1') && labels.includes('gate:verdict:1'), labels.join())
}

console.log('\n57. A fixer that finds the base now conflicts stops the run before another review')
{
  const { result, labels } = await run({
    args: BASE_ARGS,
    answer: (label) => {
      if (label === 'triage') return { trivial: false, subtle: true, why: 'w', nature: 'n' }
      if (label === 'scan:all:opus') return { findings: [finding()] }
      if (label.startsWith('scan:')) return { findings: [] }
      if (label === 'judge') return { verdicts: [{ index: 1, refuted: false, reason: 'real' }] }
      if (label.startsWith('fix:review:'))
        return fixed({
          addressed: ['a defect'],
          commits: ['abc'],
          touchedFiles: ['src/a.ts'],
          baseConflict: true,
          conflictFiles: ['src/a.ts', 'src/b.ts'],
        })
      return undefined
    },
  })
  check('stopped base-conflict', result.stop === 'base-conflict', 'stop=' + result.stop)
  check('no review ran after the fix', !labels.slice(labels.indexOf('fix:review:1')).some((l) => l.startsWith('scan:')), labels.join())
  check('no verdict or gate ran', !labels.some((l) => /^(verdict|gate):/.test(l)), labels.join())
  check('the fix still counts', result.commits.includes('abc'), JSON.stringify(result.commits))
  check(
    'pending names every conflicting file against the base',
    JSON.stringify(result.pending) ===
      JSON.stringify(['conflicts with origin/dev: src/a.ts', 'conflicts with origin/dev: src/b.ts']),
    JSON.stringify(result.pending)
  )
  check('the banner reads BLOCKED', /CONVERGE: BLOCKED/.test(result.summaryBlock), result.summaryBlock)
  check('and tells the reader to rebase, not resume', /rebase it, then start a fresh run/.test(result.summaryBlock))
}

console.log('\n58. A gate that finds a conflict never runs, never reaches a fixer, and is not re-gated')
{
  let gates = 0
  const { result, labels } = await run({
    args: BASE_ARGS,
    answer: (label) => {
      if (label === 'triage') return { trivial: false, subtle: true, why: 'w', nature: 'n' }
      if (label.startsWith('scan:')) return { findings: [] }
      if (label.startsWith('verdict:')) return READY_VERDICT
      if (label.startsWith('gate:')) {
        gates++
        // `environment` too, so the test proves the conflict is read first: re-gating cannot clear it.
        return {
          passed: false,
          environment: true,
          baseConflict: true,
          conflictFiles: ['src/a.ts'],
          summary: 'the branch conflicts with origin/dev',
        }
      }
      return undefined
    },
  })
  check('stopped base-conflict', result.stop === 'base-conflict', 'stop=' + result.stop)
  check('the gate agent ran once', gates === 1, 'gates=' + gates)
  check('no fixer was sent at it', !labels.some((l) => l.startsWith('fix:')), labels.join())
  check('the gate line says it did not run', /Gate: +not run — the branch conflicts with origin\/dev/.test(result.summaryBlock), result.summaryBlock)
  check('and not that it FAILED', !/FAILED|COULD NOT RUN/.test(result.summaryBlock), result.summaryBlock)
}

console.log('\n59. A stepped gate whose start finds a conflict waits on no half')
{
  const { result, labels } = await run({
    args: STEP_ARGS,
    answer: steppedAnswer(WAITS_GREEN, {
      'gate:start:*': { passed: false, baseConflict: true, conflictFiles: ['src/a.ts'], summary: 'conflicts' },
    }),
  })
  check('stopped base-conflict', result.stop === 'base-conflict', 'stop=' + result.stop)
  check('no wait or verdict step ran', !labels.some((l) => /^gate:(wait|verdict):/.test(l)), labels.join())
}

console.log('\n60. The base check rides on every fixer and the gate, and on no reader')
{
  let gateRound = 0
  let opusReads = 0
  const { result, calls } = await run({
    args: BASE_ARGS,
    answer: (label) => {
      if (label === 'triage') return { trivial: false, subtle: true, why: 'w', nature: 'n' }
      if (label === 'scan:all:opus') return { findings: ++opusReads === 1 ? [finding()] : [] }
      if (label.startsWith('scan:')) return { findings: [] }
      if (label === 'judge') return { verdicts: [{ index: 1, refuted: false, reason: 'real' }] }
      if (label.startsWith('verdict:')) return READY_VERDICT
      if (label.startsWith('gate:'))
        return ++gateRound === 1
          ? { passed: false, environment: false, summary: 'a test failed', failures: ['T'] }
          : { passed: true, summary: 'green', failures: [] }
      if (label.startsWith('fix:')) return fixed({ addressed: ['x'], commits: ['c'], touchedFiles: ['src/a.ts'] })
      return undefined
    },
  })
  const CMD = 'converge-base-check --root /tmp/fake-worktree --base origin/dev'
  const carries = (c) => c.prompt.includes(CMD)
  const fixers = calls.filter((c) => c.label.startsWith('fix:'))
  const gates = calls.filter((c) => c.label.startsWith('gate:'))
  const readers = calls.filter((c) => !c.label.startsWith('fix:') && !c.label.startsWith('gate:'))
  check('the run finished ready', result.stop === 'ready', 'stop=' + result.stop)
  check('both a review and a gate fixer ran', fixers.some((c) => c.label.startsWith('fix:review:')) && fixers.some((c) => c.label.startsWith('fix:gate:')), fixers.map((c) => c.label).join())
  check('every fixer runs the check', fixers.length > 0 && fixers.every(carries), fixers.map((c) => c.label).join())
  check('every fixer is told never to rebase', fixers.every((c) => /Never rebase, merge\s+or resolve anything yourself/.test(c.prompt)))
  check('every gate runs the check before the gate', gates.length === 2 && gates.every((c) => carries(c) && c.prompt.indexOf(CMD) < c.prompt.indexOf('Run exactly this command')))
  check('no finder, judge, verdict or triage carries it', readers.length > 0 && !readers.some(carries), readers.filter(carries).map((c) => c.label).join())

  // Every reader and fixer is told to batch its tool calls, since each turn rereads the whole
  // context. Triage and classification have specific opening reads instead of general advice.
  let verdicts = 0
  let fixes = 0
  const std = await run({
    args: BASE_ARGS,
    answer: (label) => {
      if (label === 'triage') return { trivial: false, subtle: true, why: 'w', nature: 'n' }
      if (label === 'scan:all:opus') return { findings: fixes === 0 ? [finding()] : [] }
      if (label.startsWith('scan:')) return { findings: [] }
      if (label === 'judge') return { verdicts: [{ index: 1, refuted: false, reason: 'real' }] }
      if (label.startsWith('verdict:'))
        return ++verdicts === 1 ? { ...READY_VERDICT, verdict: 'ADDRESS_FIRST', summary: 's', blockers: ['[critical] b'] } : READY_VERDICT
      if (label.startsWith('gate:'))
        return verdicts === 2 ? { passed: false, environment: false, summary: 'a test failed', failures: ['T'] } : GREEN
      if (label.startsWith('fix:')) return ++fixes && fixed({ addressed: ['x'], commits: ['c'], touchedFiles: ['src/a.ts'] })
      return undefined
    },
  })
  const deep = await run({
    args: { ...BASE_ARGS, depth: 'deep', areas: ['spec'] },
    answer: (label) => {
      if (label.startsWith('scan:')) return { findings: label.includes('correctness') ? [] : [finding({ severity: 'warning', category: 'spec' })] }
      if (label.startsWith('verify:')) return { verdicts: [{ index: 1, refuted: true, reason: 'no' }] }
      if (label.startsWith('verdict:')) return READY_VERDICT
      if (label.startsWith('gate:')) return GREEN
      return undefined
    },
  })
  const BATCH = 'Batch your tool calls.'
  const all = [...std.calls, ...deep.calls]
  const kinds = ['scan:all:opus', 'scan:all:sonnet', 'scan:critical', 'judge', 'verify:', 'verdict:', 'fix:review:', 'fix:verdict:', 'fix:gate:']
  for (const k of kinds) {
    const got = all.filter((c) => c.label.startsWith(k))
    check('every ' + k + ' prompt says to batch tool calls', got.length > 0 && got.every((c) => c.prompt.includes(BATCH)), k + ' x' + got.length)
  }
  for (const label of ['triage', 'classify', 'verdict:1']) {
    const prompt = all.find((c) => c.label === label)?.prompt || ''
    check(label + ' shares the stamp turn with independent reads', prompt.includes('pullman stamp') && prompt.includes('same turn') && prompt.includes('independent reads'))
  }
  const readersWithRubrics = all.filter((c) => c.label.startsWith('scan:') || c.label.startsWith('verdict:'))
  check('finders and verdict read their rubrics together first', readersWithRubrics.every((c) => c.prompt.includes('rubrics FIRST, together')))
  const quiet = all.filter((c) => c.label.startsWith('gate:') || c.label === 'triage' || c.label === 'classify')
  check('no gate, triage or classifier gets general batching advice', quiet.length > 0 && !quiet.some((c) => c.prompt.includes(BATCH)), quiet.filter((c) => c.prompt.includes(BATCH)).map((c) => c.label).join())
  check('it appears once per prompt', all.every((c) => c.prompt.split(BATCH).length <= 2))
}

console.log('\n61. A conflict outranks a fixer question, since the rebase rewrites what it asks about')
{
  const { result } = await run({
    args: BASE_ARGS,
    answer: (label) => {
      if (label === 'triage') return { trivial: false, subtle: true, why: 'w', nature: 'n' }
      if (label === 'scan:all:opus') return { findings: [finding()] }
      if (label.startsWith('scan:')) return { findings: [] }
      if (label === 'judge') return { verdicts: [{ index: 1, refuted: false, reason: 'real' }] }
      if (label.startsWith('fix:review:'))
        return fixed({
          needsInput: [{ title: 'q', finding: 'a defect', question: 'which?', why: 'w', options: [{ label: 'A', consequence: 'c' }] }],
          baseConflict: true,
          conflictFiles: ['src/a.ts'],
        })
      return undefined
    },
  })
  check('stopped base-conflict, not needs-input', result.stop === 'base-conflict', 'stop=' + result.stop)
  check('the question is still reported', result.needsInput.length === 1 && /Questions: 1/.test(result.summaryBlock))
}

// ---------------------------------------------------------------------------
// A broken trunk. Cases 62 to 65 pin that a failure the base branch owns stops the run with no fixer
// and no re-gate, and that a repository without a trunk-red script is asked nothing about it.
// ---------------------------------------------------------------------------

const TRUNK_ARGS = { ...BASE_ARGS, ownerPid: 4242, trunkRed: { script: 'scripts/trunk red.py', root: '/tmp/main', exit: 73 } }
const TRUNK_CMD = "python3 '/tmp/main/scripts/trunk red.py' --repo /tmp/main"
const gateSays = (first, args = TRUNK_ARGS) => {
  let gates = 0
  return run({
    args,
    answer: (label) => {
      if (label.startsWith('gate:')) return ++gates === 1 ? first : GREEN
      if (label.startsWith('fix:gate:')) return fixed({ addressed: ['a.test'], commits: ['c'], touchedFiles: ['src/a.ts'] })
      return cleanReview(label)
    },
  })
}

console.log('\n62. A gate failure the trunk owns stops base-broken with its claims, and no fixer runs')
{
  // `environment` too, since a re-gate would meet the same broken trunk.
  const red = { passed: false, environment: true, trunkRed: true, devRedClaims: ['unit-footprint', 'lint-style'], summary: 'FootprintTest fails', failures: ['FootprintTest'] }
  const { result, labels } = await gateSays(red)
  check('stopped base-broken', result.stop === 'base-broken', 'stop=' + result.stop)
  check('no fixer ran and the gate ran once', !labels.some((l) => l.startsWith('fix:')) && labels.filter((l) => l.startsWith('gate:')).length === 1, labels.join())
  check('pending names the claims as the run record reads them', /^claimed as unit-footprint, lint-style: /.test(result.pending[0]), String(result.pending))
  check('and so does the gate', result.gate.devRedClaims.join() === 'unit-footprint,lint-style')
  check('the summary waits and claims nothing ready', /CONVERGE: WAITING/.test(result.summaryBlock) && /Gate: +BASE BROKEN/.test(result.summaryBlock) && !/merge-ready/.test(result.summaryBlock), result.summaryBlock)
  check('nothing is put to the user', result.needsInput.length === 0)

  const unnamed = await gateSays({ ...red, devRedClaims: [] })
  check('a breakage without a claim stops too', unnamed.result.stop === 'base-broken' && !/claimed as/.test(unnamed.result.pending[0]), String(unnamed.result.pending))
}

console.log('\n63. A stepped gate held back by the trunk stops the same way')
{
  const { result, labels } = await run({
    args: { ...TRUNK_ARGS, gateSteps: STEPS },
    answer: steppedAnswer(WAITS_GREEN, {
      'gate:verdict:*': { passed: false, trunkRed: true, devRedClaims: ['app-compile'], summary: 'exit 73', failures: [] },
    }),
  })
  check('stopped base-broken after one verdict step', result.stop === 'base-broken' && labels.filter((l) => l.startsWith('gate:verdict:')).length === 1, labels.join())
}

console.log("\n64. The branch's own failure still goes to the fixer, which leaves the claimed ones alone")
{
  const mixed = { passed: false, trunkRed: false, devRedClaims: ['lint-style'], summary: 'OrderTest fails, lint is claimed', failures: ['OrderTest.keepsOrder'] }
  const { result, calls } = await gateSays(mixed)
  const gate = promptOf(calls, 'gate:1')
  const fixer = promptOf(calls, 'fix:gate:1')
  check('the gate lists the claims through the script', gate.includes(TRUNK_CMD + ' list --json'), gate.slice(-3000))
  check('and knows the exit code of a gate the trunk held back', /leaves with exit 73/.test(gate))
  check('and claims a new breakage as this session, never fixing it', /process 4242 as the owner/.test(gate) && /never confirm, take over, release, fix or resolve/.test(gate))
  check('the fixer got the failure and the claims', fixer.includes('OrderTest.keepsOrder') && fixer.includes(TRUNK_CMD + ' list --json'))
  check('the run finished ready', result.stop === 'ready', 'stop=' + result.stop)
  const others = calls.filter((c) => !/^(gate|fix:gate):/.test(c.label) && c.prompt.includes(TRUNK_CMD))
  check('no other agent is told of the claims', others.length === 0, others.map((c) => c.label).join())
}

console.log('\n65. Without a trunk-red script nothing asks about the trunk')
{
  const { calls } = await gateSays({ passed: false, summary: 'a test failed', failures: ['a.test'] }, BASE_ARGS)
  const asked = calls.filter((c) => /trunkRed|THIRD question/.test(c.prompt + JSON.stringify(c.opts.schema)))
  check('no prompt and no schema names it', asked.length === 0, asked.map((c) => c.label).join())
  check('no verdict is asked about a full tier', !/fullGate/.test(JSON.stringify(calls.map((c) => [c.prompt, c.opts.schema]))))
}

console.log('\n70. Every fixer pushes its own commits and waits on the verdict, and no reader pushes')
{
  let gateRound = 0
  let opusReads = 0
  let fixes = 0
  const { result, calls } = await run({
    args: BASE_ARGS,
    answer: (label) => {
      if (label === 'triage') return { trivial: false, subtle: true, why: 'w', nature: 'n' }
      if (label === 'scan:all:opus') return { findings: ++opusReads === 1 ? [finding()] : [] }
      if (label.startsWith('scan:')) return { findings: [] }
      if (label === 'judge') return { verdicts: [{ index: 1, refuted: false, reason: 'real' }] }
      if (label.startsWith('verdict:')) return READY_VERDICT
      if (label.startsWith('gate:'))
        return ++gateRound === 1
          ? { passed: false, environment: false, summary: 'a test failed', failures: ['T'] }
          : { passed: true, summary: 'green', failures: [] }
      // The first fix lands, the second is refused by the remote.
      if (label.startsWith('fix:'))
        return ++fixes === 1
          ? fixed({ addressed: ['x'], commits: ['c1'], touchedFiles: ['src/a.ts'], pushed: true })
          : fixed({ addressed: ['T'], commits: ['c2'], touchedFiles: ['src/a.ts'], pushed: false, pushNote: 'rejected: fetch first' })
      return undefined
    },
  })
  const PUSH = 'git -C /tmp/fake-worktree push origin HEAD'
  const fixers = calls.filter((c) => c.label.startsWith('fix:'))
  const others = calls.filter((c) => !c.label.startsWith('fix:'))
  check('two fixers ran', fixers.length === 2, fixers.map((c) => c.label).join())
  check('every fixer pushes, then checks the base', fixers.every((c) => {
    const p = c.prompt.indexOf(PUSH), b = c.prompt.indexOf('converge-base-check')
    return p >= 0 && p < b
  }))
  check('no fixer is told never to push', !fixers.some((c) => /DO NOT push\. /.test(c.prompt)))
  check('a push is never forced', !fixers.some((c) => /push origin[^\n]*--force/.test(c.prompt)))
  check('no other agent pushes', others.length > 0 && !others.some((c) => c.prompt.includes('push origin')), others.filter((c) => c.prompt.includes('push origin')).map((c) => c.label).join())
  check('a refused push does not stop the run', result.stop === 'ready', 'stop=' + result.stop)
  check('and is named in the history with its reason', result.history.some((h) => /not pushed \(rejected: fetch first\)/.test(h)), JSON.stringify(result.history))
  check('a landed push is not', result.history.filter((h) => /not pushed/.test(h)).length === 1, JSON.stringify(result.history))
}

console.log('\n70a. With push: ready, fixers only commit and the run pushes nothing')
{
  let gateRound = 0
  let opusReads = 0
  const { result, calls } = await run({
    args: { ...BASE_ARGS, push: 'ready' },
    answer: (label) => {
      if (label === 'triage') return { trivial: false, subtle: true, why: 'w', nature: 'n' }
      if (label === 'scan:all:opus') return { findings: ++opusReads === 1 ? [finding()] : [] }
      if (label.startsWith('scan:')) return { findings: [] }
      if (label === 'judge') return { verdicts: [{ index: 1, refuted: false, reason: 'real' }] }
      if (label.startsWith('verdict:')) return READY_VERDICT
      if (label.startsWith('gate:'))
        return ++gateRound === 1
          ? { passed: false, environment: false, summary: 'a test failed', failures: ['T'] }
          : { passed: true, summary: 'green', failures: [] }
      if (label.startsWith('fix:')) return fixed({ addressed: ['x'], commits: ['c1'], touchedFiles: ['src/a.ts'] })
      return undefined
    },
  })
  const fixers = calls.filter((c) => c.label.startsWith('fix:'))
  check('two fixers ran', fixers.length === 2, fixers.map((c) => c.label).join())
  check('no agent pushes', !calls.some((c) => c.prompt.includes('git -C /tmp/fake-worktree push origin HEAD')), calls.filter((c) => c.prompt.includes('git -C /tmp/fake-worktree push origin HEAD')).map((c) => c.label).join())
  check('every fixer is told the run pushes once it is ready, then checks the base', fixers.every((c) => {
    const p = c.prompt.indexOf('do not push'), b = c.prompt.indexOf('converge-base-check')
    return p >= 0 && p < b && /pushes once, after a READY verdict and a passing gate/.test(c.prompt)
  }))
  check('finished ready', result.stop === 'ready', 'stop=' + result.stop)
  check('an unpushed fix is not reported as a refused push', !result.history.some((h) => /not pushed/.test(h)), JSON.stringify(result.history))
}

console.log('\n71. A READY verdict is saved at the gate, and a run handed one starts at the gate')
{
  const RECORD = 'converge-ready record --root /tmp/fake-worktree --base origin/dev'
  const fresh = await run({
    args: BASE_ARGS,
    answer: (label) => cleanReview(label) || (label.startsWith('gate:') ? { passed: true, summary: 'green', failures: [] } : undefined),
  })
  const gatePrompt = fresh.calls.find((c) => c.label.startsWith('gate:')).prompt
  check('a fresh READY verdict is saved by the gate agent', gatePrompt.includes(RECORD) && gatePrompt.includes(JSON.stringify(READY_VERDICT)))
  check('no reader saves it', !fresh.calls.some((c) => !c.label.startsWith('gate:') && c.prompt.includes('converge-ready')))
  check('a fresh run is not marked reused', fresh.result.reusedVerdict === false)

  const stepped = await run({
    args: STEP_ARGS,
    answer: (label) => {
      if (label.startsWith('gate:start')) return { passed: true, summary: 'started', failures: [] }
      if (label.startsWith('gate:wait')) return WAITS_GREEN[0]
      if (label.startsWith('gate:verdict')) return { passed: true, summary: 'green', failures: [] }
      return cleanReview(label)
    },
  })
  const startPrompt = stepped.calls.find((c) => c.label.startsWith('gate:start')).prompt
  check('the stepped gate saves it at its start', startPrompt.includes(RECORD))

  let gateCalls = 0
  const reused = await run({
    args: { ...BASE_ARGS, depth: undefined, priorVerdict: { ...READY_VERDICT, baseMoved: false } },
    answer: (label) => {
      if (label.startsWith('gate:')) {
        gateCalls++
        return { passed: true, summary: 'green', failures: [] }
      }
      return undefined
    },
  })
  check('a reused verdict on an unchanged tree goes straight to the gate', reused.labels[0] === 'gate:1', reused.labels.join(','))
  check('with no triage, review or verdict agent', !reused.labels.some((l) => l === 'triage' || l.startsWith('scan:') || l === 'judge' || l.startsWith('verdict:')), reused.labels.join(','))
  check('and finishes ready on a green gate', reused.result.stop === 'ready' && gateCalls === 1, 'stop=' + reused.result.stop)
  check('for the commit that verdict covered', reused.result.source.head === READY_VERDICT.head, reused.result.source.head)
  check('without saving the verdict again', !reused.calls[0].prompt.includes('converge-ready'))
  check('and says it was reused', reused.result.reusedVerdict === true && /reused from an earlier run/.test(reused.result.summaryBlock))
  check('the ready report still carries the verdict text', /## What to test\n\ny/.test(reused.result.readyReport || ''))

  gateCalls = 0
  const failed = await run({
    args: { ...BASE_ARGS, priorVerdict: { ...READY_VERDICT, baseMoved: false } },
    answer: (label) => {
      if (label.startsWith('gate:')) {
        gateCalls++
        return gateCalls === 1
          ? { passed: false, summary: 'a real test failed', failures: ['AssertionError'] }
          : { passed: true, summary: 'green', failures: [] }
      }
      if (label.startsWith('fix:gate:'))
        return fixed({ addressed: ['fixed the test'], commits: ['abc123'], touchedFiles: ['src/a.ts'] })
      return cleanReview(label)
    },
  })
  const afterFix = failed.labels.slice(failed.labels.indexOf('fix:gate:1') + 1)
  check('a reused verdict whose gate finds a defect gets a full review after the fix', afterFix.some((l) => l.startsWith('scan:')) && afterFix.some((l) => l.startsWith('verdict:')), afterFix.join(','))
  check('and the new verdict is saved at the next gate', failed.calls.filter((c) => c.label.startsWith('gate:')).pop().prompt.includes(RECORD))
  check('and the run is no longer marked reused', failed.result.reusedVerdict === false)

  for (const [name, prior] of [
    ['a moved base', { ...READY_VERDICT, baseMoved: true }],
    ['a verdict that does not say whether the base moved', READY_VERDICT],
  ]) {
    const moved = await run({
      args: { ...BASE_ARGS, depth: undefined, priorVerdict: prior },
      answer: (label) => cleanReview(label) || (label.startsWith('gate:') ? { passed: true, summary: 'green', failures: [] } : undefined),
    })
    check(name + ' re-takes the verdict before the gate', moved.labels[0] === 'verdict:1' && moved.labels[1] === 'gate:1', moved.labels.join(','))
    check(name + ' skips triage and review', !moved.labels.some((l) => l === 'triage' || l.startsWith('scan:') || l === 'judge'), moved.labels.join(','))
    check(name + ' finishes ready and saves the new verdict', moved.result.stop === 'ready' && moved.calls.find((c) => c.label === 'gate:1').prompt.includes(RECORD), 'stop=' + moved.result.stop)
  }

  const refused = await run({
    args: { ...BASE_ARGS, depth: undefined, priorVerdict: { ...READY_VERDICT, baseMoved: true } },
    answer: (label) => {
      if (label === 'verdict:1') return { ...READY_VERDICT, verdict: 'ADDRESS_FIRST', blockers: ['the base change broke the call site'] }
      if (label.startsWith('fix:')) return fixed({ addressed: ['fixed the call site'], commits: ['abc123'], touchedFiles: ['src/a.ts'] })
      return cleanReview(label) || (label.startsWith('gate:') ? { passed: true, summary: 'green', failures: [] } : undefined)
    },
  })
  const afterRefusal = refused.labels.slice(refused.labels.indexOf('verdict:1') + 1)
  check('a re-taken verdict that refuses sends its blockers to a fixer, then a full review', afterRefusal[0].startsWith('fix:') && afterRefusal.some((l) => l.startsWith('scan:')), refused.labels.join(','))

  for (const [name, prior] of [
    ['an ADDRESS_FIRST verdict', { ...READY_VERDICT, verdict: 'ADDRESS_FIRST' }],
    ['a verdict missing its test notes', { ...READY_VERDICT, whatToTest: '' }],
    ['a verdict that names no commit', { ...READY_VERDICT, head: undefined }],
  ]) {
    const ignored = await run({
      args: { ...BASE_ARGS, depth: undefined, priorVerdict: prior },
      answer: (label) => cleanReview(label) || (label.startsWith('gate:') ? { passed: true, summary: 'green', failures: [] } : undefined),
    })
    check(name + ' is ignored and the run reviews', ignored.labels[0] === 'triage' && ignored.labels.some((l) => l.startsWith('scan:')), ignored.labels.join(','))
  }
}

console.log('\n72. A verdict asking for the full tier starts the gate with the opt-in, and only then')
{
  const FULL_STEPS = { ...STEPS, full_opt_in: 'GATE_FULL' }
  const startOf = (calls) => promptOf(calls, 'gate:start:1')
  const askingFull = (fullGate) => {
    const steps = steppedAnswer(WAITS_GREEN)
    return (label, prompt, calls) => (label.startsWith('verdict:') ? { ...READY_VERDICT, fullGate } : steps(label, prompt, calls))
  }
  const verdictOf = (calls) => calls.find((c) => c.label.startsWith('verdict:'))?.prompt || ''
  const asked = await run({
    args: { ...BASE_ARGS, gateSteps: FULL_STEPS },
    answer: askingFull("reworks the\napp's sign-in flow"),
  })
  check('the start carries the quoted reason', startOf(asked.calls).includes("GATE_FULL='reworks the app'\\''s sign-in flow' bash scripts/gate.sh start"), startOf(asked.calls))
  check('the verdict was told it may ask', /Set `fullGate` to a one-line reason/.test(verdictOf(asked.calls)))
  const quiet = await run({ args: { ...BASE_ARGS, gateSteps: FULL_STEPS }, answer: steppedAnswer(WAITS_GREEN) })
  check('no reason leaves the start untouched', !startOf(quiet.calls).includes('GATE_FULL'), startOf(quiet.calls))
  const plain = await run({
    args: STEP_ARGS,
    answer: askingFull('x'),
  })
  check('a gate with no full tier ignores the reason', !startOf(plain.calls).includes('GATE_FULL'), startOf(plain.calls))
  check('and its verdict prompt says nothing of it', !/fullGate/.test(verdictOf(plain.calls)))
}

// ---------------------------------------------------------------------------
// Review by a bot on GitHub
// ---------------------------------------------------------------------------

const BOT_ARGS = {
  ...BASE_ARGS,
  gate: 'ci',
  depth: undefined,
  reviewBot: { repo: 'o/r', pr: 7, login: 'manki-review', check: 'Manki', also: ['coderabbitai'], ci_skip: ['PR Hygiene'], request: '/manki review' },
}
const THREAD_BOT = { key: 'thread:T1', source: 'bot', author: 'manki-review', kind: 'thread' }
const THREAD_ALSO = { key: 'thread:T2', source: 'also', author: 'coderabbitai', kind: 'thread' }
const THREAD_THIRD = { key: 'thread:T3', source: 'bot', author: 'manki-review', kind: 'thread' }
const REVIEW_MAINT = { key: 'review:99', source: 'maintainer', author: 'zoco', kind: 'review' }

// Each label answered by `table`, the bot wait by the next entry of `waits`.
const botAnswer = (waits, table) => {
  let w = 0
  return (label, prompt, calls) => {
    if (label.startsWith('bot:wait:')) return waits[Math.min(w++, waits.length - 1)]
    const hit = Object.keys(table).find((k) => label.startsWith(k))
    return hit === undefined ? undefined : typeof table[hit] === 'function' ? table[hit](prompt, calls) : table[hit]
  }
}
const promptAt = (calls, label) => (calls.find((c) => c.label === label) || {}).prompt || ''

console.log('\n73. An approving bot skips every local reviewer, and CI is the gate')
{
  const { result, labels, calls } = await run({
    args: BOT_ARGS,
    answer: botAnswer([{ state: 'approved', head: 'abcdef1234', draft: false, items: [] }], { 'gate:': GREEN }),
  })
  check('finished ready', result.stop === 'ready', 'stop=' + result.stop)
  check('ran only the wait and the gate', labels.join(',') === 'bot:wait:1,gate:1', labels.join(','))
  check('the first wait carries the opening stamp', /--phase review --cycle 1/.test(promptAt(calls, 'bot:wait:1')))
  check('the wait reads the head with the bot named', /converge-bot-review --repo o\/r --pr 7 --bot manki-review --check 'Manki' --also coderabbitai --root \/tmp\/fake-worktree --wait 270/.test(promptAt(calls, 'bot:wait:1')))
  check('the wait is one foreground Bash call', promptAt(calls, 'bot:wait:1').includes('Run this in ONE Bash call, in the foreground (do NOT use `run_in_background`), with `timeout: 600000`:'))
  check('the gate is CI less the bot and the skipped checks', /converge-ci --repo o\/r --pr 7 --root \/tmp\/fake-worktree --skip 'Manki' --skip 'PR Hygiene'/.test(promptAt(calls, 'gate:1')))
  check('the verdict is the approval', /manki-review approved abcdef123/.test(result.summaryBlock), result.summaryBlock)
  check('no body report, since no verdict agent wrote one', result.readyReport === null)
  check('the CI gate is returned as ci for the closing stamp', result.gateKind === 'ci', 'gateKind=' + result.gateKind)
  check('and no prompt names it, since prompts key the resume cache', !calls.some((c) => /--gate-kind|gateKind/.test(c.prompt)))
}

{
  const { labels, result } = await run({
    args: { ...BOT_ARGS, depth: 'deep' },
    answer: botAnswer([{ state: 'approved', head: 'abcdef1234', draft: false, items: [] }], { 'gate:': GREEN }),
  })
  check('bot review ignores local depth even at deep', labels.join() === 'bot:wait:1,gate:1' && result.stop === 'ready', labels.join())
}

{
  const { calls } = await run({
    args: { ...BOT_ARGS, hostStamps: true, hostModel: 'Codex' },
    answer: botAnswer([{ state: 'approved', head: 'abcdef1234', draft: false, items: [] }], { 'gate:': GREEN }),
  })
  const p = promptAt(calls, 'bot:wait:1')
  const named = [...claudeOnly, 'Bash call'].filter((tool) => p.includes(tool))
  check('hosted bot wait: names no Claude-only tool', p !== '' && named.length === 0, named.join(', '))
  check('hosted bot wait: sets no Bash timeout', !/timeout:? 600000/.test(p))
  check('hosted bot wait: waits on the command it started', p.includes('go on waiting for the command it started. Never start it a second time while it runs'))
  check('hosted bot wait: still repeats a finished command', /Run the identical command\s+again, up to \d+ calls/.test(p) && p.includes('Run it again, and after three failures in a row'))
  check('hosted bot wait: carries no pass or fail rule', !p.includes('anything else is a failure'))
}

console.log('\n74. A bot run fixes and replies to bot items, and asks before touching a maintainer review')
{
  const { result, calls } = await run({
    args: BOT_ARGS,
    answer: botAnswer([{ state: 'changes', head: 'abc', draft: false, items: [THREAD_BOT, THREAD_ALSO, REVIEW_MAINT] }], {
      'bot:judge:': {
        items: [
          { key: 'thread:T1', verdict: 'fix', summary: 'requeue on a failed write', rationale: 'real', severity: 'critical', file: 'src/a.rs', line: 3 },
          { key: 'thread:T2', verdict: 'reject', summary: 'add a lock', rationale: 'already locked', reply: 'The map is behind `state` already.' },
          { key: 'review:99', verdict: 'fix', summary: 'remember only the last peer', rationale: 'a design choice the branch argued against' },
        ],
      },
      'fix:review:': fixed({ addressed: ['manki-review thread T1'], commits: ['c1'], touchedFiles: ['src/a.rs'], pushed: true }),
    }),
  })
  const fix = promptAt(calls, 'fix:review:1')
  check('stopped for the maintainer question', result.stop === 'needs-input', 'stop=' + result.stop)
  check('the judge saw every item with its source', /thread:T1 \(bot, manki-review, thread\)[\s\S]*review:99 \(maintainer, zoco, review\)/.test(promptAt(calls, 'bot:judge:1')))
  check('the fixer got the bot item with its thread', /manki-review thread T1[\s\S]*Thread: T1 \(bot\)/.test(fix), fix)
  check('the fixer did not get the maintainer item', !/zoco/.test(fix))
  check('the fixer posts the reject reply after its push', /thread T2: "The map is behind `state` already\."/.test(fix) && fix.indexOf('push origin HEAD') < fix.indexOf('thread T2'))
  check('the fixer never resolves', /Never resolve a thread/.test(fix))
  const q = result.needsInput.find((n) => n.finding === 'zoco review 99')
  check('the maintainer review became a question keyed on its id', !!q, JSON.stringify(result.needsInput))
  check('with fix, answer and leave options', q && q.options.map((o) => o.label).join('|') === 'Fix it|Answer in the thread|Leave it')
}

for (const order of [['fix', 'reject'], ['reject', 'fix'], ['ask', 'fix'], ['fix', 'ask']]) {
  const { result, labels } = await run({
    args: BOT_ARGS,
    answer: botAnswer(
      [
        { state: 'changes', head: 'abc', draft: false, items: [THREAD_BOT] },
        { state: 'approved', head: 'abd', draft: false, items: [] },
      ],
      {
        'bot:judge:': { items: order.map((verdict) => ({ key: 'thread:T1', verdict, summary: 's', rationale: 'r', reply: 'no' })) },
        'fix:review:': fixed({ addressed: ['manki-review thread T1'], commits: ['c1'], touchedFiles: ['src/a.rs'], pushed: true }),
        'gate:': GREEN,
      }
    ),
  })
  const said = 'one key judged ' + order.join(', then ')
  if (order.includes('ask')) check(said + ' asks', result.stop === 'needs-input' && !labels.includes('fix:review:1'), result.stop + ' ' + labels)
  else check(said + ' is fixed', labels.includes('fix:review:1'), labels.join())
}

console.log('\n75. An answered maintainer question goes to the fixer, and its review left open is owed a reply, not a repeat')
{
  const { result, calls } = await run({
    args: { ...BOT_ARGS, decisions: { 'zoco review 99': 'Leave it' } },
    answer: botAnswer(
      [
        { state: 'approved', head: 'abc', draft: false, items: [REVIEW_MAINT] },
        { state: 'approved', head: 'abd', draft: false, items: [] },
      ],
      {
        'bot:judge:': { items: [{ key: 'review:99', verdict: 'ask', summary: 'remember only the last peer', rationale: 'r' }] },
        'fix:review:': fixed({ skipped: [{ title: 'zoco review 99', reason: 'left, as decided' }] }),
        'gate:': GREEN,
      }
    ),
  })
  check('the decision reached the fixer', /zoco review 99 => Leave it/.test(promptAt(calls, 'fix:review:1')))
  check('and counts as applied', result.decisionsApplied.includes('zoco review 99'), JSON.stringify(result.decisionsApplied))
  check('finished ready', result.stop === 'ready', 'stop=' + result.stop)
  check('the fixer is told where an answer to a review goes', /list it in `skipped` with that answer/.test(promptAt(calls, 'fix:review:1')))

  // The review stays open on GitHub after the fixer applied the decision, since nobody answered it there.
  const keptOpen = (second) =>
    run({
      args: { ...BOT_ARGS, decisions: { 'zoco review 99': 'Keep the design and explain' } },
      answer: botAnswer([{ state: 'changes', head: 'abc', draft: false, items: [REVIEW_MAINT] }, second], {
        'bot:judge:': { items: [{ key: 'review:99', verdict: 'ask', summary: 'simplify the design', rationale: 'r' }] },
        'fix:review:': fixed({ skipped: [{ title: 'zoco review 99', reason: 'Each piece covers a case the simpler shape drops.' }] }),
        'gate:': GREEN,
      }),
    })
  const held = await keptOpen({ state: 'held', head: 'abc', draft: false, items: [REVIEW_MAINT] })
  check('a decided review still open is not a repeat', held.result.stop === 'bot-held', 'stop=' + held.result.stop)
  check('and is not judged again', held.labels.join(',') === 'bot:wait:1,bot:judge:1,fix:review:1,bot:wait:2', held.labels.join(','))
  check(
    'the reply it is owed is outstanding, with the fixer draft',
    held.result.pending.some((p) => /^answer zoco review 99 on GitHub.*drafted: Each piece covers/.test(p)),
    JSON.stringify(held.result.pending)
  )
  const approved = await keptOpen({ state: 'approved', head: 'abc', draft: false, items: [REVIEW_MAINT] })
  check('an approving bot still finishes ready', approved.result.stop === 'ready', 'stop=' + approved.result.stop)
  check('with the owed reply outstanding', /Outstanding:[\s\S]*answer zoco review 99/.test(approved.result.summaryBlock), approved.result.summaryBlock)
}

console.log('\n76. A draft the bot never started on, with nothing open, stops at once when nothing says how to ask')
{
  const { result, labels } = await run({
    args: { ...BOT_ARGS, reviewBot: { ...BOT_ARGS.reviewBot, request: undefined } },
    answer: botAnswer([{ state: 'missing', head: 'abc', draft: true, items: [] }], {}),
  })
  check('stopped bot-silent', result.stop === 'bot-silent', 'stop=' + result.stop)
  check('nothing ran but the wait', labels.join(',') === 'bot:wait:1', labels.join(','))
  check('says the pull request is a draft', /draft/.test(result.pending[0]), result.pending[0])
}

console.log('\n76b. A head the bot has not reviewed is asked for once, then waited on')
{
  const { result, labels, calls } = await run({
    args: BOT_ARGS,
    answer: botAnswer(
      [
        { state: 'missing', head: 'abc', draft: true, items: [] },
        { state: 'approved', head: 'abc', draft: true, items: [] },
      ],
      { 'bot:request:': fixed({ addressed: ['/manki review'] }), 'gate:': GREEN }
    ),
  })
  check('finished ready', result.stop === 'ready', 'stop=' + result.stop)
  check('asked, then waited again', labels.join(',') === 'bot:wait:1,bot:request:1,bot:wait:1:requested,gate:1', labels.join(','))
  check('the request posts the configured comment', /gh pr comment 7 --repo o\/r --body '\/manki review'/.test(promptAt(calls, 'bot:request:1')))
  check('the second wait waits through a missing check', /--wait 270 --requested/.test(promptAt(calls, 'bot:wait:1:requested')))
  const silent = await run({
    args: BOT_ARGS,
    answer: botAnswer([{ state: 'absent', head: 'abc', draft: false, items: [] }], { 'bot:request:': fixed({ addressed: ['x'] }) }),
  })
  check('a bot that still does not review stops, naming the request', silent.result.stop === 'bot-silent' && /even after \/manki review/.test(silent.result.pending[0]), silent.result.pending[0])
}

console.log('\n77. A bot holding its approval with only rejects left replies, then stops held')
{
  const { result, labels, calls } = await run({
    args: BOT_ARGS,
    answer: botAnswer([{ state: 'held', head: 'abc', draft: false, items: [THREAD_BOT] }], {
      'bot:judge:': { items: [{ key: 'thread:T1', verdict: 'reject', summary: 's', rationale: 'r', reply: 'Covered by `x`.' }] },
      'bot:reply:': fixed({ addressed: ['manki-review thread T1'] }),
    }),
  })
  check('stopped bot-held', result.stop === 'bot-held', 'stop=' + result.stop)
  check('posted the reply without a fixer', labels.includes('bot:reply:1') && !labels.some((l) => l.startsWith('fix:')), labels.join(','))
  check('the reply agent got the text', /thread T1: "Covered by `x`\."/.test(promptAt(calls, 'bot:reply:1')))
  check('no gate on a held review', !labels.some((l) => l.startsWith('gate:')))
}

console.log('\n78. A held review on a draft with nothing open is clean')
{
  const { result } = await run({
    args: BOT_ARGS,
    answer: botAnswer([{ state: 'held', head: 'abc', draft: true, items: [] }], { 'gate:': GREEN }),
  })
  check('finished ready', result.stop === 'ready', 'stop=' + result.stop)
  check('says the draft is the only hold', /only because the pull request is a draft/.test(result.summaryBlock))
}

console.log('\n79. After a fix the run waits for the new review, and a thread back after a fix stops it')
{
  const { result, labels, calls } = await run({
    args: BOT_ARGS,
    answer: botAnswer(
      [
        { state: 'changes', head: 'a1', draft: false, items: [THREAD_BOT] },
        { state: 'changes', head: 'a2', draft: false, items: [THREAD_BOT] },
      ],
      {
        'bot:judge:': { items: [{ key: 'thread:T1', verdict: 'fix', summary: 's', rationale: 'r', file: 'src/a.rs' }] },
        'fix:review:': fixed({ addressed: ['x'], commits: ['c1'], touchedFiles: ['src/a.rs'], pushed: true }),
      }
    ),
  })
  check('waited again after the fix', labels.includes('bot:wait:2'), labels.join(','))
  check('only the first wait stamps', !/--phase review/.test(promptAt(calls, 'bot:wait:2')))
  check('stopped not-converging', result.stop === 'not-converging', 'stop=' + result.stop)
  check('the first judge is told of no earlier fix', !/already acted on these/.test(promptAt(calls, 'bot:judge:1')))
  check('the second is told which thread came back', /already acted on these, and each is open again: thread:T1\./.test(promptAt(calls, 'bot:judge:2')))
}

console.log('\n79b. A new case raised in a thread already fixed is fixed too, and the same complaint still stops')
{
  const item = (key, summary, newCase) => ({ key, verdict: 'fix', summary, rationale: 'r', file: 'src/a.rs', ...(newCase === undefined ? {} : { newCase }) })
  const thrice = (second, last, others = []) => {
    let n = 0
    return run({
      args: BOT_ARGS,
      answer: botAnswer(
        [
          { state: 'changes', head: 'a1', draft: false, items: [THREAD_BOT] },
          { state: 'approved', head: 'a2', draft: false, items: [THREAD_BOT, THREAD_ALSO, ...others] },
          last,
        ],
        {
          'bot:judge:': () => ({ items: n++ ? second : [item('thread:T1', 'tab then pop-out')] }),
          'fix:review:': fixed({ addressed: ['x'], commits: ['c1'], touchedFiles: ['src/a.rs'], pushed: true }),
          'gate:': GREEN,
        }
      ),
    })
  }
  const done = { state: 'approved', head: 'a3', draft: false, items: [] }
  const fresh = await thrice([item('thread:T1', 'pop-out then tab', true), item('thread:T2', 'wrong comment')], done)
  check('finished ready', fresh.result.stop === 'ready', 'stop=' + fresh.result.stop)
  check('the second fixer got the new case', /pop-out then tab/.test(promptAt(fresh.calls, 'fix:review:2')))
  const same = await thrice(
    [
      { key: 'review:99', verdict: 'ask', summary: 'simplify the design', rationale: 'r' },
      { key: 'thread:T3', verdict: 'reject', summary: 'add a lock', rationale: 'r', reply: 'Already locked.' },
      item('thread:T2', 'wrong comment'),
      item('thread:T1', 'still broken', false),
    ],
    done,
    [REVIEW_MAINT, THREAD_THIRD]
  )
  check('the same complaint stops not-converging', same.result.stop === 'not-converging', 'stop=' + same.result.stop)
  check(
    'and every open item is outstanding, the repeat first',
    [/still broken/, /wrong comment/, /^zoco review 99 — simplify the design/, /^manki-review thread T3 — .*not posted: Already locked/].every((want, i) => want.test(same.result.pending[i])) &&
      same.result.pending.length === 4,
    JSON.stringify(same.result.pending)
  )
  check('with no question to resume with', same.result.needsInput.length === 0, JSON.stringify(same.result.needsInput))

  let n = 0
  const answered = await run({
    args: { ...BOT_ARGS, decisions: { 'manki-review thread T1': 'Use the lock' } },
    answer: botAnswer(
      [
        { state: 'changes', head: 'a1', draft: false, items: [THREAD_BOT] },
        { state: 'approved', head: 'a2', draft: false, items: [THREAD_BOT] },
        done,
      ],
      {
        'bot:judge:': () => ({ items: [n++ ? { ...item('thread:T1', 'wants the lock', false), verdict: 'ask' } : item('thread:T1', 'tab then pop-out')] }),
        'fix:review:': fixed({ addressed: ['x'], commits: ['c1'], touchedFiles: ['src/a.rs'], pushed: true }),
        'gate:': GREEN,
      }
    ),
  })
  check('the same complaint with an answer is fixed, not a repeat', answered.result.stop === 'ready', 'stop=' + answered.result.stop)
  check('and the second fixer gets the answer', /manki-review thread T1 => Use the lock/.test(promptAt(answered.calls, 'fix:review:2')))
}

console.log('\n79c. In a thread the user decided, only a new case is work, and it never reuses the earlier answer')
{
  const FIRST = 'manki-review thread T1'
  const SECOND = 'manki-review thread case 2 T1'
  const decidedThread = (second, decisions = {}) => {
    let n = 0
    return run({
      args: { ...BOT_ARGS, decisions: { [FIRST]: 'Keep the order', ...decisions } },
      answer: botAnswer(
        [
          { state: 'changes', head: 'a1', draft: false, items: [THREAD_BOT] },
          { state: 'approved', head: 'a2', draft: false, items: [THREAD_BOT] },
          { state: 'approved', head: 'a3', draft: false, items: [] },
        ],
        {
          'bot:judge:': () => ({ items: [{ key: 'thread:T1', rationale: 'r', ...(n++ ? second : { verdict: 'ask', summary: 'tab then pop-out' }) }] }),
          'fix:review:': fixed({ addressed: ['x'], commits: ['c1'], touchedFiles: ['src/a.rs'], pushed: true }),
          'gate:': GREEN,
        }
      ),
    })
  }
  const owed = (r) => (r.result.pending || []).some((p) => p.startsWith('answer '))

  const fresh = await decidedThread({ verdict: 'fix', summary: 'pop-out then tab', newCase: true })
  const secondFix = promptAt(fresh.calls, 'fix:review:2')
  check('a new case reaches the second fixer', secondFix.includes(SECOND) && /pop-out then tab/.test(secondFix), secondFix)
  check('without the answer to the earlier case', !/Keep the order/.test(secondFix))
  check('and is not also owed a reply', fresh.result.stop === 'ready' && !owed(fresh), 'stop=' + fresh.result.stop)

  const same = await decidedThread({ verdict: 'fix', summary: 'still wrong', newCase: false })
  check('the same complaint does not stop the run', same.result.stop === 'ready', 'stop=' + same.result.stop)
  check('reaches no second fixer', !same.labels.includes('fix:review:2'), same.labels.join())
  check('and stays owed a reply', owed(same), JSON.stringify(same.result.pending))
  check('the judge is told what the user decided', /already decided these[^\n]*\n- thread:T1: tab then pop-out/.test(promptAt(same.calls, 'bot:judge:2')))

  const asks = { verdict: 'ask', summary: 'pop-out then tab', newCase: true }
  const asked = await decidedThread(asks)
  check('a new case judged ask is a question of its own', asked.result.stop === 'needs-input' && asked.result.needsInput[0].finding === SECOND, asked.result.stop + ' ' + JSON.stringify(asked.result.needsInput))
  const answered = await decidedThread(asks, { [SECOND]: 'Swap them' })
  check('and its answer reaches the fixer on a resume', answered.result.stop === 'ready' && promptAt(answered.calls, 'fix:review:2').includes(SECOND + ' => Swap them'), 'stop=' + answered.result.stop)
}

console.log('\n80. A fix that was not pushed stops, since the bot cannot review it')
{
  const { result } = await run({
    args: BOT_ARGS,
    answer: botAnswer([{ state: 'changes', head: 'a1', draft: false, items: [THREAD_BOT] }], {
      'bot:judge:': { items: [{ key: 'thread:T1', verdict: 'fix', summary: 's', rationale: 'r' }] },
      'fix:review:': fixed({ addressed: ['x'], commits: ['c1'], touchedFiles: ['src/a.rs'], pushed: false, pushNote: 'hook refused' }),
    }),
  })
  check('stopped bot-silent', result.stop === 'bot-silent', 'stop=' + result.stop)
  check('names the push', /not pushed.*hook refused/.test(result.pending[0]), result.pending[0])
}

console.log('\n80a. A review-bot run pushes after each fix even with push: ready')
{
  const { result, calls } = await run({
    args: { ...BOT_ARGS, push: 'ready' },
    answer: botAnswer([{ state: 'changes', head: 'a1', draft: false, items: [THREAD_BOT] }], {
      'bot:judge:': { items: [{ key: 'thread:T1', verdict: 'fix', summary: 's', rationale: 'r' }] },
      'fix:review:': fixed({ addressed: ['x'], commits: ['c1'], touchedFiles: ['src/a.rs'], pushed: false, pushNote: 'hook refused' }),
    }),
  })
  check('the fixer pushes', ((calls.find((c) => c.label.startsWith('fix:review:')) || {}).prompt || '').includes('git -C /tmp/fake-worktree push origin HEAD'))
  check('and a refused push still stops bot-silent', result.stop === 'bot-silent', 'stop=' + result.stop)
}

console.log('\n81. A CI failure goes to the fixer, then the run waits for the bot again')
{
  let gates = 0
  const { result, labels } = await run({
    args: BOT_ARGS,
    answer: botAnswer([{ state: 'approved', head: 'a1', draft: false, items: [] }], {
      'gate:': () => (++gates === 1 ? { passed: false, summary: 'Ubuntu / spv failed', failures: ['test x'] } : GREEN),
      'fix:gate:': fixed({ addressed: ['test x'], commits: ['c1'], touchedFiles: ['src/a.rs'], pushed: true }),
    }),
  })
  check('finished ready', result.stop === 'ready', 'stop=' + result.stop)
  check('waited for the bot after the gate fix', labels.join(',') === 'bot:wait:1,gate:1,fix:gate:1,bot:wait:2,gate:2', labels.join(','))
}

console.log('\n82. A reviewBot missing a field refuses to start')
{
  let threw = null
  try {
    await run({ args: { ...BOT_ARGS, reviewBot: { repo: 'o/r', login: 'manki-review', check: 'Manki' } }, answer: () => undefined })
  } catch (e) {
    threw = e
  }
  check('threw on the missing pr', threw && /reviewBot needs repo, pr, login and check/.test(threw.message), String(threw))
}

// An earlier head's review, open when the run starts. A rebase or a new head answers none of it.
const REVIEW_BOT_EARLIER = { key: 'review:41', source: 'bot', author: 'manki-review', kind: 'review' }

console.log('\n83. Items open before the bot reviewed the head are fixed first, and the push asks for the review')
{
  const { result, labels, calls } = await run({
    args: BOT_ARGS,
    answer: botAnswer(
      [
        { state: 'waiting', head: 'b1', draft: true, items: [THREAD_BOT, REVIEW_BOT_EARLIER] },
        { state: 'held', head: 'b2', draft: true, items: [] },
      ],
      {
        'bot:judge:': {
          items: [
            { key: 'thread:T1', verdict: 'fix', summary: 'hedge with work queued', rationale: 'real', file: 'src/a.rs' },
            { key: 'review:41', verdict: 'reject', summary: 'the same warning', rationale: 'the thread carries it' },
          ],
        },
        'fix:review:': fixed({ addressed: ['manki-review thread T1'], commits: ['c1'], touchedFiles: ['src/a.rs'], pushed: true }),
        'gate:': GREEN,
      }
    ),
  })
  check('finished ready', result.stop === 'ready', 'stop=' + result.stop)
  check('judged and fixed before waiting again', labels.join(',') === 'bot:wait:1,bot:judge:1,fix:review:1,bot:wait:2,gate:2', labels.join(','))
  check('the first wait ends on an open item', /--wait 270 --open-items/.test(promptAt(calls, 'bot:wait:1')) && /`items` not empty/.test(promptAt(calls, 'bot:wait:1')))
  check('a later wait does not', !/--open-items|`items` not empty/.test(promptAt(calls, 'bot:wait:2')))
  check('the judge saw the earlier review', /review:41 \(bot, manki-review, review\)/.test(promptAt(calls, 'bot:judge:1')))
}

console.log('\n84. Open items on a head the bot skipped are judged before it is asked, and a later read is not')
{
  const { result, labels } = await run({
    args: BOT_ARGS,
    answer: botAnswer(
      [
        { state: 'missing', head: 'b1', draft: true, items: [THREAD_BOT] },
        { state: 'missing', head: 'b2', draft: true, items: [REVIEW_BOT_EARLIER] },
        { state: 'approved', head: 'b2', draft: true, items: [] },
      ],
      {
        'bot:judge:': { items: [{ key: 'thread:T1', verdict: 'fix', summary: 's', rationale: 'r', file: 'src/a.rs' }] },
        'fix:review:': fixed({ addressed: ['x'], commits: ['c1'], touchedFiles: ['src/a.rs'], pushed: true }),
        'bot:request:': fixed({ addressed: ['/manki review'] }),
        'gate:': GREEN,
      }
    ),
  })
  check('finished ready', result.stop === 'ready', 'stop=' + result.stop)
  check(
    'fixed, then asked for the review of the fix',
    labels.join(',') === 'bot:wait:1,bot:judge:1,fix:review:1,bot:wait:2,bot:request:2,bot:wait:2:requested,gate:2',
    labels.join(',')
  )
}

console.log('\n85. Open items left with only replies wait for the bot, rather than stopping held')
{
  const { result, labels, calls } = await run({
    args: BOT_ARGS,
    answer: botAnswer(
      [
        { state: 'waiting', head: 'b1', draft: false, items: [THREAD_BOT] },
        { state: 'approved', head: 'b1', draft: false, items: [] },
      ],
      {
        'bot:judge:': { items: [{ key: 'thread:T1', verdict: 'reject', summary: 's', rationale: 'r', reply: 'Covered by `x`.' }] },
        'bot:reply:': fixed({ addressed: ['manki-review thread T1'] }),
        'gate:': GREEN,
      }
    ),
  })
  check('finished ready', result.stop === 'ready', 'stop=' + result.stop)
  check('replied, then waited for the bot', labels.join(',') === 'bot:wait:1,bot:judge:1,bot:reply:1,bot:wait:2,gate:2', labels.join(','))
  check('the wait after no fixer stamps its cycle', /--phase review --cycle 2/.test(promptAt(calls, 'bot:wait:2')))
}

console.log('\n86. Paths that hold a space are quoted in every command, and ordinary ones stay bare')
{
  const answer = botAnswer(
    [
      { state: 'changes', head: 'b1', draft: false, items: [THREAD_BOT] },
      { state: 'approved', head: 'c1', draft: false, items: [] },
    ],
    {
      'bot:judge:': { items: [{ key: 'thread:T1', verdict: 'fix', summary: 's', rationale: 'r', file: 'src/a.rs' }] },
      'fix:review:': fixed({ addressed: ['x'], commits: ['c1'], touchedFiles: ['src/a.rs'], pushed: true }),
      'gate:': GREEN,
    }
  )
  const { result, calls } = await run({
    args: { ...BOT_ARGS, cwd: "/tmp/my tree's", pluginRoot: '/tmp/Application Support/plugin' },
    answer,
  })
  check('finished ready', result.stop === 'ready', 'stop=' + result.stop)
  const all = calls.map((c) => c.prompt).join('\n')
  const bin = (name) => "'/tmp/Application Support/plugin/scripts/" + name + "'"
  const tree = "'/tmp/my tree'\\''s'"
  for (const want of [
    'python3 ' + bin('converge-bot-review'),
    'python3 ' + bin('converge-ci'),
    'bash ' + bin('converge-wait'),
    'bash ' + bin('converge-base-check') + ' --root ' + tree + ' --base origin/dev',
    'git -C ' + tree + ' diff',
    'git -C ' + tree + ' push origin HEAD',
    'pullman stamp --root ' + tree,
  ])
    check('quoted: ' + want, all.includes(want))
  check('no path is left bare in a command', !/(?:--root|-C|bash|python3) \/tmp/.test(all))
}

console.log('\n87. A base the shell would read is quoted in every range')
{
  const { result, calls } = await run({
    args: { ...BASE_ARGS, base: 'origin/a;b$c', depth: 'deep' },
    answer: (label) => {
      if (label === 'classify') return null
      if (label.startsWith('scan:')) return { findings: [] }
      if (label.startsWith('verdict:')) return READY_VERDICT
      if (label.startsWith('gate:')) return { passed: true, summary: 'green', failures: [] }
      return undefined
    },
  })
  check('finished ready', result.stop === 'ready', 'stop=' + result.stop)
  const all = calls.map((c) => c.prompt).join('\n')
  for (const want of ["diff 'origin/a;b$c...HEAD'", "log --oneline 'origin/a;b$c..HEAD'"])
    check('quoted: ' + want, all.includes(want))
  check('no range is left bare in a command', !/git -C [^\n]* origin\/a/.test(all))
}

console.log(failures === 0 ? '\nALL PASS\n' : '\n' + failures + ' FAILURE(S)\n')
process.exit(failures === 0 ? 0 : 1)
