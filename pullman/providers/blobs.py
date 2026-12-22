"""Downloaded file contents, held in memory, and reads shared between requests."""

from __future__ import annotations

import collections
import threading
from collections.abc import Callable
from concurrent.futures import Future
from typing import Generic, TypeVar

T = TypeVar("T")


class SharedReads:
    """Lets callers asking for the same key at once wait for one read. Keeps no results."""

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._reading: dict[str, Future] = {}

    def get(self, key: str, read: Callable[[], T]) -> T:
        """Returns the result of `read`, or of the read already running for `key`.

        A failure is raised to everyone waiting for it.
        """
        with self._lock:
            waiting = self._reading.get(key)
            if waiting is None:
                mine = self._reading[key] = Future()
        if waiting is not None:
            return waiting.result()
        try:
            result = read()
        except BaseException as exc:
            with self._lock:
                del self._reading[key]
            mine.set_exception(exc)
            raise
        with self._lock:
            del self._reading[key]
        mine.set_result(result)
        return result


class Recent(Generic[T]):
    """Keeps the values used last, up to `limit` in all as `size` measures them.

    The newest value stays even when it is over the limit alone.
    """

    def __init__(self, limit: int, size: Callable[[T], int]) -> None:
        self._limit = limit
        self._size = size
        self._lock = threading.Lock()
        self._held: collections.OrderedDict[str, tuple[T, int]] = collections.OrderedDict()

    def __len__(self) -> int:
        return len(self._held)

    def get(self, key: str) -> T | None:
        with self._lock:
            if key not in self._held:
                return None
            self._held.move_to_end(key)
            return self._held[key][0]

    def put(self, key: str, value: T) -> None:
        self.change(key, lambda _: value)

    def change(self, key: str, make: Callable[[T | None], T]) -> None:
        """Replaces the value of `key` with what `make` returns for the one held, or None."""
        with self._lock:
            value = make(self._held[key][0] if key in self._held else None)
            self._held[key] = value, self._size(value)
            self._held.move_to_end(key)
            total = sum(size for _, size in self._held.values())
            while total > self._limit and len(self._held) > 1:
                total -= self._held.popitem(last=False)[1][1]


class BlobCache:
    """Keeps the contents used last, up to `limit` bytes in all.

    Two requests for the same missing content share one download.
    """

    def __init__(self, limit: int) -> None:
        self._held: Recent[bytes] = Recent(limit, len)
        self._downloads = SharedReads()

    def get(self, key: str, read: Callable[[], bytes]) -> bytes:
        """Returns the content of `key`, from `read` when it is not held.

        A failure of `read` is raised to everyone waiting for it and is not kept.
        """
        data = self._held.get(key)
        if data is None:
            data = self._downloads.get(key, lambda: self._download(key, read))
        return data

    def _download(self, key: str, read: Callable[[], bytes]) -> bytes:
        # Another download may have ended between the caller's look and this one.
        data = self._held.get(key)
        if data is None:
            data = read()
            self._held.put(key, data)
        return data
