"""The agent driver contract: the events a driver reports, the commands it takes, and its log.

A driver runs an agent through its programmatic interface instead of its terminal, which is why
it sits beside `SessionBackend` rather than inside it. Every event is appended to an NDJSON log
per session in the board's state directory, so a restarted board reattaches and replays the
history from there. `docs/agent-driver.md` describes each event and command.
"""

from __future__ import annotations

import collections
import contextlib
import copy
import difflib
import fcntl
import itertools
import json
import math
import os
import re
import select
import subprocess
import sys
import threading
import time
import uuid
import weakref
from collections.abc import Callable, Iterable, Iterator
from pathlib import Path
from typing import Protocol, runtime_checkable

from . import agents, efforts, sessions, todos
from .providers import UnreadableState, file_stamp, read_state, write_json

STATES = ("starting", "working", "waiting_approval", "waiting_input", "idle", "exited", "error")
# What a session is doing when it cannot be ended quietly, by its state.
BUSY_STATES = {
    "starting": "it is starting",
    "working": "it is working",
    "waiting_approval": "it waits for an approval",
    "waiting_input": "it waits for an answer",
}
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
    "retry.over",
    "skills",
    "workflow",
    "workflow.now",
    "tasks",
    "queued",
    "aside",
)
# The events that stream a message or an output piece by piece.
PIECES = ("message.delta", "tool.output")
COMMANDS = (
    "send",
    "steer",
    "unqueue",
    "interrupt",
    "background",
    "stop_workflow",
    "stop_task",
    "approve",
    "aside",
    "set_model",
    "set_effort",
    "set_mode",
    "open",
    "detach",
    "stop",
    "history",
)
DECISIONS = ("accept", "accept_session", "decline", "cancel")
# The commands the page sends to a running session. `open`, `detach` and `history` are the board's.
PAGE_COMMANDS = (
    "send",
    "steer",
    "unqueue",
    "interrupt",
    "background",
    "stop_workflow",
    "stop_task",
    "approve",
    "aside",
    "set_model",
    "set_effort",
    "set_mode",
    "stop",
)
# What a `skills` entry may be, for an agent that tells them apart.
SKILL_KINDS = ("skill", "command")
# The plan's limit windows by length in minutes, named as the account tool names Claude's.
LIMIT_WINDOWS = {300: "five_hour", 10080: "seven_day"}

AGENTS_SUBDIR = "agents"
# macOS caps a unix socket path at 104 bytes, its terminating zero included.
SOCKET_PATH_MAX = 103
# A session name becomes a file name.
SESSION_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]{0,127}")


class AgentError(Exception):
    """A command the agent refused or could not carry out, worded for the page."""


class WrongTurn(AgentError):
    """A `send` refused because a turn runs, or a `steer` because none does. Nothing was sent."""


@runtime_checkable
class AgentDriver(Protocol):
    """Everything the board asks of an agent it drives through events rather than a screen."""

    agent: str
    session: str
    # Called with each event as it is logged.
    listener: Listener | None

    def open(
        self,
        cwd: Path,
        conversation: str | None = None,
        model: str | None = None,
        mode: dict | None = None,
        effort: str | None = None,
    ) -> str:
        """Starts a conversation in `cwd`, or resumes `conversation`, and returns its id.

        A resumed conversation keeps its effort level for None. An empty one asks for the
        agent's own.
        """

    def send(self, text: str, skill: str | None = None) -> dict | None:
        """Starts a turn and returns its turn or prompt id when available."""

    def steer(self, text: str) -> None:
        """Adds `text` to the running turn."""

    def unqueue(self, item: str) -> None:
        """Withdraws the message `item` of the last `queued` event before the agent takes it."""

    def interrupt(self) -> None:
        """Stops the running turn. Does nothing when no turn runs."""

    def background(self) -> None:
        """Moves the running turn's commands and subagents to the background, as Ctrl+B does.

        Does nothing when no turn runs.
        """

    def stop_workflow(self, item: str) -> None:
        """Stops the background workflow the tool call `item` started.

        Does nothing when it already ended.
        """

    def stop_task(self, item: str) -> None:
        """Stops the background command, subagent or workflow the tool call `item` started.

        `item` can also be `task:<task_id>`, for a task whose tool call is not known yet.
        Does nothing when it already ended.
        """

    def approve(self, request: str, decision: str, answers: dict | None = None) -> None:
        """Answers an `approval.request` with one of `DECISIONS`."""

    def aside(self, text: str, thread: str) -> None:
        """Asks `text` on the side, answered from what the conversation holds and kept out of it.

        Returns at once, and an `aside` event brings the answer. `thread` ties follow-ups together.
        """

    def set_model(self, model: str | None) -> None: ...

    def set_effort(self, effort: str | None) -> None:
        """Picks the effort level for the next turn, or the agent's own for None."""

    def set_mode(self, mode: dict) -> None: ...

    def models(self) -> list[dict]:
        """Returns the models this agent offers, as `{id, label, default, efforts}`."""

    def detach(self) -> None:
        """Stops listening and leaves the conversation where it is, to reattach to later."""

    def stop(self, hand_over: bool = False) -> None:
        """Ends the conversation's process for good.

        With `hand_over` it returns once another process can resume the conversation.
        """

    def history(self, after: int = 0) -> list[dict]:
        """Returns the logged events whose `seq` is above `after`."""

    def state(self) -> str: ...


def deliver(
    driver: AgentDriver, text: str, skill: str | None = None, steer: bool | None = None
) -> dict | None:
    """Sends `text`, or adds it to the turn that runs, and returns what `send` did.

    `steer` says which to try first, or None to go by the driver's state. A turn can start or
    end between the look at the state and the command, so a refusal for that reason tries the
    other command.
    """
    if steer is None:
        steer = driver.state() in BUSY_STATES
    added = f"/{skill} {text}".rstrip() if skill else text
    for last in (False, False, True):
        try:
            if steer:
                return driver.steer(added)
            return driver.send(text, skill) if skill else driver.send(text)
        except WrongTurn:
            if last:
                raise
            steer = not steer
    return None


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
    if name == "unqueue":
        return driver.unqueue(arg("item"))
    if name == "stop_workflow":
        return driver.stop_workflow(arg("item"))
    if name == "stop_task":
        return driver.stop_task(arg("item"))
    if name == "approve":
        decision = arg("decision")
        if decision not in DECISIONS:
            raise AgentError(f"unknown decision {decision!r}")
        return driver.approve(arg("request"), decision, command.get("answers"))
    if name == "aside":
        return driver.aside(arg("text"), arg("thread"))
    if name == "set_model":
        return driver.set_model(command.get("model") or None)
    if name == "set_effort":
        return driver.set_effort(command.get("effort") or None)
    if name == "set_mode":
        return driver.set_mode(command.get("mode") or {})
    if name == "open":
        return driver.open(
            Path(arg("cwd")),
            command.get("conversation") or None,
            command.get("model") or None,
            command.get("mode") or None,
            command.get("effort"),
        )
    if name == "history":
        after = command.get("after", 0)
        return driver.history(after if isinstance(after, int) else 0)
    return getattr(driver, name)()


def agents_dir() -> Path:
    return todos.state_dir() / AGENTS_SUBDIR


# `[trunk_red] session_env` as `(NAME, value)` pairs.
_REPAIR_ENV: tuple[tuple[str, str], ...] = ()


def adopt_repair_env(pairs: Iterable[tuple[str, str]]) -> None:
    """Gives the sessions that fix a broken trunk these variables."""
    global _REPAIR_ENV
    _REPAIR_ENV = tuple(pairs)


def repair_env(session: str | None) -> list[tuple[str, str]]:
    """Returns the variables `session` gets for fixing the trunk. Any other session gets none."""
    parsed = sessions.parse_name(session) if session and _REPAIR_ENV else None
    if not parsed or parsed[1] != sessions.WORK_KIND:
        return []
    with contextlib.suppress(UnreadableState):
        if any(card["id"] == parsed[0] and card["claims"] for card in todos.load()):
            return list(_REPAIR_ENV)
    return []


def board_env_pairs(session: str | None = None) -> list[tuple[str, str]]:
    """Returns the variables that name this board, and `session` when given, to a session's tools.

    Tools a session runs read `PULLMAN_BOARD` and `PULLMAN_STATE_DIR` to find the board.
    A driver's session has no zmx to set `ZMX_SESSION`, so `PULLMAN_SESSION` names it instead.
    """
    pairs = [
        ("PULLMAN_BOARD", sessions.board()),
        ("PULLMAN_STATE_DIR", str(todos.state_dir().resolve())),
    ]
    return [*pairs, (sessions.SESSION_ENV, session), *repair_env(session)] if session else pairs


def is_number(value: object) -> bool:
    return isinstance(value, int | float) and not isinstance(value, bool)


def checked_session(session: str) -> str:
    """Returns `session` when it is safe as a file name, raising `AgentError` otherwise."""
    if not SESSION_RE.fullmatch(session or ""):
        raise AgentError(f"not a session name: {session!r}")
    return session


def check_level(effort: object) -> None:
    """Raises `AgentError` for an effort level that is not shaped like one."""
    if not isinstance(effort, str) or not efforts.LEVEL_RE.fullmatch(effort):
        raise AgentError(f"{effort!r} is not an effort level")


def code_stamps() -> dict[str, str]:
    """Returns the `file_stamp` of each file of this package the process has loaded, by path."""
    package = __package__
    files = set()
    for key, module in list(sys.modules.items()):
        # A module run with `python -m` sits under `__main__`, and its spec keeps its own name.
        name = getattr(getattr(module, "__spec__", None), "name", None) or key
        file = getattr(module, "__file__", None)
        if file and (name == package or name.startswith(package + ".")):
            files.add(file)
    return {path: file_stamp(Path(path)) for path in sorted(files)}


def code_changed(stamps: object) -> bool:
    """Whether a file `stamps` names changed since. Naming none counts as changed, since only a
    process older than `code_stamps` names none."""
    if not isinstance(stamps, dict) or not stamps:
        return True
    return any(file_stamp(Path(path)) != stamp for path, stamp in stamps.items())


def skills_path(agent: str) -> Path:
    return todos.state_dir() / f"skills-{agent}.json"


def offered_skills() -> dict[str, list[dict]]:
    """Returns the commands and skills each agent last listed on this board, by agent.

    Any session's list will do, so a new prompt can offer them before its own session runs.
    """
    found = {}
    for path in sorted(todos.state_dir().glob("skills-*.json")):
        try:
            skills = read_state(path, list)
        except UnreadableState:
            continue
        if skills:
            found[path.stem.removeprefix("skills-")] = skills
    return found


def log_path(session: str) -> Path:
    return agents_dir() / f"{checked_session(session)}.ndjson"


def socket_path(session: str) -> Path:
    """Returns where the host of `session` listens, raising `AgentError` when it is too long."""
    path = agents_dir() / f"{checked_session(session)}.sock"
    if len(os.fsencode(path)) > SOCKET_PATH_MAX:
        raise AgentError(f"the state directory's path is too long for a socket: {path}")
    return path


def lock_path(session: str) -> Path:
    return agents_dir() / f"{checked_session(session)}.lock"


def hold_lock(path: Path):
    """Returns the open lock file at `path`, or None when another process holds it."""
    path.parent.mkdir(parents=True, exist_ok=True)
    held = path.open("a")
    try:
        fcntl.flock(held, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        held.close()
        return None
    return held


def meta_path(session: str) -> Path:
    return agents_dir() / f"{checked_session(session)}.json"


# How long a write the disk refused waits before it is tried again.
HELD_RETRY = 5.0

# The records the disk has not taken yet, by path, each with the `file_stamp` of the file it
# replaces. Once that file changes or goes, the record is outdated.
_unsaved: dict[Path, tuple[str, dict]] = {}
# The same from a Claude host, which alone writes them, so an older copy never replaces newer ones.
_copied: dict[Path, tuple[str, dict]] = {}
_unsaved_lock = threading.Lock()


def save_record(path: Path, record: dict, *, keep: bool = False) -> None:
    """Writes `record` to `path`, in place of any older one still to be written.

    With `keep`, a record the disk does not take is kept in memory and written later instead of
    raising `OSError`.
    """
    with _unsaved_lock:
        try:
            path.parent.mkdir(parents=True, exist_ok=True)
            write_json(path, record, pretty=True)
        except OSError:
            if not keep:
                raise
            waiting = path in _unsaved
            _unsaved[path] = file_stamp(path), copy.deepcopy(record)
            if not waiting:
                _save_later(path)
        else:
            _unsaved.pop(path, None)


def _save_later(path: Path) -> None:
    retry = threading.Timer(HELD_RETRY, _save_unsaved, (path,))
    retry.daemon = True
    retry.start()


def _save_unsaved(path: Path) -> None:
    with _unsaved_lock:
        record = _kept(path, _unsaved)
        if record is not None:
            try:
                write_json(path, record, pretty=True)
            except OSError:
                _save_later(path)
                return
        _unsaved.pop(path, None)


def _kept(path: Path, kept: dict[Path, tuple[str, dict]]) -> dict | None:
    """Returns the record in `kept` still to be written. The caller holds `_unsaved_lock`."""
    stamp, record = kept.get(path, ("", None))
    return record if file_stamp(path) == stamp else None


def load_record(path: Path) -> dict:
    """Returns what `save_record` last took for `path`, or an empty dict without a file.

    Raises `AgentError` when the file cannot be read.
    """
    with _unsaved_lock:
        kept = _kept(path, _unsaved) or _kept(path, _copied)
    if kept is not None:
        return copy.deepcopy(kept)
    try:
        return read_state(path, dict)
    except UnreadableState as exc:
        raise AgentError(str(exc)) from exc


# How many replaced conversations a session's record keeps the directory of.
EARLIER_MAX = 20


def save_meta(session: str, meta: dict, *, keep: bool = False) -> None:
    """Records what a reattach needs: the agent, its conversation, directory, model, effort and
    mode. `keep` is as in `save_record`.

    `earlier` keeps the directories of replaced Antigravity conversations by id, since no
    transcript on this machine names them.
    """
    with contextlib.suppress(AgentError):
        before = load_meta(session)
        earlier, was = dict(before.get("earlier") or {}), before.get("conversation")
        if before.get("cwd") and agents.of_conversation(was) == agents.ANTIGRAVITY:
            earlier[was] = before["cwd"]
        earlier.pop(meta.get("conversation"), None)
        if earlier:
            meta = {**meta, "earlier": dict(list(earlier.items())[-EARLIER_MAX:])}
    save_record(meta_path(session), meta, keep=keep)


def unsaved_meta(session: str) -> tuple[str, dict] | None:
    """Returns the settings this process still has to write and the `file_stamp` of the file they
    replace, or None when that file is current."""
    path = meta_path(session)
    with _unsaved_lock:
        if _kept(path, _unsaved) is None:
            return None
        return _unsaved[path]


def copy_unsaved_meta(session: str, stamp: str, meta: dict) -> None:
    """Lets `load_meta` return what `unsaved_meta` gave in the session's Claude host."""
    with _unsaved_lock:
        _copied[meta_path(session)] = stamp, meta


def load_meta(session: str) -> dict:
    """Returns what `save_meta` recorded, or an empty dict for a session never opened."""
    return load_record(meta_path(session))


# How many events a log holds while the disk takes none, and how many bytes of them. The newest
# event always stays, even when it is larger. The limit is well below `MESSAGE_LIMIT`, since a
# Claude host sends all it holds in one message.
HELD_EVENTS = 10_000
HELD_BYTES = 16 * 1024 * 1024
# The part of each limit that dropping events leaves in use, so not every next event drops more.
HELD_KEPT = 0.9


class _LogState:
    """What all users of the log at one path share. `lock` guards the rest and the file."""

    def __init__(self):
        self.lock = threading.Lock()
        # The highest number given to an event, held ones included.
        self.seq = 0
        # The events the disk has not taken, oldest first. For a Claude session the board keeps
        # copies here of those the host holds.
        self.held: collections.deque[dict] = collections.deque()
        # The bytes of each held event by its `seq`, and of all of them.
        self.sizes: dict[int, int] = {}
        self.bytes = 0
        # The last notice that events were lost, and how many it counts.
        self.notice: dict = {}
        self.lost = 0
        self.retry: threading.Timer | None = None
        # Whether the file ends in a line cut short, which the next event must not extend.
        self.torn = False

    def hold(self, event: dict) -> None:
        """Keeps an event the disk has not taken, and drops others past the limits.

        The caller holds `lock`.
        """
        self.held.append(event)
        self.sizes[event["seq"]] = len(json.dumps(event))
        self.bytes += self.sizes[event["seq"]]
        _holding.add(self)
        if len(self.held) > HELD_EVENTS or self.bytes > HELD_BYTES:
            self._make_room()

    def _make_room(self) -> None:
        """Drops held events until the rest are within the limits. The newest always stays.

        Pieces that a later event holds whole go first, which loses nothing. Then go the other
        pieces, and last the oldest events. A notice takes the place of the newest one lost.
        """
        kept = trimmed_history(self.held, logged=0)
        count, size = len(kept), sum(self.sizes[event["seq"]] for event in kept)
        gone: dict[int, dict] = {}
        if count > HELD_EVENTS or size > HELD_BYTES:
            pieces = [event for event in kept[:-1] if event["type"] in PIECES]
            others = [event for event in kept[:-1] if event["type"] not in PIECES]
            for event in pieces + others:
                if count <= HELD_KEPT * HELD_EVENTS and size <= HELD_KEPT * HELD_BYTES:
                    break
                if event is not self.notice:
                    gone[event["seq"]] = event
                    count, size = count - 1, size - self.sizes[event["seq"]]
        if gone:
            earlier = [event for event in kept if event is self.notice]
            self.lost = len(gone) + (self.lost if earlier else 0)
            gone.update((event["seq"], event) for event in earlier)
            last = gone.pop(max(gone))
            self.notice = {key: last[key] for key in ("seq", "at", "session")}
            text = f"Events lost because the disk stayed full: {self.lost:,}."
            self.notice.update(type="notice", level="warning", text=text)
            self.sizes[last["seq"]] = len(json.dumps(self.notice))
            kept = [
                self.notice if event is last else event
                for event in kept
                if event["seq"] not in gone
            ]
        self.held = collections.deque(kept)
        self.sizes = {event["seq"]: self.sizes[event["seq"]] for event in kept}
        self.bytes = sum(self.sizes.values())

    def written(self, seq: int) -> None:
        """Lets go of the held events up to `seq`, which the file has. The caller holds `lock`."""
        while self.held and self.held[0]["seq"] <= seq:
            self.bytes -= self.sizes.pop(self.held.popleft()["seq"])
        if not self.held:
            _holding.discard(self)

    def copy(self, events: list[dict]) -> None:
        """Keeps copies of `events`, which the session's Claude host holds."""
        with self.lock:
            for event in events:
                if not self.held or event["seq"] > self.held[-1]["seq"]:
                    self.hold(event)
                    self.seq = max(self.seq, event["seq"])

    def after(self, seq: int) -> list[dict] | None:
        """Returns the held events numbered above `seq`, or None when no event is held at all."""
        with self.lock:
            if not self.held:
                return None
            newer = itertools.takewhile(lambda event: event["seq"] > seq, reversed(self.held))
            return list(newer)[::-1]


# The state of each log in use, by its resolved path.
_log_states: weakref.WeakValueDictionary[Path, _LogState] = weakref.WeakValueDictionary()
_log_states_lock = threading.Lock()
# The states that hold events, kept here so none is lost with the last user of its log.
_holding: set[_LogState] = set()


def shared_log(path: Path) -> _LogState:
    """Returns the state this process shares for the log at `path`."""
    with _log_states_lock:
        return _log_states.setdefault(path.resolve(), _LogState())


def newest_held(path: Path) -> int:
    """Returns the `seq` of the newest event held for the log at `path`, or 0 for none."""
    shared = shared_log(path)
    with shared.lock:
        return shared.held[-1]["seq"] if shared.held else 0


class EventLog:
    """An append-only NDJSON file of one session's events, each numbered by `seq`.

    Opening an existing log continues its numbering, so a restarted board appends after the
    history it replays. A line cut short by a crash is skipped on read and never extended.
    Every `EventLog` a process opens on one path numbers and holds its events together, so a
    session opened again never reuses the numbers of events still held.
    """

    def __init__(self, path: Path):
        self.path = Path(path)
        self.path.parent.mkdir(parents=True, exist_ok=True)
        self._shared = shared_log(self.path)
        with self._shared.lock:
            # A Claude host in another process may have written the file since the last open.
            logged = max((event["seq"] for event in log_end(self.path, bool)), default=0)
            self._shared.seq = max(self._shared.seq, logged)
            self._shared.written(logged)
            self._shared.torn = _ends_torn(self.path)

    @property
    def seq(self) -> int:
        return self._shared.seq

    def append(self, session: str, kind: str, fields: dict, *, hold: bool = False) -> dict:
        """Numbers, stamps and writes one event, then returns it.

        An `at` in `fields` replaces the stamp, so an event read back from history keeps the
        time it happened. With `hold`, an event the disk does not take is written later,
        in order, instead of raising `OSError`.
        """
        shared = self._shared
        with shared.lock:
            shared.seq += 1
            event = {"seq": shared.seq, "at": round(time.time(), 3), "session": session}
            event["type"] = kind
            event.update(fields)
            try:
                self._write_held()
                self._keep(event)
            except OSError:
                if not hold:
                    raise
                shared.hold(event)
                self._retry_later()
            return event

    def held_after(self, seq: int) -> list[dict] | None:
        """Returns the held events numbered above `seq`, or None when no event is held at all."""
        return self._shared.after(seq)

    def _write_held(self) -> None:
        shared = self._shared
        while shared.held:
            event = shared.held[0]
            self._keep(event)
            shared.written(event["seq"])

    def _retry_later(self) -> None:
        """Tries the held events again after `HELD_RETRY`. The caller holds the lock."""
        if self._shared.retry is None:
            self._shared.retry = threading.Timer(HELD_RETRY, self._try_again)
            self._shared.retry.daemon = True
            self._shared.retry.start()

    def _try_again(self) -> None:
        with self._shared.lock:
            self._shared.retry = None
            try:
                self._write_held()
            except OSError:
                self._retry_later()

    def _keep(self, event: dict) -> None:
        start = b"\n" if self._shared.torn else b""
        line = memoryview(start + json.dumps(event, separators=(",", ":")).encode() + b"\n")
        with self.path.open("ab", buffering=0) as out:
            end = out.seek(0, os.SEEK_END)
            try:
                while line:
                    line = line[out.write(line) :]
            except OSError:
                # The next event would otherwise continue the part that a full disk still took.
                out.truncate(end)
                raise
        self._shared.torn = False

    def read(self, after: int = 0) -> list[dict]:
        return LiveTail(self.path).read(after)


class LogCopy(EventLog):
    """A log read into memory. Events added to the copy never reach the file."""

    def __init__(self, path: Path):
        self.path = Path(path)
        # Never the state other logs of the path share, since their events go to the file.
        self._shared = _LogState()
        self._events = LiveTail(self.path).read()
        self._shared.seq = max((event["seq"] for event in self._events), default=0)

    def _keep(self, event: dict) -> None:
        self._events.append(event)

    def read(self, after: int = 0) -> list[dict]:
        return [event for event in self._events if event["seq"] > after]


def _parse_event(line: bytes) -> dict | None:
    """Returns the event a log line holds, or None for a line that holds none."""
    try:
        event = json.loads(line)
    except ValueError:
        return None
    return event if isinstance(event, dict) and isinstance(event.get("seq"), int) else None


def _parse_events(raw: bytes) -> list[dict]:
    return [event for line in raw.splitlines() if (event := _parse_event(line)) is not None]


# The type, the kind and the caller of the event on a log line. Text in quotes is escaped there, and
# the first two come before the fields that hold other objects.
_LINE_TYPE = re.compile(rb'"type": ?"([^"]*)"')
_LINE_KIND = re.compile(rb'"kind": ?"([^"]*)"')
_LINE_PARENT = re.compile(rb'"parent": ?"')

# What a page needs of a tool call to place it in its turn, to draw it closed and to show an edit
# that waits for approval.
_CALL_FIELDS = (
    "seq",
    "at",
    "session",
    "type",
    "turn",
    "item",
    "kind",
    "status",
    "detached",
    "background",
    "backfill",
    "title",
    "exit_code",
    "changes",
)
# The most characters of a tool call's title that such a page gets.
TITLE_PREVIEW = 200


def line_type(line: bytes) -> str:
    """Returns the type of the event on a log line without parsing it, or "" when it names none."""
    found = _LINE_TYPE.search(line)
    return found[1].decode() if found else ""


def _light_event(line: bytes) -> dict | None:
    """Returns the event on a log line without the details of a step, or None for one left out.

    Left out are the steps of a subagent, the pieces of an output or a message, and what a workflow
    does now, which is most of a long log. A tool call keeps only `_CALL_FIELDS` and the start of
    its title, and `light` marks it. A subagent's call stays whole, since its steps go under it and
    can come much later.
    """
    kind = line_type(line)
    if kind in (*PIECES, "workflow.now"):
        return None
    if kind not in ("tool.start", "tool.end"):
        return _parse_event(line)
    called = _LINE_KIND.search(line)
    if called and called[1] == b"agent":
        return _parse_event(line)
    event = None if _LINE_PARENT.search(line) else _parse_event(line)
    if event is None:
        return None
    light = {field: event[field] for field in _CALL_FIELDS if field in event} | {"light": True}
    if light.get("title"):
        light["title"] = light["title"][:TITLE_PREVIEW]
    return light


def read_events(path: Path, after: int = 0) -> list[dict]:
    """Returns the logged events whose `seq` is above `after`, without opening the log to write.

    Another process may own the log, so its last line can be only half written.
    """
    return LogTail(path).read(after)


class LogTail:
    """Reads a session's log on from where its last read stopped.

    Only whole lines are taken, so a line still being written is read once it is complete.
    `wanted(line, start)` picks the lines to take, each with the byte it starts at. The others are
    not parsed, which is what takes long in a long log. The lines that start before byte
    `light_until` are read without the details of their steps (see `_light_event`).
    """

    def __init__(
        self,
        path: Path,
        wanted: Callable[[bytes, int], bool] | None = None,
        light_until: int = 0,
    ):
        self.path = Path(path)
        self.offset = 0
        self._wanted = wanted
        self._light_until = light_until

    def events(self, after: int = 0) -> Iterator[dict]:
        """Yields the events logged since the last read whose `seq` is above `after`."""
        try:
            log = self.path.open("rb")
        except FileNotFoundError:
            return
        with log:
            log.seek(self.offset)
            for line in log:
                if not line.endswith(b"\n"):
                    return
                start = self.offset
                self.offset += len(line)
                if self._wanted and not self._wanted(line, start):
                    continue
                event = _light_event(line) if start < self._light_until else _parse_event(line)
                if event is not None and event["seq"] > after:
                    yield event

    def read(self, after: int = 0) -> list[dict]:
        """Returns the events logged since the last read whose `seq` is above `after`."""
        return list(self.events(after))


class LiveTail(LogTail):
    """Reads like `LogTail`, and also takes the events the disk has not taken yet.

    Each event is read once, though a held one reaches the file later. `wanted` picks among the
    lines of the file only.
    """

    def __init__(
        self,
        path: Path,
        wanted: Callable[[bytes, int], bool] | None = None,
        light_until: int = 0,
    ):
        super().__init__(path, wanted, light_until)
        self._shared = shared_log(self.path)
        # The last event read, and the last one read before the file had it.
        self._last = self._ahead = 0

    def events(self, after: int = 0) -> Iterator[dict]:
        # Taken before the file is read, so an event that leaves memory meanwhile is in the file.
        held = self._shared.after(max(after, self._last)) or []
        for event in super().events(max(after, self._ahead)):
            self._last = max(self._last, event["seq"])
            yield event
        for event in held:
            if event["seq"] > self._last:
                self._last = self._ahead = event["seq"]
                yield event


# The most characters of a command's output a history holds. The page fetches the rest.
OUTPUT_PREVIEW = 2000


def trimmed_history(events: Iterable[dict], logged: int | None = None) -> list[dict]:
    """Returns the events a page needs to draw the history `events`.

    Leaves out the pieces of an output or a message that a later event holds whole, and cuts a
    long command output to its start, with its full length as `cut`. An event with a `seq` above
    `logged` is not in the log, so its output stays whole.
    """
    kept: list[dict | None] = []
    # Where the pieces of each output and message are in `kept`, until an event replaces them.
    pieces: dict[tuple, list[int]] = {}
    # The outputs and messages a piece may be left out of. Their first event stays, since it sets
    # when they began. So does the first after a state, a notice or a turn's end, since it can
    # revive a call that `exited` ended or take a notice into its turn.
    begun: set[tuple] = set()
    for event in events:
        kind = str(event.get("type"))
        key = (kind.partition(".")[0], event.get("item"))
        if kind in ("state", "notice", "turn.end"):
            begun.clear()
        elif kind in PIECES:
            if key in begun:
                pieces.setdefault(key, []).append(len(kept))
            begun.add(key)
        elif kind == "tool.start":
            begun.add(key)
        elif (kind == "tool.end" and "output" in event) or (
            kind == "message" and event.get("role") != "user"
        ):
            for at in pieces.pop(key, ()):
                kept[at] = None
            output = event.get("output") or ""
            in_log = logged is None or event["seq"] <= logged
            if event.get("kind") == "command" and in_log and len(output) > OUTPUT_PREVIEW:
                event = {**event, "output": output[:OUTPUT_PREVIEW], "cut": len(output)}
        kept.append(event)
    return [event for event in kept if event is not None]


# The bytes at the end of a log that a page gets whole at once, enough to fill it many times over.
RECENT_BYTES = 2_000_000


def recent_start(path: Path) -> int:
    """Returns the byte where the recent part of a log starts, or 0 when all of it is recent."""
    try:
        return max(0, path.stat().st_size - RECENT_BYTES)
    except FileNotFoundError:
        return 0


def earlier_history(path: Path, until: int) -> list[dict]:
    """Returns the trimmed history of the lines that start before byte `until` of a log."""
    return trimmed_history(LogTail(path, lambda _line, start: start < until).events())


def answered_since(session: str, at: float) -> bool:
    """Whether the last question a driver session asked was answered after `at`."""

    def asks(event: dict) -> bool:
        return event.get("type") == "approval.request" and event.get("kind") == "question"

    last, answered = None, False
    for event in newest_events(log_path(session), lambda events: any(map(asks, events))):
        if asks(event):
            last, answered = event["request"], False
        elif event.get("type") == "approval.resolved" and event["request"] == last:
            answered = event.get("decision") in ("accept", "accept_session") and event["at"] > at
    return answered


def logged_output(path: Path, seq: int) -> str | None:
    """Returns the whole output the event numbered `seq` holds, or None when there is none."""
    for event in shared_log(path).after(seq - 1) or []:
        if event["seq"] == seq:
            return event.get("output")
    mark = f'"seq":{seq},'.encode()
    try:
        with path.open("rb") as log:
            for line in log:
                # Parsing every line of a long log takes seconds.
                event = _parse_event(line) if mark in line else None
                if event is not None and event["seq"] == seq:
                    return event.get("output")
    except FileNotFoundError:
        pass
    return None


# How much of a log's end is read first when looking for its latest events.
TAIL_READ = 256 * 1024


def log_end(path: Path, found: Callable[[list[dict]], object]) -> list[dict]:
    """Returns the last events of the log at `path`, reading back until `found` holds for them.

    Returns all of the log's events when it never does. Events not on the disk yet are left out.
    """
    span = TAIL_READ
    while True:
        try:
            with path.open("rb") as log:
                start = max(0, log.seek(0, os.SEEK_END) - span)
                log.seek(start)
                raw = log.read()
        except FileNotFoundError:
            return []
        if start:
            # The first line read is cut off.
            raw = raw[raw.find(b"\n") + 1 :]
        events = _parse_events(raw)
        if not start or found(events):
            return events
        span *= 4


def _ends_torn(path: Path) -> bool:
    """Whether the log's last line was cut short."""
    try:
        with path.open("rb") as log:
            if not log.seek(0, os.SEEK_END):
                return False
            log.seek(-1, os.SEEK_END)
            return log.read() != b"\n"
    except FileNotFoundError:
        return False


def newest_events(path: Path, found: Callable[[list[dict]], object]) -> list[dict]:
    """Returns the last events as `log_end` does, with those the disk has not taken yet."""
    # Taken before the file is read, so an event that leaves memory meanwhile is in the file.
    held = shared_log(path).after(0) or []

    def joined(events: list[dict]) -> list[dict]:
        logged = events[-1]["seq"] if events else 0
        return events + [event for event in held if event["seq"] > logged]

    return joined(log_end(path, lambda events: found(joined(events))))


def last_turn(path: Path) -> list[dict]:
    """Returns the logged and held events of the session's latest turn, from its `turn.start` on."""

    def starts(events: list[dict]) -> list[int]:
        return [i for i, event in enumerate(events) if event.get("type") == "turn.start"]

    try:
        events = newest_events(path, starts)
    except OSError:
        events = shared_log(path).after(0) or []
    return events[max(starts(events), default=0) :]


def said_last_turn(path: Path) -> str:
    """Returns what the agent said in the session's latest turn, its messages one per line."""
    said = [
        event.get("text") or ""
        for event in last_turn(path)
        if event.get("type") == "message" and event.get("role") == "assistant"
    ]
    return "\n".join(said)


def last_state(events: list[dict]) -> str | None:
    """Returns the state the last `state` event among `events` reports, or None."""
    return next((e.get("state") for e in reversed(events) if e.get("type") == "state"), None)


def settle_exited(
    session: str, reason: str | None = None, wait: float = 0.0, *, hold: bool = False
) -> None:
    """Logs `exited` for a session whose process is gone, unless its log already ends so.

    `reason` is logged first as an error notice, even after an `exited` a stopped host logged
    itself. Does nothing while a Claude host holds the session's lock, since that host owns the
    log, after waiting up to `wait` seconds for it to exit.

    `hold` is passed to `EventLog.append`. Never set it for Claude, since the next host numbers its
    events from the file and would reuse the numbers of held ones.
    """
    held = _wait_for_lock(session, wait)
    if held is None:
        return
    with held:
        log = EventLog(log_path(session))
        # Read with its held events, so an `exited` the disk has not taken is not logged twice.
        last = last_state(newest_events(log.path, last_state))
        if last is None or (last == "exited" and not reason):
            return
        if reason:
            log.append(session, "notice", {"level": "error", "text": reason}, hold=hold)
        if last != "exited":
            log.append(session, "state", {"state": "exited"}, hold=hold)


def log_starting(session: str, prompt: str | None = None, *, hold: bool = False) -> None:
    """Logs `starting` for a session whose agent is about to start, and `prompt` as waiting for
    it, unless a Claude host owns its log. `hold` is as for `settle_exited`."""
    held = hold_lock(lock_path(session))
    if held is None:
        return
    with held:
        log = EventLog(log_path(session))
        log.append(session, "state", {"state": "starting"}, hold=hold)
        if prompt:
            waiting = {"messages": [{"item": None, "text": prompt}]}
            log.append(session, "queued", waiting, hold=hold)


def _wait_for_lock(session: str, wait: float):
    """Returns the session's held lock, waiting up to `wait` seconds for a host to let go of it."""
    deadline = time.monotonic() + wait
    while (held := hold_lock(lock_path(session))) is None and time.monotonic() < deadline:
        time.sleep(0.05)
    return held


def unified_diff(before: str, after: str) -> str:
    """Returns the hunks of a unified diff from `before` to `after`, without file headers."""
    rows = difflib.unified_diff(before.splitlines(), after.splitlines(), lineterm="")
    return "".join(f"{row}\n" for row in list(rows)[2:])


def counted_change(change: dict, diff: str) -> dict:
    """Returns `change` with its hunks as `diff` and the lines they add and remove."""
    rows = diff.splitlines()
    # Hunks only, so a file header the agent put first is left out.
    start = next((i for i, row in enumerate(rows) if row.startswith("@@")), len(rows))
    hunks = rows[start:]
    return {
        **change,
        "added": sum(row.startswith("+") for row in hunks),
        "removed": sum(row.startswith("-") for row in hunks),
        "diff": "".join(f"{row}\n" for row in hunks),
    }


def skill_entry(name: str, description: str, kind: str | None = None) -> dict:
    """Returns one entry of a `skills` event, with the description cut to its first line."""
    line = next((row.strip() for row in description.splitlines() if row.strip()), "")
    entry = {"name": name, "description": line}
    if kind in SKILL_KINDS:
        entry["kind"] = kind
    return entry


def question_option(option: dict) -> dict:
    """Returns a question's option as the page takes it: its label, and any description."""
    entry = {"label": option.get("label")}
    if option.get("description"):
        entry["description"] = option["description"]
    return entry


Listener = Callable[[dict], None]


# The page names each thread of side questions.
ASIDE_THREAD_RE = re.compile(r"[\w-]{1,64}")
# How long an agent may take over a side question.
ASIDE_TIMEOUT = 120.0
# How many earlier side questions of a thread go along with a follow-up.
ASIDE_EARLIER = 20


def answered_asides(events: Iterable[dict], thread: str) -> list[tuple[str, str]]:
    """Returns the latest side questions of `thread` with their answers, oldest first."""
    asked: dict[str, str] = {}
    answered = []
    for event in events:
        if event.get("type") != "aside" or event.get("thread") != thread:
            continue
        if "question" in event:
            asked[event["aside"]] = event["question"]
        elif "answer" in event and event["aside"] in asked:
            answered.append((asked[event["aside"]], event["answer"]))
    return answered[-ASIDE_EARLIER:]


class Emitter:
    """Logs a session's events, hands each to `listener` and tracks the state they report."""

    session: str
    agent: str
    log: EventLog
    listener: Listener | None
    _state: str
    # A workflow role has its own provider conversation but no Pullman session or event log.
    # Its parent logs its progress.
    transient = False
    # The skills last logged, so an unchanged list is not logged again.
    _skills: list[dict] | None = None

    def _emit(self, kind: str, /, **fields) -> dict:
        if self.transient:
            event = {"type": kind, **fields}
            if self.listener:
                self.listener(event)
            return event
        # A full disk must not stop the caller halfway through a change of state.
        event = self.log.append(self.session, kind, fields, hold=True)
        self._notify(event)
        return event

    def _resave(self) -> None:
        """Saves what a reattach needs. A save the disk does not take is tried again later."""
        self._save(keep=True)

    def _notify(self, event: dict) -> None:
        if self.listener is not None:
            # A listener's failure is its own and must not stop the log.
            with contextlib.suppress(Exception):
                self.listener(event)

    def aside(self, text: str, thread: str) -> None:
        if not ASIDE_THREAD_RE.fullmatch(thread):
            raise AgentError(f"not a thread of side questions: {thread!r}")
        if self.state() == "exited":
            raise AgentError("that session has no agent running")
        if not self._aside_lock.acquire(blocking=False):
            raise AgentError("The side question before is still being answered")
        asked = {"aside": str(uuid.uuid4()), "thread": thread}
        self._emit("aside", **asked, question=text)
        threading.Thread(target=self._run_aside, args=(text, asked), daemon=True).start()

    def _run_aside(self, text: str, asked: dict) -> None:
        try:
            before = answered_asides(self.log.read(), asked["thread"])
            result = {"answer": self._answer_aside(text, before)}
        except AgentError as exc:
            result = {"error": str(exc)}
        except Exception as exc:  # noqa: BLE001 - the page would wait for the answer forever
            result = {"error": f"Pullman could not ask: {exc}"}
        # Let go first, so the page can ask again as soon as it sees the answer.
        self._aside_lock.release()
        self._emit("aside", **asked, **result)

    def _answer_aside(self, text: str, before: list[tuple[str, str]]) -> str:
        """Returns the agent's answer to `text`, or raises `AgentError`.

        `before` holds the earlier questions and answers of its thread.
        """
        raise NotImplementedError

    def _set_state(self, state: str) -> None:
        if state != self._state:
            self._state = state
            self._emit("state", state=state)

    def _set_skills(self, skills: list[dict]) -> None:
        if skills != self._skills:
            self._skills = skills
            # Written first, so whoever reacts to the event reads the new list.
            # A list the board cannot keep only leaves the new prompt dialog without it.
            with contextlib.suppress(OSError):
                write_json(skills_path(self.agent), skills)
            self._emit("skills", skills=skills)


class Replies:
    """Requests sent to an agent and not yet answered, each waited on by its sender.

    A waiter is `[event, reply, on_reply]`. `on_reply` runs on the reader thread before the
    sender wakes, for state the reader must know before it reads on.
    """

    def __init__(self):
        self._lock = threading.Lock()
        self._next = 0
        self._waiting: dict = {}

    def open(self, on_reply=None) -> tuple[int, list]:
        """Numbers a new request and returns its number and its waiter."""
        with self._lock:
            self._next += 1
            waiter: list = [threading.Event(), None, on_reply]
            self._waiting[self._next] = waiter
            return self._next, waiter

    def drop(self, key) -> None:
        with self._lock:
            self._waiting.pop(key, None)

    def deliver(self, key, reply: dict) -> bool:
        """Wakes the sender waiting on `key` with `reply`. False when nobody waits on it."""
        with self._lock:
            waiter = self._waiting.pop(key, None)
        if waiter is None:
            return False
        if waiter[2] is not None:
            waiter[2](reply)
        waiter[1] = reply
        waiter[0].set()
        return True

    def wait(self, key, waiter: list, timeout: float) -> dict | None:
        """Returns the reply to `key`, or None when none came within `timeout` seconds."""
        if not waiter[0].wait(timeout):
            self.drop(key)
            return None
        return waiter[1]

    def fail_all(self, reply: dict) -> None:
        """Wakes every waiting sender with `reply`, as when the connection closed."""
        with self._lock:
            waiting, self._waiting = self._waiting, {}
        for waiter in waiting.values():
            waiter[1] = reply
            waiter[0].set()


# History can contain long tool outputs. Bound a complete incoming message even
# when a child never finishes a line or splits its reply across many frames.
MESSAGE_LIMIT = 64 * 1024 * 1024


# How long writing a message to an agent may take when its sender sets no deadline.
WRITE_TIMEOUT = 15.0
# How often a blocked write looks whether its input is being closed.
CLOSE_CHECK = 0.1
# How often a waiting read looks whether the agent has exited.
EXIT_CHECK = 0.5


class WriteCut(TimeoutError):
    """A write timed out partway through a message, so the agent's input was closed."""


def ready(fd: int, event: int, deadline: float | None) -> bool:
    """Whether `fd` is ready for `event` by `deadline`. Unlike `select`, takes any descriptor."""
    poll = select.poll()
    poll.register(fd, event)
    if deadline is None:
        return bool(poll.poll())
    return bool(poll.poll(max(0, math.ceil((deadline - time.monotonic()) * 1000))))


class ChildInput:
    """A child's stdin, written by one thread at a time and always within a deadline.

    `close` ends a blocked write before it closes the stream. The descriptor number can then
    never be reused while a writer still holds it.
    """

    def __init__(self, stream):
        self._stream = stream
        self._lock = threading.Lock()
        self._closing = False
        os.set_blocking(stream.fileno(), False)

    @property
    def closed(self) -> bool:
        return self._closing or self._stream.closed

    def write(self, data: bytes, deadline: float | None = None) -> None:
        """Writes all of `data`. Raises `WriteCut` when only part of it went out in time."""
        if deadline is None:
            deadline = time.monotonic() + WRITE_TIMEOUT
        if not self._lock.acquire(timeout=max(0, deadline - time.monotonic())):
            raise TimeoutError("agent writer busy")
        try:
            view = memoryview(data)
            try:
                while view:
                    self._wait(deadline)
                    with contextlib.suppress(BlockingIOError):
                        view = view[os.write(self._stream.fileno(), view) :]
            except OSError as exc:
                if len(view) == len(data):
                    raise
                # No following request may be written into a partial frame.
                self._closing = True
                self._stream.close()
                if isinstance(exc, TimeoutError):
                    raise WriteCut(str(exc)) from exc
                raise
        finally:
            self._lock.release()

    def _wait(self, deadline: float) -> None:
        while not self.closed:
            now = time.monotonic()
            if now >= deadline:
                raise TimeoutError("agent write timed out")
            if ready(self._stream.fileno(), select.POLLOUT, min(deadline, now + CLOSE_CHECK)):
                return
        raise BrokenPipeError("agent input closed")

    def close(self) -> None:
        self._closing = True
        with self._lock:
            self._stream.close()


class Pipe:
    """A child's stdin and stdout as bytes, with a deadline on reads and writes.

    A read ends when the child exits, even while a process it started holds the output open.
    """

    def __init__(self, proc: subprocess.Popen):
        self._proc = proc
        # Kept on the process, so whoever closes its stdin goes through `ChildInput.close`.
        proc.stdin = self._stdin = ChildInput(proc.stdin)
        self._out = proc.stdout.fileno()
        self._buf = bytearray()

    def write(self, data: bytes, deadline: float | None = None) -> None:
        self._stdin.write(data, deadline)

    def _fill(self, deadline: float | None) -> None:
        while True:
            # Looked at before the output, which then holds everything the child wrote.
            exited = self._proc.poll() is not None
            now = time.monotonic()
            until = now if exited else now + EXIT_CHECK
            if deadline is not None:
                until = min(until, deadline)
            if ready(self._out, select.POLLIN, until):
                break
            if exited:
                raise EOFError
            if deadline is not None and time.monotonic() >= deadline:
                raise TimeoutError
        chunk = os.read(self._out, 65536)
        if not chunk:
            raise EOFError
        self._buf += chunk

    def exact(self, size: int, deadline: float | None = None) -> bytes:
        while len(self._buf) < size:
            self._fill(deadline)
        data = bytes(self._buf[:size])
        del self._buf[:size]
        return data

    def until(self, sep: bytes, deadline: float | None = None, limit: int = 0) -> bytes:
        start = 0
        while (at := self._buf.find(sep, start)) < 0:
            if limit and len(self._buf) > limit:
                raise ValueError("message too large")
            start = max(0, len(self._buf) - len(sep) + 1)
            self._fill(deadline)
        if limit and at > limit:
            raise ValueError("message too large")
        data = bytes(self._buf[: at + len(sep)])
        del self._buf[: at + len(sep)]
        return data


class JsonLines:
    """Messages as one JSON document per line over a child's stdio."""

    def __init__(self, pipe: Pipe, limit: int = MESSAGE_LIMIT):
        self.pipe = pipe
        self.limit = limit

    def handshake(self, deadline: float) -> None:
        pass

    def send(self, text: str, deadline: float | None = None) -> None:
        self.pipe.write(text.encode() + b"\n", deadline)

    def recv(self, deadline: float | None = None) -> str | None:
        """Returns the next line, or None once the child closed. Raises `TimeoutError`."""
        try:
            return self.pipe.until(b"\n", deadline, self.limit).decode()
        except EOFError:
            return None


def start_child(argv: list[str], cwd: Path | None, env: dict | None = None) -> subprocess.Popen:
    """Starts an agent's process with all three pipes, raising `AgentError` when it cannot."""
    try:
        return subprocess.Popen(  # noqa: S603 - argv chosen by the board, never the page
            argv,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            bufsize=0,
            cwd=cwd if cwd and cwd.is_dir() else None,
            env=env,
        )
    except OSError as exc:
        raise AgentError(f"could not start {argv[0]}: {exc.strerror or exc}") from exc


# How long a process that has exited may take to be read to the end of its stderr.
LAST_WORDS_WAIT = 2.0


def drain(proc: subprocess.Popen, lines: collections.deque) -> None:
    """Keeps the last lines `proc` writes to stderr in `lines`, so its pipe never fills.

    Closes the pipe once read to its end, which tells `last_words` that every line is in.
    """
    with proc.stderr:
        for raw in proc.stderr:
            lines.append(raw.decode(errors="replace"))


def last_words(proc: subprocess.Popen, lines: collections.deque, fallback: str) -> str:
    """Returns the last line `proc` wrote to stderr before it exited, or `fallback`.

    A Rust error ends with its causes on lines of their own, so those join the error into one line.
    """
    with contextlib.suppress(subprocess.TimeoutExpired):
        proc.wait(timeout=1)
    # `drain` runs on its own thread, so its last lines can land after the exit.
    deadline = time.monotonic() + LAST_WORDS_WAIT
    while not proc.stderr.closed and time.monotonic() < deadline:
        time.sleep(0.01)
    said = [line.strip() for line in lines if line.strip()]
    if "Caused by:" in said[1:-1]:
        at = len(said) - 1 - said[::-1].index("Caused by:")
        causes = [re.sub(r"^\d+: ", "", line) for line in said[at + 1 :]]
        return ": ".join([said[at - 1].removeprefix("Error: "), *causes])
    return said[-1] if said else fallback


def end_child_later(proc: subprocess.Popen) -> None:
    """Ends `proc` on a thread of its own, for a caller that must not wait for the exit."""
    threading.Thread(target=end_child, args=(proc,), daemon=True).start()


def end_child(proc: subprocess.Popen, grace: float = 0.0) -> None:
    """Closes `proc`'s stdin and ends it, killing it when it does not exit in time.

    A process given `grace` seconds may exit on its own first, once it sees its stdin close.
    """
    with contextlib.suppress(OSError):
        proc.stdin.close()
    if grace:
        with contextlib.suppress(subprocess.TimeoutExpired):
            proc.wait(timeout=grace)
    if proc.poll() is not None:
        return
    proc.terminate()
    try:
        proc.wait(timeout=3)
    except subprocess.TimeoutExpired:
        proc.kill()
        proc.wait()
