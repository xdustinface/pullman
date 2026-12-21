"""Shared by every action: the refusal, the result, and detached child tracking."""

from __future__ import annotations

import contextlib
import os
import re
import signal
import subprocess
import threading
from dataclasses import dataclass

# Detached children must be reaped, or a zombie keeps answering `kill(pid, 0)`
# and reads as running for ever. Each is polled by pid, because a `waitpid(-1)`
# would steal exit statuses from the board's `subprocess.run` calls.
_detached: list[subprocess.Popen] = []


_detached_lock = threading.Lock()


def _detach(proc: subprocess.Popen) -> None:
    reap_detached()
    with _detached_lock:
        _detached.append(proc)


def stop_builds() -> bool:
    """Request termination of the app runners and gates this board launched in new sessions."""
    reap_detached()
    with _detached_lock:
        for proc in _detached:
            with contextlib.suppress(ProcessLookupError):
                os.killpg(proc.pid, signal.SIGTERM)
        return bool(_detached)


def reap_detached() -> list[int]:
    """Wait on every detached child that has exited. Returns their pids."""
    with _detached_lock:
        gone = [proc.pid for proc in _detached if proc.poll() is not None]
        _detached[:] = [proc for proc in _detached if proc.returncode is None]
    return gone


class ActionError(Exception):
    """A request the board refuses before running anything.

    `retry` marks a refusal a second, deliberate press may override. It goes in
    the error body because the page reads `res.ok`, never the status.
    """

    def __init__(self, message: str, status: int = 400, retry: bool = False) -> None:
        super().__init__(message)
        self.status = status
        self.retry = retry


@dataclass(frozen=True)
class ActionResult:
    ok: bool
    exit_code: int
    message: str
    command: list[str]


PR_RE = re.compile(r"^[0-9]{1,7}$")


def pr_number(value: object) -> str:
    """Returns `value` as a pull request number, or raises `ActionError`.

    A regex, because `str.isdigit` also accepts digits such as `²`.
    """
    pr = str(value if value is not None else "").strip().lstrip("#")
    if not PR_RE.match(pr):
        raise ActionError("pr must be a pull request number")
    return pr
