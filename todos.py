"""Saved work prompts: the board's todo list, durable in the state directory.

Deliberately NOT in a cache the OS may clear: these are the user's own words
about work they have not started yet, and losing them costs real thought. They
live in the board's one named state directory (`state.py`), which survives
reboots, cleanups and the teardown of whatever worktree the board was started
from, and stays readable by hand.

Writes are atomic (tmp + rename), so a crash mid-save leaves the previous
list rather than half a file.
"""

from __future__ import annotations

import json
import os
import subprocess
import time
import uuid
from pathlib import Path

# A saved prompt is bounded because it is typed into a session as one line and
# carried in this file, which every poll reads. Neither is what 4000 was: that
# number bounded nothing in particular and refused prompts a person had actually
# written, which is the one thing the cap must not do. The real limits are far
# above any prompt: the line is handed to the backend as a single argument
# (ARG_MAX is 1MB on macOS, 2MB on Linux), and this file is JSON a poll parses.
# 32000 sits under both with room to spare and above anything anyone types.
MAX_PROMPT = 32_000
# A card's own name, when the prompt is not the name worth reading. Short on
# purpose: this is a label on a card, and anything that does not fit one is
# what the prompt is already there for.
MAX_TITLE = 80
# A model alias, generously bounded. Long enough for a full model name typed in
# by hand, short enough that the field can never become a place to hide a
# payload on its way to the launcher.
MAX_MODEL = 48
MAX_ITEMS = 200
MAX_TRASH = 50
# How long a removed card keeps its session, so an undo still reconnects to it.
#
# Long enough to cover noticing the misclick and putting the card back, and no
# longer: past this the session is holding memory for a card nobody is going to
# restore. The card itself stays in the trash and stays restorable — only its
# session is given up, so the prompt somebody wrote is never what this costs.
TRASH_UNDO_SECONDS = 60 * 60.0

# Set once by `state.adopt` before anything reads or writes. `None` until then
# so a store used before the board has been told where its state lives fails
# loudly, rather than materialising a second list somewhere nobody will look.
STATE_DIR: Path | None = None

_CHECKOUTS: dict[str, Path] = {}


def main_checkout(repo_root: Path) -> Path:
    """The tree that survives, for anything that must not be worktree-scoped.

    This is about a working *directory*, not about storage — the state
    directory above owns storage now. The session engine needs it because a
    work session's Claude files its transcript under the directory it was
    launched in, so a session started from a worktree is invisible to a board
    started anywhere else, and reopening it starts an empty conversation.

    The main checkout is the one tree that outlives a merged branch: the
    parent of the shared git dir, the same resolution app-run.sh uses.
    """
    key = str(repo_root)
    cached = _CHECKOUTS.get(key)
    if cached is not None:
        return cached
    root = Path(repo_root)
    try:
        proc = subprocess.run(  # noqa: S603 - fixed argv
            ["git", "-C", str(repo_root), "rev-parse", "--git-common-dir"],
            capture_output=True,
            text=True,
            timeout=10,
        )
        common = proc.stdout.strip()
        if proc.returncode == 0 and common:
            resolved = (Path(repo_root) / common).resolve()
            if resolved.name == ".git":
                root = resolved.parent
    except (OSError, subprocess.SubprocessError):
        pass
    _CHECKOUTS[key] = root
    return root


def state_dir() -> Path:
    if STATE_DIR is None:
        raise RuntimeError(
            "the board's state directory was never set; state.adopt() runs at startup"
        )
    return STATE_DIR


def _path() -> Path:
    return state_dir() / "todos.json"


def _trash() -> Path:
    return state_dir() / "todos-removed.json"


def load() -> list[dict]:
    try:
        raw = json.loads(_path().read_text("utf-8"))
    except (OSError, ValueError):
        return []
    if not isinstance(raw, list):
        return []
    items = []
    for entry in raw:
        if isinstance(entry, dict) and entry.get("id") and entry.get("prompt"):
            items.append(
                {
                    "id": str(entry["id"]),
                    "prompt": str(entry["prompt"]),
                    # The name the card carries, when the prompt is not the
                    # name worth reading. Normalised here like everything else,
                    # because this rebuild is what a stored record is reduced
                    # to — a field missing from it is a field silently dropped
                    # on the next save.
                    "title": _clean_title(entry.get("title")),
                    # Carried for exactly the reason above, and it was not:
                    # a card saved with the /pr switch off lost the switch on
                    # the next load, so starting it later ran /pr after all.
                    "plain": bool(entry.get("plain")),
                    # Which model to launch this card's session on, or `None`
                    # to follow the board's default at the moment it starts.
                    "model": _clean_model(entry.get("model")),
                    "pinned": bool(entry.get("pinned")),
                    "created_at": entry.get("created_at"),
                    "started_at": entry.get("started_at"),
                    "session": entry.get("session"),
                }
            )
    return items[:MAX_ITEMS]


def save(items: list[dict]) -> None:
    path = _path()
    tmp = path.with_suffix(f".tmp-{os.getpid()}")
    tmp.write_text(json.dumps(items, indent=2) + "\n", "utf-8")
    tmp.replace(path)


def _clean_model(value: object) -> str | None:
    """A stored model alias reduced to something safe to keep, or `None`.

    Shape only. Which aliases the board will actually launch is the launcher's
    question and is answered there, against its allow-list, every time a
    session is built — so a card carrying an alias that has since been retired
    quietly falls back to the default rather than becoming unstartable.
    """
    text = "".join(str(value or "").strip().lower().split())[:MAX_MODEL]
    return text or None


def add(prompt: str, plain: bool = False, model: object = None) -> dict:
    items = load()
    item = {
        "id": uuid.uuid4().hex[:12],
        "prompt": prompt.strip()[:MAX_PROMPT],
        # Stored as the opt-out rather than the rule, so a card saved before the
        # switch existed reads as the default: a /pr prompt. A plain card is
        # typed into its session verbatim instead.
        "plain": bool(plain),
        # `None` is the ordinary case and means "whatever the board is set to
        # when this starts", so a card written today still follows the default
        # if that is changed before it is run.
        "model": _clean_model(model),
        "title": None,
        "pinned": False,
        "created_at": time.time(),
        "started_at": None,
        "session": None,
    }
    items.insert(0, item)
    save(items)
    return item


def _clean_title(value: object) -> str | None:
    """A stored title reduced to what a card can render, or `None`.

    Whitespace-only is `None` rather than a blank card: clearing the title is
    how the prompt is put back, so the two have to be the same state.
    """
    text = " ".join(str(value or "").split())[:MAX_TITLE]
    return text or None


def rename(item_id: str, title: str) -> dict | None:
    """Give a saved prompt a name of its own, or take it away again.

    The prompt is what the work *is*, and it is often a paragraph — which makes
    a poor card. A title replaces it for display only: the prompt is still what
    gets typed into the session, and clearing the title brings it back as the
    name. So this can never lose anything the user wrote.
    """
    items = load()
    for item in items:
        if item["id"] == item_id:
            item["title"] = _clean_title(title)
            save(items)
            return item
    return None


def edit(item_id: str, prompt: str, plain: bool, model: object) -> dict | None:
    """Rewrite what a saved prompt actually says, and how it will be run.

    Unlike `rename`, which only changes the name a card is drawn under, this
    replaces the words that get typed into the session. So it is the one card
    edit that can lose something the user wrote, and the page confirms nothing
    on the way in — the previous text is simply gone, which is what editing a
    box means everywhere else.

    `started_at` and `session` are deliberately untouched. A card whose session
    is already running keeps it, because that conversation was handed the old
    prompt and rewriting the card cannot reach back into it. What changes is
    what a later start would type, and the page says so rather than implying
    the running session was updated.

    `None` means no card carries that id, and nothing else — the content is the
    caller's to validate, exactly as it is for `add`, so that one answer keeps
    one meaning.
    """
    items = load()
    for item in items:
        if item["id"] == item_id:
            item["prompt"] = prompt.strip()[:MAX_PROMPT]
            item["plain"] = bool(plain)
            item["model"] = _clean_model(model)
            save(items)
            return item
    return None


def _trash_items() -> list[dict]:
    """The removed cards the trash still holds, newest first.

    Unreadable or malformed reads as empty, which is the safe direction for
    every caller: an undo that is not offered, never a session reclaimed on the
    strength of a file that could not be parsed.
    """
    try:
        held = json.loads(_trash().read_text("utf-8"))
    except (OSError, ValueError):
        return []
    return [item for item in held if isinstance(item, dict)] if isinstance(held, list) else []


# How many removed cards the board offers to put back. The trash holds more
# (`MAX_TRASH`), but a recovery list is read in a hurry after a misclick, and one
# long enough to need scrolling is one the card you want is hidden in.
RECOVERABLE = 20


def recently_removed() -> list[dict]:
    """The removed cards worth offering back, newest first.

    Bounded rather than the whole trash, and normalised through the same rebuild
    `load` uses so a restored card comes back with every field it went in with.
    """
    items = []
    # A card removed, put back and removed again is in the trash twice, and the
    # older copy is a row that restores nothing: the id is already live, so the
    # second press looks broken. Newest wins, which is also the one whose
    # session and removal time are the true ones.
    # `restore` copies a card back without emptying its trash entry, which is
    # right for the trash itself — it is a log of removals — and wrong for a
    # list of things to put back: the row would survive its own press, and the
    # second press restores nothing because the id is already live. So what is
    # live is not offered.
    seen: set[str] = {item["id"] for item in load()}
    for entry in _trash_items():
        if not (entry.get("id") and entry.get("prompt")):
            continue
        if str(entry["id"]) in seen:
            continue
        seen.add(str(entry["id"]))
        if len(items) >= RECOVERABLE:
            break
        items.append(
            {
                "id": str(entry["id"]),
                "prompt": str(entry["prompt"]),
                "title": _clean_title(entry.get("title")),
                "plain": bool(entry.get("plain")),
                "model": _clean_model(entry.get("model")),
                "removed_at": entry.get("removed_at"),
                # Kept so the list can say whether restoring reconnects the
                # conversation or only brings the prompt back. The session is
                # given up an hour after removal, and the difference matters
                # far more than the card's age does.
                "session": entry.get("session"),
            }
        )
    return items


def remembered_ids() -> set[str]:
    """Every card id the board can still put back in front of the operator.

    A live card, or one the trash still holds. Removing a card deliberately
    leaves its session running — restoring keeps the id so the session re-links,
    which is the whole point of an undo over a prompt somebody wrote and cannot
    reconstruct. But the trash is bounded, so a card eventually falls out of it
    and the undo stops existing, while the session it belonged to kept running:
    measured on this machine, 36 sessions whose cards were long gone, the oldest
    at 86 hours, holding enough memory between them to put a 32 GB machine into
    swap with no build running at all.

    So this is the question the pool asks to close that gap — not "is this card
    gone", which would kill the undo, but "can this card come back at all".
    Read on each call, like `pinned_ids`, because a stale answer here costs a
    session.

    The trash's own bound is not enough to answer it. That bound is a count, so
    a card leaves only when fifty more are removed after it: with the trash
    already full, an operator who removes one card and expects its session back
    waits for fifty more removals, which is days. The undo is worth about as
    long as it takes to notice the misclick, so it is bounded by time here and
    the count is left to do what it is for, keeping the file small.

    An entry carrying no stamp is treated as still restorable. `remove` always
    writes one, so a missing stamp means a file this did not write, and the safe
    direction there is the session that lives rather than the one reclaimed on
    the strength of something unparseable.
    """
    cutoff = time.time() - TRASH_UNDO_SECONDS
    restorable = set()
    for item in _trash_items():
        if not item.get("id"):
            continue
        stamp = item.get("removed_at")
        if not isinstance(stamp, (int, float)) or stamp >= cutoff:
            restorable.add(str(item["id"]))
    return {item["id"] for item in load()} | restorable


def pinned_ids() -> set[str]:
    """The ids of every pinned card.

    Pinning is the one deliberate statement the operator makes about a card, so
    it reaches the session pool as well as the ordering: the pool may not throw
    away a session belonging to a card that was pinned to keep it. Read as a set
    on each call rather than cached, because the pool asks while deciding what
    to kill and a stale answer there costs the session.
    """
    return {item["id"] for item in load() if item.get("pinned")}


def set_pinned(item_id: str, pinned: bool) -> dict | None:
    """Hold a card at the top of its column, or let it fall back into order."""
    items = load()
    for item in items:
        if item["id"] == item_id:
            item["pinned"] = bool(pinned)
            save(items)
            return item
    return None


def remove(item_id: str) -> dict | None:
    """Drop a saved prompt, returning it so a caller can offer it back.

    The removed item is also appended to a bounded trash file. A prompt is
    something the user wrote and cannot reconstruct from anywhere else, and a
    misclick has already cost one — the confirmation in the page is the first
    guard, this is the one that works after the guard is clicked through.
    """
    items = load()
    gone = next((i for i in items if i["id"] == item_id), None)
    if gone is None:
        return None
    save([i for i in items if i["id"] != item_id])
    trash = _trash()
    try:
        held = json.loads(trash.read_text("utf-8"))
        held = held if isinstance(held, list) else []
    except (OSError, ValueError):
        held = []
    held.insert(0, {**gone, "removed_at": time.time()})
    tmp = trash.with_suffix(f".tmp-{os.getpid()}")
    try:
        tmp.write_text(json.dumps(held[:MAX_TRASH], indent=2) + "\n", "utf-8")
        tmp.replace(trash)
    except OSError:
        pass
    return gone


def was_removed(item_id: str) -> bool:
    """Whether this id is one the trash remembers.

    What separates a second press of Remove from a call that never named a
    saved prompt at all. Both find nothing in the live list, and answering them
    the same way let a caller passing the wrong key read as success.
    """
    return any(item.get("id") == item_id for item in _trash_items())


def restore(item_id: str) -> dict | None:
    """Put a removed prompt back, keeping its id so its session re-links."""
    try:
        held = json.loads(_trash().read_text("utf-8"))
    except (OSError, ValueError):
        return None
    item = next((i for i in held if isinstance(i, dict) and i.get("id") == item_id), None)
    if item is None:
        return None
    item = {k: v for k, v in item.items() if k != "removed_at"}
    items = load()
    if not any(i["id"] == item_id for i in items):
        items.insert(0, item)
        save(items)
    return item


def mark_started(item_id: str, session: str) -> dict | None:
    items = load()
    for item in items:
        if item["id"] == item_id:
            item["started_at"] = time.time()
            item["session"] = session
            save(items)
            return item
    return None
