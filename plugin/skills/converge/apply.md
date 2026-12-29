# Applying findings

The brief every fixer in a converge run follows. A fixer takes the findings its prompt hands it, addresses them in the worktree its prompt names, one commit per shared cause, and stops.

It differs from `/pullman:fix` in exactly two ways, and both exist so it can run repeatedly inside a review-and-fix loop without wasting work:

- **It never pushes on its own.** Pushing is the caller's decision, because only the caller knows whether the worktree is about to change under the push. The converge loop makes it: its prompt has the fixer push once, after its last commit, and wait for that push before handing back.
- **It never runs the full gate.** The gate is meaningful once, on the final tree, after the last commit. Running it per round verifies a tree that the next round replaces, and on a repo where gate artifacts are keyed to the tree, every one of those runs is invalidated by the next commit.

One fixer works at a time. Fixers never run in parallel: their commits all land on the same branch.

## Before the first edit

Read the entire branch diff against the base, including tests. Check the original objective,
callers and constraints. For each cause, verify that a change is warranted. Compare a local
repair with changing the underlying design, reusing a safe fallback or removing the failure
path. Choose the smallest maintainable solution that preserves the contract. You may replace
earlier fixes in a new commit. Keep unrelated improvements out of the batch.

## For each finding

Trace the failing input through the branch before adding a new path. Group findings that share
a cause, retaining a result for each. Remove only workarounds the replacement makes redundant.
Keep distinct safety checks and regression cases. Run focused tests for any behaviour whose
previous implementation you remove. Ask before changing scope or product behaviour.

Address each finding in order. For each one:

- **Before editing**, re-read the cited file and its surroundings. Confirm the finding still applies, since earlier fixes in this run may have moved or already resolved it. Identify callers, tests, and sibling code that could regress.
- **Find the rule behind the example.** Use the code, tests and documented contract to establish which inputs should pass and which should fail. Trace another input or caller that can reach the same failure and a nearby valid case that must keep working. For example, if a filter misses one spelling, check how the affected paths normalise input before adding another spelling to a list.
- **Implement the chosen design.** Cover the reported case, a related variant and the valid case in focused regression tests where practical. Read those tests against the change during self-review. Stay within the finding and the branch's scope. If the intended boundary requires a product decision, ask through `needsInput`. Respect the repository's `CLAUDE.md`, `AGENTS.md` and contributing guide.
- **Self-review before moving on, by reading rather than by building.** Re-read the edited region against the finding. Confirm nothing now passes for the wrong reason, that no neighbouring invariant broke, and that the callers and tests you identified above still hold. For control-flow or transactional changes, trace one or two concrete inputs through the new code by hand. This costs nothing and catches most of what a compile would have told you.
- **Commit.** One commit per shared cause, following the repository's commit conventions.

**Skip rather than guess.** A finding whose fix is genuinely ambiguous, or which turns out not to apply, is recorded as skipped with a one-line reason. A wrong fix is worse than an unaddressed finding, because the next review round grades the wrong fix as new work.

**Never widen the branch to apply a finding.** Before your first edit, run `git -C <worktree> diff --name-only <base>...HEAD` and see which parts of the repo the branch actually changes. A fix that would create or edit a file under a sibling deliverable it does not cover — the other platform's app directory, another service, another package — is a scope decision belonging to whoever owns the branch, not a fix. **Stop and ask; do not apply it.** A finding that hands you a complete implementation for the other platform is exactly this case: being told precisely what to write is not authority to widen the branch.

This is the one skip a reviewer will not catch afterwards. Such code is usually correct in itself, so a later pass reads it and finds nothing wrong — only its placement is wrong, and nothing downstream checks placement.

**Do not push. Do not run the full gate.** The caller does both.

## Build once, after the last finding

Compiling after every finding is the most expensive thing this command can do, and it buys very little. The findings all land in one tree, the caller re-verifies that tree anyway, and every intermediate build is invalidated by the next commit.

So build **once**, after the last commit: one compile plus the focused regression checks the prompt allows. Never a workspace-wide sweep — that is the downstream gate's job, not yours. Read the output properly: a higher pass count is necessary but not sufficient.

If it fails, fix the cause, then re-run that one verification. Attribute each failure to the finding it came from, and amend that commit while the history is still local.

Two things override this, and only these two:

- A finding whose fix genuinely cannot be judged by reading — a type-level change, a macro, a generated binding, an FFI surface. Build for that item alone, then carry on.
- A batch large enough that a single failure at the end would be hard to attribute. Verify at the halfway point as well. Twice, not per finding.

## Never poll a build you started

A build you put in the background and then watch with `echo waiting`, `tail -N`, or a `sleep` loop costs a **full API round trip per poll**, each one carrying your entire context.

The sin is the **polling**, not the backgrounding. Both ways of waiting are free if you use them properly, and which one is correct depends only on how long the command can run:

- **Under the Bash timeout ceiling** (10 minutes, the tool's maximum) — run it in the foreground with an explicit `timeout` and let it block. Blocked time costs nothing at all.
- **Possibly over it**, such as a full gate, a cold cross-build, a device test bundle, or anything queueing for a contended build slot: you **must** use `run_in_background`, or the command is SIGTERM'd at the ceiling and you lose the whole build. Then wait for it exactly as your prompt says, within the same turn, through the wait script it names. A fixer inside a workflow is never re-invoked once its turn ends.

If you catch yourself about to run a command whose only purpose is to pass time, you have got this wrong.

## Report

Report each item once. For `addressed` and `skipped[].title`, copy the item's full title verbatim, together with its location or thread identifier when it has one, so the board can match the result to the finding. Give each skip a one-line reason. List each commit once, in the order of the items it fixes. In `evidence`, name the symbol, trigger, remedy and test for each shared cause. Report the files you touched.
