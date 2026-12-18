"""Restarts the agent view sessions whose Claude host runs older Pullman code, each once at rest.

A host keeps the code it started with, so after an update it lacks what the board and the page
gained since. A restart resumes the same conversation on the board's code.
"""

from __future__ import annotations

import contextlib
import threading
import time
from dataclasses import dataclass, field
from pathlib import Path

from . import account_moves, sessions, workflow
from .account_mover import open_stop, runs_unseen
from .actions.common import ActionError
from .actions.pr_sessions import reopen, resume_launch
from .agent_driver import AgentError, code_changed
from .providers import UnreadableState, file_stamp

# Each check reads every file of the package and the process table, so it does not ride every poll.
CHECK_SECONDS = 10.0


def package_stamps() -> dict[str, str]:
    """Returns the `file_stamp` of each Python file of this package, by path."""
    return {str(p): file_stamp(p) for p in sorted(Path(__file__).parent.rglob("*.py"))}


@dataclass
class Watch:
    """The code this board runs, and the sessions it restarted onto it."""

    code: dict[str, str] = field(default_factory=package_stamps)
    checked_at: float = 0.0
    # Each session is tried once per board run, so one that cannot restart is not ended again.
    tried: set[str] = field(default_factory=set)
    # Set when an ended session did not start again, which the next one would likely share.
    failed: bool = False


def advance(
    server, engine, driven: list, driver_facts: dict, waiting: dict, by_pr: dict, now: float
) -> None:
    """Starts the restart of the next of the `driven` sessions that is on older code and at rest.

    A new host loads the code on disk, so nothing restarts while that differs from the board's
    own. Otherwise a session would run newer code than its board, and restart on every pull.
    """
    watch: Watch = server.code_watch
    if watch.failed or now - watch.checked_at < CHECK_SECONDS:
        return
    watch.checked_at = now
    # A session owed an account move gets the current code with it. One an API error or a usage
    # limit stopped is left as it is, since a restart would hide that error from its retry.
    left = {
        *(account_moves.pending() or {}).get("sessions", []),
        *server.account_watch.cut_off,
        *server.error_retry.current,
        *watch.tried,
    }
    due = [
        sess
        for sess in driven
        if sess.name not in left
        and driver_facts[sess.name][0] == "idle"
        and waiting.get(sess.name) is not None
        and not _finished(sess, by_pr)
        and server.drivers.outdated(sess.name)
    ]
    if not due or any(account_moves.is_moving(s.name) for s in driven) or code_changed(watch.code):
        return
    rows = account_moves.process_table()
    for sess in due:
        if not _runs_something(server, engine, sess, driver_facts, rows, now):
            _restart(server, engine, sess, open_stop(sess, by_pr))
            return


def _finished(sess: sessions.Session, by_pr: dict) -> bool:
    """Whether the session's pull request is merged or closed, so it ends soon anyway."""
    return by_pr.get(sess.pr, {}).get("state", "OPEN") != "OPEN"


def _runs_something(server, engine, sess, driver_facts: dict, rows, now: float) -> bool:
    """Whether a restart would end something: work in the background, or a timer Claude holds."""
    return runs_unseen(server, engine, sess, driver_facts, rows, now) or server.drivers.keeps_timer(
        sess.name
    )


def _restart(server, engine, sess: sessions.Session, stop_at: float | None) -> None:
    """Restarts one session in the background, unless it woke since it was judged at rest.

    `stop_at` stamps the question a converge run rests on, see `open_stop`. It is recorded as
    asked again, since a session at rest has no question open that the restart could close.
    """
    if not account_moves.claim(sess.name):
        return

    def run() -> None:
        watch: Watch = server.code_watch
        ending = False
        try:
            driver = server.drivers.running(sess.name)
            if driver is None:
                return
            # Marked before the check, so code that does not load is not tried on every poll.
            watch.tried.add(sess.name)
            launch = resume_launch(
                server.board.cfg.repo_root, sess.pr, sess.kind, engine, server.drivers
            )
            if not launch.cwd.is_dir():
                raise ActionError("the folder its conversation ran in is gone")
            driver.check_host()
            # Judged last, since the check can take a while. Whoever sends a prompt marks the
            # session as heard from before looking for the claim, so the prompt is seen here or
            # held back from the old host.
            now = time.time()
            facts = server.drivers.facts(now)
            rows = account_moves.process_table()
            if facts.get(sess.name, ("",))[0] != "idle" or _runs_something(
                server, engine, sess, facts, rows, now
            ):
                watch.tried.discard(sess.name)
                return
            ending = True
            pending = reopen(launch, "agent", engine, server.drivers)
            if pending is not None:
                # Raises `AgentError` when the new agent failed to start.
                pending.started()
            print(f"board: restarted {sess.name} on the current code", flush=True)
            if stop_at is not None:
                with contextlib.suppress(UnreadableState):
                    workflow.set_reasked(sess.pr, stop_at)
        except (ActionError, AgentError, sessions.SessionError, OSError) as exc:
            watch.failed = ending
            print(f"board: could not restart {sess.name} on the current code: {exc}", flush=True)
        finally:
            account_moves.release(sess.name)
            server.board.forget_sessions()

    threading.Thread(target=run, name="board-code-restart", daemon=True).start()
