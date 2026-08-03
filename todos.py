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

MAX_PROMPT = 4000
MAX_ITEMS = 200
MAX_TRASH = 50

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


def add(prompt: str) -> dict:
    items = load()
    item = {
        "id": uuid.uuid4().hex[:12],
        "prompt": prompt.strip()[:MAX_PROMPT],
        "created_at": time.time(),
        "started_at": None,
        "session": None,
    }
    items.insert(0, item)
    save(items)
    return item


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
    try:
        held = json.loads(_trash().read_text("utf-8"))
    except (OSError, ValueError):
        return False
    return any(isinstance(i, dict) and i.get("id") == item_id for i in held)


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
