"""Starting a pull request's gate."""

from __future__ import annotations

import contextlib
import subprocess
from pathlib import Path

from .. import workflow
from ..config import GateConfig
from ..providers import UnreadableState
from .common import ActionError, ActionResult, _detach, pr_number


def start_gate(
    payload: dict, cwd: Path | None = None, gate: GateConfig | None = None
) -> ActionResult:
    """Starts `[gate] run` detached in the pull request's worktree, with a status record."""
    pr = pr_number(payload.get("pr"))
    if gate is None or gate.run is None:
        raise ActionError("this board's config gives the gate no run command", 404)
    sha = str(payload.get("sha", "")).strip()
    where = cwd if cwd and cwd.is_dir() else None
    if where is None:
        raise ActionError(
            "this pull request has no local worktree, so there is nowhere to run its gate", 409
        )

    try:
        running = workflow._load(pr).get("gate") or {}
    except UnreadableState as exc:
        raise ActionError(
            f"{exc} A gate may already be running for this pull request, so none is started.",
            409,
        ) from exc
    if running and workflow._gate_state(running) == "running":
        raise ActionError("a gate is already running for this pull request", 409)

    workflow.directory().mkdir(parents=True, exist_ok=True)
    log = workflow.directory() / f"gate-{pr}.log"
    exit_file = workflow.directory() / f"gate-{pr}.exit"
    with contextlib.suppress(OSError):
        exit_file.unlink()

    # The exit file is the wrapper's last write, so its existence means the run
    # finished. Paths go in as arguments so a quote in a path never runs as shell.
    # Bash runs the trap only once the command has exited, so a stopped gate counts as
    # running until its command has cleaned up.
    script = 'trap "exit 143" TERM; cd "$1" && eval "$3"; echo $? > "$2"'
    try:
        with log.open("wb") as sink:
            proc = subprocess.Popen(  # noqa: S603 - values passed as arguments
                ["/bin/bash", "-lc", script, "gate", str(where), str(exit_file), gate.run],
                stdin=subprocess.DEVNULL,
                stdout=sink,
                stderr=subprocess.STDOUT,
                start_new_session=True,
            )
    except OSError as exc:
        raise ActionError(f"the gate could not be started: {exc}", 409) from exc

    _detach(proc, gate_exit=exit_file)
    workflow.record_gate(
        pr,
        proc.pid,
        sha,
        str(log),
        str(exit_file),
        gate.blocked_exit,
        gate.superseded_exit,
        gate.stopped_exit,
    )
    return ActionResult(
        ok=True,
        exit_code=0,
        message=f"gate started for #{pr} — the queue shows it while it runs",
        command=[gate.run, str(where)],
    )
