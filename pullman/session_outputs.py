"""Local deliverables kept outside the checkout for each task and PR session."""

from __future__ import annotations

import contextlib
import os
import stat
import unicodedata
from pathlib import Path
from typing import BinaryIO

from . import sessions, todos
from .agent_driver import checked_session


@contextlib.contextmanager
def _directory(parent: int | None, name: str | Path, *, create: bool = False):
    """Stay inside the board's store even when a folder is replaced during a scan."""
    if create:
        with contextlib.suppress(FileExistsError):
            os.mkdir(name, 0o700, dir_fd=parent)
    fd = os.open(name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=parent)
    try:
        yield fd
    finally:
        os.close(fd)


@contextlib.contextmanager
def _folder(session: str, *, create: bool = False):
    root = todos.state_dir().resolve()
    with (
        _directory(None, root) as base,
        _directory(base, "artifacts", create=create) as store,
        _directory(store, checked_session(session), create=create) as folder,
    ):
        yield folder, root / "artifacts" / session


def pr_kinds() -> dict[str, list[str]]:
    """Returns the suffixed session kinds that have a folder, by pull request number."""
    names = []
    with (
        contextlib.suppress(OSError),
        _directory(None, todos.state_dir().resolve()) as base,
        _directory(base, "artifacts") as store,
    ):
        names = sorted(os.listdir(store))
    kinds: dict[str, list[str]] = {}
    for name in names:
        parsed = sessions.parse_name(name)
        if parsed and sessions.is_pr_kind(parsed[1]):
            kinds.setdefault(parsed[0], []).append(parsed[1])
    return kinds


def folder(session: str) -> Path:
    """Returns the folder of a task or PR session, the same on every launch, and creates it."""
    with _folder(session, create=True) as (_, path):
        return path


def artifact_folder(kind: str, pr: str) -> Path | None:
    """Returns the folder a task or PR session saves its deliverables in, or None without one."""
    if kind in sessions.FIXED or kind == sessions.QUESTION_KIND or not pr:
        return None
    # A missing or inaccessible artifact store must not prevent a session starting.
    with contextlib.suppress(OSError):
        return folder(sessions.session_name(pr, kind))
    return None


def instructions(path: Path) -> str:
    """Tells a session to save its deliverables in its folder `path`."""
    return (
        f"Save deliverables for the user in this session's folder: {path}\n"
        "Include builds, installers, reports, design variations and other requested files. "
        "Save each one as soon as it is worth looking at, even while you or your helpers still "
        "work on the rest, and update it as it improves. "
        "Copy files there if the originals must stay elsewhere. Group releases by version "
        "and platform and preserve previous builds. Pullman previews a web page without its "
        "scripts and other files, so save a screenshot beside a page that needs them. "
        "Skip scratch files, caches and secrets. Link the saved files in your reply."
    )


def has_control_character(text: str) -> bool:
    """Whether `text` holds a control character or a lone surrogate."""
    # `str.isprintable` would also reject the spaces and emoji joiners real names use.
    return any(unicodedata.category(c) in ("Cc", "Cs") for c in text)


def outputs(session: str) -> list[dict]:
    """List saved deliverables without reading file contents or following symlinks."""
    files = []
    # Bound the work on a poll if a build tree ends up here by mistake.
    remaining = 1000

    def visit(fd: int, path: Path, depth: int) -> None:
        nonlocal remaining
        with os.scandir(fd) as entries:
            for entry in entries:
                if remaining <= 0:
                    break
                remaining -= 1
                if entry.name.startswith(".") or has_control_character(entry.name):
                    continue
                child = path / entry.name
                with contextlib.suppress(OSError):
                    info = entry.stat(follow_symlinks=False)
                    if stat.S_ISREG(info.st_mode):
                        size = info.st_size
                    elif stat.S_ISDIR(info.st_mode):
                        if child.suffix.lower() not in {".app", ".xcarchive", ".dsym"}:
                            if depth < 12:
                                with _directory(fd, entry.name) as sub:
                                    visit(sub, child, depth + 1)
                            continue
                        size = None
                    else:
                        continue
                    files.append({"path": str(child), "folder": str(root), "size": size})

    with contextlib.suppress(OSError), _folder(session) as (fd, root):
        visit(fd, root, 0)
    return files


def open_file(path: str) -> BinaryIO | None:
    """Opens the regular file at `path`, or returns None for a link, a pipe or a missing file."""
    # `O_NONBLOCK` because opening a pipe would otherwise wait for its writer.
    flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
    try:
        fd = os.open(os.path.expanduser(path), flags)
    except (OSError, ValueError):
        return None
    if stat.S_ISREG(os.fstat(fd).st_mode):
        return open(fd, "rb")
    os.close(fd)
    return None
