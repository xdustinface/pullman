"""Starting a pull request's gate."""

from __future__ import annotations

import contextlib
import subprocess
from pathlib import Path

import workflow
from actions.common import ActionError, ActionResult, _detach, pr_number


def start_gate(payload: dict, cwd: Path | None = None) -> ActionResult:
    """Start `just gate` for a pull request, detached, with a status record.

    The gate is the expensive half of the workflow and the whole point is that
    the operator chooses when to pay it, so this only ever runs when the
    button is pressed. It runs in the pull request's own worktree for the same
    reason the sessions do: a gate in the wrong tree attests the wrong branch.
    """
    pr = pr_number(payload.get("pr"))
    sha = str(payload.get("sha", "")).strip()
    where = cwd if cwd and cwd.is_dir() else None
    if where is None:
        raise ActionError(
            "this pull request has no local worktree, so there is nowhere to run its gate", 409
        )

    record = workflow._load(pr)
    gate = record.get("gate") or {}
    if gate and workflow._gate_state(gate) == "running":
        raise ActionError("a gate is already running for this pull request", 409)

    workflow.directory().mkdir(parents=True, exist_ok=True)
    log = workflow.directory() / f"gate-{pr}.log"
    exit_file = workflow.directory() / f"gate-{pr}.exit"
    with contextlib.suppress(OSError):
        exit_file.unlink()

    # The exit file is written as the wrapper's last act, so "file exists" is
    # exactly "the run finished", with the code saying how. The paths go in as
    # arguments, since a quote or `$(` in a worktree path would run as shell.
    script = 'cd "$1" && just gate; echo $? > "$2"'
    try:
        with log.open("wb") as sink:
            proc = subprocess.Popen(  # noqa: S603 - fixed script, paths passed as arguments
                ["/bin/bash", "-lc", script, "gate", str(where), str(exit_file)],
                stdin=subprocess.DEVNULL,
                stdout=sink,
                stderr=subprocess.STDOUT,
                start_new_session=True,
            )
    except OSError as exc:
        raise ActionError(f"the gate could not be started: {exc}", 409) from exc

    _detach(proc)
    workflow.record_gate(pr, proc.pid, sha, str(log), str(exit_file))
    return ActionResult(
        ok=True,
        exit_code=0,
        message=f"gate started for #{pr} — the queue shows it while it runs",
        command=["just", "gate", str(where)],
    )
