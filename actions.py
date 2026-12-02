"""The board's only write.

Everything else the board does is a read. Reordering the build queue is the one
exception, and it is deliberately narrow: a fixed argv, no shell, every argument
validated against a pattern or a literal set before the process is created, and
the control script itself doing the compare-and-swap that decides whether the
call names the waiter the caller thought it did.

A pid that fails validation never reaches `subprocess`, so a malformed request
cannot become an argument at all, let alone a command.
"""

from __future__ import annotations

import contextlib
import json
import os
import re
import shlex
import shutil
import signal
import subprocess
import tempfile
import threading
import time
import uuid
from dataclasses import dataclass
from pathlib import Path

import account_moves
import attention
import backends
import backlog
import lanes
import sessions
import settings
import state
import todos
import workflow

PID_RE = re.compile(r"^[0-9]{1,7}$")
ARRIVAL_RE = re.compile(r"^[0-9]{1,12}$")
PRIORITIES = ("high", "normal")
# A pool name reaches argv, so it is held to the same standard as every other
# argument even though it comes from the operator's own config file.
POOL_ARG_RE = re.compile(r"^[A-Za-z0-9._-]{1,32}$")
TIMEOUT_SECONDS = 20.0

# Runs and gates are detached so the request returns while they work, which
# leaves this process as their parent with nobody waiting on them. A child that
# has exited but not been waited on stays in the process table, and such a
# zombie still answers `kill(pid, 0)`: a gate whose wrapper was killed before it
# wrote its exit file reads as running for ever, and a stopped run is waited on
# until the wait gives up. Every detached child is kept here and polled by pid,
# which is the one wait that cannot collide with the `subprocess.run` calls the
# rest of the board makes — a `waitpid(-1)` would take their exit statuses out
# from under them.
_detached: list[subprocess.Popen] = []
_detached_lock = threading.Lock()


def _detach(proc: subprocess.Popen) -> None:
    reap_detached()
    with _detached_lock:
        _detached.append(proc)


def reap_detached() -> list[int]:
    """Wait on every detached child that has exited. Returns their pids."""
    with _detached_lock:
        gone = [proc.pid for proc in _detached if proc.poll() is not None]
        _detached[:] = [proc for proc in _detached if proc.returncode is None]
    return gone


class ActionError(Exception):
    """A request the board refuses before running anything.

    `retry` marks the refusals a second, deliberate press is allowed to override.
    It rides the error body because the page reads `res.ok` and never the status,
    so a 409 alone cannot tell it whether to re-offer the action or simply report
    that it failed.
    """

    def __init__(self, message: str, status: int = 400, retry: bool = False) -> None:
        super().__init__(message)
        self.status = status
        self.retry = retry


@dataclass(frozen=True)
class ActionResult:
    ok: bool
    exit_code: int
    message: str
    command: list[str]


PLATFORMS = ("ios", "android", "mac")
# A lane is a thing that can be running on its own: its own build worktree, its
# own status, its own log. iOS is two of them, because the phone and a simulator
# are independent work and are wanted together — one for how it really feels,
# the other for an old OS beside it.
#
# The lane is what the board shows and what a run is keyed by; the platform is
# only what the build is. Keeping them separate is what lets a second iOS lane
# exist at all, since everything that collided did so on the platform.
# `mac` is the desktop app (apps/desktop), a build of its own.
LANE_PLATFORM = {
    "ios-device": "ios",
    "mac": "mac",
    "ios-sim": "ios",
    "android": "android",
}
LANES = tuple(LANE_PLATFORM)


def resolve_lane(named: str, device: str = "") -> str:
    """The lane a request means, given what it named and what it targets.

    A caller may name the lane outright, which is what the board does now. A
    bare `ios` is the name the wire had before there was a second iOS lane, and
    it is resolved the same way `app-run.sh` resolves its own: by where the build
    lands. Mapping it to the phone unconditionally would refuse every simulator
    run started by a page older than this change, or by anything else still
    speaking the old shape — the request is not ambiguous, it just predates the
    distinction.
    """
    if named != "ios":
        return named
    return "ios-device" if device in ("", "phone") else "ios-sim"


# A ready device in `adb devices -l`: its serial, then `device`, then its tags.
# The serial is matched up to that state rather than split off at the first
# space, because adb names a phone whose old mDNS record is still around
# `adb-<serial>-<suffix> (2)._adb-tls-connect._tcp`, with a space in it.
_ADB_READY_ROW = re.compile(r"^(?P<serial>\S.*?)\s+device(?:\s+(?P<tags>.*))?$")
# A wireless debugging serial, holding the phone's own hardware serial.
_ADB_MDNS_SERIAL = re.compile(r"^adb-(?P<hw>[A-Za-z0-9]+)-\S+?( \(\d+\))?\._adb-tls-connect\._tcp$")


def ready_devices(listing: str) -> list[dict]:
    """The ready devices in `adb devices -l` output, as `{"serial", "tags"}`."""
    rows = []
    for line in listing.splitlines()[1:]:
        match = _ADB_READY_ROW.match(line.strip())
        if match is None:
            continue
        tags = (match["tags"] or "").split()
        rows.append(
            {"serial": match["serial"], "tags": dict(p.split(":", 1) for p in tags if ":" in p)}
        )
    return rows


def phone_id(serial: str) -> str:
    """The id a run picks a phone by: its hardware serial when it is wireless.

    The rest of a wireless serial changes each time wireless debugging is
    turned on again, so a pick holding it would miss the same phone a minute
    later. `app-run.sh` resolves the hardware serial back to the live one.
    """
    match = _ADB_MDNS_SERIAL.match(serial)
    return match["hw"] if match else serial


def one_row_per_phone(attached: list[dict]) -> list[dict]:
    """Fold the several adb transports one phone answers on into a single row.

    A phone with wireless debugging on is connected by adb's own mDNS discovery
    as `adb-<hardware serial>-<suffix>._adb-tls-connect._tcp`, and an explicit
    `adb connect <ip>:<port>` opens a *second* transport to the same handset.
    `adb devices` then lists one phone twice under two unrelated names, and the
    address one dies silently the next time wireless debugging picks a new port
    — so the row that goes stale is exactly as pickable as the one that works.

    Only address transports are folded, and only into a single mDNS transport
    describing the same hardware. That serial carries the phone's own hardware
    serial, so it is the name that survives a reconnect; an address does not
    even identify the handset.

    A group holding no mDNS transport, or more than one, is left completely
    alone: an address says nothing about which phone it reaches, and guessing
    would hide a real device, which is far worse than listing one twice. That is
    also the safe direction in practice, because adb connects every phone
    advertising wireless debugging — so a second handset of the same model
    arrives carrying an mDNS transport of its own, and its group is untouched.
    """

    def is_mdns(serial: str) -> bool:
        return serial.startswith("adb-") and "_adb-tls-connect._tcp" in serial

    # Model alone is far too coarse — two of the same phone share it — so the
    # whole hardware description adb already reported is the key.
    def described(row: dict) -> tuple:
        tags = row.get("tags", {})
        return (tags.get("product", ""), tags.get("model", ""), tags.get("device", ""))

    groups: dict[tuple, list[dict]] = {}
    for row in attached:
        groups.setdefault(described(row), []).append(row)

    kept = []
    for rows in groups.values():
        mdns = [r for r in rows if is_mdns(r["serial"])]
        kept.extend([mdns[0]] if len(mdns) == 1 and len(rows) > 1 else rows)
    # Back into the order adb reported, so the picker does not reshuffle itself
    # between polls as transports come and go.
    order = {id(r): i for i, r in enumerate(attached)}
    return sorted(kept, key=lambda r: order[id(r)])


PR_RE = re.compile(r"^[0-9]{1,7}$")
# What a git ref may be built from. Deliberately the same set `app-run.sh`
# already refuses anything outside, so a ref the runner would reject is refused
# here with something to read rather than dying inside a detached build.
REF_RE = re.compile(r"^[A-Za-z0-9._/-]{1,120}$")
# iOS runs target the phone or one of the pinned simulator profiles; Android
# targets an adb serial, whose alphabet includes a wireless serial's dots,
# colons and dashes.
# Every target `list_devices` offers for iOS has to appear here as well, because
# this is what `start_run` validates a pick against — a target the picker shows
# and this tuple omits is refused before the runner it was added to is ever
# reached, and the refusal names this list, so it reads as the picker offering
# something that does not exist. `ipad` was exactly that for the life of the
# branch that added it.
IOS_DEVICES = ("phone", "mac", "latest", "ipad", "se", "ios18", "ios17", "ios16", "ios15")
# Which of those belong to which lane. The split is the whole point: a lane that
# could start a run on the other's device would put its status in the other's
# file and the two would overwrite each other again, which is the fault this
# exists to remove.
LANE_DEVICES = {
    "ios-device": ("phone",),
    "ios-sim": ("latest", "ipad", "se", "ios18", "ios17", "ios16", "ios15"),
    "mac": ("desktop",),
}
ANDROID_SERIAL_RE = re.compile(r"^[A-Za-z0-9._:-]{1,64}$")


# The phone `app-run.sh` runs on, matched by its name in `devicectl`.
IPHONE_NAME = "None"


def iphone_available(listing: str, name: str = IPHONE_NAME) -> bool:
    """Whether `devicectl list devices` shows the phone ready for a run.

    The same reading `app-run.sh` makes before a phone run: the row whose name is
    this phone, not marked unavailable. A usable phone reads "available (paired)"
    or "connected", so neither of those can be the test.
    """
    for line in listing.splitlines():
        parts = line.split()
        if parts and parts[0] == name:
            return "unavailable" not in parts
    return False


def adb_binary() -> str:
    return shutil.which("adb") or "/opt/homebrew/share/android-commandlinetools/platform-tools/adb"


def list_devices() -> dict:
    """What a run can target, per platform.

    The iOS side is the pinned set — the phone plus the simulator profiles —
    because those are the only targets the runner accepts, and each resolves to
    one of the operator's own simulators rather than a pooled one.

    The Android side is read live on both halves: the physical phones from adb,
    and the emulators from the AVDs that actually exist. Neither is pinned, so
    the picker cannot offer a device that is not there.

    Emulators here are the operator's own AVDs, never the pool's. The pool is
    the agent fleet: headless, on a private adb server so its devices appear in
    nobody's device list including Android Studio's, and reclaimed the moment an
    agent needs the slot. A run exists to be looked at, so all three of those are
    wrong for it — the same reason the iOS side has always skipped the simulator
    pool. The pool pins `ANDROID_AVD_HOME` at its own directory, so reading the
    default home excludes it by construction.
    """
    phone = {"id": "phone", "label": f"iPhone ({IPHONE_NAME})"}
    # Asked on every read rather than assumed: the phone is the one iOS target
    # that can be away, and a run started against an absent one fails only after
    # its build. Left unset when `devicectl` cannot answer, which the page reads
    # as unknown rather than as gone.
    try:
        proc = subprocess.run(  # noqa: S603 - fixed argv
            ["xcrun", "devicectl", "list", "devices"], capture_output=True, text=True, timeout=10
        )
        if proc.returncode == 0:
            phone["available"] = iphone_available(proc.stdout)
    except (OSError, subprocess.TimeoutExpired):
        pass
    ios = [
        phone,
        # Resolved at run time rather than pinned, so this row keeps naming the
        # current OS after the next one ships.
        {"id": "latest", "label": "iPhone · newest iOS · simulator"},
        {"id": "ipad", "label": "iPad · iOS 26 · simulator"},
        {"id": "se", "label": "iPhone SE · iOS 26 · simulator"},
        {"id": "ios18", "label": "iPhone Xs · iOS 18 · simulator"},
        # Unpinned, and labelled as such: the deployment floor is iOS 17, so any
        # iPhone on it is the point rather than one particular handset.
        {"id": "ios17", "label": "iPhone · iOS 17 · simulator"},
        {"id": "ios16", "label": "iPhone Xs · iOS 16 · simulator"},
        {"id": "ios15", "label": "iPhone 7 · iOS 15 · simulator"},
    ]
    android: list[dict] = []
    emulator = shutil.which("emulator") or (
        "/opt/homebrew/share/android-commandlinetools/emulator/emulator"
    )
    try:
        # Without the pool's `ANDROID_AVD_HOME`, which the board may have
        # inherited from whatever started it. Leaving it set would list the
        # agent fleet as though it were the operator's own devices.
        env = {k: v for k, v in os.environ.items() if k != "ANDROID_AVD_HOME"}
        proc = subprocess.run(  # noqa: S603 - fixed argv
            [emulator, "-list-avds"], capture_output=True, text=True, timeout=10, env=env
        )
        for name in proc.stdout.split():
            if name.startswith(("patchly-pool", "patchly-ci")):
                continue
            android.append({"id": f"avd-{name}", "label": f"{name} · emulator"})
    except (OSError, subprocess.TimeoutExpired):
        pass
    try:
        proc = subprocess.run(  # noqa: S603 - fixed argv
            [adb_binary(), "devices", "-l"], capture_output=True, text=True, timeout=10
        )
        attached = [
            row
            for row in ready_devices(proc.stdout)
            if not row["serial"].startswith("emulator-")
            and ANDROID_SERIAL_RE.match(phone_id(row["serial"]))
        ]
        seen = set()
        for phone in one_row_per_phone(attached):
            pick = phone_id(phone["serial"])
            if pick in seen:
                continue
            seen.add(pick)
            model = phone["tags"].get("model", "")
            android.append({"id": pick, "label": f"{model or 'phone'} ({pick[:24]})"})
    except (OSError, subprocess.TimeoutExpired):
        pass
    # Keyed by lane, so each picker offers only what its own lane can run. The
    # phone and the simulators are separate lists for the same reason they are
    # separate lanes: a lane that could be pointed at the other's device would
    # write its status into the other's file.
    desktop = [{"id": "desktop", "label": "This Mac · Desktop app", "tag": "desktop"}]
    by_id = {d["id"]: d for d in ios + desktop}
    return {lane: [by_id[i] for i in ids if i in by_id] for lane, ids in LANE_DEVICES.items()} | {
        "android": android
    }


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
        proc = subprocess.run(argv, capture_output=True, text=True, timeout=timeout)  # noqa: S603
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

    tmux was already configured to pipe its own copies to `pbcopy`, but that
    binding only fires when tmux owns the drag — and it does not when the
    program in the pane has mouse reporting on, which Claude does. The selection
    then belongs to that program, which publishes it as an escape sequence
    instead, and this is what makes that route land somewhere real.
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
            [copier], input=text, text=True, capture_output=True, timeout=10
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
            [opener, "-R", str(resolved)], capture_output=True, text=True, timeout=10
        )
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise ActionError(f"that path could not be shown: {exc}", 409) from exc
    if proc.returncode != 0:
        raise ActionError((proc.stderr or "open failed").strip(), 409)
    return ActionResult(ok=True, exit_code=0, message=f"showed {resolved.name}", command=[])


def start_run(runner: Path | None, repo_root: Path, run_dir: Path, payload: dict) -> ActionResult:
    """Build a pull request, or a bare ref, and put it on the user's own device.

    Unlike the queue rewrite above this cannot be awaited: a build runs for
    minutes, so the child is detached and the caller is told it started, not
    how it went. Progress is reported the same way it is for a run started from
    the command line — through the run-status files the board already reads —
    so there is one answer to "how is it going", not two.
    """
    # The board names a lane; the script is told a platform. `platform` on the
    # wire keeps its name because that is what the page has always sent, and a
    # board still running the older page sends `ios`, which resolves to the
    # device lane — the behaviour it had before there was a second one.
    lane = resolve_lane(
        str(payload.get("platform", "")).strip(),
        str(payload.get("device", "")).strip(),
    )
    pr = str(payload.get("pr", "")).strip()
    ref = str(payload.get("ref", "")).strip()

    if lane not in LANES:
        raise ActionError(f"platform must be one of {', '.join(LANES)}")
    platform = LANE_PLATFORM[lane]
    # A run names a pull request or a ref, never both: `app-run.sh` takes one or
    # the other and silently prefers one if handed two, so the ambiguity is
    # refused here rather than resolved by whichever the script happens to read.
    if pr and ref:
        raise ActionError("a run names either a pull request or a ref, not both")
    if not pr and not ref:
        raise ActionError("a run must name a pull request or a ref")
    if pr and not PR_RE.match(pr):
        raise ActionError("pr must be a pull request number")
    if ref and not REF_RE.match(ref):
        raise ActionError("ref must be a branch name or commit")
    device = str(payload.get("device", "")).strip()
    if device:
        # Checked against the lane rather than the platform. `app-run.sh` picks
        # its lane from the device it was handed, so a phone started under the
        # simulator lane would write its status into the other lane's files and
        # the board would show one run in two places and the wrong one in each.
        if platform != "android" and device not in LANE_DEVICES[lane]:
            raise ActionError(
                f"the {lane} lane runs on {', '.join(LANE_DEVICES[lane])}, not {device}"
            )
        if platform == "android" and not ANDROID_SERIAL_RE.match(device):
            raise ActionError("an android device must be an adb serial")
    if runner is None:
        raise ActionError("no runner script is configured", 409)
    if not runner.is_file():
        raise ActionError(f"the runner script {runner} does not exist", 409)

    # Run a snapshot, not the script in the tree. Bash reads a script
    # incrementally as it executes, so editing the file while a run is in flight
    # shifts it underneath and the running instance dies on a syntax error it
    # never had. Copying costs nothing and makes that impossible.
    try:
        snapshot = Path(tempfile.mkdtemp(prefix="patchly-app-run-")) / runner.name
        shutil.copy2(runner, snapshot)
    except OSError as exc:
        raise ActionError(f"the runner could not be staged: {exc}", 409) from exc

    _end_previous_run(run_dir, lane)

    argv = [str(snapshot), "--platform", platform, *(["--pr", pr] if pr else ["--ref", ref])]
    if device:
        argv += ["--device", device]
    # The snapshot is not beside its `lib/` and is not inside the repo, so the
    # runner is told where its real home is. Without this it cannot source its
    # status helpers, and the run dies before it can name — let alone write —
    # the log that would have said so.
    env = {
        **os.environ,
        "PATCHLY_APP_RUN_HOME": str(runner.parent),
        # Its stdout is this run's log, so it must not tee into the same file.
        "PATCHLY_APP_RUN_LOG_ATTACHED": "1",
    }

    # Anything the runner says before it redirects its own output belongs in the
    # run log too. Sending it to DEVNULL instead is what turned a broken start
    # into a button that reported success and did nothing.
    # Named for the lane, like every other file a run writes and the one the
    # board reads back. The runner is told this is its log and so never tees
    # into the lane's own; named for the platform, both iOS lanes poured their
    # output into one shared file nobody displays while the lane log sat empty.
    log_path = run_dir / f"run-{lane}.log"
    try:
        run_dir.mkdir(parents=True, exist_ok=True)
        # Appended, never truncated: the runner truncates this log itself once it
        # is far enough along to own it, and O_APPEND keeps both writers honest.
        log = log_path.open("ab")
    except OSError as exc:
        raise ActionError(f"the run log could not be opened: {exc}", 409) from exc

    try:
        # Detached into its own session so it outlives this request.
        with log:
            _detach(
                subprocess.Popen(  # noqa: S603 - fixed argv, both arguments pattern-checked above
                    ["/bin/bash", *argv],
                    cwd=str(repo_root),
                    stdin=subprocess.DEVNULL,
                    stdout=log,
                    stderr=subprocess.STDOUT,
                    start_new_session=True,
                    env=env,
                )
            )
    except OSError as exc:
        raise ActionError(f"the runner could not be started: {exc}", 409) from exc

    return ActionResult(
        ok=True,
        exit_code=0,
        message=f"started {('#' + pr) if pr else ref} on {platform} — watch the log",
        command=argv,
    )


# What each button sends into the pull request's session. `open` sends nothing:
# it is the session itself that was asked for.
#
# `review` is the one that replaces rather than resumes. A second review has to
# judge the current diff, and it cannot do that from a conversation that already
# holds the last review's findings. `fix` then lands in that same review session
# on purpose, because `/fix` acts on what `/check` found earlier in the
# conversation — put it anywhere else and it has nothing to work from.
SESSION_ACTIONS = {
    "open": {"kind": "main", "send": None, "fresh": False},
    "review": {"kind": "review", "send": "/check {pr}", "fresh": True},
    "fix": {"kind": "review", "send": "/fix", "fresh": False},
    # The review-and-fix loop. It runs in its own session (interaction happens
    # there — escalations ask real questions), always in the branch's worktree:
    # /converge will not create one, and running it in the main checkout would
    # converge whatever branch happens to be checked out there.
    "converge": {"kind": "converge", "send": "/converge", "fresh": True, "needs_worktree": True},
    "rebase": {"kind": "main", "send": "/rebase dev", "fresh": False},
    # Merge runs the /merge skill — merge, worktree teardown, branch deletion —
    # not a bare `gh pr merge`. Its session lives in the main checkout rather
    # than the pull request's worktree, because tearing down the directory you
    # are standing in is exactly the kind of thing /merge does.
    "merge": {"kind": "merge", "send": "/merge {pr}", "fresh": True, "home": "repo"},
    # Bringing a reclaimed session back: `open`, but for a kind other than
    # `main`. Nothing is sent and no id is minted, so the conversation reopens
    # where it stopped instead of being replaced. `review` and `converge` are
    # exactly the two whose own buttons mint a fresh id, which is what otherwise
    # leaves a finished conversation on disk with no way back to it — its output
    # is kept and readable, but there is no way to ask it anything.
    "reopen-review": {"kind": "review", "send": None, "fresh": False},
    "reopen-converge": {"kind": "converge", "send": None, "fresh": False, "needs_worktree": True},
}
# The actions above that only ever reopen. They must refuse when there is
# nothing to reopen, rather than quietly minting an id and opening an empty
# session: a button called "Bring back" that starts a blank conversation is
# worse than no button, because the output it appeared beside is still on screen.
REOPEN_ACTIONS = ("reopen-review", "reopen-converge")
# Every kind whose conversation is worth offering back, which is not the same
# list. `main` has no reopen action because its own button already resumes
# rather than replacing — but the page still has to be told the conversation is
# there, or it says nothing has been started for this pull request "yet" over a
# session that only needs opening.
RESUMABLE_KINDS = ("main", "review", "converge")
# Bypass rather than auto: the classifier's per-command round trip is a token
# cost on sessions that are almost entirely shell, and deny rules still apply in
# this mode, which is where the guardrails live.
CLAUDE_CMD = "claude --permission-mode bypassPermissions"
# Scrubbed onto the front of every Claude the board launches. The sessions run
# under the zmx daemon, so they inherit *its* environment, not the board's — and
# a daemon that happened to be started from an agent's shell carries
# CLAUDE_CODE_CHILD_SESSION, which makes every Claude born under it silently
# stop saving transcripts ("Transcript saving is off — inherited ... marker").
# A conversation without a transcript cannot be resumed, so the next open finds
# nothing to bring back: to the reader, the session was simply lost. Scrubbing
# in the command itself makes it irrelevant who started the daemon or the board.
#
# The renderer is pinned here for the same reason: per launch, so it binds the
# board's own sessions and leaves the operator's terminal ones alone. Claude's
# classic renderer draws into the terminal's normal buffer and repaints its tail
# region in place, which is the root of the whole history seam — a scrollback
# holding only what scrolled off the top, never the middles of long messages, so
# the board had to rebuild the conversation from the record beside it. The
# fullscreen renderer draws on the alternate screen buffer instead and keeps its
# own history, which it can write back into the scrollback on request.
#
# `CLAUDE_CODE_DISABLE_ALTERNATE_SCREEN` is dropped because it is exported from
# the operator's shell profile to hold their terminal sessions on the classic
# renderer, it is inherited all the way down through the zmx daemon, and it beats
# every other switch wherever it survives — measured: with it inherited neither
# `CLAUDE_CODE_NO_FLICKER=1` nor `--settings '{"tui":"fullscreen"}'` changes the
# renderer, and with it dropped the session enters the alternate screen.
#
# `CLAUDE_CODE_ALT_SCREEN_FULL_REPAINT=1` is the last of them, and it is here
# because the fullscreen renderer sends only the cells that changed between
# frames. That is an incremental update against a model of what the terminal
# already shows, and this terminal is not the one it is talking to: the bytes
# cross a pty, a bounded backlog that can trim, a resume offset, and a filter
# that removes the mouse-mode escapes — so a terminal that falls a frame behind
# is never corrected, and the fragments simply stay. On screen that reads as
# Claude's floating "Jump to bottom" button drawn nine times down the middle of
# a conversation while the session's own renderer holds exactly one. Repainting
# every cell costs bandwidth on a local socket and buys a screen that cannot
# drift.
CLAUDE_ENV_GUARD = (
    "env -u CLAUDE_CODE_CHILD_SESSION -u CLAUDE_CODE_SESSION_ID "
    "-u CLAUDE_CODE_DISABLE_ALTERNATE_SCREEN "
    "CLAUDE_CODE_FORCE_SESSION_PERSISTENCE=1 CLAUDE_CODE_NO_FLICKER=1 "
    "CLAUDE_CODE_ALT_SCREEN_FULL_REPAINT=1"
)


def _conversation_path(cwd: Path, cid: str) -> Path:
    """Where Claude files this conversation for work done in this tree.

    Claude keeps each conversation under a per-directory store whose name is
    the directory's path with every non-alphanumeric collapsed to a dash.
    """
    project = re.sub(r"[^A-Za-z0-9]", "-", str(cwd))
    return Path.home() / ".claude" / "projects" / project / f"{cid}.jsonl"


def _conversation_on_disk(cwd: Path, cid: str) -> bool:
    """Whether Claude holds a stored conversation for this id in this tree.

    Checking before resuming is what keeps the choice deterministic: a stored
    conversation is resumed, an absent one is started fresh, and the pane never
    opens on a resume error for a conversation the OS has since cleaned away.
    """
    return _conversation_path(cwd, cid).is_file()


def conversation_home(cid: str, cwd: Path, home: Path | None = None) -> Path | None:
    """The directory Claude actually filed this conversation under, or None.

    Two candidates, and the second one is not optional. Claude files a
    conversation under the directory the session was *launched* in, and a `/pr`
    run launches in the main checkout (`todos.main_checkout` guarantees it) and
    only then works inside the branch's worktree. So a pull request's own
    conversation routinely lives under the main checkout while the board asks
    about the worktree.

    Looking in one place is not a near miss, it is the worst outcome available:
    the id resolves to nothing, `_claude_command` falls through to `--session-id`,
    and Claude opens an *empty* conversation under that id in the other
    directory. On screen that is indistinguishable from a resume that found
    nothing — and the real conversation, still on disk and often still running,
    now has a second thing wearing its name. That is how a live 5 MB session was
    replaced on screen by a 2 KB blank one.
    """
    for directory in (cwd, home):
        if directory and _conversation_path(directory, cid).is_file():
            return directory
    # Neither, so ask the conversation where it lives. A session launched
    # somewhere the board no longer asks about is otherwise indistinguishable
    # from one that never existed, and the fallback for that is an id Claude
    # refuses.
    return conversation_cwd(cid)


# How much of a transcript to read looking for the directory it was held in.
# The first record carries none, and these files reach tens of megabytes, so it
# is a few records rather than the file.
CONVERSATION_CWD_SCAN = 64


def conversation_cwd(cid: str, existing_only: bool = True) -> Path | None:
    """Where a stored conversation was held, read out of the conversation itself.

    The last resort behind `conversation_home`, and the one that cannot be
    fooled by a session having been launched somewhere the board no longer
    looks: Claude files a conversation under the directory it ran in, and
    records that directory in the transcript. The store is searched for the id
    and the answer read from the file, rather than unmangling a directory name
    whose dashes stand for several characters.

    `existing_only=False` also answers for a directory that is gone, which is
    what a restore needs to put one back: Claude resumes a conversation only
    from the directory it ran in, so that path is the one thing a recreated
    folder has to match.
    """
    if not cid or "/" in cid:
        return None
    root = Path.home() / ".claude" / "projects"
    try:
        found = sorted(root.glob(f"*/{cid}.jsonl"))
    except OSError:
        return None
    for path in found:
        try:
            with path.open("r", encoding="utf-8", errors="replace") as handle:
                for _, line in zip(range(CONVERSATION_CWD_SCAN), handle, strict=False):
                    try:
                        where = json.loads(line).get("cwd")
                    except ValueError:
                        continue
                    if where and (Path(where).is_dir() or not existing_only):
                        return Path(where)
        except OSError:
            continue
    return None


def conversation_exists(cid: str) -> bool:
    """Whether Claude holds a conversation under this id anywhere at all.

    Asked before minting one: `--session-id` on an id Claude already knows is
    refused outright, which leaves the session dead at a shell prompt.
    """
    if not cid or "/" in cid:
        return False
    try:
        return any((Path.home() / ".claude" / "projects").glob(f"*/{cid}.jsonl"))
    except OSError:
        return False


def resumable_conversation(
    pr: str, kind: str, cwd: Path, home: Path | None = None, cid: str | None = None
) -> bool:
    """Whether this kind's conversation could actually be reopened.

    Both halves have to hold: the board must still remember an id for the kind
    (a fresh review mints a new one and forgets its predecessor), and Claude
    must still have that conversation on disk. Offering to bring back something
    that would open empty is the failure this exists to prevent, so the page
    asks this before drawing the button and the action asks it again before
    acting on one.
    """
    return conversation_age(pr, kind, cwd, home, cid) is not None


def conversation_age(
    pr: str, kind: str, cwd: Path, home: Path | None = None, cid: str | None = None
) -> float | None:
    """Seconds since this kind's conversation was last written, or None.

    The page needs the age and not merely the fact, because opening a pull
    request brings a *recent* conversation back on its own and leaves an old one
    behind a button. Both halves of that matter: work put down an hour ago is
    what the reader means to carry on with, and a pull request last touched in
    March is one they are looking at — reviving those on sight is how browsing a
    handful of pull requests would leave a Claude running behind each of them.

    The file's mtime rather than anything the board records, because Claude
    writes it on every turn and the board only learns about a session when it
    acts on one.
    """
    cid = cid or workflow.claude_id(pr, kind)
    if not cid:
        return None
    found = conversation_home(cid, cwd, home)
    if found is None:
        return None
    try:
        return max(0.0, time.time() - _conversation_path(found, cid).stat().st_mtime)
    except OSError:
        return None


def _model_flag(model: object) -> str:
    """The `--model` this session launches with, or nothing at all.

    Resolution order is the card, then the board's default, then no flag —
    which leaves the operator's own Claude configuration to choose, and is what
    every session did before this existed. A card is asked first so that
    picking a model for one prompt does not become a standing change, and the
    board default is read *here*, at launch, rather than copied onto the card
    when it was written: changing the default is meant to reach the prompts
    still waiting to start.

    The value is checked against the allow-list on the way past, because what
    comes back is interpolated into a command string that reaches `bash -lc`.
    Anything not on the list leaves the flag off rather than raising, so a
    retired alias on an old card costs the default, never the session.
    """
    chosen = settings.clean_model(model) or settings.model()
    return f" --model {chosen}" if chosen else ""


def _claude_launch(kind: str, model: object = None, brief: Path | None = None) -> str:
    """Claude as every board session starts it, before any conversation flag.

    A `brief` rides along as an appended system prompt on every launch, a resume
    included, since the flag holds for one process and not for the conversation.
    Named by its file, never inlined: the line is typed into a shell, whose
    terminal cuts a line past 1024 bytes, and a brief inlined there was cut
    mid-word, leaving an unclosed quote and no Claude.

    A `name` is what other sessions message this one by. Without it Claude
    derives one from the directory, a different one on every start, so a reply
    addressed to the name a brief hands out reached nobody.
    """
    extra = f" --append-system-prompt-file {shlex.quote(str(brief))}" if brief else ""
    name = _fixed_name(kind)
    if name:
        extra += f" --name {shlex.quote(name)}"
    # Marks everything the dev-red lead runs as dev-red work, in whichever worktree,
    # so its builds and device leases outrank every other session's on the machine
    # (scripts/lib/dev-red-priority.sh). Here rather than at its first start, since
    # an account switch relaunches it through this line too.
    env = " PATCHLY_DEV_RED=1" if kind == sessions.DEV_RED_KIND else ""
    return f"{CLAUDE_ENV_GUARD}{env} {CLAUDE_CMD}{_model_flag(model)}{extra}"


def _fixed_name(kind: str) -> str | None:
    """The name one of the board's own sessions answers to, which its brief hands out."""
    return sessions.FIXED[kind][1] if kind in sessions.FIXED else None


def _claude_command(
    pr: str,
    kind: str,
    cwd: Path,
    fresh: bool,
    home: Path | None = None,
    model: object = None,
    cid: str | None = None,
    brief: Path | None = None,
) -> tuple[str, Path]:
    """The command a session speaks Claude with, and where to run it.

    Every session gets a conversation id the board chose and remembered, so the
    keep-warm bound can reclaim the process while the conversation survives on
    disk: reopening the pull request resumes it where it stopped. `fresh` mints
    a new id, which is how a review replaces its predecessor's conversation
    rather than resuming it.

    The directory comes back with the command because it is not a free choice.
    Claude resolves `--resume` against the directory it is launched in, so a
    conversation filed under the main checkout can only be resumed from there —
    starting it in the worktree finds nothing and quietly opens an empty one
    instead. Resuming where it lives also reproduces the `/pr` run's own layout,
    which launched in the main checkout and worked in the worktree from there.
    """
    cmd = _claude_launch(kind, model, brief)
    # A caller may name one of the conversations this kind has replaced, to
    # reach it rather than the current one. Never trusted from the payload: the
    # id reaches a shell command, so the caller's is checked against the list the
    # board itself wrote before it is used.
    if cid and cid not in workflow.superseded_ids(pr, kind):
        cid = None
    cid = cid or (None if fresh else workflow.claude_id(pr, kind))
    if cid:
        found = conversation_home(cid, cwd, home)
        if found is not None:
            # A resumed conversation keeps the model it was on. The card's pick
            # and the board default are for starting one, and applying either
            # here changed the model of a conversation under the operator.
            kept = account_moves.conversation_model(_conversation_path(found, cid))
            return f"{_claude_launch(kind, kept or model, brief)} --resume {cid}", found
    # A brand new conversation, or one whose id cannot be resumed from anywhere.
    # Never the remembered id once Claude holds a conversation under it: it
    # refuses `--session-id` for an id it already knows, and the session is left
    # sitting at a shell prompt with the reader locked out of the run. A fresh
    # id opens an empty conversation, which is the same outcome the unresumable
    # id was reaching for and actually works; the old one stays recorded as
    # superseded, so it is still reachable from the card.
    if not cid or conversation_exists(cid):
        cid = str(uuid.uuid4())
        workflow.set_claude_id(pr, kind, cid)
    # The line outlives its first run. A session whose Claude exits, by a crash
    # or a stop, leaves a shell holding this line in its history, and Up and
    # Enter there replayed `--session-id` on an id Claude by then held, which it
    # refuses. Guarded, a replay resumes the conversation instead. Only the flags
    # sit in the branches, because the line is typed into a shell whose terminal
    # cuts it past 1024 bytes, and the whole launch written twice crossed that.
    path = shlex.quote(str(_conversation_path(cwd, cid)))
    return (
        f'if [ -e {path} ]; then flags="--resume {cid}"; '
        f'else flags="--session-id {cid}"; fi; {cmd} $flags',
        cwd,
    )


# How long to wait for Claude to draw its prompt before typing into it anyway.
#
# A ceiling, not a delay: `wait_until_ready` returns the moment the prompt is
# there, so an idle machine pays under two seconds. It replaced a flat 4-second
# sleep, which was measured on an idle machine and then held on a machine that
# runs parallel builds — so the budget was usually generous and ran out exactly
# when the machine was busiest. A work session came up blank that way: the whole
# `/pr` line was typed into a program that was not listening yet, Enter was
# pressed on an empty prompt, and the board reported it started.
CLAUDE_BOOT_TIMEOUT = 30.0


# Sessions whose pane was launched moments ago, by name. A freshly launched
# Claude — resumed or brand new — reprints its whole conversation into the new
# pty, so the terminal's backlog IS the complete history and serving a rendered
# transcript beside it would paint the same conversation twice. Consumed by the
# history endpoint; the TTL only covers a marker the page never collected.
FRESH_REPLAY: dict[str, float] = {}
FRESH_REPLAY_TTL = 180.0


def mark_fresh(name: str) -> None:
    FRESH_REPLAY[name] = time.time()


def consume_fresh(name: str) -> bool:
    """Whether this session's pane was just launched, said once per launch."""
    now = time.time()
    for stale in [n for n, at in FRESH_REPLAY.items() if now - at > FRESH_REPLAY_TTL]:
        del FRESH_REPLAY[stale]
    return FRESH_REPLAY.pop(name, None) is not None


# Which live session a merge is typed into, best first. The reviewing kinds lead
# because /merge can lean on what that conversation already read; `main` is the
# general session and last. A `merge` session of its own is not here: reusing one
# is what the ordinary path already does.
MERGE_HOSTS = ("converge", "review", "main")


def merge_host_kind(pr: str, wanted: str, engine: object) -> str | None:
    """The kind of live session to merge in, or None to open a merge session.

    `wanted` is the kind the board has on screen, which is the honest answer to
    "the open session" whenever there is more than one — the order below is only
    the fallback for a caller that did not say. It is checked against what is
    actually live rather than trusted, so a stale page cannot type /merge into a
    session that is not there.
    """
    live = live_kinds(pr, engine)
    if wanted in live:
        return wanted
    return next((kind for kind in MERGE_HOSTS if kind in live), None)


def live_kinds(pr: str, engine: object) -> set[str]:
    """The session kinds live for this pull request.

    Work sessions are excluded because their id is a todo id and never a pull
    request number, so one can only ever be another pull request's by accident
    of matching text.
    """
    return {s.kind for s in engine.live() if s.pr == pr and s.kind != sessions.WORK_KIND}


def worktree_holder(pr: str, kind: str, engine: object, where: Path) -> str | None:
    """The kind of a different session already standing in `where`, this pull request's tree.

    Every kind but `merge` opens in the branch's own worktree, so two kinds is
    two Claudes in one directory — each with a fixer that commits and a prologue
    that rebases and force-pushes. Measured once at three sessions writing or
    waiting in one tree inside nine hours.

    The same kind is not a collision: that is the session itself, and opening it
    attaches rather than adding a writer. Nor is one standing somewhere else,
    such as a main session opened before the branch had a worktree, which held
    the converge off a tree it was never in. A session whose directory cannot
    be read is counted, since a second writer is the worse mistake.
    """
    target = where.resolve()
    for other in sorted(live_kinds(pr, engine)):
        if other == kind:
            continue
        launched, _ = engine.launched(sessions.session_name(pr, other))
        if launched is None or launched.resolve() == target:
            return other
    return None


def refuse_busy_replace(pr: str, kind: str, engine: object, force: bool) -> None:
    """Refuse to replace this session while it is in the middle of something.

    A fresh review or converge is a replacement, not a resume, and the replacing
    is the point — a second `/check` carrying the first one's conversation
    answers about its findings rather than the current diff. So an idle session
    is still replaced silently, and re-review keeps its single press.

    What must not happen silently is the other case: a run that has been working
    for forty minutes ended by a second press of the button that started it,
    with no prompt and its conversation orphaned under an id the replacement has
    already overwritten.

    `ready_for_a_prompt` is the gate rather than `waiting_for_a_human`, because
    both of its refusals cost something here — mid-turn destroys running work,
    and a menu awaiting a choice destroys a decision somebody still has to make.
    Its failure modes point the right way for a destructive action too: an empty
    or unreadable screen, and a session still booting, all read as busy and
    refuse rather than replace.

    A session that does not exist is not a replacement at all, so the first press
    on a pull request is never refused.
    """
    if force:
        return
    name = sessions.session_name(pr, kind)
    if not engine.exists(name):
        return
    ok, why = attention.ready_for_a_prompt(engine.screen(name))
    if ok:
        return
    raise ActionError(
        f"#{pr}'s {kind} session is busy: {why}. Press again to replace it, "
        "or open it to see what it is doing.",
        409,
        retry=True,
    )


def stacked_on(pr: str, pulls: list[dict]) -> dict | None:
    """The open pull request this one is stacked on, if its base is that one's branch.

    Read off the open set rather than a trunk name: a base that is some other
    open pull request's head is stacked whatever the repository calls its trunk,
    and once that pull request merges, GitHub retargets this one onto the trunk
    and it stops answering here with nothing else to update.
    """
    mine = next((p for p in pulls if str(p.get("number")) == pr), None)
    base = (mine or {}).get("base")
    if not base:
        return None
    return next(
        (
            p
            for p in pulls
            if p.get("branch") == base
            and str(p.get("number")) != pr
            and str(p.get("state") or "OPEN") == "OPEN"
        ),
        None,
    )


def session_action(
    repo_root: Path,
    payload: dict,
    cwd: Path | None = None,
    tmux: object | None = None,
    pulls: list[dict] | None = None,
) -> ActionResult:
    """Open a pull request's Claude session, or type a command into it.

    `cwd` is the pull request's own worktree when the board knows of one, and it
    matters more than it looks: a session opened in the wrong tree would have
    `/rebase` rebase whichever branch happens to be checked out there, and
    `/check` read a diff belonging to something else. Falling back to the main
    checkout is the honest default — wrong branch, but not a *different* branch's
    work. Never `repo_root` itself, which is wherever the board was started: run
    from a feature worktree, that is exactly a different branch's work.
    """
    pr = str(payload.get("pr", "")).strip().lstrip("#")
    action = str(payload.get("action", "open")).strip()
    if not PR_RE.match(pr):
        raise ActionError("pr must be a pull request number")
    if action not in SESSION_ACTIONS:
        raise ActionError(f"action must be one of {', '.join(SESSION_ACTIONS)}")

    spec = SESSION_ACTIONS[action]
    # A stacked pull request is converged once it targets the trunk, never before.
    # Its base keeps changing under it while the pull request below is reviewed
    # and fixed, so a verdict and a gate drawn against it go stale unnoticed, a
    # fix can land in the wrong pull request, and the rebase onto the trunk after
    # the one below merges voids every cycle spent here anyway. Reopening a saved
    # converge conversation is the operator's own call and stays allowed.
    if action == "converge" and pulls:
        below = stacked_on(pr, pulls)
        if below is not None:
            raise ActionError(
                f"#{pr} is stacked on #{below.get('number')} ({below.get('branch')}). "
                "It is converged once it targets the trunk, after that one merges.",
                409,
            )
    engine = tmux if tmux is not None else backends.current()
    if not engine.available():
        raise ActionError("tmux is not installed, so the board cannot hold sessions", 409)
    # The other place a conversation for this pull request can be filed. A `/pr`
    # run launches in the main checkout and works in the worktree from there, so
    # the transcript belongs to the checkout even though the work does not.
    home = todos.main_checkout(repo_root)
    if action == "merge":
        # A session that already holds this pull request runs the merge, rather
        # than a third Claude opening beside it. /merge even falls back to "the
        # PR /check reviewed in this conversation", so the one already looking
        # at it is the right place. Safe because the session exists: `cwd` and
        # `home` only choose where a session is *created*, so reusing one types
        # into the shell it already has, and /merge tears the worktree down as
        # its final chained act, after everything needing that shell has run.
        #
        # Only `review` was considered here, which stopped matching how the
        # board is used: review runs under /converge now, so the open session is
        # a converge one and every merge opened a third session next to it.
        chosen = merge_host_kind(pr, str(payload.get("in_kind", "")).strip(), engine)
        if chosen:
            spec = {"kind": chosen, "send": spec["send"], "fresh": False}
    at_home = spec.get("home") == "repo"
    where = home if at_home or not (cwd and cwd.is_dir()) else cwd
    if action != "merge":
        # Every other action opens in the branch's own worktree, so a live
        # session of another kind there is a second writer rather than a second
        # window. `merge` is exempt above because it asks the same question and
        # answers it better: its command is a one-shot any holder can run, so it
        # redirects into that session instead of refusing. A converge or a check
        # each drive their own loop, and typing one into a session running the
        # other stacks two loops in one conversation.
        holder = worktree_holder(pr, spec["kind"], engine, where)
        if holder is not None:
            raise ActionError(
                f"#{pr}'s {holder} session is already in that worktree. Open it rather than "
                "starting a second Claude beside it, or park it first.",
                409,
            )
    if spec.get("needs_worktree") and not (cwd and cwd.is_dir()):
        raise ActionError(
            "converge needs the branch's worktree and this pull request has none — "
            "it will not create one",
            409,
        )

    # Asked about the conversation this is actually reopening, which is the
    # named one when a superseded id was given: the current id may well have no
    # transcript, and refusing on its absence would hide the older one behind it.
    wanted_cid = str(payload.get("cid") or "") or None
    if wanted_cid and wanted_cid not in workflow.superseded_ids(pr, spec["kind"]):
        raise ActionError("that conversation is not one this session replaced", 409)
    if action in REOPEN_ACTIONS and not resumable_conversation(
        pr, spec["kind"], where, home, wanted_cid
    ):
        raise ActionError("there is no saved conversation to bring back", 409)

    # `where` can move here: a conversation filed under the main checkout has to
    # be resumed from there, or Claude finds nothing and opens an empty one.
    # Asked before anything touches the session. While it is being restarted its
    # name is briefly gone, so opening it then would create a second one under
    # the same name, and anything typed would land in a Claude being replaced.
    if account_moves.is_moving(sessions.session_name(pr, spec["kind"])):
        raise ActionError(
            f"#{pr}'s session is restarting on the new account — try again shortly", 409
        )
    command, where = _claude_command(pr, spec["kind"], where, spec["fresh"], home, cid=wanted_cid)
    try:
        if spec["fresh"] or wanted_cid:
            refuse_busy_replace(pr, spec["kind"], engine, bool(payload.get("force")))
            # The recorded verdict describes the review being replaced, so it
            # goes before the new one starts — a queue still coloured by the
            # old review while a new one runs would be answering the wrong
            # question.
            if spec["fresh"]:
                workflow.clear_review(pr)
            # Bringing an earlier conversation back replaces the session too.
            # Ensuring it instead attached to whichever conversation was
            # running, so the button reopened the current one every time.
            name = engine.restart(pr, where, command, spec["kind"])
            started = True
            if wanted_cid:
                workflow.set_claude_id(pr, spec["kind"], wanted_cid)
        else:
            # Opening an idle session relaunches it on its own conversation,
            # which is what resuming in iTerm does and the only thing that
            # makes the visible screen right: Claude reprints the whole run at
            # this terminal's size. A working session, a drafted prompt or a
            # queued message is attached instead — the relaunch would eat them.
            name, started = engine.ensure(pr, where, command, spec["kind"])
        if started:
            # A just-launched pane reprints its conversation from the top, so
            # the terminal must not also be handed a rendered transcript.
            mark_fresh(name)
        if spec["send"]:
            # Claude has to have drawn its prompt before it can be typed into.
            # Keystrokes sent to a program still starting up are dropped, which
            # showed up as a command sitting in the input with its Enter lost.
            if started:
                engine.wait_until_ready(name, CLAUDE_BOOT_TIMEOUT)
            engine.send(name, spec["send"].format(pr=pr))
    except sessions.SessionError as exc:
        raise ActionError(f"the session could not be prepared: {exc}", 409) from exc

    return ActionResult(
        ok=True,
        exit_code=0,
        message=f"{action} on #{pr}",
        command=[name, spec["send"].format(pr=pr) if spec["send"] else "(attach only)"],
    )


def park_sessions(engine: object, match) -> list[str]:
    """End the live sessions `match` selects, and report what was ended.

    Parking is the opposite of removing: it closes the window, never the work.
    The board mints a conversation id for every session it opens and remembers
    it, so a killed Claude is resumed by the next open rather than started
    empty — which is what makes this safe to offer as a button rather than as
    a thing the operator does with a heavy heart.

    Nothing else is written. The card, its prompt, its pin, its verdict and its
    conversation id all belong to records this does not touch, so the only
    difference afterwards is that no process is holding memory.
    """
    names = [s.name for s in engine.live() if match(s)]
    for name in names:
        engine.kill(name)
    return names


def _refuse_long_prompt(prompt: str) -> None:
    """Refuse a prompt past the cap, saying by how much.

    The bare "too long to save" said neither what the limit was nor how far over
    the prompt sat, so the only way to find out was to delete words and press
    the button again.
    """
    if len(prompt) > todos.MAX_PROMPT:
        raise ActionError(
            f"that prompt is {len(prompt)} characters and the limit is "
            f"{todos.MAX_PROMPT}. Shorten it, or put the detail in a file and "
            "point the prompt at it."
        )


def todo_action(repo_root: Path, payload: dict) -> tuple[ActionResult, str | None]:
    """The board's saved-prompt list: add, remove, start.

    Returns the result plus the work session's name when one was started, so
    the page can open its terminal straight away. Starting spawns a fresh
    session in the main checkout running `/pr <prompt>`: /create makes its own
    worktree off the trunk, so the main checkout is the right place to stand,
    and the session is interactive so the plan approval happens in the page's
    terminal like every other session.
    """
    action = str(payload.get("action", "")).strip()
    if action == "add":
        prompt = str(payload.get("prompt", "")).strip()
        if not prompt:
            raise ActionError("the prompt is empty")
        _refuse_long_prompt(prompt)
        item = todos.add(
            prompt,
            plain=bool(payload.get("plain")),
            model=settings.clean_model(payload.get("model")),
        )
        if payload.get("start"):
            return _todo_start(repo_root, item)
        return ActionResult(True, 0, "saved", []), None
    if action == "remove":
        removed = todos.remove(str(payload.get("id", "")))
        # The id rides back so the page can offer an undo, and the message
        # names the prompt: "removed" alone gives a misclick nothing to
        # recognise, which is how one went missing without being noticed.
        if removed is None:
            # "Already gone" is the truth for a second press of Remove, and a
            # lie for a call that never named a saved prompt: it reported a
            # removal that could not have happened, which is how a caller
            # passing the wrong key stayed hidden. The trash is what tells the
            # two apart.
            if todos.was_removed(str(payload.get("id", ""))):
                return ActionResult(True, 0, "already gone", []), None
            raise ActionError("no saved prompt with that id")
        short = removed["prompt"][:48] + ("…" if len(removed["prompt"]) > 48 else "")
        return ActionResult(True, 0, f"removed “{short}”", [removed["id"]]), None
    if action == "edit":
        prompt = str(payload.get("prompt", "")).strip()
        if not prompt:
            raise ActionError("the prompt is empty")
        _refuse_long_prompt(prompt)
        item = todos.edit(
            str(payload.get("id", "")),
            prompt,
            plain=bool(payload.get("plain")),
            model=settings.clean_model(payload.get("model")),
        )
        if item is None:
            raise ActionError("no saved prompt with that id")
        # Said plainly rather than left to be discovered. The card is what a
        # start types, so editing one that has already run changes the next
        # start and reaches nothing in the conversation already holding the old
        # words — which is not what "saved" implies on its own.
        if item.get("started_at"):
            return ActionResult(True, 0, "saved — its session still has the old prompt", []), None
        return ActionResult(True, 0, "saved", []), None
    if action == "rename":
        # A title is display only: the prompt is still what gets typed into the
        # session, and clearing the title puts it back as the name. So this can
        # never lose what the user wrote, which is why it needs no confirmation.
        item = todos.rename(str(payload.get("id", "")), str(payload.get("title", "")))
        if item is None:
            raise ActionError("no saved prompt with that id")
        named = "named" if item.get("title") else "back to its prompt"
        return ActionResult(True, 0, named, []), None
    if action == "pin":
        item = todos.set_pinned(str(payload.get("id", "")), bool(payload.get("pinned")))
        if item is None:
            raise ActionError("no saved prompt with that id")
        return ActionResult(True, 0, "pinned" if item["pinned"] else "unpinned", []), None
    if action == "restore":
        item = todos.restore(str(payload.get("id", "")))
        return ActionResult(bool(item), 0, "restored" if item else "nothing to restore", []), None
    if action == "start":
        wanted = str(payload.get("id", ""))
        item = next((i for i in todos.load() if i["id"] == wanted), None)
        if item is None:
            raise ActionError("no saved prompt with that id")
        return _todo_start(repo_root, item)
    if action == "park":
        wanted = str(payload.get("id", ""))
        item = next((i for i in todos.load() if i["id"] == wanted), None)
        if item is None:
            raise ActionError("no saved prompt with that id")
        engine = backends.current()
        if not engine.available():
            raise ActionError("tmux is not installed, so the board cannot hold sessions", 409)
        ended = park_sessions(engine, lambda s: s.name == item.get("session"))
        # Kept exactly as it was, `started_at` included: that is what tells the
        # next start to resume rather than to type the prompt again, so a parked
        # card must not look like one that was never started.
        return ActionResult(True, 0, "parked" if ended else "nothing to park", []), None
    raise ActionError("action must be add, edit, remove, rename, pin, restore, start or park")


def _todo_start(repo_root: Path, item: dict) -> tuple[ActionResult, str]:
    """Start this prompt's `/pr` session, or bring an existing one back.

    Never `fresh`: the conversation id is remembered, so a work session whose
    Claude has exited resumes where it stopped rather than starting the same
    work over from an empty context. The prompt is typed only the first time
    for the same reason — a resumed conversation already has it.
    """
    engine = backends.current()
    if not engine.available():
        raise ActionError("tmux is not installed, so the board cannot hold sessions", 409)
    first_time = not item.get("started_at")
    # Whether there is really a conversation to come back to, asked before the
    # session is made. `_claude_command` falls back to a fresh id when there is
    # not, which is right — resuming a conversation the OS has cleaned away
    # would leave a dead pane — but it is silent, and "its conversation resumed"
    # was reported either way. A conversation goes missing under a remembered id
    # more easily than it looks: they are filed by the directory Claude ran in,
    # so moving the board to a different checkout strands every earlier one.
    # Anchored on the main checkout, never on whichever tree this board happens
    # to run from. A work session has no worktree of its own — unlike a pull
    # request's, which must run in its branch — so there is nothing to gain from
    # the board's own root and a great deal to lose: a session started from a
    # worktree files its transcript under that directory, and every other board
    # then looks in the right place, finds nothing, and starts an empty
    # conversation under the same id. The work survives on disk and is
    # unreachable, which to the person looking at it is indistinguishable from
    # destroyed.
    if account_moves.is_moving(sessions.session_name(item["id"], "work")):
        raise ActionError("that session is restarting on the new account — try again shortly", 409)
    home = todos.main_checkout(repo_root)
    resuming = resumable_conversation(item["id"], "work", home)
    try:
        work_command, work_home = _claude_command(
            item["id"], "work", home, fresh=False, model=item.get("model")
        )
        name, started = engine.ensure(item["id"], work_home, work_command, "work")
        if started:
            # A just-launched pane resumes its conversation and reprints it
            # from the top, so the terminal must not also be handed a rendered
            # transcript beside the replay.
            mark_fresh(name)
        # Typed whenever the conversation behind the session is empty, not only
        # the very first time. A prompt whose conversation could not be found
        # otherwise opened a blank Claude that was never told what to work on —
        # the session looked brought back and could do nothing.
        typed = True
        delivered = True
        if started and (first_time or not resuming):
            typed = engine.wait_until_ready(name, CLAUDE_BOOT_TIMEOUT)
            # A plain card's prompt goes in verbatim — it was saved with the
            # /pr switch off, for a question or a task that should not become
            # a branch. As written, line breaks and all: it goes as one paste,
            # so a newline no longer submits half of it.
            delivered = engine.send_prompt(
                name, item["prompt"], "" if item.get("plain") else "/pr "
            )
        todos.mark_started(item["id"], name)
        if started and not delivered:
            # The card still holds the prompt, so saying so is the whole remedy.
            message = "started, but the prompt did not reach Claude — paste it in from the card"
        elif started and first_time and not typed:
            # Typed anyway — a prompt a second from being drawn is worth the
            # attempt — but never reported as started when the board could not
            # confirm Claude was listening. A session that silently swallowed
            # its prompt looks identical to one working on it, which is what
            # made the empty session so puzzling to find.
            message = "started, but Claude was slow to wake — check the prompt landed"
        elif started and first_time:
            if item.get("plain"):
                message = "started — Claude has the prompt"
            else:
                message = "started — /pr is planning"
        elif started and resuming:
            message = "brought back — its conversation resumed"
        elif started:
            message = "its earlier conversation is gone — started again from the prompt"
        else:
            message = "already running — attaching"
        return ActionResult(True, 0, message, [name]), name
    except sessions.SessionError as exc:
        raise ActionError(f"the work session could not be prepared: {exc}", 409) from exc


def _brief_kept_session(engine: object, name: str, prompt: str, what: str) -> None:
    """Hand a session the board keeps alive its first prompt, or end it.

    One left standing without it is ended rather than reported and kept: a
    Claude that never came up leaves a shell, which its supervisor reads as a
    session at work and so never starts again. Ended, the next tick finds it
    absent and starts it again under the respawn backoff.
    """
    mark_fresh(name)
    engine.wait_until_ready(name, CLAUDE_BOOT_TIMEOUT)
    if not engine.send_prompt(name, prompt):
        engine.kill(name)
        raise ActionError(
            f"{what} started, but its first prompt did not reach it, so it was ended to retry",
            409,
        )


def start_dev_red_lead(repo_root: Path, prompt: str, engine: object | None = None) -> str:
    """Start the dev-red lead on a fresh conversation and hand it its brief.

    In the main checkout, like a work session, so its transcript is filed where
    every board looks and it stands in no branch's worktree. Fresh every time:
    the brief has it rebuild what it owns from the claim record and the fix
    branches, so a lead that died mid-fix is taken over by the next one rather
    than resumed into whatever killed it.
    """
    engine = engine if engine is not None else backends.current()
    if not engine.available():
        raise ActionError("no session backend is installed, so the lead cannot be held", 409)
    home = todos.main_checkout(repo_root)
    command, where = _claude_command(sessions.DEV_RED_ID, sessions.DEV_RED_KIND, home, fresh=True)
    try:
        name, started = engine.ensure(sessions.DEV_RED_ID, where, command, sessions.DEV_RED_KIND)
        if not started:
            return name
        _brief_kept_session(engine, name, prompt, "the dev-red lead")
    except sessions.SessionError as exc:
        raise ActionError(f"the dev-red lead could not be started: {exc}", 409) from exc
    return name


ASK_BRIEF = Path(__file__).resolve().parent / "prompts" / "ask.md"
COORD_BRIEF = Path(__file__).resolve().parent / "prompts" / "coordinator.md"


def _brief(kind: str) -> Path | None:
    """The file of the system prompt a session of this kind launches with, or None.

    A system prompt rather than a first message for the sessions that live for
    days, because a conversation that long is compacted, and a brief typed into
    it would be summarised away with everything else.
    """
    return {sessions.ASK_KIND: ASK_BRIEF, sessions.COORD_KIND: COORD_BRIEF}.get(kind)


def start_ask(repo_root: Path, fresh: bool = False, engine: object | None = None) -> ActionResult:
    """Open the session for asking anything, starting it when it is not running.

    One conversation for every question, resumed each time, so a question needs
    no card and no branch. `fresh` replaces it with an empty one, and the one it
    replaces stays recorded as superseded, as a fresh review's does. In the main
    checkout, so it can read the code it is asked about, and so its transcript
    is filed where every board looks.
    """
    engine = engine if engine is not None else backends.current()
    if not engine.available():
        raise ActionError("no session backend is installed, so the board cannot hold sessions", 409)
    if account_moves.is_moving(sessions.ASK_NAME):
        raise ActionError(
            "the ask session is restarting on the new account, try again shortly", 409
        )
    home = todos.main_checkout(repo_root)
    command, where = _claude_command(
        sessions.ASK_ID, sessions.ASK_KIND, home, fresh=fresh, brief=_brief(sessions.ASK_KIND)
    )
    try:
        if fresh:
            name, started = engine.restart(sessions.ASK_ID, where, command, sessions.ASK_KIND), True
        else:
            name, started = engine.ensure(sessions.ASK_ID, where, command, sessions.ASK_KIND)
    except sessions.SessionError as exc:
        raise ActionError(f"the ask session could not be started: {exc}", 409) from exc
    if started:
        mark_fresh(name)
    if fresh:
        message = "fresh chat started, /resume brings back the last one"
    elif started:
        message = "ask session started"
    else:
        message = "ask session open"
    return ActionResult(True, 0, message, [name])


def start_coordinator(
    repo_root: Path,
    prompt: str,
    fresh: bool = False,
    model: str | None = None,
    engine: object | None = None,
) -> ActionResult:
    """Open the coordinator, starting it when it is not running, with a pass to run.

    Resumed rather than fresh, unlike the dev-red lead: the operator answers its
    questions in this conversation, and a restart that dropped it would lose the
    answers. What it acts on is rebuilt from the board each pass, so resuming
    carries no stale state. `prompt` is typed only into a session this started,
    since one already running is mid-pass or resting with its own context.
    """
    engine = engine if engine is not None else backends.current()
    if not engine.available():
        raise ActionError("no session backend is installed, so the board cannot hold sessions", 409)
    if account_moves.is_moving(sessions.COORD_NAME):
        raise ActionError(
            "the coordinator is restarting on the new account, try again shortly", 409
        )
    home = todos.main_checkout(repo_root)
    command, where = _claude_command(
        sessions.COORD_ID,
        sessions.COORD_KIND,
        home,
        fresh=fresh,
        model=model,
        brief=_brief(sessions.COORD_KIND),
    )
    try:
        if fresh:
            name = engine.restart(sessions.COORD_ID, where, command, sessions.COORD_KIND)
            started = True
        else:
            name, started = engine.ensure(sessions.COORD_ID, where, command, sessions.COORD_KIND)
        if not started:
            return ActionResult(True, 0, "coordinator open", [name])
        _brief_kept_session(engine, name, prompt, "the coordinator")
    except sessions.SessionError as exc:
        raise ActionError(f"the coordinator could not be started: {exc}", 409) from exc
    message = (
        "fresh coordinator started, /resume brings back the last one"
        if fresh
        else ("coordinator started, running a pass")
    )
    return ActionResult(True, 0, message, [name])


BACKLOG_ACTIONS = ("add", "edit", "remove", "move", "run", "restore")


def backlog_session(subject: str) -> str:
    """The session a subject's backlog fires into.

    A pull request has several sessions and this names `main` alone. The others
    are each driving something of their own — a review is answering its own
    findings, a converge run is mid-cycle — and a prompt from a list written
    about the branch is not an answer to any of them. A work card has exactly
    one session, so there is nothing to choose.
    """
    subject = backlog.clean_subject(subject)
    if subject.startswith("work-"):
        return sessions.session_name(subject[len("work-") :], sessions.WORK_KIND)
    return sessions.session_name(subject[len("pr-") :], "main")


def backlog_action(payload: dict) -> ActionResult:
    """A session's queue of prompts: add, edit, remove, reorder, fire, put back."""
    action = str(payload.get("action", "")).strip()
    if action not in BACKLOG_ACTIONS:
        raise ActionError(f"action must be one of {', '.join(BACKLOG_ACTIONS)}")
    try:
        subject = backlog.clean_subject(payload.get("subject"))
    except backlog.BacklogError as exc:
        raise ActionError(str(exc)) from exc
    item_id = str(payload.get("id", ""))

    try:
        if action == "add":
            backlog.add(subject, str(payload.get("prompt", "")))
            return ActionResult(True, 0, "queued", [])
        if action == "edit":
            if backlog.edit(subject, item_id, str(payload.get("prompt", ""))) is None:
                raise ActionError("no queued prompt with that id")
            return ActionResult(True, 0, "saved", [])
        if action == "remove":
            if backlog.remove(subject, item_id) is None:
                raise ActionError("no queued prompt with that id")
            return ActionResult(True, 0, "removed", [])
        if action == "move":
            if backlog.move(subject, item_id, int(payload.get("delta") or 0)) is None:
                raise ActionError("no queued prompt with that id")
            return ActionResult(True, 0, "moved", [])
        if action == "restore":
            if backlog.restore_sent(subject, item_id) is None:
                raise ActionError("that prompt is not in the sent list")
            return ActionResult(True, 0, "back at the top", [])
    except backlog.BacklogError as exc:
        raise ActionError(str(exc)) from exc
    return _backlog_run(subject, bool(payload.get("force")))


def _backlog_run(subject: str, force: bool) -> ActionResult:
    """Type the top prompt into the session and take it off the queue.

    The order matters and is the whole safety of it: the prompt is read first,
    sent second, and only removed once the send has returned. A queue emptied
    by a send that then failed is a prompt the operator has to reconstruct from
    memory, which is the thing this store exists to prevent.
    """
    queued = backlog.load(subject)["items"]
    if not queued:
        raise ActionError("there is nothing queued to run")
    name = backlog_session(subject)
    engine = backends.current()
    if not engine.available():
        raise ActionError("tmux is not installed, so the board cannot reach the session", 409)
    if not any(s.name == name for s in engine.live()):
        # Never started as a side effect. Opening a session is a bigger action
        # than this button offers, and one started here would be handed the
        # prompt before anybody had seen what it opened into.
        raise ActionError("that session is not open — open it first, then run this", 409)
    # Not overridable: a prompt typed while the Claude behind it is being
    # replaced is lost whatever the operator meant, and then taken off the queue.
    if account_moves.is_moving(name):
        raise ActionError("that session is restarting on the new account — try again shortly", 409)
    if not force:
        ok, why = attention.ready_for_a_prompt(engine.screen(name))
        if not ok:
            raise ActionError(f"the session is busy: {why}", 409)
    item = queued[0]
    # As one paste, for the reason `send_prompt` gives. Left on the queue when it
    # did not land, since the queue is the only copy the operator has.
    if not engine.send_prompt(name, item["prompt"]):
        raise ActionError("the prompt did not reach the session, so it stays queued", 409)
    backlog.pop_top(subject)
    return ActionResult(True, 0, "sent to the session", [name])


def settings_action(payload: dict, pool: object = None) -> ActionResult:
    """Change a board-wide preference: the session model, or the build lanes.

    A model takes effect on the next session the board starts, never on one
    already running — a model is chosen when Claude is launched, so a live pane
    keeps the one it was started with until it is restarted.

    A lane count takes effect at once, and downwards that means ending builds:
    the operator lowering it is asking for the machine back now, so the lanes
    above the new cap are taken and whatever was building in them is stopped,
    newest first. Nothing touches the lanes reserved for interactive builds.
    """
    if "lanes" in payload:
        return _lanes_action(payload, pool)
    if "model" not in payload:
        raise ActionError("nothing to set")
    wanted = payload.get("model")
    # Empty is the real "no preference" answer, so only a value that was meant
    # to name a model and does not is an error. Silently storing it as "no
    # preference" would read as the board accepting a model it will not launch.
    if wanted and not settings.clean_model(wanted):
        raise ActionError(f"{wanted!r} is not a model the board can launch")
    chosen = settings.set_model(wanted)
    label = settings.MODEL_LABELS.get(chosen, "your Claude default")
    return ActionResult(True, 0, f"new sessions will run on {label}", [])


def _lanes_action(payload: dict, pool: object) -> ActionResult:
    if pool is None or not getattr(pool, "total", 0):
        raise ActionError("this board has no build-lane pool to resize", 409)
    wanted = settings.clean_lanes(payload.get("lanes"), pool.total)
    if wanted is None:
        raise ActionError(f"lanes must be a number between {lanes.MIN_LANES} and {pool.total}")
    # Which builds to end, named by lane. Only a lane the plan would actually
    # take can be named: a number from the page is checked against what is in
    # the way rather than trusted, so this can never become a way to kill an
    # arbitrary build by asking the board to.
    asked = {int(n) for n in (payload.get("stop") or []) if str(n).strip().lstrip("-").isdigit()}
    in_the_way = {h["lane"] for h in lanes.plan(Path(pool.dir), wanted, pool.total)["evict"]}
    stop = sorted(asked & in_the_way)
    refused = sorted(asked - in_the_way)

    settings.set_lane_total(wanted, pool.total)
    report = lanes.apply(Path(pool.dir), wanted, pool.total, stop_lanes=stop)
    killed, waiting, unstopped = report["killed"], report["waiting"], report["unstopped"]
    said = f"{wanted} of {pool.total} lanes, {report['agents']} for agents"

    def where(builds: list[dict]) -> str:
        return ", ".join(sorted({h["worktree"].rsplit("/", 1)[-1] or "?" for h in builds}))

    if killed:
        plural = "" if len(killed) == 1 else "s"
        said += f" — stopped {len(killed)} build{plural} in {where(killed)}"
    if unstopped:
        one = len(unstopped) == 1
        said += (
            f", but could not stop {len(unstopped)} build{'' if one else 's'} in "
            f"{where(unstopped)}, so {'its lane is' if one else 'each lane is'} taken once "
            f"{'it finishes' if one else 'its build finishes'}"
        )
    if waiting:
        said += (
            f", and {len(waiting)} lane{'' if len(waiting) == 1 else 's'} "
            "will be taken once the build in it finishes"
        )
    if refused:
        said += f" (lane {', '.join(str(n) for n in refused)} had nothing to stop)"
    return ActionResult(True, 0, said, [])


def account_action(provider, payload: dict) -> ActionResult:
    """Switch the Claude account every session uses, or check every account's limits.

    The switch swaps the login a newly started Claude reads, and nothing more: a
    Claude already running keeps the token it holds, for hours. So every session
    live at the moment of the switch is recorded as owed a move, and the
    workflow poll restarts each one on its own conversation once it is at rest
    (`account_moves`). Only a name the account tool itself just listed, and has
    a login for, is passed on.
    """
    op = payload.get("op")
    if op == "refresh":
        started = provider.refresh()
        return ActionResult(
            True,
            0,
            "checking every account's limits" if started else "a limits check is already running",
            [],
        )
    if op != "use":
        raise ActionError("unknown account action")
    name = str(payload.get("name") or "").strip()
    try:
        known = {a.get("name"): a for a in provider.read()["accounts"]}
    except RuntimeError as exc:
        raise ActionError(f"the account tool did not answer: {exc}", 409) from exc
    account = known.get(name)
    if account is None:
        raise ActionError(f"{name!r} is not an account the board knows")
    if not account.get("logged_in"):
        raise ActionError(
            f"{name} is not logged in yet, run claude-account {name} in a terminal first", 409
        )
    if account.get("active"):
        return ActionResult(True, 0, f"{name} is already the active account", [])
    try:
        provider.use(name)
    except (RuntimeError, ValueError) as exc:
        raise ActionError(str(exc), 409) from exc
    # Read after the switch rather than before, so a session opened while the
    # tool was renewing a login is owed a move too.
    try:
        live = [s.name for s in backends.current().live()]
    except (sessions.SessionError, subprocess.SubprocessError, OSError):
        return ActionResult(
            True,
            0,
            f"switched to {name}. New sessions start on it, but the running ones could not be "
            "listed, so they stay on the previous account until they are restarted",
            [],
        )
    account_moves.begin(name, live)
    if not live:
        return ActionResult(True, 0, f"switched to {name}", [])
    count = "session" if len(live) == 1 else "sessions"
    return ActionResult(
        True,
        0,
        f"switched to {name}. New sessions start on it now, and the {len(live)} running "
        f"{count} move over one by one as each finishes what it is doing",
        [],
    )


def move_command(
    sess: sessions.Session, launched_in: Path, repo_root: Path, model: str | None
) -> tuple[str, Path] | None:
    """How to restart a live session on its own conversation, or None if it has none.

    Never `_claude_command`, whose answer to a conversation it cannot find is a
    fresh, empty one under the same id. That is right for opening a session and
    the worst possible outcome for moving one: the session would come back on
    the new account with nothing in it.
    """
    found = _move_conversation(sess, launched_in, repo_root)
    if found is None:
        return None
    cid, where = found
    launch = _claude_launch(sess.kind, model, _brief(sess.kind))
    return f"{launch} --resume {cid}", where


def conversation_file(sess: sessions.Session, launched_in: Path, repo_root: Path) -> Path | None:
    """The transcript of the conversation a move would resume, or None."""
    found = _move_conversation(sess, launched_in, repo_root)
    return None if found is None else _conversation_path(found[1], found[0])


def _move_conversation(
    sess: sessions.Session, launched_in: Path, repo_root: Path
) -> tuple[str, Path] | None:
    """The conversation id a session speaks under, and where Claude filed it."""
    cid = workflow.claude_id(sess.pr, sess.kind)
    if not cid:
        return None
    where = conversation_home(cid, launched_in, todos.main_checkout(repo_root))
    return None if where is None else (cid, where)


def move_session(
    engine, sess: sessions.Session, repo_root: Path, launched_in: Path, claude_command: str
) -> None:
    """Restart a session's Claude on its conversation, so it reads the active login.

    The model is the one the conversation last answered with, read from its
    transcript. The command line is only the fallback: it records the model at
    launch, so a session switched with `/model` since came back on the old one.
    """
    transcript = conversation_file(sess, launched_in, repo_root)
    model = (transcript and account_moves.conversation_model(transcript)) or account_moves.model_of(
        claude_command
    )
    command = move_command(sess, launched_in, repo_root, model)
    if command is None:
        raise ActionError("it has no saved conversation to resume", 409)
    line, where = command
    # Checked here rather than left to the relaunch, which kills the session
    # before it creates the new one: a worktree removed under a live session
    # would otherwise cost the session and bring nothing back.
    if not where.is_dir():
        raise ActionError(f"the folder it ran in, {where}, is gone", 409)
    engine.relaunch(sess.name, where, line)
    # The relaunched Claude reprints its conversation into the new pane, so the
    # next attach must not also be handed a rendered transcript beside it.
    mark_fresh(sess.name)


ATTACH_SCRIPT = Path(__file__).resolve().parent / "attach-session.sh"


def attach_terminal(name: str) -> None:
    """Open a real terminal window on a session.

    Deliberately the operator's own terminal rather than something rendered in
    the page: a terminal is the one thing a browser is worst at and a terminal
    emulator is best at, so the session gets full keyboard handling, scrollback
    and copy-paste from the first version.

    The window is opened on a wrapper script rather than on `tmux attach`
    itself. A GUI-launched application runs its command with a minimal PATH that
    does not include Homebrew, so naming `tmux` produced "command not found",
    the command exited, and the terminal closed the window it had just opened —
    a red flash and nothing else. tmux's real path is resolved here, where the
    PATH is a real one, and handed over.
    """
    tmux_bin = shutil.which("tmux") or ""
    argv = f"/bin/bash {ATTACH_SCRIPT} {name} {tmux_bin}".strip()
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


def start_gate(payload: dict, cwd: Path | None = None) -> ActionResult:
    """Start `just gate` for a pull request, detached, with a status record.

    The gate is the expensive half of the workflow and the whole point is that
    the operator chooses when to pay it, so this only ever runs when the
    button is pressed. It runs in the pull request's own worktree for the same
    reason the sessions do: a gate in the wrong tree attests the wrong branch.
    """
    pr = str(payload.get("pr", "")).strip().lstrip("#")
    sha = str(payload.get("sha", "")).strip()
    if not PR_RE.match(pr):
        raise ActionError("pr must be a pull request number")
    where = cwd if cwd and cwd.is_dir() else None
    if where is None:
        raise ActionError(
            "this pull request has no local worktree, so there is nowhere to run its gate", 409
        )

    record = workflow._load(pr)  # noqa: SLF001 - same package, shared store
    gate = record.get("gate") or {}
    if gate and workflow._gate_state(gate) == "running":  # noqa: SLF001
        raise ActionError("a gate is already running for this pull request", 409)

    workflow.directory().mkdir(parents=True, exist_ok=True)
    log = workflow.directory() / f"gate-{pr}.log"
    exit_file = workflow.directory() / f"gate-{pr}.exit"
    with contextlib.suppress(OSError):
        exit_file.unlink()

    # The exit file is written as the wrapper's last act, so "file exists" is
    # exactly "the run finished", with the code saying how. The paths go in as
    # arguments, since a quote or `$(` in a worktree path would run as shell.
    script = 'cd "$1" && just gate; echo $? > "$2"'
    try:
        with log.open("wb") as sink:
            proc = subprocess.Popen(  # noqa: S603 - fixed script, paths passed as arguments
                ["/bin/bash", "-lc", script, "gate", str(where), str(exit_file)],
                stdin=subprocess.DEVNULL,
                stdout=sink,
                stderr=subprocess.STDOUT,
                start_new_session=True,
            )
    except OSError as exc:
        raise ActionError(f"the gate could not be started: {exc}", 409) from exc

    _detach(proc)
    workflow.record_gate(pr, proc.pid, sha, str(log), str(exit_file))
    return ActionResult(
        ok=True,
        exit_code=0,
        message=f"gate started for #{pr} — the queue shows it while it runs",
        command=["just", "gate", str(where)],
    )


def _recorded_owner(run_dir: Path, platform: str) -> int | None:
    """The pid a run recorded for itself, or None when no run file is readable."""
    try:
        text = (run_dir / f"run-{platform}").read_text("utf-8", errors="replace")
        return int(text.split("\n", 1)[0].strip())
    except (OSError, ValueError):
        return None


def _end_previous_run(run_dir: Path, platform: str) -> None:
    """Stop whatever still holds this device before a new run takes it.

    A run outlives its own build: the log stream stays attached until the app is
    closed. It writes the same per-platform status file and log as its
    replacement, so left running it sees the incoming install terminate the old
    app, calls that the end of *its* run, and stamps a terminal phase over the
    run that has just started. The new build then reads as finished while it is
    still going.
    """
    owner = _recorded_owner(run_dir, platform)
    if owner is None:
        return
    try:
        group = os.getpgid(owner)
    except OSError:
        return
    with contextlib.suppress(OSError):
        os.killpg(group, signal.SIGTERM)
    # Wait for it to actually go, so the two never write the same file at once.
    for _ in range(20):
        try:
            os.killpg(group, 0)
        except OSError:
            return
        time.sleep(0.1)


def stop_run(run_dir: Path, platforms: tuple, payload: dict) -> ActionResult:
    """Stop a run: its build, its install, and its log stream.

    The runner is started in its own session, so signalling the group reaches
    every child it spawned — the compiler and the attached log alike. Killing
    only the script would leave a build running with nothing watching it.

    The pid is never taken from the request. It is read from the run this board
    itself recorded, so the endpoint can only ever stop a run it knows about.
    """
    # A lane, under the name the wire has always used. An older page sends `ios`
    # and means the phone, which is the lane it had before there was a second.
    lane = resolve_lane(str(payload.get("platform", "")).strip())
    if lane not in platforms:
        raise ActionError(f"platform must be one of {', '.join(platforms)}")

    status = run_dir / f"run-{lane}"
    owner = _recorded_owner(run_dir, lane)
    if owner is None:
        raise ActionError("there is no run recorded for that device", 409)

    try:
        os.killpg(os.getpgid(owner), signal.SIGTERM)
    except ProcessLookupError as exc:
        raise ActionError("that run has already finished", 409) from exc
    except PermissionError as exc:
        raise ActionError("that run belongs to another user", 409) from exc
    except OSError as exc:
        raise ActionError(f"the run could not be stopped: {exc}", 409) from exc

    # Record the outcome here rather than leaving it to the runner's signal
    # handler. Bash defers a trap until the current child returns, and the same
    # signal killed that child, so the handler is not dependable — and a stopped
    # run that still reads "running" is worse than no Stop button.
    try:
        lines = status.read_text("utf-8", errors="replace").split("\n")
        while len(lines) < 10:
            lines.append("")
        lines[8], lines[9] = "stopped", "stopped from the board"
        status.write_text("\n".join(lines[:10]) + "\n", encoding="utf-8")
    except OSError:
        # The signal landed, which is the part that matters. A status file that
        # could not be rewritten is reported by the next poll as an abandoned
        # run, which is not wrong.
        pass

    return ActionResult(ok=True, exit_code=0, message=f"stopped the {lane} run", command=[])


def reprioritize_capability(
    control: Path | None, pool_arg: str | None = None, *, needs_pool_arg: bool = False
) -> str | None:
    """None when this control script can reorder the queue, else why it cannot.

    Detected by reading the resolved script rather than assumed from the config,
    so a checkout that predates the subcommand hides the control and refuses the
    call rather than shelling a command that does not exist. One helper answers
    for both, so what the page offers and what the endpoint accepts cannot drift.
    """
    if control is None:
        return "no control script is configured for this pool"
    if not control.is_file():
        return f"the control script {control} does not exist"
    try:
        text = control.read_text("utf-8", errors="replace")
    except OSError as exc:
        return f"the control script could not be read: {exc}"
    if "reprioritize" not in text:
        return (
            "this control script has no `reprioritize` subcommand, "
            "so queue order cannot be changed from here"
        )
    # A machine with one pool needs no selector: the script's own default is the
    # pool. With more than one, a rewrite that cannot name its queue would land
    # in whichever pool the script defaults to, which is the wrong one by
    # definition, so the control is withheld rather than aimed at a guess.
    if needs_pool_arg:
        if not pool_arg:
            return (
                "this pool is not the control script's default and the board has not "
                "been told how to name it (`control_pool`)"
            )
        if "--pool" not in text:
            return (
                "this control script takes no `--pool` argument, so it has no way to "
                "reorder a queue other than its default one"
            )
    return None


def reprioritize(
    control: Path | None, repo_root: Path, payload: dict, pool_arg: str | None = None
) -> ActionResult:
    """Move one queued build up or down the queue.

    `arrival` is a compare-and-swap, not a convenience: pids are recycled, so a
    board acting on a queue it read two seconds ago could otherwise reorder a
    waiter that no longer exists.
    """
    # Input first, capability second: a malformed request is rejected on its own
    # terms whether or not the machine could have carried it out.
    pid = str(payload.get("pid", "")).strip()
    arrival = str(payload.get("arrival", "")).strip()
    priority = str(payload.get("priority", "")).strip()

    if not PID_RE.match(pid):
        raise ActionError("pid must be a process id (up to seven digits)")
    if not ARRIVAL_RE.match(arrival):
        raise ActionError("arrival must be the waiter's arrival time, as a whole number of seconds")
    if priority not in PRIORITIES:
        raise ActionError(f"priority must be one of {', '.join(PRIORITIES)}")

    refused = reprioritize_capability(control, pool_arg, needs_pool_arg=pool_arg is not None)
    if refused is not None:
        raise ActionError(refused, 409)

    argv = [str(control), "reprioritize"]
    # The pool comes from the board's own config, never from the request, so a
    # caller cannot aim a rewrite at a queue the operator never configured.
    if pool_arg:
        if not POOL_ARG_RE.match(pool_arg):
            raise ActionError("the configured control_pool is not a plain name", 500)
        argv += ["--pool", pool_arg]
    argv += ["--pid", pid, "--arrival", arrival, "--priority", priority]
    try:
        proc = subprocess.run(
            argv,
            cwd=str(repo_root),
            capture_output=True,
            text=True,
            timeout=TIMEOUT_SECONDS,
            check=False,
            shell=False,
        )
    except FileNotFoundError as exc:
        raise ActionError(f"the control script could not be run: {exc}", 409) from exc
    except subprocess.TimeoutExpired as exc:
        raise ActionError(
            f"the control script did not finish within {TIMEOUT_SECONDS:g}s", 504
        ) from exc

    output = (proc.stderr or proc.stdout or "").strip()
    message = output.splitlines()[-1] if output else f"exit {proc.returncode}"
    return ActionResult(
        ok=proc.returncode == 0,
        exit_code=proc.returncode,
        message=message,
        command=argv,
    )
