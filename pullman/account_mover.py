"""Restarts sessions owed a move (see `account_moves`) one at a time, off the request thread."""

from __future__ import annotations

import contextlib
import threading
import time
from pathlib import Path

from . import (
    account_moves,
    account_watch,
    accounts,
    agents,
    attention,
    backends,
    converge,
    conversations,
    platforms,
    sessions,
    workflow,
)
from .actions.accounts import (
    conversation_file,
    move_conversation,
    move_session,
    running_agent,
)
from .actions.claude import CLAUDE_BOOT_TIMEOUT, session_agent
from .actions.common import ActionError
from .actions.pr_sessions import (
    awaits_rejoin,
    left_running,
    reopen,
    resume_launch,
    runs_behind,
    send_to_driver,
    subagents_wrote,
)
from .agent_driver import BUSY_STATES, AgentError, log_path
from .conversations import WORK_QUIET_SECONDS
from .providers import UnreadableState

# A login ends rarely, so the process table is not read for it on every poll.
LOGIN_CHECK_SECONDS = 30.0
# Polls follow each other at once, so transcripts are checked for a usage limit less often.
LIMIT_CHECK_SECONDS = 10.0
ESCAPE = "\x1b"

CARRY_ON = (
    "Check where you were and carry on with what was interrupted, restarting any subagent"
    " or workflow that died with it."
)
CARRY_ON_PROMPT = (
    "Your last turn was cut off by the account's usage limit. You are on a fresh account"
    f" now. {CARRY_ON}"
)
# Recognises `REASK_PROMPT` in any log, since older logs hold another wording after these words.
REASK_LEAD = "The question or approval you last waited on is no longer open"
# Sent to a session whose question or approval is closed with no answer on a card. The user may
# have typed one, which only the session can tell.
REASK_PROMPT = (
    f"{REASK_LEAD}. If the user already answered the question in this conversation, carry on"
    " with that answer. Otherwise ask the question again, or retry the step that needed the"
    " approval."
)
# Sent in place of `REASK_PROMPT` when the user did answer the question.
ANSWERED_PROMPT = (
    "The user answered the question you last waited on, so do not ask it again. Check"
    " whether you acted on that answer, and carry on with it if you have not."
    " Retry any step whose approval was closed."
)
# Sent to a session whose turn a pause interrupted.
RESUMED_PROMPT = (
    "Pullman paused this session and has now resumed it. Check where the interrupted "
    "turn left off and continue the existing task. Do not repeat completed actions. "
    "Keep all existing approval requirements and ask again if a decision is pending."
)
# Ends the reminder to a session that fixes the trunk.
TRUNK_REMINDER = (
    "Do not stop while one of these claims is open, unless its fix only waits for a person to"
    " merge it."
)
# A message holding one of these comes from the board, not from the user.
BOARD_PROMPTS = (CARRY_ON, REASK_LEAD, ANSWERED_PROMPT, RESUMED_PROMPT, TRUNK_REMINDER)


def advance_account_move(
    server, engine, live_sessions: list, facts: dict, waiting: dict, by_pr: dict | None = None
) -> dict | None:
    """Restarts the next session at rest onto the new account and returns the move's status.

    `live_sessions` holds terminal and driver sessions, and `facts` covers the terminal ones.
    `by_pr` holds the snapshot's pull requests by number, read for a converge run's stop.
    At most one restart starts per poll. Each one boots an agent and replays its whole
    conversation, so many at once would load the machine.
    """
    rows = owe_login_restarts(server, engine, live_sessions)
    for agent in accounts.PROVIDERS:
        rows = adopt_outside_switch(server, engine, live_sessions, rows, agent)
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
            # Also holds one rejoined after this poll read its sessions. The next poll sees it.
            if awaits_rejoin(name, server.drivers) or (
                (sess is None or name in facts) and server.drivers.running(name) is not None
            ):
                held[name] = "restarting now"
                continue
            driver = driver_of(server, name, facts)
            if sess is None or (driver is None and name not in facts):
                # Whatever reopens it starts a new agent, which reads the new login.
                done.append(name)
                continue
            try:
                agent = _agent(sess, driver)
            except ActionError as exc:
                held[name] = str(exc)
                continue
            launched_in, root = _launched(server, engine, name, driver)
            ended = driver is None and facts[name][0]
            if _codex(driver):
                # The shared daemon can run it, so its processes are not told apart by a pid.
                command, busy_below = "", left_running(driver)
            elif not ended and (rows is None or root is None):
                # Only an agent positively seen gone is settled, never on an unreadable table.
                held[name] = "what is running in it could not be read"
                continue
            else:
                running, busy_below = account_moves.agent_under(rows or [], root, agent)
                command = running and running["command"]
            # Claude's subagents and workflows run inside its process. A usage limit stops those
            # of a session it cut off.
            if not ended and name not in cut_off:
                if driver is not None:
                    busy_below = busy_below or server.drivers.runs_background(name)
                # Neither a terminal nor a Claude host on older code logs its subagents.
                if driver is None or server.drivers.outdated(name):
                    busy_below = busy_below or subagents_wrote(name)
            term = server.terminals.get(name)
            try:
                found = launched_in and move_conversation(sess, launched_in, repo_root)
                transcript = found and conversation_file(sess, launched_in, repo_root)
            except UnreadableState as exc:
                held[name] = str(exc)
                continue
            if driver is not None:
                asking = converge.session_state(driver) in attention.DRIVER_CHOOSING
            else:
                asking = attention.choosing(
                    facts[name][2], agent, skip_limit=name in server.account_watch.cut_off
                )
            if asking:
                server.account_watch.asked_at[name] = time.time()
            stuck = _stuck(server, record, name, transcript or None, agent, name in cut_off)
            open_turn = (
                account_moves.turn_open(transcript, agent) if transcript and not driver else None
            )
            verdict, why = account_moves.decide(
                ended=ended,
                running=command is not None,
                conversation=bool(found),
                tree=bool(found) and found[1].is_dir(),
                reader=driver is None and bool(term and term.has_readers),
                busy_below=busy_below,
                turn_open=open_turn,
                screen="" if driver else facts[name][2],
                at_rest=waiting.get(name) is not None,
                stuck=stuck,
                cut_off=name in cut_off,
                state=driver and converge.session_state(driver),
                agent=agent,
            )
            if verdict == account_moves.DONE:
                done.append(name)
            elif verdict == account_moves.LEAVE:
                left[name] = why
            elif verdict == account_moves.MOVE and ready is None:
                # Lets the move thread tell whether the session has woken since.
                size = transcript.stat().st_size if transcript.exists() else -1
                settled = open_turn is False
                ready = (
                    sess,
                    launched_in,
                    command,
                    transcript,
                    size,
                    stuck,
                    driver,
                    agent,
                    settled,
                )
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
                agent=ready[7],
                settled=ready[8],
                stop_at=open_stop(ready[0], by_pr or {}),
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


def adopt_outside_switch(
    server, engine, live_sessions: list, rows: list[dict] | None, agent: str
) -> list[dict] | None:
    """Owes a move to the sessions a switch this board did not make left on the old account.

    The account in use is shared, so a terminal or another board can switch it. Only sessions
    of `agent` that started before that are owed a move. One whose record cannot be read is
    owed it too, since a switch is taken on once. Returns the process table if read.
    """
    try:
        in_use = accounts.in_use(agent)
    except UnreadableState:
        return rows
    at = in_use and in_use.switched_at
    if at is None:
        return rows
    own = account_moves.last_switch(agent)
    if own is not None and at <= own["at"]:
        return rows
    rows = rows or account_moves.process_table()
    if rows is None:
        # Which sessions predate it cannot be told yet, so the next poll tries again.
        return rows
    roots: dict[str, int | None] = {}
    old: list[str] = []
    for sess in live_sessions:
        driver = server.drivers.running(sess.name)
        if running_agent(sess, server.drivers) not in (agent, None):
            continue
        if _codex(driver):
            if _home(server, sess.name) != in_use.account.home:
                old.append(sess.name)
        else:
            roots[sess.name] = _launched(server, engine, sess.name, driver)[1]
    old += account_moves.started_before(rows, roots, at)
    account = accounts.name(in_use.account)
    if account_moves.adopt_switch(at, account, old, agent):
        print(f"board: took on a switch to {account} made outside this board", flush=True)
    return rows


def find_cut_off(server, engine, live_sessions: list, facts: dict, rows: list[dict] | None):
    """Finds the sessions an API error stopped, and owes a move to those a usage limit cut off
    on the old account.

    A limit error older than the agent running now was cleared by a restart since, so the
    session is not cut off. Any other error goes to `account_watch.errors`. A driver session's
    error comes from its event log. Returns the process table if read.
    """
    watch = server.account_watch
    now = time.time()
    if now - watch.limits_checked_at < LIMIT_CHECK_SECONDS:
        return rows
    watch.limits_checked_at = now
    repo_root = server.board.cfg.repo_root
    # Each session's agent, and when the limit cut it off.
    hits: dict[str, tuple[str, float]] = {}
    errors: dict[str, account_moves.TurnError] = {}
    cut: dict[str, str] = {}
    for sess in live_sessions:
        driver = driver_of(server, sess.name, facts)
        if driver is not None:
            agent = driver.agent
            error = account_moves.last_error(log_path(sess.name), log=True)
        elif sess.name not in facts or facts[sess.name][0]:
            continue
        else:
            launched_in, _ = engine.launched(sess.name)
            try:
                agent = agents.of_conversation(workflow.claude_id(sess.pr, sess.kind))
                transcript = launched_in and conversation_file(sess, launched_in, repo_root)
            except UnreadableState:
                continue
            error = transcript and account_moves.last_error(transcript, agent)
        if error and error.limit:
            hits[sess.name] = (agent, error.at)
        elif error:
            errors[sess.name] = error
    watch.errors = errors
    watch.agents = {name: agent for name, (agent, _) in hits.items()}
    watch.hit_at = {name: hit_at for name, (_, hit_at) in hits.items()}
    if not hits:
        watch.cut_off = cut
        return rows
    rows = rows or account_moves.process_table()
    for name, (agent, hit_at) in hits.items():
        driver = driver_of(server, name, facts)
        started, previous = agent_started(server, engine, name, driver, agent, rows)
        if started is None:
            cut[name] = account_watch.CUT_UNKNOWN
        elif hit_at >= started:
            cut[name] = account_watch.CUT_PREVIOUS if previous else account_watch.CUT_ACTIVE
    for agent in accounts.PROVIDERS:
        stalled = [n for n, where in cut.items() if where == account_watch.CUT_PREVIOUS]
        account_moves.owe_revival([n for n in stalled if hits[n][0] == agent], agent=agent)
    running_out = {name for name, where in cut.items() if where == account_watch.CUT_ACTIVE}
    if server.board.accounts is not None and running_out - set(watch.cut_off):
        # The limits last read can predate the cut-off, and the offer is made from them.
        server.board.accounts.refresh()
    watch.cut_off = cut
    return rows


def close_stale_limit_menus(
    server, engine, live_sessions: list, facts: dict, waiting: dict
) -> list[str]:
    """Closes Claude's usage limit menu in sessions whose account has room.

    Claude can open the menu on start from usage it saved before the limit reset. A session a
    limit did cut off is left to `advance_account_move`. Returns the names of the sessions whose
    menu was closed.
    """
    if server.board.accounts is None:
        return []
    watch = server.account_watch
    rows = None
    closed: list[str] = []
    for sess in live_sessions:
        name = sess.name
        if name not in facts or facts[name][0] or not waiting.get(name):
            continue
        if name in watch.cut_off or account_moves.is_moving(name):
            continue
        if not attention.at_limit_menu(facts[name][2]):
            continue
        if running_agent(sess, server.drivers) != agents.CLAUDE:
            continue
        if account_watch.has_room(server, agents.CLAUDE, waiting[name]) is False:
            continue
        if rows is None:
            now = time.time()
            if now - watch.menus_checked_at < LIMIT_CHECK_SECONDS:
                return closed
            watch.menus_checked_at = now
            rows = account_moves.process_table()
            if rows is None:
                return closed
        started, _ = agent_started(server, engine, name, None, agents.CLAUDE, rows)
        if started is None:
            continue
        since = max(started, waiting[name])
        room = account_watch.has_room(server, agents.CLAUDE, since)
        due = room is None and watch.menu_check_at < since
        # A check already running may have read the usage before the menu opened, so only one
        # started here counts.
        if due and server.board.accounts.refresh():
            watch.menu_check_at = time.time()
        # Read again, since a second Esc at an empty prompt can open another menu.
        if room and attention.at_limit_menu(engine.screen(name)):
            engine.write(name, ESCAPE)
            server.attention.rearm(name, time.time())
            closed.append(name)
            print(f"board: closed an outdated usage limit menu in {name}", flush=True)
    return closed


def agent_started(
    server, engine, name: str, driver, agent: str, rows: list[dict] | None
) -> tuple[float | None, bool]:
    """Returns when a session's agent started, and whether it runs on the account before the last
    switch."""
    if _codex(driver):
        started = server.drivers.account(name)[1]
        try:
            in_use = accounts.in_use(agent)
            return started, in_use is not None and _home(server, name) != in_use.account.home
        except UnreadableState:
            return None, False
    running, _ = account_moves.agent_under(
        rows or [], _launched(server, engine, name, driver)[1], agent
    )
    started = running and running.get("started")
    switch = account_moves.last_switch(agent)
    return started, bool(started and switch and started < switch["at"])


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
    agent_command: str,
    transcript: Path,
    judged_size: int,
    repo_root: Path,
    stuck: bool = False,
    carry_on: bool = False,
    driven: bool = False,
    agent: str = agents.CLAUDE,
    settled: bool = False,
    stop_at: float | None = None,
) -> None:
    """Restarts one session onto the new account, and with `carry_on` tells it to carry on.

    A `driven` session resumes through a new driver, which starts a new agent. The session
    stays claimed until the prompt is sent, so nothing else types into it first. One that asks
    the user something is left alone, since the restart would close the question.
    `stop_at` stamps the `needs-input` stop a converge run rests on, see `open_stop`. It is
    recorded as asked again unless the prompt did not land, or a `stuck` session moved without
    a prompt while not `settled`, which means its turn was still open. Such a session may have
    been killed mid-turn before it asked. In both cases the poll still presses that question. A
    driven session's `settled` is read from its driver just before the restart.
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
                # A stuck session moves even mid-turn, but a restart would close a question.
                state = converge.session_state(driver) if driver is not None else None
                if state is None or state in attention.DRIVER_CHOOSING:
                    return
                if state in BUSY_STATES and not stuck:
                    return
                if not (stuck or carry_on) and runs_behind(sess.name, driver, server.drivers):
                    return
                at_rest = state not in BUSY_STATES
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
                if not account_moves.still_at_rest(transcript, judged_size, stuck, agent):
                    return
                # A bridge nobody is reading still holds the old pane open.
                term_manager.close(sess.name)
                move_session(engine, sess, repo_root, launched_in, agent_command)
                at_rest = settled
            account_moves.settle(moved=[sess.name])
            if carry_on and not prompt_to_carry_on(server, engine, sess.name, driven):
                account_moves.note_unprompted(sess.name)
            elif stop_at is not None and (carry_on or not stuck or at_rest):
                # The poll skips a recorded stop. This restart either told the session to carry
                # on or caught it at rest, with the question dismissed or answered.
                with contextlib.suppress(UnreadableState):
                    workflow.set_reasked(sess.pr, stop_at)
        except (ActionError, AgentError, sessions.SessionError, OSError) as exc:
            account_moves.settle(left={sess.name: f"the restart failed: {exc}"})
        finally:
            account_moves.release(sess.name)
            board.forget_sessions()

    threading.Thread(target=run, name="board-account-move", daemon=True).start()


def open_stop(sess, by_pr: dict) -> float | None:
    """Returns the stamp of the `needs-input` stop a converge session's run rests on, or None."""
    run = (by_pr.get(sess.pr) or {}).get("pr_run") or {}
    if (
        sess.kind != "converge"
        or run.get("stop") != "needs-input"
        or run.get("running")
        or run.get("moved")
    ):
        return None
    return run.get("at")


def prompt_to_carry_on(
    server, engine, name: str, driven: bool, text: str = CARRY_ON_PROMPT
) -> bool:
    """Sends a session `text` once it is ready for a prompt. Whether the prompt landed."""
    if not driven:
        engine.wait_until_ready(name, CLAUDE_BOOT_TIMEOUT)
        return engine.send_prompt(name, text)
    try:
        send_to_driver(server.drivers.running(name), text)
    except (ActionError, AgentError):
        return False
    return True


def driver_of(server, name: str, facts: dict):
    """Returns the driver running the session `name`, or None for a terminal session.

    `facts` holds the sessions the poll read from a terminal.
    """
    return None if name in facts else server.drivers.running(name)


def _agent(sess, driver) -> str:
    """Returns the agent a session runs. Raises `ActionError` when its record cannot be read."""
    return driver.agent if driver is not None else session_agent(sess.pr, sess.kind)


def _stuck(
    server, record: dict, name: str, transcript: Path | None, agent: str, cut_off: bool
) -> bool:
    """Whether a session owed a restart for an ended login, and its subagents, stopped for good."""
    asked_at = server.account_watch.asked_at.get(name, 0.0)
    if not account_moves.stuck(record, name, transcript, asked_at=asked_at):
        return False
    # `account_moves.stuck` finds only Claude's subagents beside the transcript. A usage limit
    # stops those of a session it cut off.
    if agent != agents.CODEX or cut_off:
        return True
    return not subagents_wrote(name, account_moves.LOGIN_STUCK_SECONDS)


def _codex(driver) -> bool:
    return driver is not None and driver.agent == agents.CODEX


def _home(server, name: str) -> Path | None:
    """Returns the account folder a Codex driver session runs on, None for Codex's own login."""
    home = server.drivers.account(name)[0]
    return home and Path(home)


def runs_unseen(
    server,
    engine,
    sess: sessions.Session,
    driver_facts: dict,
    rows: list[dict] | None,
    now: float,
) -> bool:
    """Whether a session at its prompt may still run something, such as a workflow or a build.

    One whose record or processes cannot be read counts, since ending it could cut work off.
    """
    name = sess.name
    agent = running_agent(sess, server.drivers)
    # Claude's subagents run inside its process, so only their transcripts show all they do.
    try:
        cid = workflow.claude_id(sess.pr, sess.kind)
        stamps = [conversations.last_written(cid)]
        if name not in driver_facts:
            # `last_written` leaves out the subagents of a Codex conversation.
            stamps.append(conversations.subagents_written(cid))
    except UnreadableState:
        return True
    if any(written is not None and now - written < WORK_QUIET_SECONDS for written in stamps):
        return True
    if name in driver_facts:
        # A Codex subagent's steps show only in the driver's log.
        if driver_facts[name][1] < WORK_QUIET_SECONDS or server.drivers.runs_background(name):
            return True
        root = server.drivers.root(name)
        if root is None:
            # A Codex session has no processes of its own, only Codex's server knows its commands.
            driver = server.drivers.running(name)
            return driver is not None and agent == agents.CODEX and left_running(driver)
    else:
        root = engine.launched(name)[1]
    if rows is None or root is None or agent is None:
        return True
    return account_moves.agent_under(rows, root, agent)[1]


def _launched(server, engine, name: str, driver) -> tuple[Path | None, int | None]:
    """Returns the folder a session runs in and the pid at the root of its processes.

    `driver` runs the session, or is None for a terminal session. A driver session's root is
    its Claude host, and unknown for Codex.
    """
    if driver is not None:
        return server.drivers.launched(name), server.drivers.root(name)
    return engine.launched(name)
