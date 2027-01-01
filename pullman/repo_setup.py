"""Setting a repo up on this machine: what GitHub lists, where each repo is checked out, and
the checkout, config and first start of the ones picked.

Each repo gets a personal config, so nothing is written into the repo.
"""

from __future__ import annotations

import contextlib
import hashlib
import json
import os
import re
import subprocess
import sys
import tempfile
import threading
import time
import tomllib
from collections.abc import Callable
from dataclasses import asdict, dataclass, field
from pathlib import Path

from . import agents, checkouts, commands, config, github_login, hosting, restart, state
from .actions.common import ActionError, ActionResult
from .providers import CommandFailed, run

# The name of the setup page's own server, which no board may take.
WELCOME = "welcome"
# An owner can hold an underscore: the logins of Enterprise Managed Users end in `_shortcode`.
REPO_RE = re.compile(r"[A-Za-z0-9_-]+/[A-Za-z0-9._-]+")
REPO_PAGES = 3
REPO_PAGE_SIZE = 100
MAX_PICKED = 20
CLONE_SECONDS = 1800.0
START_SECONDS = 60.0
# How old the list of repos may be when the page asks for it.
OFFER_SECONDS = 60.0
# The longest config of a repo that the page shows, in characters.
SETTINGS_MAX = 64 * 1024
REPO_QUERY = (
    "user/repos?affiliation=owner,collaborator,organization_member&sort=pushed"
    f"&per_page={REPO_PAGE_SIZE}&page="
)
REPO_FIELDS = (
    "[.[] | {repo: .full_name, private, archived, trunk: .default_branch, pushed_at: .pushed_at}]"
)

LOADING = "loading"
READY = "ready"
FAILED = "failed"
CLONING = "cloning"
STARTING = "starting"
UNDER_WAY = (CLONING, STARTING)


@dataclass
class Setup:
    """One repo being set up. `step` is `CLONING`, `STARTING`, `READY` or `FAILED`.

    A repo with a checkout at `path` already is `CLONING` too while its config is written, and
    is not `new`. `name` is its board's name, once it has one. `at` is when it was asked for.
    """

    repo: str
    path: str
    step: str
    new: bool = False
    error: str = ""
    name: str = ""
    on_bar: bool = True
    at: float = field(default_factory=time.time)


def shown(path: Path | str) -> str:
    """Returns `path` with the home folder as `~`."""
    home, text = str(Path.home()), str(path)
    return "~" + text[len(home) :] if text == home or text.startswith(home + os.sep) else text


class RepoSetup:
    """The repos a page offers, read in the background, and the ones it sets up."""

    def __init__(self, here: Path) -> None:
        self._here = here
        self._lock = threading.Lock()
        self._github: dict = {"state": LOADING}
        self._login: github_login.Login | None = None
        self._repos: dict = {"state": LOADING, "list": []}
        self._checkouts: list[checkouts.Checkout] | None = None
        main = checkouts.main_of(here)
        self._extra: tuple[Path, ...] = (main,) if main else ()
        self._setups: dict[str, Setup] = {}

    def close(self) -> None:
        if self._login is not None:
            self._login.cancel()

    # -- reading -------------------------------------------------------------

    def read_github(self) -> None:
        found = github_login.check()
        with self._lock:
            self._github = found
            if found["state"] == github_login.OK:
                self._repos = {"state": LOADING, "list": self._repos["list"]}
        if found["state"] == github_login.OK:
            self._read_repos()

    def _read_repos(self) -> None:
        listed: list[dict] = []
        try:
            for page in range(1, REPO_PAGES + 1):
                read = json.loads(run(["gh", "api", f"{REPO_QUERY}{page}", "--jq", REPO_FIELDS]))
                listed += read
                if len(read) < REPO_PAGE_SIZE:
                    break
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

    def snapshot(self) -> dict:
        with self._lock:
            github, login = dict(self._github), self._login
            repos, found = self._repos, self._checkouts
            setups = [asdict(one) for one in self._setups.values()]
        if login is not None:
            github = {"state": github_login.WAITING, "code": login.code, "url": login.url}
        return {
            "github": github,
            "repos": {**repos, "list": self._rows(repos["list"], found or [])},
            "looked": found is not None,
            "base": shown(checkouts.usual_folder(found or [])),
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
            return done("stopped the login")
        if op == "refresh":
            background(self.read_github)
            return done("asking GitHub again")
        if op != "login":
            raise ActionError("unknown GitHub action")
        with self._lock:
            if self._login is not None:
                return done("a login is already waiting")
            login = self._login = github_login.Login()
        background(lambda: self._log_in(login))
        return done("asked GitHub for a code")

    def _log_in(self, login: github_login.Login) -> None:
        logged_in = login.run()
        if logged_in:
            self.read_github()
        with self._lock:
            if self._login is not login:
                return
            self._login = None
            if not logged_in:
                self._github = {"state": github_login.OUT, "error": login.error}

    def look(self, payload: dict) -> ActionResult:
        """Also looks for checkouts in the folder the page names."""
        folder = _folder(payload.get("path"))
        if not folder.is_dir():
            raise ActionError(f"{shown(folder)} is not a folder", 409)
        before = len(self._checkouts or [])
        self._extra = (*self._extra, folder)
        self.read_checkouts()
        more = len(self._checkouts or []) - before
        return done(f"found {more} more checkout{'' if more == 1 else 's'} there")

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
                setups[repo] = Setup(repo, str(path), CLONING, new)
                started.append((setups[repo], path))
            self._setups = setups
        if started:
            background(lambda: [self._set_up_one(*job) for job in started])
        return done("setting up")

    def _set_up_one(self, one: Setup, path: Path) -> None:
        try:
            if one.new:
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
            serves = {repo.lower()}
            if held.resolve() == (path / config.DEFAULT_FILENAME).resolve():
                # The config a fork brings can name the repo it was forked from.
                serves.update(map(str.lower, checkouts.repos_of(path)))
            if cfg.repo_root.resolve() != path.resolve() or (
                cfg.github is not None and cfg.github.repo.lower() not in serves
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

    def start_board(self, one: Setup) -> dict:
        """Starts the repo's board in a process of its own, if none runs, and returns its lock."""
        path = Path(one.path)
        held = await_board(path, 0.0)
        if held is None:
            proc = subprocess.Popen(  # noqa: S603 - this Pullman, on an argv list
                [*launcher(), "--no-open"],
                cwd=path,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                start_new_session=True,
            )
            # Reaps the board whenever it exits, since this process can outlive it.
            background(proc.wait)
            held = await_board(path, START_SECONDS)
        if held is None:
            raise ActionError(f"the board of {one.repo} did not start. Run `pullman` there", 409)
        return held


class RepoAdder(RepoSetup):
    """Adds repos to a Pullman that runs already, and starts the board of each.

    A folder has one board, so a checkout with a board is in Pullman already. A repo's own config
    can run commands, so the page shows it before anything is checked out, and `add` takes only
    the config the user saw.
    """

    def __init__(self, here: Path, board: str) -> None:
        super().__init__(here)
        self._board = board
        self._read_at: float | None = None
        self._reading = False

    def offer(self) -> dict:
        """Returns what the page can add, and reads it again where the last reading is old.

        `added` names the repos that are in Pullman, in lower case. `reading` says that a read
        still runs, so the page has to ask again.
        """
        now = time.monotonic()
        with self._lock:
            old = self._read_at is None or now - self._read_at > OFFER_SECONDS
            if old and not self._reading:
                self._read_at, self._reading = now, True
                background(self._read_again)
            # Before the snapshot, so a read that ends in between is asked about once more.
            reading = self._reading
        added = {repo.lower() for board in _boards() for repo in _served(board)}
        return {**self.snapshot(), "reading": reading, "added": sorted(added)}

    def _rows(self, listed: list[dict], found: list[checkouts.Checkout]) -> list[dict]:
        """Offers no checkout that has a board, also not for the repo it was forked from."""
        return super()._rows(listed, [one for one in found if not _has_board(one.path)])

    def _read_again(self) -> None:
        try:
            self.read_checkouts()
            self.read_github()
        finally:
            self._reading = False

    def refresh(self) -> ActionResult:
        """Has the next `offer` read everything again."""
        self._read_at = None
        return done("asking GitHub again")

    def adding(self) -> list[dict]:
        """Returns each repo added since the board started, with how far it got."""
        with self._lock:
            return [{**asdict(one), "path": shown(one.path)} for one in self._setups.values()]

    def busy(self) -> bool:
        return any(one["step"] in UNDER_WAY for one in self.adding())

    def place(self, payload: dict) -> dict:
        """Returns the folder a repo would use, and the `settings` in the config it brings.

        Without a repo, it is the one checked out in the folder. `seen` stands for the settings
        when the page asks to add the repo.
        """
        folder = _folder(payload.get("path"))
        repo = _repo(payload["repo"]) if payload.get("repo") else None
        if repo is None:
            repo, folder = _checked_out(folder)
        path, new = self._free_place(repo, folder)
        text = _settings_on_github(repo) if new else _settings_in(path)
        return {
            "ok": True,
            "repo": repo,
            "path": shown(path),
            "new": new,
            "settings": text,
            "seen": _seen(text),
        }

    def _free_place(self, repo: str, folder: Path) -> tuple[Path, bool]:
        path, new = _placed(repo, folder)
        if _has_board(path):
            raise ActionError(f"{shown(path)} is in Pullman already", 409)
        return path, new

    def add(self, payload: dict) -> ActionResult:
        """Starts adding a repo, whose settings the user has `seen`.

        `on_bar` says that it gets a tab that stays.
        """
        repo, seen = _repo(payload.get("repo")), payload.get("seen")
        path, new = self._free_place(repo, _folder(payload.get("path")))
        on_bar = payload.get("on_bar") is not False
        with self._lock:
            for held in self._setups.values():
                same = held.repo.lower() == repo.lower() or held.path == str(path)
                if same and held.step in UNDER_WAY:
                    raise ActionError(f"{held.repo} is already being added", 409)
            one = self._setups[repo] = Setup(repo, str(path), CLONING, new, on_bar=on_bar)
        background(lambda: self._add_one(one, path, seen))
        return done(f"adding {repo}")

    def drop(self, payload: dict) -> ActionResult:
        """Forgets a repo that could not be added."""
        repo = _repo(payload.get("repo"))
        with self._lock:
            if repo in self._setups and self._setups[repo].step == FAILED:
                del self._setups[repo]
        return done(f"{repo} was not added")

    def _add_one(self, one: Setup, path: Path, seen: object) -> None:
        try:
            if one.new:
                _clone(one.repo, path)
            # Before the config is read for anything else.
            if _seen(_settings_in(path)) != seen:
                raise RuntimeError("its settings are not the ones you were shown. Look again")
            one.name = self._configure(one.repo, path)
            _refuse_other_state(path)
            one.step = STARTING
            self.start_board(one)
            self._show(one.name, one.on_bar)
        except Exception as exc:  # noqa: BLE001 - a repo left under way could not be tried again
            one.error = str(exc) or type(exc).__name__
            one.step = FAILED
        else:
            one.step = READY

    def _show(self, name: str, on_bar: bool) -> None:
        """Puts the new board on the host's bar, or gives it a tab for now."""
        url = hosting.host_url()
        if url is None:
            return
        asks = [("/host/api/hidden", {"name": name, "hidden": not on_bar})]
        if not on_bar:
            asks.append(("/host/api/peek", {"peek": {"name": name, "from": self._board}}))
        for route, body in asks:
            ok, said, _ = commands.post(url, route, body)
            if not ok:
                raise RuntimeError(f"{name} runs, but its tab could not be set: {said}")


def _checked_out(folder: Path) -> tuple[str, Path]:
    """Returns the repo of the checkout `folder` is in, and that checkout."""
    # `main_of` also takes a folder that is gone, which here is a typo below a checkout.
    main = checkouts.main_of(folder) if folder.is_dir() else None
    repos = checkouts.repos_of(main) if main else ()
    if main is None or not repos:
        raise ActionError(f"{shown(folder)} is not a checkout of a GitHub repo", 409)
    return repos[0], main


def _has_board(path: Path) -> bool:
    return any(_same_folder(board["root"], path) for board in _boards())


def _boards() -> list[dict]:
    """Returns what `board.lock` says of each board, running or not, whose checkout is there."""
    held = []
    for lock in state.state_root().glob(f"*/{state.LOCK_FILE}"):
        with contextlib.suppress(OSError, ValueError):
            held.append(state.last_record(lock.parent))
    return [one for one in held if isinstance(one.get("root"), str) and os.path.isdir(one["root"])]


def _served(board: dict) -> list[str]:
    """Returns the repos a board stands for: the one it serves and its checkout's `origin`."""
    repos = [board.get("repo"), *checkouts.repos_of(Path(board["root"]))[:1]]
    return [repo for repo in repos if isinstance(repo, str)]


def _same_folder(one: Path | str, other: Path | str) -> bool:
    """Whether both exist and are one folder, also on a file system that ignores case."""
    try:
        return os.path.samefile(one, other)
    except OSError:
        return False


def _seen(text: str) -> str:
    return hashlib.sha256(text.encode()).hexdigest()


def _settings_in(path: Path) -> str:
    """Returns the text of the config the checkout at `path` brings, "" when it brings none."""
    return _short(agents.config_bytes(path / config.DEFAULT_FILENAME), path)


def _settings_on_github(repo: str) -> str:
    """Returns the text of the config `repo` would bring, before it is checked out."""
    route = f"repos/{repo}/contents/{config.DEFAULT_FILENAME}"
    try:
        text = run(
            ["gh", "api", route, "-H", "Accept: application/vnd.github.raw+json"], exact=True
        )
    except CommandFailed as exc:
        if "HTTP 404" in str(exc):
            return ""
        raise ActionError(f"GitHub did not say which settings it brings: {exc}", 409) from exc
    return _short(text.encode(), repo)


def _short(data: bytes | None, where: Path | str) -> str:
    text = None if data is None else data.decode("utf-8", "replace")
    if text is None or len(text) > SETTINGS_MAX:
        name = f"the {config.DEFAULT_FILENAME} of {shown(where)}"
        raise ActionError(f"{name} is too long to show. Run `pullman` in its checkout", 409)
    return text


def _refuse_other_state(path: Path) -> None:
    """Raises `RuntimeError` when the board of `path` would share or hide its state.

    Two checkouts can name the same board. The host lists only the boards under the state root.
    """
    cfg = config.load(None, path)
    if cfg.state_dir.resolve() != state.default_dir(cfg.name).resolve():
        raise RuntimeError(
            f"its config keeps the board's state in {shown(cfg.state_dir)}, where the tab bar does"
            f" not find it. Run `pullman` in {shown(path)} instead"
        )
    root = state.last_root(cfg.name)
    if root and os.path.isdir(root) and not _same_folder(root, path):
        raise RuntimeError(f"the board {cfg.name} already serves {shown(root)}")


def done(message: str) -> ActionResult:
    return ActionResult(True, 0, message, [])


def background(work: Callable[[], object]) -> None:
    threading.Thread(target=work, name="repo-setup", daemon=True).start()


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
            return folder.resolve(), True
        if not folder.is_dir():
            raise ActionError(f"{shown(folder)} is not a folder", 409)
        if not any(folder.iterdir()):
            return folder.resolve(), True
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
        argv = ["gh", "repo", "clone", repo, str(made), "--", "--quiet"]
        try:
            run(argv, timeout=CLONE_SECONDS, env=env)
        except CommandFailed as exc:
            raise RuntimeError(str(exc).removeprefix("gh repo clone: ")) from exc
        url = run(["git", "-C", str(made), "remote", "get-url", "origin"]).strip()
        if url.startswith("https://github.com/"):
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
        if found not in taken and found != WELCOME and root in (None, str(path)):
            return found
    raise RuntimeError(f"no board name is free for {repo}")


def await_board(path: Path, seconds: float) -> dict | None:
    """Returns the lock of the board serving the repo at `path`, or None after `seconds`."""
    cfg = config.load(None, path)
    return commands.await_board(cfg.state_dir, time.monotonic() + seconds)


def launcher() -> list[str]:
    """Returns the command that runs this Pullman from any folder.

    Not the words it was launched with, which can be relative to the folder it started in.
    It runs in the repo's folder, and `-P` keeps the modules there from being imported.
    """
    home = restart.launch_home()
    if (home / "__main__.py").is_file():
        return restart.launcher(home)
    return [sys.executable, "-P", "-m", "pullman"]
