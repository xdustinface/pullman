"""Codex's usage limits, read from its rollouts or asked of a short-lived `codex app-server`.

Shaped like an account the account tool reports, so the page draws Codex with the same row.
Codex keeps one login per `CODEX_HOME`, so there is one row and nothing to switch to.
"""

from __future__ import annotations

import contextlib
import json
import os
import selectors
import signal
import subprocess
import threading
import time
from datetime import datetime
from pathlib import Path

from . import account_moves, agents

# Codex's windows by length, named as the account tool names Claude's. Which slot holds which
# window changed between Codex versions, so the slot name is never trusted.
WINDOWS = {300: "five_hour", 10080: "seven_day"}

# Rollouts written in this many days are searched, since an older reading is past its week.
ROLLOUT_DAYS = 8
# How many of the newest rollouts are read. Several, as the newest may hold no reading yet.
ROLLOUTS_READ = 8
# How long a live check may take before its `codex app-server` is killed.
CHECK_SECONDS = 20.0
_CLIENT = {"name": "pullman", "title": "Pullman", "version": "1"}

# Each rollout's newest reading, keyed by path and holding its size and change time.
_seen: dict[str, tuple[tuple[int, int], dict | None]] = {}


def _number(value: object) -> bool:
    return isinstance(value, int | float) and not isinstance(value, bool)


def limits_of(snapshot: dict, used: str, minutes: str, resets: str) -> dict:
    """Returns a rate limit snapshot's windows by name, given the field names it uses.

    Rollouts write snake_case fields and the app-server camelCase ones.
    """
    found = {}
    for slot in ("primary", "secondary"):
        window = snapshot.get(slot)
        if not isinstance(window, dict) or not _number(window.get(used)):
            continue
        name = WINDOWS.get(window.get(minutes))
        if name:
            at = window.get(resets)
            found[name] = {
                "used_percentage": float(window[used]),
                "resets_at": at if _number(at) else None,
            }
    return found


def _rollout_reading(path: Path) -> dict | None:
    """Returns the newest usage a rollout recorded, or None. Remembered until the file changes."""
    try:
        stat = path.stat()
    except OSError:
        return None
    key = (stat.st_size, stat.st_mtime_ns)
    seen = _seen.get(str(path))
    if seen is not None and seen[0] == key:
        return seen[1]
    found = None
    try:
        for entry in account_moves.entries_from_end(path):
            payload = entry.get("payload")
            if entry.get("type") != "event_msg" or not isinstance(payload, dict):
                continue
            snapshot = payload.get("rate_limits")
            if payload.get("type") != "token_count" or not isinstance(snapshot, dict):
                continue
            # Another limit id is a separate meter, such as one for a single model.
            if snapshot.get("limit_id") not in (None, "codex"):
                continue
            limits = limits_of(snapshot, "used_percent", "window_minutes", "resets_at")
            if not limits:
                continue
            try:
                at = datetime.fromisoformat(str(entry.get("timestamp"))).timestamp()
            except ValueError:
                at = stat.st_mtime
            found = {"limits": {**limits, "updated_at": at}, "plan_type": snapshot.get("plan_type")}
            break
    except OSError:
        return None
    _seen[str(path)] = (key, found)
    return found


def _recent_rollouts(now: float) -> list[Path]:
    """Returns the rollouts written in the last `ROLLOUT_DAYS` days, newest first."""
    days = {
        time.strftime("%Y/%m/%d", convert(now - 86400 * back))
        for back in range(ROLLOUT_DAYS)
        for convert in (time.localtime, time.gmtime)
    }
    found = []
    for day in days:
        try:
            paths = list((agents.CODEX_HOME / "sessions" / day).glob("rollout-*.jsonl"))
        except OSError:
            continue
        for path in paths:
            with contextlib.suppress(OSError):
                found.append((path.stat().st_mtime, path))
    found.sort(reverse=True)
    return [path for _, path in found[:ROLLOUTS_READ]]


def from_rollouts(now: float | None = None) -> dict | None:
    """Returns the newest usage any recent Codex rollout recorded, or None."""
    readings = (_rollout_reading(path) for path in _recent_rollouts(now or time.time()))
    return max(
        (r for r in readings if r is not None),
        key=lambda r: r["limits"]["updated_at"],
        default=None,
    )


def _reply(proc: subprocess.Popen, want: int, deadline: float, held: bytearray) -> dict:
    """Returns the result of request `want`, skipping notifications. Raises `RuntimeError`."""
    with selectors.DefaultSelector() as selector:
        selector.register(proc.stdout, selectors.EVENT_READ)
        while True:
            while b"\n" in held:
                line, _, rest = bytes(held).partition(b"\n")
                held[:] = rest
                try:
                    message = json.loads(line)
                except ValueError:
                    continue
                if not isinstance(message, dict) or message.get("id") != want:
                    continue
                if "error" in message:
                    error = message["error"]
                    text = error.get("message") if isinstance(error, dict) else error
                    raise RuntimeError(f"Codex refused the check: {text}")
                result = message.get("result")
                return result if isinstance(result, dict) else {}
            left = deadline - time.monotonic()
            if left <= 0:
                raise RuntimeError(f"Codex did not answer within {CHECK_SECONDS:.0f} seconds")
            if not selector.select(left):
                continue
            chunk = os.read(proc.stdout.fileno(), 65536)
            if not chunk:
                raise RuntimeError("Codex exited before it answered")
            held.extend(chunk)


def _send(proc: subprocess.Popen, message: dict) -> None:
    proc.stdin.write(json.dumps(message).encode() + b"\n")
    proc.stdin.flush()


def check_live(program: str, timeout: float = CHECK_SECONDS) -> dict:
    """Asks a short-lived `codex app-server` for the account's limits. Raises `RuntimeError`.

    It runs no turn, so it spends no usage. The server is always killed, with its whole
    process group, since an npm install runs the real binary as a child.
    """
    deadline = time.monotonic() + timeout
    try:
        proc = subprocess.Popen(  # noqa: S603 - the program is the board's configured Codex
            [program, "app-server"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
            env={**os.environ, "CODEX_HOME": str(agents.CODEX_HOME)},
        )
    except OSError as exc:
        raise RuntimeError(f"Codex could not be started: {exc}") from exc
    held = bytearray()
    try:
        _send(proc, {"id": 1, "method": "initialize", "params": {"clientInfo": _CLIENT}})
        _reply(proc, 1, deadline, held)
        _send(proc, {"method": "initialized"})
        _send(proc, {"id": 2, "method": "account/rateLimits/read"})
        result = _reply(proc, 2, deadline, held)
    except OSError as exc:
        raise RuntimeError(f"Codex closed the connection: {exc}") from exc
    finally:
        with contextlib.suppress(OSError):
            os.killpg(proc.pid, signal.SIGKILL)
        with contextlib.suppress(subprocess.SubprocessError):
            proc.wait(timeout=5)
    by_id = result.get("rateLimitsByLimitId")
    snapshot = (by_id or {}).get("codex") if isinstance(by_id, dict) else None
    if not isinstance(snapshot, dict):
        snapshot = result.get("rateLimits")
    limits = (
        limits_of(snapshot, "usedPercent", "windowDurationMins", "resetsAt")
        if isinstance(snapshot, dict)
        else None
    )
    if not limits:
        raise RuntimeError("Codex answered without any limits")
    return {"limits": {**limits, "updated_at": time.time()}, "plan_type": snapshot.get("planType")}


class CodexUsage:
    """Codex's newest usage, from the rollouts or the last live check, whichever is newer."""

    def __init__(self) -> None:
        self._live: dict | None = None
        self._failed: str | None = None
        self._check: threading.Thread | None = None

    def checking(self) -> bool:
        return self._check is not None and self._check.is_alive()

    def check(self) -> bool:
        """Starts a live check in the background. False when one is already running."""
        if self.checking():
            return False
        program = agents.command(agents.CODEX).split()[0]
        self._check = threading.Thread(
            target=self._run, args=(program,), name="board-codex-limits", daemon=True
        )
        self._check.start()
        return True

    def _run(self, program: str) -> None:
        try:
            self._live = check_live(program)
            self._failed = None
        except RuntimeError as exc:
            self._failed = str(exc)

    def read(self) -> dict:
        """Returns the account-shaped reading the page draws, with `limits` None when unread."""
        readings = [r for r in (from_rollouts(), self._live) if r is not None]
        newest = max(readings, key=lambda r: r["limits"]["updated_at"], default=None)
        plan = newest and newest.get("plan_type")
        return {
            "limits": newest["limits"] if newest else None,
            "plan_type": plan if isinstance(plan, str) else None,
            "checking": self.checking(),
            "check_failed": self._failed,
        }
