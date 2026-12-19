"""One conversation per Ask question. The driver logs are also the history index."""

from __future__ import annotations

import functools
import secrets
import threading
from dataclasses import replace
from pathlib import Path

from .. import account_moves, agent_driver, agents, sessions, settings, todos, workflow
from .claude import launch_driver, plan_launch
from .common import ActionError
from .pr_sessions import awaits_rejoin

# A resume and a deletion must not race each other on the same saved conversation.
_lock = threading.Lock()


@functools.lru_cache(maxsize=256)
def _summary(path: Path, _stamp: int, _size: int) -> tuple[str, str, int, float]:
    """Search the exchanges, leaving out tool output. A changed log invalidates its entry."""
    title = ""
    words = []
    replies = 0
    at = 0.0
    for event in agent_driver.read_events(path):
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
            replies += 1
        words.append(text)
    return title[:240], "\n".join(words).casefold(), replies, at


def questions(drivers, query: str = "") -> list[dict]:
    """List questions without starting a process, including the original shared Ask log."""
    rows = []
    term = query.strip().casefold()
    for path in agent_driver.agents_dir().glob(f"{sessions.board()}-ask*.ndjson"):
        name = path.stem
        parsed = sessions.parse_name(name)
        if not parsed or parsed[1] not in (sessions.QUESTION_KIND, sessions.ASK_KIND):
            continue
        try:
            stat = path.stat()
            title, words, replies, at = _summary(path, stat.st_mtime_ns, stat.st_size)
        except FileNotFoundError:
            continue
        if parsed[1] == sessions.ASK_KIND:
            title = "Earlier shared conversation"
        if term and term not in title.casefold() and term not in words:
            continue
        driver = drivers.running(name)
        try:
            meta = agent_driver.load_meta(name)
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
        raise ActionError("That is not an Ask conversation")
    if not agent_driver.log_path(name).is_file():
        raise ActionError("That question no longer exists", 404)
    return parsed


def delete_question(name: str, drivers) -> None:
    """Remove only this board's history and resume pointer. Provider transcripts stay intact."""
    with _lock:
        key, kind = _existing(name)
        if account_moves.is_moving(name) or awaits_rejoin(name, drivers):
            raise ActionError("The session is restarting. Try again shortly.", 409)
        try:
            drivers.end(name, hand_over=True)
            agent_driver.meta_path(name).unlink(missing_ok=True)
            workflow.forget_question(key, kind)
            agent_driver.log_path(name).unlink(missing_ok=True)
            _summary.cache_clear()
        except (agent_driver.AgentError, OSError) as exc:
            raise ActionError(f"Could not remove this conversation. {exc}", 409) from exc


def send_question(root: Path, drivers, name: str, text: str, model: str) -> str:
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
        if driver:
            if driver.state() in agent_driver.BUSY_STATES:
                raise ActionError("Wait for the current reply or stop it first", 409)
            if picked and agents.of_model(picked) != driver.agent:
                raise ActionError("Start a new question to switch providers")
            if picked != agent_driver.load_meta(name).get("model"):
                driver.set_model(picked)
            driver.send(text)
        else:
            launch = plan_launch(
                key, kind, todos.main_checkout(root), fresh, model=picked, prompt=text
            )
            if not fresh and not launch.resume:
                raise ActionError(
                    "The original conversation is unavailable. Start a new question.", 409
                )
            launch_driver(drivers, replace(launch, model=picked))
        return name


def ask_action(root: Path, drivers, payload: dict) -> dict:
    """The chat surface accepts no session commands, skills or permission options."""
    action = payload.get("action")
    name = str(payload.get("session") or "")
    try:
        if action == "send":
            name = send_question(
                root, drivers, name, str(payload.get("text") or ""), str(payload.get("model") or "")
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
