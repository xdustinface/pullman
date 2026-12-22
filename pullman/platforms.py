"""Every call that depends on the operating system, implemented for macOS and Linux.

A reading this system cannot give returns None, and an action it cannot take raises
`NotSupported`. Named `platforms` so it does not shadow the standard library's `platform`.
"""

from __future__ import annotations

import contextlib
import ctypes
import functools
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from collections.abc import Callable, Iterable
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

# Darwin's `host_statistics` flavor for the CPU counters, and how many counters it fills in.
HOST_CPU_LOAD_INFO = 3
HOST_CPU_LOAD_COUNT = 4

# The macOS login session process. It is replaced on each login, so its start time
# is when the current login began.
LOGIN_WINDOW = "/System/Library/CoreServices/loginwindow.app/Contents/MacOS/loginwindow"

HOMEBREW_ANDROID = Path("/opt/homebrew/share/android-commandlinetools")

# `[sessions] terminal` values that are not an argv template.
ITERM = "iterm"
NO_TERMINAL = "none"
# The element of an argv template that the session's command is spliced into.
COMMAND = "{command}"

# Where macOS keeps installed apps. Read at call time, so a test can stand in its own.
APPLICATION_DIRS = ("/Applications", "~/Applications")

# Reads the pasteboard through AppKit in one call, where AppleScript's `the clipboard`
# costs half a second each time it is asked. Copied files come first, since they name
# the user's own file and nothing is copied. Else an image goes to `argv[0]` plus its
# suffix, TIFF last because it is uncompressed and far larger.
_CLIPBOARD_SCRIPT = """
ObjC.import("AppKit");
function run(argv) {
  const board = $.NSPasteboard.generalPasteboard;
  const only = $({ NSPasteboardURLReadingFileURLsOnlyKey: true });
  const urls = board.readObjectsForClassesOptions($([$.NSURL]), only);
  const files = [];
  for (let i = 0; urls && i < urls.count; i++) files.push(urls.objectAtIndex(i).path.js);
  if (files.length || !argv.length) return JSON.stringify({ files });
  const images = [["png", "png"], ["jpeg", "jpg"], ["tiff", "tiff"]];
  for (const [type, suffix] of images) {
    const data = board.dataForType("public." + type);
    if (!data || !data.length) continue;
    if (data.writeToFileAtomically(argv[0] + "." + suffix, true)) break;
  }
  return "{}";
}
"""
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


# -- the cores ------------------------------------------------------------------


def cpu_ticks() -> tuple[int, int] | None:
    """The core time spent busy and idle since boot, in clock ticks, or None if unknown.

    Two readings say how busy the cores were between them. A load average cannot say
    that: it counts the threads that want a core, so it passes the core count on a
    machine whose cores still have time to spare.
    """
    if is_darwin():
        return _host_cpu_ticks()
    if is_linux():
        return proc_stat_ticks(_read(PROC / "stat"))
    return None


def proc_stat_ticks(raw: str | None) -> tuple[int, int] | None:
    """Busy and idle ticks from the `cpu` line of `/proc/stat`, which sums every core."""
    words = (raw or "").split("\n", 1)[0].split()
    if len(words) < 5 or words[0] != "cpu":
        return None
    try:
        # Guest time is counted in user already, so the fields after steal are left out.
        user, nice, system, idle, *later = (int(word) for word in words[1:9])
    except ValueError:
        return None
    # An old kernel leaves the later fields out.
    iowait, *interrupts_and_steal = [*later, 0]
    return user + nice + system + sum(interrupts_and_steal), idle + iowait


@functools.cache
def _host_statistics() -> tuple[Callable[..., int], int] | None:
    """Darwin's `host_statistics` call and this host's port, or None where it is missing.

    Kept after the first call, since every `mach_host_self` adds a reference to the port.
    """
    try:
        lib = ctypes.CDLL(None)
        lib.mach_host_self.restype = ctypes.c_uint32
        lib.host_statistics.argtypes = [
            ctypes.c_uint32,
            ctypes.c_int,
            ctypes.POINTER(ctypes.c_uint32),
            ctypes.POINTER(ctypes.c_uint32),
        ]
        return lib.host_statistics, lib.mach_host_self()
    except (OSError, AttributeError):
        return None


def _host_cpu_ticks() -> tuple[int, int] | None:
    found = _host_statistics()
    if found is None:
        return None
    host_statistics, host = found
    ticks = (ctypes.c_uint32 * HOST_CPU_LOAD_COUNT)()
    count = ctypes.c_uint32(HOST_CPU_LOAD_COUNT)
    failed = host_statistics(host, HOST_CPU_LOAD_INFO, ticks, ctypes.byref(count))
    if failed or count.value != HOST_CPU_LOAD_COUNT:
        return None
    user, system, idle, nice = ticks
    return user + system + nice, idle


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
    """When the operator's current macOS login began, or None (always None off macOS).

    Only a command that starts with the path counts, since any other process can name it in
    its arguments.
    """
    uid = os.getuid()
    starts = [
        row["started"]
        for row in rows
        if row.get("uid") == uid and row.get("started") and row["command"].startswith(LOGIN_WINDOW)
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


def _osascript(
    *lines: str, timeout: int = 10, language: str | None = None, args: Iterable[str] = ()
) -> str | None:
    """Run a script snippet and answer with its output, or None if it would not run.

    AppleScript unless `language` names another, such as `JavaScript`. `args` reach the
    script's `run` handler.
    """
    runner = shutil.which("osascript") if is_darwin() else None
    if runner is None:
        return None
    argv = [runner]
    if language:
        argv += ["-l", language]
    for line in lines:
        argv += ["-e", line]
    out = _output([*argv, *args], timeout=timeout)
    return out.strip() if out is not None else None


def read_clipboard(
    *, include_image: bool = True, max_image_bytes: int | None = None
) -> tuple[list[str], tuple[bytes, str] | None]:
    """The files copied to the macOS pasteboard, else an image on it with its file suffix.

    Omit the image destination for a paths-only lookup so the script never writes an image.
    Answers `([], None)` when it holds neither, or off macOS.
    """
    if not is_darwin():
        return [], None
    with tempfile.TemporaryDirectory() as tmp:
        out = _osascript(
            _CLIPBOARD_SCRIPT,
            language="JavaScript",
            args=[str(Path(tmp) / "clipboard")] if include_image else [],
            timeout=_CLIPBOARD_TIMEOUT,
        )
        # A script that failed or timed out may have left half an image behind.
        if out is None:
            return [], None
        try:
            found = json.loads(out)
        except ValueError:
            return [], None
        if not isinstance(found, dict):
            return [], None
        files = [str(f) for f in found.get("files") or [] if Path(str(f)).is_file()]
        if files or not include_image:
            return files, None
        image = next((f for f in Path(tmp).iterdir() if f.stat().st_size), None)
        if image is None:
            return [], None
        if max_image_bytes is not None and image.stat().st_size > max_image_bytes:
            raise PlatformError("The clipboard image exceeds the upload size limit")
        return [], (image.read_bytes(), image.suffix.lstrip("."))


# -- showing a path -------------------------------------------------------------


def reveal_argv(path: Path) -> list[str] | None:
    """The command that shows `path` in the file manager, or None if there is none.

    It must never be able to execute the path. macOS `open -R` only selects it in
    Finder. `xdg-open` has no such mode and would launch a file with whatever
    claims it, so on Linux it is only ever given a directory: `path` when it is
    one, its parent otherwise.
    """
    if is_darwin():
        found = shutil.which("open")
        return [found, "-R", str(path)] if found else None
    if is_linux():
        found = shutil.which("xdg-open")
        return [found, str(path if path.is_dir() else path.parent)] if found else None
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
