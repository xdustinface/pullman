"""Moving running sessions onto the Claude account the operator switched to.

`claude-account.sh use` swaps the login in the Keychain and `~/.claude.json` at
once, and a Claude started afterwards reads the new one. A Claude already
running does not. It holds the access token it logged in with, and that token
was measured at a six-hour life, so the old account went on being billed for
most of a day after a switch that looked finished. Starting the Claude again is
what makes it read the login, and the board can do that without losing anything:
kill the session and launch Claude with `--resume` on the conversation it was in.

Doing that to a session in the middle of something is what must never happen.
So a switch records every session live at that moment, and each is moved only
once it is provably at rest: its Claude drawn back to an empty prompt with
nothing running beneath it, for long enough that it has not merely paused
between two steps, and with nobody reading it in the board. Silence is not one
of the signals and must not become one (see `attention`): a Claude waiting on a
build prints nothing for minutes.

The same restart cures a session that outlived the operator's macOS login. A
process started before a login ended keeps that login's bootstrap namespace,
which is torn down with it: from then on it cannot resolve a host, read the
keychain, trust a certificate or find its cache folder, so git and gh cannot
reach GitHub and xcodebuild aborts. Nothing it can do repairs that, and a
process started in the new login is fine, so those sessions are added to the
same move and restarted the same careful way.

Everything here is the decision and its bookkeeping. The relaunch itself is
`actions.move_session`, and the pass that asks is the workflow poll.
"""

from __future__ import annotations

import contextlib
import json
import os
import subprocess
import threading
import time
from pathlib import Path

import attention
import sessions
import todos
from providers.processes import subtree_pids

# What a session is, for the move: relaunch it now, leave it until it settles,
# nothing to do because no Claude is running in it, or never movable.
MOVE = "move"
WAIT = "wait"
DONE = "done"
LEAVE = "leave"

# Why a move was started: onto a newly switched account, or off a macOS login
# that has since ended. The page words the two differently.
ACCOUNT = "account"
LOGIN = "login"

# What the operator's login session runs as. Its start is when the current
# login began, since it is replaced when the login is.
LOGIN_WINDOW = "/loginwindow.app/Contents/MacOS/loginwindow"

# How long a session cut off by an ended login may leave its conversation
# untouched before it counts as stuck rather than busy. Without the network its
# turn can never finish and what runs under it is hung on a lookup, so waiting
# for it to come to rest waits for ever: on the fleet that ended a login, 16
# sessions sat mid-turn for up to sixteen hours.
LOGIN_STUCK_SECONDS = 900.0

# How long a finished move stays readable, so the operator can see what it did
# and which sessions it could not take. After that it is history, not news.
SHOWN_AFTER_FINISH_SECONDS = 600.0

# Sessions being restarted this instant, in this process. Anything that types
# into a session asks first: a prompt sent while its Claude is being replaced
# lands in nothing and is reported sent.
_moving: set[str] = set()
_moving_lock = threading.Lock()

# The move record is read, changed and written back by the account switch, by
# every workflow poll and by the move thread, all at once. A writer that read
# before a switch would otherwise put the old record back over the new one.
_record_lock = threading.Lock()


def claim(name: str) -> bool:
    """Mark a session as being moved. False if something already is moving it."""
    with _moving_lock:
        if name in _moving:
            return False
        _moving.add(name)
        return True


def release(name: str) -> None:
    with _moving_lock:
        _moving.discard(name)


def is_moving(name: str) -> bool:
    with _moving_lock:
        return name in _moving


def _path() -> Path:
    return todos.state_dir() / "account-move.json"


def _write(record: dict) -> None:
    with contextlib.suppress(OSError):
        path = _path()
        tmp = path.with_suffix(f".tmp-{os.getpid()}-{threading.get_ident()}")
        tmp.write_text(json.dumps(record), "utf-8")
        tmp.replace(path)


def _read() -> dict | None:
    try:
        record = json.loads(_path().read_text("utf-8"))
    except (OSError, ValueError):
        return None
    if not isinstance(record, dict) or not isinstance(record.get("sessions"), list):
        return None
    return record


def begin(account: str, names: list[str], now: float | None = None) -> None:
    """Start moving every one of `names` onto `account`.

    A second switch replaces the first outright rather than merging with it.
    Every session live at that moment is on some account other than the new
    one, including those the previous move already relaunched, so the whole
    set is owed a move again.
    """
    with _record_lock:
        _write(
            {
                "reason": ACCOUNT,
                "account": account,
                "at": time.time() if now is None else now,
                "total": len(names),
                "sessions": sorted(set(names)),
                "moved": [],
                "done": [],
                "left": [],
                "finished_at": None,
            }
        )


def owe_restart(names: list[str], login_at: float, now: float | None = None) -> list[str]:
    """Owe a restart to every one of `names` left over from an earlier login.

    Returns the ones added. Joins a move still in progress rather than replacing
    it, since an account move restarts its sessions in exactly the same way. A
    session this login already settled is not added again: one that could not
    be restarted would otherwise be retried on every pass, and one with no
    Claude running in it stays from the earlier login until it is opened.
    """
    with _record_lock:
        record = _read()
        running = record is not None and not record.get("finished_at")
        # Carried from one record to the next, since a finished move is replaced
        # by the next one and its own lists go with it.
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


def pending() -> dict | None:
    """The move in progress, or one that finished recently enough to report."""
    record = _read()
    if record is None:
        return None
    finished = record.get("finished_at")
    if finished and time.time() - float(finished) > SHOWN_AFTER_FINISH_SECONDS:
        return None
    return record


def settle(moved: list[str] = (), done: list[str] = (), left: dict[str, str] | None = None) -> None:
    """Take sessions off the move, recording how each one ended."""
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


# A transcript can run to tens of megabytes and only its last few entries are
# needed, so only the end is read. Sized to hold the largest single entry seen
# (a tool result carrying a whole file); when it does not, the answer is "cannot
# tell", which leaves the session alone.
TRANSCRIPT_TAIL_BYTES = 1 << 20

# How an assistant entry closes a turn: `end_turn` for an answer, and
# `stop_sequence` for the entry Claude writes itself when it closes a turn left
# dangling. Any other stop reason, a missing one included, is a turn still going.
_TURN_CLOSED = frozenset({"end_turn", "stop_sequence"})

# What a local slash command such as `/model` or `/login` files: a caveat, the
# command and its output, all as user entries the model never answers.
_LOCAL_COMMAND_PREFIXES = (
    "<command-name>",
    "<local-command-stdout>",
    "<local-command-stderr>",
    "<local-command-caveat>",
)

# The user entry Claude files when the operator presses Esc, which ends the turn
# it lands in. Both "... by user]" and "... by user for tool use]" start so.
_INTERRUPTED = "[Request interrupted by user"


def _user_text(message: dict) -> str:
    """The text a user entry opens with, empty when it opens with something else."""
    content = message.get("content")
    if isinstance(content, str):
        return content
    first = content[0] if isinstance(content, list) and content else None
    if isinstance(first, dict) and first.get("type") == "text":
        return str(first.get("text", ""))
    return ""


def _entries_from_end(path: Path):
    """The main conversation's entries at the end of a transcript, newest first.

    Lazy, so a caller that finds its answer in the last few entries parses only
    those. Raises `OSError` when the transcript cannot be read.
    """
    with path.open("rb") as fh:
        size = fh.seek(0, os.SEEK_END)
        fh.seek(max(0, size - TRANSCRIPT_TAIL_BYTES))
        lines = fh.read().split(b"\n")
    if size > TRANSCRIPT_TAIL_BYTES:
        # The first line of a tail read starts wherever the seek landed.
        lines = lines[1:]
    for raw in reversed(lines):
        try:
            entry = json.loads(raw)
        except ValueError:
            # Blank, or a line Claude is still writing.
            continue
        if isinstance(entry, dict) and not entry.get("isSidechain"):
            yield entry


def turn_open(path: Path) -> bool | None:
    """Whether the conversation is in the middle of a turn, or None if unreadable.

    The screen and the process table can only guess at this, and both guessed
    wrong: between a tool result and the next tool call Claude is waiting on the
    model with no child process, and a session woken by a background task's
    notification goes from an empty prompt to five tool calls inside one poll.
    Moves killed sessions in exactly those windows. The transcript does not
    guess: Claude files every tool result and every answer as it happens, so
    whether its last turn entry closed the turn is the fact itself.

    A notification is queued before it becomes a turn, so a trailing `enqueue`
    the transcript has not yet dequeued or removed counts as a turn starting.

    Not every user entry starts a turn. A local slash command's entries are
    passed over, so the entry before them decides, and an interrupt closes the
    turn it lands in: the entry before one is always a turn left open, a tool
    result or a half-written answer.
    """
    queued = 0
    try:
        for entry in _entries_from_end(path):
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
            if queued > 0:
                return True
            if text.startswith(_INTERRUPTED):
                return False
            return not (kind == "assistant" and message.get("stop_reason") in _TURN_CLOSED)
    except OSError:
        return None
    return None


def conversation_model(path: Path) -> str | None:
    """The exact model the conversation last answered with, or None.

    What a relaunch must keep. The `--model` on the old command line is only the
    model at launch, so a session switched with `/model` since came back on the
    one it started with; and the board's default is whatever it is today. The
    transcript names the model on every answer, in full (`claude-opus-5-5`),
    which also keeps a conversation on an older model from being moved onto the
    newest one an alias would pick.
    """
    try:
        for entry in _entries_from_end(path):
            if entry.get("type") != "assistant":
                continue
            model = (entry.get("message") or {}).get("model")
            # Claude's own stand-in for a turn it closed itself carries no model.
            if model and model != "<synthetic>":
                return model
    except OSError:
        return None
    return None


def still_at_rest(path: Path, size: int, stuck: bool = False) -> bool:
    """Whether a conversation judged at rest at `size` bytes has stayed that way.

    Asked in the thread that kills the session, immediately before the kill. The
    verdict came from a poll that may be seconds old, and a session woken since
    has written to its transcript, so any growth at all refuses the move. A
    stuck session was judged with its turn open, so only the growth is asked.
    """
    try:
        now = path.stat().st_size
    except OSError:
        return False
    return now == size and (stuck or turn_open(path) is False)


def stuck(record: dict, name: str, transcript: Path | None, now: float | None = None) -> bool:
    """Whether a session owed a restart for an ended login has stopped for good.

    Only a session the login left behind: one owed an account move alone is
    working normally, and waits to come to rest however long that takes.
    """
    if name not in record.get("login_owed", []) or transcript is None:
        return False
    try:
        written = transcript.stat().st_mtime
    except OSError:
        return False
    return (time.time() if now is None else now) - written >= LOGIN_STUCK_SECONDS


def typed_but_not_sent(screen: str) -> bool:
    """Whether text sits in the input box. Relaunching would throw it away."""
    line = sessions.input_line(screen)
    return bool(line) and bool(line[len(sessions.PROMPT_CARET) :].strip())


def process_table() -> list[dict] | None:
    """Every process's pid, parent, owner, start and command, read once for a pass.

    None when the table could not be read. An empty answer would read as no
    Claude running anywhere, which settles every owed session as moved.
    """
    try:
        out = subprocess.run(  # noqa: S603 - fixed argv
            ["ps", "-Ao", "pid=,ppid=,uid=,lstart=,command="],
            capture_output=True,
            text=True,
            timeout=15,
            check=False,
            # `lstart` is spelled in the locale's words, and only the C one is
            # what the parse below expects.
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
    # The board itself is always running, so a table with nothing in it is a
    # failed read rather than an empty machine.
    return rows or None


# Children a Claude keeps for its own sake rather than for a task. A language
# server lives exactly as long as its Claude and comes back with it, and
# `caffeinate` holds off sleep for a few minutes and then exits. A restart loses
# neither, and counting them as work would leave a session at rest owed a move
# for ever: on the live fleet a `rust-analyzer` was the only child of a session
# an hour into sitting at its prompt. Anything not named here is work.
HELPERS = frozenset(
    {
        "caffeinate",
        "clangd",
        "gopls",
        "jdtls",
        "kotlin-lsp",
        "pyright-langserver",
        "rust-analyzer",
        "sourcekit-lsp",
        "typescript-language-server",
    }
)


def _program(command: str) -> str:
    first = command.split(None, 1)[0] if command.strip() else ""
    return os.path.basename(first)


def _is_claude(command: str) -> bool:
    return _program(command) == "claude"


def login_started(rows: list[dict]) -> float | None:
    """When the operator's current macOS login began, or None if it cannot be told."""
    uid = os.getuid()
    starts = [
        row["started"]
        for row in rows
        if row.get("uid") == uid and row.get("started") and LOGIN_WINDOW in row["command"]
    ]
    return max(starts) if starts else None


def outlived_login(rows: list[dict], roots: dict[str, int | None], login_at: float) -> list[str]:
    """The sessions whose process started before the login that began at `login_at`.

    A session whose start cannot be read is not counted: restarting it is only
    safe to promise for one known to be broken.
    """
    started = {row["pid"]: row.get("started") for row in rows}
    return sorted(
        name
        for name, root in roots.items()
        if root is not None and started.get(root) is not None and started[root] < login_at
    )


def claude_under(rows: list[dict], root: int | None) -> tuple[dict | None, bool]:
    """The Claude running under `root`, and whether anything runs beneath it.

    At rest a board session is a shell holding one Claude and nothing else.
    Anything under that Claude — a backgrounded build, a shell it is waiting on
    — is work the screen does not show, since the prompt is drawn while it runs,
    and it dies with the session. The helpers a Claude keeps for itself are the
    exception (`HELPERS`).
    """
    if root is None:
        return None, False
    tree = subtree_pids(rows, root)
    by_pid = {r["pid"]: r for r in rows}
    claudes = [by_pid[p] for p in tree if p in by_pid and _is_claude(by_pid[p]["command"])]
    # The outermost one: a Claude whose own parent is not a Claude.
    outer = next(
        (c for c in claudes if not _is_claude(by_pid.get(c["ppid"], {}).get("command", ""))),
        None,
    )
    if outer is None:
        return None, False
    busy = any(r["ppid"] == outer["pid"] and _program(r["command"]) not in HELPERS for r in rows)
    return outer, busy


def model_of(command: str) -> str | None:
    """The `--model` a running Claude was launched with, so a move keeps it."""
    words = command.split()
    for i, word in enumerate(words):
        if word == "--model" and i + 1 < len(words):
            return words[i + 1]
        if word.startswith("--model="):
            return word.split("=", 1)[1]
    return None


def decide(
    *,
    ended: bool,
    running_claude: bool,
    conversation: bool,
    tree: bool,
    reader: bool,
    busy_below: bool,
    turn_open: bool | None,
    screen: str,
    at_rest: bool,
    stuck: bool = False,
) -> tuple[str, str]:
    """What to do with one session still owed a move, and why, in plain words.

    Ordered so the reason given is the one that matters: a session that cannot
    be moved at all is said to be so rather than reported as merely busy, which
    would promise a move that never comes.
    """
    if ended or not running_claude:
        return DONE, "no Claude is running in it, so it starts afresh when opened"
    if not conversation:
        return LEAVE, "it has no saved conversation to resume, so a restart would empty it"
    if not tree:
        return LEAVE, "the folder its conversation ran in is gone, so it could not be started again"
    if reader:
        return WAIT, "it is open in the board"
    if stuck:
        return MOVE, ""
    if busy_below:
        return WAIT, "it is still running something in the background"
    if turn_open is None:
        return WAIT, "its conversation could not be read, so whether it is mid-turn is unknown"
    if turn_open:
        return WAIT, "it is in the middle of a turn"
    ready, why = attention.ready_for_a_prompt(screen)
    if not ready:
        return WAIT, why
    if typed_but_not_sent(screen):
        return WAIT, "a prompt is typed into it but not sent"
    if not at_rest:
        return WAIT, "it has only just finished"
    return MOVE, ""
