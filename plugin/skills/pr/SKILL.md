---
name: pr
description: Take a request to an open pull request. Plan it, ask only when the plan carries a real decision, build it in its own worktree, push, open the pull request and hand it to the Pullman board to converge. Reviews, builds and gates nothing itself.
argument-hint: "[--base <branch>] [--branch <name>] [--draft] <what the pull request should do>"
---

# Open a pull request

Take a request through to an open pull request: plan it, build it on its own branch, push, open the pull request, and hand it to the Pullman board for review. Then stop. A plan that carries a real decision is put to the user first. A plan that carries none is posted and started at once. Step 5 tells the two apart.

Your own instructions and the repository's (`CLAUDE.md`, `AGENTS.md`, rule files, a contributing guide) take precedence over this skill wherever they are stricter or more specific. For example, use a push wrapper or a labelling script the repository requires, and run a planning interview your instructions ask for. The one exception is a general instruction to check in before starting work: Step 5 replaces it, so it does not make every plan wait.

**Run `pullman context --rules pr` first and follow what it prints.** Those are extra rules for this skill, from the repository and from the user, and they win over the text below. Exit `127` means no Pullman is installed, so there are none. On any other failure, stop and report the error.

**This skill reviews nothing itself.** Making a change and reviewing it are separate jobs. Once the pull request exists, this skill asks the board to start a converge on it, exactly as the card's Converge button does. That converge is a separate session doing the review, and this run ends at the open pull request.

## Arguments

`$ARGUMENTS` holds the task description, plus optionally:

- `--base <branch>`: the branch to start from and to open the pull request against.
- `--branch <name>`: the exact branch name, instead of one derived from the task.
- `--draft`: open the pull request as a draft.

If `$ARGUMENTS` holds no task, ask what the pull request should do before going on.

**A request that is only a question gets an answer, not a pull request.** When the user asks how something works, why it behaves as it does or what you would recommend, and asks for no change, read what you need and answer. Create no branch, no worktree and no pull request, and stamp nothing. When the answer points to a change worth making, say so and offer it. When a request holds both a question and a change, answer the question and carry on with the change.

## Keep the board informed

Record each phase, which the board shows on the card:

```sh
pullman stamp --root <worktree> --phase <phase> --pid <pid>
```

Leave `--root` out while there is no worktree yet. The stamp then reaches the task card this session runs on, and does nothing outside a board session.

| When | `--phase` |
|---|---|
| The run starts, and again once the worktree exists | `planning` |
| The plan is posted and you are waiting for the user | `awaiting-approval` |
| Implementation starts | `implementing` |
| Pushing and opening the pull request | `pushing` |
| Finished, whatever the outcome | `done`, with `--stop <reason>` |

**Always pass `--pid` with the process that lives as long as this session.** Its death is how the board tells a run that died from one that finished. In Claude Code, that is `$PPID` in a shell command the session runs.

Stamp `awaiting-approval` only when you have actually stopped to wait. A run that judged its plan free of decisions and went straight to work was never waiting, and the stamp would show the card as blocked on the user while the branch is being written.

Any answer from the user ends that wait on the board. When you have replied to it and still wait, such as after a question about the plan, stamp `awaiting-approval` again.

Below, "stamp `done --stop <reason>`" means `--phase done --stop <reason>`. The stop reasons this skill uses are `pr-opened`, `ready-to-push`, `nothing-committed` and `needs-input`. If `pullman` is not on `PATH` or the stamp fails, say so once and carry on. Bookkeeping never stops the run.

## Step 1: Name the branch and its base

Stamp `planning` first, without `--root`.

1. **Base.** Take the first that applies:
   - `--base`,
   - a base branch your or the repository's instructions name for new work,
   - `trunk` from `pullman context --json`, when the command works and `trunk` is not null,
   - the remote's default branch: `gh repo view --json defaultBranchRef --jq .defaultBranchRef.name`.

   Call it `BASE`.
2. **Branch.** Use `--branch` when given. Otherwise classify the task with a conventional-commit type, the ones the repository's pull-request title check allows when it has one, else one of `feat`, `fix`, `refactor`, `test`, `docs`, `ci`, `build` and `chore`. Add a short kebab-case suffix of three to five words from the task, as in `fix/header-sync-race`. Call it `BRANCH`.
3. Run `git fetch origin`.

## Step 2: Look for related work

Before planning, search for work that already covers this request:

- open pull requests: `gh pr list --state open --search "<keywords>"`,
- open issues: `gh issue list --state open --search "<keywords>"`.

If an open pull request already does this work, stop and reconcile with the user rather than opening a competing one. Note every issue this work resolves or belongs to, for the pull request body.

If a pull request or issue lists the work as pending, search for where it was taken up before building it: pull requests stacked on that branch (`gh pr list --state open --base <branch>`) and open pull requests by keyword. An outstanding item has one home.

## Step 3: Create the worktree

The work happens on its own branch in its own worktree, so the checkout the user works in is never touched.

1. Pick the path the way the existing worktrees in `git worktree list` are laid out, sibling paths like `<repo>-<suffix>` or nested ones like `<repo>/.claude/worktrees/<suffix>`. With none to follow, use `<repo>/.claude/worktrees/<suffix>`, where `<suffix>` is the part of `BRANCH` after the `/`.
2. Run `git worktree add <path> -b <BRANCH> origin/<BASE>`.
3. Run every later command in that worktree.
4. Stamp `planning` again, with `--root`.

The worktree comes before the plan so that the run record exists from the start. The board shows it on the pull request's card once the pull request exists. Before that, a session started from a task card shows it there. If the user stops the run before anything is committed, remove the worktree again.

## Step 4: Plan

Read the code the change touches before deciding anything. Look for code to reuse or extend before planning anything new, and for the existing tests the change should extend.

Write the plan under this header:

```
Branch: <BRANCH> (based on origin/<BASE>)
Task: <the task>
Complexity: <small | medium | large>
```

Then these sections:

- **Implementation plan**: the files and the changes, in order.
- **Testing strategy**: which tests are added or extended, and what they check.
- **Risks and open questions**.
- **Assumptions**: every call you made yourself instead of asking.

If the plan holds several distinct decisions, touches separate parts that could break independently, or would be easier to review as separate pull requests, say so and recommend splitting it. That is always a question for the user, under Step 5.

## Step 5: Ask, or state and start

Asking for approval earns its waiting time when the plan carries a decision the user would have made differently. It is pure waste when the plan carries no decision at all: a bug with one root cause, a fix a sibling component already shipped, a gap an existing rule already dictates the shape of. Most requests are the second kind.

A general instruction to check in before starting work is the default this step replaces: running this skill is the user's choice to be asked only when the plan carries a decision. An instruction that names this skill, or that says a kind of work always needs approval, still wins.

### Ask when any one of these is true

- **More than one materially different implementation is defensible, and the choice changes what the user sees or how the thing behaves.** Two ways to write one behaviour is not a decision. Two behaviours is.
- **It is new user-facing design with no source of truth yet**: a screen, a significant control, a flow, an empty or locked state, a distinct visual treatment. When your or the repository's instructions set out how design is decided, follow them. Bringing a shipped screen to another platform is not new design.
- **It touches a decision already recorded as settled**, or delivering it would mean reopening one.
- **It moves a version axis or persisted state**: a schema migration, a storage or file format, an entitlement or pricing rule, a published format, a pinned toolchain.
- **Step 4 recommended splitting the work.**
- **You had to guess what the request meant.** Ambiguity in the request is the cheapest thing to settle up front and the most expensive to get wrong.
- **The work is hard to reverse**: a deletion, a broad rewrite, anything outward-facing.

When it is genuinely borderline, ask. The question costs one message. The wrong branch costs the whole run.

To ask, post the plan with the questions, each with your recommendation, stamp `awaiting-approval` and wait. Update the plan with the answers before starting.

### Otherwise: state it and start

Do not ask and do not wait. Post the plan in full, header, implementation plan, testing strategy, risks and assumptions, and end it with this line:

```
No open decisions in this plan, so I am starting now rather than waiting. Say stop if that is wrong.
```

Then start. Stamp `implementing` and never `awaiting-approval`. The user reads the plan in their own time and can interrupt at any point. That is the safety this path rests on, not a blocking question.

**Every judgment call you made instead of asking is recorded as an assumption**, in the posted plan, and again in the pull request body under "What to test". A run that decided for itself owes the user the list of what it decided.

### A decision that turns up during implementation is still a stop

Ask, even though you started without asking. Starting was a claim that the plan carried no decision. Finding one means the claim was wrong, and the honest move is to say so rather than quietly pick one and carry on. Stamp `awaiting-approval`, because now you really are waiting.

## Step 6: Implement

Carry out the plan in the worktree, following the repository's conventions:

- Write the tests early, and extend existing tests before adding new ones.
- Keep the change minimal and focused on the task.
- Commit after each significant step, with conventional-commit messages.
- Find the root cause of a bug. No temporary fixes.

**Keep checks cheap.** A single-module type check, one targeted test and a formatter the hooks only check are fine. Building the application, running a simulator or emulator, a whole-tree linter or the full test suite are not: they belong to the converge this run hands over, which runs the project's gate at its end. A gate run here is thrown away as soon as the converge commits its first fix, so it only ever pays off on a branch where nothing was wrong.

A check that was started and did not finish, because it was stopped, refused or timed out, says nothing about the branch. Never report it as a pass. Say in the pull request body that it did not complete.

## Step 7: Push and open the pull request

Two things stop the run before any push:

1. **Nothing was committed.** There is no branch to open a pull request from. Stamp `done --stop nothing-committed`, remove the worktree if this run created it and it holds nothing, and report what happened.
2. **The commits carry something that must not be pushed**: a secret, a credential, a large binary, a vendored dependency the change did not call for. Stamp `done --stop needs-input`, name the commit and the file, and let the user decide. A push is hard to take back.

A dirty working tree is not a stop. Push the commits that exist, open the pull request, and say in its body what is left uncommitted in the worktree.

**Never hold finished work back.** An unpushed branch in a local worktree is easily lost. A pushed one is visible and safe.

1. If your or the repository's instructions say not to push without asking, stamp `done --stop ready-to-push`, report the branch as ready to push and stop here. Otherwise stamp `pushing`.
2. **Push**: `git -C <worktree> push -u origin <BRANCH>`. The repository's pre-push hooks run on the push. Never skip them with `--no-verify`. If a hook fails, fix the cause, commit and push again. A push refused because the remote already has a branch of that name means that branch belongs to other work: stamp `done --stop needs-input`, name the branch and stop. Never force it.
3. **Open the pull request** with `gh pr create --base <BASE> --head <BRANCH>`, as a draft only when `--draft` was given or work the body names is still outstanding. Its title is a conventional-commit title matching the branch type, at most 72 characters. The body:

   ```markdown
   ## Summary
   <2 to 5 sentences a non-specialist could follow: what was wrong or missing,
   what this changes, what it gets the user. Ground it in the diff.>

   **Versions:** <anything bumped, pinned or moved, as `<thing>: <old> to <new>`,
   with what it means for existing installs, or "nothing bumped">

   ## What to test
   <preconditions, then "do X, expect Y", then behaviour changes, edge cases,
   the assumptions from the plan, and anything deliberately left as a placeholder>

   <Closes #<n> for every issue this fully resolves, one per line. Part of #<n>
   for an epic or a related issue it does not resolve. Leave the line out only
   when the work has no issue.>

   ---
   Not yet reviewed when opened.
   ```

   Write it yourself. You just built the change, so you know what it does. Add any section the repository's guide or pull request template asks for, such as a changelog entry.

   **The `Closes` line does real work.** An issue closes on a merged pull request only through the written keyword, never because the pull request happens to fix it. A pull request that resolves an issue without naming it leaves the issue open after the work shipped, and the same work gets picked up again. Prefer the keyword over a bare `#<n>`, which is only a mention.

   **Check the base against the default branch.** GitHub closes an issue only on a merge into the repository's default branch, so on any other base the keyword records the intent but closes nothing. Read the default branch with `gh repo view --json defaultBranchRef --jq .defaultBranchRef.name`, not from a local `refs/remotes/origin/HEAD`, which can be stale. When `BASE` is not the default branch, say in the body that the issues need closing by hand after the merge.

4. Stamp `done --stop pr-opened`.

## Step 8: Hand the pull request to the board

```sh
pullman request converge --pr <number> --root <worktree>
```

This makes the same request the board's Converge button makes, so the converge runs as a board session on the card, where it can be watched, resumed and answered. Never start a converge any other way from here. One running loose in this session holds no board session, so the card shows nothing and nobody can answer its questions.

The command decides, and says why:

- `0`: the converge started.
- `3`: skipped on purpose. A draft, a pull request stacked on another open one, and a diff that is documentation only, only moves files or is very small are left for the user to review themselves. Pass `--force` only when the user asked for it.
- `4`: no board runs for this repository.
- `1`: refused, with the reason.

Report what it decided in every case. Only `1` is a failure, and it does not undo the pull request.

## Step 9: Report

Report the pull request as a link, the worktree path, and whether a converge was started or skipped and why. Leave the worktree in place, since the converge works in it.

## Ready, not draft, and neither reviewed nor gated

The pull request opens ready for review unless `--draft` was given or work is still outstanding. Having no review verdict and no gate yet is not a reason to open it as a draft. A draft means work is still outstanding, and a draft is also skipped by the converge handover, since reviewing a branch its author is still changing reviews a moving tree.

## What this never does

- **No review in this run.** The converge handed to the board is a separate session doing a separate job.
- **No gate and no application build.** Step 6 draws the line.
- **Never merges.** An open pull request is something to review.
- **Never asks for permission to go on**, except when no task is given, when Step 2 finds an open pull request already doing the work, through Step 5, at the two stops in Step 7, at a push refused by an existing remote branch and at its `ready-to-push` stop.
