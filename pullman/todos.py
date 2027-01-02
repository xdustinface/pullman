"""Saved task prompts, the board's todo list, kept in the board's state directory.

Kept out of any cache the OS may clear, because these are the user's own words.
Writes are atomic, so a crash mid-save leaves the previous list.
"""

from __future__ import annotations

import contextlib
import functools
import subprocess
import threading
import time
import uuid
from pathlib import Path

from .providers import read_state, write_json

# Far above anything typed, and well under ARG_MAX: a prompt reaches the backend as
# a single argument. Too low a cap refuses a prompt someone actually wrote.
MAX_PROMPT = 32_000
MAX_TITLE = 80
# Room for a full model name, too short to carry a payload to the launcher.
MAX_MODEL = 48
MAX_ITEMS = 200
MAX_TRASH = 50
# How long a removed card keeps its session, so an undo reconnects to it. After
# this the card is still restorable from the trash, only without its session.
TRASH_UNDO_SECONDS = 60 * 60.0

# Set by `state.adopt` at startup. `None` until then, so an early use fails loudly
# instead of writing a second list somewhere nobody looks.
STATE_DIR: Path | None = None

_CHECKOUTS: dict[str, Path] = {}

# Every change loads the whole list, edits it and saves it back. A caller holds this around
# several steps that belong together, such as checking that a category exists before using it.
changing = threading.RLock()


def _locked(change):
    """Runs `change` alone, so two threads changing the list never undo each other."""

    @functools.wraps(change)
    def alone(*args, **kwargs):
        with changing:
            return change(*args, **kwargs)

    return alone


def main_checkout(repo_root: Path) -> Path:
    """Returns the repo's main checkout (the parent of the shared git dir), or `repo_root`.

    Sessions launch here because Claude files a transcript under its launch
    directory, and the main checkout is the one tree that outlives a merged branch.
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
            check=False,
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


def saved() -> bool:
    """Whether this state directory has ever held a card file."""
    return _path().exists()


def load() -> list[dict]:
    """Returns the saved cards, or raises `UnreadableState` when the card file cannot be read."""
    items = []
    for entry in read_state(_path(), list):
        if isinstance(entry, dict) and entry.get("id") and entry.get("prompt"):
            items.append(
                {
                    "id": str(entry["id"]),
                    "prompt": str(entry["prompt"]),
                    # Rebuilt field by field: a field missing here is
                    # dropped on the next save.
                    "title": _clean_title(entry.get("title")),
                    "auto_title": _clean_title(entry.get("auto_title")),
                    "plain": bool(entry.get("plain")),
                    # `None` follows the board's default at start time, for the effort too.
                    "model": _clean_pick(entry.get("model")),
                    "effort": _clean_pick(entry.get("effort")),
                    "pinned": bool(entry.get("pinned")),
                    # One of `settings.categories`, by id. One since removed stays on the card,
                    # so putting the category back puts its cards back.
                    "category": entry.get("category") or None,
                    # Whether the user chose that, or chose none. Nothing files it again then.
                    "placed": bool(entry.get("placed")),
                    "created_at": entry.get("created_at"),
                    "started_at": entry.get("started_at"),
                    "session": entry.get("session"),
                    "issues": _clean_issues(entry.get("issues")),
                    # The breakages of the trunk the card's session fixes, by claim id.
                    "claims": _clean_claims(entry.get("claims")),
                    # Whether the user ended its session, so the board must not start it again.
                    "parked": bool(entry.get("parked")),
                    # When every breakage was fixed. The board leaves the card alone from then on.
                    "finished_at": entry.get("finished_at"),
                }
            )
    return items[:MAX_ITEMS]


def save(items: list[dict]) -> None:
    write_json(_path(), items, pretty=True)


def _clean_pick(value: object) -> str | None:
    """Normalises the shape of a model alias or an effort level, or returns `None`.

    Shape only: the launcher checks its allow-list at each start, so a retired
    one falls back to the default instead of making the card unstartable.
    """
    text = "".join(str(value or "").strip().lower().split())[:MAX_MODEL]
    return text or None


def _clean_issues(value: object) -> list[int]:
    """Returns the issue numbers in `value`, dropping anything else."""
    return [n for n in value if type(n) is int and n > 0] if isinstance(value, list) else []


def _clean_claims(value: object) -> list[str]:
    """Returns the claim ids in `value`, each once, dropping anything else."""
    ids = [c for c in value if isinstance(c, str) and c] if isinstance(value, list) else []
    return list(dict.fromkeys(ids))


@_locked
def add(
    prompt: str,
    plain: bool = False,
    model: object = None,
    issues: object = None,
    auto_title: object = None,
    category: str | None = None,
    effort: object = None,
    title: object = None,
    claims: object = None,
) -> dict:
    items = load()
    item = {
        "id": uuid.uuid4().hex[:12],
        "prompt": prompt.strip()[:MAX_PROMPT],
        # A plain card is typed in verbatim. Stored as the opt-out, so a card
        # without the field runs as a /pr prompt.
        "plain": bool(plain),
        "model": _clean_pick(model),
        "effort": _clean_pick(effort),
        "title": _clean_title(title),
        # Haiku's name for the card, or its issue's title, shown until the person types a `title`.
        "auto_title": _clean_title(auto_title),
        "pinned": False,
        "category": category,
        # A card that fixes the trunk has its own column, so nobody files it either.
        "placed": category is not None or bool(claims),
        "created_at": time.time(),
        "started_at": None,
        "session": None,
        # The issues the card was made from, which the Issues tab shows as having a task.
        "issues": _clean_issues(issues),
        "claims": _clean_claims(claims),
        "parked": False,
        "finished_at": None,
    }
    items.insert(0, item)
    save(items)
    return item


def _clean_title(value: object) -> str | None:
    """Collapses a title's whitespace, or returns `None` when it is blank.

    Blank must be `None`, because clearing the title is how the card goes back to its
    `auto_title`, or to its prompt without one.
    """
    text = " ".join(str(value or "").split())[:MAX_TITLE]
    return text or None


@_locked
def rename(item_id: str, title: str) -> dict | None:
    """Sets a card's display title, or clears it so its automatic one shows again.

    Display only: the prompt is still what the session is given.
    """
    items = load()
    for item in items:
        if item["id"] == item_id:
            item["title"] = _clean_title(title)
            save(items)
            return item
    return None


@_locked
def set_auto_title(item_id: str, prompt: str, title: str) -> None:
    """Stores the automatic title made for `prompt`, unless the card has gone or changed since."""
    items = load()
    for item in items:
        if item["id"] == item_id and item["prompt"] == prompt:
            item["auto_title"] = _clean_title(title)
            save(items)


@_locked
def edit(
    item_id: str, prompt: str, plain: bool, model: object, effort: object = None
) -> dict | None:
    """Rewrites a card's prompt, plain flag, model and effort, or returns `None` for an unknown id.

    The caller validates the content. `started_at` and `session` are left alone: a
    running session keeps the prompt it was given, and only a later start uses
    the new one. A changed prompt drops the automatic title made for the old one.
    """
    items = load()
    for item in items:
        if item["id"] == item_id:
            text = prompt.strip()[:MAX_PROMPT]
            if text != item["prompt"]:
                item["auto_title"] = None
            item["prompt"] = text
            item["plain"] = bool(plain)
            item["model"] = _clean_pick(model)
            item["effort"] = _clean_pick(effort)
            save(items)
            return item
    return None


def _trash_items() -> list[dict]:
    """Returns the trash's entries, newest first, or raises `UnreadableState`."""
    return [item for item in read_state(_trash(), list) if isinstance(item, dict)]


def recently_removed() -> list[dict]:
    """Returns the removed cards to offer back, newest first."""
    items = []
    # `restore` leaves the trash entry in place, so a live id, or an older copy of
    # a listed one, would be a row that restores nothing new.
    seen: set[str] = {item["id"] for item in load()}
    for entry in _trash_items():
        if not (entry.get("id") and entry.get("prompt")):
            continue
        if str(entry["id"]) in seen:
            continue
        seen.add(str(entry["id"]))
        items.append(
            {
                "id": str(entry["id"]),
                "prompt": str(entry["prompt"]),
                "title": _clean_title(entry.get("title")),
                "auto_title": _clean_title(entry.get("auto_title")),
                "plain": bool(entry.get("plain")),
                "model": _clean_pick(entry.get("model")),
                "effort": _clean_pick(entry.get("effort")),
                "removed_at": entry.get("removed_at"),
                # Tells the page whether restoring also reconnects the session.
                "session": entry.get("session"),
                "issues": _clean_issues(entry.get("issues")),
                # The board it was moved to, where another session may work on it now.
                "moved_to": _clean_title(entry.get("moved_to")),
            }
        )
    return items


def remembered_ids() -> set[str]:
    """Returns the ids of live cards and of cards trashed within `TRASH_UNDO_SECONDS`.

    A task session whose card is outside this set may be reclaimed. The bound is by
    time because the trash's count bound alone can keep an abandoned session alive
    for days. A trash entry without a `removed_at` stamp counts as restorable. Raises
    `UnreadableState` when either file cannot be read, since no session can be judged then.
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
    """Returns the ids of every pinned card. A pinned card's session is never reclaimed."""
    return {item["id"] for item in load() if item.get("pinned")}


@_locked
def set_pinned(item_id: str, pinned: bool) -> dict | None:
    """Hold a card at the top of its column, or let it fall back into order."""
    items = load()
    for item in items:
        if item["id"] == item_id:
            item["pinned"] = bool(pinned)
            save(items)
            return item
    return None


@_locked
def place(item_id: str, category: str | None) -> dict | None:
    """Puts a card in the category the user chose, or in none."""
    items = load()
    for item in items:
        if item["id"] == item_id:
            item.update(category=category, placed=True)
            save(items)
            return item
    return None


@_locked
def file_unsorted(item_id: str, category: str, unsorted) -> None:
    """Puts a card in `category`, unless it is gone or `unsorted(card)` no longer holds."""
    items = load()
    for item in items:
        if item["id"] == item_id and unsorted(item):
            item.update(category=category, placed=False)
            save(items)


@_locked
def regroup(moves: list[dict]) -> list[dict]:
    """Moves each card `id` from the category `from` to `to`, and returns the moves it made.

    A card stays when it is gone, no longer in `from`, or was placed by the user.
    """
    items = load()
    by_id = {item["id"]: item for item in items}
    made = []
    for move in moves:
        item = by_id.get(move["id"])
        if item and not item["placed"] and item["category"] == move["from"]:
            item["category"] = move["to"]
            made.append(move)
    if made:
        save(items)
    return made


@_locked
def remove(item_id: str, moved_to: object = None) -> dict | None:
    """Removes a card and returns it, keeping a copy in the bounded trash for undo.

    `moved_to` names the board that has the card now, for the list of removed cards.
    """
    items = load()
    gone = next((i for i in items if i["id"] == item_id), None)
    if gone is None:
        return None
    # Read before the card goes, so an unreadable trash refuses the removal.
    held = _trash_items()
    save([i for i in items if i["id"] != item_id])
    held.insert(0, {**gone, "removed_at": time.time(), "moved_to": _clean_title(moved_to)})
    with contextlib.suppress(OSError):
        write_json(_trash(), held[:MAX_TRASH], pretty=True)
    return gone


def was_removed(item_id: str) -> bool:
    """Whether the trash holds this id, which tells a repeated Remove from an unknown id."""
    return any(item.get("id") == item_id for item in _trash_items())


@_locked
def restore(item_id: str) -> dict | None:
    """Put a removed prompt back, keeping its id so its session re-links."""
    item = next((i for i in _trash_items() if i.get("id") == item_id), None)
    if item is None:
        return None
    item = {k: v for k, v in item.items() if k not in ("removed_at", "moved_to")}
    items = load()
    if not any(i["id"] == item_id for i in items):
        items.insert(0, item)
        save(items)
    return item


@_locked
def mark_started(item_id: str, session: str) -> dict | None:
    items = load()
    for item in items:
        if item["id"] == item_id:
            item["started_at"] = time.time()
            item["session"] = session
            item["parked"] = False
            save(items)
            return item
    return None


def _change(item_id: str, **fields: object) -> dict | None:
    """Sets `fields` on a card and returns it, or `None` for an unknown id."""
    with changing:
        items = load()
        for item in items:
            if item["id"] == item_id:
                item.update(fields)
                save(items)
                return item
    return None


def mark_parked(item_id: str) -> dict | None:
    """Records that the user ended the card's session."""
    return _change(item_id, parked=True)


def mark_unparked(item_id: str) -> dict | None:
    """Records that the card's session runs again."""
    return _change(item_id, parked=False)


def mark_finished(item_id: str) -> dict | None:
    """Records that every breakage the card was made for is fixed."""
    return _change(item_id, finished_at=time.time())


def set_claims(item_id: str, claims: list[str]) -> dict | None:
    return _change(item_id, claims=_clean_claims(claims))


def repairing(item: dict) -> bool:
    """Whether the card fixes the trunk and is not finished."""
    return bool(item.get("claims")) and not item.get("finished_at")
