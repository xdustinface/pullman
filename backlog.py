"""Per-session prompt backlogs: what to ask a session next, in order.

A work card is a prompt that has not started yet. This is the other half: a
session that is already running, and the prompts queued behind whatever it is
doing now. The operator writes them while the thought is fresh and fires them
one at a time, rather than having to be at the keyboard at the moment each one
becomes the next thing.

Stored beside the work cards in the board's named state directory, for the same
reason `todos` is: these are the user's own words about work not yet done, and
losing them costs real thought. One file per subject rather than one shared
list, following `workflow`'s per-pull-request records — two subjects then can
never contend on a single write, and a file that will not parse costs one
session's backlog instead of every one.

Writes are atomic (tmp + rename) and, unlike `workflow`'s, are *not* swallowed:
the operator has been told their prompt is saved, so a write that failed has to
be reported rather than suppressed.
"""

from __future__ import annotations

import json
import os
import re
import time
import uuid
from pathlib import Path

import todos

# How many prompts one subject may queue. A backlog is a plan for the next hour
# of a session, not a project tracker — past this the list is no longer
# something anybody reads to the bottom, and the work cards are the place for
# work that has not been scoped to a session yet.
MAX_ITEMS = 50
# How many fired prompts are kept behind it. Enough to see what this session was
# already asked and to put back one fired by mistake, and no more: the pane's
# own scrollback is the real record of what was sent.
MAX_SENT = 25

# The subjects a backlog may belong to, and the whole grammar of them. This
# becomes a filename, so anything outside it is refused rather than sanitised
# into something adjacent: a sanitiser turns `../../etc/x` into a legal name and
# writes it, which is the failure worth not having. `pr-<number>` mirrors
# `workflow`'s own records; `work-<id>` is a saved card's hex id.
SUBJECT_RE = re.compile(r"^(pr-[0-9]{1,12}|work-[0-9a-f]{1,32})$")

# Set once by `state.adopt` before anything reads or writes, exactly as
# `todos.STATE_DIR` and `workflow.WORKFLOW_DIR` are. `None` until then, so a
# store used before the board has been told where its state lives fails loudly
# rather than materialising a second backlog somewhere nobody will look.
BACKLOG_DIR: Path | None = None


class BacklogError(Exception):
    """A backlog request that is refused before anything is written."""


def directory() -> Path:
    if BACKLOG_DIR is None:
        raise RuntimeError(
            "the board's state directory was never set; state.adopt() runs at startup"
        )
    return BACKLOG_DIR


def subject_for(pr: str | int | None = None, card: str | None = None) -> str:
    """The subject key for a pull request number or a work card's id.

    One place builds these, so the page, the server and the store cannot drift
    on what a subject is called.
    """
    if card:
        return f"work-{card}"
    return f"pr-{pr}"


def clean_subject(value: object) -> str:
    """The subject this names, or raise.

    Raising rather than returning `None`: every caller must have a real subject
    before it touches the disk, and a caller that forgets to check would
    otherwise write one backlog over another's file.
    """
    text = str(value or "").strip()
    if not SUBJECT_RE.match(text):
        raise BacklogError(f"{text!r} is not a session this board keeps a backlog for")
    return text


def _path(subject: str) -> Path:
    return directory() / f"{subject}.json"


def load(subject: str) -> dict:
    """This subject's backlog: the queue, and what has already been fired.

    Unreadable or malformed reads as empty, which is the safe direction here:
    an empty drawer the operator can refill, never a queue rebuilt out of
    something that would not parse.
    """
    subject = clean_subject(subject)
    try:
        raw = json.loads(_path(subject).read_text("utf-8"))
    except (OSError, ValueError):
        return {"items": [], "sent": []}
    if not isinstance(raw, dict):
        return {"items": [], "sent": []}
    return {
        "items": _rows(raw.get("items"), MAX_ITEMS),
        "sent": _rows(raw.get("sent"), MAX_SENT, sent=True),
    }


def _rows(raw: object, cap: int, sent: bool = False) -> list[dict]:
    """A stored list reduced to the rows a caller can rely on.

    Rebuilt field by field like `todos.load`, and carrying the same warning: a
    field missing from here is a field silently dropped on the next save, which
    has already cost that store two of them.
    """
    rows = []
    for entry in raw if isinstance(raw, list) else []:
        if not (isinstance(entry, dict) and entry.get("id") and entry.get("prompt")):
            continue
        row = {
            "id": str(entry["id"]),
            "prompt": str(entry["prompt"])[: todos.MAX_PROMPT],
            "created_at": entry.get("created_at"),
        }
        if sent:
            row["sent_at"] = entry.get("sent_at")
        rows.append(row)
        if len(rows) >= cap:
            break
    return rows


def _save(subject: str, data: dict) -> None:
    path = _path(subject)
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(f".tmp-{os.getpid()}")
    tmp.write_text(json.dumps(data, indent=2) + "\n", "utf-8")
    tmp.replace(path)


def add(subject: str, prompt: str) -> dict:
    """Put a prompt at the back of the queue.

    Appended, not inserted at the front the way a work card is: a work card
    list is a pile of things to pick from, and this is an order to run in, so
    the newest is the last to fire rather than the next.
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
    data["items"].append(item)
    _save(subject, data)
    return item


def edit(subject: str, item_id: str, prompt: str) -> dict | None:
    """Rewrite a queued prompt in place, keeping its position."""
    subject = clean_subject(subject)
    text = prompt.strip()[: todos.MAX_PROMPT]
    if not text:
        raise BacklogError("the prompt is empty")
    data = load(subject)
    for item in data["items"]:
        if item["id"] == item_id:
            item["prompt"] = text
            _save(subject, data)
            return item
    return None


def remove(subject: str, item_id: str) -> dict | None:
    """Drop a queued prompt.

    No trash of its own: `sent` is for prompts that ran, and a backlog row is
    reachable in the drawer it was typed into, seconds after typing it. The
    page confirms instead.
    """
    subject = clean_subject(subject)
    data = load(subject)
    gone = next((i for i in data["items"] if i["id"] == item_id), None)
    if gone is None:
        return None
    data["items"] = [i for i in data["items"] if i["id"] != item_id]
    _save(subject, data)
    return gone


def move(subject: str, item_id: str, delta: int) -> list[dict] | None:
    """Shift a queued prompt up or down, clamped at both ends.

    Clamped rather than wrapping: the buttons are held down, and a prompt that
    jumps from the top of the queue to the bottom because the press repeated
    once too often is the opposite of what pressing "up" asked for.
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


def pop_top(subject: str) -> dict | None:
    """Take the next prompt off the queue and record that it was fired.

    Called *after* the send has returned, never before: a prompt taken off the
    queue by a send that then failed is one the operator has to reconstruct
    from memory, which is the whole thing this store exists to prevent.
    """
    subject = clean_subject(subject)
    data = load(subject)
    if not data["items"]:
        return None
    item = data["items"].pop(0)
    data["sent"].insert(0, {**item, "sent_at": time.time()})
    data["sent"] = data["sent"][:MAX_SENT]
    _save(subject, data)
    return item


def restore_sent(subject: str, item_id: str) -> dict | None:
    """Put a fired prompt back at the top of the queue.

    Back at the top rather than where it was: what makes somebody press this is
    firing the wrong one, and the answer to that is for the right one to be
    next.
    """
    subject = clean_subject(subject)
    data = load(subject)
    item = next((i for i in data["sent"] if i["id"] == item_id), None)
    if item is None:
        return None
    if len(data["items"]) >= MAX_ITEMS:
        raise BacklogError("the queue is full, so there is no room to put that back")
    data["sent"] = [i for i in data["sent"] if i["id"] != item_id]
    data["items"].insert(0, {k: v for k, v in item.items() if k != "sent_at"})
    _save(subject, data)
    return item


def counts() -> dict[str, int]:
    """How many prompts each subject has queued, for the drawer's own label.

    Read from the directory rather than from a cache, because the page uses it
    to decide whether to say anything at all — and a count that lags is a
    drawer that reads empty over a queue somebody just filled.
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
        pending = len(load(subject)["items"])
        if pending:
            found[subject] = pending
    return found


def prune(reachable_cards: set[str]) -> list[str]:
    """Drop the backlogs of work cards that can no longer come back.

    Keyed on `todos.remembered_ids`, which answers "can this card be put in
    front of the operator again" rather than "is this card live" — so a backlog
    survives its card sitting in the trash, and goes only once the undo that
    would need it has expired too. That is the same question the session pool
    asks before reclaiming a session, and asking a different one here would
    strand a restored card beside a backlog that had already been swept.

    Pull request backlogs are deliberately left alone. A number is permanent
    and its file is a few hundred bytes, so the count is bounded by how many
    pull requests were ever queued against, which is small — and the reader who
    reopens one months later finds what they wrote.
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
        dropped.append(path.stem)
    return dropped
