"""Frozen, JSON-serialisable records the providers emit and the board renders.

An absent provider is never an empty one: an unconfigured pool renders as "not
configured", and a failed refresh keeps its last good value with its age and error.
"""

from __future__ import annotations

import dataclasses
import math
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

# Gate verdicts, worst first. Combining labels takes the worst verdict, so one
# skipped label is never hidden by a verified one beside it.
VERDICT_ORDER = (
    "mutated",
    "failed",
    "stale",
    "blocked",
    "superseded",
    "no_worktree",
    "unverified",
    "skipped",
    "verified",
)


def jsonable(value: Any) -> Any:
    """Converts a record tree to JSON-native types."""
    if dataclasses.is_dataclass(value) and not isinstance(value, type):
        return {f.name: jsonable(getattr(value, f.name)) for f in dataclasses.fields(value)}
    if isinstance(value, dict):
        return {str(k): jsonable(v) for k, v in value.items()}
    if isinstance(value, (list, tuple, set)):
        return [jsonable(v) for v in value]
    if isinstance(value, Path):
        return str(value)
    if isinstance(value, float) and (math.isnan(value) or math.isinf(value)):
        return None
    return value


def find_pull(pulls: list[dict], number: str) -> dict | None:
    """Returns the pull request numbered `number` in `pulls`, or None."""
    return next((p for p in pulls if str(p.get("number")) == str(number)), None)


@dataclass(frozen=True)
class Panel:
    """One provider's panel. `present` false means unconfigured; `ok` false means failed.

    A failed panel's `data` may still hold its last good value, flagged `stale`.
    """

    name: str
    title: str
    present: bool
    ok: bool = True
    ts: float | None = None
    stale: bool = False
    error: str | None = None
    reason: str | None = None
    ttl: float | None = None
    data: Any = None


@dataclass(frozen=True)
class Slot:
    """One build lane.

    `occupied` is whether a lane file exists, even when its holder pid is unreadable:
    a half-written lane file must never render as free.
    """

    n: int
    occupied: bool = False
    pid: int | None = None
    since: float | None = None
    label: str | None = None
    worktree: str | None = None
    branch: str | None = None
    alive: bool | None = None
    reserved: bool = False
    malformed: str | None = None
    # A lane the board holds to lower the machine's cap. Nothing runs in it, so no
    # process-tree judgment (wedge, long hold, budget) applies.
    held: bool = False


@dataclass(frozen=True)
class Waiter:
    """One queued ticket. `rank` is its admission position in the control script."""

    pid: int
    arrival: float | None = None
    # Earlier than `arrival` when the caller carried over its parent work's arrival.
    rank_arrival: float | None = None
    label: str | None = None
    priority: str = "unknown"
    worktree: str | None = None
    branch: str | None = None
    cap: int | None = None
    alive: bool = True
    format_version: int = 1
    rank: int | None = None
    malformed: str | None = None
    # Why this ticket waits while lanes sit free. Each waiter computes its own cap,
    # and a smaller cap cannot use the lanes above it.
    cap_note: str | None = None
    # When the waiter gives up, for a queue whose tickets carry a wait limit.
    deadline: float | None = None


@dataclass(frozen=True)
class Lease:
    """One pool lease. `extra` carries the pool's own trailing fields verbatim."""

    key: str
    owner: int | None = None
    since: float | None = None
    alive: bool | None = None
    extra: dict[str, str] = field(default_factory=dict)
    malformed: str | None = None


@dataclass(frozen=True)
class GateRun:
    """One `.gate-runs/<tree>-<label>.json` artifact, plus what it means here."""

    label: str
    verdict: str
    detail: str
    tree_hash: str | None = None
    post_run_tree_hash: str | None = None
    head_sha: str | None = None
    end_ts: str | None = None
    exit_code: int | None = None
    skipped: bool = False
    skipped_hooks: tuple[str, ...] = ()
    behind_commits: int | None = None
    # `fast` or `full`, or None for a label that runs the same checks in either tier.
    tier: str | None = None
    # The detail of a newer `blocked` or `superseded` run that left this result standing.
    since: str | None = None


@dataclass(frozen=True)
class Worktree:
    path: str
    name: str
    head: str | None = None
    branch: str | None = None
    detached: bool = False
    ahead: int | None = None
    behind: int | None = None
    # `dirty` is about the files git tracks only.
    dirty: bool | None = None
    untracked: bool | None = None
    tree_hash: str | None = None
    gates: tuple[GateRun, ...] = ()
    verdict: str = "unverified"
    verdict_detail: str = "no gate artifact recorded"


@dataclass(frozen=True)
class PullRequest:
    number: int
    title: str
    branch: str
    base: str | None
    url: str
    draft: bool = False
    author: str | None = None
    created_at: str | None = None
    updated_at: str | None = None
    created_ts: float | None = None
    updated_ts: float | None = None
    additions: int = 0
    deletions: int = 0
    labels: tuple[str, ...] = ()
    mergeable: str = "UNKNOWN"
    merge_state: str | None = None
    head_sha: str | None = None
    base_sha: str | None = None
    behind_trunk: int | None = None
    worktree: str | None = None
    verdict: str = "no_worktree"
    verdict_detail: str = "no local worktree, gate state unknown"
    gates: tuple[GateRun, ...] = ()
    bucket: str = "active"
    # Why the pull request is outside the merge queue, or None when it can be merged.
    hold: str | None = None
    # The operator's choice to hand it to the coordinator or take it back, or None for neither.
    handed: bool | None = None
    # Whether it fixes a broken trunk and its own session still looks after it.
    repair: bool = False
    checks: str = "none"
    checks_detail: str | None = None
    # The names of the checks that failed, when `checks` is `failed`.
    checks_failing: tuple[str, ...] = ()
    # Every check on the head commit, each `{name, workflow, state, started, completed, url}`.
    check_list: tuple[dict, ...] = ()
    # The complete display list when the verdict filters out reported jobs.
    display_checks: tuple[dict, ...] | None = None
    # Older persisted PR summaries omitted both fields.
    checks_known: bool = True
    labels_known: bool = True
    # The state of each check a `[[github.steps]]` step reads, by check name, as `check_list`
    # words it. Read before any check is held out of the verdict, so a step can show that one too.
    step_checks: dict[str, str] | None = None
    # The names of the steps that wait on the author.
    waiting_steps: tuple[str, ...] = ()
    # APPROVED, CHANGES_REQUESTED, REVIEW_REQUIRED, or None when no review is required.
    review: str | None = None
    missing_approvers: tuple[str, ...] = ()
    approvals_error: str | None = None
    # Whether the `[github.review_bot]` check passed on `head_sha`, which is the bot's approval.
    bot_approved: bool = False
    # Whether CI passed, leaving out the checks Converge's CI gate leaves out as well.
    ci_passed: bool = False
    merge_blockers: tuple[str, ...] = ()
    # A fork's head branch is not the local branch of the same name.
    fork: bool = False
    # MERGED or CLOSED keeps a pull with live board sessions on the board until
    # the user dismisses it.
    state: str = "OPEN"
    # The branch's pipeline run artifact. Advisory only, never an attestation.
    pr_run: dict | None = None
    # The newest commit locally and on the remote, each `{sha, subject, ts}`. Two
    # subjects show which side is ahead when they differ.
    local_head: dict | None = None
    remote_head: dict | None = None


@dataclass(frozen=True)
class HeavyProcess:
    """One matched process tree, reported once at its root with its subtree's cost.

    `slotted` is whether the root descends from a build lane holder. False means the
    work runs outside the cap.
    """

    pid: int
    ppid: int
    name: str
    command: str
    cpu: float
    rss_mb: float
    own_cpu: float
    processes: int = 1
    slotted: bool = False
    slot: int | None = None
    # `active`, `serving` (a daemon doing an admitted build's work), `daemon`
    # (parked between builds) or `remnant` (idle and orphaned, or idle too long).
    activity: str = "active"
    age_seconds: float | None = None
    worktree: str | None = None
    matched: str | None = None


@dataclass(frozen=True)
class InteractiveBuild:
    """A build started in an IDE, outside the lane cap, shown in the reserved lane row.

    It is not a lane holder. `pid` is its busiest process tree, `pids` all of them,
    and every measurement is summed across `pids`.
    """

    kind: str
    label: str
    pid: int
    cpu: float
    rss_mb: float
    processes: int = 1
    command: str = ""
    pids: tuple[int, ...] = ()


@dataclass(frozen=True)
class LaneActivity:
    """What a lane holder's process tree is doing. CPU tells a stuck holder from a slow one."""

    found: bool
    processes: int = 0
    cpu_percent: float = 0.0
    cpu_seconds: float | None = None
    # The deepest idle process: the one to kill. Killing the wrapper that holds
    # the lane would leak the lane.
    idle_pid: int | None = None
    idle_name: str | None = None
    idle_command: str | None = None
    idle_depth: int = 0
    wedged: bool = False
    # A compile client waits on a busy sccache server. That is a queue, not a
    # wedge: a dead server compiles nothing for anyone.
    served: bool = False
