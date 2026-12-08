# Rubrics

Review checklists for the converge loop. One concern area per file, read on demand by the agents that review that area.

## How these differ from the repository's own rules

The repository under review owns its conventions: its `CLAUDE.md`, `AGENTS.md`, contributing guide, style guides and linter config. Those are binding.

A rubric is what a **reviewer** looks for in a diff. An agent inside the converge workflow reads the file itself, because a workflow script has no filesystem access and cannot paste the content into a prompt.

Where a check is just "the repository's rule, applied to a diff", the rubric says to read the rule there and adds only the reviewing-specific notes (what to grep before flagging, what is out of scope, what counts as pre-existing). Its own defaults apply only where the repository says nothing.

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

An agent prompt names the absolute paths and tells the agent to read them first:

```
Read <plugin>/skills/converge/rubrics/finding-format.md and
<plugin>/skills/converge/rubrics/correctness.md before you start.
Apply them to the diff below.
```

## Adding a check

Add it to the one rubric file that owns the concern. Do not copy it into a prompt. A check that lives in two places drifts, which is exactly what these files exist to stop.
