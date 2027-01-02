---
name: fix
description: Address the findings of a code review from earlier in this conversation. One agent fixes them one at a time in the right worktree, checks each fix, commits it and pushes.
argument-hint: "[all | 1,3,4]"
disable-model-invocation: true
---

# Fix

Take the findings of the most recent code review in this conversation and have one agent address them in the working tree they apply to. The findings come from the conversation, not from GitHub.

Your own instructions and the repository's (`CLAUDE.md`, `AGENTS.md`, a contributing guide) take precedence over this skill wherever they are stricter or more specific, for example about pushing, commit messages or which checks to run.

**Run `pullman context --rules fix` first and follow what it prints.** Those are extra rules for this skill, from the repository and from the user, and they win over the text below. Exit `127` means no Pullman is installed, but the repository or the user can still have such rules. Look for `fix.md` in `.pullman/rules/` of the main checkout and anywhere under `~/.config/pullman/rules/`. If one exists, stop and say that Pullman is needed to apply it, with the install hint the command printed. If none exists, carry on. If the command does not know `--rules`, the installed Pullman is older than this plugin, so stop and tell the user to upgrade it. On any other failure, stop and report the error.

## Arguments

`$ARGUMENTS` is optional:

- nothing: address only the blocking findings, the ones the review says must be fixed before merging,
- `all`: address the non-blocking findings too,
- a list of numbers such as `1,3,4`: address only those findings.

If the conversation holds no review findings, stop and say:

> No review findings in this conversation. Run a review first, then run `/pullman:fix` again.

## Steps

### 1. Collect the findings

Find the most recent review output in the conversation. For each finding, take the file, the lines, the problem and the fix the review prescribes. Keep the review's own grouping and numbering.

### 2. Find the working tree

The findings apply to the branch the review read, which is not always the one checked out here.

- If the review read a pull request, the findings apply to that pull request's branch: `gh pr view <number> --json headRefName --jq .headRefName`.
- Run `git worktree list`. If a worktree has that branch checked out, use it.
- If none does, create one with `git worktree add <path> <branch>`. Follow the convention the existing worktrees use, sibling paths like `<repo>-<short-name>` or nested ones like `<repo>/.claude/worktrees/<short-name>`.
- If the review read the local diff, the current working tree is the target.

Never default to the current directory without checking, and never leave it to the user to notice a mismatch.

### 3. Read the board's gate

Run `pullman context --json` in the target worktree. It prints what the project's Pullman config says. Read `gate.run`, the command the board runs as this project's full check, and keep it as `GATE`.

- `gate.run` is a command: that is the project's full gate.
- `gate.run` is null: no gate is configured. Say so in the report, and that only the targeted checks ran.
- `pullman` is not on `PATH`, or the command fails: the config could not be read. Say that in the report with the error, rather than claiming no gate exists, and that only the targeted checks ran.

In both cases there is no gate to run. Do not invent one from the files in the repo.

### 4. Choose the findings

Filter by the argument from above. Then print the target worktree, why it is the target (for example "the review read pull request 132, whose branch `feat/parser` is checked out at `<path>`"), and a numbered list of the findings to address. Continue without waiting unless the user objects.

### 5. Hand the work to one agent

Spawn one general-purpose agent, on the most capable model available. Its working directory is the worktree from step 2: every command and every file path it uses points there. Its brief:

- **Follow the extra rules**: what `pullman context --rules fix` printed, word for word. Leave this item out when there are none.
- **Address the findings one at a time**, in the order given.
- **Before each edit**, read the cited file and the code around it again. Confirm the finding still applies, because the code may have moved since the review. Find the callers, tests and neighbouring code the change could break.
- **Make the smallest change** that fixes the finding. Do not refactor beyond it. Follow the repository's own conventions.
- **Check each fix before moving on.**
  - Read the edited code again and confirm it matches the prescribed fix.
  - Build what changed and run only the tests for the affected module. Read the output: a higher pass count is not enough. Confirm no test passes for the wrong reason and no neighbouring invariant broke.
  - For a change to control flow or to anything transactional, trace one or two concrete inputs through the new code.
  - If a check fails, fix it in the same step. Never start the next finding while one is half done.
- **Commit each finding on its own**, or a group the review listed together. Use the repository's commit conventions.
- **Run the full gate at most once, at the end, and only if nothing later runs it.**
  - If a pre-push hook runs the same checks as `GATE`, the push is the gate. Do not run it first as well.
  - If a later step will run the gate anyway, such as a review loop or the board's own gate run, leave it to that step.
  - Otherwise, when `GATE` is set, run it once in the worktree after the last commit, in a bash login shell as the board does: `/bin/bash -lc 'cd "$1" && eval "$2"' gate <worktree> <GATE>`, passing the worktree and the command as arguments so a quote in either is never parsed as shell. Fix anything it finds in a follow-up commit.
  - When `GATE` is not set, run only the targeted checks, and report why: no gate is configured, or the config could not be read.
- **Push after the last commit** with `git push`, so CI picks the fixes up. Stop at the last commit instead if the branch has no remote branch, or if the user or the repository says not to push without asking.

### 6. Report

When the agent returns, show:

```
Fix summary
Worktree: <path> (<branch>)
Findings addressed: <N> of <total>
Commits:
<git log --oneline of the new commits>
Pushed: <yes, to <remote>/<branch> | no, and why>
Gate: <ran `<GATE>`: passed or failed | left to <the push hook or the later step> | no gate is configured | config not read: <error>>
Skipped: <findings the agent did not apply, each with a one-line reason>
```

## When not to use it

- The findings are comments on a GitHub pull request, not in this conversation. Bring them into the conversation first, or reply to them on GitHub.
- No review has run yet. Run one first.
- There are so many findings that one agent would run out of context. Split them: `/pullman:fix 1,2`, then `/pullman:fix 3,4`.
