"""The operator's own desktop: the clipboard, the file manager and a terminal window.

The system calls themselves are in `platforms`. These are the board's actions
around them: what a request may ask for, and how a refusal reads.
"""

from __future__ import annotations

import contextlib
import shutil
import time
from pathlib import Path

import platforms
import state
from actions.common import ActionError, ActionResult


def clipboard_files() -> list[str]:
    """The paths behind whatever is on the clipboard, empty when it holds none.

    A page cannot get at this, and what it is given instead is wrong in a way
    that looks right. For a file *copied* rather than captured — picked up in
    Finder, or arriving from a phone — macOS advertises a file reference and a
    promise to produce the contents, and the browser resolves that to the one
    thing it can hand over synchronously: the file's **icon**. So a pasted
    screenshot arrived as a 1024-square generic document icon, a real PNG of
    the wrong picture entirely, with nothing in the page able to tell the
    difference.

    The board is not a page, so it asks the pasteboard itself. Answering with
    nothing is a normal outcome — a text clipboard, a machine that cannot be
    asked — and the caller then falls back to the bytes the page holds.
    """
    named = platforms.clipboard_file()
    if named:
        return [named]
    image = platforms.clipboard_image()
    if image is None:
        return []
    data, suffix = image
    stamp = time.strftime("%Y-%m-%d-%H%M%S")
    return [str(state.store_drop(f"pasted-{stamp}.{suffix}", [data]))]


def set_clipboard(payload: dict) -> ActionResult:
    """Put text on this machine's clipboard.

    The browser cannot do this itself for a terminal selection: the write lands
    long after the mouse gesture that caused it, and Safari refuses one that far
    from a user action. The board is same-machine by design, so it hands the
    text to the system's clipboard tool, which needs no browser and no gesture.

    A program in the session can also publish a copy as an escape sequence
    (OSC 52), and this is what makes that route land somewhere real.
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


def reveal_path(payload: dict) -> ActionResult:
    """Show a path in the file manager, the way Cmd-clicking one in iTerm does.

    A path in terminal output is not a link and cannot become one the browser
    understands: a page served over http may not navigate to `file://`, and no
    web API reveals a file. The board is same-machine by design, so it asks the
    system to show it, for the same reason the clipboard goes to its own tool.

    Showing must never launch the path, so clicking a path in a log can never
    run something. `platforms.reveal` keeps that property on every system, and
    anything that changes it must too.

    Symlinks are resolved before the existence check so a link into a deleted
    worktree reports as missing rather than opening its stale parent.
    """
    raw = payload.get("path")
    if not isinstance(raw, str) or not raw.strip():
        raise ActionError("there is no path to show")
    # `~/…` is how Claude writes a path under the home folder as often as not,
    # and it names exactly one place, so it is expanded rather than refused.
    candidate = Path(raw.strip()).expanduser()
    if not candidate.is_absolute():
        raise ActionError(
            "only absolute paths can be shown, since the board cannot know the pane's directory"
        )
    try:
        resolved = candidate.resolve()
    except OSError as exc:
        raise ActionError(f"that path could not be resolved: {exc}") from exc
    if not resolved.exists():
        raise ActionError(f"{resolved} does not exist", 404)
    try:
        platforms.reveal(resolved)
    except platforms.PlatformError as exc:
        raise ActionError(f"that path could not be shown: {exc}", 409) from exc
    return ActionResult(ok=True, exit_code=0, message=f"showed {resolved.name}", command=[])


ATTACH_SCRIPT = Path(__file__).resolve().parent.parent / "attach-session.sh"


def attach_terminal(name: str, terminal: str | tuple[str, ...]) -> None:
    """Open a real terminal window on a session, if `[sessions] terminal` names one.

    Deliberately the operator's own terminal rather than something rendered in
    the page: a terminal is the one thing a browser is worst at and a terminal
    emulator is best at, so the session gets full keyboard handling, scrollback
    and copy-paste from the first version.

    The window is opened on a wrapper script rather than on `zmx attach`
    itself. A GUI-launched application runs its command with a minimal PATH that
    does not include Homebrew, so naming `zmx` produces "command not found",
    the command exits, and the terminal closes the window it had just opened —
    a red flash and nothing else. zmx's real path is resolved here, where the
    PATH is a real one, and handed over.
    """
    command = ["/bin/bash", str(ATTACH_SCRIPT), name]
    zmx_bin = shutil.which("zmx")
    if zmx_bin:
        command.append(zmx_bin)
    with contextlib.suppress(platforms.PlatformError):
        platforms.open_terminal(terminal, command)
