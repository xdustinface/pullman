# Conventions

Code style, comments, and prose, applied to a diff. The repository's own conventions are the rules: read its `CLAUDE.md`, `AGENTS.md`, contributing guide and the style guides they name before reviewing this area, and cite the rule a finding breaks by file. The defaults below apply only where the repository says nothing, and never against what it says.

## Scope, which decides most of these calls

**Only new or modified lines are in scope.** The diff is the subject, not the file. In particular:

- Flag visibility only on **items the diff introduces**. Never flag the visibility of pre-existing code, and never propose widening or narrowing something the diff merely moved.
- Flag a comment only if the diff added or changed it. Unrelated comments in a touched function stay untouched.
- A pre-existing violation sitting next to the change is not a finding.

## Code style

Whatever the repository's style guide and linter config say. Beyond them:

- **Visibility broader than necessary** on a newly introduced item, such as `pub` where `pub(crate)` suffices, or an export nothing imports.
- **A suppression instead of a fix**, such as `#[allow(dead_code)]`, `# noqa` or `// eslint-disable` used to keep dead or broken code, without a reason next to it.
- **A local style the surrounding code does not use**, such as a different error-handling or naming pattern in the same module.

## Comments

Defaults, where the repository's guide does not say otherwise:

- A comment describing **what** the code does rather than **why**. Well-named identifiers already say what.
- A reference to a previous implementation, a fix, or a solved problem. That belongs in the commit message.
- A reference to the current task, callers, or related flows ("used by X", "added for Y", "handles case from issue #123").
- Any number absolute to something that moves, such as a line number.
- A comment that highlights the change itself ("now returns…").
- A comment block longer than three lines whose reasoning could be shorter, or that narrates history, scenarios or reasoning that belongs in the commit message.
- A comment that needs a second read: the point buried after qualifiers, chained clauses, fronted or inverted phrasing, private shorthand, or pronouns with an unclear referent. Propose the rewrite, don't just name the problem.
- A comment that is wrong about the code, including one the diff's own change made untrue.

## Prose rules

Where the repository sets rules for prose (doc comments, commit bodies, PR bodies, user-facing copy), such as punctuation, tone or spelling, apply them to the prose the diff adds. They are the checks most often missed, because they read as typography rather than as rules.

## Commit messages

Not covered here. See `rubrics/commits.md`.

## Severity guidance

Most findings in this area are `nitpick`. A comment that is wrong about the code is at least a `suggestion`, because it misleads the next reader. Raise other findings to `suggestion` when the violation will spread, such as a new public API with the wrong visibility, or a comment pattern being established for a new module. A conventions finding is never `critical`.
