"""Adding, switching and removing accounts, and restarting a session onto the one in use."""

from __future__ import annotations

import subprocess
from pathlib import Path

from .. import (
    account_moves,
    accounts,
    agents,
    backends,
    session_outputs,
    sessions,
    todos,
    workflow,
)
from ..accounts import store
from ..providers import UnreadableState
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

# Longer than any code a provider shows, and it only guards against a paste gone wrong.
CODE_MAX = 4096

STORING_KEY = "the key is already being stored"


def account_action(provider, payload: dict, drivers=None) -> ActionResult:
    """Does what the page asks of the accounts: use, add, sign in, remove or refresh."""
    op = payload.get("op")
    if op == "refresh":
        started = provider.refresh()
        return ActionResult(
            True,
            0,
            "checking every account's limits" if started else "a limits check is already running",
            [],
        )
    if op == "add":
        return _add(provider, payload.get("provider"), payload.get("api") is True)
    if op == "code":
        return _paste(provider, payload.get("code"))
    if op == "cancel":
        if not provider.sign_ins.withdraw():
            raise ActionError(STORING_KEY, 409)
        return ActionResult(True, 0, "closed the sign-in", [])
    act = {"use": _use, "sign_in": _sign_in, "remove": _remove}.get(op)
    if act is None:
        raise ActionError("unknown account action")
    wanted = (payload.get("provider"), payload.get("account"))
    account = next((a for a in accounts.listed() if (a.provider, a.id) == wanted), None)
    if account is None:
        raise ActionError("that account is not in the list any more", 409)
    return act(provider, account, drivers)


def _add(provider, kind: object, api: bool) -> ActionResult:
    if kind not in accounts.installed():
        raise ActionError("that agent is not installed", 409)
    return _start(provider, kind, None, api)


def _sign_in(provider, account: store.Account, _drivers) -> ActionResult:
    return _start(provider, account.provider, account, accounts.on_api(account))


def _start(provider, kind: str, account: store.Account | None, api: bool) -> ActionResult:
    if not provider.sign_ins.start(kind, account, api):
        raise ActionError(STORING_KEY, 409)
    return ActionResult(True, 0, _to_finish(kind, api), [])


def _to_finish(kind: str, api: bool) -> str:
    """Returns what the operator does to finish a sign-in."""
    vendor = accounts.PROVIDERS[kind]
    if api and vendor.takes_key:
        return f"paste an API key to sign in to {vendor.label}"
    return f"finish signing in to {vendor.label} in your browser"


def _paste(provider, code: object) -> ActionResult:
    code = code.strip() if isinstance(code, str) else ""
    if not code or len(code) > CODE_MAX or not code.isprintable():
        raise ActionError("that is not a sign-in code")
    try:
        taken = provider.sign_ins.paste(code)
    except accounts.ProviderError as exc:
        raise ActionError(str(exc)) from exc
    if not taken:
        raise ActionError("no sign-in is waiting for a code", 409)
    return ActionResult(True, 0, "passed the code on", [])


def _remove(_provider, account: store.Account, _drivers) -> ActionResult:
    name = accounts.name(account)
    try:
        accounts.remove(account)
    except (accounts.ProviderError, OSError) as exc:
        raise ActionError(str(exc), 409) from exc
    return ActionResult(True, 0, f"removed {name}", [])


def _use(_provider, account: store.Account, drivers) -> ActionResult:
    """Switches the account sessions start on.

    A running agent keeps the login it started with, so each of its sessions live at the switch,
    in a terminal or run by `drivers`, is recorded as owed a move and restarted once at rest
    (`account_moves`).
    """
    kind = account.provider
    in_use = accounts.in_use(kind)
    previous = in_use and in_use.account
    if previous and previous.id == account.id:
        return ActionResult(True, 0, f"{accounts.name(previous)} is already in use", [])
    try:
        account = accounts.use(account)
    except accounts.ProviderError as exc:
        raise ActionError(str(exc), 409) from exc
    except OSError as exc:
        raise ActionError(f"the switch could not be saved: {exc}", 409) from exc
    return move_sessions(
        kind, accounts.name(account), previous and accounts.name(previous), drivers
    )[0]


def move_sessions(kind: str, name: str, previous: str | None, drivers) -> tuple[ActionResult, int]:
    """Owes a move onto `name` to every running session of `kind`, after a switch from `previous`.

    Returns what to say and how many sessions move.
    """
    account_moves.record_switch(name, previous, agent=kind)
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
        ), 0
    account_moves.begin(name, live, agent=kind)
    if not live:
        return ActionResult(True, 0, f"switched to {name}", []), 0
    count = "session" if len(live) == 1 else "sessions"
    return ActionResult(
        True,
        0,
        f"switched to {name}. New sessions start on it now, and the {len(live)} running "
        f"{count} move over one by one as each finishes what it is doing",
        [],
    ), len(live)


def take_host_switch(kind: object, previous: object, drivers) -> tuple[ActionResult, int]:
    """Moves this board's sessions of `kind` onto the account a host just switched every board to.

    `previous` names the account switched from. A board that took the switch on at a poll
    before the host asked keeps that move. Returns what to say and how many sessions move.
    """
    if kind not in accounts.PROVIDERS:
        raise ActionError("unknown agent")
    try:
        in_use = accounts.in_use(kind)
    except UnreadableState as exc:
        raise ActionError(str(exc), 409) from exc
    if in_use is None or in_use.switched_at is None:
        raise ActionError("no switch was made", 409)
    name = accounts.name(in_use.account)
    own = account_moves.last_switch(kind)
    if own is not None and in_use.switched_at <= own["at"]:
        record = account_moves.pending() or {}
        ran = record.get("agents", {})
        owed = [n for n in record.get("sessions", []) if ran.get(n, agents.CLAUDE) == kind]
        return ActionResult(True, 0, f"already moving to {name}", []), len(owed)
    return move_sessions(kind, name, previous if isinstance(previous, str) else None, drivers)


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
    sess: sessions.Session,
    launched_in: Path,
    repo_root: Path,
    model: str | None,
    effort: str | None = None,
) -> tuple[str, Path] | None:
    """Returns the command and folder that resume a session's conversation, or None.

    Never `_claude_command`, which starts an empty conversation when it cannot
    find the saved one, so a moved session would come back empty.
    """
    found = move_conversation(sess, launched_in, repo_root)
    if found is None:
        return None
    cid, where = found
    folder = session_outputs.artifact_folder(sess.kind, sess.pr)
    if agents.of_conversation(cid) == agents.CODEX:
        line = _codex_launch(
            resume=agents.codex_id(cid), folder=folder, cwd=where, session=sess.name
        )
        return line, where
    brief = _brief(sess.kind, sess.pr)
    launch = _claude_launch(
        sess.kind, model, brief, effort=effort, folder=folder, resumed=True, session=sess.name
    )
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

    Claude's model and effort come from the transcript first, since the launch command misses
    a later `/model` or `/effort`. A resumed Codex conversation keeps its own.
    """
    transcript = conversation_file(sess, launched_in, repo_root)
    model, effort = account_moves.conversation_model(transcript) if transcript else (None, None)
    model = model or account_moves.flag_of(agent_command, "--model")
    effort = effort or account_moves.flag_of(agent_command, "--effort")
    command = move_command(sess, launched_in, repo_root, model, effort)
    if command is None:
        raise ActionError("it has no saved conversation to resume", 409)
    line, where = command
    # Checked first, because the relaunch kills the session before creating the new one.
    if not where.is_dir():
        raise ActionError(f"the folder it ran in, {where}, is gone", 409)
    engine.relaunch(sess.name, where, line)
    mark_fresh(sess.name)
