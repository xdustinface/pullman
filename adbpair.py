"""Pairing an Android phone for wireless debugging by QR code, from the board.

The QR carries a service name and a password. A phone that scans it advertises
`_adb-tls-pairing._tcp` under that name, so the board waits for the name over
Bonjour, resolves it and hands the password to `adb pair`. Once paired, the phone
connects itself over mDNS and appears in the device list on its own.

The pairing traffic is the adb server's, never this process's: `adb pair` only
asks the server to do it. A server started by something macOS has not granted
Local Network access can reach no phone at all, and says so as "No route to
host", which is the one failure worth explaining rather than relaying.

One pairing at a time: a new one cancels the last, since two codes on screen
would be a guess about which one the phone scanned.
"""

from __future__ import annotations

import os
import re
import secrets
import select
import shutil
import socket
import subprocess
import threading
import time
from dataclasses import dataclass, field

import actions.runs

SERVICE = "_adb-tls-pairing._tcp"
WAIT_SECONDS = 120.0
RESOLVE_SECONDS = 10.0
PAIR_TIMEOUT_SECONDS = 30.0

_REACHED = re.compile(r"can be reached at (\S+?)\.?:(\d+)")
NO_NETWORK = (
    "The adb server cannot reach the phone: macOS has not let it onto the local "
    "network. Run `adb kill-server` in your own Terminal, then try again. If the "
    "board app asks for Local Network access, allow it."
)


class PairError(Exception):
    pass


@dataclass
class Pairing:
    id: str
    name: str
    password: str
    svg: str
    state: str = "waiting"
    message: str = ""
    started_at: float = field(default_factory=time.time)
    cancelled: threading.Event = field(default_factory=threading.Event)

    def view(self) -> dict:
        return {
            "id": self.id,
            "state": self.state,
            "message": self.message,
            "started_at": self.started_at,
            "wait_seconds": WAIT_SECONDS,
        }


_lock = threading.Lock()
_current: Pairing | None = None


def qr_payload(name: str, password: str) -> str:
    return f"WIFI:T:ADB;S:{name};P:{password};;"


def qr_svg(payload: str) -> str:
    """The code as an SVG element, from `qrencode`, without its XML prolog."""
    binary = shutil.which("qrencode") or "/opt/homebrew/bin/qrencode"
    try:
        proc = subprocess.run(  # noqa: S603 - fixed argv
            [binary, "-t", "SVG", "-m", "2", "-o", "-", payload],
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise PairError("`qrencode` is needed to draw the code: brew install qrencode") from exc
    start = proc.stdout.find("<svg")
    if proc.returncode != 0 or start < 0:
        raise PairError(f"`qrencode` could not draw the code: {proc.stderr.strip() or 'no output'}")
    return proc.stdout[start:]


def instance_of(line: str) -> str | None:
    """The instance a `dns-sd -B` line announces, or None for anything else."""
    parts = line.split()
    if len(parts) < 7 or parts[1] != "Add":
        return None
    return parts[-1]


def reached_at(line: str) -> tuple[str, int] | None:
    """`(host, port)` from a `dns-sd -L` answer, or None."""
    found = _REACHED.search(line)
    return (found.group(1), int(found.group(2))) if found else None


def outcome(returncode: int, output: str) -> tuple[str, str]:
    """`(state, message)` for what `adb pair` printed."""
    if returncode == 0 and "Successfully paired" in output:
        return "paired", "Paired. The phone joins the device list on its own within a few seconds."
    if "No route to host" in output:
        return "failed", NO_NETWORK
    return "failed", output.strip().splitlines()[-1] if output.strip() else "adb pair failed"


def _watch(argv: list[str], accept, seconds: float, cancelled: threading.Event):
    """Run `argv`, feed each line to `accept` until it returns something, then stop it.

    `dns-sd` never exits on its own, so it is read with a deadline and killed.
    Read as raw bytes and split here: a buffered reader behind `select` holds
    lines that arrived together where `select` cannot see them.
    """
    proc = subprocess.Popen(  # noqa: S603 - fixed argv
        argv, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL
    )
    fd = proc.stdout.fileno()
    deadline = time.monotonic() + seconds
    pending = b""
    try:
        while not cancelled.is_set():
            left = deadline - time.monotonic()
            if left <= 0:
                return None
            ready, _, _ = select.select([fd], [], [], min(left, 0.5))
            if not ready:
                continue
            chunk = os.read(fd, 4096)
            if not chunk:
                return None
            pending += chunk
            while b"\n" in pending:
                line, pending = pending.split(b"\n", 1)
                found = accept(line.decode(errors="replace"))
                if found:
                    return found
        return None
    finally:
        proc.kill()
        proc.wait()


def _run(pairing: Pairing) -> None:
    def finish(state: str, message: str) -> None:
        if not pairing.cancelled.is_set():
            pairing.state, pairing.message = state, message

    try:
        found = _watch(
            ["dns-sd", "-B", SERVICE],
            lambda line: instance_of(line) == pairing.name,
            WAIT_SECONDS,
            pairing.cancelled,
        )
        if pairing.cancelled.is_set():
            return
        if not found:
            finish("expired", "Nothing scanned the code in two minutes. Start again for a new one.")
            return
        pairing.state = "pairing"
        target = _watch(
            ["dns-sd", "-L", pairing.name, SERVICE, "local"],
            reached_at,
            RESOLVE_SECONDS,
            pairing.cancelled,
        )
        if not target:
            finish("failed", "The phone answered but its address could not be resolved.")
            return
        host, port = target
        ip = socket.getaddrinfo(host, port, socket.AF_INET, socket.SOCK_STREAM)[0][4][0]
        proc = subprocess.run(  # noqa: S603 - fixed argv
            [actions.runs.adb_binary(), "pair", f"{ip}:{port}", pairing.password],
            capture_output=True,
            text=True,
            timeout=PAIR_TIMEOUT_SECONDS,
            check=False,
        )
        finish(*outcome(proc.returncode, proc.stdout + proc.stderr))
    except (OSError, subprocess.TimeoutExpired) as exc:
        finish("failed", f"Pairing stopped: {exc}")


def start() -> Pairing:
    """A fresh code, with the wait for the phone already running behind it."""
    global _current
    name = f"patchly-board-{secrets.token_hex(4)}"
    password = secrets.token_hex(8)
    pairing = Pairing(
        id=secrets.token_hex(6),
        name=name,
        password=password,
        svg=qr_svg(qr_payload(name, password)),
    )
    with _lock:
        if _current is not None:
            _current.cancelled.set()
        _current = pairing
    threading.Thread(target=_run, args=(pairing,), name="board-adb-pair", daemon=True).start()
    return pairing


def status(pairing_id: str) -> dict | None:
    with _lock:
        current = _current
    return current.view() if current is not None and current.id == pairing_id else None


def cancel(pairing_id: str) -> None:
    with _lock:
        if _current is not None and _current.id == pairing_id:
            _current.cancelled.set()
            _current.state = "cancelled"
