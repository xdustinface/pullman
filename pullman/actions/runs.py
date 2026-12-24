"""Device runs: the devices a run can target, and starting and stopping one."""

from __future__ import annotations

import contextlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

from .. import platforms
from ..config import DEVICE_ID_RE, AppRunConfig, AppRunLane
from .common import (
    ActionError,
    ActionResult,
    _detach,
    live_runs,
    pr_number,
    record_run_stopped,
    stop_group,
)

# A ready row in `adb devices -l`. The serial can contain a space, as in
# `adb-<serial>-<suffix> (2)._adb-tls-connect._tcp`, so it is matched up to the state.
_ADB_READY_ROW = re.compile(r"^(?P<serial>\S.*?)\s+device(?:\s+(?P<tags>.*))?$")


# A wireless debugging serial, holding the phone's own hardware serial.
_ADB_MDNS_SERIAL = re.compile(r"^adb-(?P<hw>[A-Za-z0-9]+)-\S+?( \(\d+\))?\._adb-tls-connect\._tcp$")


def ready_devices(listing: str) -> list[dict]:
    """Returns the ready devices in `adb devices -l` output, as `{"serial", "tags"}`."""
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
    """Returns a wireless phone's hardware serial, which survives a reconnect, else `serial`."""
    match = _ADB_MDNS_SERIAL.match(serial)
    return match["hw"] if match else serial


def one_row_per_phone(attached: list[dict]) -> list[dict]:
    """Folds the adb transports of one phone into its single mDNS row.

    A phone reached both by mDNS and by `adb connect <ip>:<port>` is listed
    twice, and the address row goes stale when the port changes. Rows fold only
    when their hardware group holds exactly one mDNS transport. Any other group
    is left alone, since hiding a real device is worse than listing one twice.
    """

    def is_mdns(serial: str) -> bool:
        return serial.startswith("adb-") and "_adb-tls-connect._tcp" in serial

    # Model alone is too coarse, so the whole hardware description is the key.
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
    # Keep adb's order so the picker does not reshuffle between polls.
    order = {id(r): i for i, r in enumerate(attached)}
    return sorted(kept, key=lambda r: order[id(r)])


REF_RE = re.compile(r"^[A-Za-z0-9._/-]{1,120}$")


DEVICE_STATES = ("available", "unavailable", "unknown")
# The page polls every few seconds, so a slower answer counts as broken.
RUNNER_DEVICES_TIMEOUT = 10.0


def devicectl_available(listing: str, name: str) -> bool:
    """Whether `devicectl list devices` shows the device called `name` as not unavailable.

    A usable device reads "available (paired)" or "connected", so the test is
    the absence of "unavailable". The name is matched as a whole column.
    """
    for line in listing.splitlines():
        if not line.startswith(name):
            continue
        rest = line[len(name) :]
        if rest[:2] == "  " or rest.startswith("\t"):
            return "unavailable" not in rest.split()
    return False


def adb_binary() -> str:
    return platforms.android_tool("platform-tools/adb") or "adb"


def _device(device_id: str, name: str, platform: str, state: str, virtual: bool) -> dict:
    """Returns a device in the runner's contract shape."""
    return {"id": device_id, "name": name, "platform": platform, "state": state, "virtual": virtual}


def adb_devices(lane: AppRunLane) -> list[dict]:
    """Returns the AVDs and attached phones for an adb lane, read live.

    AVDs matching `hide_avd_prefixes` are left out, since they belong to
    automated pools. `ANDROID_AVD_HOME` is unset so a pool's own AVD folder is
    not listed.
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
    """Returns the devices the config names for `lane`, each with its `devicectl` state."""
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
    """Returns the devices a runner's `devices --json` printed, or raises ValueError.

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
    """Returns the environment the runner gets on top of the board's own.

    `PULLMAN_RUN_DIR` holds each lane's status, history and log.
    `PULLMAN_RUN_LANE` names the lane, since two lanes can share a platform.
    `PULLMAN_RUN_HOME` is the runner's real folder, since it runs from a copy.
    `PULLMAN_RUN_LOG_ATTACHED` says stdout already is the log.
    `PULLMAN_RUN_PYTHON` is the board's interpreter, for a runner that calls `pullman`.
    """
    env = {
        "PULLMAN_RUN_DIR": str(cfg.dir),
        "PULLMAN_RUN_HOME": str(runner.parent),
        "PULLMAN_RUN_LOG_ATTACHED": "1",
        "PULLMAN_RUN_PYTHON": sys.executable,
    }
    if lane is not None:
        env["PULLMAN_RUN_LANE"] = lane
    return env


def runner_devices(cfg: AppRunConfig, runner: Path, repo_root: Path) -> list[dict]:
    """Asks the runner for its devices, raising ValueError with what went wrong."""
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
    """Returns each lane's devices, and why a lane's list could not be read.

    Keyed by lane, because a run on another lane's device would write into that
    lane's status file. Only the sources a lane names are asked. A runner device
    goes to the lane it names, or else to every runner lane on its platform.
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
        # The config's own entry wins over a tool's.
        unique: dict[str, dict] = {}
        for device in found:
            unique.setdefault(device["id"], device)
        devices[lane.id] = list(unique.values())
    return {"devices": devices, "errors": errors}


def start_run(cfg: AppRunConfig, repo_root: Path, payload: dict) -> ActionResult:
    """Starts a detached build of a pull request or ref onto a device.

    Progress is read from the run-status files, as for a run started by hand.
    """
    # The request's `platform` field names a lane. The runner is told the lane's platform.
    lane_id = str(payload.get("platform", "")).strip()
    pr = str(payload.get("pr", "")).strip()
    ref = str(payload.get("ref", "")).strip()

    lane = cfg.lane(lane_id)
    if lane is None:
        raise ActionError(f"platform must be one of {', '.join(cfg.lane_ids)}")
    platform = lane.platform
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
    # A config-listed lane takes only its own devices, since a runner may pick
    # its lane from the device. A live-read lane is checked for shape alone.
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

    # Bash reads a script as it runs, so an edit mid-run would break it. Run a copy.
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
    env = {**os.environ, **runner_env(cfg, runner, lane.id)}

    # Named for the lane, not the platform, since two lanes can share a platform.
    log_path = run_dir / f"run-{lane.id}.log"
    try:
        run_dir.mkdir(parents=True, exist_ok=True)
        # Appended: the runner truncates it itself, and O_APPEND keeps both writers safe.
        log = log_path.open("ab")
    except OSError as exc:
        raise ActionError(f"the run log could not be opened: {exc}", 409) from exc

    try:
        with log:
            _detach(
                subprocess.Popen(  # noqa: S603 - arguments pattern-checked above
                    ["/bin/bash", *argv],
                    cwd=str(repo_root),
                    stdin=subprocess.DEVNULL,
                    stdout=log,
                    stderr=subprocess.STDOUT,
                    start_new_session=True,
                    env=env,
                ),
                run_status=run_dir / f"run-{lane.id}",
            )
    except OSError as exc:
        raise ActionError(f"the runner could not be started: {exc}", 409) from exc

    return ActionResult(
        ok=True,
        exit_code=0,
        message=f"started {('#' + pr) if pr else ref} on {lane.label}",
        command=argv,
    )


def _recorded_owner(run_dir: Path, platform: str) -> int | None:
    """Returns the pid a run recorded for itself, or None when no run file is readable."""
    try:
        text = (run_dir / f"run-{platform}").read_text("utf-8", errors="replace")
        return int(text.split("\n", 1)[0].strip())
    except (OSError, ValueError):
        return None


def _end_previous_run(run_dir: Path, platform: str) -> None:
    """Stops the lane's previous run before a new one starts.

    A run's log stream outlives its build. Left running, it would see the new
    install close the app and mark the new run as finished.
    """
    # A runner that has not written its status file yet is known only to the board. It was
    # started in its own session, so its pid is its group.
    groups = set(live_runs(run_dir / f"run-{platform}"))
    owner = _recorded_owner(run_dir, platform)
    if owner is not None:
        with contextlib.suppress(OSError):
            groups.add(os.getpgid(owner))
    for group in groups:
        with contextlib.suppress(OSError):
            stop_group(group)
    # Wait for them to actually go, so no two runs write the same file at once.
    for _ in range(20):
        groups = {group for group in groups if _group_alive(group)}
        if not groups:
            return
        time.sleep(0.1)


def _group_alive(group: int) -> bool:
    try:
        os.killpg(group, 0)
    except OSError:
        return False
    return True


def stop_run(run_dir: Path, platforms: tuple, payload: dict) -> ActionResult:
    """Stops the recorded run's whole process group: its build, install and log stream."""
    # The request's `platform` field names a lane.
    lane = str(payload.get("platform", "")).strip()
    if lane not in platforms:
        raise ActionError(f"platform must be one of {', '.join(platforms)}")

    status = run_dir / f"run-{lane}"
    owner = _recorded_owner(run_dir, lane)
    if owner is None:
        raise ActionError("there is no run recorded for that device", 409)

    try:
        stop_group(os.getpgid(owner))
    except ProcessLookupError as exc:
        raise ActionError("that run has already finished", 409) from exc
    except PermissionError as exc:
        raise ActionError("that run belongs to another user", 409) from exc
    except OSError as exc:
        raise ActionError(f"the run could not be stopped: {exc}", 409) from exc

    # When it cannot be written, the next poll reports the run as abandoned, which is accurate.
    with contextlib.suppress(OSError):
        record_run_stopped(status)

    return ActionResult(ok=True, exit_code=0, message=f"stopped the {lane} run", command=[])
