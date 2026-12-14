"""The operator's accounts, for every provider Pullman knows.

To add a provider, write a `base.Provider` and list it in `PROVIDERS`.
"""

from __future__ import annotations

import contextlib
import shutil
import subprocess
import time
from collections.abc import Callable
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass, replace

from .. import agents
from ..providers import UnreadableState
from ..state import private_dir
from . import store
from .base import Limit, Login, Provider, ProviderError, Usage, neutral_dir
from .claude import ClaudeAccounts
from .codex import CodexAccounts
from .store import Account

__all__ = ["Account", "Limit", "Login", "Provider", "ProviderError", "Report", "Usage"]

PROVIDERS: dict[str, Provider] = {p.id: p for p in (ClaudeAccounts(), CodexAccounts())}

# What an account's state can be.
OK = "ok"
EXPIRING = "expiring"
SIGNED_OUT = "signed_out"
NO_PLAN = "no_plan"
UNKNOWN = "unknown"

# How long before a sign-in ends it counts as ending soon.
EXPIRING_SECONDS = 3 * 86400.0
SIGN_OUT_SECONDS = 30.0


@dataclass(frozen=True)
class Report:
    """What a check of one account found. `error` says why something could not be read."""

    account: Account
    state: str
    expires_at: float | None = None
    usage: Usage | None = None
    error: str = ""
    # When the subscription began, as `Login.subscribed_at`.
    subscribed_at: float | None = None


def listed(provider: str | None = None) -> list[Account]:
    """Returns every account of the installed providers, each provider's own login first.

    Raises `UnreadableState`.
    """
    added = store.added()
    return [
        account
        for name in PROVIDERS
        if name in agents.installed() and provider in (None, name)
        for account in (store.default(name), *(a for a in added if a.provider == name))
    ]


def identified(account: Account) -> Account:
    """Returns `account` with who it is, asking the CLI only about its own login."""
    if not account.is_default:
        return account
    try:
        login = PROVIDERS[account.provider].login(None)
    except ProviderError:
        return account
    return replace(account, email=login.email, identity=login.identity, plan=login.plan)


def check(account: Account, now: float | None = None) -> Report:
    """Asks the provider's CLI who `account` is signed in as, and for its limits."""
    provider = PROVIDERS[account.provider]
    try:
        login = provider.login(account.home)
    except ProviderError as exc:
        return Report(account, UNKNOWN, error=str(exc))
    if not login.signed_in:
        return Report(account, SIGNED_OUT)
    error = ""
    # An unnamed login can come from the environment, so it never replaces a known name.
    if login.identity or not account.identity:
        try:
            account = store.note(account, login.email, login.identity, login.plan)
        except (OSError, UnreadableState) as exc:
            error = str(exc)
    left = None if login.expires_at is None else login.expires_at - (now or time.time())
    # The CLI can still call an ended sign-in logged in.
    if left is not None and left <= 0:
        return Report(account, SIGNED_OUT, login.expires_at, error=error)
    if not login.plan:
        return Report(account, NO_PLAN, login.expires_at, error=error)
    usage = None
    try:
        usage = provider.usage(account.home)
    except ProviderError as exc:
        error = str(exc)
    state = EXPIRING if left is not None and left < EXPIRING_SECONDS else OK
    return Report(account, state, login.expires_at, usage, error, login.subscribed_at)


def check_all(accounts: list[Account]) -> list[Report]:
    """Checks every account at once, since each check waits on a process of its own."""
    if not accounts:
        return []
    with ThreadPoolExecutor(max_workers=len(accounts)) as pool:
        return list(pool.map(check, accounts))


def prepare(account: Account) -> None:
    """Makes `account` ready for a session to start on. Raises `ProviderError`."""
    if account.is_default:
        return
    try:
        PROVIDERS[account.provider].prepare(account.home)
    except OSError as exc:
        raise ProviderError(f"the folder of {name(account)} could not be set up: {exc}") from exc


def name(account: Account) -> str:
    """Returns what to call an account in a sentence."""
    own = f"{PROVIDERS[account.provider].label}'s own login" if account.is_default else account.id
    return account.email or own


def use(account: Account) -> Account:
    """Starts every later session on `account`, and returns it as it is signed in now.

    Raises `ProviderError` when no session could run on it.
    """
    if account.provider != agents.CLAUDE:
        raise ProviderError("only Claude sessions can change accounts so far")
    report = check(account)
    account = report.account
    if report.state == SIGNED_OUT:
        raise ProviderError(
            f"{name(account)} is signed out. Run `pullman accounts login {account.id}` first"
        )
    if report.state == NO_PLAN:
        raise ProviderError(f"{name(account)} has no paid plan, so no session could run on it")
    if report.state == UNKNOWN:
        raise ProviderError(f"{name(account)} could not be checked: {report.error}")
    prepare(account)
    store.use(account)
    return account


def add(provider: str, sign_in: Callable[[Provider, Account], None]) -> Account:
    """Adds an account to `provider` and returns it once `sign_in` signed in to its new folder.

    Raises `ProviderError` when nobody signed in, or somebody already added did. The folder is
    then deleted again, unless its sign-out failed. A login in the system's keychain is filed
    under the folder's path, so the error names the path to sign out by hand.
    """
    vendor = PROVIDERS[provider]
    if not shutil.which(vendor.command()[0]):
        raise ProviderError(f"{vendor.label} is not installed")
    account = store.new_home(provider)
    try:
        # Before the sign-in, or the CLI would create its own copy of what is shared.
        prepare(account)
        sign_in(vendor, account)
        signed = _signed_in(account)
        store.save(signed)
    except BaseException as exc:
        try:
            _sign_out(account)
        except ProviderError as stuck:
            why = str(exc) or "the sign-in was stopped"
            raise ProviderError(f"{why}. {stuck}, so its login stays in {account.home}") from exc
        store.delete_home(account)
        raise
    return signed


def sign_in_again(account: Account, sign_in: Callable[[Provider, Account], None]) -> Account:
    """Signs in to `account`'s folder again. Raises `ProviderError` as `add` does."""
    if not account.is_default:
        # Codex refuses to sign in to a folder that is gone.
        private_dir(account.home)
        # Before the sign-in, as in `add`.
        prepare(account)
    sign_in(PROVIDERS[account.provider], account)
    signed = _signed_in(account)
    return store.note(account, signed.email, signed.identity, signed.plan)


def remove(account: Account) -> None:
    """Signs `account` out and deletes its folder. Conversations live elsewhere and stay.

    Raises `ProviderError` when the sign-out failed, and then keeps both the folder and the entry.
    """
    if account.is_default:
        raise ProviderError("this is the login your own terminal uses, so Pullman leaves it alone")
    if store.in_use(account.provider).account.id == account.id:
        raise ProviderError(f"{name(account)} is in use. Switch to another account first")
    # Codex refuses to sign out of a folder that is gone.
    private_dir(account.home)
    _sign_out(account)
    store.drop(account)


def _sign_out(account: Account) -> None:
    """Has the CLI drop the login, which can sit outside the folder in the system's keychain.

    Raises `ProviderError` when it did not.
    """
    provider = PROVIDERS[account.provider]
    try:
        done = subprocess.run(  # noqa: S603 - the program is the board's configured agent
            provider.sign_out_argv(),
            capture_output=True,
            stdin=subprocess.DEVNULL,
            timeout=SIGN_OUT_SECONDS,
            check=False,
            cwd=neutral_dir(),
            env=provider.env(account.home),
        )
    except (OSError, subprocess.SubprocessError) as exc:
        raise ProviderError(f"{provider.label} could not be signed out: {exc}") from exc
    if done.returncode != 0:
        raise ProviderError(f"{provider.label} could not be signed out")


def _signed_in(account: Account) -> Account:
    """Returns `account` as its folder is signed in now. Raises `ProviderError`.

    Two folders on one login would be one account with two names and one set of limits.
    """
    provider = PROVIDERS[account.provider]
    login = provider.login(account.home)
    if not login.signed_in:
        raise ProviderError(f"nobody signed in to {provider.label}")
    for other in listed(account.provider):
        if other.id == account.id or not login.identity:
            continue
        if identified(other).identity == login.identity:
            if not account.is_default:
                with contextlib.suppress(ProviderError):
                    _sign_out(account)
            raise ProviderError(f"{login.email} is already added")
    return replace(account, email=login.email, identity=login.identity, plan=login.plan)
