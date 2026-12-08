---
description: Apply review findings in a worktree — one commit per finding, no gate, and no push unless the caller says. The loop-safe fixer.
---

# Apply

Take findings from a review and address them. One commit per finding. Then stop.

`/apply` is the loop-safe half of `/fix`. It differs in exactly two ways, and both exist so it can run repeatedly inside a review-and-fix loop without wasting work:

- **It never pushes on its own.** Pushing is the caller's decision, because only the caller knows whether the worktree is about to change under the push. `/converge` makes it: its prompt has the fixer push once, after its last commit, and block on the verdict before handing back.
- **It never runs the full gate.** The gate is meaningful once, on the final tree, after the last commit. Running it per round verifies a tree that the next round replaces, and on a repo where gate artifacts are keyed to the tree, every one of those runs is invalidated by the next commit.

Use `/fix` when you are fixing findings once and done. Use `/apply` when something downstream will push and gate.

## Argument Parsing

`$ARGUMENTS` may contain:

- `blockers` (default) → address only `critical` and `warning` findings.
- `all` → also address suggestions and nitpicks.
- A numbered subset, e.g. `1,3,4` → only those findings.
- `--cwd <path>` → the worktree to work in. When absent, resolve it as described below.
- `--json` → emit the structured result instead of the prose summary.

Findings come from the conversation context, or from a JSON array passed by the caller. If neither is present, abort with:

> No findings to apply. Run `/scan`, `/check`, `/local-review` or `/code-review` first.

## Resolve the working tree first

This is the step most often got wrong. Findings from `/check 412` target that pull request's branch, not whatever is currently checked out.

1. If the findings came from a pull request, get its branch with `gh pr view <N> --json headRefName`.
2. `git worktree list` and use an existing worktree on that branch if there is one.
3. If there is none, create one, following the convention the repo already uses (check `git worktree list` to see whether it is `.claude/worktrees/<slug>` or a sibling directory).
4. If the findings came from a local diff, the current tree is the target.

Pass the resolved path as the agent's `cwd` and use it for every absolute path. Never default to the current directory without checking.

## What to do

1. **Filter by scope**, per the argument.
2. **Print the plan**: the target worktree and why, then a numbered list of what will be addressed. Proceed without waiting unless the user objects.
3. **Spawn one agent**, `subagent_type: "general-purpose"`, `model: "opus"`. Findings from a merge-readiness review are judgment-heavy, and a sloppy fix costs more than an extra reasoning pass. Do not downgrade to Sonnet.

One agent, working sequentially. Never fan out fixers in parallel: their commits all land on the same branch, and worktree isolation would put them on branches that have to be merged back.

## The agent's brief

Address each finding in order. For each one:

- **Before editing**, re-read the cited file and its surroundings. Confirm the finding still applies, since earlier fixes in this run may have moved or already resolved it. Identify callers, tests, and sibling code that could regress.
- **Apply the minimal change.** Do not refactor beyond the finding's scope. Respect the repo's `CLAUDE.md`, its `guidelines/`, and the global `rules/`.
- **Self-review before moving on, by reading rather than by building.** Re-read the edited region against the finding. Confirm nothing now passes for the wrong reason, that no neighbouring invariant broke, and that the callers and tests you identified above still hold. For control-flow or transactional changes, trace one or two concrete inputs through the new code by hand. This costs nothing and catches most of what a compile would have told you.
- **Commit.** One commit per finding, or per group the review listed together. Allowed conventional types only. Backtick identifiers. No AI attribution.

**Skip rather than guess.** A finding whose fix is genuinely ambiguous, or which turns out not to apply, is recorded as skipped with a one-line reason. A wrong fix is worse than an unaddressed finding, because the next review round grades the wrong fix as new work.

**Never widen the branch to apply a finding.** Before your first edit, run `git -C <worktree> diff --name-only <base>...HEAD` and see which parts of the repo the branch actually changes. A fix that would create or edit a file under a sibling deliverable it does not cover — the other platform's app directory, another service, another package — is a scope decision belonging to whoever owns the branch, not a fix. **Stop and ask; do not apply it.** A finding that hands you a complete implementation for the other platform is exactly this case: being told precisely what to write is not authority to widen the branch.

This is the one skip a reviewer will not catch afterwards. Such code is usually correct in itself, so a later pass reads it and finds nothing wrong — only its placement is wrong, and nothing downstream checks placement. A run once wrote four Kotlin files into an iOS-only pull request this way, tests and all.

**Do not push. Do not run the full gate.** The caller does both.

## Build once, after the last finding

Compiling after every finding is the most expensive thing this command can do, and it buys very little. The findings all land in one tree, the caller re-verifies that tree anyway, and every intermediate build is invalidated by the next commit.

So build **once**, after the last commit: one compile plus the targeted tests covering every crate or module the batch touched. Never a workspace-wide sweep — that is the downstream gate's job, not yours. Read the output properly: a higher pass count is necessary but not sufficient.

If it fails, fix the cause, then re-run that one verification. Attribute each failure to the finding it came from, and amend that commit while the history is still local.

Two things override this, and only these two:

- A finding whose fix genuinely cannot be judged by reading — a type-level change, a macro, a generated binding, an FFI surface. Build for that item alone, then carry on.
- A batch large enough that a single failure at the end would be hard to attribute. Verify at the halfway point as well. Twice, not per finding.

## Never poll a build you started

A build you put in the background and then watch with `echo waiting`, `tail -N`, or a `sleep` loop costs a **full API round trip per poll**, each one carrying your entire context. This is not a small overhead. Measured on a real run: one fixer made 343 `echo waiting` calls and about 150 `tail` calls to show for 10 edits, spending roughly 50 million tokens on the word "waiting" — 85% of everything it did.

The sin is the **polling**, not the backgrounding. Both ways of waiting are free if you use them properly, and which one is correct depends only on how long the command can run:

- **Under the Bash timeout ceiling** (10 minutes, the tool's maximum) — run it in the foreground with an explicit `timeout` and let it block. Blocked time costs nothing at all.
- **Possibly over it** — a full gate, a cold FFI cross-build, an iOS test bundle, or anything queueing for a contended build slot — you **must** use `run_in_background`, or the command is SIGTERM'd at the ceiling and you lose the whole build. Start it, then **end your turn**. The harness re-invokes you when the command exits.

Ending your turn is the part that makes backgrounding free, and it is exactly the part the expensive run got wrong: that fixer backgrounded correctly and then refused to stop talking, spending a round trip per check on a job that would have notified it anyway.

If you catch yourself about to run a command whose only purpose is to pass time, you have got this wrong.

## Output

```
Apply — <worktree> (<branch>)
Addressed: <N>/<total>
Commits:
<git log --oneline of the new commits>
Skipped: <finding> — <reason>
```

With `--json`:

```json
{
  "worktree": "/abs/path",
  "branch": "feat/thing",
  "addressed": ["F-001", "F-003"],
  "skipped": [{ "id": "F-002", "reason": "no longer applies after F-001" }],
  "commits": ["a1b2c3d fix: guard the height addition"],
  "pushed": false,
  "gated": false
}
```

`pushed` and `gated` are always `false`. They are in the output so a caller can assert on them rather than assume.

## When not to use this

- The findings are unresolved threads on a pull request → `/fixup <PR> <reviewer>`.
- Nothing downstream will push or gate → `/fix`, which does both.
- The change set will exhaust one agent's context → split it, `/apply 1,2` then `/apply 3,4`.
