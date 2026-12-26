"""Setting a repo up on this machine: what GitHub lists, where each repo is checked out, and
the checkout, config and first start of the ones picked.

Each repo gets a personal config, so nothing is written into the repo.
"""

from __future__ import annotations

import json
import os
import re
import subprocess
import sys
import tempfile
import threading
import time
import tomllib
from collections.abc import Callable, Iterator
from dataclasses import asdict, dataclass, field
from pathlib import Path

from . import checkouts, commands, config, github_login, hosting, restart, state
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
ASKING = "asking"
STARTING = "starting"
UNDER_WAY = (CLONING, ASKING, STARTING)


@dataclass
class Setup:
    """One repo being set up. `step` is `CLONING`, `ASKING`, `STARTING`, `READY` or `FAILED`.

    A repo with a checkout at `path` already is `CLONING` too while its config is written, and
    is not `new`. `name` is its board's name, once it has one. `at` is when it was asked for.
    While it is `ASKING`, `settings` holds what its own config sets, and its board starts only
    once the user agrees.
    """

    repo: str
    path: str
    step: str
    new: bool = False
    error: str = ""
    name: str = ""
    on_bar: bool = True
    settings: list[dict[str, str]] = field(default_factory=list)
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
        sends pull requests to from a fork, or the one Pullman was started in. A checkout set up
        for a fork is not offered for the repo it was forked from.
        """
        here = checkouts.main_of(self._here)
        boards = _board_roots()
        at: dict[str, list[checkouts.Checkout]] = {}
        for checkout in found:
            for repo in checkout.repos:
                if _other_board(repo, checkout.path, boards) is None:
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
            # Before the reading starts, so a page that asks next waits for its answer.
            with self._lock:
                self._github = {"state": LOADING}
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
            self._prepare(one, path)
        except Exception as exc:  # noqa: BLE001 - see `_fail`
            _fail(one, exc)
        else:
            one.step = READY

    def _prepare(self, one: Setup, path: Path) -> None:
        # No earlier board ran for a checkout that Pullman is about to make.
        repos = () if one.new else checkouts.repos_of(path)
        _refuse_running(path, repos)
        if one.new:
            _clone(one.repo, path)
        _forget_boards(path, repos)
        self._name(one, path)

    def _name(self, one: Setup, path: Path) -> None:
        """Gives `one` the name its config sets. Raises when no board can run with that config."""
        one.name = self._configure(one.repo, path)

    def _configure(self, repo: str, path: Path) -> str:
        """Writes the personal config of the checkout at `path`, unless it has one.

        Returns the board's name. Raises `RuntimeError` when a config there is for another repo,
        or when its board has another checkout, since the two would share their sessions. Also
        raises it when the personal config would be the machine's own file, or would be read as
        the personal settings of another board, and when that of another checkout would be read as
        the ones of this board.
        """
        own = path / config.DEFAULT_FILENAME
        held = commands.config_read(path)
        if held is not None:
            _refuse_large_config(path)
            if held.resolve() == own.resolve():
                _refuse_taken_personal(path)
            cfg = config.load(None, path)
            self._refuse_config(cfg, path)
            root = state.last_root(cfg.name, cfg.state_dir)
            repos = {repo.lower()}
            remotes = [name.lower() for name in checkouts.repos_of(path)]
            # A personal config is found by the folder's name alone, so until its board ran here
            # it can be the one of the repo this one was forked from.
            ours = held.resolve() == own.resolve() or (root and _same_folder(root, path))
            # A fork's config can name the repo it was forked from. The other way round, the
            # board of the fork does not serve the repo it was forked from.
            if ours and repo.lower() not in remotes[1:]:
                repos.update(remotes)
            if cfg.repo_root.resolve() != path.resolve() or (
                cfg.github is not None and cfg.github.repo.lower() not in repos
            ):
                raise RuntimeError(
                    f"{shown(held)} already sets up another repo named like this one"
                )
            # A checkout that was moved keeps its board.
            if root and os.path.isdir(root) and not _same_folder(root, path):
                raise RuntimeError(f"the board {cfg.name} already serves {shown(root)}")
            return cfg.name
        if path.name.casefold() == config.MACHINE_NAME:
            raise RuntimeError(
                f"{shown(path)} cannot be set up, since its config would be the machine's own file,"
                f" {config.USER_CONFIG_DIR / config.MACHINE_FILE}. Use a folder with another name"
            )
        # That board's own config gets `<board name>.toml` merged over it, which may not set `name`.
        root = state.last_root(path.name)
        if not root or not (Path(root) / config.DEFAULT_FILENAME).is_file():
            root = self._checkout_named(path)
        if root:
            raise RuntimeError(
                f"{shown(path)} cannot be set up, since its config file would be read as the"
                f" personal settings of the board {path.name} in {shown(root)}."
                " Use a folder with another name"
            )
        target = _personal_config(path.name)
        with self._lock:
            taken = {one.name for one in self._setups.values() if one.name}
        taken |= _configured_names(target.parent)
        taken |= {named for _, named in self._own_names()}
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

    def _refuse_config(self, cfg: config.BoardConfig, path: Path) -> None:
        """Lets a subclass refuse `cfg` with a `RuntimeError`, before its state folder is read."""

    def _checkout_named(self, path: Path) -> Path | None:
        """Returns another checkout whose own config names its board like the folder `path`."""
        for other, name in self._own_names():
            # Some file systems ignore case, so `Tools.toml` can be read for the board `tools`.
            if name.casefold() == path.name.casefold() and not _same_folder(other, path):
                return other
        return None

    def _own_names(self) -> Iterator[tuple[Path, str]]:
        """Yields each known checkout that has a config of its own, with its board's name.

        Finds boards that never ran, which `state.last_root` does not know.
        """
        with self._lock:
            known = [Path(one.path) for one in self._setups.values()]
            known += [checkout.path for checkout in self._checkouts or []]
        for checkout in known:
            name = _name_in(checkout / config.DEFAULT_FILENAME, checkout.name)
            if name:
                yield checkout, name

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
        held = await_board(Path(one.path), 0.0)
        if held is None:
            proc = subprocess.Popen(  # noqa: S603 - this Pullman, on an argv list
                [*launcher(), "--no-open"],
                cwd=one.path,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                start_new_session=True,
            )
            # Reaps the board whenever it exits, since this process can outlive it.
            background(proc.wait)
            held = await_board(Path(one.path), START_SECONDS)
        if held is None:
            raise ActionError(f"the board of {one.repo} did not start. Run `pullman` there", 409)
        return held


class RepoAdder(RepoSetup):
    """Adds repos to a Pullman that runs already, and starts the board of each."""

    def __init__(self, here: Path, board: str) -> None:
        super().__init__(here)
        self._board = board
        self._read_at: float | None = None
        # How many of the reads `offer` started still run.
        self._reading = 0

    def offer(self) -> dict:
        """Returns what the page can add, and reads it again where the last reading is old.

        `reading` says that such a read still runs, so the page has to ask again.
        """
        _refuse_shared_config()
        now = time.monotonic()
        with self._lock:
            stale = self._read_at is None or now - self._read_at > OFFER_SECONDS
            if stale:
                self._read_at = now
                self._reading += 2
                # A good list stays on the page while it is read again.
                if self._github["state"] != github_login.OK or self._repos["state"] == FAILED:
                    self._github = {"state": LOADING}
        if stale:
            background(lambda: self._read(self.read_github))
            background(lambda: self._read(self.read_checkouts))
        with self._lock:
            # Before the snapshot, so a read that ends in between is asked about once more.
            reading = self._reading > 0
        return {**self.snapshot(), "reading": reading}

    def _rows(self, listed: list[dict], found: list[checkouts.Checkout]) -> list[dict]:
        """Also marks the repos that are `added`, whose checkouts all have a board.

        The page cannot tell by the repo alone, since the config of a fork can name another.
        Only a checkout whose `origin` is the repo counts. The board of a fork does not add the
        repo it was forked from. Nor does a board that ran for a repo no remote names any more.
        """
        remotes = {shown(c.path): [name.lower() for name in c.repos] for c in found}
        boards = [(root, _board_repo(held)) for held, root in _board_roots()]

        def has_board(at: str) -> bool:
            return any(
                (repo is None or repo in remotes[at]) and _same_folder(os.path.expanduser(at), root)
                for root, repo in boards
            )

        return [
            {**row, "added": bool(own) and all(map(has_board, own))}
            for row in super()._rows(listed, found)
            for own in ([at for at in row["at"] if remotes[at][0] == row["repo"].lower()],)
        ]

    def _read(self, read: Callable[[], None]) -> None:
        try:
            read()
        finally:
            with self._lock:
                self._reading -= 1

    def adding(self) -> list[dict]:
        """Returns each repo added since the board started, with how far it got."""
        with self._lock:
            return [{**asdict(one), "path": shown(one.path)} for one in self._setups.values()]

    def busy(self) -> bool:
        """Whether a restart would forget a repo, also one that waits for an answer."""
        return any(one["step"] in UNDER_WAY for one in self.adding())

    def place(self, payload: dict) -> dict:
        """Returns the folder a repo would use, or the repo checked out in a folder alone."""
        if payload.get("repo"):
            return super().place(payload)
        folder = _folder(payload.get("path"))
        # `main_of` also takes a folder that is gone, which here is a typo below a checkout.
        if not os.path.isdir(folder):
            raise ActionError(f"{shown(folder)} is not a folder", 409)
        main = checkouts.main_of(folder)
        repos = checkouts.repos_of(main) if main else ()
        if main is None or not repos:
            raise ActionError(f"{shown(folder)} is not a checkout of a GitHub repo", 409)
        return {"ok": True, "repo": repos[0], "path": shown(main.resolve()), "new": False}

    def add(self, payload: dict) -> ActionResult:
        """Starts adding a repo, which `on_bar` says gets a tab that stays."""
        _refuse_shared_config()
        repo = _repo(payload.get("repo"))
        path, new = _placed(repo, _folder(payload.get("path")))
        on_bar = payload.get("on_bar") is not False
        with self._lock:
            for held in self._setups.values():
                same = held.repo.lower() == repo.lower() or held.path == str(path)
                if same and held.step in UNDER_WAY:
                    raise ActionError(f"{held.repo} is already being added", 409)
            one = self._setups[repo] = Setup(repo, str(path), CLONING, new, on_bar=on_bar)
        background(lambda: self._add_one(one, path))
        return done(f"adding {repo}")

    def start(self, payload: dict) -> ActionResult:
        """Starts the board of a repo if its config still holds the `settings` the user read."""
        with self._lock:
            one = self._asking(payload)
            try:
                now = config.settings_in(Path(one.path) / config.DEFAULT_FILENAME)
            except config.ConfigError as exc:
                raise ActionError(str(exc), 409) from exc
            if payload.get("settings") != now:
                one.settings = now
                raise ActionError(f"the settings of {one.repo} changed. Look at them again", 409)
            one.step = STARTING
        background(lambda: self._start_read(one, Path(one.path)))
        return done(f"starting the board of {one.repo}")

    def drop(self, payload: dict) -> ActionResult:
        """Forgets a repo that failed, or whose settings the user does not want.

        Its checkout stays.
        """
        with self._lock:
            one = self._asking(payload, FAILED)
            del self._setups[one.repo]
        if one.step == FAILED:
            return done(f"{one.repo} was not added")
        return done(f"{one.repo} was not added. Its checkout is in {shown(one.path)}")

    def _asking(self, payload: dict, *also: str) -> Setup:
        one = self._setups.get(_repo(payload.get("repo")))
        if one is None or one.step not in (ASKING, *also):
            raise ActionError("that repo does not wait for an answer", 409)
        return one

    def _add_one(self, one: Setup, path: Path) -> None:
        try:
            self._prepare(one, path)
            unread = self._unread(one, path)
        except Exception as exc:  # noqa: BLE001 - see `_fail`
            _fail(one, exc)
            return
        if unread is not None:
            one.settings = unread
            one.step = ASKING
            return
        one.step = STARTING
        self._start_one(one)

    def _name(self, one: Setup, path: Path) -> None:
        _refuse_linked_config(path)
        super()._name(one, path)

    def _refuse_config(self, cfg: config.BoardConfig, path: Path) -> None:
        """Refuses a config that keeps its state in a folder of its own.

        The host lists only the boards under the state root, so this one would get no tab.
        """
        if cfg.state_dir.resolve() != state.default_dir(cfg.name).resolve():
            raise RuntimeError(
                f"its config keeps the board's state in {shown(cfg.state_dir)}, where the tab bar"
                f" does not find it. Run `pullman` in {shown(path)} instead"
            )

    def _start_read(self, one: Setup, path: Path) -> None:
        """Starts the board of `one`, whose config can have changed while it waited."""
        try:
            self._name(one, path)
        except Exception as exc:  # noqa: BLE001 - see `_fail`
            _fail(one, exc)
        else:
            self._start_one(one)

    def _unread(self, one: Setup, path: Path) -> list[dict[str, str]] | None:
        """Returns the settings the user has to read before the board of `one` starts.

        None when the repo has no config of its own, or when its board ran from this checkout.
        """
        own = path / config.DEFAULT_FILENAME
        if not own.is_file() or (not one.new and _ran_from(one, path)):
            return None
        return config.settings_in(own)

    def _start_one(self, one: Setup) -> None:
        try:
            self.start_board(one)
            self._show(one.name, one.on_bar)
        except Exception as exc:  # noqa: BLE001 - see `_fail`
            _fail(one, exc)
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


def done(message: str) -> ActionResult:
    return ActionResult(True, 0, message, [])


def background(work: Callable[[], object]) -> None:
    threading.Thread(target=work, name="board-repo-setup", daemon=True).start()


def _fail(one: Setup, exc: Exception) -> None:
    """Records why `one` failed. A repo left under way could not be tried again."""
    one.error = str(exc) or type(exc).__name__
    one.step = FAILED


def _refuse_shared_config() -> None:
    """Raises `ActionError` when the environment names one config for every repo."""
    if os.environ.get(config.CONFIG_ENV):
        why = f"${config.CONFIG_ENV} names one config for every repo. Start Pullman without it"
        raise ActionError(why, 409)


def _refuse_large_config(path: Path) -> None:
    """Raises `ConfigError` when the checkout at `path` has a config that is not safe to parse."""
    own = path / config.DEFAULT_FILENAME
    if own.is_file() and config.untrusted_bytes(own) is None:
        raise config.too_large(own)


def _refuse_linked_config(path: Path) -> None:
    """Raises `RuntimeError` when the config of the checkout at `path` is a symlink.

    A link through `/proc/self` leads each process to another file, so the new board could read
    a config the user never saw.
    """
    if (path / config.DEFAULT_FILENAME).is_symlink():
        raise RuntimeError(
            f"its {config.DEFAULT_FILENAME} is a link, which can lead its board to another file"
            f" than the one shown here. Run `pullman` in {shown(path)} instead"
        )


def _personal_config(name: str) -> Path:
    return Path(os.path.expanduser(config.USER_CONFIG_DIR)) / f"{name}.toml"


def _refuse_taken_personal(path: Path) -> None:
    """Raises `RuntimeError` when the personal file of the board at `path` is a whole config.

    Such a file sets `name` and belongs to a checkout found by its folder's name. It would be read
    as the personal settings of the board that the repo's own config names.
    """
    own = path / config.DEFAULT_FILENAME
    name = _name_in(own, path.name)
    personal = _personal_config(name or path.name)
    if name and personal.resolve() != own.resolve() and _name_in(personal, ""):
        raise RuntimeError(
            f"the personal config of another checkout already uses {shown(personal)}, the file name"
            f" of the board {name}. Set another `name` in {shown(own)}, or remove the personal"
            " config if it is an old one of this checkout"
        )


def _ran_from(one: Setup, path: Path) -> bool:
    """Whether the board of `one` last ran for this same repo in the folder `path`.

    The folder alone does not tell, since another repo can be checked out there by now.
    """
    try:
        last = state.last_record(state.default_dir(one.name))
    except (OSError, ValueError):
        return False
    root, repo = last.get("root"), last.get("repo")
    if not isinstance(root, str) or not isinstance(repo, str):
        return False
    return repo.lower() == one.repo.lower() and _same_folder(root, path)


def _same_folder(one: Path | str, other: Path | str) -> bool:
    """Whether both exist and are one folder, also on a file system that ignores case."""
    try:
        return os.path.samefile(one, other)
    except OSError:
        return False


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
            _refuse_other_board(repo, main.resolve())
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


def _board_roots() -> list[tuple[Path, str]]:
    """Returns the state directory of each board, running or not, with its checkout."""
    dirs = [lock.parent for lock in state.state_root().glob(f"*/{state.LOCK_FILE}")]
    return [(held, root) for held in dirs if (root := state.last_root(held.name))]


def _board_repo(state_dir: Path) -> str | None:
    """Returns the repo the board in `state_dir` last ran for, in lower case, or None if unknown."""
    try:
        repo = state.last_record(state_dir).get("repo")
    except (OSError, ValueError):
        return None
    return repo.lower() if isinstance(repo, str) else None


def _ran_for(state_dir: Path, repos: tuple[str, ...]) -> bool:
    """Whether the board in `state_dir` last ran for one of `repos`, the ones a checkout names.

    A board whose repo is unknown counts too, unless `repos` is empty.
    """
    return bool(repos) and _board_repo(state_dir) in {None, *(repo.lower() for repo in repos)}


def _other_board(repo: str, path: Path | str, boards: list[tuple[Path, str]]) -> str | None:
    """Returns the repo whose board keeps `repo` out of the checkout at `path`, or None.

    Such a checkout names `repo` in a remote other than `origin`, as that of a fork does. Its
    board can still serve `repo`, since the config of a fork can name it. Where no board ran yet,
    the config one would read says which repo it is for.
    """
    remotes = [name.lower() for name in checkouts.repos_of(Path(path))]
    if repo.lower() in remotes[:1] or repo.lower() not in remotes:
        return None
    held = [state_dir for state_dir, root in boards if _same_folder(root, path)]
    try:
        served = [state.last_record(state_dir).get("repo") for state_dir in held]
        if not held:
            _refuse_large_config(Path(path))
            github = config.load(None, Path(path)).github
            served = [github.repo if github else None]
    except Exception:  # noqa: BLE001 - one broken config must not hide the list of every repo
        return None
    if any(not one or one.lower() == repo.lower() for one in served):
        return None
    return served[0]


def _refuse_other_board(repo: str, path: Path | str) -> None:
    """Raises `ActionError` when another repo's board keeps `repo` out of `path`."""
    other = _other_board(repo, path, _board_roots())
    if other is not None:
        why = f"{shown(path)} is set up for {other}. Pick a folder with another name for {repo}"
        raise ActionError(why, 409)


def _refuse_running(path: Path, repos: tuple[str, ...]) -> None:
    """Raises `RuntimeError` when a board still runs from an earlier checkout at `path`.

    Such a board would be taken for the one of the new checkout. `_forget_boards` keeps its lock,
    which would let the new checkout start before the user has read its settings. A board that
    `_ran_for` one of `repos` is not refused.
    """
    wanted = str(path.resolve()).casefold()
    for state_dir, root in _board_roots():
        # Only the names of folders that are gone can be compared. macOS usually ignores their case.
        gone = not os.path.exists(root) and root.casefold() == wanted
        held = state.holder(state_dir) if gone or _same_folder(root, path) else None
        if held is not None and not _ran_for(state_dir, repos):
            raise RuntimeError(
                f"the board {state_dir.name} still runs from {shown(root)}"
                f" (pid {held.get('pid', 'unknown')}). Stop it and try again"
            )


def _forget_boards(path: Path, repos: tuple[str, ...]) -> None:
    """Removes the lock of every stopped board that ran for an earlier checkout at `path`.

    Such a lock would let the new checkout start before the user has read its settings. A board
    that `_ran_for` one of `repos` keeps its lock.
    """
    for state_dir, root in _board_roots():
        if (
            _same_folder(root, path)
            and not _ran_for(state_dir, repos)
            and state.holder(state_dir) is None
        ):
            (state_dir / state.LOCK_FILE).unlink(missing_ok=True)


def _configured_names(folder: Path) -> set[str]:
    """Returns the board names the personal configs in `folder` use, started or not."""
    names = (_name_in(path, path.stem) for path in folder.glob("*.toml"))
    return {name for name in names if name}


def _name_in(path: Path, default: str) -> str | None:
    """Returns the board name the config at `path` sets, or `default` when it sets none.

    An empty file sets none. None when the file is missing or cannot be parsed. A repo can bring one
    that never ends, such as a link to `/dev/zero`.
    """
    data = config.untrusted_bytes(path)
    if data is None or not os.path.isfile(path):
        return None
    try:
        return str(tomllib.loads(data.decode("utf-8")).get("name") or default)
    except (ValueError, RecursionError):
        return None


def _free_name(repo: str, path: Path, taken: set[str]) -> str:
    """Returns a board name no other repo's board has, since boards of one name share a state."""
    owner, name = repo.split("/")
    for wanted in (name, f"{owner}-{name}", *(f"{name}-{n}" for n in range(2, 100))):
        found = commands.board_name(wanted)
        root = state.last_root(found)
        reserved = found in (WELCOME, config.MACHINE_NAME)
        if found not in taken and not reserved and root in (None, str(path)):
            return found
    raise RuntimeError(f"no board name is free for {repo}")


def await_board(path: Path, seconds: float) -> dict | None:
    """Returns the lock of the board serving the repo at `path`, or None after `seconds`.

    Raises `ActionError` when the board of that name serves another checkout, or last ran for
    one that still exists, since the two would share their sessions.
    """
    cfg = config.load(None, path)
    held = commands.await_board(cfg.state_dir, time.monotonic() + seconds)
    root = held.get("root") if held else state.last_root(cfg.name, cfg.state_dir)
    # A stopped board whose checkout is gone was moved, and keeps its state.
    if root and (held or os.path.isdir(root)) and not _same_folder(root, path):
        raise ActionError(f"the board {cfg.name} already serves {shown(root)}", 409)
    return held


def launcher() -> list[str]:
    """Returns the command that runs this Pullman from any folder.

    Not the words it was launched with, which can be relative to the folder it started in.
    It runs in the repo's folder, and `-P` keeps the modules there from being imported.
    """
    home = restart.launch_home()
    if (home / "__main__.py").is_file():
        return restart.launcher(home)
    return [sys.executable, "-P", "-m", "pullman"]
