"""Drives Codex through `codex app-server`, translating its JSON-RPC into the agent driver protocol.

The driver joins the shared Codex daemon through `codex app-server proxy`. The proxy relays the
daemon's control socket byte for byte, and that socket speaks WebSocket, so the proxy's stdio
carries WebSocket frames rather than JSON lines. When the proxy cannot connect, the driver starts
an installed daemon and tries again. Failing that, it starts a private `codex app-server`, which
speaks JSON lines over stdio, and says so in a `notice`.

Each account added to Pullman has a daemon of its own, in its own folder, so a conversation runs
on the login of the account it was opened on. The daemon's package is linked from `~/.codex`.
"""

from __future__ import annotations

import base64
import collections
import contextlib
import hashlib
import json
import os
import queue
import struct
import subprocess
import threading
import time
from collections.abc import Container, Iterator
from importlib import metadata
from pathlib import Path

from . import agents, efforts
from .agent_driver import (
    ASIDE_TIMEOUT,
    BUSY_STATES,
    DECISIONS,
    LIMIT_WINDOWS,
    MESSAGE_LIMIT,
    AgentError,
    Emitter,
    EventLog,
    JsonLines,
    Listener,
    Pipe,
    Replies,
    WriteCut,
    WrongTurn,
    check_level,
    checked_session,
    counted_change,
    drain,
    end_child,
    end_child_later,
    is_number,
    last_words,
    load_meta,
    log_path,
    question_option,
    save_meta,
    skill_entry,
    start_child,
    unified_diff,
)

CODEX_ARGV = ("codex",)
REQUEST_TIMEOUT = 30.0
HANDSHAKE_TIMEOUT = 10.0
DAEMON_START_TIMEOUT = 15.0
# The daemon keeps the environment it starts in and runs every client's commands there, so these
# variables of the board's own session must not reach it.
SESSION_ENV_PREFIXES = ("PULLMAN_", "CLAUDE", "ZMX_")
# Fixed by RFC 6455 for the handshake's accept key.
WEBSOCKET_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
HEADER_LIMIT = 16384
FRAME_LIMIT = 65536
TASK_LIMIT = 256
# How many events wait in memory for a slow listener.
PUBLICATION_LIMIT = 1000
TASK_PAGE = 64
TASK_TITLE = 512
# How long the daemon keeps a conversation nobody listens to. It holds the conversation's only
# writer lock until then, so nothing else can resume it. A restarting board is back within it.
UNLOAD_DELAY = 5
# Takes the tools from the copy of a conversation that answers a side question.
SIDE_CONFIG = {
    "features.shell_tool": False,
    "features.unified_exec": False,
    "features.multi_agent": False,
    "features.apps": False,
    "features.plugins": False,
    "features.view_image": False,
    "web_search": "disabled",
}
# A copy made in the middle of a turn reads that turn as interrupted.
SIDE_NOTE = (
    "This is a side question. You are a copy of a session that goes on working while you answer. "
    "A turn or command that looks interrupted here is still running there. Answer briefly, from "
    "this conversation alone. Do not call tools and do not go on with the work. If the "
    "conversation does not hold the answer, say so."
)
# How long a handover waits for the daemon to let go, and how often it asks.
UNLOAD_TIMEOUT = 30.0
UNLOAD_POLL = 0.25
# How often the board lists the background commands, and how long it waits after a failed read.
TASK_POLL_SECONDS = 3
TASK_RETRY_SECONDS = 30
# How far back a reattach reads the turns it missed.
BACKFILL_PAGE = 20
BACKFILL_PAGES = 5
# How many items of a turn to read at once. All of a turn can be larger than `MESSAGE_LIMIT`.
ITEM_PAGE = 20

APPROVAL_POLICIES = ("untrusted", "on-request", "never")
# A thread takes the sandbox as a mode name, a turn as a policy object of this type.
SANDBOXES = {
    "read-only": "readOnly",
    "workspace-write": "workspaceWrite",
    "danger-full-access": "dangerFullAccess",
}

APPROVALS = {
    "item/commandExecution/requestApproval": "command",
    "item/fileChange/requestApproval": "file_change",
    "item/permissions/requestApproval": "permissions",
    "item/tool/requestUserInput": "question",
}
CODEX_DECISIONS = {
    "accept": "accept",
    "accept_session": "acceptForSession",
    "decline": "decline",
    "cancel": "cancel",
}
TURN_ENDS = {"completed": "completed", "interrupted": "interrupted", "failed": "failed"}
# How Codex refuses a request about a thread it no longer has.
THREAD_GONE = ("thread not loaded", "thread not found", "no rollout found")
# How Codex refuses a request its version does not know.
UNKNOWN_REQUEST = "unknown variant"
# The `subAgentActivity` kinds that end a subagent. `interacted` means it was messaged again.
AGENT_ENDS = ("completed", "interrupted")
# The collab tools that message a subagent already started.
AGENT_MESSAGES = ("sendInput", "sendMessage", "followupTask")
TOOL_ENDS = {"completed": "completed", "failed": "failed", "declined": "declined"}
WAITING = ("waiting_input", "waiting_approval")
# The `CollabAgentStatus` values of a subagent that has not stopped. Every other one in the
# app-server schema means it has.
AGENT_ALIVE = (None, "pendingInit", "running")


def client_info() -> dict:
    try:
        release = metadata.version("pullman-board")
    except metadata.PackageNotFoundError:
        release = "0"
    return {"name": "pullman", "title": "Pullman", "version": release}


def daemon_installed(home: str | None) -> bool:
    """Whether Codex's daemon is installed for the account folder `home`.

    Starting one that is not installs a large package and an updater, which is left to the user.
    """
    return home is not None and (Path(home) / "packages" / "app-server-daemon" / "current").exists()


def start_daemon(argv: list[str]) -> None:
    """Starts the shared daemon unless it runs already. Raises `AgentError` when it cannot."""
    env = {k: v for k, v in os.environ.items() if not k.startswith(SESSION_ENV_PREFIXES)}
    try:
        done = subprocess.run(  # noqa: S603 - argv chosen by the board, never the page
            argv,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            errors="replace",
            timeout=DAEMON_START_TIMEOUT,
            cwd=Path.home(),
            env=env,
            check=False,
        )
    except subprocess.TimeoutExpired:
        raise AgentError("starting it took too long") from None
    except OSError as exc:
        raise AgentError(f"could not start it: {exc.strerror or exc}") from exc
    if done.returncode:
        lines = done.stderr.strip().splitlines()
        raise AgentError(lines[-1].strip() if lines else f"its start exited {done.returncode}")


def ws_frame(opcode: int, payload: bytes, mask: bool = True) -> bytes:
    """Returns one final WebSocket frame. A client masks every frame it sends."""
    head = bytearray([0x80 | opcode])
    bit = 0x80 if mask else 0
    size = len(payload)
    if size < 126:
        head.append(bit | size)
    elif size < 1 << 16:
        head += bytes([bit | 126]) + struct.pack(">H", size)
    else:
        head += bytes([bit | 127]) + struct.pack(">Q", size)
    if not mask:
        return bytes(head) + payload
    key = os.urandom(4)
    return bytes(head) + key + _masked(payload, key)


def ws_accept(key: str) -> str:
    """Returns the `Sec-WebSocket-Accept` a server must answer `key` with."""
    digest = hashlib.sha1((key + WEBSOCKET_GUID).encode()).digest()  # noqa: S324 - RFC 6455
    return base64.b64encode(digest).decode()


def _masked(payload: bytes, key: bytes) -> bytes:
    size = len(payload)
    if not size:
        return b""
    stream = (key * (size // 4 + 1))[:size]
    return (int.from_bytes(payload, "big") ^ int.from_bytes(stream, "big")).to_bytes(size, "big")


class WebSocket:
    """JSON-RPC as WebSocket text messages, as the daemon's control socket speaks it."""

    def __init__(self, pipe: Pipe):
        self.pipe = pipe

    def handshake(self, deadline: float) -> None:
        key = base64.b64encode(os.urandom(16)).decode()
        self.pipe.write(
            (
                "GET / HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\n"
                "Connection: Upgrade\r\nSec-WebSocket-Version: 13\r\n"
                f"Sec-WebSocket-Key: {key}\r\n\r\n"
            ).encode()
        )
        try:
            head = self.pipe.until(b"\r\n\r\n", deadline, HEADER_LIMIT).decode("latin-1")
        except TimeoutError:
            raise AgentError("the proxy did not answer the WebSocket handshake") from None
        except ValueError:
            raise AgentError("the proxy answered with something other than HTTP") from None
        status, *lines = head.split("\r\n")
        if status.split(" ")[1:2] != ["101"]:
            raise AgentError(f"the proxy answered {status.strip()!r}")
        headers = {}
        for line in lines:
            name, _, value = line.partition(":")
            headers[name.strip().lower()] = value.strip()
        if headers.get("sec-websocket-accept") != ws_accept(key):
            raise AgentError("the proxy's WebSocket handshake did not match")

    def send(self, text: str, deadline: float | None = None) -> None:
        self.pipe.write(ws_frame(0x1, text.encode()), deadline)

    def recv(self, deadline: float | None = None) -> str | None:
        """Returns the next text message, or None once the daemon closed.

        Raises `ValueError`, and `TimeoutError` at `deadline`.
        """
        message = bytearray()
        # The frames of the message under way. Control frames can come between them.
        frames = 0
        while frames < FRAME_LIMIT:
            try:
                first, second = self.pipe.exact(2, deadline)
            except EOFError:
                return None
            size = second & 0x7F
            if size == 126:
                (size,) = struct.unpack(">H", self.pipe.exact(2, deadline))
            elif size == 127:
                (size,) = struct.unpack(">Q", self.pipe.exact(8, deadline))
            opcode = first & 0x0F
            if opcode >= 8:
                if opcode not in (8, 9, 10) or not first & 0x80 or size > 125:
                    raise ValueError("Invalid Codex control frame")
            elif opcode != (0x0 if frames else 0x1):
                raise ValueError("Codex sent a frame out of order")
            elif len(message) + size > MESSAGE_LIMIT:
                raise ValueError("Codex message too large")
            key = self.pipe.exact(4, deadline) if second & 0x80 else b""
            payload = self.pipe.exact(size, deadline)
            if key:
                payload = _masked(payload, key)
            if opcode == 0x8:
                return None
            if opcode == 0x9:
                self.pipe.write(ws_frame(0xA, payload))
                continue
            if opcode == 0xA:
                continue
            frames += 1
            message.extend(payload)
            if first & 0x80:
                return message.decode()
        raise ValueError("Too many Codex frames in one message")


def _state_of(status: dict | None) -> str:
    kind = (status or {}).get("type")
    if kind == "active":
        flags = status.get("activeFlags") or []
        if "waitingOnUserInput" in flags:
            return "waiting_input"
        if "waitingOnApproval" in flags:
            return "waiting_approval"
        return "working"
    return "error" if kind == "systemError" else "idle"


def _text_of(content: list | None) -> str:
    return "\n".join(
        part.get("text", "") for part in content or () if part.get("type") == "text"
    ).strip()


def _tool(item: dict) -> dict | None:
    """Returns a tool item's `kind` and `title`, or None for an item that is not a tool call."""
    kind = item.get("type")
    if kind == "commandExecution":
        return {"kind": "command", "title": item.get("command") or "", "cwd": item.get("cwd")}
    if kind == "fileChange":
        changes = [_change(c) for c in item.get("changes") or ()]
        return {
            "kind": "file_change",
            "title": ", ".join(c["path"] or "" for c in changes),
            "changes": changes,
        }
    if kind == "mcpToolCall":
        return {"kind": "mcp", "title": f"{item.get('server')}/{item.get('tool')}"}
    if kind == "dynamicToolCall":
        return {"kind": "tool", "title": item.get("tool") or ""}
    if kind == "webSearch":
        return {"kind": "web_search", "title": item.get("query") or ""}
    if kind == "collabAgentToolCall":
        return {"kind": "agent", "title": str(item.get("tool") or "")}
    if kind == "subAgentActivity" and item.get("kind") == "started":
        return _agent_call(item)
    if kind == "imageView":
        return {"kind": "image", "title": item.get("path") or ""}
    return None


def _change(change: dict) -> dict:
    """Returns one change of a `fileChange` item, with its diff and line counts.

    Codex gives an update as hunks, and an added or deleted file as its whole content.
    """
    kind = (change.get("kind") or {}).get("type")
    found = {"path": change.get("path"), "change": kind}
    diff = change.get("diff")
    if not isinstance(diff, str):
        return found
    if kind == "add":
        diff = unified_diff("", diff)
    elif kind == "delete":
        diff = unified_diff(diff, "")
    return counted_change(found, diff)


def _spawned(item: dict) -> list[str]:
    """Returns the subagent threads an item starts.

    Codex reports a subagent as a `subAgentActivity` or as the `spawnAgent` collab tool call,
    depending on the tool the model used.
    """
    if item.get("type") == "subAgentActivity" and item.get("kind") == "started":
        return [item["agentThreadId"]] if item.get("agentThreadId") else []
    if item.get("type") == "collabAgentToolCall" and item.get("tool") == "spawnAgent":
        return [str(t) for t in item.get("receiverThreadIds") or ()]
    return []


def _messaged(item: dict) -> list[str]:
    """Returns the subagent threads an item messages again, which can set a finished one to work."""
    if item.get("type") == "subAgentActivity" and item.get("kind") == "interacted":
        return [item["agentThreadId"]] if item.get("agentThreadId") else []
    if item.get("type") == "collabAgentToolCall" and item.get("tool") in AGENT_MESSAGES:
        return [str(t) for t in item.get("receiverThreadIds") or ()]
    return []


def _last_words(turn: dict | None) -> str | None:
    """Returns the text of the last agent message in a turn read with its items."""
    said = [
        i.get("text") for i in (turn or {}).get("items") or () if i.get("type") == "agentMessage"
    ]
    return said[-1] if said and said[-1] else None


def _item_ms(item: dict) -> float | None:
    """Returns when an item started, or else when it ended, in milliseconds. None if undated."""
    return next((item[k] for k in ("startedAtMs", "completedAtMs") if is_number(item.get(k))), None)


def _sent_after(item: dict, turn: dict | None) -> bool:
    """Whether `item` is a message to a subagent that was sent after `turn` ended.

    False when that is unclear. Codex dates the end of a turn in whole seconds.
    """
    if item.get("type") != "subAgentActivity" or item.get("kind") != "interacted":
        return False
    sent = _item_ms(item)
    ended = (turn or {}).get("completedAt")
    return sent is not None and is_number(ended) and ended < sent // 1000


def _activities(turns: list[dict]) -> list[dict]:
    """Returns the `subAgentActivity` items of `turns`, listed newest first, in order."""
    items = [item for turn in reversed(turns) for item in turn.get("items") or ()]
    return [item for item in items if item.get("type") == "subAgentActivity"]


def _listed_before(
    activities: list[dict], child: str, item: dict, live: bool = False
) -> set[str | None]:
    """Returns the ids of the `activities` of `child` from before `item`, which its call stands for.

    They tell of an earlier call of that subagent. A message from another thread is not listed. It
    is then newer than all of them when `live`, and else newer than those dated before it.
    """
    own = [a for a in activities if a.get("agentThreadId") == child]
    listed = [a.get("id") for a in own]
    if item.get("id") in listed:
        return set(listed[: listed.index(item.get("id"))])
    if live:
        return set(listed)
    sent = _item_ms(item) if item.get("kind") == "interacted" else None
    if sent is None:
        return set()
    return {a.get("id") for a in own if (at := _item_ms(a)) is not None and at < sent}


def _next_messages(activities: list[dict]) -> dict[str, dict]:
    """Returns the next message to the same subagent after each end in `activities`, by the end's
    id. An end with no later message is left out."""
    found, sent = {}, {}
    for item in reversed(activities):
        child = item.get("agentThreadId")
        if item.get("kind") == "interacted":
            sent[child] = item
        elif item.get("kind") in AGENT_ENDS and child in sent:
            found[item.get("id")] = sent[child]
    return found


def _agent_call(item: dict) -> dict:
    """Returns the agent call a `subAgentActivity` item stands for, named after the subagent.

    It is `detached`, since the main agent works on beside it and waits in a call of its own.
    """
    title = str(item.get("agentPath") or "").rsplit("/", 1)[-1]
    return {"kind": "agent", "title": title, "detached": True}


def _tokens(usage: dict | None) -> dict:
    usage = usage or {}
    return {
        "input": usage.get("inputTokens"),
        "cached_input": usage.get("cachedInputTokens"),
        "output": usage.get("outputTokens"),
        "reasoning_output": usage.get("reasoningOutputTokens"),
        "total": usage.get("totalTokens"),
    }


def _windows(snapshot: dict) -> dict:
    """Returns a rate limit snapshot's windows by name.

    Which slot holds which window changed between Codex versions, so a window is named by its
    length, never its slot.
    """
    found = {}
    for slot in ("primary", "secondary"):
        window = snapshot.get(slot)
        if not isinstance(window, dict) or not is_number(window.get("usedPercent")):
            continue
        name = LIMIT_WINDOWS.get(window.get("windowDurationMins"))
        if name:
            at = window.get("resetsAt")
            found[name] = {
                "used_percentage": float(window["usedPercent"]),
                "resets_at": at if is_number(at) else None,
            }
    return found


def rate_limit_snapshot(result: dict) -> dict | None:
    """Returns the account's own snapshot from an `account/rateLimits/read` result."""
    by_id = result.get("rateLimitsByLimitId")
    snapshot = by_id.get("codex") if isinstance(by_id, dict) else None
    if not isinstance(snapshot, dict):
        snapshot = result.get("rateLimits")
    return snapshot if isinstance(snapshot, dict) else None


def _limits(snapshot: dict | None) -> dict | None:
    """Returns a `usage` event's `limits` from an app-server snapshot, or None for none to show.

    A snapshot with another limit id is a separate meter, such as one for a single model.
    """
    if not isinstance(snapshot, dict) or snapshot.get("limitId") not in (None, "codex"):
        return None
    windows = _windows(snapshot)
    return {"plan": snapshot.get("planType"), **windows} if windows else None


def skills_of(result: dict) -> list[dict]:
    """Returns the enabled skills a `skills/list` result names, each once."""
    found, seen = [], set()
    for entry in result.get("data") or ():
        for skill in (entry.get("skills") if isinstance(entry, dict) else None) or ():
            name = skill.get("name") if isinstance(skill, dict) else None
            if not isinstance(name, str) or name in seen or not skill.get("enabled", True):
                continue
            seen.add(name)
            face = skill.get("interface") or {}
            said = face.get("shortDescription") or skill.get("shortDescription")
            found.append(skill_entry(name, str(said or skill.get("description") or ""), "skill"))
    return found


def _choices(method: str, params: dict) -> list[str]:
    if method == "item/tool/requestUserInput":
        return ["accept", "decline"]
    if method == "item/permissions/requestApproval":
        return ["accept", "accept_session", "decline"]
    offered = params.get("availableDecisions")
    if not isinstance(offered, list):
        return list(DECISIONS)
    ours = {codex: name for name, codex in CODEX_DECISIONS.items()}
    return [ours[d] for d in offered if isinstance(d, str) and d in ours]


def _answer(method: str, params: dict, decision: str, answers: dict | None) -> dict:
    """Returns the result Codex expects for `decision` on a server request of `method`."""
    accepted = decision in ("accept", "accept_session")
    if method == "item/permissions/requestApproval":
        if not accepted:
            return {"permissions": {}}
        scope = "session" if decision == "accept_session" else "turn"
        return {"permissions": params.get("permissions") or {}, "scope": scope}
    if method == "item/tool/requestUserInput":
        if not accepted:
            return {"answers": {}}
        if not isinstance(answers, dict) or not answers:
            raise AgentError("an answer to a question needs answers")
        return {
            "answers": {
                str(key): {"answers": [value] if isinstance(value, str) else list(value)}
                for key, value in answers.items()
            }
        }
    return {"decision": CODEX_DECISIONS[decision]}


def check_model(model: str | None) -> None:
    """Raises `AgentError` unless `model` is `codex` or `codex:<model>`, or None for the default."""
    if model and (
        agents.of_model(model) != agents.CODEX
        or (model != agents.CODEX and agents.codex_model(model) is None)
    ):
        raise AgentError(f"{model!r} is not a Codex model")


def check_mode(mode: dict) -> dict:
    """Returns `mode` without unset values, raising `AgentError` for a setting Codex lacks."""
    unknown = set(mode) - {"approval_policy", "sandbox"}
    if unknown:
        raise AgentError(f"Codex has no mode setting {sorted(unknown)[0]!r}")
    policy, sandbox = mode.get("approval_policy"), mode.get("sandbox")
    if policy is not None and policy not in APPROVAL_POLICIES:
        raise AgentError(f"unknown approval policy {policy!r}")
    if sandbox is not None and sandbox not in SANDBOXES:
        raise AgentError(f"unknown sandbox {sandbox!r}")
    return {key: value for key, value in mode.items() if value is not None}


class _Refused(AgentError):
    """Codex answered a request with an error."""


class _MethodMissing(_Refused):
    """The server does not implement this RPC."""


class _Side:
    """The temporary copy of a conversation that answers one side question."""

    def __init__(self, thread: str):
        self.thread = thread
        self.said = ""
        # Takes why the copy could not answer, or an empty string once it did.
        self.done: queue.SimpleQueue[str] = queue.SimpleQueue()

    def hear(self, method: str, params: dict) -> None:
        item, turn = params.get("item") or {}, params.get("turn") or {}
        if method == "item/completed" and item.get("type") == "agentMessage":
            self.said = item.get("text") or self.said
        elif method == "turn/completed":
            error = (turn.get("error") or {}).get("message") or "Codex did not finish the answer"
            self.done.put("" if turn.get("status") == "completed" else error)


class CodexDriver(Emitter):
    """One Codex conversation driven through `codex app-server`, logged per session."""

    agent = agents.CODEX

    def __init__(
        self,
        session: str,
        *,
        codex: tuple[str, ...] | list[str] = CODEX_ARGV,
        proxy_argv: list[str] | None = None,
        stdio_argv: list[str] | None = None,
        daemon_argv: list[str] | None = None,
        listener: Listener | None = None,
        timeout: float = REQUEST_TIMEOUT,
        env: dict[str, str] | None = None,
        home: str | None = None,
        opened_at: float | None = None,
        instructions: str | None = None,
        folder: Path | str | None = None,
    ):
        self.session = checked_session(session)
        # The folder of the added account it runs on. Only a test that passes every command leaves
        # it out.
        if home is None and not (proxy_argv and stdio_argv):
            raise AgentError("a Codex conversation runs on an added account, and none was given")
        self.home = home
        # When the conversation was last opened here, which a reattach does not change.
        self.opened_at = opened_at
        self.log = EventLog(log_path(session))
        # Set in the environment of every command the conversation runs. The shared daemon runs
        # them, so its own environment is not the board's.
        self.env = dict(env or {})
        # The developer instructions a new thread starts with. A resumed thread keeps its own.
        self.instructions = instructions
        # A folder outside the checkout that a workspace sandbox may write to as well.
        self.folder = str(folder) if folder else None
        words = agents.account_words(self.agent, home) if home else []
        self.proxy_argv = list(proxy_argv or [*words, *codex, "app-server", "proxy"])
        self.stdio_argv = list(stdio_argv or [*words, *codex, "app-server"])
        self.daemon_argv = list(daemon_argv or [*words, *codex, "app-server", "daemon", "start"])
        self.listener = listener
        self.timeout = timeout
        self.transport: str | None = None
        self.thread: str | None = None
        self.turn: str | None = None
        self.cwd: Path | None = None
        self.model: str | None = None
        self.effort: str | None = None
        # Whether the model and the effort are picks no turn has started with yet.
        self._picked = False
        self._effort_picked = False
        self.mode: dict = {}
        self._state = "exited"
        self._proc: subprocess.Popen | None = None
        self._channel: JsonLines | WebSocket | None = None
        self._replies = Replies()
        self._conn = ""
        self._pending: dict[str, tuple] = {}
        self._stderr: collections.deque[str] = collections.deque(maxlen=20)
        # The main thread's own state, which a subagent waiting on a person overrides.
        self._main_state = "exited"
        # Each subagent's thread, with the agent call that started it and the turn it ran in.
        self._children: dict[str, tuple[str, str | None]] = {}
        self._child_states: dict[str, str] = {}
        # The subagents whose threads Codex reports to this connection.
        self._heard: set[str] = set()
        # The `tool.start` fields of calls a message stands for, until its subagent does something.
        self._unopened: dict[str, dict] = {}
        # The messages to each subagent whose call had no known end when a reattach read them, each
        # with its turn. The history that lists the end can be read later.
        self._unplaced: dict[str | None, list[tuple[str | None, dict]]] = {}
        # The last message of each subagent, by its agent call, and the calls already ended.
        self._answers: dict[str, str] = {}
        self._agents_ended: set[str] = set()
        # The subagents not known to have ended, kept in the meta so a reattach follows them
        # whatever turn started them. Each holds its turn and the item that started it.
        self._running: dict[str, dict] = {}
        # The ended subagents that may have left commands running, kept in the meta as well. Each
        # end has an object of its own, which tells a later end from the one a check began with.
        self._finished: dict[str, object] = {}
        # The subagents `interrupt_children` found idle, and nothing was heard from since.
        self._idle_children: set[str] = set()
        # The threads `stop_commands` found without commands, and nothing was heard from since.
        self._commandless: set[str] = set()
        # The `tool.start` fields of the subagent steps the log held open before this connection.
        self._left_open: dict[str, dict] = {}
        # The turns whose start needs no logging.
        self._started: set[str | None] = set()
        # The turns known to have ended, which a late event must not adopt again.
        self._ended: set[str | None] = set()
        # The turn `send` started last and its prompt, as `(turn, text)`.
        self._asked: tuple[str, str] | None = None
        # The turn begun last on this connection.
        self._begun: str | None = None
        # Whether Codex said it retries a request of the main thread and began no item since.
        self._retrying = False
        # Held until a start is logged, so the reader thread cannot log that turn's end before it.
        self._begin_lock = threading.RLock()
        self._meta_lock = threading.Lock()
        # Codex only reports background terminals on request. Check once at open and after
        # each turn, then only while a turn or a previously listed command is running.
        self._tasks_lock = threading.Lock()
        self._stop_lock = threading.Lock()
        self._sending = threading.Lock()
        self._aside_lock = threading.Lock()
        self._side: _Side | None = None
        # The reader can log an exit while a list request waits for it. Never hold
        # the publication lock over that request.
        self._task_publication = threading.Lock()
        self._tasks_supported = True
        self._known_tasks: collections.OrderedDict[str, None] = collections.OrderedDict()
        self._publications: collections.deque[dict] = collections.deque()
        self._delivering = False
        # The last event queued before the listener fell behind. Later ones are read from the log.
        self._unread: int | None = None
        self._tasks: list[dict] = []
        self._tasks_due = True
        self._next_task_poll = 0.0

    @classmethod
    def reattach(cls, session: str, **kwargs) -> CodexDriver:
        """Resumes the conversation `session` last held, continuing its log."""
        meta = load_meta(session)
        if meta.get("agent") != agents.CODEX or not meta.get("conversation"):
            raise AgentError(f"{session} holds no Codex conversation to reattach to")
        if not meta.get("home"):
            raise AgentError(
                "it ran on the login in ~/.codex, and Pullman uses only Codex accounts added in"
                " Settings, Accounts"
            )
        kwargs.setdefault("env", meta.get("env"))
        kwargs.setdefault("folder", meta.get("folder"))
        kwargs.update(home=meta.get("home"), opened_at=meta.get("opened_at"))
        driver = cls(session, **kwargs)
        try:
            driver.open(
                Path(meta["cwd"]),
                meta["conversation"],
                meta.get("model"),
                meta.get("mode"),
                meta.get("effort"),
            )
        except Exception:
            # The caller never receives this driver, so its connection would outlive the board.
            driver._close()
            raise
        return driver

    # -- the contract ---------------------------------------------------------

    def open(
        self,
        cwd: Path,
        conversation: str | None = None,
        model: str | None = None,
        mode: dict | None = None,
        effort: str | None = None,
    ) -> str:
        thread_id = (conversation or "").removeprefix(agents.CODEX_PREFIX)
        if conversation and not agents.CODEX_ID_RE.fullmatch(thread_id):
            raise AgentError(f"not a Codex conversation id: {conversation!r}")
        if self.thread is not None and self._channel is not None:
            raise AgentError("A Codex conversation is already open")
        if not Path(cwd).is_dir():
            raise AgentError(f"{cwd} is not a directory")
        check_model(model)
        if effort:
            check_level(effort)
        if mode is not None:
            mode = check_mode(mode)
        kept = self.model, self.effort, self.mode, self._picked, self._effort_picked
        try:
            return self._open(cwd, thread_id if conversation else None, model, mode, effort)
        except AgentError:
            self.model, self.effort, self.mode, self._picked, self._effort_picked = kept
            raise

    def _open(
        self,
        cwd: Path,
        conversation: str | None,
        model: str | None,
        mode: dict | None,
        effort: str | None,
    ) -> str:
        """Opens the thread `conversation`, or a new one, with settings `open` has checked."""
        # Read before anything here writes the meta again.
        held = self._held(agents.CODEX_PREFIX + conversation) if conversation else {}
        if model is not None:
            self.model = model or None
        if effort:
            # A thread's own level must not stop it from opening once its model left the catalog.
            self.effort = effort
        if mode is not None:
            self.mode = mode
        self._connect(Path(cwd))
        self._main_state = "starting"
        if effort == "":
            try:
                self.effort = self._own_effort(cwd)
            except AgentError as exc:
                self.effort = None
                self._emit(
                    "notice",
                    level="warning",
                    text=f"Codex's default effort level could not be read ({exc}), so this "
                    "conversation keeps its last one.",
                )
        # Set before the thread opens, since a subagent it reports live saves the meta.
        self._picked = bool(held.get("model_picked")) and held.get("model") == self.model
        self._effort_picked = bool(held.get("effort_picked")) and held.get("effort") == self.effort
        # A running turn is adopted again from the thread, by `_backfill`, by `turn/started`, by
        # the first live item of the turn or by `adopt_turn`.
        self.turn = None
        self._running = self._recorded(held)
        finished = held.get("finished_subagents")
        self._finished = {c: object() for c in finished} if isinstance(finished, list) else {}
        self._tasks = []
        self._known_tasks.clear()
        self._tasks_supported = True
        self._next_task_poll = 0.0
        self._tasks_due = True
        self._left_open = self._open_steps() if conversation else {}
        self._started, self._ended = self._known_turns() if conversation else (set(), set())
        self._begun = None
        if conversation:
            self._restore_pending()
            self._settle_asides()
        elif self.log.seq:
            # A new conversation inherits no commands, even after an unclean exit.
            self._emit("tasks", tasks=[], reset=True)
        params = {"cwd": str(cwd), **self._settings(thread=True)}
        if self.folder:
            # Codex keeps these roots across mode changes, and a read-only sandbox ignores them.
            params["runtimeWorkspaceRoots"] = [str(cwd), self.folder]
        # The reader drops messages for any other thread, so it must know the new id before it
        # reads what follows the reply. A subagent it records meanwhile saves this directory.
        previous = self.thread, self.cwd
        self.cwd = Path(cwd)
        try:
            if conversation:
                self.thread = conversation
                params.update(threadId=conversation, excludeTurns=True)
                result = self._request("thread/resume", params)
            else:
                if self.instructions:
                    params["developerInstructions"] = self.instructions
                result = self._request("thread/start", params, on_result=self._adopt_thread)
            thread = result.get("thread") or {}
            opened = thread.get("id")
            if not isinstance(opened, str) or not agents.CODEX_ID_RE.fullmatch(opened):
                raise AgentError(f"Codex opened a thread without a valid id: {opened!r}")
            if conversation and opened != conversation:
                raise AgentError(f"Codex resumed thread {opened} instead of {conversation}")
        except AgentError:
            self.thread, self.cwd = previous
            raise
        self.thread = opened
        self.opened_at = self.opened_at or time.time()
        # Applied before `_backfill`, so a live change arriving during its round trip stays.
        self._settle(_state_of(thread.get("status")))
        with self._meta_lock:
            # Only a new conversation's id would be lost with the settings.
            self._save(keep=conversation is not None)
        if conversation:
            self._backfill()
        if not self.transient:
            self._ask_limits()
            self._ask_skills()
        return agents.CODEX_PREFIX + self.thread

    def send(self, text: str, skill: str | None = None) -> dict:
        """Starts a turn. Refused while one runs or starts, since Codex would add to that one."""
        if not self._sending.acquire(blocking=False):
            raise WrongTurn("Codex is already starting a turn")
        try:
            if self.turn:
                raise WrongTurn("Codex is already working on a turn")
            return self._start_turn(text, skill)
        finally:
            self._sending.release()

    def _start_turn(self, text: str, skill: str | None) -> dict:
        if skill:
            text = f"/{skill} {text}".rstrip()
        text = agents.skill_call(text, agents.CODEX)
        model, effort = self.model, self.effort
        params = {
            "threadId": self._thread(),
            "input": [{"type": "text", "text": text}],
            **self._settings(thread=False),
        }

        # Adopt on the reader before a fast completion can clear the turn.
        def adopt(reply: dict) -> None:
            result = reply.get("result")
            turn = result.get("turn") if isinstance(result, dict) else None
            if isinstance(turn, dict) and agents.receipt_id(turn.get("id")):
                self._asked = turn["id"], text
                self._take(turn["id"])

        turn = self._request("turn/start", params, on_result=adopt).get("turn")
        with self._meta_lock:
            if self._picked or self._effort_picked:
                # One picked while the turn started still waits for the next turn.
                self._picked = self._picked and self.model != model
                self._effort_picked = self._effort_picked and self.effort != effort
                self._resave()
        if not isinstance(turn, dict) or not agents.receipt_id(turn.get("id")):
            raise AgentError("Codex did not confirm a turn ID")
        return {"turn": turn["id"]}

    def steer(self, text: str) -> None:
        # A turn still starting has no id yet, so wait for Codex to name it.
        if not self.turn and self._sending.acquire(timeout=self.timeout):
            self._sending.release()
        self.adopt_turn()
        turn = self.turn
        if not turn:
            raise WrongTurn("no turn is running to steer")
        params = {
            "threadId": self._thread(),
            "expectedTurnId": turn,
            "input": [{"type": "text", "text": agents.skill_call(text, agents.CODEX)}],
        }
        try:
            self._request("turn/steer", params)
        except _Refused as exc:
            # Codex reports the end of a turn before it refuses a message meant for it.
            if self.turn != turn:
                raise WrongTurn(str(exc)) from exc
            raise

    def unqueue(self, item: str) -> None:
        raise AgentError(f"Codex queues no message {item}")

    def adopt_turn(self) -> None:
        """Finds the running turn when a reattach could not read the history, and logs its start.

        Until then nothing names a turn that is quiet or waits for the user's answer.
        """
        if self.turn is None and self._main_state in BUSY_STATES:
            # A waiting request names its turn, also while Codex cannot list the turns.
            for _, _, params in list(self._pending.values()):
                turn = params.get("turnId")
                if params.get("threadId") == self.thread and turn and turn not in self._ended:
                    self._begin(turn)
                    self._take(turn)
                    return
            latest = self._latest_turn(self._thread(), items=False) or {}
            # The turn can end while the answer is on its way.
            if latest.get("status") == "inProgress" and latest["id"] not in self._ended:
                self._begin(latest["id"], latest.get("startedAt"))
                self._take(latest["id"])

    def _take(self, turn: str) -> None:
        """Makes `turn` the running one, unless the reader thread logs its end meanwhile."""
        self.turn = turn
        # The reader records an end before it clears `turn`, so one of the two always clears it.
        # It may also have started the next turn by then, which stays.
        if turn in self._ended and self.turn == turn:
            self.turn = None

    def interrupt(self) -> None:
        self.adopt_turn()
        if self.turn:
            self._request("turn/interrupt", {"threadId": self._thread(), "turnId": self.turn})

    def main_working(self) -> bool:
        """Whether the main thread works, even while `state` reports a subagent that waits."""
        return self._main_state == "working"

    def interrupt_children(self, pending: set) -> bool:
        """Interrupt only active turns in this session's subagent threads, even when
        the parent has gone idle. Check again after Codex acknowledges the request.
        Leave a subagent that waits for the user's answer alone. Raise the first error only
        after trying every subagent.
        """
        # Copied first, because the reader thread changes `_pending`.
        waiting = {params.get("threadId") for _, _, params in list(self._pending.values())}
        with self._meta_lock:
            children = [c for c in self._running if c not in waiting | self._idle_children]
        active, failed = False, None
        for child in children:
            # Added before the read, so a turn that starts during it takes the subagent out again.
            self._idle_children.add(child)
            try:
                latest = self._latest_turn(child, items=False)
                if latest and latest.get("status") != "inProgress":
                    continue
                self._idle_children.discard(child)
                if not latest:
                    continue
                key = (child, latest["id"])
                if key not in pending:
                    self._request("turn/interrupt", {"threadId": child, "turnId": latest["id"]})
                    pending.add(key)
                active = True
            except AgentError as exc:
                self._idle_children.discard(child)
                if any(word in str(exc) for word in THREAD_GONE):
                    self._forget(child)
                else:
                    failed = failed or exc
        if failed:
            raise failed
        return active

    def _command_threads(self) -> list[str]:
        """Returns the threads that can have left commands running: the conversation's own and
        those of its subagents, finished ones included."""
        with self._meta_lock:
            threads = [self._thread(), *list(self._children), *self._running, *self._finished]
        return list(dict.fromkeys(threads))

    def stop_commands(self, pending: set) -> bool:
        """Stops the commands this conversation and its subagents left running in the background.
        Returns whether any still runs. Raises the first error only after trying every thread.

        A Codex version without these requests counts as running none.
        """
        running, failed = False, None
        for thread in self._command_threads():
            if thread in self._commandless:
                continue
            key = (thread, "commands")
            # Added before the read, so a turn that starts during it takes the thread out again.
            self._commandless.add(thread)
            try:
                # Counts any row, since one Codex describes badly still has to stop.
                listed = self._request("thread/backgroundTerminals/list", {"threadId": thread})
                if not listed.get("data"):
                    pending.discard(key)
                    continue
                self._commandless.discard(thread)
                if key not in pending:
                    self._request("thread/backgroundTerminals/clean", {"threadId": thread})
                    pending.add(key)
                running = True
            except AgentError as exc:
                missing = isinstance(exc, _MethodMissing)
                if missing or any(word in str(exc) for word in (*THREAD_GONE, UNKNOWN_REQUEST)):
                    self._commandless.add(thread)
                else:
                    self._commandless.discard(thread)
                    failed = failed or exc
        if failed:
            raise failed
        return running

    def background(self) -> None:
        raise AgentError("Codex cannot move a running command to the background")

    def stop_workflow(self, item: str) -> None:
        raise AgentError(f"Codex runs no background workflow {item}")

    def stop_task(self, item: str) -> None:
        self.stop_tasks([item])

    def stop_tasks(self, items: list[str]) -> None:
        """Stop only the calls the page confirmed, sharing one lookup and time budget."""
        if (
            not isinstance(items, list)
            or not 0 < len(items) <= TASK_LIMIT
            or not all(isinstance(item, str) and item for item in items)
        ):
            raise AgentError("Codex needs the tool calls to stop")
        deadline = time.monotonic() + self.timeout
        # At most one Stop waits for a poll. Never queue a server thread per command.
        if not self._stop_lock.acquire(blocking=False):
            raise AgentError("Codex is already stopping background commands")
        try:
            if not self._tasks_lock.acquire(timeout=min(2, self.timeout)):
                raise AgentError("Codex is still listing background commands. Try again shortly.")
            try:
                self._stop_commands(set(items), deadline)
            finally:
                self._tasks_lock.release()
        finally:
            self._stop_lock.release()

    def _stop_commands(self, wanted: set[str], deadline: float) -> None:
        channel = self._channel
        thread = self._thread()
        try:
            commands = self._background_terminals(deadline)
        except AgentError as exc:
            self._unlisted(channel, exc)
            raise
        live = {c["itemId"]: c for c in commands}
        if wanted - live.keys() - self._known_tasks.keys():
            raise AgentError("That background command is not from this Codex thread")
        self._remember_tasks(live)
        try:
            for item in wanted:
                if item not in live:
                    continue
                if (
                    channel is not self._channel
                    or thread != self.thread
                    or self.state() == "exited"
                ):
                    raise AgentError("The Codex session ended")
                params = {"threadId": thread, "processId": live[item]["processId"]}
                result = self._request(
                    "thread/backgroundTerminals/terminate", params, deadline=deadline
                )
                if not isinstance(result.get("terminated"), bool):
                    raise AgentError("Codex did not confirm the background command stopped")
                if result["terminated"]:
                    del live[item]
            if wanted.intersection(live):
                # A command may have finished between the lookup and termination.
                live = {c["itemId"]: c for c in self._background_terminals(deadline)}
                if wanted.intersection(live):
                    raise AgentError("Codex could not stop that background command")
        except AgentError:
            # A lost reply does not say whether Codex acted on the request.
            self._retry_tasks()
            self._list_tasks(channel, list(live.values()), stale=True)
            raise
        self._list_tasks(channel, list(live.values()))

    def approve(self, request: str, decision: str, answers: dict | None = None) -> None:
        if decision not in DECISIONS:
            raise AgentError(f"unknown decision {decision!r}")
        held = self._pending.get(request)
        if held is None:
            raise AgentError("that request is no longer waiting")
        rpc_id, method, params = held
        result = _answer(method, params, decision, answers)
        self._pending.pop(request, None)
        try:
            self._send({"id": rpc_id, "result": result})
        except AgentError:
            # Codex still waits, so the answer can be given again unless the connection is gone.
            self._pending[request] = held
            if self._channel is None:
                self._drop_pending()
            raise
        given = {}
        if result.get("answers"):
            # A secret answer never reaches the log.
            known = {q.get("id") for q in params.get("questions") or () if not q.get("isSecret")}
            given["answers"] = {key: value for key, value in answers.items() if key in known}
        self._emit("approval.resolved", request=request, decision=decision, **given)

    def _answer_aside(self, text: str, before: list[tuple[str, str]]) -> str:
        """Asks a temporary copy of the conversation, which can change nothing."""
        params = self._settings(thread=True)
        params["config"].update(SIDE_CONFIG)
        config = self._request("config/read", {"cwd": str(self.cwd)}).get("config") or {}
        # Codex merges the table into its own, so each server is switched off by name.
        if servers := config.get("mcp_servers"):
            params["config"]["mcp_servers"] = {name: {"enabled": False} for name in servers}
        params.update(threadId=self._thread(), cwd=str(self.cwd), ephemeral=True, excludeTurns=True)
        params.update(sandbox="read-only", approvalPolicy="never")

        # Known before the reader takes the copy's first notification.
        def adopt(reply: dict) -> None:
            result = reply.get("result")
            copy = ((result if isinstance(result, dict) else {}).get("thread") or {}).get("id")
            named = isinstance(copy, str) and agents.CODEX_ID_RE.fullmatch(copy)
            self._side = _Side(copy) if named else None

        try:
            self._request("thread/fork", params, on_result=adopt)
        except _Refused as exc:
            if "no rollout found" in str(exc):
                raise AgentError("Codex can be asked here once it has had a message") from None
            raise
        side = self._side
        if side is None:
            raise AgentError("Codex did not name the copy it made of the conversation")
        earlier = "".join(f"Earlier side question: {q}\nYour answer: {a}\n\n" for q, a in before)
        words = [{"type": "text", "text": f"{SIDE_NOTE}\n\n{earlier}Side question: {text}"}]
        try:
            asked = self._request("turn/start", {"threadId": side.thread, "input": words})
            try:
                failure = side.done.get(timeout=ASIDE_TIMEOUT)
            except queue.Empty:
                turn = {"threadId": side.thread, "turnId": (asked.get("turn") or {}).get("id")}
                self._ask("turn/interrupt", lambda _: None, turn)
                raise AgentError("Codex did not answer in time") from None
        finally:
            self._side = None
            self._ask("thread/unsubscribe", lambda _: None, {"threadId": side.thread})
        if failure or not side.said:
            raise AgentError(failure or "Codex had no answer. Ask again, or ask in the session.")
        return side.said

    def _settle_asides(self) -> None:
        """Ends the side questions an earlier board was still asking, whose copies are gone."""
        asked: dict[str, dict] = {}
        for event in self.log.read():
            if event.get("type") == "aside":
                if "question" in event:
                    asked[event["aside"]] = event
                else:
                    asked.pop(event["aside"], None)
        for event in asked.values():
            error = "Pullman restarted before the answer came. Ask again."
            self._emit("aside", aside=event["aside"], thread=event["thread"], error=error)

    def set_model(self, model: str | None) -> None:
        """Takes the board's model value, `codex` or `codex:<model>`, for the next turn."""
        check_model(model)
        self.model = model or None
        with self._meta_lock:
            self._picked = True
            self._resave()

    def set_effort(self, effort: str | None) -> None:
        """Takes a level for the next turn, or None for the one Codex would start a thread at.

        That one is looked up and sent like any other, since a thread keeps its last level until
        a turn names another.
        """
        if effort:
            check_level(effort)
            listed = agents.codex_efforts().values()
            known = {level for found in listed for level in efforts.levels(found)}
            # Codex takes any level and keeps it. An unreadable catalog refuses none.
            if known and effort not in known:
                raise AgentError(f"Codex has no effort level {effort!r}")
        self.effort = effort or self._own_effort(self.cwd)
        with self._meta_lock:
            self._effort_picked = True
            self._resave()

    def _own_effort(self, cwd: Path | None) -> str | None:
        """Returns the level Codex's config names in `cwd`, else the model's default.

        Codex takes any text as a level. One the board cannot pass on is refused here, since a
        reattach would refuse it once saved.
        """
        params = {"cwd": str(cwd)} if cwd else {}
        config = self._request("config/read", params).get("config") or {}
        level = config.get("model_reasoning_effort")
        if not level:
            slug = agents.codex_model(self.model) or config.get("model")
            level = next(
                (
                    model.get("defaultReasoningEffort")
                    for model in self._listed_models()
                    if (model.get("model") == slug if slug else model.get("isDefault"))
                ),
                None,
            )
        if level:
            check_level(level)
        return level

    def set_mode(self, mode: dict) -> None:
        """Takes `approval_policy` and `sandbox`, applied from the next turn on."""
        self.mode = check_mode(mode)
        with self._meta_lock:
            self._resave()

    def models(self) -> list[dict]:
        self._connect(None)
        found = []
        for model in self._listed_models():
            slug = model.get("model") or model.get("id")
            if model.get("hidden") or not isinstance(slug, str):
                continue
            if not agents.CODEX_MODEL_RE.fullmatch(slug):
                continue
            found.append(
                {
                    "id": agents.CODEX_PREFIX + slug,
                    "label": agents.codex_label(slug, model.get("displayName") or ""),
                    "default": bool(model.get("isDefault")),
                    "efforts": efforts.levels(
                        [
                            effort.get("reasoningEffort")
                            for effort in model.get("supportedReasoningEfforts") or ()
                            if isinstance(effort, dict)
                        ]
                    ),
                }
            )
        return found

    def _listed_models(self) -> list[dict]:
        """Returns every model Codex lists, hidden ones included."""
        found, cursor = [], None
        for _ in range(50):
            result = self._request("model/list", {"cursor": cursor} if cursor else {})
            found += [model for model in result.get("data") or () if isinstance(model, dict)]
            cursor = result.get("nextCursor")
            if not cursor:
                break
        return found

    def detach(self) -> None:
        self._close()
        self._end_turn()
        # A private app-server runs the conversation itself, so closing it ends the conversation.
        if self.transport == "stdio":
            self._settle("exited")

    def stop(self, hand_over: bool = False) -> None:
        if self._proc is not None:
            try:
                # Codex must let go of the conversation even when its turn cannot be interrupted.
                with contextlib.suppress(AgentError):
                    self.interrupt()
                if self.thread:
                    self._request("thread/unsubscribe", {"threadId": self.thread})
                    # A private app-server lets go of the conversation as it exits.
                    if hand_over and self.transport == "proxy":
                        self._wait_unloaded()
            except AgentError:
                pass
        self._close()
        self._end_turn()
        self._settle("exited")

    def _end_turn(self) -> None:
        """Lets go of the running turn, and logs its end when it ended with a private app-server."""
        with self._task_publication:
            turn, self.turn = self.turn, None
        if turn and self.transport == "stdio":
            self._emit("turn.end", turn=turn, status="interrupted")

    def _wait_unloaded(self) -> None:
        """Waits until the daemon unloaded the conversation, or `UNLOAD_TIMEOUT` passed."""
        deadline = time.monotonic() + UNLOAD_TIMEOUT
        while time.monotonic() < deadline:
            if self.thread not in (self._request("thread/loaded/list", {}).get("data") or ()):
                return
            time.sleep(UNLOAD_POLL)

    def background_commands(self, thread: str | None = None) -> int:
        """Returns how many commands the conversation left running, which end with its process.

        With `thread`, counts those of that thread, such as a subagent's.
        """
        return len(self._background_terminals(thread=thread))

    def _background_terminals(
        self, deadline: float | None = None, thread: str | None = None
    ) -> list[dict]:
        if deadline is None:
            deadline = time.monotonic() + self.timeout
        params = {"threadId": thread or self._thread(), "limit": TASK_PAGE}
        commands = []
        items: set[str] = set()
        processes: set[str] = set()
        for _ in range(50):
            page = self._request("thread/backgroundTerminals/list", params, deadline=deadline)
            rows = page.get("data")
            if not isinstance(rows, list) or len(rows) + len(commands) > TASK_LIMIT:
                raise AgentError("Codex returned an invalid or oversized background command list")
            for row in rows:
                if not isinstance(row, dict) or not all(
                    isinstance(row.get(k), str) and row[k]
                    for k in ("itemId", "processId", "command")
                ):
                    raise AgentError("Codex returned an invalid background command")
                item, process = row["itemId"], row["processId"]
                if (
                    len(item) > 256
                    or len(process) > 256
                    or item == "*"
                    or item in items
                    or process in processes
                ):
                    raise AgentError("Codex returned ambiguous background command IDs")
                items.add(item)
                processes.add(process)
                commands.append(
                    {"itemId": item, "processId": process, "command": row["command"][:TASK_TITLE]}
                )
            cursor = page.get("nextCursor")
            if cursor is None:
                return commands
            if not isinstance(cursor, str) or not cursor or len(cursor) > 4096:
                raise AgentError("Codex returned an invalid background command cursor")
            params["cursor"] = cursor
        raise AgentError("Codex did not finish listing its background commands")

    def poll_tasks(self) -> None:
        """Refreshes background commands off the board request path, once per poll interval."""
        channel = self._channel
        if channel is None or not self._tasks_supported or self.state() == "exited":
            return
        if not self._tasks_due and not self._tasks and self.state() == "idle":
            return
        if time.monotonic() < self._next_task_poll or not self._tasks_lock.acquire(blocking=False):
            return
        self._next_task_poll = time.monotonic() + TASK_POLL_SECONDS
        self._tasks_due = False

        def refresh() -> None:
            try:
                self._list_tasks(channel, self._background_terminals())
            except AgentError as exc:
                self._unlisted(channel, exc)
            finally:
                self._tasks_lock.release()

        try:
            threading.Thread(target=refresh, name="board-codex-tasks", daemon=True).start()
        except RuntimeError:
            self._retry_tasks()
            self._tasks_lock.release()

    def _unlisted(self, channel, exc: AgentError) -> None:
        """Marks the last list as stale after a failed read, or drops it when none can work."""
        if not isinstance(exc, _MethodMissing):
            self._retry_tasks()
            self._publish_tasks(channel, [{**task, "stale": True} for task in self._tasks])
        elif self._publish_tasks(channel, []):
            # An older server cannot verify a list restored from the log.
            self._tasks_supported = False

    def _retry_tasks(self) -> None:
        self._tasks_due = True
        self._next_task_poll = time.monotonic() + TASK_RETRY_SECONDS

    def _remember_tasks(self, items) -> None:
        # Recent calls may finish between a page render and a Stop request.
        for item in items:
            self._known_tasks[item] = None
            self._known_tasks.move_to_end(item)
            if len(self._known_tasks) > TASK_LIMIT * 4:
                self._known_tasks.popitem(last=False)

    def _list_tasks(self, channel, commands: list[dict], *, stale: bool = False) -> None:
        """Logs changed commands only. Resource usage varies with every read."""
        tasks = [
            {"item": c["itemId"], "kind": "command", "title": c["command"], "started": None}
            for c in commands
        ]
        if stale:
            for task in tasks:
                task["stale"] = True
        self._publish_tasks(channel, tasks)

    def _publish_tasks(self, channel, tasks: list[dict]) -> bool:
        with self._task_publication:
            if channel is None or channel is not self._channel or self.state() == "exited":
                return False
            self._remember_tasks(task["item"] for task in tasks)
            if tasks == self._tasks:
                return True
            self._publish("tasks", tasks=tasks)
            self._tasks = tasks
        self._deliver()
        return True

    def _emit(self, kind: str, /, **fields) -> dict:
        with self._task_publication:
            event = self._publish(kind, **fields)
        self._deliver()
        return event

    def _publish(self, kind: str, /, **fields) -> dict:
        """Logs an event and queues it for the listener. The caller holds the publication lock
        and calls `_deliver` after letting go of it."""
        if self.transient:
            # No log holds the event, so it waits here however slow the listener is.
            event = {"type": kind, **fields}
            self._publications.append(event)
            return event
        event = self.log.append(self.session, kind, fields, hold=True)
        if self._unread is None and len(self._publications) < PUBLICATION_LIMIT:
            self._publications.append(event)
        elif self._unread is None:
            # The log holds the rest, so a slow listener costs no memory.
            self._unread = event["seq"] - 1
        return event

    def _deliver(self) -> None:
        """Hands the queued events to the listener in log order, on one thread at a time.

        A listener that logs an event itself, such as by closing the session, hears it next.
        """
        with self._task_publication:
            if self._delivering:
                return
            self._delivering = True
        while True:
            with self._task_publication:
                if not self._publications and self._unread is not None:
                    self._read_missed(self._unread)
                if not self._publications:
                    self._delivering = False
                    return
                event = self._publications.popleft()
            self._notify(event)

    def _read_missed(self, after: int) -> None:
        """Queues the next events the log holds after `after`, up to the limit."""
        self._unread = None
        with contextlib.suppress(OSError):
            missed = self.log.read(after)
            self._publications.extend(missed[:PUBLICATION_LIMIT])
            if len(missed) > PUBLICATION_LIMIT:
                self._unread = self._publications[-1]["seq"]

    def runs_commands(self) -> bool:
        """Whether the conversation or one of its subagents left a command running."""
        with self._meta_lock:
            finished = dict(self._finished)
        for thread in self._command_threads():
            try:
                if self.background_commands(thread):
                    return True
            except AgentError as exc:
                if not any(word in str(exc) for word in THREAD_GONE):
                    raise
            self._drop_finished(thread, finished.get(thread))
        return False

    def runs_subagents(self) -> bool:
        """Whether a subagent still works, such as one that outlived the turn that started it.

        Codex is asked about each, since nothing reports the end of a collab tool's subagent.
        """
        with self._meta_lock:
            recorded = list(self._running)
        for child in recorded:
            try:
                latest = self._latest_turn(child, items=False)
            except AgentError as exc:
                if any(word in str(exc) for word in THREAD_GONE):
                    self._forget(child)
                    continue
                raise
            if (latest or {}).get("status") == "inProgress":
                return True
        return False

    def history(self, after: int = 0) -> list[dict]:
        return self.log.read(after)

    def state(self) -> str:
        return self._state

    # -- the connection -------------------------------------------------------

    def _connect(self, cwd: Path | None) -> None:
        if self._proc is not None and self._proc.poll() is None:
            return
        try:
            self._join_daemon(cwd)
            self.transport = "proxy"
            return
        except AgentError as exc:
            self._close()
            reason = exc
        try:
            self._spawn(self.stdio_argv, JsonLines, cwd)
        except AgentError:
            self._close()
            raise
        self.transport = "stdio"
        self._emit(
            "notice",
            level="warning",
            text=f"Codex's shared server could not be reached ({reason}), so this session runs a "
            "server of its own. It works as usual, but restarting the board cuts off a reply in "
            "progress. The conversation is kept, and your next message resumes it.",
        )

    def _join_daemon(self, cwd: Path | None) -> None:
        """Connects to the account's daemon, starting it first when it is installed but down."""
        try:
            self._spawn(self.proxy_argv, WebSocket, cwd)
            return
        except AgentError:
            self._close()
            if not daemon_installed(self.home):
                raise
        start_daemon(self.daemon_argv)
        self._spawn(self.proxy_argv, WebSocket, cwd)

    def _spawn(self, argv: list[str], channel, cwd: Path | None) -> None:
        proc = start_child(argv, cwd)
        self._proc = proc
        self._conn = os.urandom(4).hex()
        self._stderr.clear()
        threading.Thread(target=drain, args=(proc, self._stderr), daemon=True).start()
        connection = channel(Pipe(proc))
        try:
            connection.handshake(time.monotonic() + HANDSHAKE_TIMEOUT)
        except (EOFError, OSError):
            raise AgentError(self._gone(proc, "it closed before the handshake")) from None
        self._channel = connection
        threading.Thread(target=self._read, args=(proc, connection), daemon=True).start()
        # `thread/backgroundTerminals/list` is refused without the experimental API.
        capabilities = {"experimentalApi": True}
        self._request("initialize", {"clientInfo": client_info(), "capabilities": capabilities})
        self._send({"method": "initialized"})

    def _held(self, conversation: str) -> dict:
        """Returns the session's meta, or an empty dict when it is not about `conversation`."""
        try:
            meta = load_meta(self.session)
        except AgentError:
            return {}
        return meta if meta.get("conversation") == conversation else {}

    def _recorded(self, meta: dict) -> dict[str, dict]:
        """Returns the running subagents `meta` records."""
        found = meta.get("subagents")
        return {
            child: held
            for child, held in (found if isinstance(found, dict) else {}).items()
            if isinstance(held, dict) and isinstance(held.get("item"), dict)
        }

    def _save(self, keep: bool = False) -> None:
        """Records what a reattach needs. The caller holds `_meta_lock`."""
        if self.transient or self.thread is None:
            return
        save_meta(
            self.session,
            {
                "agent": self.agent,
                "conversation": agents.CODEX_PREFIX + self.thread,
                "cwd": str(self.cwd) if self.cwd else None,
                "model": self.model,
                "effort": self.effort,
                "mode": self.mode,
                "env": self.env,
                "home": self.home,
                "opened_at": self.opened_at,
                "subagents": dict(self._running),
                **({"finished_subagents": sorted(self._finished)} if self._finished else {}),
                **({"folder": self.folder} if self.folder else {}),
                **({"model_picked": True} if self._picked else {}),
                **({"effort_picked": True} if self._effort_picked else {}),
            },
            keep=keep,
        )

    def _remember(self, child: str, turn: str | None, item: dict) -> None:
        kept = ("type", "id", "agentPath", "kind", "startedAtMs", "completedAtMs")
        started = {key: item[key] for key in kept if key in item}
        with self._meta_lock:
            self._running[child] = {"turn": turn, "item": started}
            self._idle_children.discard(child)
            self._commandless.discard(child)
            self._resave()

    def _forget(self, child: str | None) -> None:
        with self._meta_lock:
            self._idle_children.discard(child or "")
            tracked = self._running.pop(child or "", None) is not None
            if child:
                fresh = child not in self._finished
                self._finished[child] = object()
                if tracked or fresh:
                    self._resave()

    def _drop_finished(self, child: str, end: object | None) -> None:
        """Stops tracking an ended subagent that left no command running, unless it ended again
        since `end` was read."""
        with self._meta_lock:
            if end is not None and self._finished.get(child) is end:
                del self._finished[child]
                self._resave()

    def _ask(self, method: str, take, params: dict | None = None) -> None:
        """Sends a request without waiting for it. `take` gets its result on the reader thread."""

        def taken(reply: dict) -> None:
            result = reply.get("result")
            if isinstance(result, dict):
                take(result)

        rpc_id, _ = self._replies.open(taken)
        message = {"id": rpc_id, "method": method}
        if params is not None:
            message["params"] = params
        try:
            self._send(message)
        except AgentError:
            self._replies.drop(rpc_id)

    def _ask_limits(self) -> None:
        """Asks for the plan's limits without waiting, so they show before the first turn."""
        self._ask("account/rateLimits/read", lambda r: self._emit_limits(rate_limit_snapshot(r)))

    def _ask_skills(self) -> None:
        """Asks for the skills of the conversation's directory without waiting."""
        if self.cwd is not None:
            cwds = {"cwds": [str(self.cwd)]}
            self._ask("skills/list", lambda r: self._set_skills(skills_of(r)), cwds)

    def _emit_limits(self, snapshot: dict | None) -> None:
        limits = _limits(snapshot)
        if limits:
            self._emit("usage", limits=limits)

    def _gone(self, proc: subprocess.Popen, fallback: str) -> str:
        return last_words(proc, self._stderr, fallback)

    def _close(self) -> None:
        with self._task_publication:
            proc, self._proc, self._channel = self._proc, None, None
        self._fail_waiting("the connection to Codex was closed")
        self._drop_pending()
        # A new connection hears no more from the subagents of this one.
        self._children.clear()
        self._heard.clear()
        self._unopened.clear()
        self._child_states.clear()
        self._idle_children.clear()
        self._commandless.clear()
        if proc is not None:
            end_child(proc)

    def _fail_waiting(self, reason: str) -> None:
        self._replies.fail_all({"error": {"message": reason}})
        if side := self._side:
            side.done.put(reason)

    def _drop_pending(self) -> None:
        """Logs every unanswered request as resolved, since a closed connection cannot answer it."""
        pending, self._pending = self._pending, {}
        for key in pending:
            self._emit("approval.resolved", request=key, decision=None)

    def _send(self, message: dict, deadline: float | None = None) -> None:
        channel = self._channel
        if channel is None:
            raise AgentError("Codex is not connected")
        try:
            channel.send(json.dumps(message, separators=(",", ":")), deadline)
        except WriteCut as exc:
            reason = "Codex stopped reading in the middle of a message"
            self._lost(channel, reason)
            raise AgentError(reason) from exc
        except TimeoutError as exc:
            raise AgentError("Timed out writing to Codex") from exc
        except OSError as exc:
            raise AgentError("Codex's app-server is gone") from exc

    def _request(
        self, method: str, params: dict, on_result=None, *, deadline: float | None = None
    ) -> dict:
        """Sends a request and returns its result. `on_result` sees the reply first."""
        if deadline is not None and deadline <= time.monotonic():
            raise AgentError(f"Codex ran out of time for {method}")
        rpc_id, waiter = self._replies.open(on_result)
        try:
            self._send({"id": rpc_id, "method": method, "params": params}, deadline)
        except AgentError:
            self._replies.drop(rpc_id)
            raise
        timeout = self.timeout if deadline is None else max(0, deadline - time.monotonic())
        reply = self._replies.wait(rpc_id, waiter, timeout)
        if reply is None:
            raise AgentError(f"Codex did not answer {method} in time")
        if "error" in reply:
            error = reply["error"] if isinstance(reply["error"], dict) else {}
            unknown = error.get("code") == -32601 or UNKNOWN_REQUEST in str(error.get("message"))
            refusal = _MethodMissing if unknown else _Refused
            if "code" not in error:
                # Pullman's own answer to a lost connection, so Codex may have taken the request.
                refusal = AgentError
            raise refusal(f"Codex refused {method}: {error.get('message') or 'no reason given'}")
        result = reply.get("result")
        return result if isinstance(result, dict) else {}

    def _read(self, proc: subprocess.Popen, channel) -> None:
        failure = None
        while True:
            try:
                text = channel.recv()
            except ValueError as exc:
                failure = f"Invalid Codex frame: {exc}"
                break
            except TimeoutError:
                failure = "Codex stopped reading"
                break
            except (EOFError, OSError):
                text = None
            if text is None:
                break
            try:
                message = json.loads(text)
            except RecursionError:
                failure = "Codex sent a message nested too deeply"
                break
            except ValueError:
                continue
            if not isinstance(message, dict):
                continue
            try:
                self._on_message(message)
            except Exception as exc:  # noqa: BLE001 - one odd message must not end the session
                self._emit("notice", level="error", text=f"Pullman could not read Codex: {exc}")
        if channel is self._channel:
            self._lost(channel, failure or self._gone(proc, "Codex's app-server exited"))

    def _lost(self, channel, reason: str) -> None:
        """Ends the connection over `channel` once, whichever thread first finds it broken."""
        with self._task_publication:
            if channel is not self._channel:
                return
            proc, self._proc, self._channel = self._proc, None, None
            turn, self.turn = self.turn, None
        end_child_later(proc)
        self._fail_waiting(reason)
        self._drop_pending()
        if self.transport == "stdio" and turn:
            self._emit("turn.end", turn=turn, status="failed", error=reason, lost=True)
        # Before a conversation opens, the failed request reports the exit itself.
        if self.thread is not None:
            self._emit("notice", level="error", text=self._exit_notice(reason))
            self._settle("exited")

    def _exit_notice(self, reason: str) -> str:
        if self.transport != "proxy":
            return reason
        return (
            f"Lost the connection to Codex's shared server ({reason}). Codex restarts that server "
            "when it updates itself. Your next message resumes this conversation."
        )

    def _adopt_thread(self, reply: dict) -> None:
        result = reply.get("result")
        thread_id = ((result if isinstance(result, dict) else {}).get("thread") or {}).get("id")
        if thread_id:
            self.thread = thread_id

    def _thread(self) -> str:
        if not self.thread:
            raise AgentError("no conversation is open")
        return self.thread

    def _settings(self, thread: bool) -> dict:
        """Returns the model, effort and mode as a thread or a turn takes them."""
        settings: dict = {}
        slug = agents.codex_model(self.model)
        if slug:
            settings["model"] = slug
        if self.effort and not thread:
            settings["effort"] = self.effort
        if self.mode.get("approval_policy"):
            settings["approvalPolicy"] = self.mode["approval_policy"]
        sandbox = self.mode.get("sandbox")
        if sandbox and thread:
            settings["sandbox"] = sandbox
        elif sandbox:
            settings["sandboxPolicy"] = {"type": SANDBOXES[sandbox]}
        if thread:
            # A dotted key sets one value of Codex's config, leaving the rest of the table alone.
            settings["config"] = {
                "thread_unload_delay_secs": UNLOAD_DELAY,
                **({"model_reasoning_effort": self.effort} if self.effort else {}),
                **{f"shell_environment_policy.set.{k}": value for k, value in self.env.items()},
            }
        return settings

    # -- translation ----------------------------------------------------------

    def _on_message(self, message: dict) -> None:
        params = message.get("params") or {}
        if (side := self._side) and params.get("threadId") == side.thread:
            if "id" in message:
                error = {"code": -32601, "message": "A side question asks for nothing"}
                self._send({"id": message["id"], "error": error})
            else:
                side.hear(message["method"], params)
        elif "method" in message and "id" in message:
            self._on_request(message["id"], message["method"], params)
        elif "method" in message:
            self._on_notification(message["method"], params)
        elif "id" in message:
            self._replies.deliver(message["id"], message)

    def _on_request(self, rpc_id, method: str, params: dict) -> None:
        kind = APPROVALS.get(method)
        if kind is None:
            self._send(
                {
                    "id": rpc_id,
                    "error": {"code": -32601, "message": f"Pullman does not handle {method}"},
                }
            )
            self._emit("notice", level="warning", text=f"Codex asked for {method}, declined.")
            return
        child = self._children.get(params.get("threadId"))
        if child is None and params.get("threadId") not in (None, self.thread):
            return
        key = self._request_key(rpc_id)
        self._pending[key] = (rpc_id, method, params)
        fields = {
            "request": key,
            "kind": kind,
            "turn": child[1] if child else params.get("turnId"),
            "item": params.get("itemId"),
            "choices": _choices(method, params),
        }
        if child:
            self._open_call(child[0])
            fields["parent"] = child[0]
        if kind == "command":
            fields.update(title=params.get("command") or "", cwd=params.get("cwd"))
        elif kind == "file_change":
            fields.update(title="Apply file changes", grant_root=params.get("grantRoot"))
        elif kind == "permissions":
            fields.update(title="Grant permissions", permissions=params.get("permissions"))
        else:
            questions = [
                {
                    "id": q.get("id"),
                    "header": q.get("header"),
                    "question": q.get("question"),
                    "options": [question_option(o) for o in q.get("options") or ()],
                    "other": bool(q.get("isOther")),
                    "secret": bool(q.get("isSecret")),
                }
                for q in params.get("questions") or ()
            ]
            fields.update(title=(questions[0]["header"] if questions else ""), questions=questions)
        if params.get("reason"):
            fields["reason"] = params["reason"]
        self._emit("approval.request", **fields)

    def _request_key(self, rpc_id) -> str:
        """Returns the page's key for a Codex request. Codex numbers them anew per connection."""
        return f"{self._conn}-{rpc_id}"

    def _on_notification(self, method: str, params: dict) -> None:
        # Request keys are per connection, so a subagent's request resolves here too.
        if method == "serverRequest/resolved":
            key = self._request_key(params.get("requestId"))
            if self._pending.pop(key, None) is not None:
                self._emit("approval.resolved", request=key, decision=None)
            return
        self._commandless.discard(params.get("threadId"))
        if params.get("threadId") in self._children:
            self._on_child(params["threadId"], method, params)
            return
        if params.get("threadId") not in (None, self.thread):
            return
        turn = params.get("turnId")
        if method.startswith("item/"):
            self._heard_item(turn)
        if method == "thread/status/changed":
            self._settle(_state_of(params.get("status")))
        elif method == "turn/started":
            self.turn = (params.get("turn") or {}).get("id") or self.turn
            with self._begin_lock:
                self._started.add(self.turn)
                self._begun = self.turn
                asked = self._asked
                said = {"prompt": asked[1]} if asked and asked[0] == self.turn else {}
                self._emit("turn.start", turn=self.turn, **said)
        elif method == "turn/completed":
            done = params.get("turn") or {}
            self._begin(done.get("id"), done.get("startedAt"))
            self._ended.add(done.get("id"))
            if done.get("id") == self.turn:
                self.turn = None
            fields = {"turn": done.get("id"), "status": TURN_ENDS.get(done.get("status"), "failed")}
            if done.get("error"):
                fields["error"] = done["error"].get("message")
            self._tasks_due = True
            self._emit("turn.end", **fields)
        elif method == "item/started":
            self._item_started(turn, params.get("item") or {})
        elif method == "item/completed":
            self._item_done(turn, params.get("item") or {})
        elif method == "item/agentMessage/delta":
            self._emit("message.delta", turn=turn, item=params.get("itemId"), text=params["delta"])
        elif method in ("item/commandExecution/outputDelta", "item/fileChange/outputDelta"):
            self._emit("tool.output", turn=turn, item=params.get("itemId"), text=params["delta"])
        elif method == "thread/tokenUsage/updated":
            usage = params.get("tokenUsage") or {}
            self._emit(
                "usage",
                turn=turn,
                tokens=_tokens(usage.get("total")),
                last=_tokens(usage.get("last")),
                context_window=usage.get("modelContextWindow"),
            )
        elif method == "account/rateLimits/updated":
            self._emit_limits(params.get("rateLimits"))
        elif method == "skills/changed":
            self._ask_skills()
        elif method == "error":
            error = params.get("error") or {}
            self._retrying = bool(params.get("willRetry"))
            level = "warning" if self._retrying else "error"
            text = error.get("message") or "Codex reported an error"
            retry = {"retry": True} if self._retrying else {}
            self._emit("notice", level=level, text=text, **retry)
        elif method in ("warning", "configWarning", "deprecationNotice"):
            text = params.get("message") or params.get("summary") or ""
            self._emit("notice", level="warning", text=text)
        elif method == "thread/closed":
            self.turn = None
            self._settle("exited")

    def _on_child(self, thread: str, method: str, params: dict) -> None:
        """Shows a subagent's tool calls inside the agent call that started it.

        Its messages stay out of the conversation, and its last one becomes that call's output.
        """
        self._idle_children.discard(thread)
        parent, turn = self._children[thread]
        if method.startswith("item/"):
            self._open_call(parent)
        if method == "item/started":
            self._item_started(turn, params.get("item") or {}, parent)
        elif method == "item/completed":
            self._item_done(turn, params.get("item") or {}, parent=parent)
        elif method in ("item/commandExecution/outputDelta", "item/fileChange/outputDelta"):
            item = params.get("itemId")
            self._emit("tool.output", turn=turn, item=item, text=params["delta"], parent=parent)
        elif method == "thread/status/changed":
            self._child_states[thread] = _state_of(params.get("status"))
            self._settle()

    def _settle(self, main: str | None = None) -> None:
        """Sets the state to the main thread's, or to a subagent's that waits on a person."""
        with self._task_publication:
            if main != "exited" and (self._channel is None or self._main_state == "exited"):
                return
            if main is not None:
                self._main_state = main
            state = self._main_state
            if state == "working":
                state = next((s for s in WAITING if s in self._child_states.values()), state)
            if self._state == state:
                return
            self._state = state
            self._publish("state", state=state)
        self._deliver()

    def _adopt(self, turn: str | None, item: dict) -> list[str]:
        """Follows the subagent threads `item` starts, under its call. Returns the new ones.

        One that `item` messages and nothing here knows of counts as new, with `item` as its call.
        """
        known = {self.thread, *self._children}
        fresh = [c for c in (*_spawned(item), *_messaged(item)) if c not in known]
        for child in fresh:
            self._children[child] = (item.get("id"), turn)
            self._remember(child, turn, item)
        return fresh

    def _adopt_live(self, turn: str | None, item: dict, parent: str | None) -> None:
        """Follows the subagents of an item this connection hears of as it happens.

        Codex reports the thread of a subagent from an earlier connection only after a resume. The
        call that started it does not end twice, so once that has ended, `item` stands for it.
        """
        call, fresh = item.get("id"), self._adopt(turn, item)
        self._heard.update(_spawned(item))
        for child in _messaged(item):
            if child == self.thread:
                continue
            if self._take_over(child, turn, item):
                fresh.append(child)
            if child in fresh and item.get("type") == "subAgentActivity":
                extra = {"parent": parent} if parent else {}
                self._unopened[call] = {"turn": turn, "item": call, **_agent_call(item), **extra}
            if child not in self._heard:
                self._heard.add(child)
                resume = {"threadId": child, "excludeTurns": True}
                self._ask("thread/resume", lambda _: None, resume)

    def _take_over(self, child: str, turn: str | None, item: dict) -> bool:
        """Makes the message `item` the call of a subagent whose own call has ended.

        Returns whether it did.
        """
        if self._children[child][0] not in self._agents_ended - {item.get("id")}:
            return False
        self._children[child] = (item.get("id"), turn)
        self._remember(child, turn, item)
        return True

    def _open_call(self, call: str) -> None:
        """Logs the start of a call a message stands for. Not every message starts new work."""
        fields = self._unopened.pop(call, None)
        if fields:
            self._emit("tool.start", **fields)

    def _item_started(self, turn: str | None, item: dict, parent: str | None = None) -> None:
        if self._retrying and not parent:
            self._retrying = False
            self._emit("retry.over", turn=turn)
        self._adopt_live(turn, item, parent)
        tool = _tool(item)
        if tool:
            extra = {"parent": parent} if parent else {}
            self._emit("tool.start", turn=turn, item=item.get("id"), **tool, **extra)

    def _agent_done(self, item: dict, extra: dict) -> None:
        """Ends an agent call once its subagent finished, with the subagent's last message.

        The call's own item ends as soon as the subagent is spawned, so that end is skipped.
        """
        if item.get("kind") == "started":
            return
        child = self._children.get(item.get("agentThreadId"))
        if item.get("kind") not in AGENT_ENDS or child is None:
            return
        self._forget(item.get("agentThreadId"))
        call = child[0]
        if call in self._agents_ended:
            return
        self._open_call(call)
        self._agents_ended.add(call)
        fields = {"status": "completed" if item["kind"] == "completed" else "failed"}
        answer = self._answers.pop(call, None)
        if answer:
            fields["output"] = answer
        self._emit("tool.end", turn=child[1], item=call, **_agent_call(item), **fields, **extra)

    def _item_done(
        self,
        turn: str | None,
        item: dict,
        backfill: bool = False,
        parent: str | None = None,
        at: float | None = None,
    ) -> None:
        kind, extra = item.get("type"), {"backfill": True} if backfill else {}
        if parent:
            extra["parent"] = parent
        if at is not None:
            extra["at"] = at
        # `_collect` has adopted what a missed item set to work.
        if not backfill:
            self._adopt_live(turn, item, parent)
        if kind == "subAgentActivity":
            self._agent_done(item, extra)
        elif kind == "agentMessage" and parent:
            self._answers[parent] = item.get("text") or ""
        elif kind == "userMessage" and parent:
            return
        elif kind in ("agentMessage", "userMessage"):
            assistant = kind == "agentMessage"
            text = (item.get("text") or "") if assistant else _text_of(item.get("content"))
            fields = {"role": "assistant" if assistant else "user", "text": text}
            if assistant and item.get("phase"):
                fields["phase"] = item["phase"]
            self._emit("message", turn=turn, item=item.get("id"), **fields, **extra)
        elif kind == "contextCompaction" and not backfill:
            self._emit("notice", level="info", text="Codex compacted the conversation.")
        elif tool := _tool(item):
            # Web searches and image views carry no status. An unknown status is not success.
            status = item.get("status")
            fields = {"status": TOOL_ENDS.get(status, "failed") if status else "completed", **tool}
            if kind == "commandExecution":
                fields.update(exit_code=item.get("exitCode"), output=item.get("aggregatedOutput"))
            # A collab call that waited on subagents carries what each said last.
            states = (item.get("agentsStates") or {}) if kind == "collabAgentToolCall" else {}
            said = [state.get("message") for state in states.values() if state.get("message")]
            if said:
                fields["output"] = "\n\n".join(said)
            # No `subAgentActivity` reports the end of a collab subagent, so its state here does.
            alive = [c for c, state in states.items() if state.get("status") in AGENT_ALIVE]
            for child in states:
                if child not in alive:
                    self._forget(child)
            if alive and item.get("tool") == "spawnAgent" and fields["status"] == "completed":
                fields["background"] = True
            self._emit("tool.end", turn=turn, item=item.get("id"), **fields, **extra)
        # After the states above, which can still be those from before the message.
        for child in _messaged(item):
            if child in self._children:
                call, spawned_in = self._children[child]
                held = self._running.get(child, {}).get("item", {})
                # `_follow` has to tell the call that started a subagent from a later message.
                if held.get("id") != call:
                    held = item if item.get("id") == call else {**item, "id": call, "kind": None}
                self._remember(child, spawned_in, held)

    def _known_turns(self) -> tuple[set[str | None], set[str | None]]:
        """Returns the ids of the turns whose start must not be logged again, and of the ended ones.

        A `turn.start` after its own `turn.end` would read as a turn that still runs. A turn left
        open by a `starting` or `exited` reads as interrupted, so one that still runs needs a new
        start.
        """
        started, ended = set(), set()
        for event in self.log.read():
            kind = event.get("type")
            if kind == "turn.start":
                started.add(event.get("turn"))
            elif kind == "turn.end":
                ended.add(event.get("turn"))
            elif kind == "state" and event.get("state") in ("starting", "exited"):
                started.clear()
        return started | ended, ended

    def _begin(self, turn: str | None, at: float | None = None) -> None:
        """Logs the start of a turn that began while nobody here listened, once."""
        if not turn:
            return
        with self._begin_lock:
            # A late event of an ended turn must not hide the turn that runs now.
            if turn not in self._ended:
                self._begun = turn
            if turn not in self._started:
                self._started.add(turn)
                when = {} if at is None else {"at": at}
                self._emit("turn.start", turn=turn, **when, backfill=True)

    def _heard_item(self, turn: str | None) -> None:
        """Logs the start of the turn of a live item if needed, and adopts that turn if it runs.

        `_backfill` misses the running turn when Codex cannot list the history.
        """
        self._begin(turn)
        if self.turn is None and self._main_state in BUSY_STATES and turn not in self._ended:
            self.turn = turn

    def _begin_missed(self, turn: dict, before: str | None) -> str | None:
        """Logs the start of a turn read from history, and returns the turn begun last.

        Skipped while `_begun` is neither `before`, the missed turn begun last, nor `turn` itself.
        `_begun` was then heard live and is newer than `turn`. An older start logged after it would
        read as the latest turn. The turns after `_begun` in the history still get their start.
        """
        with self._begin_lock:
            if self._begun not in (before, turn.get("id")):
                # A late event of the skipped turn must not log its start after its end.
                self._started.add(turn.get("id"))
                return before
            self._begin(turn.get("id"), turn.get("startedAt"))
            return self._begun

    def _logged(self) -> tuple[set, set]:
        """Returns the ids of the turns the log saw end and of the items it holds finished.

        A turn that only ended here because the connection broke is left out, since Codex may
        have finished it.
        """
        events = self.log.read()
        ended = {e.get("turn") for e in events if e.get("type") == "turn.end" and not e.get("lost")}
        logged = {e.get("item") for e in events if e.get("type") in ("message", "tool.end")}
        return ended, logged

    def _open_steps(self) -> dict[str, dict]:
        """Returns the `tool.start` fields of each subagent step the log never saw end."""
        events = self.log.read()
        ended = {e.get("item") for e in events if e.get("type") == "tool.end"}
        dropped = ("seq", "at", "session", "type", "backfill")
        return {
            e["item"]: {k: v for k, v in e.items() if k not in dropped}
            for e in events
            if e.get("type") == "tool.start" and e.get("parent") and e.get("item") not in ended
        }

    def _restore_pending(self) -> None:
        """Restores the last task list and resolves requests left open since the last exit.

        Their keys belong to a closed connection. Codex asks again for what it still waits on.
        """
        left: dict[str, None] = {}
        for event in self.log.read():
            if event.get("type") == "tasks":
                if event.get("reset"):
                    self._known_tasks.clear()
                self._tasks = event["tasks"]
                self._remember_tasks(t["item"] for t in self._tasks if t.get("item"))
            elif event.get("type") == "approval.request":
                left[event["request"]] = None
            elif event.get("type") == "approval.resolved":
                left.pop(event["request"], None)
            elif event.get("type") == "state" and event.get("state") == "exited":
                left.clear()
                self._tasks = []
                self._known_tasks.clear()
        for key in left:
            self._emit("approval.resolved", request=key, decision=None)

    def _shown(self) -> set:
        """Returns the ids of the tool calls started since the last `exited` in the log.

        An `exited` ends every running call on the page, so one from before it that still runs
        has to be started again.
        """
        shown: set = set()
        for event in self.log.read():
            if event.get("type") == "tool.start":
                shown.add(event.get("item"))
            elif event.get("type") == "state" and event.get("state") == "exited":
                shown.clear()
        return shown

    def _end_left_open(self) -> None:
        """Ends as failed the steps in `_left_open` that no history read since shows finished."""
        _, logged = self._logged()
        left, self._left_open = self._left_open, {}
        for item, step in left.items():
            if item not in logged:
                self._emit("tool.end", **{**step, "status": "failed"}, backfill=True)

    def _keep_open(self, call: str) -> None:
        """Leaves the steps under `call` open, since its subagent may still be on them."""
        for item in [i for i, step in self._left_open.items() if step["parent"] == call]:
            del self._left_open[item]

    def _backfill(self) -> None:
        """Logs the starts, finished messages, tool calls and ends of turns the log does not hold.

        Those happened while nobody here listened, such as in Codex's own terminal. Turns are
        read newest first and the reading stops at the first turn the log saw end.
        """
        ended, _ = self._logged()
        missed: list[dict] = []
        try:
            for turn in self._turns(self.thread, known=ended):
                missed.append(turn)
        except AgentError as exc:
            self._emit("notice", level="warning", text=f"The earlier history is missing: {exc}")
        # The reader logs in order, so what Codex sent live before the last page is in the log now.
        ended, logged = self._logged()
        lost = {e.get("turn") for e in self.log.read() if e.get("type") == "turn.end"} - ended
        shown = self._shown()
        # An agent call whose end is logged is never ended again.
        self._agents_ended |= logged
        adopted: dict[str, dict] = {}
        activities = _activities(missed)
        messages = _next_messages(activities)
        earlier = self._adopt_recorded(activities, adopted)
        # The latest turn of each subagent that finished, and the last end the history lists of it.
        read: dict[str, dict | None] = {}
        ends: dict[str, dict] = {}
        begun = None
        for turn in reversed(missed):
            begun = self._begin_missed(turn, begun)
            for item in [i for i in turn.get("items") or () if i.get("id") not in earlier]:
                finished, only_open = None, False
                kind = item.get("kind") if item.get("type") == "subAgentActivity" else None
                child = item.get("agentThreadId")
                # The subagents of an item logged before are followed again too.
                if kind in AGENT_ENDS and self._outlived(child, item, activities, read):
                    continue
                self._collect(turn.get("id"), item, adopted, activities)
                if kind in AGENT_ENDS:
                    self._forget(child)
                    if child in self._children:
                        ends[child] = item
                        message = messages.get(item.get("id"))
                        finished, only_open = self._read_end(child, message, read)
                # An unfinished item ends live, through `item/completed`.
                if item.get("id") not in logged and item.get("status") != "inProgress":
                    # An item Codex does not date keeps the start of its turn.
                    done = item.get("completedAtMs")
                    at = done / 1000 if is_number(done) else turn.get("startedAt")
                    self._item_done(turn.get("id"), item, backfill=True, at=at)
                elif (
                    turn.get("status") == item.get("status") == "inProgress"
                    and item.get("id") not in logged | shown
                ):
                    tool = _tool(item)
                    if tool:
                        ids = {"turn": turn.get("id"), "item": item.get("id")}
                        self._emit("tool.start", **ids, **tool, backfill=True)
                if finished:
                    adopted.update(self._log_steps(child, finished, only_open))
            # Only a completed turn corrects one the log ended with its broken connection, since
            # Codex reports any other as interrupted, without the reason.
            corrects = turn.get("id") not in lost or turn.get("status") == "completed"
            if turn.get("status") in TURN_ENDS and turn.get("id") not in ended and corrects:
                fields = {"turn": turn.get("id"), "status": TURN_ENDS[turn["status"]]}
                if turn.get("completedAt") is not None:
                    fields["at"] = turn["completedAt"]
                if turn.get("error"):
                    fields["error"] = turn["error"].get("message")
                self._ended.add(turn.get("id"))
                self._emit("turn.end", **fields, backfill=True)
            # A turn that ended live during the round trip has already left the state idle.
            if turn.get("status") == "inProgress" and self._state not in ("idle", "exited"):
                self.turn = turn.get("id")
        # Only now, since every completion among the missed turns drops its subagent.
        self._keep_running(ends, read, adopted)
        while adopted:
            # A parent goes before its own subagents, since its history can end their calls. An item
            # without a path counts as one of the main thread.
            paths = {c: str(i.get("agentPath") or "/root/name") for c, i in adopted.items()}
            child = min(adopted, key=lambda c: paths[c].count("/"))
            adopted.update(self._follow(child, adopted.pop(child)))
        self._unplaced.clear()
        self._end_left_open()

    def _keep_running(
        self, ends: dict[str, dict], read: dict[str, dict | None], found: dict[str, dict]
    ) -> None:
        """Adds to `found` each subagent of `ends` that runs again though no message tells of it.

        `ends` holds the last end the history lists of each, and `read` its latest turn. It keeps
        the call that ended.
        """
        for child, item in ends.items():
            if child not in found and (read.get(child) or {}).get("status") == "inProgress":
                call, turn = self._children[child]
                found[child] = {**item, "id": call}
                self._remember(child, turn, found[child])

    def _collect(
        self,
        turn: str | None,
        item: dict,
        found: dict[str, dict],
        activities: list[dict],
        parent: str | None = None,
    ) -> None:
        """Adds the subagents a missed `item` set to work to `found`, for `_follow`, and drops one
        whose end it is.

        `activities` are those of the history `item` is from. `parent` is the call it is a step of.
        """
        held = {**item, "parent": parent} if parent else item
        again = item.get("type") == "subAgentActivity" and item.get("kind") == "interacted"
        if again and not self._follows_end(item, activities):
            self._unplaced.setdefault(item.get("agentThreadId"), []).append((turn, held))
            return
        for fresh in self._adopt(turn, item):
            found[fresh] = held
        if item.get("type") != "subAgentActivity":
            return
        child, kind = item.get("agentThreadId"), item.get("kind")
        if kind == "interacted" and child in self._children and self._take_over(child, turn, item):
            found[child] = held
        elif kind in AGENT_ENDS:
            found.pop(child, None)

    def _follows_end(self, message: dict, activities: list[dict]) -> bool:
        """Whether a `message` read from history was sent after its subagent's last call ended.

        A message sent before that end belongs to that call. When the dates do not tell, only a
        message listed after the call with no end between them counts as sent before.
        """
        child, message_id = message.get("agentThreadId"), message.get("id")
        call, _ = self._children.get(child, (None, None))
        if call and (call == message_id or call not in self._agents_ended):
            return False
        own = [a for a in activities if a.get("agentThreadId") == child]
        ids = [a.get("id") for a in own]
        listed = call in ids and message_id in ids
        if listed:
            between = own[ids.index(call) : ids.index(message_id)]
            if any(a.get("kind") in AGENT_ENDS for a in between):
                return True
        # No event names the subagent's thread, so the calls of an unknown one go by its title.
        title, sent = _agent_call(message)["title"], _item_ms(message)
        ends = [
            e["at"]
            for e in self.log.read()
            if e.get("type") == "tool.end"
            and e.get("kind") == "agent"
            and (e.get("item") == call if call else e.get("title") == title)
            and e.get("item") != message_id
        ]
        if sent is None or not ends:
            return not listed
        return sent / 1000 > max(ends)

    def _unplaced_after(self, child: str, end: dict) -> tuple[str | None, dict] | None:
        """Returns the first message in `_unplaced` sent to `child` after `end`, with its turn."""
        ended = _item_ms(end)
        later = [
            (sent, turn, item)
            for turn, item in self._unplaced.get(child, ())
            if ended is not None and (sent := _item_ms(item)) is not None and sent > ended
        ]
        return min(later, key=lambda m: m[0])[1:] if later else None

    def _outlived(
        self, child: str, end: dict, activities: list[dict], read: dict[str, dict | None]
    ) -> bool:
        """Whether `end` is from before the message the call of `child` stands for.

        Asked only when neither the order of the `activities` nor the dates tell. The latest turn
        of the subagent does, when it still runs or ended before the message. `read` is as in
        `_read_end`.
        """
        call, _ = self._children.get(child, (None, None))
        held = self._running.get(child, {}).get("item", {})
        if call is None or held.get("id") != call or held.get("kind") != "interacted":
            return False
        if call in [a.get("id") for a in activities] or None not in (_item_ms(held), _item_ms(end)):
            return False
        if child not in read:
            read[child] = self._unheard_turn(child)
        latest = read[child]
        return (latest or {}).get("status") == "inProgress" or _sent_after(held, latest)

    def _adopt_recorded(self, activities: list[dict], adopted: dict[str, dict]) -> set[str | None]:
        """Follows the subagents of the meta's record under their calls, and adds them to `adopted`.

        They are known before the missed turns, so a completion among those ends its call. Returns
        the ids of the `activities` from before the message a call stands for. They tell of an
        earlier call of that subagent, and one heard live is newer than every missed turn.
        """
        earlier: set[str | None] = set()
        with self._meta_lock:
            recorded = dict(self._running)
        for child, held in recorded.items():
            item, live = held["item"], child in self._children
            if not live:
                self._children[child] = (item.get("id"), held.get("turn"))
                adopted[child] = item
            if item.get("kind") == "interacted":
                earlier |= _listed_before(activities, child, item, live)
        return earlier

    def _read_end(
        self, child: str, message: dict | None, read: dict[str, dict | None]
    ) -> tuple[dict | None, bool]:
        """Returns the turn that holds the steps of a subagent whose end the history lists, and
        whether only the steps the log holds open are those of its call.

        Its answer is kept too. `message` is the next one sent to it after that end. The latest
        turn can be the work of that message, and then holds no answer to this call. `read` holds
        the turns read before, since a subagent messaged again can finish more than once.
        """
        if child not in read:
            read[child] = self._unheard_turn(child)
        latest = read[child]
        if message and not _sent_after(message, latest):
            return latest, True
        self._fill_answer(child, latest)
        return (None if (latest or {}).get("status") == "inProgress" else latest), False

    def _unheard_turn(self, child: str) -> dict | None:
        """Returns the latest turn of a subagent that finished unheard, or None if unreadable."""
        try:
            return self._latest_turn(child)
        except AgentError:
            return None

    def _fill_answer(self, child: str, latest: dict | None) -> None:
        """Keeps the last message of a subagent's `latest` turn for its call's `output`.

        Not when that call has already ended or the turn still runs, since the message is no
        answer then.
        """
        call, _ = self._children[child]
        said = _last_words(latest) if (latest or {}).get("status") != "inProgress" else None
        if said and call not in self._answers and call not in self._agents_ended:
            self._answers[call] = said

    def _log_steps(
        self, child: str, latest: dict | None, only_open: bool = False
    ) -> dict[str, dict]:
        """Logs the steps of a subagent that finished unheard, inside its call. Returns the
        subagents of its own to follow, each with the item that set it to work.

        They are those of its `latest` turn, and of the turns before it back to the oldest step
        the log holds open. With `only_open` they are just the ones the log holds open. The call
        has to be in the log first, or its steps would show outside it.
        """
        call, turn = self._children[child]
        latest = latest or {}
        items = latest.get("items") or ()
        left = {i for i, step in self._left_open.items() if step["parent"] == call}
        missing = left - {item.get("id") for item in items}
        if latest.get("status") == "inProgress":
            shown = self._shown()
            for item in items:
                if item.get("status") == "inProgress":
                    step = self._left_open.pop(item.get("id"), None)
                    if step and item.get("id") not in shown:
                        self._emit("tool.start", **step, backfill=True)
        turns = (self._turns_back_to(child, missing) if missing else []) or [latest]
        _, logged = self._logged()
        # `_agents_ended` also holds each message that gave no work, which the log has no call for.
        skipped = logged | self._agents_ended
        activities = _activities(turns)
        messages = _next_messages(activities)
        with self._meta_lock:
            recorded = {child: held["item"] for child, held in self._running.items()}
        for inner, (own, _) in list(self._children.items()):
            item = recorded.get(inner, {})
            known = item if item.get("id") == own else {"id": own}
            skipped |= _listed_before(activities, inner, known)
        found: dict[str, dict] = {}
        read: dict[str, dict | None] = {}
        ends: dict[str, dict] = {}
        for done in [i for t in reversed(turns) for i in t.get("items") or ()]:
            if only_open and done.get("id") not in left:
                continue
            if done.get("id") not in skipped and done.get("status") != "inProgress":
                finished, only_left, unplaced = None, False, None
                inner = done.get("agentThreadId")
                ends_agent = done.get("type") == "subAgentActivity" and done["kind"] in AGENT_ENDS
                if ends_agent and self._outlived(inner, done, activities, read):
                    continue
                self._collect(turn, done, found, activities, parent=call)
                if ends_agent:
                    # The call of a nested subagent ends with its answer, so that is read first.
                    nested = self._children.get(inner)
                    if nested and nested[0] not in self._agents_ended:
                        message = messages.get(done.get("id"))
                        if not message and (unplaced := self._unplaced_after(inner, done)):
                            message = unplaced[1]
                        finished, only_left = self._read_end(inner, message, read)
                        ends[inner] = done
                ended = done.get("completedAtMs")
                at = ended / 1000 if is_number(ended) else None
                self._item_done(turn, done, backfill=True, parent=call, at=at)
                if finished:
                    found.update(self._log_steps(inner, finished, only_left))
                if unplaced and self._take_over(inner, *unplaced):
                    found[inner] = unplaced[1]
        self._keep_running(ends, read, found)
        return found

    def _turns_back_to(self, child: str, steps: set[str]) -> list[dict]:
        """Returns a subagent's turns, newest first, down to the one that holds the last of `steps`.

        Returns what was read so far when Codex stops answering.
        """
        found: list[dict] = []
        with contextlib.suppress(AgentError):
            for turn in self._turns(child):
                found.append(turn)
                steps = steps - {item.get("id") for item in turn.get("items") or ()}
                if not steps:
                    break
        return found

    def _latest_turn(self, thread: str, items: bool = True) -> dict | None:
        """Returns the newest turn of `thread`, without its `items` unless asked for."""
        if items:
            return next(self._turns(thread, limit=1), None)
        params = {"threadId": thread, "sortDirection": "desc", "limit": 1, "itemsView": "notLoaded"}
        return next(iter(self._request("thread/turns/list", params).get("data") or ()), None)

    def _turns(
        self, thread: str, known: Container[str] = (), limit: int = BACKFILL_PAGE
    ) -> Iterator[dict]:
        """Yields the turns of `thread` with their items, newest first, up to one in `known`.

        Reads at most `BACKFILL_PAGES` pages of `limit` turns.
        """
        try:
            yield from self._read_turns(thread, known, limit, "notLoaded")
        except _MethodMissing:
            # Codex lists the items of an older conversation only inside its turns.
            yield from self._read_turns(thread, known, limit, "full")

    def _read_turns(
        self, thread: str, known: Container[str], limit: int, view: str
    ) -> Iterator[dict]:
        params = {"threadId": thread, "sortDirection": "desc", "limit": limit, "itemsView": view}
        for _ in range(BACKFILL_PAGES):
            page = self._request("thread/turns/list", params)
            for turn in page.get("data") or ():
                if turn.get("id") in known:
                    return
                yield turn if view == "full" else {**turn, "items": self._items(thread, turn["id"])}
            if not page.get("nextCursor"):
                return
            params = {**params, "cursor": page["nextCursor"]}

    def _items(self, thread: str, turn: str) -> list[dict]:
        """Returns the items of `turn`, oldest first, with references in place of its images."""
        params = {"threadId": thread, "turnId": turn, "sortDirection": "asc"}
        params.update(limit=ITEM_PAGE, deferImages=True)
        items: list[dict] = []
        while True:
            page = self._request("thread/items/list", params)
            items += [entry["item"] for entry in page.get("data") or ()]
            if not page.get("nextCursor"):
                return items
            params = {**params, "cursor": page["nextCursor"]}

    def _follow(self, child: str, item: dict) -> dict[str, dict]:
        """Follows a subagent that started before this connection, which hears nothing of it.

        A running one is resumed, so its events reach this connection, and what it finished
        unheard is logged under its call. A `subAgentActivity` call whose subagent is done ends
        with its last message, since no completion will arrive. A message that gave its subagent
        no work gets no call. Returns the subagents of its own to follow, as `_log_steps` does.
        """
        call, turn = self._children[child]
        parent = item.get("parent")
        opened = item.get("type") == "subAgentActivity" and call not in self._agents_ended
        if opened:
            # The call of a subagent that another one started is a step too. It ends with its own
            # subagent, not with the one that started it.
            parent = self._left_open.pop(call, {}).get("parent") or parent
        extra = {"parent": parent} if parent else {}
        try:
            latest = self._latest_turn(child)
            if (latest or {}).get("status") != "inProgress":
                self._forget(child)
                if opened and _sent_after(item, latest) and call not in self._shown():
                    # A later message then stands for a call of its own.
                    self._agents_ended.add(call)
                    return {}
                if opened:
                    self._agents_ended.add(call)
                    answer = self._answers.pop(call, None) or _last_words(latest)
                    fields = {"status": "completed", **_agent_call(item), "backfill": True, **extra}
                    if answer:
                        fields["output"] = answer
                    self._emit("tool.end", turn=turn, item=call, **fields)
                return self._log_steps(child, latest)
            if opened and call not in self._shown():
                started = {**_agent_call(item), "backfill": True, **extra}
                self._emit("tool.start", turn=turn, item=call, **started)
            self._request("thread/resume", {"threadId": child, "excludeTurns": True})
            self._heard.add(child)
            latest = self._latest_turn(child)
        except AgentError as exc:
            self._emit("notice", level="warning", text=f"A subagent cannot be followed: {exc}")
            if any(word in str(exc) for word in THREAD_GONE):
                self._forget(child)
                if opened and call not in self._agents_ended:
                    self._agents_ended.add(call)
                    fields = {"status": "failed", **_agent_call(item), "backfill": True, **extra}
                    self._emit("tool.end", turn=turn, item=call, **fields)
            else:
                self._keep_open(call)
            return {}
        return self._log_steps(child, latest)
