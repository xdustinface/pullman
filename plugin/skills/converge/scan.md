---
description: Blocker-first structured review of a diff — the cheap, loop-safe reviewer. No explainer, no test guide, no builds.
---

# Scan

Review a diff against the shared rubrics and emit structured findings. Nothing else.

`/scan` is the loop-safe half of `/check`. It answers "what is wrong with this diff" and stops there. It never generates the plain-English summary or the manual-testing guide that `/check` produces, because in a review-and-fix loop those are regenerated and discarded every round. It never asks the user anything, never edits, never commits, never pushes.

Standalone, it is the fast pre-check to run before you spend a full `/check`.

## Rubrics

@rubrics/finding-format.md
@rubrics/model-tiers.md
@rubrics/correctness.md
@rubrics/conventions.md
@rubrics/reuse.md
@rubrics/tests.md
@rubrics/spec.md
@rubrics/commits.md

These are the whole rubric. Do not add checks that are not in them, and do not restate them in agent prompts — point each agent at the files it needs by absolute path (`/Users/kevin/GIT/claude/rubrics/<file>`) and let it read them.

## Argument Parsing

`$ARGUMENTS` may contain:

- No args (default) → the current branch's `HEAD` against the auto-detected base.
- `--vs <ref>` → against `<ref>`.
- `--staged` → staged changes against `HEAD`.
- `--working-tree` → working tree against `HEAD`.
- A bare number (e.g. `412`) → that pull request's diff, fetched with `gh pr diff`.
- `--blockers` → report only `critical` and `warning`. This is what a loop passes.
- `--json` → emit the JSON array from `rubrics/finding-format.md` and nothing else.
- `--cwd <path>` → the worktree to read source files from. Defaults to the current directory.

Base auto-detection takes the first that resolves: `origin/dev`, `origin/develop`, the newest `origin/v*-dev`, `origin/main`, `origin/master`. If none resolve, fail and ask for `--vs <ref>`.

## Never build

`/scan` never compiles, never runs tests, never runs a gate. Not `just gate`, not `just precommit`, not `cargo`, not `gradlew`, not any test script. Reading a recorded gate artifact under `.gate-runs/` is reading and is fine. Re-running the gate is not.

The verdict grades the code and nothing else. Whether anything was verified is not a finding at any severity, per `rubrics/finding-format.md`.

## Phase 1: Resolve the diff

1. `git fetch origin`, quietly and best-effort. If offline, proceed on cached refs and say so in one line.
2. Resolve the range from the flags and gather `git diff <range>`, `git diff --name-only <range>`, `git diff --shortstat <range>`, and (for a branch range) `git log <base>..HEAD --oneline`.
3. If the diff is empty, print one line and exit without spawning anything.

## Phase 2: Pick the agent count

Tag each changed file: `logic`, `api`, `test`, `config`, or `mechanical` (formatting, renames, import order only).

| Diff | Agents |
|---|---|
| Under 50 lines and 3 files or fewer, or entirely mechanical | 1, running every area in sequence |
| Two of {logic, api, test} present | 2 |
| Logic plus api plus test | 3 |

Skip an area with nothing to review. A diff with no test changes and no new testable behaviour does not get a test reviewer. A range with no commits does not get the commits area.

Print the choice and the reason on one line before spawning:

```
Scan: 3 agents — 11 files, 287 lines (logic + api + test)
```

## Phase 3: Review

Spawn the agents with `subagent_type: "Explore"`. Pick each one's model from `rubrics/model-tiers.md`, and pass it explicitly — never leave it to inherit.

**When one agent covers several areas** (the 1-agent and 2-agent modes above), it takes the strongest model any of its areas calls for. An agent covering `correctness` runs on Opus even when it also carries `conventions`. Erring upward here is cheap. Erring downward loses findings permanently.

**`correctness` is paired** per the tier file: two independent agents, one Opus and one Sonnet, neither seeing the other's output. Merge by the de-duplication key from `rubrics/finding-format.md`. A finding both raised is recorded as confirmed by both and is not sent for further scrutiny. A finding one raised is treated normally. Agreement raises confidence, never severity.

In the 1-agent mode (a tiny or entirely mechanical diff), skip the pairing. There is nothing there for a second opinion to disagree about.

Each agent receives:

- The absolute paths of the rubric files for its areas, with an instruction to read them first.
- The diff, or its slice of the diff when the diff exceeds ~2000 lines.
- The changed-file list with tags.
- The working tree path to read post-change source from.
- The commit list, when the commits area is active.

The repo's `CLAUDE.md` is already in an agent's context. Do not paste it into the prompt.

Agents return records in the format from `rubrics/finding-format.md`. They assess only.

## Phase 4: Aggregate

De-duplicate, sort, and assign ids exactly as `rubrics/finding-format.md` specifies. Two agents finding the same thing raises confidence, never severity.

## Phase 5: Output

Markdown by default, grouped by severity, blockers first:

```
Scan: <branch> vs <base> — <N> findings (<B> blockers)

## Blockers
### F-001 — <title>
- `path/to/file.rs:42` · correctness · clear-bug

**Current**
<snippet>

**Fix**
<snippet>

**Why** <2-4 sentences>

## Suggestions
## Nitpicks
```

With zero findings, print one line:

```
Scan: clean — 0 findings (<base>...HEAD, <files> files, <lines> lines)
```

With `--json`, emit the array and nothing else. No prose, no fences.

## Rules

- Read-only. Never edits, never commits, never pushes, never invokes another slash command.
- Never asks the user anything. It must be safe to run unattended inside a workflow.
- Conventions come from `rubrics/` plus the repo's `CLAUDE.md`. Do not invent checks.
- Over ~5000 lines of diff, say the scan may be incomplete and suggest `/split`.
