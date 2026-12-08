---
description: Review and fix a branch until the verdict is READY and the gate is green. Runs as a background workflow, 5 cycles before it asks to continue.
---

# Converge

Drive a branch to merge-ready. Review, fix, judge, repeat, until the verdict is `READY` — then run the gate, which is what a `READY` verdict buys.

This is the **only** review path. `/pr` builds and opens an unreviewed pull request and stops there, so every quality pass a branch gets happens here, started deliberately.

**A converge always runs in its PR's own board session, never in the session that asked for it.** Start it with the Converge button on the PR's card, or from any shell with `bash ~/GIT/claude/scripts/board-converge.sh --pr <n> --root <worktree>`, which makes the same call. An agent that finishes a PR, coordinates lanes, or is asked to "converge" a PR runs that script and stops there: it never invokes `/converge` or the workflow itself. A run started in another session is invisible on the card, its questions land in a conversation the reader is not looking at, and it ties that session up for the whole review. Everything below is for the board session hosting the run. **Check `echo "$ZMX_SESSION"` before anything else.** If it ends in `-pr-<n>-converge` (a board names it `<board>-pr-<n>-converge`, such as `patchly-pr-12-converge`), this is the board's own session for that PR: continue below, whatever the first message looks like (the board sends a bare `/converge`). Only when it is anything else, or empty, run `board-converge.sh` and report that the run is on the card. When this is the PR's own main or review session, the board parks it to free the worktree. The reply may then never print, but the run is on the card. Never run `board-converge.sh` from inside a `*-pr-*-converge` session: the board answers by restarting that session, which kills the caller and starts the same check again, so every run loops forever.

@rules/session-label.md

Label the session in the prologue, once the target is resolved: `--activity converge --branch <branch>`, plus `--pr <number>` when targeting a pull request.

## The script lives in a file

The workflow is **`~/GIT/claude/workflows/converge.js`**. Launch it with:

```
Workflow({
  scriptPath: "/Users/kevin/GIT/claude/workflows/converge.js",
  args: { cwd, base, gate, gateSteps, depth, cycleCap, ownerPid, blockersOnly, areas, priorVerdict, reviewBot }
})
```

Do not paste a script inline and do not reproduce it here. It is a file so that it can be edited, resumed against with `resumeFromRunId`, and reviewed like code. Invoking `/converge` is the opt-in that authorises the `Workflow` tool, per its rule about a slash command whose instructions say to call it.

## A stacked pull request is never converged

**A pull request whose base is another open pull request's branch waits until it targets the trunk.** While the one below is reviewed and fixed, its base keeps moving: a verdict or gate drawn here goes stale without anyone noticing, a finding in code the lower PR introduced gets fixed in the wrong PR, and the rebase onto the trunk after the lower one squash-merges voids every review cycle and gate artifact spent here anyway. When the lower PR merges, GitHub retargets this one onto the trunk, and that is when it converges. Prologue step 0a refuses it, the board refuses its Converge button, and `board-converge.sh` skips it. A cheap `/scan` of its own diff is still fine for early design feedback.

## A conflicting branch is never converged

**When the branch conflicts with its base, rebase first and converge after. Never the other way round.** Resolving the conflict changes the code, so a review, a fix or a gate done before the rebase is spent on a tree that will not merge. The review reads lines that the resolution then rewrites. The fixer commits on top of them. The gate verifies a tree nobody will ever merge. All of it is paid again once the rebase lands.

Three moments enforce it, and none of them is optional:

- **Before launching.** Prologue step 2 fetches, rebases and confirms the PR is not `CONFLICTING`. A conflict goes to `/rebase`.
- **Before every resume.** A run stopped for `needs-approval`, `needs-input` or `gate-blocked` can sit for hours while the base moves. Run `bash ~/GIT/claude/scripts/converge-base-check.sh --root <worktree> --base <base>` before resuming. Exit 1 means do not resume: rebase, then launch a fresh run.
- **Between steps, automatically.** Every fixer runs the same check as its last action, and the gate runs it before the gate command. A conflict ends the run with `stop: 'base-conflict'` and the conflicting files in `pending`. A gate that finds one never runs, so no build slot is spent on the tree. The check rides on agents already running, like the board stamps, so it costs no agent. The finders and the verdict never carry it, which keeps their prompts byte-identical across cycles.

The script exits 0 when the branch merges cleanly, 1 when it conflicts, and 2 when it could not tell (a fetch failed, the base does not resolve). Exit 2 never stops a run, because a flaky network is not a conflict. It answers with `git merge-tree`, which never touches the worktree, the index or `HEAD`, so it is safe beside a fixer mid-commit.

**Only a real conflict stops a run.** A branch that is merely behind still merges, and the reviews already paid for stay valid, so mid-run it is left alone. The prologue brings it current at the next launch.

**After a conflict, start a fresh run. Do not resume.** `/rebase` resolves the conflict, `push.sh --force-with-lease` publishes it, then a new launch reviews the result. The resolution is code no reviewer has read. A resume would replay cached reviews of the pre-rebase tree, which is exactly the stale answer this rule exists to avoid. Recompute `branchFiles` for the new launch, since the rebase moved the merge-base.

**A fixer never rebases on its own**, and its prompt says so. One once ran `git rebase origin/dev` mid-run, unverified and unpushed. The local branch and the remote then diverged, and the PR read `CONFLICTING` while the branch on disk was clean. The run stops and hands the rebase back to the caller instead.

**If you learn mid-run that the PR conflicts** (from the board, the user or `gh pr view`), do not wait for the run to notice. The next fixer or gate will stop it, but everything before that point is wasted. Stop it with `TaskStop` once the board shows the phase has left `fix`, so no fixer is mid-commit. Then rebase and launch fresh.

## Count what is already running before you launch

```bash
bash ~/GIT/claude/scripts/converge-live.sh --repo <worktree>
```

Concurrent runs are not free of each other. Every fixer and every gate competes for the same build slots, so the gate's wall time rises with the number of runs beside it: measured across 54 runs, the gate's median was **10.9 minutes alongside one other run, 20.5 alongside three, and 44.2 alongside six**. That is paid twice over, because the gate agent is a single turn blocking on the result, so a slower gate is also a likelier dead one.

**Report the count and launch. Never ask permission to start a run** (locked 2026-08-23, superseding the earlier "at three or more, ask before launching a fourth"). Queueing behind other runs is the normal state of this machine, not an exception worth a prompt. The count is information, so it goes on the launch line where the user reads it in passing; it is not a decision to be put to them, because they have already made it by typing the command. A prompt there says nothing the launch line does not, and it stops a run that was explicitly asked for while it waits on an answer.

The measurement above is a **cost to state, never a reason to block**. State it in the same breath as the count, so the number means something:

```
  Alongside:  3 other runs — the gate queues, so expect ~20 min rather than ~11
```

The run stays the user's to stop: it is interruptible, `just board` shows it from the first stamp, and `/workflows` shows every agent. Those are the levers, and they cost no turn.

It also lists runs whose owner died where they stood. Those hold nothing, so they never enter the count, but nobody has read them either — mention them once rather than every launch.

## Report the launch, then say where to watch it

**A workflow runs in the background and prints nothing into the conversation.** The tool returns a run id immediately and the result arrives later as a notification, so without a deliberate report the screen shows a spinner and nothing else, and the user cannot tell a working run from a wedged one.

So the moment `Workflow` returns, print this and stop talking:

```
Converge started — <branch> vs <base>
  Worktree:  <path>
  Gate:      <command>
  Budget:    <n> cycles before it asks
  Alongside: <n> other runs — <expected gate cost>     (omit the line at zero)
  Watch:     /workflows          (live progress, per-agent)
  Board:     just board          (phase, cycle, scope)

Running in the background. I will report when it finishes or needs a decision.
```

Do not invent a progress narration of your own, and do not poll. The run reports itself through three channels that already exist:

- **`/workflows`** — live per-agent progress, which is the one to watch.
- **The session label** — carries the phase and cycle, so a glance at the status line says where it is.
- **`.converge-runs/<branch>.json`** — what `just board` reads.

**Surface triage's decision as soon as the run reports it**, since it is the one thing that changes what the review means: **every** axis it picked, the nature it saw, and its reason — `quick/sonnet (1 agent) — comment-only sweep`, `standard/sonnet (1 finder + judge) — diagnostic logging on both platforms`, `standard/opus/unpaired (1 finder + judge) — test guard refactor`, or `standard/opus/paired (2 finders + judge) — new error path in the import loop`. Never report the depth alone: `standard` names two very different bills depending on the strength beside it. At `deep`, surface the area classifier's decision the same way: which areas are being reviewed and which were skipped, with the reason. A user who thinks a full review ran when a `quick` one did has been misled, even if nothing lied.

## How the loop works

Triage picks the review shape, then each cycle runs review (finders, then a judge), a fixer for any blockers, the verdict once review is clean, and the gate once the verdict says `READY`. Cycles 1 and 2 fix every blocker. From cycle 3 the review is one Sonnet agent looking for `critical` defects only, only those are fixed, and a commit message never holds a run. Every reviewer starts on a clean, byte-identical prompt. The design and the measurements behind each of these choices are in [`docs/converge-design.md`](../docs/converge-design.md). Read it before changing `workflows/converge.js` or arguing for a different shape.

## Review by a bot on GitHub

**On a repo whose pull requests a review bot reviews, the run takes that bot's review instead of running its own.** No triage, no finders, no judge and no verdict agent run. Each cycle waits for the bot's check run on the pushed head, then one Opus agent checks every open review item against the code and marks it fix, reject or ask. Fixes go to the usual fixer, whose push asks the bot for its next review. The bot's approval stands in for the verdict, and the gate is the pull request's CI on GitHub.

The repo's Pullman config turns it on, with a `[github.review_bot]` table naming the bot, its check run, bots to read beside it, CI checks to leave out, and the comment that asks it to review. Prologue step 0b reads it and turns it into `args.reviewBot` with `gate: 'ci'`. Without the table, the run reviews locally as usual. Every launch path reads the same table, whether the board's button, `board-converge.sh` or a `/converge` typed by hand.

What counts as a review item:

- **The bot's.** Its threads, and its review bodies on the head unless it approved. Until it has reviewed the head, its latest review body from an earlier head counts too, since a new head answers none of it. The run waits for it, up to about two hours, since its review can queue behind CI.
- **An `also` bot's.** Read whenever it has spoken, never waited for. Held to the same standard.
- **A maintainer's.** A person with write access who is neither the author nor you. The judge reads it more critically than a bot's, and the run never acts on it without your answer: it always becomes a question, whatever the judge thought.

A thread counts while it is unresolved, not outdated, and its last comment is not yours or the author's, so a thread already answered drops out. The bot's state is read from its check run alone, never from review text.

**An answered maintainer item is handed to the fixer once.** It stays open on GitHub until someone replies there, and the run never comments on the pull request itself, so a maintainer's review body you answered comes back on the next read. That is not a repeat. The run leaves it out of the review and lists it in `pending` as a reply for you to post, with the fixer's draft when it wrote one. The stop then follows the bot's state as usual, so a `ready` or `bot-held` finish can carry it under Outstanding.

What it posts: after its push, the fixer replies "Fixed in `<sha>`" in each thread it fixed. A reject is answered in its thread only when the judge is certain, and anything less certain is asked. Threads are never resolved, and the only comment on the pull request itself is the `request` below.

**What is already open when the run starts is acted on first.** The first read stops at any open item, whether or not the bot has reviewed the head, and the judge decides those items right away. A fix's push then asks for the next review. Only a run with nothing open waits for the bot before acting, and every later cycle waits for the bot's review of the pushed head.

When the bot has not reviewed the head on its own, as on a draft or a paused pull request, the run posts the table's `request` comment once per cycle and waits again. Without a `request`, it stops `bot-silent` instead.

Prologue steps 4 and 4a do not apply: CI is the gate, and a saved READY verdict means nothing to a bot that reviews every head. On a `ready` finish, push and report, and **leave the draft state and the body alone**. There is no verdict prose to write into the body, and a repo using a bot this way may require that only its author undrafts.

## Cycles, and asking to continue

Five cycles autonomously. If it is not `READY` by then it returns `stop: 'needs-approval'` with what is still outstanding, and the caller asks whether to spend more. `pending` names the work the last lap was about to do, whichever kind it was: the review findings it was going to fix, the verdict's blockers, or the gate's failures. It is refreshed every lap, so it is never a gate failure an earlier cycle already fixed.

Five rather than three so a branch that needs a few laps finishes on its own instead of stopping to ask. An unspent cycle costs nothing, since the loop exits the moment the verdict is `READY` and the gate is green, and most runs settle on the first cycle anyway. A branch that is genuinely going nowhere is caught by the identical-repeat check, not by the cap.

Approve more with `args.approvedCycles`, which **adds** to the cap rather than replacing it, so the budget and the history both stay visible in the result.

Resuming is cheap: relaunch with `resumeFromRunId` and the unchanged prefix replays from cache. Since the review prompts are identical every cycle by design, a resume re-runs only what actually changed.

**Cheap only because nothing volatile reaches a prompt.** The cache keys on the prompt text and replays the longest unchanged *prefix*, so one changed character in the **first** agent's prompt re-runs the entire run. The budget used to be interpolated into every board stamp, and a stamp is part of its carrier's prompt — so approving more cycles changed `--budget 3` to `--budget 5`, invalidated the prefix at agent one, and a resume meant to spend a single extra cycle silently re-ran from triage at full price. The budget is now stamped once by the caller and preserved across stamps that omit it. Anything else a resume can change must stay out of prompts for the same reason.

## Arguments

| `args` key | Meaning |
|---|---|
| `cwd` | The worktree. Resolve it in the prologue, the workflow cannot. |
| `base` | The base ref, e.g. `origin/dev`. |
| `gate` | The one verification command, run last and only on a `READY` verdict. Pullman's `[gate] run`, read as `gate.run` in prologue step 0b, wherever it is set, so the run gates the same way as the board's Run gate button. Only when it is null: `just gate` where the justfile defines it, else `just precommit`, else the check the repo's own `CLAUDE.md`, `AGENTS.md` or `CONTRIBUTING.md` names as its gate before a commit or PR. A review bot makes it `'ci'` whatever `gate.run` says. `'none'` skips it, and a `READY` verdict then finishes the run on its own. **Where `/pr` no longer gates (Patchly), this run is the branch's only full gate**, so `'none'` means the branch is never gated at all and `/merge` will report it as merged ungated. |
| `gateSteps` | The same gate in watchable steps, where the repo's gate script offers them: the JSON `bash <worktree>/scripts/gate.sh plan` prints on Patchly. The Gate phase then runs `gate:start` on Haiku, one Haiku `gate:wait:<halves still running>` that keeps waiting until every half has finished, and `gate:verdict` on Sonnet, and logs each half when the wait returns, instead of one Sonnet agent blocking on `gate` for the whole run. A second wait starts only when the first spent all its calls with a half still running. Omit it everywhere else, and anything malformed falls back to `gate`. Where the plan names a `full_opt_in` variable (Patchly's `PATCHLY_GATE_FULL`), the verdict may give a `fullGate` reason, and the start then asks for the full tier with it. |
| `cycleCap` | Autonomous cycles. Default 5. |
| `approvedCycles` | Extra cycles the user approved. Added to the cap. |
| `decisions` | Answers to a previous escalation, keyed by finding title (or by question title when `escalations` is passed alongside). Each one is delivered to the fixer holding that finding, and one that reaches no fixer blocks `READY`. |
| `escalations` | The previous run's `needsInput` array, handed straight back. Resolves a question title to the finding it was raised against, so an answer keyed the natural way still reaches its fixer. Omit it and only finding-title keys work. |
| `blockersOnly` | Default true. False also treats suggestions as work. |
| `depth` | Which apparatus: `standard` (finder(s) + 1 judge), `quick` (1 self-refuting agent), or `deep` (classifier, paired correctness, packed areas, per-area refuters). |
| `paired` | Whether `standard` runs a second finder on a different model. A boolean pins it; anything else leaves it to triage, which fails towards `true`. Ignored at `quick` and `deep`, and at `sonnet` strength. |
| `strength` | How strong those readers are: `sonnet` or `opus`. Ignored at `deep`, which is always Opus-tiered. Omit both this and `depth` and triage answers all three; pinning one still asks it for the others, pinning both `depth` and `strength` skips it and pairs. |
| `areas` | Force an explicit area set and skip the classifier. For a caller who already knows. |
| `ownerPid` | The Claude Code session pid. Written into the board artifact so a dead pid means the run died. Pass it, or crash detection cannot work. |
| `branchFiles` | `git -C <worktree> diff --name-only <base>...HEAD`, taken in the prologue. The scope guard's baseline. Omit it and the guard disarms. **On a resume, pass back the identical array rather than recomputing** — see the scope guard below. |
| `priorVerdict` | The READY verdict `converge-ready.sh read` printed in prologue step 4a, as an object. The run skips triage and review. With `baseMoved: false` it also skips the verdict and enters at the gate; otherwise it re-takes the verdict on the rebased tree first. Anything short of a complete READY verdict is ignored. |
| `territories` | Top-level containers holding sibling deliverables the guard watches. Default `['apps']`. |
| `reviewBot` | Take the review from a bot on GitHub instead of running one, per "Review by a bot on GitHub" above: `pullman context`'s `review_bot` plus `pr`. With it, `gate: 'ci'` gates on the pull request's CI less the bot's check and `ci_skip`. |

## The ops board artifact

Every phase transition stamps `.converge-runs/<branch>.json` in the worktree via
`~/GIT/claude/scripts/converge-stamp.sh`, so `just board` can show what a run is doing right now.

One file per branch, overwritten, rather than the tree-hash-keyed filenames `gate-run.sh` uses: a
converge run's tree changes on every fix commit, so hashing the filename would scatter one run
across a dozen files and leave the board no stable path to read. The digest is carried as the
`tree_hash` field instead, so the board's stale-with-reason rule works exactly as it does for a gate
artifact. It comes from the target repo's own `scripts/lib/gate-tree.sh` where there is one, so
both artifact kinds agree on what "the same tree" means. Any other repo is hashed by
`scripts/lib/tree-hash.sh`, a port of the same digest, which is also what the board computes for a
clean worktree.

`stop` is absent until the run ends. A live `owner_pid` with no `stop` is a run in flight. A **dead**
pid with no `stop` is a run that died where it stood, which is how the board detects a crash without
converge having to survive long enough to report it.

That crash detection is exactly why the terminal stamp is not optional: the workflow cannot run a
shell command, so **the caller writes the closing `--stop` stamp** once the run returns, per the
"When it finishes" section. Skip it and a perfectly successful run is indistinguishable from one
that died, the moment the session exits.

Stamping can never fail a run: every error is swallowed, and no stamp is awaited. A missed stamp
shows a stale phase, which `updated_at` and `tree_hash` already expose. That tolerance is what lets
the `fix` and `gate` stamps ride along inside the agent already running there instead of costing an
agent of their own.

## Started from the ops board

The board's button spawns a Claude session running `/converge <branch>` in that branch's worktree, and then reads the artifact below to show progress. It does not host the run: escalations need an `AskUserQuestion`, and the board is read-only by design.

So this command must work when it is the **first** thing a session does, against a branch that is already pushed with an open PR. That is what the prologue is for, and unlike the old `/pr`-driven path its checks are no longer trivially satisfied: the branch has been pushed, so it can genuinely have unpushed follow-up commits and can genuinely conflict with a base that moved.

## Prologue (in conversation, before the workflow)

These can end in a question, so they run here, once.

0. **Is anyone else in this worktree?** This runs first, because everything below it writes.

   ```bash
   bash ~/GIT/claude/scripts/worktree-occupancy.sh --root <worktree> --exclude-pid $$
   ```

   Exit 1 means another Claude session holds this checkout. **Stop and ask that session whether it is done** — `ListAgents` names it, `SendMessage` asks it — and continue only once it says so. Do not rebase, commit or force-push past it on your own judgment: this run rebases in step 2 and its fixer commits every cycle, and a rebase replays whatever is at `HEAD` whether or not that is still yours.

   **A clean `git status` is not evidence.** It reads clean between the other session's commits, which is why the check is on processes rather than on the tree. Nor is a quiet worktree: the sessions that ate PR #4645's five commits were both idle at the moment they were looked at.

   **Never detect a session by name.** `lsof` renders a Claude process's COMMAND column as its version string, so `lsof … | grep claude` matches nothing and reports an empty worktree, and `pgrep -x claude` was measured missing a live session. Both fail silently, and both fail toward "clear". The script takes PIDs from `lsof` and classifies them with `ps -o args=` for exactly that reason.

0a. **Is the pull request stacked?** `gh pr list --head <base branch> --state open --json number --jq '.[0].number // empty'`. A number means the base is another open pull request's branch: stop, say `#<n> is stacked on #<below>; it converges once it targets the trunk`, and run nothing else. This holds with no argument to override it, per "A stacked pull request is never converged" above.

0b. **Read the repo's Pullman config, once.** It names both the review bot and the gate, so one read serves both:

   ```bash
   cd <worktree> && python3 ~/GIT/pullman context --json
   ```

   - `review_bot` is an object: pass it as `args.reviewBot` with the pull request's number added as `pr`, and pass `gate: 'ci'`, per "Review by a bot on GitHub" above. The bot wins over `gate.run`.
   - Otherwise, `gate.run` is set: pass it as `gate` unchanged. It is the command the board's Run gate button starts, so a change to the config reaches both.
   - `gate.run` is null: fall back to the guess in the Arguments table's `gate` row.
   - The command fails: say so on the launch line and fall back to the guess. A broken config must never pass for a repo without a review bot or without a configured gate.

1. **Unpushed work.** `git -C <worktree> rev-list --left-right --count origin/<branch>...HEAD`. A coherent continuation gets pushed without asking. Anything questionable (unrelated, `wip`, secrets, large binaries, mid-surgery) stops and asks. Never push a dirty tree.
2. **Base freshness.** `git -C <worktree> fetch origin`, then `git -C <worktree> rev-list --count HEAD..<base>`. If that is non-zero, `git -C <worktree> rebase <base>` and `bash ~/.claude/scripts/push.sh --dir <worktree> --force-with-lease` so the remote matches (wait for `PUSH-EXIT=0` in its log before going on); if the rebase reports a conflict, `git rebase --abort` and hand it to `/rebase`, continuing only once its Phase 4.5 verification is clean. Then confirm with `gh pr view <n> --json mergeable,mergeStateStatus` (`UNKNOWN` is asynchronous, so re-query up to three times). Never start the loop on a conflicting branch.

   **The fetch is what makes the rest true.** Every worktree shares one `.git`, so `origin/dev` is only as current as the last command that happened to fetch, and both the behind-count and `<base>...HEAD` are measured against whatever that left behind.

   **A `MERGEABLE` branch far behind its base is the case this exists for**, and the conflict-only check that used to stand here waved it through. The review itself was never the casualty: a three-dot diff is measured from the merge-base, so scope stays correct however far back the branch sits. What breaks is everything downstream of it. `just gate` at the end compiles and tests against a base that has moved, so `READY` and its green describe a tree that will never exist, and a semantic conflict (no overlapping lines, but the two changes disagree) surfaces at merge time or in the nightly instead of here, after the run has already declared the branch clean.

   **Rebase here or not at all.** This sits ahead of step 3 deliberately, because a rebase moves the merge-base that step's baseline is measured from. Once the loop is running a rebase rewrites commits a fixer is part-way through making, voids the tree-hash-keyed gate artifact, and invalidates the workflow's resume cache. **On a resume, skip the rebase, but never the conflict check.** A branch that is merely behind resumes as it is: it was brought current on the first launch, and rebasing it now is exactly the mid-run rebase this paragraph forbids. A branch that **conflicts** (`converge-base-check.sh` exits 1) is not resumed at all. Rebase it here and launch a fresh run, per "A conflicting branch is never converged" above.
3. **Capture the branch's own file list** for the scope guard, and pass it as `args.branchFiles`:

   ```bash
   git -C <worktree> diff --name-only <base>...HEAD
   ```

   Here rather than in the workflow, because the workflow cannot run a shell command, and here rather than in an agent, because it must be taken **before** anything edits. On a resume, pass back the array from the previous launch verbatim: recomputing reads a branch that already contains whatever the guard stopped for.
4. **Can the gate run in this worktree?** Where the repo ships per-half gate scripts with a `--preflight` mode (Patchly: `scripts/gate-*.sh`), run every one of them against the worktree:

   ```bash
   for g in <worktree>/scripts/gate-*.sh; do grep -q -- '--preflight' "$g" && bash "$g" --preflight; done
   ```

   Each answers in about a second without building: `ready`, silent success for a half the branch does not touch, or exit 2 naming the missing gitignored files and the bootstrap that seeds them. On exit 2, run that bootstrap now, re-run the preflight, and stop the bootstrap once it says `ready`: the seeding happens in the first seconds and the rest is an FFI build the gate repeats in its own high-priority lane. Launch only once every preflight passes.

   Then, where `gate` is `just gate`, whether `gate.run` or the fallback named it, and `<worktree>/scripts/gate.sh` exists, resolve the stepped form and pass it as `gateSteps`:

   ```bash
   bash <worktree>/scripts/gate.sh plan
   ```

   It prints one line of JSON naming the start, wait and verdict commands and the halves. Pass it as given, and on a resume pass back the value from the previous launch unchanged, so the gate's prompts replay from the cache. A branch older than the script has no `plan` and keeps the single gate agent.

   **This is the one check the loop cannot make for itself, and skipping it costs a whole review.** The gate runs last, so a worktree created with a bare `git worktree add`, or bootstrapped for one platform while the branch touches both, is discovered only after every review cycle has been paid for, as `gate-blocked`. A resume cannot clear it either, since seeding a gitignored file changes no prompt and the cached gate verdict replays unchanged.
4a. **Has an earlier run already cleared this change?** After the rebase in step 2, ask:

   ```bash
   bash ~/GIT/claude/scripts/converge-ready.sh read --root <worktree> --base <base>
   ```

   Exit 0 prints a READY verdict an earlier run gave this same change, saved by its gate agent before the gate ran. Pass it as `args.priorVerdict` unchanged. The run skips triage and review. On the same HEAD it starts at the gate. After a rebase (`baseMoved: true`) it re-takes the verdict first, so code that arrived from the base gets one cold read. Exit 1 means there is none, so omit the key. The match is the branch's own diff and commit messages, so a clean rebase keeps it, while any new commit, a reworded message, a dirty tree or a base change beside the branch's lines voids it. If that gate then fails on the branch's own code, the fix is reviewed in full as usual. On a resume, pass back the value from the previous launch unchanged.

5. **Confirm the target** in one line: worktree, branch, base, gate command and whether it came from `gate.run` or the fallback, cycle cap. Do not measure the diff or pick a depth here — the workflow's own triage agent decides that, and it judges the change's nature rather than its size.
6. **Stamp the budget and the gate kind**, immediately before launching and again before every resume, with the cap the run is about to get (`cycleCap` plus any `approvedCycles`), and `ci` as the gate kind when the run passes `gate: 'ci'`, else `local`:

   ```bash
   bash ~/GIT/claude/scripts/converge-stamp.sh --root <worktree> --phase review --budget <n> --gate-kind <ci|local> --pid <ownerPid>
   ```

   The caller does this because the caller can run a shell command and the workflow cannot, and because neither value may appear in any agent's prompt — see the resume note above. Skip it and the board shows a cycle count with no total until the run ends, and calls a CI gate a local one; get it wrong and only the board is wrong, never the run.

## When it needs a decision

The fixer never guesses on a genuine judgment call. It records the finding in `needsInput` with a question and concrete options, leaves that code alone, finishes the rest of the cycle, and the workflow returns `stop: 'needs-input'`.

The caller then asks **all of a cycle's questions in one `AskUserQuestion`**, up to four at a time, and resumes with `args.decisions` mapping each finding title to the chosen label.

### Search before you ask, or before you build an open item

**A design question about this branch, or an item its PR body lists as outstanding, may already be answered or built elsewhere. Look before asking the user, and before building it.** This applies to the questions from `needs-input`, and equally to one you raise yourself in the prologue or between runs. Run three cheap searches:

- **Children:** `gh pr list --state open --base <branch>` lists PRs stacked on this one, which is where another lane most often builds a parent's open item.
- **Keyword:** `gh pr list --state open --search "<keyword>"` finds the same work on any base.
- **Rulings:** `git grep -n -i "<keyword>" origin/<trunk> -- <the repo's decision records>`. On Patchly that is `docs/decisions/`.

A hit changes the question. Build on it, or ask by number ("#N already does this. Keep it, or redo it here?"), and never re-derive it from scratch. If you ask anyway, put what the search found into the question, so "already done in #N" is one of the options.

Route tile memory-mapping was built twice this way. #7849's body left mmap "with the coordinator". The owner chose it, a lane built it as #7896, stacked on #7849, and the ruling landed in `docs/decisions/navigation.md` the next day. Two days later #7849's converge session saw tiles still read into memory, searched only its own worktree, re-asked the owner and built a second `patchly-mmap`, which merged and left #7896 to be closed. One `gh pr list --base` would have found it.

**Resume with `escalations` as well, set to the `needsInput` array you were just handed, verbatim.** That is what lets an answer keyed by the *question* still find its work item. Keying is the one thing this loop gets wrong on its own: a decision has to be keyed on the **finding** title, because that is the only string that appears in a fixer's batch, but the only string you were shown is the question, which the fixer wrote fresh and which matches no work item by construction. Measured over two days that lost 5 answered escalations out of 9, and across the whole transcript history exactly one answer had ever been delivered. Two things now close it, and passing both costs nothing:

- Each `needsInput` entry carries `finding`, the work item it is about, copied verbatim by the fixer. Keying `decisions` on that works directly, and `summaryBlock` prints it under each question as an `answers:` line so it is visible without reading the result object.
- Passing `escalations` back lets the run resolve a question title to its finding itself, so the natural keying works too.

The bar lives in `ESCALATION_RULES` in the script and is deliberately high: a product or design decision, two defensible fixes with different trade-offs, a locked decision, scope the branch did not set out to widen, or code whose intent cannot be determined. Never a style question, never something reading more code would settle, never a `mechanical` or `clear-bug` finding.

### An answer is delivered to the fixer that asked, and a run cannot go green without it

An answer reaches an agent only as prose, so it does something only if the fixer reading it is also handed the finding it belongs to. Rendering every answer into every fixer's prompt looked like the way to guarantee that and was the opposite of one.

**The prompt is what the resume cache keys on.** `resumeFromRunId` replays the longest unchanged *prefix*, so a decision block that grows with every answer rewrote the **cycle 1** fixer's prompt the moment a second question was answered. The miss landed there, everything after it re-ran live, and the reviewers ahead of it still replayed from cache. The run therefore resumed into a stale cycle 1 whose blocker list predates the escalation: the fixer got an answer with no matching item, and the finding itself lived only in a later cycle it never reached. This is the same hazard the budget stamp already caused, under "Resuming is cheap" above.

**It then failed silently**, because reviewers are stateless by design. No later cycle owes that finding a second mention, and when none raised it, nothing compared the answers given against the work done. The run reached `READY` carrying a decision it had never applied, and every signal a human reads agreed the branch was clean.

Two things close it:

- **A decision renders into the one batch containing its work item**, matched on the finding title (resolved through `escalations` when the key is a question title), and each delivery is recorded. Cycle 1's prompt stops moving when a cycle 3 question is answered, so a resume replays cleanly to the fixer that raised it. Scope-guard answers render nowhere at all, since `crossingDecision` consumes those in code.
- **An answer that reached no fixer blocks `READY`**, with `stop: 'decision-unapplied'`. The run does not loop again: an answer matching no work item will not match one on the next lap either, and there is no better brief to hand a fixer than the question already asked. It needs the person who answered it.

A fixer that **re-asks a question already answered** stops the same way rather than putting the same choice to you twice. It has reported that the answer did not get through, and handing it back would be a loop with you inside it.

The result carries `decisionsApplied` and `decisionsUnapplied` either way, so the accounting is visible on a clean finish too.

One thing to check when it fires: whether the work is in fact already in the branch. A decision applied on an earlier run and then carried into a later cold re-launch has nothing left to match, because the finding it belonged to is gone. `git -C <worktree> log` settles it in a line. If the work is there, drop that decision from the set and resume. That direction of failure is deliberate: a loud stop you resolve in one command, rather than a quiet `READY`.

### The scope guard raises its own question

One escalation is not the fixer's. The workflow compares each fix's `touchedFiles` against `args.branchFiles` in plain code, and a fix that crossed into a sibling deliverable the branch does not cover raises a question of its own. It is asked and answered exactly like any other, and `workflows/tests/converge-loop-test.mjs` pins both directions.

This exists because a run once widened an iOS-only pull request into a cross-platform one: a reviewer raised a parity finding on a premise it could not check, the recommendation was a complete porting instruction, and the fixer wrote four Kotlin files into a branch whose own body disclaims Android. Clause 4 covered it and did not fire. It fails in the bad direction, because the ported code was correct in itself — only its placement was wrong, and no review pass checks placement.

Three things the caller owns:

- **Pass `branchFiles`, or there is no guard.** It disarms rather than guessing, says so in its log and in `summaryBlock`, and returns `branchTerritories: null`. Report that; it is not a clean result.
- **Pass the identical array back on a resume. Never recompute it.** By then the branch contains the widening, so a recomputed baseline absorbs the violation and the guard goes blind on exactly the resume its own escalation created.
- **A `drop` answer is work for you, not for the run.** The fixer commits as it goes, so the files are already in the branch and the workflow cannot run git. Revert them before resuming, or after another cycle they are indistinguishable from intended work.

`args.territories` tunes what counts as a sibling deliverable (default `['apps']`). It is deliberately narrow: a fix reaching a shared crate, a doc or a lockfile is routine and often exactly what a repo's rules demand, so a guard that fires on those spends its interruptions fighting them until someone stops reading it.

## When it finishes: stamp the board, then report

The workflow returns its result to you and writes nothing itself. The first two steps below happen, in this order, on **every** stop reason including the failures. The third is `ready`-only.

### 1. Close the board artifact

**A finished run must stamp its terminal state, or the board misreads it.** `stop` is what tells the board a run is over: a live pid with no `stop` reads as in flight, and once your session exits, that same artifact reads as *a run that died where it stood*. So a successful converge whose result you merely printed shows up on `just board` as a crash.

Write the result object to a temp file and stamp once:

```bash
bash ~/GIT/claude/scripts/converge-stamp.sh --root <worktree> --phase done \
  --stop <stop-reason> --result /tmp/converge-result.json
```

`--result` merges the whole object in — verdict, summary, `whatThisDoes`, `whatToTest`, blockers, history, gate, commits, pending — so the board card can render the outcome instead of just a phase. Do this before you report, so the board never disagrees with the conversation.

### 2. Print the summary

**The result carries a ready-made `summaryBlock`. Print it verbatim.** The workflow composes it at the
moment it stops, from the state it actually ended in, and logs the identical text to `/workflows` —
so printing it unchanged is what keeps the live view, the board and the conversation telling one
story. Do not recompose it from the individual fields: a caller improvising its own wording is how a
run that did not finish gets written up as though it did.

It opens with a one-line verdict banner naming the outcome, so the result is legible before any
detail:

```
── CONVERGE: READY ──
  Outcome:   merge-ready — verdict READY and gate green
  Cycles:    1 of 5
  Gate:      passed
  Verdict:   READY — <verdict summary>
  Fixed:     2 finding(s) in 1 commit(s)
```

The banner is `READY` only for a clean finish. Everything else is `INCOMPLETE`, `BLOCKED`, `WAITING`
(`base-broken`, held by a claimed breakage on the base), `STUCK` or `ERROR`, each with an `Outcome:`
line saying in plain words what did not happen. `Follow-ups:`,
`Skipped:`, `Questions:` and `Outstanding:` appear only when they have entries. `Follow-ups:` can
appear on a `READY` finish too, since it lists what the run chose not to fix.

Add two lines the workflow cannot know, then stop:

```
  Review:    <depth>/<strength>[/paired|/unpaired] — <triage's nature and why, or "forced by the caller">

<PR link> · <worktree path>
```

If the run wedged or you drove any part of it by hand, say so in one sentence right after the block.
The block describes what the workflow did; it cannot describe what you did instead.

### 3. On `ready` only, print the report

**A `ready` finish also carries `readyReport`. Print it verbatim, under the block.** It is the same
plain-language pair `/check` ends with — a `## What this does` section with its `**Versions:**` line,
then a `## What to test` manual guide — composed by the workflow from the verdict's own cold read of
the settled diff.

The banner says the branch passed. It does not say what the branch *is*, and a reader who was not
watching the run has no other way to find out without reading the diff themselves. That gap is
exactly what `/check` prints for a PR someone else built, and a converge run has strictly better
material for it: the verdict agent wrote both fields on the strongest model, after every fix landed.

It is absent on every other stop reason, deliberately. An unfinished branch has no settled behaviour
to describe, and a testing guide for a tree that is about to change again is worse than none.

Then, and only then, the stop-reason-specific action:

| `stop` | What to do after printing |
|---|---|
| `ready` | Push, undraft the PR, then update its body (next section). A review-bot run only pushes, per "Review by a bot on GitHub", and relays any reply listed in `pending` for the user to post. Say the branch is merge-ready. On a `fix/dev-red-*` branch whose diff touches only what the claimed check needs, also merge it yourself with `/merge`, unasked: a breakage on the base holds every other branch, and that is the one PR the repo lets its fixer merge (Patchly's `CLAUDE.md`). A wider diff asks like any other PR. |
| `needs-approval` | Say what is still outstanding, item by item from `pending`, and ask whether to spend more cycles. Resume with `approvedCycles`. |
| `needs-input` | Ask **all** the questions in one `AskUserQuestion`, up to four. Resume with `decisions` **and** `escalations` (the `needsInput` array you were handed, verbatim). |
| `not-converging` | **Do not offer to re-run.** Show what came back unchanged and say plainly that a fix and a rubric disagree, so it needs a human. |
| `gate-blocked` | Say the branch is verdict-`READY` and only the machine stopped it, then name the obstacle from `pending`. Clear it (bootstrap the worktree, free the pool, wait out the concurrent build) and resume. **Never report this as merge-ready**, because nothing has verified the branch builds. |
| `base-broken` | A clean stop, not an error, and **never a question**: do not call `AskUserQuestion`, and do not offer to claim, fix, rebase or re-gate. Push the fixer commits first, so nothing is lost. Then say which claims hold the branch, from `pending`, and that the run is restarted once they are fixed: the board's dev-red session owns the fix, and the board restarts this converge rebased onto it. **Never fix the claimed failure on this branch, and never resume this run**, because the gate's answer cannot change until the base does. **Never report this as merge-ready.** |
| `base-conflict` | Name the conflicting files from `pending`. Push the fixer commits first, so nothing is lost. Then rebase without asking: `/rebase`, `push.sh --force-with-lease`, and a **fresh** launch with a recomputed `branchFiles`. Never resume, because the resolution is code no reviewer has read. Any `Questions:` in the block are dropped rather than asked: they were about code the rebase rewrites, and the fresh run raises whatever still applies. |
| `bot-silent` | Say why from `pending`: the bot never started on the head (on a draft it may need asking), its check ended unreviewed, the head on GitHub is not the worktree's, or the fixes were not pushed. Clear that, then launch fresh. Never fall back to a local review. |
| `bot-held` | The bot has not approved and nothing it raised is left to act on. Name what `pending` says, including any replies the run posted, and stop. A launch after the bot has answered picks it up. |
| `decision-unapplied` | Name each answer that reached nobody, from `decisionsUnapplied`. Check whether the work is already in the branch (`git -C <worktree> log`): if it is, drop that decision and resume. If it is not, it needs you. **Do not re-resume with the same set unchanged**, because nothing will attach it to a work item on the next lap either. |
| `fix-failed` / `gate-failed` / `verdict-failed` | Report which agent died and check the worktree state (`git -C <worktree> status`) before proposing anything. |

**Never run the gate by hand while the branch still owes a `READY` verdict.** The gate is the most expensive stage and exists to verify a tree review has already settled, so it runs only after the verdict says `READY` on the exact tree it will test. Whenever that is not yet true, the next step is converge, never `just gate`:

- **You committed anything after the run stopped** — a follow-up you chose to fix, a fix you made yourself, a resolved escalation. That is code no reviewer has read, so launch converge again (a fresh run, since a resume replays the old verdict) and let it gate. A gate first is paid twice: once now, and again when the review that still has to happen changes the tree.
- **The last verdict was not `READY`**, including an `ADDRESS_FIRST` whose warnings were handed back as follow-ups. A gate cannot turn that into merge-ready, only a verdict can.
- **A `gate-blocked` finish is the one case where re-gating is right**, and only while the tree is byte-identical to the one the verdict called `READY`. Clear the obstacle and gate that tree. The moment you commit on top of it, the bullet above applies instead.

**Never report a stop reason as success.** `needs-approval` after 5 cycles is not "done", and `not-converging` is not "mostly done" — each names a specific thing that did not happen, and the summary must say which.

### Watching it while it runs

There is no per-cycle report in the conversation, and there cannot be: a workflow returns exactly once, so nothing can be printed between cycles. Do not fake it by polling.

What is live instead: **`/workflows`** carries the run's own narration — triage's call, findings per cycle, how many the judge kept, what the fixer addressed and skipped, gate and verdict outcomes, and a closing line naming the stop reason. **`just board`** carries phase and cycle from the stamps. Point the user at those, which is what the launch block already does.

## After a `ready` finish, push, undraft, then update the pull request

**Push first, before touching the body.** Every fixer pushes its own commits before it hands back, so on most runs this push has nothing left to send. It is still the first action, because a fixer's push can be refused, and the run records that as `the fix commits were not pushed (<why>)` in its history rather than stopping. Nothing downstream is true until the push lands: the body you are about to write describes commits the remote does not have, and a reviewer opening the PR reads work that was already superseded. So `bash ~/.claude/scripts/push.sh --dir <worktree>` as the first action on `ready` (`--force-with-lease` if the branch was rebased mid-run), and wait for `PUSH-EXIT=0` before touching the body: `push.sh --wait --dir <worktree>` blocks on it.

**On every other finish, read the history for a `not pushed` line.** A run that stops for a question, more cycles or a failed gate has already published its fixes, unless a fixer's push was refused. Name a refusal and its reason in the report, since from outside a held fix and a missing one look the same.

Do not hold the push back to save a gate run. The push hook reuses the green artifact `just gate` just produced for this exact tree, so it costs nothing — and a branch left unpushed to save time is the state a worktree sweep, a base drift or a dead session destroys.

**Then undraft it: `gh pr ready <n>`, unconditionally, on every `ready` finish** except a review-bot run's, which leaves the draft state and the body alone. A draft says *work in progress, do not review this yet*, and the thing it was waiting on was a verdict and a green gate. `stop: 'ready'` is precisely those two, so leaving the draft up after them makes the PR advertise a state that is no longer true, and the work sits unproposed until someone happens to look. Draft is a preservation device, never a permanent posture — the run that clears it is this one, and a run that will not flip it strands finished work behind an honest-looking label.

It needs no confirmation and must not ask for one. Undrafting proposes the change for review; it does not merge it, and merging is where the user's decision actually lives. A PR that is already ready stays ready, since `gh pr ready` on a non-draft is a no-op.

Then update the body. `/pr` opens a PR whose body says it is unreviewed and whose summary it wrote from its own knowledge of what it built. When this command finishes with `stop: 'ready'`, that is stale in the one direction that matters:

1. Replace the body's `## Summary`, `**Versions:**` and `## What to test` with the verdict's `whatThisDoes`, `versions` and `whatToTest`. Those come from a cold read of the settled diff by the strongest model, so they describe what the branch actually became rather than what it set out to be. They are the same three fields `readyReport` printed into the conversation, so the PR and the report cannot disagree. When `readyReport` carries a `## Follow-ups` section, add it to the body as well, verbatim.
2. Drop the "Not yet reviewed" line and replace it with one stating the verdict, the cycles spent and the gate result.
3. Re-run the repo's PR labeller if it has one (`scripts/label-pr.sh` on Patchly) — the branch may have grown into a component it did not touch when the PR was opened.

On any other stop reason, leave the body alone, leave a draft as a draft, and report. A partial run has nothing better to say than what is already there, and a draft it did not clear is the accurate signal.

## Stop reasons

| `stop` | Means |
|---|---|
| `ready` | Verdict `READY`, gate green. The only clean finish. |
| `needs-approval` | The cycle budget ran out. Ask, then resume with `approvedCycles`. |
| `needs-input` | A decision needs the user. Ask, then resume with `decisions` and `escalations`. |
| `decision-unapplied` | You answered a question and nothing acted on it, or a fixer asked it again. **Not merge-ready**, whatever the verdict and the gate said. |
| `not-converging` | A finding, a gate failure, or a verdict blocker came back unchanged after a fix. **Do not re-run.** Something is being fixed wrongly or is genuinely contested. |
| `gate-blocked` | The verdict said `READY` but the gate could not run here, twice. Nothing is wrong with the branch that anyone has found; nothing has verified it either. |
| `base-conflict` | The base moved during the run and the branch no longer merges into it. Rebase, then start a fresh run. Not merge-ready, and not resumable. |
| `base-broken` | The base branch itself fails where this branch gates, and a claim in the repo's dev-red record covers it, made by this run's gate if nobody had. Not this branch's to fix, and nothing to ask the user. The board restarts the run, rebased, once the claim is fixed. Not merge-ready, and not resumable. |
| `bot-silent` | A review-bot run found no review to act on: the bot never started, its check ended unreviewed, the head on GitHub is not the worktree's, or a fix was not pushed. Not merge-ready. |
| `bot-held` | The review bot has not approved, and nothing it raised is left for the run to act on. Not merge-ready. |
| `fix-failed` / `gate-failed` / `verdict-failed` | An agent died. Check the worktree before anything else. A dead **gate** agent has already been retried once, so this one means it died twice. |

`not-converging` is the one to take seriously. Looping harder will not settle a fix and a rubric that disagree.

`decision-unapplied` is the one not to wave through. Everything else on the run may read clean, and that is exactly the condition it exists to catch.

## Result

Alongside the stop reason: `summaryBlock` (the finished report text, printed verbatim per the section above), `readyReport` (the `## What this does` / `## What to test` pair, non-null on a `ready` finish only, also printed verbatim), `cycles`, `budget`, a `history` line per cycle, `applied`, `skipped`, `followUps` (blockers the run chose not to fix, see "From the third cycle" in `docs/converge-design.md`), `commits`, `needsInput`, `decisionsApplied`, `decisionsUnapplied`, `pending`, the last `gate`, and the `verdict`.

The verdict also carries `whatThisDoes`, `versions` and `whatToTest`, which serve both the printed `readyReport` and the pull request body. That agent is already reading the settled diff on the strongest model, so producing the human-facing prose there removes the need for a second full review pass to generate it.
