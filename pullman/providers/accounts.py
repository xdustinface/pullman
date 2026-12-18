"""The accounts of every provider, as the page shows them."""

from __future__ import annotations

from .. import accounts, hosting
from ..accounts import checks, sign_ins, store

TTL = 5.0
# An account the board has not checked yet.
UNCHECKED = "unchecked"


class AccountsProvider:
    kind = "accounts"

    def __init__(self) -> None:
        self.name = "accounts"
        self.checker = checks.Checker()
        self.sign_ins = sign_ins.SignIns()

    def read(self) -> dict:
        """Returns every account with its last check, and starts the checks that are due.

        A running host checks the accounts for every board, so a board then only reads them.
        """
        if not hosting.host_running():
            self.checker.start()
        last = checks.read()
        found = []
        for account in accounts.listed():
            if not found or found[-1]["id"] != account.provider:
                in_use = store.in_use(account.provider)
                found.append(
                    {
                        "id": account.provider,
                        "label": accounts.PROVIDERS[account.provider].label,
                        "in_use": in_use.account.id,
                        "switched_at": in_use.switched_at,
                        "accounts": [],
                    }
                )
            found[-1]["accounts"].append(_row(account, last.get(account.id, {})))
        return {"providers": found, "checking": self.checker.running()}

    def refresh(self) -> bool:
        """Checks every account now. Returns False when a check is already running."""
        return self.checker.start(force=True)

    def close(self) -> None:
        self.sign_ins.close()


def _row(account: store.Account, last: dict) -> dict:
    return {
        "id": account.id,
        "is_default": account.is_default,
        "email": account.email or last.get("email", ""),
        "plan": account.plan or last.get("plan", ""),
        "state": last.get("state", UNCHECKED),
        "expires_at": last.get("expires_at"),
        "subscribed_at": last.get("subscribed_at"),
        "usage": last.get("usage"),
        "error": last.get("error", ""),
        "checked_at": last.get("checked_at"),
    }
