"""Drive one Google Antigravity conversation over ACP v1 on standard input and output.

The caller supplies the account's command and environment. A session is only ready for
its first prompt after Google confirms the requested model. On resume, the board already
has the conversation log, so use session/resume without a history replay.
"""

from __future__ import annotations

import contextlib
import itertools
import json
import re
import threading
import time
import uuid
from collections import deque
from pathlib import Path

from . import accounts, agents
from .agent_driver import (
    AgentError,
    Emitter,
    EventLog,
    JsonLines,
    Listener,
    Pipe,
    WrongTurn,
    board_env_pairs,
    checked_session,
    drain,
    end_child,
    end_child_later,
    last_words,
    load_meta,
    log_path,
    log_starting,
    save_meta,
    settle_exited,
    start_child,
)
from .providers import UnreadableState

MODEL = agents.NEON
NEON = re.compile(r"gemini[ -](?:4[ -])?neon", re.IGNORECASE)
SESSION_ID = re.compile(r"[a-zA-Z0-9_-]{1,128}")
ONCE = {"allow_once": "accept", "reject_once": "decline"}
SIGN_IN = "Please sign in to Antigravity and try again."
DISCONNECTED = "Antigravity disconnected"
STOPPED = {
    "refusal": "Antigravity declined to answer this prompt.",
    "max_tokens": "Antigravity reached its token limit.",
    "max_turn_requests": "Antigravity reached its limit of model requests in one turn.",
}


class Disconnected(AgentError):
    """`agy` closed its side of the pipe."""


class ConversationMissing(AgentError):
    """Antigravity answered that it no longer has the conversation to resume."""


def conversation_missing(session: str, conversation: str) -> bool:
    """Whether Antigravity no longer had `conversation` when `session` last tried to resume it."""
    with contextlib.suppress(AgentError):
        return load_meta(session).get("missing") == conversation
    return False


def prompt_outcome(reply: dict) -> tuple[str, str | None]:
    """Returns the status and error for `turn.end`. Google's own error text stays out of it."""
    error = reply.get("error")
    if error:
        if error.get("code") == -32000:
            return "failed", SIGN_IN
        return "failed", "Antigravity refused the prompt. Check your CLI and account."
    reason = (reply.get("result") or {}).get("stopReason")
    if reason == "end_turn":
        return "completed", None
    if reason == "cancelled":
        return "interrupted", None
    return "failed", STOPPED.get(reason, "Antigravity stopped for an unknown reason.")


def neon_option(result: dict) -> tuple[dict, str]:
    """Find Google's own model value, including in grouped ACP select options."""
    for field in result.get("configOptions") or []:
        if field.get("id") != "model":
            continue
        for group in field.get("options", []):
            for entry in group.get("options", [group]):
                value = entry.get("value")
                if isinstance(value, str) and value and NEON.fullmatch(entry.get("name", "")):
                    return field, value
    raise AgentError("Gemini Neon is unavailable. Check the models listed by agy models.")


# How long `stop` waits for a command under way before it ends the process without cancelling.
LOCK_WAIT = 1.0


class AntigravityDriver(Emitter):
    agent = agents.ANTIGRAVITY

    def __init__(
        self,
        session: str,
        *,
        argv: list[str] | None = None,
        env: dict[str, str] | None = None,
        instructions: str | None = None,
        folder: Path | str | None = None,
        listener: Listener | None = None,
        timeout: float = 30,
    ):
        self.session = checked_session(session)
        self.listener = listener
        self._instructions = instructions
        # A folder outside the checkout that the agent may work in as well.
        self._folder = str(folder) if folder else None
        self.argv = argv if argv is not None else ["agy", "acp"]
        self.env, self.timeout = env, timeout
        self.log = EventLog(log_path(self.session))
        self._state = "starting"
        self._lock = threading.RLock()
        self._ids = itertools.count(1)
        self._proc = None
        self._lines = None
        self._stderr = deque(maxlen=20)
        self._reader = None
        self._cwd = ""
        self._sid = ""
        self._confirmed = False
        self._turn = ""
        self._item = ""
        self._prompt = None
        self._pending: dict[str, tuple[int | str, dict]] = {}
        self._tools: dict[str, dict] = {}
        self._parts: list[str] = []
        self._cancelling = False

    @classmethod
    def reattach(cls, session: str, **kwargs) -> AntigravityDriver:
        """Never replay a prompt or carry live permission requests across a restart."""
        meta = load_meta(session)
        if meta.get("agent") != cls.agent or not meta.get("conversation") or not meta.get("cwd"):
            raise AgentError("No saved Antigravity session")
        kwargs.setdefault("folder", meta.get("folder"))
        settle_exited(session)
        log_starting(session)
        driver = cls(session, **kwargs)
        driver.open(Path(meta["cwd"]), meta["conversation"], meta.get("model"))
        return driver

    def _write(self, **fields) -> None:
        try:
            self._lines.send(json.dumps({"jsonrpc": "2.0", **fields}))
        except (OSError, ValueError) as exc:
            if isinstance(exc, TimeoutError):
                # The reader then sees the exit and ends the turn.
                end_child_later(self._proc)
            raise Disconnected(DISCONNECTED) from exc

    def _read(self, deadline=None) -> dict:
        line = self._lines.recv(deadline)
        if line is None:
            raise Disconnected(DISCONNECTED)
        try:
            msg = json.loads(line)
        except RecursionError:
            raise AgentError("Antigravity sent a reply nested too deeply") from None
        if not isinstance(msg, dict) or msg.get("jsonrpc") != "2.0":
            raise AgentError("Invalid Antigravity reply")
        return msg

    def _setup(self, method: str, **params) -> dict:
        key = next(self._ids)
        self._write(id=key, method=method, params=params)
        deadline = time.monotonic() + self.timeout
        while True:
            msg = self._read(deadline)
            if "method" in msg:
                self._incoming(msg)
                continue
            if msg.get("id") != key:
                raise AgentError("Unexpected Antigravity reply")
            code = (msg.get("error") or {}).get("code")
            if code == -32000:
                raise AgentError(SIGN_IN)
            if code == -32002 and method == "session/resume":
                raise ConversationMissing("Antigravity no longer has this conversation")
            if not isinstance(msg.get("result"), dict):
                raise AgentError(f"Antigravity refused {method}. Check your CLI and account.")
            return msg["result"]

    def _start(self, cwd: Path, conversation: str | None) -> str:
        try:
            info = self._setup(
                "initialize",
                protocolVersion=1,
                clientCapabilities={},
                clientInfo={"name": "pullman", "version": "1"},
            )
        except Disconnected as exc:
            # Later exits stay generic, because stderr can then hold account or prompt details.
            raise AgentError(last_words(self._proc, self._stderr, DISCONNECTED)) from exc
        if info.get("protocolVersion") != 1:
            raise AgentError("Antigravity requires a different ACP version")
        args = {"cwd": str(cwd), "mcpServers": []}
        caps = (info.get("agentCapabilities") or {}).get("sessionCapabilities") or {}
        # ACP allows this field only when the agent advertises it.
        if self._folder and caps.get("additionalDirectories") is not None:
            args["additionalDirectories"] = [self._folder]
        if conversation:
            if "resume" not in caps:
                raise AgentError("Antigravity cannot resume this conversation")
            sid = conversation[len(agents.ANTIGRAVITY_PREFIX) :]
            result = self._setup("session/resume", sessionId=sid, **args)
            if result.get("sessionId", sid) != sid:
                raise AgentError("Antigravity resumed a different conversation")
        else:
            result = self._setup("session/new", **args)
            sid = result.get("sessionId")
            if not isinstance(sid, str) or not SESSION_ID.fullmatch(sid):
                raise AgentError("Invalid Antigravity conversation id")
        self._sid = sid
        field, value = neon_option(result)
        if field.get("currentValue") != value:
            changed = self._setup(
                "session/set_config_option", sessionId=sid, configId="model", value=value
            )
            field, value = neon_option(changed)
            if field.get("currentValue") != value:
                raise AgentError("Antigravity did not confirm Gemini Neon")
        self._confirmed = True
        return agents.ANTIGRAVITY_PREFIX + sid

    def open(self, cwd: Path, conversation=None, model=None, mode=None, effort=None) -> str:
        if model not in (None, MODEL) or mode or effort:
            raise AgentError("Choose Gemini Neon with Antigravity's own effort and permissions")
        if conversation and not (
            conversation.startswith(agents.ANTIGRAVITY_PREFIX)
            and SESSION_ID.fullmatch(conversation[len(agents.ANTIGRAVITY_PREFIX) :])
        ):
            raise AgentError("Invalid Antigravity conversation id")
        if self._proc or not cwd.is_dir():
            raise AgentError("Antigravity needs a new driver and an existing checkout")
        if self.env is None:
            try:
                account = accounts.current(self.agent)
                self.env = accounts.google_env(account)
            except (accounts.ProviderError, UnreadableState) as exc:
                raise AgentError(f"No Google account ready for Antigravity. {exc}") from exc
            self.env.update(board_env_pairs(self.session))
        self._cwd = str(cwd.resolve())
        self._proc = start_child(self.argv, cwd, self.env)
        threading.Thread(target=drain, args=(self._proc, self._stderr), daemon=True).start()
        self._lines = JsonLines(Pipe(self._proc))
        try:
            cid = self._start(cwd.resolve(), conversation)
            if not self.transient:
                save_meta(
                    self.session,
                    {
                        "agent": self.agent,
                        "conversation": cid,
                        "cwd": str(cwd),
                        "model": MODEL,
                        "mode": {},
                        **({"folder": self._folder} if self._folder else {}),
                    },
                )
            self._set_state("idle")
            self._reader = threading.Thread(target=self._follow, daemon=True)
            self._reader.start()
            return cid
        except ConversationMissing:
            save_meta(self.session, {**load_meta(self.session), "missing": conversation})
            raise
        except (ValueError, TypeError, AttributeError, OSError) as exc:
            raise AgentError("Antigravity did not finish session setup") from exc
        finally:
            if self._reader is None:
                end_child(self._proc)
                self._state = "exited"

    def _follow(self) -> None:
        try:
            while True:
                msg = self._read()
                with self._lock:
                    if "method" in msg:
                        self._incoming(msg)
                    elif self._turn and msg.get("id") == self._prompt:
                        self._finish(*prompt_outcome(msg))
        except (AgentError, OSError, ValueError, KeyError, TypeError, AttributeError):
            with self._lock:
                if self._turn and self._cancelling:
                    self._finish("interrupted", exited=True)
                elif self._turn:
                    self._finish("failed", DISCONNECTED, exited=True)
                else:
                    self._set_state("exited")
        finally:
            end_child(self._proc)

    def _incoming(self, msg: dict) -> None:
        params = msg.get("params") or {}
        active = self._turn and params.get("sessionId") == self._sid
        if "id" in msg:
            if msg["method"] == "session/request_permission":
                if active and not self._cancelling:
                    try:
                        self._ask(msg["id"], params)
                    except (KeyError, TypeError, AttributeError):
                        self._answer(msg["id"], None)
                else:
                    self._answer(msg["id"], None)
            else:
                self._write(id=msg["id"], error={"code": -32601, "message": "Unsupported"})
        elif (
            self._state != "starting"
            and params.get("sessionId") == self._sid
            and msg["method"] == "session/update"
        ):
            try:
                self._update(params["update"])
            except (KeyError, TypeError, AttributeError, ValueError, OSError):
                text = "Pullman could not read an Antigravity update."
                self._emit("notice", level="error", text=text)

    def _update(self, update: dict) -> None:
        if update.get("sessionUpdate") == "config_option_update":
            self._confirmed = False
            with contextlib.suppress(AgentError):
                field, value = neon_option(update)
                self._confirmed = field.get("currentValue") == value
            if not self._confirmed:
                text = "Antigravity changed models. Reopen Gemini Neon."
                self._emit("notice", level="error", text=text)
        elif self._turn:
            kind = update["sessionUpdate"]
            if kind == "agent_message_chunk" and update["content"]["type"] == "text":
                text = update["content"]["text"]
                if isinstance(text, str):
                    self._parts.append(text)
                    self._emit("message.delta", turn=self._turn, item=self._item, text=text)
            elif kind in ("tool_call", "tool_call_update"):
                self._flush()
                self._tool(update)

    def _flush(self) -> None:
        if self._parts:
            self._emit(
                "message",
                turn=self._turn,
                item=self._item,
                role="assistant",
                text="".join(self._parts),
            )
            self._parts.clear()
            self._item = uuid.uuid4().hex

    def _tool(self, update: dict) -> None:
        item = update["toolCallId"]
        if item not in self._tools:
            tool = {
                "turn": self._turn,
                "item": item,
                "title": update.get("title") or "Tool",
                "kind": "command" if update.get("kind") == "execute" else "tool",
            }
            if tool["kind"] == "command":
                tool["cwd"] = self._cwd
            self._tools[item] = tool
            self._emit("tool.start", **tool)
        if update.get("content") is not None:
            # ACP sends the whole output each time. Text that does not extend the last one
            # reaches the page with `tool.end`, whose `output` replaces what it showed.
            blocks = [block.get("content") or {} for block in update["content"]]
            text = "".join(b["text"] for b in blocks if b.get("type") == "text")
            shown = self._tools[item].get("output", "")
            if text != shown:
                if text.startswith(shown):
                    added = text[len(shown) :]
                    self._emit("tool.output", turn=self._turn, item=item, text=added)
                self._tools[item]["output"] = text
        if update.get("status") in ("completed", "failed"):
            self._emit("tool.end", **self._tools.pop(item), status=update["status"])

    def _ask(self, key: int | str, params: dict) -> None:
        tool = params.get("toolCall") or {}
        item = tool.get("toolCallId")
        options = {
            ONCE[o["kind"]]: o["optionId"]
            for o in params.get("options") or []
            if o.get("kind") in ONCE and isinstance(o.get("optionId"), str)
        }
        title = tool.get("title") or self._tools.get(item, {}).get("title")
        if not options or not title or not item:
            self._answer(key, None)
            return
        request = uuid.uuid4().hex
        self._pending[request] = (key, options)
        self._emit(
            "approval.request",
            request=request,
            turn=self._turn,
            item=item,
            kind="permissions",
            title=title,
            choices=[*options, "cancel"],
        )
        self._set_state("waiting_approval")

    def _answer(self, key, option) -> None:
        outcome = (
            {"outcome": "cancelled"}
            if option is None
            else {"outcome": "selected", "optionId": option}
        )
        self._write(id=key, result={"outcome": outcome})

    def approve(self, request: str, decision: str, answers=None) -> None:
        with self._lock:
            key, options = self._pending.get(request, (None, {}))
            if key is None or answers or (decision != "cancel" and decision not in options):
                raise AgentError("Antigravity has no such pending choice")
            if decision == "cancel":
                self.interrupt()
            else:
                self._resolve(request, decision)

    def _resolve(self, request: str, decision: str) -> None:
        key, options = self._pending[request]
        self._answer(key, options.get(decision))
        del self._pending[request]
        self._emit("approval.resolved", request=request, decision=decision)
        if not self._pending:
            self._set_state("working")

    def send(self, text: str, skill=None) -> dict:
        with self._lock:
            if self._state == "exited":
                raise AgentError(DISCONNECTED)
            if not self._confirmed:
                raise AgentError("Antigravity has not confirmed Gemini Neon")
            if self._state != "idle" or skill:
                raise AgentError("Send a plain prompt when Antigravity is idle")
            self._prompt = next(self._ids)
            self._turn = uuid.uuid4().hex
            self._item = uuid.uuid4().hex
            self._cancelling = False
            self._set_state("working")
            self._emit("turn.start", turn=self._turn)
            self._emit("message", turn=self._turn, item=uuid.uuid4().hex, role="user", text=text)
            # ACP carries the task brief as a separate block on the first prompt.
            # Only the reader's own text belongs in the transcript.
            prompt = [{"type": "text", "text": text}]
            if self._instructions:
                prompt.insert(0, {"type": "text", "text": self._instructions})
                self._instructions = None
            try:
                self._write(
                    id=self._prompt,
                    method="session/prompt",
                    params={"sessionId": self._sid, "prompt": prompt},
                )
            except AgentError:
                self._finish("failed", DISCONNECTED, exited=True)
                raise
            return {"turn": self._turn}

    def steer(self, text: str) -> None:  # noqa: ARG002 - refused either way
        if not self._turn:
            raise WrongTurn("no turn is running to steer")
        raise AgentError("Antigravity takes no message during a turn. Send it once it is idle")

    def interrupt(self) -> None:
        with self._lock:
            if self._turn and not self._cancelling:
                self._cancelling = True
                for request in list(self._pending):
                    self._resolve(request, "cancel")
                self._write(method="session/cancel", params={"sessionId": self._sid})

    def _finish(self, status: str, error: str | None = None, exited: bool = False) -> None:
        self._flush()
        for request in self._pending:
            self._emit("approval.resolved", request=request, decision=None)
        self._pending.clear()
        for tool in self._tools.values():
            self._emit("tool.end", **tool, status="failed")
        self._tools.clear()
        fields = {"error": error} if error else {}
        self._emit("turn.end", turn=self._turn, status=status, **fields)
        self._turn = ""
        self._set_state("exited" if exited else "idle")

    def stop(self, hand_over: bool = False) -> None:  # noqa: ARG002
        if self._reader is not None:
            # A blocked `send` holds the lock. Closing stdin below ends it.
            if self._lock.acquire(timeout=LOCK_WAIT):
                try:
                    with contextlib.suppress(AgentError):
                        self.interrupt()
                finally:
                    self._lock.release()
            if self._reader.is_alive():
                with contextlib.suppress(OSError):
                    self._proc.stdin.close()
                self._reader.join(timeout=0.5)
            if self._reader.is_alive():
                end_child(self._proc)
                self._reader.join(timeout=4)
            # A process Antigravity started can hold its output open, and the reader with it.
            if self._lock.acquire(timeout=LOCK_WAIT):
                try:
                    if self._turn:
                        self._finish("interrupted", exited=True)
                    else:
                        self._set_state("exited")
                finally:
                    self._lock.release()

    def detach(self) -> None:
        self.stop()

    def history(self, after: int = 0) -> list[dict]:
        return self.log.read(after)

    def state(self) -> str:
        return self._state

    def models(self) -> list[dict]:
        if not self._confirmed:
            return []
        return [{"id": MODEL, "label": "Gemini 4 Neon", "default": True, "efforts": []}]

    def _unsupported(self, *args) -> None:  # noqa: ARG002
        raise AgentError("Antigravity does not support that session command")

    unqueue = background = stop_workflow = stop_task = _unsupported
    set_model = set_effort = set_mode = _unsupported
