"""Device-pool leases (simulators, emulators, anything else lease-shaped).

The two Patchly pools do not share a file format (a simulator lease is three
lines and an emulator lease is two), so the shape is config, not code. The one
invariant every lease pool does share is that line 1 is the owner pid, and that
pid's liveness is what decides whether the lease is real or leaked.
"""

from __future__ import annotations

from pathlib import Path

from config import PoolConfig
from model import Lease

from . import as_float, as_int, pid_alive, read_lines

PREFIX = "lease-"


class LeasePoolProvider:
    """Reads one `lease-<key>` directory, parameterised by the pool's fields."""

    kind = "leases"

    def __init__(self, cfg: PoolConfig) -> None:
        self.cfg = cfg
        self.name = cfg.name
        # Line 1 is always the owner pid. The config names the rest in order.
        self.fields = tuple(cfg.fields) or ("pid", "epoch")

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
        }
