"""The agent driver contract: the events a driver reports, the commands it takes, and its log.

A driver runs an agent through its programmatic interface instead of its terminal, which is why
it sits beside `SessionBackend` rather than inside it. Every event is appended to an NDJSON log
per session in the board's state directory, so a restarted board reattaches and replays the
history from there. `docs/agent-contract.md` describes each event and command.
"""

from __future__ import annotations

import json
import re
import threading
import time
from collections.abc import Callable
from pathlib import Path
from typing import Protocol, runtime_checkable

from . import todos
from .providers import UnreadableState, read_state, write_json

STATES = ("working", "waiting_approval", "waiting_input", "idle", "exited", "error")
EVENTS = (
    "state",
    "turn.start",
    "turn.end",
    "message.delta",
    "message",
    "tool.start",
    "tool.output",
    "tool.end",
    "approval.request",
    "approval.resolved",
    "usage",
    "notice",
)
COMMANDS = (
    "send",
    "steer",
    "interrupt",
    "approve",
    "set_model",
    "set_mode",
    "open",
    "detach",
    "stop",
    "history",
)
DECISIONS = ("accept", "accept_session", "decline", "cancel")

AGENTS_SUBDIR = "agents"
# A session name becomes a file name.
SESSION_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]{0,127}")


class AgentError(Exception):
    """A command the agent refused or could not carry out, worded for the page."""


@runtime_checkable
class AgentDriver(Protocol):
    """Everything the board asks of an agent it drives through events rather than a screen."""

    agent: str
    session: str

    def open(
        self,
        cwd: Path,
        conversation: str | None = None,
        model: str | None = None,
        mode: dict | None = None,
    ) -> str:
        """Starts a conversation in `cwd`, or resumes `conversation`, and returns its id."""

    def send(self, text: str, skill: str | None = None) -> None:
        """Starts a turn on `text`, called as `skill` when one is named."""

    def steer(self, text: str) -> None:
        """Adds `text` to the running turn."""

    def interrupt(self) -> None:
        """Stops the running turn. Does nothing when no turn runs."""

    def approve(self, request: str, decision: str, answers: dict | None = None) -> None:
        """Answers an `approval.request` with one of `DECISIONS`."""

    def set_model(self, model: str | None) -> None: ...

    def set_mode(self, mode: dict) -> None: ...

    def models(self) -> list[dict]:
        """Returns the models this agent offers, as `{id, label, default}`."""

    def detach(self) -> None:
        """Stops listening and leaves the conversation where it is, to reattach to later."""

    def stop(self) -> None:
        """Ends the conversation's process for good."""

    def history(self, after: int = 0) -> list[dict]:
        """Returns the logged events whose `seq` is above `after`."""

    def state(self) -> str: ...


def dispatch(driver: AgentDriver, command: dict) -> object:
    """Runs one command from the page on `driver` and returns its answer.

    Raises `AgentError` for an unknown command or a missing argument, so a bad request reads
    the same as one the agent refused.
    """
    name = command.get("command")
    if name not in COMMANDS:
        raise AgentError(f"unknown command {name!r}")

    def arg(key: str) -> str:
        value = command.get(key)
        if not isinstance(value, str) or not value:
            raise AgentError(f"{name} needs {key}")
        return value

    if name == "send":
        return driver.send(arg("text"), command.get("skill") or None)
    if name == "steer":
        return driver.steer(arg("text"))
    if name == "approve":
        decision = arg("decision")
        if decision not in DECISIONS:
            raise AgentError(f"unknown decision {decision!r}")
        return driver.approve(arg("request"), decision, command.get("answers"))
    if name == "set_model":
        return driver.set_model(command.get("model") or None)
    if name == "set_mode":
        return driver.set_mode(command.get("mode") or {})
    if name == "open":
        return driver.open(
            Path(arg("cwd")),
            command.get("conversation") or None,
            command.get("model") or None,
            command.get("mode") or None,
        )
    if name == "history":
        after = command.get("after", 0)
        return driver.history(after if isinstance(after, int) else 0)
    return getattr(driver, name)()


def agents_dir() -> Path:
    return todos.state_dir() / AGENTS_SUBDIR


def checked_session(session: str) -> str:
    """Returns `session` when it is safe as a file name, raising `AgentError` otherwise."""
    if not SESSION_RE.fullmatch(session or ""):
        raise AgentError(f"not a session name: {session!r}")
    return session


def log_path(session: str) -> Path:
    return agents_dir() / f"{checked_session(session)}.ndjson"


def meta_path(session: str) -> Path:
    return agents_dir() / f"{checked_session(session)}.json"


def save_meta(session: str, meta: dict) -> None:
    """Records what a reattach needs: the agent, its conversation, directory, model and mode."""
    path = meta_path(session)
    path.parent.mkdir(parents=True, exist_ok=True)
    write_json(path, meta, pretty=True)


def load_meta(session: str) -> dict:
    """Returns what `save_meta` recorded, or an empty dict for a session never opened."""
    try:
        return read_state(meta_path(session), dict)
    except UnreadableState as exc:
        raise AgentError(str(exc)) from exc


class EventLog:
    """An append-only NDJSON file of one session's events, each numbered by `seq`.

    Opening an existing log continues its numbering, so a restarted board appends after the
    history it replays. A line cut short by a crash is skipped on read and never extended.
    """

    def __init__(self, path: Path):
        self.path = Path(path)
        self._lock = threading.Lock()
        self.path.parent.mkdir(parents=True, exist_ok=True)
        self.seq = 0
        torn = False
        try:
            raw = self.path.read_bytes()
        except FileNotFoundError:
            raw = b""
        if raw and not raw.endswith(b"\n"):
            torn = True
        for event in self._parse(raw):
            self.seq = max(self.seq, event["seq"])
        if torn:
            with self.path.open("ab") as out:
                out.write(b"\n")

    @staticmethod
    def _parse(raw: bytes) -> list[dict]:
        events = []
        for line in raw.splitlines():
            try:
                event = json.loads(line)
            except ValueError:
                continue
            if isinstance(event, dict) and isinstance(event.get("seq"), int):
                events.append(event)
        return events

    def append(self, session: str, kind: str, fields: dict) -> dict:
        """Numbers, stamps and writes one event, then returns it."""
        with self._lock:
            self.seq += 1
            event = {"seq": self.seq, "at": round(time.time(), 3), "session": session}
            event["type"] = kind
            event.update(fields)
            with self.path.open("a", encoding="utf-8") as out:
                out.write(json.dumps(event, separators=(",", ":")) + "\n")
            return event

    def read(self, after: int = 0) -> list[dict]:
        try:
            raw = self.path.read_bytes()
        except FileNotFoundError:
            return []
        return [event for event in self._parse(raw) if event["seq"] > after]


Listener = Callable[[dict], None]
