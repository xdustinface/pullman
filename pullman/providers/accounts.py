"""The operator's Claude accounts, as the configured account tool reports them, and Codex's usage.

The tool owns the logins. The board only runs its `status --json`, `use` and
`refresh` commands. Moving running sessions to an account lives in `account_moves`.
"""

from __future__ import annotations

import json
import re
import subprocess

from .. import agents
from ..account_codex import CodexUsage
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
        self.codex = CodexUsage()

    def read(self) -> dict:
        raw = run([str(self.cfg.command), "status", "--json"], timeout=20)
        try:
            payload = json.loads(raw)
        except ValueError as exc:
            raise RuntimeError(f"the account tool did not print JSON: {exc}") from exc
        if not isinstance(payload, dict) or not isinstance(payload.get("accounts"), list):
            raise RuntimeError("the account tool's status has no accounts list")
        at, to = payload.get("switched_at"), payload.get("switched_to")
        codex = self.codex.read() if _codex_installed() else None
        return {
            "active": payload.get("active"),
            "accounts": [a for a in payload["accounts"] if isinstance(a, dict)],
            "codex": codex,
            "refreshing": self.refreshing() or bool(codex and codex["checking"]),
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

    def refresh(self, codex: bool = False) -> bool:
        """Starts a detached limits check of every account, and with `codex` of Codex too.

        False when nothing started, because every check is already running. Codex is
        asked only on request, since its check starts a `codex app-server`.
        """
        started = self.codex.check() if codex and _codex_installed() else False
        if self.refreshing():
            return started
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


def _codex_installed() -> bool:
    return agents.CODEX in agents.installed()
