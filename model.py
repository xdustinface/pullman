"""Records the providers emit, and the derived state the board renders.

Everything here is a frozen dataclass so a snapshot cannot be mutated after a
provider hands it over, and everything is JSON-serialisable through `jsonable`
so `--dump-state` and `/api/state` emit the same bytes.

The one rule the whole file exists to serve: an absent provider is not an empty
provider. A pool nobody configured renders as "not configured", never as "no
slots held", and a cache that could not refresh renders its last good value with
an age and the error that stopped it, never as nothing.
"""

from __future__ import annotations

import dataclasses
import math
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

# Gate verdicts, worst first. Combining a PR's required labels takes the first
# verdict in this order that any label produced, so one SKIPPED label is never
# swallowed by a VERIFIED one beside it.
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
    """Convert a record tree to JSON-native types."""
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
    """The pull request numbered `number` in a snapshot's `pulls`, or None."""
    return next((p for p in pulls if str(p.get("number")) == str(number)), None)


@dataclass(frozen=True)
class Panel:
    """One provider's contribution to the snapshot, with its own honesty flags.

    `present` false means nothing was configured to fill this panel. `ok` false
    with `present` true means the provider was configured and failed, in which
    case `data` may still hold the last good value and `stale` says so.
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

    `occupied` is whether a lane file exists, which is a different question from
    whether its holder pid could be read. A lane whose file is half-written is
    held by something the board cannot name, and must never render as free.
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
    # A lane the board took to cap this machine, rather than a build. Nothing
    # runs in one, so every judgment drawn from a holder's process tree - the
    # wedge verdict, the long-hold item, the budget bar - measures something
    # that was never going to happen.
    held: bool = False


@dataclass(frozen=True)
class Waiter:
    """One queued ticket. `rank` is the position the control script would admit."""

    pid: int
    arrival: float | None = None
    # What the control script ranks this waiter by, earlier than `arrival` when
    # its caller carried the arrival of the work it belongs to.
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
    # Why this ticket is waiting while lanes sit free, when that is the case.
    # A waiter's cap is what its own copy of the control script computed, and a
    # smaller one cannot see the lanes above it however idle they are.
    cap_note: str | None = None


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
    # `fast` or `full` for the ios and android halves (#8275), None for a label
    # that runs the same checks under either tier.
    tier: str | None = None


@dataclass(frozen=True)
class Worktree:
    path: str
    name: str
    head: str | None = None
    branch: str | None = None
    detached: bool = False
    ahead: int | None = None
    behind: int | None = None
    dirty: bool | None = None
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
    behind_trunk: int | None = None
    worktree: str | None = None
    verdict: str = "no_worktree"
    verdict_detail: str = "no local worktree, gate state unknown"
    gates: tuple[GateRun, ...] = ()
    bucket: str = "active"
    checks: str = "none"
    checks_detail: str | None = None
    # The names of the checks that failed, when `checks` is `failed`.
    checks_failing: tuple[str, ...] = ()
    # GitHub's review decision: APPROVED, CHANGES_REQUESTED, REVIEW_REQUIRED, or
    # None where the base branch asks for no review.
    review: str | None = None
    # Whether the head branch lives in a fork, where a local branch of the same
    # name is somebody else's.
    fork: bool = False
    # OPEN for everything the list endpoint returns; MERGED/CLOSED for a pull
    # that left the open set but still has live board sessions, which keeps its
    # card on the board until the user dismisses it.
    state: str = "OPEN"
    # The /pr pipeline's run artifact for this branch (providers/prruns.py),
    # when its worktree carries one. Advisory: verdicts and blocked-on-a-human
    # states, never an attestation.
    pr_run: dict | None = None
    # The newest commit on this branch, in the worktree and on the remote, each
    # `{sha, subject, ts}` where they could be described. Kept as two rather than
    # one plus a flag, because the useful reading is what each side is *at* —
    # "pushed" is the answer only when they agree, and when they do not the two
    # subjects say which way round it is.
    local_head: dict | None = None
    remote_head: dict | None = None


@dataclass(frozen=True)
class HeavyProcess:
    """One matched process tree, rolled up from its root.

    It is reported once, at that root, with its whole subtree's cost folded in.
    Reporting every process would drown the panel: one `cargo test` is hundreds
    of `rustc`, and the number that matters is how many independent builds are
    running, not how many processes they forked.

    `slotted` is whether the root's ancestry reaches a process that currently
    holds a build lane. False means this work is outside the cap entirely, which
    is the whole reason the panel exists.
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
    # What the tree is doing, not what it is: `active`, `daemon` (a build daemon
    # parked between builds) or `remnant` (idle and orphaned, or idle for long
    # enough that nobody is waiting on it). The distinction is the difference
    # between five problems and one.
    activity: str = "active"
    age_seconds: float | None = None
    worktree: str | None = None
    matched: str | None = None


@dataclass(frozen=True)
class InteractiveBuild:
    """A build a person started in an IDE, which the lane cap never sees.

    Interactive builds bypass admission by design: only the FFI subtask of a
    Studio build takes the interactive slot, so the reserved lanes read idle
    while the user's own build burns cores in a daemon. This is what the board
    puts in the reserved lane row so the human's work is visible where they
    look for it. It is not a lane holder and claims none of a lane's semantics.

    One build owns as many process trees as the IDE gave it, so `pid` is the
    busiest of them and `pids` is all of them. Everything measured is summed
    across the set: a build drawn once must account for itself once.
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
    """What a lane holder's process tree is actually doing.

    A lane can be held by a process that is alive and doing nothing: an sccache
    client blocked forever on a socket whose server died, or a `cargo` left
    sleeping with no children. `alive` cannot tell those apart from a build that
    is simply slow, and CPU can.
    """

    found: bool
    processes: int = 0
    cpu_percent: float = 0.0
    cpu_seconds: float | None = None
    # The deepest process in the tree that is doing nothing. It is the one worth
    # killing: the standing rule is to kill the wedged grandchild, never the
    # wrapper holding the lane, which would leave the lane leaked instead.
    idle_pid: int | None = None
    idle_name: str | None = None
    idle_command: str | None = None
    idle_depth: int = 0
    # Past its pool's long-hold mark with nothing in the tree running. Held here
    # rather than in a separate map so a lane's activity and the verdict drawn
    # from it can never disagree.
    wedged: bool = False
    # A compile client in the tree is waiting on an sccache server that is busy
    # compiling. Under load the server queues requests, so a client can wait
    # with nothing of its own running yet, and that is a queue, not a wedge: a
    # dead or jammed server compiles nothing for anyone.
    served: bool = False


@dataclass(frozen=True)
class Item:
    """A computed thing a human has to decide about.

    `command` is the exact shell the board would run if it ran anything. It runs
    nothing: the board's only write is reprioritize, so every other item offers
    the command to copy rather than a button that pretends.
    """

    key: str
    severity: str
    kind: str
    rank: int
    title: str
    why: str
    # An absolute epoch, never an age. The page recomputes every age from `now`
    # each second, so a payload that carried ages would differ on every request
    # and the ETag would never match.
    since: float | None = None
    meta: str | None = None
    command: str | None = None
    url: str | None = None


@dataclass(frozen=True)
class VerdictSegment:
    tone: str
    n: int | None
    label: str
    sub: str | None = None
    sub_since: float | None = None
