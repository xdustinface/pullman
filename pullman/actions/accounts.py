"""Switching the account in use, and restarting a session onto it."""

from __future__ import annotations

import subprocess
from pathlib import Path

from .. import account_moves, accounts, agents, backends, sessions, todos, workflow
from ..accounts import checks, store
from .claude import (
    _brief,
    _claude_launch,
    _codex_launch,
    _conversation_path,
    conversation_cwd,
    conversation_home,
    mark_fresh,
    session_agent,
)
from .common import ActionError, ActionResult
from .pr_sessions import live_sessions


def account_action(provider, payload: dict, drivers=None) -> ActionResult:
    """Switches the account sessions start on, or checks every account's limits.

    A running agent keeps the login it started with, so each of its sessions live at the switch,
    in a terminal or run by `drivers`, is recorded as owed a move and restarted once at rest
    (`account_moves`).
    """
    op = payload.get("op")
    if op == "refresh":
        started = provider.refresh()
        return ActionResult(
            True,
            0,
            "checking every account's limits" if started else "a limits check is already running",
            [],
        )
    if op != "use":
        raise ActionError("unknown account action")
    kind, wanted = payload.get("provider"), payload.get("account")
    account = next((a for a in accounts.listed() if (a.provider, a.id) == (kind, wanted)), None)
    if account is None:
        raise ActionError("that account is not in the list any more", 409)
    previous = checks.known(store.in_use(kind).account)
    if previous.id == account.id:
        return ActionResult(True, 0, f"{accounts.name(previous)} is already in use", [])
    try:
        account = accounts.use(account)
    except accounts.ProviderError as exc:
        raise ActionError(str(exc), 409) from exc
    except OSError as exc:
        raise ActionError(f"the switch could not be saved: {exc}", 409) from exc
    name = accounts.name(account)
    account_moves.record_switch(name, accounts.name(previous), agent=kind)
    # Read after the switch, so a session opened during it is owed a move too.
    try:
        live = [
            s.name
            for s in live_sessions(backends.current(), drivers)
            if running_agent(s, drivers) in (kind, None)
        ]
    except (sessions.SessionError, subprocess.SubprocessError, OSError):
        return ActionResult(
            True,
            0,
            f"switched to {name}. New sessions start on it, but the running ones could not be "
            "listed, so they stay on the previous account until they are restarted",
            [],
        )
    account_moves.begin(name, live, agent=kind)
    if not live:
        return ActionResult(True, 0, f"switched to {name}", [])
    count = "session" if len(live) == 1 else "sessions"
    return ActionResult(
        True,
        0,
        f"switched to {name}. New sessions start on it now, and the {len(live)} running "
        f"{count} move over one by one as each finishes what it is doing",
        [],
    )


def running_agent(sess: sessions.Session, drivers=None) -> str | None:
    """Returns the agent a session runs, or None when its record cannot be read."""
    driver = drivers and drivers.running(sess.name)
    if driver:
        return driver.agent
    try:
        return session_agent(sess.pr, sess.kind)
    except ActionError:
        return None


def move_command(
    sess: sessions.Session, launched_in: Path, repo_root: Path, model: str | None
) -> tuple[str, Path] | None:
    """Returns the command and folder that resume a session's conversation, or None.

    Never `_claude_command`, which starts an empty conversation when it cannot
    find the saved one, so a moved session would come back empty.
    """
    found = move_conversation(sess, launched_in, repo_root)
    if found is None:
        return None
    cid, where = found
    if agents.of_conversation(cid) == agents.CODEX:
        return _codex_launch(resume=agents.codex_id(cid)), where
    launch = _claude_launch(sess.kind, model, _brief(sess.kind))
    return f"{launch} --resume {cid}", where


def conversation_file(sess: sessions.Session, launched_in: Path, repo_root: Path) -> Path | None:
    """Returns the transcript a move would resume, or None."""
    found = move_conversation(sess, launched_in, repo_root)
    if found is None:
        return None
    if agents.of_conversation(found[0]) == agents.CODEX:
        return agents.codex_rollout(found[0])
    return _conversation_path(found[1], found[0])


def move_conversation(
    sess: sessions.Session, launched_in: Path, repo_root: Path
) -> tuple[str, Path] | None:
    """Returns a session's conversation id and the folder it resumes in, or None."""
    cid = workflow.claude_id(sess.pr, sess.kind)
    # A Codex launch still waiting for its id is newer than the recorded conversation.
    if not cid or workflow.codex_launch(sess.pr, sess.kind) is not None:
        return None
    if agents.of_conversation(cid) == agents.CODEX:
        # Codex records the folder itself, also one that is gone.
        where = conversation_cwd(cid, existing_only=False)
        return None if where is None else (cid, where)
    where = conversation_home(cid, launched_in, todos.main_checkout(repo_root))
    return None if where is None else (cid, where)


def move_session(
    engine, sess: sessions.Session, repo_root: Path, launched_in: Path, agent_command: str
) -> None:
    """Restarts a session on its conversation, so it starts on the account in use.

    Claude's model comes from the transcript first, since the launch command misses a
    later `/model` switch. A resumed Codex conversation keeps its own.
    """
    transcript = conversation_file(sess, launched_in, repo_root)
    model = (transcript and account_moves.conversation_model(transcript)) or account_moves.model_of(
        agent_command
    )
    command = move_command(sess, launched_in, repo_root, model)
    if command is None:
        raise ActionError("it has no saved conversation to resume", 409)
    line, where = command
    # Checked first, because the relaunch kills the session before creating the new one.
    if not where.is_dir():
        raise ActionError(f"the folder it ran in, {where}, is gone", 409)
    engine.relaunch(sess.name, where, line)
    mark_fresh(sess.name)
