"""`pullman app build` and `pullman app open`: this repo's board as a desktop app.

The build is `shell/tauri/build.sh`, run for the repo the command runs in. With `--host` it
builds the one app for every repo instead, which runs the host and opens a window per repo.
"""

from __future__ import annotations

import argparse
import os
import shutil
import subprocess
import sys
from pathlib import Path

from . import platforms

BUILD_SCRIPT = Path(__file__).resolve().parent / "shell" / "tauri" / "build.sh"
# Tests point this at a stub, so no test ever compiles the shell.
SCRIPT_ENV = "PULLMAN_APP_BUILD_SCRIPT"
TAURI_INSTALL = "cargo install tauri-cli --version '^2' --locked"


def add_parser(sub: argparse._SubParsersAction) -> None:
    parser = sub.add_parser("app", help="build or open this repo's board as a native app")
    actions = parser.add_subparsers(dest="app_command", required=True)
    build = actions.add_parser("build", help="build the app for the repo this runs in")
    build.add_argument("--open", action="store_true", help="open the app once it is built")
    opener = actions.add_parser("open", help="open the app built for the repo this runs in")
    for command in (build, opener):
        command.add_argument(
            "--host",
            action="store_true",
            help="the one app for every repo on this machine, instead of this repo's",
        )
        command.add_argument(
            "--out",
            help="the directory the app is built into (default: $PULLMAN_APP_OUT, else a "
            "build directory beside the build script)",
        )


def run(args: argparse.Namespace) -> int:
    env = dict(os.environ)
    # The interpreter running this has what the board needs, so the app runs on it too.
    env.setdefault("PULLMAN_PYTHON", sys.executable)
    if args.out:
        env["PULLMAN_APP_OUT"] = str(Path(args.out).expanduser().resolve())
    # What the build script builds: this repo's app, or the host's.
    target = "--host" if args.host else str(Path.cwd())
    if args.app_command == "build":
        return _build(env, target, args.open)
    return _open_built(env, target)


def _say(message: str) -> None:
    print(f"pullman: {message}", file=sys.stderr)


def script() -> Path:
    return Path(os.environ.get(SCRIPT_ENV) or BUILD_SCRIPT)


def rust_problem() -> str | None:
    """Why this machine cannot compile Rust, or None when it can."""
    if shutil.which("cargo") is None:
        return "Rust is not installed (cargo is not on PATH). Install it from https://rustup.rs"
    return None


def build_problem() -> str | None:
    """Why this machine cannot build the app, or None when it can."""
    if not (platforms.is_darwin() or platforms.is_linux()):
        return "the app builds on macOS and Linux only"
    if not script().is_file():
        return f"{script()} is missing. Build the app from a clone of Pullman."
    if problem := rust_problem():
        return problem
    # From the shell's own directory, so a project's pinned rust-toolchain.toml plays no part.
    if not _succeeds(["cargo", "tauri", "--version"], cwd=script().parent):
        return f"the Tauri CLI is missing. Install it with: {TAURI_INSTALL}"
    if platforms.is_darwin() and not _succeeds(["xcode-select", "-p"]):
        return "the Xcode command line tools are missing. Install them with: xcode-select --install"
    if platforms.is_linux() and not _succeeds(["pkg-config", "--exists", "webkit2gtk-4.1"]):
        return (
            "the WebKitGTK 4.1 development packages are missing "
            "(libwebkit2gtk-4.1-dev on Debian and Ubuntu)"
        )
    return None


def _succeeds(argv: list[str], cwd: Path | None = None) -> bool:
    try:
        proc = subprocess.run(  # noqa: S603 - a fixed argv
            argv, cwd=cwd, capture_output=True, timeout=60, check=False
        )
    except (OSError, subprocess.SubprocessError):
        return False
    return proc.returncode == 0


def _app_path(env: dict[str, str], target: str) -> Path | None:
    """Where the build puts the app, read from the build script's dry run."""
    try:
        proc = subprocess.run(  # noqa: S603 - the shipped build script
            ["bash", str(script()), "--dry-run", target],
            env=env,
            capture_output=True,
            text=True,
            timeout=60,
            check=False,
        )
    except (OSError, subprocess.SubprocessError) as exc:
        _say(f"cannot run {script()}: {exc}")
        return None
    if proc.returncode != 0:
        sys.stderr.write(proc.stderr)
        return None
    for line in proc.stdout.splitlines():
        if line.startswith("app:"):
            return Path(line.removeprefix("app:").strip())
    _say(f"{script()} --dry-run named no app")
    return None


def _build(env: dict[str, str], target: str, then_open: bool) -> int:
    problem = build_problem()
    if problem:
        _say(f"cannot build the app: {problem}")
        return 1
    app = _app_path(env, target)
    if app is None:
        return 1
    try:
        proc = subprocess.run(  # noqa: S603 - the shipped build script
            ["bash", str(script()), target], env=env, check=False
        )
    except OSError as exc:
        _say(f"cannot run {script()}: {exc}")
        return 1
    if proc.returncode != 0:
        _say(f"the build failed (exit {proc.returncode})")
        return 1
    if not app.exists():
        _say(f"the build finished, but {app} is not there")
        return 1
    print(f"pullman: the app is at {app}")
    return _launch(app) if then_open else 0


def _open_built(env: dict[str, str], target: str) -> int:
    app = _app_path(env, target)
    if app is None:
        return 1
    if not _launchable(app).exists():
        build = "pullman app build --host" if target == "--host" else "pullman app build"
        _say(f"{app} is not built yet. Run `{build}`.")
        return 1
    return _launch(app)


def _launchable(app: Path) -> Path:
    """The file that starts the app. On Linux the build makes a .deb and an AppImage."""
    return app.with_suffix(".AppImage") if app.suffix == ".deb" else app


def _launch(app: Path) -> int:
    target = _launchable(app)
    try:
        if platforms.is_darwin():
            proc = subprocess.run(  # noqa: S603 - the app this repo's build made
                ["open", str(target)], capture_output=True, text=True, timeout=30, check=False
            )
            if proc.returncode != 0:
                _say(f"cannot open {target}: {proc.stderr.strip() or proc.returncode}")
                return 1
        else:
            # An AppImage runs until its window closes, so it is left to run on its own.
            subprocess.Popen(  # noqa: S603 - the app this repo's build made
                [str(target)],
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                start_new_session=True,
            )
    except (OSError, subprocess.SubprocessError) as exc:
        _say(f"cannot open {target}: {exc}")
        return 1
    print(f"pullman: opened {target}")
    return 0
