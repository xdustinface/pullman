"""Command line: `python3 scripts/board [options]`.

Two modes. `--dump-state` prints one snapshot as JSON and exits, which is what
the tests assert against and what any other tool should read. Everything else
starts the server, prints the tokenised URL, and opens it.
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

import backends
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
    parser.add_argument(
        "--reclaim-stranded",
        action="store_true",
        help="end the sessions held by a backend this board is not using, then exit",
    )
    return parser


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    if args.reclaim_stranded:
        return _reclaim_stranded()
    try:
        cfg = config.load(args.config)
    except config.ConfigError as exc:
        print(f"board: {exc}", file=sys.stderr)
        return 2

    # Applied to the module rather than threaded through every `Tmux()`, because
    # the sessions engine is constructed in a dozen places and none of them has
    # the config. Done once here so it holds however the board was started —
    # including from the native shell, which Finder launches with no
    # environment at all, so an env-only knob never reaches it.

    # Before anything reads or writes, so no store resolves its own root and
    # none of them can disagree about where the board's memory lives. The
    # legacy root is the main checkout, where every store used to sit; its
    # contents are carried in once, on the first run against a new directory.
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


def _warn_stranded() -> None:
    """Say, at startup, what the previous backend still holds.

    Startup is the one moment this can be true: sessions only end up on a
    backend the board is not using when the board came back on another one.
    Said once and loudly rather than on every poll, and never acted on: the
    sessions are real work, and which of them to keep is the operator's call.
    """
    using = backends.current().kind
    for kind, held in backends.stranded().items():
        names = ", ".join(session.name for session in held)
        print(
            f"board: {len(held)} session(s) are held by the {kind} backend, which this "
            f"board ({using}) cannot show or end: {names}. They run until reclaimed: "
            "`python3 scripts/board --reclaim-stranded` ends them all.",
            file=sys.stderr,
        )


def _reclaim_stranded() -> int:
    using = backends.current().kind
    killed = backends.reclaim_stranded()
    if not killed:
        print(f"board: no sessions are held outside the {using} backend", file=sys.stderr)
        return 0
    for kind, names in killed.items():
        print(f"board: ended {len(names)} {kind} session(s): {', '.join(names)}", file=sys.stderr)
    return 0


# A stable token means one bookmarkable URL that survives a restart, instead of
# a fresh one to go and find every time the board comes back.
TOKEN_ENV = "PATCHLY_BOARD_TOKEN"
# The token is what stands between a page in this browser and a surface that can
# reorder builds and put a build on a phone, so a short one is refused outright
# rather than quietly accepted: a stable secret is guessable for as long as it
# lives, which is exactly the trade a per-launch token was avoiding.
TOKEN_MIN_LENGTH = 16


def _configured_token() -> str | None:
    """The operator's own token, or None to mint a fresh one for this launch."""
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


# How often the parent check runs when there is no pipe to block on. Only the
# fallback path pays it, and a stray board living a second longer than its app
# costs nothing, so this is deliberately unhurried.
PARENT_POLL_SECONDS = 2.0


def _watch_parent(httpd) -> None:
    """Stop the board when whatever launched it goes away.

    The native shell terminates this process on quit, and traps `SIGTERM` and
    `SIGINT` so a `kill` from a terminal cleans up the same way. None of that
    can run on `SIGKILL`, a force quit, or a crash — and the orphan that leaves
    behind is worse than a stray process. It keeps serving the board on its old
    port and keeps holding the state directory, so the next app start is
    refused and the user is left looking at a server from hours ago, restarting
    an app that cannot replace it.

    So the tie is made by the kernel instead of by cleanup code. The shell hands
    this process the read end of a pipe as its stdin and holds the write end for
    as long as it lives; when it dies for any reason at all, the kernel closes
    that end and the read below returns end-of-file. Nothing has to run in the
    parent for this to fire.

    The parent-pid poll is the fallback for a launch whose stdin is not that
    pipe (a terminal, or `/dev/null`), where end-of-file either never comes or
    comes at once. Being re-parented to `init` is the same orphaning seen from
    this side.
    """
    stdin = sys.stdin
    try:
        piped = stdin is not None and not stdin.isatty() and stdin.buffer.readable()
    except (AttributeError, ValueError, OSError):
        piped = False

    if piped:
        try:
            # Blocks with no wakeups until the parent's end closes. The board
            # never reads stdin for anything else, so a byte arriving is not
            # meaningful and end-of-file is the only signal.
            if stdin.buffer.read(1) != b"":
                return
        except (OSError, ValueError):
            pass
    else:
        while os.getppid() != 1:
            time.sleep(PARENT_POLL_SECONDS)

    print("board: the app that started this board is gone, stopping", file=sys.stderr, flush=True)
    # `shutdown` rather than an exit, so the serving loop unwinds through its own
    # `finally` and the socket and state lock are released the ordinary way.
    httpd.shutdown()


def _serve(board: Board, args: argparse.Namespace) -> int:
    try:
        token = _configured_token()
    except ValueError as exc:
        print(f"board: {exc}", file=sys.stderr)
        return 2

    # Claimed here rather than beside `state.adopt`, so `--dump-state` stays a
    # read-only one-shot that a running board never blocks. Only a board that
    # serves — and therefore reaps sessions and writes records — needs to be
    # the only one.
    # The adopted directory, not `cfg.state_dir`: `--state-dir` overrides the
    # config, and locking the one the config named would guard a directory this
    # board is not using.
    # The sessions first, then the records. The pool is the one that cannot be
    # moved out of the way by `--state-dir`, and it is the one whose loss is
    # not recoverable by restarting: a reaped session's process is gone.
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
    _warn_stranded()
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
        # Opening blocks on some platforms, and a browser that takes two seconds
        # to start must not delay the first poll.
        threading.Thread(target=webbrowser.open, args=(url,), daemon=True).start()
    if args.exit_with_parent:
        # Daemon, so it can never be what keeps a stopping board alive.
        threading.Thread(target=_watch_parent, args=(httpd,), daemon=True).start()
    try:
        httpd.serve_forever(poll_interval=0.2)
    except KeyboardInterrupt:
        print("\nboard: stopped", file=sys.stderr)
    finally:
        httpd.server_close()
    return 0
