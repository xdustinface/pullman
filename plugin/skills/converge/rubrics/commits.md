# Commit Messages

The rules live in `rules/shared/commits.md` and `rules/commit-format.md` and are the single source of truth.

@rules/shared/commits.md
@rules/commit-format.md

Review only the commits in the range under review. Skip this area entirely when the range contains no commits.

## Checks

- **Type prefix outside the allowed set.** The set is whatever the repo's PR-title check allows. Without a check it is `build`, `chore`, `ci`, `docs`, `feat`, `fix`, `refactor`, `test`. Read `.github/workflows/pr-title.yml` before flagging `perf:` or `build:`, since some repos allow the first and reject the second.
- **AI attribution.** Any `Co-Authored-By: Claude`, "Generated with Claude Code", or similar. Never permitted.
- **Missing backticks** around identifiers: function names, type names, variables, file paths, crate names.
- **Hard-wrapped body paragraphs.** A paragraph must be one continuous line. List items may wrap under their bullet if they genuinely need it.
- **Prose separators** in the body. `;`, ` -- `, ` — `, ` - ` used as clause breaks. See `rubrics/conventions.md`.
- **A subject that does not match the diff.** The most valuable check here and the one that needs actual reading. A subject claiming a fix for a change that adds a feature, or naming a component the diff does not touch, misleads everyone who reads the history later. A subject so generic it says nothing about the change counts too.
- **A missing body on a substantial commit.** For a commit over roughly 30 changed lines, or one touching several subsystems, the body should say **why**. Where a body exists, it should give motivation, constraints, or trade-offs rather than restating the diff.
- **A branch name whose prefix is not an allowed type.** `rules/shared/commits.md` binds the branch prefix to the same set as the commit prefix (`<type>/<suffix>`). Report it, but never auto-rename: a branch rename breaks open pull requests and anything tracking the ref.

## What is not a finding

- Message brevity. Short and clear is the house style, per `rules/shared/commits.md`.
- The shape of the branch history. Commits get squashed on merge, so ordering, fixup commits, and count are not review material unless the project preserves history.
- A subject that is terse but accurate.

## Rewriting

A commit-message finding is fixed by rewriting history, which is destructive in a way an edit is not. So:

- Never rewrite a commit that is already pushed to an open pull request unless the change is explicitly requested. Add a new commit instead.
- When a rewrite is in scope, confirm each one individually before applying, then verify the final history with `git log --format='%h %s' <base>..HEAD`.

## Severity guidance

`warning` for AI attribution and for a subject that misdescribes the diff. `nitpick` for backticks, wrapping, and separators. A commit-message finding is never `critical`.
