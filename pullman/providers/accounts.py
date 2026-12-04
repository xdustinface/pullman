"""The operator's Claude accounts, as the configured account tool reports them.

The tool owns the logins. The board only runs its `status --json`, `use` and
`refresh` commands. Moving running sessions to an account lives in `account_moves`.
"""

from __future__ import annotations

import json
import re
import subprocess

from ..config import AccountsConfig
from . import run

# The account tool's name rule, checked before a name from the page reaches a command.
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
        at, to = payload.get("switched_at"), payload.get("switched_to")
        return {
            "active": payload.get("active"),
            "accounts": [a for a in payload["accounts"] if isinstance(a, dict)],
            "refreshing": self.refreshing(),
            # The last switch by anyone: this board, another board or a terminal.
            "switched_at": at if isinstance(at, int | float) and not isinstance(at, bool) else None,
            "switched_to": to if isinstance(to, str) and NAME.match(to) else None,
        }

    def use(self, name: str, since: float | None = None) -> str:
        """Switches every session to `name` and returns the tool's last line of output.

        With `since`, the tool refuses when another switch landed after it. Can take
        minutes: the tool verifies the login and may wait on its own lock.
        """
        if not NAME.match(name):
            raise ValueError(f"{name!r} is not an account name")
        argv = [str(self.cfg.command), "use", name]
        if since is not None:
            argv += ["--since", str(int(since))]
        out = run(argv, timeout=240)
        return out.strip().splitlines()[-1] if out.strip() else f"switched to {name}"

    def refresh(self) -> bool:
        """Starts a detached limits check of every account. False when one is already running."""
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
