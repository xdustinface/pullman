"""The board's only write.

Everything else the board does is a read. Reordering the build queue is the one
exception, and it is deliberately narrow: a fixed argv, no shell, every argument
validated against a pattern or a literal set before the process is created, and
the control script itself doing the compare-and-swap that decides whether the
call names the waiter the caller thought it did.

A pid that fails validation never reaches `subprocess`, so a malformed request
cannot become an argument at all, let alone a command.
"""

from __future__ import annotations

import re
import subprocess
from pathlib import Path

from actions.common import ActionError, ActionResult

PID_RE = re.compile(r"^[0-9]{1,7}$")


ARRIVAL_RE = re.compile(r"^[0-9]{1,12}$")


PRIORITIES = ("high", "normal")


# A pool name reaches argv, so it is held to the same standard as every other
# argument even though it comes from the operator's own config file.
POOL_ARG_RE = re.compile(r"^[A-Za-z0-9._-]{1,32}$")


TIMEOUT_SECONDS = 20.0


def reprioritize_capability(
    control: Path | None, pool_arg: str | None = None, *, needs_pool_arg: bool = False
) -> str | None:
    """None when this control script can reorder the queue, else why it cannot.

    Detected by reading the resolved script rather than assumed from the config,
    so a checkout that predates the subcommand hides the control and refuses the
    call rather than shelling a command that does not exist. One helper answers
    for both, so what the page offers and what the endpoint accepts cannot drift.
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
    # A machine with one pool needs no selector: the script's own default is the
    # pool. With more than one, a rewrite that cannot name its queue would land
    # in whichever pool the script defaults to, which is the wrong one by
    # definition, so the control is withheld rather than aimed at a guess.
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
    """Move one queued build up or down the queue.

    `arrival` is a compare-and-swap, not a convenience: pids are recycled, so a
    board acting on a queue it read two seconds ago could otherwise reorder a
    waiter that no longer exists.
    """
    # Input first, capability second: a malformed request is rejected on its own
    # terms whether or not the machine could have carried it out.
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
    # The pool comes from the board's own config, never from the request, so a
    # caller cannot aim a rewrite at a queue the operator never configured.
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
