"""The operator's Claude accounts: which one every session uses, and their limits.

Everything here is the configured account tool's answer, carried as-is. The
tool owns the logins, so the board only reads `status --json`, asks for `use
<name>`, and starts a `refresh`. That keeps the one piece of this with real
consequences, swapping the login a newly started Claude reads, in a single place
with its own tests, rather than half of it here. Moving the sessions already
running onto it is the board's job, since only the board holds them
(`account_moves`).
"""

from __future__ import annotations

import json
import re
import subprocess

from config import AccountsConfig

from . import run

# The tool's own rule for an account name, repeated so a name from the page is
# refused before anything is run with it.
NAME = re.compile(r"^[a-z0-9][a-z0-9._+@-]*$")


class AccountsProvider:
    kind = "accounts"

    def __init__(self, cfg: AccountsConfig) -> None:
        self.cfg = cfg
        self.name = "accounts"
        self._refresh: subprocess.Popen | None = None

    def read(self) -> dict:
        raw = run([str(self.cfg.command), "status", "--json"], timeout=20)
        try:
            payload = json.loads(raw)
        except ValueError as exc:
            raise RuntimeError(f"the account tool did not print JSON: {exc}") from exc
        if not isinstance(payload, dict) or not isinstance(payload.get("accounts"), list):
            raise RuntimeError("the account tool's status has no accounts list")
        return {
            "active": payload.get("active"),
            "accounts": [a for a in payload["accounts"] if isinstance(a, dict)],
            "refreshing": self.refreshing(),
        }

    def use(self, name: str) -> str:
        """Switch every session to `name`, returning the tool's own message.

        Slow at worst rather than instant: the tool sends the target a reply
        first to prove its saved login still answers, may renew the active
        login too, and may wait for a limits check holding its lock.
        """
        if not NAME.match(name):
            raise ValueError(f"{name!r} is not an account name")
        out = run([str(self.cfg.command), "use", name], timeout=240)
        return out.strip().splitlines()[-1] if out.strip() else f"switched to {name}"

    def refresh(self) -> bool:
        """Start a limits check of every account, or report one already running.

        Detached, because it asks each account for a reply and takes tens of
        seconds. The panel reports it as running until the process exits.
        """
        if self.refreshing():
            return False
        self._refresh = subprocess.Popen(  # noqa: S603 - the command is the board's config
            [str(self.cfg.command), "refresh"],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
        )
        return True

    def refreshing(self) -> bool:
        return self._refresh is not None and self._refresh.poll() is None
