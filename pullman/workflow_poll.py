"""The page's workflow poll: where each pull request stands, from one read of every session.

It also runs the board's throttled periodic cleanup, since this request keeps arriving while
the board is open.
"""

from __future__ import annotations

import contextlib
import os
import time
from concurrent.futures import ThreadPoolExecutor
from functools import partial

from . import (
    account_moves,
    account_watch,
    agents,
    backends,
    backlog,
    code_restart,
    conversations,
    error_retry,
    labels,
    merged_cards,
    opened_prs,
    sessions,
    todos,
    trunkred,
    work_stage,
    workflow,
)
from .account_mover import (
    REASK_PROMPT,
    advance_account_move,
    agent_started,
    close_stale_limit_menus,
    open_stop,
    runs_unseen,
)
from .actions.accounts import running_agent
from .actions.claude import session_agent
from .actions.common import ActionError, reap_detached
from .actions.pr_sessions import end_session
from .actions.questions import end_shared_chat, park_idle_chats
from .agent_driver import log_path, read_events, said_last_turn
from .providers import UnreadableState, prruns

MAINTENANCE_INTERVAL = 300.0
# Small, since each read mostly waits on a subprocess on an already busy machine.
SESSION_FACT_WORKERS = 8
# Generous, since calling a live run idle is the worse error.
CONVERGE_QUIET_SECONDS = 45.0
# How long a live converge run may write no transcript before it is reported stalled. Its
# agents write on every reply and tool result, so an hour of nothing means it stopped moving.
CONVERGE_STALL_SECONDS = 3600.0
# Each check reads the whole process table, so it does not ride every poll.
BACKGROUND_CHECK_SECONDS = 10.0
# No idle timeout by default: an idle session for an open pull request holds findings a fix
# still needs. `PULLMAN_SESSION_TTL` sets one in seconds.
SESSION_TTL = float(os.environ.get("PULLMAN_SESSION_TTL") or 0) or None


def maintain(server) -> None:
    """Reaps sessions past the keep-warm count, abandoned terminals and exited runs.

    Runs at most every `MAINTENANCE_INTERVAL`. A merged pull request's session is left to
    `merged_cards`, which waits for it to be at rest, since a merge session keeps working after
    the merge.
    """
    now = time.time()
    if now - server.last_maintenance < MAINTENANCE_INTERVAL:
        return
    server.last_maintenance = now
    engine = backends.current()
    killed = engine.reap(ttl=SESSION_TTL)
    killed += park_idle_chats(server.drivers, now)
    killed += end_shared_chat(engine, server.drivers)
    killed += _reap_driven(engine, server.drivers)
    gone = server.terminals.sweep()
    exited = reap_detached()
    # A trashed card keeps its backlog for as long as it can still be restored.
    try:
        reachable = todos.remembered_ids()
        dropped = backlog.prune(reachable)
        work_stage.prune(reachable)
    except UnreadableState as exc:
        dropped = []
        print(f"board: ended no task session and pruned no backlog: {exc}", flush=True)
    if killed or gone or exited or dropped:
        ended = killed + gone + [f"pid {pid}" for pid in exited] + dropped
        print(f"board: reaped {', '.join(ended)}", flush=True)


def _reap_driven(engine, drivers) -> list[str]:
    """Ends the driver sessions `engine.reapable` picks, by the rules a terminal is reaped by."""
    ended = []
    for sess in engine.reapable(drivers.live(), ttl=SESSION_TTL):
        try:
            end_session(engine, sess.name, drivers)
        except sessions.SessionError as exc:
            print(f"board: could not reap {sess.name}: {exc}", flush=True)
            continue
        ended.append(sess.name)
    return ended


def session_facts(engine, live_sessions: list) -> dict[str, tuple[bool, float | None, str]]:
    """Returns `(exited, silent_for, screen)` per session, read on a bounded thread pool."""
    if not live_sessions:
        return {}

    def read(sess) -> tuple[str, tuple[bool, float | None, str]]:
        return sess.name, (
            engine.exited(sess.name),
            engine.silent_for(sess.name),
            engine.without_hint(sess.name, engine.screen(sess.name)),
        )

    workers = min(SESSION_FACT_WORKERS, len(live_sessions))
    with ThreadPoolExecutor(max_workers=workers, thread_name_prefix="board-session") as pool:
        return dict(pool.map(read, live_sessions))


def drawn_by(sess: sessions.Session) -> str:
    """Returns the agent a session runs, or Claude when the board's state cannot be read."""
    try:
        return session_agent(sess.pr, sess.kind)
    except ActionError:
        return agents.CLAUDE


def reask_lost_questions(
    server,
    engine,
    live_sessions: list,
    facts: dict,
    by_pr: dict,
    ended: dict,
    waiting: dict,
    choosing: set,
    driven: list,
) -> None:
    """Has a converge session at rest ask again the question its run stopped on.

    A restart closes an open question unanswered, while the run still says it waits on the
    user. Only a session whose agent started after the stop can have lost it that way. The
    account mover records each converge it restarts, so this covers restarts by other means.
    Those cannot tell a closed question from a dismissed one, so both are asked again, once.
    A question the session's event log shows answered is not asked again.
    A prompt that did not land does not count, so a later poll sends it again.
    """
    rows = None
    for sess in live_sessions:
        at = open_stop(sess, by_pr)
        if (
            at is None
            or ended[sess.name]
            or waiting[sess.name] is None
            or sess.name in choosing
            or account_moves.is_moving(sess.name)
        ):
            continue
        try:
            if workflow.reasked(sess.pr) == at:
                continue
            agent = running_agent(sess, server.drivers)
            if agent is None:
                continue
            # The prompt would be sent with a draft the user is typing, so this waits until
            # the draft is sent or cleared.
            if sess not in driven and account_moves.typed_but_not_sent(facts[sess.name][2], agent):
                continue
            driver = server.drivers.running(sess.name) if sess in driven else None
            rows = rows or account_moves.process_table()
            started, _ = agent_started(server, engine, sess.name, driver, agent, rows)
            if started is None or started <= at:
                continue
            if driver is not None and _answered_since(sess.name, at):
                workflow.set_reasked(sess.pr, at)
                continue
            if not _claim_reask(sess, at):
                continue
        except UnreadableState:
            continue
        label = "the prompt to ask its question again"
        error_retry.send_claimed(
            server,
            engine,
            sess.name,
            sess in driven,
            REASK_PROMPT,
            label,
            on_failure=partial(_forget_reask, sess.pr),
        )


def _answered_since(session: str, at: float) -> bool:
    """Whether the last question a driver session asked was answered after `at`."""
    last, answered = None, False
    for event in read_events(log_path(session)):
        kind = event.get("type")
        if kind == "approval.request" and event.get("kind") == "question":
            last, answered = event["request"], False
        elif kind == "approval.resolved" and event["request"] == last:
            answered = event.get("decision") in ("accept", "accept_session") and event["at"] > at
    return answered


def _claim_reask(sess: sessions.Session, at: float) -> bool:
    """Claims the session and records its stop `at` as asked again. Whether both were done.

    The record is read under the claim, since another window's poll can have asked meanwhile.
    """
    if not account_moves.claim(sess.name):
        return False
    recorded = False
    try:
        if workflow.reasked(sess.pr) != at:
            workflow.set_reasked(sess.pr, at)
            recorded = True
    finally:
        if not recorded:
            account_moves.release(sess.name)
    return recorded


def _forget_reask(pr: str) -> None:
    """Drops the record `_claim_reask` made, so the next poll can ask again."""
    with contextlib.suppress(UnreadableState):
        workflow.set_reasked(pr, None)


# What `workflow.snapshot` reports about the gate of a pull request.
GATE_FIELDS = ("gate", "gate_sha", "gate_log", "gate_stale")


def over_cached(cached: dict, local: dict) -> dict:
    """Returns the last poll's answer with the session fields of `local`, a `paused` reading.

    `paused` reads the recorded gates and reviews but no live session states or fresh GitHub
    facts. The entries that need them stay as `cached` has them, and `local` only adds the ids
    `cached` lacks. Only a pull request's gate result comes from `local`, since the pause itself
    can stop a gate. What cards wait on stays as `cached` too, so a pause changes none of it.
    """
    merged = {**cached, **local}
    for key in ("work_attention", "work_choosing", "work_waits"):
        merged[key] = cached.get(key, local[key])
    for key in ("workflow", "work_cards"):
        merged[key] = {**local[key], **(cached.get(key) or {})}
    for pr, entry in local["workflow"].items():
        if entry.get("gate"):
            kept = {k: v for k, v in merged["workflow"][pr].items() if k not in GATE_FIELDS}
            gate = {k: entry[k] for k in GATE_FIELDS if k in entry}
            merged["workflow"][pr] = {**kept, **gate}
    merged["pins"] = sorted({*(cached.get("pins") or []), *local["pins"]})
    return merged


def paused(server) -> dict:
    """Read local session and card state while the normal poll is blocked.

    Drivers rejoin asynchronously. Keep reading their current descriptions until the
    board resumes, without running maintenance, prompting agents or refreshing GitHub.
    """
    now = time.time()
    # Read before the driven ones, so a session that joins in between is in one of them.
    joining = server.drivers.unjoined()
    driver_facts = server.drivers.facts(now)
    driven = driven_sessions(driver_facts, now)
    names = {s.name for s in driven}
    joining = [s for s in joining if s.name not in names]
    agents = {s.name: {"view": "agent"} for s in joining}
    agents.update({s.name: server.drivers.describe(s.name) for s in driven})
    live = sessions.not_driven(backends.current().live(), driven + joining) + driven + joining
    kinds = pr_sessions(live)
    snap = {**(server.last_state or {}), "todos": server.board.work_cards()}
    by_pr = {str(p["number"]): p for p in snap.get("pulls") or []}
    # Session records can outlive the in-memory GitHub snapshot.
    pulls = [*by_pr.values(), *({"number": n} for n in kinds if n not in by_pr)]
    opened = server.board.opened_prs()
    started = started_cards(snap, live)
    folded = folded_cards(started, by_pr, opened)
    # The pause serves the saved reading of these without asking GitHub.
    linked = {n for c in started for n in (*labelled_prs(c), *(opened.get(c) or {}))}
    finished = server.board.finished_prs(linked, set(by_pr))
    # Only a joined driver says what it waits on without a read of its screen.
    waiting = dict.fromkeys((s.name for s in live), None)
    waiting.update(watch_driven(server, driven, driver_facts, now))
    # A session the pause interrupted waits on Resume, unless it also asks the reader something.
    for name in server.pause.interrupted() & driver_facts.keys():
        if not server.attention.choosing(name, now):
            waiting[name] = None
    asks = open_asks(server, driven, waiting, now)
    attention, choosing = pr_waits(
        live, folded, {str(p["number"]): p for p in pulls}, waiting, asks
    )
    snapshot = workflow.snapshot(pulls, {}, attention_since=attention, choosing=choosing)
    joined = [s for s in live if s not in joining]
    # `Board.work_facts` can be older than the last scan, since the pause blocks its refresh.
    try:
        counts = opened_prs.counts()
    except UnreadableState:
        counts = {}
    # A terminal's `waiting` is unknown here, so it does not count as working.
    working = {
        s.pr for s in driven + joining if s.kind == sessions.WORK_KIND and waiting[s.name] is None
    }
    return {
        "agent_sessions": agents,
        "pr_sessions": kinds,
        "workflow": snapshot,
        "pins": sorted(pr for pr, entry in snapshot.items() if entry.get("pinned")),
        "work_attention": work_attention(live, waiting),
        "work_choosing": work_choosing(live, asks),
        "work_lost": lost_cards(server, joined, driver_facts),
        "work_folded": folded,
        "work_cards": work_cards(snap, by_pr, finished, opened, server.board.work_facts()),
        "work_waits": work_waits(
            snap.get("todos") or [], snap.get("worktrees") or [], by_pr, counts, working
        ),
    }


def watch_driven(server, driven: list, driver_facts: dict, now: float) -> dict[str, float | None]:
    """Records what each driver session is doing, and returns since when each one waits."""
    waiting = {}
    for sess in driven:
        state, quiet = driver_facts[sess.name]
        server.attention.observe_state(sess.name, state, now, quiet)
        waiting[sess.name] = server.attention.waiting_since(sess.name, now)
    return waiting


def open_asks(server, live_sessions: list, waiting: dict, now: float) -> dict[str, dict]:
    """Returns what each session at a menu, an approval or a question asks, by session name.

    A terminal's menu is only known to be open, and since when.
    """
    return {
        s.name: server.drivers.asked(s.name) or {"at": waiting[s.name]}
        for s in live_sessions
        if server.attention.choosing(s.name, now)
    }


def work_attention(live_sessions: list, waiting: dict) -> dict[str, float]:
    """Returns since when each waiting task session waits, by todo id."""
    return {
        s.pr: waiting[s.name]
        for s in live_sessions
        if s.kind == sessions.WORK_KIND and waiting[s.name] is not None
    }


def work_choosing(live_sessions: list, asks: dict[str, dict]) -> dict[str, dict]:
    """Returns the `open_asks` of the task sessions, by todo id."""
    return {
        s.pr: asks[s.name] for s in live_sessions if s.kind == sessions.WORK_KIND and s.name in asks
    }


def started_cards(snap: dict, live_sessions: list) -> list[str]:
    """Returns the todo ids that have a session.

    A card whose session is parked counts, and so does a live session whose card was just
    removed.
    """
    started = [str(t["id"]) for t in snap.get("todos") or [] if t.get("session")]
    started += [s.pr for s in live_sessions if s.kind == sessions.WORK_KIND]
    return list(dict.fromkeys(started))


def folded_cards(started: list[str], by_pr: dict, opened: dict) -> dict[str, list[str]]:
    """Returns the pull requests each started card's sessions opened or work on, by todo id.

    The page folds the task card into them. An absent id means "keep the task card where it is".
    """
    return {
        card_id: prs
        for card_id in started
        if (prs := linked_prs(card_id, by_pr, opened.get(card_id) or {}))
    }


def shown_on(sess: sessions.Session, folded: dict[str, list[str]]) -> str | None:
    """Returns the pull request `sess` is shown on, which a task session's card is folded into."""
    return folded.get(sess.pr, [None])[0] if sess.kind == sessions.WORK_KIND else sess.pr


def pr_waits(
    live_sessions: list, folded: dict, by_pr: dict, waiting: dict, asks: dict
) -> tuple[dict[str, float], dict[str, dict]]:
    """Returns since when each pull request waits on the reader, and what its session asks.

    A pull request waits only when every session of it does, timed from the longest wait. Never
    one waiting on a broken trunk, since the board restarts it once the trunk is fixed. One with
    any session at a menu is in the second result however busy the rest are.
    """
    held: dict[str, list[float | None]] = {}
    choosing: dict[str, dict] = {}
    for sess in live_sessions:
        pr = shown_on(sess, folded)
        if pr not in by_pr:
            continue
        held.setdefault(pr, []).append(waiting[sess.name])
        if sess.name in asks:
            choosing.setdefault(pr, {**asks[sess.name], "session": sess.kind})
    attention = {
        pr: min(since)
        for pr, since in held.items()
        if all(at is not None for at in since) and not trunkred.waiting_on_trunk(by_pr[pr])
    }
    return attention, choosing


def lost_cards(server, live_sessions: list, driver_facts: dict) -> dict[str, str]:
    """Returns why the board could not reconnect to a task session after a restart, by todo id."""
    # A start can still fail, so a session is forgotten only once its agent runs.
    starting = {name for name, (state, _) in driver_facts.items() if state == "starting"}
    lost = server.drivers.lost({s.name for s in live_sessions} - starting)
    return {
        parsed[0]: reason
        for name, reason in lost.items()
        if (parsed := sessions.parse_name(name)) and parsed[1] == sessions.WORK_KIND
    }


def poll(server) -> dict:
    """Returns where each pull request stands: reviews running, verdicts, gates.

    Pane text is captured only for review sessions with no verdict for the current head yet.
    """
    maintain(server)
    snap = server.board.snapshot()
    pulls = snap.get("pulls") or []
    engine = backends.current()
    live: dict[str, str] = {}
    converge: dict[str, str] = {}
    idle: set[str] = set()
    # Pull requests with a session of any kind printing on this poll and the one before, so
    # their dismiss button waits. A single print is not work: attaching to a session repaints it.
    busy: set[str] = set()
    printing: set[str] = set()
    work: dict[str, str] = {}
    # What each pull request's sessions of any kind do, as `session_state` says.
    states: dict[str, set[str]] = {}
    printed_before = server.printed_last
    by_pr = {str(p.get("number")): p for p in pulls}
    watch = server.attention
    now = time.time()
    live_sessions = engine.live()
    # Every per-session fact, read once. Each is a slow backend call, so one batch shares the
    # scrollback dump and a pool overlaps the waits.
    with engine.batch():
        facts = session_facts(engine, live_sessions)
    driver_facts = server.drivers.facts(now)
    driven = driven_sessions(driver_facts, now)
    live_sessions = sessions.not_driven(live_sessions, driven)
    facts = {s.name: facts[s.name] for s in live_sessions}
    ended = {name: f[0] for name, f in facts.items()}
    quiet_for = {name: f[1] for name, f in facts.items()}
    waiting: dict[str, float | None] = {}
    for sess in live_sessions:
        watch.observe(sess.name, facts[sess.name][2], now, quiet_for[sess.name], drawn_by(sess))
        waiting[sess.name] = watch.waiting_since(sess.name, now)
    waiting.update(watch_driven(server, driven, driver_facts, now))
    for sess in driven:
        ended[sess.name], quiet_for[sess.name] = False, driver_facts[sess.name][1]
    watch.forget({s.name for s in live_sessions + driven})
    live_sessions = live_sessions + driven
    account_move = advance_account_move(server, engine, live_sessions, facts, waiting, by_pr)
    # This poll sends no prompt to a session whose menu it just closed.
    for name in close_stale_limit_menus(server, engine, live_sessions, facts, waiting):
        waiting[name] = None
    gone = set(
        merged_cards.end_finished(
            server, engine, live_sessions, facts, waiting, by_pr, driver_facts
        )
    )
    live_sessions = [s for s in live_sessions if s.name not in gone]
    # A session the board is getting going again after an API error waits on nobody.
    for name in error_retry.advance(server, engine, live_sessions, facts, waiting, now):
        waiting[name] = None
    code_restart.advance(
        server,
        engine,
        [s for s in live_sessions if s.name in driver_facts and s.name not in facts],
        driver_facts,
        waiting,
        by_pr,
        now,
    )
    attention_by_card = work_attention(live_sessions, waiting)
    working = {
        s.pr for s in live_sessions if s.kind == sessions.WORK_KIND and waiting[s.name] is None
    }
    asks = open_asks(server, live_sessions, waiting, now)
    opened = server.board.opened_prs()
    started = started_cards(snap, live_sessions)
    folded = folded_cards(started, by_pr, opened)
    linked = {n for c in started for n in (*labelled_prs(c), *(opened.get(c) or {}))}
    finished = server.board.finished_prs(linked, set(by_pr))
    # The API error each pull request's or task card's session stopped on, by number or todo id.
    errors: dict[str, dict] = {}
    work_errors: dict[str, dict] = {}
    for sess in live_sessions:
        pr = shown_on(sess, folded)
        error = server.error_retry.report(sess.name, now)
        if error and sess.kind == sessions.WORK_KIND:
            work_errors[sess.pr] = error
        if pr not in by_pr:
            continue
        # One that waits on the reader outranks one the board still retries.
        if error and (pr not in errors or error["needs_you"]):
            errors[pr] = {**error, "session": sess.kind}
        quiet = quiet_for[sess.name]
        # Zero means the output grew since the last poll.
        if not ended[sess.name] and quiet == 0.0:
            printing.add(sess.name)
            if sess.name in printed_before:
                busy.add(pr)
        state_now = session_state(ended[sess.name], quiet, waiting[sess.name] is not None)
        states.setdefault(pr, set()).add(state_now)
        if sess.kind == sessions.WORK_KIND:
            work[pr] = state_now
            continue
        if sess.kind == "converge":
            if state_now == "idle" and (by_pr[pr].get("pr_run") or {}).get("running"):
                try:
                    cid = workflow.claude_id(pr, "converge")
                except UnreadableState:
                    cid = None
                state_now = quiet_run_state(cid, now)
            converge[pr] = state_now
            continue
        if not sess.is_review:
            continue
        try:
            record = workflow._load(pr)
        except UnreadableState:
            # `workflow.snapshot` leaves this pull request out, so its pane is not needed.
            continue
        review = record.get("review") or {}
        head = str(by_pr[pr].get("head_sha") or "")
        if review.get("verdict") and review.get("sha") == head:
            continue
        if ended[sess.name]:
            continue
        # A driver session's verdict is in what the agent said, a terminal's on its screen.
        live[pr] = said_last_turn(log_path(sess.name)) if sess in driven else engine.text(sess.name)
        if quiet is not None and quiet >= CONVERGE_QUIET_SECONDS:
            idle.add(pr)
    server.printed_last = printing
    reask_lost_questions(
        server, engine, live_sessions, facts, by_pr, ended, waiting, set(asks), driven
    )
    # Only a merged or closed card ends its task session, so no other session is checked.
    resting = [
        s
        for s in live_sessions
        if s.pr in attention_by_card
        and not ended[s.name]
        and any(by_pr[pr].get("state", "OPEN") != "OPEN" for pr in folded.get(s.pr, []))
    ]
    attention_by_pr, pr_choosing = pr_waits(live_sessions, folded, by_pr, waiting, asks)
    at_work = {pr for pr, found in states.items() if "running" in found}
    snapshot = workflow.snapshot(
        pulls, live, converge, idle, work, attention_by_pr, pr_choosing, errors, at_work
    )
    server.board.stopped_on_error = {
        pr: error["text"] for pr, error in errors.items() if error["needs_you"]
    }
    work_facts = server.board.work_facts()
    return {
        "workflow": snapshot,
        "pins": sorted(pr for pr, entry in snapshot.items() if entry.get("pinned")),
        "busy": sorted(busy),
        "work_attention": attention_by_card,
        # Todo id to what its task session asks, for one at a menu, an approval or a question.
        "work_choosing": work_choosing(live_sessions, asks),
        "work_errors": work_errors,
        # Todo id to why the board could not reconnect to its task session after a restart.
        "work_lost": lost_cards(server, live_sessions, driver_facts),
        # Todo ids on a merged or closed card whose task session rests at its prompt but may
        # still run something.
        "work_background": background_work(server, engine, resting, driver_facts, now),
        "work_folded": folded,
        "work_cards": work_cards(snap, by_pr, finished, opened, work_facts),
        "work_waits": work_waits(
            snap.get("todos") or [], snap.get("worktrees") or [], by_pr, work_facts, working
        ),
        "account_move": account_move,
        "account_watch": account_watch.report(server),
        # Which sessions the page shows in the agent view, with their agent, model and mode.
        "agent_sessions": {s.name: server.drivers.describe(s.name) for s in driven},
        "pr_sessions": pr_sessions(live_sessions),
    }


def pr_sessions(live_sessions: list[sessions.Session]) -> dict[str, list[str]]:
    """Returns the kinds of session each pull request has live, by its number."""
    found: dict[str, list[str]] = {}
    for sess in live_sessions:
        if sess.kind == "main" or sessions.is_pr_kind(sess.kind):
            found.setdefault(sess.pr, []).append(sess.kind)
    return found


def background_work(server, engine, resting: list, driver_facts: dict, now: float) -> list[str]:
    """Returns the todo ids of the `resting` task sessions that may run something in the background.

    The answer is kept for `BACKGROUND_CHECK_SECONDS`, unless it leaves out one of `resting`.
    """
    names = {s.name for s in resting}
    found = server.background
    expired = now - server.background_checked_at >= BACKGROUND_CHECK_SECONDS
    if names and (expired or names - found.keys()):
        rows = account_moves.process_table()
        found = {s.name: runs_unseen(server, engine, s, driver_facts, rows, now) for s in resting}
        server.background, server.background_checked_at = found, now
    return sorted(s.pr for s in resting if found[s.name])


def driven_sessions(driver_facts: dict, now: float) -> list[sessions.Session]:
    """Returns the board's sessions among `driver_facts`."""
    found = []
    for name in driver_facts:
        parsed = sessions.parse_name(name)
        if parsed:
            found.append(sessions.Session(name=name, pr=parsed[0], kind=parsed[1], touched=now))
    return found


def session_state(ended: bool, quiet: float | None, waiting: bool) -> str:
    """Returns `running`, `idle` or `ended`.

    `waiting` is the attention watch's reading that the screen sits at its prompt. It wins over
    recent output, since opening a session repaints it. Otherwise a working Claude prints
    continuously, so silence past `CONVERGE_QUIET_SECONDS` means the session is idle.
    """
    if ended:
        return "ended"
    if waiting:
        return "idle"
    return "running" if quiet is not None and quiet < CONVERGE_QUIET_SECONDS else "idle"


def quiet_run_state(cid: str | None, now: float) -> str:
    """Returns `running` or `stalled` for a live run whose session has gone quiet.

    A transcript that cannot be found reads as `running`.
    """
    written = conversations.last_written(cid)
    if written is not None and now - written >= CONVERGE_STALL_SECONDS:
        return "stalled"
    return "running"


def work_waits(
    cards: list[dict],
    worktrees: list[dict],
    by_pr: dict[str, dict],
    facts: dict[str, dict],
    working: set[str],
) -> dict:
    """Returns what each task card's worktree waits on, by todo id.

    The worktree is the one of the branch the card's session works on, and only one with no
    open pull request counts, since that pull request's card shows it. A fork's pull request
    does not count as one. `plan` is a plan waiting for approval, which the session can also
    have stamped before it had a worktree. `verdict` and `detail` are a gate that failed in it.
    `facts` are those of `work_facts.read`.
    `working` holds the cards whose session has not stopped. Their plan is not listed yet, since
    a session can stamp it and then go on preparing what it asks.
    """
    taken = {
        str(p.get("branch") or "")
        for p in by_pr.values()
        if not p.get("fork") and p.get("state", "OPEN") == "OPEN"
    }
    trees = {w["branch"]: w for w in worktrees if w.get("branch")}
    out: dict[str, dict] = {}
    for card in cards:
        tid = str(card.get("id") or "")
        stamp = work_stage.stamped(tid)
        answered_at = (facts.get(tid) or {}).get("answered_at") or 0
        if (
            card.get("session")
            and tid not in working
            and stamp.get("branch") not in taken
            and work_stage.awaits_approval(stamp, answered_at)
        ):
            out[tid] = {"plan": True}
            continue
        branch = labels.work_branch(card)
        tree = trees.get(branch)
        if tree is None or branch in taken:
            continue
        run = prruns.load(tree["path"], branch, tree.get("tree_hash"), tree.get("head"))
        if (
            run
            and tid not in working
            and not run.get("dead")
            and run.get("phase") == "awaiting-approval"
            and (run.get("at") or 0) >= answered_at
        ):
            out[tid] = {"plan": True}
        elif tree.get("verdict") in ("failed", "mutated"):
            out[tid] = {"verdict": tree["verdict"], "detail": tree.get("verdict_detail") or ""}
    return out


def work_cards(
    snap: dict,
    by_pr: dict[str, dict],
    finished: dict[str, dict],
    opened: dict[str, dict],
    facts: dict[str, dict],
) -> dict[str, dict]:
    """Returns each started task card's `stage`, `branch`, `prs` and `facts`, by todo id.

    `prs` holds every pull request its sessions opened or work on, open ones first, each with
    its `number`, `title` and `state` (a key of the page's `REF_STATES`). `by_pr` holds the pull
    requests on the board and `finished` those that left it, whichever card they belong to.
    `facts` are those of `work_facts.read`.
    """
    trunk = (snap.get("project") or {}).get("trunk") or "main"
    branches = {w["branch"] for w in snap.get("worktrees") or []} - {None, "", trunk}
    pulls = {**finished, **by_pr}
    out = {}
    for card in snap.get("todos") or []:
        if not card.get("session"):
            continue
        tid = str(card["id"])
        spans = opened.get(tid) or {}
        # `linked_prs` links only pull requests on the board, so those that left it are added here.
        gone = [n for n in labelled_prs(tid) if n in finished]
        gone += opened_prs.opened_by(spans, finished)
        numbers = dict.fromkeys(linked_prs(tid, by_pr, spans) + gone)
        prs = sorted((pulls[n] for n in numbers), key=lambda p: p.get("state", "OPEN") != "OPEN")
        branch = labels.work_branch(card)
        out[tid] = {
            "stage": work_stage.stage(card, prs, work_stage.stamped(tid), branch, branches),
            "branch": branch,
            "prs": [
                {"number": p["number"], "title": p.get("title") or "", "state": pr_state(p)}
                for p in prs
            ],
            "facts": facts.get(tid, {}),
        }
    return out


def pr_state(pull: dict) -> str:
    state = str(pull.get("state") or "OPEN").lower()
    return "draft" if state == "open" and pull.get("draft") else state


def labelled_prs(card_id: str) -> list[str]:
    """Returns the pull requests the task card's session labelled."""
    try:
        return labels.pull_requests(workflow.claude_id(card_id, sessions.WORK_KIND) or "")
    except UnreadableState:
        return []


def linked_prs(card_id: str, by_pr: dict[str, dict], opened: dict[str, list]) -> list[str]:
    """Returns the pull requests on the board that a task card's sessions opened or work on.

    Open ones come first, and the first is the one the card's session is shown working on.
    `opened` is the card's entry from `Board.opened_prs`. The pull requests the session
    labelled count too, and so does the one on the branch it works on, which another session
    may have opened. A fork's branch does not count, since its name says nothing about a local
    branch. An open pull request on the branch wins over finished ones, and several open
    ones link none.
    """
    try:
        cid = workflow.claude_id(card_id, sessions.WORK_KIND)
    except UnreadableState:
        return []
    if not cid:
        return []
    named = [pr for pr in labels.pull_requests(cid) if pr in by_pr]
    branch = labels.work_branch({"id": card_id, "session": cid})
    on_branch = [
        pr
        for pr, pull in by_pr.items()
        if branch and not pull.get("fork") and pull.get("branch") == branch
    ]
    on_branch = [pr for pr in on_branch if by_pr[pr].get("state", "OPEN") == "OPEN"] or on_branch
    if len(on_branch) > 1:
        on_branch = []
    found = dict.fromkeys(named + on_branch + opened_prs.opened_by(opened, by_pr))
    return sorted(found, key=lambda pr: by_pr[pr].get("state", "OPEN") != "OPEN")
