"""Shared by every action: the refusal, the result, and detached child tracking."""

from __future__ import annotations

import contextlib
import os
import re
import signal
import subprocess
import threading
from dataclasses import dataclass
from pathlib import Path

# Detached children must be reaped, or a zombie keeps answering `kill(pid, 0)`
# and reads as running for ever. Each is polled by pid, because a `waitpid(-1)`
# would steal exit statuses from the board's `subprocess.run` calls.
_detached: dict[subprocess.Popen | Adopted, Path | None] = {}


_detached_lock = threading.Lock()


def _detach(proc: subprocess.Popen | Adopted, *, gate_exit: Path | None = None) -> None:
    reap_detached()
    with _detached_lock:
        _detached[proc] = gate_exit


class Adopted:
    """A build this process started before it restarted in place, and is still the parent of."""

    def __init__(self, pid: int) -> None:
        self.pid = pid

    def poll(self) -> int | None:
        """Reaps the build once it exited. Returns None while it runs, as `Popen.poll` does."""
        try:
            pid, status = os.waitpid(self.pid, os.WNOHANG)
        except ChildProcessError:
            return 0
        return os.waitstatus_to_exitcode(status) if pid else None


def running_builds() -> list[tuple[int, str | None]]:
    """Returns the pid and the exit file of each build that runs, for `adopt_builds`."""
    reap_detached()
    with _detached_lock:
        return [(proc.pid, str(path) if path else None) for proc, path in _detached.items()]


def adopt_builds(builds: list[tuple[int, str | None]]) -> None:
    """Tracks again the `running_builds` of the board before its restart."""
    for pid, gate_exit in builds:
        _detach(Adopted(pid), gate_exit=Path(gate_exit) if gate_exit else None)


def stop_builds() -> bool:
    """Request termination of the app runners and gates this board launched in new sessions."""
    reap_detached()
    with _detached_lock:
        for proc, gate_exit in _detached.items():
            try:
                os.killpg(proc.pid, signal.SIGTERM)
            except ProcessLookupError:
                continue
            # The shell can die before even installing a signal handler. Preserve a
            # real result if the gate finished just as the pause arrived.
            if gate_exit is not None:
                # A missing or unwritable workflow directory must not spare later builds.
                with contextlib.suppress(OSError), gate_exit.open("x") as out:
                    out.write("stopped\n")
        return bool(_detached)


def reap_detached() -> list[int]:
    """Wait on every detached child that has exited. Returns their pids."""
    with _detached_lock:
        gone = [proc for proc in _detached if proc.poll() is not None]
        for proc in gone:
            del _detached[proc]
    return [proc.pid for proc in gone]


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
