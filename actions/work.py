"""Work started from a prompt: todos, the backlog, ask, the coordinator and the trunk-red lead."""

from __future__ import annotations

from pathlib import Path

import account_moves
import attention
import backends
import backlog
import sessions
import settings
import todos
from actions.claude import (
    CLAUDE_BOOT_TIMEOUT,
    _brief,
    _claude_command,
    mark_fresh,
    resumable_conversation,
)
from actions.common import ActionError, ActionResult
from actions.pr_sessions import park_sessions


def _refuse_long_prompt(prompt: str) -> None:
    """Refuse a prompt past the cap, saying by how much.

    The bare "too long to save" said neither what the limit was nor how far over
    the prompt sat, so the only way to find out was to delete words and press
    the button again.
    """
    if len(prompt) > todos.MAX_PROMPT:
        raise ActionError(
            f"that prompt is {len(prompt)} characters and the limit is "
            f"{todos.MAX_PROMPT}. Shorten it, or put the detail in a file and "
            "point the prompt at it."
        )


def todo_action(
    repo_root: Path, payload: dict, prefix: str | None = None
) -> tuple[ActionResult, str | None]:
    """The board's saved-prompt list: add, remove, start.

    Returns the result plus the work session's name when one was started, so
    the page can open its terminal straight away. Starting spawns a fresh
    session in the main checkout typing `<prefix><prompt>`, `[work] prefix`
    being a command such as `/pr ` that makes its own worktree off the trunk,
    so the main checkout is the right place to stand. The session is
    interactive so a plan approval happens in the page's terminal like every
    other session.
    """
    action = str(payload.get("action", "")).strip()
    if action == "add":
        prompt = str(payload.get("prompt", "")).strip()
        if not prompt:
            raise ActionError("the prompt is empty")
        _refuse_long_prompt(prompt)
        item = todos.add(
            prompt,
            plain=bool(payload.get("plain")),
            model=settings.clean_model(payload.get("model")),
        )
        if payload.get("start"):
            return _todo_start(repo_root, item, prefix)
        return ActionResult(True, 0, "saved", []), None
    if action == "remove":
        removed = todos.remove(str(payload.get("id", "")))
        # The id rides back so the page can offer an undo, and the message
        # names the prompt: "removed" alone gives a misclick nothing to
        # recognise, which is how one went missing without being noticed.
        if removed is None:
            # "Already gone" is the truth for a second press of Remove, and a
            # lie for a call that never named a saved prompt: it reported a
            # removal that could not have happened, which is how a caller
            # passing the wrong key stayed hidden. The trash is what tells the
            # two apart.
            if todos.was_removed(str(payload.get("id", ""))):
                return ActionResult(True, 0, "already gone", []), None
            raise ActionError("no saved prompt with that id")
        short = removed["prompt"][:48] + ("…" if len(removed["prompt"]) > 48 else "")
        return ActionResult(True, 0, f"removed “{short}”", [removed["id"]]), None
    if action == "edit":
        prompt = str(payload.get("prompt", "")).strip()
        if not prompt:
            raise ActionError("the prompt is empty")
        _refuse_long_prompt(prompt)
        item = todos.edit(
            str(payload.get("id", "")),
            prompt,
            plain=bool(payload.get("plain")),
            model=settings.clean_model(payload.get("model")),
        )
        if item is None:
            raise ActionError("no saved prompt with that id")
        # Said plainly rather than left to be discovered. The card is what a
        # start types, so editing one that has already run changes the next
        # start and reaches nothing in the conversation already holding the old
        # words — which is not what "saved" implies on its own.
        if item.get("started_at"):
            return ActionResult(True, 0, "saved — its session still has the old prompt", []), None
        return ActionResult(True, 0, "saved", []), None
    if action == "rename":
        # A title is display only: the prompt is still what gets typed into the
        # session, and clearing the title puts it back as the name. So this can
        # never lose what the user wrote, which is why it needs no confirmation.
        item = todos.rename(str(payload.get("id", "")), str(payload.get("title", "")))
        if item is None:
            raise ActionError("no saved prompt with that id")
        named = "named" if item.get("title") else "back to its prompt"
        return ActionResult(True, 0, named, []), None
    if action == "pin":
        item = todos.set_pinned(str(payload.get("id", "")), bool(payload.get("pinned")))
        if item is None:
            raise ActionError("no saved prompt with that id")
        return ActionResult(True, 0, "pinned" if item["pinned"] else "unpinned", []), None
    if action == "restore":
        item = todos.restore(str(payload.get("id", "")))
        return ActionResult(bool(item), 0, "restored" if item else "nothing to restore", []), None
    if action == "start":
        wanted = str(payload.get("id", ""))
        item = next((i for i in todos.load() if i["id"] == wanted), None)
        if item is None:
            raise ActionError("no saved prompt with that id")
        return _todo_start(repo_root, item, prefix)
    if action == "park":
        wanted = str(payload.get("id", ""))
        item = next((i for i in todos.load() if i["id"] == wanted), None)
        if item is None:
            raise ActionError("no saved prompt with that id")
        engine = backends.current()
        if not engine.available():
            raise ActionError("zmx is not installed, so the board cannot hold sessions", 409)
        ended = park_sessions(engine, lambda s: s.name == item.get("session"))
        # Kept exactly as it was, `started_at` included: that is what tells the
        # next start to resume rather than to type the prompt again, so a parked
        # card must not look like one that was never started.
        return ActionResult(True, 0, "parked" if ended else "nothing to park", []), None
    raise ActionError("action must be add, edit, remove, rename, pin, restore, start or park")


def _todo_start(repo_root: Path, item: dict, prefix: str | None) -> tuple[ActionResult, str]:
    """Start this prompt's session, or bring an existing one back.

    Never `fresh`: the conversation id is remembered, so a work session whose
    Claude has exited resumes where it stopped rather than starting the same
    work over from an empty context. The prompt is typed only the first time
    for the same reason — a resumed conversation already has it.
    """
    engine = backends.current()
    if not engine.available():
        raise ActionError("zmx is not installed, so the board cannot hold sessions", 409)
    first_time = not item.get("started_at")
    # Whether there is really a conversation to come back to, asked before the
    # session is made. `_claude_command` falls back to a fresh id when there is
    # not, which is right — resuming a conversation the OS has cleaned away
    # would leave a dead pane — but it is silent, and "its conversation resumed"
    # was reported either way. A conversation goes missing under a remembered id
    # more easily than it looks: they are filed by the directory Claude ran in,
    # so moving the board to a different checkout strands every earlier one.
    # Anchored on the main checkout, never on whichever tree this board happens
    # to run from. A work session has no worktree of its own — unlike a pull
    # request's, which must run in its branch — so there is nothing to gain from
    # the board's own root and a great deal to lose: a session started from a
    # worktree files its transcript under that directory, and every other board
    # then looks in the right place, finds nothing, and starts an empty
    # conversation under the same id. The work survives on disk and is
    # unreachable, which to the person looking at it is indistinguishable from
    # destroyed.
    if account_moves.is_moving(sessions.session_name(item["id"], "work")):
        raise ActionError("that session is restarting on the new account — try again shortly", 409)
    home = todos.main_checkout(repo_root)
    resuming = resumable_conversation(item["id"], "work", home)
    try:
        work_command, work_home = _claude_command(
            item["id"], "work", home, fresh=False, model=item.get("model")
        )
        name, started = engine.ensure(item["id"], work_home, work_command, "work")
        if started:
            # A just-launched pane resumes its conversation and reprints it
            # from the top, so the terminal must not also be handed a rendered
            # transcript beside the replay.
            mark_fresh(name)
        # Typed whenever the conversation behind the session is empty, not only
        # the very first time. A prompt whose conversation could not be found
        # otherwise opened a blank Claude that was never told what to work on —
        # the session looked brought back and could do nothing.
        typed = True
        delivered = True
        # A card saved with the prefix switch off goes in verbatim, as does
        # every card on a board whose config names no prefix.
        lead = "" if item.get("plain") or not prefix else prefix
        if started and (first_time or not resuming):
            typed = engine.wait_until_ready(name, CLAUDE_BOOT_TIMEOUT)
            # As written, line breaks and all: it goes as one paste, so a
            # newline no longer submits half of it.
            delivered = engine.send_prompt(name, item["prompt"], lead)
        todos.mark_started(item["id"], name)
        if started and not delivered:
            # The card still holds the prompt, so saying so is the whole remedy.
            message = "started, but the prompt did not reach Claude — paste it in from the card"
        elif started and first_time and not typed:
            # Typed anyway — a prompt a second from being drawn is worth the
            # attempt — but never reported as started when the board could not
            # confirm Claude was listening. A session that silently swallowed
            # its prompt looks identical to one working on it, which is what
            # made the empty session so puzzling to find.
            message = "started, but Claude was slow to wake — check the prompt landed"
        elif started and first_time:
            if lead:
                message = f"started — {lead.strip()} is planning"
            else:
                message = "started — Claude has the prompt"
        elif started and resuming:
            message = "brought back — its conversation resumed"
        elif started:
            message = "its earlier conversation is gone — started again from the prompt"
        else:
            message = "already running — attaching"
        return ActionResult(True, 0, message, [name]), name
    except sessions.SessionError as exc:
        raise ActionError(f"the work session could not be prepared: {exc}", 409) from exc


def _brief_kept_session(engine: object, name: str, prompt: str, what: str) -> None:
    """Hand a session the board keeps alive its first prompt, or end it.

    One left standing without it is ended rather than reported and kept: a
    Claude that never came up leaves a shell, which its supervisor reads as a
    session at work and so never starts again. Ended, the next tick finds it
    absent and starts it again under the respawn backoff.
    """
    mark_fresh(name)
    engine.wait_until_ready(name, CLAUDE_BOOT_TIMEOUT)
    if not engine.send_prompt(name, prompt):
        engine.kill(name)
        raise ActionError(
            f"{what} started, but its first prompt did not reach it, so it was ended to retry",
            409,
        )


def start_trunk_red_lead(repo_root: Path, prompt: str, engine: object | None = None) -> str:
    """Start the trunk-red lead on a fresh conversation and hand it its brief.

    In the main checkout, like a work session, so its transcript is filed where
    every board looks and it stands in no branch's worktree. Fresh every time:
    the brief has it rebuild what it owns from the claim record and the fix
    branches, so a lead that died mid-fix is taken over by the next one rather
    than resumed into whatever killed it.
    """
    engine = engine if engine is not None else backends.current()
    if not engine.available():
        raise ActionError("no session backend is installed, so the lead cannot be held", 409)
    home = todos.main_checkout(repo_root)
    command, where = _claude_command(
        sessions.TRUNK_RED_ID, sessions.TRUNK_RED_KIND, home, fresh=True
    )
    try:
        name, started = engine.ensure(
            sessions.TRUNK_RED_ID, where, command, sessions.TRUNK_RED_KIND
        )
        if not started:
            return name
        _brief_kept_session(engine, name, prompt, "the trunk-red lead")
    except sessions.SessionError as exc:
        raise ActionError(f"the trunk-red lead could not be started: {exc}", 409) from exc
    return name


def start_ask(repo_root: Path, fresh: bool = False, engine: object | None = None) -> ActionResult:
    """Open the session for asking anything, starting it when it is not running.

    One conversation for every question, resumed each time, so a question needs
    no card and no branch. `fresh` replaces it with an empty one, and the one it
    replaces stays recorded as superseded, as a fresh review's does. In the main
    checkout, so it can read the code it is asked about, and so its transcript
    is filed where every board looks.
    """
    engine = engine if engine is not None else backends.current()
    if not engine.available():
        raise ActionError("no session backend is installed, so the board cannot hold sessions", 409)
    if account_moves.is_moving(sessions.fixed_name(sessions.ASK_KIND)):
        raise ActionError(
            "the ask session is restarting on the new account, try again shortly", 409
        )
    home = todos.main_checkout(repo_root)
    command, where = _claude_command(
        sessions.ASK_ID, sessions.ASK_KIND, home, fresh=fresh, brief=_brief(sessions.ASK_KIND)
    )
    try:
        if fresh:
            name, started = engine.restart(sessions.ASK_ID, where, command, sessions.ASK_KIND), True
        else:
            name, started = engine.ensure(sessions.ASK_ID, where, command, sessions.ASK_KIND)
    except sessions.SessionError as exc:
        raise ActionError(f"the ask session could not be started: {exc}", 409) from exc
    if started:
        mark_fresh(name)
    if fresh:
        message = "fresh chat started, /resume brings back the last one"
    elif started:
        message = "ask session started"
    else:
        message = "ask session open"
    return ActionResult(True, 0, message, [name])


def start_coordinator(
    repo_root: Path,
    prompt: str,
    fresh: bool = False,
    model: str | None = None,
    engine: object | None = None,
) -> ActionResult:
    """Open the coordinator, starting it when it is not running, with a pass to run.

    Resumed rather than fresh, unlike the trunk-red lead: the operator answers its
    questions in this conversation, and a restart that dropped it would lose the
    answers. What it acts on is rebuilt from the board each pass, so resuming
    carries no stale state. `prompt` is typed only into a session this started,
    since one already running is mid-pass or resting with its own context.
    """
    engine = engine if engine is not None else backends.current()
    if not engine.available():
        raise ActionError("no session backend is installed, so the board cannot hold sessions", 409)
    if account_moves.is_moving(sessions.fixed_name(sessions.COORD_KIND)):
        raise ActionError(
            "the coordinator is restarting on the new account, try again shortly", 409
        )
    home = todos.main_checkout(repo_root)
    command, where = _claude_command(
        sessions.COORD_ID,
        sessions.COORD_KIND,
        home,
        fresh=fresh,
        model=model,
        brief=_brief(sessions.COORD_KIND),
    )
    try:
        if fresh:
            name = engine.restart(sessions.COORD_ID, where, command, sessions.COORD_KIND)
            started = True
        else:
            name, started = engine.ensure(sessions.COORD_ID, where, command, sessions.COORD_KIND)
        if not started:
            return ActionResult(True, 0, "coordinator open", [name])
        _brief_kept_session(engine, name, prompt, "the coordinator")
    except sessions.SessionError as exc:
        raise ActionError(f"the coordinator could not be started: {exc}", 409) from exc
    message = (
        "fresh coordinator started, /resume brings back the last one"
        if fresh
        else ("coordinator started, running a pass")
    )
    return ActionResult(True, 0, message, [name])


BACKLOG_ACTIONS = ("add", "edit", "remove", "move", "run", "restore")


def backlog_session(subject: str) -> str:
    """The session a subject's backlog fires into.

    A pull request has several sessions and this names `main` alone. The others
    are each driving something of their own — a review is answering its own
    findings, a converge run is mid-cycle — and a prompt from a list written
    about the branch is not an answer to any of them. A work card has exactly
    one session, so there is nothing to choose.
    """
    subject = backlog.clean_subject(subject)
    if subject.startswith("work-"):
        return sessions.session_name(subject[len("work-") :], sessions.WORK_KIND)
    return sessions.session_name(subject[len("pr-") :], "main")


def backlog_action(payload: dict) -> ActionResult:
    """A session's queue of prompts: add, edit, remove, reorder, fire, put back."""
    action = str(payload.get("action", "")).strip()
    if action not in BACKLOG_ACTIONS:
        raise ActionError(f"action must be one of {', '.join(BACKLOG_ACTIONS)}")
    try:
        subject = backlog.clean_subject(payload.get("subject"))
    except backlog.BacklogError as exc:
        raise ActionError(str(exc)) from exc
    item_id = str(payload.get("id", ""))

    try:
        if action == "add":
            backlog.add(subject, str(payload.get("prompt", "")))
            return ActionResult(True, 0, "queued", [])
        if action == "edit":
            if backlog.edit(subject, item_id, str(payload.get("prompt", ""))) is None:
                raise ActionError("no queued prompt with that id")
            return ActionResult(True, 0, "saved", [])
        if action == "remove":
            if backlog.remove(subject, item_id) is None:
                raise ActionError("no queued prompt with that id")
            return ActionResult(True, 0, "removed", [])
        if action == "move":
            if backlog.move(subject, item_id, int(payload.get("delta") or 0)) is None:
                raise ActionError("no queued prompt with that id")
            return ActionResult(True, 0, "moved", [])
        if action == "restore":
            if backlog.restore_sent(subject, item_id) is None:
                raise ActionError("that prompt is not in the sent list")
            return ActionResult(True, 0, "back at the top", [])
    except backlog.BacklogError as exc:
        raise ActionError(str(exc)) from exc
    return _backlog_run(subject, bool(payload.get("force")))


def _backlog_run(subject: str, force: bool) -> ActionResult:
    """Type the top prompt into the session and take it off the queue.

    The order matters and is the whole safety of it: the prompt is read first,
    sent second, and only removed once the send has returned. A queue emptied
    by a send that then failed is a prompt the operator has to reconstruct from
    memory, which is the thing this store exists to prevent.
    """
    queued = backlog.load(subject)["items"]
    if not queued:
        raise ActionError("there is nothing queued to run")
    name = backlog_session(subject)
    engine = backends.current()
    if not engine.available():
        raise ActionError("zmx is not installed, so the board cannot reach the session", 409)
    if not any(s.name == name for s in engine.live()):
        # Never started as a side effect. Opening a session is a bigger action
        # than this button offers, and one started here would be handed the
        # prompt before anybody had seen what it opened into.
        raise ActionError("that session is not open — open it first, then run this", 409)
    # Not overridable: a prompt typed while the Claude behind it is being
    # replaced is lost whatever the operator meant, and then taken off the queue.
    if account_moves.is_moving(name):
        raise ActionError("that session is restarting on the new account — try again shortly", 409)
    if not force:
        ok, why = attention.ready_for_a_prompt(engine.screen(name))
        if not ok:
            raise ActionError(f"the session is busy: {why}", 409)
    item = queued[0]
    # As one paste, for the reason `send_prompt` gives. Left on the queue when it
    # did not land, since the queue is the only copy the operator has.
    if not engine.send_prompt(name, item["prompt"]):
        raise ActionError("the prompt did not reach the session, so it stays queued", 409)
    backlog.pop_top(subject)
    return ActionResult(True, 0, "sent to the session", [name])
