"""The build-lane pool: who holds a lane, who is queued behind it, and the log.

The on-disk format is the control script's, read here without a lock. Reading
under the lock would mean the board could block a build, which is the opposite
of what a status page is for, so every parse tolerates a half-written file: a
lane whose holder line is unreadable renders as held-but-unreadable, never as
free.
"""

from __future__ import annotations

import dataclasses
import datetime as dt
import statistics
from pathlib import Path

from actions.queue import reprioritize_capability
from config import PoolConfig
from lanes import HOLD_LABEL
from model import Slot, Waiter

from . import as_float, as_int, pid_alive, read_lines

# `slot-N`: pid, epoch, label, worktree root, branch. Older scripts wrote three
# lines, so the trailing two are optional.
SLOT_FIELDS = 5
# `wait-PID`: pid, arrival epoch, label, priority, worktree root, branch, the cap
# that waiter sees, and a format marker. The marker is what tells a reprioritize
# caller the waiter re-reads its own priority instead of ranking from a value it
# captured at startup. A ninth line, when present, is the epoch the waiter ranks
# from, which only a caller carrying an earlier arrival moves off the second.
TICKET_FIELDS = 9
TICKET_MARKER = "v=2"

# The control script stores priority as a rank, not a word: 2 is dev-red, 1 is
# high, 0 is normal, and it prints the word only at its own edges. The words are
# accepted too so a pool written by some other script still reads, and anything
# else is `unknown` rather than quietly the default.
PRIORITY_NAMES = {
    "2": "dev-red",
    "1": "high",
    "0": "normal",
    "dev-red": "dev-red",
    "high": "high",
    "normal": "normal",
}
PRIORITY_RANK = {"dev-red": 0, "high": 1, "normal": 2}
NORMAL_RANK = PRIORITY_RANK["normal"]


class SlotPoolProvider:
    """Reads one counting-semaphore pool directory."""

    kind = "slots"

    def __init__(self, cfg: PoolConfig, *, primary: bool = True) -> None:
        self.cfg = cfg
        self.name = cfg.name
        # The control script's own default pool. A non-primary pool has to be
        # named to the script, and the board withholds the queue controls until
        # it has been told how.
        self.primary = primary

    # -- lanes -------------------------------------------------------------

    def _slot(self, n: int) -> Slot:
        reserved = n > (self.cfg.total - self.cfg.reserve)
        path = self.cfg.dir / f"slot-{n}"
        if not path.exists():
            return Slot(n=n, reserved=reserved)
        lines = read_lines(path, SLOT_FIELDS)
        if lines is None:
            return Slot(
                n=n, occupied=True, reserved=reserved, malformed="the lane file could not be read"
            )
        pid = as_int(lines[0])
        since = as_float(lines[1])
        malformed = None
        if pid is None:
            malformed = "the lane is held but its holder pid is unreadable"
        elif since is None:
            malformed = "the lane is held but its start time is unreadable"
        return Slot(
            n=n,
            occupied=True,
            pid=pid,
            since=since,
            label=lines[2] or None,
            worktree=lines[3] or None,
            branch=lines[4] or None,
            alive=pid_alive(pid),
            reserved=reserved,
            malformed=malformed,
            # Recognised by the label the board writes when it takes a lane,
            # which is the same string `lanes.holder` reads to decide which
            # lanes are its own to give back.
            held=(lines[2] or "").startswith(HOLD_LABEL),
        )

    # -- queue -------------------------------------------------------------

    def _waiter(self, path: Path) -> Waiter | None:
        pid = as_int(path.name.removeprefix("wait-"))
        if pid is None:
            return None
        lines = read_lines(path, TICKET_FIELDS)
        if lines is None:
            return Waiter(
                pid=pid, malformed="the ticket could not be read", alive=bool(pid_alive(pid))
            )
        notes = []
        cap = as_int(lines[6])
        arrival = as_float(lines[1])
        if arrival is None:
            notes.append("no arrival time")
        rank_arrival = as_float(lines[8])
        if rank_arrival is None:
            rank_arrival = arrival
        priority = PRIORITY_NAMES.get(lines[3], "unknown")
        if priority == "unknown":
            notes.append(f"unrecognised priority {lines[3]!r}")
        return Waiter(
            pid=pid,
            arrival=arrival,
            rank_arrival=rank_arrival,
            label=lines[2] or None,
            priority=priority,
            worktree=lines[4] or None,
            branch=lines[5] or None,
            cap=cap,
            cap_note=self._cap_note(cap),
            alive=bool(pid_alive(pid)),
            format_version=2 if lines[7] == TICKET_MARKER else 1,
            malformed=", ".join(notes) or None,
        )

    def _cap_note(self, cap: int | None) -> str | None:
        """Why a waiter sits in the queue while lanes are free, when it does.

        A ticket records the cap its own copy of the control script computed at
        startup. A worktree on an older copy computes a smaller pool and cannot
        see the lanes above it, so it queues while they sit idle, and a board
        that shows a free lane beside a waiting build without explaining it
        reads as a bug in the pool.

        The cap is stated, never its cause. An older script is the usual reason
        and the ticket cannot prove it: a deliberately lowered
        `PATCHLY_BUILD_SLOTS` in one shell looks identical from here.
        """
        usable = max(1, self.cfg.total - self.cfg.reserve)
        if cap is None or cap >= usable:
            return None
        return f"sees only {cap} of {self.cfg.total} lanes (its own cap)"

    def _waiters(self) -> list[Waiter]:
        try:
            paths = sorted(self.cfg.dir.glob("wait-*"))
        except OSError:
            return []
        found = [w for w in (self._waiter(p) for p in paths) if w is not None]
        # The control script admits by priority, then arrival, then pid. A dead
        # waiter is about to be reaped and holds no place, so it is ranked last
        # and carries no number.
        live = [w for w in found if w.alive and w.arrival is not None]
        # An unknown priority ranks as normal, which is what the control script
        # reads a non-numeric one as.
        order = sorted(
            live,
            key=lambda w: (PRIORITY_RANK.get(w.priority, NORMAL_RANK), w.rank_arrival, w.pid),
        )
        ranks = {w.pid: i + 1 for i, w in enumerate(order)}
        ranked = [dataclasses.replace(w, rank=ranks.get(w.pid)) for w in found]
        ranked.sort(key=lambda w: (w.rank is None, w.rank or 0, w.arrival or 0, w.pid))
        return ranked

    # -- history -----------------------------------------------------------

    def read_history(self, limit: int = 200) -> dict:
        path = self.cfg.dir / "history.log"
        if not path.exists():
            return {"events": [], "path": str(path), "present": False}
        try:
            with path.open("r", encoding="utf-8", errors="replace") as handle:
                tail = handle.readlines()[-limit:]
        except OSError as exc:
            raise RuntimeError(f"{path}: {exc}") from exc
        events = [e for e in (parse_history_line(line) for line in tail) if e]
        events.reverse()
        return {"events": events, "path": str(path), "present": True}

    # -- the snapshot ------------------------------------------------------

    def read(self) -> dict:
        return {
            "dir": str(self.cfg.dir),
            "exists": self.cfg.dir.is_dir(),
            "total": self.cfg.total,
            "reserve": self.cfg.reserve,
            "long_hold_seconds": self.cfg.long_hold_seconds,
            "slow_wait_seconds": self.cfg.slow_wait_seconds,
            "slots": [self._slot(n) for n in range(1, self.cfg.total + 1)],
            "waiters": self._waiters(),
            "control": control_capability(
                self.cfg.control, primary=self.primary, pool_arg=self.cfg.control_pool
            ),
        }


def control_capability(
    control: Path | None, *, primary: bool = True, pool_arg: str | None = None
) -> dict:
    """What the page should offer for this pool's queue, and why."""
    refused = reprioritize_capability(control, pool_arg, needs_pool_arg=not primary)
    capability: dict = {"reprioritize": refused is None, "reason": refused}
    if control is not None:
        capability["path"] = str(control)
    return capability


def parse_history_line(line: str) -> dict | None:
    """Parse `2026-07-25T14:32:10 acquire pid=1 slot=2 ...` into a dict.

    The log is diagnostic, appended without a lock, and trimmed under one, so a
    torn line is expected. An unparseable line is dropped rather than guessed at.
    """
    parts = line.strip().split()
    if len(parts) < 2:
        return None
    try:
        stamp = dt.datetime.strptime(parts[0], "%Y-%m-%dT%H:%M:%S")
    except ValueError:
        return None
    event: dict = {"t": stamp.timestamp(), "event": parts[1]}
    tokens = parts[2:]
    # A label is free-form and may contain spaces, so it is not a token: it runs
    # to the end of the line, or to the `branch=` the acquire line puts after it.
    label_at = next((i for i, tok in enumerate(tokens) if tok.startswith("label=")), None)
    if label_at is not None:
        tail = " ".join(tokens[label_at:])[len("label=") :]
        label, sep, branch = tail.rpartition(" branch=")
        event["label"] = (label if sep else tail) or None
        if sep:
            event["branch"] = branch or None
        tokens = tokens[:label_at]
    for token in tokens:
        key, sep, value = token.partition("=")
        if not sep:
            continue
        if key == "prio":
            event[key] = PRIORITY_NAMES.get(value, value)
            continue
        if value.endswith("s") and value[:-1].isdigit():
            event[key] = int(value[:-1])
        elif value.lstrip("-").isdigit():
            event[key] = int(value)
        else:
            event[key] = value
    return event


# A label needs at least this many recorded holds before the board will say what
# it typically takes. One sample is an anecdote, not a typical.
TYPICAL_MIN_SAMPLES = 2

# How far the slowest of a label's recent holds may sit above the fastest before
# the median stops being a point estimate at all. A cold build against a warm one
# of the same work lands inside this. Past it, the samples are better explained
# by one label covering more than one kind of work, and their middle then
# describes neither of them.
TYPICAL_MAX_SPREAD = 4

# Some recorded holds are not the label's work at all: a build that failed in
# seconds, a test selector that matched nothing. They are real holds of the lane,
# and being the shortest samples there are they pull a median down harder than
# anything else. Dropping implausibly short holds was considered and rejected:
# any floor is a guess at what a label's work costs, and it would hide the
# bucketing that produces the spread rather than fix it, which is done where the
# labels are written.


def typical_holds(events: list[dict], sample: int) -> dict[str, dict]:
    """How long each label's recent holds took, from the lane history.

    Only `release` records carry a hold. A `giveup` is a waiter that gave up
    before it ever got a lane, so it is a wait rather than a hold and is
    excluded by construction rather than by a filter that could rot.

    The control script does not record whether the build succeeded, so this is
    what a hold of that label has recently taken, failures included. That is why
    the copy says "typically" and never "expected", and why the range is
    reported alongside the median: a cold build and a warm one differ by more
    than a single number can honestly express.

    Widen that far enough and it stops being a blur around one number: it is two
    different jobs sharing one label, and their middle describes neither. So a
    label whose extremes sit more than `TYPICAL_MAX_SPREAD` apart is marked
    `broad`, and the page states its range in place of a delta from its middle.
    Declining is the honest answer in both directions, and the quiet one is what
    makes it worth doing: an over-typical claim against a blended median is a
    false alarm anyone can see through, while a genuinely stuck short job sits
    comfortably under that same median and is reported as nothing at all.
    """
    recent: dict[str, list[int]] = {}
    for event in events:
        if event.get("event") != "release":
            continue
        hold = event.get("hold")
        label = event.get("label")
        # `hold=?s` is what the control script writes when it never recorded a
        # start time, and it parses as a string rather than an int.
        if not isinstance(hold, int) or hold <= 0 or not label:
            continue
        holds = recent.setdefault(label, [])
        if len(holds) < sample:
            holds.append(hold)
    return {
        label: _typical(holds)
        for label, holds in recent.items()
        if len(holds) >= TYPICAL_MIN_SAMPLES
    }


def _typical(holds: list[int]) -> dict:
    """One label's recent holds, reduced to what the page is entitled to claim."""
    low, high = min(holds), max(holds)
    return {
        "median": round(statistics.median(holds)),
        "low": low,
        "high": high,
        "count": len(holds),
        "broad": high > low * TYPICAL_MAX_SPREAD,
    }
