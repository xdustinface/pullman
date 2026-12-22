"""The guided first setup: GitHub, the repos to work on, where they are, and the accounts.

It is a page with a small server of its own, since no board can run before there is a config.
Each repo picked gets a personal config, so nothing is written into the repo. The process then
becomes the first repo's board, on the same port and with the same token.
"""

from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import tomllib
import webbrowser
from collections.abc import Callable
from dataclasses import asdict, dataclass
from http import HTTPStatus
from pathlib import Path
from types import SimpleNamespace
from typing import ClassVar

from . import (
    accounts,
    agents,
    checkouts,
    commands,
    config,
    github_app,
    github_login,
    restart,
    server,
    state,
)
from .accounts.sign_ins import SignIns
from .actions.accounts import account_action
from .actions.common import ActionError, ActionResult
from .providers import CommandFailed, UnreadableState, run

# Names the page's cookie and picks its port, as a board's name does.
NAME = "welcome"
# An owner can hold an underscore: the logins of Enterprise Managed Users end in `_shortcode`.
REPO_RE = re.compile(r"[A-Za-z0-9_-]+/[A-Za-z0-9._-]+")
REPO_PAGES = 3
REPO_PAGE_SIZE = 100
MAX_PICKED = 20
CLONE_SECONDS = 1800.0
START_SECONDS = 60.0
REPO_QUERY = "user/repos?affiliation=owner,collaborator,organization_member&sort=pushed&"
REPO_FIELDS = (
    "[.[] | {repo: .full_name, private, archived, trunk: .default_branch, pushed_at: .pushed_at}]"
)

LOADING = "loading"
READY = "ready"
FAILED = "failed"
CLONING = "cloning"


@dataclass
class Setup:
    """One repo being set up. `step` is `CLONING`, `READY` or `FAILED`, with the `error`."""

    repo: str
    path: str
    step: str
    error: str = ""
    name: str = ""


def shown(path: Path | str) -> str:
    """Returns `path` with the home folder as `~`."""
    home, text = str(Path.home()), str(path)
    return "~" + text[len(home) :] if text == home or text.startswith(home + os.sep) else text


def _pages(query: str, fields: str):
    for page in range(1, REPO_PAGES + 1):
        endpoint = f"{query}per_page={REPO_PAGE_SIZE}&page={page}"
        rows = json.loads(run(["gh", "api", endpoint, "--jq", fields]))
        yield from rows
        if len(rows) < REPO_PAGE_SIZE:
            return


class Welcome:
    """What the page shows, read in the background, and what it asks for."""

    def __init__(self, here: Path) -> None:
        self._here = here
        self._lock = threading.Lock()
        self._github: dict = {"state": LOADING}
        self._login: github_login.Login | github_app.Login | None = None
        self._cli = False
        self._repos: dict = {"state": LOADING, "list": []}
        self._checkouts: list[checkouts.Checkout] | None = None
        main = checkouts.main_of(here)
        self._extra: tuple[Path, ...] = (main,) if main else ()
        self._reports: list[dict] | None = None
        self._setups: dict[str, Setup] = {}
        self.sign_ins = SignIns()
        self.sign_ins.changed = self.read_accounts

    def start(self) -> None:
        """Reads everything the page pre-fills, each source by itself."""
        for read in (self.read_github, self.read_checkouts, self.read_accounts):
            _background(read)

    def close(self) -> None:
        self.sign_ins.close()
        if self._login is not None:
            self._login.cancel()

    # -- reading -------------------------------------------------------------

    def read_github(self) -> None:
        try:
            app = github_app.registration()
            if app and not self._cli and not github_app.active() and shutil.which("gh"):
                found = {"state": "choose", "app": app.slug}
            else:
                found = github_login.check()
                if app and github_app.active():
                    found.update(app=app.slug, selected=True)
        except RuntimeError as exc:
            found = {"state": github_login.ERROR, "error": str(exc)}
        with self._lock:
            self._github = found
            if found["state"] == github_login.OK:
                self._repos = {"state": LOADING, "list": []}
        if found["state"] == github_login.OK:
            self._read_repos()

    def _read_repos(self) -> None:
        listed: list[dict] = []
        try:
            if github_app.active():
                app = github_app.registration()
                fields = "[.installations[] | {id, app_slug}]"
                for installation in _pages("user/installations?", fields):
                    if not app or installation.get("app_slug") != app.slug:
                        raise ValueError("Check that the GitHub App slug matches its client ID.")
                    number = installation.get("id")
                    if type(number) is not int:
                        raise ValueError("Unexpected GitHub installation ID")
                    endpoint = f"user/installations/{number}/repositories?"
                    listed.extend(_pages(endpoint, ".repositories | " + REPO_FIELDS))
                listed.sort(key=lambda row: row["pushed_at"] or "", reverse=True)
            else:
                listed.extend(_pages(REPO_QUERY, REPO_FIELDS))
        except (RuntimeError, ValueError) as exc:
            with self._lock:
                self._repos = {"state": FAILED, "list": listed, "error": str(exc)}
            return
        with self._lock:
            self._repos = {"state": READY, "list": listed}

    def read_checkouts(self) -> None:
        found = checkouts.scan(self._extra)
        with self._lock:
            self._checkouts = found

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
            github, login = dict(self._github), self._login
            repos, found = self._repos, self._checkouts
            reports, setups = self._reports, [asdict(one) for one in self._setups.values()]
        if login is not None:
            github = {"state": github_login.WAITING, "code": login.code, "url": login.url}
            if isinstance(login, github_app.Login):
                github["app"] = login.app.slug
        return {
            "github": github,
            "repos": {**repos, "list": self._rows(repos["list"], found or [])},
            "looked": found is not None,
            "base": shown(checkouts.usual_folder(found or [])),
            "accounts": reports,
            "providers": [
                {"id": p.id, "label": p.label, "installed": _installed(p)}
                for p in accounts.PROVIDERS.values()
            ],
            "sign_in": self.sign_ins.shown(),
            "setups": [{**one, "path": shown(one["path"])} for one in setups],
        }

    def _rows(self, listed: list[dict], found: list[checkouts.Checkout]) -> list[dict]:
        """Returns the repos to pick from, with where each is on this machine.

        A checkout of a repo GitHub did not list is offered too, such as one the user only
        sends pull requests to from a fork, or the one Pullman was started in.
        """
        here = checkouts.main_of(self._here)
        at: dict[str, list[checkouts.Checkout]] = {}
        for checkout in found:
            for repo in checkout.repos:
                at.setdefault(repo.lower(), []).append(checkout)
        known = {entry["repo"].lower() for entry in listed}
        # In app mode only enrich installation rows with paths from this machine.
        if self._github.get("app"):
            found = []
        others = {
            c.repos[0].lower(): {
                "repo": c.repos[0],
                "private": False,
                "archived": False,
                "pushed_at": None,
            }
            for c in found
            if (c.sessions or c.path == here) and not known & {repo.lower() for repo in c.repos}
        }
        return [
            {
                "repo": entry["repo"],
                "private": entry["private"],
                "pushed_at": entry["pushed_at"],
                "here": any(c.path == here for c in places),
                "sessions": sum(c.sessions for c in places),
                "at": [shown(c.path) for c in places],
            }
            for entry in (*listed, *others.values())
            if not entry["archived"]
            for places in (at.get(entry["repo"].lower(), []),)
        ]

    # -- what the page asks for ----------------------------------------------

    def github(self, payload: dict) -> ActionResult:
        op = payload.get("op")
        if op == "cancel":
            login, self._login = self._login, None
            if login is not None:
                login.cancel()
            return _done("stopped the login")
        if op == "cli":
            if github_app.active() or self._login:
                raise ActionError("A GitHub App connection is already active.", 409)
            self._cli = True
            _background(self.read_github)
            return _done("checking the GitHub CLI")
        if op == "refresh":
            _background(self.read_github)
            return _done("asking GitHub again")
        if op not in ("login", "app"):
            raise ActionError("unknown GitHub action")
        with self._lock:
            if self._login is not None:
                return _done("a login is already waiting")
            if op == "app":
                app = github_app.registration()
                if not app:
                    raise ActionError("No GitHub App configured")
                login = github_app.Login(app)
            elif github_app.active():
                raise ActionError("A GitHub App connection is already active.", 409)
            else:
                login = github_login.Login()
            self._login = login
        _background(lambda: self._log_in(login))
        return _done("asked GitHub for a code")

    def _log_in(self, login: github_login.Login | github_app.Login) -> None:
        logged_in = login.run()
        if logged_in:
            self.read_github()
        with self._lock:
            if self._login is not login:
                return
            self._login = None
            if not logged_in:
                if isinstance(login, github_app.Login):
                    self._github["error"] = login.error
                else:
                    self._github = {"state": github_login.OUT, "error": login.error}

    def account(self, payload: dict) -> ActionResult:
        if payload.get("op") == "refresh":
            agents.forget()
            _background(self.read_accounts)
            return _done("checking the accounts again")
        if payload.get("op") not in ("add", "sign_in", "code", "cancel"):
            raise ActionError("unknown account action")
        if payload["op"] == "add":
            # The page offers an agent as soon as it is installed, before the cached answer expires.
            agents.forget()
        return account_action(SimpleNamespace(sign_ins=self.sign_ins), payload)

    def look(self, payload: dict) -> ActionResult:
        """Also looks for checkouts in the folder the page names."""
        folder = _folder(payload.get("path"))
        if not folder.is_dir():
            raise ActionError(f"{shown(folder)} is not a folder", 409)
        before = len(self._checkouts or [])
        self._extra = (*self._extra, folder)
        self.read_checkouts()
        more = len(self._checkouts or []) - before
        return _done(f"found {more} more checkout{'' if more == 1 else 's'} there")

    def place(self, payload: dict) -> dict:
        """Returns the folder a repo would use when the page asks for `path`."""
        repo = _repo(payload.get("repo"))
        path, new = _placed(repo, _folder(payload.get("path")))
        return {"ok": True, "path": shown(path), "new": new}

    def set_up(self, payload: dict) -> ActionResult:
        """Starts setting up every repo in `payload`. One already set up is left as it is."""
        wanted = payload.get("repos")
        if not isinstance(wanted, list) or not 0 < len(wanted) <= MAX_PICKED:
            raise ActionError(f"pick between 1 and {MAX_PICKED} repos")
        placed = []
        for entry in wanted:
            if not isinstance(entry, dict):
                raise ActionError("each repo needs its name and folder")
            repo = _repo(entry.get("repo"))
            if github_app.active() and not any(
                row["repo"] == repo and not row["archived"] for row in self._repos["list"]
            ):
                raise ActionError("Choose a repository listed by the GitHub App.", 409)
            placed.append((repo, *_placed(repo, _folder(entry.get("path")))))
        if len({path for _, path, _ in placed}) < len(placed):
            raise ActionError("two repos cannot share one folder", 409)
        started = []
        with self._lock:
            setups: dict[str, Setup] = {}
            for repo, path, new in placed:
                held = self._setups.get(repo)
                if held is not None and held.step != FAILED:
                    if held.path == str(path):
                        setups[repo] = held
                        continue
                    if held.step == CLONING:
                        raise ActionError(f"{repo} is still being checked out", 409)
                setups[repo] = Setup(repo, str(path), CLONING)
                started.append((setups[repo], path, new))
            self._setups = setups
        if started:
            _background(lambda: [self._set_up_one(*job) for job in started])
        return _done("setting up")

    def _set_up_one(self, one: Setup, path: Path, new: bool) -> None:
        try:
            if new:
                _clone(one.repo, path)
            one.name = self._configure(one.repo, path)
        except (RuntimeError, OSError, config.ConfigError) as exc:
            one.error = str(exc)
            one.step = FAILED
        else:
            one.step = READY

    def _configure(self, repo: str, path: Path) -> str:
        """Writes the personal config of the checkout at `path`, unless it has one.

        Returns the board's name. Raises `RuntimeError` when a config there is for another repo.
        """
        held = commands.config_read(path)
        if held is not None:
            cfg = config.load(None, path)
            if cfg.repo_root.resolve() != path.resolve() or (
                cfg.github is not None and cfg.github.repo.lower() != repo.lower()
            ):
                raise RuntimeError(
                    f"{shown(held)} already sets up another repo named like this one"
                )
            return cfg.name
        target = Path(os.path.expanduser(config.USER_CONFIG_DIR)) / f"{path.name}.toml"
        taken = {one.name for one in self._setups.values() if one.name}
        taken |= _configured_names(target.parent)
        name = _free_name(repo, path, taken)
        text = commands.config_text(
            name,
            repo,
            self._trunk(repo, path),
            commands.DEFAULT_MODE,
            commands.plugin_installed(path) is True,
        )
        config.parse(text.encode(), target, path, repo=path)
        target.parent.mkdir(parents=True, exist_ok=True)
        # Never over a file that appeared meanwhile.
        with target.open("x") as out:
            out.write(text)
        return name

    def _trunk(self, repo: str, path: Path) -> str:
        with self._lock:
            listed = self._repos["list"]
        known = next((e["trunk"] for e in listed if e["repo"].lower() == repo.lower()), "")
        return known or commands.github_of(path)[1]

    def checkout(self, repo: object) -> tuple[Setup, Path]:
        """Returns a repo that is set up, with its folder. Raises `ActionError`."""
        one = self._setups.get(_repo(repo))
        if one is None or one.step != READY:
            raise ActionError("that repo is not set up yet", 409)
        return one, Path(one.path)

    def start_beside(self, payload: dict) -> ActionResult:
        """Starts a repo's board in a process of its own, if none runs, and opens it."""
        one, path = self.checkout(payload.get("repo"))
        held = _await(path, 0.0)
        if held is None:
            subprocess.Popen(  # noqa: S603 - this Pullman, on an argv list
                [*launcher(), "--no-open"],
                cwd=path,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                start_new_session=True,
            )
            held = _await(path, START_SECONDS)
        if held is None:
            raise ActionError(f"the board of {one.repo} did not start. Run `pullman` there", 409)
        webbrowser.open(held["url"])
        return _done(f"opened the board of {one.repo}")


def _done(message: str) -> ActionResult:
    return ActionResult(True, 0, message, [])


def _background(work: Callable[[], object]) -> None:
    threading.Thread(target=work, name="welcome", daemon=True).start()


def _installed(provider: accounts.Provider) -> bool:
    return shutil.which(provider.command()[0]) is not None


def _repo(value: object) -> str:
    if not isinstance(value, str) or not REPO_RE.fullmatch(value):
        raise ActionError("that is not a repo's owner/name")
    return value


def _folder(value: object) -> Path:
    text = value.strip() if isinstance(value, str) else ""
    path = Path(os.path.expanduser(text))
    if not text or not text.isprintable() or not path.is_absolute():
        raise ActionError("the folder must be a full path, such as ~/code")
    return Path(os.path.normpath(path))


def _placed(repo: str, path: Path) -> tuple[Path, bool]:
    """Returns where `repo` goes when asked for `path`, and whether it has to be checked out.

    A folder that holds other things gets the checkout in a folder of its own inside.
    """
    inside = path / repo.split("/")[1]
    for folder in (path, inside):
        if (folder / ".git").exists():
            main = checkouts.main_of(folder)
            if main is None or repo.lower() not in map(str.lower, checkouts.repos_of(main)):
                raise ActionError(f"{shown(folder)} is a checkout of something else", 409)
            return main.resolve(), False
        if not folder.exists():
            return folder, True
        if not folder.is_dir():
            raise ActionError(f"{shown(folder)} is not a folder", 409)
        if not any(folder.iterdir()):
            return folder, True
    raise ActionError(f"{shown(inside)} already holds something else", 409)


def _clone(repo: str, path: Path) -> None:
    """Checks `repo` out at `path`, where nothing shows up until the checkout is complete.

    A clone that timed out leaves `git` running, and a half-made checkout at `path` would be
    taken for a finished one.
    """
    path = path.resolve()
    path.parent.mkdir(parents=True, exist_ok=True)
    # Nobody can answer a question in the background, so git must fail instead of asking.
    env = {"GIT_TERMINAL_PROMPT": "0"}
    if not os.environ.get("GIT_SSH_COMMAND"):
        env["GIT_SSH_COMMAND"] = "ssh -oBatchMode=yes"
    with tempfile.TemporaryDirectory(
        dir=path.parent, prefix=f".{path.name}.", ignore_cleanup_errors=True
    ) as tmp:
        made = Path(tmp) / path.name
        scoped = github_app.active()
        if scoped:
            # Restrict authentication to this HTTPS clone. Never persist a helper
            # that could subsequently use a different login.
            argv = [
                "git",
                "-c",
                "credential.helper=",
                "-c",
                "credential.https://github.com.helper=!gh auth git-credential",
                "clone",
                "--quiet",
                f"https://github.com/{repo}.git",
                str(made),
            ]
        else:
            argv = ["gh", "repo", "clone", repo, str(made), "--", "--quiet"]
        try:
            run(argv, timeout=CLONE_SECONDS, env=env, github_auth=scoped)
        except CommandFailed as exc:
            raise RuntimeError(str(exc).removeprefix("gh repo clone: ")) from exc
        url = run(["git", "-C", str(made), "remote", "get-url", "origin"]).strip()
        if not scoped and url.startswith("https://github.com/"):
            # Only in this checkout, so a push from it works where git knows no other login.
            key = "credential.https://github.com.helper"
            run(["git", "-C", str(made), "config", "--add", key, "!gh auth git-credential"])
        made.rename(path)


def _configured_names(folder: Path) -> set[str]:
    """Returns the board names the personal configs in `folder` use, started or not."""
    names = set()
    for path in folder.glob("*.toml"):
        try:
            names.add(str(tomllib.loads(path.read_text("utf-8")).get("name") or path.stem))
        except (OSError, ValueError):
            continue
    return names


def _free_name(repo: str, path: Path, taken: set[str]) -> str:
    """Returns a board name no other repo's board has, since boards of one name share a state."""
    owner, name = repo.split("/")
    for wanted in (name, f"{owner}-{name}", *(f"{name}-{n}" for n in range(2, 100))):
        found = commands.board_name(wanted)
        root = state.last_root(found)
        if found not in taken and found != NAME and root in (None, str(path)):
            return found
    raise RuntimeError(f"no board name is free for {repo}")


def _await(path: Path, seconds: float) -> dict | None:
    """Returns the lock of the board serving the repo at `path`, or None after `seconds`."""
    cfg = config.load(None, path)
    return commands.await_board(cfg.state_dir, time.monotonic() + seconds)


def launcher() -> list[str]:
    """Returns the command that runs this Pullman from any folder.

    Not the words it was launched with, which can be relative to the folder it started in.
    It runs in the repo's folder, and `-P` keeps the modules there from being imported.
    """
    home = restart.home()
    if (home / "__main__.py").is_file():
        return restart.launcher(home)
    return [sys.executable, "-P", "-m", "pullman"]


class WelcomeServer(server.LocalServer):
    """Serves the setup page. `folder` is where the board it becomes runs."""

    def __init__(self, address: tuple[str, int], welcome: Welcome, token: str) -> None:
        super().__init__(address, WelcomeHandler, NAME, token)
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
        held = _await(path, 0.0)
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
    httpd = server.bind(NAME, port, lambda address: WelcomeServer(address, welcome, secret))
    welcome.start()
    return httpd
