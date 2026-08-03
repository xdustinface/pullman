"""Saved work prompts: the board's todo list, durable at the repo root.

Deliberately NOT in the workflow state under $TMPDIR: that directory is a
cache the OS may clear, and these are the user's own words about work they
have not started yet — losing them costs real thought. A gitignored JSON file
at the repo root survives reboots and cleanups, rides the machine's backup,
and stays readable by hand.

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

FILE = ".board-todos.json"
TRASH = ".board-todos-removed.json"
MAX_PROMPT = 4000
MAX_ITEMS = 200
MAX_TRASH = 50

_ROOTS: dict[str, Path] = {}


def _root(repo_root: Path) -> Path:
    """The main checkout, however the board itself was started.

    The board often runs from a feature worktree, and a worktree is torn down
    the day its branch merges — taking anything stored in it. The main
    checkout is the one tree that survives, so the file anchors there: the
    parent of the shared git dir, the same resolution app-run.sh uses.
    """
    key = str(repo_root)
    cached = _ROOTS.get(key)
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
    _ROOTS[key] = root
    return root


def main_checkout(repo_root: Path) -> Path:
    """The tree that survives, for anything that must not be worktree-scoped.

    Public because the session engine needs the same answer: a work session's
    Claude files its transcript under the directory it was launched in, so a
    session started from a worktree is invisible to a board started anywhere
    else, and reopening it starts an empty conversation instead.
    """
    return _root(repo_root)


def _path(repo_root: Path) -> Path:
    return _root(repo_root) / FILE


def _trash(repo_root: Path) -> Path:
    return _root(repo_root) / TRASH


def load(repo_root: Path) -> list[dict]:
    try:
        raw = json.loads(_path(repo_root).read_text("utf-8"))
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


def save(repo_root: Path, items: list[dict]) -> None:
    path = _path(repo_root)
    tmp = path.with_suffix(f".tmp-{os.getpid()}")
    tmp.write_text(json.dumps(items, indent=2) + "\n", "utf-8")
    tmp.replace(path)


def add(repo_root: Path, prompt: str) -> dict:
    items = load(repo_root)
    item = {
        "id": uuid.uuid4().hex[:12],
        "prompt": prompt.strip()[:MAX_PROMPT],
        "created_at": time.time(),
        "started_at": None,
        "session": None,
    }
    items.insert(0, item)
    save(repo_root, items)
    return item


def remove(repo_root: Path, item_id: str) -> dict | None:
    """Drop a saved prompt, returning it so a caller can offer it back.

    The removed item is also appended to a bounded trash file. A prompt is
    something the user wrote and cannot reconstruct from anywhere else, and a
    misclick has already cost one — the confirmation in the page is the first
    guard, this is the one that works after the guard is clicked through.
    """
    items = load(repo_root)
    gone = next((i for i in items if i["id"] == item_id), None)
    if gone is None:
        return None
    save(repo_root, [i for i in items if i["id"] != item_id])
    trash = _trash(repo_root)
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


def restore(repo_root: Path, item_id: str) -> dict | None:
    """Put a removed prompt back, keeping its id so its session re-links."""
    try:
        held = json.loads(_trash(repo_root).read_text("utf-8"))
    except (OSError, ValueError):
        return None
    item = next((i for i in held if isinstance(i, dict) and i.get("id") == item_id), None)
    if item is None:
        return None
    item = {k: v for k, v in item.items() if k != "removed_at"}
    items = load(repo_root)
    if not any(i["id"] == item_id for i in items):
        items.insert(0, item)
        save(repo_root, items)
    return item


def mark_started(repo_root: Path, item_id: str, session: str) -> dict | None:
    items = load(repo_root)
    for item in items:
        if item["id"] == item_id:
            item["started_at"] = time.time()
            item["session"] = session
            save(repo_root, items)
            return item
    return None
