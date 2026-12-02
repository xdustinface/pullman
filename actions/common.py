"""What every action shares: the refusal, the result, and the detached children."""

from __future__ import annotations

import re
import subprocess
import threading
from dataclasses import dataclass

# Runs and gates are detached so the request returns while they work, which
# leaves this process as their parent with nobody waiting on them. A child that
# has exited but not been waited on stays in the process table, and such a
# zombie still answers `kill(pid, 0)`: a gate whose wrapper was killed before it
# wrote its exit file reads as running for ever, and a stopped run is waited on
# until the wait gives up. Every detached child is kept here and polled by pid,
# which is the one wait that cannot collide with the `subprocess.run` calls the
# rest of the board makes — a `waitpid(-1)` would take their exit statuses out
# from under them.
_detached: list[subprocess.Popen] = []


_detached_lock = threading.Lock()


def _detach(proc: subprocess.Popen) -> None:
    reap_detached()
    with _detached_lock:
        _detached.append(proc)


def reap_detached() -> list[int]:
    """Wait on every detached child that has exited. Returns their pids."""
    with _detached_lock:
        gone = [proc.pid for proc in _detached if proc.poll() is not None]
        _detached[:] = [proc for proc in _detached if proc.returncode is None]
    return gone


class ActionError(Exception):
    """A request the board refuses before running anything.

    `retry` marks the refusals a second, deliberate press is allowed to override.
    It rides the error body because the page reads `res.ok` and never the status,
    so a 409 alone cannot tell it whether to re-offer the action or simply report
    that it failed.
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
    """`value` as a pull request number, or an `ActionError` refusing it.

    A regex rather than `str.isdigit`, which also accepts digits such as `²`
    that would then reach a file name or a `gh` argument.
    """
    pr = str(value if value is not None else "").strip().lstrip("#")
    if not PR_RE.match(pr):
        raise ActionError("pr must be a pull request number")
    return pr
