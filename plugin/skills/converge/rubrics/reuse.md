# Reuse and Duplication

Whether the change extended what exists or rebuilt it alongside. From `rules/core-behavior.md`: before creating any new function, helper, type, or utility, search for existing code that could be extended. Adding a parameter to an existing function is almost always better than duplicating it.

## Confirm before flagging

**Grep for the symbol you believe already exists, and read it.** A reuse finding that names a helper which is not there, or which does not actually fit, costs a full fix cycle and erodes trust in the whole report. If you cannot point at the existing code by path and name, do not raise the finding.

State the target explicitly: "extend `foo::bar` at `src/foo.rs:88` instead" beats "this duplicates existing logic".

## What to look for

- **Copied logic.** A block that matches an existing function closely enough that a parameter would have unified them.
- **A parallel helper.** A new utility doing what an existing one does with a different name or a slightly different signature.
- **A re-declared type.** A new struct or enum mirroring one that exists, especially across a module or crate boundary.
- **Bypassed abstraction.** Direct work where the codebase has a seam for it: a repository, a builder, a formatter, a shared client.
- **Test helpers rebuilt.** A fixture or builder recreated when `test_utils`, or a feature-gated export from a dependency crate, already provides one. See `rubrics/tests.md`.
- **Platform duplication.** Domain logic written natively on one platform when a shared core already exposes it, or should. Name the symbol and the module it belongs in.

## API shape

The same instinct, applied to what the change exposes:

- Types exposed more widely than the change needs.
- A trait introduced for a single implementer.
- Generic parameters whose flexibility no caller uses.
- An abstraction added ahead of a second use case.

Complexity should be proportional to demonstrated benefit. One caller is not a pattern.

## What is not a finding

- Two blocks that look similar but encode genuinely different rules. Coincidental shape is not duplication, and merging them creates a helper with a boolean parameter that means two unrelated things.
- Duplication that already existed before this diff.
- A local copy that avoids a dependency the module deliberately does not take.

## Severity guidance

`suggestion` by default. Raise to `warning` when the duplicate will diverge dangerously — two copies of a validation rule, a parser, or anything encoding a protocol constraint, where fixing one and missing the other is a live bug.
