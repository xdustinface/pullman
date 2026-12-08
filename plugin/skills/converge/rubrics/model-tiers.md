# Model Tiers for Review

Which model reviews which concern area, and the rule for anyone judging another agent's finding. Stated once here so it cannot drift across the commands that spawn reviewers.

## By concern area

Model strength pays where the check needs a model to *reason about the code*. It buys nothing where the check is pattern-matching against a written list.

| Area | Model | Why |
|---|---|---|
| `correctness` | **opus** | Races, invariants, reachability, behaviour regressions. Finding these means holding the control flow in mind, not scanning for a shape. |
| `spec` | **opus** | Cross-referencing an implementation against a spec, a DIP, or a locked decision, and the compatibility reasoning in the version sweep. |
| `reuse` | **opus** | Deciding whether two blocks encode the same rule or merely look alike. The cheap version of this check produces confident nonsense. |
| `conventions` | sonnet | A written checklist applied to added lines. Opus adds nothing and costs several times more. |
| `tests` | sonnet | Mostly presence-checking against a list. The one judgment call (would this test fail if the covered line were deleted) is within Sonnet's range. |
| `commits` | sonnet | Pattern-matching a message, plus one diff comparison. |

## The same question tiers a whole-diff review

The table above splits by area because different areas ask different things of a model. A review that carries **every** area in one agent cannot split that way, so it asks the same question about the **diff**: does judging this change mean reasoning about how the code behaves, or checking added lines against a written list?

- **Reasoning** — control flow and error paths, concurrency and ordering, arithmetic and bounds, state machines and protocol rules, an FFI or schema or wire-format boundary, persistence, a dependency pin, new public API, anything security-sensitive. Review it on **Opus**.
- **Checklist** — added logging and diagnostics nothing reads back, copy and accessibility labels beside code, moved code behind an unchanged signature, config and CI, tests and fixtures, a field or call site following a pattern already in the file. Review it on **Sonnet**.

**This is a separate axis from how many readers the change needs, and the two must not be collapsed.** A change is often worth a second independent reader while needing nothing a stronger model provides — that is most ordinary code review. Collapsing them leaves no rung for it, so every real code change takes the Opus shape by default: measured over 350 `converge` runs, the single-axis version picked the cheap rung 5 times.

**Reader count is a third axis, and it is the one that is not about the code's shape.** Both questions above judge what the diff *looks like*, and the constructs they key on — control flow, loops, early returns — appear in essentially every diff, a test helper included. Whether a second independent reader is worth its cost turns instead on what a defect could **reach** if every reader missed it. Code that runs on a device, writes data a later read depends on, decides an entitlement, or is published to users earns the second reader. Tests and fixtures, build files and CI, developer tooling, pipeline code whose output is verified before it publishes, and prose do not: something downstream catches the defect first, and being wrong costs a re-run rather than a shipped bug.

**Reducing to one reader gives up the second MODEL, never the second read.** The judge stays, on the run's own strength, so no finder ever grades its own work. And the reduction is never a default: measured over 606 paired runs, **27.5% of every finding that survived the judge was raised by the weaker finder alone**, upheld at close to the stronger one's rate, so an unclear call always buys the pair.

`converge`'s triage agent answers all three questions and is the reference implementation.

## Pair the highest-value area

`correctness` runs **twice, on both models, independently**. Neither sees the other's output.

This is the one place where paying twice is worth it. The two models fail differently, so agreement is real evidence and disagreement is information:

- **Both found it** — high confidence. Record it, note that both found it, and let it skip straight past refutation.
- **One found it** — normal confidence. Send it to refutation like any other finding.
- **Neither found it** — nothing to report, which is the honest answer.

Merge the two sets by the finding fingerprint. A finding both models raised is not more severe, it is more certain. Never promote severity on agreement.

No other area is paired. Pairing `conventions` would buy two identical checklist scans.

## The refuter rule

A finding is often judged by a second agent that tries to refute it. Two rules bind that agent:

**1. A refuter is never weaker than the finder.** Judging whether a subtle defect is real is harder than spotting it. A Sonnet refuter dismissing an Opus finding is a silent false negative, and it is invisible: the finding simply never appears in the report. Match the finder's model, or exceed it — which for a whole-diff review means the judge takes the review's own strength, never a fixed tier.

**A judge over a single finder must not be told two readers agreed.** The agreement signal is real evidence only when two models reached a defect independently, so a prompt that claims it where one reader ran invents corroboration for findings that have none.

**2. Uncertainty resolves by severity, not by a fixed default.** The cost of being wrong is not symmetric.

| Finding severity | Refuter is uncertain → |
|---|---|
| `critical`, `warning` | **Uphold it** (`refuted: false`) and say what could not be determined. A wrongly killed defect ships. A wrongly kept one costs one fix attempt. |
| `suggestion`, `nitpick` | **Refute it** (`refuted: true`). These are cheap to miss and expensive to chase. |

A refuter that is *certain* refutes at any severity. This rule governs doubt, not judgment.

## Everything downstream of finding

| Role | Model | Why |
|---|---|---|
| Fixing | **opus** | A sloppy fix costs more than the reasoning pass that would have prevented it, and the next review round grades the wrong fix as fresh work. |
| Final verdict | **opus**, high effort | The last chance to catch what every earlier pass missed. |
| Running a gate and reporting the result | sonnet | Running a command and reading its output. |
| Aggregating, de-duplicating, sorting | no agent | Plain code. Never spend a model on arithmetic. |

## Cost

Tiering does not change how many agents run. It changes what they cost. Pairing `correctness` adds exactly one agent per review round.

Expect the finding stage to cost several times a Sonnet-only sweep. That is the trade being made deliberately: the finding stage is the only one where a miss is permanent, because every later stage can only act on what was found.
