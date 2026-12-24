"""Restarting the board in place, on the code it was launched with or a worktree's.

The board `exec`s itself, so it keeps its pid, its port, its token and the pipe
its parent watches. An app around the board never sees it go, and the open page
reloads once the page it is served changes.
"""

from __future__ import annotations

import contextlib
import json
import os
import subprocess
import sys
import threading
from pathlib import Path

from . import sessions
from .actions.common import ActionError, adopt_builds, running_builds
from .providers import run
from .providers.worktrees import parse_worktree_list

# The command the board was first launched with, as a JSON list, without its own
# arguments. It survives each restart, so a board on a worktree can go back.
LAUNCH_ENV = "PULLMAN_LAUNCH"
# The folder of the code the board was first launched with, kept across each restart too.
LAUNCH_HOME_ENV = "PULLMAN_LAUNCH_HOME"
# The token of the board before its last restart, so its URL keeps working.
KEPT_TOKEN_ENV = "PULLMAN_KEPT_TOKEN"  # noqa: S105 - a variable name, not a secret
# The children of the board before its last restart, which only it can reap.
ADOPT_ENV = "PULLMAN_ADOPT"
# The gates and app runs among those children, as JSON, so a pause can still stop them.
BUILDS_ENV = "PULLMAN_BUILDS"
# How long the target's code may take to load the config before it counts as broken.
PREFLIGHT_SECONDS = 30.0

# Taken out of the environment by `adopt`, so no session or runner the board
# starts inherits them and a board started there acts as a first launch.
_launch: list[str] | None = None
_launch_home: Path | None = None
_kept_token: str | None = None


class Restart(Exception):
    """Raised once the server has stopped, to exec `argv` with `env`."""

    def __init__(self, argv: list[str], env: dict[str, str], where: str) -> None:
        super().__init__(where)
        self.argv = argv
        self.env = env


def home() -> Path:
    """Returns the folder holding the `pullman` package this board runs."""
    return Path(__file__).resolve().parent.parent


def launch_home() -> Path:
    """Returns the folder holding the `pullman` package the board was first launched with."""
    return _launch_home or home()


def launch_prefix() -> list[str]:
    """Returns the command the board was first launched with, without its own arguments.

    `sys.orig_argv` ends with `sys.argv[1:]`, whatever ran the board: a clone,
    `-m pullman` or an installed script.
    """
    if _launch is not None:
        return list(_launch)
    ours = len(sys.argv) - 1
    prefix = sys.orig_argv[: len(sys.orig_argv) - ours] if ours else list(sys.orig_argv)
    return [sys.executable, *prefix[1:]]


def board_args(port: int) -> list[str]:
    """Returns this board's own arguments, held to `port` and opening no browser."""
    args: list[str] = []
    skip = False
    for arg in sys.argv[1:]:
        if skip:
            skip = False
        elif arg == "--port":
            skip = True
        elif not arg.startswith("--port="):
            args.append(arg)
    if "--no-open" not in args:
        args.append("--no-open")
    return [*args, "--port", str(port)]


def config_args() -> list[str]:
    """Returns this board's own `--config` and `--state-dir` arguments, with their values."""
    flags = ("--config", "--state-dir")
    argv = sys.argv[1:]
    args: list[str] = []
    for i, arg in enumerate(argv):
        if arg in flags and i + 1 < len(argv):
            args += [arg, argv[i + 1]]
        elif arg.startswith(tuple(f"{flag}=" for flag in flags)):
            args.append(arg)
    return args


def target(repo_root: Path, requested: object) -> Path | None:
    """Returns the worktree to restart from, or None for the launch code.

    Only a worktree of the board's own repo that holds Pullman is taken. Its Pullman
    must hold `restart.py`, since an older one could never restart the board back.
    """
    if requested in (None, ""):
        return None
    if not isinstance(requested, str) or not Path(requested).is_absolute():
        raise ActionError("home must be an absolute path")
    path = Path(requested).resolve()
    if not (path / "__main__.py").is_file() or not (path / "pullman" / "cli.py").is_file():
        raise ActionError(f"{path} holds no Pullman to run", 409)
    if not (path / "pullman" / "restart.py").is_file():
        raise ActionError(
            f"{path} holds a Pullman too old to restart in place. Rebase it first", 409
        )
    try:
        listed = run(["git", "-C", str(repo_root), "worktree", "list", "--porcelain"])
    except RuntimeError as exc:
        raise ActionError(f"the worktrees of {repo_root} could not be listed: {exc}", 409) from exc
    trees = {Path(tree["path"]).resolve() for tree in parse_worktree_list(listed)}
    if path not in trees:
        raise ActionError(f"{path} is not a worktree of {repo_root}", 409)
    return path


def launcher(home: Path | None) -> list[str]:
    """Returns the command that runs Pullman from `home`, or from the launch code for None."""
    if home is None:
        return launch_prefix()
    # A new checkout changes the script, but bundled Python must stay isolated.
    flags = ["-I"] if sys.flags.isolated else []
    return [sys.executable, *flags, str(home)]


def preflight(launch: list[str], cwd: Path | None = None) -> None:
    """Raises ActionError when the Pullman `launch` runs cannot load this board's config.

    It runs `context`, which imports the board and reads the config, so a target
    that would die at start is refused while this board still serves. It gets the
    board's own config arguments, so it reads the config the restarted board will, or
    with `cwd` the config found from that folder.
    """
    probe = [*launch, "context", "--json", *(config_args() if cwd is None else [])]
    try:
        proc = subprocess.run(  # noqa: S603 - an argv list, never a shell
            probe,
            cwd=cwd,
            capture_output=True,
            text=True,
            timeout=PREFLIGHT_SECONDS,
            check=False,
        )
    except subprocess.TimeoutExpired as exc:
        raise ActionError(
            f"its code took over {PREFLIGHT_SECONDS:g}s to read the config", 409
        ) from exc
    except OSError as exc:
        raise ActionError(f"its code could not be started: {exc}", 409) from exc
    if proc.returncode != 0:
        said = (proc.stderr or proc.stdout or "").strip().splitlines()
        raise ActionError(
            f"its code fails to start (exit {proc.returncode})" + (f": {said[-1]}" if said else ""),
            409,
        )


def children() -> list[int]:
    """Returns the pids of this process's children."""
    try:
        # Not `providers.run`: pgrep exits 1 when there is no child, which is no error.
        out = subprocess.run(  # noqa: S603 - fixed argv
            ["pgrep", "-P", str(os.getpid())],
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        ).stdout
    except (OSError, subprocess.SubprocessError):
        return []
    return [int(pid) for pid in out.split() if pid.isdigit()]


def environment(token: str) -> dict[str, str]:
    """Returns the environment the restarted board gets, keeping its launch and token."""
    return {
        **os.environ,
        LAUNCH_ENV: json.dumps(launch_prefix()),
        LAUNCH_HOME_ENV: str(launch_home()),
        KEPT_TOKEN_ENV: token,
        ADOPT_ENV: " ".join(str(pid) for pid in children()),
        BUILDS_ENV: json.dumps(running_builds()),
    }


def kept_token() -> str | None:
    """Returns the token of the board before its last restart, or None on a first launch."""
    return _kept_token


def adopt() -> None:
    """Takes over what the board before its last restart handed on.

    It keeps the launch command and the token, and reaps each child as it exits.
    Nothing else waits on those children, so each would stay a zombie that reads
    as running. It also drops `PULLMAN_SESSION`, `PULLMAN_BOARD` and
    `PULLMAN_STATE_DIR`, which a board started from another board's session inherits.
    Otherwise its sessions could take that name, and `preflight` would read the other
    board's config.
    """
    global _launch, _launch_home, _kept_token
    with contextlib.suppress(ValueError, TypeError):
        saved = json.loads(os.environ.pop(LAUNCH_ENV, ""))
        if isinstance(saved, list) and saved and all(isinstance(a, str) for a in saved):
            _launch = saved
    kept_home = os.environ.pop(LAUNCH_HOME_ENV, "")
    _launch_home = Path(kept_home) if kept_home else _folder_of(_launch)
    _kept_token = os.environ.pop(KEPT_TOKEN_ENV, "") or None
    pids = {int(pid) for pid in os.environ.pop(ADOPT_ENV, "").split() if pid.isdigit()}
    builds = json.loads(os.environ.pop(BUILDS_ENV, "[]"))
    adopt_builds(builds)
    for name in (sessions.SESSION_ENV, "PULLMAN_BOARD", "PULLMAN_STATE_DIR"):
        os.environ.pop(name, None)
    # A build is reaped where it is tracked. A second waiter would take its exit.
    for pid in pids - {build["pid"] for build in builds}:
        threading.Thread(target=_reap, args=(pid,), daemon=True).start()


def settle(checkout: Path) -> None:
    """Makes the running code the launch code when it is the repo's main `checkout`.

    A board launched from a worktree could otherwise never leave it for good, since each
    restart hands on the first launch.
    """
    global _launch, _launch_home
    if home() == checkout.resolve():
        _launch = _launch_home = None


def _folder_of(launch: list[str] | None) -> Path | None:
    """Returns the folder holding the `pullman` package that `launch` runs, or None if unclear.

    A board running an older Pullman hands on only its launch command. That ends with a
    clone or a path inside it, such as `bin/pullman`.
    """
    if not launch:
        return None
    path = Path(launch[-1]).resolve()
    held = (folder for folder in (path, *path.parents) if (folder / "pullman" / "cli.py").is_file())
    return next(held, None)


def _reap(pid: int) -> None:
    with contextlib.suppress(OSError):
        os.waitpid(pid, 0)


def replace(again: Restart) -> None:
    """Replaces this process with `again.argv`. Returns only when the exec fails."""
    print(f"pullman: restarting on {again}", file=sys.stderr, flush=True)
    sys.stdout.flush()
    os.execve(again.argv[0], again.argv, again.env)  # noqa: S606 - an argv list, never a shell
