"""Switching the Claude account, and restarting a session onto it."""

from __future__ import annotations

import subprocess
from pathlib import Path

from .. import account_moves, backends, sessions, todos, workflow
from .claude import _brief, _claude_launch, _conversation_path, conversation_home, mark_fresh
from .common import ActionError, ActionResult
from .pr_sessions import live_sessions


def account_action(
    provider,
    payload: dict,
    why: str | None = None,
    since: float | None = None,
    drivers=None,
) -> ActionResult:
    """Switches the Claude account every session uses, or checks every account's limits.

    A running Claude keeps the token it holds, so each session live at the switch, in a
    terminal or run by `drivers`, is recorded as owed a move and restarted once at rest
    (`account_moves`). `why` marks a switch the board made by itself, and `since` has the
    account tool refuse it when another switch landed after that time.
    """
    op = payload.get("op")
    if op == "refresh":
        started = provider.refresh(codex=True)
        return ActionResult(
            True,
            0,
            "checking every account's limits" if started else "a limits check is already running",
            [],
        )
    if op != "use":
        raise ActionError("unknown account action")
    name = str(payload.get("name") or "").strip()
    try:
        known = {a.get("name"): a for a in provider.read()["accounts"]}
    except RuntimeError as exc:
        raise ActionError(f"the account tool did not answer: {exc}", 409) from exc
    account = known.get(name)
    if account is None:
        raise ActionError(f"{name!r} is not an account the board knows")
    if not account.get("logged_in"):
        raise ActionError(
            f"{name} is not logged in yet, run claude-account {name} in a terminal first", 409
        )
    if account.get("active"):
        return ActionResult(True, 0, f"{name} is already the active account", [])
    previous = next((n for n, a in known.items() if a.get("active")), None)
    try:
        provider.use(name, since)
    except (RuntimeError, ValueError) as exc:
        raise ActionError(str(exc), 409) from exc
    account_moves.record_switch(name, previous, why)
    # Read after the switch, so a session opened during it is owed a move too.
    try:
        live = [s.name for s in live_sessions(backends.current(), drivers)]
    except (sessions.SessionError, subprocess.SubprocessError, OSError):
        return ActionResult(
            True,
            0,
            f"switched to {name}. New sessions start on it, but the running ones could not be "
            "listed, so they stay on the previous account until they are restarted",
            [],
        )
    account_moves.begin(name, live)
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


def move_command(
    sess: sessions.Session, launched_in: Path, repo_root: Path, model: str | None
) -> tuple[str, Path] | None:
    """Returns the command and folder that resume a session's conversation, or None.

    Never `_claude_command`, which starts an empty conversation when it cannot
    find the saved one, so a moved session would come back empty.
    """
    found = _move_conversation(sess, launched_in, repo_root)
    if found is None:
        return None
    cid, where = found
    launch = _claude_launch(sess.kind, model, _brief(sess.kind))
    return f"{launch} --resume {cid}", where


def conversation_file(sess: sessions.Session, launched_in: Path, repo_root: Path) -> Path | None:
    """Returns the transcript a move would resume, or None."""
    found = _move_conversation(sess, launched_in, repo_root)
    return None if found is None else _conversation_path(found[1], found[0])


def _move_conversation(
    sess: sessions.Session, launched_in: Path, repo_root: Path
) -> tuple[str, Path] | None:
    """Returns a session's conversation id and the folder Claude filed it under."""
    cid = workflow.claude_id(sess.pr, sess.kind)
    if not cid:
        return None
    where = conversation_home(cid, launched_in, todos.main_checkout(repo_root))
    return None if where is None else (cid, where)


def move_session(
    engine, sess: sessions.Session, repo_root: Path, launched_in: Path, claude_command: str
) -> None:
    """Restarts a session's Claude on its conversation, so it reads the active login.

    The model comes from the transcript first, since the launch command misses a
    later `/model` switch.
    """
    transcript = conversation_file(sess, launched_in, repo_root)
    model = (transcript and account_moves.conversation_model(transcript)) or account_moves.model_of(
        claude_command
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
