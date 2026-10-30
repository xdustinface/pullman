"""Following a session's conversation when `/clear` moves it.

The board pins a conversation id when it launches a session (`claude
--session-id <uuid>`) and remembers it, so the keep-warm bound can reclaim the
process while the conversation survives on disk: reopening resumes it where it
stopped. That holds for everything the board itself does to a session.

`/clear` is the one thing it does not survive, and it fails silently. Clearing
does not empty a conversation in place — it starts a *new* one, under a new
id, in a new transcript whose first record has no parent. Nothing on disk links
the two. So the remembered id goes on naming the conversation from before the
clear, and the next recovery brings that one back while everything done since
sits orphaned under an id nobody recorded. Measured on a live board: a work
session was cleared, worked in for an hour, evicted, and came back showing the
conversation it had been cleared of, with the hour unreachable.

The live id is readable, though. Claude keeps a per-process record at
`~/.claude/sessions/<pid>.json` naming the conversation that process is in
*now* rather than the one it was launched with, and it is updated across a
clear. So the board follows it: find the process still carrying a remembered id
in its arguments, ask that file what the conversation has become, and record
the answer.

Every failure here is silent and keeps the remembered id, because that file is
Claude's own bookkeeping rather than an interface it promises. A version that
stops writing it, or writes it somewhere else, leaves the board exactly where
it was before this module existed — which is the bug, and no worse than it.
"""

from __future__ import annotations

import contextlib
import json
import re
import subprocess
from pathlib import Path

import workflow

# Claude's per-process record of the conversation a running instance is in.
# A module global rather than a constant so a test can point it at a directory
# it wrote itself, instead of depending on whatever is running on the machine.
SESSIONS_DIR = Path.home() / ".claude" / "sessions"

# Where Claude files each conversation's transcript, one directory per launch
# cwd, one `<conversation-id>.jsonl` per conversation. A module global for the
# same reason as SESSIONS_DIR: a test points it at a directory it wrote.
PROJECTS_DIR = Path.home() / ".claude" / "projects"

# The most rendered transcript a terminal is handed, keeping the newest end.
# Far above any real conversation seen so far; this is a runaway bound, not a
# working limit.
TRANSCRIPT_TEXT_MAX = 8 * 1024 * 1024

# How long the process scan may take. This runs on the poll the page already
# does, so a `ps` that will not answer has to cost a skipped refresh rather
# than a stalled board.
SCAN_TIMEOUT = 5.0

# A conversation id as it appears on a command line. Matched by shape rather
# than by the flag in front of it, because the board launches Claude two ways
# — `--session-id` for a new conversation and `--resume` for one it is
# bringing back — and both are ids worth following.
CONVERSATION_RE = re.compile(r"[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}")


def _is_claude(command: str) -> bool:
    """Whether this command line is Claude itself rather than something around it.

    The board launches Claude through a shell, and a backend's own runner keeps
    the whole command line in its arguments, so one id shows up on two or three
    processes of which exactly one is Claude. Asked of the program being run,
    not of the line as a whole, because every wrapper mentions `claude`
    somewhere in the arguments it is passing on.
    """
    program = command.split(" ", 1)[0]
    return program.rsplit("/", 1)[-1] == "claude"


def _scan() -> dict[str, list[int]]:
    """Which processes name each conversation id, by id, Claude's own first.

    One `ps` for the whole board rather than a lookup per session: this runs on
    a poll and the board holds twenty sessions at its default cap.

    The wrappers are kept rather than filtered out, so a launch this does not
    recognise still resolves, but they are ordered behind Claude itself. Order
    is the whole guard against a reused pid: Claude removes its pid file when
    it exits, but the board's own eviction kills it outright, so a file can
    outlive its process. Reading a wrapper that inherited that pid would answer
    with a conversation belonging to somebody else, and recording *that* is
    worse than the fault this module fixes.
    """
    try:
        proc = subprocess.run(  # noqa: S603 - fixed argv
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
        for cid in CONVERSATION_RE.findall(command):
            candidates = found.setdefault(cid, [])
            if _is_claude(command):
                candidates.insert(0, int(pid))
            else:
                candidates.append(int(pid))
    return found


def _recorded_id(pid: int) -> str | None:
    """The conversation this process says it is in, or None if it will not say.

    Unreadable, unparseable and absent are one answer on purpose: each means
    the same thing to the caller, which is that this pid cannot be used to
    follow anything.
    """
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
    """The conversation these processes are in now, or None if none will say.

    Candidates are tried in the order `_scan` put them, which is Claude's own
    process first. Only Claude writes a pid file, so a wrapper normally answers
    nothing and is skipped; taking the first *answer* rather than the first pid
    is what makes that work without this module having to know how any backend
    spells its launch.
    """
    for pid in pids:
        current = _recorded_id(pid)
        if current is not None:
            return current
    return None


def _has_transcript(cid: str) -> bool:
    """Whether Claude has filed a transcript for this conversation anywhere."""
    return any(PROJECTS_DIR.glob(f"*/{cid}.jsonl"))


# Where each conversation's transcript was found, since finding it means a glob
# across every project directory and a transcript never moves once filed.
_TRANSCRIPTS: dict[str, Path] = {}


def _transcript(cid: str | None) -> Path | None:
    if not cid:
        return None
    path = _TRANSCRIPTS.get(cid)
    if path is None:
        path = next(iter(PROJECTS_DIR.glob(f"*/{cid}.jsonl")), None)
        if path is None:
            return None
        _TRANSCRIPTS[cid] = path
    return path


# How far back from the end of a transcript to look for its last reply. One
# entry can run to hundreds of kilobytes when a tool printed a lot, and the
# whole file can run to gigabytes, so it is never read from the start.
CONTEXT_TAIL_BYTES = 4 * 1024 * 1024


def context_tokens(cid: str | None) -> int | None:
    """How much context this conversation's last reply was sent, or None.

    The same figure the status line shows: the reply's input plus what it read
    from and wrote to the prompt cache. A compaction shrinks it with no special
    handling, since the next reply is sent the summary instead.
    """
    path = _transcript(cid)
    if path is None:
        return None
    try:
        with path.open("rb") as fh:
            fh.seek(0, 2)
            fh.seek(max(fh.tell() - CONTEXT_TAIL_BYTES, 0))
            tail = fh.read().decode("utf-8", errors="replace")
    except OSError:
        return None
    for line in reversed(tail.splitlines()):
        if '"usage"' not in line:
            continue
        try:
            entry = json.loads(line)
        except ValueError:
            continue
        if not isinstance(entry, dict) or entry.get("isSidechain"):
            continue
        if entry.get("type") != "assistant":
            continue
        usage = (entry.get("message") or {}).get("usage")
        if not isinstance(usage, dict):
            continue
        keys = ("input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens")
        return sum(int(usage.get(k) or 0) for k in keys)
    return None


def last_written(cid: str | None) -> float | None:
    """When this conversation, or any agent it started, last wrote its transcript.

    A run delegated to a background workflow leaves its own session silent at
    the prompt while the agents work, so the session's output says nothing
    about whether the run is moving. The agents' transcripts do: each one is
    written on every reply and tool result. None when no transcript is found,
    which is no evidence either way.
    """
    path = _transcript(cid)
    if path is None:
        return None
    files = [path, *(f for f in (path.parent / cid / "subagents").rglob("*") if f.is_file())]
    stamps = []
    for f in files:
        with contextlib.suppress(OSError):
            stamps.append(f.stat().st_mtime)
    return max(stamps, default=None)


def follow(live) -> dict[str, str]:
    """Record where each live session's conversation has moved to.

    Returns the sessions that moved, name to new id, so a caller can say so
    rather than having the change happen invisibly.

    Only a live session is worth asking about, and only while it is live: once
    the process is gone there is nothing left to read, and the remembered id is
    all there is. That is the whole reason this rides the poll instead of being
    checked at the moment a session is brought back.

    Anything unanswerable leaves the remembered id alone — a session the board
    never recorded an id for, a process it cannot find, a pid file that will
    not parse, or a process that reports the id it was launched with. Guessing
    here would break the case this exists to protect.

    Nor is a conversation followed until its transcript exists. A Claude that
    refuses to start, because the id it was launched with is already in use,
    still writes a pid file naming a fresh id first; following that left a
    pull request pointing at a conversation that never existed, in place of
    the real one.
    """
    running = _scan()
    moved: dict[str, str] = {}
    for session in live:
        remembered = workflow.claude_id(session.pr, session.kind)
        if not remembered:
            continue
        current = _current_id(running.get(remembered, []))
        if current is None or current == remembered or not _has_transcript(current):
            continue
        workflow.set_claude_id(session.pr, session.kind, current)
        moved[session.name] = current
    return moved


# The CLI wraps what the person typed when it arrives through a machine door:
# a slash command as <command-name> plus <command-args>, a `!` shell command as
# <bash-input>. Those are the person's words in different clothes, so they are
# unwrapped rather than dropped.
_COMMAND_NAME = re.compile(r"<command-name>\s*(.*?)\s*</command-name>", re.S)
_COMMAND_ARGS = re.compile(r"<command-args>\s*(.*?)\s*</command-args>", re.S)
_BASH_INPUT = re.compile(r"<bash-input>\s*(.*?)\s*</bash-input>", re.S)
# Injections that are machinery rather than words: reminders and caveats
# addressed to the model, notifications about background work, and the output
# of a `!` command. Matched on the block's opening tag so a person merely
# mentioning one mid-sentence is untouched.
_MACHINERY = (
    "<system-reminder>",
    "<local-command",
    "<task-notification>",
    "<bash-stdout",
    "Caveat:",
)


def _prose(block: str) -> str:
    """What one transcript block contributes to the conversation, often nothing."""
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


def _entry_text(obj: dict) -> tuple[str, str] | None:
    """`(role, text)` for a transcript entry that carries prose, else None.

    Text blocks only, deliberately. Tool calls, their results, attachments and
    the CLI's own bookkeeping records are the machinery of the conversation,
    not its transcript, and rendering them would bury the messages this exists
    to recover.
    """
    role = obj.get("type")
    if role not in ("user", "assistant"):
        return None
    # The CLI injects bookkeeping into the conversation as user messages —
    # reminders, command caveats, session-rename notes — and marks them
    # `isMeta`. They are addressed to the model, not written by the person, and
    # rendering them as the person's own words is what put a `<system-reminder>`
    # block behind a prompt marker on screen.
    if obj.get("isMeta"):
        return None
    content = (obj.get("message") or {}).get("content")
    if isinstance(content, str):
        blocks = [content]
    elif isinstance(content, list):
        blocks = [
            block.get("text", "")
            for block in content
            if isinstance(block, dict) and block.get("type") == "text"
        ]
    else:
        return None
    # The injections again, filtered per block rather than per message: the CLI
    # appends a reminder as an extra text block *beside* what the person
    # actually typed, so a message-level test lets it through embedded in real
    # prose.
    blocks = [text for text in (_prose(b) for b in blocks) if text]
    text = "\n\n".join(blocks)
    return (role, text) if text else None


def prose_count(cid: str) -> int | None:
    """How many prose entries the conversation holds, or None when it cannot say.

    A fingerprint, not a message count: one turn writes several entries and
    that is fine, because the only question asked of this is "has the
    conversation grown since the last time a pane reprinted it". It counts
    exactly what `transcript_text` renders, so the CLI's own bookkeeping —
    which a resume appends freely — never moves it, and only a real turn does.

    None means the conversation cannot be found at all, which callers treat as
    "nothing to resume from": relaunching a session whose conversation is gone
    would hand `--resume` nothing and open a blank one over the history.
    """
    if not cid or not CONVERSATION_RE.fullmatch(cid):
        return None
    matches = sorted(PROJECTS_DIR.glob(f"*/{cid}.jsonl"))
    if not matches:
        return None
    path = max(matches, key=lambda p: p.stat().st_mtime if p.exists() else 0)
    count = 0
    try:
        with path.open("r", encoding="utf-8", errors="replace") as fh:
            for line in fh:
                try:
                    if _entry_text(json.loads(line)) is not None:
                        count += 1
                except ValueError:
                    continue
    except OSError:
        return None
    return count


_ANSI = re.compile(r"\x1b\[[0-9;?]*[A-Za-z]")
# OSC sequences are invisible too — a drawn link is wrapped in them — so left
# in, every linked line on screen was unmatchable against its source.
_OSC = re.compile(r"\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)?")
# Whatever escape remains after CSI and OSC are gone: charset selects, keypad
# modes, a lone ESC a truncated buffer left behind.
_ESC_REST = re.compile(r"\x1b[()#%]?.")
# The same words wear different clothes on the two sides: the record carries
# markdown source, the screen carries what the program rendered from it.
_EMPHASIS = re.compile(r"[*_`]+")
# A table redresses hardest of all: pipes in the source, box-drawing glyphs and
# cell padding once drawn — none of them words, so none of them compared.
_RULING = re.compile(r"[|│─┼├┤┌┐└┘┬┴]+")
# How much text a line must carry before it may anchor a match. The record holds
# prose only and a live screen is mostly tool output, so the two meet exactly
# where a long answer is on screen — and that is the case worth catching, since
# it is the one a reader can read twice. Short rows collide by accident.
_MIN_ANCHOR = 24
# How many words a run must carry before it can place a seam on its own.
_MIN_MATCH_WORDS = 6


def _comparable(line: str) -> str:
    """One line reduced to the words it carries, for matching the two sides.

    Undressed the way the renderer will draw it: heading marks and list
    markers are markup on the record side and absent on the drawn side, and a
    marker left in scores a short heading just under the word-match threshold
    — which broke the trim walk on exactly the lines section breaks sit on.
    """
    line = _MD_LINK.sub(r"\1", _OSC.sub("", _ANSI.sub("", line))).lstrip()
    heading = _MD_HEADING.match(line)
    if heading:
        line = heading.group(2)
    line = _MD_BULLET.sub("", line)
    return " ".join(_RULING.sub(" ", _EMPHASIS.sub("", line)).split())


# Markdown, as far as a terminal is concerned. Deliberately a short list: the
# record is prose written for a reader, so what is worth drawing is emphasis,
# headings, code spans and links, and anything cleverer risks mangling text that
# was never markup in the first place.
_MD_FENCE = re.compile(r"^\s*```")
_MD_HEADING = re.compile(r"^(#{1,6})\s+(.*)$")
_MD_RULE = re.compile(r"^\s*([-*_])(?:\s*\1){2,}\s*$")
_MD_BULLET = re.compile(r"^([-*+] |\d+\. )")
_MD_TABLE = re.compile(r"^\s*\|.*\|\s*$")
_MD_TABLE_SEP = re.compile(r"^\s*\|(?:\s*:?-+:?\s*\|)+\s*$")
_MD_CODE_SPAN = re.compile(r"`([^`]+)`")
_MD_BOLD = re.compile(r"\*\*([^*]+)\*\*")
_MD_LINK = re.compile(r"\[([^\]]+)\]\(([^)]+)\)")

# Bold and colour are turned off by their own codes rather than by a full reset,
# so styling applied around a whole message — the `❯` that marks what the reader
# typed — survives the spans drawn inside it.
_BOLD, _BOLD_OFF = "\x1b[1m", "\x1b[22m"
_FG_OFF = "\x1b[39m"
_FG_CODE = "\x1b[38;5;150m"
_FG_LINK = "\x1b[38;5;110m"
_FG_HEADING = "\x1b[38;5;180m"
_FG_QUIET = "\x1b[38;5;244m"


def _visible_width(text: str) -> int:
    """How wide a run of text draws, ignoring the codes that colour it."""
    return len(_ANSI.sub("", text))


def _inline_markup(text: str) -> str:
    """Code spans, links and bold, drawn rather than spelled out.

    Code first, so backticks holding markup characters are claimed before those
    characters are read as markup themselves.
    """
    text = _MD_CODE_SPAN.sub(lambda m: f"{_FG_CODE}{m.group(1)}{_FG_OFF}", text)
    text = _MD_LINK.sub(lambda m: f"{_FG_LINK}{m.group(1)}{_FG_OFF}", text)
    return _MD_BOLD.sub(lambda m: f"{_BOLD}{m.group(1)}{_BOLD_OFF}", text)


def _wrap(line: str, width: int) -> list[str]:
    """One line broken at spaces, with a list item's continuation lined up.

    The terminal will otherwise break it mid-word at its own right edge, which is
    where `a loaded detail` became `a l` / `oaded detail`.
    """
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
    """The record drawn the way the live session below it draws the same words.

    The two halves of one view were disagreeing on everything: the record was
    served as raw source, so a reader saw `**bold**` complete with its asterisks,
    `## Verified` as a line beginning with hashes, and a link as its whole target
    — while the live session under the same divider showed all three drawn. The
    record was also handed over unwrapped, so the terminal broke it at its own
    right edge, mid-word, against Claude's wrapping at spaces.

    A fenced block is passed through untouched and unwrapped: its line breaks and
    its markup characters are its content.
    """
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
        heading = _MD_HEADING.match(line)
        if heading:
            drawn = f"{_BOLD}{_FG_HEADING}{_inline_markup(heading.group(2))}{_FG_OFF}{_BOLD_OFF}"
            out.extend(_wrap(drawn, width))
            continue
        out.extend(_wrap(_inline_markup(line), width))
    return "\n".join(out)


def _draw_table(table: list[str], width: int) -> list[str]:
    """A pipe table drawn as the aligned grid the live session shows.

    Cells are padded to the widest in their column, so the table reads as a
    grid rather than as ragged source under a live view drawing real ones. A
    table wider than the terminal is served as dimmed source instead —
    misaligned beats truncated.
    """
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
    """The record with the part the attach is about to repaint removed.

    The record holds the whole conversation, and attaching repaints the end of
    that same conversation — so without this the last screenful is printed
    twice, once as saved text and once as live output, and the reader scrolls
    through the same paragraphs back to back. Labelling the seam with a divider
    said where the repeat began without stopping it.

    The screen's *head* is the record's *tail*: what a session displays is the
    end of the conversation plus an input box under it, which the record has no
    equivalent of, so the overlap is matched from that end rather than by
    lining up the two tails.

    Matched by words rather than by whole rows, because the two sides wrap the
    same paragraph differently: the record holds it as one line, the screen as
    several rows broken at the terminal's width. Row equality therefore never
    matched a paragraph wider than the screen — the trim gave up on exactly the
    answers long enough to be worth trimming, and the reader scrolled through
    every one of them twice.

    A seam that cannot be found leaves the record whole. Seeing a screenful
    twice is a great deal better than losing the end of the conversation, which
    is the failure this whole path exists to end.
    """
    if not screen:
        return rendered
    rows_on_screen = screen.replace("\r\n", "\n").split("\n")
    drawn = [row for row in (_comparable(r) for r in rows_on_screen) if row]
    stream = " ".join(drawn)
    if not stream:
        return rendered
    # The second form has every space removed, because joining wrapped rows
    # back with spaces breaks a word the terminal happened to split.
    packed = stream.replace(" ", "")
    rows = rendered.split("\n")
    cut, anchors, broke = len(rows), 0, -1
    for i in range(len(rows) - 1, -1, -1):
        line = _comparable(rows[i])
        # Short and blank rows are carried along with whatever surrounds them.
        # They are the ones that collide by chance, so they never decide a cut
        # and never end the walk either — a wrapped fragment or a lone bullet
        # between two matching paragraphs must not stop it.
        if len(line) < _MIN_ANCHOR:
            continue
        # Contiguous only, never a bag-of-words score: against a deep replay
        # span the vocabulary is so large that any prose scores as present,
        # and the walk cut straight through a passage the renderer skipped —
        # handing the reader a hole where the record was the only copy.
        if line not in stream and line.replace(" ", "") not in packed:
            broke = i
            break
        cut, anchors = i, anchors + 1
    # The screen often begins partway through a paragraph: its top row is
    # wherever the last repaint happened to start. That paragraph is then half
    # on screen, which no whole-line test can settle — so it is split at the
    # word the screen picks up from, and the reader crosses the divider
    # mid-sentence rather than reading the sentence twice.
    if broke >= 0:
        head = _split_at_repaint(rows[broke], drawn)
        if head is not None:
            # An exact run of words that is also where a screen row begins is
            # positional evidence, and stands where two whole lines would.
            return "\n".join([*rows[:broke], head])
    # Two substantial lines, because one paragraph that happens to be quoted in
    # a tool result is a coincidence rather than the repaint.
    return "\n".join(rows[:cut]) if anchors >= 2 else rendered


def _split_at_repaint(row: str, drawn: list[str]) -> str | None:
    """The head of a record row whose tail is what the screen begins with.

    The record row is markdown source and the drawn rows are the rendered
    wrap of it, so the match is on comparable words: the longest suffix of
    the row, at least `_MIN_MATCH_WORDS` long, that begins with a whole drawn
    row. Returned as the source text before that point, or None when the row
    is not partly on screen at all — the caller then leaves the walk broken.
    """
    words = _comparable(row).split(" ")
    starts = [d for d in drawn if len(d.split(" ")) >= _MIN_MATCH_WORDS]
    for k in range(len(words) - 1, _MIN_MATCH_WORDS - 1, -1):
        suffix = " ".join(words[-k:])
        if not any(suffix.startswith(d) for d in starts):
            continue
        # The same words in their original clothes: the source position from
        # which the rest of the row reads, undressed, as exactly that suffix.
        first = words[-k]
        at = row.find(first)
        while at > 0:
            if _comparable(row[at:]) == suffix:
                head = row[:at].rstrip()
                # A head that keeps no words is a marker stub, not a seam.
                if not re.search(r"\w", head):
                    return None
                # A span the cut opened is closed again, so the head draws as
                # it would have — an unclosed marker would leak into the rows
                # after it.
                for mark in ("**", "`"):
                    if head.count(mark) % 2:
                        head += mark
                return head
            at = row.find(first, at + 1)
        return None
    return None


def screen_from_replay(data: bytes) -> str:
    """The text a raw replay will leave readable, for seam matching only.

    A replay is screen paints rather than a transcript: cursor moves, erases
    and colour changes around fragments of text. For deciding what the record
    need not print again, the fragments are all that matters, so every escape
    is dropped and every control byte becomes a row break. That is a superset
    of what ends up visible, which errs toward trimming text the replay will in
    fact repeat.
    """
    text = data.decode("utf-8", "replace")
    text = _ESC_REST.sub("", _ANSI.sub("", _OSC.sub("", text)))
    return "".join(ch if ch == "\n" or ch >= " " else "\n" for ch in text)


def transcript_text(cid: str, screen: str = "", width: int = 0) -> str:
    """The conversation as `--resume` would reprint it, rendered for a terminal.

    The faithful source, and the only one. A pty's scrollback cannot hold a
    full-screen program's long messages: the UI streams them by repainting its
    tail region in place, so only what scrolls off the top ever enters history
    and the middle of a long message never does. Measured on a live session:
    the pty scrollback held the headers of two sections and none of their
    bodies, while iTerm showed everything — because resuming reprints from
    this file, not from any terminal's memory.

    Newlines become `\r\n` because this is written straight into a terminal,
    where a bare line feed only moves down and the text staircases.

    Empty when the conversation cannot be found or holds no prose, so the
    caller can fall back rather than serve a blank scrollback.
    """
    if not cid or not CONVERSATION_RE.fullmatch(cid):
        return ""
    matches = sorted(PROJECTS_DIR.glob(f"*/{cid}.jsonl"))
    if not matches:
        return ""
    # Newest when the id somehow exists in several launch directories; ties are
    # impossible in practice and a stable pick beats an arbitrary one.
    path = max(matches, key=lambda p: p.stat().st_mtime if p.exists() else 0)
    parts: list[str] = []
    try:
        with path.open("r", encoding="utf-8", errors="replace") as fh:
            for line in fh:
                try:
                    entry = _entry_text(json.loads(line))
                except ValueError:
                    continue
                if entry is None:
                    continue
                role, text = entry
                if role == "user":
                    parts.append(f"\x1b[1m❯ {text}\x1b[0m")
                else:
                    parts.append(text)
    except OSError:
        return ""
    if not parts:
        return ""
    rendered = "\n\n".join(parts)
    # Before the length cap, so the cap measures what will actually be sent.
    rendered = _drop_live_screen(rendered, screen)
    if not rendered.strip():
        return ""
    if len(rendered) > TRANSCRIPT_TEXT_MAX:
        rendered = rendered[-TRANSCRIPT_TEXT_MAX:]
    # Drawn last, after the seam and the cap have both worked on plain source:
    # both compare and measure text, and doing either against escape codes would
    # count them as content. A caller that does not know the terminal's width
    # gets a readable column rather than no wrapping at all.
    rendered = render_markdown(rendered, width or 100)
    # The reader needs to know where the record stops and the live pty begins.
    rendered += "\n\n\x1b[2m── saved conversation above · live session below ──\x1b[0m\n"
    return rendered.replace("\n", "\r\n")
