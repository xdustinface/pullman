"""Restarting live sessions onto the Claude account switched to.

The record of what is owed lives in `account_moves`. This is the pass the
workflow poll runs over it: which session is at rest and may be restarted now,
and the restart itself, one at a time and off the request thread.
"""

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

# How often sessions are checked for having outlived the macOS login. A login
# ends a few times a month, so checking on every poll would read the whole
# process table every two seconds to find nothing.
LOGIN_CHECK_SECONDS = 30.0


def advance_account_move(
    server, engine, live_sessions: list, facts: dict, waiting: dict
) -> dict | None:
    """Move the next session that is at rest onto the account switched to.

    Rides the workflow poll because it already holds every fact the decision
    needs, read once: whether each Claude has exited, what is on its screen,
    and how long it has been at rest. One session is restarted at a time, off
    the request thread. Restarting a Claude costs a boot and a replay of its
    whole conversation, and sixty of those at once on a machine already busy
    enough to be switching accounts is exactly the load this board exists to
    warn about. One at a time, a poll apart, spreads them out.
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
            # First, because a relaunch kills the session before it starts
            # it again, and a poll in that gap finds no session at all.
            if account_moves.is_moving(name):
                held[name] = "restarting now"
                continue
            sess = by_name.get(name)
            if sess is None or name not in facts:
                # Ended somewhere the board did not watch. Whatever reopens
                # it starts a Claude, which reads the new login.
                done.append(name)
                continue
            launched_in, root = engine.launched(name)
            ended = facts[name][0]
            # Only a Claude positively seen to be gone is settled. A table or
            # a root that could not be read says nothing either way.
            if not ended and (rows is None or root is None):
                held[name] = "what is running in it could not be read"
                continue
            claude, busy_below = account_moves.claude_under(rows or [], root)
            term = server.terminals.get(name)
            command = launched_in and move_command(sess, launched_in, repo_root, None)
            transcript = command and conversation_file(sess, launched_in, repo_root)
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
                # The size it was judged at rest at, so the thread that
                # kills it can tell whether it has woken since.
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
        # Counted rather than derived from the rest: a session settled as
        # done (it exited, or ran no Claude) is in neither `moved` nor `left`.
        "owed": len(record.get("sessions", [])),
        "waiting": dict(server.move_waiting),
        "finished_at": record.get("finished_at"),
    }


def owe_login_restarts(server, engine, live_sessions: list) -> list[dict] | None:
    """Owe a restart to every session started before the current macOS login.

    Returns the process table when it was read, so the move that follows
    reuses it rather than reading it again.
    """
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
            # Checked again at the last moment: somebody may have opened it
            # in the poll since it was judged at rest.
            term = term_manager.get(sess.name)
            if term and term.has_readers:
                return
            # And whether it has woken. The verdict is a poll old, and a
            # background task's notification can start a turn inside that
            # gap; killing it then cuts the turn off mid-call, which is what
            # every interrupted move had in common. It stays owed, and the
            # next poll judges it afresh.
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
