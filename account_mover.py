"""Restarts sessions owed a move (see `account_moves`) one at a time, off the request thread."""

from __future__ import annotations

import threading
import time
from pathlib import Path

import account_moves
import backends
import platforms
import sessions
from actions.accounts import conversation_file, move_command, move_session
from actions.common import ActionError
from providers import UnreadableState

# A login ends rarely, so the process table is not read for it on every poll.
LOGIN_CHECK_SECONDS = 30.0


def advance_account_move(
    server, engine, live_sessions: list, facts: dict, waiting: dict
) -> dict | None:
    """Restarts the next session at rest onto the new account and returns the move's status.

    At most one restart starts per poll. Each one boots a Claude and replays its whole
    conversation, so many at once would load the machine.
    """
    rows = owe_login_restarts(server, engine, live_sessions)
    record = account_moves.pending()
    if record is None:
        server.move_waiting = {}
        return None
    owed = record["sessions"]
    if owed:
        by_name = {s.name: s for s in live_sessions}
        rows = rows or account_moves.process_table()
        repo_root = server.board.cfg.repo_root
        done: list[str] = []
        left: dict[str, str] = {}
        held: dict[str, str] = {}
        ready = None
        for name in owed:
            # Checked first: a relaunch kills the session before starting it again.
            if account_moves.is_moving(name):
                held[name] = "restarting now"
                continue
            sess = by_name.get(name)
            if sess is None or name not in facts:
                # Whatever reopens it starts a new Claude, which reads the new login.
                done.append(name)
                continue
            launched_in, root = engine.launched(name)
            ended = facts[name][0]
            # Only a Claude positively seen gone is settled, never on an unreadable table.
            if not ended and (rows is None or root is None):
                held[name] = "what is running in it could not be read"
                continue
            claude, busy_below = account_moves.claude_under(rows or [], root)
            term = server.terminals.get(name)
            try:
                command = launched_in and move_command(sess, launched_in, repo_root, None)
                transcript = command and conversation_file(sess, launched_in, repo_root)
            except UnreadableState as exc:
                held[name] = str(exc)
                continue
            stuck = account_moves.stuck(record, name, transcript or None)
            verdict, why = account_moves.decide(
                ended=ended,
                running_claude=claude is not None,
                conversation=bool(command),
                tree=bool(command) and command[1].is_dir(),
                reader=bool(term and term.has_readers),
                busy_below=busy_below,
                turn_open=account_moves.turn_open(transcript) if transcript else None,
                screen=facts[name][2],
                at_rest=waiting.get(name) is not None,
                stuck=stuck,
            )
            if verdict == account_moves.DONE:
                done.append(name)
            elif verdict == account_moves.LEAVE:
                left[name] = why
            elif verdict == account_moves.MOVE and ready is None:
                # Lets the move thread tell whether the session has woken since.
                size = transcript.stat().st_size if transcript.exists() else -1
                ready = (sess, launched_in, claude["command"], transcript, size, stuck)
            else:
                held[name] = why or "waiting for another session to finish moving"
        account_moves.settle(done=done, left=left)
        if ready is not None and not any(account_moves.is_moving(n) for n in owed):
            move_in_background(server, *ready[:5], repo_root, ready[5])
            held[ready[0].name] = "restarting now"
        server.move_waiting = held
        record = account_moves.pending() or record
    return {
        "reason": record.get("reason", account_moves.ACCOUNT),
        "account": record.get("account"),
        "at": record.get("at"),
        "total": record.get("total", 0),
        "moved": len(record.get("moved", [])),
        "left": record.get("left", []),
        # Not derivable: a session settled as done is in neither `moved` nor `left`.
        "owed": len(record.get("sessions", [])),
        "waiting": dict(server.move_waiting),
        "finished_at": record.get("finished_at"),
    }


def owe_login_restarts(server, engine, live_sessions: list) -> list[dict] | None:
    """Owes a restart to sessions older than the macOS login. Returns the table if read."""
    now = time.time()
    if now - server.login_checked_at < LOGIN_CHECK_SECONDS:
        return None
    server.login_checked_at = now
    rows = account_moves.process_table()
    login_at = rows and platforms.login_started(rows)
    if not login_at:
        return rows
    roots = {s.name: engine.launched(s.name)[1] for s in live_sessions}
    account_moves.owe_restart(account_moves.outlived_login(rows, roots, login_at), login_at)
    return rows


def move_in_background(
    server,
    sess,
    launched_in: Path,
    claude_command: str,
    transcript: Path,
    judged_size: int,
    repo_root: Path,
    stuck: bool = False,
) -> None:
    if not account_moves.claim(sess.name):
        return
    board = server.board
    term_manager = server.terminals

    def run() -> None:
        try:
            # Checked again: someone may have opened it since it was judged at rest.
            term = term_manager.get(sess.name)
            if term and term.has_readers:
                return
            # A background task's notification can start a turn after the verdict.
            # Killing it then would cut the turn off, so it stays owed for the next poll.
            if not account_moves.still_at_rest(transcript, judged_size, stuck):
                return
            # A bridge nobody is reading still holds the old pane open.
            term_manager.close(sess.name)
            move_session(backends.current(), sess, repo_root, launched_in, claude_command)
            account_moves.settle(moved=[sess.name])
        except (ActionError, sessions.SessionError, OSError) as exc:
            account_moves.settle(left={sess.name: f"the restart failed: {exc}"})
        finally:
            account_moves.release(sess.name)
            board.forget_sessions()

    threading.Thread(target=run, name="board-account-move", daemon=True).start()
