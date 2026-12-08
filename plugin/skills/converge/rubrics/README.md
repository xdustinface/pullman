# Rubrics

Shared review checklists. One concern area per file, loaded on demand by whichever review command needs it.

## How these differ from `rules/`

`rules/` is what Claude must do. Six of those files are `@`-imported by `CLAUDE.md` into every session, and the project conventions in `rules/shared/` load as user rules unless a repo excludes them. Both are binding.

`rubrics/` is what a **reviewer** looks for in a diff. Nothing here is auto-imported. A command pulls in only the areas it covers, and an agent inside a workflow reads the file itself, because a workflow script has no filesystem access and cannot paste the content into a prompt.

Rubrics never restate `rules/`. Where a check is just "the rule, applied to a diff", the rubric points at the rule file and adds only the reviewing-specific notes (what to grep before flagging, what is out of scope, what counts as pre-existing).

## Files

| File | Covers |
|---|---|
| `finding-format.md` | The output contract every reviewer emits. Read this one always. |
| `model-tiers.md` | Which model reviews which area, the correctness pairing, the refuter rule. Policy rather than checks, so a reviewer reads it and agents do not. |
| `correctness.md` | Bugs, security, behaviour regressions |
| `conventions.md` | Code style, comments, prose, applied to a diff |
| `reuse.md` | Duplication and missed reuse |
| `tests.md` | Coverage and test quality |
| `spec.md` | Spec adherence and the version-bump sweep |
| `commits.md` | Commit message hygiene |

## Loading them

In a command, pull the areas that command covers:

```
@rubrics/finding-format.md
@rubrics/correctness.md
@rubrics/conventions.md
```

In an agent prompt (including inside a workflow script), name the absolute paths and tell the agent to read them first:

```
Read /Users/kevin/GIT/claude/rubrics/finding-format.md and
/Users/kevin/GIT/claude/rubrics/correctness.md before you start.
Apply them to the diff below.
```

## Adding a check

Add it to the one rubric file that owns the concern. Do not copy it into a command. A check that lives in two places drifts, which is exactly what these files exist to stop.
