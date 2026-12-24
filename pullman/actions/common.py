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

from ..providers import write_text
from ..providers.appruns import FIELDS, TERMINAL

# Detached children must be reaped, or a zombie keeps answering `kill(pid, 0)`
# and reads as running for ever. Each is polled by pid, because a `waitpid(-1)`
# would steal exit statuses from the board's `subprocess.run` calls.
_detached: dict[subprocess.Popen | Adopted, Build] = {}


_detached_lock = threading.Lock()


@dataclass
class Build:
    """The file a detached build records its result in: a gate's exit file or a run's status."""

    gate_exit: Path | None = None
    run_status: Path | None = None
    # Whether the board signalled it to stop. A second signal would cut off a runner's cleanup.
    signalled: bool = False


def _detach(
    proc: subprocess.Popen | Adopted,
    *,
    gate_exit: Path | None = None,
    run_status: Path | None = None,
    signalled: bool = False,
) -> None:
    reap_detached()
    with _detached_lock:
        _detached[proc] = Build(gate_exit, run_status, signalled)


class Adopted:
    """A build this process started before it restarted in place, and is still the parent of."""

    def __init__(self, pid: int) -> None:
        self.pid = pid
        self._exit: int | None = None
        # Reaped at once, since a zombie reads as running and no page may be open to poll it.
        threading.Thread(target=self._reap, daemon=True).start()

    def _reap(self) -> None:
        code = 0
        with contextlib.suppress(ChildProcessError):
            code = os.waitstatus_to_exitcode(os.waitpid(self.pid, 0)[1])
        self._exit = code

    def poll(self) -> int | None:
        """Returns the exit code, or None while the build runs, as `Popen.poll` does."""
        return self._exit


def running_builds() -> list[dict]:
    """Returns the pid and the `Build` fields of each build that runs, for `adopt_builds`."""
    reap_detached()
    with _detached_lock:
        return [
            {
                "pid": proc.pid,
                "gate_exit": str(build.gate_exit) if build.gate_exit else None,
                "run_status": str(build.run_status) if build.run_status else None,
                "signalled": build.signalled,
            }
            for proc, build in _detached.items()
        ]


def live_runs(run_status: Path) -> list[int]:
    """Returns the pids of the runs that record into `run_status` and were not told to stop."""
    reap_detached()
    with _detached_lock:
        return [
            proc.pid
            for proc, build in _detached.items()
            if build.run_status == run_status and not build.signalled
        ]


def adopt_builds(builds: list[dict]) -> None:
    """Tracks again the `running_builds` of the board before its restart."""
    for build in builds:
        gate_exit, run_status = build["gate_exit"], build["run_status"]
        _detach(
            Adopted(build["pid"]),
            gate_exit=Path(gate_exit) if gate_exit else None,
            run_status=Path(run_status) if run_status else None,
            signalled=build["signalled"],
        )


def record_run_stopped(status: Path, owner: int | None = None) -> None:
    """Records a stop in an app run's status file, since Bash can defer the runner's own trap.

    With `owner`, leaves the file alone when another run wrote it or the run already ended.
    """
    lines = status.read_text("utf-8", errors="replace").split("\n")
    lines += [""] * (len(FIELDS) - len(lines))
    pid, phase, step = (FIELDS.index(name) for name in ("pid", "phase", "step"))
    if owner is not None and (lines[pid].strip() != str(owner) or lines[phase] in TERMINAL):
        return
    lines[phase], lines[step] = "stopped", "stopped from the board"
    write_text(status, "\n".join(lines[: len(FIELDS)]) + "\n")


def _signal_group(group: int) -> None:
    """`stop_group` for a caller that holds `_detached_lock`."""
    os.killpg(group, signal.SIGTERM)
    for proc, build in _detached.items():
        if proc.pid == group:
            build.signalled = True


def stop_group(group: int) -> None:
    """Sends SIGTERM to a process group, so `stop_builds` does not signal its build again.

    Works for a group this board does not track. Raises the `OSError` of a failed signal.
    """
    with _detached_lock:
        _signal_group(group)


def stop_builds() -> bool:
    """Request termination of the app runners and gates this board launched in new sessions.

    Signals each build once. Returns whether any still runs.
    """
    reap_detached()
    with _detached_lock:
        for proc, build in _detached.items():
            if not build.signalled:
                try:
                    _signal_group(proc.pid)
                except ProcessLookupError:
                    continue
            # The shell can die before even installing a signal handler. Preserve a
            # real result if the gate finished just as the pause arrived.
            # A missing or unwritable directory must not spare later builds.
            if build.gate_exit is not None:
                with contextlib.suppress(OSError), build.gate_exit.open("x") as out:
                    out.write("stopping\n")
            if build.run_status is not None:
                with contextlib.suppress(OSError):
                    record_run_stopped(build.run_status, proc.pid)
        return bool(_detached)


def reap_detached() -> list[int]:
    """Wait on every detached child that has exited. Returns their pids."""
    with _detached_lock:
        gone = [proc for proc in _detached if proc.poll() is not None]
        for proc in gone:
            gate_exit = _detached.pop(proc).gate_exit
            # Final from here on, so a later process with the same pid cannot revive the gate.
            if gate_exit is not None:
                with contextlib.suppress(OSError):
                    if gate_exit.read_text("utf-8") == "stopping\n":
                        write_text(gate_exit, "stopped\n")
    return [proc.pid for proc in gone]


class ActionError(Exception):
    """A request the board refuses before running anything.

    `retry` marks a refusal a second, deliberate press may override. It goes in
    the error body because the page reads `res.ok`, never the status. `reason` is the
    message without its advice to press again, for a refusal no press caused.
    """

    def __init__(
        self, message: str, status: int = 400, retry: bool = False, reason: str | None = None
    ) -> None:
        super().__init__(message)
        self.status = status
        self.retry = retry
        self.reason = reason or message


class PermanentRefusal(ActionError):
    """A refusal no retry can clear, such as a deleted conversation or a missing worktree."""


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
