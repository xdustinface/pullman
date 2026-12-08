# Finding Format

The output contract every review command shares. Read this alongside whichever concern-area rubrics apply.

## Severity

Four levels. The first two are **blockers** — the change should not ship until they are addressed.

| Severity | Meaning |
|---|---|
| `critical` | Real defect with consequences: data loss, security hole, protocol or consensus violation, crash on a reachable path. |
| `warning` | Behaviour is wrong or a contract is broken, but the blast radius is contained. |
| `suggestion` | Code quality, architecture, API shape, or test coverage. Ships better with it addressed, but it is not a blocker. |
| `nitpick` | Style, naming, minor cleanup. Optional and cheap. |

`blocker = severity is critical or warning`. A command that prints an "address first" list prints exactly the blockers.

**Verification status is never a finding.** "Gates were not run", "no artifact exists", "the author's green claim is unconfirmed" and "I could not verify this myself" are reported wherever the command states verification status, never as a finding and never at any severity. They do not describe a defect in the diff.

## Triage

Which bucket the fix falls into. Drives whether a fixer needs to reason or merely edit.

| Triage | Meaning |
|---|---|
| `mechanical` | Localised rote change, no judgment. Rename, missing import, move a `use` to the top, drop a numeric suffix. |
| `clear-bug` | A definite defect whose fix follows directly from the finding. |
| `judgment` | Design choice, trade-off, or an ambiguous suggestion. A human or a review pass must decide. |

When unsure between `mechanical` and `judgment`, pick `judgment`. Over-tagging costs one review pass. Under-tagging ships a bad fix.

## Record

```
SEVERITY: critical | warning | suggestion | nitpick
CATEGORY: correctness | security | conventions | api | reuse | tests | spec | commit
TRIAGE: mechanical | clear-bug | judgment
FILE: <path>:<line>
TITLE: <one line, states the defect, no rationale>
CONTEXT:
<the current source, exactly as it appears — 1-3 lines, or 5-10 for a structural finding>
RECOMMENDATION:
<the proposed change, as a snippet or a unified diff>
RATIONALE: <2-4 sentences: why it matters and what goes wrong if it stands>
---
```

`RECOMMENDATION` may be a unified diff. When it is, every line must start with exactly one of a space (context), `-` (removed), or `+` (added). Omit the section when no concrete fix can be proposed, and say so in the rationale.

Return `NO_FINDINGS` when a concern area is clean, optionally with one line on what looked sound. Silence is a valid result and padding a report with manufactured nitpicks is worse than an empty one.

## Rules for the reviewer

- **Every review runs on a clean context.** A reviewer is never told that an earlier review happened, what it found, what was fixed, or which round this is. It judges the tree as it stands, cold, as if seeing it for the first time. A reviewer that knows the code was already reviewed and cleaned up looks for confirmation instead of defects, and in a review-and-fix loop that bias compounds every round until the loop rubber-stamps its own work.

  This binds the prompt, not just the context: do not paste prior findings, do not say "this is a re-review", do not name the round. And do not treat the branch's own commit messages as evidence that something was checked. A commit saying `fix: handle the empty case` is a claim, never a verification.

  The one deliberate exception is the **final verdict**, which is told the gate result because a failed gate is a fact about the tree rather than an opinion about it. It is still not told what earlier passes found.

- **Read the source at its post-change state**, not the diff alone. A hunk that looks wrong in isolation is often correct in context.
- **Never flag pre-existing code.** Only what the diff adds or modifies is in scope. Visibility, naming and structure that the diff merely moved past are not findings.
- **Confirm before flagging a reuse or duplication finding.** Grep for the helper you believe already exists. A finding that names a symbol which is not there wastes a whole fix cycle.

- **The worktree is the boundary of what you can assert.** What is in the tree is checkable, so check it before you claim it and name what you checked ("grepped `apps/android/` for `clusterQueryCanMatch`, absent"). What is outside it you cannot see at all — whether an issue is filed, what a pull request body says, what another branch or repo contains, what CI reported — so never state one of those as fact. A reviewer once closed a cross-platform finding with "no Android issue is filed for it"; the twin had been filed twelve minutes earlier, and with the true premise there was no finding at all. Being wrong there is a matter of construction, not of care.

  Where a finding needs a fact you cannot see, do not supply it. Pitch the finding at what stands without it and cap it at `suggestion`. An automated fixer acts on blockers, and a fix driven by a premise nobody verified reads as correct forever afterwards.

- **Findings are actionable.** Every one says what to change and where. "Consider revisiting this design" is not a finding.
- Reviewers assess. They never edit files, never commit, never push.

## JSON form

Commands that emit machine-readable output use this shape. `id` is assigned by the aggregator after de-duplication, never by the reviewing agent.

```json
{
  "id": "F-001",
  "severity": "warning",
  "category": "correctness",
  "triage": "clear-bug",
  "file": "path/to/file.rs",
  "line": 42,
  "title": "Height addition can overflow",
  "context": "let height = current + offset;",
  "recommendation": "let height = current.checked_add(offset).ok_or(Error::HeightOverflow)?;",
  "rationale": "2-4 sentences."
}
```

## De-duplication and ordering

The aggregator, not the agents:

1. Merges findings sharing a `(file, line, category)`, keeping the higher severity and combining the rationales.
2. Sorts by severity, then file path, then line.
3. Assigns ids in sorted order.

Two reviewers reaching the same conclusion independently raises confidence in the finding. It never raises its severity.
