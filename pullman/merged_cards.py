"""Ends a merged or closed pull request's sessions once every one of them is at rest.

A converge or review session sits at its prompt for good after the merge, so without this
every converged pull request would hold its sessions open. A closed card is drawn from those
sessions and goes with them, and so do the worktrees the board rebuilt for it. A merged card
stays until Remove. The sessions end through the card's own Remove path, so their conversations
can be put back from the trash.
"""

from __future__ import annotations

import threading
import time

from . import account_moves, sessions, workflow
from .actions import merged_worktrees
from .actions.accounts import conversation_file, move_conversation
from .actions.claude import session_agent
from .actions.common import ActionError
from .actions.pr_sessions import dismiss_sessions, live_sessions, runs_behind, subagents_wrote
from .providers import UnreadableState
from .providers.worktrees import local_branch

# Long enough to read what a `/merge` run reported at the end.
MERGED_REST_SECONDS = 600.0
# Each check reads the whole process table, so it does not ride every poll.
CHECK_SECONDS = 30.0
# The driver states in which an agent has finished its turn and waits for no answer.
DRIVER_AT_REST = ("idle", "error")


def end_finished(
    server,
    engine,
    running: list,
    facts: dict,
    waiting: dict,
    by_pr: dict,
    driver_facts: dict,
) -> list[str]:
    """Ends the sessions of each merged or closed pull request whose sessions are all at rest.

    `running` holds terminal and driver sessions, and `driver_facts` is `Drivers.facts`
    for the driver ones. Returns the names ended. A pinned card is kept. A pull request whose
    record or trash cannot be read keeps its sessions, as does one with a session the board has
    yet to rejoin. Every pull request does when the process table cannot be read.
    """
    held: dict[str, list] = {}
    for sess in running:
        pull = by_pr.get(sess.pr)
        if sess.kind != sessions.WORK_KIND and pull and pull.get("state", "OPEN") != "OPEN":
            held.setdefault(sess.pr, []).append(sess)
    now = time.time()
    if not held or now - server.merged_checked_at < CHECK_SECONDS:
        return []
    server.merged_checked_at = now
    rows = account_moves.process_table()
    if rows is None:
        return []
    repo_root = server.board.cfg.repo_root
    ended: list[str] = []
    gone: list[str] = []
    for pr, group in held.items():
        pull = by_pr[pr]
        try:
            if workflow._load(pr).get("pinned"):
                continue
            if not all(
                _at_rest(server, engine, s, facts, waiting, driver_facts, rows, repo_root, now)
                for s in group
            ):
                continue
            ended += dismiss_sessions(
                engine,
                pr,
                str(pull.get("title") or ""),
                local_branch(pr, pull.get("branch"), bool(pull.get("fork"))),
                held=group,
                drivers=server.drivers,
            )
            if not server.board.kept_merged(pr):
                gone.append(pr)
        except (ActionError, UnreadableState, sessions.SessionError) as exc:
            print(f"board: kept the sessions of merged #{pr}: {exc}", flush=True)
    if ended:
        server.board.forget_sessions()
        print(
            f"board: ended the at-rest sessions of merged pull requests: {', '.join(ended)}",
            flush=True,
        )
    if gone:
        # Git and a checkout holding the folder's lock can take minutes, too long for the poll.
        threading.Thread(
            target=_remove_worktrees,
            args=(server, engine, gone),
            name="board-merged-cleanup",
            daemon=True,
        ).start()
    return ended


def _remove_worktrees(server, engine, numbers: list[str]) -> None:
    """Removes the unchanged worktrees rebuilt for pull requests whose cards are gone.

    A pull request with a live session keeps them.
    """
    for pr in numbers:
        try:
            if any(s.pr == pr for s in live_sessions(engine, server.drivers)):
                continue
            kept = merged_worktrees.remove_clean(server.board, pr)
        except (OSError, RuntimeError, sessions.SessionError) as exc:
            print(f"board: could not clean up the worktrees of #{pr}: {exc}", flush=True)
            continue
        if kept:
            print(f"board: kept worktree for #{pr}. Check {', '.join(kept)}", flush=True)


def _at_rest(
    server,
    engine,
    sess,
    facts: dict,
    waiting: dict,
    driver_facts: dict,
    rows: list,
    repo_root,
    now: float,
) -> bool:
    """Whether this session can end without cutting anything off.

    A driver session is at rest once its agent has finished, logged nothing for
    `MERGED_REST_SECONDS` and runs nothing in the background. A terminal session gets the
    judgement an account move makes before a restart, with the conversation and folder vouched
    for: they only decide whether a restart is possible, and this restarts nothing.
    """
    name = sess.name
    if account_moves.is_moving(name):
        return False
    if name in driver_facts:
        state, quiet = driver_facts[name]
        if state not in DRIVER_AT_REST or quiet < MERGED_REST_SECONDS:
            return False
        driver = server.drivers.running(name)
        return driver is not None and not runs_behind(name, driver, server.drivers)
    if name not in facts:
        return False
    launched_in, root = engine.launched(name)
    ended = facts[name][0]
    if not ended and root is None:
        return False
    try:
        agent = session_agent(sess.pr, sess.kind)
    except ActionError:
        return False
    running, busy_below = account_moves.agent_under(rows, root, agent)
    found = launched_in and move_conversation(sess, launched_in, repo_root)
    transcript = found and conversation_file(sess, launched_in, repo_root)
    term = server.terminals.get(name)
    since = waiting.get(name)
    verdict, _ = account_moves.decide(
        ended=ended,
        running=running is not None,
        conversation=True,
        tree=True,
        reader=bool(term and term.has_readers),
        busy_below=busy_below or subagents_wrote(name),
        turn_open=account_moves.turn_open(transcript, agent) if transcript else None,
        screen=facts[name][2],
        at_rest=since is not None and now - since >= MERGED_REST_SECONDS,
        agent=agent,
    )
    return verdict in (account_moves.MOVE, account_moves.DONE)
