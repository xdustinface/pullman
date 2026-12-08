export const meta = {
  name: 'converge',
  description: 'Review and fix a branch until the verdict is READY and the gate is green',
  whenToUse: 'After implementing a branch, to drive it to a merge-ready state without supervision.',
  phases: [
    { title: 'Review', detail: 'triage, then one or two finders over every concern area' },
    { title: 'Verify', detail: 'an independent judge rules on the merged findings' },
    { title: 'Fix', detail: 'one agent, sequential, pushes its own commits' },
    { title: 'Verdict', detail: 'adversarial review of the settled tree' },
    { title: 'Gate', detail: 'the full verification run, once the verdict says READY' },
  ],
}

// ---------------------------------------------------------------------------
// Inputs
// ---------------------------------------------------------------------------

const R = '/Users/kevin/GIT/claude/rubrics'

// A caller's args can arrive JSON-encoded rather than as a value, and reading `.cwd` off a string
// yields undefined for every field at once. That failure is silent and total: the reviewers get
// `git -C undefined`, the gate branch is skipped as "not requested", and the run still returns a
// READY verdict nobody should trust. Normalise first, then refuse to start without a target.
const A = typeof args === 'string' ? JSON.parse(args) : args || {}

const cwd = A.cwd
const base = A.base

// A review bot on GitHub that does this run's reviewing, in place of the finders, the judge and the
// verdict: the `review_bot` object `pullman context --json` prints, plus the pull request's `pr`.
// `login` is the bot whose review the run waits for, and `check` the check run it reports its
// verdict through. `also` names bots read when they have spoken but never waited for. `ci_skip`
// names checks the CI gate leaves out besides `check`, such as one that waits on a human.
// `request` is the comment that asks the bot to review a head it has not reviewed on its own.
// Null runs the local review as usual.
const BOT = (() => {
  const b = A.reviewBot
  if (!b) return null
  const also = Array.isArray(b.also) ? b.also : []
  const ciSkip = Array.isArray(b.ci_skip) ? b.ci_skip : []
  const request = b.request || null
  const words = [b.repo, b.login, b.check, ...also, ...ciSkip, ...(request ? [request] : [])]
  if (!b.repo || !b.login || !b.check || !(Number(b.pr) > 0) || words.some((w) => !w || /['\n]/.test(String(w)))) {
    throw new Error(
      'converge: reviewBot needs repo, pr, login and check, none holding a quote or a newline, got ' + JSON.stringify(b)
    )
  }
  return { repo: b.repo, pr: Number(b.pr), login: b.login, check: b.check, also, ciSkip, request }
})()

// The CI gate a review-bot run uses when the caller passes `gate: 'ci'`: GitHub's own checks on the
// pushed head, less the bot's check and `ciSkip`. The bot reviews, CI builds and tests.
const CI_GATE = BOT
  ? `python3 /Users/kevin/GIT/claude/scripts/converge-ci.py --repo ${BOT.repo} --pr ${BOT.pr} --root ${cwd}` +
    [BOT.check, ...BOT.ciSkip].map((c) => ` --skip '${c}'`).join('')
  : null
const gateCmd = A.gate === 'ci' && CI_GATE ? CI_GATE : A.gate

// The same gate taken in watchable steps, where the repo offers them: the JSON its gate script prints
// for `plan` (Patchly's `scripts/gate.sh plan`), resolved by the caller. A start that runs the
// up-front checks and hands the halves to a detached supervisor, a wait that returns each time a half
// finishes, and a verdict. Each half then lands in /workflows as its own row and log line instead of
// one opaque agent blocking for the whole run. Anything malformed falls back to the single command,
// which is what every repo without such a script gets.
const parseGateSteps = (raw) => {
  let p = raw
  if (typeof p === 'string') {
    try {
      p = JSON.parse(p)
    } catch {
      return null
    }
  }
  if (!p || typeof p !== 'object') return null
  const cmd = (k) => typeof p[k] === 'string' && p[k].trim() !== ''
  if (!cmd('start') || !cmd('wait') || !cmd('verdict')) return null
  if (!Array.isArray(p.halves) || !p.halves.length || !p.halves.every((h) => typeof h === 'string' && h)) return null
  // The env var a start reads as a request for the full tier, with the reason as its value.
  const fullOptIn = typeof p.full_opt_in === 'string' && /^[A-Z_][A-Z0-9_]*$/.test(p.full_opt_in) ? p.full_opt_in : null
  return { start: p.start, wait: p.wait, verdict: p.verdict, halves: p.halves, fullOptIn }
}
const gateSteps = BOT ? null : parseGateSteps(A.gateSteps)
const blockersOnly = A.blockersOnly !== false

// The branch's own file list, from `git diff --name-only <base>...HEAD`, taken by the CALLER before
// the run starts. It is the baseline for the scope guard below, and it has to be an input rather
// than something an agent derives, for one reason: a fixer re-deriving it on a resume reads a HEAD
// that already contains the widening the guard exists to catch, so the baseline absorbs the
// violation and the guard goes permanently blind on exactly the resume its own escalation created.
// The caller therefore passes the identical array back on every resume and never recomputes it.
const branchFiles = Array.isArray(A.branchFiles) ? A.branchFiles : null

// Which top-level containers hold sibling deliverables a branch must not silently cross between.
// Narrow on purpose. A fix reaching a doc, a lockfile, a shared crate or a design token is routine
// and often exactly what a repo's own rules demand, so a generic "any directory the branch has not
// touched" guard spends its interruptions fighting those rules until someone stops reading it.
const territories = Array.isArray(A.territories) && A.territories.length ? A.territories : ['apps']

if (!cwd || !base) {
  throw new Error(
    'converge: cwd and base are required, got cwd=' +
      JSON.stringify(cwd) +
      ' base=' +
      JSON.stringify(base) +
      '. A run without them reviews nothing and its verdict is meaningless.'
  )
}

// Cycles this run may spend without asking. A cycle is one full pass: review, then the verdict once
// review is clean, then the gate once the verdict says READY. Not one agent, one lap of the loop.
//
// Five, so a branch that needs a few laps finishes on its own rather than stopping to ask. Most runs
// still settle on the first cycle and never spend the rest: an unspent cycle costs nothing, since the
// loop exits on READY. The identical-repeat check is what catches a branch that is genuinely not
// converging, not the cap, and `approvedCycles` extends it for the runs that need more.
const CYCLE_CAP = A.cycleCap || 5
// Extra cycles the user has already approved on a previous return. Added to the cap, not reset,
// so approving twice gives 5 + n + m and the history stays visible in the result.
const approvedCycles = A.approvedCycles || 0
const budget = CYCLE_CAP + approvedCycles

// How much review to buy. THIS IS THE COST DIAL.
//
// Measured on one real run of a normal branch, the old per-area fan-out spent 813k tokens and ~8
// minutes on the review phase alone: 6 agents at 126k-166k each, plus 87k for the classifier that
// only decided which of them to run. A reviewer reading a real diff is not the ~30k a do-nothing
// agent costs, so agent count multiplies a six-figure number. Six agents each reading the same
// diff pay for that diff six times, and packing them into three still pays three times.
//
// Three questions set it, because cost has three dimensions and one answer cannot name them all:
//
//   DEPTH    — which apparatus runs. `quick` one self-refuting agent, `standard` finders plus an
//              independent judge, `deep` the fan-out.
//   STRENGTH — how strong those readers are. Sonnet or Opus.
//   PAIRING  — whether `standard` runs a SECOND finder on a different model.
//
// Asking only the first is what made this dial useless in practice. Every rung it could reach was
// an Opus rung, so a change that plainly needed a second pair of eyes but no reasoning about
// control flow had nowhere to land: triage's only lever was to drop to ONE reader, which is the
// wrong economy to make on a real code change. Measured across 350 runs, triage answered `quick`
// five times — 1.4% — and every one was documentation, copy or a regenerated fixture. Anything
// touching code took the full Opus shape whether or not a model needed to reason about it.
//
//                  plain (checklist work)            subtle (needs reasoning)
//   trivial        1 Sonnet, self-refuting           1 Opus, self-refuting
//   not trivial    Sonnet finder + Sonnet judge      Opus finder + Opus judge        (unpaired)
//                                                    Opus + Sonnet finders + judge   (paired)
//
//   deep           the full apparatus, always Opus-tiered: classifier, correctness paired,
//                  remaining areas packed by tier, an independent refuter per area. Caller-forced
//                  only, for a branch where a missed defect is expensive.
//
// The subtle column is the shape rubrics/model-tiers.md argues for, applied ONCE across every area
// rather than six times per area. The two models fail differently, so agreement is real evidence
// and disagreement is information — and paying for that costs one extra finder, not five.
//
// The plain column keeps the independent judge and spends nothing on Opus. That is the trade the
// old dial could not express: the judge is what stops a finder grading its own work, and it is
// worth more on a real code change than a stronger model reading alone. Dropping to one finder
// there is not a loss of the second read, only of the second MODEL's read, which is what the
// agreement signal costs and what a checklist diff has least use for.
//
// PAIRING is a third axis because reader count was never really on the first one. `trivial` only
// ever selected `quick`, so inside `standard` the finder COUNT fell out of `strength` alone —
// `opus` meant two finders and `sonnet` meant one. The cell a real code change most often wants,
// "reason about this properly, but a second model has nothing to add here", could not be reached
// at all: anything answering `subtle: true` bought two finders whether or not the second earned
// its place. Measured over 606 standard/opus runs, that was every run but one.
//
// It is NOT an invitation to drop the second finder as a saving, and the numbers say why. Over
// those same 606 runs, 27.5% of all findings that survived the judge were raised by the SONNET
// finder alone and never independently by Opus, against 63.5% Opus-only and 9.0% both. The judge
// reads real code and upheld the Sonnet-only ones at close to Opus's own rate, so they are real
// defects rather than noise, and the two finders cost within 4% of each other. The second reader
// earns its bill on code that can reach a user. This axis exists to spend it there instead of
// everywhere, so it fails towards pairing on every unclear path.
const DEPTHS = ['quick', 'standard', 'deep']
const STRENGTHS = ['sonnet', 'opus']

// An explicit depth from the caller wins and skips triage entirely. Strength can be pinned on its
// own, so a caller may buy two readers cheaply, or one strong one, without naming the other axis.
const forcedDepth = DEPTHS.includes(A.depth) ? A.depth : null
const forcedStrength = STRENGTHS.includes(A.strength) ? A.strength : null
// Pairing is a boolean rather than a member of a list, so it is pinned only by an actual boolean.
// Anything else — absent, a string, null — leaves the decision to triage.
const forcedPairing = typeof A.paired === 'boolean' ? A.paired : null

// Answers the user gave on a previous escalation, keyed by finding title.
const decisions = A.decisions || {}

// The pid whose death means this run died. The caller passes its own Claude Code
// session pid, which outlives every agent here. Without it the board cannot tell a
// run still working from one that died where it stood.
const ownerPid = A.ownerPid || null
const STAMP = '/Users/kevin/GIT/claude/scripts/converge-stamp.sh'

// A READY verdict an earlier run gave this same change, read back by the caller with
// `converge-ready.sh read`. The run skips the review it already paid for. On an identical tree it
// starts at the gate. When the base moved under the change, it re-takes the verdict first, so the
// rebased tree gets one cold read. Only an explicit `baseMoved: false` skips that read.
// Anything short of a complete READY verdict is ignored and the run reviews as usual.
const READY_RECORD = '/Users/kevin/GIT/claude/scripts/converge-ready.sh'

const priorVerdict =
  !BOT &&
  A.priorVerdict &&
  A.priorVerdict.verdict === 'READY' &&
  ['summary', 'whatThisDoes', 'whatToTest'].every((k) => typeof A.priorVerdict[k] === 'string' && A.priorVerdict[k])
    ? A.priorVerdict
    : null
const priorTreeUnchanged = !!priorVerdict && priorVerdict.baseMoved === false

// The wait on a backgrounded command, as a script rather than a loop typed into the Bash call. Patchly's
// lane guard reads the command text and bans a loop beside a `sleep` and any of `tail`, `top` or `ps`,
// and an agent reading the log in the same call, or a worktree path holding such a word, supplies one.
const WAIT = 'bash /Users/kevin/GIT/claude/scripts/converge-wait.sh'
const WAIT_RULES = `The script sleeps inside the shell, so the whole wait is ONE round trip however long the command
takes, and it returns after about four and a half minutes, under the prompt cache's five-minute
lifetime, so the next call reads your context from cache. \`__CONVERGE_STILL_RUNNING\`
means the command outlived the call and is untouched, so run the identical wait again, as many times
as it takes.

Wait only through that script. Never type a \`while\` or \`until\` loop with a \`sleep\` into a Bash call:
Patchly's lane guard refuses that shape whenever the same command text also holds a word like \`tail\`,
\`top\` or \`ps\`, and an output path naming the worktree can supply one without you writing it. Never
\`echo waiting\` or \`sleep\` as separate Bash calls either, since each is a full API round trip carrying
your whole context. Do NOT wait with \`tail -f <log> | grep -m1\`: \`tail -f\` only learns its pipe is
gone when it next writes, and a finished command writes nothing more, so the pipeline never exits and
every retry leaks another \`tail\`. That has already cost one run fifty minutes on a gate that had
finished.`

// ---------------------------------------------------------------------------
// Board stamps: folded into an agent that was going to run anyway, never their own
//
// A stamp is one shell command, but a workflow script cannot run one, so a dedicated stamp agent
// costs a full agent — and an agent is never cheap. It loads the repo's CLAUDE.md, the global rules
// and every tool schema before it reads its own prompt. Measured on this repo that is ~30k tokens
// for an agent that reads nothing and edits nothing, and the Patchly CLAUDE.md alone is ~24k of it.
//
// So NO phase spawns an agent to stamp. Every stamp rides on an agent already running:
//
// - `review` cycle 1  -> triage, the first thing this run does anyway (or `deep`'s classifier, or,
//                        when a caller forced the depth so neither ran, the first finder).
// - `review` cycle N+1 -> the fixer, as its last action. A fixer finishing means review is next.
// - `fix`, `gate`, `verdict` -> the agent about to do that work, as its first action.
//
// The verdict carries its own stamp WITHOUT a cycle number, and a finder carries one only in the
// forced-depth case above, on the same terms. Their prompts must stay byte-identical and free of
// anything naming a cycle, per the clean-context rule in rubrics/finding-format.md: `--cycle N`
// would tell a reviewer it is re-reviewing, which is exactly the bias that rule exists to prevent.
// The board reads the cycle from the fix and gate stamps, which do carry it.
//
// Bookkeeping must never fail a run, so a folded stamp is always framed as ignorable and its
// outcome is never read.
//
// A stamp is part of the prompt of the agent carrying it, and `resumeFromRunId` keys its cache on
// the prompt, replaying the longest unchanged PREFIX. So a stamp may name only facts that a resume
// cannot change, or it silently turns every resume into a full re-run. `--budget` was exactly that:
// approving more cycles rewrote the budget, which rewrote the first stamped agent's prompt, which
// invalidated the whole prefix — a run resumed to spend one more cycle re-ran from triage instead.
// The caller stamps the budget and the gate kind once before launching, and converge-stamp.sh
// preserves both across stamps that do not name them. `--pid` is safe only because a resume is same-session by definition.
// ---------------------------------------------------------------------------

const stampCmd = (ph, cyc, scope, areas) =>
  `bash ${STAMP} --root ${cwd} --phase ${ph}${cyc ? ' --cycle ' + cyc : ''}${
    ownerPid ? ' --pid ' + ownerPid : ''
  } --scope '${scope}' --areas '${areas}'`

// Prepended to an agent that was going to run anyway.
const stampFirstCmd = (cmd) => `Before anything else, run this one command:

${cmd}

It records progress for an ops board. It is bookkeeping, not part of the work described below, and
its outcome is not your concern: run it once, ignore what it prints, never investigate or retry it,
then carry on. Do not mention it in your result.

`

// Appended to an agent that was going to run anyway.
const stampLastCmd = (cmd, when) => `

Finally, ${when} run this one command:

${cmd}

It records progress for an ops board. Same rules as the bookkeeping command above: run it, ignore
what it prints, never investigate or retry it, and do not mention it in your result.`

// ---------------------------------------------------------------------------
// Base check: a conflicting branch is never converged
//
// The prologue brings the branch current before the loop, but a run takes half an hour or more and
// the base keeps moving. Once the branch conflicts with it, every later step works on a tree the
// conflict resolution is about to rewrite: the review reads code that will change, the fixer commits
// onto it, and the gate verifies a tree that will never merge. So the loop asks between steps and
// stops the moment the answer is CONFLICT, handing the rebase back to the caller.
//
// Like the stamps, the check rides on an agent already running rather than costing one of its own:
// every fixer as its last action, which covers each fix-to-review transition, and the gate before it
// starts, which keeps a build slot off a tree that has to be rebased first. The finders and the
// verdict never carry it, so their prompts stay byte-identical and say nothing about a run in
// progress. Only a real conflict stops a run. A branch merely behind its base still merges, and the
// reviews already paid for stay valid.
// ---------------------------------------------------------------------------

const BASE_CHECK = `bash /Users/kevin/GIT/claude/scripts/converge-base-check.sh --root ${cwd} --base ${base}`

const BASE_CHECK_RULES = `Exit 1 prints \`base-check: CONFLICT\` and one \`conflict: <file>\` line per file: report
\`baseConflict: true\` and those files, without the prefix, as \`conflictFiles\`. Any other exit is
\`baseConflict: false\`, including exit 2, which means the check could not tell. Never rebase, merge
or resolve anything yourself, whatever it prints: a rebase rewrites the commits this run is tracking,
so the run stops and hands it to someone who reviews the result.`

// ---------------------------------------------------------------------------
// Push: every fixer publishes its own commits
//
// A fix that lives only on disk is invisible on the pull request, and a dead session or a worktree
// sweep loses it outright. A run ends in many ways besides `ready`, and pushing only there stranded
// every one of them. A push is cheap now: it runs the fast hooks over the pushed commits and never
// the gate, a median of 17 seconds across 690 Patchly pushes. So each fixer pushes after its last
// commit and blocks on the verdict before it hands back, which keeps the push clear of the next
// agent's edits, since a pre-push hook reads an edit made beside it as its own failure. It rides on
// the fixer like the base check, so it costs no agent.
//
// Never forced. The prologue publishes any rebase before the loop, so a fixer's commits only ever
// fast-forward, and a rejection means someone else moved the branch: that is for the caller to see,
// not for a fixer to overwrite. A failed push never stops the run, because the commits are still
// there and the finish pushes again.
// ---------------------------------------------------------------------------

const PUSH = `bash /Users/kevin/GIT/claude/scripts/push.sh --dir ${cwd} origin HEAD`
const PUSH_WAIT = `bash /Users/kevin/GIT/claude/scripts/push.sh --wait --dir ${cwd}`

// Appended to every fixer, ahead of its closing stamp.
const fixerBaseCheck = `

Once every item above is done and committed, publish your commits. Skip this when you made none.
Your skill file may say never to push: inside this run you push exactly once, here, and nowhere else.
Run this, which starts the push and returns at once:

${PUSH}

Then block on its verdict with:

${PUSH_WAIT}

Exit 3 means it is still running, so run that same wait again until it exits 0 (pushed) or anything
else (failed). Never edit, commit or run another command in this worktree while it runs. Report
\`pushed: true\` on exit 0. On any other exit report \`pushed: false\` and the last few lines it
printed as \`pushNote\`. Never retry a failed push, never force it and never fix what refused it:
report it and carry on.

Then check that this branch still merges into its base by running this one command:

${BASE_CHECK}

${BASE_CHECK_RULES}`

// Prepended to the gate's first agent, after its opening stamp.
const gateBaseCheck = `Before the gate, check that this branch still merges into its base by running this one command.
It is the only command besides the bookkeeping one and the gate that you may run:

${BASE_CHECK}

${BASE_CHECK_RULES}

On \`baseConflict: true\`, do NOT run the gate: report \`passed: false\`, and a \`summary\` saying the
branch conflicts with ${base}. A gate over a tree that has to be rebased first verifies nothing.
Otherwise carry on with the gate below.

`

// ---------------------------------------------------------------------------
// Schemas
// ---------------------------------------------------------------------------

const FINDINGS = {
  type: 'object',
  required: ['findings'],
  properties: {
    findings: {
      type: 'array',
      items: {
        type: 'object',
        required: ['severity', 'category', 'triage', 'file', 'title', 'rationale'],
        properties: {
          severity: { enum: ['critical', 'warning', 'suggestion', 'nitpick'] },
          category: {
            enum: ['correctness', 'security', 'conventions', 'api', 'reuse', 'tests', 'spec', 'commit'],
          },
          triage: { enum: ['mechanical', 'clear-bug', 'judgment'] },
          file: { type: 'string' },
          line: { type: 'integer' },
          title: { type: 'string' },
          context: { type: 'string' },
          recommendation: { type: 'string' },
          rationale: { type: 'string' },
        },
      },
    },
  },
}

const VERDICTS = {
  type: 'object',
  required: ['verdicts'],
  properties: {
    verdicts: {
      type: 'array',
      items: {
        type: 'object',
        required: ['index', 'refuted', 'reason'],
        properties: {
          index: { type: 'integer' },
          refuted: { type: 'boolean' },
          reason: { type: 'string' },
          // The index of an EARLIER finding describing the same defect, or 0 for none. Two models
          // writing prose about one bug never phrase it the same way, so nothing before the judge
          // can tell a duplicate from a second defect. See the note on `key`.
          duplicateOf: { type: 'integer' },
          // The judge's own grade, read against the rubric. Absent keeps the reviewer's. See
          // `REGRADE_RULES`.
          severity: { enum: ['critical', 'warning', 'suggestion', 'nitpick'] },
        },
      },
    },
  },
}

const FIXED = {
  type: 'object',
  required: ['addressed', 'skipped', 'commits', 'needsInput', 'touchedFiles'],
  properties: {
    // What this fix wrote, checked against the branch's own file list by the scope guard. It is NOT
    // a review scope: every cycle reviews the whole diff.
    touchedFiles: { type: 'array', items: { type: 'string' } },
    // The base check's answer after the last commit. See `BASE_CHECK`.
    baseConflict: { type: 'boolean' },
    // Whether this fixer's commits reached the remote, absent when it made none. See `PUSH`.
    pushed: { type: 'boolean' },
    pushNote: { type: 'string' },
    conflictFiles: { type: 'array', items: { type: 'string' } },
    addressed: { type: 'array', items: { type: 'string' } },
    skipped: {
      type: 'array',
      items: {
        type: 'object',
        required: ['title', 'reason'],
        properties: { title: { type: 'string' }, reason: { type: 'string' } },
      },
    },
    commits: { type: 'array', items: { type: 'string' } },
    needsInput: {
      type: 'array',
      items: {
        type: 'object',
        required: ['title', 'question', 'why', 'options', 'finding'],
        properties: {
          title: { type: 'string' },
          // The work item this question is about, copied verbatim from the numbered list in the
          // prompt. It is the KEY an answer must come back under, and asking for it here is the
          // only place it can be captured: the question's own title is written fresh by the fixer
          // and matches no work item, so a caller keying on that reaches nobody. See `decisionBlock`.
          finding: { type: 'string' },
          question: { type: 'string' },
          why: { type: 'string' },
          recommended: { type: 'string' },
          options: {
            type: 'array',
            items: {
              type: 'object',
              required: ['label', 'consequence'],
              properties: { label: { type: 'string' }, consequence: { type: 'string' } },
            },
          },
        },
      },
    },
  },
}

const GATE = {
  type: 'object',
  required: ['passed', 'summary'],
  properties: {
    passed: { type: 'boolean' },
    summary: { type: 'string' },
    failures: { type: 'array', items: { type: 'string' } },
    // Whether the gate could not RUN, as opposed to running and finding something. A failure the
    // branch cannot contain must not be handed to a fixer, which is what the loop does with every
    // other kind. See the environment branch in the loop.
    environment: { type: 'boolean' },
    // Whether the failure is the base branch's own, recorded in the repo's dev-red claim record, rather
    // than this branch's. Never handed to a fixer: one session fixes a base breakage once, on its own
    // branch, and every other branch's fix of the same lines is what made them conflict when one merged.
    devRed: { type: 'boolean' },
    // The claims covering it, which the board waits on before it restarts this run.
    devRedClaims: { type: 'array', items: { type: 'string' } },
    // The base check's answer, taken before the gate ran. True means the gate never ran.
    baseConflict: { type: 'boolean' },
    conflictFiles: { type: 'array', items: { type: 'string' } },
  },
}

const FINAL = {
  type: 'object',
  required: ['verdict', 'summary', 'whatThisDoes', 'whatToTest'],
  properties: {
    verdict: { enum: ['READY', 'ADDRESS_FIRST'] },
    summary: { type: 'string' },
    blockers: { type: 'array', items: { type: 'string' } },
    whatThisDoes: { type: 'string' },
    versions: { type: 'string' },
    whatToTest: { type: 'string' },
    fullGate: { type: 'string' },
  },
}

// ---------------------------------------------------------------------------
// Areas and models — mirrors rubrics/model-tiers.md, keep in step
// ---------------------------------------------------------------------------

const CORRECTNESS = { key: 'correctness', files: ['finding-format.md', 'correctness.md'] }

const ALL_AREAS = [
  { key: 'spec', files: ['finding-format.md', 'spec.md'], model: 'opus' },
  { key: 'reuse', files: ['finding-format.md', 'reuse.md'], model: 'opus' },
  { key: 'conventions', files: ['finding-format.md', 'conventions.md'], model: 'sonnet' },
  { key: 'commits', files: ['finding-format.md', 'commits.md'], model: 'sonnet' },
  { key: 'tests', files: ['finding-format.md', 'tests.md'], model: 'sonnet' },
]

// ---------------------------------------------------------------------------
// Scale the review to the diff
//
// One cheap agent decides which areas this change actually has subject matter for.
// Deliberately NOT a size heuristic: a 20-line change to a lock-free queue needs more
// scrutiny than a 600-line rename, and line counts rank those backwards.
//
// The question it is asked is "is there anything here for this area to examine", which
// is a fact about the diff, never "is this risky", which is a judgment a cheap model
// gets wrong in the expensive direction. Excluding an area therefore requires that the
// area has nothing to look at, not that the code looks fine.
//
// Fails OPEN in every direction: no classifier, a dead classifier, a malformed answer
// or an explicit override all end in the full set.
// ---------------------------------------------------------------------------

const ALL_KEYS = ['correctness', 'spec', 'reuse', 'tests', 'conventions', 'commits']

const CLASSIFY = {
  type: 'object',
  required: ['areas', 'pairCorrectness', 'summary'],
  properties: {
    areas: {
      type: 'array',
      items: {
        type: 'object',
        required: ['key', 'include', 'why'],
        properties: {
          key: { enum: ALL_KEYS },
          include: { type: 'boolean' },
          why: { type: 'string' },
        },
      },
    },
    pairCorrectness: { type: 'boolean' },
    // Inputs to the packing rule in rubrics/../commands/scan.md, gathered here because the
    // classifier is already reading the diff and a workflow script cannot run git itself.
    // Facts, never a judgment: the agent count is computed from them in plain code below.
    size: {
      type: 'object',
      required: ['files', 'lines', 'allMechanical', 'kinds'],
      properties: {
        files: { type: 'integer' },
        lines: { type: 'integer' },
        allMechanical: { type: 'boolean' },
        kinds: { type: 'array', items: { enum: ['logic', 'api', 'test', 'config'] } },
      },
    },
    summary: { type: 'string' },
  },
}

// ---------------------------------------------------------------------------
// Triage: how many readers, and how strong?
//
// Deliberately NOT a line-count rule, on either axis. A 300-line diff can be entirely comments, or
// one rename repeated across 40 files, and a second independent reader has nothing to disagree
// about in it. A 20-line change to a lock-free queue is the opposite. Size ranks those backwards,
// which is the same reasoning `deep`'s area classifier already rests on.
//
// This is one Haiku agent that reads the diff and answers TWO independent questions. It is the
// cheapest model available and it gates Opus-class agents, so every answer that comes back cheap
// saves several times its own cost, and every answer that comes back expensive has spent Haiku
// tokens to buy a real review.
//
// The two questions must stay independent, because the useful answer is the mixed one. A diff can
// need a second reader and still need nothing a strong model provides — that is most ordinary code
// review, and it is the cell the single-question version could not reach. Collapsing them back into
// one axis is how this dial got stuck at Opus for 345 runs out of 350.
//
// They bleed into each other if left to. Measured, adding the second question flipped a diagnostic
// logging diff's FIRST answer from `false` to `true`, off its own allow-list, because the checklist
// framing of the second one carried across. Hence the explicit clause in question 1 naming logging
// as non-trivial: each question has to be pinned to its own rule, not merely asked separately.
//
// Each fails expensive on its own: unsure about `trivial` means two readers, unsure about `subtle`
// means Opus. The two mistakes are not symmetric on either axis, and answering one cheaply must
// never drag the other down with it.
// ---------------------------------------------------------------------------

const TRIAGE = {
  type: 'object',
  required: ['trivial', 'subtle', 'paired', 'why'],
  properties: {
    trivial: { type: 'boolean' },
    subtle: { type: 'boolean' },
    paired: { type: 'boolean' },
    why: { type: 'string' },
    nature: { type: 'string' },
  },
}

const triagePrompt = () => `Decide how much review this change needs. Answer THREE SEPARATE
questions about it. They are independent: a change can need two readers and still need nothing that
a stronger model provides, and it can need careful reasoning while having nothing for a second
reader to add. Both combinations are common. Do not let one answer pull the others.

Working tree: ${cwd}
Range: ${base}...HEAD

Start with the file list and the stat:
  git -C ${cwd} diff --stat ${base}...HEAD
Then read the diff itself:
  git -C ${cwd} diff ${base}...HEAD

Read ONLY the diff. Do not open source files it does not contain, and do not explore the repository
— you are judging the nature of the change, not auditing the codebase. Once a large diff has made
its pattern obvious (the same mechanical edit repeated), skim the rest rather than reading every
line of it.

**Judge the NATURE of the change, never its size.** A 300-line diff that is entirely comments, or
one rename applied across 40 files, is trivial. A 20-line change to locking or arithmetic is not.
Line counts rank those backwards, so do not use them.


## Question 1 — \`trivial\`: is this change of a kind where a defect could not hide at all?

This decides whether the change gets the full apparatus — independent readers and a separate judge
over their findings — or a single agent that checks its own work. It is the cheapest rung there is,
so reserve it for changes that carry no behaviour to get wrong.

Answer \`trivial: true\` ONLY when the whole diff is of a kind where a defect could not hide:

- comments, documentation, user-facing strings, or formatting
- a rename or a file move, however large, where the diff is one substitution repeated
- the same mechanical edit repeated across many sites, where the pattern is fully visible in the
  diff and every site follows it (adding one identical argument to 40 call sites)
- deleting dead code, with no remaining caller changed in a way that alters behaviour
- test fixtures or test data with no logic
- pure additions of tests that exercise existing behaviour

Answer \`trivial: false\` for anything else, including a mechanical-looking sweep where some sites
deviate from the pattern.

**Answer this question on its own terms.** \`trivial\` asks whether a defect can HIDE here, never
whether finding one would need reasoning — that is question 2, and a change is often worth a second
reader while needing nothing but a checklist. Added logging, diagnostics and metrics are the
standard example: they appear on none of the lists above, because a log statement can sit on the
wrong branch, print the wrong variable, or expose a value that must never be logged, and a second
reader catches exactly that. Answer \`trivial: false\` for them, and let question 2 make them cheap.

**When you are not sure, answer \`trivial: false\`.** Getting this wrong in that direction buys a
judge that had nothing to overturn. Getting it wrong the other way leaves one agent grading its own
work on code that could hide a defect.


## Question 2 — \`subtle\`: does judging this change require REASONING about how the code behaves?

This decides how STRONG the readers are, not how many. Ask what a reviewer has to do to find a
defect here: hold the code's behaviour in mind and reason about it, or check the added lines
against a written list.

Answer \`subtle: true\` when the diff contains ANY of these, however few lines they take:

- new or changed control flow, conditions, loops, early returns, or error and cancellation paths
- concurrency, async ordering, locking, or shared mutable state
- arithmetic, indexing, bounds, rounding, or unit conversion
- state machines, protocol or consensus rules
- an FFI surface, a schema or migration, a serialization or wire or file format, a version constant
- persistence, backup, or anything a later read depends on being written correctly
- a dependency, toolchain or SDK pin, which carries compatibility consequences
- new public API surface
- anything security-sensitive
- a change whose correctness depends on something the diff does not show

Answer \`subtle: false\` when finding a defect here means pattern-matching against a checklist rather
than reasoning about behaviour:

- added logging, tracing, metrics or diagnostics that no other code reads back
- user-facing copy, accessibility labels, comments or documentation sitting alongside code
- moving existing code without changing it, or extracting it behind the same signature
- configuration, build files, CI workflows and scripts with no new logic
- tests, fixtures and test helpers
- adding a field, case or call site that follows a pattern already established in the same file

**\`subtle: false\` is NOT the same answer as \`trivial: true\`, and this is the case that matters
most.** A change can be worth two readers and still need nothing a strong model provides. Adding
diagnostic logging across two platforms is exactly that: worth a second reader, because a log line
can leak a credential or sit on the wrong branch, but finding either means checking added lines
against a list, not reasoning about behaviour. Answer \`trivial: false, subtle: false\` there. Do not
reach for \`subtle: true\` because the surrounding subsystem sounds important — judge what the DIFF
requires, not what the file is about.

**When you are not sure, answer \`subtle: true\`.** Being wrong that way costs a stronger model on a
simple change. Being wrong the other way puts a checklist-grade reader on code that needed
reasoning.


## Question 3 — \`paired\`: would a SECOND reader, on a different model, be worth its cost here?

This decides how many finders read the diff. It is not a rerun of question 1. Question 1 asks
whether a defect could hide at all; this one assumes one could, and asks whether a second
independent model is the thing most likely to catch it — over and above the judge, which reads the
real code either way and runs on both answers.

**Decide it on what a defect here could REACH if every reader missed it.** That is the question the
other two do not ask. They both judge the shape of the code, and shape is a poor guide to
consequence: an early return in a test helper and an early return in the backup writer look
identical in a diff and are not remotely the same risk.

Answer \`paired: true\` (two finders) when a defect could reach a user — code that runs on a device,
that writes or migrates data a later read depends on, that decides an entitlement or a price, that
is published to users, or that crosses a boundary an installed build already depends on. When any
part of the diff is like that, answer true for the whole diff.

Answer \`paired: false\` (one finder, plus the judge) when a defect here cannot reach a user, because
something else would catch it first and the cost of being wrong is a re-run rather than a shipped
bug:

- tests, fixtures, test helpers and test data — a defect here fails the suite or weakens a guard,
  and never ships
- build files, CI workflows, developer scripts and tooling, which fail loudly where they run
- pipeline or batch code whose output is verified before anything publishes
- documentation, comments and repository prose

**When you are not sure, answer \`paired: true\`.** Measured over 606 runs, the second finder alone
raised 27.5% of every defect that survived the judge, so being wrong this way costs one agent while
being wrong the other way loses roughly a quarter of what review finds. Do not answer \`false\`
merely because the diff is small, mechanical or in a language you find easy — only because of where
its blast radius ends.


Give a short honest \`why\` covering ALL THREE answers, and name the \`nature\` of the change in a few
words ("comment-only", "rename sweep", "diagnostic logging on both platforms", "new error path in
the import loop"). A human reads these to check your call.`

const classifyPrompt = () => `Decide which review areas this change has subject matter for.

Working tree: ${cwd}
Range: ${base}...HEAD

Start with the file list (git -C ${cwd} diff --name-only ${base}...HEAD), then read as much of
the diff as you need (git -C ${cwd} diff ${base}...HEAD). Do not read the whole repository.

For each area below answer ONE question: **is there anything here for this area to examine?**

You are NOT judging whether the code is good, risky, or likely to be correct. That is the
reviewers' job and you must not pre-empt it. Excluding an area means "this area has no subject
matter in this diff", never "this looks fine to me".

- correctness — does the diff change behaviour at all? Exclude ONLY for changes that cannot:
  pure documentation, comments, formatting, or a rename with no logic change.
- spec — does anything here carry a compatibility consequence for an existing install? A
  migration or SQL, a chunk or codec, an FFI surface, a version constant, a dependency or
  toolchain pin, a wire format, a persisted field or file format, or anything referencing a spec,
  DIP or locked decision. When unsure, include it.
- reuse — does the diff introduce any new function, type, helper, or a block that could plausibly
  duplicate something existing? Exclude only when it adds nothing new.
- tests — does it change testable logic, or change tests? Exclude only when neither.
- conventions — did any file's content change? Almost always yes. Exclude only for a pure file
  rename or move with no content edit.
- commits — does the range contain commits? Run: git -C ${cwd} log --oneline ${base}..HEAD

Then one more, and this one IS a judgment: **pairCorrectness**. Set it true when the change
involves reasoning a second independent reader would plausibly catch something in — concurrency,
arithmetic or overflow, state machines, protocol or consensus rules, FFI or memory ownership,
error and cancellation paths, caching or invalidation, or anything security-sensitive. Set it
false for straightforward sequential code with no such surface. Getting this wrong only adds or
removes one reviewer, so lean true when genuinely torn.

Give a short honest \`why\` for every area, included or not. The exclusions are the ones a human
will read.

Finally report \`size\`, which is plain fact-gathering and not a judgment:

- files and lines: from git -C ${cwd} diff --shortstat ${base}...HEAD
- allMechanical: true only when every changed file is formatting, an import reorder, or a pure
  rename with no logic change.
- kinds: which of logic, api, test, config the changed files cover. \`api\` means a public or
  cross-boundary surface (an FFI signature, an exported type, a wire or file format, a schema).

These decide how many agents carry the review. Do not round them, and do not try to influence the
count by shading them.`

// Triage runs first, and only when the caller left an axis for it to decide. It fails open on
// every path and on both axes: a dead agent, a thrown error, or a malformed answer all mean two
// readers at Opus, so a broken triage can never talk the run into reviewing a subtle change with
// one agent, or into putting a checklist-grade reader on code that needed reasoning.
let triage = null
if ((!forcedDepth || !forcedStrength) && !priorVerdict && !BOT) {
  try {
    triage = await agent(
      // Being first, triage carries the run's opening board stamp. The depth is not known until it
      // returns, so it stamps the phase alone and the next transition carries the real scope.
      stampFirstCmd(stampCmd('review', 1, 'triaging', '')) + triagePrompt(),
      { label: 'triage', phase: 'Review', schema: TRIAGE, model: 'haiku' }
    )
  } catch (_) {
    triage = null
  }
}

const depth = forcedDepth || (triage && triage.trivial === true ? 'quick' : 'standard')

// `deep` is Opus-tiered by construction: it exists for branches where a missed defect is expensive,
// and its per-area packs already carry their own models from the rubric table. Triage never runs at
// that depth anyway, but pinning it here means a caller who forces `deep` cannot accidentally buy a
// cheap one by also passing a strength.
const strength =
  depth === 'deep' ? 'opus' : forcedStrength || (triage && triage.subtle === false ? 'sonnet' : 'opus')

// Whether `standard` runs a second finder on a different model. Only ever consulted at `standard`
// and `opus`: `quick` runs one agent by definition, `deep` packs its own agents per area, and two
// Sonnet finders would be two identical checklist scans, which rubrics/model-tiers.md rules out.
//
// It fails towards pairing on every path — a dead triage, a malformed answer, a missing field, or
// a caller who pinned the other two axes and so skipped triage altogether. Only an explicit
// `paired: false` from a triage that ran, or a caller naming it outright, drops the second reader.
const paired =
  forcedPairing !== null ? forcedPairing : !(triage && triage.paired === false)

if (triage) {
  log(
    'Triage: ' +
      (triage.nature ? triage.nature + ' — ' : '') +
      depth +
      '/' +
      strength +
      (depth === 'standard' && strength === 'opus' ? (paired ? '/paired' : '/unpaired') : '') +
      ' (' +
      triage.why +
      ')'
  )
} else if (priorVerdict) {
  log(
    priorTreeUnchanged
      ? 'Verdict: reusing the READY verdict an earlier run gave this same change, starting at the gate'
      : 'Review: reusing an earlier run\'s review of this same change, re-taking the verdict on the moved base'
  )
} else if (BOT) {
  log('Review: by ' + BOT.login + ' on GitHub, through its ' + BOT.check + ' check, no local reviewers')
} else if (!forcedDepth || !forcedStrength) {
  log('Triage: unavailable, reviewing at ' + depth + '/' + strength)
}

// Only `deep` classifies areas. At `quick` and `standard` every agent carries every area, so there
// is nothing for an area classifier to decide, and measured it cost 87k tokens and 1m45s to pick
// which agents to spawn — most of a reviewer's price for none of the review.
let classification = null
if (depth === 'deep') {
  try {
    classification = await agent(
      // The run's first review stamp rides here. The scope it would report is not known until this
      // agent returns, so it stamps the phase alone and the next transition carries the real scope.
      stampFirstCmd(stampCmd('review', 1, 'classifying', '')) + classifyPrompt(),
      {
        label: 'classify',
        phase: 'Review',
        schema: CLASSIFY,
        model: 'haiku',
      }
    )
  } catch (_) {
    classification = null
  }
}

// An explicit override wins over the classifier, and an absent classification means everything.
const forced = Array.isArray(A.areas) && A.areas.length ? A.areas : null
const included = new Set(
  forced ||
    (classification && Array.isArray(classification.areas) && classification.areas.length
      ? classification.areas.filter((a) => a.include).map((a) => a.key)
      : ALL_KEYS)
)

// Correctness is the one area a classifier must never be able to remove on its own. If it also
// excluded everything else, the run would review nothing at all and still return a verdict.
if (included.size === 0) ALL_KEYS.forEach((k) => included.add(k))

// Only `deep` runs correctness as its own pass. `quick` and `standard` fold it into agents that
// carry every area, so a separate correctness pass would be a second read of the same diff.
const CORRECTNESS_MODELS =
  depth !== 'deep' || !included.has('correctness')
    ? []
    : classification && classification.pairCorrectness === false && !forced
      ? ['opus']
      : ['opus', 'sonnet']

const AREAS = ALL_AREAS.filter((a) => included.has(a.key))

// ---------------------------------------------------------------------------
// Pack the areas into agents, per the table in commands/scan.md
//
// The classifier decides WHICH areas have subject matter. This decides HOW MANY agents carry them,
// and the two are different questions. Running one agent per area meant a routine change spawned
// six finders whatever its size, when `/scan` had already worked out that a small diff needs one
// reviewer and a large mixed one needs three. Since an agent costs ~30k tokens before it reads a
// line, the count is the dominant term in what a cycle costs.
//
// Correctness is never packed. It stays its own paired pass on both models, because it is the one
// stage where a miss is permanent and the pairing is the whole reason the loop can be trusted.
// Only the other five areas share agents.
//
// A packed agent takes the STRONGEST model any of its areas calls for. Erring upward is cheap.
// Erring downward loses findings permanently, and invisibly.
// ---------------------------------------------------------------------------

const MODEL_RANK = { haiku: 0, sonnet: 1, opus: 2 }
const size = (classification && classification.size) || null

const packCount = (n) => {
  if (n <= 1) return n
  // No size from the classifier means no basis to narrow, so fall open to one agent per area.
  if (!size) return n
  if (size.allMechanical || ((size.lines || 0) < 50 && (size.files || 0) <= 3)) return 1
  const kinds = (size.kinds || []).filter((k) => k === 'logic' || k === 'api' || k === 'test')
  return kinds.length >= 3 ? Math.min(3, n) : Math.min(2, n)
}

// Whether something has already written the run's opening board stamp. Triage carries it when it
// runs, and `deep`'s classifier when that runs instead. Only a caller-forced `quick` or `standard`
// reaches the finders with the stamp still owing.
const stampedAtStart = !!triage || !!classification

// Every area in one agent's remit. One agent reading the diff once and applying six rubrics to it
// costs roughly a sixth of six agents each reading the same diff, because the diff and the source
// reads are the bulk of the bill, not the rubrics.
const EVERY_AREA = included.has('correctness') ? [CORRECTNESS, ...AREAS] : AREAS
const EVERY_AREA_FILES = [...new Set(['finding-format.md', ...EVERY_AREA.flatMap((a) => a.files)])]

const PACKS = (() => {
  if (depth === 'quick') {
    if (!EVERY_AREA.length) return []
    // No independent judge at this depth, so the finder refutes itself. Weaker, and the reason
    // `quick` is reserved for diffs too small for a second reader to disagree about.
    return [
      {
        key: 'all',
        areas: EVERY_AREA,
        files: EVERY_AREA_FILES,
        model: strength,
        selfRefute: true,
        stamps: !stampedAtStart,
      },
    ]
  }

  if (depth === 'standard') {
    if (!EVERY_AREA.length) return []
    // Independent reads of the whole diff, byte-identical prompts. They do NOT self-refute: a
    // finder that prunes its own list decides alone what the judge never sees, and the judge exists
    // precisely so that call is not a finder's to make.
    //
    // At `opus` strength the PAIRING axis decides this, not the strength. Two finders on different
    // models when a defect here could reach a user, because a different model fails differently and
    // 27.5% of everything the judge upholds was raised by the second one alone. One finder when it
    // could not — a test, a build file, a pipeline step — where the second model is re-reading code
    // that something downstream already checks.
    //
    // At `sonnet` strength it is always ONE, whatever pairing says. Two Sonnet finders would be two
    // identical checklist scans, which rubrics/model-tiers.md already rules out for `conventions`
    // on exactly this ground.
    //
    // Either way the second independent read is still bought — it is the judge, which reads the
    // real code rather than only the findings — so what a reduced rung gives up is the second
    // MODEL, never the second reader. Nothing here can reach `quick`, the one shape with no judge.
    const models = strength === 'opus' && paired ? ['opus', 'sonnet'] : [strength]
    return models.map((model, i) => ({
      key: 'all:' + model,
      areas: EVERY_AREA,
      files: EVERY_AREA_FILES,
      model,
      stamps: !stampedAtStart && i === 0,
    }))
  }

  const n = packCount(AREAS.length)
  if (n === 0) return []

  // Group by MODEL TIER, never round-robin. Scattering areas evenly would put `spec` (opus) and
  // `conventions` (sonnet) in one agent, and since a pack takes its strongest area's model, that
  // silently promotes a checklist scan to Opus. Keeping a tier together means every area still
  // runs on exactly the model rubrics/model-tiers.md assigns it, and packing costs nothing but
  // fewer agents.
  const groups = []
  for (const tier of ['opus', 'sonnet', 'haiku']) {
    const inTier = AREAS.filter((a) => a.model === tier)
    if (inTier.length) groups.push(inTier)
  }

  // One agent for everything is the only case that has to promote, and it is the case where there
  // is least to promote: a tiny or wholly mechanical diff.
  if (n === 1) {
    const all = groups.flat()
    groups.length = 0
    groups.push(all)
  } else {
    // Spend any remaining agent budget splitting the biggest group, so a lopsided tier does not
    // leave one agent carrying four rubrics while another carries one.
    while (groups.length < n) {
      let big = 0
      groups.forEach((g, i) => {
        if (g.length > groups[big].length) big = i
      })
      if (groups[big].length < 2) break
      groups.splice(big + 1, 0, groups[big].splice(Math.ceil(groups[big].length / 2)))
    }
  }

  return groups.filter((g) => g.length).map((g) => ({
    key: g.map((a) => a.key).join('+'),
    areas: g,
    files: [...new Set(['finding-format.md', ...g.flatMap((a) => a.files)])],
    model: g.reduce((m, a) => (MODEL_RANK[a.model] > MODEL_RANK[m] ? a.model : m), 'sonnet'),
  }))
})()

const excluded = (classification && classification.areas ? classification.areas : [])
  .filter((a) => !a.include)
  .map((a) => a.key + ' (' + a.why + ')')

// Keyed on whether triage RAN, not on whether the depth was forced: a caller may pin one axis and
// leave triage to answer the other, and reporting that run as fully forced would hide who chose.
const autoNote =
  forcedDepth && forcedStrength ? '' : triage ? ' (triaged)' : ' (triage unavailable)'

const reviewScope = BOT
  ? 'review by ' + BOT.login + ' on GitHub' + (BOT.also.length ? ', also reading ' + BOT.also.join(', ') : '')
  : depth === 'quick'
    ? 'quick' + autoNote + ': 1 ' + strength + ' agent, all areas, self-refuting'
    : depth === 'standard'
      ? 'standard' +
        autoNote +
        (strength === 'opus'
          ? paired
            ? ': 2 finders (opus + sonnet, all areas) + 1 opus judge'
            : ': 1 opus finder (all areas) + 1 opus judge'
          : ': 1 sonnet finder (all areas) + 1 sonnet judge')
      : (CORRECTNESS_MODELS.length ? 'correctness x' + CORRECTNESS_MODELS.length + ', ' : '') +
      (AREAS.map((a) => a.key).join(', ') || 'nothing') +
      (PACKS.length && PACKS.length < AREAS.length ? ' (in ' + PACKS.length + ' agent(s))' : '') +
      (forced ? ' — forced by the caller' : classification ? '' : ' — not classified, running everything') +
      (excluded.length ? ' | skipped: ' + excluded.join(', ') : '')

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

const at = (f) => f.file + (f.line ? ':' + f.line : '')
const nonEmpty = (xs) => (xs && xs.length ? xs : null)

// ---------------------------------------------------------------------------
// Scope guard: which sibling deliverable a path belongs to
//
// A run once widened an iOS-only pull request into a cross-platform one. A reviewer raised a parity
// finding on a premise it could not check, the recommendation it handed over was a complete porting
// instruction, and the fixer wrote four Kotlin files, tests included, into a branch whose own body
// says Android is not fixed there. `ESCALATION_RULES` clause 4 already covered it and did not fire,
// because reading a fully-specified fix as a scope decision was the one step nothing forced.
//
// It fails in the bad direction. The ported code was correct in isolation, so every later pass reads
// it and finds nothing wrong: only its PLACEMENT is wrong, and placement is the one thing a review
// never checks. Left alone the loop rubber-stamps its own creep, and what reaches a human is a
// single-platform pull request silently carrying work it says it does not contain.
//
// So the check is arithmetic over two path lists, per the "never spend a model on arithmetic" rule
// in rubrics/model-tiers.md, and it asks exactly one question: did this fix cross from one sibling
// deliverable into another. It stays silent about everything else, where reaching a shared crate, a
// doc or a config file is ordinary work.
const relOf = (p) => {
  const s = String(p || '').trim()
  return (s.startsWith(cwd + '/') ? s.slice(cwd.length + 1) : s).replace(/^\.\//, '').replace(/^\/+/, '')
}

// Two segments under a container, and null for everything else. Depth matters: one segment would
// make both platforms `apps`, and `apps/android/...` sits inside `apps`, so a one-segment rule would
// not have fired on the run that produced this guard.
const territoryOf = (p) => {
  const parts = relOf(p).split('/').filter(Boolean)
  return parts.length > 2 && territories.includes(parts[0]) ? parts[0] + '/' + parts[1] : null
}
const territoriesOf = (files) => new Set((files || []).map(territoryOf).filter(Boolean))

const scopeTitle = (t) => 'scope: ' + t + ' is outside this branch'
const APPROVE_CROSSING = 'Keep it on this branch'
const norm = (s) => String(s || '').toLowerCase().replace(/\s+/g, ' ').trim()

// A title makes the round trip through an `AskUserQuestion` and back as text a caller retyped, so an
// exact-equality lookup here would eventually miss and re-ask a question already answered. Match on
// the territory the title is keyed to instead.
const crossingDecision = (t) => {
  const exact = norm(scopeTitle(t))
  const hit = Object.keys(decisions).find((k) => norm(k) === exact || (norm(k).startsWith('scope:') && norm(k).includes(norm(t))))
  return hit ? decisions[hit] : null
}

// Identity for "have I seen this finding before", across cycles and within a round. It includes the
// title because two findings on one file and category are usually two different defects.
//
// It is NOT a corroboration test, and must never be used as one. Matching two models' independent
// prose is a thing this cannot do: measured over 74 review rounds, 208 finding pairs landed on the
// same file AND category while exactly 4 produced the same key, so `foundBy.length > 1` reported
// corroboration in 0 of 137 findings. Two reviewers both finding that `lastStep` can never hold a
// step wrote it up as "`lastStep` is clobbered to nil by the very transition it exists to survive"
// and "`lastStep` can never hold a step, so the fade-out it exists for renders nothing" — one
// defect, two work items, and the judge was told they were unrelated. Grouping is the judge's job,
// because deciding that two descriptions name one defect means reading the code.
const key = (f) => f.file + '|' + f.category + '|' + f.title.toLowerCase().replace(/\s+/g, ' ').slice(0, 60)
const isBlocker = (f) =>
  f.severity === 'critical' || f.severity === 'warning' || (!blockersOnly && f.severity === 'suggestion')

// Two cycles at the full bar. From the third, only a `critical` is work, and every other blocker
// still standing is handed back as a follow-up instead of being fixed and re-reviewed.
//
// Measured over 181 runs in six days (2026-09-07 to 09-13): cycles 3 and later were 52% of all
// converge spend, and runs that reached a sixth cycle were still raising about 1.5 findings per lap,
// flat, because every lap is a fresh read of the whole diff and a fresh read of a large diff always
// turns up another warning. Of the 316 items fixed from cycle 3 on, 5 were `critical`, about 12%
// were worth holding a merge for, and 39% sat on lines an earlier fixer had written. The loop was
// ending when two reviewers happened to find nothing, not when the branch converged.
//
// The bar moves here, in code. No reviewer is told which cycle it is on: the late review below is
// told only to report criticals, which is the bar it is held to.
const FULL_BAR_CYCLES = 2

// From cycle 3 the review is one Sonnet agent that reports criticals only and refutes its own
// findings, the `quick` shape at Sonnet strength, whatever the run's depth. Measured over 327 review
// rounds at cycle 3 or later, the full apparatus produced one fix, so paying finders and a judge
// there bought almost nothing. The verdict still reads the whole tree after it.
const LATE_PACKS = EVERY_AREA.length
  ? [{ key: 'critical', areas: EVERY_AREA, files: EVERY_AREA_FILES, model: 'sonnet', selfRefute: true, criticalOnly: true }]
  : []

// A commit message never holds a run at any cycle. `/merge` squashes, so a branch's own commits
// never reach the base, and a fixer cannot reword one without rewriting pushed history. Measured:
// "the commit body credits an AI agent" came back six times in a single run.
const blocksAt = (f, cyc) => f.category !== 'commit' && (f.severity === 'critical' || cyc <= FULL_BAR_CYCLES)

// The bar above is for review findings only. A verdict blocker is work at every cycle, whatever its
// tag: ADDRESS_FIRST is one strong reader's refusal to merge the settled tree, not one more finding
// in a stream, and it is the last pass to read everything. Deferring it on the tag once let a
// verdict that read "One blocker: the licence total is inflated on real data" reach READY and a
// green gate with the defect published as a follow-up, because the same agent had graded it
// `[warning]` per the rubric table. The run stays bounded by the cycle budget and the same-blockers
// check, so a verdict that keeps finding more ends in a question rather than a silent READY.

// ---------------------------------------------------------------------------
// An answered escalation is WORK, and it is delivered to the fixer that raised it
//
// A decision reaches an agent only as prose, so it does something only when the fixer reading it is
// also handed the finding it belongs to. Rendering every decision into every fixer's prompt looked
// like the safe way to guarantee that and was the opposite of one, for two compounding reasons.
//
// The prompt is what `resumeFromRunId` keys its cache on, and it replays the longest unchanged
// PREFIX. `decisionBlock` grows monotonically, so answering a SECOND question rewrote the CYCLE ONE
// fixer's prompt, missed the cache there, and re-ran every stage after it live. The reviewers ahead
// of it still replayed from cache, so the run resumed into a stale cycle 1 whose blocker list
// predates the escalation. The fixer was handed an answer with no matching item, and the finding
// itself only exists in a later cycle it never reached. This is the exact hazard the `--budget` note
// at the top of this file already names: anything a resume can change must stay out of prompts.
//
// It then failed silently, because reviewers are stateless by design. Later cycles are under no
// obligation to raise that finding again, and when they did not, nothing anywhere compared the
// answers given against the work done, so the run reached READY carrying a decision it never applied.
//
// So a decision is delivered to the ONE batch containing its work item, and every delivery is
// recorded. Cycle 1's prompt then no longer moves when a cycle 3 question is answered, the resume
// replays cleanly to the fixer that asked, and an answer that reaches nobody is caught below instead
// of being mistaken for one that was applied.

// The scope guard resolves its own questions in `crossingDecision`, in plain code. They must not
// reach a prompt at all: rendering them buys nothing and costs the cache the same way.
const isScopeDecision = (title) => norm(title).startsWith('scope:')

// The previous run's `needsInput`, handed straight back, so an answer keyed by the QUESTION still
// finds its work item.
//
// A decision has to be keyed on the finding title, because that is the only string that appears in
// a fixer's batch. But the only string a caller ever sees is the question, which the fixer writes
// fresh and which matches no work item by construction. So the natural keying reached nobody:
// measured over two days it lost 5 of 9 answered escalations, and across the whole transcript
// history exactly one answer had ever been delivered. Asking for `finding` fixes the forward path;
// this fixes the one the caller is most likely to take anyway, and costs a lookup.
const askedFor = new Map(
  (Array.isArray(A.escalations) ? A.escalations : [])
    .filter((e) => e && e.title && e.finding)
    .map((e) => [norm(e.title), String(e.finding)])
)

// What a decision key is really about: itself, or the finding whose question it answers.
const decisionTitle = (k) => askedFor.get(norm(k)) || k

// A title makes the round trip through an `AskUserQuestion` and back as text a caller retyped, so
// exact equality alone would eventually miss and treat an answered question as undelivered. The
// length floor is what stops a short generic phrase matching an unrelated item by containment.
const titlesMatch = (a, b) =>
  !!a && !!b && (a === b || (a.length >= 12 && b.includes(a)) || (b.length >= 12 && a.includes(b)))

// Answered decisions a fixer has actually been handed alongside their work item.
const delivered = new Set()

const answeredDecisionFor = (title) => {
  const t = norm(title)
  return (
    Object.keys(decisions).find((k) => !isScopeDecision(k) && titlesMatch(norm(decisionTitle(k)), t)) || null
  )
}

// `items` is the batch this fixer is about to work, as plain strings: finding titles, verdict
// blockers, or gate failures.
const decisionBlock = (items) => {
  const batch = (items || []).map(norm).filter(Boolean)
  const made = Object.entries(decisions).filter(
    ([title]) => !isScopeDecision(title) && batch.some((t) => titlesMatch(norm(decisionTitle(title)), t))
  )
  if (made.length === 0) return ''
  made.forEach(([title]) => delivered.add(title))
  // Name the work item alongside the answer whenever the two read differently, so the fixer can see
  // which of its numbered items the decision settles rather than having to infer it.
  return `
## Decisions the user has already given (apply these, never re-ask)

${made
  .map(([title, choice]) => {
    const item = decisionTitle(title)
    return `- ${title} => ${choice}` + (norm(item) === norm(title) ? '' : `\n  (this settles: ${item})`)
  })
  .join('\n')}
`
}

// Handed to the fixer so its own clause-4 check and the guard downstream read the same list. The
// fixer is given the answer rather than asked to derive it: a model applying a path rule reports
// `apps` where the rule says `apps/ios`, inconsistently, and a baseline wrong in that way is wrong
// in a way nothing can detect. One derivation, in code, used on both sides.
const scopeBlock = () => {
  if (!baseline || !baseline.size) return ''
  return `
## What this branch covers

${[...baseline].map((t) => '- ' + t).join('\n')}

Those are the sibling deliverables the branch already changes, worked out from its own diff before
this run started. Creating or editing a file under any OTHER one of them is a scope widening, per
clause 4 below. Nothing else is restricted: a fix reaching shared code, a doc or a config file is
ordinary work and needs no permission.
`
}

const ESCALATION_RULES = `
## When to ask the human instead of deciding

You cannot ask directly. Put the finding in \`needsInput\` with a question and two or more concrete
options, leave that code untouched, and carry on with the rest. Something upstream will ask and hand
the answer back.

Set \`finding\` to the work item this question is about, copied CHARACTER FOR CHARACTER from the
numbered list above. Do not shorten it, renumber it or rewrite it. That string is what the answer
comes back under, so a paraphrase there means the answer reaches nobody and the run stops having
achieved nothing.

ASK only when one of these is true:

1. The fix needs a product or design decision. What the behaviour should be, never how to code it.
2. Two defensible fixes exist with materially different trade-offs, and the finding does not say which.
3. The fix would touch a decision the repo has locked.
4. The fix would widen the change beyond what this branch set out to do. One case is not a judgment
   call: creating or editing a file under a sibling deliverable the branch does not cover, per the
   list above, is a widening by construction, whatever the recommendation says. A finding handing
   you a complete implementation for another platform is exactly that, and being told precisely
   what to write is not authority to widen the branch.
5. The fix means deleting or rewriting code whose intent you cannot determine from the code and its history.

DO NOT ask when:

- The rubric already answers it. It is the answer.
- The finding is tagged mechanical or clear-bug. Those are decided by construction.
- Two equivalent phrasings are available. Pick one.
- Reading more code would resolve it. Read the code first. Uncertainty you could have removed
  yourself is not a question for the user.
- It is a matter of taste and nothing turns on it.

A question costs the user an interruption, so the bar is "the work is wrong without their answer",
not "their answer would be interesting".`

// Deliberately takes no cycle number and carries no history. Every review runs cold, per the clean
// context rule in rubrics/finding-format.md. A reviewer told it is re-reviewing already-fixed code
// looks for confirmation instead of defects, and across a loop that bias compounds until the loop
// rubber-stamps its own work. This is also why the prompt is identical every cycle.
//
// Every cycle reviews the WHOLE diff. Narrowing cycles 2+ to the files a fix had touched was tried
// and measured worthless: over 43 runs it fired on 143 finder prompts, cutting the nominal read from
// the whole diff to a mean of 11 files, and finder wall time did not move (cycle 1 7m26s, cycle 2
// 7m08s, cycle 3 7m33s, cycle 4 8m14s, cycle 6 9m22s — flat, then rising). A reviewer's cost is the
// fixed floor of becoming one: booting, loading the repo's CLAUDE.md and the rubrics, and working
// out what the branch is doing. Reading the diff is the cheap part, so cutting the diff cuts nothing.
// What it did carry was the one risk the narrowing itself flagged, that a finding outside the scope
// is never found. Paying a correctness risk for no measured time is the wrong side of every trade.
// Every reader and fixer gets this. Measured, an Opus finder made ~36 tool calls and a verdict ~29,
// almost all one per turn, and each turn re-read a context past 150k tokens.
const BATCH_TOOLS = `Batch your tool calls. Every turn rereads your whole context, so run independent searches and
file reads together in a single turn rather than one per turn, and read the diff in a few large calls
rather than file by file.`

const reviewPrompt = (area) => `Review a code change and report findings in the ${
  area.areas ? area.areas.map((a) => a.key).join(' and ') + ' areas' : area.key + ' area'
} only.

Working tree: ${cwd}
Diff: git -C ${cwd} diff ${base}...HEAD

Read these rubric files FIRST and apply them exactly as written:
${area.files.map((f) => R + '/' + f).join('\n')}
${
  area.areas && area.areas.length > 1
    ? `
You are carrying ${area.areas.length} areas in one pass. Apply each rubric in full and tag every
finding with the area it came from. Covering several is not licence to skim any of them.
`
    : ''
}
Read changed source at its post-change state from ${cwd}. Only what the diff adds or modifies is in
scope. Pre-existing code is never a finding.
${
  area.criticalOnly
    ? `
Report only \`critical\` defects, as the severity table in ${R}/finding-format.md defines them. Leave
out every warning, suggestion and nitpick, however sure you are of it.
`
    : ''
}${
  area.selfRefute
    ? `
Before you report anything, TRY TO REFUTE EACH OF YOUR OWN FINDINGS. Something downstream will act
on this list by editing code, so a finding you are not confident in costs a wrong commit.

Take each candidate and argue against it: does the code really do what you claim, can the case
actually occur, does something upstream already guard it, is it pre-existing code the diff did not
touch, is it a style preference you have written up as a defect? Drop the ones that do not survive,
and do not report what you dropped.

Where you remain uncertain, resolve by severity rather than by a fixed default:
- critical or warning -> KEEP it, and say plainly in the rationale what you could not determine.
  A wrongly dropped defect ships. A wrongly kept one costs a single fix attempt.
- suggestion or nitpick -> DROP it. A missed suggestion is cheap. Chasing a false one is not.
`
    : ''
}

Judge this tree cold, as if seeing it for the first time. Do not treat the branch's own commit
messages as evidence that anything was already checked: a commit saying it handles a case is a
claim, never a verification.

${BATCH_TOOLS}

Never compile, never run tests, never run a gate. Never edit anything.
Return an empty findings array if the area is clean. An empty report is a valid result.`

// Reviewers over-grade, and the grade is what decides whether a finding is fixed now, deferred, or
// dropped. Measured: the rubric puts test coverage at `suggestion`, yet "no test covers X" reached a
// fixer as a `warning` about 56 times in six days, and nothing downstream of a finder corrected it.
// The judge is already reading the code the finding is about, so the second opinion costs nothing.
const REGRADE_RULES = `Then RE-GRADE every finding you uphold and return the grade as \`severity\`. Use the severity
table in ${R}/finding-format.md exactly as written, and grade what actually goes wrong in the code,
never how confidently the finding is worded. Reviewers over-grade in two ways that table already
rules on: a missing or weak test is \`suggestion\`, because the table puts test coverage there, and so
is duplicated code or a code-quality point. \`critical\` needs one of the consequences the table names
for it. Omit \`severity\` only when you agree with the reviewer's grade.`

// Carries each verdict's re-grade onto the finding it numbers, in place, and returns how many moved.
// A verdict naming no grade, or one outside the enum, keeps the reviewer's. The caller re-applies
// `isBlocker`, which is what drops a finding the judge moved below the bar.
const regrade = (items, verdicts) => {
  let moved = 0
  items.forEach((f, i) => {
    const v = verdicts.find((x) => x && x.index === i + 1)
    const to = v && v.severity
    if (to && to !== f.severity && FINDINGS.properties.findings.items.properties.severity.enum.includes(to)) {
      f.severity = to
      moved++
    }
  })
  return moved
}

// One refuter per AREA, not one per finding. A refuter re-reads the same worktree with the same
// rubric whichever finding it is judging, so paying the ~30k agent floor once per finding bought
// nothing but repetition: eight findings meant eight agents and ~240k tokens of identical preamble.
// The model-tiers rule that a refuter is never weaker than its finder is unchanged, and each
// finding is still judged on its own evidence and its own severity.
const refuteBatchPrompt = (items) => `Try to REFUTE each of these ${items.length} review findings.

Working tree: ${cwd}

${items
  .map(
    (f, i) => `${i + 1}. [${f.severity}] ${at(f)} — ${f.title}
   Claim: ${f.rationale}`
  )
  .join('\n\n')}

Read the real code at ${cwd} and decide, for each one independently, whether the defect is genuine.
Judge them one at a time on their own evidence. A weak finding next to a strong one is not evidence
about either, and finding the first one bogus says nothing about the rest.

Refute a finding when: the code does not do what it claims, the case cannot occur, something
upstream already guards it, it describes pre-existing code the diff did not touch, or it is a style
preference presented as a defect.

Uphold it when you can point at the specific line and say what goes wrong.

IF YOU ARE UNCERTAIN ON ONE, resolve by that finding's severity rather than by a fixed default:

- critical or warning -> UPHOLD it (refuted=false) and say plainly what you could not determine.
  A wrongly killed defect ships. A wrongly kept one costs a single fix attempt.
- suggestion or nitpick -> REFUTE it (refuted=true). A missed suggestion is cheap. Chasing a false
  one is not.

Being certain overrides this. It governs doubt, never judgment.

${REGRADE_RULES}

Return one verdict per finding, in the same order, with \`index\` matching the numbering above.

${BATCH_TOOLS}

Never build or run tests.`

// The `standard` judge. One independent read over the merged output of the finders.
//
// It replaces the per-area refuters rather than adding to them: those spawned one agent per area
// (later per finding), each re-reading the same worktree to answer the same kind of question. One
// judge answers all of it against one read, and it takes the run's strength so it is never weaker
// than any finder, per the refuter rule in rubrics/model-tiers.md.
//
// How many finders ran changes what this agent may be TOLD. With one there is no independent
// agreement to weigh and no `Raised by` worth printing, and saying otherwise would invent evidence
// for findings that have none. So the framing and the agreement rule are both conditional, and the
// single-finder judge is told plainly that it is the only other read this code will get.
const judgePrompt = (items, finderCount) => `Judge which of these ${items.length} review findings are real.

Working tree: ${cwd}
Diff: git -C ${cwd} diff ${base}...HEAD

${
  finderCount > 1
    ? `Two reviewers read this change independently, on different models, neither seeing the other's work.
Their findings are merged below. \`Raised by\` says which of them reported it.`
    : `One reviewer read this change and reported the findings below. You are the only other agent that
will read this code before something acts on them, so decide each one against the code itself rather
than against how confidently it is written.`
}

${items
  .map(
    (f, i) => `${i + 1}. [${f.severity}/${f.category}] ${at(f)} — ${f.title}${
      finderCount > 1 ? `\n   Raised by: ${(f.foundBy || []).join(' and ') || 'one reviewer'}` : ''
    }
   Claim: ${f.rationale}${f.recommendation ? '\n   Suggested: ' + f.recommendation : ''}`
  )
  .join('\n\n')}

Read the real code and decide each one on its own evidence. Something downstream will act on
whatever survives by editing code, so a finding you pass through wrongly costs a wrong commit, and
one you kill wrongly ships a defect.

REFUTE a finding when: the code does not do what it claims, the case cannot occur, something
upstream already guards it, it describes pre-existing code the diff did not touch, or it is a style
preference presented as a defect.

UPHOLD it when you can point at the specific line and say what goes wrong.

FIRST, GROUP THE DUPLICATES. ${
  finderCount > 1
    ? `The two reviewers wrote their own prose, so one defect often appears
twice in different words, on different line numbers, sometimes filed under different categories.`
    : `One defect can still appear twice, in different words and on different line
numbers, when the reviewer met it from two directions and filed it under two categories.`
}
Nothing upstream can detect that, because telling one defect from two means reading the code. You
are the only stage that can.

For each finding, set \`duplicateOf\` to the number of an EARLIER finding in this list that names the
same underlying defect, or 0 when it is its own. Judge by what goes wrong in the code, never by
wording: "\`x\` is clobbered to nil by the transition it exists to survive" and "\`x\` can never hold a
value, so the fade-out renders nothing" are ONE defect. Two separate bugs that happen to sit in one
function are TWO, however similar they read. When you genuinely cannot tell, treat them as separate.

Still give a duplicate its own \`refuted\` and \`reason\`, judged on its own merits, in case the finding
it points at is the one that is wrong.

${
  finderCount > 1
    ? `**Two reviewers reaching the same defect independently is real evidence that it is genuine** — and
after your grouping above, that is exactly what a group of two or more is. Weigh it accordingly and
refute such a finding only when you can say concretely why they are both wrong. It never raises
severity, only confidence.

A finding only one raised is ordinary. The other reviewer not mentioning it is not evidence against
it — they may simply not have looked there.`
    : `Only one reviewer read this change, so nothing here carries more or less confidence for having
been raised, and there is no second opinion to weigh. Judge each finding on the code alone, and where
one rests on something you would have to guess at, say so in the reason rather than settling it from
the claim's tone.`
}

WHERE YOU ARE UNCERTAIN, resolve by that finding's severity:
- critical or warning -> UPHOLD it (refuted=false) and say what you could not determine. A wrongly
  killed defect ships. A wrongly kept one costs a single fix attempt.
- suggestion or nitpick -> REFUTE it (refuted=true). A missed suggestion is cheap. Chasing a false
  one is not.

Being certain overrides this. It governs doubt, never judgment.

${REGRADE_RULES}

Return one verdict per finding, in the same order, with \`index\` matching the numbering above.

${BATCH_TOOLS}

Never build, never run tests, never edit anything.`

const APPLY_RULES = `Follow /Users/kevin/GIT/claude/commands/apply.md exactly. In short: re-read before editing, apply the
minimal change, self-review each item by READING rather than by building, one commit per item,
allowed conventional-commit types, backtick identifiers, no AI attribution.

${BATCH_TOOLS}

COMPILE ONCE, after the last item, and DO NOT RUN TESTS. One compile of what the batch touched, not
per item: a Swift typecheck, \`compileDebugKotlin\`, \`cargo check\` — whichever the languages you edited
need to prove the tree still builds. That is the whole of your verification.

Running a test suite here is the single most expensive thing you can do, and it buys nothing. This
run's own gate runs the full suite over the settled tree, so every suite you run is a suite that runs
again, and every commit after yours invalidates yours anyway. Measured over 43 runs, fixers spent 70%
of their wall time blocked on suites the gate then repeated: \`ios-test.sh\` at a mean of 14m57s and
\`android-build testDebugUnitTest\` at 12-26m, against a compile's 1-3m. A broken fix is caught by the
gate, and a gate failure re-enters at the gate rather than buying a fresh review lap, so the recovery
is cheap and the insurance was not.

Read your own change instead. \`apply.md\` already tells you to self-review by READING, and a fix small
enough to make from a finding is one you can check by eye.

NEVER poll a running build. A wait loop of \`echo waiting\`, \`tail\` or \`sleep\` costs a full API round
trip per poll, each carrying your whole context, and it is the single most expensive mistake
available to you here. The sin is the polling, not the backgrounding: a build under the 10-minute
Bash ceiling runs in the FOREGROUND and blocks, and one that could exceed it MUST use
\`run_in_background\` or it is SIGTERM'd at the ceiling and the whole build is lost.

Having backgrounded it, wait for it WITHIN THE SAME TURN. \`apply.md\` tells you to end your turn and
be re-invoked; that is true for a normal session and FALSE for you. You are a workflow subagent, so
the only way your turn may end is by calling StructuredOutput — ending it any other way kills you
and your build, and no notification ever arrives. Do not use \`Monitor\` either; it ends your turn
for you. Instead wrap the command so its exit code lands in the output, and BLOCK on that sentinel:

  run_in_background:  { <your build command>; echo "__CONVERGE_RC=$?"; }
  then, timeout 600000:
    ${WAIT} "<the reported .output path>"

Run the wrapped command EXACTLY as written: no \`>\` redirect and no trailing \`&\`. \`run_in_background\`
is the only backgrounding involved, and it is what puts the sentinel into the \`.output\` file you then
wait on. Redirect stdout and the sentinel lands where this wait cannot read it, and you hang forever
on a build that already finished. \`__CONVERGE_STREAM_DECOUPLED\` is exactly that case, the wrapper
having exited with no sentinel, so re-launch without the redirect rather than waiting again.

${WAIT_RULES}

DO NOT push until the last step below says to. DO NOT run the full gate. Something downstream runs it.

Skip rather than guess. An item that no longer applies is recorded as skipped with a one-line
reason. A wrong fix is worse than an unaddressed one, because the next cycle grades the wrong fix
as fresh work.

## Report what you touched

\`touchedFiles\`: every file you edited, repo-relative. Exactly what your commits changed, and nothing
you merely read. It is checked against the files this branch already covers, so a fix that wrote
somewhere the branch does not go is caught and put to the user.

Report it even when you skipped every item, in which case it is empty.`

const fixReviewPrompt = (items) => `Work in ${cwd}. Address these ${items.length} review findings, in order.

${items
  .map(
    (f, i) => `${i + 1}. [${f.severity}/${f.triage}] ${at(f)} — ${f.title}
   Why: ${f.rationale}${
     (f.confirmedBy || []).length > 1
       ? '\n   Corroborated: two reviewers reached this independently (' +
         f.confirmedBy.join(' and ') +
         '), and a judge read the code and agreed they mean the same defect. Treat "I do not see the problem" as a reason to read further, not to skip it.'
       : ''
   }
   Suggested: ${f.recommendation || '(none given, work out the minimal fix yourself)'}${
     f.thread ? '\n   Thread: ' + f.thread + ' (' + f.source + ')' : ''
   }`
  )
  .join('\n\n')}

${APPLY_RULES}
${decisionBlock(items.map((f) => f.title))}${scopeBlock()}${ESCALATION_RULES}`

const fixGatePrompt = (g) => `Work in ${cwd}. The verification gate FAILED and you are fixing it.

Command: ${gateCmd}
Summary: ${g.summary}
${(g.failures || []).map((x, i) => `${i + 1}. ${x}`).join('\n')}

These are real defects, not style opinions: the code does not build, or its tests do not pass. Fix
the cause, never the symptom. Do not delete, skip, or weaken a test to make it pass. If a test is
genuinely wrong, say so in \`skipped\` with your reasoning rather than quietly changing it.

If this worktree has \`scripts/dev-red.py\`, first run \`python3 scripts/dev-red.py list\`. A failure
on a test or hook a listed claim names is the base branch's own and another session is fixing it:
never fix it here and never ask about it in \`needsInput\`. Report it in \`skipped\` naming the claim,
and fix only the rest.

${APPLY_RULES}

This is the ONE exception to the no-tests rule above: you MAY run the specific failing test, and only
that test, to confirm your fix. A test that just failed is evidence you are fixing the right thing,
which is exactly what a review fix does not have. Do not run its whole class or suite, and do not run
the whole gate. Something downstream re-runs it.
${decisionBlock([g.summary, ...(g.failures || [])])}${scopeBlock()}${ESCALATION_RULES}`

// `items` rather than `v.blockers`, because a verdict is only asked for `verdict` and `summary`:
// `blockers` is optional in the schema and an ADDRESS_FIRST that names none has been observed. The
// caller normalises it to the summary so this prompt always carries at least one work item, and so
// the batch a decision matches against is never empty.
const fixVerdictPrompt = (v, items) => `Work in ${cwd}. A final adversarial review returned ADDRESS_FIRST on this branch.

Summary: ${v.summary}
${items.map((x, i) => `${i + 1}. ${x}`).join('\n')}

These survived a full review-and-fix pass, so they are the subtle ones. Read the cited code
carefully before changing anything, and treat "I do not see the problem" as a reason to read further
rather than to skip.

${APPLY_RULES}
${decisionBlock([v.summary, ...items])}${scopeBlock()}${ESCALATION_RULES}`

// The verdict no longer sees a gate result, because the gate has not run yet. What it needs to
// know is that build and test status is not its to establish: without this, an adversarial reader
// told to find a reason not to merge returns ADDRESS_FIRST for "I cannot confirm this compiles",
// which is a fact about its own tools rather than about the branch.
// ---------------------------------------------------------------------------
// Review by a bot on GitHub
//
// With `reviewBot` set, a cycle's review is the bot's: a cheap agent waits for the bot's check run on
// the pushed head, and one Opus agent checks every open item against the code and marks it fix,
// reject or ask. The run's first read stops at items already open, since a new head answers none of
// them, so they are acted on before the bot is waited for. Fixes go to the usual fixer, which pushes
// and then replies in each fixed thread, so the push itself asks the bot for its next review. The
// bot's approval stands in for the verdict. Its state is read from its check run alone, never from
// review text, so nothing here drifts when the bot rewords a message.
// ---------------------------------------------------------------------------

const BOT_READ = BOT
  ? `python3 /Users/kevin/GIT/claude/scripts/converge-bot-review.py --repo ${BOT.repo} --pr ${BOT.pr} --bot ${
      BOT.login
    } --check '${BOT.check}'` +
    BOT.also.map((l) => ` --also ${l}`).join('') +
    ` --root ${cwd}`
  : null

// Reads per wait agent, each sleeping up to 270 seconds in the shell: about two hours, because a
// bot's review can queue behind a full CI run on a busy runner pool.
const BOT_WAIT_REPEATS = 28

const BOT_ITEM = {
  type: 'object',
  required: ['key', 'source', 'author', 'kind'],
  properties: {
    key: { type: 'string' },
    source: { enum: ['bot', 'also', 'maintainer'] },
    author: { type: 'string' },
    kind: { enum: ['thread', 'review'] },
  },
}

const BOT_WAIT = {
  type: 'object',
  required: ['state', 'head', 'draft', 'items'],
  properties: {
    state: { enum: ['waiting', 'missing', 'approved', 'changes', 'held', 'absent', 'unpushed', 'error'] },
    head: { type: 'string' },
    draft: { type: 'boolean' },
    items: { type: 'array', items: BOT_ITEM },
  },
}

const BOT_JUDGED = {
  type: 'object',
  required: ['items'],
  properties: {
    items: {
      type: 'array',
      items: {
        type: 'object',
        required: ['key', 'verdict', 'summary', 'rationale'],
        properties: {
          key: { type: 'string' },
          verdict: { enum: ['fix', 'reject', 'ask'] },
          summary: { type: 'string' },
          severity: { enum: ['critical', 'warning', 'suggestion', 'nitpick'] },
          category: FINDINGS.properties.findings.items.properties.category,
          triage: { enum: ['mechanical', 'clear-bug', 'judgment'] },
          file: { type: 'string' },
          line: { type: 'integer' },
          rationale: { type: 'string' },
          recommendation: { type: 'string' },
          reply: { type: 'string' },
          question: { type: 'string' },
          recommended: { type: 'string' },
          options: FIXED.properties.needsInput.items.properties.options,
        },
      },
    },
  },
}

// After the run asked the bot to review, a missing or unreviewed check is one the bot has not
// replaced yet, so the wait goes on through it, on a draft too. The first wait also ends on any open
// item.
const botWaitPrompt = (requested, first) => `Wait for ${BOT.login}'s review of pull request #${BOT.pr} in ${BOT.repo}, then
report what it found. Your only job is to run one command and copy what it prints.

Run this in ONE Bash call, in the foreground (do NOT use \`run_in_background\`), with \`timeout: 600000\`:

  ${BOT_READ} --wait 270${first ? ' --open-items' : ''}${requested ? ' --requested' : ''}

It sleeps inside the shell until the review settles or about four and a half minutes pass, then
prints one JSON object. Read its \`state\`, \`draft\`${first ? ' and \`items\`' : ''}:
${first ? '\n- \`items\` not empty, and \`state\` anything but \`unpushed\`: stop and report.' : ''}
- ${
  requested
    ? '\`waiting\`, \`missing\` or \`absent\`: a review was asked for and has not landed yet'
    : '\`waiting\`, or \`missing\` with \`draft\` false: the review is not done yet'
}. Run the identical command
  again, up to ${BOT_WAIT_REPEATS} calls in all.
- anything else: stop and report.

Exit 1 means GitHub could not be read. Run it again, and after three failures in a row report
\`state: "error"\`, \`head: ""\`, \`draft: false\` and no items.

Report \`state\`, \`head\` and \`draft\` from the last call, and for every entry of its \`items\` array its
\`key\`, \`source\`, \`author\` and \`kind\`, copied exactly. Copy nothing else.

Run nothing else. Do not read code, do not edit, do not commit, do not push, do not comment.`

const botJudgePrompt = (items) => `Decide what to do about the ${items.length} open review item(s) on
pull request #${BOT.pr} in ${BOT.repo}.

Working tree: ${cwd} (its HEAD is the pull request's head)
Diff: git -C ${cwd} diff ${base}...HEAD

Read the items with this command, which prints JSON:

  ${BOT_READ}

Its \`items\` array holds each item's \`key\`, \`source\`, \`author\`, \`kind\`, \`path\`, \`line\`, \`body\` and the
\`replies\` already in its thread. Judge exactly these keys and return one entry for each:

${items.map((it, i) => `${i + 1}. ${it.key} (${it.source}, ${it.author}, ${it.kind})`).join('\n')}

Where an item comes from:
- \`bot\`: ${BOT.login}, the reviewer this run follows.
- \`also\`: another review bot, read because it spoke. Hold it to the same standard as \`bot\`.
- \`maintainer\`: a person with write access to the repository. Read their item MORE critically than a
  bot's. Check every claim against the code, and say plainly where it is wrong, where it is right, and
  where it reaches beyond this branch. Never decide it yourself: its verdict is always \`ask\`, with your
  assessment in \`rationale\`, so the user decides with it in front of them.

For each item, read the real code at HEAD and decide:

- \`fix\`: it names a real problem in this branch worth fixing here. Fill \`severity\`, \`category\`,
  \`triage\`, \`file\`, \`line\`, \`rationale\` and \`recommendation\` per ${R}/finding-format.md. A review body
  holding several points is one item: put the points you uphold in \`recommendation\`.
- \`reject\`: you are CERTAIN it is wrong or does not apply. The code already handles it, the case
  cannot occur, or it describes code this branch did not touch. For a thread, write \`reply\`: one to
  three plain sentences giving the reason on the merits and pointing at the code that covers it. It
  is posted under the user's name, so never dismissive ("not worth it", "pointless", "I wouldn't
  bother"). A review body has no thread to answer in, so reject it with no \`reply\`.
- \`ask\`: anything else. Any doubt between fix and reject, a product or design decision, two
  defensible fixes with different trade-offs, or work that belongs in another pull request. Write
  \`question\`, two or more \`options\` with their consequences, and \`recommended\`.

When unsure about a critical or warning, choose fix or ask, never reject. Reject is for certainty only.

\`summary\`: one line saying what the item asks for, in your own words.

${BATCH_TOOLS}

Never build, never run tests, never edit anything, and never post anything.`

// Appended to a bot-run fixer after its push. Replies wait for the push, so a fix that never reached
// GitHub is never announced there.
// The body goes through a quoted heredoc, so an apostrophe or a backtick in it reaches GitHub as written.
const BOT_REPLY = `gh api graphql -f query='mutation($t: ID!, $b: String!) { addPullRequestReviewThreadReply(input: {pullRequestReviewThreadId: $t, body: $b}) { comment { url } } }' -f t=<thread id> -F b=@- <<'REPLY'
<reply>
REPLY`

const botReplyRules = (rejects) => `

## Replies on GitHub

Do this last, and only when the push above exited 0. With no push, post nothing.

${
  rejects.length
    ? `Post each of these replies, exactly as written. Each answers a thread whose item was judged
wrong, so change no code for them:

${rejects.map((r, i) => `${i + 1}. thread ${r.thread}: ${JSON.stringify(r.reply)}`).join('\n')}

`
    : ''
}For each numbered item above that has a \`Thread:\` line and that you fixed and committed, reply once
in that thread: "Fixed in <short sha>." and at most one more plain sentence on what changed. Never
reply for an item you skipped or put in \`needsInput\`, and never in a \`maintainer\` thread unless the
user's decision above tells you to. A \`maintainer\` review has no thread to answer in. When the
decision asks for an answer to one, list it in \`skipped\` with that answer, as you would post it, as
its \`reason\`.

Post with one Bash call per reply, the body between the heredoc markers exactly as written:

${BOT_REPLY}

Never resolve a thread, never submit a review, and never comment on the pull request itself.`

// Asks the bot for a review of a head it has not reviewed on its own.
const botRequestPrompt = () => `Ask ${BOT.login} to review pull request #${BOT.pr} in ${BOT.repo} by posting
one comment, with exactly this command:

  gh pr comment ${BOT.pr} --repo ${BOT.repo} --body '${BOT.request}'

Run nothing else. Report the comment as \`addressed\`, or the error in \`skipped\`.`

// Posts the reject replies when no fixer runs in the cycle to carry them.
const botReplyPrompt = (rejects) => `Post ${rejects.length} reply(ies) on pull request #${BOT.pr} in ${
  BOT.repo
}, exactly as written, one Bash call each:

${rejects.map((r, i) => `${i + 1}. thread ${r.thread}: ${JSON.stringify(r.reply)}`).join('\n')}

Post each with this command, the body between the heredoc markers exactly as written:

${BOT_REPLY}

Never resolve a thread, never edit or commit anything. Report the titles you posted as \`addressed\`
and any that failed in \`skipped\` with the error.`

// A review item's title, made from its GitHub id so it reads the same on every run. A decision is
// keyed on it, and a title the judge wrote fresh each time would match nothing on a resume.
const botTitle = (it) => it.author + ' ' + it.kind + ' ' + String(it.key).replace(/^[a-z]+:/, '')

// The question an `ask` item puts to the user. The judge's own question when it wrote one, and a
// plain fix, answer or leave choice otherwise, as for a maintainer's item it was told to assess.
const botQuestion = (it, j, title) => ({
  title: j.summary,
  finding: title,
  question:
    j.question ||
    it.author + (it.source === 'maintainer' ? ', a maintainer,' : '') + ' asks: ' + j.summary + '. What should this branch do?',
  why: j.rationale,
  recommended: j.recommended || '',
  options: nonEmpty(j.options) || [
    { label: 'Fix it', consequence: j.recommendation || 'the fixer makes the change the review asks for' },
    { label: 'Answer in the thread', consequence: 'the fixer posts the reply you give and changes no code' },
    { label: 'Leave it', consequence: 'nothing is changed and nothing is posted' },
  ],
})

// The states of a head the bot has not reviewed yet.
const BOT_UNREVIEWED = new Set(['waiting', 'missing', 'absent'])

// Why a bot run stopped without a review to act on, by the state its check run was in.
const BOT_SILENT = {
  waiting: (h) => (BOT ? BOT.login : 'the bot') + ' was still reviewing ' + h + ' after about two hours',
  missing: (h, draft) =>
    (BOT ? BOT.login : 'the bot') +
    ' has not started a review of ' +
    h +
    (BOT && BOT.request ? ', even after ' + BOT.request : '') +
    (draft ? '. The pull request is a draft, and a bot that skips drafts reviews it only when asked to' : ''),
  absent: (h) =>
    (BOT ? BOT.login : 'the bot') +
    "'s check on " +
    h +
    ' ended without a review' +
    (BOT && BOT.request ? ', even after ' + BOT.request : '. Re-run it on GitHub, then start converge again'),
  unpushed: (h) => 'the worktree HEAD is not ' + h + ', the head on GitHub, so the review would be of other code. Push first',
  error: () => 'GitHub could not be read, so the review is unknown',
}

const gateNote =
  gateCmd && gateCmd !== 'none'
    ? 'A verification gate (' +
      gateCmd +
      ') runs after this verdict, so whether the branch compiles and\nits tests pass is not yours to establish. Never withhold READY for want of that evidence. A defect\nyou can see by READING the code is still a blocker.'
    : 'No verification gate will be run on this branch, by request. That is not a defect and must not\naffect your verdict.'

// Only a gate offering a full tier gets this paragraph, so every other prompt stays byte-identical.
const fullGateNote =
  gateSteps && gateSteps.fullOptIn
    ? `
That gate runs a fast tier by default: compile, lint, unit tests and a launch check. UI test suites
and emulator launches run later on the base branch, and launch-critical files already force the full
tier by themselves. Set fullGate to a one-line reason only when this change carries a risk that only
those UI suites or an emulator launch would catch, such as a reworked screen flow, navigation, a
sheet or presentation change, or a rendering change. Leave it unset otherwise.
`
    : ''

// Lifted out of the loop so the loop body stays short enough to guard. Nothing here varies by
// cycle, which is also why the stamp it rides on carries no cycle number.
const verdictPrompt = () => `Give the final merge-readiness verdict on this change.

Working tree: ${cwd}
Diff: git -C ${cwd} diff ${base}...HEAD

Read first:
${R}/finding-format.md
${R}/correctness.md
${R}/reuse.md
${R}/spec.md

Then read the diff and the changed source as it stands now.

Read the WHOLE diff, every file in it. Not a sample, not the interesting-looking parts. You are the
only pass guaranteed to see all of it, so a file you skip is a file nothing checked.

${BATCH_TOOLS}

Your job is to find a reason this should NOT merge. Be adversarial, and judge the tree cold. Do not
treat the branch's own commit messages as evidence that anything was already checked: a commit
claiming to handle a case is a claim, never a verification.

${gateNote}
${fullGateNote}
Never build or run tests yourself.

Return READY only if you would merge it as it stands. When you return ADDRESS_FIRST, every blocker
must be specific enough for someone else to fix without asking you what you meant. Every blocker
you name is fixed before the branch merges, whatever its grade, so name as a blocker only what you
would refuse to merge with, and put everything else in the summary as a suggestion.

Start every blocker with its grade from the severity table in ${R}/finding-format.md, written
exactly as \`[critical] \` or \`[warning] \`. A commit message is never a blocker: the branch is
squash-merged, so its own commits never reach the base.

Also write three things for the pull request body. You are already reading the settled diff, so
these cost almost nothing here and save a whole second review pass:

- whatThisDoes: 2 to 5 sentences a non-specialist could follow. What was wrong or missing, what the
  change does now, what it gets the user. Ground it in the diff, never in the branch's own framing.
- versions: every version bumped, pinned or moved, as "<thing>: <old> to <new>" plus what it means
  for existing users or installs. Say "nothing bumped" when the sweep in ${R}/spec.md finds none.
- whatToTest: a manual testing guide from the diff. Preconditions, then "do X, expect Y" steps, then
  behaviour changes worth confirming, edge cases, and anything deliberately left as a placeholder.
  Never invent behaviour the code does not implement.`

// Now that the scope and areas are known, bind them into the stamp helpers declared at the top.
const safeScope = String(reviewScope).replace(/[^\w ,.:()|/+-]/g, ' ').replace(/\s+/g, ' ').slice(0, 400)
const safeAreas = BOT ? '' : AREAS.map((a) => a.key).join(',')

const phaseStamp = (ph, cyc) => stampCmd(ph, cyc, safeScope, safeAreas)
const stampFirst = (ph, cyc) => stampFirstCmd(phaseStamp(ph, cyc))
const stampLast = (ph, cyc, when) => stampLastCmd(phaseStamp(ph, cyc), when)

// A refuter is never weaker than the finder. See rubrics/model-tiers.md.
//
// A dead or malformed refuter keeps every finding rather than dropping it. Losing a real defect
// because a judge failed to answer is the one outcome this stage must never produce.
const refute = (items, model, area) => {
  if (!items.length) return Promise.resolve([])
  return agent(refuteBatchPrompt(items), {
    label: 'verify:' + area,
    phase: 'Verify',
    schema: VERDICTS,
    model,
  }).then((res) => {
    const verdicts = (res && res.verdicts) || []
    const killed = new Set(verdicts.filter((v) => v && v.refuted).map((v) => v.index))
    regrade(items, verdicts)
    return items.filter((f, i) => !killed.has(i + 1) && isBlocker(f))
  })
}

// Correctness runs on both models independently. The one barrier in this script, and it is
// justified: the merge genuinely needs both result sets at once.
const runCorrectness = async () => {
  if (CORRECTNESS_MODELS.length === 0) return []
  const runs = await parallel(
    CORRECTNESS_MODELS.map((m) => () =>
      agent(reviewPrompt(CORRECTNESS), {
        label: 'scan:correctness:' + m,
        phase: 'Review',
        schema: FINDINGS,
        model: m,
      }).then((r) => ({ model: m, findings: ((r && r.findings) || []).filter(isBlocker) }))
    )
  )

  const byKey = new Map()
  for (const run of runs.filter(Boolean)) {
    for (const f of run.findings) {
      const k = key(f)
      const hit = byKey.get(k)
      if (hit) hit.models.push(run.model)
      else byKey.set(k, { finding: f, models: [run.model] })
    }
  }

  const entries = [...byKey.values()]
  entries.forEach((e) => {
    e.finding.foundBy = e.models
  })

  log('correctness: ' + entries.length + ' finding(s) from ' + CORRECTNESS_MODELS.length + ' model(s)')

  // Every finding goes to the refuter, including ones both models appear to have raised.
  //
  // There used to be a shortcut here: an "agreed" finding skipped refutation, on the grounds that
  // two independent models beat one refuter's opinion. The reasoning is sound and the test was not.
  // `key` matches on prose, which two models never write identically, so `models.length > 1` was
  // unreachable and the shortcut never once fired. Restoring it would need the judge-side grouping
  // that `runJudged` does, and until `deep` has that, refuting everything is what already happens.
  return refute(entries.map((e) => e.finding), 'opus', 'correctness')
}

// Spawn one finder. `stamps` marks the single pack that carries the board's review stamp, which at
// `quick` and `standard` has no classifier to ride on. It is deliberately stamped WITHOUT a cycle
// number: that keeps the clean-context rule intact on the ground it actually rests on, since the
// prompt stays byte-identical every cycle and nothing in it says an earlier cycle happened. The
// board reads the cycle from the fix and gate stamps, which do carry it.
const finder = (p) =>
  agent((p.stamps ? stampFirst('review') : '') + reviewPrompt(p), {
    label: 'scan:' + p.key,
    phase: 'Review',
    schema: FINDINGS,
    model: p.model,
  })

const runAreas = (packs = PACKS) =>
  pipeline(
    packs,
    (p) => finder(p),
    // A self-refuting pack already did this inside its own pass, so an independent refuter here
    // would re-read the same worktree to re-answer the question it just answered. A judged pack is
    // handled by runJudged below and never reaches this branch.
    (res, p) => {
      const found = ((res && res.findings) || []).filter(isBlocker)
      return p.selfRefute ? found : refute(found, p.model, p.key)
    }
  )

// `standard`: one or two independent finders over the whole diff, then one judge over the merge.
//
// At `opus` strength the barrier here is genuine — the judge's whole value is seeing both sets at
// once, because agreement between two models that never saw each other is the strongest signal
// available and it does not exist until both have reported. At `sonnet` strength there is a single
// finder, so the barrier costs nothing and one code path serves both.
const runJudged = async () => {
  const runs = await parallel(PACKS.map((p) => () => finder(p).then((r) => ({ p, r }))))

  const byKey = new Map()
  for (const run of runs.filter(Boolean)) {
    for (const f of ((run.r && run.r.findings) || []).filter(isBlocker)) {
      const k = key(f)
      const hit = byKey.get(k)
      if (hit) hit.foundBy.push(run.p.model)
      else byKey.set(k, { finding: f, foundBy: [run.p.model] })
    }
  }

  const merged = [...byKey.values()]
  if (!merged.length) return []

  merged.forEach((e) => {
    e.finding.foundBy = e.foundBy
  })

  const items = merged.map((e) => e.finding)
  log('review: ' + items.length + ' finding(s) from ' + PACKS.length + ' reviewer(s)')

  const res = await agent(judgePrompt(items, PACKS.length), {
    label: 'judge',
    phase: 'Verify',
    schema: VERDICTS,
    model: strength,
  })

  // A dead or partial judge keeps everything, and groups nothing. Losing a real defect because the
  // judge failed to answer is the one outcome this stage must never produce, and an ungrouped
  // duplicate only costs a redundant fix.
  const verdicts = (res && res.verdicts) || []
  const killed = new Set(verdicts.filter((v) => v && v.refuted).map((v) => v.index))

  // Fold each duplicate into the finding it names, so the fixer gets one work item per defect
  // instead of one per reviewer. Walk to the root, since 3 -> 2 -> 1 is a chain the judge may
  // legitimately report, and ignore a self-reference or a forward pointer rather than looping.
  const rootOf = (i) => {
    const steps = new Set()
    let node = i
    for (;;) {
      const v = verdicts.find((x) => x && x.index === node)
      const to = v && v.duplicateOf
      if (!to || to >= node || to < 1 || steps.has(to)) return node
      steps.add(to)
      node = to
    }
  }

  const foldedInto = new Map()
  items.forEach((f, i) => {
    const idx = i + 1
    const root = rootOf(idx)
    if (root === idx) return
    // A duplicate of a finding the judge refuted is not evidence of anything, so it is dropped with
    // its root rather than promoted back into work.
    foldedInto.set(idx, root)
    const target = items[root - 1]
    if (target) target.foundBy = [...new Set([...(target.foundBy || []), ...(f.foundBy || [])])]
  })

  const moved = regrade(items, verdicts)
  const kept = items.filter((f, i) => !killed.has(i + 1) && !foldedInto.has(i + 1) && isBlocker(f))
  kept.forEach((f) => {
    if ((f.foundBy || []).length > 1) f.confirmedBy = f.foundBy
  })

  const both = kept.filter((f) => (f.foundBy || []).length > 1).length
  log(
    'judge: kept ' +
      kept.length +
      ' of ' +
      items.length +
      (foldedInto.size ? ', ' + foldedInto.size + ' folded as duplicate(s)' : '') +
      (moved ? ', ' + moved + ' re-graded' : '') +
      (both ? ', ' + both + ' raised by both models' : '')
  )
  return kept
}

// ---------------------------------------------------------------------------
// State
// ---------------------------------------------------------------------------

const seen = new Map() // fingerprint -> cycle it was first raised in
const applied = []
const skipped = []
const commits = []
const needsInput = []
const reRaised = [] // answered questions a fixer asked again, so the answer plainly did not land
const history = [] // one line per cycle, so the caller can explain what happened

// Review findings the run chose not to fix: warnings raised after `FULL_BAR_CYCLES`, and commit
// messages at any cycle. Never a verdict blocker, which is fixed at every cycle. Keyed so a warning every later lap raises again is listed once, as first worded.
const followUps = new Map()
const defer = (items) => {
  for (const f of items) {
    const k = typeof f === 'string' ? 'verdict|' + norm(f) : key(f)
    if (!followUps.has(k)) followUps.set(k, typeof f === 'string' ? f : at(f) + ' — [' + f.severity + '] ' + f.title)
  }
  if (items.length) log('Cycle ' + cycle + ': ' + items.length + ' left as follow-up(s), not fixed')
}

// The branch's own territories, fixed for the whole run. Null or empty disarms the guard, matching
// how triage, the classifier and the judge all fail open in this file: a guard that cannot establish
// what a branch covers must never invent a scope for it. Being disarmed is logged, because a guard
// that never armed otherwise reads exactly like a run that found nothing.
const baseline = branchFiles ? territoriesOf(branchFiles) : null
const ruledOn = new Set() // territories already raised, so one crossing is asked about once

log('Review scope: ' + reviewScope)
log(
  baseline && baseline.size
    ? 'Branch covers: ' + [...baseline].join(', ') + ' — a fix crossing out of those stops to ask'
    : 'Scope guard: unarmed, nothing will be checked for out-of-area work (' +
      (branchFiles ? 'this branch touches no ' + territories.join('/') + ' area' : 'the caller passed no branchFiles') +
      ')'
)

let cycle = 0
let stop = null
let gate = null
let verdict = null
let pending = null // what is still unresolved when the loop ends early

// The most recent word on this branch, refreshed every time the loop decides to spend another
// cycle. It is what `needs-approval` reports, so "approve more to continue" is an informed decision
// rather than a guess.
//
// Reading it off `gate` and `verdict` at the end instead was both vague and stale. Vague, because a
// budget spent on review laps leaves both null and the run reported the useless "still had blockers
// at the end of the last cycle" — which is what all three of the runs that hit the cap in one
// measured window said, naming nothing. Stale, because a gate that failed in cycle 3 and was fixed
// in cycle 4 is still sitting in `gate` when cycle 5 runs out, and would be reported as current.
let outstanding = null

// One retry is spent on a gate that could not run, then the run stops rather than looping. Latched
// rather than per-failure: the budget is the only other bound, and burning it alternating between
// two machine problems tells the user nothing the first one did not.
let regatedOnce = false

// One retry for a gate agent that died. See `GATE_DIED_NOTE`.
let gateAgentRetried = false

// Every territory this fix reached that the branch does not cover, as questions for the user.
//
// This runs in `record`, the one choke point all three fix sites share, so it is one check rather
// than three that can drift apart. It DETECTS rather than prevents: a fixer commits as it goes, so
// by the time its report arrives the files are written and usually committed. Clause 4 is the
// preventer and this is the receipt, which is why the question names the files and the commits and
// offers dropping them — only the caller can run git.
const scopeCrossings = (fixed) => {
  if (!baseline || !baseline.size) return []

  const byTerritory = new Map()
  for (const f of fixed.touchedFiles || []) {
    const t = territoryOf(f)
    if (!t || baseline.has(t) || ruledOn.has(t)) continue
    if (!byTerritory.has(t)) byTerritory.set(t, [])
    byTerritory.get(t).push(relOf(f))
  }

  const raised = []
  for (const [t, files] of byTerritory) {
    ruledOn.add(t)
    const answer = crossingDecision(t)
    if (answer) {
      // Approving folds the territory into the branch, so later cycles and later resumes stay quiet.
      // Rejecting does NOT fold it in, and merely stops it being asked again: re-asking cannot move
      // a tree only the user can clean up, and treating any answer as approval would silently allow
      // the widening they just refused.
      if (norm(answer) === norm(APPROVE_CROSSING)) {
        baseline.add(t)
        log('  scope: ' + t + ' is part of this branch by your earlier answer')
      } else {
        log('  scope: ' + t + ' stays out of scope by your earlier answer, and is still in the worktree')
      }
      continue
    }
    log('  scope: this fix crossed into ' + t + ', which this branch does not cover')
    raised.push({
      title: scopeTitle(t),
      question:
        'This fix wrote into `' + t + '`, a deliverable this branch does not otherwise touch. Widen the branch to cover it, or leave it out?',
      why:
        'Files: ' +
        files.join(', ') +
        '. Commits this cycle: ' +
        ((fixed.commits || []).join(', ') || 'none') +
        '. The code is already written and probably committed, so this reports a widening rather than preventing one. ' +
        'It is worth your answer because the code is most likely correct in itself, so no later review pass would question ' +
        'it — only its placement is wrong, and nothing downstream checks placement.',
      recommended: 'Leave it out, and drop that work',
      options: [
        {
          label: APPROVE_CROSSING,
          consequence:
            'The work stays and the branch now covers ' +
            t +
            ' too. Update the pull request body and its labels to match, or they advertise a scope it no longer has.',
        },
        {
          label: 'Leave it out, and drop that work',
          consequence:
            'Revert or remove those files yourself before resuming, because the run cannot. Left in place for another cycle they become indistinguishable from intended work. Track the underlying finding on its own.',
        },
      ],
    })
  }
  return raised
}

const record = (fixed) => {
  applied.push(...(fixed.addressed || []))
  skipped.push(...(fixed.skipped || []))
  commits.push(...(fixed.commits || []))

  // What a fixer actually did is the most useful per-cycle signal there is, and it was the one
  // thing the run never reported: the loop logged how many blockers went IN and nothing about what
  // came out. `/workflows` is the only live view of a background run, so a stage that reports
  // nothing reads as a stall.
  const parts = [(fixed.addressed || []).length + ' addressed']
  if ((fixed.commits || []).length) parts.push((fixed.commits || []).length + ' commit(s)')
  if ((fixed.skipped || []).length) parts.push((fixed.skipped || []).length + ' skipped')
  if ((fixed.needsInput || []).length) parts.push((fixed.needsInput || []).length + ' needing a decision')
  log('  fixed: ' + parts.join(', '))
  if ((fixed.commits || []).length && fixed.pushed !== true) {
    const why = fixed.pushed === false ? fixed.pushNote || 'no reason given' : 'the fixer did not say'
    log('  not pushed: ' + why)
    history.push('cycle ' + cycle + ': the fix commits were not pushed (' + why + ')')
  }
  ;(fixed.skipped || []).forEach((s) => log('    skipped ' + s.title + ' — ' + s.reason))

  // A fixer asking a question the user has ALREADY answered is not a question, it is a report that
  // the answer did not reach it. Re-asking would put the same choice to the user a second time and
  // hand it back to a fixer that has just demonstrated it will not act on it, which is a loop with
  // the user inside it. So a re-raise is split off from the fixer's genuinely new questions and
  // stops the run instead. The new ones are still recorded, because a stop is not a reason to lose
  // them, and the summary lists both.
  const asked = fixed.needsInput || []
  const again = asked.filter((q) => answeredDecisionFor(q.title))
  again.forEach((q) => {
    const t = answeredDecisionFor(q.title)
    if (!reRaised.includes(t)) reRaised.push(t)
    log('  decision: "' + t + '" was answered, and the fixer asked it again rather than applying it')
  })

  // After the line above, so the fixer's own report reads as its own and the guard's findings read
  // as the guard's. `scopeCrossings` logs a line per territory as it goes.
  const raised = [...asked.filter((q) => !again.includes(q)), ...scopeCrossings(fixed)]
  if (raised.length > 0) needsInput.push(...raised)

  // A re-raise outranks a fresh question: both stop the run, and only one of them says the loop is
  // no longer acting on what the user already told it.
  if (again.length > 0) return 'decision-unapplied'
  return raised.length > 0 ? 'needs-input' : null
}

// Ends the run when an agent's base check found a conflict. It outranks a fixer's questions: asking
// the user about code the rebase is about to rewrite wastes the answer, and the run that follows the
// rebase raises whatever still applies.
const conflicted = (r, where) => {
  if (!r || r.baseConflict !== true) return false
  const files = nonEmpty(r.conflictFiles) || ['(the check named no file)']
  stop = 'base-conflict'
  pending = files.map((f) => 'conflicts with ' + base + ': ' + f)
  history.push('cycle ' + cycle + ': ' + base + ' moved and now conflicts, stopped ' + where)
  log('Cycle ' + cycle + ': ' + base + ' now conflicts with this branch (' + files.join(', ') + '), stopping ' + where)
  return true
}

// Did a fixer change the tree at all? A fixer that commits nothing and touches nothing has left the
// tree byte-identical to the one the previous stages just read.
const changedTheTree = (fixed) =>
  ((fixed && fixed.commits) || []).length > 0 || ((fixed && fixed.touchedFiles) || []).length > 0

// A breakage on the base branch itself fails every branch whose gate reaches it. Fixed by each branch's
// own fixer, the same lines got fixed several times over, and the first merge left every other branch
// conflicting. A repo that ships a claim record (Patchly's scripts/dev-red.py, protocol in its
// docs/contributing.md "When `dev` is red") lets one session claim the breakage and the rest stand
// down, and this is where a gate learns which of its failures are claimed.
const DEV_RED_QUESTION = `
Then, ONLY if this worktree has \`scripts/dev-red.py\`, a THIRD question: is any failure the base
branch's own rather than this branch's? Skip this entirely when that file does not exist, and leave
\`devRed\` unset.

A failure ${base} owns is never \`environment\`, never this branch's to fix, and never a question for
anyone. The claim record says who fixes it: you either name the claim that covers it or make one, and
the run stops until that fix lands.

- A half whose verdict reads \`DEV-RED\`, or a gate that left with exit 73 (\`GATE_DEV_RED_EXIT\`),
  was held back by a claimed base breakage. Its \`DEV-RED\` lines name the claims. Set
  \`devRed: true\`.
- For each half reported FAIL, run \`python3 scripts/dev-red.py match --log <that half's log>\`. Each
  line it prints is a claim the log names: \`<id> <status> <checks> <owner>\`. A failure a claim
  names is the base's, whatever its status. The one exception is a \`suspected\` claim whose owner
  reads \`gone\`: it was abandoned, so claim the check afresh as below, which replaces it.
- A failure no claim names is the base's own when it names no file and no test this branch's diff
  (\`git diff --name-only ${base}...HEAD\`) touches:
  - a lint, format or static-analysis rule (a pre-commit hook, clippy, ktlint, detekt, swiftlint) on a
    file outside the diff. These rules read the file they name, so a branch that did not touch it
    cannot have broken it. Always the base's.
  - a failing test, when neither its test file nor the code it exercises is in the diff.
  - a compile error, when every file it names is outside the diff.
  When a failure names any file in the diff, it is the branch's own, whatever else is true.

  Claim each base-owned failure at once, before another session starts fixing it, then set
  \`devRed: true\`:

    python3 scripts/dev-red.py claim <short-slug> --half <ios|hooks|android> \\
        --kind <test|hook|compile> --target <test id or hook id> --owner-pid ${ownerPid || '$PPID'}

  \`--target\` is an XCTest id (\`PatchlyTests/Class/testMethod\`) on ios, a Gradle filter
  (\`gold.patchly.app.FooTest.method\`) on android, and a nextest test name or a pre-commit hook id
  on hooks. Several failing checks of one kind in one half go in one claim: repeat \`--target\`. A
  compile claim takes no target. Exit 4 means another session claimed it first. That is the same
  outcome: its message names the claim, so report that id. Never claim a failure in a file this
  branch changed, and never confirm, take over, fix or resolve a claim: the session that owns a red
  base does all of that.

Put every claim id that covers a failure in \`devRedClaims\`. When EVERY failure is covered, set
\`devRed: true\`. When some failure is the branch's own, set \`devRed: false\`, list only the
branch's own failures in \`failures\`, and name the claimed ones in \`summary\`.

\`dev-red.py\` and that \`git diff\` are the only commands allowed here beyond those named above. A
claim is the one write, and it lands outside the worktree, so it edits nothing in the branch.
`

// Lifted out of the loop so the same text serves the first attempt and the one retry a dead agent
// gets. Nothing in it varies by cycle, which is why the stamp it rides on is the only cycle-aware
// part of the call.
const gateRunPrompt = (cmd, note) => `Work in ${cwd}. Run exactly this command, once:

${cmd}

This gate runs well past the 10-minute foreground Bash ceiling, so start it with \`run_in_background\`,
wrapped so its exit code lands in the output as a sentinel:

  { ${cmd}; echo "__CONVERGE_RC=$?"; }

Run that line EXACTLY as written. Do NOT add a \`>\` redirect and do NOT add a trailing \`&\`. Setting
\`run_in_background\` is the only backgrounding involved, and it is what puts the sentinel into the
\`.output\` file you are about to wait on. Redirect stdout and the sentinel lands in a file this wait
never reads, so the gate passes and you never learn it: the run then hangs forever while looking
exactly like a slow gate. That has already cost one run 1h43m on a gate that passed in 8 seconds.

Then WAIT FOR IT WITHIN THIS SAME TURN. You are a workflow subagent: the only way your turn may end
is by calling StructuredOutput. Ending it any other way kills you and SIGTERMs the gate with you,
and NOTHING re-invokes you — a background-task notification never arrives. Do not end your turn to
wait, and do not use \`Monitor\`, which ends it for you.

Wait by BLOCKING on the sentinel in ONE Bash call, given \`timeout: 600000\`:

  ${WAIT} "<the .output path the background task reported>"

It catches a gate that finished before you started waiting. \`__CONVERGE_RC=0\` is a pass and anything
else is a failure — trust that code, not your reading of the log.

\`__CONVERGE_STREAM_DECOUPLED\` means the wrapper already exited without ever emitting a sentinel, so
the sentinel is going somewhere this wait cannot read and will never arrive. That is a different
thing from a slow gate and waiting again cannot fix it. Re-launch the gate exactly as written above,
with no redirect and no trailing \`&\`. The script checks the sentinel before the exit marker on every
lap, so a gate that finished during a sleep reports its code and never lands here.

${WAIT_RULES} If a hook blocks the wait anyway, say so in your report rather than falling back to a
wait that cannot terminate.

Run nothing beyond the bookkeeping command, the gate, and reads of its output. Do not fix anything,
do not edit, do not commit, do not amend, do not push.
Report whether it passed. On failure, read back enough of the output file to list the specific
failures with file and message, enough for someone else to fix them without re-running it.

Then answer a SECOND question about any failure: could this branch's code have caused it?

Set \`environment: true\` when it could NOT — when the gate never got as far as judging the code:

- it refused to start on a precondition it names, such as an unclean tree or a missing
  machine-local file the repository does not track
- it could not get a resource: an exhausted simulator or device pool, a build slot it never got
- admission control turned it away because something else was already building the same thing, which
  a repository usually signals with a documented exit code rather than a compiler message
- it was still running when you stopped waiting, or a lane never finished
- it died naming no file, no test and no rule
- the recipe or a tool it needs is missing

Set \`environment: false\` for anything a person could fix by editing this branch: a failing test, a
compile error, a lint or format rule, a hook that rejected the commit. When a run mixes the two, the
code failure wins: \`environment: false\`, and list it.

Getting this wrong towards \`false\` costs one wasted fix attempt. Getting it wrong towards \`true\`
lets a real failure through, so when a failure names a file in this branch, it is not environment.
` + DEV_RED_QUESTION + (note || '')
const gatePrompt = (note) => gateBaseCheck + gateRunPrompt(gateCmd, note)

// An agent that died is not a gate that failed, and the difference is usually the whole answer: the
// gate agent is one Sonnet turn told to block for as long as the gate takes, measured up to 105
// minutes, so an API timeout kills it on exactly the runs where the gate was slowest. Four died in
// one 48h window and three runs ended `gate-failed` because of it, one of which a human rescued by
// running the gate by hand and finding it green.
//
// So the death buys a retry rather than ending the run. A gate command that records its result
// against the tree it ran on answers the second attempt in seconds.
const GATE_DIED_NOTE = `

An earlier attempt at this identical gate died before it could report, so this is a retry. The
command it started may well have finished. Run the command again exactly as instructed above rather
than assuming a full fresh run is needed: if it returns quickly because it recognised the tree and
reused what the first attempt produced, that is a real result and you report it as one.`

// ---------------------------------------------------------------------------
// The stepped gate: start, one wait for every half, verdict
// ---------------------------------------------------------------------------

const GATE_WAIT = {
  type: 'object',
  required: ['ending', 'halves'],
  properties: {
    ending: { enum: ['running', 'done', 'died'] },
    halves: {
      type: 'array',
      items: {
        type: 'object',
        required: ['label', 'state', 'finished'],
        properties: {
          label: { type: 'string' },
          state: { type: 'string' },
          finished: { type: 'boolean' },
        },
      },
    },
  },
}

// How many times one wait agent runs the wait before it reports the gate still running. Each call
// sleeps in the shell for up to four and a half minutes, under the five-minute prompt cache so a
// wake-up rereads the agent's context rather than writing it again. So this is roughly two hours of
// gate per agent, longer than any measured gate, and a wait that hits it is reported rather than
// looped on forever.
const GATE_WAIT_REPEATS = 28

// One wait agent covers the whole gate run, and a successor starts only when an agent spent all its
// repeats with a half still running. The cap turns a gate that keeps doing that into an environment
// failure rather than an unbounded string of agents.
const GATE_WAIT_CAP = 8

const gateWaitPrompt = (known) => `Work in ${cwd}. A gate is running in the background, started by an
earlier step. Your only job is to wait until every half of it has finished and report what it printed.

Run this command in ONE Bash call, in the foreground (do NOT use \`run_in_background\`), with
\`timeout: 600000\`:

  ${gateSteps.wait} --known "${known.join(' ')}"

It sleeps inside the shell until a half not named in \`--known\` finishes, the run ends, or about four
and a half minutes pass, then prints one line per half (\`<label>: <state>\`) and a last line
\`gate-wait: running\`, \`gate-wait: done\` or \`gate-wait: died\`. Sleeping in the shell costs nothing,
which is why it is one call rather than a loop of short ones.

While the last line is \`gate-wait: running\`, run the command again, with \`--known\` naming every half
whose state no longer starts with \`running\`, space-separated, so the next call waits on the halves still
going. Keep calling it until the last line is \`gate-wait: done\` or \`gate-wait: died\`, up to
${GATE_WAIT_REPEATS} calls in all, then report. Do not report between calls.

Report \`ending\` from the last line of your last call, and every half's line from that same call: \`label\`, \`state\` (the text after
\`<label>: \`), and \`finished\`, which is false only when the state starts with \`running\`.

Run nothing else. Do not fix anything, do not edit, do not commit, do not push, and never stop, kill or
restart the gate: it outlives you on purpose.`

const GATE_START_NOTE = `

This command is the first step of a gate run in steps. It makes the gate's up-front checks and, when
they pass, hands the halves to a background supervisor and exits 0, which is a pass for this step:
the halves themselves are reported by later steps. A non-zero exit means a check refused the run
before any half started.`

const GATE_VERDICT_NOTE = `

This command is the last step of a gate run in steps, and every half has already finished: it prints
the per-half verdict and leaves with the gate's exit code. Each half's own log is named on a
\`==> gate: [<label>] log:\` line; read the failures from the log of the half reported FAIL. A half
reported STOPPED was ended because another half failed first, and is not a failure of its own.`

// One step agent, retried once if it dies. A death costs nothing here that a retry must repay: the
// halves run under a supervisor no agent owns, so a dead start or wait left the gate running, and the
// retry reads the same state the first attempt would have.
//
// Start and wait run on Haiku: each runs one command and reports what it printed. The verdict step
// stays on Sonnet, because it reads the failing half's log and classifies the failure.
const gateStep = async (name, prompt, schema, model, cycle) => {
  const opts = { label: 'gate:' + name + ':' + cycle, phase: 'Gate', schema, model }
  const first = await agent(prompt, opts)
  if (first) return first
  log('Cycle ' + cycle + ': the gate ' + name + ' agent died, retrying it once')
  return await agent(prompt + GATE_DIED_NOTE, { ...opts, label: opts.label + ':retry' })
}

// The gate's first agent opens with the board stamp and, after a fresh READY verdict, saves that
// verdict so a later run on the same change can start here. A reused verdict is already saved.
const gateOpening = (cycle) =>
  stampFirst('gate', cycle) +
  (verdict && verdict.verdict === 'READY' && !verdictReused
    ? `Then run this second command, copied exactly as written, heredoc included:

bash ${READY_RECORD} record --root ${cwd} --base ${base} <<'CONVERGE_READY_VERDICT'
${JSON.stringify(verdict)}
CONVERGE_READY_VERDICT

It saves the verdict for a later run, under the same bookkeeping rules as the command above.

`
    : '')

// The start command, asking for the full tier when the verdict gave a reason for it. The reason is
// single-quoted for the shell and flattened to one bounded line.
const fullGateStart = () => {
  const reason = verdict && typeof verdict.fullGate === 'string' ? verdict.fullGate.replace(/\s+/g, ' ').trim().slice(0, 200) : ''
  if (!gateSteps.fullOptIn || !reason) return gateSteps.start
  return gateSteps.fullOptIn + "='" + reason.replace(/'/g, "'\\''") + "' " + gateSteps.start
}

// The stepped gate, answering in the same shape as the single gate agent so everything after it in
// the loop is unchanged. Null means a step agent died twice.
const runSteppedGate = async (cycle) => {
  const started = await gateStep(
    'start',
    gateOpening(cycle) + gateBaseCheck + gateRunPrompt(fullGateStart(), GATE_START_NOTE),
    GATE,
    'haiku',
    cycle
  )
  if (!started) return null
  if (!started.passed) {
    log('Cycle ' + cycle + ': gate start refused — ' + started.summary)
    return started
  }
  const known = []
  let ending = 'running'
  for (let waits = 0; ending === 'running'; waits++) {
    if (waits >= GATE_WAIT_CAP) {
      const still = gateSteps.halves.filter((h) => !known.includes(h))
      return {
        passed: false,
        environment: true,
        summary: 'the gate was still running after ' + waits + ' waits (' + still.join(', ') + ')',
        failures: still.map((h) => h + ' never finished'),
      }
    }
    const pendingHalves = gateSteps.halves.filter((h) => !known.includes(h))
    const w = await gateStep('wait:' + pendingHalves.join('+'), gateWaitPrompt(known), GATE_WAIT, 'haiku', cycle)
    if (!w) return null
    for (const h of gateSteps.halves) {
      const line = (w.halves || []).find((x) => x.label === h)
      if (line && line.finished && !known.includes(h)) {
        known.push(h)
        log('Cycle ' + cycle + ': gate ' + h + ': ' + line.state)
      }
    }
    ending = w.ending
  }
  if (ending === 'died') log('Cycle ' + cycle + ': the gate run ended before every half reported')
  return await gateStep('verdict', gateRunPrompt(gateSteps.verdict, GATE_VERDICT_NOTE), GATE, 'sonnet', cycle)
}

// ---------------------------------------------------------------------------
// The loop. Gate and verdict are INSIDE it: a failed gate and an ADDRESS_FIRST
// verdict both feed back as work, which is what makes "until READY" true.
// ---------------------------------------------------------------------------

// Where the next lap starts. Normally 'review', because a fix is code no reviewer has seen. It is
// 'gate' after a gate failure the fixer left the tree unchanged for (see that branch below), and on a
// run handed a READY verdict for this same tree. 'verdict' on a run handed one for this same change
// on a base that has since moved.
let entry = priorVerdict ? (priorTreeUnchanged ? 'gate' : 'verdict') : 'review'
// Cleared the moment a verdict agent runs, since that verdict is this run's own and gets saved.
let verdictReused = !!priorVerdict
if (priorVerdict) {
  verdict = priorVerdict
  history.push(
    priorTreeUnchanged
      ? 'cycle 1: reused a READY verdict from an earlier run on the same change'
      : 'cycle 1: reused the review from an earlier run on the same change, re-took the verdict'
  )
}

// What the bot said on the lap that reached the verdict, in place of a verdict agent's summary.
let botApproval = null
// Whether the next bot wait carries the review stamp: the first does, and one after a lap with no fixer.
let botStampWait = true
// Answered decisions a fixer has carried out, by item title, with its skip note when it left one. Such
// an item stays open on GitHub until someone answers it there, which this run may not do for a review
// body, so it is owed a reply rather than counted as a repeat.
const botDecided = new Map()
// The decided items still open at the last read.
let botOwed = []

while (cycle < budget) {
  cycle++
  const startAt = entry
  entry = 'review'

  if (startAt === 'review' && BOT) {
    // --- 1. Review, by the bot on GitHub ----------------------------------
    phase('Review')
    log('Cycle ' + cycle + '/' + budget + ': waiting for ' + BOT.login + "'s review of the pushed head")
    const waitFor = (requested) =>
      agent((botStampWait && !requested ? stampFirst('review', cycle) : '') + botWaitPrompt(requested, cycle === 1 && !requested), {
        label: 'bot:wait:' + cycle + (requested ? ':requested' : ''),
        phase: 'Review',
        schema: BOT_WAIT,
        model: 'haiku',
      })
    let read = await waitFor(false)
    botStampWait = false
    // Items open when the run starts are acted on before the bot has reviewed the head, since neither
    // a request nor the bot's review of this head answers them. Only the first read: a later one would
    // bring back the earlier review this run has just fixed.
    const early = cycle === 1 && !!read && BOT_UNREVIEWED.has(read.state) && (read.items || []).some((it) => it && it.key)
    // A head the bot has not reviewed on its own, as a draft or a paused pull request, is asked for
    // once per cycle when the config names how.
    if (!early && read && (read.state === 'missing' || read.state === 'absent') && BOT.request) {
      log('Cycle ' + cycle + ': ' + BOT.login + ' has not reviewed the head, asking with ' + BOT.request)
      const asked = await agent(botRequestPrompt(), {
        label: 'bot:request:' + cycle,
        phase: 'Review',
        schema: FIXED,
        model: 'haiku',
      })
      if (asked && (asked.addressed || []).length) {
        history.push('cycle ' + cycle + ': asked ' + BOT.login + ' to review with ' + BOT.request)
        read = await waitFor(true)
      } else {
        log('Cycle ' + cycle + ': the request could not be posted')
      }
    }
    const state = read ? read.state : 'error'
    const head = read && read.head ? read.head.slice(0, 9) : 'the head'
    if (!early && BOT_SILENT[state]) {
      stop = 'bot-silent'
      pending = [BOT_SILENT[state](head, !!(read && read.draft))]
      history.push('cycle ' + cycle + ': no review from ' + BOT.login + ' to act on (' + state + ')')
      log('Cycle ' + cycle + ': ' + pending[0])
      break
    }
    const open = (read.items || []).filter((it) => it && it.key)
    botOwed = open.map(botTitle).filter((t) => botDecided.has(t))
    const items = open.filter((it) => !botDecided.has(botTitle(it)))
    const clean = state === 'approved' || (state === 'held' && read.draft)
    log('Cycle ' + cycle + ': ' + BOT.login + ' ' + state + ' on ' + head + ', ' + items.length + ' open item(s)')

    const fixes = []
    const rejects = []
    const asks = []
    if (items.length) {
      phase('Verify')
      const judged = await agent(botJudgePrompt(items), {
        label: 'bot:judge:' + cycle,
        phase: 'Verify',
        schema: BOT_JUDGED,
        model: 'opus',
      })
      if (!judged) {
        stop = 'verdict-failed'
        history.push('cycle ' + cycle + ': the agent judging the review items died')
        break
      }
      const byKey = new Map((judged.items || []).map((j) => [j.key, j]))
      for (const it of items) {
        const title = botTitle(it)
        const j = byKey.get(it.key)
        if (!j) {
          defer([title + ' — the judge returned nothing for it'])
          continue
        }
        const f = {
          severity: j.severity || 'warning',
          category: j.category || 'correctness',
          triage: j.triage || 'judgment',
          file: j.file || '',
          line: j.line,
          title,
          rationale: j.summary + (j.rationale ? '. ' + j.rationale : ''),
          recommendation: j.recommendation,
          thread: it.kind === 'thread' ? it.key.replace(/^thread:/, '') : null,
          source: it.source,
        }
        // A maintainer's item is never acted on without the user's answer, whatever the judge said.
        const asking = it.source === 'maintainer' || j.verdict === 'ask'
        const call = asking ? (answeredDecisionFor(title) ? 'fix' : 'ask') : j.verdict
        f.decided = asking && call === 'fix'
        if (call === 'fix') fixes.push(f)
        else if (call === 'ask') asks.push(botQuestion(it, j, title))
        else if (f.thread && j.reply) rejects.push({ title, thread: f.thread, reply: j.reply })
        else log('  left alone: ' + title + ' — ' + j.summary)
      }
    }

    if (fixes.length) {
      const repeats = fixes.filter((f) => seen.has(key(f)))
      if (repeats.length > 0) {
        stop = 'not-converging'
        pending = repeats.map((f) => f.title + ' — ' + f.rationale)
        history.push('cycle ' + cycle + ': ' + repeats.length + ' review item(s) came back after a fix')
        log('Cycle ' + cycle + ': not converging, ' + repeats.length + ' review item(s) came back after a fix')
        break
      }
      fixes.forEach((f) => seen.set(key(f), cycle))
      outstanding = fixes.map((f) => f.title + ' — ' + f.rationale)

      phase('Fix')
      log('Cycle ' + cycle + ': fixing ' + fixes.length + ' review item(s)' + (rejects.length ? ', replying to ' + rejects.length : ''))
      const fixed = await agent(
        stampFirst('fix', cycle) +
          fixReviewPrompt(fixes) +
          fixerBaseCheck +
          botReplyRules(rejects) +
          stampLast('review', cycle + 1, 'once every item above is done and committed,'),
        {
          label: 'fix:review:' + cycle,
          phase: 'Fix',
          schema: FIXED,
          model: 'opus',
        }
      )
      if (!fixed) {
        stop = 'fix-failed'
        history.push('cycle ' + cycle + ': the fix agent died on review items from GitHub')
        break
      }
      fixes
        .filter((f) => f.decided)
        .forEach((f) => {
          const note = (fixed.skipped || []).find((x) => titlesMatch(norm(x.title), norm(f.title)))
          botDecided.set(f.title, (note && note.reason) || '')
        })
      history.push('cycle ' + cycle + ': fixed ' + fixes.length + ' review item(s) from GitHub')
      const fixStop = record(fixed)
      if (conflicted(fixed, 'after the fix')) break
      needsInput.push(...asks)
      if (fixStop || asks.length) {
        stop = fixStop || 'needs-input'
        break
      }
      if (changedTheTree(fixed) && fixed.pushed !== true) {
        stop = 'bot-silent'
        pending = ['the fixes were not pushed, so ' + BOT.login + ' cannot review them: ' + (fixed.pushNote || 'no reason given')]
        break
      }
      continue // the push asks the bot for its next review
    }

    if (rejects.length) {
      phase('Fix')
      log('Cycle ' + cycle + ': replying to ' + rejects.length + ' review item(s) judged wrong')
      const posted = await agent(botReplyPrompt(rejects), {
        label: 'bot:reply:' + cycle,
        phase: 'Fix',
        schema: FIXED,
        model: 'haiku',
      })
      history.push('cycle ' + cycle + ': replied to ' + rejects.length + ' review item(s) judged wrong')
      ;((posted && posted.skipped) || []).forEach((s) => log('    reply failed: ' + s.title + ' — ' + s.reason))
    }
    if (asks.length) {
      needsInput.push(...asks)
      stop = 'needs-input'
      history.push('cycle ' + cycle + ': ' + asks.length + ' review item(s) need your decision')
      break
    }
    if (early) {
      // Nothing was pushed, so the bot's review of this same head comes next.
      botStampWait = true
      history.push('cycle ' + cycle + ': acted on the items open before ' + BOT.login + ' reviewed ' + head)
      continue
    }
    if (!clean) {
      stop = 'bot-held'
      pending = [
        BOT.login +
          (state === 'held' ? ' holds its approval of ' : ' asks for changes on ') +
          head +
          ', and nothing it raised is left to act on' +
          (rejects.length
            ? '. ' + rejects.length + ' item(s) were answered in their threads, and it may approve once it reads the replies'
            : ''),
      ]
      history.push('cycle ' + cycle + ': ' + BOT.login + ' still ' + state + ', nothing left to act on')
      break
    }
    botApproval =
      BOT.login +
      (state === 'approved' ? ' approved ' + head : ' holds its approval of ' + head + ' only because the pull request is a draft')
  } else if (startAt === 'review') {
    // --- 1. Review ---------------------------------------------------------
    // No stamp agent here. Cycle 1's review stamp rode on the classifier, and every later one rides
    // on the fixer that immediately precedes it.
    phase('Review')
    const late = cycle > FULL_BAR_CYCLES
    log(
      'Cycle ' + cycle + '/' + budget + ': reviewing ' + base + '...HEAD' +
        (late ? ' (1 sonnet agent, criticals only, self-refuting)' : '')
    )

    const [paired, perArea] = late
      ? [[], await runAreas(LATE_PACKS)]
      : depth === 'standard'
        ? [[], [await runJudged()]]
        : await Promise.all([runCorrectness(), runAreas()])

    const roundSeen = new Set()
    const found = []
    for (const f of [...paired, ...perArea.flat().filter(Boolean)]) {
      const k = key(f)
      if (roundSeen.has(k)) continue
      roundSeen.add(k)
      found.push(f)
    }
    const blockers = found.filter((f) => blocksAt(f, cycle))
    defer(found.filter((f) => !blocksAt(f, cycle)))

    if (blockers.length > 0) {
      const repeats = blockers.filter((f) => seen.has(key(f)))
      if (repeats.length > 0) {
        stop = 'not-converging'
        pending = repeats.map((f) => at(f) + ' — ' + f.title)
        history.push('cycle ' + cycle + ': ' + repeats.length + ' finding(s) came back after a fix')
        log('Cycle ' + cycle + ': not converging, ' + repeats.length + ' finding(s) survived a fix attempt')
        break
      }
      blockers.forEach((f) => seen.set(key(f), cycle))
      outstanding = blockers.map((f) => at(f) + ' — ' + f.title)

      phase('Fix')
      log('Cycle ' + cycle + ': fixing ' + blockers.length + ' review blocker(s)')
      const fixed = await agent(
        stampFirst('fix', cycle) +
          fixReviewPrompt(blockers) +
          fixerBaseCheck +
          stampLast('review', cycle + 1, 'once every item above is done and committed,'),
        {
          label: 'fix:review:' + cycle,
          phase: 'Fix',
          schema: FIXED,
          model: 'opus',
        }
      )
      if (!fixed) {
        stop = 'fix-failed'
        history.push('cycle ' + cycle + ': the fix agent died on review findings')
        break
      }
      history.push('cycle ' + cycle + ': fixed ' + blockers.length + ' review blocker(s)')
      const fixStop = record(fixed)
      if (conflicted(fixed, 'after the fix')) break
      if (fixStop) {
        stop = fixStop
        break
      }
      continue // re-review the tree the fixes just changed
    }
  }

  // --- 2. Review is clean, so take the verdict -----------------------------
  // The verdict carries its own stamp, and WITHOUT a cycle number. Nothing precedes it but the
  // finders, whose prompts must stay free of anything naming a cycle, so there is no earlier agent
  // that could carry it for free.
  //
  // Skipped only when this lap entered at the gate, which means the tree has not changed since the
  // verdict that already cleared it. Re-reading an identical tree is the repetition the scoped
  // re-review exists to avoid, and a second cold pass could differ from the first only by chance.
  if (startAt !== 'gate' && BOT) {
    // The bot's approval is the verdict. It carries no prose for the pull request body, so a bot run
    // leaves the body as it is.
    verdict = { verdict: 'READY', summary: botApproval, blockers: [] }
  } else if (startAt !== 'gate') {
    phase('Verdict')
    log('Cycle ' + cycle + ': review clean, taking the verdict')

    verdictReused = false
    verdict = await agent(stampFirst('verdict', null) + verdictPrompt(), {
      label: 'verdict:' + cycle,
      phase: 'Verdict',
      schema: FINAL,
      model: 'opus',
      effort: 'high',
    })
  }

  if (!verdict) {
    stop = 'verdict-failed'
    history.push('cycle ' + cycle + ': the verdict agent died')
    break
  }

  // A lap that entered at the gate skips this: its verdict already cleared the tree, and re-reading
  // it would send the same blockers to a fixer twice.
  const vBlockers = verdict.verdict !== 'READY' && startAt !== 'gate' ? nonEmpty(verdict.blockers) || [verdict.summary] : []

  if (vBlockers.length) {
    // ADDRESS_FIRST. Feed it back as work rather than ending here, and never reach the gate: a
    // branch the verdict has just sent back for more work is exactly what the gate must not be
    // spent on, since the fix invalidates the run before anyone reads it.
    // `blockers` is optional in the schema, and an ADDRESS_FIRST naming none has been observed: a
    // verdict whose summary read "One blocker." returned an empty array. Unnormalised that handed
    // the fixer an empty numbered list, and made the repeat key the constant string `verdict|`, so
    // a second such verdict would have tripped `not-converging` for the wrong reason.
    const vk = 'verdict|' + vBlockers.join('|').toLowerCase().slice(0, 80)
    if (seen.has(vk)) {
      stop = 'not-converging'
      pending = vBlockers
      history.push('cycle ' + cycle + ': verdict returned the same blockers again')
      break
    }
    seen.set(vk, cycle)
    outstanding = vBlockers

    phase('Fix')
    log('Cycle ' + cycle + ': verdict ADDRESS_FIRST, fixing ' + vBlockers.length + ' blocker(s)')
    const verdictFixed = await agent(
      stampFirst('fix', cycle) +
        fixVerdictPrompt(verdict, vBlockers) +
        fixerBaseCheck +
        stampLast('review', cycle + 1, 'once every item above is done and committed,'),
      {
        label: 'fix:verdict:' + cycle,
        phase: 'Fix',
        schema: FIXED,
        model: 'opus',
      }
    )
    if (!verdictFixed) {
      stop = 'fix-failed'
      history.push('cycle ' + cycle + ': the fix agent died on verdict blockers')
      break
    }
    history.push('cycle ' + cycle + ': verdict ADDRESS_FIRST, fixed ' + vBlockers.length)
    const verdictFixStop = record(verdictFixed)
    if (conflicted(verdictFixed, 'after the fix')) break
    if (verdictFixStop) {
      stop = verdictFixStop
      break
    }
    continue // re-review, then re-judge. The gate is never reached on this lap.
  }

  // --- 3. The verdict says READY, so gate ----------------------------------
  // The gate runs LAST, and only here. It is the most expensive stage in the loop by a wide margin,
  // and running it as soon as review came clean spent it on branches the verdict then sent straight
  // back for more work. A branch that never reaches READY now pays for no gate at all.
  phase('Gate')

  if (!gateCmd || gateCmd === 'none') {
    log('Cycle ' + cycle + ': verdict READY, gate skipped by request')
    gate = null
    stop = 'ready'
    history.push('cycle ' + cycle + ': READY, gate skipped by request')
    break
  }

  if (gateSteps) {
    log('Cycle ' + cycle + ': verdict READY, running the gate in steps (' + gateSteps.halves.join(', ') + ')')
    gate = await runSteppedGate(cycle)
  } else {
    log('Cycle ' + cycle + ': verdict READY, running ' + gateCmd)
    gate = await agent(gateOpening(cycle) + gatePrompt(), {
      label: 'gate:' + cycle,
      phase: 'Gate',
      schema: GATE,
      model: 'sonnet',
    })

    if (!gate && !gateAgentRetried) {
      gateAgentRetried = true
      log('Cycle ' + cycle + ': the gate agent died, retrying it once before calling the run an error')
      history.push('cycle ' + cycle + ': the gate agent died, retried')
      gate = await agent(gateOpening(cycle) + gatePrompt(GATE_DIED_NOTE), {
        label: 'gate:' + cycle + ':retry',
        phase: 'Gate',
        schema: GATE,
        model: 'sonnet',
      })
    }
  }

  if (!gate) {
    stop = 'gate-failed'
    pending = [gateSteps ? 'a gate step agent died twice' : 'the gate agent died']
    history.push('cycle ' + cycle + ': the gate agent died')
    break
  }

  // Ahead of `passed`, because a gate that found a conflict never ran, and ahead of `environment`,
  // because a conflict is the branch's to fix and re-gating the same tree cannot clear it.
  if (conflicted(gate, 'before the gate')) break

  if (gate.passed) {
    stop = 'ready'
    history.push('cycle ' + cycle + ': READY, gate green')
    log('Cycle ' + cycle + ': READY, gate green')
    break
  }

  // A failure that is the base branch's own, claimed in the repo's dev-red record. Never a fixer's: the
  // claimant fixes it once on its own branch, and a second fix here is exactly what used to leave every
  // branch conflicting when the first one merged. Never a re-gate either, and never a question: the
  // session that owns a red base fixes it, and the board restarts this run once the claim is fixed.
  if (gate.devRed) {
    const claims = nonEmpty(gate.devRedClaims) || []
    log('Cycle ' + cycle + ': the gate failed on ' + base + ', not on this branch: ' + gate.summary)
    stop = 'base-broken'
    pending = [(claims.length ? 'claimed as ' + claims.join(', ') + ': ' : 'claim not named: ') + gate.summary]
    history.push('cycle ' + cycle + ': ' + base + ' is broken where this branch gates, waiting on its claimed fix')
    break
  }

  // A gate that could not RUN is not a defect, and must not be handed to a fixer
  //
  // Measured over 54 runs: 7 gate failures, of which only 2 were the branch's code. The other 5 were
  // a tree left dirty by a concurrent process, a machine-local file the repo does not track, an
  // exhausted simulator pool, a lane that never finished, and an admission-control exit code the
  // repo documents as "not a build failure". Each one dispatched an Opus fixer to edit code for a
  // problem not in the code, and 5 of the 7 gate fixers committed nothing and touched nothing.
  //
  // The existing no-op shortcut below catches this too, but only AFTER paying for that fixer. This
  // is the same conclusion reached one agent earlier and for the right reason.
  if (gate.environment) {
    log('Cycle ' + cycle + ': the gate could not run — ' + gate.summary)
    outstanding = nonEmpty(gate.failures) || [gate.summary]
    if (regatedOnce) {
      stop = 'gate-blocked'
      pending = outstanding
      history.push('cycle ' + cycle + ': the gate could not run here, twice')
      break
    }
    regatedOnce = true
    history.push('cycle ' + cycle + ': the gate could not run, re-gating without a fix')
    entry = 'gate'
    continue
  }

  // The gate failed on a tree the verdict had already cleared, so this is a real defect the reading
  // passes could not see. Feed it back as work.
  const gk = 'gate|' + (gate.summary || '').toLowerCase().slice(0, 60)
  if (seen.has(gk)) {
    stop = 'not-converging'
    pending = ['gate keeps failing the same way: ' + gate.summary]
    history.push('cycle ' + cycle + ': gate failed identically to a previous cycle')
    log('Cycle ' + cycle + ': gate failing the same way twice, not converging')
    break
  }
  seen.set(gk, cycle)
  outstanding = nonEmpty(gate.failures) || [gate.summary]

  phase('Fix')
  log('Cycle ' + cycle + ': gate failed, fixing')
  const gateFixed = await agent(
    stampFirst('fix', cycle) +
      fixGatePrompt(gate) +
      fixerBaseCheck +
      stampLast('review', cycle + 1, 'once every item above is done and committed,'),
    {
      label: 'fix:gate:' + cycle,
      phase: 'Fix',
      schema: FIXED,
      model: 'opus',
    }
  )
  if (!gateFixed) {
    stop = 'fix-failed'
    history.push('cycle ' + cycle + ': the fix agent died on gate failures')
    break
  }
  history.push('cycle ' + cycle + ': gate failed, fixed ' + (gate.failures || []).length + ' failure(s)')
  const gateFixStop = record(gateFixed)
  if (conflicted(gateFixed, 'after the fix')) break
  if (gateFixStop) {
    stop = gateFixStop
    break
  }

  // A gate fixer that committed nothing and touched nothing has told us the failure was not in this
  // tree: a simulator pool that was exhausted, a runner that hung, a worktree that was never
  // bootstrapped. The tree is byte-identical to the one review just cleared and the verdict just
  // called READY, so a full lap over it re-runs identical prompts against identical input for an
  // answer we already have. Measured over two days, that wasted lap fired on 5 of 16 gate failures,
  // each costing two finders, a judge and a verdict before reaching the gate it was always going to
  // reach. Go straight back to the gate instead, which is the only stage whose answer can change.
  //
  // This cannot spin: an identical failure summary trips the `seen` check above into
  // `not-converging`, and a differing one still burns a cycle from the same budget.
  if (!changedTheTree(gateFixed)) {
    log('Cycle ' + cycle + ': nothing in the tree to fix, re-running the gate rather than re-reviewing')
    history.push('cycle ' + cycle + ': gate failure was not in the tree, re-gating')
    entry = 'gate'
    continue
  }
  // loop again: re-review and re-judge, because a gate fix is a code change like any other
}

// Ran out of cycles without reaching READY. Not a failure, just the budget.
//
// `outstanding` is whatever the last lap decided to spend a cycle on, so it is current by
// construction. The two behind it are a safety net for a shape that never sets it. A READY verdict
// returns an EMPTY blockers array and an empty array is truthy, so `nonEmpty` guards that.
if (!stop) {
  stop = 'needs-approval'
  pending =
    nonEmpty(outstanding) ||
    (gate && !gate.passed ? [gate.summary] : null) ||
    nonEmpty(verdict && verdict.blockers) ||
    ['still had blockers at the end of the last cycle']
  history.push('cycle ' + cycle + ': budget of ' + budget + ' cycle(s) spent, not READY yet')
}

// An answered escalation that never reached a fixer is work the user authorised and nothing did.
//
// It is invisible by construction, which is why it gets its own stop reason rather than a warning.
// The reviewers are stateless, so no later cycle owes that finding a second mention. The verdict
// reads the tree cold and cannot know a question was ever asked about it. The summary counts what
// was fixed, never what was decided. Every signal a human reads therefore agrees the branch is
// clean, and the one fact that contradicts them exists nowhere.
//
// So READY is withheld. Not looping again, because the loop is not what failed: an answer that
// matched no work item will not match one on the next lap either, and the run has no better brief to
// hand a fixer than the question it already asked. It needs the human who answered it.
const unapplied = [
  ...reRaised,
  ...Object.keys(decisions).filter(
    (t) => !isScopeDecision(t) && !delivered.has(t) && !reRaised.includes(t)
  ),
]
if (unapplied.length && (stop === 'ready' || stop === 'decision-unapplied')) {
  stop = 'decision-unapplied'
  pending = unapplied.map((t) => t + ' => ' + decisions[t])
  history.push('cycle ' + cycle + ': ' + unapplied.length + ' answered decision(s) never reached a fixer')
}
if (botOwed.length) {
  pending = [
    ...(pending || []),
    ...botOwed.map(
      (t) =>
        'answer ' + t + ' on GitHub: your decision was applied, and the item stays open until someone replies there' +
        (botDecided.get(t) ? '. The fixer drafted: ' + botDecided.get(t) : '')
    ),
  ]
}

// Say how it ended in the live view too, not only in the returned object. The result goes to the
// caller; `/workflows` is what a human is actually watching, and a run that simply stopped logging
// is indistinguishable there from one that wedged.
//
// The block is built once and returned as `summaryBlock` so the caller prints the SAME text rather
// than recomposing it from the fields. A caller improvising its own summary is how a run that did
// not finish gets reported as though it did.

// Plain words for the slug, and whether this is the one clean finish. `ready` is the only outcome
// that means merge-ready; every other slug names something specific that did NOT happen, so none of
// them may render as a success.
const OUTCOMES = {
  ready: ['READY', 'merge-ready — verdict READY and gate green'],
  'needs-approval': ['INCOMPLETE', 'ran out of cycles before reaching READY — approve more to continue'],
  'needs-input': ['BLOCKED', 'a decision needs you before the fixer can proceed'],
  'not-converging': ['STUCK', 'the same finding survived a fix — a fix and a rubric disagree, needs a human'],
  'base-conflict': [
    'BLOCKED',
    base + ' moved and now conflicts with this branch — rebase it, then start a fresh run rather than resuming',
  ],
  'base-broken': [
    'WAITING',
    base + ' itself is broken where this branch gates, and the breakage is claimed. Nothing to fix here and nothing to answer: this run is restarted, rebased onto ' + base + ', once the claim is fixed',
  ],
  'gate-blocked': [
    'BLOCKED',
    'the branch is verdict-READY but the gate could not run on this machine — clear that, then resume',
  ],
  'decision-unapplied': [
    'BLOCKED',
    'you answered a question and nothing acted on it, so the branch is NOT merge-ready',
  ],
  'bot-silent': ['WAITING', 'no review from the review bot to act on, see Outstanding'],
  'bot-held': ['WAITING', 'the review bot has not approved, and nothing it raised is left for this run to act on'],
  'fix-failed': ['ERROR', 'the fixer agent died — check the worktree before anything else'],
  'gate-failed': ['ERROR', 'the gate agent died — check the worktree before anything else'],
  'verdict-failed': ['ERROR', 'the verdict agent died — check the worktree before anything else'],
}
const [banner, readyText] = OUTCOMES[stop] || ['UNKNOWN', 'unrecognised stop reason: ' + stop]
// A `ready` finish with no gate is a caller who opted out, so claiming a green gate would contradict
// the `Gate:` line two rows below it.
const outcomeText =
  stop === 'ready' && !gate ? 'merge-ready — verdict READY, gate skipped by request' : readyText

const summaryLines = [
  '── CONVERGE: ' + banner + ' ──',
  '  Outcome:   ' + outcomeText,
  '  Cycles:    ' + cycle + ' of ' + budget,
  // A missing `gate` has four different causes and they are not interchangeable: the caller opted
  // out, review never came clean, the verdict never returned READY, or the gate agent died partway.
  // Collapsing them loses exactly the fact the reader needs, since only the last one means the
  // worktree may hold a half-finished run — and since the gate now runs last, "never reached" is
  // the ordinary outcome for any run that did not converge, not a sign anything went wrong.
  '  Gate:      ' +
    (!gateCmd || gateCmd === 'none'
      ? 'skipped by request'
      : stop === 'gate-failed'
        ? 'UNKNOWN — the agent died mid-run, so the tree may hold a partial run'
        : gate && gate.baseConflict
          ? 'not run — the branch conflicts with ' + base + ', so there was no mergeable tree to verify'
          : !gate
            ? verdict
              ? 'never ran — the verdict never returned READY, and the gate runs only after it does'
              : 'never ran — review never came clean, so the verdict and the gate were never reached'
            : gate.passed
              ? 'passed'
              : // "could not run" and "ran and failed" are the same field and opposite facts about the
                // branch, so they must not read alike. Only one of them says anything about the code.
                (gate.devRed
                  ? 'BASE BROKEN — '
                  : gate.environment
                    ? 'COULD NOT RUN HERE — '
                    : 'FAILED — ') + gate.summary),
  // Always a verdict line, even when no verdict agent ran. Omitting it on a gate-failed run leaves
  // the reader to infer the outcome from an absence, which reads as "probably fine".
  '  Verdict:   ' +
    (verdict
      ? verdict.verdict +
        (verdictReused ? ' (reused from an earlier run on this same change)' : '') +
        ' — ' +
        verdict.summary
      : 'not reached — the run ended before the verdict pass'),
  '  Fixed:     ' + applied.length + ' finding(s) in ' + commits.length + ' commit(s)',
]
// Whatever the stop reason. A follow-up is a real blocker the run decided not to spend a lap on, so
// a reader who never sees the list has been told the branch is cleaner than anyone found it.
if (followUps.size) {
  summaryLines.push('  Follow-ups: ' + followUps.size + ' left for you, not fixed')
  followUps.forEach((t) => summaryLines.push('    - ' + t))
}
// Only when it is off. An armed guard that found nothing is the ordinary case and needs no line, but
// a guard that never armed looks identical to one that passed, and that is the reading to prevent.
if (!baseline || !baseline.size) {
  summaryLines.push('  Scope:     guard unarmed — nothing checked whether a fix strayed out of the branch')
}
// Listed whatever the stop reason, because an answer that went nowhere is worth knowing about even
// on a run that stopped for something else, and the run that follows carries the same decisions.
if (unapplied.length) {
  summaryLines.push('  Decisions: ' + unapplied.length + ' answered but NOT applied')
  unapplied.forEach((t) => summaryLines.push('    - ' + t + ' => ' + decisions[t]))
}
if (skipped.length) {
  summaryLines.push('  Skipped:   ' + skipped.length)
  skipped.forEach((s) => summaryLines.push('    - ' + s.title + ' — ' + s.reason))
}
if (needsInput.length) {
  summaryLines.push('  Questions: ' + needsInput.length + ' awaiting your answer')
  // Print the work item under each question, because that string is the key an answer has to come
  // back under and the question's own title is not it. A caller that cannot see the key here will
  // key on what it can see, which is exactly how an answered escalation reaches nobody.
  needsInput.forEach((q) => {
    summaryLines.push('    - ' + q.title)
    if (q.finding && norm(q.finding) !== norm(q.title)) summaryLines.push('      answers: ' + q.finding)
  })
}
if (pending && pending.length) {
  summaryLines.push('  Outstanding:')
  pending.forEach((p) => summaryLines.push('    - ' + p))
}
const summaryBlock = summaryLines.join('\n')
summaryLines.forEach((l) => log(l))

// A `ready` finish is the moment the branch stops being work and starts being a proposal, so it owes
// whoever reads it next the same human-facing pair `/check` prints: what the change does, and how to
// exercise it by hand. The verdict agent wrote both from its cold read of the settled diff, so this
// is only a fixed skeleton around text that already exists — composed here, and not by the caller,
// for the same reason `summaryBlock` is.
const readyReport =
  stop === 'ready' && verdict && !BOT
    ? [
        '## What this does',
        '',
        verdict.whatThisDoes,
        '',
        '**Versions:** ' + (verdict.versions || 'nothing bumped'),
        '',
        '## What to test',
        '',
        verdict.whatToTest,
        ...(followUps.size
          ? [
              '',
              '## Follow-ups',
              '',
              'Raised by review and deliberately not fixed: warnings found after the second review cycle, and commit-message notes.',
              '',
              ...[...followUps.values()].map((t) => '- ' + t),
            ]
          : []),
      ].join('\n')
    : null
if (readyReport) log(readyReport)

return {
  stop,
  summaryBlock,
  readyReport,
  reviewScope,
  classification,
  areasReviewed: [...(CORRECTNESS_MODELS.length ? ['correctness'] : []), ...AREAS.map((a) => a.key)],
  // Null means the scope guard never armed. The caller reports that rather than letting it pass for
  // a clean result, and passes the same `branchFiles` back on a resume rather than recomputing.
  branchTerritories: baseline && baseline.size ? [...baseline] : null,
  cycles: cycle,
  budget,
  // Whether the gate was the pull request's CI, for the board's card. Returned for the closing stamp
  // rather than named in a stamp, since a stamp sits in a prompt and the prompt is the resume key.
  gateKind: CI_GATE && gateCmd === CI_GATE ? 'ci' : 'local',
  history,
  blockersFixed: applied.length,
  applied,
  skipped,
  followUps: [...followUps.values()],
  commits,
  needsInput,
  // Which answered escalations a fixer was actually handed, and which reached nobody. The caller
  // reports the second list rather than resuming into it: passing the same decision back a third
  // time changes nothing on its own, since the run has no work item to attach it to.
  decisionsApplied: [...delivered],
  decisionsUnapplied: unapplied,
  pending,
  gate,
  verdict,
  reusedVerdict: verdictReused,
}
