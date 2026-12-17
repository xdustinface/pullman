"""`pullman host`, every repo's board on one page, and `pullman lane`, a command run in a lane.

Both are Rust programs of the crate in `host/`, compiled with cargo the first time one runs and
again whenever its code changed. They need a clone of Pullman and Rust, as the desktop app does.
"""

from __future__ import annotations

import argparse
import os
import subprocess
import sys
from pathlib import Path

from . import desktop, platforms

MANIFEST = Path(__file__).resolve().parent / "host" / "Cargo.toml"
HOST = "pullman-host"
LANE = "pullman-lane"
# Tests point these at a stub, so no test of a command compiles the crate.
BINARY_ENVS = {HOST: "PULLMAN_HOST_BINARY", LANE: "PULLMAN_LANE_BINARY"}


def add_parser(sub: argparse._SubParsersAction) -> None:
    parser = sub.add_parser("host", help="serve every repo's board on one page")
    parser.add_argument(
        "--port", type=int, help="the port to serve on (default: 8699, else any free one)"
    )
    parser.add_argument("--no-open", action="store_true", help="print the URL without opening it")


def run(args: argparse.Namespace) -> int:
    binary = _binary(HOST)
    if not binary:
        return 1
    argv = [str(binary)]
    if args.port is not None:
        argv += ["--port", str(args.port)]
    if args.no_open:
        argv.append("--no-open")
    env = dict(os.environ)
    # A board the host starts runs on the interpreter running this, which has what it needs.
    env.setdefault("PULLMAN_PYTHON", sys.executable)
    try:
        # Replaces this process, so a signal reaches the host itself.
        os.execve(binary, argv, env)  # noqa: S606 - the host this clone builds
    except OSError as exc:
        _say(f"cannot run {binary}: {exc}")
    return 1


def run_lane(argv: list[str]) -> int:
    """Runs `pullman-lane` with `argv`, the words after `pullman lane`."""
    binary = _binary(LANE)
    if not binary:
        return 1
    try:
        # Replaces this process, so the queue ticket and the lane name the runner's own pid.
        os.execv(binary, [binary, *argv])  # noqa: S606 - the runner this clone builds
    except OSError as exc:
        _say(f"cannot run {binary}: {exc}")
    return 1


def problem() -> str | None:
    """Why this machine cannot build the host, or None when it can."""
    if not (platforms.is_darwin() or platforms.is_linux()):
        return "the host runs on macOS and Linux only"
    if not MANIFEST.is_file():
        return f"{MANIFEST} is missing. Run the host from a clone of Pullman."
    return desktop.rust_problem()


def _binary(name: str) -> str | None:
    """Returns the path of the crate's program `name`, compiling the crate if its code changed."""
    return os.environ.get(BINARY_ENVS[name]) or _build(name)


def _build(name: str) -> str | None:
    if why := problem():
        _say(f"cannot build the host: {why}")
        return None
    try:
        proc = subprocess.run(  # noqa: S603 - a fixed argv
            ["cargo", "build", "--release", "--quiet", "--manifest-path", str(MANIFEST)],
            check=False,
        )
    except OSError as exc:
        _say(f"cannot run cargo: {exc}")
        return None
    if proc.returncode != 0:
        _say(f"the host did not compile (exit {proc.returncode})")
        return None
    return str(MANIFEST.parent / "target" / "release" / name)


def _say(message: str) -> None:
    print(f"pullman: {message}", file=sys.stderr)
