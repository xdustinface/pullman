"""Decides when a running session may be restarted onto a newly switched account.

A running agent keeps its old login until relaunched, so a session is relaunched on its
conversation only once provably at rest. Silence is not rest: a build prints nothing for minutes.
"""

from __future__ import annotations

import contextlib
import json
import os
import re
import subprocess
import threading
import time
from pathlib import Path
from typing import NamedTuple

from . import agents, attention, conversations, sessions, todos
from .accounts import claude
from .agent_driver import BUSY_STATES, is_number, last_turn, newest_held
from .providers import write_json
from .providers.processes import subtree_pids

# Verdicts: relaunch now, wait, nothing to do (no agent running), or never movable.
MOVE = "move"
WAIT = "wait"
DONE = "done"
LEAVE = "leave"

# Why a move started: an account switch, or a macOS login that has since ended.
ACCOUNT = "account"
LOGIN = "login"

# How long a session cut off by an ended login may leave its transcript untouched
# before it counts as stuck. Without the network its turn can never finish.
LOGIN_STUCK_SECONDS = 900.0

SHOWN_AFTER_FINISH_SECONDS = 600.0

# Sessions being restarted right now. Anything that types into a session checks
# this first, since a prompt sent mid-restart is lost yet reported as sent.
_moving: set[str] = set()
_moving_lock = threading.Lock()

# The account switch, the workflow poll and the move thread all read-modify-write
# the record. Without the lock a stale writer would restore the old record.
_record_lock = threading.Lock()


def claim(name: str) -> bool:
    """Marks a session as being moved. Returns False if it already is."""
    with _moving_lock:
        if name in _moving:
            return False
        _moving.add(name)
        return True


def release(name: str) -> None:
    with _moving_lock:
        _moving.discard(name)


def in_progress() -> bool:
    """Whether a background account move or a retry still owns a session."""
    with _moving_lock:
        return bool(_moving)


def is_moving(name: str) -> bool:
    with _moving_lock:
        return name in _moving


def _path() -> Path:
    return todos.state_dir() / "account-move.json"


def _write(record: dict) -> None:
    with contextlib.suppress(OSError):
        write_json(_path(), record)


def _read() -> dict | None:
    try:
        record = json.loads(_path().read_text("utf-8"))
    except (OSError, ValueError):
        return None
    if not isinstance(record, dict) or not isinstance(record.get("sessions"), list):
        return None
    return record


def _named(accounts: dict[str, str]) -> str:
    """Returns the accounts a move goes to in one phrase, since it can hold both agents'."""
    return " and ".join(accounts[agent] for agent in sorted(accounts) if accounts[agent])


def begin(
    account: str, names: list[str], now: float | None = None, agent: str = agents.CLAUDE
) -> None:
    """Starts moving `names`, sessions of `agent`, onto `account`.

    Replaces any earlier move of that agent's sessions, and keeps the other agent's going.
    """
    with _record_lock:
        record = _read()
        kept: dict[str, str] = {}
        accounts = {agent: account}
        if record is not None and not record.get("finished_at"):
            ran = record.get("agents", {})
            kept = {n: ran.get(n, agents.CLAUDE) for n in record["sessions"]}
            kept = {n: a for n, a in kept.items() if a != agent and n not in names}
            before = record.get("accounts", {})
            accounts |= {a: before[a] for a in set(kept.values()) if a in before}
        sessions_owed = sorted({*names, *kept})
        _write(
            {
                "reason": ACCOUNT,
                "account": _named(accounts),
                "accounts": accounts,
                "agents": kept | dict.fromkeys(names, agent),
                "at": time.time() if now is None else now,
                "total": len(sessions_owed),
                "sessions": sessions_owed,
                "cut_off": [n for n in (record or {}).get("cut_off", []) if n in kept],
                "login_at": record.get("login_at") if kept else None,
                "login_settled": record.get("login_settled", []) if kept else [],
                "login_owed": [n for n in (record or {}).get("login_owed", []) if n in kept],
                "moved": [],
                "done": [],
                "left": [],
                "finished_at": None,
            }
        )


def owe_restart(names: list[str], login_at: float, now: float | None = None) -> list[str]:
    """Owes a restart to each of `names` left over from an earlier login. Returns those added.

    Joins a move in progress. A session this login already settled is not added again,
    or a restart that failed would be retried on every pass.
    """
    with _record_lock:
        record = _read()
        running = record is not None and not record.get("finished_at")
        # Carried over, since the next move replaces a finished record and its lists.
        settled: set[str] = set()
        if record is not None and record.get("login_at") == login_at:
            settled |= set(record.get("login_settled", []))
            settled |= set(record.get("moved", [])) | set(record.get("done", []))
            settled |= {entry["name"] for entry in record.get("left", [])}
        owed = set(record["sessions"]) if running else set()
        added = sorted(set(names) - settled - owed)
        if not added:
            return []
        if running:
            record["sessions"] = sorted(owed | set(added))
            record["total"] = record.get("total", 0) + len(added)
            record["login_at"] = login_at
            record["login_settled"] = sorted(settled)
            record["login_owed"] = sorted({*record.get("login_owed", []), *added})
        else:
            record = {
                "reason": LOGIN,
                "account": None,
                "login_at": login_at,
                "login_settled": sorted(settled),
                "login_owed": added,
                "at": time.time() if now is None else now,
                "total": len(added),
                "sessions": added,
                "moved": [],
                "done": [],
                "left": [],
                "finished_at": None,
            }
        _write(record)
        return added


def _switch_path(agent: str = agents.CLAUDE) -> Path:
    suffix = "" if agent == agents.CLAUDE else f"-{agent}"
    return todos.state_dir() / f"account-switch{suffix}.json"


def _read_switch(agent: str = agents.CLAUDE) -> dict | None:
    try:
        record = json.loads(_switch_path(agent).read_text("utf-8"))
    except (OSError, ValueError):
        return None
    if not isinstance(record, dict) or not isinstance(record.get("at"), int | float):
        return None
    return record


def record_switch(
    account: str, previous: str | None, now: float | None = None, agent: str = agents.CLAUDE
) -> None:
    """Records a switch to `account`. An `agent` started before it still runs on `previous`."""
    with _record_lock, contextlib.suppress(OSError):
        write_json(
            _switch_path(agent),
            {
                "account": account,
                "previous": previous,
                "at": time.time() if now is None else now,
                "revived": [],
            },
        )


def last_switch(agent: str = agents.CLAUDE) -> dict | None:
    """Returns the latest switch of `agent`'s account the board knows of, or None."""
    return _read_switch(agent)


def adopt_switch(
    at: float, account: str | None, names: list[str], agent: str = agents.CLAUDE
) -> bool:
    """Takes on a switch this board did not make.

    Only a switch newer than the board's own record counts, since a board's own switch is
    stored for every board before the board records it. `names` are owed a move onto `account`.
    Returns whether the switch was new.
    """
    with _record_lock:
        own = _read_switch(agent)
        if own is not None and at <= own["at"]:
            return False
        with contextlib.suppress(OSError):
            write_json(
                _switch_path(agent),
                {
                    "account": account,
                    "previous": own.get("account") if own else None,
                    "at": at,
                    "outside": True,
                    "revived": [],
                },
            )
    begin(account, names, agent=agent)
    return True


def owe_revival(
    names: list[str], now: float | None = None, agent: str = agents.CLAUDE
) -> list[str]:
    """Owes a move to sessions the usage limit cut off on the account switched away from.

    Each session is owed one at most once per switch, so a pool with no account left to run
    on never restarts it in a loop. Joins a move in progress. Returns the sessions added.
    """
    with _record_lock:
        switch = _read_switch(agent)
        if switch is None:
            return []
        revived = set(switch.get("revived") or [])
        added = sorted(set(names) - revived)
        if not added:
            return []
        switch["revived"] = sorted(revived | set(added))
        with contextlib.suppress(OSError):
            write_json(_switch_path(agent), switch)
        record = _read()
        if record is not None and not record.get("finished_at"):
            owed = set(record["sessions"])
            record["sessions"] = sorted(owed | set(added))
            record["total"] = record.get("total", 0) + len(set(added) - owed)
            record["cut_off"] = sorted({*record.get("cut_off", []), *added})
            record["agents"] = record.get("agents", {}) | dict.fromkeys(added, agent)
            record["accounts"] = record.get("accounts", {}) | {agent: switch.get("account")}
            record["account"] = _named(record["accounts"])
        else:
            record = {
                "reason": ACCOUNT,
                "account": switch.get("account"),
                "accounts": {agent: switch.get("account")},
                "agents": dict.fromkeys(added, agent),
                "at": time.time() if now is None else now,
                "total": len(added),
                "sessions": added,
                "cut_off": added,
                "moved": [],
                "done": [],
                "left": [],
                "finished_at": None,
            }
        _write(record)
        return added


def note_unprompted(name: str) -> None:
    """Records that a revived session restarted but the prompt it was sent did not land.

    The prompt tells it to carry on after a usage limit.
    """
    with _record_lock:
        record = _read()
        if record is None:
            return
        record["unprompted"] = sorted({*record.get("unprompted", []), name})
        _write(record)


def pending() -> dict | None:
    """Returns the move in progress, or one that finished recently enough to report."""
    record = _read()
    if record is None:
        return None
    finished = record.get("finished_at")
    if finished and time.time() - float(finished) > SHOWN_AFTER_FINISH_SECONDS:
        return None
    return record


def settle(moved: list[str] = (), done: list[str] = (), left: dict[str, str] | None = None) -> None:
    """Takes sessions off the move, recording how each one ended."""
    with _record_lock:
        _settle(moved, done, left or {})


def _settle(moved: list[str], done: list[str], left: dict[str, str]) -> None:
    record = _read()
    if record is None:
        return
    gone = set(moved) | set(done) | set(left)
    if not gone & set(record["sessions"]):
        return
    record["sessions"] = [n for n in record["sessions"] if n not in gone]
    already = record.get("moved", [])
    record["moved"] = [*already, *[n for n in moved if n not in already]]
    finished = record.get("done", [])
    record["done"] = [*finished, *[n for n in done if n not in finished]]
    record["left"] = [
        *record.get("left", []),
        *[{"name": n, "reason": why} for n, why in left.items()],
    ]
    if not record["sessions"]:
        record["finished_at"] = time.time()
    _write(record)


# Only the transcript's tail is read. An entry larger than this yields "cannot tell",
# which leaves the session alone.
TRANSCRIPT_TAIL_BYTES = 1 << 20

# `stop_sequence` marks a dangling turn Claude closed itself. Any other stop reason,
# or none, is a turn still going.
TURN_CLOSED = frozenset({"end_turn", "stop_sequence"})

# User entries a local slash command such as `/model` files. The model never answers them.
_LOCAL_COMMAND_PREFIXES = (
    "<command-name>",
    "<local-command-stdout>",
    "<local-command-stderr>",
    "<local-command-caveat>",
)

# The user entry filed on Esc. It closes the turn it lands in, and covers both the
# "by user]" and "by user for tool use]" forms.
_INTERRUPTED = "[Request interrupted by user"


def _user_text(message: dict) -> str:
    """Returns the text a user entry opens with, or "" when it opens with something else."""
    content = message.get("content")
    if isinstance(content, str):
        return content
    first = content[0] if isinstance(content, list) and content else None
    if isinstance(first, dict) and first.get("type") == "text":
        return str(first.get("text", ""))
    return ""


def entries_from_end(path: Path):
    """Yields main-conversation entries from a transcript's tail, newest first. Raises `OSError`."""
    with path.open("rb") as fh:
        size = fh.seek(0, os.SEEK_END)
        fh.seek(max(0, size - TRANSCRIPT_TAIL_BYTES))
        lines = fh.read().split(b"\n")
    if size > TRANSCRIPT_TAIL_BYTES:
        # The first line starts wherever the seek landed.
        lines = lines[1:]
    for raw in reversed(lines):
        try:
            entry = json.loads(raw)
        except ValueError:
            # Blank, or a line Claude is still writing.
            continue
        if isinstance(entry, dict) and not entry.get("isSidechain"):
            yield entry


# Rollout events that open or close a Codex turn.
_CODEX_OPENED = frozenset({"task_started", "turn_started", "user_message"})
_CODEX_CLOSED = frozenset({"task_complete", "turn_aborted", "turn_complete"})


def _codex_turn_open(path: Path) -> bool | None:
    for entry in entries_from_end(path):
        payload = entry.get("payload")
        kind = payload.get("type") if isinstance(payload, dict) else None
        if entry.get("type") == "event_msg" and kind in _CODEX_OPENED | _CODEX_CLOSED:
            return kind in _CODEX_OPENED
    return None


def turn_open(path: Path, agent: str = agents.CLAUDE) -> bool | None:
    """Whether the conversation is mid-turn, or None if the transcript is unreadable.

    `path` is a Claude transcript, or a Codex rollout, which says outright when a turn ends.

    Only the transcript knows: the screen and process table cannot see Claude waiting on
    the model between tool calls. A trailing `enqueue` not yet dequeued counts as a turn
    starting, unless the turn before it ended on a usage limit. Local slash command entries
    are skipped, and an interrupt closes its turn.
    """
    queued = 0
    try:
        if agent == agents.CODEX:
            return _codex_turn_open(path)
        for entry in entries_from_end(path):
            kind = entry.get("type")
            if kind == "queue-operation":
                queued += 1 if entry.get("operation") == "enqueue" else -1
                continue
            if kind not in ("user", "assistant"):
                continue
            message = entry.get("message") or {}
            text = _user_text(message) if kind == "user" else ""
            if kind == "user" and (entry.get("isMeta") or text.startswith(_LOCAL_COMMAND_PREFIXES)):
                continue
            # Claude holds its queue until a usage limit resets, so nothing queued behind
            # one starts a turn.
            limited = kind == "assistant" and _LIMIT_TEXT.match(_api_error(entry) or "")
            if queued > 0 and not limited:
                return True
            if text.startswith(_INTERRUPTED):
                return False
            return not (kind == "assistant" and message.get("stop_reason") in TURN_CLOSED)
    except OSError:
        return None
    return None


# What Claude files when an account runs out of usage, such as "You've hit your weekly limit ·
# resets 6am" or "You've reached your Fable limit". Login and network failures read differently.
_LIMIT_TEXT = re.compile(r"you[’']ve (hit|reached) your\b.*\blimit\b", re.IGNORECASE)


class TurnError(NamedTuple):
    """An API error that ended a conversation's latest turn: when, its text, and whether it is
    the account's usage limit."""

    at: float
    text: str
    limit: bool


# Each transcript's last answer, keyed by path and holding its size, its change time and the
# newest event held for it.
_error_seen: dict[str, tuple[tuple[int, int, int], TurnError | None]] = {}


def last_error(path: Path, agent: str = agents.CLAUDE, log: bool = False) -> TurnError | None:
    """Returns the API error that ended the conversation, or None.

    `path` is a Claude transcript, or a Codex rollout when `agent` is Codex. With `log` it is a
    driver session's event log, of either agent. Counts only when the error is the
    conversation's last word, so an answer after it clears it. Remembered per file until it
    or the events held for it change.
    """
    held = newest_held(path) if log else 0
    try:
        stat = path.stat()
    except OSError:
        return None
    key = (stat.st_size, stat.st_mtime_ns, held)
    seen = _error_seen.get(str(path))
    if seen is not None and seen[0] == key:
        return seen[1]
    read = _driver_error if log else _last_codex_error if agent == agents.CODEX else _last_api_error
    try:
        found = read(path)
    except OSError:
        return None
    _error_seen[str(path)] = (key, found)
    return found


def limit_hit(
    path: Path, agent: str = agents.CLAUDE, log: bool = False
) -> tuple[float, str] | None:
    """Returns when and how a usage limit cut the conversation off, or None."""
    found = last_error(path, agent, log)
    return (found.at, found.text) if found and found.limit else None


def _api_error(entry: dict) -> str | None:
    """Returns the text of an assistant entry the CLI wrote for a failed request, or None."""
    if not entry.get("isApiErrorMessage"):
        return None
    content = (entry.get("message") or {}).get("content")
    first = content[0] if isinstance(content, list) and content else {}
    return str(first.get("text", "")) if isinstance(first, dict) else ""


def _last_api_error(path: Path) -> TurnError | None:
    for entry in entries_from_end(path):
        kind = entry.get("type")
        if kind not in ("user", "assistant"):
            continue
        message = entry.get("message") or {}
        if kind == "user":
            if entry.get("isMeta") or _user_text(message).startswith(_LOCAL_COMMAND_PREFIXES):
                continue
            return None
        text = _api_error(entry)
        if text is None:
            return None
        at = conversations.entry_time(entry)
        # Without a time it cannot be told apart from an error before the last restart.
        return None if at is None else TurnError(at, text, bool(_LIMIT_TEXT.match(text)))
    return None


def _driver_error(path: Path) -> TurnError | None:
    """Returns the error that ended a driver session's latest turn, or None.

    Claude names its limit in the turn's error. Codex's wording cannot be relied on, so a failed
    turn whose `usage` events show a window used up counts as a limit too. A turn cut off by a
    lost agent is not an API error.
    """
    events = last_turn(path)
    end = next((e for e in reversed(events) if e.get("type") == "turn.end"), None)
    if end is None or end.get("status") != "failed" or not is_number(end.get("at")):
        return None
    if end.get("lost"):
        return None
    error = str(end.get("error") or "")
    limit = bool(_LIMIT_TEXT.match(error)) or _used_up(events, end["at"])
    return TurnError(float(end["at"]), error, limit)


def _used_up(events: list[dict], at: float) -> bool:
    """Whether the last limits among `events` show a window full and not yet reset at `at`."""
    limits = next((e["limits"] for e in reversed(events) if isinstance(e.get("limits"), dict)), {})
    for window in limits.values():
        if not isinstance(window, dict) or not is_number(window.get("used_percentage")):
            continue
        resets = window.get("resets_at")
        if window["used_percentage"] >= 100 and not (is_number(resets) and resets <= at):
            return True
    return False


# Rollout events that show a Codex conversation went on after an error.
_CODEX_WENT_ON = frozenset({"user_message", "agent_message", "task_started"})


def _last_codex_error(path: Path) -> TurnError | None:
    """Returns the error that ended Codex's rollout, or None.

    Codex files a failed turn as an `error` event. Its `rate_limit_reached_type` cannot be
    relied on, so `codex_error_info` tells the usage limit. Bookkeeping after it, such as
    `task_complete`, is skipped.
    """
    for entry in entries_from_end(path):
        if entry.get("type") == "response_item":
            return None
        payload = entry.get("payload")
        if entry.get("type") != "event_msg" or not isinstance(payload, dict):
            continue
        kind = payload.get("type")
        if kind in _CODEX_WENT_ON:
            return None
        if kind != "error":
            continue
        at = conversations.entry_time(entry)
        limit = payload.get("codex_error_info") == "usage_limit_exceeded"
        return None if at is None else TurnError(at, str(payload.get("message") or ""), limit)
    return None


def conversation_model(path: Path) -> tuple[str | None, str | None]:
    """Returns the exact model the conversation last answered with and its effort, or Nones.

    The launch flags miss `/model` and `/effort` switches, and an alias would pick the newest
    model.
    """
    try:
        for entry in entries_from_end(path):
            model = conversations.entry_model(entry)
            if model:
                return model, conversations.entry_effort(entry)
    except OSError:
        pass
    return None, None


def still_at_rest(path: Path, size: int, stuck: bool = False, agent: str = agents.CLAUDE) -> bool:
    """Whether a conversation judged at rest at `size` bytes has stayed that way.

    Any growth refuses the move. A stuck session was judged mid-turn, so only growth counts.
    """
    try:
        now = path.stat().st_size
    except OSError:
        return False
    return now == size and (stuck or turn_open(path, agent) is False)


def stuck(
    record: dict,
    name: str,
    transcript: Path | None,
    now: float | None = None,
    asked_at: float = 0.0,
) -> bool:
    """Whether a session owed a restart for an ended login has stopped for good.

    `asked_at` is when it was last seen waiting on an answer. That wait is the user's, and an
    approved command can write nothing until it ends, so the time counts from there. A session
    that delegated to subagents writes nothing itself, so the transcripts of Claude's count too.
    Codex keeps those elsewhere, so the caller checks them.
    """
    if name not in record.get("login_owed", []) or transcript is None:
        return False
    written = conversations.last_write(conversations.with_subagents(transcript))
    if written is None:
        return False
    return (time.time() if now is None else now) - max(written, asked_at) >= LOGIN_STUCK_SECONDS


def typed_but_not_sent(screen: str, agent: str = agents.CLAUDE) -> bool:
    """Whether text sits in the input box. Relaunching would throw it away.

    A menu replaces the input box, and its caret marks the chosen option, not typed text. Codex
    draws a suggestion in an empty box, but then reads as at rest.
    """
    if attention.choosing(screen, agent):
        return False
    if agent == agents.CODEX and attention.ready_for_a_prompt(screen, agent)[0]:
        return False
    line = sessions.input_line(screen)
    return bool(line) and bool(line[len(sessions.PROMPT_CARET) :].strip())


def process_table() -> list[dict] | None:
    """Returns every process's pid, parent, uid, start time and command.

    None when unreadable, since an empty table would settle every owed session as done.
    """
    try:
        out = subprocess.run(
            ["ps", "-Ao", "pid=,ppid=,uid=,lstart=,command="],
            capture_output=True,
            text=True,
            timeout=15,
            check=False,
            # `lstart` is localised, and the parse below expects the C locale.
            env={**os.environ, "LC_ALL": "C"},
        ).stdout
    except (OSError, subprocess.SubprocessError):
        return None
    rows = []
    for line in out.splitlines():
        parts = line.split(None, 8)
        if len(parts) != 9 or not all(p.isdigit() for p in parts[:3]):
            continue
        try:
            started = time.mktime(time.strptime(" ".join(parts[3:8]), "%a %b %d %H:%M:%S %Y"))
        except ValueError:
            started = None
        rows.append(
            {
                "pid": int(parts[0]),
                "ppid": int(parts[1]),
                "uid": int(parts[2]),
                "started": started,
                "command": parts[8],
            }
        )
    # The board itself is always running, so an empty table is a failed read.
    return rows or None


# Claude runs every command, foreground or background, through the user's shell. Its
# other children (MCP servers, language servers, `caffeinate`) are its own, live as long as
# it does and come back with a restart, so only a shell child counts as work. A shell without
# `-c` runs a script file, as an MCP server's launcher does. A server launched with `-c` is
# told apart by Claude's config.
SHELLS = frozenset({"bash", "dash", "fish", "ksh", "sh", "zsh"})
# How the command of Claude's own git file watcher ends. Claude starts it through a shell, and it
# lives as long as the session.
GIT_WATCHER = "fsmonitor--daemon run"


def _program(command: str) -> str:
    first = command.split(None, 1)[0] if command.strip() else ""
    return os.path.basename(first)


def _is_work(command: str, agent: str) -> bool:
    """Whether a child of `agent` is a command it runs, rather than a helper of its own."""
    if agent == agents.CODEX:
        # Codex's `zsh -lc <command>` replaces itself with the command, so no shell is left to see.
        return not agents.codex_helper(command)
    if _program(command) not in SHELLS or command.split()[1:2] != ["-c"]:
        return False
    return not command.endswith(GIT_WATCHER) and not claude.runs_mcp_server(command)


def started_before(rows: list[dict], roots: dict[str, int | None], at: float) -> list[str]:
    """Returns the sessions whose root process is known to have started before `at`."""
    started = {row["pid"]: row.get("started") for row in rows}
    return sorted(
        name
        for name, root in roots.items()
        if root is not None and started.get(root) is not None and started[root] < at
    )


def agent_under(
    rows: list[dict], root: int | None, agent: str = agents.CLAUDE
) -> tuple[dict | None, bool]:
    """Returns the outermost `agent` process under `root`, and whether a command runs under it.

    Such a command, like a background build, is unseen work that dies with the session.
    """
    if root is None:
        return None, False
    tree = subtree_pids(rows, root)
    by_pid = {r["pid"]: r for r in rows}
    found = [by_pid[p] for p in tree if p in by_pid and _program(by_pid[p]["command"]) == agent]
    outer = next(
        (c for c in found if _program(by_pid.get(c["ppid"], {}).get("command", "")) != agent),
        None,
    )
    if outer is None:
        return None, False
    busy = any(r["ppid"] == outer["pid"] and _is_work(r["command"], agent) for r in rows)
    return outer, busy


def flag_of(command: str, flag: str) -> str | None:
    """Returns the `flag`, such as `--model`, a running Claude was launched with, so a move
    keeps it."""
    words = command.split()
    for i, word in enumerate(words):
        # The first prompt follows, and can name flags of its own.
        if word == "--":
            break
        if word == flag and i + 1 < len(words):
            return words[i + 1]
        if word.startswith(f"{flag}="):
            return word.split("=", 1)[1]
    return None


def decide(
    *,
    ended: bool,
    running: bool,
    conversation: bool,
    tree: bool,
    reader: bool,
    busy_below: bool,
    turn_open: bool | None,
    screen: str,
    at_rest: bool,
    stuck: bool = False,
    cut_off: bool = False,
    state: str | None = None,
    agent: str = agents.CLAUDE,
) -> tuple[str, str]:
    """Returns the verdict for one session still owed a move, and why in plain words.

    Ordered so a session that can never move is reported as such, never as merely busy.
    A session a usage limit `cut_off` skips the reader and settle checks. It is stalled
    until it moves, so whoever reads it is waiting for the move too. While it waits to continue
    automatically, its screen can read as working or show the limit's own menu.
    A driver session passes its driver's `state`, which says outright whether it works or waits
    on a person, in place of its transcript and screen.
    """
    if ended or not running:
        return DONE, "no agent is running in it, so it starts afresh when opened"
    if not conversation:
        return LEAVE, "it has no saved conversation to resume, so a restart would empty it"
    if not tree:
        return LEAVE, "the folder its conversation ran in is gone, so it could not be started again"
    if reader and not cut_off:
        return WAIT, "it is open in the board"
    if stuck:
        return MOVE, ""
    if busy_below:
        return WAIT, "it is still running something in the background"
    if state is not None:
        if state in BUSY_STATES:
            return WAIT, BUSY_STATES[state]
    elif turn_open is None:
        return WAIT, "its conversation could not be read, so whether it is mid-turn is unknown"
    elif turn_open:
        return WAIT, "it is in the middle of a turn"
    else:
        ready, why = attention.ready_for_a_prompt(screen, agent)
        if not ready and (not cut_off or attention.choosing(screen, agent, skip_limit=True)):
            return WAIT, why
        if typed_but_not_sent(screen, agent):
            return WAIT, "a prompt is typed into it but not sent"
    if not at_rest and not cut_off:
        return WAIT, "it has only just finished"
    return MOVE, ""
