"""Follows a session's conversation across `/clear`, and renders its transcript for a terminal.

`/clear` starts a new id that nothing on disk links to the old one. Claude's pid file under
`SESSIONS_DIR` names the current id. It is private bookkeeping, so any failure keeps the old id.
"""

from __future__ import annotations

import contextlib
import json
import re
import subprocess
import time
from datetime import datetime
from pathlib import Path

from . import agents, workflow
from .providers import UnreadableState

# Claude's per-process conversation records. Module globals so tests can repoint them.
SESSIONS_DIR = Path.home() / ".claude" / "sessions"

# Transcripts, as `<launch dir>/<conversation-id>.jsonl`.
PROJECTS_DIR = Path.home() / ".claude" / "projects"

# Claude's own settings.
SETTINGS_FILE = Path.home() / ".claude" / "settings.json"

# How long Claude keeps an unused transcript when its settings do not say.
DEFAULT_CLEANUP_DAYS = 30

# How long a session and its subagents may write nothing before it counts as resting. A
# subagent writes nothing while it composes a reply, which can take over a minute.
WORK_QUIET_SECONDS = 180.0

# A runaway bound on the rendered transcript, keeping the newest end.
TRANSCRIPT_TEXT_MAX = 8 * 1024 * 1024

# Runs on the page's poll, so a hung `ps` costs a skipped refresh, not a stall.
SCAN_TIMEOUT = 5.0

# Matched by shape, since `--session-id` and `--resume` both carry an id to follow.
CONVERSATION_RE = re.compile(r"[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}")


def _is_claude(command: str) -> bool:
    """Whether the program this command line runs is Claude itself, not a wrapper naming it."""
    program = command.split(" ", 1)[0]
    return program.rsplit("/", 1)[-1] == "claude"


def _scan() -> dict[str, list[int]]:
    """Returns the pids naming each conversation id, Claude's own process first.

    The order guards against a reused pid. A killed Claude leaves its pid file behind,
    and a wrapper that inherited the pid would answer with another conversation.
    """
    try:
        proc = subprocess.run(
            ["ps", "-axww", "-o", "pid=,command="],
            capture_output=True,
            text=True,
            timeout=SCAN_TIMEOUT,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return {}
    found: dict[str, list[int]] = {}
    for line in proc.stdout.splitlines():
        pid, _, command = line.strip().partition(" ")
        if not pid.isdigit() or "claude" not in command:
            continue
        # Claude's first prompt follows ` -- ` and can name another conversation's id.
        for cid in CONVERSATION_RE.findall(command.split(" -- ", 1)[0]):
            candidates = found.setdefault(cid, [])
            if _is_claude(command):
                candidates.insert(0, int(pid))
            else:
                candidates.append(int(pid))
    return found


def _recorded_id(pid: int) -> str | None:
    """Returns the conversation this process's pid file names, or None if unusable."""
    try:
        raw = (SESSIONS_DIR / f"{pid}.json").read_text("utf-8")
    except OSError:
        return None
    try:
        record = json.loads(raw)
    except ValueError:
        return None
    cid = record.get("sessionId")
    return cid if isinstance(cid, str) and CONVERSATION_RE.fullmatch(cid) else None


def _current_id(pids: list[int]) -> str | None:
    """Returns the first conversation id any of these pids reports. Only Claude writes one."""
    for pid in pids:
        current = _recorded_id(pid)
        if current is not None:
            return current
    return None


def has_transcript(cid: str) -> bool:
    """Whether Claude has filed a transcript for this conversation anywhere."""
    return any(PROJECTS_DIR.glob(f"*/{cid}.jsonl"))


def default_cleanup_days() -> int | None:
    """Returns the days after which Claude deletes unused conversations by default, or None.

    None when the person set `cleanupPeriodDays` themselves, and where Claude never ran. Also
    None when the settings are unreadable, since Claude then skips its cleanup.
    """
    try:
        settings = json.loads(SETTINGS_FILE.read_text("utf-8"))
    except FileNotFoundError:
        return DEFAULT_CLEANUP_DAYS if PROJECTS_DIR.is_dir() else None
    except (OSError, ValueError):
        return None
    if not isinstance(settings, dict) or "cleanupPeriodDays" in settings:
        return None
    return DEFAULT_CLEANUP_DAYS


# A transcript never moves once filed, and finding it globs every project directory.
_TRANSCRIPTS: dict[str, Path] = {}


def transcript(cid: str | None) -> Path | None:
    """Returns the path of this conversation's main transcript, or None when there is none."""
    if not cid:
        return None
    path = _TRANSCRIPTS.get(cid)
    if path is None:
        if agents.of_conversation(cid) == agents.CODEX:
            path = agents.codex_rollout(cid)
        else:
            path = next(iter(PROJECTS_DIR.glob(f"*/{cid}.jsonl")), None)
        if path is None:
            return None
        _TRANSCRIPTS[cid] = path
    return path


# Only this much of a transcript's end is searched for its last reply.
CONTEXT_TAIL_BYTES = 4 * 1024 * 1024


def _tail(cid: str | None) -> str:
    """Returns the end of this conversation's transcript, or "" when it cannot be read."""
    path = transcript(cid)
    if path is None:
        return ""
    try:
        with path.open("rb") as fh:
            fh.seek(0, 2)
            fh.seek(max(fh.tell() - CONTEXT_TAIL_BYTES, 0))
            return fh.read().decode("utf-8", errors="replace")
    except OSError:
        return ""


def last_reply(cid: str | None) -> str:
    """Returns what the agent itself wrote last, without its subagents, or ""."""
    codex = agents.of_conversation(cid) == agents.CODEX
    for line in reversed(_tail(cid).splitlines()):
        if '"assistant"' not in line:
            continue
        try:
            entry = json.loads(line)
        except ValueError:
            continue
        if not isinstance(entry, dict) or entry.get("isSidechain"):
            continue
        # The CLI files a failed request as a reply of its own, with no context counted.
        if entry.get("isApiErrorMessage"):
            continue
        role, text = (codex_entry(entry) if codex else entry_text(entry)) or ("", "")
        if role == "assistant":
            return text
    return ""


def entry_model(obj: object) -> str | None:
    """Returns the model a transcript entry names as answering, or None.

    Claude names it on each reply, and Codex on the context it records for each turn.
    """
    if not isinstance(obj, dict):
        return None
    if obj.get("type") == "turn_context":
        model = (obj.get("payload") or {}).get("model")
    elif obj.get("type") == "assistant":
        model = (obj.get("message") or {}).get("model")
    else:
        return None
    # Claude's own stand-in for a turn it closed itself carries no model.
    return model if isinstance(model, str) and model and model != "<synthetic>" else None


def entry_effort(obj: dict) -> str | None:
    """Returns the effort level of the reply or turn `entry_model` names the model of, or None."""
    effort = (obj.get("payload") or {} if obj.get("type") == "turn_context" else obj).get("effort")
    return effort if isinstance(effort, str) and effort else None


def last_answered(cid: str | None) -> tuple[str | None, str | None]:
    """Returns the model the conversation itself last answered with and its effort, or Nones."""
    for line in reversed(_tail(cid).splitlines()):
        if '"model"' not in line:
            continue
        try:
            entry = json.loads(line)
        except ValueError:
            continue
        if isinstance(entry, dict) and not entry.get("isSidechain"):
            model = entry_model(entry)
            if model:
                return model, entry_effort(entry)
    return None, None


def context_tokens(cid: str | None) -> int | None:
    """Returns the context the last reply was sent (input plus cache reads and writes), or None."""
    tail = _tail(cid)
    if agents.of_conversation(cid) == agents.CODEX:
        return _codex_context(tail)
    for line in reversed(tail.splitlines()):
        if '"usage"' not in line:
            continue
        try:
            entry = json.loads(line)
        except ValueError:
            continue
        if not isinstance(entry, dict) or entry.get("isSidechain"):
            continue
        # The CLI files a failed request as a reply of its own, with no context counted.
        if entry.get("isApiErrorMessage"):
            continue
        if entry.get("type") != "assistant":
            continue
        usage = (entry.get("message") or {}).get("usage")
        if not isinstance(usage, dict):
            continue
        keys = ("input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens")
        return sum(int(usage.get(k) or 0) for k in keys)
    return None


def _codex_payload(obj: object, kind: str) -> dict | None:
    """Returns a rollout record's payload when it is of this `type`, else None."""
    payload = obj.get("payload") if isinstance(obj, dict) else None
    return payload if isinstance(payload, dict) and payload.get("type") == kind else None


def _codex_context(tail: str) -> int | None:
    """Returns the context Codex last counted in a rollout's tail, or None.

    Read as Codex's own meter reads it, from `total_tokens`. A count Codex estimates after
    compacting carries nothing else.
    """
    for line in reversed(tail.splitlines()):
        if '"token_count"' not in line:
            continue
        try:
            entry = json.loads(line)
        except ValueError:
            continue
        payload = _codex_payload(entry, "token_count")
        if payload is None:
            continue
        # The first count of a session carries no `info` yet.
        last = (payload.get("info") or {}).get("last_token_usage")
        if isinstance(last, dict):
            return int(last.get("total_tokens") or 0)
    return None


def transcript_files(cid: str | None) -> list[Path]:
    """Returns this conversation's transcript and those of the Claude subagents it started."""
    path = transcript(cid)
    if path is None:
        return []
    if agents.of_conversation(cid) == agents.CODEX:
        return [path]
    return with_subagents(path)


def with_subagents(path: Path) -> list[Path]:
    """Returns a transcript and those of the Claude subagents its conversation started."""
    return [path, *(f for f in (path.with_suffix("") / "subagents").rglob("*") if f.is_file())]


def last_written(cid: str | None) -> float | None:
    """Returns when this conversation, or any subagent it started, last wrote a transcript.

    A session that delegated to background agents sits silent while they work.
    """
    return last_write(transcript_files(cid))


def subagents_written(cid: str | None, window: float = WORK_QUIET_SECONDS) -> float | None:
    """Returns when a subagent of this conversation last wrote its transcript, or None.

    A Codex subagent counts only when that was within the last `window` seconds.
    """
    if agents.of_conversation(cid) == agents.CODEX:
        since = time.time() - window
        return last_write(agents.codex_subagent_rollouts(cid, since))
    return last_write(transcript_files(cid)[1:])


def last_write(files: list[Path]) -> float | None:
    """Returns when any of `files` was last written, or None when none can be read."""
    stamps = []
    for f in files:
        with contextlib.suppress(OSError):
            stamps.append(f.stat().st_mtime)
    return max(stamps, default=None)


def follow(live) -> dict[str, str]:
    """Records where each live session's conversation has moved, returning name to new id.

    Only a live process can be read, so this runs on the poll. Anything unanswerable keeps
    the remembered id. A new id is followed only once its transcript exists, since a Claude
    refused for a duplicate id still writes a pid file naming a fresh one. A Codex launch
    learns its id here, once Codex has written the conversation.
    """
    running = _scan()
    moved: dict[str, str] = {}
    waiting = []
    for session in live:
        try:
            launch = workflow.codex_launch(session.pr, session.kind)
            remembered = workflow.claude_id(session.pr, session.kind)
            if launch is not None:
                waiting.append((session, launch))
                continue
            if not remembered:
                continue
            if agents.of_conversation(remembered) == agents.CODEX:
                continue
            current = _current_id(running.get(remembered, []))
            if current is None or current == remembered or not has_transcript(current):
                continue
            workflow.set_claude_id(session.pr, session.kind, current)
        except UnreadableState:
            continue
        moved[session.name] = current
    # Sessions share the main checkout, so a parked session's conversation is claimed too.
    claimed = workflow.codex_ids() if waiting else set()
    # Launches with a prompt claim their own conversations first. Then the oldest launch
    # goes first, so it claims the oldest conversation in a shared directory.
    for session, launch in sorted(
        waiting, key=lambda pair: (not pair[1].get("probe"), agents.launch_time(pair[1]))
    ):
        others = workflow.codex_probes(session.pr, session.kind)
        found = agents.find_launched(launch, claimed, others)
        if found is None:
            continue
        try:
            workflow.set_claude_id(session.pr, session.kind, found)
        except UnreadableState:
            continue
        claimed.add(found)
        moved[session.name] = found
    return moved


# Slash and `!` commands arrive tagged. They are the person's words, so are unwrapped.
_COMMAND_NAME = re.compile(r"<command-name>\s*(.*?)\s*</command-name>", re.S)
_COMMAND_ARGS = re.compile(r"<command-args>\s*(.*?)\s*</command-args>", re.S)
_BASH_INPUT = re.compile(r"<bash-input>\s*(.*?)\s*</bash-input>", re.S)
# Matched on the opening tag, so a person mentioning one mid-sentence is untouched.
_MACHINERY = (
    "<system-reminder>",
    "<local-command",
    "<task-notification>",
    "<bash-stdout",
    "Caveat:",
)


def _prose(block: str) -> str:
    """Returns what one transcript block contributes to the conversation, often nothing."""
    text = block.strip()
    if not text or text == "No response requested." or text.startswith(_MACHINERY):
        return ""
    if text.startswith("<command-"):
        name = _COMMAND_NAME.search(text)
        if name is None:
            return ""
        args = _COMMAND_ARGS.search(text)
        return f"{name.group(1)} {args.group(1) if args else ''}".strip()
    if text.startswith("<bash-input>"):
        typed = _BASH_INPUT.match(text)
        if typed is not None:
            return f"! {typed.group(1)}"
    return text


def text_blocks(obj: dict) -> list[str] | None:
    """Returns the text blocks of a transcript entry's message, or None when it has no content."""
    content = (obj.get("message") or {}).get("content")
    if isinstance(content, str):
        return [content]
    if isinstance(content, list):
        return [
            block.get("text", "")
            for block in content
            if isinstance(block, dict) and block.get("type") == "text"
        ]
    return None


def entry_text(obj: dict) -> tuple[str, str] | None:
    """Returns `(role, text)` from an entry's text blocks only, else None."""
    role = obj.get("type")
    if role not in ("user", "assistant"):
        return None
    # `isMeta` marks bookkeeping the CLI injects as user messages for the model.
    if obj.get("isMeta"):
        return None
    blocks = text_blocks(obj)
    if blocks is None:
        return None
    # Per block too: the CLI can append a reminder beside what the person typed.
    blocks = [text for text in (_prose(b) for b in blocks) if text]
    text = "\n\n".join(blocks)
    return (role, text) if text else None


def entry_time(obj: dict) -> float | None:
    """Returns when a transcript entry was written, in seconds since the epoch, or None."""
    try:
        return datetime.fromisoformat(str(obj.get("timestamp"))).timestamp()
    except ValueError:
        return None


_ANSI = re.compile(r"\x1b\[[0-9;?]*[A-Za-z]")
# OSC sequences wrap drawn links. Left in, a linked line never matches its source.
_OSC = re.compile(r"\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)?")
# Escapes left after CSI and OSC: charset selects, keypad modes, a truncated lone ESC.
_ESC_REST = re.compile(r"\x1b[()#%]?.")
# The record carries markdown source, the screen what was rendered from it.
_EMPHASIS = re.compile(r"[*_`]+")
# Table pipes and box-drawing glyphs are not words, so they are not compared.
_RULING = re.compile(r"[|│─┼├┤┌┐└┘┬┴]+")
# How much text a line must carry to anchor a match. Short rows collide by accident.
_MIN_ANCHOR = 24
# How many words a run must carry before it can place a seam on its own.
_MIN_MATCH_WORDS = 6


def _comparable(line: str) -> str:
    """Reduces a line to its words, without markup the drawn side lacks, for matching."""
    line = _MD_LINK.sub(r"\1", _OSC.sub("", _ANSI.sub("", line))).lstrip()
    heading = MD_HEADING.match(line)
    if heading:
        line = heading.group(2)
    line = _MD_BULLET.sub("", line)
    return " ".join(_RULING.sub(" ", _EMPHASIS.sub("", line)).split())


# Deliberately minimal: anything cleverer risks mangling prose that was never markup.
_MD_FENCE = re.compile(r"^\s*```")
MD_HEADING = re.compile(r"^(#{1,6})\s+(.*)$")
_MD_RULE = re.compile(r"^\s*([-*_])(?:\s*\1){2,}\s*$")
_MD_BULLET = re.compile(r"^([-*+] |\d+\. )")
_MD_TABLE = re.compile(r"^\s*\|.*\|\s*$")
_MD_TABLE_SEP = re.compile(r"^\s*\|(?:\s*:?-+:?\s*\|)+\s*$")
_MD_CODE_SPAN = re.compile(r"`([^`]+)`")
_MD_BOLD = re.compile(r"\*\*([^*]+)\*\*")
_MD_LINK = re.compile(r"\[([^\]]+)\]\(([^)]+)\)")

# Bold and colour end with their own codes rather than a full reset, so styling
# around a whole message, like the `❯` prompt, survives the spans inside it.
_BOLD, _BOLD_OFF = "\x1b[1m", "\x1b[22m"
_FG_OFF = "\x1b[39m"
_FG_CODE = "\x1b[38;5;150m"
_FG_LINK = "\x1b[38;5;110m"
_FG_HEADING = "\x1b[38;5;180m"
_FG_QUIET = "\x1b[38;5;244m"


def _visible_width(text: str) -> int:
    """Returns how wide a run of text draws, ignoring the codes that colour it."""
    return len(_ANSI.sub("", text))


def _inline_markup(text: str) -> str:
    """Draws code spans, links and bold, code first so markup inside backticks stays literal."""
    text = _MD_CODE_SPAN.sub(lambda m: f"{_FG_CODE}{m.group(1)}{_FG_OFF}", text)
    text = _MD_LINK.sub(lambda m: f"{_FG_LINK}{m.group(1)}{_FG_OFF}", text)
    return _MD_BOLD.sub(lambda m: f"{_BOLD}{m.group(1)}{_BOLD_OFF}", text)


def _wrap(line: str, width: int) -> list[str]:
    """Breaks a line at spaces to `width`, lining up a list item's continuation."""
    body = line.lstrip(" ")
    indent = line[: len(line) - len(body)]
    if not body:
        return [""]
    bullet = _MD_BULLET.match(body)
    hang = indent + (" " * len(bullet.group(1)) if bullet else "")
    out: list[str] = []
    current: list[str] = []
    prefix = indent
    for word in body.split(" "):
        wide = _visible_width(word)
        used = len(prefix) + sum(_visible_width(w) + 1 for w in current) - (1 if current else 0)
        if current and used + 1 + wide > width:
            out.append(prefix + " ".join(current))
            current, prefix = [], hang
        current.append(word)
    out.append(prefix + " ".join(current))
    return out


def render_markdown(text: str, width: int) -> str:
    """Renders markdown as the live session draws it, wrapping all but fenced blocks."""
    width = max(width, 20)
    out: list[str] = []
    lines = text.split("\n")
    fenced = False
    i = 0
    while i < len(lines):
        line = lines[i]
        i += 1
        if _MD_FENCE.match(line):
            fenced = not fenced
            out.append(f"{_FG_QUIET}{line}{_FG_OFF}")
            continue
        if fenced:
            out.append(f"{_FG_CODE}{line}{_FG_OFF}")
            continue
        if _MD_TABLE.match(line) and i < len(lines) and _MD_TABLE_SEP.match(lines[i]):
            table = [line]
            while i < len(lines) and _MD_TABLE.match(lines[i]):
                table.append(lines[i])
                i += 1
            out.extend(_draw_table(table, width))
            continue
        if not line.strip():
            out.append("")
            continue
        if _MD_RULE.match(line):
            out.append(f"{_FG_QUIET}{'─' * min(width, 60)}{_FG_OFF}")
            continue
        heading = MD_HEADING.match(line)
        if heading:
            drawn = f"{_BOLD}{_FG_HEADING}{_inline_markup(heading.group(2))}{_FG_OFF}{_BOLD_OFF}"
            out.extend(_wrap(drawn, width))
            continue
        out.extend(_wrap(_inline_markup(line), width))
    return "\n".join(out)


def _draw_table(table: list[str], width: int) -> list[str]:
    """Draws a pipe table as an aligned grid, or as dimmed source if wider than `width`."""
    rows = [
        [_inline_markup(cell.strip()) for cell in line.strip().strip("|").split("|")]
        for line in table
        if not _MD_TABLE_SEP.match(line)
    ]
    count = max(len(row) for row in rows)
    rows = [row + [""] * (count - len(row)) for row in rows]
    widths = [max(_visible_width(row[col]) for row in rows) for col in range(count)]
    if sum(widths) + 3 * count + 1 > width:
        return [f"{_FG_QUIET}{line}{_FG_OFF}" for line in table]
    bar = f" {_FG_QUIET}│{_FG_OFF} "
    padded = [
        [cell + " " * (widths[col] - _visible_width(cell)) for col, cell in enumerate(row)]
        for row in rows
    ]
    edge = f"{_FG_QUIET}│{_FG_OFF}"
    drawn = [f"{edge} " + bar.join(row) + f" {edge}" for row in padded]
    if len(drawn) > 1:
        rule = "┼".join("─" * (col_width + 2) for col_width in widths)
        drawn.insert(1, f"{_FG_QUIET}├{rule}┤{_FG_OFF}")
    return drawn


def _drop_live_screen(rendered: str, screen: str) -> str:
    """Returns the record minus the tail that attaching will repaint.

    The screen ends in an input box the record lacks, so the overlap is the screen's head.
    Words are matched, not rows, since the two sides wrap differently. Without a seam the
    record stays whole.
    """
    if not screen:
        return rendered
    rows_on_screen = screen.replace("\r\n", "\n").split("\n")
    drawn = [row for row in (_comparable(r) for r in rows_on_screen) if row]
    stream = " ".join(drawn)
    if not stream:
        return rendered
    # Spaces removed too, since rejoining wrapped rows splits a word the terminal broke.
    packed = stream.replace(" ", "")
    rows = rendered.split("\n")
    cut, anchors, broke = len(rows), 0, -1
    for i in range(len(rows) - 1, -1, -1):
        line = _comparable(rows[i])
        # Short and blank rows collide by chance, so they never decide a cut or end the walk.
        if len(line) < _MIN_ANCHOR:
            continue
        # Contiguous matches only. Against a deep replay a bag-of-words score finds
        # any prose present and would cut text the screen never shows.
        if line not in stream and line.replace(" ", "") not in packed:
            broke = i
            break
        cut, anchors = i, anchors + 1
    # The screen often starts mid-paragraph, so the first unmatched row is split at
    # the word the screen picks up from.
    if broke >= 0:
        head = _split_at_repaint(rows[broke], drawn)
        if head is not None:
            # A word run that starts a screen row is positional evidence on its own.
            return "\n".join([*rows[:broke], head])
    # Two substantial lines, since one paragraph quoted in a tool result is a coincidence.
    return "\n".join(rows[:cut]) if anchors >= 2 else rendered


def _split_at_repaint(row: str, drawn: list[str]) -> str | None:
    """Returns the head of a record row whose tail is where the screen begins, or None.

    The tail is the row's longest suffix of at least `_MIN_MATCH_WORDS` comparable words
    that starts with a whole drawn row.
    """
    words = _comparable(row).split(" ")
    starts = [d for d in drawn if len(d.split(" ")) >= _MIN_MATCH_WORDS]
    for k in range(len(words) - 1, _MIN_MATCH_WORDS - 1, -1):
        suffix = " ".join(words[-k:])
        if not any(suffix.startswith(d) for d in starts):
            continue
        # The source position from which the rest of the row reduces to that suffix.
        first = words[-k]
        at = row.find(first)
        while at > 0:
            if _comparable(row[at:]) == suffix:
                head = row[:at].rstrip()
                # A head that keeps no words is a marker stub, not a seam.
                if not re.search(r"\w", head):
                    return None
                # Close a span the cut opened, or the marker leaks into later rows.
                for mark in ("**", "`"):
                    if head.count(mark) % 2:
                        head += mark
                return head
            at = row.find(first, at + 1)
        return None
    return None


def without_escapes(text: str) -> str:
    """Returns terminal output without its escape sequences."""
    return _ESC_REST.sub("", _ANSI.sub("", _OSC.sub("", text)))


def screen_from_replay(data: bytes) -> str:
    """Returns the text fragments of a raw replay, for seam matching only.

    A superset of what stays visible, so it errs toward trimming.
    """
    text = without_escapes(data.decode("utf-8", "replace"))
    return "".join(ch if ch == "\n" or ch >= " " else "\n" for ch in text)


def _records(path: Path):
    """Yields each JSON record of a transcript file, skipping lines that do not parse.

    Raises OSError when the file cannot be read.
    """
    with path.open("r", encoding="utf-8", errors="replace") as fh:
        for line in fh:
            try:
                yield json.loads(line)
            except ValueError:
                continue


def records(cid: str):
    """Yields the records of a conversation's transcript, oldest first.

    Raises OSError when there is no transcript or it cannot be read.
    """
    path = transcript(cid)
    if path is None:
        raise FileNotFoundError(f"no transcript of {cid}")
    for obj in _records(path):
        if isinstance(obj, dict):
            yield obj


def claude_records(cid: str) -> list[dict]:
    """Returns the records of a Claude conversation's transcript, oldest first, or none."""
    if not CONVERSATION_RE.fullmatch(cid):
        return []
    try:
        return list(records(cid))
    except OSError:
        return []


def _claude_entries(cid: str) -> list[tuple[str, str]]:
    """Returns a Claude conversation's `(role, text)` messages, oldest first."""
    if not CONVERSATION_RE.fullmatch(cid):
        return []
    matches = sorted(PROJECTS_DIR.glob(f"*/{cid}.jsonl"))
    if not matches:
        return []
    # Newest, if the id exists under several launch directories.
    path = max(matches, key=lambda p: p.stat().st_mtime if p.exists() else 0)
    try:
        return [e for e in map(entry_text, _records(path)) if e is not None]
    except OSError:
        return []


# Codex files its own context as user messages, each block one whole tagged element.
_CODEX_CONTEXT = re.compile(r"<([a-z_]+)[\s>].*</\1>", re.S)
# Pasted images arrive as an opening and a closing tag around the picture.
_CODEX_MACHINERY = ("# AGENTS.md instructions", "<image ", "</image>")


def codex_entry(obj: object) -> tuple[str, str] | None:
    """Returns `(role, text)` from a rollout record's message text only, else None."""
    payload = _codex_payload(obj, "message")
    if payload is None or obj.get("type") != "response_item":
        return None
    role = payload.get("role")
    content = payload.get("content")
    if role not in ("user", "assistant") or not isinstance(content, list):
        return None
    blocks = [
        block["text"].strip()
        for block in content
        if isinstance(block, dict) and isinstance(block.get("text"), str)
    ]
    if role == "user":
        blocks = [
            b
            for b in blocks
            if not b.startswith(_CODEX_MACHINERY) and not _CODEX_CONTEXT.fullmatch(b)
        ]
    text = "\n\n".join(b for b in blocks if b)
    return (role, text) if text else None


def codex_messages(cid: str) -> list[tuple[str, str, float | None]]:
    """Returns a Codex conversation's `(role, text, time)` messages, oldest first.

    The rollout is only appended to. A turn taken back stays in it, followed by a record
    saying how many of the latest turns were dropped. Raises OSError as `records` does.
    """
    entries: list[tuple[str, str, float | None]] = []
    for obj in records(cid):
        rollback = _codex_payload(obj, "thread_rolled_back")
        turns = rollback.get("num_turns") if rollback else None
        if isinstance(turns, int) and turns > 0:
            starts = [i for i, (role, *_) in enumerate(entries) if role == "user"]
            del entries[starts[-turns] if turns <= len(starts) else 0 :]
            continue
        entry = codex_entry(obj)
        if entry is not None:
            entries.append((*entry, entry_time(obj)))
    return entries


def transcript_text(cid: str, screen: str = "", width: int = 0, live: bool = True) -> str:
    """Returns the conversation as `--resume` would reprint it, rendered for a terminal.

    A pty's scrollback misses the middle of long messages. Lines end in `\r\n` for a raw
    terminal. Empty when nothing is found, so the caller can fall back. `live` ends it with
    the line that parts it from the running session below.
    """
    if not cid:
        return ""
    codex = agents.of_conversation(cid) == agents.CODEX
    entries = []
    with contextlib.suppress(OSError):
        entries = [e[:2] for e in codex_messages(cid)] if codex else _claude_entries(cid)
    parts = [f"\x1b[1m❯ {text}\x1b[0m" if role == "user" else text for role, text in entries]
    if not parts:
        return ""
    rendered = "\n\n".join(parts)
    # Before the length cap, so the cap measures what will actually be sent.
    rendered = _drop_live_screen(rendered, screen)
    if not rendered.strip():
        return ""
    if len(rendered) > TRANSCRIPT_TEXT_MAX:
        rendered = rendered[-TRANSCRIPT_TEXT_MAX:]
    # Drawn last, so the seam and the cap work on plain source without escape codes.
    rendered = render_markdown(rendered, width or 100)
    if live:
        rendered += "\n\n\x1b[2m── saved conversation above · live session below ──\x1b[0m\n"
    return rendered.replace("\n", "\r\n")
