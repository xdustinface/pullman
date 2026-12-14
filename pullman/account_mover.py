"""Restarts sessions owed a move (see `account_moves`) one at a time, off the request thread."""

from __future__ import annotations

import threading
import time
from pathlib import Path

from . import account_moves, account_watch, agents, backends, platforms, sessions, workflow
from .accounts import checks, store
from .accounts import name as account_name
from .actions.accounts import conversation_file, move_conversation, move_session
from .actions.claude import CLAUDE_BOOT_TIMEOUT
from .actions.common import ActionError
from .actions.pr_sessions import reopen, resume_launch, send_to_driver
from .agent_driver import BUSY_STATES, AgentError, log_path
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

    `live_sessions` holds terminal and driver sessions, and `facts` covers the terminal ones.
    At most one restart starts per poll. Each one boots a Claude and replays its whole
    conversation, so many at once would load the machine.
    """
    rows = owe_login_restarts(server, engine, live_sessions)
    rows = adopt_outside_switch(server, engine, live_sessions, rows)
    rows = find_cut_off(server, engine, live_sessions, facts, rows)
    record = account_moves.pending()
    if record is None:
        server.move_waiting = {}
        return None
    # Only while the last scan still finds it cut off: a prompt typed into it since clears it.
    cut_off = set(record.get("cut_off", [])) & {
        name
        for name, where in server.account_watch.cut_off.items()
        if where == account_watch.CUT_PREVIOUS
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
            driver = _driver(server, name, facts)
            # Codex's login is not the board's to switch.
            if sess is None or (driver is None and name not in facts) or _codex(driver):
                # Whatever reopens it starts a new Claude, which reads the new login.
                done.append(name)
                continue
            launched_in, root = _launched(server, engine, name, driver)
            ended = driver is None and facts[name][0]
            # Only a Claude positively seen gone is settled, never on an unreadable table.
            if not ended and (rows is None or root is None):
                held[name] = "what is running in it could not be read"
                continue
            claude, busy_below = account_moves.claude_under(rows or [], root)
            term = server.terminals.get(name)
            try:
                found = launched_in and move_conversation(sess, launched_in, repo_root)
                transcript = found and conversation_file(sess, launched_in, repo_root)
            except UnreadableState as exc:
                held[name] = str(exc)
                continue
            stuck = account_moves.stuck(record, name, transcript or None)
            verdict, why = account_moves.decide(
                ended=ended,
                running_claude=claude is not None,
                conversation=bool(found),
                tree=bool(found) and found[1].is_dir(),
                reader=driver is None and bool(term and term.has_readers),
                busy_below=busy_below,
                turn_open=(
                    account_moves.turn_open(transcript) if transcript and not driver else None
                ),
                screen="" if driver else facts[name][2],
                at_rest=waiting.get(name) is not None,
                stuck=stuck,
                cut_off=name in cut_off,
                state=driver and driver.state(),
            )
            if verdict == account_moves.DONE:
                done.append(name)
            elif verdict == account_moves.LEAVE:
                left[name] = why
            elif verdict == account_moves.MOVE and ready is None:
                # Lets the move thread tell whether the session has woken since.
                size = transcript.stat().st_size if transcript.exists() else -1
                ready = (sess, launched_in, claude["command"], transcript, size, stuck, driver)
            else:
                held[name] = why or "waiting for another session to finish moving"
        account_moves.settle(done=done, left=left)
        if ready is not None and not any(account_moves.is_moving(n) for n in owed):
            move_in_background(
                server,
                *ready[:5],
                repo_root,
                ready[5],
                carry_on=ready[0].name in cut_off,
                driven=ready[6] is not None,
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

    The account in use is shared, so a terminal or another board can switch it. Only sessions
    whose process started before that are owed a move. Returns the process table if read.
    """
    try:
        in_use = store.in_use(agents.CLAUDE)
    except UnreadableState:
        return rows
    at = in_use.switched_at
    if at is None:
        return rows
    own = account_moves.last_switch()
    if own is not None and at <= own["at"]:
        return rows
    rows = rows or account_moves.process_table()
    if rows is None:
        # Which sessions predate it cannot be told yet, so the next poll tries again.
        return rows
    roots = {
        s.name: _launched(server, engine, s.name, server.drivers.running(s.name))[1]
        for s in live_sessions
    }
    account = account_name(checks.known(in_use.account))
    if account_moves.adopt_switch(at, account, account_moves.started_before(rows, roots, at)):
        print(f"board: took on a switch to {account} made outside this board", flush=True)
    return rows


def find_cut_off(server, engine, live_sessions: list, facts: dict, rows: list[dict] | None):
    """Finds the sessions a usage limit cut off, and owes a move to those on the old account.

    A limit error older than the Claude running now was cleared by a restart since, so the
    session is not cut off. A Codex session is only reported, since the board switches only
    Claude's account. A driver session's limit comes from its event log. Returns the process
    table if read.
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
        driver = _driver(server, sess.name, facts)
        if driver is not None:
            hit = account_moves.limit_hit(log_path(sess.name), log=True)
            if hit and _codex(driver):
                cut[sess.name] = account_watch.CUT_CODEX
            elif hit:
                hits[sess.name] = (server.drivers.root(sess.name), hit[0])
            continue
        if sess.name not in facts or facts[sess.name][0]:
            continue
        try:
            cid = workflow.claude_id(sess.pr, sess.kind)
        except UnreadableState:
            continue
        if agents.of_conversation(cid) == agents.CODEX:
            rollout = agents.codex_rollout(cid)
            if rollout and account_moves.limit_hit(rollout, agents.CODEX):
                cut[sess.name] = account_watch.CUT_CODEX
            continue
        launched_in, root = engine.launched(sess.name)
        try:
            transcript = launched_in and conversation_file(sess, launched_in, repo_root)
        except UnreadableState:
            continue
        hit = transcript and account_moves.limit_hit(transcript)
        if hit:
            hits[sess.name] = (root, hit[0])
    watch.hit_at = {name: hit_at for name, (_, hit_at) in hits.items()}
    if not hits:
        watch.cut_off = cut
        return rows
    rows = rows or account_moves.process_table()
    switch = account_moves.last_switch()
    for name, (root, hit_at) in hits.items():
        claude, _ = account_moves.claude_under(rows or [], root)
        started = claude and claude.get("started")
        if started is None:
            cut[name] = account_watch.CUT_UNKNOWN
        elif hit_at >= started:
            cut[name] = (
                account_watch.CUT_PREVIOUS
                if switch is not None and started < switch["at"]
                else account_watch.CUT_ACTIVE
            )
    account_moves.owe_revival(
        [name for name, where in cut.items() if where == account_watch.CUT_PREVIOUS]
    )
    running_out = {name for name, where in cut.items() if where == account_watch.CUT_ACTIVE}
    if server.board.accounts is not None and running_out - set(watch.cut_off):
        # The limits last read can predate the cut-off, and the offer is made from them.
        server.board.accounts.refresh()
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
    roots = {
        s.name: _launched(server, engine, s.name, server.drivers.running(s.name))[1]
        for s in live_sessions
    }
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
    driven: bool = False,
) -> None:
    """Restarts one session onto the new account, and with `carry_on` tells it to carry on.

    A `driven` session resumes through a new driver, whose host starts a new Claude. The session
    stays claimed until the prompt is sent, so nothing else types into it first.
    """
    if not account_moves.claim(sess.name):
        return
    board = server.board
    term_manager = server.terminals

    def run() -> None:
        try:
            engine = backends.current()
            if driven:
                driver = server.drivers.running(sess.name)
                # A turn may have started since the verdict, as a background task's notice does.
                # A stuck session moves whatever its state, as `decide` judged it.
                if driver is None or (driver.state() in BUSY_STATES and not stuck):
                    return
                launch = resume_launch(repo_root, sess.pr, sess.kind, engine, server.drivers)
                pending = reopen(launch, "agent", engine, server.drivers)
                if pending is not None:
                    # Raises `AgentError` when the new agent failed to start.
                    pending.started()
            else:
                # Checked again: someone may have opened it since it was judged at rest. A
                # session the limit cut off moves while read, since it is stalled until it does.
                term = term_manager.get(sess.name)
                if term and term.has_readers and not carry_on:
                    return
                # A background task's notification can start a turn after the verdict.
                # Killing it then would cut the turn off, so it stays owed for the next poll.
                if not account_moves.still_at_rest(transcript, judged_size, stuck):
                    return
                # A bridge nobody is reading still holds the old pane open.
                term_manager.close(sess.name)
                move_session(engine, sess, repo_root, launched_in, claude_command)
            account_moves.settle(moved=[sess.name])
            if carry_on and not _carry_on(server, engine, sess.name, driven):
                account_moves.note_unprompted(sess.name)
        except (ActionError, AgentError, sessions.SessionError, OSError) as exc:
            account_moves.settle(left={sess.name: f"the restart failed: {exc}"})
        finally:
            account_moves.release(sess.name)
            board.forget_sessions()

    threading.Thread(target=run, name="board-account-move", daemon=True).start()


def _carry_on(server, engine, name: str, driven: bool) -> bool:
    """Tells a restarted session to carry on with its cut-off turn. Whether the prompt landed."""
    if not driven:
        engine.wait_until_ready(name, CLAUDE_BOOT_TIMEOUT)
        return engine.send_prompt(name, CARRY_ON_PROMPT)
    try:
        send_to_driver(server.drivers.running(name), CARRY_ON_PROMPT)
    except (ActionError, AgentError):
        return False
    return True


def _driver(server, name: str, facts: dict):
    """Returns the driver running the session `name`, or None for a terminal session.

    A session open in both views is read from its terminal, as the poll reads it.
    """
    return None if name in facts else server.drivers.running(name)


def _codex(driver) -> bool:
    return driver is not None and driver.agent == agents.CODEX


def _launched(server, engine, name: str, driver) -> tuple[Path | None, int | None]:
    """Returns the folder a session runs in and the pid at the root of its processes.

    `driver` runs the session, or is None for a terminal session. A driver session's root is
    its Claude host.
    """
    if driver is not None:
        return server.drivers.launched(name), server.drivers.root(name)
    return engine.launched(name)
