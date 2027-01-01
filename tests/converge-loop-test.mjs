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

const run = async ({ args, answer, assessment = null }) => {
  const calls = []
  const logs = []
  const agent = async (prompt, opts = {}) => {
    const label = opts.label || '?'
    calls.push({ label, prompt, opts })
    const reply = label.startsWith('simplify:') ? assessment : answer(label, prompt, calls)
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

const DIFFERENT = { cycle: 0, matches: [] }

const READY_VERDICT = {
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

console.log('\n3. The judge folds duplicates and only distinct models corroborate a finding')
for (const hostModel of [null, 'gpt-6.3-astra', 'Gemini 4 Neon']) {
  let fixPrompt = null
  const { labels } = await run({
    args: { ...BASE_ARGS, hostModel, hostStamps: !!hostModel },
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
    (hostModel || 'Claude') + ' attributes corroboration correctly',
    hostModel ? !/Corroborated:|opus and sonnet|sonnet and opus/.test(fixPrompt) : /opus and sonnet|sonnet and opus/.test(fixPrompt),
    'unexpected corroboration in the fix prompt'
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
  territories: ['apps'],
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

console.log('\n10. No branchFiles, or no territories, disarms the guard, loudly')
for (const [args, why] of [
  [{ ...BASE_ARGS, territories: ['apps'] }, /unarmed.*no branchFiles/],
  [{ ...IOS_BRANCH, territories: undefined }, /unarmed.*passed no territories/],
]) {
  const { result, logs } = await run({
    args,
    answer: oneFixThenReady(
      fixed({ addressed: ['x'], commits: ['abc'], touchedFiles: ['apps/android/app/src/main/java/X.kt'] })
    ),
  })
  check('did not stop', result.stop === 'ready', 'stop=' + result.stop)
  check('reported no baseline', result.branchTerritories === null, String(result.branchTerritories))
  check('logged that it was unarmed, and why', logs.some((l) => why.test(l)), logs.join(' | '))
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
  check('a gate repair also considers the branch design', gateFix.includes('redesigning the affected mechanism'))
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

console.log('\n17. A fixer gets one follow-up on an answered question, then the run stops')
{
  const ask = (title) => ({ title, question: 'which way?', why: 'because', options: [{ label: 'a', consequence: 'b' }] })
  const replay = (fixDecisions, followUp, title = ESCALATED, passed = true) => run({
    args: { ...BASE_ARGS, decisions: { [ESCALATED]: 'Treat it as an error' }, fixDecisions },
    answer: (label, _, calls) => {
      if (label === 'triage') return { trivial: false, why: 'w', nature: 'n' }
      if (label.startsWith('scan:'))
        return { findings: calls.some((c) => c.label.startsWith('fix:')) ? [] : [finding({ title, recommendation: 'Reject an empty list' })] }
      if (label === 'judge') return { verdicts: [{ index: 1, refuted: false, reason: 'real' }] }
      if (label.startsWith('fix:review:')) return fixed({ needsInput: [ask(title)] })
      if (label.startsWith('fix:decision:')) return followUp
      if (label.startsWith('verdict:')) return READY_VERDICT
      if (label.startsWith('gate:')) return { passed, summary: 'done', failures: [] }
      if (label.startsWith('fix:gate:')) return null
      return undefined
    },
  })
  const { result } = await replay()
  check('the follow-up reaches the user', result.stop === 'needs-input' && result.needsInput[0]?.fixDispatch === 1, 'stop=' + result.stop)

  const answers = { 1: { [ESCALATED]: 'Use 20' } }
  const applied = await replay(answers, fixed({ commits: ['h2'] }))
  const prompt = applied.calls.find((c) => c.label === 'fix:decision:1')?.prompt || ''
  check('an answered question keeps the design check', prompt.includes('redesigning the affected mechanism'))
  check('a native continuation stamps the fix and next review',
    prompt.includes('--phase fix --cycle 1') && prompt.includes('--phase review --cycle 2'))
  check('its answer is applied', applied.result.stop === 'ready', 'stop=' + applied.result.stop)
  check('beside the finding and what each option meant',
    /Suggested: Reject an empty list\n   The answered question: which way\?\n   - a: b\n/.test(prompt))
  check('with the first answer still in force', /Treat it as an error.*Use 20/.test(prompt))

  const died = (await replay(answers, null)).result
  check('a fixer that dies on the answer is named in the history',
    died.stop === 'fix-failed' && died.history.some((h) => /the fix agent died on the answered questions/.test(h)), 'stop=' + died.stop)

  const scope = 'Scope: the parser takes too much'
  const scoped = await replay({ 1: { [scope]: 'Only lists' } }, fixed({ commits: ['h2'] }), scope, false)
  check('an answer reaches the fixer whatever its item is called',
    scoped.calls.find((c) => c.label === 'fix:decision:1')?.prompt.includes('\n   The answer: Only lists\n'))
  check('and every later fixer', (scoped.calls.find((c) => c.label.startsWith('fix:gate:'))?.prompt.split('## Earlier user decisions')[1] || '')
    .includes('- ' + scope + ' => Only lists\n'))

  const again = (await replay(answers, fixed({ needsInput: [ask(ESCALATED), ask('a wholly separate call')] }))).result
  check('a second one stops as unapplied', again.stop === 'decision-unapplied', 'stop=' + again.stop)
  check('named the decision', (again.decisionsUnapplied || []).includes(ESCALATED), String(again.decisionsUnapplied))
  check(
    'only the fresh question was kept',
    (again.needsInput || []).map((q) => q.title).join() === 'a wholly separate call',
    String((again.needsInput || []).map((q) => q.title))
  )
}

// A partial batch keeps its completed work when another five cycles are approved.
{
  const ask = { finding: 'pending', title: 'Choose a limit', question: 'How many?', why: 'capacity' }
  const resume = (extra) => run({
    args: { ...BASE_ARGS, cycleCap: 1, ...extra },
    answer: (label) => {
      if (label === 'triage') return { trivial: true, why: 'small' }
      if (label.startsWith('scan:')) return { findings: [] }
      if (label === 'verdict:1') return { ...READY_VERDICT, verdict: 'ADDRESS_FIRST', blockers: ['done', 'pending'] }
      if (label === 'fix:verdict:1') return fixed({ addressed: ['done'], commits: ['abc'], needsInput: [ask] })
      if (label === 'fix:decision:1') return fixed({ addressed: ['pending'], commits: ['def'] })
      if (label === 'verdict:2') return READY_VERDICT
      if (label === 'gate:2') return { passed: true, summary: 'green' }
    },
  })
  const start = await resume({})
  const answers = { fixDecisions: { 1: { pending: 'Use 20' } } }
  const paused = await resume(answers)
  const extended = await resume({ ...answers, approvedCycles: 5 })
  check('every completed prompt survives an answer and an extension', [start, paused].every((run) =>
    run.calls.every((c, i) => c.prompt === extended.calls[i].prompt)))
  check('only pending work continues', extended.calls[paused.calls.length - 1].prompt.includes('Use 20') &&
    extended.result.commits.join() === 'abc,def' && extended.result.stop === 'ready')
}

console.log("\n18. Answering a late question leaves the earlier fixer prompts byte-identical")
{
  // `resumeFromRunId` replays the longest unchanged PREFIX, so a decision rendered into cycle 1's
  // fixer would miss the cache there and re-run every stage after it — resuming the run into a stale
  // cycle 1 whose blocker list predates the escalation. Two runs of the same branch, one with the
  // late answer and one without, must produce the same cycle 1 prompt.
  const twoCycles = (label, prompt, calls) => {
    if (label === 'triage') return { trivial: false, why: 'w', nature: 'n' }
    if (label.startsWith('compare:review:')) return DIFFERENT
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

console.log('\nDesign review before investing in a third change')
{
  const objective = 'Let a user retry a failed save without duplicating it'
  const proposal = {
    decision: 'simplify', evidence: 'retrySave duplicates the pending check in enqueue',
    design: 'Route retries through enqueue and remove the extra flag',
    preserve: 'one write per pending save and retry after failure',
    tests: 'test_double_submit and test_retry_after_failure',
  }
  const drive = (assessment, count = 4, noop = false) => run({
    args: { ...BASE_ARGS, depth: 'quick', strength: 'sonnet', objective, decisions: { 'failure 1': 'Keep the offline queue' } },
    assessment,
    answer(label, _, calls) {
      const n = calls.filter((c) => c.label.startsWith('fix:')).length
      if (label.startsWith('scan:')) return { findings: n < count ? [finding({ title: 'failure ' + n })] : [] }
      if (label.startsWith('compare:')) return DIFFERENT
      if (label.startsWith('fix:')) return noop ? fixed() : fixed({
        commits: ['repair' + n], touchedFiles: ['save.js'],
        designChoice: 'retained', designReason: 'Offline retries require a separate persisted flag',
      })
      if (label.startsWith('verdict:')) return READY_VERDICT
      if (label.startsWith('gate:')) return { passed: true, summary: "green" }
    },
  })
  const growth = await drive(proposal)
  const writers = growth.calls.filter((c) => c.label.startsWith('fix:'))
  check('every fixer reads the full diff and weighs redesign from the first repair',
    writers.length === 4 && writers.every(({ prompt, opts }) =>
      prompt.includes(objective) && prompt.includes('read the entire cumulative branch diff') &&
      prompt.includes('git -C /tmp/fake-worktree diff origin/dev...HEAD') &&
      prompt.includes('try to disprove the finding') && prompt.includes('redesigning the affected mechanism') &&
      opts.schema.required.includes('designChoice') && opts.schema.required.includes('designReason')))
  check('the first decision goes into history without another reader',
    growth.result.history.some((line) => line.includes('cycle 1: review design retained — Offline retries')))
  const role = growth.calls.find((c) => c.label.startsWith('simplify:'))
  check('one read before the third repair, no extra cycle', growth.labels.filter((l) => l.startsWith('simplify:')).join() === 'simplify:3' &&
    growth.labels[growth.labels.indexOf('fix:review:3') - 1] === 'simplify:3' && growth.result.cycles === 5)
  check('reads the whole diff against the objective without fixer history', role.prompt.includes(objective) &&
    role.prompt.includes('diff origin/dev...HEAD') && role.prompt.includes('unrelated expansion') &&
    role.prompt.includes('superseded') && role.prompt.includes('Read only') && !role.prompt.includes('repair1'))
  check('a delivered answer binds later fixers and the design reader only',
    growth.calls.filter((c) => c.prompt.includes('failure 1 => Keep the offline queue')).map((c) => c.label).join() ===
      'fix:review:2,simplify:3,fix:review:3,fix:review:4')
  const third = growth.calls.find((c) => c.label === 'fix:review:3').prompt
  check('a supported alternative goes to one fixer and the operator', third.includes(proposal.preserve) &&
    third.includes(proposal.tests) && third.includes('retain safeguards') && growth.result.summaryBlock.includes(proposal.design) &&
    growth.calls.filter((c) => c.prompt.includes(proposal.design)).length === 1)
  check('the writer owns implementation and must justify keeping a guard',
    third.includes('You may replace earlier') && third.includes('Implement the simpler solution') &&
    growth.calls.find((c) => c.label === 'fix:review:3').opts.schema.required.includes('designReason') &&
    growth.result.summaryBlock.includes('retained — Offline retries require a separate persisted flag'))
  const keep = await drive({ ...proposal, decision: 'keep', evidence: 'The offline guard protects retries after restart' })
  check('justified complexity stays and the verdict and gate still run', keep.result.stop === 'ready' &&
    keep.result.simplification.includes('offline guard') && !keep.calls.some((c) => c.prompt.includes(proposal.design)) &&
    keep.labels.slice(-2).join() === 'verdict:5,gate:5')
  for (const report of [null, { ...proposal, tests: '' }, { ...proposal, decision: 'uncertain' }]) {
    const unknown = await drive(report)
    check('an incomplete assessment cannot direct deletion or add a retry', unknown.result.stop === 'ready' &&
      unknown.result.simplification.startsWith('uncertain') && !unknown.calls.some((c) => c.prompt.includes(proposal.design)) &&
      unknown.labels.filter((l) => l.startsWith('simplify:')).length === 1)
  }
  for (const small of [await drive(proposal, 2), await drive(proposal, 4, true)]) {
    check('no added reader for settled or unchanged work', !small.labels.some((l) => l.startsWith('simplify:')))
  }
}

console.log('\nReassess a growing repair without asking for an engineering decision')
{
  const drive = (sizes, symbols = [], verdicts = []) => run({
    args: { ...BASE_ARGS, depth: 'quick', cycleCap: sizes.length, objective: 'Reclaim idle builds safely' },
    assessment: {
      decision: 'simplify', evidence: 'Repeated checks race deletion', design: 'Use the idle fallback',
      preserve: 'Busy builds survive', tests: 'test_late_build_activity',
    },
    answer(label, _, calls) {
      const n = calls.filter((c) => c.label.startsWith('fix:')).length
      const flaw = 'new trigger ' + n
      if (label.startsWith('scan:'))
        return { findings: verdicts.includes(n + 1) || n === sizes.length - 1 ? [] : [finding({ title: flaw })] }
      if (label.startsWith('compare:')) return DIFFERENT
      if (label.startsWith('verdict:')) return n === sizes.length - 1
        ? READY_VERDICT : { ...READY_VERDICT, verdict: 'ADDRESS_FIRST', blockers: [flaw] }
      if (label.startsWith('fix:')) return fixed({
        commits: ['commit' + n], addressed: [flaw], touchedFiles: ['janitor.sh', 'test.sh'],
        evidence: [{ symbol: symbols[n - 1] || 'check' + n, change: 'guard' + n, check: 'test_idle' }],
        productionBefore: sizes[n - 1], productionAfter: sizes[n],
        designChoice: 'simplified', designReason: 'Reused idle fallback, test_late_build_activity passed',
      })
      if (label.startsWith('gate:')) return { passed: true, summary: 'green' }
    },
  })
  const reads = (run) => run.result.designReviews.map((r) => r.cycle).join()
  const repeat = await drive([10, 12, 14, 16, 18, 20], ['a', 'b', 'remove', 'remove'])
  check('repeated repairs rearm after two changes', reads(repeat) === '3,5' &&
    repeat.result.designReviews[1].reason.includes('same mechanism'))
  const apart = await drive([10, 12, 14, 16, 18, 20, 22], ['a', 'b', 'c', 'd', 'c'])
  check('a repeat counts with another repair in between', reads(apart) === '3,6' &&
    apart.result.designReviews[1].reason.includes('same mechanism'))
  const growth = await drive([90, 94, 100, 120, 150, 151, 160])
  check('growth is measured cumulatively from the last assessment', reads(growth) === '3,5' &&
    growth.result.designReviews[1].reason.includes('100 to 150'))
  for (const sizes of [[10, 11, 12, 61, 61], [200, 210, 220, 329, 330], [-1, -1, -1, 100, 101]]) {
    check('no review for small, low-percentage or unmeasured growth', reads(await drive(sizes)) === '3')
  }
  const blocked = await drive([75, 95, 117, 121, 135, 165, 180, 206, 229, 246, 270], [], [8, 9, 10])
  const finalFix = blocked.calls.find((c) => c.label === 'fix:verdict:10')
  check('third consecutive blocked verdict assigns redesign to the only writer',
    blocked.result.designReviews.at(-1).reason.includes('three consecutive blocked verdicts') &&
    blocked.labels.filter((l) => l === 'simplify:10').length === 1 &&
    blocked.labels.filter((l) => l.startsWith('fix:')).length === 10 &&
    finalFix.prompt.includes('Use the idle fallback') && finalFix.opts.schema.required.includes('designChoice') &&
    blocked.result.summaryBlock.includes('simplified — Reused idle fallback'))
  const lastVerdict = blocked.calls.find((c) => c.label === 'verdict:11').prompt
  check('a redesign still faces cold review, verdict and gate', blocked.result.stop === 'ready' &&
    blocked.labels.at(-3).startsWith('scan:') && blocked.labels.slice(-2).join() === 'verdict:11,gate:11' &&
    lastVerdict.includes('maintainability and proportionality') && !lastVerdict.includes('Use the idle fallback'))
  const interrupted = await drive([10, 11, 12, 13, 14, 15, 16], [], [1, 2, 4, 5])
  check('intervening review failures break the verdict streak', reads(interrupted) === '3')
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
      if (label.startsWith('compare:review:')) return DIFFERENT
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
      if (label.startsWith('compare:review:')) return DIFFERENT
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
  check('counted one blocker, not zero', result.history.some((h) => /ADDRESS_FIRST, 1 addressed/.test(h)), result.history.join(' | '))
}

{
  const { result, calls } = await run({
    args: BASE_ARGS,
    answer: (label) => {
      if (label === 'triage') return { trivial: true, subtle: false, paired: false, why: 'small' }
      if (label.startsWith('scan:')) return { findings: [] }
      if (label === 'verdict:1') return { ...READY_VERDICT, verdict: 'ADDRESS_FIRST', blockers: ['a', 'b'] }
      if (label === 'fix:verdict:1') return fixed({
        skipped: ['a', 'b'].map(title => ({ title, reason: 'Already handled.' })),
        designChoice: 'unchanged', designReason: 'Both inputs already use the validated parser',
      })
      if (label === 'verdict:2') return READY_VERDICT
      if (label === 'gate:2') return { passed: true, summary: 'green' }
    },
  })
  check('skips still require a fresh verdict and gate', result.stop === 'ready' && result.cycles === 2)
  check('history reports the actual outcome', result.history.some(h => /ADDRESS_FIRST, 0 addressed, 2 skipped/.test(h)), result.history.join(' | '))
  check('an unnecessary change is explained', result.history.some((h) =>
    h.includes('verdict design unchanged — Both inputs already use the validated parser')))
  check('verdict fixer uses the shared instructions', calls.find(c => c.label === 'fix:verdict:1')?.prompt.includes('/skills/converge/apply.md'))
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
      if (label.startsWith('compare:review:')) return DIFFERENT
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

  const commit = (title, line, rationale) => finding({ severity: 'warning', category: 'commit', title, line, rationale })
  const perCycle = [
    [finding(), commit('body is hard-wrapped', 1, 'a'), commit('subject is long', 2, 'b'), commit('subject is long', 3, 'c'), commit('subject is long', 3, 'd')],
    [commit('body is hard-wrapped', 4, 'e'), commit('subject is long', 5, 'f')],
  ]
  const again = await run({
    args: BASE_ARGS,
    answer: (label, prompt, calls) => {
      if (label === 'triage') return SUBTLE
      if (label.startsWith('scan:')) return { findings: perCycle[fixesSoFar(calls)] }
      if (label === 'judge') return upholdAll(prompt)
      if (label.startsWith('fix:')) return fixed({ addressed: ['x'], commits: ['abc'], touchedFiles: ['src/a.ts'] })
      if (label.startsWith('verdict:')) return READY_VERDICT
      if (label.startsWith('gate:')) return GREEN
      return undefined
    },
  })
  const places = again.result.followUps.map((t) => t.split(' — ')[0]).join()
  check('one raised again is listed once, and two of one cycle that share a title twice', again.result.cycles === 2 && places === 'src/a.ts:1,src/a.ts:2,src/a.ts:3', JSON.stringify(again.result.followUps))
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
      if (label.startsWith('compare:review:')) return DIFFERENT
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
      if (label.startsWith('compare:review:')) return DIFFERENT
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
  check('the verdict fixer sees the two review fixes', vfix.includes('Remove superseded paths') && vfix.includes('early 0') && vfix.includes('early 1'))
  check('verdict reviewers stay independent', verdictPrompts.every((p) => !p.includes('Remove superseded paths')))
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

console.log('\n47b. Classify a hypothetical case before spending a fix cycle on it')
for (const hostModel of [null, 'gpt-6.3-astra', 'Gemini 4 Neon']) {
  const name = hostModel || 'Claude'
  const { result, calls, labels } = await run({
    args: { ...BASE_ARGS, hostModel, hostStamps: !!hostModel },
    answer: label => {
      if (label === 'triage') return SUBTLE
      if (label.startsWith('scan:')) return { findings: [finding({ severity: 'warning', title: 'Unsupported spelling' })] }
      if (label === 'judge') return { verdicts: [{ index: 1, refuted: false, severity: 'suggestion', reason: 'Outside the input contract' }] }
      if (label === 'verdict:1') return READY_VERDICT
      if (label === 'gate:1') return GREEN
    },
  })
  const judge = promptOf(calls, 'judge')
  const verdict = promptOf(calls, 'verdict:1')
  check(name + ' checks reachability before grading', [judge, verdict].every(p => p.includes('reachable trigger') && p.includes('contract')))
  check(name + ' asks the verdict to try to disprove blockers', verdict.includes('try to refute'))
  check(name + ' reclassified suggestion spends no fix cycle', !labels.some(l => l.startsWith('fix:')) && result.cycles === 1 && result.stop === 'ready')
  if (hostModel) {
    check(name + ' pairing tells the judge only what a model switch keeps', judge.includes('same model') && !judge.includes(hostModel) && !/opus|sonnet|different models|real evidence/.test(judge))
    check(name + ' triage knows a second reader uses the same model', promptOf(calls, 'triage').includes('same model'))
  }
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

// ---------------------------------------------------------------------------
// Review by a bot on GitHub
// ---------------------------------------------------------------------------

const BOT_ARGS = {
  ...BASE_ARGS,
  gate: 'ci',
  depth: undefined,
  reviewBot: { repo: 'o/r', pr: 7, login: 'manki-review', check: 'Manki', also: ['coderabbitai'], ci_skip: ['PR Hygiene'], request: '/other review' },
}
const THREAD_BOT = { key: 'thread:T1', version: 'v1', source: 'bot', author: 'manki-review', kind: 'thread' }
const THREAD_ALSO = { key: 'thread:T2', version: 'v1', source: 'also', author: 'coderabbitai', kind: 'thread' }
const REVIEW_MAINT = { key: 'review:99', source: 'maintainer', author: 'zoco', kind: 'review', version: 'abc123' }

// Each label answered by `table`, the bot wait by the next entry of `waits`.
const botAnswer = (waits, table) => {
  let w = 0
  return (label, prompt, calls) => {
    if (label.startsWith('bot:wait:') || label.startsWith('bot:confirm:')) return waits[Math.min(w++, waits.length - 1)]
    const hit = Object.keys(table).find((k) => label.startsWith(k))
    return hit === undefined ? undefined : typeof table[hit] === 'function' ? table[hit](prompt, calls) : table[hit]
  }
}
const promptAt = (calls, label) => (calls.find((c) => c.label === label) || {}).prompt || ''

// Keep prior fixes out of reviewers, and carry the operator's guidance to exactly one dispatch.
{
  const waits = [1, 2, 3, 4].map((i) => ({
    state: 'changes', head: 'sha' + i, items: [{ ...THREAD_BOT, key: 'thread:T' + i, version: 'v' + i }],
  }))
  const clean = { state: 'approved', draft: false, head: 'sha5', items: [] }
  let i = 0
  const { result, calls } = await run({
    args: { ...BOT_ARGS, fixGuidance: { 3: 'Check shared geometry' } },
    answer: botAnswer([...waits, clean], {
      'bot:judge:': () => ({ items: [{ key: 'thread:T' + ++i, severity: 'warning', verdict: 'fix', file: 'map.js', line: i, summary: 'trigger ' + i, rationale: 'new' }] }),
      'compare:': { cycle: 0, matches: [] },
      'fix:review:': () => fixed({ commits: ['fix' + i], touchedFiles: ['a'], pushed: true,
        evidence: [{ symbol: 'liveWarm.holds', change: 'readiness', check: 'tiles' }] }),
      'gate:': GREEN,
    }),
  })
  check('the third and fourth repairs see evidence', result.stop === 'ready' &&
    calls.filter((c) => c.prompt.includes('liveWarm.holds')).map((c) => c.label).join() === 'fix:review:3,fix:review:4')
  const design = promptAt(calls, 'simplify:3')
  check('the design reader gets the location and explanation', design.includes('map.js:3') && design.includes('trigger 3. new'))
  check('the brief has a section of its own', calls.filter((c) => c.prompt.includes('\n\n## Earlier repairs and guidance for this fix\n'))
    .map((c) => c.label).join() === 'fix:review:3,fix:review:4')
  check('steering reaches just the next fixer', calls.filter((c) => c.prompt.includes('Check shared geometry')).map((c) => c.label).join() === 'fix:review:3')
  const skipped = await run({
    args: BOT_ARGS, answer: botAnswer([...waits.slice(0, 3), clean], {
      'bot:judge:': (_, calls) => ({ items: [{ key: 'thread:T' + calls.filter((x) => x.label.startsWith('bot:judge')).length,
        severity: 'warning', verdict: 'fix', summary: 's', rationale: 'r' }] }),
      'compare:': { cycle: 0, matches: [] },
      'fix:review:': (_, calls) => calls.at(-1).label.endsWith(':1') ? fixed() : fixed({ commits: ['x'], pushed: true }),
      'gate:': GREEN,
    }),
  })
  check('an empty repair does not advance consolidation', skipped.result.repairBatches === 2 &&
    !skipped.calls.some((c) => c.prompt.includes('Remove superseded paths')))
  check('bot findings get the same design check on the first repair',
    promptAt(calls, 'fix:review:1').includes('redesigning the affected mechanism'))
  const fourth = promptAt(calls, 'fix:review:4')
  check('only two recent changes survive', !fourth.includes('fix1') && fourth.includes('fix2') && fourth.includes('fix3'))
  check('the brief preserves tests', fourth.includes('regression check') && fourth.includes('tiles'))
  const failedPush = await run({
    args: BOT_ARGS,
    answer: botAnswer([clean], {
      'gate:': { passed: false, summary: 'compile failure', failures: ['type mismatch'] },
      'fix:gate:': fixed({ commits: ['local'], pushed: false, pushNote: 'offline' }),
    }),
  })
  check('a failed gate fix push stops before a new review', failedPush.result.stop === 'bot-silent' &&
    failedPush.result.pending[0].includes('offline') && !failedPush.labels.includes('bot:wait:2'))
  const dismissed = { ...clean, items: [{ ...THREAD_ALSO, key: 'review:2', kind: 'review', version: 'seen' }] }
  const ignored = await run({
    args: BOT_ARGS,
    answer: botAnswer([dismissed], { 'bot:judge:': { items: [{ key: 'review:2', verdict: 'reject', summary: 'invalid' }] }, 'gate:': GREEN }),
  })
  check('a deliberate rejection is stable through CI', ignored.result.stop === 'ready')
  for (const change of [{ head: 'moved' }, { state: 'held' }, { items: [THREAD_BOT] }]) {
    const end = await run({ args: BOT_ARGS, answer: botAnswer([clean, { ...clean, ...change }], { 'gate:': GREEN }) })
    check('changed review during CI stays blocked', end.result.stop === 'bot-pending')
  }
  for (const stale of ['zoco review 99 @c1.sha5.old', 'zoco review 99 @c1.sha5.abc1234', 'zoco review 99 @c1.abc.abc123']) {
    const end = await run({
      args: { ...BOT_ARGS, decisions: { [stale]: 'Fix it' } },
      answer: botAnswer([{ ...clean, items: [REVIEW_MAINT] }], {
        'bot:judge:': { items: [{ key: 'review:99', verdict: 'fix', summary: 's', rationale: 'r' }] },
      }),
    })
    check('stale decision cannot authorize a maintainer edit', end.result.stop === 'needs-input')
  }
}

// Resume only the pending part of a fixer that already pushed. The original
// call must replay byte-for-byte, even if the operator also sends guidance.
{
  const first = { state: 'changes', head: 'h1', items: [THREAD_BOT, THREAD_ALSO] }
  const ask = { title: 'Choose a limit', finding: 'coderabbitai thread T2 @c1.h1.v1', why: 'capacity', question: 'Which limit?' }
  const replay = (extra, followUp) => run({
    args: { ...BOT_ARGS, ...extra },
    answer: botAnswer([first, { state: 'approved', head: 'h3', items: [] }], {
      'bot:judge:': { items: first.items.map(({ key }) => ({ key, severity: 'warning', verdict: 'fix', summary: key })) },
      'fix:review:': fixed({ commits: ['h2'], pushed: true, needsInput: [ask] }),
      'fix:decision:': fixed({ commits: ['h3'], pushed: true, ...followUp }),
      'gate:': GREEN,
    }),
  })
  const paused = await replay({})
  const resumed = await replay({ fixDecisions: { 1: { [ask.finding]: 'Use 20' } } })
  const next = promptAt(resumed.calls, 'fix:decision:1')
  check('a mixed fixer can resume', paused.result.needsInput[0].fixDispatch === 1 && resumed.result.stop === 'ready')
  check('the earlier push stays cached', promptAt(paused.calls, 'fix:review:1') === promptAt(resumed.calls, 'fix:review:1'))
  check('only the remaining work goes to a new fixer', next.includes('Use 20') && !next.includes('Thread: T1'))
  check('and it still sees threads the push made outdated', /Read python3 .*--for-reply --brief first/.test(next))
  const moved = (await replay({ fixDecisions: { 1: { [ask.finding]: 'Use 20' } } }, { baseConflict: true, conflictFiles: ['a'] })).result
  check('a base conflict keeps the commits of the follow-up', moved.stop === 'base-conflict' && moved.commits.join() === 'h2,h3', moved.stop + ' ' + moved.commits)
  const typo = (await replay({ fixDecisions: { 1: { 'coderabbitai thread T9 @c1': 'Use 20' } } })).result
  check('a mistyped key asks again and keeps the batch', typo.stop === 'needs-input' && typo.commits.join() === 'h2' &&
    typo.needsInput[0].finding === ask.finding && typo.needsInput[0].fixDispatch === 1, typo.stop + ' ' + typo.commits)
  check('and names both the question and the key', typo.history.some((h) => h.includes(ask.finding) && h.includes('thread T9')), typo.history.join())
}
{
  const it = THREAD_BOT
  const end = await run({
    args: { ...BOT_ARGS, decisions: { 'manki-review thread T1 @c1.h1.v1': 'Fix it' } },
    answer: botAnswer([{ state: 'changes', head: 'h1', items: [it] }], {
      'bot:judge:': { items: [{ key: it.key, verdict: 'reject', reply: 'wrong', summary: 'reject' }] },
      'fix:review:': fixed({ needsInput: [{ title: 'Again?', finding: 'manki-review thread T1 @c1.h1.v1' }] }),
    }),
  })
  check('the answer overrides a new rejection and a follow-up is asked', end.result.stop === 'needs-input' &&
    end.result.needsInput[0].fixDispatch === 1 && !end.labels.includes('bot:reply:1'))
}

{
  const questions = ['coderabbitai thread T2 @c1.h1.v1', '1. [warning/judgment]  — coderabbitai thread T2 @c1.h1.v1', ''].map((finding, i) => ({
    title: 'Question ' + i, finding, why: 'w', question: 'Which?',
  }))
  const replay = (extra) => run({
    args: { ...BOT_ARGS, ...extra },
    answer: botAnswer([{ state: 'changes', head: 'h1', items: [THREAD_ALSO] }, { state: 'approved', head: 'h2', items: [] }], {
      'bot:judge:': { items: [{ key: 'thread:T2', severity: 'warning', verdict: 'fix', summary: 's', rationale: 'r' }] },
      'fix:review:': fixed({ needsInput: questions }),
      'fix:decision:': fixed({ commits: ['h2'], pushed: true }),
      'gate:': GREEN,
    }),
  })
  const keys = (await replay({})).result.needsInput.map((q) => q.finding)
  check('a shared or empty finding still gives each question a key',
    keys.join() === 'coderabbitai thread T2 @c1.h1.v1,coderabbitai thread T2 @c1.h1.v1 (2),Question 2', keys.join())
  const resumed = await replay({ fixDecisions: { 1: Object.fromEntries(keys.map((k, i) => [k, 'Answer ' + i])) } })
  const next = promptAt(resumed.calls, 'fix:decision:1')
  check('and each answer reaches the follow-up with its thread', resumed.result.stop === 'ready' &&
    keys.every((k, i) => next.includes('- ' + k + ' => Answer ' + i)) && next.split('Thread: T2').length === 3, resumed.result.stop)
  check('and one without an item names no place', next.includes('3. [decision/answered]  — Question 2'), next.slice(0, 900))
}

// A follow-up looks up only the items that came from GitHub, and works the rest.
for (const from of ['review', 'gate']) {
  const finding = from === 'review' ? 'coderabbitai review 8 @c1.h1.v8' : 'Choose a limit'
  const asking = fixed({ needsInput: [{ title: 'Which limit?', finding, why: 'w', question: 'Which?' }] })
  const items = from === 'review' ? [{ key: 'review:8', source: 'also', author: 'coderabbitai', kind: 'review', version: 'v8' }] : []
  const { result, calls } = await run({
    args: { ...BOT_ARGS, fixDecisions: { 1: { [finding]: 'Use 20' } } },
    answer: botAnswer([{ state: items.length ? 'changes' : 'approved', head: 'h1', items }, { state: 'approved', head: 'h2', items: [] }], {
      'bot:judge:': { items: [{ key: 'review:8', severity: 'warning', verdict: 'fix', summary: 's', rationale: 'r' }] },
      'fix:review:': asking,
      'fix:gate:': asking,
      'fix:decision:': fixed({ commits: ['h2'], pushed: true }),
      'gate:': (_, calls) => (calls.some((c) => c.label.startsWith('fix:')) ? GREEN : { passed: false, summary: 'red', failures: ['a test'] }),
    }),
  })
  const next = promptAt(calls, 'fix:decision:1')
  check('the follow-up to a ' + from + ' question skips only stale GitHub items', result.stop === 'ready' &&
    /Skip an item with a `Conversation version` when it is missing or\nchanged there\. Work every other item/.test(next) &&
    next.includes('Conversation version: v8') === (from === 'review'), result.stop)
}

// Answered at a resume, after the item left the list of open ones on GitHub.
for (const [now, stop] of [[[], 'ready'], [[{ ...REVIEW_MAINT, key: 'review:100' }], 'needs-input'], [[{ ...THREAD_BOT, key: 'review:1', kind: 'review' }], 'decision-unapplied']]) {
  const open = now[0]?.source === 'bot'
  const gone = open ? 'manki-review review 1 @c0' : 'zoco review 99 @c1.h1.abc123'
  const { result } = await run({
    args: { ...BOT_ARGS, decisions: { [gone]: 'Fix it' } },
    answer: botAnswer([{ state: 'approved', head: 'h1', items: now }], {
      'bot:judge:': { items: now.map((it) => ({ key: it.key, verdict: 'reject', summary: 's', rationale: 'r' })) },
      'gate:': GREEN,
    }),
  })
  const noted = result.history.some((h) => h.includes('your answer to ' + gone + ' was not needed'))
  check('an answer to an item ' + (open ? 'still open blocks' : 'gone from GitHub does not block') + ': ' + stop,
    result.stop === stop && noted === !open && result.decisionsUnapplied.length === (open ? 1 : 0), result.stop + ' ' + result.history)
}

for (const asker of ['judge', 'fixer']) {
  const item = { ...THREAD_ALSO, version: 'v1' }
  const title = 'coderabbitai thread T2 @c1.h1.v1'
  const left = fixed({ skipped: [{ title, reason: 'left, as decided' }] })
  const { result, labels } = await run({
    args: { ...BOT_ARGS, ...(asker === 'judge' ? { decisions: { [title]: 'Leave it' } } : { fixDecisions: { 1: { [title]: 'Leave it' } } }) },
    answer: botAnswer([{ state: 'changes', head: 'h1', items: [item] }, { state: 'approved', head: 'h1', items: [item] }], {
      'bot:judge:': { items: [{ key: item.key, severity: 'warning', verdict: asker === 'judge' ? 'ask' : 'fix', summary: 's', rationale: 'r' }] },
      'fix:review:': asker === 'judge' ? left : fixed({ needsInput: [{ title: 'Keep it?', finding: title, why: 'w', question: 'Keep it?' }] }),
      'fix:decision:': left,
      'gate:': GREEN,
    }),
  })
  check('a bot item the ' + asker + ' asked about can stay open under an approval',
    result.stop === 'ready' && !labels.includes('bot:judge:2'), result.stop + ' ' + labels)
}

for (const posted of [true, false]) {
  const item = { ...THREAD_BOT, version: 'v1' }
  const title = 'manki-review thread T1 @c1.h1.v1'
  const { result, calls } = await run({
    args: { ...BOT_ARGS, decisions: { [title]: 'Answer in the thread' } },
    answer: botAnswer([{ state: 'changes', head: 'h1', items: [item] }, { state: 'approved', head: 'h1', items: posted ? [] : [item] }], {
      'bot:judge:': { items: [{ key: item.key, verdict: 'ask', summary: 's', rationale: 'r' }] },
      'fix:review:': fixed({ skipped: [{ title, reason: 'no code change' }], replyOwed: posted ? [] : [{ title: title + ' (thread T1)', reason: 'Kept on purpose.' }] }),
      'gate:': GREEN,
    }),
  })
  if (posted) {
    const p = promptAt(calls, 'fix:review:1')
    check('a reply the user asked for needs no commit', result.stop === 'ready' && p.includes('or when you committed nothing') &&
      p.includes('also when the item needed no code change'), result.stop)
  } else
    check('a requested reply that was not posted is owed', result.stop === 'bot-pending' &&
      result.pending.some((x) => x.includes(title) && x.includes('Kept on purpose.')), result.stop + ' ' + result.pending)
}

// Two answers on one item, where only the first leaves a reply to post.
{
  const item = { ...THREAD_BOT, version: 'v1' }
  const title = 'manki-review thread T1 @c1.h1.v1'
  const question = { finding: title, why: 'w', question: 'Which?' }
  const { result } = await run({
    args: { ...BOT_ARGS, fixDecisions: { 1: { [title]: 'Explain it', [title + ' (2)']: 'Leave it' } } },
    answer: botAnswer([{ state: 'changes', head: 'h1', items: [item] }, { state: 'approved', head: 'h1', items: [item] }], {
      'bot:judge:': { items: [{ key: item.key, severity: 'warning', verdict: 'fix', summary: 's', rationale: 'r' }] },
      'fix:review:': fixed({ needsInput: [{ ...question, title: 'First' }, { ...question, title: 'Second' }] }),
      'fix:decision:': fixed({ addressed: [title + ' (2)'], replyOwed: [{ title, reason: 'Kept on purpose.' }] }),
      'gate:': GREEN,
    }),
  })
  check('a second answer on an item keeps the reply owed for the first', result.stop === 'bot-pending' &&
    result.pending.some((x) => x.includes('Kept on purpose.')), result.stop + ' ' + result.pending)
}

// The push that fixes a thread usually makes it outdated.
for (const decided of [true, false]) {
  const maint = { key: 'thread:T3', source: 'maintainer', author: 'zoco', kind: 'thread', version: 'v3' }
  const title = 'zoco thread T3 @c1.h1.v3'
  const { result, calls, labels } = await run({
    args: { ...BOT_ARGS, decisions: { [title]: 'Fix it' } },
    answer: botAnswer([
      { state: 'changes', head: 'h1', items: [maint] },
      { state: 'approved', head: 'h2', items: [{ ...(decided ? maint : { ...THREAD_BOT, version: 'v1' }), outdated: true }] },
    ], {
      'bot:judge:': { items: [{ key: maint.key, verdict: 'ask', summary: 's', rationale: 'r' }] },
      'fix:review:': fixed({ addressed: [title], commits: ['h2'], pushed: true }),
      'gate:': GREEN,
    }),
  })
  if (decided) {
    check('a decided maintainer thread the push outdated is still owed a reply', result.stop === 'bot-pending' &&
      result.pending.some((x) => x.includes(title)), result.stop + ' ' + result.pending)
    check('even the first wait can recover a prior review', promptAt(calls, 'bot:wait:2').includes('--for-reply') &&
      promptAt(calls, 'bot:wait:1').includes('--for-reply'))
  } else check('an outdated thread nobody decided is ignored', result.stop === 'ready' && !labels.includes('bot:judge:2'), result.stop + ' ' + labels)
}

// A fresh run knows of no decision, so it asks about a maintainer's outdated thread.
for (const seen of ['wait', 'confirm']) {
  const maint = { key: 'thread:T3', source: 'maintainer', author: 'zoco', kind: 'thread', version: 'v3', outdated: true }
  const back = { state: 'approved', head: 'h1', items: [maint] }
  const { result } = await run({
    args: BOT_ARGS,
    answer: botAnswer([...(seen === 'wait' ? [] : [{ ...back, items: [] }]), back], {
      'bot:judge:': { items: [{ key: maint.key, verdict: 'reject', summary: 's', rationale: 'r' }] },
      'gate:': GREEN,
    }),
  })
  check('a maintainer thread outdated before the run holds it at the ' + seen,
    result.stop === (seen === 'wait' ? 'needs-input' : 'bot-pending'), result.stop)
}

// The fixer posts a rejection's reply after its push, which can outdate that thread too.
{
  const items = [{ ...THREAD_BOT, version: 'v1' }, { ...THREAD_ALSO, version: 'v2' }]
  const { result } = await run({
    args: BOT_ARGS,
    answer: botAnswer([{ state: 'changes', head: 'h1', items }, { state: 'approved', head: 'h2', items: [{ ...items[1], outdated: true }] }], {
      'bot:judge:': { items: [{ key: 'thread:T1', severity: 'warning', verdict: 'fix', summary: 's', rationale: 'r' },
        { key: 'thread:T2', verdict: 'reject', summary: 's', rationale: 'r', reply: 'Covered by `x`.' }] },
      'fix:review:': fixed({ commits: ['h2'], pushed: true }),
      'gate:': GREEN,
    }),
  })
  check('a rejection whose reply was not posted is owed one', result.stop === 'bot-pending' &&
    result.pending.some((x) => x.includes('coderabbitai thread T2') && x.includes('Covered by `x`.')), result.stop + ' ' + result.pending)
}

// A new comment on a decided thread still counts after the push outdated the thread.
for (const seen of ['wait', 'confirm']) {
  const maint = { key: 'thread:T3', source: 'maintainer', author: 'zoco', kind: 'thread', version: 'v3' }
  const back = { state: 'approved', head: 'h2', items: [{ ...maint, version: 'v4', outdated: true }] }
  const { result, calls } = await run({
    args: { ...BOT_ARGS, decisions: { 'zoco thread T3 @c1.h1.v3': 'Fix it' } },
    answer: botAnswer([{ state: 'changes', head: 'h1', items: [maint] }, ...(seen === 'wait' ? [] : [{ ...back, items: [] }]), back], {
      'bot:judge:': { items: [{ key: maint.key, verdict: 'ask', summary: 's', rationale: 'r' }] },
      'fix:review:': fixed({ commits: ['h2'], pushed: true }),
      'gate:': GREEN,
    }),
  })
  if (seen === 'wait')
    check('a new comment on a decided outdated thread is asked about', result.stop === 'needs-input' &&
      result.needsInput[0].finding === 'zoco thread T3 @c2.h2.v4' && promptAt(calls, 'bot:judge:2').includes('--for-reply'), result.stop)
  else
    check('and blocks readiness when it lands during CI', result.stop === 'bot-pending' &&
      promptAt(calls, 'bot:confirm:2').includes('--for-reply'), result.stop)
}

// A thread the bot replies to after its fix is asked about in the next cycle.
{
  const replay = (decisions) => run({
    args: { ...BOT_ARGS, decisions },
    answer: botAnswer([
      { state: 'changes', head: 'h1', items: [{ ...THREAD_BOT, version: 'v1' }] },
      { state: 'changes', head: 'h2', items: [{ ...THREAD_BOT, version: 'v2' }] },
      { state: 'approved', head: 'h3', items: [] },
    ], {
      'bot:judge:': (_, calls) => ({ items: [{ key: 'thread:T1', summary: 's', rationale: 'r',
        severity: 'warning', verdict: calls.at(-1).label.endsWith(':1') ? 'fix' : 'ask' }] }),
      'compare:': { cycle: 1, matches: [{ previous: 1, reason: 'the same defect' }] },
      'fix:review:': fixed({ commits: ['c'], pushed: true }),
      'gate:': GREEN,
    }),
  })
  const paused = await replay({})
  const asked = paused.result.needsInput[0].finding
  const resumed = await replay({ [asked]: 'Use 20' })
  check('a later answer leaves the earlier fixer prompt alone', resumed.result.stop === 'ready' &&
    promptAt(paused.calls, 'fix:review:1') === promptAt(resumed.calls, 'fix:review:1'), resumed.result.stop)
  check('and reaches the fixer of the asking cycle, though the defect came back', promptAt(resumed.calls, 'fix:review:2').includes(asked + ' => Use 20'))
}

// Approval can move a review body out of the current list while its question is outstanding.
{
  const old = { key: 'review:41', kind: 'review', source: 'bot', author: 'manki-review', version: 'old', outdated: true }
  const key = 'manki-review review 41 @c1.h1.old'
  const runOld = (fixedReply) => run({
    args: { ...BOT_ARGS, decisions: { [key]: 'Fix it' } },
    answer: botAnswer([{ state: 'approved', head: 'h1', items: [old] }, { state: 'approved', head: 'h2', items: [old] }], {
      'bot:judge:': { items: [{ key: old.key, verdict: 'reject', summary: 'already handled' }] },
      'fix:review:': fixedReply, 'gate:': GREEN,
    }),
  })
  const resumed = await runOld(fixed({ commits: ['h2'], pushed: true }))
  check('the earlier review survives an approval', resumed.result.stop === 'ready' &&
    promptAt(resumed.calls, 'fix:review:1').includes(key + ' => Fix it'))
  for (const title of ['manki-review review 41', 'manki-review review 4', 'unrecognised']) {
    const held = await runOld(fixed({ replyOwed: [{ title, reason: 'Draft reply' }] }))
    check('a shortened or unmatched reply stays outstanding: ' + title, held.result.stop === 'bot-pending' &&
      held.result.pending.join().includes('Draft reply'))
  }
  const stale = await run({
    args: { ...BOT_ARGS, decisions: { [key]: 'Fix it' } },
    answer: botAnswer([{ state: 'approved', head: 'h1', items: [{ ...old, version: 'edited' }] }], {
      'bot:judge:': { items: [{ key: old.key, verdict: 'fix', summary: 'different issue' }] },
    }),
  })
  check('an edit invalidates the answer even on an earlier bot body', stale.result.stop === 'needs-input')
}

for (const hostModel of [null, 'gpt-6.3-astra', 'Gemini 4 Neon']) {
  const args = { ...BOT_ARGS, hostModel, hostStamps: !!hostModel }
  const clean = { state: 'approved', head: 'h', items: [] }
  const suggestion = { key: THREAD_ALSO.key, verdict: 'fix', severity: 'suggestion',
    value: 'minor', summary: 'Add a cache', rationale: 'Optional optimization', reply: 'The only caller reads once.' }
  const runBot = (item, extra = {}) => run({
    args: { ...args, ...extra },
    answer: botAnswer([{ ...clean, items: [THREAD_ALSO] }, clean], {
      'bot:judge:': { items: [item] }, 'bot:reply:': fixed({ addressed: ['T2'] }),
      'fix:review:': fixed({ skipped: [{ title: 'coderabbitai thread T2 @c1.h.v1', reason: 'One read.' }] }),
      'gate:': GREEN,
    }),
  })
  const later = await runBot(suggestion)
  const reply = promptAt(later.calls, 'bot:reply:1')
  check((hostModel || 'Claude') + ' declines a suggestion without editing, then verifies approval',
    later.result.stop === 'ready' && later.result.followUps[0]?.includes('Add a cache') &&
    !later.labels.includes('fix:review:1') && reply.includes(suggestion.reply) && reply.includes('--decline') &&
    later.labels.includes('bot:confirm:1'), later.labels.join())
  const opted = await runBot(suggestion, { blockersOnly: false })
  const fix = promptAt(opted.calls, 'fix:review:1')
  check('the fixer independently checks opted-in work and may decline it',
    fix.includes('Try to disprove') && fix.includes('--decline') && opted.result.skipped.length === 1 &&
    opted.result.stop === 'ready' && !opted.result.commits.length)
  const useful = { ...suggestion, value: 'improves', summary: 'Test retry after a failed write',
    rationale: 'A small fixture exercises the real retry path.' }
  const early = await runBot(useful)
  check('a concrete improvement gets an independent assessment by default',
    promptAt(early.calls, 'fix:review:1').includes(useful.summary) && !early.result.followUps.length)
  const strict = await runBot(useful, { blockersOnly: true })
  check('explicit blockers only wins', strict.labels.includes('bot:reply:1'))
  const nit = await runBot({ ...suggestion, severity: 'nitpick' }, { blockersOnly: false })
  check('even an opt-in excludes nitpicks', nit.labels.includes('bot:reply:1') && !nit.labels.includes('fix:review:1'))
  for (const bad of [{ severity: undefined }, { reply: '' }]) {
    const incomplete = await runBot({ ...suggestion, ...bad })
    check('an incomplete judgment cannot edit or resolve', incomplete.result.stop === 'bot-pending' &&
      incomplete.labels.join() === 'bot:wait:1,bot:judge:1')
  }
}

{
  const heads = [1, 2, 3].map((i) => ({ state: 'changes', head: 'h' + i, items: [{ ...THREAD_BOT, key: 'thread:' + i }] }))
  heads[2].items.push(THREAD_ALSO)
  const improvement = (i) => ({ key: 'thread:' + i, verdict: 'fix', severity: 'suggestion', value: 'improves',
    summary: 'Clarify path ' + i, rationale: 'Makes the retry limit explicit.', reply: 'The limit is already covered.' })
  const { result, calls } = await run({
    args: BOT_ARGS,
    answer: botAnswer([...heads, { state: 'approved', head: 'h4', items: [] }], {
      'bot:judge:1': { items: [improvement(1)] }, 'bot:judge:2': { items: [improvement(2)] },
      'bot:judge:3': { items: [improvement(3), { ...improvement(4), key: THREAD_ALSO.key, value: 'simplifies',
        summary: 'Remove duplicate retry', rationale: 'The shared loop covers both cases.' }] },
      'compare:': DIFFERENT, 'gate:': GREEN,
      'fix:review:': (_, calls) => fixed({ commits: [calls.at(-1).label], pushed: true }),
    }),
  })
  const late = promptAt(calls, 'fix:review:3')
  check('only safe simplification clears the higher bar for suggestions after two rounds',
    result.stop === 'ready' && result.commits.length === 3 && late.includes('Remove duplicate retry') &&
    !late.includes('Clarify path 3') && result.followUps[0]?.includes('Clarify path 3'), result.stop)
}

console.log('\n73. An approving bot skips every local reviewer, and CI is the gate')
{
  const { result, labels, calls } = await run({
    args: BOT_ARGS,
    answer: botAnswer([{ state: 'approved', head: 'abcdef1234', draft: false, items: [] }], { 'gate:': GREEN }),
  })
  check('finished ready', result.stop === 'ready', 'stop=' + result.stop)
  check('confirmed the approval after the gate', labels.join(',') === 'bot:wait:1,gate:1,bot:confirm:1', labels.join(','))
  check('and retries only a failed read', /Once it exits 0, never run it again[\s\S]*after three failures in a row/.test(promptAt(calls, 'bot:confirm:1')))
  check('the first wait carries the opening stamp', /--phase review --cycle 1/.test(promptAt(calls, 'bot:wait:1')))
  check('the wait reads the head with the bot named', /converge-bot-review --repo o\/r --pr 7 --bot manki-review --check 'Manki' --also coderabbitai --root \/tmp\/fake-worktree --request '\/other review' --for-reply --brief --wait 270/.test(promptAt(calls, 'bot:wait:1')))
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
  check('bot review ignores local depth even at deep', labels.join() === 'bot:wait:1,gate:1,bot:confirm:1' && result.stop === 'ready', labels.join())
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
  check('and the history says so', result.history.includes('cycle 1: 1 review item(s) need your decision'), JSON.stringify(result.history))
  check('the judge reads the text of just those items', / --key thread:T1 --key thread:T2 --key review:99\n/.test(promptAt(calls, 'bot:judge:1')))
  check('the judge saw every item with its source', /thread:T1 \(bot, manki-review, thread\)[\s\S]*review:99 \(maintainer, zoco, review\)/.test(promptAt(calls, 'bot:judge:1')))
  check('the mixed batch asks before any edit or reply', !fix && !calls.some((c) => c.label.startsWith('bot:reply:')))
  const q = result.needsInput.find((n) => n.finding === 'zoco review 99 @c1.abc.abc123')
  check('the maintainer review became a question keyed on its id', !!q, JSON.stringify(result.needsInput))
  check('with fix, answer and leave options', q && q.options.map((o) => o.label).join('|') === 'Fix it|Answer in the thread|Leave it')
}

{
  const { calls } = await run({
    args: BOT_ARGS,
    answer: botAnswer(
      [
        { state: 'changes', head: 'abc', draft: false, items: [THREAD_BOT, THREAD_ALSO] },
        { state: 'approved', head: 'abd', draft: false, items: [] },
      ],
      {
        'bot:judge:': {
          items: [
            { key: 'thread:T1', verdict: 'fix', severity: 'warning', summary: 'requeue on a failed write', rationale: 'real' },
            { key: 'thread:T2', verdict: 'reject', summary: 'add a lock', rationale: 'already locked', reply: 'The map is behind `state` already.' },
          ],
        },
        'fix:review:': fixed({ addressed: ['manki-review thread T1'], commits: ['c1'], touchedFiles: ['src/a.rs'], pushed: true }),
        'gate:': GREEN,
      }
    ),
  })
  const fix = promptAt(calls, 'fix:review:1')
  check('the fixer got the bot item with its thread', /manki-review thread T1[\s\S]*Thread: T1 \(bot\)/.test(fix), fix)
  check('the fixer posts the reject reply after its push', /thread T2: "The map is behind `state` already\."/.test(fix) && fix.indexOf('push origin HEAD') < fix.indexOf('thread T2'))
  check('only declined bot threads can be resolved', fix.includes('--decline') && fix.includes('Never resolve a maintainer thread'))
}

{
  const { result, labels } = await run({
    args: BOT_ARGS,
    answer: botAnswer([{ state: 'changes', head: 'abc', draft: false, items: [THREAD_BOT, THREAD_ALSO] }], {
      'bot:judge:': { items: [{ key: 'thread:T1', severity: 'warning', verdict: 'fix', summary: 's', rationale: 'r' }] },
    }),
  })
  check('an item the judge left out needs a fresh check', result.stop === 'bot-pending' &&
    result.pending.join().includes('coderabbitai thread T2') && labels.join() === 'bot:wait:1,bot:judge:1', result.stop + ' ' + labels)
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
        'bot:judge:': { items: order.map((verdict) => ({ key: 'thread:T1', severity: 'warning', verdict, summary: 's', rationale: 'r', reply: 'no' })) },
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
    args: { ...BOT_ARGS, decisions: { 'zoco review 99 @c1.abc.old': 'Old', 'zoco review 99 @c1.abc.abc123': 'Leave it' } },
    answer: botAnswer(
      [
        { state: 'approved', head: 'abc', draft: false, items: [REVIEW_MAINT] },
        { state: 'approved', head: 'abd', draft: false, items: [] },
      ],
      {
        'bot:judge:': { items: [{ key: 'review:99', verdict: 'ask', summary: 'remember only the last peer', rationale: 'r' }] },
        'fix:review:': fixed({ skipped: [{ title: 'zoco review 99 @c1.abc.abc123', reason: 'left, as decided' }] }),
        'gate:': GREEN,
      }
    ),
  })
  check('the decision reached the fixer', /zoco review 99 @c1.abc.abc123 => Leave it/.test(promptAt(calls, 'fix:review:1')))
  check('and counts as applied', result.decisionsApplied.includes('zoco review 99 @c1.abc.abc123'), JSON.stringify(result.decisionsApplied))
  check('finished ready', result.stop === 'ready', 'stop=' + result.stop)
  check('the fixer is told where an answer to a review goes', /A review has no thread[\s\S]*list the item in `replyOwed`/.test(promptAt(calls, 'fix:review:1')))

  // The review stays open on GitHub after the fixer applied the decision, since nobody answered it there.
  const keptOpen = (second) =>
    run({
      args: { ...BOT_ARGS, decisions: { 'zoco review 99 @c1.abc.abc123': 'Keep the design and explain' } },
      answer: botAnswer([{ state: 'changes', head: 'abc', draft: false, items: [REVIEW_MAINT] }, second], {
        'bot:judge:': { items: [{ key: 'review:99', verdict: 'ask', summary: 'simplify the design', rationale: 'r' }] },
        'fix:review:': fixed({ skipped: [{ title: 'zoco review 99 @c1.abc.abc123', reason: 'Each piece covers a case the simpler shape drops.' }] }),
        'gate:': GREEN,
      }),
    })
  const held = await keptOpen({ state: 'held', head: 'pushed', draft: false, items: [REVIEW_MAINT] })
  check('a decided review still open is not a repeat', held.result.stop === 'bot-pending', 'stop=' + held.result.stop)
  check('and is not judged again', held.labels.join(',') === 'bot:wait:1,bot:judge:1,fix:review:1,bot:wait:2', held.labels.join(','))
  check(
    'the reply it is owed is outstanding, with the fixer draft',
    held.result.pending.some((p) => /^answer zoco review 99 @c1.abc.abc123 on GitHub.*drafted: Each piece covers/.test(p)),
    JSON.stringify(held.result.pending)
  )
  const approved = await keptOpen({ state: 'approved', head: 'abc', draft: false, items: [REVIEW_MAINT] })
  check('a pending maintainer reply keeps approval held', approved.result.stop === 'bot-pending', 'stop=' + approved.result.stop)
  check('with the owed reply outstanding', /Outstanding:[\s\S]*answer zoco review 99 @c1.abc.abc123/.test(approved.result.summaryBlock), approved.result.summaryBlock)

  for (const title of ['zoco review 99', 'review:99', '99']) {
    const followedUp = await run({
      args: { ...BOT_ARGS, decisions: { 'zoco review 99 @c1.abc.abc123': 'Explain it' }, fixDecisions: { 1: { 'zoco review 99 @c1.abc.abc123': 'Name the cases' } } },
      answer: botAnswer([{ state: 'held', head: 'abc', draft: false, items: [REVIEW_MAINT] }], {
        'bot:judge:': { items: [{ key: 'review:99', verdict: 'ask', summary: 'simplify the design', rationale: 'r' }] },
        'fix:review:': fixed({ needsInput: [{ finding: 'zoco review 99', title: 'How much detail?', question: 'How much?', why: 'w', options: [] }] }),
        'fix:decision:': fixed({ skipped: [{ title, reason: 'It covers a lost peer.' }] }),
      }),
    })
    check(
      'a draft from the follow-up fixer is outstanding too, named ' + title,
      followedUp.result.pending.some((p) => /^answer zoco review 99 @c1.abc.abc123 on GitHub.*Reply drafted: It covers a lost peer\./.test(p)),
      JSON.stringify(followedUp.result.pending)
    )
  }

  // The judge would call the thread a fix again in cycle 2, without the user's answer.
  for (const finding of ['manki-review thread T1', 'Manki-Review  Thread t1', 'T1', 'thread:T1']) {
    const askedByFixer = await run({
      args: { ...BOT_ARGS, fixDecisions: { 1: { 'manki-review thread T1 @c1.abc.v1': 'Leave it' } } },
      answer: botAnswer(
        [
          { state: 'changes', head: 'abc', draft: false, items: [THREAD_BOT] },
          { state: 'changes', head: 'abc', draft: false, items: [THREAD_BOT, THREAD_ALSO] },
          { state: 'approved', head: 'abd', draft: false, items: [THREAD_BOT] },
        ],
        {
          'bot:judge:': { items: ['T1', 'T2'].map((id) => ({ key: 'thread:' + id, verdict: 'fix', severity: 'warning', summary: 'fix ' + id, rationale: 'real' })) },
          'fix:review:1': fixed({ needsInput: [{ finding, title: 'Requeue it?', question: 'Requeue?', why: 'w', options: [] }] }),
          'fix:decision:1': fixed({ skipped: [{ title: 'manki-review thread T1', reason: 'A lost write is harmless here.' }] }),
          'compare:bot:': DIFFERENT,
          'fix:review:2': fixed({ addressed: ['coderabbitai thread T2'], commits: ['c1'], touchedFiles: ['src/a.rs'], pushed: true,
            replyOwed: [{ title: 'manki-review thread T1 @c1.abc.v1', reason: 'Left as decided.' }] }),
          'gate:': GREEN,
        }
      ),
    })
    for (const label of ['bot:judge:2', 'fix:review:2']) {
      const p = promptAt(askedByFixer.calls, label)
      const work = p.split('## Earlier user decisions')[0]
      check(label + ' gets the new item, not the one answered as ' + finding, /thread[: ]T2/.test(work) && !/manki-review thread T1|thread:T1 \(bot/.test(work), p)
    }
    const earlier = promptAt(askedByFixer.calls, 'fix:review:2').split('## Earlier user decisions')[1] || ''
    check('and the earlier answer says what it was about', earlier.includes('Why: fix T1. real') &&
      earlier.includes('The answered question: Requeue?'), earlier.slice(0, 600))
    check('leave it needs no reply for ' + finding + ', even when a later fixer lists one', askedByFixer.result.stop === 'ready', askedByFixer.result.stop)
  }

  const reviews = ['9', '99'].map((id) => ({ ...THREAD_BOT, key: 'review:' + id, kind: 'review' }))
  const contained = await run({
    args: { ...BOT_ARGS, fixDecisions: { 1: { 'manki-review review 99 @c1.abc.v1': 'Leave it' } } },
    answer: botAnswer(
      [
        { state: 'changes', head: 'abc', draft: false, items: reviews },
        { state: 'approved', head: 'abd', draft: false, items: [] },
      ],
      {
        'bot:judge:': { items: reviews.map(({ key }) => ({ key, verdict: 'fix', severity: 'warning', summary: 'fix ' + key, rationale: 'real' })) },
        'fix:review:1': fixed({ needsInput: [{ finding: 'review:99', title: 'Drop it?', question: 'Drop?', why: 'w', options: [] }] }),
        'fix:decision:1': fixed({ skipped: [{ title: 'manki-review review 99', reason: 'Left.' }] }),
        'gate:': GREEN,
      }
    ),
  })
  const followUp = promptAt(contained.calls, 'fix:decision:1')
  check('an id inside another id is not taken for it', /manki-review review 99/.test(followUp) && !/manki-review review 9\b/.test(followUp), followUp)

}

console.log('\n76. A draft the bot never started on, with nothing open, stops at once when nothing says how to ask')
{
  const { result, labels, calls } = await run({
    args: { ...BOT_ARGS, reviewBot: { ...BOT_ARGS.reviewBot, request: '/manki review' } },
    answer: botAnswer([{ state: 'missing', head: 'abc', draft: true, items: [] }], {}),
  })
  check('stopped bot-silent', result.stop === 'bot-silent', 'stop=' + result.stop)
  check('nothing ran but the wait', labels.join(',') === 'bot:wait:1', labels.join(','))
  check('a request the user posts still answers no maintainer', promptAt(calls, 'bot:wait:1').includes(" --request '/manki review'"))
  check('explains why the request was withheld', result.pending.join(' ').includes('Withheld /manki review'))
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
      { 'bot:request:': fixed({ addressed: ['/other review'] }), 'gate:': GREEN }
    ),
  })
  check('finished ready', result.stop === 'ready', 'stop=' + result.stop)
  check('asked, then waited again', labels.join(',') === 'bot:wait:1,bot:request:1,bot:wait:1:requested,gate:1,bot:confirm:1', labels.join(','))
  check('the request posts the configured comment', /gh pr comment 7 --repo o\/r --body '\/other review'/.test(promptAt(calls, 'bot:request:1')))
  check('the second wait waits through a missing check', /--wait 270 --requested/.test(promptAt(calls, 'bot:wait:1:requested')))
  const silent = await run({
    args: BOT_ARGS,
    answer: botAnswer([{ state: 'absent', head: 'abc', draft: false, items: [] }], { 'bot:request:': fixed({ addressed: ['x'] }) }),
  })
  check('a bot that still does not review stops, naming the request', silent.result.stop === 'bot-silent' && /even after \/other review/.test(silent.result.pending[0]), silent.result.pending[0])
}

console.log('\n77. A bot holding its approval with only rejects left replies, then stops held')
{
  const { result, labels, calls } = await run({
    args: BOT_ARGS,
    answer: botAnswer([{ state: 'held', head: 'abc', draft: false, items: [THREAD_BOT] }], {
      'bot:judge:': { items: [{ key: 'thread:T1', verdict: 'reject', summary: 's', rationale: 'r', reply: 'Covered by `x`.' }] },
      'bot:reply:': fixed({ addressed: ['T1'] }),
    }),
  })
  check('stopped bot-held', result.stop === 'bot-held', 'stop=' + result.stop)
  check('posted the reply without a fixer', labels.includes('bot:reply:1') && !labels.some((l) => l.startsWith('fix:')), labels.join(','))
  check('the reply agent got the text', /thread T1: "Covered by `x`\."/.test(promptAt(calls, 'bot:reply:1')))
  check('no gate on a held review', !labels.some((l) => l.startsWith('gate:')))
}

console.log('\n78. Draft status alone cannot explain a neutral review')
{
  const { result } = await run({
    args: BOT_ARGS,
    answer: botAnswer([{ state: 'held', head: 'abc', draft: true, items: [] }], { 'gate:': GREEN }),
  })
  check('the unknown hold stays blocking', result.stop === 'bot-held', result.stop)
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
        'bot:judge:': { items: [{ key: 'thread:T1', severity: 'warning', verdict: 'fix', summary: 's', rationale: 'r', file: 'src/a.rs' }] },
        'fix:review:': fixed({ addressed: ['x'], commits: ['c1'], touchedFiles: ['src/a.rs'], pushed: true }),
      }
    ),
  })
  check('waited again after the fix', labels.includes('bot:wait:2'), labels.join(','))
  check('only the first wait stamps', !/--phase review/.test(promptAt(calls, 'bot:wait:2')))
  check('stopped not-converging', result.stop === 'not-converging', 'stop=' + result.stop)
}

console.log('\n80. A fix that was not pushed stops, since the bot cannot review it')
{
  const { result } = await run({
    args: BOT_ARGS,
    answer: botAnswer([{ state: 'changes', head: 'a1', draft: false, items: [THREAD_BOT] }], {
      'bot:judge:': { items: [{ key: 'thread:T1', severity: 'warning', verdict: 'fix', summary: 's', rationale: 'r' }] },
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
      'bot:judge:': { items: [{ key: 'thread:T1', severity: 'warning', verdict: 'fix', summary: 's', rationale: 'r' }] },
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
  check('waited for the bot after the gate fix', labels.join(',') === 'bot:wait:1,gate:1,fix:gate:1,bot:wait:2,gate:2,bot:confirm:2', labels.join(','))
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
const REVIEW_BOT_EARLIER = { key: 'review:41', version: 'v41', source: 'bot', author: 'manki-review', kind: 'review' }

console.log('\n83. Items open before the bot reviewed the head are fixed first, and the push asks for the review')
{
  const { result, labels, calls } = await run({
    args: BOT_ARGS,
    answer: botAnswer(
      [
        { state: 'waiting', head: 'b1', draft: true, items: [THREAD_BOT, REVIEW_BOT_EARLIER] },
        { state: 'approved', head: 'b2', draft: true, items: [] },
      ],
      {
        'bot:judge:': {
          items: [
            { key: 'thread:T1', severity: 'warning', verdict: 'fix', summary: 'hedge with work queued', rationale: 'real', file: 'src/a.rs' },
            { key: 'review:41', verdict: 'reject', summary: 'the same warning', rationale: 'the thread carries it' },
          ],
        },
        'fix:review:': fixed({ addressed: ['manki-review thread T1'], commits: ['c1'], touchedFiles: ['src/a.rs'], pushed: true }),
        'gate:': GREEN,
      }
    ),
  })
  check('finished ready', result.stop === 'ready', 'stop=' + result.stop)
  check('judged and fixed before waiting again', labels.join(',') === 'bot:wait:1,bot:judge:1,fix:review:1,bot:wait:2,gate:2,bot:confirm:2', labels.join(','))
  check('the first wait ends on an open item', /--wait 270 --open-items/.test(promptAt(calls, 'bot:wait:1')) && /`items` contains a current item/.test(promptAt(calls, 'bot:wait:1')))
  check('a later wait does not', !/--open-items|`items` not empty/.test(promptAt(calls, 'bot:wait:2')))
  check('the judge and the fixer still find it once the bot reviews the head',
    ['bot:judge:1', 'fix:review:1'].every((l) => /(?:JSON:\n\n  |Before editing, run )python3 [^\n]*--for-reply/.test(promptAt(calls, l))) &&
      promptAt(calls, 'bot:wait:1').includes('--for-reply'))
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
        'bot:judge:': { items: [{ key: 'thread:T1', severity: 'warning', verdict: 'fix', summary: 's', rationale: 'r', file: 'src/a.rs' }] },
        'fix:review:': fixed({ addressed: ['x'], commits: ['c1'], touchedFiles: ['src/a.rs'], pushed: true }),
        'bot:request:': fixed({ addressed: ['/other review'] }),
        'gate:': GREEN,
      }
    ),
  })
  check('finished ready', result.stop === 'ready', 'stop=' + result.stop)
  check(
    'fixed, then asked for the review of the fix',
    labels.join(',') === 'bot:wait:1,bot:judge:1,fix:review:1,bot:wait:2,bot:request:2,bot:wait:2:requested,gate:2,bot:confirm:2',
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
        'bot:reply:': fixed({ addressed: ['T1'] }),
        'gate:': GREEN,
      }
    ),
  })
  check('finished ready', result.stop === 'ready', 'stop=' + result.stop)
  check('replied, then waited for the bot', labels.join(',') === 'bot:wait:1,bot:judge:1,bot:reply:1,bot:wait:2,gate:2,bot:confirm:2', labels.join(','))
  check('the wait after no fixer stamps its cycle', /--phase review --cycle 2/.test(promptAt(calls, 'bot:wait:2')))
}

console.log('\n85a. An item rejected without a reply before the bot reviewed is not judged again')
{
  const review = { key: 'review:8', source: 'also', author: 'coderabbitai', kind: 'review', version: 'v8' }
  const { result, labels } = await run({
    args: BOT_ARGS,
    answer: botAnswer([{ state: 'waiting', head: 'b1', items: [review] }, { state: 'approved', head: 'b1', items: [review] }], {
      'bot:judge:': { items: [{ key: 'review:8', verdict: 'reject', summary: 's', rationale: 'r' }] },
      'gate:': GREEN,
    }),
  })
  check('stays dismissed', result.stop === 'ready' &&
    labels.join(',') === 'bot:wait:1,bot:judge:1,bot:wait:2,gate:2,bot:confirm:2', result.stop + ' ' + labels)
}

console.log('\n86. Paths that hold a space are quoted in every command, and ordinary ones stay bare')
{
  const answer = botAnswer(
    [
      { state: 'changes', head: 'b1', draft: false, items: [THREAD_BOT] },
      { state: 'approved', head: 'c1', draft: false, items: [] },
    ],
    {
      'bot:judge:': { items: [{ key: 'thread:T1', severity: 'warning', verdict: 'fix', summary: 's', rationale: 'r', file: 'src/a.rs' }] },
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

console.log('\n88. A shared path prefix cannot stop fixes for different verdict blockers')
{
  const path = '[warning] packages/client/src/features/documents/editor/components/DocumentPicker.tsx:123'
  const old = path + '54 — A pending write updates the wrong document after a switch.'
  const fresh = path + '42 — A pending write closes a newly opened picker.'
  const other = 'Saving a new document loses its title.'
  const verdictRun = (first, second, comparison) =>
    run({
      args: BASE_ARGS,
      answer: (label, prompt, calls) => {
        if (label === 'triage') return SUBTLE
        if (label.startsWith('scan:')) return { findings: [] }
        if (label.startsWith('verdict:')) {
          const blockers = [first, second][fixesSoFar(calls)]
          return blockers ? { ...READY_VERDICT, verdict: 'ADDRESS_FIRST', blockers, summary: 'Fix before publishing' } : READY_VERDICT
        }
        if (label === 'compare:verdict:2') return comparison
        if (label.startsWith('fix:verdict:')) return fixed({ addressed: ['x'], commits: ['abc'] })
        if (label.startsWith('gate:')) return GREEN
        return undefined
      },
    })

  const grown = await verdictRun([old], [fresh, other])
  const fix = promptOf(grown.calls, 'fix:verdict:2')
  check('a larger batch goes straight to the fixer', fix.includes(fresh) && fix.includes(other) && grown.result.stop === 'ready')
  const shrunk = await verdictRun([old, other], [old])
  check('a shrinking batch is progress', shrunk.result.stop === 'ready')
  const vague = await verdictRun([], [], DIFFERENT)
  check('identical summaries alone need evidence', vague.labels.includes('compare:verdict:2') && vague.result.stop === 'ready')
  const changed = await verdictRun([old], [fresh], DIFFERENT)
  const comparison = promptOf(changed.calls, 'compare:verdict:2')
  check('the judge gets both complete descriptions', comparison.includes(old) && comparison.includes(fresh))
  check('a different cause gets its own fix', changed.labels.includes('fix:verdict:2') && changed.result.stop === 'ready')
  check('the verdict still reads cold', promptOf(changed.calls, 'verdict:1') === promptOf(changed.calls, 'verdict:2'))

  const exact = await verdictRun([old], [old])
  check('identical reports stop without another agent', exact.result.stop === 'not-converging' && !exact.labels.includes('fix:verdict:2'))
  check('the summary names the earlier cycle', exact.result.summaryBlock.includes('identical to cycle 1'))
  const cause = 'The queued write uses the active document after the user switches.'
  const reworded = ['A new file loses its name on save.', 'src/save.ts:5 — After switching, the queued edit reaches the new document.']
  const a = { previous: 2, reason: 'The first save drops the document title.' }
  const b = { previous: 1, reason: cause }
  const same = await verdictRun([old, other], reworded, { cycle: 1, matches: [a, b] })
  check('a complete reordered match stops', same.result.stop === 'not-converging' && !same.labels.includes('fix:verdict:2'))
  check('the stop shows the evidence and current reports', same.result.summaryBlock.includes(cause) && same.result.pending.join() === reworded.join())

  for (const [name, reply] of [
    ['unavailable', null],
    ['unknown cycle', { cycle: 9, matches: [a, b] }],
    ['partial', { cycle: 1, matches: [a] }],
    ['reused item', { cycle: 1, matches: [a, a] }],
    ['out of range', { cycle: 1, matches: [a, { ...b, previous: 3 }] }],
    ['unsupported', { cycle: 1, matches: [a, { ...b, reason: ' ' }] }],
  ]) {
    const mixed = await verdictRun([old, other], [old, fresh], reply)
    check(name + ' comparison keeps the new work', mixed.result.stop === 'ready' && promptOf(mixed.calls, 'fix:verdict:2').includes(fresh))
  }
}

console.log('\n89. A review title or gate summary alone cannot establish a repeat')
{
  const title = 'The editor displays the wrong document after an asynchronous operation'
  const reports = [
    [finding({ title, rationale: 'A save replaces the open file.' }), finding({ title: title + ' ends', rationale: 'A fetch loses focus.' })],
    [finding({ title, rationale: 'Undo overwrites an edit.' }), finding({ title: title + ' ends', rationale: 'Closing a tab drops edits.' })],
  ]
  const { calls, result } = await run({
    args: BASE_ARGS,
    answer: (label, prompt, calls) => {
      if (label === 'triage') return SUBTLE
      if (label.startsWith('scan:')) return { findings: reports[fixesSoFar(calls)] || [] }
      if (label === 'judge') return upholdAll(prompt)
      if (label.startsWith('compare:')) return DIFFERENT
      if (label.startsWith('fix:')) return fixed({ addressed: ['x'], commits: ['abc'] })
      if (label.startsWith('verdict:')) return READY_VERDICT
      if (label === 'gate:3') return { passed: false, summary: 'Unit tests failed', failures: ['save failed'] }
      if (label === 'gate:4') return { passed: false, summary: 'Unit tests failed', failures: ['rename failed'] }
      if (label === 'gate:5') return GREEN
      return undefined
    },
  })
  check('both long titles reach each fixer', reports.every((batch, i) => batch.every((f) => promptOf(calls, 'fix:review:' + (i + 1)).includes(f.rationale))))
  check('the comparison sees both sets of causes', reports.flat().every((f) => promptOf(calls, 'compare:review:2').includes(f.rationale)))
  const gate = promptOf(calls, 'compare:gate:4')
  check('both failures reach the judge', gate.includes('save failed') && gate.includes('rename failed'))
  check('the second gate failure gets a fix', promptOf(calls, 'fix:gate:4').includes('rename failed') && result.stop === 'ready')
}

console.log('\nExtra rules reach the agents that judge or edit, and no other')
{
  const rules = 'Every reply names the platform.'
  const has = (calls) => (by) => {
    const asked = calls.filter((c) => c.label.startsWith(by))
    return asked.length > 0 && asked.every((c) => c.prompt.includes(rules))
  }
  const { result, calls } = await run({
    args: { ...BASE_ARGS, rules },
    answer: (label, _prompt, calls) => {
      if (label === 'triage') return { trivial: false, why: 'w', nature: 'n' }
      if (label.startsWith('scan:'))
        return { findings: calls.some((c) => c.label.startsWith('fix:')) ? [] : [finding({ title: 'one' })] }
      if (label === 'judge') return { verdicts: [{ index: 1, refuted: false, reason: 'real' }] }
      if (label.startsWith('fix:')) return fixed({ addressed: ['one'], commits: ['abc'], touchedFiles: ['src/a.ts'] })
      if (label.startsWith('verdict:')) return READY_VERDICT
      if (label.startsWith('gate:')) return GREEN
      return undefined
    },
  })
  check('finished ready', result.stop === 'ready', 'stop=' + result.stop)
  check('each reviewer, judge and fixer has them', ['scan:', 'judge', 'fix:review:', 'verdict:'].every(has(calls)))
  const without = calls.filter((c) => c.label === 'triage' || c.label.startsWith('gate:'))
  check('triage and the gate do not', without.length === 2 && !without.some((c) => c.prompt.includes(rules)))

  const deep = await run({
    args: { ...BASE_ARGS, depth: 'deep', rules },
    answer: (label) => {
      if (label === 'classify') return null
      if (label.startsWith('scan:')) return { findings: [finding({ title: 'one' })] }
      if (label.startsWith('verify:')) return { verdicts: [{ index: 1, refuted: true, reason: 'not real' }] }
      if (label.startsWith('verdict:')) return READY_VERDICT
      if (label.startsWith('gate:')) return GREEN
      return undefined
    },
  })
  check('the deep run finished ready', deep.result.stop === 'ready', 'stop=' + deep.result.stop)
  check(
    'both correctness reviewers and each refuter have them',
    ['scan:correctness:opus', 'scan:correctness:sonnet', 'verify:'].every(has(deep.calls)),
    deep.labels.join()
  )

  const bot = await run({
    args: { ...BOT_ARGS, rules },
    answer: botAnswer(
      [
        { state: 'changes', head: 'b1', draft: false, items: [THREAD_BOT] },
        { state: 'approved', head: 'c1', draft: false, items: [] },
      ],
      {
        'bot:judge:': { items: [{ key: 'thread:T1', severity: 'warning', verdict: 'fix', summary: 's', rationale: 'r', file: 'src/a.rs' }] },
        'fix:review:': fixed({ addressed: ['x'], commits: ['c1'], touchedFiles: ['src/a.rs'], pushed: true }),
        'gate:': GREEN,
      }
    ),
  })
  check('the bot run finished ready', bot.result.stop === 'ready', 'stop=' + bot.result.stop)
  check('the judge and the fixer of review items have them', ['bot:judge:', 'fix:review:'].every(has(bot.calls)), bot.labels.join())

  let verdicts = 0
  let gates = 0
  const ask = { title: 'one', question: 'which way?', why: 'w', options: [{ label: 'a', consequence: 'b' }] }
  const sentBack = await run({
    args: { ...BASE_ARGS, rules, fixDecisions: { 1: { one: 'Use 20' } } },
    answer: (label, _prompt, calls) => {
      if (label === 'triage') return { trivial: false, why: 'w', nature: 'n' }
      if (label.startsWith('scan:'))
        return { findings: calls.some((c) => c.label.startsWith('fix:')) ? [] : [finding({ title: 'one' })] }
      if (label === 'judge') return { verdicts: [{ index: 1, refuted: false, reason: 'real' }] }
      if (label.startsWith('fix:review:')) return fixed({ commits: ['abc'], needsInput: [ask] })
      if (label.startsWith('verdict:'))
        return ++verdicts === 1 ? { ...READY_VERDICT, verdict: 'ADDRESS_FIRST', summary: 's', blockers: ['[critical] b'] } : READY_VERDICT
      if (label.startsWith('gate:')) return ++gates === 1 ? { passed: false, summary: 'a test failed', failures: ['AssertionError'] } : GREEN
      if (label.startsWith('fix:')) return fixed({ addressed: ['x'], commits: ['abc'], touchedFiles: ['src/a.ts'] })
      return undefined
    },
  })
  check('the run sent back twice finished ready', sentBack.result.stop === 'ready', 'stop=' + sentBack.result.stop)
  check(
    'every other fixer and the design reviewer have them',
    ['fix:decision:', 'fix:verdict:', 'fix:gate:', 'simplify:'].every(has(sentBack.calls)),
    sentBack.labels.join()
  )
}

console.log(failures === 0 ? '\nALL PASS\n' : '\n' + failures + ' FAILURE(S)\n')
process.exit(failures === 0 ? 0 : 1)
