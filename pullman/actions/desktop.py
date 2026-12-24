"""Actions on the operator's desktop: the clipboard, the file manager and a terminal window."""

from __future__ import annotations

import contextlib
import os
import shutil
import time
from collections.abc import Iterable
from pathlib import Path
from typing import BinaryIO

from .. import platforms, settings, state
from .common import ActionError, ActionResult

# Uploads stream to disk and are swept after `settings.drop_ttl()`.
MAX_DROP_BYTES = 1024 * 1024 * 1024
MAX_CLIPBOARD_FILES = 32
DROP_CHUNK_BYTES = 1024 * 1024


def _store_drop(name: str, chunks: Iterable[bytes]) -> Path:
    """Stores a file in the board's attachment store, then deletes the ones kept long enough."""
    path = state.store_drop(name, chunks)
    state.sweep_drops(settings.drop_ttl())
    return path


def store_upload(name: str, source: BinaryIO, length: int) -> Path:
    """Stream a dropped file or a Finder copy into the board's attachment store."""
    if length <= 0:
        raise ActionError("that drop had no file in it")
    if length > MAX_DROP_BYTES:
        raise ActionError(
            f"that file is {length // (1024 * 1024)}MB, "
            f"more than the {MAX_DROP_BYTES // (1024 * 1024 * 1024)}GB a drop carries"
        )

    def chunks():
        left = length
        while left:
            chunk = source.read(min(left, DROP_CHUNK_BYTES))
            if not chunk:
                raise ActionError("the upload ended early")
            left -= len(chunk)
            yield chunk

    return _store_drop(name, chunks())


def clipboard_files(*, store: bool = False, include_image: bool = True) -> list[str]:
    """Return original Finder paths, or paths to board copies when store is true.

    When requested, a clipboard image becomes a board upload. With neither files nor
    an image, return an empty list so the caller can use the browser's bytes.
    """
    try:
        files, image = platforms.read_clipboard(
            include_image=include_image, max_image_bytes=MAX_DROP_BYTES
        )
    except platforms.PlatformError as exc:
        raise ActionError(str(exc)) from exc
    if files:
        if not store:
            return files
        # Chat attachments must be board uploads. Copy from the system pasteboard,
        # never from a path supplied by the page.
        return _store_clipboard_files(files)
    if image is None:
        return []
    data, suffix = image
    stamp = time.strftime("%Y-%m-%d-%H%M%S")
    return [str(_store_drop(f"pasted-{stamp}.{suffix}", [data]))]


def _store_clipboard_files(files: list[str]) -> list[str]:
    """Keep the batch only when every copy succeeds. Each drop has its own directory."""
    if len(files) > MAX_CLIPBOARD_FILES:
        raise ActionError(f"Paste at most {MAX_CLIPBOARD_FILES} files at a time")
    remaining = MAX_DROP_BYTES
    stored = []
    with contextlib.ExitStack() as rollback:
        for name in files:
            path = Path(name)
            try:
                with path.open("rb") as source:
                    size = os.fstat(source.fileno()).st_size
                    if size > remaining:
                        raise ActionError("That paste is more than 1 GiB. Paste fewer files.")
                    # An empty Finder file has a name and is still an attachment.
                    if size == 0:
                        copy = _store_drop(path.name, [])
                    else:
                        copy = store_upload(path.name, source, size)
                    rollback.callback(shutil.rmtree, copy.parent, ignore_errors=True)
                    remaining -= size
            except OSError as exc:
                raise ActionError(f"Could not attach {path.name}: {exc}", 409) from exc
            stored.append(str(copy))
        rollback.pop_all()
    return stored


def set_clipboard(payload: dict) -> ActionResult:
    """Puts text on this machine's clipboard.

    The browser cannot, because Safari refuses a clipboard write that lands long
    after the user's gesture. This also carries OSC 52 copies from a session.
    """
    text = payload.get("text")
    if not isinstance(text, str) or not text:
        raise ActionError("there is nothing to copy")
    if len(text) > 1_000_000:
        raise ActionError("that is too much to put on the clipboard at once")
    try:
        platforms.copy_text(text)
    except platforms.PlatformError as exc:
        raise ActionError(f"the clipboard could not be set: {exc}", 409) from exc
    return ActionResult(ok=True, exit_code=0, message=f"copied {len(text)} characters", command=[])


def _existing_path(payload: dict, verb: str, done: str) -> Path:
    """Returns the payload's `path` resolved, refusing one that is relative or missing.

    `verb` and `done` name the action in the refusal, such as "show" and "shown".
    Symlinks are resolved first, so a link into a deleted folder reports as missing.
    """
    raw = payload.get("path")
    if not isinstance(raw, str) or not raw.strip():
        raise ActionError(f"there is no path to {verb}")
    candidate = Path(raw.strip()).expanduser()
    if not candidate.is_absolute():
        raise ActionError(
            f"only absolute paths can be {done}, "
            "since the board cannot know what a relative one is relative to"
        )
    try:
        resolved = candidate.resolve()
    except OSError as exc:
        raise ActionError(f"that path could not be resolved: {exc}") from exc
    if not resolved.exists():
        raise ActionError(f"{resolved} does not exist", 404)
    return resolved


def reveal_path(payload: dict) -> ActionResult:
    """Shows a path in the file manager.

    Showing must never launch the path, so a click in a log never runs anything.
    """
    resolved = _existing_path(payload, "show", "shown")
    try:
        platforms.reveal(resolved)
    except platforms.PlatformError as exc:
        raise ActionError(f"that path could not be shown: {exc}", 409) from exc
    return ActionResult(ok=True, exit_code=0, message=f"showed {resolved.name}", command=[])


def open_in_editor(payload: dict) -> ActionResult:
    """Opens a folder in the board's chosen editor, for reading a worktree's code.

    Only a folder is accepted, and never an app bundle, which the system default would launch.
    """
    folder = _existing_path(payload, "open", "opened")
    if not folder.is_dir() or folder.suffix == ".app":
        raise ActionError(f"{folder} is not a folder of code")
    chosen = settings.editor()
    if chosen is None:
        raise ActionError("no editor the board can open is installed on this machine", 409)
    label, app = settings.editor_app(chosen)
    try:
        platforms.open_in(folder, app)
    except platforms.PlatformError as exc:
        raise ActionError(f"{label} could not open {folder.name}: {exc}", 409) from exc
    return ActionResult(
        ok=True, exit_code=0, message=f"opened {folder.name} in {label}", command=[]
    )


ATTACH_SCRIPT = Path(__file__).resolve().parent.parent / "attach-session.sh"


def attach_terminal(name: str, terminal: str | tuple[str, ...]) -> None:
    """Opens a terminal window on a session, if `[sessions] terminal` names one.

    `zmx` is resolved here and passed to a wrapper script, because a GUI-launched
    terminal runs with a minimal PATH that may not contain it.
    """
    command = ["/bin/bash", str(ATTACH_SCRIPT), name]
    zmx_bin = shutil.which("zmx")
    if zmx_bin:
        command.append(zmx_bin)
    with contextlib.suppress(platforms.PlatformError):
        platforms.open_terminal(terminal, command)
