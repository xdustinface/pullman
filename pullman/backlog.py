"""Per-session prompt backlogs: prompts queued behind a running session, fired in order.

One file per subject in the board's state directory, so a file that will not parse
costs one backlog rather than all of them. Write errors propagate, because the
operator was told the prompt is saved.
"""

from __future__ import annotations

import contextlib
import functools
import re
import threading
import time
import uuid
from pathlib import Path

from . import agents, todos
from .providers import UnreadableState, read_state, write_json

MAX_ITEMS = 50
MAX_SENT = 25
MAX_RAN = 200

# A subject becomes a filename, so anything else is refused rather than sanitised.
# A sanitiser would turn `../../etc/x` into a legal name and write it.
SUBJECT_RE = re.compile(r"^(pr-[0-9]{1,12}|work-[0-9a-f]{1,32})$")

# Set by `state.adopt` at startup. `None` until then, so an early use fails loudly
# instead of writing a backlog somewhere nobody looks.
BACKLOG_DIR: Path | None = None


# Every change loads a backlog, edits it and saves it back, and the autosend timer changes it
# from its own thread.
_lock = threading.Lock()
_sending: dict[str, str] = {}
# Sent rows whose move the disk did not take yet, by subject and id. Without them a prompt that
# was sent would still read as queued, and go out again after every turn.
_unsaved: dict[str, dict[str, dict]] = {}
SAVE_RETRY = 5.0


def _locked(change):
    """Runs `change` alone, so two threads changing a backlog never undo each other."""

    @functools.wraps(change)
    def alone(*args, **kwargs):
        with _lock:
            return change(*args, **kwargs)

    return alone


class BacklogError(Exception):
    """A backlog request that is refused before anything is written."""


def directory() -> Path:
    if BACKLOG_DIR is None:
        raise RuntimeError(
            "the board's state directory was never set; state.adopt() runs at startup"
        )
    return BACKLOG_DIR


def clean_subject(value: object) -> str:
    """Returns the validated subject, or raises `BacklogError`.

    Raising rather than returning `None` means a caller cannot skip the check and
    write over another subject's file.
    """
    text = str(value or "").strip()
    if not SUBJECT_RE.match(text):
        raise BacklogError(f"{text!r} is not a session this board keeps a backlog for")
    return text


def _path(subject: str) -> Path:
    return directory() / f"{subject}.json"


def load(subject: str) -> dict:
    """Returns this subject's queue, fired prompts and hold, or raises `UnreadableState`.

    `held` stops the queue from sending by itself when a turn ends. `ran` says for each turn or
    message that came from the queue when the user last touched its prompt, newest first. It
    outlives the prompt's row in `sent`, which Put back removes.
    """
    subject = clean_subject(subject)
    # Taken before the read, so a save in between cannot bring a sent prompt back.
    unsaved = dict(_unsaved.get(subject, {}))
    raw = read_state(_path(subject), dict)
    items = _rows(raw.get("items"), MAX_ITEMS)
    sent = _rows(raw.get("sent"), MAX_SENT, sent=True)
    ran = raw.get("ran") if isinstance(raw.get("ran"), list) else []
    ran = [row for row in ran if isinstance(row, dict)]
    for item in items:
        if item["id"] in unsaved:
            sent.insert(0, unsaved[item["id"]])
            ran = _ran(unsaved[item["id"]]) + ran
    return {
        "items": [item for item in items if item["id"] not in unsaved],
        "sent": sent[:MAX_SENT],
        "ran": ran[:MAX_RAN],
        "held": raw.get("held") is True,
    }


def _ran(sent: dict) -> list[dict]:
    """Returns the `ran` entry of a sent row, or nothing for a send without a receipt."""
    receipt = {key: sent[key] for key in ("turn", "message") if key in sent}
    return [{**receipt, "at": sent.get("touched_at") or sent["created_at"]}] if receipt else []


def _rows(raw: object, cap: int, sent: bool = False) -> list[dict]:
    """Rebuilds stored rows field by field. A field missing here is dropped on the next save."""
    rows = []
    for entry in raw if isinstance(raw, list) else []:
        if not (isinstance(entry, dict) and entry.get("id") and entry.get("prompt")):
            continue
        row = {
            "id": str(entry["id"]),
            "prompt": str(entry["prompt"])[: todos.MAX_PROMPT],
            "created_at": entry.get("created_at"),
        }
        if entry.get("touched_at"):
            row["touched_at"] = entry["touched_at"]
        if sent:
            row["sent_at"] = entry.get("sent_at")
            for key in ("turn", "message"):
                if agents.receipt_id(entry.get(key)):
                    row[key] = entry[key]
        rows.append(row)
        if len(rows) >= cap:
            break
    return rows


def _save(subject: str, data: dict) -> None:
    path = _path(subject)
    path.parent.mkdir(parents=True, exist_ok=True)
    write_json(path, data, pretty=True)
    _unsaved.pop(subject, None)


def _save_later(subject: str) -> None:
    retry = threading.Timer(SAVE_RETRY, _save_unsaved, (subject,))
    retry.daemon = True
    retry.start()


@_locked
def _save_unsaved(subject: str) -> None:
    if subject not in _unsaved:
        return
    try:
        _save(subject, load(subject))
    except (OSError, UnreadableState):
        _save_later(subject)


@_locked
def add(subject: str, prompt: str, at: int | None = None) -> dict:
    """Appends a prompt to the back of the queue, so the newest fires last.

    `at` puts it at that place instead, clamped to the queue, which is how a removal is undone.
    """
    subject = clean_subject(subject)
    text = prompt.strip()[: todos.MAX_PROMPT]
    if not text:
        raise BacklogError("the prompt is empty")
    data = load(subject)
    if len(data["items"]) >= MAX_ITEMS:
        raise BacklogError(
            f"this session already has {MAX_ITEMS} prompts queued, which is as many as it holds"
        )
    item = {"id": uuid.uuid4().hex[:12], "prompt": text, "created_at": time.time()}
    items = data["items"]
    items.insert(len(items) if at is None else max(0, min(len(items), at)), item)
    _save(subject, data)
    return item


@_locked
def fill(subject: str, prompts: list[str], held: bool) -> None:
    """Queues `prompts` in order for a card without a queue yet, all of them or none."""
    subject = clean_subject(subject)
    if len(prompts) > MAX_ITEMS:
        raise BacklogError(f"a session holds at most {MAX_ITEMS} queued prompts")
    data = load(subject)
    now = time.time()
    data["items"] = [
        {"id": uuid.uuid4().hex[:12], "prompt": text, "created_at": now} for text in prompts
    ]
    data["held"] = held
    _save(subject, data)


@_locked
def edit(subject: str, item_id: str, prompt: str) -> dict | None:
    """Rewrite a queued prompt in place, keeping its position."""
    subject = clean_subject(subject)
    if _sending.get(subject) == item_id:
        raise BacklogError("that prompt is already on its way")
    text = prompt.strip()[: todos.MAX_PROMPT]
    if not text:
        raise BacklogError("the prompt is empty")
    data = load(subject)
    for item in data["items"]:
        if item["id"] == item_id:
            item.update(prompt=text, touched_at=time.time())
            _save(subject, data)
            return item
    return None


@_locked
def set_held(subject: str, held: bool) -> None:
    """Holds the queue, or lets it send by itself again when a turn ends."""
    subject = clean_subject(subject)
    data = load(subject)
    data["held"] = bool(held)
    _save(subject, data)


@_locked
def remove(subject: str, item_id: str) -> dict | None:
    """Drops a queued prompt. There is no trash, so the page confirms first or offers Undo."""
    subject = clean_subject(subject)
    if _sending.get(subject) == item_id:
        raise BacklogError("that prompt is already on its way")
    data = load(subject)
    gone = next((i for i in data["items"] if i["id"] == item_id), None)
    if gone is None:
        return None
    data["items"] = [i for i in data["items"] if i["id"] != item_id]
    _save(subject, data)
    return gone


@_locked
def move(subject: str, item_id: str, delta: int) -> list[dict] | None:
    """Shifts a queued prompt by `delta`, clamped at both ends.

    Clamped rather than wrapped, so a repeated press never jumps a prompt from the
    top of the queue to the bottom.
    """
    subject = clean_subject(subject)
    data = load(subject)
    items = data["items"]
    at = next((i for i, row in enumerate(items) if row["id"] == item_id), None)
    if at is None:
        return None
    to = max(0, min(len(items) - 1, at + int(delta)))
    if to != at:
        items.insert(to, items.pop(at))
        _save(subject, data)
    return items


@contextlib.contextmanager
def sending(subject: str):
    """Reserve only the top row. Other rows and their order remain editable during I/O."""
    subject = clean_subject(subject)
    with _lock:
        if subject in _sending:
            raise BacklogError("a prompt is already on its way to that session")
        items = load(subject)["items"]
        if not items:
            raise BacklogError("there is nothing queued to run")
        _sending[subject] = items[0]["id"]
    try:
        yield items[0]
    finally:
        with _lock:
            del _sending[subject]


@_locked
def mark_sent(
    subject: str, item_id: str, receipt: dict | None = None, by_hand: bool = False
) -> dict | None:
    """Moves the queued prompt `item_id` to the sent list, or returns None when it is gone.

    Taken by id rather than from the top, so a reorder during the send never retires a
    prompt that was not sent. Call it only after the send succeeded, or a failed send
    loses the prompt. A move the disk does not take is kept in memory and saved later.

    `touched_at` is when the user last edited the prompt, put it back or sent it `by_hand`. It
    tells their answer to a question from a prompt the board sent by itself.
    """
    subject = clean_subject(subject)
    data = load(subject)
    item = next((i for i in data["items"] if i["id"] == item_id), None)
    if item is None:
        return None
    data["items"].remove(item)
    sent = {**item, "sent_at": time.time()}
    if by_hand:
        sent["touched_at"] = sent["sent_at"]
    if isinstance(receipt, dict):
        for key in ("turn", "message"):
            if agents.receipt_id(receipt.get(key)):
                sent[key] = receipt[key]
    data["sent"].insert(0, sent)
    data["sent"] = data["sent"][:MAX_SENT]
    data["ran"] = (_ran(sent) + data["ran"])[:MAX_RAN]
    try:
        _save(subject, data)
    except OSError:
        waiting = subject in _unsaved
        _unsaved.setdefault(subject, {})[item_id] = sent
        if not waiting:
            _save_later(subject)
    return item


@_locked
def restore_sent(subject: str, item_id: str) -> dict | None:
    """Puts a fired prompt back at the top of the queue, so it fires next."""
    subject = clean_subject(subject)
    data = load(subject)
    item = next((i for i in data["sent"] if i["id"] == item_id), None)
    if item is None:
        return None
    if len(data["items"]) >= MAX_ITEMS:
        raise BacklogError("the queue is full, so there is no room to put that back")
    data["sent"] = [i for i in data["sent"] if i["id"] != item_id]
    kept = {k: v for k, v in item.items() if k not in ("sent_at", "turn", "message")}
    data["items"].insert(0, {**kept, "touched_at": time.time()})
    _save(subject, data)
    return item


def counts() -> dict[str, int]:
    """Returns the number of queued prompts for each subject that has any.

    Read from disk on every call: a lagging count would show an empty drawer over
    a queue that was just filled.
    """
    found: dict[str, int] = {}
    try:
        entries = sorted(directory().glob("*.json"))
    except OSError:
        return found
    for path in entries:
        subject = path.stem
        if not SUBJECT_RE.match(subject):
            continue
        try:
            pending = len(load(subject)["items"])
        except UnreadableState:
            continue
        if pending:
            found[subject] = pending
    return found


def prune(reachable_cards: set[str]) -> list[str]:
    """Deletes the backlogs of task cards not in `reachable_cards`, returning their subjects.

    Pass every card that can still be restored (`todos.remembered_ids`), not only
    the live ones, or a card restored from the trash comes back without its
    backlog. Pull request backlogs are never pruned.
    """
    dropped = []
    try:
        entries = sorted(directory().glob("work-*.json"))
    except OSError:
        return dropped
    for path in entries:
        if not SUBJECT_RE.match(path.stem):
            continue
        if path.stem[len("work-") :] in reachable_cards:
            continue
        try:
            path.unlink()
        except OSError:
            continue
        _unsaved.pop(path.stem, None)
        dropped.append(path.stem)
    return dropped
