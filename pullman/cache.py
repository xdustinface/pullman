"""TTL cache with single-flight refresh, background refresh and disk fallback.

A slow producer refreshes in the background while reads get the last good value, marked with its
age and any error. A persisted value survives a restart, so a board started offline or with
broken `gh` auth shows the last result, labelled stale, rather than an empty panel.
"""

from __future__ import annotations

import contextlib
import json
import os
import stat
import tempfile
import threading
import time
from collections.abc import Callable
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from pathlib import Path
from typing import Any

from .providers import write_json


@dataclass(frozen=True)
class Entry:
    """A cached value plus everything needed to render it honestly."""

    value: Any
    ts: float | None
    error: str | None = None
    stale: bool = False
    loading: bool = False
    # When the read that produced `value` began. None for a value loaded from disk.
    started: float | None = None

    @property
    def ok(self) -> bool:
        return self.value is not None and self.error is None

    def age(self, now: float) -> float | None:
        return None if self.ts is None else max(0.0, now - self.ts)


def cache_dir(name: str) -> Path:
    """Returns a per-user cache directory, created 0700.

    Raises `PermissionError` when the root is not a private directory of this
    user. On a shared temp folder another user can create it first, and would
    then read the transcripts and traces written under it.
    """
    root = Path(tempfile.gettempdir()) / f"pullman-{os.getuid()}"
    with contextlib.suppress(FileExistsError):
        root.mkdir(mode=0o700)
    held = root.lstat()
    if (
        not stat.S_ISDIR(held.st_mode)
        or held.st_uid != os.getuid()
        or held.st_mode & (stat.S_IWGRP | stat.S_IWOTH)
    ):
        raise PermissionError(
            f"{root} is not a directory private to this user, so the board will not use it"
        )
    # Merely readable by others is safe to repair: nobody else could write into it.
    root.chmod(0o700)
    target = root / name
    target.mkdir(mode=0o700, exist_ok=True)
    return target


class Cache:
    """Keyed TTL cache. Every method is safe to call from several threads."""

    def __init__(self, name: str = "board", workers: int = 4) -> None:
        self._lock = threading.Lock()
        self._entries: dict[str, Entry] = {}
        # Bumped by `expire`, so a caller holding a view assembled from this cache can tell
        # whether anything under it was expired since.
        self._generation = 0
        self._inflight: set[str] = set()
        self._pool = ThreadPoolExecutor(max_workers=workers, thread_name_prefix="board-refresh")
        self._dir = cache_dir(name)
        self._closed = False
        self.blocked = lambda: False

    def busy(self) -> bool:
        with self._lock:
            return bool(self._inflight)

    # -- persistence -------------------------------------------------------

    def _disk_path(self, key: str) -> Path:
        safe = "".join(c if c.isalnum() or c in "-_." else "_" for c in key)
        return self._dir / f"{safe}.json"

    def _load_disk(self, key: str) -> Entry | None:
        path = self._disk_path(key)
        try:
            blob = json.loads(path.read_text("utf-8"))
        except (OSError, ValueError):
            return None
        if not isinstance(blob, dict) or "value" not in blob:
            return None
        ts = blob.get("ts")
        return Entry(value=blob["value"], ts=float(ts) if isinstance(ts, (int, float)) else None)

    def _save_disk(self, key: str, value: Any, ts: float) -> None:
        with contextlib.suppress(OSError, TypeError, ValueError):
            write_json(self._disk_path(key), {"ts": ts, "value": value})

    # -- reads -------------------------------------------------------------

    def peek(self, key: str) -> Entry | None:
        with self._lock:
            return self._entries.get(key)

    @property
    def generation(self) -> int:
        """Changes whenever a key is expired, never on a refresh."""
        with self._lock:
            return self._generation

    def expire(self, key: str) -> bool:
        """Forces the next read to refresh. Returns whether anything was cached."""
        with self._lock:
            entry = self._entries.get(key)
            if entry is None:
                return False
            self._entries[key] = Entry(
                value=entry.value, ts=None, error=entry.error, stale=True, started=entry.started
            )
            self._generation += 1
            return True

    def get(
        self,
        key: str,
        ttl: float,
        producer: Callable[[], Any],
        *,
        background: bool = False,
        blocking: bool = False,
        persist: bool = False,
    ) -> Entry:
        """Returns the cached value, refreshing it when it has aged past `ttl`.

        `background` serves the stale value immediately and refreshes off the
        request thread. `blocking` overrides that for one-shot callers such as
        `--dump-state`, which have no later poll to pick the value up.
        """
        now = time.time()
        with self._lock:
            entry = self._entries.get(key)
            if entry is None and persist:
                entry = self._load_disk(key)
                if entry is not None:
                    self._entries[key] = entry
            if self.blocked():
                return entry or Entry(value=None, ts=None, error="Repo paused")
            fresh = entry is not None and entry.ts is not None and (now - entry.ts) < ttl
            if fresh:
                return entry
            inflight = key in self._inflight
            if not inflight and (background and not blocking) and not self._closed:
                self._inflight.add(key)
                start = True
            else:
                start = False

        if background and not blocking:
            if start:
                try:
                    self._pool.submit(self._refresh, key, producer, persist)
                except RuntimeError:
                    # The pool shut down between the check above and here. Give
                    # the key back, or nothing would ever refresh it again.
                    with self._lock:
                        self._inflight.discard(key)
            if entry is None:
                return Entry(value=None, ts=None, loading=True)
            return Entry(
                value=entry.value, ts=entry.ts, error=entry.error, stale=True, loading=True
            )

        return self._refresh(key, producer, persist)

    def _refresh(self, key: str, producer: Callable[[], Any], persist: bool) -> Entry:
        error: str | None = None
        value: Any = None
        started = time.time()
        try:
            value = producer()
        except Exception as exc:  # noqa: BLE001 - a provider must never kill the board
            error = f"{type(exc).__name__}: {exc}"
        now = time.time()
        with self._lock:
            previous = self._entries.get(key)
            if error is None:
                entry = Entry(value=value, ts=now, started=started)
            elif previous is not None and previous.value is not None:
                entry = Entry(
                    value=previous.value,
                    ts=previous.ts,
                    error=error,
                    stale=True,
                    started=previous.started,
                )
            else:
                entry = Entry(value=None, ts=None, error=error)
            self._entries[key] = entry
            self._inflight.discard(key)
        if error is None and persist:
            self._save_disk(key, value, now)
        return entry

    def close(self) -> None:
        with self._lock:
            if self._closed:
                return
            self._closed = True
        self._pool.shutdown(wait=False, cancel_futures=True)
