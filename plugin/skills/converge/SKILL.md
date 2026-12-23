---
name: converge
description: Review and fix a pull request's branch until the verdict is READY and the gate is green. Runs as a background workflow in the pull request's own board session, 5 cycles before it asks to continue.
argument-hint: "[pull request number]"
disable-model-invocation: true
---

# Converge

Drive a branch to merge-ready. Review, fix, judge, repeat, until the verdict is `READY`. Then run the gate, which is what a `READY` verdict buys.

Your own instructions and the repository's (`CLAUDE.md`, `AGENTS.md`, a contributing guide) take precedence over this skill wherever they are stricter, for example about pushing or which checks to run.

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
  args: { cwd, base, gate, gateSteps, trunkRed, priorVerdict, pluginRoot: "${CLAUDE_PLUGIN_ROOT}", depth, cycleCap, ownerPid, runId, blockersOnly, areas, branchFiles, reviewBot }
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
  Review:    reused from an earlier run       (only when step 7 found one)
  Budget:    <n> cycles before it asks
  Watch:     /workflows          (live progress, per agent)
  Board:     the pull request's card (phase, cycle, scope)

Running in the background. I will report when it finishes or needs a decision.
```

Do not narrate progress of your own, and do not poll. The run reports itself through `/workflows` and through its run record, which the board draws on the card.

**Surface triage's decision as soon as the run reports it**, since it changes what the review means: every axis it picked, the nature it saw, and its reason, such as `standard/opus/paired (2 finders + judge): new error path in the import loop`. Never report the depth alone. At `deep`, surface which areas are reviewed and which were skipped, with the reason. A reader who thinks a full review ran when a `quick` one did has been misled.

## How the loop works

Triage picks the review shape unless you pinned both depth and strength. A `deep` review starts directly with area classification because its model tiers are fixed. Each cycle runs review (finders, then a judge), a fixer for any blockers, the verdict once review is clean, and the gate once the verdict says `READY`. Cycles 1 and 2 fix every blocker. From cycle 3 the review is one Sonnet agent looking for `critical` defects only, only those are fixed, and a commit message never holds a run. Every reviewer starts on a clean, byte-identical prompt.

## Review by a bot on GitHub

**On a repository whose pull requests a review bot reviews, the run takes that bot's review instead of running its own.** No local triage, classifier, finders, judge or verdict agent runs. Each cycle waits for the bot's check run on the pushed head, then one Opus agent checks every open review item against the code and marks it fix, reject or ask. Fixes go to the usual fixer, whose push asks the bot for its next review. The bot's approval stands in for the verdict, and the gate is the pull request's CI on GitHub.

The repository's Pullman config turns it on, with a `[github.review_bot]` table naming the bot, its check run, bots to read beside it, CI checks to leave out, and the comment that asks it to review. Prologue step 2 reads it and turns it into `args.reviewBot` with `gate: 'ci'`. Without the table, the run reviews locally.

What counts as a review item:

- **The bot's.** Its threads, and its review bodies on the head unless it approved. Until it has reviewed the head, its latest review body from an earlier head counts too. The run waits for it, up to about two hours, since its review can queue behind CI.
- **An `also` bot's.** Read whenever it has spoken, never waited for. Held to the same standard.
- **A maintainer's.** A person with write access who is neither the author nor you. The judge reads it more critically than a bot's, and the run never acts on it without your answer: it always becomes a question.

A thread counts while it is unresolved, not outdated, and its last comment is not yours or the author's, so a thread already answered drops out. When the bot answers a fixed thread again, a new case is fixed like any other item, and the same complaint stops the run as `not-converging`. In a thread you already decided, a new case is judged on its own and can raise a new question, while the same complaint is only listed in `pending` as a reply for you to post. The bot's state is read from its check run alone, never from review text.

**An answered maintainer item is handed to the fixer once.** It stays open on GitHub until someone replies there, and the run never comments on the pull request itself, so it would come back on the next read. The run leaves it out of the review and lists it in `pending` as a reply for you to post, with the fixer's draft when it wrote one.

What it posts: after its push, the fixer replies "Fixed in `<sha>`" in each thread it fixed. A reject is answered in its thread only when the judge is certain, and anything less certain is asked. Threads are never resolved, and the only comment on the pull request itself is the table's `request`.

**What is already open when the run starts is acted on first.** Only a run with nothing open waits for the bot before acting, and every later cycle waits for the bot's review of the pushed head. When the bot has not reviewed the head on its own, as on a draft, the run posts the table's `request` once per cycle and waits again. Without a `request`, it stops `bot-silent` instead.

On a `ready` finish, push and report, and **leave the draft state and the body alone**. There is no verdict prose to write into the body, and a repository using a bot this way may require that only its author undrafts.

## Cycles, and asking to continue

Five cycles run on their own. If the branch is not `READY` by then, the run returns `stop: 'needs-approval'` with what is still outstanding, and you ask whether to spend more. `pending` names the work the last lap was about to do: the review findings, the verdict's blockers, or the gate's failures.

An unspent cycle costs nothing, since the loop exits the moment the verdict is `READY` and the gate is green. A branch that is going nowhere is caught by the identical-repeat check, not by the cap.

Approve more with `args.approvedCycles`, which **adds** to the cap rather than replacing it.

Resuming is cheap: relaunch with `resumeFromRunId` and the unchanged prefix replays from cache. **That holds only while nothing volatile reaches a prompt.** The cache keys on the prompt text and replays the longest unchanged prefix, so one changed character in the first agent's prompt re-runs the whole run. That is why the budget is stamped once by you, in prologue step 9, and never passed to an agent.

## Arguments

| `args` key | Meaning |
|---|---|
| `cwd` | The worktree. Resolve it in the prologue, since the workflow cannot. |
| `base` | The base ref, such as `origin/main`. |
| `pluginRoot` | `${CLAUDE_PLUGIN_ROOT}`, this plugin's directory. The loop names its rubrics, its fixer brief and its helper scripts from it. Required. |
| `gate` | The one verification command, run last and only on a `READY` verdict: `gate.run` from `pullman context --json`, read in prologue step 2, so the run gates the way the board's Run gate button does. A review bot makes it `'ci'`. `'none'` skips it, and a `READY` verdict then finishes the run on its own. |
| `gateSteps` | The same gate in steps you can watch: what the repository's `[gate] plan` command printed in prologue step 6. The gate then runs as a start, one wait that lasts until every half has finished, and a verdict, and each half is logged when it finishes. A plan may name a full tier, and the verdict can then ask for it with a reason. Without it, or when it cannot be read, the run uses `gate`. |
| `trunkRed` | `{ script, root, exit }`, from prologue step 6. The gate then checks its failures against the trunk's open claims, and one that is the trunk's own stops the run as `base-broken` instead of reaching a fixer. |
| `priorVerdict` | The READY verdict prologue step 7 printed, as an object. The run skips triage and review. With `baseMoved: false` it starts at the gate. Otherwise it takes the verdict again on the rebased tree first. |
| `cycleCap` | Autonomous cycles. Default 5. |
| `approvedCycles` | Extra cycles you approved. Added to the cap. |
| `decisions` | Answers to a previous escalation, keyed by finding title (or by question title when `escalations` is passed alongside). Each is delivered to the fixer holding that finding, and one that reaches no fixer blocks `READY`. |
| `escalations` | The previous run's `needsInput` array, handed straight back. It lets an answer keyed by the question still reach its fixer. |
| `blockersOnly` | Default true. False also treats suggestions as work. |
| `depth` | Which apparatus: `standard` (finders and one judge), `quick` (one self-refuting agent), or `deep` (classifier, paired correctness, packed areas, per-area refuters). |
| `paired` | Whether `standard` runs a second finder on a different model. A boolean pins it. Otherwise triage decides, and it fails towards `true`. Ignored at `quick`, `deep` and `sonnet` strength. |
| `strength` | How strong the readers are: `sonnet` or `opus`. Ignored at `deep`, which is always Opus-tiered. Omit both this and `depth` and triage answers all three. |
| `areas` | Force an explicit area set and skip the classifier. |
| `ownerPid` | The pid of this Claude Code session, which `echo $PPID` in a Bash call prints. Written into the run record, so a dead pid tells the board the run died. Pass it, or crash detection cannot work. |
| `runId` | A fresh id for **every** launch, resumes included: `python3 -c 'import uuid; print(uuid.uuid4())'`. The result carries it back, so a result from another run is never stamped or published. It is not the tool's `resumeFromRunId`. Keep it with the worktree and `ownerPid` you launched with. |
| `branchFiles` | `git -C <worktree> diff --name-only <base>...HEAD`, taken in the prologue. The scope guard's baseline. Omit it and the guard disarms. **On a resume, pass back the identical array.** |
| `territories` | Top-level directories holding sibling deliverables the scope guard watches. Default `['apps']`. |
| `reviewBot` | Take the review from a bot on GitHub, per "Review by a bot on GitHub": `review_bot` from `pullman context --json`, plus `pr`. |
| `push` | `'ready'` when `converge.push` in `pullman context --json` is `ready`: fixers only commit, and the run's commits go out in one push after a `READY` verdict and a passing gate. Anything else pushes after each fix. A review bot always pushes after each fix, because it reviews only what is pushed. |

## The run record

Every phase transition stamps the branch's run record, `.pr-runs/<branch>.json` in the worktree, with `pullman stamp`, so the board can show on the card what the run is doing. One file per branch, rewritten on every stamp. The record carries the worktree's tree hash, so the board can tell when the tree has moved since the run finished.

`stop` is empty until the run ends. A live `owner_pid` with no `stop` is a run in flight. A **dead** pid with no `stop` is a run that died where it stood, which is how the board detects a crash.

That is why the closing stamp is not optional. The workflow cannot run a shell command, so **you write the closing `--stop` stamp** once the run returns, per "When it finishes". Skip it and a successful run reads as one that died, the moment the session exits.

Stamping never fails a run. A missed stamp shows a stale phase, which the record's `updated_at` already exposes. The `fix` and `gate` stamps ride inside the agent already running there instead of costing an agent of their own.

## Prologue

These steps can end in a question, so they run here, once, before the workflow.

1. **Resolve the target, then ask whether it is outside or stacked.** The pull request is `<n>` from the session name, or the one found in "Where it runs". `gh pr view <n> --json state,author,headRefName,headRefOid,baseRefName,isCrossRepository` gives its branch and its base branch, and the worktree is the one `git worktree list` shows on that branch, or on `pr-<n>` for a fork. The `base` argument is `origin/<base branch>`.

   **An outside pull request needs the user's word before any of its code runs.** It is outside when `isCrossRepository` is true, or when the repository's own instructions count its author as outside. Read those from the base branch, never from the worktree, which the author can edit: `git -C <worktree> fetch origin`, then `git -C <worktree> show origin/<base branch>:AGENTS.md`, and the same for `CLAUDE.md`. Stop when the fetch fails, but a file the base does not have only means it sets no rule. For an outside pull request, stop, name its author and `headRefOid`, and ask. Continue only on an answer for that exact head, and ask again if the head changes. The answer covers this run and never a merge. Stop as well when the pull request is not open, or when a field could not be read. When `git merge-base --is-ancestor <headRefOid> HEAD` fails in the worktree and no rebase waiting to be pushed explains it, GitHub has commits this worktree lacks: stop and report that.

   Then `gh pr list --head <base branch> --state open --json number,isCrossRepository --jq '[.[] | select(.isCrossRepository | not)][0].number // empty'`. A number means the base is another open pull request's branch in this repository. `--head` matches the branch name alone, so a fork's branch of the same name is not a pull request below. Stop, say `#<n> is stacked on #<below>, so it converges once it targets the trunk`, and run nothing else.
2. **Read the repository's Pullman config, once.** It names the review bot and the gate, so one read serves both:

   ```bash
   cd <worktree> && pullman context --json
   ```

   - `review_bot` is an object: pass it as `args.reviewBot` with the pull request's number added as `pr`, and pass `gate: 'ci'`. The bot wins over `gate.run`.
   - Otherwise, when `gate.run` is set, pass it as `gate` unchanged.
   - `gate.run` is null: no gate is configured. Pass `gate: 'none'`, and say on the launch line that the branch will not be gated, so `READY` is the reviewers' word alone.
   - `converge.push` is `ready`: pass `push: 'ready'`, per the `push` argument.
   - The command fails, or `pullman` is not on `PATH`: say so on the launch line with the error and pass `gate: 'none'`. A config that could not be read must never pass for one without a gate. Never invent a gate from the files in the repository.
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
6. **Prepare the gate**, from the config read in step 2. Skip this with a review bot, except for `trunkRed`.

   - `trunk_red.script` is set: pass `trunkRed: { script: <trunk_red.script>, root: <root>, exit: <gate.trunk_red_exit> }`.
   - `gate.preflight` is set: run it in the worktree. It says whether the gate can run here, before a whole review is paid for. When it fails, do the setup its output names and run it once more. When it still fails, or names no setup, stop and report it.
   - `gate.plan` is set: run it in the worktree and pass the JSON it prints as `gateSteps`, unchanged. When it fails, leave `gateSteps` out and say so on the launch line. On a resume, pass back the value from the previous launch.
7. **Has an earlier run already cleared this change?** Skip this with a review bot. Ask only now, after the rebase in step 4:

   ```bash
   python3 "${CLAUDE_PLUGIN_ROOT}/scripts/converge-ready" read --root <worktree> --base <base>
   ```

   Exit 0 prints the READY verdict of a run whose gate did not finish. Pass it unchanged as `priorVerdict`, and say on the launch line that the review is reused. The match is the branch's own diff and commit messages, so a clean rebase keeps it. A new commit, a dirty tree or a base change beside the branch's lines does not. Exit 1 means there is none. Leave it out as well when the user asks for a full review. On a resume, pass back the value from the previous launch.

   When the board hosts the run (Codex or Antigravity), it runs the plan and this check itself, and says in the conversation when it reuses a review. Only the preflight is yours.
8. **Confirm the target** in one line: worktree, branch, base, gate command and where it came from, cycle cap. Do not measure the diff or pick a depth here. The workflow's triage decides that, from the change's nature rather than its size.
9. **Stamp the budget and the gate kind**, right before launching and again before every resume, with the cap the run is about to get (`cycleCap` plus any `approvedCycles`), and `ci` as the gate kind when the run passes `gate: 'ci'`, else `local`:

   ```bash
   pullman stamp --root <worktree> --phase review --budget <n> --gate-kind <ci|local> --pid <ownerPid>
   ```

   You do this because you can run a shell command and the workflow cannot, and because neither value may appear in an agent's prompt. Skip it and the board shows a cycle count with no total until the run ends. Get it wrong and only the board is wrong, never the run.

## When it needs a decision

A fixer never guesses on a genuine judgment call. It records the finding in `needsInput` with a question and concrete options, leaves that code alone, finishes the rest of the cycle, and the workflow returns `stop: 'needs-input'`.

Ask **all of a cycle's questions in one `AskUserQuestion`**, up to four at a time, and resume with `args.decisions` mapping each finding title to the chosen label.

### Search before you ask

**A design question about this branch, or an item its pull request lists as outstanding, may already be answered or built elsewhere.** Look before asking, with three cheap searches:

- **Children:** `gh pr list --state open --base <branch>` lists pull requests stacked on this one, which is where another session most often builds a parent's open item.
- **Keyword:** `gh pr list --state open --search "<keyword>"` finds the same work on any base.
- **Rulings:** `git grep -n -i "<keyword>" origin/<trunk> --` over the places the repository records its decisions, when it has any. `trunk` comes from `pullman context --json`.

A hit changes the question. Build on it, or ask by number ("#N already does this. Keep it, or redo it here?"). If you ask anyway, put what the search found into the question.

**Resume with `escalations` as well, set to the `needsInput` array you were handed, verbatim.** A decision has to be keyed on the **finding** title, because that is the only string in a fixer's work, but the string you were shown is the question. Two things close that gap, and passing both costs nothing:

- Each `needsInput` entry carries `finding`, the work item it is about. Keying `decisions` on that works directly, and the summary prints it under each question as an `answers:` line.
- Passing `escalations` back lets the run resolve a question title to its finding itself.

The bar for asking lives in `ESCALATION_RULES` in the loop and is deliberately high: a product or design decision, two defensible fixes with different trade-offs, a locked decision, scope the branch did not set out to widen, or code whose intent cannot be determined.

### An answer must reach the fixer that asked

**An answer renders only into the one batch holding its work item**, matched on the finding title, and each delivery is recorded. A decision block shown to every fixer would change the first cycle's prompt with every answer and turn a resume into a full re-run.

**An answer that reached no fixer blocks `READY`**, with `stop: 'decision-unapplied'`. A fixer that **asks an answered question again** stops the same way. The result carries `decisionsApplied` and `decisionsUnapplied` either way.

When it fires, check whether the work is already in the branch: `git -C <worktree> log` settles it. If it is, drop that decision and resume. If it is not, it needs the person who answered. A run the board hosts (Codex or Antigravity) cannot resume from this stop. Say so, and that it needs a fresh run from the pull request's card.

### The scope guard raises its own question

The workflow compares each fix's `touchedFiles` against `args.branchFiles`, and a fix that crossed into a sibling deliverable the branch does not cover, such as the other platform's app, raises a question of its own. It is asked and answered like any other.

- **Pass `branchFiles`, or there is no guard.** It disarms rather than guessing, and says so in the summary. Report that: it is not a clean result.
- **Pass the identical array back on a resume. Never recompute it.** By then the branch contains the widening, so a recomputed baseline absorbs it.
- **A `drop` answer is work for you, not for the run.** The fixer commits as it goes, so the files are already in the branch. Revert them before resuming. A run the board hosts (Codex or Antigravity) resumes only on an unchanged worktree, so there a revert needs a fresh run from the pull request's card. Say that when you ask the question, before the user picks.

`args.territories` tunes what counts as a sibling deliverable (default `['apps']`). It is deliberately narrow: a fix reaching a shared library, a doc or a lockfile is routine.

## When it finishes: stamp the board, then report

The workflow returns its result to you and writes nothing itself. The first two steps happen, in this order, on **every** stop reason, including the failures. The third is for `ready` only.

### 1. Close the run record

Stamp once, from the output file **this launch's** notification named, with the worktree, `ownerPid` and `runId` you launched with:

```bash
python3 "${CLAUDE_PLUGIN_ROOT}/scripts/converge-result" stamp --root <worktree> --pid <ownerPid> --run-id <runId> --output <the output file>
```

It refuses a result from another run, worktree or session, and otherwise runs `pullman stamp` with it. Never take those values from the output itself, never pick the newest output file, and never rebuild a result by hand. When it refuses or the file is gone, stop and report that.

The stamp merges the verdict (`READY` or `ADDRESS_FIRST`), its summary, blockers, history, gate, commits and pending into the record, so the card can show the outcome. Do this before you report, so the board never disagrees with the conversation.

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
| `ready` | Push, undraft the pull request, then update its body (next section). A review-bot run only pushes, and relays any reply listed in `pending` for you to post. Say the branch is merge-ready. |
| `needs-approval` | Say what is still outstanding, item by item from `pending`, and ask whether to spend more cycles. Resume with `approvedCycles`. |
| `needs-input` | Ask **all** the questions in one `AskUserQuestion`, up to four. Resume with `decisions` **and** `escalations`. |
| `not-converging` | **Do not offer to re-run.** Show what came back unchanged and say plainly that a fix and a rubric disagree, so it needs a person. |
| `gate-blocked` | Say the branch is verdict-`READY` and only the machine stopped it, then name the obstacle from `pending`. Clear it and resume. **Never report this as merge-ready**, because nothing has verified the branch builds. |
| `base-broken` | The trunk itself is broken where this branch gates. **Never a question, and never fixed on this branch.** Push the fixer commits, so nothing is lost. Name the claims from `pending`, or say that no claim names the breakage. A board with `[trunk_red] lead` restarts this converge once every claim is fixed. Otherwise it needs a fresh run then. Do not resume this one: the gate's answer cannot change before the trunk does. |
| `base-conflict` | Name the conflicting files from `pending`. Push the fixer commits first, so nothing is lost. Then rebase without asking (`/pullman:rebase`), push with `--force-with-lease`, and launch **fresh** with a recomputed `branchFiles`. Drop any questions in the block: they were about code the rebase rewrites. |
| `bot-silent` | Say why from `pending`: the bot never started on the head, its check ended unreviewed, the head on GitHub is not the worktree's, or the fixes were not pushed. Clear that, then launch fresh. Never fall back to a local review. |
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

**Then check that this result belongs to this pull request**, right before undrafting it and again right before editing its body. A review-bot run edits neither, so it skips the check:

```bash
python3 "${CLAUDE_PLUGIN_ROOT}/scripts/converge-result" check-pr --root <worktree> --pr <n> --pid <ownerPid> --run-id <runId> --output <the output file>
```

It passes when the run finished `ready`, the pull request is open, not from a fork and on this branch, and both its head and the worktree's `HEAD` are the commit the verdict covered. It then prints the result. A commit made after that verdict fails the check, because nothing reviewed it. Right after a push GitHub can still show the old head, so run it once more after a few seconds. If it still fails, leave the pull request alone and report why. In a run the board hosts (Codex or Antigravity) there is no output file, so run the check exactly as the board's report gives it, with that commit as `--head`.

**Then undraft it: `cd <worktree> && gh pr ready <n>`, on every `ready` finish** except a review-bot run's. A draft says the work is not ready for review, and what it was waiting on was a verdict and a green gate. It needs no confirmation: undrafting proposes the change for review, it does not merge it.

Then update the body, from the result the check printed and the pull request's current body. Pass it through standard input (`gh pr edit <n> --body-file -`), never through a file another run may have written:

1. Replace the body's summary, versions note and testing guide with the verdict's `whatThisDoes`, `versions` and `whatToTest`, the same fields `readyReport` printed. When `readyReport` carries a `## Follow-ups` section, add it too, verbatim. Keep every other section, such as a changelog entry, and correct it where the fixes made it untrue.
2. Replace any "not yet reviewed" line with one stating the verdict, the cycles spent and the gate result.
3. Re-run the repository's pull request labeller if it has one, since the branch may have grown into a component it did not touch when it was opened.

On any other stop reason, leave the body alone, leave a draft as a draft, and report.

## Stop reasons

| `stop` | Means |
|---|---|
| `ready` | Verdict `READY`, gate green. The only clean finish. |
| `needs-approval` | The cycle budget ran out. Ask, then resume with `approvedCycles`. |
| `needs-input` | A decision needs you. Ask, then resume with `decisions` and `escalations`. |
| `decision-unapplied` | You answered a question and nothing acted on it, or a fixer asked it again. **Not merge-ready**, whatever the verdict and the gate said. |
| `not-converging` | A finding, a gate failure or a verdict blocker came back unchanged after a fix. **Do not re-run.** |
| `gate-blocked` | The verdict said `READY` but the gate could not run here, twice. Nothing has verified the branch. |
| `base-broken` | The gate failed on the trunk's own breakage, not on this branch. Not merge-ready. A fresh run follows once the trunk is fixed. |
| `base-conflict` | The base moved during the run and the branch no longer merges into it. Rebase, then start a fresh run. |
| `bot-silent` | A review-bot run found no review to act on. Not merge-ready. |
| `bot-held` | The review bot has not approved, and nothing it raised is left to act on. Not merge-ready. |
| `fix-failed` / `gate-failed` / `verdict-failed` | An agent died. Check the worktree before anything else. A dead gate agent was already retried once. |

## Result

Alongside the stop reason: `summaryBlock` and `readyReport` (printed verbatim, per the sections above), `cycles`, `budget`, a `history` line per cycle, `applied`, `skipped`, `followUps` (blockers the run chose not to fix), `commits`, `needsInput`, `decisionsApplied`, `decisionsUnapplied`, `pending`, `reusedVerdict` (whether the verdict came from an earlier run), the last `gate`, and the `verdict`, which also carries `whatThisDoes`, `versions` and `whatToTest`.
