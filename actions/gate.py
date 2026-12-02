"""Starting a pull request's gate."""

from __future__ import annotations

import contextlib
import subprocess
from pathlib import Path

import workflow
from actions.common import ActionError, ActionResult, _detach, pr_number
from config import GateConfig


def start_gate(
    payload: dict, cwd: Path | None = None, gate: GateConfig | None = None
) -> ActionResult:
    """Start `[gate] run` for a pull request, detached, with a status record.

    The gate is the expensive half of the workflow and the whole point is that
    the operator chooses when to pay it, so this only ever runs when the
    button is pressed. It runs in the pull request's own worktree for the same
    reason the sessions do: a gate in the wrong tree attests the wrong branch.
    """
    pr = pr_number(payload.get("pr"))
    if gate is None or gate.run is None:
        raise ActionError("this board's config gives the gate no run command", 404)
    sha = str(payload.get("sha", "")).strip()
    where = cwd if cwd and cwd.is_dir() else None
    if where is None:
        raise ActionError(
            "this pull request has no local worktree, so there is nowhere to run its gate", 409
        )

    running = workflow._load(pr).get("gate") or {}
    if running and workflow._gate_state(running) == "running":
        raise ActionError("a gate is already running for this pull request", 409)

    workflow.directory().mkdir(parents=True, exist_ok=True)
    log = workflow.directory() / f"gate-{pr}.log"
    exit_file = workflow.directory() / f"gate-{pr}.exit"
    with contextlib.suppress(OSError):
        exit_file.unlink()

    # The exit file is written as the wrapper's last act, so "file exists" is
    # exactly "the run finished", with the code saying how. The paths go in as
    # arguments, since a quote or `$(` in a worktree path would run as shell.
    # The command is the config's own shell text, so it is evaluated as such.
    script = 'cd "$1" && eval "$3"; echo $? > "$2"'
    try:
        with log.open("wb") as sink:
            proc = subprocess.Popen(  # noqa: S603 - fixed script, values passed as arguments
                ["/bin/bash", "-lc", script, "gate", str(where), str(exit_file), gate.run],
                stdin=subprocess.DEVNULL,
                stdout=sink,
                stderr=subprocess.STDOUT,
                start_new_session=True,
            )
    except OSError as exc:
        raise ActionError(f"the gate could not be started: {exc}", 409) from exc

    _detach(proc)
    workflow.record_gate(
        pr, proc.pid, sha, str(log), str(exit_file), gate.blocked_exit, gate.superseded_exit
    )
    return ActionResult(
        ok=True,
        exit_code=0,
        message=f"gate started for #{pr} — the queue shows it while it runs",
        command=[gate.run, str(where)],
    )
