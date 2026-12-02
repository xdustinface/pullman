"""Device runs: the devices a run can target, and starting and stopping one."""

from __future__ import annotations

import contextlib
import json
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
from config import DEVICE_ID_RE, AppRunConfig, AppRunLane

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
    later. The runner resolves the hardware serial back to the live one.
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


# What a git ref may be built from. A ref outside it is refused here with
# something to read, rather than dying inside a detached build.
REF_RE = re.compile(r"^[A-Za-z0-9._/-]{1,120}$")


# The device states a lane can report. A device in no other state is unknown,
# which the page never calls away.
DEVICE_STATES = ("available", "unavailable", "unknown")
# How long the runner may take to list its devices. The page asks again every
# few seconds while the runner is open, so a slow answer is a broken one.
RUNNER_DEVICES_TIMEOUT = 10.0


def devicectl_available(listing: str, name: str) -> bool:
    """Whether `devicectl list devices` shows the device called `name` ready for a run.

    The row whose name is this device, not marked unavailable. A usable device
    reads "available (paired)" or "connected", so neither of those can be the
    test. The name is matched as a whole column, so a name with spaces in it
    works and a name that only starts another device's does not.
    """
    for line in listing.splitlines():
        if not line.startswith(name):
            continue
        rest = line[len(name) :]
        if rest[:2] == "  " or rest.startswith("\t"):
            return "unavailable" not in rest.split()
    return False


def adb_binary() -> str:
    # The bare name when no SDK has one, so the failure names what is missing.
    return platforms.android_tool("platform-tools/adb") or "adb"


def _device(device_id: str, name: str, platform: str, state: str, virtual: bool) -> dict:
    """One device in the shape every source answers in: the runner's own contract."""
    return {"id": device_id, "name": name, "platform": platform, "state": state, "virtual": virtual}


def adb_devices(lane: AppRunLane) -> list[dict]:
    """The operator's own AVDs and the phones adb has attached, for an adb lane.

    Both halves are read live, so the picker cannot offer a device that is not
    there. An AVD named with one of the lane's `hide_avd_prefixes` is left out:
    those belong to an agent pool, headless and reclaimable, and a run exists
    to be looked at. A pool that pins `ANDROID_AVD_HOME` at its own directory
    is excluded by reading the default home instead.
    """
    found: list[dict] = []
    emulator = platforms.android_tool("emulator/emulator") or "emulator"
    try:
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
            if name.startswith(lane.hide_avd_prefixes) or not DEVICE_ID_RE.match(f"avd-{name}"):
                continue
            found.append(
                _device(f"avd-{name}", f"{name} · emulator", lane.platform, "available", True)
            )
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
            and DEVICE_ID_RE.match(phone_id(row["serial"]))
        ]
        seen = set()
        for phone in one_row_per_phone(attached):
            pick = phone_id(phone["serial"])
            if pick in seen:
                continue
            seen.add(pick)
            model = phone["tags"].get("model", "")
            name = f"{model or 'phone'} ({pick[:24]})"
            found.append(_device(pick, name, lane.platform, "available", False))
    except (OSError, subprocess.TimeoutExpired):
        pass
    return found


def listed_devices(lane: AppRunLane) -> list[dict]:
    """The devices the config names for `lane`, each with its state.

    A device naming a `devicectl` entry is asked about on every read, since it
    is the one kind that can be away, and a run started against an absent one
    fails only after its build. It reads unknown when `devicectl` cannot answer.
    """
    listing = None
    if any(device.devicectl for device in lane.devices):
        try:
            proc = subprocess.run(
                ["xcrun", "devicectl", "list", "devices"],
                capture_output=True,
                text=True,
                timeout=10,
                check=False,
            )
            listing = proc.stdout if proc.returncode == 0 else None
        except (OSError, subprocess.TimeoutExpired):
            listing = None
    found = []
    for device in lane.devices:
        state = "available"
        if device.devicectl:
            state = (
                "unknown"
                if listing is None
                else "available"
                if devicectl_available(listing, device.devicectl)
                else "unavailable"
            )
        found.append(_device(device.id, device.name, lane.platform, state, device.virtual))
    return found


def parse_runner_devices(text: str) -> list[dict]:
    """The devices a runner's `devices --json` printed, or ValueError naming the fault.

    The answer is a JSON array of objects. Each needs an `id` of 1 to 64
    letters, digits or `. _ : -`, and may carry `name` (default the id),
    `platform`, `state` (available, unavailable or unknown, default unknown),
    `virtual` (true for an emulator or simulator) and `lane`, the lane it
    belongs to when several lanes share its platform.
    """
    try:
        payload = json.loads(text)
    except ValueError as exc:
        raise ValueError(f"the runner's device list is not JSON: {exc}") from exc
    if not isinstance(payload, list):
        raise ValueError("the runner's device list is not a JSON array")
    devices = []
    for i, entry in enumerate(payload):
        where = f"device #{i + 1}"
        if not isinstance(entry, dict):
            raise ValueError(f"{where} is not an object")
        device_id = entry.get("id")
        if not isinstance(device_id, str) or not DEVICE_ID_RE.match(device_id):
            raise ValueError(f"{where} has no usable id")
        for key in ("name", "platform", "lane", "state"):
            if key in entry and not isinstance(entry[key], str):
                raise ValueError(f"{where} {key} is not a string")
        if not isinstance(entry.get("virtual", False), bool):
            raise ValueError(f"{where} virtual is not true or false")
        state = entry.get("state", "unknown")
        devices.append(
            {
                "id": device_id,
                "name": entry.get("name") or device_id,
                "platform": entry.get("platform", ""),
                "state": state if state in DEVICE_STATES else "unknown",
                "virtual": entry.get("virtual", False),
                "lane": entry.get("lane"),
            }
        )
    return devices


def runner_env(cfg: AppRunConfig, runner: Path, lane: str | None = None) -> dict[str, str]:
    """What the runner is told about where it runs, on top of the board's own env.

    `PULLMAN_RUN_DIR` is where it records each lane's status, history and log,
    and `PULLMAN_RUN_LANE` the lane a run is for, since two lanes can share a
    platform. The runner is started from a copy outside the repo, so
    `PULLMAN_RUN_HOME` is the directory it really lives in. Its stdout is the
    run's log, so `PULLMAN_RUN_LOG_ATTACHED` tells it not to tee into that file.
    The `PATCHLY_APP_RUN_*` names are the same two values, for a runner that
    still reads the names it was written against.
    """
    env = {
        "PULLMAN_RUN_DIR": str(cfg.dir),
        "PULLMAN_RUN_HOME": str(runner.parent),
        "PULLMAN_RUN_LOG_ATTACHED": "1",
        "PATCHLY_APP_RUN_HOME": str(runner.parent),
        "PATCHLY_APP_RUN_LOG_ATTACHED": "1",
    }
    if lane is not None:
        env["PULLMAN_RUN_LANE"] = lane
    return env


def runner_devices(cfg: AppRunConfig, runner: Path, repo_root: Path) -> list[dict]:
    """Ask the runner for its devices, raising ValueError with what went wrong."""
    try:
        proc = subprocess.run(  # noqa: S603 - the configured runner, fixed arguments
            ["/bin/bash", str(runner), "devices", "--json"],
            cwd=str(repo_root),
            capture_output=True,
            text=True,
            timeout=RUNNER_DEVICES_TIMEOUT,
            env={**os.environ, **runner_env(cfg, runner)},
            check=False,
        )
    except subprocess.TimeoutExpired as exc:
        raise ValueError(
            f"the runner took longer than {RUNNER_DEVICES_TIMEOUT:g}s to list its devices"
        ) from exc
    except OSError as exc:
        raise ValueError(f"the runner could not be started: {exc}") from exc
    if proc.returncode != 0:
        said = (proc.stderr or proc.stdout or "").strip().splitlines()
        raise ValueError(
            f"the runner's devices --json exited {proc.returncode}"
            + (f": {said[-1]}" if said else "")
        )
    return parse_runner_devices(proc.stdout)


def list_devices(cfg: AppRunConfig, repo_root: Path) -> dict:
    """What each configured lane can run on, and why a lane's list could not be read.

    Keyed by lane, so each picker offers only what its own lane can run: a lane
    that could be pointed at another's device would write its status into the
    other's file. Only the sources a lane names are asked, so a board with no
    adb lane never runs adb. The runner is asked once for every lane reading
    from it. One of its devices goes to the lane it names, or else to every
    runner lane sharing its platform.
    """
    devices: dict[str, list[dict]] = {}
    errors: dict[str, str] = {}
    from_runner: list[dict] | None = None
    runner_error = None
    if cfg.runner is not None and any(lane.source == "runner" for lane in cfg.lanes):
        try:
            from_runner = runner_devices(cfg, cfg.runner, repo_root)
        except ValueError as exc:
            runner_error = str(exc)
    for lane in cfg.lanes:
        found = listed_devices(lane)
        if lane.source == "adb":
            found += adb_devices(lane)
        elif lane.source == "runner":
            if runner_error:
                errors[lane.id] = runner_error
            for device in from_runner or ():
                named = device["lane"]
                if named == lane.id or (named is None and device["platform"] == lane.platform):
                    shown = {k: v for k, v in device.items() if k != "lane"}
                    found.append({**shown, "platform": lane.platform})
        # A device listed twice is the first one: the config's own over a tool's.
        unique: dict[str, dict] = {}
        for device in found:
            unique.setdefault(device["id"], device)
        devices[lane.id] = list(unique.values())
    return {"devices": devices, "errors": errors}


def start_run(cfg: AppRunConfig, repo_root: Path, payload: dict) -> ActionResult:
    """Build a pull request, or a bare ref, and put it on the user's own device.

    Unlike a queue rewrite (`actions.queue`) this cannot be awaited: a build runs for
    minutes, so the child is detached and the caller is told it started, not
    how it went. Progress is reported the same way it is for a run started from
    the command line — through the run-status files the board already reads —
    so there is one answer to "how is it going", not two.
    """
    # The board names a lane; the script is told a platform. `platform` on the
    # wire keeps its name because that is what the page has always sent.
    lane_id = str(payload.get("platform", "")).strip()
    pr = str(payload.get("pr", "")).strip()
    ref = str(payload.get("ref", "")).strip()

    lane = cfg.lane(lane_id)
    if lane is None:
        raise ActionError(f"platform must be one of {', '.join(cfg.lane_ids)}")
    platform = lane.platform
    # A run names a pull request or a ref, never both: a runner takes one or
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
    if device and not DEVICE_ID_RE.match(device):
        raise ActionError("a device id is 1 to 64 letters, digits or . _ : -")
    # A lane whose devices are all named in the config takes only those. A
    # runner may pick its lane from the device it is handed, so a device of the
    # simulator lane started under the phone lane would write its status into
    # the other lane's files. A lane read live is checked for shape alone,
    # since its list can change between the pick and the click.
    listed = [d.id for d in lane.devices]
    if device and lane.source is None and device not in listed:
        raise ActionError(
            f"the {lane.id} lane runs on {', '.join(listed) or 'no device'}, not {device}"
        )
    runner = cfg.runner
    if runner is None:
        raise ActionError("no runner script is configured", 409)
    if not runner.is_file():
        raise ActionError(f"the runner script {runner} does not exist", 409)

    # Run a snapshot, not the script in the tree. Bash reads a script
    # incrementally as it executes, so editing the file while a run is in flight
    # shifts it underneath and the running instance dies on a syntax error it
    # never had. Copying costs nothing and makes that impossible.
    try:
        snapshot = Path(tempfile.mkdtemp(prefix="pullman-run-")) / runner.name
        shutil.copy2(runner, snapshot)
    except OSError as exc:
        raise ActionError(f"the runner could not be staged: {exc}", 409) from exc

    run_dir = cfg.dir
    _end_previous_run(run_dir, lane.id)

    argv = [str(snapshot), "--platform", platform, *(["--pr", pr] if pr else ["--ref", ref])]
    if device:
        argv += ["--device", device]
    # The snapshot is not beside its `lib/` and is not inside the repo, so the
    # runner is told where its real home is. Without this it cannot source its
    # status helpers, and the run dies before it can name — let alone write —
    # the log that would have said so.
    env = {**os.environ, **runner_env(cfg, runner, lane.id)}

    # Anything the runner says before it redirects its own output belongs in the
    # run log too. Sending it to DEVNULL instead is what turned a broken start
    # into a button that reported success and did nothing.
    # Named for the lane, like every other file a run writes and the one the
    # board reads back. The runner is told this is its log and so never tees
    # into the lane's own; named for the platform, both iOS lanes poured their
    # output into one shared file nobody displays while the lane log sat empty.
    log_path = run_dir / f"run-{lane.id}.log"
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
