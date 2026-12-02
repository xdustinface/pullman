"""Reordering the build queue through the pool's control script.

Fixed argv, no shell, and every argument validated before a process starts.
"""

from __future__ import annotations

import re
import subprocess
from pathlib import Path

from actions.common import ActionError, ActionResult

PID_RE = re.compile(r"^[0-9]{1,7}$")


ARRIVAL_RE = re.compile(r"^[0-9]{1,12}$")


PRIORITIES = ("high", "normal")


# Validated like any argument, even though it comes from the operator's config.
POOL_ARG_RE = re.compile(r"^[A-Za-z0-9._-]{1,32}$")


TIMEOUT_SECONDS = 20.0


def reprioritize_capability(
    control: Path | None, pool_arg: str | None = None, *, needs_pool_arg: bool = False
) -> str | None:
    """Returns None when the control script can reorder the queue, else why it cannot.

    Read from the script itself, so an older script without the subcommand hides
    the control. The page and the endpoint share this answer.
    """
    if control is None:
        return "no control script is configured for this pool"
    if not control.is_file():
        return f"the control script {control} does not exist"
    try:
        text = control.read_text("utf-8", errors="replace")
    except OSError as exc:
        return f"the control script could not be read: {exc}"
    if "reprioritize" not in text:
        return (
            "this control script has no `reprioritize` subcommand, "
            "so queue order cannot be changed from here"
        )
    # Without a pool selector the script would reorder its default pool, which
    # is the wrong one here, so the control is withheld.
    if needs_pool_arg:
        if not pool_arg:
            return (
                "this pool is not the control script's default and the board has not "
                "been told how to name it (`control_pool`)"
            )
        if "--pool" not in text:
            return (
                "this control script takes no `--pool` argument, so it has no way to "
                "reorder a queue other than its default one"
            )
    return None


def reprioritize(
    control: Path | None, repo_root: Path, payload: dict, pool_arg: str | None = None
) -> ActionResult:
    """Moves one queued build up or down the queue.

    `arrival` is a compare-and-swap: pids are recycled, so the pid alone could
    name a different waiter than the one the page showed.
    """
    pid = str(payload.get("pid", "")).strip()
    arrival = str(payload.get("arrival", "")).strip()
    priority = str(payload.get("priority", "")).strip()

    if not PID_RE.match(pid):
        raise ActionError("pid must be a process id (up to seven digits)")
    if not ARRIVAL_RE.match(arrival):
        raise ActionError("arrival must be the waiter's arrival time, as a whole number of seconds")
    if priority not in PRIORITIES:
        raise ActionError(f"priority must be one of {', '.join(PRIORITIES)}")

    refused = reprioritize_capability(control, pool_arg, needs_pool_arg=pool_arg is not None)
    if refused is not None:
        raise ActionError(refused, 409)

    argv = [str(control), "reprioritize"]
    # The pool comes from the config, never the request.
    if pool_arg:
        if not POOL_ARG_RE.match(pool_arg):
            raise ActionError("the configured control_pool is not a plain name", 500)
        argv += ["--pool", pool_arg]
    argv += ["--pid", pid, "--arrival", arrival, "--priority", priority]
    try:
        proc = subprocess.run(  # noqa: S603 - configured script, arguments validated above
            argv,
            cwd=str(repo_root),
            capture_output=True,
            text=True,
            timeout=TIMEOUT_SECONDS,
            check=False,
            shell=False,
        )
    except FileNotFoundError as exc:
        raise ActionError(f"the control script could not be run: {exc}", 409) from exc
    except subprocess.TimeoutExpired as exc:
        raise ActionError(
            f"the control script did not finish within {TIMEOUT_SECONDS:g}s", 504
        ) from exc

    output = (proc.stderr or proc.stdout or "").strip()
    message = output.splitlines()[-1] if output else f"exit {proc.returncode}"
    return ActionResult(
        ok=proc.returncode == 0,
        exit_code=proc.returncode,
        message=message,
        command=argv,
    )
