"""The accounts the operator added, in a list every board on the machine shares.

Each added account has a folder under `root()`. Claude and Codex sign in separately.
Antigravity explicitly links the machine's Google login.
"""

from __future__ import annotations

import contextlib
import secrets
import shutil
import time
from dataclasses import asdict, dataclass, replace
from pathlib import Path

from ..agents import ANTIGRAVITY
from ..agents import accounts_root as root
from ..providers import UnreadableState, read_state, write_json
from ..state import locked, private_dir

LIST_FILE = "accounts.json"
LOCK_FILE = "accounts.lock"
HOMES_SUBDIR = "accounts"


@dataclass(frozen=True)
class Account:
    """One account. `email`, `identity` and `plan` are what it was last signed in as."""

    provider: str
    id: str
    email: str = ""
    identity: str = ""
    plan: str = ""
    added_at: float = 0.0

    @property
    def home(self) -> Path:
        """Returns the account's folder."""
        return root() / HOMES_SUBDIR / self.provider / self.id


def _read() -> dict:
    return read_state(root() / LIST_FILE, dict)


def added() -> list[Account]:
    """Returns the added accounts, oldest first. Raises `UnreadableState`."""
    try:
        return [Account(**entry) for entry in _read().get("accounts", [])]
    except TypeError as exc:
        raise UnreadableState(f"{root() / LIST_FILE} does not hold a list of accounts") from exc


@dataclass(frozen=True)
class InUse:
    """The account a provider's sessions start on, and when it was switched to."""

    account: Account
    switched_at: float | None = None


def in_use(provider: str) -> InUse | None:
    """Returns the account in use, or None when the provider has none.

    That is the one picked, or the first one added until one is. Raises `UnreadableState`, since
    guessing would start a session on the wrong account.
    """
    picked = _read().get("in_use", {}).get(provider, {})
    mine = [a for a in added() if a.provider == provider]
    known = next((a for a in mine if a.id == picked.get("id")), None)
    if known is not None:
        return InUse(known, picked.get("at"))
    return InUse(mine[0]) if mine else None


def use(account: Account) -> None:
    """Starts every later session of the account's provider on `account`, on every board.

    Picking the one in use again changes nothing, or boards would restart every session.
    """
    with _locked():
        current = in_use(account.provider)
        if current is not None and current.account.id == account.id:
            return
        held = _read()
        picks = {
            **held.get("in_use", {}),
            account.provider: {"id": account.id, "at": time.time()},
        }
        _write(added(), picks)


def new_home(provider: str) -> Account:
    """Creates an empty folder to sign in to. `save` lists it and `delete_home` takes it back.

    Raises `UnreadableState` when the list could not take it later.
    """
    added()
    account = Account(provider, f"{provider}-{secrets.token_hex(3)}", added_at=time.time())
    private_dir(root())
    private_dir(account.home)
    return account


def save(account: Account) -> None:
    """Adds `account` to the list, or replaces the entry of the same id."""
    with _locked():
        kept = [a for a in added() if a.id != account.id]
        if account.provider == ANTIGRAVITY and any(a.provider == ANTIGRAVITY for a in kept):
            raise OSError("This machine already has a linked Google account")
        _write([*kept, account])


def drop(account: Account) -> None:
    """Takes `account` off the list and deletes its folder, and drops it as the one picked."""
    with _locked():
        picks = {
            provider: pick
            for provider, pick in _read().get("in_use", {}).items()
            if pick.get("id") != account.id
        }
        _write([a for a in added() if a.id != account.id], picks)
    delete_home(account)


def delete_home(account: Account) -> None:
    """Deletes an added account's folder. What its links point to stays."""
    shutil.rmtree(account.home, ignore_errors=True)


def note(account: Account, email: str, identity: str, plan: str) -> Account:
    """Returns `account` as just signed in, and updates its entry in the list when that changed.

    An account removed in the meantime stays removed.
    """
    seen = replace(account, email=email, identity=identity, plan=plan)
    if seen != account:
        with _locked():
            _write([seen if a.id == seen.id else a for a in added()])
    return seen


def _locked() -> contextlib.AbstractContextManager[None]:
    """Holds the list, so two boards never write over each other's change."""
    return locked(root() / LOCK_FILE)


def _write(accounts: list[Account], in_use: dict | None = None) -> None:
    """Writes the list, keeping what is in use unless `in_use` says otherwise."""
    ordered = sorted(accounts, key=lambda a: (a.added_at, a.id))
    picks = _read().get("in_use", {}) if in_use is None else in_use
    listed = {"accounts": [asdict(a) for a in ordered], "in_use": picks}
    write_json(root() / LIST_FILE, listed, pretty=True)
