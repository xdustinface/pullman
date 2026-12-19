"""Downloaded file contents, held in memory."""

from __future__ import annotations

import collections
import threading
from collections.abc import Callable
from concurrent.futures import Future


class BlobCache:
    """Keeps the contents used last, up to `limit` bytes in all.

    Two requests for the same missing content share one download.
    """

    def __init__(self, limit: int) -> None:
        self._limit = limit
        self._lock = threading.Lock()
        self._held: collections.OrderedDict[str, bytes] = collections.OrderedDict()
        self._reading: dict[str, Future[bytes]] = {}

    def get(self, key: str, read: Callable[[], bytes]) -> bytes:
        """Returns the content of `key`, from `read` when it is not held.

        A failure of `read` is raised to everyone waiting for it and is not kept.
        """
        with self._lock:
            if key in self._held:
                self._held.move_to_end(key)
                return self._held[key]
            waiting = self._reading.get(key)
            if waiting is None:
                mine = self._reading[key] = Future()
        if waiting is not None:
            return waiting.result()
        try:
            data = read()
        except BaseException as exc:
            with self._lock:
                del self._reading[key]
            mine.set_exception(exc)
            raise
        with self._lock:
            self._held[key] = data
            while sum(map(len, self._held.values())) > self._limit:
                self._held.popitem(last=False)
            del self._reading[key]
        mine.set_result(data)
        return data
