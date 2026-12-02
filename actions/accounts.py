"""Switching the Claude account, and restarting a session onto it."""

from __future__ import annotations

import subprocess
from pathlib import Path

import account_moves
import backends
import sessions
import todos
import workflow
from actions.claude import _brief, _claude_launch, _conversation_path, conversation_home, mark_fresh
from actions.common import ActionError, ActionResult


def account_action(provider, payload: dict) -> ActionResult:
    """Switch the Claude account every session uses, or check every account's limits.

    The switch swaps the login a newly started Claude reads, and nothing more: a
    Claude already running keeps the token it holds, for hours. So every session
    live at the moment of the switch is recorded as owed a move, and the
    workflow poll restarts each one on its own conversation once it is at rest
    (`account_moves`). Only a name the account tool itself just listed, and has
    a login for, is passed on.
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
    try:
        provider.use(name)
    except (RuntimeError, ValueError) as exc:
        raise ActionError(str(exc), 409) from exc
    # Read after the switch rather than before, so a session opened while the
    # tool was renewing a login is owed a move too.
    try:
        live = [s.name for s in backends.current().live()]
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
    """How to restart a live session on its own conversation, or None if it has none.

    Never `_claude_command`, whose answer to a conversation it cannot find is a
    fresh, empty one under the same id. That is right for opening a session and
    the worst possible outcome for moving one: the session would come back on
    the new account with nothing in it.
    """
    found = _move_conversation(sess, launched_in, repo_root)
    if found is None:
        return None
    cid, where = found
    launch = _claude_launch(sess.kind, model, _brief(sess.kind))
    return f"{launch} --resume {cid}", where


def conversation_file(sess: sessions.Session, launched_in: Path, repo_root: Path) -> Path | None:
    """The transcript of the conversation a move would resume, or None."""
    found = _move_conversation(sess, launched_in, repo_root)
    return None if found is None else _conversation_path(found[1], found[0])


def _move_conversation(
    sess: sessions.Session, launched_in: Path, repo_root: Path
) -> tuple[str, Path] | None:
    """The conversation id a session speaks under, and where Claude filed it."""
    cid = workflow.claude_id(sess.pr, sess.kind)
    if not cid:
        return None
    where = conversation_home(cid, launched_in, todos.main_checkout(repo_root))
    return None if where is None else (cid, where)


def move_session(
    engine, sess: sessions.Session, repo_root: Path, launched_in: Path, claude_command: str
) -> None:
    """Restart a session's Claude on its conversation, so it reads the active login.

    The model is the one the conversation last answered with, read from its
    transcript. The command line is only the fallback: it records the model at
    launch, so a session switched with `/model` since came back on the old one.
    """
    transcript = conversation_file(sess, launched_in, repo_root)
    model = (transcript and account_moves.conversation_model(transcript)) or account_moves.model_of(
        claude_command
    )
    command = move_command(sess, launched_in, repo_root, model)
    if command is None:
        raise ActionError("it has no saved conversation to resume", 409)
    line, where = command
    # Checked here rather than left to the relaunch, which kills the session
    # before it creates the new one: a worktree removed under a live session
    # would otherwise cost the session and bring nothing back.
    if not where.is_dir():
        raise ActionError(f"the folder it ran in, {where}, is gone", 409)
    engine.relaunch(sess.name, where, line)
    # The relaunched Claude reprints its conversation into the new pane, so the
    # next attach must not also be handed a rendered transcript beside it.
    mark_fresh(sess.name)
