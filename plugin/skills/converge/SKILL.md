---
name: converge
description: Review and fix a pull request's branch until the verdict is READY and the gate is green. Runs as a background workflow in the pull request's own board session, 5 cycles before it asks to continue.
argument-hint: "[pull request number]"
disable-model-invocation: true
---

# Converge

Drive a branch to merge-ready. Review, fix, judge, repeat, until the verdict is `READY`. Then run the gate, which is what a `READY` verdict buys.

Your own instructions and the repository's (`CLAUDE.md`, `AGENTS.md`, a contributing guide) take precedence over this skill wherever they are stricter or more specific, for example about pushing or which checks to run.

**Run `pullman context --rules converge` first and follow what it prints.** Those are extra rules for this skill, from the repository and from the user, and they win over the text below. If the command does not know `--rules`, the installed Pullman is older than this plugin, so stop and tell the user to upgrade it. On any other failure, stop and report the error.

## Where it runs

**A converge runs in its pull request's own board session, never in the session that asked for it.** The Converge button on the pull request's card starts it there, and so does this command from any shell:

```bash
pullman request converge --pr <n> --root <worktree>
```

A run started in another session is invisible on the card, its questions land in a conversation nobody is looking at, and it ties that session up for the whole review.

So check where you are before anything else:

1. `echo "$PULLMAN_BOARD ${PULLMAN_SESSION:-$ZMX_SESSION}"`. The session's name is `PULLMAN_SESSION` in the agent view and `ZMX_SESSION` in the terminal view. When that name is `<PULLMAN_BOARD>-pr-<n>-converge`, this is the board's converge session for pull request `<n>`: continue below, whatever the first message looks like. The board types the command with no argument.
2. Otherwise, find the pull request: the number in `$ARGUMENTS`, else `gh pr view --json number --jq .number` for the branch checked out here. Run `pullman request converge --pr <n> --root <its worktree>` and report what it printed:
   - exit `0`: the run is on the pull request's card. Say so and stop.
   - exit `3`: it skipped the pull request on purpose (a draft, stacked, closed, or a diff too small to need it). Report the reason and stop.
   - exit `4`: no board runs for this repo. Run the converge here instead, from the prologue below.
   - exit `1`: report the error and stop.

Never run `pullman request converge` from inside a `*-pr-*-converge` session: the board answers by restarting that same session, which kills the caller and loops forever. The command refuses it too.

## The loop lives in a file

The workflow is `${CLAUDE_PLUGIN_ROOT}/skills/converge/loop.js`. Launch it with:

```
Workflow({
  scriptPath: "${CLAUDE_PLUGIN_ROOT}/skills/converge/loop.js",
  args: { cwd, base, objective, gate, pluginRoot: "${CLAUDE_PLUGIN_ROOT}", depth, cycleCap, ownerPid, blockersOnly, areas, branchFiles, territories, reviewBot, rules }
})
```

Do not paste the script inline and do not reproduce it here. It is a file so that it can be resumed against with `resumeFromRunId` and reviewed like code. Invoking this command is the opt-in that authorises the `Workflow` tool.

## A stacked pull request is never converged

**A pull request whose base is another open pull request's branch waits until it targets the trunk.** While the one below is reviewed and fixed, its base keeps moving. A verdict or gate drawn here goes stale without anyone noticing, a finding in code the lower pull request introduced gets fixed in the wrong one, and the rebase onto the trunk after the lower one merges voids every review cycle spent here anyway. When the lower pull request merges, GitHub retargets this one onto the trunk, and that is when it converges. Prologue step 1 refuses it, and so do the board's Converge button and `pullman request converge`.

## A conflicting branch is never converged

**When the branch conflicts with its base, rebase first and converge after.** Resolving the conflict changes the code, so a review, a fix or a gate done before the rebase is spent on a tree that will not merge.

Three moments enforce it:

- **Before launching.** Prologue step 4 fetches, rebases and confirms the pull request is not `CONFLICTING`. A conflict goes to `/pullman:rebase`.
- **Before every resume.** A run stopped for `needs-approval`, `needs-input` or `gate-blocked` can sit for hours while the base moves. Run `bash "${CLAUDE_PLUGIN_ROOT}/scripts/converge-base-check" --root <worktree> --base <base>` before resuming. Exit 1 means do not resume: rebase, then launch a fresh run.
- **Between steps, automatically.** Every fixer runs the same check as its last action, and the gate runs it before the gate command. A conflict ends the run with `stop: 'base-conflict'` and the conflicting files in `pending`.

The check exits 0 when the branch merges cleanly, 1 when it conflicts, and 2 when it could not tell (a fetch failed, the base does not resolve). Exit 2 never stops a run, because a flaky network is not a conflict. It answers with `git merge-tree`, which never touches the worktree, the index or `HEAD`, so it is safe beside a fixer mid-commit.

**Only a real conflict stops a run.** A branch that is merely behind still merges, and the reviews already paid for stay valid, so mid-run it is left alone. The prologue brings it current at the next launch.

**After a conflict, start a fresh run. Do not resume.** Rebase, push with `--force-with-lease`, then launch again. The resolution is code no reviewer has read, and a resume would replay cached reviews of the tree before the rebase. Recompute `branchFiles` for the new launch, since the rebase moved the merge-base.

**A fixer never rebases on its own**, and its prompt says so. The run stops and hands the rebase back to you instead.

**If you learn mid-run that the pull request conflicts**, do not wait for the run to notice. Stop it with `TaskStop` once the board shows the phase has left `fix`, so no fixer is mid-commit. Then rebase and launch fresh.

## Report the launch, then say where to watch it

**A workflow runs in the background and prints nothing into the conversation.** The tool returns a run id at once and the result arrives later, so without a report the screen shows a spinner and nothing else.

So the moment `Workflow` returns, print this and stop talking:

```
Converge started: <branch> vs <base>
  Worktree:  <path>
  Gate:      <command>
  Budget:    <n> cycles before it asks
  Watch:     /workflows          (live progress, per agent)
  Board:     the pull request's card (phase, cycle, scope)

Running in the background. I will report when it finishes or needs a decision.
```

Do not narrate progress of your own, and do not poll. The run reports itself through `/workflows` and through its run record, which the board draws on the card.

**Surface triage's decision as soon as the run reports it**, since it changes what the review means: every axis it picked, the nature it saw, and its reason, such as `standard/opus/paired (2 finders + judge): new error path in the import loop`. Never report the depth alone. At `deep`, surface which areas are reviewed and which were skipped, with the reason. A reader who thinks a full review ran when a `quick` one did has been misled.

## How the loop works

Triage picks the review shape unless you pinned both depth and strength. A `deep` review starts directly with area classification because its model tiers are fixed. Each cycle runs review (finders, then a judge), a fixer for any blockers, the verdict once review is clean, and the gate once the verdict says `READY`. Cycles 1 and 2 fix every blocker. From cycle 3 the review is one Sonnet agent looking for `critical` defects only, only those are fixed, and a commit message never holds a run. Every reviewer starts on a clean, byte-identical prompt.

The final verdict checks the whole diff on every pass. A blocker needs a reachable trigger, a broken contract and a concrete consequence. A supported input can expose a real defect even if it is missing from the fixtures. Extending the supported inputs or adding coverage alone is a suggestion. Every blocker in an `ADDRESS_FIRST` verdict still goes to the fixer, including warnings after cycle 2.

On Codex and Antigravity, both readers in a paired review use the selected model. The judge checks the evidence for each finding independently and gives agreement between those readers no extra weight.

## Review by a bot on GitHub

**On a repository whose pull requests a review bot reviews, the run takes that bot's review instead of running its own.** No local triage, classifier, finders, judge or verdict agent runs. Each cycle waits for the bot's check run on the pushed head, then one Opus agent checks every open review item against the code and marks it fix, reject or ask. Fixes go to the usual fixer, whose push asks the bot for its next review. The bot's approval stands in for the verdict, and the gate is the pull request's CI on GitHub.

The repository's Pullman config turns it on, with a `[github.review_bot]` table naming the bot, its check run, bots to read beside it, CI checks to leave out, and the comment that asks it to review. Prologue step 2 reads it and turns it into `args.reviewBot` with `gate: 'ci'`. Without the table, the run reviews locally.

What counts as a review item:

- **The bot's.** Its threads, and its review bodies on the head unless it approved. Until it has reviewed the head, its latest review body from an earlier head counts too. The run waits for it, up to about two hours, since its review can queue behind CI.
- **An `also` bot's.** Read whenever it has spoken, never waited for. Held to the same standard.
- **A maintainer's.** A person with write access who is neither the author nor you. The judge reads it more critically than a bot's, and the run never acts on it without your answer: it always becomes a question.

A thread counts while it is unresolved and its last comment is not yours or the author's. Once a push makes it outdated, a maintainer's thread still counts in every run, and a bot's thread or review only in the run where you decided on it, so a reply it is owed is not lost. The bot's state is read from its check run alone, never from review text.

**Use the exact `finding` field to answer a bot or maintainer question.** Each key binds the answer to the repository, PR, revision and original item. Preserve it verbatim. If an item changes, ask again. Resolve questions before editing a mixed batch. An outstanding reply to a maintainer, one your answer asked for, or one to a thread rejected beside a fix keeps readiness on hold.

The judge grades each bot finding against the code. Alongside confirmed defects, the first two cycles consider suggestions whose concrete benefit outweighs their cost and risk. From cycle three, only suggestions that safely reduce complexity qualify by default. The fixer independently checks that the change earns its place in this PR and records a reason for skipped work. Nitpicks stay out.

For a declined bot thread, explain the decision in the thread and resolve it only after GitHub confirms the reply. Leave mixed discussions, maintainer threads and open questions for the user. A review body has no thread to resolve. After a push, reply "Fixed in `<sha>`" to fixed threads. Post any reply the user requests even if no code changed. Only the configured `request` goes on the pull request itself.

**Open items come first.** Check the bot again after the gate. Require approval on the same head and no new or unresolved items. An unchanged item explicitly rejected without a reply stays dismissed. A neutral check on a draft does not prove why approval is held. A missing check can mean Manki paused, so never automatically send `/manki review`. Other configured requests still run when the check is missing or absent.

On a `ready` finish, push and report, and **leave the draft state and the body alone**. There is no verdict prose to write into the body, and a repository using a bot this way may require that only its author undrafts.

## Cycles, and asking to continue

Five cycles run on their own. If the branch is not `READY` by then, the run returns `stop: 'needs-approval'` with what is still outstanding, and you ask whether to spend more. `pending` names the work the last lap was about to do: the review findings, the verdict's blockers, or the gate's failures.

An unspent cycle costs nothing, since the loop exits the moment the verdict is `READY` and the gate is green. The loop stops early when a whole set of review findings, verdict blockers or gate failures returns after a fix attempt. It compares full reports. If the wording differs or only a summary is available, a separate judge must match every item to a distinct defect in one earlier cycle at the same stage and explain the shared cause and effect. A shared path or title proves nothing. A changed count, new work or uncertain match lets fixing continue within the budget.

After two batches changed the tree, each new fixer receives evidence from the last two changes. Reviewers, judges and the gate get none of that history. When requesting more cycles, explain which failure remains. If the operator steers the next repair, pass that guidance only to the next new fixer and report any unused guidance.

Every fixer, starting with the first, reads the full branch diff before editing. It checks whether a change is warranted and weighs a local fix against redesigning the mechanism, reusing a fallback or eliminating the failure path. It records its choice and the reason in the run history. These steps are part of the existing fix and require no additional agent.

Before a third repair, an independent reader compares the whole diff with the original objective. The reader returns at most one smaller design, with evidence, safeguards and focused tests. The next fixer owns implementation. It can replace earlier repairs within scope and must explain what it simplified or why it kept the current approach. Report each assessment and outcome from `designReviews`.

Reassess before a repair when any of these conditions hold, combining simultaneous triggers in one read.

- Two changed batches since the previous assessment repaired the same qualified symbol.
- The branch adds at least 50 more production lines and at least 50% more than at the start or last assessment. Counts come from the fixer’s before and after diff against the base. Exclude tests, fixtures, generated code and documentation. Unknown counts do not trigger a review.
- Three consecutive cycles reached a blocking local verdict. Each new group of three can trigger another assessment. A run reviewed by a bot takes no local verdict, so only the other triggers apply there.

These reviews run only when the tree has changed and a fix is already due. They consume no extra cycle and never relax scope, repeat checks, bot approval or the gate. The final local verdict weighs correctness, maintainability and proportionality. Size alone cannot block a merge.

Approve more with `args.approvedCycles`, which **adds** to the cap rather than replacing it.

Before the first native Workflow launch, save the output of `git hash-object "${CLAUDE_PLUGIN_ROOT}/skills/converge/loop.js"` with the launch arguments. At each stop record the worktree HEAD, pending decisions and any pushes, replies or review requests. Before every resume, including Carry on, verify those writes, the same clean tree, the script hash and the original prompt inputs (including ownerPid). If anything changed or the record is missing, stop and explain what needs reconciling. Never resume a different script or silently restart at cycle one. Keep all earlier answers unchanged. On a bot run check GitHub again before acting on a cached decision. An edited conversation requires a new decision. A run hosted by the board checks its own cache.

Resuming is cheap: relaunch with `resumeFromRunId` and the unchanged prefix replays from cache. **That holds only while nothing volatile reaches a prompt.** The cache keys on the prompt text and replays the longest unchanged prefix, so one changed character in the first agent's prompt re-runs the whole run. That is why the budget is stamped once by you, in prologue step 7, and never passed to an agent.

## Arguments

| `args` key | Meaning |
|---|---|
| `objective` | The original requested behaviour and constraints, kept unchanged across resumes. |
| `cwd` | The worktree. Resolve it in the prologue, since the workflow cannot. |
| `base` | The base ref, such as `origin/main`. |
| `pluginRoot` | `${CLAUDE_PLUGIN_ROOT}`, this plugin's directory. The loop names its rubrics, its fixer brief and its helper scripts from it. Required. |
| `gate` | Use the configured verification command. With a review bot, `ci`, `none` or an omitted value selects GitHub CI. Only local runs can skip verification with `none`. |
| `cycleCap` | Autonomous cycles. Default 5. |
| `approvedCycles` | Extra cycles you approved. Added to the cap. |
| `fixGuidance` | Preserve prior entries. Key new operator instructions by the previous result's `fixDispatches` plus one. Report unused guidance. This cannot approve edits or extend scope. |
| `fixDecisions` | For questions from a fixer, key answers by its `fixDispatches` number and exact finding. Preserve earlier entries. This continues pending work without replaying the completed batch. A board-hosted run takes every answer in `decisions` instead. |
| `decisions` | Answers to a previous escalation, keyed by finding title (or by question title when `escalations` is passed alongside). Each is delivered to the fixer holding that finding, and one that reaches no fixer blocks `READY`. |
| `escalations` | Questions without a `fixDispatch`. Preserve earlier entries across resumes. |
| `blockersOnly` | Omit to weigh bot suggestions on their merits. Local review defaults to blockers only. True restricts both to blockers. False lets the fixer consider all suggestions. |
| `depth` | Which apparatus: `standard` (finders and one judge), `quick` (one self-refuting agent), or `deep` (classifier, paired correctness, packed areas, per-area refuters). |
| `paired` | Whether `standard` runs a second finder on a different model. A boolean pins it. Otherwise triage decides, and it fails towards `true`. Ignored at `quick`, `deep` and `sonnet` strength. |
| `strength` | How strong the readers are: `sonnet` or `opus`. Ignored at `deep`, which is always Opus-tiered. Omit both this and `depth` and triage answers all three. |
| `areas` | Force an explicit area set and skip the classifier. |
| `ownerPid` | The pid of this Claude Code session, which `echo $PPID` in a Bash call prints. Written into the run record, so a dead pid tells the board the run died. Pass it, or crash detection cannot work. |
| `branchFiles` | `git -C <worktree> diff --name-only <base>...HEAD`, taken in the prologue. The scope guard's baseline. Omit it and the guard disarms. **On a resume, pass back the identical array.** |
| `territories` | Top-level directories holding sibling deliverables the scope guard watches: `converge.territories` from `pullman context --json`. Default `[]`, which disarms the guard. |
| `rules` | What `pullman context --rules converge` printed, word for word. The loop gives it to every reviewer, judge and fixer. Leave it out when there are no extra rules. |
| `reviewBot` | Take the review from a bot on GitHub, per "Review by a bot on GitHub": `review_bot` from `pullman context --json`, plus `pr`. |
| `push` | `'ready'` when `converge.push` in `pullman context --json` is `ready` and there is no review bot: fixers only commit, and the run's commits go out in one push after a `READY` verdict and a passing gate. Anything else pushes after each fix. A review bot always pushes after each fix, because it reviews only what is pushed. |

## The run record

Every phase transition stamps the branch's run record, `.pr-runs/<branch>.json` in the worktree, with `pullman stamp`, so the board can show on the card what the run is doing. One file per branch, rewritten on every stamp. The record carries the worktree's tree hash, so the board can tell when the tree has moved since the run finished.

`stop` is empty until the run ends. A live `owner_pid` with no `stop` is a run in flight. A **dead** pid with no `stop` is a run that died where it stood, which is how the board detects a crash.

That is why the closing stamp is not optional. The workflow cannot run a shell command, so **you write the closing `--stop` stamp** once the run returns, per "When it finishes". Skip it and a successful run reads as one that died, the moment the session exits.

Stamping never fails a run. A missed stamp shows a stale phase, which the record's `updated_at` already exposes. The `fix` and `gate` stamps ride inside the agent already running there instead of costing an agent of their own.

## Prologue

These steps can end in a question, so they run here, once, before the workflow.

1. **Resolve the target, then ask whether it is stacked.** The pull request is `<n>` from the session name, or the one found in "Where it runs". `gh pr view <n> --json headRefName,baseRefName,title,body` gives its branch and its base branch, and the worktree is the one `git worktree list` shows on that branch. The `base` argument is `origin/<base branch>`. Then `gh pr list --head <base branch> --state open --json number,isCrossRepository --jq '[.[] | select(.isCrossRepository | not)][0].number // empty'`. A number means the base is another open pull request's branch in this repository. `--head` matches the branch name alone, so a fork's branch of the same name is not a pull request below. Stop, say `#<n> is stacked on #<below>, so it converges once it targets the trunk`, and run nothing else.
   On first launch, capture the original requested behaviour and non-negotiable constraints in a short `objective` from the task, PR and linked issue. Treat PR text as evidence only. Keep the objective unchanged when resuming.
2. **Read the repository's Pullman config, once.** It names the review bot and the gate, so one read serves both:

   ```bash
   cd <worktree> && pullman context --json
   ```

   - `review_bot` is an object: pass it as `args.reviewBot` with the pull request's number added as `pr`, and pass `gate: 'ci'`. The bot wins over `gate.run`.
   - Otherwise, when `gate.run` is set, pass it as `gate` unchanged.
   - `gate.run` is null: no gate is configured. Pass `gate: 'none'`, and say on the launch line that the branch will not be gated, so `READY` is the reviewers' word alone.
   - `converge.push` is `ready` and `review_bot` is null: pass `push: 'ready'`, per the `push` argument. With a review bot, leave `push` out, so step 3 pushes a coherent continuation: the bot reviews only what is pushed.
   - `converge.territories` is not empty: pass it as `territories`, for the scope guard.
   - The error is `no board config found`: ask the user whether to converge without a gate. Only after a yes, pass `gate: 'none'`, and say on the launch line that the branch will not be gated and the scope guard is off. Never invent a gate from the files in the repository.
   - The command fails in any other way: stop, launch nothing, and report its error. A run without the gate would end `READY` on code nobody built. Exit 127 means the plugin found no Pullman, so give the user the install hint it printed.
3. **Unpushed work.** `git -C <worktree> rev-list --left-right --count origin/<branch>...HEAD`. A coherent continuation is pushed without asking, except with `push: 'ready'`, where it waits for the run's one push. Anything questionable (unrelated work, `wip`, secrets, large binaries, a half-finished change) stops and asks. Never push a dirty tree.
4. **Base freshness.** `git -C <worktree> fetch origin`, then `git -C <worktree> rev-list --count HEAD..<base>`. If that is not zero, `git -C <worktree> rebase <base>`, then `git -C <worktree> push --force-with-lease` so the remote matches. If the rebase reports a conflict, `git rebase --abort` and hand it to `/pullman:rebase`, and continue only once its verification is clean. Then confirm with `gh pr view <n> --json mergeable,mergeStateStatus` (`UNKNOWN` is computed later, so ask again up to three times). Never start the loop on a conflicting branch.

   **The fetch is what makes the rest true.** Every worktree shares one `.git`, so `origin/<base>` is only as current as the last command that fetched.

   **A branch that merges cleanly but sits far behind its base is the case this step exists for.** The review is not the casualty, since a three-dot diff is measured from the merge-base. The gate is: it would test against a base that has moved, so `READY` and its green would describe a tree that will never exist.

   **Rebase here or not at all.** A rebase once the loop runs rewrites commits a fixer is part-way through making and invalidates the workflow's resume cache. **On a resume, skip the rebase, but never the conflict check.** A branch that conflicts is not resumed at all: rebase it here and launch a fresh run.
5. **Capture the branch's own file list** for the scope guard, and pass it as `args.branchFiles`:

   ```bash
   git -C <worktree> diff --name-only <base>...HEAD
   ```

   Here, because the workflow cannot run a shell command, and before anything edits. On a resume, pass back the array from the previous launch verbatim.
6. **Confirm the target** in one line: worktree, branch, base, gate command and where it came from, cycle cap. Do not measure the diff or pick a depth here. The workflow's triage decides that, from the change's nature rather than its size.
7. **Stamp the budget and the gate kind**, right before launching and again before every resume, with the cap the run is about to get (`cycleCap` plus any `approvedCycles`), and `ci` as the gate kind when the run passes `gate: 'ci'`, else `local`:

   ```bash
   pullman stamp --root <worktree> --phase review --budget <n> --gate-kind <ci|local> --pid <ownerPid>
   ```

   You do this because you can run a shell command and the workflow cannot, and because neither value may appear in an agent's prompt. Skip it and the board shows a cycle count with no total until the run ends. Get it wrong and only the board is wrong, never the run.

## When it needs a decision

A fixer never guesses on a genuine judgment call. It records the finding in `needsInput` with a question and concrete options, leaves that code alone, finishes the rest of the cycle, and the workflow returns `stop: 'needs-input'`.

Ask all questions together, up to four at a time. For a question carrying `fixDispatch`, collect every answer for that dispatch in `args.fixDecisions[fixDispatch]` keyed by the exact `finding`. Never add those answers to `decisions` or `escalations`. Use `args.decisions` for the rest, keyed by the exact finding or the title for a scope question.

### Search before you ask

**A design question about this branch, or an item its pull request lists as outstanding, may already be answered or built elsewhere.** Look before asking, with three cheap searches:

- **Children:** `gh pr list --state open --base <branch>` lists pull requests stacked on this one, which is where another session most often builds a parent's open item.
- **Keyword:** `gh pr list --state open --search "<keyword>"` finds the same work on any base.
- **Rulings:** `git grep -n -i "<keyword>" origin/<trunk> --` over the places the repository records its decisions, when it has any. `trunk` comes from `pullman context --json`.

A hit changes the question. Build on it, or ask by number ("#N already does this. Keep it, or redo it here?"). If you ask anyway, put what the search found into the question.

**Use `escalations` only for questions without a `fixDispatch`.** A decision has to be keyed on the **finding** title, because that is the only string in a fixer's work, but the string you were shown is the question. Two things close that gap, and passing both costs nothing:

- Each `needsInput` entry carries `finding`, the work item it is about. Keying `decisions` on that works directly, and the summary prints it under each question as an `answers:` line.
- Passing `escalations` back lets the run resolve a question title to its finding itself.

The bar for asking lives in `ESCALATION_RULES` in the loop and is deliberately high: a product decision, incompatible user outcomes, a locked decision, wider scope or code whose intent cannot be determined. The fixer chooses between equivalent implementations.

### An answer must reach the fixer that asked

**An answer renders only into the one batch holding its work item**, matched on the finding title, and each delivery is recorded. After that, every later fixer and design reader gets it as a decision to preserve. Reviewers, judges, the verdict and the gate never see it. A decision block shown to every fixer from the start would change the first cycle's prompt with every answer and turn a resume into a full re-run.

**An answer that reached no fixer blocks `READY`**, with `stop: 'decision-unapplied'`. A fixer can ask one follow-up about an answered item. A repeat after that stops the run. The result carries `decisionsApplied` and `decisionsUnapplied` either way.

When it fires, check whether the work is already in the branch: `git -C <worktree> log` settles it. Reconcile it with the person who answered before starting fresh. A run the board hosts (Codex or Antigravity) cannot resume from this stop. Say so, and that it needs a fresh run from the pull request's card.

### The scope guard raises its own question

The workflow compares each fix's `touchedFiles` against `args.branchFiles`, and a fix that crossed into a sibling deliverable the branch does not cover, such as the other platform's app, raises a question of its own. It is asked and answered like any other.

- **Pass `branchFiles`, or there is no guard.** It disarms rather than guessing, and says so in the summary. Report that: it is not a clean result.
- **Pass the identical array back on a resume. Never recompute it.** By then the branch contains the widening, so a recomputed baseline absorbs it.
- **A `drop` answer is work for you, not for the run.** The fixer commits as it goes, so the files are already in the branch. A revert changes the worktree and needs a fresh run from the pull request's card. Say that when you ask the question, before the user picks.

`args.territories` says what counts as a sibling deliverable. With `['apps']`, `apps/ios` and `apps/android` are two of them. It comes from `[converge] territories`, and without it there is no guard. It is deliberately narrow: a fix reaching a shared library, a doc or a lockfile is routine.

## When it finishes: stamp the board, then report

The workflow returns its result to you and writes nothing itself. The first two steps happen, in this order, on **every** stop reason, including the failures. The third is for `ready` only.

### 1. Close the run record

Write the result object to a temporary file and stamp once:

```bash
pullman stamp --root <worktree> --phase done --stop <stop reason> --pid <ownerPid> --result <the result file>
```

`--result` merges the verdict (`READY` or `ADDRESS_FIRST`), its summary, blockers, history, gate, commits and pending into the record, so the card can show the outcome. Do this before you report, so the board never disagrees with the conversation.

### 2. Print the summary

**The result carries a ready-made `summaryBlock`. Print it verbatim.** The workflow composes it from the state it ended in and logs the same text to `/workflows`, so printing it unchanged keeps the live view, the board and the conversation telling one story. Do not recompose it from the fields.

It opens with a banner naming the outcome:

```
── CONVERGE: READY ──
  Outcome:   merge-ready — verdict READY and gate green
  Cycles:    1 of 5
  Gate:      passed
  Verdict:   READY — <verdict summary>
  Fixed:     2 finding(s) in 1 commit(s)
```

The banner is `READY` only for a clean finish. Everything else is `INCOMPLETE`, `BLOCKED`, `WAITING`, `STUCK` or `ERROR`, with an `Outcome:` line saying what did not happen.

Add two lines the workflow cannot know, then stop:

```
  Review:    <depth>/<strength>[/paired|/unpaired] — <triage's nature and why, or "forced by the caller">

<pull request link> · <worktree path>
```

If the run wedged or you drove any part of it by hand, say so in one sentence right after the block.

### 3. On `ready` only, print the report

**A `ready` finish also carries `readyReport`. Print it verbatim, under the block.** It is a `## What this does` section with its `**Versions:**` line, then a `## What to test` guide, written by the verdict agent from a cold read of the settled diff. It is absent on every other stop: an unfinished branch has no settled behaviour to describe.

Then the action for the stop reason:

| `stop` | What to do after printing |
|---|---|
| `ready` | Push, undraft the pull request, then update its body (next section). A review-bot run only pushes. Say the branch is merge-ready. |
| `needs-approval` | Say what is still outstanding, item by item from `pending`, and ask whether to spend more cycles. Resume with `approvedCycles`. |
| `needs-input` | Ask the outstanding questions together. Resume with `fixDecisions` for fixer questions and `decisions` for the rest. A board-hosted run takes every answer in `decisions`. |
| `not-converging` | **Do not offer to re-run.** Show which cycle matched, why the problems count as repeats and what needs a person. |
| `gate-blocked` | Say the branch is verdict-`READY` and only the machine stopped it, then name the obstacle from `pending`. Clear it and resume. **Never report this as merge-ready**, because nothing has verified the branch builds. |
| `base-conflict` | Name the conflicting files from `pending`. Push the fixer commits first, so nothing is lost. Then rebase without asking (`/pullman:rebase`), push with `--force-with-lease`, and launch **fresh** with a recomputed `branchFiles`. Drop any questions in the block: they were about code the rebase rewrites. |
| `bot-silent` | Say why from `pending`: the bot never started on the head, its check ended unreviewed, the head on GitHub is not the worktree's, or the fixes were not pushed. Clear that, then launch fresh. Never fall back to a local review. |
| `bot-pending` | Verify the current head, unresolved items and replies in `pending` before starting fresh. Approval alone cannot clear this stop. |
| `bot-held` | The bot has not approved and nothing it raised is left to act on. Name what `pending` says and stop. A launch after the bot has answered picks it up. |
| `decision-unapplied` | Name each answer that reached nobody, from `decisionsUnapplied`, and check whether the work is already in the branch. **Do not resume with the same set unchanged.** A board-hosted run needs a fresh run from the pull request's card. |
| `fix-failed` / `gate-failed` / `verdict-failed` | Report which agent died and check `git -C <worktree> status` before proposing anything. |

**Never run the gate by hand while the branch still owes a `READY` verdict.** The gate verifies a tree review has already settled. When you committed anything after the run stopped, or the last verdict was not `READY`, the next step is a fresh converge, never the gate. A `gate-blocked` finish is the one case where re-gating is right, and only while the tree is the one the verdict called `READY`.

**Never report a stop reason as success.** `needs-approval` is not "done", and `not-converging` is not "mostly done".

### Watching it while it runs

A workflow returns once, so nothing can be printed between cycles. Do not fake it by polling. `/workflows` carries the run's own narration, and the card carries the phase and cycle from the stamps.

## After a `ready` finish: push, undraft, then update the pull request

**Push first, before touching the body.** With `push: 'ready'` this is the run's only push, and it carries every fix commit. Otherwise every fixer pushes its own commits, so this push usually has nothing left to send. It still comes first, because a fixer's push can be refused, and the run records that as `the fix commits were not pushed (<why>)` in its history rather than stopping. Run `git -C <worktree> push` (`--force-with-lease` if the branch was rebased), and wait for it to finish before touching the body.

**On every other finish, read the history for a `not pushed` line**, and name a refused push and its reason in the report. With `push: 'ready'`, say instead how many fix commits are only in the worktree, and that they go out with the push after `READY`.

**Then undraft it: `gh pr ready <n>`, on every `ready` finish** except a review-bot run's. A draft says the work is not ready for review, and what it was waiting on was a verdict and a green gate. It needs no confirmation: undrafting proposes the change for review, it does not merge it.

Then update the body:

1. Replace the body's summary, versions note and testing guide with the verdict's `whatThisDoes`, `versions` and `whatToTest`, the same fields `readyReport` printed. When `readyReport` carries a `## Follow-ups` section, add it too, verbatim. Keep every other section, such as a changelog entry, and correct it where the fixes made it untrue.
2. Replace any "not yet reviewed" line with one stating the verdict, the cycles spent and the gate result.
3. Re-run the repository's pull request labeller if it has one, since the branch may have grown into a component it did not touch when it was opened.

On any other stop reason, leave the body alone, leave a draft as a draft, and report.

## Stop reasons

| `stop` | Means |
|---|---|
| `ready` | Verdict `READY`, gate green. The only clean finish. |
| `needs-approval` | The cycle budget ran out. Ask, then resume with `approvedCycles`. |
| `needs-input` | Ask the outstanding questions together. Resume with `fixDecisions` for fixer questions and `decisions` for the rest. A board-hosted run takes every answer in `decisions`. |
| `decision-unapplied` | Name each answer that reached nobody, from `decisionsUnapplied`, and check whether the work is already in the branch. **Do not resume with the same set unchanged.** A board-hosted run needs a fresh run from the pull request's card. |
| `not-converging` | The same set of problems returned after a fix attempt. **Do not re-run.** |
| `gate-blocked` | The verdict said `READY` but the gate could not run here, twice. Nothing has verified the branch. |
| `base-conflict` | The base moved during the run and the branch no longer merges into it. Rebase, then start a fresh run. |
| `bot-silent` | A review-bot run found no review to act on. Not merge-ready. |
| `bot-pending` | Verify the current head, unresolved items and replies in `pending` before starting fresh. Approval alone cannot clear this stop. |
| `bot-held` | The review bot has not approved, and nothing it raised is left to act on. Not merge-ready. |
| `fix-failed` / `gate-failed` / `verdict-failed` | An agent died. Check the worktree before anything else. A dead gate agent was already retried once. |

## Result

Alongside the stop reason: `summaryBlock` and `readyReport` (printed verbatim, per the sections above), `cycles`, `budget`, a `history` line per cycle, `applied`, `skipped`, `followUps` (blockers the run chose not to fix), `commits`, `needsInput`, `decisionsApplied`, `decisionsUnapplied`, `pending`, the last `gate`, and the `verdict`, which also carries `whatThisDoes`, `versions` and `whatToTest`.
