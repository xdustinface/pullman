"""Keeps what is known about every account fresh, in a file every board on the machine shares."""

from __future__ import annotations

import contextlib
import fcntl
import os
import threading
import time
from collections.abc import Iterator
from dataclasses import asdict

from .. import accounts
from ..providers import UnreadableState, read_state, write_json
from ..state import private_dir
from . import store
from .store import Account

CHECKS_FILE = "checks.json"
LOCK_FILE = "checks.lock"

# How old a check may get. Use grows only on the account in use, so that one is asked more often.
IN_USE_SECONDS = 300.0
OTHERS_SECONDS = 900.0


def read() -> dict[str, dict]:
    """Returns the last check of each account by its id, empty when there is none yet.

    The file only caches answers, so an unreadable one counts as empty.
    """
    try:
        return read_state(store.root() / CHECKS_FILE, dict)
    except UnreadableState:
        return {}


def known(account: Account) -> Account:
    """Returns `account` with the email and plan it was last seen with, for the CLI's own login."""
    if not account.is_default:
        return account
    seen = read().get(account.id, {})
    return Account(
        account.provider, account.id, email=seen.get("email", ""), plan=seen.get("plan", "")
    )


class Checker:
    """Runs checks in the background, one round at a time across every board."""

    def __init__(self) -> None:
        self._thread: threading.Thread | None = None
        self._lock = threading.Lock()

    def running(self) -> bool:
        return self._thread is not None and self._thread.is_alive()

    def start(self, force: bool = False) -> bool:
        """Checks the accounts whose last check is too old, or all with `force`.

        Returns whether a round started, which it does not while one is running.
        """
        with self._lock:
            if self.running() or not (force or due(time.time())):
                return False
            self._thread = threading.Thread(
                target=run_round, args=(force,), name="board-accounts-check", daemon=True
            )
            self._thread.start()
            return True


def due(now: float) -> list[Account]:
    """Returns the accounts whose last check is too old. Raises `UnreadableState`."""
    last = read()
    found = []
    for account in accounts.listed():
        in_use = accounts.in_use(account.provider)
        current = in_use is not None and in_use.account.id == account.id
        age = now - last.get(account.id, {}).get("checked_at", 0.0)
        if age >= (IN_USE_SECONDS if current else OTHERS_SECONDS):
            found.append(account)
    return found


def run_round(force: bool = False) -> None:
    """Checks what is due and writes it down. Does nothing while another board is at it."""
    with contextlib.suppress(OSError, UnreadableState), _locked(fcntl.LOCK_NB):
        _keep(accounts.check_all(accounts.listed() if force else due(time.time())))


def run_one(account: Account) -> None:
    """Checks `account` now, such as after a sign-in, and writes it down over any older answer."""
    # Asked under the lock, so of two checks at once the later answer is the one kept.
    with contextlib.suppress(OSError, UnreadableState), _locked():
        _keep([accounts.check(account)])


@contextlib.contextmanager
def _locked(flags: int = 0) -> Iterator[None]:
    private_dir(store.root())
    fd = os.open(store.root() / LOCK_FILE, os.O_RDWR | os.O_CREAT, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | flags)
        yield
    finally:
        os.close(fd)


def _keep(reports: list[accounts.Report]) -> None:
    last, now = read(), time.time()
    # Listed again, since an account can be removed while it is checked.
    listed = {a.id for a in accounts.listed()}
    fresh = {r.account.id: _entry(r, last.get(r.account.id, {}), now) for r in reports}
    kept = {k: v for k, v in {**last, **fresh}.items() if k in listed}
    write_json(store.root() / CHECKS_FILE, kept)


def _entry(report: accounts.Report, last: dict, now: float) -> dict:
    """Returns what to keep of a check. What it could not read stays as it was last read."""
    account = report.account
    usage = asdict(report.usage) if report.usage else None
    # The folder's login can change hands, and then the old numbers are someone else's.
    if usage is None and account.email in ("", last.get("email")):
        usage = last.get("usage")
    return {
        "state": report.state,
        "email": account.email or last.get("email", ""),
        "plan": account.plan or last.get("plan", ""),
        "expires_at": report.expires_at,
        "subscribed_at": report.subscribed_at,
        "usage": usage,
        "error": report.error,
        "checked_at": now,
    }
