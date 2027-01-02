"""Reads what each task card's sessions did from their transcripts: the pull requests they
opened, the messages the person sent them and the files they edited.

A command counts when it runs `gh pr create` and its output names a pull request. `created`
also counts `gh issue create` and the issue it names. When it ran
is kept with the number, so `opened_by` can check that GitHub created the pull request at that
moment. A session that only mentions a pull request is never linked to it.
"""

from __future__ import annotations

import contextlib
import json
import re
from pathlib import Path

from . import agents, conversations, labels, sessions, todos, workflow
from .account_mover import BOARD_PROMPTS
from .claude_driver import INTERRUPTED
from .providers import UnreadableState, read_state, write_json

# In the workflow directory. Holds what was found and how far each transcript was read, since
# a board's transcripts can run to gigabytes.
STATE_FILE = "opened-prs.json"

_CREATE_RE = re.compile(r"\bgh\b[^\n|;&]*\b(?:pr|issue)\s+create\b")
_USER_RE = re.compile(rb'"(?:type|role)": ?"(?:user|queued_command)"')
_EDIT_RE = re.compile(rb'"name": ?"(?:Edit|MultiEdit|Write|NotebookEdit)"|"type": ?"FileChange"')
# What Claude files as the person's message although another session or the CLI wrote it.
_NOT_TYPED = ("Another Claude session sent a message:", INTERRUPTED)
# How a record starts that runs a command such as `/model` or `! ls`. A skill's starts otherwise.
_LOCAL_COMMAND = ("<command-name>", "<bash-input>")
# How far this machine's clock may be from GitHub's, in seconds.
CLOCK_SLACK = 60.0


def opened_by(card: dict, by_pr: dict[str, dict]) -> list[str]:
    """Returns the pull requests in `by_pr` that one card of `scan` opened, newest first."""
    found = []
    for number, spans in card.items():
        created = (by_pr.get(number) or {}).get("created_ts")
        if created is not None and any(
            start - CLOCK_SLACK <= created <= end + CLOCK_SLACK for start, end in spans
        ):
            found.append(number)
    return sorted(found, key=int, reverse=True)


def labelled_prs(card_id: str) -> list[str]:
    """Returns the pull requests the task card's session labelled."""
    try:
        return labels.pull_requests(workflow.claude_id(card_id, sessions.WORK_KIND) or "")
    except UnreadableState:
        return []


def linked_prs(card_id: str, by_pr: dict[str, dict], opened: dict[str, list]) -> list[str]:
    """Returns the pull requests on the board that a task card's sessions opened or work on.

    Open ones come first, and the first is the one the card's session is shown working on.
    `opened` is the card's entry from `Board.opened_prs`. The pull requests the session
    labelled count too, and so does the one on the branch it works on, which another session
    may have opened. A fork's branch does not count, since its name says nothing about a local
    branch. An open pull request on the branch wins over finished ones, and several open
    ones link none.
    """
    try:
        cid = workflow.claude_id(card_id, sessions.WORK_KIND)
    except UnreadableState:
        return []
    if not cid:
        return []
    named = [pr for pr in labels.pull_requests(cid) if pr in by_pr]
    branch = labels.work_branch({"id": card_id, "session": cid})
    on_branch = [
        pr
        for pr, pull in by_pr.items()
        if branch and not pull.get("fork") and pull.get("branch") == branch
    ]
    on_branch = [pr for pr in on_branch if by_pr[pr].get("state", "OPEN") == "OPEN"] or on_branch
    if len(on_branch) > 1:
        on_branch = []
    found = dict.fromkeys(named + on_branch + opened_by(opened, by_pr))
    return sorted(found, key=lambda pr: by_pr[pr].get("state", "OPEN") != "OPEN")


def scan(repo: str | None) -> dict[str, dict[str, list]]:
    """Returns, per task card id, each number its commands named and when those commands ran.

    Only what the transcripts gained since the last scan is read. Without a `repo` no pull
    request is looked for, and the messages and files are still counted. Raises
    `UnreadableState` when the cards or the stored result cannot be read.
    """
    path = workflow.directory() / STATE_FILE
    held = read_state(path, dict)
    # `(?!)` matches nothing.
    link = rf"github\.com/{re.escape(repo)}/pull/(\d+)" if repo else r"(?!)"
    url = re.compile(link, re.IGNORECASE)
    cards = {}
    for card_id in todos.remembered_ids():
        try:
            cid = workflow.claude_id(card_id, sessions.WORK_KIND)
            replaced = workflow.superseded_ids(card_id, sessions.WORK_KIND)
        except UnreadableState:
            # Kept as it was, or its transcripts would all be read again.
            if card_id in held:
                cards[card_id] = held[card_id]
            continue
        if not cid:
            continue
        card = held.get(card_id) or {}
        # A card last read before everything below was kept, or without a repo to find pull
        # requests in, is read again from the start. What it found is kept, since a transcript it
        # came from may be deleted by now.
        if "answered_at" not in card or (repo and card.get("unlinked")):
            kept = {"prs": card.get("prs") or {}, "threads": card.get("threads") or []}
            card = {**kept, "read": {}, "calls": {}, "turns": 0, "files": [], "answered_at": 0}
        # A copy, so the comparison with `held` below sees what changed.
        cards[card_id] = card = json.loads(json.dumps(card))
        if not repo:
            card["unlinked"] = True
        _read_all([cid, *replaced], card, url)
    if cards != held:
        workflow.directory().mkdir(parents=True, exist_ok=True)
        write_json(path, cards)
    return {card_id: card["prs"] for card_id, card in cards.items()}


def created(cids: list[str], repo: str) -> dict[str, list]:
    """Returns each number these conversations' commands created in `repo`, as `scan` does.

    Issues count too. The transcripts are read whole and nothing is stored, so it also answers
    for a conversation no task card holds.
    """
    card = {"prs": {}, "threads": [], "read": {}, "calls": {}}
    card |= {"turns": 0, "files": [], "answered_at": 0}
    link = rf"github\.com/{re.escape(repo)}/(?:pull|issues)/(\d+)"
    _read_all(cids, card, re.compile(link, re.IGNORECASE))
    return card["prs"]


def counts() -> dict[str, dict[str, float]]:
    """Returns the `turns`, `files` and `answered_at` of the last scan, per task card id.

    Those are the messages the person sent the card's sessions, the files they edited without
    their subagents, and when the person last answered them, 0 for never. Raises
    `UnreadableState` when the stored result cannot be read.
    """
    held = read_state(workflow.directory() / STATE_FILE, dict)
    return {
        card_id: {
            "turns": card.get("turns") or 0,
            "files": len(card.get("files") or []),
            "answered_at": card.get("answered_at") or 0,
        }
        for card_id, card in held.items()
    }


def _read_all(cids: list[str], card: dict, url: re.Pattern) -> None:
    for cid in cids:
        _read_conversation(cid, card, url)
    # A Codex subagent is a conversation of its own, and can start further ones.
    for thread in card["threads"]:
        _read_conversation(agents.CODEX_PREFIX + thread, card, url, own=False)


def _read_conversation(cid: str, card: dict, url: re.Pattern, own: bool = True) -> None:
    codex = agents.of_conversation(cid) == agents.CODEX
    for path in conversations.transcript_files(cid):
        if path.suffix == ".jsonl":
            with contextlib.suppress(OSError):
                _read_new(path, card, url, codex, own)


def _read_new(path: Path, card: dict, url: re.Pattern, codex: bool, own: bool) -> None:
    """Reads each record `path` gained since the last read. Only an `own` one is counted."""
    take = _codex_record if codex else _claude_record
    at = card["read"].get(path.name, 0)
    if path.stat().st_size <= at:
        return
    with path.open("rb") as fh:
        fh.seek(at)
        for line in fh:
            # The last line may still be being written.
            if not line.endswith(b"\n"):
                break
            at += len(line)
            # Parsing every line of a long transcript is slow, so most are passed over unparsed.
            result = b'"tool_result"' in line
            creates = b"pr create" in line or b"issue create" in line
            opens = creates or b"_thread_id" in line or (card["calls"] and result)
            said = b'"answers"' in line if result else _USER_RE.search(line)
            if codex and b"function_call_output" in line and b'\\"answers\\"' in line:
                said = True
            counted = own and (said or _EDIT_RE.search(line))
            if opens or counted:
                # A record of an unknown shape is skipped, or it would stop every later scan too.
                with contextlib.suppress(ValueError, TypeError, AttributeError):
                    obj = json.loads(line)
                    if isinstance(obj, dict):
                        take(obj, card, url)
                        if counted:
                            _count(obj, card, codex)
    card["read"][path.name] = at


def typed(obj: dict) -> str:
    """Returns the message the person typed in a Claude record, or "" for any other record."""
    origin = obj.get("origin")
    if isinstance(origin, dict) and origin.get("kind", "human") != "human":
        return ""
    if obj.get("isSidechain") or obj.get("isCompactSummary"):
        return ""
    role, text = conversations.entry_text(obj) or ("", "")
    return text if role == "user" and not text.startswith(_NOT_TYPED) else ""


def sent_mid_turn(rec: dict) -> dict | None:
    """Returns a message the person sent while the agent worked as a record of its own, or None."""
    held = rec.get("attachment")
    if rec.get("type") != "attachment" or not isinstance(held, dict):
        return None
    if held.get("type") != "queued_command" or held.get("commandMode") != "prompt":
        return None
    message = {"content": held.get("prompt")}
    return {"type": "user", "message": message, **{k: held.get(k) for k in ("origin", "isMeta")}}


def _by_board(text: str) -> bool:
    """Whether the board sent this message by itself."""
    return any(own in text for own in BOARD_PROMPTS)


def _answers(obj: dict, text: str) -> bool:
    """Whether the person answers the agent with this record, whose typed message is `text`.

    A pick on a question card does, and is no message. A local command and the prompts the
    board sends by itself do not, though they are filed as messages.
    """
    result = obj.get("toolUseResult")
    payload = obj.get("payload")
    if isinstance(payload, dict) and payload.get("type") == "function_call_output":
        # The output of any other call can be plain text, or no text at all.
        with contextlib.suppress(ValueError, TypeError):
            result = json.loads(payload.get("output"))
    if isinstance(result, dict) and result.get("answers"):
        return True
    raw = "".join(conversations.text_blocks(obj) or [])
    return bool(text) and not _by_board(text) and not raw.startswith(_LOCAL_COMMAND)


def _count(obj: dict, card: dict, codex: bool) -> None:
    """Adds what the person said, or the files the session edited, to the card."""
    if obj.get("isSidechain"):
        return
    message = obj
    if codex:
        role, text = conversations.codex_entry(obj) or ("", "")
        text = text if role == "user" else ""
        payload = obj.get("payload")
        item = payload.get("item") if isinstance(payload, dict) else None
        changes = item.get("changes") if isinstance(item, dict) else None
        files = list(changes) if isinstance(changes, dict) else []
    else:
        message = sent_mid_turn(obj) or obj
        text = typed(message)
        content = (obj.get("message") or {}).get("content")
        files = [
            (block.get("input") or {}).get("file_path")
            or (block.get("input") or {}).get("notebook_path")
            for block in (content if isinstance(content, list) else [])
            if isinstance(block, dict) and block.get("type") == "tool_use"
        ]
    card["turns"] += bool(text) and not _by_board(text)
    if _answers(message, text):
        # A replaced conversation is read after the one in use.
        card["answered_at"] = max(card["answered_at"], conversations.entry_time(obj) or 0)
    card["files"] += [f for f in dict.fromkeys(files) if f and f not in card["files"]]


def _note(card: dict, url: re.Pattern, output: object, start: float, end: float) -> None:
    for number in dict.fromkeys(url.findall(json.dumps(output))):
        spans = card["prs"].setdefault(number, [])
        if [start, end] not in spans:
            spans.append([start, end])


def _claude_record(obj: dict, card: dict, url: re.Pattern) -> None:
    """Pairs a Claude command with its result, which is a later record."""
    content = (obj.get("message") or {}).get("content")
    at = conversations.entry_time(obj)
    if at is None or not isinstance(content, list):
        return
    for block in content:
        if not isinstance(block, dict):
            continue
        if block.get("type") == "tool_use":
            command = (block.get("input") or {}).get("command")
            if isinstance(command, str) and _CREATE_RE.search(command):
                card["calls"][str(block.get("id"))] = at
        elif block.get("type") == "tool_result":
            start = card["calls"].pop(str(block.get("tool_use_id")), None)
            if start is not None:
                _note(card, url, block.get("content"), start, at)


def _codex_record(obj: dict, card: dict, url: re.Pattern) -> None:
    """Reads a finished Codex command, or the threads of the subagents an item names."""
    payload = obj.get("payload")
    item = payload.get("item") if isinstance(payload, dict) else None
    if not isinstance(item, dict):
        return
    if item.get("type") in ("CollabAgentToolCall", "SubAgentActivity"):
        for thread in [*(item.get("receiver_thread_ids") or []), item.get("agent_thread_id")]:
            if isinstance(thread, str) and thread and thread not in card["threads"]:
                card["threads"].append(thread)
    elif item.get("type") == "CommandExecution":
        start, end = payload.get("started_at_ms"), payload.get("completed_at_ms")
        command = item.get("command")
        text = " ".join(map(str, command)) if isinstance(command, list) else str(command)
        if start and end and _CREATE_RE.search(text):
            _note(card, url, item.get("aggregated_output"), start / 1000, end / 1000)
