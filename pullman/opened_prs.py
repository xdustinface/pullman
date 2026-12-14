"""Finds the pull requests each work card's sessions opened, by reading their transcripts.

A command counts when it runs `gh pr create` and its output names a pull request. When it ran
is kept with the number, so `opened_by` can check that GitHub created the pull request at that
moment. A session that only mentions a pull request is never linked to it.
"""

from __future__ import annotations

import contextlib
import json
import re
from pathlib import Path

from . import agents, conversations, sessions, todos, workflow
from .providers import UnreadableState, read_state, write_json

# In the workflow directory. Holds what was found and how far each transcript was read, since
# a board's transcripts can run to gigabytes.
STATE_FILE = "opened-prs.json"

_CREATE_RE = re.compile(r"\bgh\b[^\n|;&]*\bpr\s+create\b")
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


def scan(repo: str) -> dict[str, dict[str, list]]:
    """Returns, per work card id, each number its commands named and when those commands ran.

    Only what the transcripts gained since the last scan is read. Raises `UnreadableState` when
    the cards or the stored result cannot be read.
    """
    path = workflow.directory() / STATE_FILE
    held = read_state(path, dict)
    url = re.compile(rf"github\.com/{re.escape(repo)}/pull/(\d+)", re.IGNORECASE)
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
        card = {"prs": {}, "read": {}, "calls": {}, "threads": [], **(held.get(card_id) or {})}
        # A copy, so the comparison with `held` below sees what changed.
        cards[card_id] = card = json.loads(json.dumps(card))
        for each in [cid, *replaced]:
            _read_conversation(each, card, url)
        # A Codex subagent is a conversation of its own, and can start further ones.
        for thread in card["threads"]:
            _read_conversation(agents.CODEX_PREFIX + thread, card, url)
    if cards != held:
        workflow.directory().mkdir(parents=True, exist_ok=True)
        write_json(path, cards)
    return {card_id: card["prs"] for card_id, card in cards.items()}


def _read_conversation(cid: str, card: dict, url: re.Pattern) -> None:
    codex = agents.of_conversation(cid) == agents.CODEX
    for path in conversations.transcript_files(cid):
        if path.suffix == ".jsonl":
            with contextlib.suppress(OSError):
                _read_new(path, card, url, _codex_record if codex else _claude_record)


def _read_new(path: Path, card: dict, url: re.Pattern, take) -> None:
    """Passes each record `path` gained since the last read to `take`."""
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
            if (
                b"pr create" in line
                or b"_thread_id" in line
                or (card["calls"] and b'"tool_result"' in line)
            ):
                # A record of an unknown shape is skipped, or it would stop every later scan too.
                with contextlib.suppress(ValueError, TypeError, AttributeError):
                    obj = json.loads(line)
                    if isinstance(obj, dict):
                        take(obj, card, url)
    card["read"][path.name] = at


def _note(card: dict, url: re.Pattern, output: object, start: float, end: float) -> None:
    for number in dict.fromkeys(url.findall(json.dumps(output))):
        card["prs"].setdefault(number, []).append([start, end])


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
