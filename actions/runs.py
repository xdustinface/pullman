"""Device runs: the devices a run can target, and starting and stopping one."""

from __future__ import annotations

import contextlib
import os
import re
import shutil
import signal
import subprocess
import tempfile
import time
from pathlib import Path

import platforms
from actions.common import ActionError, ActionResult, _detach, pr_number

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


# What a git ref may be built from. Deliberately the same set `app-run.sh`
# already refuses anything outside, so a ref the runner would reject is refused
# here with something to read rather than dying inside a detached build.
REF_RE = re.compile(r"^[A-Za-z0-9._/-]{1,120}$")


# iOS runs target the phone or one of the pinned simulator profiles; Android
# targets an adb serial, whose alphabet includes a wireless serial's dots,
# colons and dashes.
# Which targets belong to which lane, and what `start_run` validates a pick
# against, so every target `list_devices` offers must appear here. The split is
# the whole point: a lane that could start a run on the other's device would put
# its status in the other's file and the two would overwrite each other again.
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
    # The bare name when no SDK has one, so the failure names what is missing.
    return platforms.android_tool("platform-tools/adb") or "adb"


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
        proc = subprocess.run(
            ["xcrun", "devicectl", "list", "devices"],
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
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
    emulator = platforms.android_tool("emulator/emulator") or "emulator"
    try:
        # Without the pool's `ANDROID_AVD_HOME`, which the board may have
        # inherited from whatever started it. Leaving it set would list the
        # agent fleet as though it were the operator's own devices.
        env = {k: v for k, v in os.environ.items() if k != "ANDROID_AVD_HOME"}
        proc = subprocess.run(  # noqa: S603 - fixed argv
            [emulator, "-list-avds"],
            capture_output=True,
            text=True,
            timeout=10,
            env=env,
            check=False,
        )
        for name in proc.stdout.split():
            if name.startswith(("patchly-pool", "patchly-ci")):
                continue
            android.append({"id": f"avd-{name}", "label": f"{name} · emulator"})
    except (OSError, subprocess.TimeoutExpired):
        pass
    try:
        proc = subprocess.run(  # noqa: S603 - fixed argv
            [adb_binary(), "devices", "-l"], capture_output=True, text=True, timeout=10, check=False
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


def start_run(runner: Path | None, repo_root: Path, run_dir: Path, payload: dict) -> ActionResult:
    """Build a pull request, or a bare ref, and put it on the user's own device.

    Unlike a queue rewrite (`actions.queue`) this cannot be awaited: a build runs for
    minutes, so the child is detached and the caller is told it started, not
    how it went. Progress is reported the same way it is for a run started from
    the command line — through the run-status files the board already reads —
    so there is one answer to "how is it going", not two.
    """
    # The board names a lane; the script is told a platform. `platform` on the
    # wire keeps its name because that is what the page has always sent.
    lane = str(payload.get("platform", "")).strip()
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
    if pr:
        pr = pr_number(pr)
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
    # A lane, under the name the wire has always used.
    lane = str(payload.get("platform", "")).strip()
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
