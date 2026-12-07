"""Restarts sessions owed a move (see `account_moves`) one at a time, off the request thread."""

from __future__ import annotations

import threading
import time
from pathlib import Path

from . import account_auto, account_moves, agents, backends, platforms, sessions, workflow
from .actions.accounts import conversation_file, move_command, move_session
from .actions.claude import CLAUDE_BOOT_TIMEOUT
from .actions.common import ActionError
from .providers import UnreadableState

# A login ends rarely, so the process table is not read for it on every poll.
LOGIN_CHECK_SECONDS = 30.0
# Polls follow each other at once, so transcripts are checked for a usage limit less often.
LIMIT_CHECK_SECONDS = 10.0

CARRY_ON_PROMPT = (
    "Your last turn was cut off by the Claude account's usage limit. You are on a fresh account"
    " now. Check where you were and carry on with what was interrupted, restarting any subagent"
    " or workflow that died with it."
)


def advance_account_move(
    server, engine, live_sessions: list, facts: dict, waiting: dict
) -> dict | None:
    """Restarts the next session at rest onto the new account and returns the move's status.

    At most one restart starts per poll. Each one boots a Claude and replays its whole
    conversation, so many at once would load the machine.
    """
    rows = owe_login_restarts(server, engine, live_sessions)
    rows = adopt_outside_switch(server, engine, live_sessions, rows)
    rows = find_cut_off(server, engine, live_sessions, facts, rows)
    account_auto.consider(
        server, limit_hit=account_auto.CUT_ACTIVE in server.account_watch.cut_off.values()
    )
    record = account_moves.pending()
    if record is None:
        server.move_waiting = {}
        return None
    # Only while the last scan still finds it cut off: a prompt typed into it since clears it.
    cut_off = set(record.get("cut_off", [])) & {
        name
        for name, where in server.account_watch.cut_off.items()
        if where == account_auto.CUT_PREVIOUS
    }
    # A session cut off by a limit is stalled, so it goes first.
    owed = sorted(record["sessions"], key=lambda name: name not in cut_off)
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
                cut_off=name in cut_off,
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
            move_in_background(
                server, *ready[:5], repo_root, ready[5], carry_on=ready[0].name in cut_off
            )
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
        "unprompted": record.get("unprompted", []),
    }


def adopt_outside_switch(server, engine, live_sessions: list, rows: list[dict] | None):
    """Owes a move to the sessions a switch this board did not make left on the old account.

    The account tool reports the last switch by anyone: a terminal, or another board. Only
    sessions whose process started before it are owed one. Returns the process table if read.
    """
    status = account_auto.cached_status(server)
    at = status and status.get("switched_at")
    if not at:
        return rows
    own = account_moves.last_switch()
    if own is not None and at <= own["at"]:
        return rows
    rows = rows or account_moves.process_table()
    if rows is None:
        # Which sessions predate it cannot be told yet, so the next poll tries again.
        return rows
    roots = {s.name: engine.launched(s.name)[1] for s in live_sessions}
    account = status.get("switched_to") or status.get("active")
    if account_moves.adopt_switch(at, account, account_moves.started_before(rows, roots, at)):
        print(f"board: took on a switch to {account} made outside this board", flush=True)
    return rows


def find_cut_off(server, engine, live_sessions: list, facts: dict, rows: list[dict] | None):
    """Finds the sessions a usage limit cut off, and owes a move to those on the old account.

    A limit error older than the Claude running now was cleared by a restart since, so the
    session is not cut off. A Codex session is only reported, since the board switches only
    Claude's account. Returns the process table if read.
    """
    watch = server.account_watch
    now = time.time()
    if now - watch.limits_checked_at < LIMIT_CHECK_SECONDS:
        return rows
    watch.limits_checked_at = now
    repo_root = server.board.cfg.repo_root
    hits: dict[str, tuple[int | None, float]] = {}
    cut: dict[str, str] = {}
    for sess in live_sessions:
        if sess.name not in facts or facts[sess.name][0]:
            continue
        try:
            cid = workflow.claude_id(sess.pr, sess.kind)
        except UnreadableState:
            continue
        if agents.of_conversation(cid) == agents.CODEX:
            rollout = agents.codex_rollout(cid)
            if rollout and account_moves.limit_hit(rollout, agents.CODEX):
                cut[sess.name] = account_auto.CUT_CODEX
            continue
        launched_in, root = engine.launched(sess.name)
        try:
            transcript = launched_in and conversation_file(sess, launched_in, repo_root)
        except UnreadableState:
            continue
        hit = transcript and account_moves.limit_hit(transcript)
        if hit:
            hits[sess.name] = (root, hit[0])
    if not hits:
        watch.cut_off = cut
        return rows
    rows = rows or account_moves.process_table()
    switch = account_moves.last_switch()
    for name, (root, hit_at) in hits.items():
        claude, _ = account_moves.claude_under(rows or [], root)
        started = claude and claude.get("started")
        if started is None:
            cut[name] = account_auto.CUT_UNKNOWN
        elif hit_at >= started:
            cut[name] = (
                account_auto.CUT_PREVIOUS
                if switch is not None and started < switch["at"]
                else account_auto.CUT_ACTIVE
            )
    account_moves.owe_revival(
        [name for name, where in cut.items() if where == account_auto.CUT_PREVIOUS]
    )
    watch.cut_off = cut
    return rows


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
    account_moves.owe_restart(account_moves.started_before(rows, roots, login_at), login_at)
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
    carry_on: bool = False,
) -> None:
    """Restarts one session onto the new account, and with `carry_on` tells it to carry on.

    The session stays claimed until the prompt is typed, so nothing else types into it first.
    """
    if not account_moves.claim(sess.name):
        return
    board = server.board
    term_manager = server.terminals

    def run() -> None:
        try:
            # Checked again: someone may have opened it since it was judged at rest. A session
            # the limit cut off moves while read, since it is stalled until it does.
            term = term_manager.get(sess.name)
            if term and term.has_readers and not carry_on:
                return
            # A background task's notification can start a turn after the verdict.
            # Killing it then would cut the turn off, so it stays owed for the next poll.
            if not account_moves.still_at_rest(transcript, judged_size, stuck):
                return
            # A bridge nobody is reading still holds the old pane open.
            term_manager.close(sess.name)
            engine = backends.current()
            move_session(engine, sess, repo_root, launched_in, claude_command)
            account_moves.settle(moved=[sess.name])
            if carry_on:
                engine.wait_until_ready(sess.name, CLAUDE_BOOT_TIMEOUT)
                if not engine.send_prompt(sess.name, CARRY_ON_PROMPT):
                    account_moves.note_unprompted(sess.name)
        except (ActionError, sessions.SessionError, OSError) as exc:
            account_moves.settle(left={sess.name: f"the restart failed: {exc}"})
        finally:
            account_moves.release(sess.name)
            board.forget_sessions()

    threading.Thread(target=run, name="board-account-move", daemon=True).start()
