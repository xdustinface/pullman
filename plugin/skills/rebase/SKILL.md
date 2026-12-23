---
name: rebase
description: Rebase a branch onto its base branch, resolve merge conflicts carefully or ask when unsure, push with a lease, and have an independent agent verify that nothing was lost.
argument-hint: "[base-branch] [feature-branch] [--upstream <commit>]"
---

# Rebase

Rebase a branch on top of a base branch, resolve the conflicts you are sure about, ask about the rest, and verify the result independently.

Your own instructions and the repository's (`CLAUDE.md`, `AGENTS.md`, a contributing guide) take precedence over this skill wherever they are stricter or more specific, for example about pushing or rewriting history.

**Run `pullman context --rules rebase` first and follow what it prints.** Those are extra rules for this skill, from the repository and from the user, and they win over the text below. Exit `127` means no Pullman is installed, so there are none. On any other failure, stop and report the error.

## Arguments

`$ARGUMENTS` may hold up to two branch names and one option:

1. **Base branch** (optional): the branch to rebase onto.
2. **Feature branch** (optional): the branch to rebase. Without it, use the branch checked out here.
3. **`--upstream <commit>`** (optional): replay only the feature branch's commits after this commit, called `UPSTREAM` below. Use it when the branch was stacked on another branch that has since been squash or rebase merged. That branch's original commits differ from what landed on the base, so a plain rebase would replay them again.

Examples:

- `/pullman:rebase main` rebases the current branch onto `main`.
- `/pullman:rebase feat/parser feat/parser-errors` rebases `feat/parser-errors` onto `feat/parser`.
- `/pullman:rebase main feat/parser-errors --upstream 1a2b3c4` moves the commits of `feat/parser-errors` after `1a2b3c4` onto `main`.

## Phase 1: Determine the branches

1. Set `FEATURE` from the second argument, or from `git rev-parse --abbrev-ref HEAD`. If `HEAD` is detached, stop and tell the user to check out the feature branch first.
2. Set `BASE` from the first argument. Without one, take the first that applies:
   - the base of the feature branch's open pull request: `gh pr view <FEATURE> --json baseRefName --jq .baseRefName`,
   - the board's trunk: `trunk` from `pullman context --json`, when the command exists and `trunk` is not null.

   If neither gives a branch, ask the user. Never guess.
3. Fetch the remote (`git fetch origin`). If `origin/<BASE>` exists, use it as `BASE` from here on, so a stale local copy of the base is never used.
4. Check that both branches exist (`git rev-parse --verify`), and the `--upstream` commit when one was given. If one does not, stop and say which.

## Phase 2: Find the checkout

The rebase runs in the checkout that already has `FEATURE` checked out. Never switch the branch of a checkout the user is working in just to run it.

Run `git worktree list`:

1. **`FEATURE` is checked out here**: set `WORKDIR` to the current directory.
2. **`FEATURE` is checked out in another worktree**: set `WORKDIR` to that worktree's path.
3. **`FEATURE` is not checked out anywhere**: create a worktree without asking. Follow the convention the existing worktrees use, sibling paths like `<repo>-<short-name>` or nested ones like `<repo>/.claude/worktrees/<short-name>`, and prefer the nested form when both exist. Derive `<short-name>` from the last segment of `FEATURE`. Run `git worktree add <path> <FEATURE>`, set `WORKDIR` to the path and `CREATED_WORKTREE` to it as well, and name the path in your next status line.

Then check the checkout:

- `git -C <WORKDIR> status --porcelain` must be empty. If it is not, stop and tell the user. Never stash or discard their work.
- If a rebase is already in progress there, stop and ask whether to continue it, abort it or do something else. Never resolve someone else's rebase on your own.

- No other run may be working on the branch. Read the board's run record, `<WORKDIR>/.pr-runs/<FEATURE with every / replaced by __>.json`, or the file of the same name in `<WORKDIR>/.converge-runs/` when only that exists. The run is still going when `stop` is null and `owner_pid` is a live process (`kill -0 <owner_pid>`). If it is, and `owner_pid` is not this session's own process (`$PPID` in a shell command), stop and ask before rebasing. A rebase under a live run rewrites the commits its agents are building on and voids what it reviewed so far. Continue only once the user stopped that run or says to go on.

Set `EARLIER_RUN` from the same record, for the report:

- `none`: there is no record.
- `ready`: `stop` is `ready`, or the run ended in its `gate` phase, which starts only after the review passed.
- `unfinished`: anything else, including a record that cannot be read. Never take a missing field as `ready`.

Run every later git command as `git -C <WORKDIR> …`.

## Phase 3: Run the rebase

Record three reference points first. They are commit ids, so they survive the rebase and any worktree removal:

- `PRE_REBASE_TIP`: `git -C <WORKDIR> rev-parse <FEATURE>`
- `OLD_MERGE_BASE`: `git -C <WORKDIR> merge-base <BASE> <FEATURE>`, or `git -C <WORKDIR> merge-base <UPSTREAM> <FEATURE>` when `--upstream` was given. The feature branch's own commits are the ones after it.
- `NEW_BASE_TIP`: `git -C <WORKDIR> rev-parse <BASE>`

Also record `OLD_REMOTE_TIP`, the commit the remote branch points at now (`git -C <WORKDIR> rev-parse origin/<FEATURE>`), if the branch has one.

If it has one, check `git -C <WORKDIR> merge-base --is-ancestor <OLD_REMOTE_TIP> <FEATURE>`. If that fails, the remote holds commits the local branch lacks, such as a fix pushed from another machine, a suggestion committed on GitHub or an "Update branch" merge. Stop and tell the user, since rebasing and pushing would drop them.

Run `git -C <WORKDIR> rebase <BASE>`, or `git -C <WORKDIR> rebase --onto <BASE> <OLD_MERGE_BASE>` when `--upstream` was given.

- **No conflicts**: go to Phase 5. A clean replay can still drop or change a hunk, so it is verified too.
- **Conflicts**: go to Phase 4.
- **Any other error**, such as unrelated histories: stop and report it. Do not improvise.

Keep `RESOLVED_FILES`, the files you resolve conflicts in. It stays empty on a clean rebase.

## Phase 4: Resolve the conflicts

1. **Understand both sides before touching a conflict.**
   - `git log --oneline <OLD_MERGE_BASE>..<PRE_REBASE_TIP>` shows what the feature branch does.
   - `git log --oneline <OLD_MERGE_BASE>..<NEW_BASE_TIP>` shows what landed on the base since the branches split.
   - For each conflicted file, read the commits on both sides that touched it, so you know what each side meant to do.
2. **Sort each conflict.**
   - **Certain**: the resolution is mechanical, such as two different imports added, a rename on one side and an unrelated edit on the other, or the same change on both sides. Apply it.
   - **Uncertain**: both sides changed the same behaviour, the intent is unclear, or the resolution needs a judgment about which behaviour wins. Stop and ask the user, with a short summary of the conflict and the candidate resolutions. Never guess.

   For every conflict, note what each side changed and whether the two changes meet at runtime. The report in Phase 6 is built from these notes.
3. Edit each certain conflict to its resolved state and `git -C <WORKDIR> add` it. Resolve them all before you continue.
4. If uncertain conflicts remain, present them and wait for the user's decision.
5. Run `git -C <WORKDIR> rebase --continue` once every conflict is resolved, and repeat this phase for each later commit that conflicts.
6. If the rebase looks wrong as a whole, for example a commit that should apply cleanly conflicts in surprising ways, or there are far more conflicts than the diff between the branches suggests, pause and discuss it with the user. Aborting is reversible. Continuing with bad resolutions is not.

### Rules

- Never use `--no-verify`, `--strategy=ours`, `--strategy=theirs` or `-X ours`/`-X theirs` unless the user asks. They silently discard one side's work.
- Never run `git rebase --skip` without asking. It drops a commit.
- Never run `git rebase --abort` without asking. The user may want to keep the progress.

## Phase 5: Push, then verify

### Push

Push the rebased branch as soon as the rebase completes, before the verification below, if the branch has a remote branch:

```sh
git -C <WORKDIR> push --force-with-lease=<FEATURE>:<OLD_REMOTE_TIP> origin <FEATURE>
```

Never use a bare `--force`. The lease refuses the push if someone else moved the remote branch since you recorded `OLD_REMOTE_TIP`. If it is refused, stop and tell the user rather than retrying without it.

Push first because an unpushed rebase is fragile. Until the push, the pull request still shows the old commits and can read as conflicting while the branch on disk merges cleanly, and a lost worktree or a stopped session loses the replay. The pre-rebase tip is recorded, so a bad replay can be fixed on top or restored with another lease.

If the branch has no remote branch, or the user or the repository says not to push without asking, do not push. Say so in the report.

### Verify independently

A rebase can lose work in ways the one who ran it is badly placed to notice: a hunk dropped during the replay, a resolution that keeps one side and quietly drops the other, a commit that became empty and vanished. So a second agent, which did not resolve anything, checks the result before anything is reported as done or removed.

Spawn one fresh general-purpose agent, never one that took part in the resolution, with the recorded values and this brief:

> You are independently verifying a rebase. You did not perform it, so do not assume it was done correctly. Your job is to find anything that was lost, dropped, reverted or wrongly resolved.
>
> `<FEATURE>` was rebased onto `<BASE>` in the checkout at `<WORKDIR>`.
> - Pre-rebase feature tip: `<PRE_REBASE_TIP>`
> - Old merge base: `<OLD_MERGE_BASE>`
> - New base tip, which is the new merge base: `<NEW_BASE_TIP>`
> - New feature tip: the current `<FEATURE>`
> - Files where conflicts were resolved: `<RESOLVED_FILES>` (empty means the rebase was clean)
>
> Run every git command as `git -C <WORKDIR> …`.
>
> 1. **Compare the patches.** Run `git range-diff <OLD_MERGE_BASE>..<PRE_REBASE_TIP> <NEW_BASE_TIP>..<FEATURE>`. It pairs each old commit with its replayed copy. On a correct rebase only context lines from the new base differ. Flag any commit whose own added or removed lines changed, any commit that became empty or was dropped, and any commit without a partner.
> 2. **Compare the net effect.** Compare `git diff <OLD_MERGE_BASE>..<PRE_REBASE_TIP>` with `git diff <NEW_BASE_TIP>..<FEATURE>`. Every difference must be explained by changes that landed on the base. A feature edit that disappeared, or a base change that was reverted, is a finding.
> 3. **Audit the resolutions.** For each file in `<RESOLVED_FILES>`, read the resolved version and both sides before the rebase (`git show <PRE_REBASE_TIP>:<file>` and `git show <NEW_BASE_TIP>:<file>`). Confirm the resolution keeps the intent of both sides. Call out any resolution that kept one side whole where both sides had changed.
> 4. **Sanity checks.** The commit count is as expected (`git log --oneline <NEW_BASE_TIP>..<FEATURE>`), there are no conflict markers left (`git grep -nE '^(<<<<<<<|=======|>>>>>>>)' <FEATURE> --`), and no rebase is half done.
>
> Start your answer with exactly `VERIFIED CLEAN` or `PROBLEMS FOUND` on the first line, then a short list of concrete findings: file, commit, and what was lost or wrongly resolved. Do not fix anything. Only report.

Act on the verdict:

- **`VERIFIED CLEAN`**: go to Phase 6.
- **`PROBLEMS FOUND`**: do not report success and do not remove anything. Show the findings to the user as the agent wrote them, say whether the rebased branch was pushed, give `PRE_REBASE_TIP` so the branch can be restored, and ask how to proceed. If a finding is about a conflict you were already unsure of, treat it as an open question for the user.

## Phase 6: Clean up and report

Once the verifier returned `VERIFIED CLEAN`, or the user accepted its findings:

1. If you created the worktree (`CREATED_WORKTREE` is set), remove it with `git worktree remove <CREATED_WORKTREE>`. The commits live on the branch, so nothing is lost. If removal fails, give the user the path.
2. Leave a worktree that existed before alone.
3. Report:

```
Rebased <FEATURE> onto <BASE>
  Replayed: N commits
  Conflicts resolved: M files (list them)
  Asked the user about: K files (if any)
  Verification: VERIFIED CLEAN | PROBLEMS FOUND, accepted by the user
  Pushed: <old tip> -> <new tip> with a lease | not pushed (reason)
  Worktree: <created and removed | kept at <path>>
  Conflict rating: <none | low | medium | high>, one line per conflicted file: what each side did and why it earned the rating
  Base overlap: <files both sides changed since the old merge base, including ones that replayed cleanly | none>
  Earlier review: <none known | still holds | needs a new review>, and why
```

Do not run the tests unless the user asks, except for the one targeted test the rating below allows.

### Conflict rating

The last three report lines appear on every run, a clean one too. They say how much the rebase could have changed what the branch does, and whether that undoes a review the branch already had. Give an honest reading of the evidence, neither reassurance nor caution for show.

Rate what the resolution did and what the two sides now do together, never the number of conflict markers. One line in a lock outweighs forty lines of imports.

| Rating | When |
|---|---|
| `none` | The replay was clean. Still list the base overlap, because a clean textual merge can combine two changes that disagree. |
| `low` | Every resolution joins both sides' lines, adds no line neither side had, and the two changes cannot affect each other at runtime: imports, separate additions to a list, comments, formatting. |
| `medium` | The resolution was mechanical, but the two changes now meet at runtime: both edited one function in different places, or the base added a case, input or caller that the feature's code or tests now also run against. |
| `high` | The resolution wrote code neither side had, kept one side's behaviour over the other's, needed the user's decision, or the verifier found anything. |

Say what the rating rests on and what was not checked. A `medium` interaction judged harmless from reading alone is labelled as reasoning, not verification. You may run the single targeted test that covers a `medium` interaction, and the line says whether it ran and what it returned.

### Does an earlier review still hold?

The branch had passed a review before this rebase when `EARLIER_RUN` is `ready`, when its pull request has an approving review, or when the user says so. Then answer from the rating:

- `none` or `low`: the review still holds. The verifier showed the branch's own patches unchanged. The tree is new, so any gate or test run recorded for the old tree must run again. Name that as the next step.
- `medium`: a new review when the interaction reaches production code. When it is confined to tests and the targeted test passed, running the tests again is enough. Say which case applied.
- `high`: a new review, always. The resolution is code no reviewer has read.

When `EARLIER_RUN` is `unfinished`, no review of the branch was completed, so the line is `needs a new review` whatever the rating, and the next step is to converge the rebased branch.

Never soften a `high` to avoid recommending a review, and never inflate a `low` to look careful. Whether to spend the review is the user's decision, and this answer exists so they make it on accurate information.
