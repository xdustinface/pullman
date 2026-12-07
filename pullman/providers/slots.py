"""The build-lane pool: who holds a lane, who is queued behind it, and the log.

Files are read without the control script's lock, so the board never blocks a build.
Every parse tolerates a half-written file, and an unreadable lane shows as held, never free.
"""

from __future__ import annotations

import dataclasses
import datetime as dt
import statistics
from pathlib import Path

from ..actions.queue import reprioritize_capability
from ..config import PoolConfig
from ..lanes import HOLD_LABEL
from ..model import Slot, Waiter
from . import as_float, as_int, pid_alive, read_lines

# `slot-N`: pid, epoch, label, worktree root, branch. The last two are optional.
SLOT_FIELDS = 5
# `wait-PID`: pid, arrival epoch, label, priority, worktree root, branch, the cap
# the waiter sees, and TICKET_MARKER when the waiter re-reads its priority so it
# can be reprioritized. An optional ninth line is the epoch it ranks from.
TICKET_FIELDS = 9
TICKET_MARKER = "v=2"

# Priority is stored as a rank (2, 1, 0) or a word. Anything else reads as `unknown`.
# `dev-red` is the word a slot script wrote before the rename to trunk-red, read until publication.
PRIORITY_NAMES = {
    "2": "trunk-red",
    "1": "high",
    "0": "normal",
    "trunk-red": "trunk-red",
    "dev-red": "trunk-red",
    "high": "high",
    "normal": "normal",
}
PRIORITY_RANK = {"trunk-red": 0, "high": 1, "normal": 2}
NORMAL_RANK = PRIORITY_RANK["normal"]


class SlotPoolProvider:
    """Reads one counting-semaphore pool directory."""

    kind = "slots"

    def __init__(self, cfg: PoolConfig, *, primary: bool = True) -> None:
        self.cfg = cfg
        self.name = cfg.name
        # The control script's default pool. Another pool gets queue controls only
        # once the config says how to name it to the script.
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
        """Returns why a waiter queues while lanes are free, or None.

        A waiter whose control script computed a smaller cap cannot see the lanes
        above it. Only the cap is stated, since the ticket cannot show its cause.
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
        # Admission order is priority, then arrival, then pid. A dead waiter holds no
        # place and gets no rank. An unknown priority ranks as normal, as the script does.
        live = [w for w in found if w.alive and w.arrival is not None]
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
    """Returns which queue controls the page may offer for this pool, and why not."""
    refused = reprioritize_capability(control, pool_arg, needs_pool_arg=not primary)
    capability: dict = {"reprioritize": refused is None, "reason": refused}
    if control is not None:
        capability["path"] = str(control)
    return capability


def parse_history_line(line: str) -> dict | None:
    """Parses `2026-07-25T14:32:10 acquire pid=1 slot=2 ...` into a dict, or None.

    The log is appended without a lock, so a torn line is expected and dropped.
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
    # A label may contain spaces. It runs to the end of the line, or to a `branch=` after it.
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


TYPICAL_MIN_SAMPLES = 2

# The widest slowest-to-fastest ratio a median still summarises. A cold and a warm
# build fit inside it. A wider spread means one label covers different kinds of work.
TYPICAL_MAX_SPREAD = 4


def typical_holds(events: list[dict], sample: int) -> dict[str, dict]:
    """Returns the median and range of each label's recent holds, from `release` events.

    Failed builds count too, since the history does not record the outcome. A label
    whose spread exceeds TYPICAL_MAX_SPREAD is marked `broad`.
    """
    recent: dict[str, list[int]] = {}
    for event in events:
        if event.get("event") != "release":
            continue
        hold = event.get("hold")
        label = event.get("label")
        # `hold=?s` (no recorded start) parses as a string and is skipped.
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
    low, high = min(holds), max(holds)
    return {
        "median": round(statistics.median(holds)),
        "low": low,
        "high": high,
        "count": len(holds),
        "broad": high > low * TYPICAL_MAX_SPREAD,
    }
