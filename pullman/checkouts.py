"""The git checkouts on this machine, found through past agent sessions and the usual folders.

Reads files only. It never runs a command, and never looks inside the home folder's own
children such as `~/Documents`, because macOS would ask the user for access to each.
"""

from __future__ import annotations

import configparser
import json
import os
import re
import time
from dataclasses import dataclass
from pathlib import Path

from . import agents, conversations

# GitHub's own host, or an SSH host alias named after it, such as `github-work:owner/name` or
# `github.com-work:owner/name`.
GITHUB_REMOTE_RE = re.compile(
    r"(?:github\.com(?:-[^/:]+)?[:/]|^(?:[^@/:]+@)?[^/:.]*github[^/:.]*:)"
    r"([^/\s]+)/([^/\s]+?)(?:\.git)?/?$"
)
# Where people keep their checkouts, under the home folder.
USUAL_FOLDERS = (
    "GIT",
    "git",
    "Developer",
    "Projects",
    "projects",
    "Code",
    "code",
    "src",
    "dev",
    "repos",
    "work",
    "workspace",
    "github",
)
DEFAULT_FOLDER = "Projects"
# How far back a session still says what someone works on.
RECENT_SECONDS = 28 * 86400.0
# The entries of one folder that are looked at, so a huge one costs no time.
MAX_ENTRIES = 2000
# The lines at the start of a transcript that can name its folder.
CWD_LINES = 40


@dataclass
class Checkout:
    """One main checkout, the GitHub repos its remotes name, and the recent sessions in it."""

    path: Path
    repos: tuple[str, ...]
    sessions: int = 0
    last: float = 0.0


def main_of(path: Path) -> Path | None:
    """Returns the main checkout `path` is in, or None. `path` itself may be gone.

    A linked worktree that was removed still lies in its main checkout when it was kept there.
    """
    for folder in (path, *path.parents):
        marker = folder / ".git"
        # `os.path` because `Path.is_dir` raises below an unreadable folder before Python 3.14.
        if os.path.isdir(marker):
            return folder
        if os.path.isfile(marker):
            return _main_of_worktree(marker)
    return None


def _main_of_worktree(marker: Path) -> Path | None:
    try:
        text = marker.read_text("utf-8")
    except (OSError, UnicodeDecodeError):
        return None
    git_dir = (marker.parent / text.removeprefix("gitdir:").strip()).resolve()
    # A submodule's file points into `.git/modules`, and it is no checkout of its own here.
    if git_dir.parent.name != "worktrees" or git_dir.parent.parent.name != ".git":
        return None
    return git_dir.parent.parent.parent


def repos_of(checkout: Path) -> tuple[str, ...]:
    """Returns the GitHub repos a checkout's remotes name, as `owner/name`, `origin` first."""
    parser = configparser.RawConfigParser(strict=False, allow_no_value=True)
    try:
        # Git indents its keys, which would read as continuation lines.
        text = (checkout / ".git" / "config").read_text("utf-8")
        parser.read_string("\n".join(line.strip() for line in text.splitlines()))
    except (OSError, UnicodeDecodeError, configparser.Error):
        return ()
    remotes = [s for s in parser.sections() if s.startswith("remote ")]
    found = []
    for section in sorted(remotes, key=lambda s: s != 'remote "origin"'):
        match = GITHUB_REMOTE_RE.search(parser.get(section, "url", fallback=None) or "")
        if match:
            found.append(f"{match.group(1)}/{match.group(2)}")
    return tuple(dict.fromkeys(found))


def origin_of(checkout: Path) -> str | None:
    """Returns the first repo of `repos_of`, which the checkout was cloned from, or None."""
    return next(iter(repos_of(checkout)), None)


def scan(extra: tuple[Path, ...] = ()) -> list[Checkout]:
    """Returns the checkouts of GitHub repos on this machine, the most recently used first.

    Looks where past sessions ran, in the folders beside those, in the usual folders and in
    `extra`.
    """
    found: dict[Path, Checkout] = {}

    def add(path: Path) -> Checkout | None:
        if path not in found:
            repos = repos_of(path)
            if not repos:
                return None
            found[path] = Checkout(path, repos)
        return found[path]

    since = time.time() - RECENT_SECONDS
    for folder, count, last in (*_claude_folders(since), *_codex_folders(since)):
        main = main_of(folder)
        held = add(main.resolve()) if main else None
        if held is not None:
            held.sessions += count
            held.last = max(held.last, last)

    home = Path.home()
    beside = {held.path.parent for held in found.values()} - {home}
    for folder in _distinct([*extra, *sorted(beside), *(home / name for name in USUAL_FOLDERS)]):
        for path in _checkouts_in(folder):
            add(path)
    return sorted(found.values(), key=lambda held: (-held.last, str(held.path)))


def usual_folder(found: list[Checkout]) -> Path:
    """Returns the folder a new checkout fits in best: the one most of `found` are in."""
    home = Path.home()
    parents = [held.path.parent for held in found if held.path.parent != home]
    if parents:
        return max(dict.fromkeys(parents), key=parents.count)
    existing = (home / name for name in USUAL_FOLDERS if (home / name).is_dir())
    return next(existing, home / DEFAULT_FOLDER)


def _distinct(folders: list[Path]) -> list[Path]:
    """Returns the folders that exist, each once, also on a file system that ignores case."""
    kept: dict[tuple[int, int], Path] = {}
    for folder in folders:
        try:
            held = folder.stat()
        except OSError:
            continue
        kept.setdefault((held.st_dev, held.st_ino), folder.resolve())
    return list(kept.values())


def _checkouts_in(folder: Path) -> list[Path]:
    """Returns the main checkouts directly in `folder`, or one level deeper as in `owner/name`."""
    if os.path.isdir(folder / ".git"):
        return [folder]
    found = []
    for child in _folders_in(folder):
        if os.path.isdir(child / ".git"):
            found.append(child)
        elif not os.path.exists(child / ".git"):
            found += [deeper for deeper in _folders_in(child) if os.path.isdir(deeper / ".git")]
    return found


def _folders_in(folder: Path) -> list[Path]:
    try:
        with os.scandir(folder) as entries:
            return [
                Path(entry.path)
                for _, entry in zip(range(MAX_ENTRIES), entries, strict=False)
                if not entry.name.startswith(".") and entry.is_dir(follow_symlinks=False)
            ]
    except OSError:
        return []


def _claude_folders(since: float) -> list[tuple[Path, int, float]]:
    """Returns each folder Claude ran in since `since`, how many sessions, and the last one."""
    found = []
    try:
        projects = [p for p in conversations.PROJECTS_DIR.iterdir() if p.is_dir()]
    except OSError:
        return []
    for project in projects:
        recent = _recent(project.glob("*.jsonl"), since)
        # The folder's name cannot be turned back into a path, so a transcript has to say it.
        where = next((cwd for _, path in recent if (cwd := _claude_cwd(path))), None)
        if where is not None:
            found.append((where, len(recent), recent[0][0]))
    return found


def _claude_cwd(path: Path) -> Path | None:
    try:
        with path.open("r", encoding="utf-8", errors="replace") as handle:
            for _, line in zip(range(CWD_LINES), handle, strict=False):
                try:
                    record = json.loads(line)
                except ValueError:
                    continue
                where = record.get("cwd") if isinstance(record, dict) else None
                if isinstance(where, str) and where:
                    return Path(where)
    except OSError:
        pass
    return None


def _codex_folders(since: float) -> list[tuple[Path, int, float]]:
    recent = _recent((agents.CODEX_HOME / "sessions").glob("*/*/*/rollout-*.jsonl"), since)
    return [(cwd, 1, last) for last, path in recent if (cwd := agents.rollout_cwd(path))]


def _recent(paths, since: float) -> list[tuple[float, Path]]:
    """Returns the files written since `since` with when, the latest first."""
    found = []
    try:
        for path in paths:
            try:
                written = path.stat().st_mtime
            except OSError:
                continue
            if written >= since:
                found.append((written, path))
    except OSError:
        return []
    return sorted(found, reverse=True)
