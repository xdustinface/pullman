"""Every call that depends on the operating system, implemented for macOS and Linux.

A reading this system cannot give returns None, and an action it cannot take raises
`NotSupported`. Named `platforms` so it does not shadow the standard library's `platform`.
"""

from __future__ import annotations

import contextlib
import os
import re
import shutil
import subprocess
import sys
import tempfile
from collections.abc import Iterable
from pathlib import Path

# Read at call time, so a test can stand in another system and another `/proc`.
SYSTEM = sys.platform
PROC = Path("/proc")

# Darwin's `kern.memorystatus_vm_pressure_level` values, which the Linux reading
# is mapped onto so both answer in the same three levels.
NORMAL, WARNING, CRITICAL = 1, 2, 4
# Linux pressure stall percentages: the share of the last ten seconds in which some
# task (`some`) or every runnable task (`full`) waited on memory.
PSI_WARNING_SOME = 10.0
PSI_CRITICAL_SOME = 40.0
PSI_CRITICAL_FULL = 10.0
PSI_AVG10_RE = re.compile(r"^(some|full)\s.*\bavg10=([\d.]+)", re.MULTILINE)

SWAP_USED_RE = re.compile(r"used = ([\d.]+)([MG])")
MEMINFO_KB_RE = re.compile(r"^(SwapTotal|SwapFree):\s+(\d+)\s+kB", re.MULTILINE)
GB = 1024**3

# The macOS login session process. It is replaced on each login, so its start time
# is when the current login began.
LOGIN_WINDOW = "/loginwindow.app/Contents/MacOS/loginwindow"

HOMEBREW_ANDROID = Path("/opt/homebrew/share/android-commandlinetools")

# `[sessions] terminal` values that are not an argv template.
ITERM = "iterm"
NO_TERMINAL = "none"
# The element of an argv template that the session's command is spliced into.
COMMAND = "{command}"

# Where macOS keeps installed apps. Read at call time, so a test can stand in its own.
APPLICATION_DIRS = ("/Applications", "~/Applications")

# Pasteboard flavours, best first. A file reference names the user's own file, so
# nothing is copied. TIFF comes last because it is uncompressed and far larger.
_CLIPBOARD_FILE_URL = "«class furl»"
_CLIPBOARD_IMAGES = (("«class PNGf»", "png"), ("JPEG picture", "jpg"), ("TIFF picture", "tiff"))
# Universal Clipboard fetches a photo from another device on demand, over the network.
_CLIPBOARD_TIMEOUT = 20


class PlatformError(Exception):
    """A desktop call this machine supports, which failed."""


class NotSupported(PlatformError):
    """This machine has no way to do what was asked."""


def is_darwin() -> bool:
    return SYSTEM == "darwin"


def is_linux() -> bool:
    return SYSTEM.startswith("linux")


def _output(argv: list[str], timeout: int = 10) -> str | None:
    """What a command printed, or None when it would not run or failed."""
    try:
        proc = subprocess.run(argv, capture_output=True, text=True, timeout=timeout, check=False)  # noqa: S603
    except (OSError, subprocess.SubprocessError):
        return None
    return proc.stdout if proc.returncode == 0 else None


def _read(path: Path) -> str | None:
    try:
        return path.read_text("utf-8", errors="replace")
    except OSError:
        return None


def _run_detached_stdio(argv: list[str], text: str | None = None, timeout: int = 10) -> None:
    """Run `argv` to completion, raising `PlatformError` with its stderr if it fails.

    Neither output is a pipe. `xclip` and `wl-copy` fork a child that keeps
    serving the clipboard, and a file manager can outlive `xdg-open`, so a pipe
    they inherit would never close and the call would sit out its timeout.
    """
    with tempfile.TemporaryFile() as err:
        try:
            proc = subprocess.run(  # noqa: S603 - argv built here from a resolved binary
                argv,
                input=None if text is None else text.encode("utf-8"),
                stdin=subprocess.DEVNULL if text is None else None,
                stdout=subprocess.DEVNULL,
                stderr=err,
                timeout=timeout,
                check=False,
            )
        except (OSError, subprocess.SubprocessError) as exc:
            raise PlatformError(f"{Path(argv[0]).name} could not run: {exc}") from exc
        if proc.returncode != 0:
            err.seek(0)
            said = err.read().decode("utf-8", errors="replace").strip()
            raise PlatformError(said or f"{Path(argv[0]).name} failed ({proc.returncode})")


# -- memory and swap ------------------------------------------------------------


def memory_pressure() -> int | None:
    """The memory-pressure level, `NORMAL`, `WARNING` or `CRITICAL`, or None if unknown.

    Unknown is never read as fine: a system that cannot say claims nothing.
    """
    if is_darwin():
        raw = _output(["sysctl", "-n", "kern.memorystatus_vm_pressure_level"])
        with contextlib.suppress(ValueError, AttributeError):
            level = int(raw.strip())
            return level if level in (NORMAL, WARNING, CRITICAL) else None
        return None
    if is_linux():
        return psi_level(_read(PROC / "pressure" / "memory"))
    return None


def psi_level(raw: str | None) -> int | None:
    """A Linux `/proc/pressure/memory` reading as one of Darwin's three levels."""
    found = {kind: float(value) for kind, value in PSI_AVG10_RE.findall(raw or "")}
    if "some" not in found:
        return None
    if found["some"] >= PSI_CRITICAL_SOME or found.get("full", 0.0) >= PSI_CRITICAL_FULL:
        return CRITICAL
    return WARNING if found["some"] >= PSI_WARNING_SOME else NORMAL


def swap_gb() -> float | None:
    """Swap in use, in GB, or None where the system does not say."""
    if is_darwin():
        return sysctl_swap_gb(_output(["sysctl", "-n", "vm.swapusage"]))
    if is_linux():
        return meminfo_swap_gb(_read(PROC / "meminfo"))
    return None


def sysctl_swap_gb(raw: str | None) -> float | None:
    """Swap in use from `sysctl vm.swapusage`, which prints megabytes or gigabytes."""
    found = SWAP_USED_RE.search(raw or "")
    if not found:
        return None
    used = float(found.group(1))
    return used / 1024 if found.group(2) == "M" else used


def meminfo_swap_gb(raw: str | None) -> float | None:
    """Swap in use from `/proc/meminfo`: total less free, both in kB."""
    found = dict(MEMINFO_KB_RE.findall(raw or ""))
    if "SwapTotal" not in found or "SwapFree" not in found:
        return None
    return (int(found["SwapTotal"]) - int(found["SwapFree"])) * 1024 / GB


# -- processes ------------------------------------------------------------------


def orphan_parents(rows: Iterable[dict]) -> frozenset[int]:
    """The parent pids a process has once whatever started it has exited.

    On macOS that is launchd. On Linux an orphan goes to the nearest subreaper,
    which in a desktop session is the user's own `systemd --user`, not init. A
    subreaper cannot be asked of another process, so the user's manager is
    found by its command and its owner instead.
    """
    parents = {0, 1}
    if is_linux():
        uid = os.getuid()
        for row in rows:
            words = row.get("command", "").split()
            if words and Path(words[0]).name == "systemd" and "--user" in words[1:]:
                with contextlib.suppress(OSError):
                    if (PROC / str(row["pid"])).stat().st_uid == uid:
                        parents.add(row["pid"])
    return frozenset(parents)


def login_started(rows: Iterable[dict]) -> float | None:
    """When the operator's current macOS login began, or None (always None off macOS)."""
    uid = os.getuid()
    starts = [
        row["started"]
        for row in rows
        if row.get("uid") == uid and row.get("started") and LOGIN_WINDOW in row["command"]
    ]
    return max(starts) if starts else None


# -- tools ----------------------------------------------------------------------


def android_tool(relative: str) -> str | None:
    """An Android SDK binary such as `platform-tools/adb`, or None if none is installed.

    Looks in the SDK the environment names, then PATH, then on macOS Homebrew's
    command-line tools, which a GUI-launched board's minimal PATH does not reach.
    """
    for root in (os.environ.get(key) for key in ("ANDROID_HOME", "ANDROID_SDK_ROOT")):
        if root:
            candidate = Path(root) / relative
            if candidate.is_file() and os.access(candidate, os.X_OK):
                return str(candidate)
    found = shutil.which(Path(relative).name)
    if found:
        return found
    if is_darwin() and (HOMEBREW_ANDROID / relative).is_file():
        return str(HOMEBREW_ANDROID / relative)
    return None


# -- the clipboard --------------------------------------------------------------


def clipboard_argv() -> list[str] | None:
    """The command that puts its stdin on the clipboard, or None if there is none.

    On Linux the tool has to match the session: `wl-copy` needs a Wayland
    display and `xclip` an X one, and either fails without its own.
    """
    if is_darwin():
        found = shutil.which("pbcopy")
        return [found] if found else None
    if is_linux():
        if os.environ.get("WAYLAND_DISPLAY") and (found := shutil.which("wl-copy")):
            return [found]
        if os.environ.get("DISPLAY") and (found := shutil.which("xclip")):
            return [found, "-selection", "clipboard"]
    return None


def copy_text(text: str) -> None:
    """Put `text` on the clipboard."""
    argv = clipboard_argv()
    if argv is None:
        raise NotSupported(
            "this machine has no clipboard tool the board can use (pbcopy, wl-copy or xclip)"
        )
    _run_detached_stdio(argv, text)


def _osascript(*lines: str, timeout: int = 10) -> str | None:
    """Run an AppleScript snippet and answer with its output, or None if it would not run."""
    runner = shutil.which("osascript") if is_darwin() else None
    if runner is None:
        return None
    argv = [runner]
    for line in lines:
        argv += ["-e", line]
    out = _output(argv, timeout=timeout)
    return out.strip() if out is not None else None


def clipboard_file() -> str | None:
    """The path of a file copied to the macOS pasteboard, or None if it holds none."""
    named = _osascript(f"POSIX path of (the clipboard as {_CLIPBOARD_FILE_URL})")
    return named if named and Path(named).is_file() else None


def clipboard_image() -> tuple[bytes, str] | None:
    """An image on the macOS pasteboard, with its file suffix, or None if it holds none."""
    if not is_darwin():
        return None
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
            return out.read_bytes(), suffix
    return None


# -- showing a path -------------------------------------------------------------


def reveal_argv(path: Path) -> list[str] | None:
    """The command that shows `path` in the file manager, or None if there is none.

    It must never be able to execute the path. macOS `open -R` only selects it in
    Finder. `xdg-open` has no such mode and would launch a file with whatever
    claims it, so on Linux it is given the parent directory, never the path.
    """
    if is_darwin():
        found = shutil.which("open")
        return [found, "-R", str(path)] if found else None
    if is_linux():
        found = shutil.which("xdg-open")
        return [found, str(path.parent)] if found else None
    return None


def reveal(path: Path) -> None:
    """Show `path` in the file manager."""
    argv = reveal_argv(path)
    if argv is None:
        raise NotSupported("this machine has no way for the board to show a path")
    _run_detached_stdio(argv)


# -- an editor ------------------------------------------------------------------


def app_installed(app: str | None) -> bool:
    """Whether macOS has the app called `app` in an applications folder.

    `None` stands for the system's own opener, present wherever `open` is.
    """
    if not is_darwin():
        return False
    if app is None:
        return shutil.which("open") is not None
    return any((Path(d).expanduser() / f"{app}.app").is_dir() for d in APPLICATION_DIRS)


def open_in_argv(folder: Path, app: str | None) -> list[str] | None:
    """The command that opens `folder` in `app`, or in the system default for `None`."""
    found = shutil.which("open") if is_darwin() else None
    if not found:
        return None
    return [found, *(["-a", app] if app else []), str(folder)]


def open_in(folder: Path, app: str | None) -> None:
    """Opens `folder` in `app`, or in the system default for `None`."""
    argv = open_in_argv(folder, app)
    if argv is None:
        raise NotSupported("this machine has no way for the board to open an editor")
    _run_detached_stdio(argv)


# -- a terminal window ----------------------------------------------------------


def default_terminal() -> str:
    """The `[sessions] terminal` a config that names none gets."""
    return ITERM if is_darwin() else NO_TERMINAL


def terminal_argv(terminal: str | tuple[str, ...], command: list[str]) -> list[str] | None:
    """The argv that opens `terminal` running `command`, or None for iTerm and none.

    A template's `{command}` element is replaced by the command's own words, so
    no shell ever parses them.
    """
    if isinstance(terminal, str):
        return None
    argv: list[str] = []
    for word in terminal:
        argv += command if word == COMMAND else [word]
    return argv


def can_open_terminal(terminal: str | tuple[str, ...]) -> bool:
    if terminal == ITERM:
        return is_darwin() and shutil.which("osascript") is not None
    if isinstance(terminal, str):
        return False
    return bool(terminal) and shutil.which(terminal[0]) is not None


def open_terminal(terminal: str | tuple[str, ...], command: list[str]) -> None:
    """Opens a terminal window running `command`, without waiting for it to close."""
    if not can_open_terminal(terminal):
        raise NotSupported("the board is configured to open no terminal window")
    if terminal == ITERM:
        script = (
            f'tell application "iTerm"\n'
            f"  activate\n"
            f'  create window with default profile command "{" ".join(command)}"\n'
            f"end tell"
        )
        if _osascript(script, timeout=20) is None:
            raise PlatformError("iTerm did not open a window")
        return
    argv = terminal_argv(terminal, command) or []
    try:
        subprocess.Popen(  # noqa: S603 - the operator's own configured template
            argv,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
        )
    except OSError as exc:
        raise PlatformError(f"{argv[0]} could not start: {exc}") from exc


# -- what the page may offer ----------------------------------------------------


def capabilities(terminal: str | tuple[str, ...]) -> dict[str, bool]:
    """Which desktop controls this machine can serve, for the page to show or hide."""
    return {
        "clipboard": clipboard_argv() is not None,
        "reveal": reveal_argv(Path("/")) is not None,
        "terminal": can_open_terminal(terminal),
    }
