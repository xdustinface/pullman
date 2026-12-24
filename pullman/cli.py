"""Command line for the board.

`--dump-state` prints one snapshot as JSON and exits. Otherwise the board starts
the server, prints the tokenised URL and opens it. A first word from
`commands.NAMES` runs that subcommand instead.
"""

from __future__ import annotations

import argparse
import contextlib
import errno
import json
import os
import signal
import sys
import threading
import time
import webbrowser
from collections.abc import Callable
from pathlib import Path

from . import backends, commands, config, restart, server, state, todos, welcome
from .providers import write_text
from .snapshot import Board


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="pullman",
        description="A local ops board: build lanes, the queue, worktrees and the merge queue.",
        epilog=f"commands: {', '.join(commands.NAMES)}. Run `pullman <command> --help` for one.",
    )
    commands.add_config_args(parser)
    parser.add_argument(
        "--port",
        type=int,
        help="port to bind on loopback, 0 for any free one (default: port in the config, else "
        f"one derived from the board's name in {server.PORT_RANGE[0]}-{server.PORT_RANGE[-1]}, "
        "or the next free one there)",
    )
    _add_serving_args(parser)
    parser.add_argument(
        "--dump-state",
        action="store_true",
        help="print one snapshot as JSON and exit, refreshing every provider first",
    )
    parser.add_argument(
        "--once",
        action="store_true",
        help="serve a single request, then exit (for scripted one-shot fetches)",
    )
    parser.add_argument("--indent", type=int, default=2, help="--dump-state indentation")
    return parser


def _add_serving_args(parser: argparse.ArgumentParser) -> None:
    parser.add_argument("--no-open", action="store_true", help="do not open a browser")
    parser.add_argument(
        "--exit-with-parent",
        action="store_true",
        help="stop when the process that started this one goes away (used by the native shell)",
    )


def build_setup_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="pullman setup",
        description="Set Pullman up in the browser: GitHub, the repos to work on and the accounts. "
        "`pullman` opens it by itself in a folder nothing configures, when run in a terminal.",
    )
    parser.add_argument("--port", type=int, help="port to bind on loopback, 0 for any free one")
    _add_serving_args(parser)
    return parser


def main(argv: list[str] | None = None) -> int:
    argv = sys.argv[1:] if argv is None else argv
    if argv and argv[0] == commands.SETUP:
        args = build_setup_parser().parse_args(argv[1:])
        restart.adopt()
        # It names one file for every repo, and each repo picked gets a config of its own.
        os.environ.pop(config.CONFIG_ENV, None)
        return _set_up(args)
    if argv and argv[0] in commands.NAMES:
        return commands.main(argv)
    args = build_parser().parse_args(argv)
    restart.adopt()
    try:
        cfg = config.load(args.config)
    except config.NoConfig as exc:
        if args.dump_state or args.once or not _watched(args):
            print(f"pullman: {exc}", file=sys.stderr)
            return 2
        return _set_up(args)
    except config.ConfigError as exc:
        print(f"pullman: {exc}", file=sys.stderr)
        return 2

    state_dir = commands.state_dir_of(cfg, args.state_dir)
    # Before the pool lock, which would otherwise create the root with the umask.
    try:
        if state.private_dir(state.state_root()):
            print(f"pullman: made {state.state_root()} private (mode 0700)", file=sys.stderr)
    except OSError as exc:
        print(f"pullman: cannot use the state directory: {exc}", file=sys.stderr)
        return 2
    # Claimed only when serving, so `--dump-state` is never blocked by a running board.
    # The session pool is locked before the state directory is adopted: `--state-dir`
    # cannot move it, and a reaped session cannot be recovered.
    if not args.dump_state:
        try:
            state.hold_pool(cfg.name)
        except state.AlreadyRunning as exc:
            print(f"pullman: {exc.explain()}", file=sys.stderr)
            return 3
        except OSError as exc:
            print(f"pullman: cannot use the state directory: {exc}", file=sys.stderr)
            return 2

    # Before anything reads or writes, so every store resolves the same root.
    try:
        report = state.adopt(state_dir)
    except OSError as exc:
        print(f"pullman: cannot use the state directory: {exc}", file=sys.stderr)
        return 2
    print(f"pullman: state in {report.dir}", file=sys.stderr)
    if report.tightened:
        print(f"pullman: made {report.dir} private (mode 0700)", file=sys.stderr)

    board = Board(cfg)
    try:
        if args.dump_state:
            dumped = board.snapshot(blocking=True)
            json.dump(dumped, sys.stdout, indent=args.indent or None, sort_keys=True)
            sys.stdout.write("\n")
            return 0
        return _serve(board, args)
    except restart.Restart as again:
        # After the server and the board let go of the port, the locks and the cache.
        board.close()
        try:
            restart.replace(again)
        except OSError as exc:
            print(f"pullman: the board could not restart: {exc}", file=sys.stderr)
        return 1
    except _Terminated:
        return _die(board.close)
    finally:
        board.close()


def _watched(args: argparse.Namespace) -> bool:
    """Whether someone sees a setup that this launch opens without being asked.

    A terminal has a person at it, and the desktop app shows the page of the process it
    starts. Any other launcher, such as the host, would leave the setup running unseen.
    """
    if args.exit_with_parent:
        return True
    try:
        return sys.stdin is not None and sys.stdin.isatty()
    except ValueError:
        return False


def _set_up(args: argparse.Namespace) -> int:
    """Serves the guided setup until it becomes the first repo's board."""
    try:
        configured = _configured_token()
    except ValueError as exc:
        print(f"pullman: {exc}", file=sys.stderr)
        return 2
    try:
        httpd = welcome.serve(args.port, configured, Path.cwd())
    except OSError as exc:
        print(f"pullman: no port for the setup page ({exc.strerror})", file=sys.stderr)
        return 2
    print(f"pullman: setup on {httpd.url}", file=sys.stderr)
    try:
        return _run(httpd, args, configured)
    except restart.Restart as again:
        httpd.welcome.close()
        try:
            os.chdir(httpd.folder)
            again.env[restart.LAUNCH_ENV] = json.dumps(welcome.launcher())
            if args.exit_with_parent:
                again.argv.append("--exit-with-parent")
            restart.replace(again)
        except OSError as exc:
            print(f"pullman: the board could not start: {exc}", file=sys.stderr)
        return 1
    except _Terminated:
        return _die(httpd.welcome.close)
    finally:
        httpd.welcome.close()


def _die(close: Callable[[], None]) -> int:
    """Ends on the `SIGTERM` that arrived, after `close`.

    A normal exit would wait for every read in flight, which can outlast `pullman stop`.
    """
    signal.signal(signal.SIGTERM, signal.SIG_DFL)
    close()
    os.kill(os.getpid(), signal.SIGTERM)
    return 1


# A stable token keeps one bookmarkable URL across restarts.
TOKEN_ENV = "PULLMAN_TOKEN"  # noqa: S105 - a variable name, not a secret
# A stable token is guessable for as long as it lives, so a short one is refused.
TOKEN_MIN_LENGTH = 16


def _configured_token() -> str | None:
    """Returns the operator's own token, or None to mint a fresh one for this launch."""
    token = os.environ.get(TOKEN_ENV, "").strip()
    if not token:
        return None
    if len(token) < TOKEN_MIN_LENGTH:
        raise ValueError(
            f"{TOKEN_ENV} is only {len(token)} characters. "
            f"It guards a surface that can start builds, so it needs at least "
            f"{TOKEN_MIN_LENGTH}. Generate one with: python3 -c "
            "'import secrets; print(secrets.token_urlsafe(24))'"
        )
    return token


# Parent poll interval when stdin is not a pipe to block on.
PARENT_POLL_SECONDS = 2.0
# Read on import, so a parent that dies during startup still reads as a change.
LAUNCH_PARENT = os.getppid()


def _watch_parent(httpd) -> None:
    """Stops the board when the process that launched it goes away.

    The native shell passes a pipe as stdin and holds its write end, so the kernel
    signals end-of-file even when the shell dies by `SIGKILL` or a crash. An orphaned
    board would keep the port and the state lock and refuse the next launch.

    Without that pipe, any change of parent pid counts, since the new parent may be
    launchd, init or a `systemd --user`.
    """
    stdin = sys.stdin
    try:
        piped = stdin is not None and not stdin.isatty() and stdin.buffer.readable()
    except (AttributeError, ValueError, OSError):
        piped = False

    if piped:
        try:
            # Any byte means stdin is not the shell's pipe, so the watch ends quietly.
            if stdin.buffer.read(1) != b"":
                return
        except (OSError, ValueError):
            pass
    else:
        while os.getppid() == LAUNCH_PARENT and LAUNCH_PARENT != 1:
            time.sleep(PARENT_POLL_SECONDS)

    # The app read this stderr and died with it, so the note can fail to land.
    with contextlib.suppress(OSError):
        print(
            "pullman: the app that started this board is gone, stopping",
            file=sys.stderr,
            flush=True,
        )
    # Not an exit, so the serving loop's `finally` releases the socket and state lock.
    httpd.shutdown()


class _Terminated(KeyboardInterrupt):
    """Raised by `SIGTERM`, so the board cleans up before it ends."""


def _terminate(*_: object) -> None:
    raise _Terminated


def _recorded_config(
    source: Path | None, explicit: str | None, checkout: Path
) -> tuple[Path | None, bool]:
    """Returns the config file the board's sessions must be told about, or None.

    That is a file `--config` or `PULLMAN_CONFIG` named, or a `source` that a lookup from
    `checkout` misses, since a found file's `repo_root` can name another repo. The second
    value is whether it is a found personal file, which is the whole config.
    """
    named = config.named_path(explicit)
    if named or source is None:
        return named, False
    found = commands.config_read(checkout)
    if found and found.resolve() == source.resolve():
        return None, False
    tried = config.candidate_paths(None, Path.cwd())
    return source, any(path == source and repo is not None for path, repo in tried)


def _serve(board: Board, args: argparse.Namespace) -> int:
    try:
        configured = _configured_token()
    except ValueError as exc:
        print(f"pullman: {exc}", file=sys.stderr)
        return 2
    token = configured or restart.kept_token()

    checkout = todos.main_checkout(board.cfg.repo_root)
    restart.settle(checkout)
    recorded, config_alone = _recorded_config(board.cfg.source, args.config, checkout)
    # Locks the adopted directory, which `--state-dir` may have moved from `cfg.state_dir`.
    try:
        state.hold(
            todos.state_dir(),
            board.cfg.name,
            checkout,
            home=restart.home(),
            launch_home=restart.launch_home(),
            repo=board.cfg.github.repo if board.cfg.github else None,
            config=recorded,
            config_alone=config_alone,
        )
    except state.AlreadyRunning as exc:
        print(f"pullman: {exc.explain()}", file=sys.stderr)
        return 3
    # Not `restart.home()`, which can be a worktree the board is only trying out.
    code = f"{restart.launch_home()}\n{sys.executable}\n"
    try:
        write_text(todos.state_dir() / state.LAUNCH_CODE_FILE, code)
    except OSError as exc:
        print(f"pullman: sessions may not find this Pullman: {exc}", file=sys.stderr)

    port = board.cfg.port if args.port is None else args.port
    try:
        httpd = server.serve(board, port, once=args.once, token=token)
    except OSError as exc:
        if exc.errno in (errno.EADDRINUSE, errno.EACCES):
            first, last = server.PORT_RANGE[0], server.PORT_RANGE[-1]
            tried = f"port {port} is not" if port is not None else f"no port {first}-{last} is"
            print(
                f"pullman: {tried} available ({exc.strerror}). Pass --port to pick another one.",
                file=sys.stderr,
            )
            return 2
        raise

    url = httpd.url
    preferred = server.default_ports(board.cfg.name)[0]
    if port is None and httpd.server_address[1] != preferred:
        print(
            f"pullman: port {preferred} is taken, so the board took the next free one",
            file=sys.stderr,
        )
    if not backends.current().available():
        print(f"pullman: {backends.NO_ZMX}.", file=sys.stderr)
    state.note_url(url)
    print(f"pullman: {board.cfg.name} on {url}", file=sys.stderr)
    return _run(httpd, args, configured)


def _run(httpd: server.LocalServer, args: argparse.Namespace, configured: str | None) -> int:
    """Opens the page and serves until stopped. Raises `Restart` when the server asks."""
    if configured:
        print(
            f"pullman: the token comes from {TOKEN_ENV}, so this URL keeps working across "
            "restarts.",
            file=sys.stderr,
        )
    else:
        print(
            "pullman: the token is per launch, so this URL stops working when the board does. "
            f"Set {TOKEN_ENV} to a secret of your own to keep one URL.",
            file=sys.stderr,
        )
    if not args.no_open:
        # Opening blocks on some platforms, and must not delay the first poll.
        threading.Thread(target=webbrowser.open, args=(httpd.url,), daemon=True).start()
    if args.exit_with_parent:
        threading.Thread(target=_watch_parent, args=(httpd,), daemon=True).start()
    signal.signal(signal.SIGTERM, _terminate)
    try:
        httpd.serve_forever(poll_interval=0.2)
    except KeyboardInterrupt as exc:
        print("\npullman: stopped", file=sys.stderr)
        if isinstance(exc, _Terminated):
            raise
    finally:
        httpd.server_close()
    if httpd.restart is not None:
        argv, where = httpd.restart
        raise restart.Restart(argv, restart.environment(httpd.token), where)
    return 0
