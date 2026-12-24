"""The guided first setup: GitHub, the repos to work on, where they are, and the accounts.

It is a page with a small server of its own, since no board can run before there is a config.
Each repo picked gets a personal config, so nothing is written into the repo. The process then
becomes the first repo's board, on the same port and with the same token.
"""

from __future__ import annotations

import shutil
import threading
import webbrowser
from http import HTTPStatus
from pathlib import Path
from types import SimpleNamespace
from typing import ClassVar

from . import accounts, agents, restart, server
from .accounts.sign_ins import SignIns
from .actions.accounts import account_action
from .actions.common import ActionError, ActionResult
from .providers import UnreadableState
from .repo_setup import WELCOME, RepoSetup, await_board, background, done, launcher


class Welcome(RepoSetup):
    """What the page shows, read in the background, and what it asks for."""

    def __init__(self, here: Path) -> None:
        super().__init__(here)
        self._reports: list[dict] | None = None
        self.sign_ins = SignIns()
        self.sign_ins.changed = self.read_accounts

    def start(self) -> None:
        """Reads everything the page pre-fills, each source by itself."""
        for read in (self.read_github, self.read_checkouts, self.read_accounts):
            background(read)

    def close(self) -> None:
        self.sign_ins.close()
        super().close()

    # -- reading -------------------------------------------------------------

    def read_accounts(self) -> None:
        try:
            listed = accounts.listed()
        except UnreadableState:
            listed = []
        reports = [accounts.check(account, limits=False) for account in listed]
        rows = [
            {
                "provider": report.account.provider,
                "id": report.account.id,
                "email": report.account.email,
                "plan": report.account.plan,
                "state": report.state,
                "error": report.error,
            }
            for report in reports
        ]
        with self._lock:
            self._reports = rows

    # -- the page ------------------------------------------------------------

    def snapshot(self) -> dict:
        with self._lock:
            reports = self._reports
        return {
            **super().snapshot(),
            "accounts": reports,
            "providers": [
                {
                    "id": p.id,
                    "label": p.label,
                    "api_plan": p.api_plan,
                    "installed": _installed(p),
                }
                for p in accounts.PROVIDERS.values()
            ],
            "sign_in": self.sign_ins.shown(),
        }

    # -- what the page asks for ----------------------------------------------

    def account(self, payload: dict) -> ActionResult:
        if payload.get("op") == "refresh":
            agents.forget()
            background(self.read_accounts)
            return done("checking the accounts again")
        if payload.get("op") not in ("add", "sign_in", "code", "cancel"):
            raise ActionError("unknown account action")
        if payload["op"] == "add":
            # The page offers an agent as soon as it is installed, before the cached answer expires.
            agents.forget()
        return account_action(SimpleNamespace(sign_ins=self.sign_ins), payload)

    def start_beside(self, payload: dict) -> ActionResult:
        """Starts a repo's board in a process of its own, if none runs, and opens it."""
        one, _ = self.checkout(payload.get("repo"))
        held = self.start_board(one)
        webbrowser.open(held["url"])
        return done(f"opened the board of {one.repo}")


def _installed(provider: accounts.Provider) -> bool:
    return shutil.which(provider.command()[0]) is not None


class WelcomeServer(server.LocalServer):
    """Serves the setup page. `folder` is where the board it becomes runs."""

    def __init__(self, address: tuple[str, int], welcome: Welcome, token: str) -> None:
        super().__init__(address, WelcomeHandler, WELCOME, token)
        self.welcome = welcome
        self.folder: Path | None = None


class WelcomeHandler(server.BoardHandler):
    page = server.WEB / "welcome.html"

    def _refused_feature(self, _route: str) -> bool:
        return False

    def _snapshot(self, _query: dict) -> None:
        self._json(HTTPStatus.OK, self.server.welcome.snapshot())

    def _healthz(self, _query: dict) -> None:
        self._json(HTTPStatus.OK, {"ok": True, "project": None})

    def _github(self, payload: dict) -> None:
        self._reply(self.server.welcome.github(payload))

    def _account(self, payload: dict) -> None:
        self._reply(self.server.welcome.account(payload))

    def _look(self, payload: dict) -> None:
        self._reply(self.server.welcome.look(payload))

    def _place(self, payload: dict) -> None:
        self._json(HTTPStatus.OK, self.server.welcome.place(payload))

    def _set_up(self, payload: dict) -> None:
        self._reply(self.server.welcome.set_up(payload))

    def _beside(self, payload: dict) -> None:
        self._reply(self.server.welcome.start_beside(payload))

    def _open(self, payload: dict) -> None:
        """Turns this process into the board of the repo in `payload`.

        The reply sets that board's cookie, so the page only has to load again. When a board
        of that repo already runs, the reply has its `url` and this process stays the setup.
        """
        one, path = self.server.welcome.checkout(payload.get("repo"))
        restart.preflight(launcher(), cwd=path)
        held = await_board(path, 0.0)
        if held is not None:
            body = {"ok": True, "message": f"{one.repo} has a running board", "url": held["url"]}
            self._json(HTTPStatus.OK, body)
            return
        with self.server.restart_lock:
            if self.server.restart is not None:
                raise ActionError("the board is already starting", HTTPStatus.SERVICE_UNAVAILABLE)
            self.server.folder = path
            port = str(self.server.server_address[1])
            argv = [*launcher(), "--no-open", "--port", port]
            self.server.restart = (argv, f"the board of {one.repo}")
        cookie = self._session_header(server.session_cookie_name(one.name))
        try:
            body = {"ok": True, "message": f"starting the board of {one.repo}"}
            self._json(HTTPStatus.OK, body, cookie)
        finally:
            threading.Thread(target=self.server.shutdown, daemon=True).start()

    GET_ROUTES: ClassVar[dict] = {
        "/": server.BoardHandler._page,
        "/api/welcome": _snapshot,
        "/api/healthz": _healthz,
    }
    POST_ROUTES: ClassVar[dict] = {
        "/api/clipboard": server.BoardHandler._clipboard,
        "/api/welcome/github": _github,
        "/api/welcome/account": _account,
        "/api/welcome/look": _look,
        "/api/welcome/place": _place,
        "/api/welcome/setup": _set_up,
        "/api/welcome/beside": _beside,
        "/api/welcome/open": _open,
    }
    RAW_POST_ROUTES: ClassVar[dict] = {}


def serve(port: int | None, token: str | None, here: Path) -> WelcomeServer:
    """Binds the setup page to loopback. The caller runs `serve_forever`. Raises `OSError`."""
    welcome = Welcome(here)
    secret = token or server.mint_token()
    httpd = server.bind(WELCOME, port, lambda address: WelcomeServer(address, welcome, secret))
    welcome.start()
    return httpd
