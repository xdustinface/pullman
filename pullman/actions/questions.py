"""One conversation per Chat question. The driver logs are also the history index."""

from __future__ import annotations

import secrets
import shutil
import threading
from dataclasses import replace
from pathlib import Path

from .. import account_moves, agent_driver, agents, sessions, settings, state, todos, workflow
from ..providers import write_json
from .claude import chat_directory, launch_driver, plan_launch
from .common import ActionError
from .pr_sessions import awaits_rejoin, end_session

# A resume and a deletion must not race each other on the same saved conversation.
_lock = threading.Lock()
# A chat can always resume from its transcript. Avoid keeping one process per past question.
CHAT_IDLE_SECONDS = 15 * 60


# Each log's summary with the modification time, size and newest held event it was read at.
_summaries: dict[Path, tuple[tuple[int, int, int], tuple[str, str, int, float]]] = {}


def _summary(path: Path) -> tuple[str, str, int, float]:
    """Returns a log's title, searchable words, reply count and time, leaving out tool output."""
    title = ""
    words = []
    replies = set()
    at = 0.0
    for event in agent_driver.LiveTail(path).read():
        if event.get("type") == "queued" and not title:
            for message in event.get("messages", []):
                if message.get("item") is None:
                    title = message["text"]
                    at = event["at"]
                    break
        if event.get("type") != "message" or event.get("parent"):
            continue
        text = event.get("text") or ""
        if event.get("role") == "user":
            title = title or text
            at = event["at"]
        elif event.get("role") == "assistant":
            replies.add(event.get("turn"))
        words.append(text)
    return title[:240], "\n".join(words).casefold(), len(replies), at


def questions(drivers, query: str = "") -> list[dict]:
    """List questions without starting a process, including the original shared Ask log."""
    rows = []
    term = query.strip().casefold()
    logs = list(agent_driver.agents_dir().glob(f"{sessions.board()}-ask*.ndjson"))
    for gone in set(_summaries) - set(logs):
        _summaries.pop(gone, None)
    for path in logs:
        name = path.stem
        parsed = sessions.parse_name(name)
        if not parsed or parsed[1] not in (sessions.QUESTION_KIND, sessions.ASK_KIND):
            continue
        newest = agent_driver.newest_held(path)
        try:
            stat = path.stat()
            stamp = (stat.st_mtime_ns, stat.st_size, newest)
            held = _summaries.get(path)
            if held is None or held[0] != stamp:
                held = _summaries[path] = (stamp, _summary(path))
        except FileNotFoundError:
            continue
        title, words, replies, at = held[1]
        if parsed[1] == sessions.ASK_KIND:
            title = "Earlier shared conversation"
        if term and term not in title.casefold() and term not in words:
            continue
        driver = drivers.running(name)
        try:
            meta = drivers.describe(name) if driver else agent_driver.load_meta(name)
        except agent_driver.AgentError:
            # A broken resume record should not hide this or other conversations.
            meta = {}
        rows.append(
            {
                "session": name,
                "title": title or "Unanswered question",
                "at": at or stat.st_mtime,
                "replies": replies,
                "model": meta.get("model"),
                "agent": meta.get("agent"),
                "state": driver.state() if driver else "exited",
            }
        )
    return sorted(rows, key=lambda row: row["at"], reverse=True)


def _existing(name: str) -> tuple[str, str]:
    parsed = sessions.parse_name(name)
    if not parsed or parsed[1] not in (sessions.QUESTION_KIND, sessions.ASK_KIND):
        raise ActionError("That is not a Chat conversation")
    if not agent_driver.log_path(name).is_file():
        raise ActionError("That question no longer exists", 404)
    return parsed


def park_idle_chats(drivers, now: float) -> list[str]:
    """Free idle chat processes without ending a reply or losing its history."""
    ended = []
    with _lock:
        for session in drivers.live():
            if session.kind != sessions.QUESTION_KIND or now - session.touched < CHAT_IDLE_SECONDS:
                continue
            name = session.name
            driver = drivers.running(name)
            if not driver or driver.state() != "idle" or account_moves.is_moving(name):
                continue
            try:
                if drivers.end(name, hand_over=True):
                    ended.append(name)
            except agent_driver.AgentError as exc:
                print(f"board: could not park {name}: {exc}", flush=True)
    return ended


def end_shared_chat(engine, drivers) -> list[str]:
    """Ends the shared Chat that an earlier version left running, and keeps its history.

    The page shows that conversation read only, so nothing can use its process.
    """
    name = sessions.fixed_name(sessions.ASK_KIND)
    if account_moves.is_moving(name):
        return []
    if not engine.exists(name) and all(s.name != name for s in drivers.live()):
        return []
    try:
        end_session(engine, name, drivers)
    except sessions.SessionError as exc:
        print(f"board: could not end {name}: {exc}", flush=True)
        return []
    return [name]


def delete_question(name: str, drivers) -> None:
    """Remove only this board's history and resume pointer. Provider transcripts stay intact."""
    with _lock:
        key, kind = _existing(name)
        if account_moves.is_moving(name) or awaits_rejoin(name, drivers):
            raise ActionError("The session is restarting. Try again shortly.", 409)
        # An unreadable record refuses the deletion before anything is removed.
        workflow.claude_id(key, kind)
        try:
            drivers.end(name, hand_over=True)
            if kind == sessions.QUESTION_KIND and chat_directory(name).exists():
                shutil.rmtree(chat_directory(name))
            agent_driver.meta_path(name).unlink(missing_ok=True)
            # The log goes last, since it lists the question and lets a failed deletion be retried.
            workflow.forget_question(key, kind)
            agent_driver.log_path(name).unlink(missing_ok=True)
            _summaries.pop(agent_driver.log_path(name), None)
        except (agent_driver.AgentError, OSError) as exc:
            raise ActionError(f"Could not remove this conversation. {exc}", 409) from exc


def _board_context(board) -> dict:
    """Expose just the status fields, never task prompts, build commands or account settings."""
    snap = board.snapshot()
    lanes = ((snap.get("panels") or {}).get("lanes") or {}).get("data") or {}
    issues = board.issues.listing() if board.issues else {}

    def fields(row, *keys):
        return {key: row[key] for key in keys if key in row}

    return {
        "at": snap.get("now"),
        "project": fields(snap.get("project") or {}, "name", "repo", "trunk"),
        "pulls": [
            fields(
                row,
                "number",
                "title",
                "branch",
                "base",
                "draft",
                "checks",
                "checks_failing",
                "verdict",
                "mergeable",
                "bucket",
            )
            for row in snap.get("pulls") or []
        ],
        "lanes": [
            fields(row, "n", "occupied", "alive", "held", "branch", "reserved")
            for row in lanes.get("slots") or []
        ],
        "builds_waiting": len(lanes.get("waiters") or []),
        "issues_complete": issues.get("complete", False),
        "issues": [fields(row, "number", "title", "state") for row in issues.get("issues") or []],
    }


def _prepare_files(name: str, text: str, files: object, board) -> None:
    """Link only this message's board uploads into the chat's private working directory."""
    if not isinstance(files, list):
        raise ActionError("Expected a list of attachments")
    attachments = []
    for path in files:
        source = state.stored_drop(path) if isinstance(path, str) and path in text else None
        if not source:
            raise ActionError("Attach the file again using the paperclip")
        attachments.append(source)
    directory = chat_directory(name)
    directory.mkdir(parents=True, exist_ok=True)
    for source in attachments:
        target = directory / "drops" / source.parent.name / source.name
        target.parent.mkdir(parents=True, exist_ok=True)
        if not target.exists():
            target.hardlink_to(source)
    write_json(directory / "board.json", _board_context(board), pretty=True)


def send_question(
    root: Path, drivers, name: str, text: str, model: str, files: object, board
) -> str:
    """Send the initial prompt at launch, or continue only the named conversation."""
    if not text.strip() or len(text) > todos.MAX_PROMPT:
        raise ActionError(f"Enter a question of up to {todos.MAX_PROMPT} characters")
    picked = settings.clean_model(model)
    if model and (not picked or agents.of_model(picked) != agents.CLAUDE):
        raise ActionError("Unknown model")
    with _lock:
        fresh = not name
        if fresh:
            key = "ask-" + secrets.token_hex(6)
            kind = sessions.QUESTION_KIND
            name = sessions.session_name(key, kind)
        else:
            key, kind = _existing(name)
            if kind != sessions.QUESTION_KIND:
                raise ActionError("The earlier shared conversation is read only", 409)
            if account_moves.is_moving(name) or awaits_rejoin(name, drivers):
                raise ActionError("The session is restarting. Try again shortly.", 409)
        driver = drivers.running(name)
        if driver and driver.state() in agent_driver.BUSY_STATES:
            raise ActionError("Wait for the current reply or stop it first", 409)
        if not driver:
            launch = plan_launch(
                key, kind, todos.main_checkout(root), fresh, model=picked, prompt=text
            )
            if not fresh and not launch.resume:
                raise ActionError(
                    "The original conversation is unavailable. Start a new question.", 409
                )
        try:
            _prepare_files(name, text, files, board)
            if driver:
                drivers.touch(name)
                if picked != agent_driver.load_meta(name).get("model"):
                    driver.set_model(picked)
                driver.send(text)
            else:
                launch_driver(drivers, replace(launch, model=picked))
        except (OSError, ActionError, agent_driver.AgentError) as exc:
            if fresh:
                shutil.rmtree(chat_directory(name), ignore_errors=True)
            if isinstance(exc, OSError):
                raise ActionError(f"Could not prepare Chat files. {exc}", 409) from exc
            raise
        return name


def ask_action(root: Path, drivers, payload: dict, board) -> dict:
    """The chat surface accepts no session commands, skills or permission options."""
    action = payload.get("action")
    name = str(payload.get("session") or "")
    try:
        if action == "send":
            name = send_question(
                root,
                drivers,
                name,
                str(payload.get("text") or ""),
                str(payload.get("model") or ""),
                payload.get("files", []),
                board,
            )
        elif action == "delete":
            delete_question(name, drivers)
        elif action == "stop":
            if _existing(name)[1] != sessions.QUESTION_KIND:
                raise ActionError("That is not a question session")
            drivers.command(name, {"command": "interrupt"})
        elif action != "list":
            raise ActionError("Reload the board to use the new question history", 409)
        return {
            "ok": True,
            "session": name,
            "questions": questions(drivers, str(payload.get("query") or "")),
        }
    except agent_driver.AgentError as exc:
        raise ActionError(str(exc), 409) from exc
