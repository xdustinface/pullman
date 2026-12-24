"""Drives Claude Code through `claude -p` in stream-json, translating it into the driver protocol.

A Claude conversation runs in a host process per session (`agenthost`), so it outlives the board.
`ClaudeSession` is the host's side: it owns the `claude -p` child, turns its stream-json into the
contract's events and the contract's commands into input lines and control requests. `ClaudeDriver`
is the board's side: it starts the host or finds it running, and talks to it over a unix socket.
"""

from __future__ import annotations

import collections
import contextlib
import functools
import html
import itertools
import json
import os
import re
import select
import socket
import subprocess
import sys
import threading
import time
import uuid
from collections.abc import Callable, Iterator
from pathlib import Path

from . import agents, config, conversations, efforts, restart, settings, stamp, todos
from .agent_driver import (
    DECISIONS,
    LIMIT_WINDOWS,
    MESSAGE_LIMIT,
    AgentError,
    Emitter,
    EventLog,
    JsonLines,
    Listener,
    LiveTail,
    Pipe,
    Replies,
    WriteCut,
    WrongTurn,
    check_level,
    checked_session,
    code_changed,
    copy_unsaved_meta,
    counted_change,
    drain,
    end_child,
    hold_lock,
    is_number,
    last_words,
    load_meta,
    lock_path,
    log_path,
    question_option,
    ready,
    save_meta,
    settle_exited,
    shared_log,
    skill_entry,
    socket_path,
    start_child,
    unified_diff,
)
from .workflow_run import CONVERGE, STOPPED_BY_USER, WorkflowRun

CLAUDE_ARGV = ("claude",)
# The longest line that goes over the host's socket. The host shortens what is longer.
WIRE_LIMIT = MESSAGE_LIMIT
# `--bare` is never passed, because it drops the user's hooks and skills.
STREAM_FLAGS = (
    "-p",
    "--input-format",
    "stream-json",
    "--output-format",
    "stream-json",
    "--verbose",
    "--include-partial-messages",
    "--replay-user-messages",
    "--permission-prompt-tool",
    "stdio",
)
# Permits a later switch to `bypassPermissions` without turning it on.
ALLOW_NEVER_ASKING = "--allow-dangerously-skip-permissions"
REQUEST_TIMEOUT = 30.0
# Claude answers `initialize` only once its MCP servers have started.
START_TIMEOUT = 60.0
# How long a stopped Claude gets to finish writing its transcript before it is ended.
STOP_GRACE = 5.0
# How long a host whose Claude ended may take to answer its last requests and exit.
DRAIN_GRACE = 10.0
# Each model's context window, by the start of its id, for the turns before Claude's first `result`
# reports it. Neither the stream nor the `initialize` answer names it sooner.
CONTEXT_WINDOWS = {
    "claude-fable-5": 1_000_000,
    "claude-mythos-5": 1_000_000,
    "claude-opus-5": 1_000_000,
    "claude-opus-4-8": 1_000_000,
    "claude-opus-4-7": 1_000_000,
    "claude-opus-4-6": 1_000_000,
    "claude-sonnet-5": 1_000_000,
    "claude-sonnet-4-6": 1_000_000,
    "claude-haiku-5-5": 1_000_000,
    "claude-haiku-4-5": 200_000,
}
# Carries the board's own `PYTHONPATH` to the host, which hands it on to Claude in place of its own.
HOST_PYTHONPATH = "PULLMAN_HOST_PYTHONPATH"

# Capabilities in `system/init` the driver relies on, and what goes wrong without each.
CAPABILITIES = {
    "interrupt_receipt_v1": "an interrupt may never be confirmed",
}

QUESTION_TOOL = "AskUserQuestion"
WORKFLOW_TOOL = "Workflow"
WORKFLOW_TASK = "local_workflow"
# How long after a workflow ends its run file is looked for.
OUTCOME_WAIT = 60.0
# The tools that change files, and the change each makes.
EDIT_TOOLS = {"Edit": "update", "MultiEdit": "update", "NotebookEdit": "update", "Write": "add"}
# A file Claude overwrites is read for its diff only up to this size.
DIFF_READ_LIMIT = 1024 * 1024
# What each kind of background task Claude lists shows as. A workflow has a card of its own,
# and a kind not named here shows as a task.
BACKGROUND_KINDS = {"local_bash": "command", "local_agent": "agent", "remote_agent": "agent"}
# The result statuses of an agent call that ended while its subagent works on.
AGENT_LAUNCHED = ("async_launched", "remote_launched", "teammate_spawned")
# The argument that best names what a tool call is about, in order of preference.
TOOL_SUBJECTS = ("file_path", "notebook_path", "pattern", "path", "url", "query", "skill")
# How Claude Code begins the reason for asking about a command it could not parse. It asks even when
# every call is allowed, and a decline makes Claude send the command again in plainer syntax.
UNPARSED_COMMAND = "Claude Code can't be sure it read this command the way the shell will"
UNPARSED_DECLINE = (
    "Pullman declined this without asking the user, because Claude Code could not parse it. "
    "If it deletes nothing, send it again in plain syntax that bash and zsh both read. "
    "If it deletes anything, ask the user before running that part."
)
# Words that suggest a declined command deletes something, so the notice can say so.
DELETES = re.compile(r"\b(rm|rmdir|unlink|shred|remove|delete)\b")
# A resume logs at most this many of the transcript's newest turns, as many as Codex's backfill.
BACKFILL_TURNS = 100
# The words Claude files as the person's message when they stop a turn.
INTERRUPTED = "[Request interrupted by user"
# Claude Code writes one of these as a user message when a background task it watches ends or
# reports, and the turn that message starts has no prompt from the person.
_NOTIFICATION = re.compile(r"<task-notification>(.*?)</task-notification>", re.S)
_SUMMARY = re.compile(r"<summary>(.*?)</summary>", re.S)
_EVENT = re.compile(r"<event>(.*?)</event>", re.S)


def _notifications(rec: dict) -> list[str]:
    """Returns what each background task notification in transcript record `rec` says."""
    said = []
    for block in conversations.text_blocks(rec) or ():
        for found in _NOTIFICATION.finditer(block):
            summary, event = _SUMMARY.search(found[1]), _EVENT.search(found[1])
            if not summary:
                continue
            text = html.unescape(summary[1]).strip()
            if event:
                text += ": `" + " ".join(html.unescape(event[1]).split()) + "`"
            said.append(text)
    return said


def check_model(model: str | None) -> None:
    """Raises `AgentError` unless `model` is a Claude alias or model id, or None for the default."""
    if model and (agents.of_model(model) != agents.CLAUDE or settings.clean_model(model) != model):
        raise AgentError(f"{model!r} is not a Claude model")


def check_mode(mode: dict) -> dict:
    """Returns `mode` without unset values, raising `AgentError` for a setting Claude lacks."""
    unknown = set(mode) - {"permission_mode"}
    if unknown:
        raise AgentError(f"Claude has no mode setting {sorted(unknown)[0]!r}")
    permission = mode.get("permission_mode")
    if permission is not None and permission not in config.PERMISSION_MODES:
        raise AgentError(f"unknown permission mode {permission!r}")
    return {key: value for key, value in mode.items() if value is not None}


def check_conversation(conversation: str | None) -> None:
    if conversation and not conversations.CONVERSATION_RE.fullmatch(conversation):
        raise AgentError(f"not a Claude conversation id: {conversation!r}")


def _models(info: dict) -> list[dict]:
    """Returns the models Claude's `initialize` answer offers that the board can name."""
    offered = [m for m in info.get("models") or () if isinstance(m, dict)]
    default = next((m.get("resolvedModel") for m in offered if m.get("value") == "default"), None)
    found, marked = [], False
    for model in offered:
        value = model.get("value")
        if not isinstance(value, str) or settings.clean_model(value) != value:
            continue
        is_default = not marked and default is not None and model.get("resolvedModel") == default
        marked = marked or is_default
        label = agents.claude_label(
            value, str(model.get("displayName") or ""), str(model.get("resolvedModel") or "")
        )
        found.append(
            {
                "id": value,
                "label": label,
                "default": is_default,
                "efforts": efforts.levels(model.get("supportedEffortLevels")),
            }
        )
    return found


def efforts_of(info: dict) -> dict[str, list[str]]:
    """Returns the effort levels of each model in Claude's `initialize` answer.

    Each model is listed by its alias and by the id a transcript names it with. The empty name
    is Claude's default model.
    """
    found = {}
    for model in info.get("models") or ():
        if not isinstance(model, dict):
            continue
        listed = efforts.levels(model.get("supportedEffortLevels"))
        for name in _model_names(model):
            found.setdefault(name, listed)
    return found


def _model_names(model: dict) -> list[str]:
    """Returns the board's names for a model Claude lists, as `efforts_of` uses them."""
    value = model.get("value")
    names = ("" if value == "default" else value, model.get("resolvedModel"))
    return [name for name in names if isinstance(name, str)]


def _offered(commands, kinds: dict[str, str]) -> list[dict]:
    """Returns the slash commands and skills Claude offers, as a `skills` event lists them.

    `commands` holds each one's name and description. `kinds` says which names are skills,
    which only a `system/init` tells.
    """
    found = []
    for command in commands if isinstance(commands, list) else ():
        if not isinstance(command, dict) or not isinstance(command.get("name"), str):
            continue
        said = command.get("menuDescription")
        if not isinstance(said, str) or not said:
            # Claude ends a description with where the command comes from, such as " (user)".
            ending = command.get("descriptionEnding")
            said = str(command.get("description") or "")
            said = said.removesuffix(ending) if isinstance(ending, str) else said
        found.append(skill_entry(command["name"], said, kinds.get(command["name"])))
    return found


def _text_of(content) -> str:
    if isinstance(content, str):
        return content
    return "\n".join(
        part.get("text", "")
        for part in content or ()
        if isinstance(part, dict) and part.get("type") == "text"
    ).strip()


def _exit_code(output: str) -> int | None:
    """Reads the exit code Claude puts first in a failed command's output."""
    head, _, _ = output.partition("\n")
    words = head.split()
    if len(words) == 3 and words[:2] == ["Exit", "code"] and words[2].lstrip("-").isdigit():
        return int(words[2])
    return None


def _tokens(usage: dict | None) -> dict:
    usage = usage or {}
    cached = usage.get("cache_read_input_tokens") or 0
    fresh = (usage.get("input_tokens") or 0) + (usage.get("cache_creation_input_tokens") or 0)
    output = usage.get("output_tokens") or 0
    return {
        "input": fresh + cached,
        "cached_input": cached,
        "output": output,
        "reasoning_output": (usage.get("output_tokens_details") or {}).get("thinking_tokens"),
        "total": fresh + cached + output,
    }


def _limits(info: dict) -> dict:
    """Returns the limit windows a `rate_limit_event` reports, shaped as the board's accounts."""
    windows = info.get("unifiedWindows")
    if not isinstance(windows, dict):
        windows = {info.get("rateLimitType"): info}
    found = {}
    for name in LIMIT_WINDOWS.values():
        window = windows.get(name)
        if isinstance(window, dict) and is_number(window.get("utilization")):
            at = window.get("resetsAt")
            found[name] = {
                "used_percentage": round(window["utilization"] * 100, 2),
                "resets_at": at if is_number(at) else None,
            }
    return found


def _saved_cost(records: list[dict]) -> float:
    """Returns the cost transcript `records` last saved, which a resumed Claude may count from."""
    saved = [r.get("totalCostUSD") for r in records if r.get("type") == "cost-state"]
    return float(saved[-1]) if saved and is_number(saved[-1]) else 0.0


def _reply_key(request_id) -> int | None:
    """Returns the number of one of our control requests, or None for any other id."""
    if isinstance(request_id, str) and request_id.startswith("pullman-"):
        number = request_id.removeprefix("pullman-")
        return int(number) if number.isdigit() else None
    return None


class _NotSent(AgentError):
    """A message that never reached Claude, since it is not running."""


class ClaudeSession(Emitter):
    """One Claude conversation in a `claude -p` child, logged per session. Runs in the host."""

    agent = agents.CLAUDE

    def __init__(
        self,
        session: str,
        *,
        claude: tuple[str, ...] | list[str] = CLAUDE_ARGV,
        listener: Listener | None = None,
        timeout: float = REQUEST_TIMEOUT,
        log: EventLog | None = None,
    ):
        self.session = checked_session(session)
        self.log = log or EventLog(log_path(session))
        self.claude = list(claude)
        self.listener = listener
        self.timeout = timeout
        self.conversation: str | None = None
        self.turn: str | None = None
        self.cwd: Path | None = None
        self.model: str | None = None
        # Whether `model` was picked and no reply came from it yet, so the transcript does not
        # name it, and whether the running turn started after the pick.
        self._picked = False
        self._pick_runs = False
        # The effort level, and the same two for it.
        self.effort: str | None = None
        self._effort_picked = False
        self._effort_runs = False
        self.mode: dict = {}
        self.info: dict = {}
        # Set once the child is gone, whether stopped or not.
        self.exited = threading.Event()
        self._state = "exited"
        self._proc: subprocess.Popen | None = None
        self._channel: JsonLines | None = None
        self._replies = Replies()
        self._pending: dict[str, dict] = {}
        # The turn in which an unparsed command was last declined. A second one in the same turn
        # goes to the user, so a Claude that cannot write it plainly is never declined in a loop.
        self._declined_turn: str | None = None
        self._stderr: collections.deque[str] = collections.deque(maxlen=20)
        self._stopping = False
        self._interrupted = False
        # Whether Claude said it retries a request and has not begun a reply since.
        self._retrying = False
        self._checked = False
        self._cost = 0.0
        # Each model's context window as Claude's results report it, and the conversation's model.
        self._windows: dict[str, int] = {}
        self._model: str | None = None
        self._limits: dict = {}
        # The commands Claude offers, with descriptions, and which kind each name is.
        self._commands: list = []
        self._kinds: dict[str, str] = {}
        self._message: str | None = None
        self._blocks: dict[str, int] = {}
        self._tools: dict[str, dict] = {}
        # The arguments of each `Workflow` call not answered yet, and the runs the calls started,
        # by the call's id. `_drawn` holds the last `workflow` event of each.
        self._launching: dict[str, object] = {}
        self._runs: dict[str, WorkflowRun] = {}
        self._drawn: dict[str, dict] = {}
        self._doing: dict[str, str] = {}
        # Whether the running turn had its first message, which is the prompt if it has one.
        self._begun = False
        # Background tasks that ended before that message, as `(uuid, text, turn)`, where `turn`
        # is None for one that ended while no turn ran.
        self._woke: list[tuple[str, str, str | None]] = []
        # The background tasks Claude last listed, the tool call that started each task by the
        # task's id, and the `tasks` event last logged.
        self._listed: list[dict] = []
        self._task_items: dict[str, str] = {}
        self._tasks: list[dict] | None = None
        # The messages sent while a turn ran, by uuid, and the uuids of those Claude has queued.
        self._steered: dict[str, str] = {}
        self._turn_lock = threading.Lock()
        # The prompt `send` gave Claude, as `(uuid, text)`, until Claude has taken it.
        self._starting: tuple[str, str] | None = None
        # The messages Claude has taken for the turn it opens next, by uuid.
        self._taken: dict[str, str] = {}
        self._queued: list[str] = []

    # -- the contract ---------------------------------------------------------

    def open(
        self,
        cwd: Path,
        conversation: str | None = None,
        model: str | None = None,
        mode: dict | None = None,
        effort: str | None = None,
    ) -> str:
        """Starts Claude in `cwd` on `conversation`, or on a new one, and returns its id.

        A conversation Claude has no transcript of is started under that id, since Claude saves
        a conversation only once it has had a turn.
        """
        if self._proc is not None:
            raise AgentError("this session already runs Claude")
        check_conversation(conversation)
        check_model(model)
        if effort:
            check_level(effort)
        # Claude works in its process's cwd, so a missing one would start it in the host's.
        if not Path(cwd).is_dir():
            raise AgentError(f"{cwd} is not a directory")
        self.mode = check_mode(mode or {})
        self.model = model or None
        self.effort = effort or None
        resume = bool(conversation) and conversations.has_transcript(conversation)
        # Read before Claude starts, since it writes to the transcript as it resumes.
        records = conversations.claude_records(conversation) if resume else []
        self._cost = _saved_cost(records)
        cid = conversation or str(uuid.uuid4())
        # Set before Claude starts, since a turn it opens by itself can end the pick.
        self._picked = resume and self._still_picked(cid, "model", self.model)
        self._effort_picked = resume and self._still_picked(cid, "effort", self.effort)
        argv = [*self.claude, *STREAM_FLAGS, "--resume" if resume else "--session-id", cid]
        if self.model:
            argv += ["--model", self.model]
        if self.effort:
            argv += ["--effort", self.effort]
        if self.mode.get("permission_mode"):
            argv += ["--permission-mode", self.mode["permission_mode"]]
        # Claude refuses to start as root with the flag.
        if (
            "--restricted" not in argv
            and self.mode.get("permission_mode") != config.PROMPTS_OFF_MODE
            and os.geteuid() != 0
        ):
            argv.append(ALLOW_NEVER_ASKING)
        self.info = self._start(argv, Path(cwd))
        self.conversation, self.cwd = cid, Path(cwd)
        if resume:
            self._backfill(records)
        self._set_state("idle")
        self._commands = self.info.get("commands") or []
        self._list_skills()
        self._save()
        return cid

    def send(self, text: str, skill: str | None = None) -> dict | None:
        if skill:
            text = f"/{skill} {text}".rstrip()
        item = str(uuid.uuid4())
        # The host accepts concurrent clients. Reserve the turn until Claude takes the prompt.
        with self._turn_lock:
            if self._starting is not None or self.turn is not None:
                raise WrongTurn("Claude is already working on a turn")
            self._starting = item, text
        try:
            self._say(text, uuid=item)
        except AgentError:
            self._took(item)
            raise
        return {"message": item}

    def _took(self, item: str | None) -> None:
        """Lets the next `send` through once the prompt `item` no longer waits on Claude."""
        with self._turn_lock:
            if self._starting is not None and self._starting[0] == item:
                self._starting = None

    def steer(self, text: str) -> None:
        """Queues `text`, which Claude takes between two steps or once the running turn ends."""
        with self._turn_lock:
            if self.turn is None and self._starting is None:
                raise WrongTurn("no turn is running to steer")
        item = str(uuid.uuid4())
        # Held before it is sent, since Claude can report on it before this thread goes on.
        self._steered[item] = text
        try:
            self._say(text, uuid=item)
        except AgentError:
            self._steered.pop(item, None)
            raise

    def unqueue(self, item: str) -> None:
        if item not in self._steered:
            raise AgentError("that message is no longer queued")
        answer = self._control({"subtype": "cancel_async_message", "message_uuid": item})
        if not answer.get("cancelled"):
            raise AgentError("Claude already took that message")

    def interrupt(self) -> None:
        if self.turn:
            self._interrupted = True
            self._control({"subtype": "interrupt"})

    def background(self) -> None:
        if self.turn:
            self._control({"subtype": "background_tasks"})

    def stop_workflow(self, item: str) -> None:
        run = self._runs.get(item)
        if run is None:
            raise AgentError("that workflow is not running here")
        if run.ended is not None:
            return
        # Set first, since Claude can report the end before it answers the request.
        run.outcome = STOPPED_BY_USER
        try:
            self._control({"subtype": "stop_task", "task_id": run.task})
        except AgentError:
            run.outcome = None
            raise

    def stop_task(self, item: str) -> None:
        if item in self._runs:
            self.stop_workflow(item)
            return
        # A pause can arrive before task_started links the listed task to a tool call.
        if item.startswith("task:"):
            task = item.removeprefix("task:")
        else:
            task = next((task for task, call in self._task_items.items() if call == item), None)
        if task is None:
            raise AgentError("that task is not running here")
        if any(listed.get("task_id") == task for listed in self._listed):
            self._control({"subtype": "stop_task", "task_id": task})

    def approve(self, request: str, decision: str, answers: dict | None = None) -> None:
        if decision not in DECISIONS:
            raise AgentError(f"unknown decision {decision!r}")
        asked = self._pending.get(request)
        if asked is None:
            raise AgentError("that request is no longer waiting")
        answer = _answer(asked, decision, answers)
        self._pending.pop(request, None)
        # Settles before Claude hears the answer. The reader thread could otherwise end the turn
        # in between, and this thread would then set the idle session back to working.
        self._settle()
        response = {"subtype": "success", "request_id": request, "response": answer}
        try:
            self._send({"type": "control_response", "response": response})
        except AgentError:
            # Claude still waits, so the answer can be given again unless Claude is gone.
            self._pending[request] = asked
            if self._channel is None:
                self._drop_pending()
            else:
                self._settle()
            raise
        self._emit("approval.resolved", request=request, decision=decision)

    def set_model(self, model: str | None) -> None:
        check_model(model)
        if self._alive():
            self._control({"subtype": "set_model", "model": model or None})
        self.model = model or None
        # A reply already under way can still come from the model before.
        self._pick_runs = False
        self._picked = True
        self._resave()

    def set_effort(self, effort: str | None) -> None:
        # Claude answers success for a level it does not know and keeps the one before.
        known = {level for listed in efforts_of(self.info).values() for level in listed}
        if effort and effort not in known:
            raise AgentError(f"Claude has no effort level {effort!r}")
        if self._alive():
            flags = {"effortLevel": effort or None}
            self._control({"subtype": "apply_flag_settings", "settings": flags})
        self.effort = effort or None
        self._effort_runs = False
        self._effort_picked = True
        self._resave()

    def set_mode(self, mode: dict) -> None:
        mode = check_mode(mode)
        # Claude cannot unset a running mode, so clearing it would leave the old one in force.
        if not mode.get("permission_mode"):
            raise AgentError("set_mode needs a permission_mode")
        if self._alive():
            self._control({"subtype": "set_permission_mode", "mode": mode["permission_mode"]})
        self.mode = mode
        self._resave()

    def models(self) -> list[dict]:
        return _models(self.info)

    def stop(self) -> None:
        # A Claude that exited by itself was not stopped, so its converge still reads as died.
        gone = self.exited.is_set()
        runs = [] if gone else self._runs.values()
        live = [run for run in runs if run.name == CONVERGE and run.ended is None]
        self._stopping = True
        if self._alive():
            with contextlib.suppress(AgentError):
                self.interrupt()
        self._close()
        for run in live:
            # Claude can report the run as stopped while it shuts down.
            if run.ended is None or run.status == "stopped":
                self._close_converge(run)
        self._end_turn("interrupted")
        self._set_state("exited")
        self.exited.set()

    def state(self) -> str:
        return self._state

    # -- the child ------------------------------------------------------------

    def _start(self, argv: list[str], cwd: Path | None) -> dict:
        """Starts Claude and returns its answer to `initialize`."""
        proc = start_child(argv, cwd)
        self._proc = proc
        self._stderr.clear()
        threading.Thread(target=drain, args=(proc, self._stderr), daemon=True).start()
        self._channel = JsonLines(Pipe(proc))
        threading.Thread(target=self._read, args=(proc, self._channel), daemon=True).start()
        try:
            return self._control({"subtype": "initialize", "hooks": None}, START_TIMEOUT)
        except _NotSent as exc:
            # Claude exited before `initialize` was sent, so only its stderr says why.
            self._close()
            raise AgentError(last_words(proc, self._stderr, str(exc))) from exc
        except AgentError:
            self._close()
            raise

    def _alive(self) -> bool:
        return self._proc is not None and self._proc.poll() is None

    def _close(self) -> None:
        proc, self._proc, self._channel = self._proc, None, None
        self._replies.fail_all({"subtype": "error", "error": "Claude was stopped", "gone": True})
        self._drop_pending()
        if proc is not None:
            end_child(proc, STOP_GRACE)

    def _drop_pending(self) -> None:
        """Logs every unanswered request as resolved, since an ended Claude cannot answer it."""
        pending, self._pending = self._pending, {}
        for key in pending:
            self._emit("approval.resolved", request=key, decision=None)

    def _send(self, message: dict) -> None:
        channel = self._channel
        if channel is None:
            raise _NotSent("Claude is not running")
        try:
            channel.send(json.dumps(message, separators=(",", ":")))
        except WriteCut as exc:
            reason = "Claude stopped reading in the middle of a message"
            self._lost(channel, reason)
            raise _NotSent(reason) from exc
        except TimeoutError as exc:
            raise _NotSent("Claude did not take the message in time") from exc
        except OSError as exc:
            raise _NotSent("Claude is gone") from exc

    def _worded(self, text: str) -> str:
        """Returns `text` as Claude is sent it, with a leading skill call in Claude's own form."""
        if "--disable-slash-commands" in self.claude:
            return text
        return agents.skill_call(text, agents.CLAUDE)

    def _say(self, text: str, **fields) -> None:
        """Sends `text` as the person's message."""
        message = {"role": "user", "content": self._worded(text)}
        line = {"type": "user", "session_id": "", "message": message, "parent_tool_use_id": None}
        self._send({**line, **fields})

    def _control(self, request: dict, timeout: float | None = None) -> dict:
        """Sends a control request and returns Claude's answer to it."""
        number, waiter = self._replies.open()
        message = {"type": "control_request", "request_id": f"pullman-{number}", "request": request}
        try:
            self._send(message)
        except AgentError:
            self._replies.drop(number)
            raise
        reply = self._replies.wait(number, waiter, timeout or self.timeout)
        what = request["subtype"]
        if reply is None:
            raise AgentError(f"Claude did not answer {what} in time")
        if reply.get("gone"):
            raise AgentError(reply["error"])
        if reply.get("subtype") != "success":
            raise AgentError(f"Claude refused {what}: {reply.get('error') or 'no reason given'}")
        answer = reply.get("response")
        return answer if isinstance(answer, dict) else {}

    def _read(self, proc: subprocess.Popen, channel: JsonLines) -> None:
        failure = None
        while True:
            try:
                text = channel.recv()
            except (OSError, ValueError) as exc:
                failure = f"Could not read Claude: {exc}"
                break
            if text is None:
                break
            try:
                message = json.loads(text)
            except RecursionError:
                failure = "Claude sent a message nested too deeply"
                break
            except ValueError:
                continue
            if not isinstance(message, dict):
                continue
            try:
                self._on_message(message)
            except Exception as exc:  # noqa: BLE001 - one odd message must not end the session
                self._emit("notice", level="error", text=f"Pullman could not read Claude: {exc}")
        if channel is self._channel:
            self._lost(channel, failure or last_words(proc, self._stderr, "Claude exited"))

    def _lost(self, channel: JsonLines, reason: str) -> None:
        """Ends the session once, whichever thread first finds Claude gone."""
        with self._turn_lock:
            if channel is not self._channel:
                return
            proc, self._proc, self._channel = self._proc, None, None
        # The host exits once `exited` is set, so Claude has to be gone by then.
        end_child(proc)
        self._replies.fail_all({"subtype": "error", "error": reason, "gone": True})
        self._drop_pending()
        if self._interrupted:
            self._end_turn("interrupted")
        else:
            self._end_turn("failed", error=reason, lost=True)
        # Before the conversation opens, the failed `initialize` reports the exit itself.
        if self.conversation is not None:
            if not self._stopping:
                self._emit("notice", level="error", text=reason)
            self._set_state("exited")
        self.exited.set()

    def _end_turn(self, status: str, **fields) -> None:
        """Ends the turn Claude left open as it exited, unless its result ended it already."""
        with self._turn_lock:
            turn, self.turn = self.turn, None
            self._starting = None
        if turn is not None:
            self._emit("turn.end", turn=turn, status=status, **fields)

    def _still_picked(self, conversation: str, key: str, value: str | None) -> bool:
        """Whether the last host of `conversation` saved `value` as the picked `key`, with no
        reply since."""
        try:
            meta = load_meta(self.session)
        except AgentError:
            return False
        same = meta.get("conversation") == conversation and meta.get(key) == value
        return same and bool(meta.get(f"{key}_picked"))

    def _save(self, keep: bool = False) -> None:
        if self.conversation is None:
            return
        save_meta(
            self.session,
            {
                "agent": self.agent,
                "conversation": self.conversation,
                "cwd": str(self.cwd),
                "model": self.model,
                "effort": self.effort,
                "mode": self.mode,
                **({"model_picked": True} if self._picked else {}),
                **({"effort_picked": True} if self._effort_picked else {}),
            },
            keep=keep,
        )

    # -- the transcript ---------------------------------------------------------

    def _backfill(self, records: list[dict]) -> None:
        """Logs the turns of `records` after the last one the log holds, marked `backfill`.

        Those ran while no host listened, such as in Claude's own terminal. Only finished
        messages and tool calls are logged, and each turn ends, since no Claude runs it now.
        """
        turns, usage = self._transcript_turns(records)
        events = self.log.read()
        logged = {e.get("item") for e in events if e.get("type") in ("message", "tool.end")}
        held = [i for i, t in enumerate(turns) if any(f.get("item") in logged for _, f, _ in t)]
        missed = turns[held[-1] + 1 if held else 0 :][-BACKFILL_TURNS:]
        for kind, fields, more in (event for turn in missed for event in turn):
            self._emit(kind, **fields, **(more() if more else {}), backfill=True)
        if missed and usage:
            self._emit("usage", last=usage, context_window=self._context_window(), backfill=True)

    @classmethod
    def replay(cls, session: str, log: EventLog, conversation: str, cwd: Path) -> None:
        """Adds the turns of `conversation` that `log` lacks to it, without running Claude."""
        reader = cls(session, log=log)
        reader.cwd = Path(cwd)
        reader._backfill(conversations.claude_records(conversation))

    def _transcript_turns(self, records: list[dict]) -> tuple[list[list[tuple]], dict | None]:
        """Returns the turns transcript `records` hold, each as its `(kind, fields, more)` events,
        and the tokens of the last request.

        `more` returns a tool call's remaining `tool.end` fields, or is None. It is deferred
        because a `Write` diff can be slow, and only the turns the log lacks need one.
        """
        turns: list[dict] = []
        uses: dict[str, dict] = {}
        blocks: dict[str, int] = {}
        usage = None
        at = None

        def add(kind: str, more=None, /, **fields) -> None:
            if turns:
                if at is not None:
                    fields["at"] = turns[-1]["end"] = at
                turns[-1]["events"].append((kind, {"turn": turns[-1]["id"], **fields}, more))

        for rec in records:
            if rec.get("isSidechain") or rec.get("isCompactSummary"):
                continue
            at = conversations.entry_time(rec)
            message = rec.get("message") or {}
            content = message.get("content")
            if rec.get("type") == "assistant":
                msg = message.get("id") or ""
                # Claude's own stand-in replies, such as an API error, used no tokens.
                if isinstance(message.get("usage"), dict) and message.get("model") != "<synthetic>":
                    usage, self._model = _tokens(message["usage"]), message.get("model")
                for block in content if isinstance(content, list) else ():
                    index = blocks.get(msg, 0)
                    blocks[msg] = index + 1
                    if not isinstance(block, dict):
                        continue
                    if block.get("type") == "text" and block.get("text"):
                        add("message", item=f"{msg}:{index}", role="assistant", text=block["text"])
                    elif block.get("type") == "tool_use" and block.get("name") != QUESTION_TOOL:
                        uses[block.get("id")] = block
                continue
            if rec.get("type") != "user":
                continue
            parts = content if isinstance(content, list) else ()
            results = [p for p in parts if isinstance(p, dict) and p.get("type") == "tool_result"]
            for block in results:
                use = uses.pop(block.get("tool_use_id"), None)
                if use is not None:
                    more = functools.partial(self._transcript_tool_end, use, block, rec)
                    add("tool.end", more, item=use.get("id"))
            entry = conversations.entry_text(rec)
            woke = [] if entry or results or rec.get("isMeta") else _notifications(rec)
            text = "\n\n".join(woke) if woke else entry and entry[1]
            if not text:
                continue
            if text.startswith(INTERRUPTED) and not woke:
                if turns:
                    turns[-1]["status"] = "interrupted"
                    turns[-1]["end"] = at or turns[-1]["end"]
            elif not results:
                turn = rec.get("promptId") or rec.get("uuid")
                turns.append({"id": turn, "events": [], "status": "completed", "end": None})
                origin = {"origin": "task"} if woke else {}
                add("message", item=rec.get("uuid"), role="user", text=text, **origin)
        for turn in turns:
            fields = {"turn": turn["id"], "status": turn["status"]}
            if turn["end"] is not None:
                fields["at"] = turn["end"]
            turn["events"].append(("turn.end", fields, None))
        return [turn["events"] for turn in turns], usage

    def _transcript_tool_end(self, use: dict, block: dict, rec: dict) -> dict:
        """Returns the `tool.end` fields, other than its turn and item, of the tool call `use`
        that the transcript record `rec` answers with its `tool_result` `block`."""
        result = rec.get("toolUseResult")
        written = result if isinstance(result, dict) else {}
        tool = self._tool(use.get("name") or "", use.get("input") or {}, written)
        decision = (rec.get("permissionDecision") or {}).get("decision")
        return _tool_end(tool, block, result, decision)

    # -- translation ----------------------------------------------------------

    def _settle(self) -> None:
        """Sets the state from the open requests and the running turn."""
        if not self._alive():
            return
        asks = [r.get("tool_name") == QUESTION_TOOL for r in self._pending.values()]
        if any(asks):
            self._set_state("waiting_input")
        elif asks:
            self._set_state("waiting_approval")
        else:
            self._set_state("working" if self.turn else "idle")

    def _on_message(self, message: dict) -> None:
        kind = message.get("type")
        if kind == "control_response":
            reply = message.get("response") or {}
            key = _reply_key(reply.get("request_id"))
            # Claude also echoes our answers to its own requests, which nobody waits on.
            if key is not None:
                self._replies.deliver(key, reply)
            return
        if kind == "control_request":
            self._on_request(message.get("request_id"), message.get("request") or {})
            return
        if kind == "control_cancel_request":
            if self._pending.pop(message.get("request_id"), None) is not None:
                self._emit("approval.resolved", request=message["request_id"], decision=None)
                self._settle()
            return
        if kind == "rate_limit_event":
            self._on_rate_limit(message.get("rate_limit_info") or {})
            return
        if kind == "command_lifecycle":
            self._on_lifecycle(message.get("command_uuid"), message.get("state"))
            return
        self._settle_workflows()
        parent = message.get("parent_tool_use_id")
        # A turn Claude started for a background task has no prompt to replay, and its first
        # other message is where it is known that none is coming. A replayed prompt means the
        # person started the turn, so a notice from before it started none and is dropped.
        # A background subagent can speak before the prompt, so its messages do not count.
        if kind == "user" and message.get("isReplay"):
            self._woke = [notice for notice in self._woke if notice[2]]
        elif not parent and kind in ("stream_event", "assistant", "result", "user"):
            self._wake()
        if parent:
            # Of a subagent's own traffic only its tool calls are shown, inside the call that
            # started it. Its answer arrives as that call's result.
            if kind == "assistant":
                self._on_assistant(message.get("message") or {}, parent)
            elif kind == "user":
                self._on_user(message)
            return
        if kind == "system":
            self._on_system(message)
        elif kind == "stream_event":
            self._on_stream(message)
        elif kind == "assistant":
            self._on_assistant(message.get("message") or {})
        elif kind == "user":
            self._on_user(message)
        elif kind == "result":
            self._on_result(message)

    def _on_lifecycle(self, item: str | None, state: str | None) -> None:
        """Logs the messages Claude has queued when the one called `item` joins or leaves them.

        Claude joins the messages it takes together into one prompt, so a message's replay
        cannot tell which of them left the queue.
        """
        starting = self._starting
        if starting is not None and item == starting[0]:
            if state == "queued" and self.turn is not None:
                # A turn of a background task got ahead of the prompt, which can be recalled now.
                self._steered.setdefault(item, starting[1])
            elif state in ("cancelled", "completed"):
                self._took(item)
        if state == "started" and self.turn is None:
            sent = {**dict([starting] if starting else []), **self._steered}
            if item in sent:
                self._taken[item] = self._worded(sent[item])
        elif state in ("cancelled", "completed"):
            self._taken.pop(item, None)
        if item not in self._steered:
            return
        if state != "queued":
            self._steered.pop(item)
            if item not in self._queued:
                return
            self._queued.remove(item)
        elif item in self._queued:
            return
        else:
            self._queued.append(item)
        messages = [{"item": held, "text": self._steered[held]} for held in self._queued]
        self._emit("queued", messages=messages)

    def _wake(self) -> None:
        """Marks the running turn as begun and logs the held notices as a user message of it."""
        self._begun = True
        if self.turn is None or not self._woke:
            return
        item, said = self._woke[0][0], "\n\n".join(text for _, text, _ in self._woke if text)
        self._woke = []
        if said:
            self._emit("message", turn=self.turn, item=item, role="user", text=said, origin="task")

    def _start_turn(self, turn: str | None) -> None:
        if self.turn is None:
            self.turn = turn or str(uuid.uuid4())
            self._interrupted = False
            self._begun = False
            self._pick_runs = self._picked
            self._effort_runs = self._effort_picked
            # Claude replays the prompt only once it has handled it, which waits for a compaction.
            prompt = "\n".join(self._taken.values())
            self._taken.clear()
            self._emit("turn.start", turn=self.turn, **({"prompt": prompt} if prompt else {}))
            self._settle()

    def _on_system(self, message: dict) -> None:
        subtype = message.get("subtype")
        if subtype == "init":
            # Claude sends `init` as each turn starts, before the prompt it takes.
            self._start_turn(message.get("uuid"))
            if not self._checked:
                self._checked = True
                self._check_capabilities(message)
            kinds = {}
            for kind, key in (("command", "slash_commands"), ("skill", "skills")):
                kinds.update(
                    {name: kind for name in message.get(key) or () if isinstance(name, str)}
                )
            self._kinds = kinds
            self._list_skills()
        elif subtype == "commands_changed":
            self._commands = message.get("commands") or []
            self._list_skills()
        elif subtype == "status":
            # Claude also changes its mode by itself, such as when a plan is approved.
            mode = message.get("permissionMode")
            if mode in config.PERMISSION_MODES and mode != self.mode.get("permission_mode"):
                self.mode = {"permission_mode": mode}
                self._resave()
        elif subtype == "task_started":
            task, item = message.get("task_id"), message.get("tool_use_id")
            if isinstance(task, str) and isinstance(item, str):
                self._task_items[task] = item
                self._list_tasks()
        elif subtype == "background_tasks_changed":
            self._listed = [task for task in message.get("tasks") or () if isinstance(task, dict)]
            self._list_tasks()
        elif subtype == "task_progress":
            self._on_workflow(message)
        elif subtype == "task_notification":
            # A workflow's agents run commands of their own, whose ends are no news to this session.
            if message.get("owned_by_subagent"):
                return
            self._on_workflow(message, ended=True)
            # A foreground call still waits for its result here, and the result reports its end.
            if message.get("tool_use_id") in self._tools:
                return
            item = message.get("uuid") or str(uuid.uuid4())
            self._woke.append((item, message.get("summary") or "", self.turn))
            # The prompt is replayed only after `init`, and it has to stay the turn's first message.
            if self._begun:
                self._wake()
        elif subtype == "compact_boundary":
            self._emit("notice", level="info", text="Claude compacted the conversation.")
        elif subtype == "api_retry":
            self._retrying = True
            error = message.get("error") or "the API failed"
            self._emit("notice", level="warning", text=f"Claude is retrying: {error}", retry=True)

    def _list_tasks(self) -> None:
        """Logs the background tasks Claude lists as running, when they changed.

        Claude can list a task before it says which tool call started it, so a task's `item`
        is None until then.
        """
        tasks = []
        for task in self._listed:
            if task.get("task_type") == WORKFLOW_TASK:
                continue
            started = task.get("start_time")
            tasks.append(
                {
                    "task_id": task.get("task_id"),
                    "item": self._task_items.get(task.get("task_id")),
                    "kind": BACKGROUND_KINDS.get(task.get("task_type"), "task"),
                    "title": task.get("description") or "",
                    "started": started / 1000 if isinstance(started, (int, float)) else None,
                }
            )
        if tasks != self._tasks:
            self._tasks = tasks
            self._emit("tasks", tasks=tasks)

    def _launch_workflow(self, item: str, args, result) -> None:
        """Follows the workflow the tool call `item` started, when its `result` says it did."""
        if not isinstance(result, dict) or result.get("taskType") != WORKFLOW_TASK:
            return
        labels = {m["id"]: m["label"] for m in self.models()}
        run = WorkflowRun(item, self.turn, result, args, time.time(), labels)
        # A resumed run keeps its id, and its card moves to the call that resumed it.
        before = [old for old in self._runs.values() if old.key == run.key]
        run.resumes(before[-1] if before else None)
        self._runs[item] = run
        self._draw_workflow(run)

    def _on_workflow(self, message: dict, ended: bool = False) -> None:
        """Logs where a background workflow stands after a message about its task."""
        run = self._runs.get(message.get("tool_use_id"))
        if run is None or run.ended is not None or message.get("task_id") != run.task:
            return
        listed = message.get("workflow_progress")
        run.take(listed)
        if ended:
            run.finish(message.get("status"), time.time())
            if run.status == "stopped" and run.outcome == STOPPED_BY_USER and run.name == CONVERGE:
                self._close_converge(run)
        if listed or ended or run.owes():
            self._draw_workflow(run)
        calls = message.get("workflow_agent_tool_calls")
        for call in calls if isinstance(calls, list) and not ended else ():
            text = run.now(call.get("index")) if isinstance(call, dict) else None
            if text and text != self._doing.get(run.item):
                self._doing[run.item] = text
                self._emit("workflow.now", turn=run.turn, item=run.item, run=run.key, text=text)

    def _close_converge(self, run: WorkflowRun) -> None:
        """Writes the stop of a converge the user stopped into its branch's run record.

        Claude itself writes it only in its next turn, which never comes once the session ends.
        Without a stop the board takes the run for a live one, or for one that died.
        """
        root = run.args.get("cwd")
        if not isinstance(root, str) or not root:
            return
        try:
            failed = stamp.write_converge(
                run.args,
                Path(root),
                "done",
                pid=run.args.get("ownerPid"),
                result={"stop": "stopped"},
            )
        except (OSError, ValueError):
            failed = 1
        if failed:
            self._emit("notice", level="error", text="Converge: Could not write the run record.")

    def _draw_workflow(self, run: WorkflowRun) -> None:
        fields = run.event()
        if fields != self._drawn.get(run.item):
            self._drawn[run.item] = fields
            self._emit("workflow", **fields)

    def _settle_workflows(self) -> None:
        """Logs how each completed workflow ended, once its run file says so."""
        for run in self._runs.values():
            if run.status != "completed" or run.settled:
                continue
            if run.settle():
                self._draw_workflow(run)
            elif time.time() - run.ended > OUTCOME_WAIT:
                run.settled = True

    def _list_skills(self) -> None:
        # A restricted Chat has no skills. Its empty list must not replace the task picker.
        if "--disable-slash-commands" not in self.claude:
            self._set_skills(_offered(self._commands, self._kinds))

    def _check_capabilities(self, init: dict) -> None:
        version = init.get("claude_code_version") or "this version"
        offered = init.get("capabilities")
        if not isinstance(offered, list):
            text = f"Claude Code {version} lists no capabilities, so Pullman cannot check it."
            self._emit("notice", level="warning", text=text)
            return
        for name, effect in CAPABILITIES.items():
            if name not in offered:
                text = f"Claude Code {version} lacks {name}, so {effect}."
                self._emit("notice", level="warning", text=text)

    def _on_stream(self, message: dict) -> None:
        event = message.get("event") or {}
        if event.get("type") == "message_start":
            self._message = (event.get("message") or {}).get("id")
            if self._retrying:
                self._retrying = False
                self._emit("retry.over", turn=self.turn)
        elif event.get("type") == "content_block_delta":
            delta = event.get("delta") or {}
            if delta.get("type") == "text_delta" and delta.get("text"):
                msg = message.get("api_message_id") or self._message
                item = f"{msg}:{event.get('index', 0)}"
                self._emit("message.delta", turn=self.turn, item=item, text=delta["text"])

    def _on_rate_limit(self, info: dict) -> None:
        # Each event may name only some windows, so the others keep their last reading.
        limits = {**self._limits, **_limits(info)}
        if limits != self._limits:
            self._limits = limits
            self._emit("usage", limits=limits)

    def _context_window(self) -> int | None:
        model = self._model or ""
        if model in self._windows:
            return self._windows[model]
        if not model:
            return max(self._windows.values(), default=None)
        return next((w for name, w in CONTEXT_WINDOWS.items() if model.startswith(name)), None)

    def _on_assistant(self, message: dict, parent: str | None = None) -> None:
        msg = message.get("id") or ""
        # Claude's own stand-in replies, such as a usage limit, come from no model.
        answered = not parent and message.get("model") not in (None, "<synthetic>")
        if answered and (self._pick_runs or self._effort_runs):
            self._picked = self._picked and not self._pick_runs
            self._effort_picked = self._effort_picked and not self._effort_runs
            self._pick_runs = self._effort_runs = False
            self._resave()
        # Claude sends a message's blocks one line each, all with the usage of the request, which
        # is how full the context is. A subagent's requests fill a context of its own.
        if not parent and msg not in self._blocks and isinstance(message.get("usage"), dict):
            self._model = message.get("model") or self._model
            last = _tokens(message["usage"])
            self._emit("usage", turn=self.turn, last=last, context_window=self._context_window())
        for block in message.get("content") or ():
            # Claude sends each block of a message on its own, in order, so a count is its index.
            index = self._blocks.get(msg, 0)
            self._blocks[msg] = index + 1
            kind = block.get("type")
            if kind == "text" and block.get("text") and not parent:
                item = f"{msg}:{index}"
                self._emit(
                    "message", turn=self.turn, item=item, role="assistant", text=block["text"]
                )
            elif kind == "tool_use" and block.get("name") != QUESTION_TOOL:
                tool = self._tool(block.get("name") or "", block.get("input") or {})
                if parent:
                    tool["parent"] = parent
                elif block["name"] == WORKFLOW_TOOL:
                    self._launching[block.get("id")] = (block.get("input") or {}).get("args")
                self._tools[block.get("id")] = tool
                self._emit("tool.start", turn=self.turn, item=block.get("id"), **tool)

    def _on_user(self, message: dict) -> None:
        content = (message.get("message") or {}).get("content")
        # Claude replays a prompt as it takes it, so a queued one shows where it ran.
        if message.get("isReplay"):
            # Messages Claude joins into one prompt are first replayed on their own, between two
            # turns and while still queued. Only the joined prompt runs.
            if self.turn is None and message.get("uuid") in self._queued:
                return
            self._start_turn(message.get("uuid"))
            self._took(message.get("uuid"))
            entry = conversations.entry_text(message)
            if entry is not None:
                item = message.get("uuid")
                self._emit("message", turn=self.turn, item=item, role="user", text=entry[1])
            self._wake()
            return
        for block in content if isinstance(content, list) else ():
            if isinstance(block, dict) and block.get("type") == "tool_result":
                self._tool_done(block, message)

    def _tool_done(self, block: dict, message: dict) -> None:
        item = block.get("tool_use_id")
        tool = self._tools.pop(item, None)
        if tool is None:
            return
        metas = message.get("tool_result_meta") or ()
        meta = next((m for m in metas if isinstance(m, dict) and m.get("id") == item), {})
        decision = (meta.get("permission_decision") or {}).get("decision")
        fields = _tool_end(tool, block, message.get("tool_use_result"), decision)
        self._emit("tool.end", turn=self.turn, item=item, **fields)
        if item in self._launching:
            args = self._launching.pop(item)
            self._launch_workflow(item, args, message.get("tool_use_result"))

    def _on_result(self, message: dict) -> None:
        failed = message.get("is_error") or message.get("subtype") != "success"
        aborted = str(message.get("terminal_reason") or "").startswith("aborted")
        status = "completed"
        if failed:
            status = "interrupted" if self._interrupted or aborted else "failed"
        total = message.get("total_cost_usd")
        usage: dict = {"turn": self.turn, "tokens": _tokens(message.get("usage"))}
        if isinstance(total, (int, float)):
            # Claude reports the conversation's cost so far, so a turn's cost is the difference.
            # A resume does not always restore the saved cost. A lower total was counted from zero.
            cost = total - self._cost if total >= self._cost else total
            usage.update(cost_usd=round(cost, 8), total_cost_usd=total)
            self._cost = total
        for model, used in (message.get("modelUsage") or {}).items():
            if isinstance(used, dict) and is_number(used.get("contextWindow")):
                self._windows[model] = int(used["contextWindow"])
        usage["context_window"] = self._context_window()
        self._emit("usage", **usage)
        error = None
        if status == "failed":
            errors = message.get("errors") or []
            error = message.get("result") or (errors[0] if errors else message.get("subtype"))
        with self._turn_lock:
            turn, self.turn = self.turn, None
            # A prompt Claude still has queued starts the next turn.
            if self._starting is not None and self._starting[0] not in self._queued:
                self._starting = None
        self._blocks.clear()
        # The state settles first, so a reader woken by `turn.end` already sees the session idle.
        self._settle()
        if turn is None:
            if error:
                self._emit("notice", level="error", text=str(error))
        else:
            fields = {"turn": turn, "status": status}
            if error:
                fields["error"] = str(error)
            self._emit("turn.end", **fields)

    def _on_request(self, request_id, request: dict) -> None:
        if request.get("subtype") != "can_use_tool" or not isinstance(request_id, str):
            what = request.get("subtype")
            error = {
                "subtype": "error",
                "request_id": request_id,
                "error": f"Pullman does not handle {what}",
            }
            self._send({"type": "control_response", "response": error})
            self._emit("notice", level="warning", text=f"Claude asked for {what}, declined.")
            return
        if self._decline_unparsed(request_id, request):
            return
        self._pending[request_id] = request
        name, given = request.get("tool_name") or "", request.get("input") or {}
        fields = {"request": request_id, "turn": self.turn, "item": request.get("tool_use_id")}
        if name == QUESTION_TOOL:
            questions = [
                {
                    "id": q.get("question"),
                    "header": q.get("header"),
                    "question": q.get("question"),
                    "options": [question_option(o) for o in q.get("options") or ()],
                    "other": True,
                    "secret": False,
                    "multiple": bool(q.get("multiSelect")),
                }
                for q in given.get("questions") or ()
            ]
            title = questions[0]["header"] if questions else ""
            fields.update(kind="question", title=title, questions=questions)
            fields["choices"] = ["accept", "decline"]
        else:
            # The call's own `tool.start` came first, and it knows the subagent that made it.
            tool = self._tools.get(request.get("tool_use_id")) or self._tool(name, given)
            kind = tool["kind"] if tool["kind"] in ("command", "file_change") else "permissions"
            fields.update(tool, kind=kind)
            if kind == "permissions":
                fields["permissions"] = {"tool": name, "input": given}
            rules = _session_rules(request)
            fields["choices"] = [d for d in DECISIONS if rules or d != "accept_session"]
            if rules:
                fields["scope"] = _session_scope(rules)
            # Claude's own words for what a command does. Other tools carry no such words.
            if name == "Bash" and given.get("description"):
                fields["description"] = str(given["description"])
        reason = request.get("decision_reason")
        if reason:
            fields["reason"] = str(reason)
        self._emit("approval.request", **fields)
        self._settle()

    def _decline_unparsed(self, request_id: str, request: dict) -> bool:
        """Declines the turn's first command Claude Code could not parse, unasked.

        Returns whether it did.
        """
        reason = str(request.get("decision_reason") or "")
        if not reason.startswith(UNPARSED_COMMAND) or self._declined_turn == self.turn:
            return False
        self._declined_turn = self.turn
        answer = {"behavior": "deny", "message": UNPARSED_DECLINE}
        response = {"subtype": "success", "request_id": request_id, "response": answer}
        self._send({"type": "control_response", "response": response})
        text = "Declined a command Claude Code could not parse, so Claude sends it again plainly."
        if DELETES.search(str((request.get("input") or {}).get("command") or "")):
            text += " It may delete something, which Claude was told to ask you about."
        self._emit("notice", level="info", text=text)
        return True

    def _tool(self, name: str, given: dict, written: dict | None = None) -> dict:
        """Returns a tool call's `kind`, `title` and details.

        `written` is the call's result from a transcript, which holds what a `Write` replaced.
        """
        if name == "Bash":
            return {"kind": "command", "title": given.get("command") or "", "cwd": str(self.cwd)}
        if name in EDIT_TOOLS:
            path = given.get("file_path") or given.get("notebook_path") or ""
            return {
                "kind": "file_change",
                "title": path,
                "changes": [self._change(name, path, given, written)],
            }
        if name.startswith("mcp__"):
            _, server, tool = (name.split("__", 2) + ["", ""])[:3]
            return {"kind": "mcp", "title": f"{server}/{tool}"}
        if name in ("WebSearch", "WebFetch"):
            return {"kind": "web_search", "title": given.get("query") or given.get("url") or ""}
        if name in ("Task", "Agent"):
            return {"kind": "agent", "title": given.get("description") or name}
        subject = next((given[k] for k in TOOL_SUBJECTS if isinstance(given.get(k), str)), "")
        return {"kind": "tool", "title": f"{name} {subject}".strip()}

    def _change(self, name: str, path: str, given: dict, written: dict | None = None) -> dict:
        """Returns a file change with its diff and line counts, where the tool's input has them.

        Claude's edits name the text they replace, not its lines, so an edit's hunks count lines
        from the start of that text.
        """
        change = {"path": path, "change": EDIT_TOOLS[name]}
        if name == "Edit":
            diff = unified_diff(
                str(given.get("old_string") or ""), str(given.get("new_string") or "")
            )
        elif name == "MultiEdit":
            edits = [e for e in given.get("edits") or () if isinstance(e, dict)]
            diff = "".join(
                unified_diff(str(e.get("old_string") or ""), str(e.get("new_string") or ""))
                for e in edits
            )
        elif name == "Write" and written is not None:
            before = written.get("originalFile")
            if isinstance(before, str):
                change["change"] = "update"
                if len(before) > DIFF_READ_LIMIT:
                    return change
            diff = unified_diff(before or "", str(given.get("content") or ""))
        elif name == "Write":
            target = self.cwd / path if self.cwd and path else None
            before = ""
            if target is not None and target.exists():
                change["change"] = "update"
                before = _readable(target)
                if before is None:
                    return change
            diff = unified_diff(before, str(given.get("content") or ""))
        else:
            return change
        return counted_change(change, diff)


def _tool_end(tool: dict, block: dict, result, decision: str | None) -> dict:
    """Returns the `tool.end` fields of `tool` from its `tool_result` block.

    `result` is Claude's `tool_use_result` for the call, and `decision` the permission
    decision on it.
    """
    if decision == "reject":
        status = "declined"
    else:
        status = "failed" if block.get("is_error") else "completed"
    fields = {**tool, "status": status}
    if tool["kind"] == "command":
        output = _text_of(block.get("content"))
        fields.update(exit_code=0 if status == "completed" else _exit_code(output), output=output)
    elif tool["kind"] == "agent":
        # The result also holds the agent's id and usage. Its `content` is the answer alone.
        answer = result.get("content") if isinstance(result, dict) else None
        output = _text_of(answer) if answer else _text_of(block.get("content"))
        if output:
            fields["output"] = output
        launched = isinstance(result, dict) and result.get("status") in AGENT_LAUNCHED
        if launched and status == "completed":
            fields["background"] = True
    return fields


def _readable(path: Path) -> str | None:
    """Returns a text file's content, or None when it is too large, not text or unreadable."""
    try:
        if path.stat().st_size > DIFF_READ_LIMIT:
            return None
        return path.read_text(encoding="utf-8")
    except (OSError, UnicodeDecodeError):
        return None


def _session_rules(request: dict) -> list[dict]:
    """Returns the rules Claude suggests to allow a tool for the rest of the session.

    Only rules and directories are taken, never a change of permission mode, and they are kept
    to the session rather than written to a settings file.
    """
    return [
        {**rule, "destination": "session"}
        for rule in request.get("permission_suggestions") or ()
        if isinstance(rule, dict) and rule.get("type") in ("addRules", "addDirectories")
    ]


def _session_scope(rules: list[dict]) -> str:
    """Returns what `rules` allow, in short: the commands or tools they name, then the folders."""
    named = [
        # A rule ending in `:*` allows every command starting with what comes before it.
        (r.get("ruleContent") or "").removesuffix(":*") or r.get("toolName") or ""
        for rule in rules
        if rule.get("type") == "addRules"
        for r in rule.get("rules") or ()
        if isinstance(r, dict)
    ]
    dirs = [
        d
        for rule in rules
        if rule.get("type") == "addDirectories"
        for d in rule.get("directories") or ()
    ]
    return ", ".join(x for x in (*named, *dirs) if x)


def _answer(request: dict, decision: str, answers: dict | None) -> dict:
    """Returns the `can_use_tool` answer Claude expects for `decision`."""
    given = request.get("input") or {}
    accepted = decision in ("accept", "accept_session")
    if request.get("tool_name") == QUESTION_TOOL:
        if not accepted:
            return {"behavior": "deny", "message": "The user declined to answer."}
        if not isinstance(answers, dict) or not answers:
            raise AgentError("an answer to a question needs answers")
        picked = {
            str(key): value if isinstance(value, str) else ", ".join(map(str, value))
            for key, value in answers.items()
        }
        return {"behavior": "allow", "updatedInput": {**given, "answers": picked}}
    if decision == "accept":
        return {"behavior": "allow", "updatedInput": given}
    if decision == "accept_session":
        rules = _session_rules(request)
        if not rules:
            raise AgentError("Claude offers no rule to allow this for the session")
        return {"behavior": "allow", "updatedInput": given, "updatedPermissions": rules}
    if decision == "decline":
        return {"behavior": "deny", "message": "The user declined this."}
    return {"behavior": "deny", "message": "The user declined this and stopped.", "interrupt": True}


def list_models(claude: list[str], timeout: float = START_TIMEOUT) -> list[dict]:
    """Returns the models Claude offers, asked without a conversation."""
    with _asking(claude, timeout) as ask:
        return _models(ask({"subtype": "initialize", "hooks": None}))


def list_efforts(
    claude: list[str], timeout: float = START_TIMEOUT
) -> tuple[dict[str, list[str]], dict[str, str] | None]:
    """Returns the effort levels of each model Claude offers, and the one each runs at by itself.

    Asked without a conversation. A model whose own level Claude does not tell is left out of the
    second, which is None when Claude stopped answering before it was complete.
    """
    with _asking(claude, timeout) as ask:
        info = ask({"subtype": "initialize", "hooks": None})
        listed = efforts_of(info)
        try:
            return listed, _default_efforts(ask, info)
        except AgentError:
            return listed, None


def _default_efforts(ask: Callable[[dict], dict], info: dict) -> dict[str, str]:
    """Switches Claude to each model of its `initialize` answer and reads the level it applies.

    The model decides that level together with the user's settings, so neither tells it alone.
    The empty name holds the level of the model the user's settings pick, which a launch without
    `--model` runs. The `default` entry can be another model.
    """

    def level() -> str | None:
        try:
            applied = ask({"subtype": "get_settings"}).get("applied")
        except _RefusedError:
            return None
        named = efforts.levels([applied.get("effort")]) if isinstance(applied, dict) else []
        return named[0] if named else None

    # Claude is on the model the user's settings pick only until the first `set_model`.
    own = level()
    found = {"": own} if own else {}
    for model in info.get("models") or ():
        if not isinstance(model, dict) or not efforts.levels(model.get("supportedEffortLevels")):
            continue
        try:
            ask({"subtype": "set_model", "model": model.get("value")})
        except _RefusedError:
            continue
        value = level()
        for name in _model_names(model):
            if name and value:
                found.setdefault(name, value)
    return found


class _RefusedError(AgentError):
    """Claude answered a request with an error, and still takes the next one."""


@contextlib.contextmanager
def _asking(claude: list[str], timeout: float) -> Iterator[Callable[[dict], dict]]:
    """Starts Claude only to answer control requests, saving no conversation.

    Yields a function that sends one request and returns its answer. All of them share `timeout`.
    """
    proc = start_child([*claude, *STREAM_FLAGS, "--no-session-persistence"], None)
    stderr: collections.deque[str] = collections.deque(maxlen=20)
    threading.Thread(target=drain, args=(proc, stderr), daemon=True).start()
    pipe = Pipe(proc)
    deadline = time.monotonic() + timeout
    numbers = itertools.count(1)

    def ask(request: dict) -> dict:
        asked = f"pullman-models-{next(numbers)}"
        try:
            line = {"type": "control_request", "request_id": asked, "request": request}
            JsonLines(pipe).send(json.dumps(line))
            while True:
                message = json.loads(pipe.until(b"\n", deadline))
                if not isinstance(message, dict) or message.get("type") != "control_response":
                    continue
                reply = message.get("response") or {}
                if reply.get("request_id") == asked:
                    break
        except TimeoutError:
            raise AgentError("Claude did not list its models in time") from None
        except (EOFError, OSError, ValueError):
            raise AgentError(
                last_words(proc, stderr, "Claude exited before listing its models")
            ) from None
        if reply.get("subtype") != "success":
            raise _RefusedError(f"Claude refused to list its models: {reply.get('error')}")
        return reply.get("response") or {}

    try:
        yield ask
    finally:
        end_child(proc)


def _host_command() -> list[str]:
    module = f"{__package__}.agenthost"
    if not sys.flags.isolated:
        return [sys.executable, "-m", module]
    # -I ignores PYTHONPATH. Give the host just this board's package root.
    boot = (
        "import runpy, sys; sys.path.insert(0, sys.argv.pop(1)); "
        "runpy.run_module(sys.argv.pop(1), run_name='__main__', alter_sys=True)"
    )
    return [sys.executable, "-I", "-c", boot, str(restart.home()), module]


def _host_env() -> dict[str, str]:
    """Returns the environment a host starts with, which finds this package wherever it runs."""
    env = dict(os.environ)
    env[HOST_PYTHONPATH] = env.get("PYTHONPATH", "")
    root = str(Path(__file__).resolve().parent.parent)
    env["PYTHONPATH"] = os.pathsep.join(p for p in (root, env[HOST_PYTHONPATH]) if p)
    return env


class ClaudeDriver:
    """The board's handle on one Claude session, whose conversation runs in its host process."""

    agent = agents.CLAUDE

    def __init__(
        self,
        session: str,
        *,
        claude: tuple[str, ...] | list[str] = CLAUDE_ARGV,
        host_argv: list[str] | None = None,
        listener: Listener | None = None,
        timeout: float = REQUEST_TIMEOUT,
    ):
        self.session = checked_session(session)
        self.claude = list(claude)
        self.host_argv = list(host_argv or _host_command())
        self.listener = listener
        self.timeout = timeout
        self.conversation: str | None = None
        self._state = "exited"
        self._info: dict = {}
        self._sock: socket.socket | None = None
        self._write_lock = threading.Lock()
        self._replies = Replies()

    @classmethod
    def rejoin(cls, session: str, **kwargs) -> ClaudeDriver:
        """Joins the host `session` still runs, never starting one.

        A session whose host is gone reads as `exited`, and its log says so too.
        """
        driver = cls(session, **kwargs)
        if not driver._attach():
            settle_exited(session)
        return driver

    @classmethod
    def reattach(cls, session: str, **kwargs) -> ClaudeDriver:
        """Joins the host `session` still runs, or resumes its conversation in a new host."""
        meta = load_meta(session)
        if meta.get("agent") != agents.CLAUDE or not meta.get("conversation"):
            raise AgentError(f"{session} holds no Claude conversation to reattach to")
        driver = cls(session, **kwargs)
        picks = (meta.get("model"), meta.get("mode"), meta.get("effort"))
        try:
            driver.open(Path(meta["cwd"]), meta["conversation"], *picks)
        except AgentError:
            # The caller never receives this driver, so its connection would outlive the board.
            driver.detach()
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
        check_conversation(conversation)
        check_model(model)
        if effort:
            check_level(effort)
        wanted = check_mode(mode or {})
        if self._attach():
            if conversation and conversation != self.conversation:
                raise AgentError(f"{self.session} already holds {self.conversation}, stop it first")
            if model and model != self._info.get("model"):
                self.set_model(model)
            if wanted and wanted != self._info.get("mode"):
                self.set_mode(wanted)
            if effort and effort != self._info.get("effort"):
                self.set_effort(effort)
            return self.conversation or ""
        self._start_host(Path(cwd), conversation, model, mode, effort)
        if not self._attach():
            raise AgentError("the Claude host started but cannot be reached")
        return self.conversation or ""

    def send(self, text: str, skill: str | None = None) -> dict | None:
        return self._call("send", text=text, skill=skill)

    def steer(self, text: str) -> None:
        self._call("steer", text=text)

    def unqueue(self, item: str) -> None:
        self._call("unqueue", item=item)

    def interrupt(self) -> None:
        self._call("interrupt")

    def background(self) -> None:
        self._call("background")

    def stop_workflow(self, item: str) -> None:
        self._call("stop_workflow", item=item)

    def stop_task(self, item: str) -> None:
        self._call("stop_task", item=item)

    def approve(self, request: str, decision: str, answers: dict | None = None) -> None:
        self._call("approve", request=request, decision=decision, answers=answers)

    def set_model(self, model: str | None) -> None:
        check_model(model)
        self._call("set_model", model=model)
        self._read_unsaved()

    def set_effort(self, effort: str | None) -> None:
        self._call("set_effort", effort=effort)
        self._read_unsaved()

    def set_mode(self, mode: dict) -> None:
        check_mode(mode)
        self._call("set_mode", mode=mode)
        self._read_unsaved()

    def models(self) -> list[dict]:
        if self._sock is not None:
            return self._call("models")
        return list_models(self.claude, self.timeout)

    def detach(self) -> None:
        sock, self._sock = self._sock, None
        if sock is not None:
            # `close` alone waits for the reader's `makefile`, so the host would go on sending.
            with contextlib.suppress(OSError):
                sock.shutdown(socket.SHUT_RDWR)
            sock.close()
        self._replies.fail_all({"error": "detached from the Claude host"})

    def stop(self, hand_over: bool = False) -> None:  # noqa: ARG002 - it always does
        """Ends the conversation's Claude and waits for its host to exit.

        Another process may resume the conversation once this returns, so Claude must be gone.
        """
        if self._sock is not None or self._attach():
            with contextlib.suppress(AgentError):
                self._call("stop")
        self.detach()
        self._state = "exited"
        if not self._host_gone(STOP_GRACE + DRAIN_GRACE):
            raise AgentError(f"the Claude host of {self.session} did not exit")

    def history(self, after: int = 0) -> list[dict]:
        return LiveTail(log_path(self.session)).read(after)

    def state(self) -> str:
        return self._state

    def outdated(self) -> bool:
        """Whether the attached host runs other code than the board's package.

        That is a host started from another folder, as before `pullman restart --from`, or one
        whose files changed since it loaded them. Such a host refuses commands added since it
        started, until the session restarts.
        """
        if self._sock is None:
            return False
        home = self._info.get("home")
        return home != str(restart.home()) or code_changed(self._info.get("code"))

    def host_commands(self) -> list[str] | None:
        """Returns the page's commands the attached host takes, or None when none is attached.

        A host that names none predates the list, and so every command checked against it.
        """
        if self._sock is None:
            return None
        commands = self._info.get("commands")
        return list(commands) if isinstance(commands, list) else []

    def host_pid(self) -> int | None:
        """Returns the pid of the host this driver is attached to, or None."""
        pid = self._info.get("pid")
        return pid if self._sock is not None and isinstance(pid, int) else None

    # -- the host -------------------------------------------------------------

    def check_host(self) -> None:
        """Raises `AgentError` when a new host could not load its code.

        Asked before a working host is ended, so broken code on disk does not end its session.
        """
        try:
            proc = subprocess.run(  # noqa: S603 - argv chosen by the board, never the page
                [*self.host_argv, "--help"],
                capture_output=True,
                text=True,
                cwd=socket_path(self.session).parent,
                env=_host_env(),
                timeout=START_TIMEOUT,
                check=False,
            )
        except (OSError, subprocess.SubprocessError) as exc:
            raise AgentError(f"the Claude host's code could not be tried: {exc}") from exc
        if proc.returncode != 0:
            said = proc.stderr.strip().splitlines() or ["no reason given"]
            raise AgentError(f"the Claude host's code fails to load: {said[-1]}")

    def _start_host(
        self,
        cwd: Path,
        conversation: str | None,
        model: str | None,
        mode: dict | None,
        effort: str | None,
    ) -> None:
        """Starts the session's host and waits until it runs Claude or says why it cannot."""
        sock_path = socket_path(self.session)
        sock_path.parent.mkdir(parents=True, exist_ok=True)
        argv = [
            *self.host_argv,
            *("--state-dir", str(todos.state_dir().absolute()), "--session", self.session),
            *("--cwd", str(cwd.absolute()), "--claude", json.dumps(self.claude)),
            *("--timeout", str(self.timeout)),
        ]
        if conversation:
            argv += ["--conversation", conversation]
        if model:
            argv += ["--model", model]
        if effort:
            argv += ["--effort", effort]
        if mode:
            argv += ["--mode", json.dumps(mode)]
        with open(sock_path.with_suffix(".host.log"), "ab") as errors:
            try:
                proc = subprocess.Popen(  # noqa: S603 - argv chosen by the board, never the page
                    argv,
                    stdin=subprocess.DEVNULL,
                    stdout=subprocess.PIPE,
                    stderr=errors,
                    # `python -m` puts its cwd ahead of `PYTHONPATH`, so a `pullman/` folder in
                    # the session's directory would replace the board's package in the host.
                    cwd=sock_path.parent,
                    env=_host_env(),
                    start_new_session=True,
                )
            except OSError as exc:
                raise AgentError(f"could not start the Claude host: {exc.strerror or exc}") from exc
        # Reaps the host whenever it exits, so it never lingers as a zombie of the board.
        threading.Thread(target=proc.wait, daemon=True).start()
        try:
            said = _first_line(proc.stdout, START_TIMEOUT + self.timeout)
        finally:
            proc.stdout.close()
        if said.startswith("ready "):
            return
        if said:
            raise AgentError(said.removeprefix("error: "))
        proc.kill()
        raise AgentError("the Claude host did not start in time")

    def _host_gone(self, timeout: float) -> bool:
        """Waits up to `timeout` seconds for the session's host to let go of its lock."""
        deadline = time.monotonic() + timeout
        while True:
            held = hold_lock(lock_path(self.session))
            if held is not None:
                held.close()
                return True
            if time.monotonic() >= deadline:
                return False
            time.sleep(0.05)

    def _attach(self) -> bool:
        """Connects to the session's host. False when no host runs."""
        if self._sock is not None:
            return True
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        try:
            sock.connect(str(socket_path(self.session)))
        except OSError:
            sock.close()
            return False
        self._sock = sock
        threading.Thread(target=self._read, args=(sock,), daemon=True).start()

        def take_state(reply: dict) -> None:
            # Runs on the reader thread, so a `state` event that follows the answer wins.
            result = reply.get("result")
            if isinstance(result, dict):
                self._state = result.get("state") or "exited"

        try:
            info = self._call("attach", on_reply=take_state)
        except AgentError:
            self.detach()
            return False
        self._info = info
        self.conversation = info.get("conversation")
        self._copy_unsaved(info)
        return True

    def _read_unsaved(self) -> None:
        """Copies the settings the host could not save, so the board does not read the old ones."""
        # The host already took the setting, so a failure here must not read as a refusal.
        with contextlib.suppress(AgentError):
            self._copy_unsaved(self._call("info"))

    def _copy_unsaved(self, message: dict) -> None:
        # A host on older code sends no `unsaved`.
        if unsaved := message.get("unsaved"):
            copy_unsaved_meta(self.session, *unsaved)

    def _call(self, command: str, on_reply=None, **args):
        """Sends `command` to the host and returns its answer. A refusal raises `AgentError`."""
        sock = self._sock
        if sock is None:
            raise AgentError("no conversation is open")
        number, waiter = self._replies.open(on_reply)
        line = json.dumps({"id": number, "command": command, **args}) + "\n"
        try:
            with self._write_lock:
                sock.sendall(line.encode())
        except OSError as exc:
            self._replies.drop(number)
            raise AgentError("the Claude host is gone") from exc
        # The host waits on Claude for up to `timeout` itself, and `stop` waits for it to exit.
        reply = self._replies.wait(number, waiter, 2 * self.timeout + STOP_GRACE)
        if reply is None:
            raise AgentError(f"the Claude host did not answer {command} in time")
        if "error" in reply:
            refusal = WrongTurn if reply.get("wrong_turn") else AgentError
            raise refusal(str(reply["error"]))
        return reply.get("result")

    def _read(self, sock: socket.socket) -> None:
        reason = "the Claude host exited"
        with sock.makefile("rb") as lines:
            try:
                while line := lines.readline(WIRE_LIMIT + 1):
                    if len(line) > WIRE_LIMIT:
                        reason = "the Claude host sent more at once than the board reads"
                        break
                    try:
                        message = json.loads(line)
                    except (ValueError, RecursionError):
                        continue
                    if isinstance(message, dict):
                        self._on_message(sock, message)
            except OSError:
                pass
        if sock is self._sock:
            self._sock = None
            sock.close()
            self._replies.fail_all({"error": reason})
            self._state = "exited"

    def _on_message(self, sock: socket.socket, message: dict) -> None:
        if sock is not self._sock:
            # A line still in flight on a connection `detach` dropped.
            return
        self._copy_unsaved(message)
        event, held = message.get("event"), message.get("held")
        log = shared_log(log_path(self.session))
        if isinstance(held, list):
            log.copy(held)
        if isinstance(event, dict):
            if held is None:
                # The host has written everything up to this event.
                with log.lock:
                    log.written(event.get("seq", 0))
            if event.get("type") == "state":
                self._state = event.get("state") or self._state
            if self.listener is not None:
                # A listener's failure is its own.
                with contextlib.suppress(Exception):
                    self.listener(event)
        elif isinstance(message.get("id"), int):
            self._replies.deliver(message["id"], message)


def _first_line(stream, timeout: float) -> str:
    """Returns the first line `stream` gives within `timeout`, or what came before it ends."""
    deadline = time.monotonic() + timeout
    fd, data = stream.fileno(), b""
    while b"\n" not in data:
        if not ready(fd, select.POLLIN, deadline):
            break
        chunk = os.read(fd, 4096)
        if not chunk:
            break
        data += chunk
    return data.decode(errors="replace").partition("\n")[0].strip()
