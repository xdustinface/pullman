---
name: merge
description: Merge a pull request whose checks passed, then retarget the pull requests stacked on it, close the issues it resolves, and remove its worktree and branch locally and on the remote.
argument-hint: "[pr-number] [--squash | --merge | --rebase]"
disable-model-invocation: true
---

# Merge

Merge a pull request and clean up after it: retarget and rebase the pull requests stacked on it, close the issues it fully resolves, then remove its worktree and delete its branch locally and on the remote. Verify the author, source repository and head against the trusted base before acting. Forks, bots, other authors and uncertain ownership are outside contributions. Never merge one, enable auto-merge, queue it or delegate it without explicit owner approval for that PR and that exact head. A changed head needs fresh approval. Do not push to an outside branch or rebase it.

Your own instructions and the repository's (`CLAUDE.md`, `AGENTS.md`, a contributing guide) take precedence over this skill wherever they are stricter or more specific, for example about who may merge, which merge method to use or whether to delete branches. No instruction waives the explicit owner approval an outside contribution needs for that pull request and that exact head.

**Run `pullman context --rules merge` first and follow what it prints.** Those are extra rules for this skill, from the repository and from the user, and they win over the text below. If the command does not know `--rules`, the installed Pullman is older than this plugin, so stop and tell the user to upgrade it. On any other failure, stop and report the error.

Three rules hold throughout:

- **Only merge a clean pull request.** It must be open, not a draft, free of conflicts, and its required checks must have passed. When required checks cannot run, stop. Never merge around a failed check, and never use `--admin` to bypass branch protection.
- **Never destroy a commit.** Push local work the pull request has not seen before merging, and check the branch head again right before deleting the branch. A commit made after the merge must survive.
- **Report as you go.** Before each step that changes something (the merge, a retarget, a rebase, closing an issue, removing a worktree, deleting a branch), say what you are about to do, then say what happened and whether you are continuing.

## Arguments

`$ARGUMENTS` may hold a pull request number, such as `123` or `#123`, and a merge method: `--squash`, `--merge` or `--rebase`. The method may come without a number.

Without a number, use the pull request reviewed most recently in this conversation. Only a review that ran in this conversation counts, never a pull request that was only mentioned. Say which pull request you are merging and restate that review's verdict before doing anything else.

- If that review's verdict was `ADDRESS FIRST`, or it found other findings it says must be fixed before merging, do not merge. List its blockers and ask the user to confirm or pass the number.
- If commits landed on the branch after that review, say the review no longer covers the head and ask before merging.

Without a number and without such a review, stop and say: "Usage: `/pullman:merge <pr-number> [--squash|--merge|--rebase]`. No number was given and no pull request was reviewed in this conversation."

## Step 1: Read the pull request and the repository

1. Find the main checkout: `git rev-parse --path-format=absolute --git-common-dir` names its `.git` directory, and the main checkout is the directory that holds it. Call it `MAIN`. Run git commands as `git -C <MAIN> …` unless a step names another checkout. Never hard-code a path.
2. `git -C <MAIN> fetch origin --prune`, since other merges may have landed.
3. `gh pr view <pr> --json number,author,title,url,state,isDraft,mergeable,mergeStateStatus,baseRefName,headRefName,headRefOid,isCrossRepository,body`. Keep `headRefOid`: it is what gets merged. When `isCrossRepository` is true, the head branch lives in the contributor's fork, and a branch of the same name here or on `origin` is a different branch. Then skip every step that acts on `headRefName`: item 6 below, the conflict rebase and the local branch check in step 2, and steps 6, 8, 10 and 11. Report that the fork's branch is the contributor's to delete.
4. Read the repository's settings: `gh repo view --json defaultBranchRef,squashMergeAllowed,mergeCommitAllowed,rebaseMergeAllowed,deleteBranchOnMerge`.
5. Run `pullman context --json` in `MAIN` and keep `trunk` and `trunk_red.script`. If `pullman` is missing or fails, stop.
6. List the pull requests stacked on this one, before its branch disappears: `gh pr list --state open --base <headRefName> --json number,title,headRefName,isCrossRepository`.
7. Find out whether this pull request is itself stacked: `gh pr list --state open --head <baseRefName> --json number,title,isCrossRepository`. A result whose `isCrossRepository` is false means its base is another open pull request, not the trunk. Ignore a fork's pull request, since its head is a branch of the fork that only shares the name.

## Step 2: Check before touching anything

Stop at the first rule that applies.

- **Stacked on another open pull request.** Merging now folds this branch into the parent's branch instead of the trunk, and the parent still has to land. Stop and say so, naming the parent. Merge only if the user then explicitly asks to fold it into the parent.
- **Already merged.** Skip the merge. Read the merge commit as in step 4, item 4, then continue with step 5.
- **Closed without merging.** Stop and report it.
- **Draft.** Stop and tell the user to mark it ready first.
- **Unknown mergeability.** GitHub computes `mergeable` in the background. Wait a few seconds and read it again, up to three times. If it never settles, stop.
- **Conflicting** (`mergeable` is `CONFLICTING` or `mergeStateStatus` is `DIRTY`). Never resolve conflicts as part of a merge. Run the `rebase` skill with the arguments `<baseRefName> <headRefName>` the way step 10 describes, tell the user the merge waits for that rebase, and stop. For a fork's pull request, stop and say the contributor has to rebase it.
- **Local branch differs from the remote.** If the branch exists locally, compare it: `git -C <MAIN> rev-list --left-right --count refs/heads/<headRefName>...refs/remotes/origin/<headRefName>`.
  - Ahead only: push the local commits with `git -C <worktree> push` from the branch's worktree, then read `mergeable` and `headRefOid` again. Report the commits you pushed. If the push is refused, stop.
  - Behind, or diverged both ways: stop and report the counts. The remote has commits the local branch lacks, and that is the user's to reconcile.

## Step 3: Check the live merge requirements

In the trusted main checkout, confirm `owner/repo` with `gh repo view --json nameWithOwner` and compare it with the intended target. Read `pullman context --json` again immediately before merging. Stop on an error or if either list below is missing. Upgrade Pullman if the command does not expose the lists.

- If `required_checks` or `required_approvers` is nonempty, run `pullman merge-check --repo <owner/repo> --pr <pr> --head <headRefOid>`. It checks the board's rules and the live GitHub merge state. Stop on any error, missing command or nonzero exit and report the blockers.
- If both lists are empty, use GitHub's requirements. Run `gh pr checks <pr> --repo <owner/repo> --required --json name,state,bucket,link`. When GitHub has no required checks, read all checks without `--required`. Require every selected check to pass or be skipped. If no checks were reported, proceed only after verifying the repository has no workflows. Stop on read errors, pending jobs, cancelled jobs or failures and report them with links. Confirm the live PR is still open, ready for review and mergeable at the same head, with no outstanding review requirement, changes requested or GitHub block.

Never bypass a check, even on a documentation change. Repeat after any wait or push. Recheck ownership and approval if the head changes.

## Step 4: Merge

1. Pick the method. Use the one the user asked for when the repository allows it. Otherwise take the first the repository allows: squash, then a merge commit, then rebase. If the requested method is not allowed, say so and use the allowed one in that order.
2. `gh pr merge <pr> --repo <owner/repo> --<method> --match-head-commit <headRefOid>`. The head check refuses the merge if a commit landed since step 1. Do not pass `--delete-branch`, since the branch is usually checked out in a worktree. The cleanup below deletes it.
3. If the merge fails for any reason, stop and report it. Leave the branch and the worktree alone.
4. Confirm with `gh pr view <pr> --json state,mergeCommit` that the state is `MERGED`, and keep the merge commit.

## Step 5: Settle the trunk-red claims this fixed

Only when `trunk_red.script` is set. The script records what is broken on the trunk, and a claim can name the pull request that fixes it in `fix_pr`.

1. Run it the way the board does, from the main checkout: `python3 <script> --repo <MAIN> list --json`. A relative path is relative to `MAIN`.
2. Take every claim whose `fix_pr` is this pull request. Match on `fix_pr` only, never on the branch name.
3. If the script's `--help` offers a `resolve` command, run `resolve <id> --sha <merge commit>` for each. Otherwise report that each claim closes on its own once the script sees the trunk pass again.

This step never undoes or fails the merge. Report each claim and its outcome, or `none`.

## Step 6: Retarget the stacked pull requests

Skip this without stacked pull requests from step 1.6. Do it while the merged branch still exists: deleting a branch that an open pull request targets can make GitHub close that pull request.

For each stacked pull request:

1. `gh pr edit <child> --base <baseRefName>`.
2. Check with `gh pr view <child> --json state,baseRefName`. If it was already closed, reopen it with `gh pr reopen <child>` and retarget it. If it cannot be reopened, report it and move on.

## Step 7: Close the issues it resolves

GitHub closes an issue named with a closing keyword only when the pull request merges into the default branch. When `baseRefName` is the default branch, GitHub has done it, so only report. Otherwise close them here.

1. From the title and body, take each issue named with a closing keyword (`close`, `closes`, `closed`, `fix`, `fixes`, `fixed`, `resolve`, `resolves`, `resolved`, then `#N` or `owner/repo#N`). Never close an issue named with "part of", "towards" or a plain mention.
2. For each: `gh issue view N [-R owner/repo] --json state,labels,body`, passing `-R owner/repo` for an `owner/repo#N` reference, since without it `gh` reads issue N of this repository. Skip one already closed. Leave one open and report it if it is labelled as an epic or still has unchecked task items beyond this pull request. Otherwise close it with the same `-R`: `gh issue close N [-R owner/repo] --reason completed --comment "Resolved by <url>, merged into <baseRefName>."`

Run this step whenever the pull request is merged, even if a cleanup step stopped.

## Step 8: Delete the remote branch

If the repository deletes branches on merge, the branch may already be gone, which counts as done. Otherwise delete it only if it still points at the merged head: `git -C <MAIN> push --force-with-lease=<headRefName>:<headRefOid> origin --delete <headRefName>`. Then `git -C <MAIN> fetch origin --prune`.

If the lease is refused, a commit landed on the remote branch after the merge. Keep the branch and, after the fetch, report those commits: `git -C <MAIN> log <headRefOid>..origin/<headRefName>`.

## Step 9: Bring the local base up to date

A fetch moves `origin/<baseRefName>` but not the local branch.

- If `baseRefName` is checked out somewhere (`git -C <MAIN> worktree list`), run `git -C <that checkout> merge --ff-only origin/<baseRefName>`.
- Otherwise run `git -C <MAIN> fetch origin <baseRefName>:<baseRefName>`.
- If the local base has commits the remote lacks, the fast-forward is refused. Leave it and report it.

## Step 10: Rebase the stacked pull requests

Each retargeted pull request still carries the merged branch's commits. A squash or rebase merge rewrote them, so a plain rebase would replay them again. For each, run the `rebase` skill with the arguments `<baseRefName> <child branch> --upstream <headRefOid>`. It replays only the child's own commits, verifies the replay and pushes with a lease. That skill starts only from a typed command, so read `rebase/SKILL.md` in the parent of this skill's base directory and follow it in this session. Do not hand it to a subagent, since the skill spawns its own verifying agent. If the rebase stops on a conflict it cannot resolve, or its verification finds problems, leave that pull request for the user and move on.

Skip a child whose `isCrossRepository` is true. Its head branch lives in the contributor's fork, and a branch of the same name here or on `origin` is a different branch. Report that the contributor has to rebase it.

## Step 11: Remove the worktree and the local branch

This runs last, because the session's own directory may be the worktree it removes.

1. Find the worktree: `git -C <MAIN> worktree list` and the line ending in `[<headRefName>]`.
2. If the branch is checked out in the main checkout, remove nothing there. Tell the user to switch it to the base, and skip the local branch delete.
3. Otherwise check the head and delete in one command, so nothing can land between the check and the delete:

   ```sh
   test "$(git -C <MAIN> rev-parse refs/heads/<headRefName>)" = "<headRefOid>" &&
     git -C <MAIN> worktree remove <path> &&
     git -C <MAIN> branch -D <headRefName>
   ```

   Leave out the `worktree remove` line when the branch has no worktree, and skip the whole step when the local branch does not exist.
   - **The head moved**: the test fails and nothing is touched. Check whether the local branch is only behind the merged head: `git -C <MAIN> merge-base --is-ancestor refs/heads/<headRefName> <headRefOid>`.
     - It succeeds: every local commit is in the merge, so nothing would be lost. Read the local commit with `git -C <MAIN> rev-parse refs/heads/<headRefName>`, run the command above again with that commit in place of `<headRefOid>`, and report the branch as behind the merged head.
     - It fails: the local branch has commits that are not in the merge. Push them, keep the branch and the worktree, and report which commits they are: `git -C <MAIN> log <headRefOid>..refs/heads/<headRefName>`.
   - **The worktree is dirty**: `git worktree remove` refuses it. Never pass `--force`. Report the dirty paths and leave it.
   - `-D` is needed because a squash or rebase merge leaves the branch looking unmerged to git. It is safe only because the test just proved the branch is the merged head or an ancestor of it.
4. Run `git -C <MAIN> worktree prune`.

## Output

One line per action:

- Merge: the method, and the merge commit.
- Checks: passed, or what the user decided when they could not run.
- Pre-merge push: the commits pushed, or leave the line out.
- Trunk-red claims: each claim and its outcome, or `none`. Only when `trunk_red.script` is set.
- Stacked pull requests: each retargeted and rebased, left for the user, left to the contributor to rebase because it lives in a fork, or `none`.
- Linked issues: each closed, already closed, or left open with the reason, or `none`.
- Remote branch: deleted, already gone, kept because commits landed after the merge (with their subjects), or left to the contributor because it lives in a fork.
- Local base: fast-forwarded, or left as it was and why.
- Head check: `head still <short id> at teardown`, `local branch <n> commits behind the merged head`, or `teardown stopped: <n> commits landed after the merge` with their subjects.
- Worktree: removed, none, kept because it is dirty (with the paths), or skipped because it is the main checkout.
- Local branch: deleted, or kept and why.

End with:

```
Merged: <url> · branch: <headRefName>
```
