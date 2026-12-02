"""Command line for the board.

`--dump-state` prints one snapshot as JSON and exits. Otherwise the board starts
the server, prints the tokenised URL and opens it.
"""

from __future__ import annotations

import argparse
import errno
import json
import os
import sys
import threading
import time
import webbrowser
from pathlib import Path

import config
import server
import state
import todos
from snapshot import Board

DEFAULT_PORT = 8787


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="board",
        description="A local ops board: build lanes, the queue, worktrees and the merge queue.",
    )
    parser.add_argument(
        "--config", help="path to a .board.toml (default: search from the repo root)"
    )
    parser.add_argument(
        "--state-dir",
        help="where the board keeps saved prompts, conversation ids, verdicts and gate "
        "logs (default: [state] dir in .board.toml, else ~/.local/state/ops-board/<name>)",
    )
    parser.add_argument("--port", type=int, default=DEFAULT_PORT, help="port to bind on loopback")
    parser.add_argument("--no-open", action="store_true", help="do not open a browser")
    parser.add_argument(
        "--exit-with-parent",
        action="store_true",
        help="stop when the process that started this one goes away (used by the native shell)",
    )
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


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    try:
        cfg = config.load(args.config)
    except config.ConfigError as exc:
        print(f"board: {exc}", file=sys.stderr)
        return 2

    # Before anything reads or writes, so every store resolves the same root. Old
    # stores in the main checkout are carried in once, on the first run.
    try:
        report = state.adopt(
            Path(os.path.expanduser(args.state_dir)) if args.state_dir else cfg.state_dir,
            legacy_root=todos.main_checkout(cfg.repo_root),
        )
    except OSError as exc:
        print(f"board: cannot use the state directory: {exc}", file=sys.stderr)
        return 2
    print(f"board: state in {report.dir}", file=sys.stderr)
    if report.carried:
        print(
            f"board: carried forward {', '.join(report.carried)} from "
            f"{todos.main_checkout(cfg.repo_root)}",
            file=sys.stderr,
        )

    board = Board(cfg)
    try:
        if args.dump_state:
            dumped = board.snapshot(blocking=True)
            json.dump(dumped, sys.stdout, indent=args.indent or None, sort_keys=True)
            sys.stdout.write("\n")
            return 0
        return _serve(board, args)
    finally:
        board.close()


# A stable token keeps one bookmarkable URL across restarts.
TOKEN_ENV = "PATCHLY_BOARD_TOKEN"  # noqa: S105 - a variable name, not a secret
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

    print("board: the app that started this board is gone, stopping", file=sys.stderr, flush=True)
    # Not an exit, so the serving loop's `finally` releases the socket and state lock.
    httpd.shutdown()


def _serve(board: Board, args: argparse.Namespace) -> int:
    try:
        token = _configured_token()
    except ValueError as exc:
        print(f"board: {exc}", file=sys.stderr)
        return 2

    # Claimed only when serving, so `--dump-state` is never blocked by a running board.
    # Locks the adopted directory, which `--state-dir` may have moved from `cfg.state_dir`.
    # The session pool is locked first: `--state-dir` cannot move it, and a reaped
    # session cannot be recovered.
    try:
        state.hold_pool(board.cfg.name)
        state.hold(todos.state_dir())
    except state.AlreadyRunning as exc:
        print(f"board: {exc.explain()}", file=sys.stderr)
        return 3

    try:
        httpd = server.serve(board, args.port, once=args.once, token=token)
    except OSError as exc:
        if exc.errno in (errno.EADDRINUSE, errno.EACCES):
            print(
                f"board: port {args.port} is not available ({exc.strerror}). "
                "Pass --port to pick another one.",
                file=sys.stderr,
            )
            return 2
        raise

    url = httpd.url
    state.note_url(url)
    print(f"board: {board.cfg.name} on {url}", file=sys.stderr)
    if token:
        print(
            f"board: the token comes from {TOKEN_ENV}, so this URL keeps working across restarts.",
            file=sys.stderr,
        )
    else:
        print(
            "board: the token is per launch, so this URL stops working when the board does. "
            f"Set {TOKEN_ENV} to a secret of your own to keep one URL.",
            file=sys.stderr,
        )
    if not args.no_open:
        # Opening blocks on some platforms, and must not delay the first poll.
        threading.Thread(target=webbrowser.open, args=(url,), daemon=True).start()
    if args.exit_with_parent:
        threading.Thread(target=_watch_parent, args=(httpd,), daemon=True).start()
    try:
        httpd.serve_forever(poll_interval=0.2)
    except KeyboardInterrupt:
        print("\nboard: stopped", file=sys.stderr)
    finally:
        httpd.server_close()
    return 0
