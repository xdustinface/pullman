---
name: check
description: Review a pull request for merge readiness. Is it clean, does it reuse existing code, is it free of duplication, and does it follow the specs it relies on? Ends with a verdict line the Pullman board reads.
argument-hint: "<pr-number>"
---

# Check

Review a pull request before it merges, with four questions: is the diff clean, does it reuse what exists, does it duplicate anything, and does it follow the specs it relies on. The review reads code. It never builds, tests or runs a gate on its own.

Your own instructions and the repository's (`CLAUDE.md`, `AGENTS.md`, a contributing guide) take precedence over this skill wherever they are stricter or more specific, for example about pushing or what a review must cover.

**Run `pullman context --rules check` first and follow what it prints.** Those are extra rules for this skill, from the repository and from the user, and they win over the text below. Exit `127` means no Pullman is installed, so there are none. On any other failure, stop and report the error.

## Arguments

`$ARGUMENTS` holds a pull request number, such as `123` or `#123`. Strip a leading `#`. Without a number, stop and say: "Usage: `/pullman:check <pr-number>`".

## Read, never build

This review never compiles, runs tests or runs a gate unless the user asks for it. That holds even when the change touches an app, when the pull request's own test evidence is missing, and when a build would make the verdict feel safer. A build can take a shared machine slot and many minutes, and the user asked for a review. Whether that cost is worth paying is their decision.

What to do instead:

1. **Read the verification evidence without running anything.** The pull request's own testing notes, its CI checks (`gh pr checks <pr>`) and any gate record already on disk are all fair to read.
2. **State the verification status in one line** under the verdict, as a `**Verification:**` line. Say exactly what is backed by evidence and what is not, for example `**Verification:** not run by this review. CI passed on the head commit.` or `**Verification:** not run by this review, and CI has not run, so the "tests pass" claim in the description is unconfirmed.` Never present the author's claim as if you confirmed it.
3. **The verdict grades the code, never the verification.** It rests on what the diff does. `READY TO MERGE` is allowed with no build and no test evidence at all, as long as the `**Verification:**` line says so. Missing verification is never a blocker and never appears in the list of things to address. Never state or imply that something was verified when it was not.

If the user's request itself asks for a build ("check 123 and run the tests"), that is the approval: run it, and skip the closing question.

## Step 1: Push work the pull request has not seen

The pull request shows only what was pushed. If the branch's worktree holds commits the remote lacks, the review would grade a stale diff.

1. Read the pull request: `gh pr view <pr> --json number,title,url,author,isCrossRepository,headRefName,baseRefName,isDraft,mergeable,mergeStateStatus`. Keep `isDraft` for the end. The pull request is **outside** when `isCrossRepository` is true, or when its author is not the user you are signed in as (`gh api user --jq .login`). Never push to an outside pull request's branch or rebase it. For one, skip the rest of this step.
2. Find the branch's worktree (`git worktree list`), run `git fetch origin`, then compare: `git -C <worktree> rev-list --left-right --count origin/<headRefName>...HEAD`. The right number counts commits that exist only locally.
3. If it is `0`, go to step 2.
4. Otherwise read those commits first: `git log --oneline`, `git show --stat` and the diff.
   - **They belong to the pull request**: they continue its stated purpose, the worktree is clean, and the messages follow the repository's conventions. Push them with `git -C <worktree> push` and carry on. Say in the output how many you pushed.
   - **Anything about them is questionable**: unrelated to the pull request, scratch or debugging work, secrets or large binaries, a revert of reviewed work, or commits that look half done. Do not push. Stop and show the user the commits and what worries you. If only some are questionable, raise the whole set.
5. Never push uncommitted changes. If `git status --porcelain` is not empty, say so and let the user decide.
6. If the user or the repository says not to push without asking, report the unpushed commits and stop instead.

## Step 2: Check for conflicts

A review of a conflicting branch is wasted, because the diff changes once it is rebased.

1. Read `mergeable` from step 1 again after any push. GitHub computes it in the background, so `UNKNOWN` means wait a few seconds and ask again, up to three times.
2. If it is `CONFLICTING`, or `mergeStateStatus` is `DIRTY`, do not review it as it is.
   - **An outside pull request**: say that the branch conflicts with `<baseRefName>` and that its author has to rebase it, then stop.
   - **Any other**: say that the branch conflicts and that you rebase it first. Run the `/pullman:rebase` skill in this session with the arguments `<baseRefName> <headRefName>`. It resolves conflicts carefully, asks when it is unsure, and has an independent agent verify the result. Do not hand it to a subagent, since it starts its own verifying agent.
3. Go on to the review only when that skill reported `VERIFIED CLEAN`, pushed the branch, and `mergeable` now reads `MERGEABLE`. If it stopped, found problems or did not push, show the user what it reported and stop. Reviewing the old diff would be wasted.

## Step 3: Review

Read the diff (`gh pr diff <pr>`), the files it touches and enough of the code around them to judge it. Answer these questions.

1. **Merge readiness.** Is it ready to merge now, or is there something to address first? A blocker is something wrong in the diff. Whether a build, tests or a gate ran is never a blocker.
2. **Cleanliness.** Dead code, leftover debugging, half-finished work, stale comments, or noise that should not ship.
3. **Reuse.** Does the pull request use the existing code, types, helpers and test utilities where it could? Name each missed opportunity by file and symbol.
4. **Duplication.** Did it copy logic that should have extended an existing function instead? Name both copies.
5. **Spec adherence.** Does the change follow the specs it relies on: the documents the pull request or the surrounding code links to, and the repository's own docs (`README`, `docs/`, `AGENTS.md`, a contributing guide)? When the repository ships one product on several platforms, say in one line whether a fix made on one platform is needed on the others too, and whether it was made or filed there.
6. **What this does.** In a few sentences a non-specialist can follow: what was wrong or missing, what the pull request changes, and what that gives the user. Describe what the code does, even where the description says otherwise. Name every version the pull request bumps or pins, such as a schema, file format, API or dependency version, with the old and new value and what it means for existing users. If it bumps nothing, say so in one line.
7. **What to test.** A manual testing guide drawn from the diff: setup, `do X, expect Y` steps for each visible change, changed behaviour that should not be mistaken for a regression, edge cases, and anything deliberately left unfinished. If nothing is visible to a user, say so and name the checks to run instead.

## Output

Print the review in this order.

```
PR #<number>: <title>

**Verdict:** READY TO MERGE
**Verification:** <what was and was not verified, and by what>
```

or, when something must change first:

```
PR #<number>: <title>

**Verdict:** ADDRESS FIRST: <one-line reason>
**Verification:** <what was and was not verified, and by what>
```

The Pullman board reads the verdict from the screen, so print the verdict line exactly as shown: `**Verdict:**`, then the words in upper case. Never print the verdict words in upper case anywhere else in the review, and always print the `**Verification:**` line.

If step 1 pushed anything, say so in one line under the `**Verification:**` line, for example `Pushed 2 commits the pull request had not seen. The review covers them.` If step 2 rebased the branch, add a line with the conflict rating from that report, for example `Rebased onto main first, conflict rating low. The review covers the rebased branch.`

Then the findings, under these headings:

```
## Cleanliness
## Reuse
## Duplication
## Spec adherence
```

Each finding says exactly what to change and where, and starts with `[blocker]` or `[optional]`. Every blocker is a change to the diff. Number the findings across all headings, so `/pullman:fix 1,3` can pick them, and `/pullman:fix` alone takes the blockers.

Then:

```
## What this does

<two to five plain sentences>

**Versions:** <each `<thing>: <old> -> <new>` and what it means, or "nothing bumped">

## What to test

**Setup:** <preconditions, omitted if none>

- <do X> -> <expect Y>

**Behaviour changes:** <omitted if none>

**Edge cases:** <omitted if none>

**Not yet wired:** <omitted if none>
```

End with a footer line:

```
PR: <url> · branch: <headRefName>
```

## After the output

### Mark a draft ready on `READY TO MERGE`

If the verdict is `READY TO MERGE` and the pull request is a draft, run `gh pr ready <pr>` and print `Marked PR #<number> ready for review.` Never do this on `ADDRESS FIRST`, and never turn a pull request back into a draft. If `gh pr ready` fails, say so in one line and carry on.

### Offer a run on `READY TO MERGE` only

On `ADDRESS FIRST`, stop after the output. The fixes will change the tree, so a run now would be wasted.

On `READY TO MERGE`, ask one question with the question tool: whether to run the project's checks now. Take the command from `gate.run` in `pullman context --json` when it is set. Otherwise name the test command the repository documents, and say that no gate is configured for the board. Say what the run costs, and always offer "No, done" as the default. Run only what the user picks, report the result, and update the verification line. If they decline, run nothing and do not ask again.
