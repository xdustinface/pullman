# Conventions

Code style, comments, and prose, applied to a diff. The rules themselves live in `rules/` and are the single source of truth. This file says how to review against them.

Load the rule files when reviewing this area:

@rules/shared/rust-style.md
@rules/shared/comments-and-docs.md
@rules/core-behavior.md

## Scope, which decides most of these calls

**Only new or modified lines are in scope.** The diff is the subject, not the file. In particular:

- Flag visibility only on **items the diff introduces**. Never flag the visibility of pre-existing code, and never propose widening or narrowing something the diff merely moved.
- Flag a comment only if the diff added or changed it. Unrelated comments in a touched function stay untouched, per `rules/shared/comments-and-docs.md`.
- A pre-existing violation sitting next to the change is not a finding.

## Code style

From `rules/shared/rust-style.md`:

- **`use` inside a function, method, closure, or block.** Always a violation, no exceptions. The only scoping boundary is `mod`.
- **Inline fully-qualified path used to avoid an import.** `std::ptr::null()` where `use std::ptr;` belongs at the module top. Calling a method on an already-imported type is fine.
- **Visibility broader than necessary** on a newly introduced item. `pub` where `pub(crate)` suffices.
- **Numeric type suffixes** (`1u32`, `0usize`) where the type is clear from context.
- **`#[allow(dead_code)]`** used instead of deleting the dead code.

## Comments

From `rules/shared/comments-and-docs.md`:

- A comment describing **what** the code does rather than **why**. Well-named identifiers already say what.
- A reference to a previous implementation, a fix, or a solved problem. That belongs in the commit message.
- A reference to the current task, callers, or related flows ("used by X", "added for Y", "handles case from issue #123").
- Numbered comments, or any number absolute to something that moves, such as a line number.
- New emojis.
- Upper case used for emphasis.
- A comment that highlights the change itself ("now returns…").
- A comment block longer than three lines whose reasoning could be shorter, or that narrates history, scenarios or reasoning that belongs in the commit message.
- A comment that needs a second read: the point buried after qualifiers, chained clauses, fronted or inverted phrasing, private shorthand, or pronouns with an unclear referent. Propose the rewrite, don't just name the problem.
- A comment that is wrong about the code, including one the diff's own change made untrue.

## Prose separators

**This check applies everywhere prose is written**: doc comments, code comments, commit message bodies, PR bodies, and user-facing copy.

From `rules/core-behavior.md`: `;`, ` -- `, ` — `, and ` - ` must not be used as sentence or clause separators. Use `,`, `.`, `:`, or split the sentence.

Hyphens inside compound words (`end-to-end`, `self-contained`) and list bullets (`- item`) are fine.

This is the check most often missed, because it reads as typography rather than as a rule. It is a rule.

## Commit messages

Not covered here. See `rubrics/commits.md`.

## Severity guidance

Most findings in this area are `nitpick`. A comment that is wrong about the code is at least a `suggestion`, because it misleads the next reader. Raise other findings to `suggestion` when the violation will spread, such as a new public API with the wrong visibility, or a comment pattern being established for a new module. A conventions finding is never `critical`.
