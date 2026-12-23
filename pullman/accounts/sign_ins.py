"""The sign-in the operator started from the page, one at a time for each board."""

from __future__ import annotations

import threading
from collections.abc import Callable

from .. import accounts
from ..providers import UnreadableState
from . import checks
from .base import AlreadyAdded, BrowserSignIn, Provider, ProviderError
from .store import Account

# Where a sign-in stands.
WAITING = "waiting"
DONE = "done"
FAILED = "failed"
ALREADY_ADDED = "already_added"

# How long a closing board waits for a cancelled sign-in to take its folder away again.
CLOSE_SECONDS = 5.0


class _SignIn:
    """One sign-in. Without an `account` it adds one to `provider`, of the kind `api` picks."""

    def __init__(self, provider: str, account: Account | None, api: bool) -> None:
        self.provider = provider
        self.account = account
        self.api = accounts.on_api(account) if account else api
        self.browser = BrowserSignIn()
        self.step = WAITING
        self.error = ""
        self.signed: Account | None = None
        self.thread: threading.Thread | None = None

    def run(self, changed: Callable[[], None]) -> None:
        try:
            if self.account is None:
                signed = accounts.add(self.provider, self._in_browser, self.api)
            else:
                signed = accounts.sign_in_again(self.account, self._in_browser)
        except (ProviderError, UnreadableState, OSError) as exc:
            # The CLI words most failures, and may repeat the code it refused.
            self.error = self.browser.without_codes(str(exc))
            self.step = ALREADY_ADDED if isinstance(exc, AlreadyAdded) else FAILED
            # A failed sign-in can still have changed or dropped the login of an account it renewed.
            touched = self.account
        else:
            self.signed = touched = signed
            self.step = DONE
        if touched is not None:
            changed()
            checks.run_one(touched)
        changed()

    def _in_browser(self, provider: Provider, account: Account) -> None:
        provider.sign_in(account.home, account.email, self.browser, self.api)

    def stores_key(self) -> bool:
        """Whether the key it was given is still being stored."""
        return self.step == WAITING and self.browser.key_taken

    def shown(self) -> dict:
        return {
            "provider": self.provider,
            # The account signed in to again, None while one is added.
            "account": self.account and self.account.id,
            "api": self.api,
            "step": self.step,
            "url": self.browser.url,
            "takes_code": self.browser.takes_code,
            "takes_key": self.browser.takes_key,
            "error": self.error,
            "email": self.signed.email if self.signed else "",
            "signed": self.signed and self.signed.id,
        }


class SignIns:
    """Runs the page's sign-ins in the background. `changed` is called when one ended."""

    def __init__(self) -> None:
        self.changed: Callable[[], None] = lambda: None
        self._current: _SignIn | None = None
        self._lock = threading.RLock()

    def start(self, provider: str, account: Account | None, api: bool = False) -> bool:
        """Starts a sign-in, in place of one still waiting, unless that one's key is being stored.

        With `api`, an account it adds pays by API usage. Returns whether it started.
        """
        begun = _SignIn(provider, account, api)
        begun.thread = threading.Thread(
            target=begun.run, args=(self.changed,), name="board-sign-in", daemon=True
        )
        # One lock for the swap, so of two starts at once neither keeps running unseen.
        with self._lock:
            dropped = self._current
            if dropped is not None and dropped.stores_key():
                return False
            self._current = begun
            begun.thread.start()
        if dropped is not None:
            dropped.browser.cancel()
        return True

    def paste(self, code: str) -> bool:
        """Hands the provider's CLI what the operator pasted. Returns whether it was awaited.

        Raises `ProviderError` when it cannot be the API key that is awaited.
        """
        # Under the lock, so a `withdraw` at the same time comes before the key or after it.
        with self._lock:
            current = self._current
            if current is None or current.step != WAITING or not current.browser.takes_code:
                return False
            current.browser.paste(code)
        return True

    def withdraw(self) -> bool:
        """Drops the current sign-in for the operator, unless its key is being stored."""
        with self._lock:
            current = self._current
            if current is not None and current.stores_key():
                return False
            self.cancel()
        return True

    def cancel(self) -> threading.Thread | None:
        """Drops the current sign-in, ended or not. Returns the thread that still cleans up."""
        with self._lock:
            dropped, self._current = self._current, None
        if dropped is None:
            return None
        dropped.browser.cancel()
        return dropped.thread

    def close(self) -> None:
        """Cancels a waiting sign-in, so no process and no half-added folder outlives the board."""
        thread = self.cancel()
        if thread is not None:
            thread.join(CLOSE_SECONDS)

    def waiting(self) -> bool:
        """Whether a sign-in is still under way. One that ended stays `shown`."""
        current = self._current
        return current is not None and current.step == WAITING

    def shown(self) -> dict | None:
        """Returns the current sign-in as the page gets it."""
        current = self._current
        return current and current.shown()
