"""Downloaded file contents, held in memory, and reads shared between requests."""

from __future__ import annotations

import collections
import threading
from collections.abc import Callable
from concurrent.futures import Future
from typing import TypeVar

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


class BlobCache:
    """Keeps the contents used last, up to `limit` bytes in all.

    Two requests for the same missing content share one download.
    """

    def __init__(self, limit: int) -> None:
        self._limit = limit
        self._lock = threading.Lock()
        self._held: collections.OrderedDict[str, bytes] = collections.OrderedDict()
        self._downloads = SharedReads()

    def get(self, key: str, read: Callable[[], bytes]) -> bytes:
        """Returns the content of `key`, from `read` when it is not held.

        A failure of `read` is raised to everyone waiting for it and is not kept.
        """
        data = self._find(key)
        if data is None:
            data = self._downloads.get(key, lambda: self._download(key, read))
        return data

    def _find(self, key: str) -> bytes | None:
        with self._lock:
            if key in self._held:
                self._held.move_to_end(key)
            return self._held.get(key)

    def _download(self, key: str, read: Callable[[], bytes]) -> bytes:
        # Another download may have ended between the caller's `_find` and this one.
        data = self._find(key)
        if data is not None:
            return data
        data = read()
        with self._lock:
            self._held[key] = data
            while sum(map(len, self._held.values())) > self._limit:
                self._held.popitem(last=False)
        return data
