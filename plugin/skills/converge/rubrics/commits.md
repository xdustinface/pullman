# Commit Messages

The repository's commit conventions are the rules: its contributing guide, `CLAUDE.md` or `AGENTS.md`, and any commit-lint or PR-title check under `.github/`. Read them first. A check below that depends on a convention applies only where the repository has it.

Review only the commits in the range under review. Skip this area entirely when the range contains no commits.

## Checks

- **Type prefix outside the allowed set**, in a repository that uses conventional commits. The set is whatever its PR-title or commit-lint check allows. Read that check before flagging a type, since repositories differ on types such as `perf:` and `build:`.
- **Attribution, trailers or formatting the repository forbids**, such as AI attribution, missing backticks around identifiers, or hard-wrapped body paragraphs, where its conventions say so.
- **Prose rules** the repository sets, applied to the body. See `rubrics/conventions.md`.
- **A subject that does not match the diff.** The most valuable check here and the one that needs actual reading. A subject claiming a fix for a change that adds a feature, or naming a component the diff does not touch, misleads everyone who reads the history later. A subject so generic it says nothing about the change counts too.
- **A missing body on a substantial commit.** For a commit over roughly 30 changed lines, or one touching several subsystems, the body should say **why**. Where a body exists, it should give motivation, constraints, or trade-offs rather than restating the diff.
- **A branch name whose prefix is not an allowed type**, where the repository binds the branch prefix to the commit types. Report it, but never auto-rename: a branch rename breaks open pull requests and anything tracking the ref.

## What is not a finding

- Message brevity. Short and clear is fine.
- The shape of the branch history. Commits get squashed on merge, so ordering, fixup commits, and count are not review material unless the project preserves history.
- A subject that is terse but accurate.

## Rewriting

A commit-message finding is fixed by rewriting history, which is destructive in a way an edit is not. So:

- Never rewrite a commit that is already pushed to an open pull request unless the change is explicitly requested. Add a new commit instead.
- When a rewrite is in scope, confirm each one individually before applying, then verify the final history with `git log --format='%h %s' <base>..HEAD`.

## Severity guidance

`warning` for a subject that misdescribes the diff, and for anything the repository forbids outright. `nitpick` for backticks, wrapping, and separators. A commit-message finding is never `critical`.
