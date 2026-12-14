"""The accounts the operator added, in a list every board on the machine shares.

Each added account has a folder under `root()`. The CLI's own folder is an account too, called
after its provider. It is never stored, since it exists without Pullman and is not Pullman's to
remove.
"""

from __future__ import annotations

import contextlib
import fcntl
import os
import secrets
import shutil
import time
from collections.abc import Iterator
from dataclasses import asdict, dataclass, replace
from pathlib import Path

from ..providers import UnreadableState, read_state, write_json
from ..state import private_dir

LIST_FILE = "accounts.json"
LOCK_FILE = "accounts.lock"
HOMES_SUBDIR = "accounts"


def root() -> Path:
    """Returns the folder the list and the accounts' folders are in.

    It must not move: macOS files a Claude login under its folder's path.
    """
    return Path.home() / ".local" / "share" / "pullman"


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
    def is_default(self) -> bool:
        return self.id == self.provider

    @property
    def home(self) -> Path | None:
        """Returns the account's folder, or None for the CLI's own."""
        return None if self.is_default else root() / HOMES_SUBDIR / self.provider / self.id


def default(provider: str) -> Account:
    """Returns the account in the CLI's own folder."""
    return Account(provider=provider, id=provider)


def added() -> list[Account]:
    """Returns the added accounts, oldest first. Raises `UnreadableState`."""
    path = root() / LIST_FILE
    entries = read_state(path, dict).get("accounts", [])
    try:
        return [Account(**entry) for entry in entries]
    except TypeError as exc:
        raise UnreadableState(f"{path} does not hold a list of accounts") from exc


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
        _write([*kept, account])


def drop(account: Account) -> None:
    """Takes `account` off the list and deletes its folder."""
    with _locked():
        _write([a for a in added() if a.id != account.id])
    delete_home(account)


def delete_home(account: Account) -> None:
    """Deletes an added account's folder. What its links point to stays."""
    if account.is_default:
        raise ValueError("the CLI's own folder is not Pullman's to delete")
    shutil.rmtree(account.home, ignore_errors=True)


def note(account: Account, email: str, identity: str, plan: str) -> Account:
    """Returns `account` as just signed in, and saves an added one when that changed."""
    seen = replace(account, email=email, identity=identity, plan=plan)
    if seen != account and not account.is_default:
        save(seen)
    return seen


@contextlib.contextmanager
def _locked() -> Iterator[None]:
    """Holds the list, so two boards never write over each other's change."""
    private_dir(root())
    fd = os.open(root() / LOCK_FILE, os.O_RDWR | os.O_CREAT, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        yield
    finally:
        os.close(fd)


def _write(accounts: list[Account]) -> None:
    ordered = sorted(accounts, key=lambda a: (a.added_at, a.id))
    write_json(root() / LIST_FILE, {"accounts": [asdict(a) for a in ordered]}, pretty=True)
