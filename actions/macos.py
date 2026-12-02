"""The operator's own desktop: the clipboard, Finder and a terminal window."""

from __future__ import annotations

import contextlib
import shutil
import subprocess
import tempfile
import time
from pathlib import Path

import state
from actions.common import ActionError, ActionResult

# What the pasteboard is asked for, best first. A file reference wins outright:
# it names the user's own file, so nothing is copied and the path reads as the
# thing itself. The image flavours are for a capture that never was a file — a
# screenshot taken straight to the clipboard, a photo arriving from a phone.
# PNG before JPEG before TIFF, because the first two are what an image is
# actually stored as and the third is the uncompressed fallback, routinely
# eighty times the size.
_CLIPBOARD_FILE_URL = "«class furl»"


_CLIPBOARD_IMAGES = (("«class PNGf»", "png"), ("JPEG picture", "jpg"), ("TIFF picture", "tiff"))


# Long enough for a phone photo to arrive over Universal Clipboard, which is
# fetched on demand and so is a network round trip rather than a memory read.
_CLIPBOARD_TIMEOUT = 20


def _osascript(*lines: str, timeout: int = 10) -> str | None:
    """Run a snippet and answer with its output, or None if it would not run."""
    runner = shutil.which("osascript")
    if runner is None:
        return None
    argv = [runner]
    for line in lines:
        argv += ["-e", line]
    try:
        proc = subprocess.run(argv, capture_output=True, text=True, timeout=timeout, check=False)  # noqa: S603
    except (OSError, subprocess.TimeoutExpired):
        return None
    return proc.stdout.strip() if proc.returncode == 0 else None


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
    nothing is a normal outcome — a text clipboard, a machine with no
    `osascript` — and the caller then falls back to the bytes the page holds.
    """
    named = _osascript(f"POSIX path of (the clipboard as {_CLIPBOARD_FILE_URL})")
    if named and Path(named).is_file():
        return [named]
    for flavour, suffix in _CLIPBOARD_IMAGES:
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / f"clipboard.{suffix}"
            # `set eof` because `open for access` on an existing file appends,
            # and `close access` inside the failure path because an unclosed
            # handle outlives the script and locks the next attempt out.
            wrote = _osascript(
                f'set target to POSIX file "{out}"',
                "set fh to (open for access target with write permission)",
                "try",
                "set eof fh to 0",
                f"write (the clipboard as {flavour}) to fh",
                "close access fh",
                "on error err",
                "close access fh",
                "error err",
                "end try",
                timeout=_CLIPBOARD_TIMEOUT,
            )
            if wrote is None or not out.is_file() or out.stat().st_size == 0:
                continue
            data = out.read_bytes()
        stamp = time.strftime("%Y-%m-%d-%H%M%S")
        return [str(state.store_drop(f"pasted-{stamp}.{suffix}", [data]))]
    return []


def set_clipboard(payload: dict) -> ActionResult:
    """Put text on this machine's clipboard.

    The browser cannot do this itself for a terminal selection: the write lands
    long after the mouse gesture that caused it, and Safari refuses one that far
    from a user action. The board is same-machine by design, so it hands the
    text to `pbcopy`, which needs no browser and no gesture.

    A program in the session can also publish a copy as an escape sequence
    (OSC 52), and this is what makes that route land somewhere real.
    """
    text = payload.get("text")
    if not isinstance(text, str) or not text:
        raise ActionError("there is nothing to copy")
    if len(text) > 1_000_000:
        raise ActionError("that is too much to put on the clipboard at once")
    copier = shutil.which("pbcopy")
    if copier is None:
        raise ActionError("this machine has no pbcopy, so the board cannot set the clipboard", 409)
    try:
        proc = subprocess.run(  # noqa: S603 - fixed argv, text on stdin
            [copier], input=text, text=True, capture_output=True, timeout=10, check=False
        )
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise ActionError(f"the clipboard could not be set: {exc}", 409) from exc
    if proc.returncode != 0:
        raise ActionError((proc.stderr or "pbcopy failed").strip(), 409)
    return ActionResult(ok=True, exit_code=0, message=f"copied {len(text)} characters", command=[])


def reveal_path(payload: dict) -> ActionResult:
    """Show a path in Finder, the way Cmd-clicking one in iTerm does.

    A path in terminal output is not a link and cannot become one the browser
    understands: a page served over http may not navigate to `file://`, and no
    web API reveals a file. The board is same-machine by design, so it hands the
    path to `open -R` for the same reason the clipboard goes to `pbcopy`.

    `-R` is load-bearing, not a nicety. Bare `open` would *launch* the path with
    whatever application claims it, so clicking a path in a log could run
    something; `-R` only selects it in Finder and can never execute it. Anything
    that changes this call must keep that property.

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
    opener = shutil.which("open")
    if opener is None:
        raise ActionError("this machine has no `open`, so the board cannot show a path", 409)
    try:
        proc = subprocess.run(  # noqa: S603 - fixed argv, -R can only reveal, never launch
            [opener, "-R", str(resolved)], capture_output=True, text=True, timeout=10, check=False
        )
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise ActionError(f"that path could not be shown: {exc}", 409) from exc
    if proc.returncode != 0:
        raise ActionError((proc.stderr or "open failed").strip(), 409)
    return ActionResult(ok=True, exit_code=0, message=f"showed {resolved.name}", command=[])


ATTACH_SCRIPT = Path(__file__).resolve().parent.parent / "attach-session.sh"


def attach_terminal(name: str) -> None:
    """Open a real terminal window on a session.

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
    zmx_bin = shutil.which("zmx") or ""
    argv = f"/bin/bash {ATTACH_SCRIPT} {name} {zmx_bin}".strip()
    script = (
        f'tell application "iTerm"\n'
        f"  activate\n"
        f'  create window with default profile command "{argv}"\n'
        f"end tell"
    )
    with contextlib.suppress(OSError, subprocess.SubprocessError):
        subprocess.run(  # noqa: S603 - fixed argv, name built by sessions.session_name
            ["osascript", "-e", script], capture_output=True, timeout=20, check=False
        )
