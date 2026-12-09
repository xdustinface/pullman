"""Device-pool leases: one `lease-<key>` file per lease, its line layout set by config.

The owner pid is the line the `pid` field names, wherever it sits. Its liveness decides whether a
lease is held or leaked. A lease with no readable `pid` is reported as malformed.

A pool with a `queue_dir` also lists who waits for a lease: one `wait-<pid>` or `urgent-<pid>`
ticket per waiter, its line layout set by `queue_fields`.
"""

from __future__ import annotations

from pathlib import Path

from ..config import PoolConfig
from ..model import Lease, Waiter
from . import as_float, as_int, pid_alive, read_lines

PREFIX = "lease-"
# A queue ticket's file prefix, and the priority it carries.
QUEUE_PREFIXES = (("urgent-", "trunk-red"), ("wait-", "normal"))


class LeasePoolProvider:
    """Reads one `lease-<key>` directory, parameterised by the pool's fields."""

    kind = "leases"

    def __init__(self, cfg: PoolConfig) -> None:
        self.cfg = cfg
        self.name = cfg.name
        self.fields = tuple(cfg.fields) or ("pid", "epoch")
        self.queue_fields = tuple(cfg.queue_fields) or ("epoch",)

    def _lease(self, path: Path) -> Lease:
        key = path.name[len(PREFIX) :]
        lines = read_lines(path, len(self.fields))
        if lines is None:
            return Lease(key=key, malformed="the lease file could not be read")
        values = dict(zip(self.fields, lines, strict=False))
        owner = as_int(values.get("pid", ""))
        since = as_float(values.get("epoch", ""))
        notes = []
        if owner is None:
            notes.append("the owner pid is unreadable")
        if since is None and "epoch" in self.fields:
            notes.append("the lease has no readable start time")
        extra = {k: v for k, v in values.items() if k not in ("pid", "epoch") and v}
        return Lease(
            key=key,
            owner=owner,
            since=since,
            alive=pid_alive(owner),
            extra=extra,
            malformed=", ".join(notes) or None,
        )

    def _waiter(self, path: Path, priority: str) -> Waiter | None:
        pid = as_int(path.name.split("-", 1)[1])
        if pid is None:
            return None
        lines = read_lines(path, len(self.queue_fields))
        # A ticket goes the moment its waiter is admitted, so a missing one is not news.
        if lines is None:
            return None
        values = dict(zip(self.queue_fields, lines, strict=False))
        if self.cfg.queue_kind and values.get("kind") != self.cfg.queue_kind:
            return None
        arrival = as_float(values.get("epoch", ""))
        limit = as_float(values.get("limit", ""))
        worktree = values.get("worktree") or None
        return Waiter(
            pid=pid,
            arrival=arrival,
            label=Path(worktree).name if worktree else None,
            priority=priority,
            worktree=worktree,
            alive=bool(pid_alive(pid)),
            deadline=arrival + limit if arrival is not None and limit is not None else None,
            malformed=None if arrival is not None else "no arrival time",
        )

    def _waiters(self) -> list[Waiter]:
        """Returns the queue, urgent first, then by arrival. The queue has no admission order."""
        if self.cfg.queue_dir is None:
            return []
        found = []
        for prefix, priority in QUEUE_PREFIXES:
            try:
                paths = sorted(self.cfg.queue_dir.glob(f"{prefix}*"))
            except OSError:
                paths = []
            found += [w for w in (self._waiter(p, priority) for p in paths) if w is not None]
        return sorted(
            found,
            key=lambda w: (not w.alive, w.priority != "trunk-red", w.arrival or 0, w.pid),
        )

    def read(self) -> dict:
        exists = self.cfg.dir.is_dir()
        try:
            paths = sorted(self.cfg.dir.glob(f"{PREFIX}*")) if exists else []
        except OSError:
            paths = []
        return {
            "dir": str(self.cfg.dir),
            "exists": exists,
            "key": self.cfg.key,
            "fields": list(self.fields),
            "leases": [self._lease(p) for p in paths],
            "waiters": self._waiters(),
        }
