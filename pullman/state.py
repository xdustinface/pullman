"""The named directory that holds everything durable the board owns.

It comes from `.pullman.toml`, `--state-dir` or the default root, never from where
the board runs. Each board gets its own subdirectory under a shared root.
"""

from __future__ import annotations

import contextlib
import fcntl
import json
import os
import re
import secrets
import shutil
import stat
import time
from collections.abc import Iterable, Iterator
from dataclasses import dataclass
from pathlib import Path

from . import backlog, todos, workflow

# Under the user's state root, because no checkout owns it.
DEFAULT_ROOT = "~/.local/state/pullman"

# Moves the whole root. Tests point it somewhere disposable, because the pool
# lock ignores `--state-dir` and would otherwise land beside the real boards.
ROOT_ENV = "PULLMAN_STATE_ROOT"


def state_root() -> Path:
    """Returns the root every board's directory and pool lock sit under."""
    return Path(os.path.expanduser(os.environ.get(ROOT_ENV) or DEFAULT_ROOT))


# The host's own directory under the state root.
HOST_DIR = ".host"

# The desktop app's key, under the state root. The app makes it, and the servers only read it.
APP_KEY_FILE = ".app-key"


def app_key() -> str | None:
    """Returns the key the desktop app opens its pages with, or None while no app has made one."""
    try:
        return (state_root() / APP_KEY_FILE).read_text("utf-8").strip() or None
    except (OSError, UnicodeDecodeError):
        return None


TODOS_FILE = "todos.json"
TRASH_FILE = "todos-removed.json"
WORKFLOW_SUBDIR = "workflow"
# Per-subject prompt queues, in their own subdirectory so a listing counts them.
BACKLOG_SUBDIR = "backlog"
LOCK_FILE = "board.lock"
# The most bytes read of a lock file, since a repo can bring one that never ends.
LOCK_MAX_BYTES = 4096
# How a session runs this board's own `pullman`: the code's folder, then the Python, one per line.
LAUNCH_CODE_FILE = "launch-code"
# Lives under the default root, not the adopted directory: see `hold_pool`.
POOL_LOCK_FILE = "pool.lock"
# Files dropped or pasted into the page. Not the system temp, whose sweeper could
# delete a file a session has been given but not yet opened.
DROPS_SUBDIR = "drops"
# Characters replaced in a dropped file's name, which reaches a shell command.
DROP_NAME_RE = re.compile(r"[^A-Za-z0-9._-]")
DROP_NAME_MAX = 96
# What the popup on a file shows of it. A larger file is not read at all.
DROP_LOOK_MAX_BYTES = 20 * 1024 * 1024
DROP_LOOK_LINES = 12
DROP_LOOK_LINE_MAX = 300

# Set by `adopt`. `None` until then, so an early drop fails instead of writing
# somewhere nobody chose.
DROPS_DIR: Path | None = None


@dataclass(frozen=True)
class StateReport:
    """What `adopt` found and did."""

    dir: Path
    created: bool
    tightened: bool = False


def private_dir(path: Path) -> bool:
    """Creates `path` 0700, or makes an existing one 0700. Returns whether it was tightened.

    Raises `PermissionError` when another user owns the directory. A symlink is
    followed, so the mode checked and changed is its target's.
    """
    path.mkdir(mode=0o700, parents=True, exist_ok=True)
    held = path.stat()
    if held.st_uid != os.getuid():
        raise PermissionError(f"{path} is owned by another user, so the board will not use it")
    if not stat.S_IMODE(held.st_mode) & 0o077:
        return False
    path.chmod(0o700)
    return True


@contextlib.contextmanager
def locked(path: Path) -> Iterator[None]:
    """Holds the `flock` on `path`, so two boards, or a board and the host, take turns."""
    private_dir(path.parent)
    fd = os.open(path, os.O_RDWR | os.O_CREAT, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        yield
    finally:
        os.close(fd)


def default_dir(name: str) -> Path:
    """Returns this board's directory under the shared root."""
    return state_root() / name


def adopt(state_dir: Path) -> StateReport:
    """Points every durable store at `state_dir`.

    Must run before any store is read or written.
    """
    state_dir = Path(state_dir).expanduser()
    created = not state_dir.exists()
    tightened = private_dir(state_dir)
    todos.STATE_DIR = state_dir
    workflow.WORKFLOW_DIR = state_dir / WORKFLOW_SUBDIR
    backlog.BACKLOG_DIR = state_dir / BACKLOG_SUBDIR
    global DROPS_DIR
    DROPS_DIR = state_dir / DROPS_SUBDIR
    return StateReport(dir=state_dir, created=created, tightened=tightened)


def store_drop(name: str, chunks: Iterable[bytes]) -> Path:
    """Writes a dropped or pasted file to disk and returns its path.

    Each drop gets its own directory so the reported name can be kept. A failure
    part way removes the partial drop.
    """
    if DROPS_DIR is None:
        raise RuntimeError("no state directory has been adopted")
    safe = DROP_NAME_RE.sub("_", Path(name).name).lstrip(".")[:DROP_NAME_MAX]
    home = DROPS_DIR / f"{int(time.time())}-{secrets.token_hex(4)}"
    home.mkdir(parents=True, exist_ok=True)
    # An empty sanitised name would write over the directory itself.
    path = home / (safe or "file")
    try:
        with path.open("wb") as out:
            for chunk in chunks:
                out.write(chunk)
    except BaseException:
        shutil.rmtree(home, ignore_errors=True)
        raise
    return path


def stored_drop(path: str) -> Path | None:
    """Returns the file `store_drop` wrote at `path`, or None for any other path."""
    if DROPS_DIR is None or "\0" in path:
        return None
    found = Path(path).resolve()
    return found if found.parent.parent == DROPS_DIR.resolve() and found.is_file() else None


def look_at_drop(path: Path) -> dict:
    """Returns a file's `size`, and for text its `lines` count and its last lines as `tail`."""
    look: dict = {"size": path.stat().st_size}
    if look["size"] > DROP_LOOK_MAX_BYTES:
        return look
    data = path.read_bytes()
    if b"\0" in data:
        return look
    lines = data.decode("utf-8", errors="replace").splitlines()
    tail = [line[:DROP_LOOK_LINE_MAX] for line in lines[-DROP_LOOK_LINES:]]
    return {**look, "lines": len(lines), "tail": tail}


def sweep_drops(ttl: float | None) -> None:
    """Removes drops older than `ttl` seconds, or none when it is None. Never raises."""
    if DROPS_DIR is None or ttl is None:
        return
    cutoff = time.time() - ttl
    with contextlib.suppress(OSError):
        for home in DROPS_DIR.iterdir():
            with contextlib.suppress(OSError):
                if home.is_dir() and home.stat().st_mtime < cutoff:
                    shutil.rmtree(home, ignore_errors=True)


def is_empty(state_dir: Path | None = None) -> bool:
    """Whether this directory holds nothing the board would have written.

    The page names an empty directory, since the board cannot tell a fresh start
    from being pointed at the wrong directory.
    """
    root = Path(state_dir) if state_dir is not None else todos.STATE_DIR
    if root is None:
        return True
    if any((root / name).exists() for name in (TODOS_FILE, TRASH_FILE)):
        return False
    if any((root / WORKFLOW_SUBDIR).glob("pr-*.json")):
        return False
    return not any((root / BACKLOG_SUBDIR).glob("*.json"))


class AlreadyRunning(Exception):
    """Another board already holds this state directory or session pool."""

    def __init__(self, state_dir: Path, holder: dict, pool: str | None = None) -> None:
        self.state_dir = state_dir
        self.holder = holder
        # Set when the pool lock refused, which a fresh `--state-dir` must not bypass.
        self.pool = pool
        super().__init__(f"another board is already using {state_dir}")

    def explain(self) -> str:
        pid = self.holder.get("pid")
        url = self.holder.get("url")
        started = self.holder.get("started_at")
        since = ""
        if isinstance(started, (int, float)):
            mins = max(0, int((time.time() - started) / 60))
            since = f", running for {mins} min" if mins else ", just started"
        where = f"\n  It is serving {url}" if url else ""
        if self.pool:
            return (
                f"another board already holds {self.pool}'s sessions\n"
                f"  Holder: pid {pid if pid else 'unknown'}{since}.{where}\n"
                "  Every board for a project reaps the same pool of sessions, wherever its own\n"
                "  records live, so a second one collects what the first is holding. A separate\n"
                "  --state-dir does not make this safe: it moves the records, not the sessions.\n"
                "  Quit the running board first."
            )
        return (
            f"another board is already using {self.state_dir}\n"
            f"  Holder: pid {pid if pid else 'unknown'}{since}.{where}\n"
            "  Two boards on one state directory both reap sessions and both write the same\n"
            "  records, so the second one is refused rather than started beside it.\n"
            "  Quit the running board first."
        )


# Held for the life of the process: `flock` lives on the descriptor, and closing
# it would silently release the lock.
_LOCK_FD: int | None = None
_POOL_LOCK_FD: int | None = None
# What `board.lock` says besides the pid and time. Other tools read it to find the board.
_HOLDER: dict = {}


def hold(
    state_dir: Path,
    name: str,
    root: Path,
    url: str | None = None,
    home: Path | None = None,
    repo: str | None = None,
    launch_home: Path | None = None,
    config: Path | None = None,
    origin: str | None = None,
) -> None:
    """Claims this state directory for this process, or raises `AlreadyRunning`.

    The lock file names the board, its repo's main checkout `root`, its URL,
    `home`, the folder of the Pullman code it runs, `launch_home`, the folder it was launched
    from, `repo`, its `org/repo` on GitHub, `origin`, the GitHub repo `root` was cloned from,
    and `config`, the config file it was given by path, or null when it found one from the repo.
    `flock` is released by the kernel when the holder dies, so a crash never
    strands the directory.
    """
    global _LOCK_FD
    path = Path(state_dir).expanduser() / LOCK_FILE
    path.parent.mkdir(parents=True, exist_ok=True)
    fd = os.open(path, os.O_RDWR | os.O_CREAT, 0o600)
    # `holder()` probes by taking this lock for a moment, so a refusal is tried
    # again briefly before it counts. A restarted board would otherwise lose a race
    # with a client polling for it.
    deadline = time.monotonic() + 0.5
    while True:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            break
        except OSError as exc:
            if time.monotonic() < deadline:
                time.sleep(0.02)
                continue
            holder = _read_holder(fd)
            os.close(fd)
            raise AlreadyRunning(Path(state_dir), holder) from exc
    # The file records the URL with its token. A lock file left by an earlier run
    # keeps its old mode, so it is set again.
    os.fchmod(fd, 0o600)
    _HOLDER.clear()
    _HOLDER.update(name=name, root=str(Path(root).resolve()), started_at=time.time())
    if home is not None:
        _HOLDER["home"] = str(home)
    if launch_home is not None:
        _HOLDER["launch_home"] = str(launch_home)
    if repo:
        _HOLDER["repo"] = repo
    if origin:
        _HOLDER["origin"] = origin
    _HOLDER["config"] = str(config) if config is not None else None
    _write_holder(fd, url)
    _LOCK_FD = fd


def _write_holder(fd: int, url: str | None) -> None:
    os.lseek(fd, 0, os.SEEK_SET)
    os.ftruncate(fd, 0)
    os.write(fd, json.dumps({"pid": os.getpid(), **_HOLDER, "url": url}).encode())
    os.fsync(fd)


def hold_pool(name: str) -> None:
    """Claims the sessions named after `name` for this process, or raises `AlreadyRunning`.

    Sessions are named after the config's `name`, so two boards of the same name
    reap the same pool whatever their state directories. The lock therefore sits
    under the default root by name, never under the adopted directory.
    """
    global _POOL_LOCK_FD
    path = state_root() / name / POOL_LOCK_FILE
    path.parent.mkdir(parents=True, exist_ok=True)
    fd = os.open(path, os.O_RDWR | os.O_CREAT, 0o644)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError as exc:
        holder = _read_holder(fd)
        os.close(fd)
        raise AlreadyRunning(path.parent, holder, pool=name) from exc
    os.ftruncate(fd, 0)
    os.write(fd, json.dumps({"pid": os.getpid(), "started_at": time.time(), "url": None}).encode())
    os.fsync(fd)
    _POOL_LOCK_FD = fd


def holder(state_dir: Path) -> dict | None:
    """Returns what `board.lock` in `state_dir` says while a live board holds it, else None.

    The `flock` decides, not the pid it names, since a pid left by a crash can be reused.
    """
    try:
        fd = os.open(Path(state_dir).expanduser() / LOCK_FILE, os.O_RDWR)
    except FileNotFoundError:
        return None
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        return _read_holder(fd)
    finally:
        os.close(fd)
    return None


def last_record(state_dir: Path) -> dict:
    """Returns what the last board wrote into `board.lock` in `state_dir`, running or not.

    Empty when there is no such file. Raises `OSError` or `ValueError` when it cannot be read.
    """
    path = state_dir / LOCK_FILE
    try:
        # Opening a named pipe would otherwise wait for a writer.
        fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK)
    except (FileNotFoundError, NotADirectoryError):
        return {}
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            raise OSError(f"{path} is not a regular file")
        return _parse_holder(fd)
    finally:
        os.close(fd)


def last_root(name: str, state_dir: Path | None = None) -> str | None:
    """Returns the main checkout the board called `name` last ran for, or None when unknown.

    Looks in `state_dir` first, for a config that names one, then in the default directory.
    """
    for held in filter(None, (state_dir, default_dir(name))):
        try:
            root = last_record(held).get("root")
        except (OSError, ValueError):
            continue
        if isinstance(root, str):
            return root
    return None


def note_url(url: str) -> None:
    """Records the URL the holder serves, which is known only after the lock is taken."""
    if _LOCK_FD is None:
        return
    with contextlib.suppress(OSError):
        _write_holder(_LOCK_FD, url)


def _read_holder(fd: int) -> dict:
    try:
        return _parse_holder(fd)
    except (OSError, ValueError):
        return {}


def _parse_holder(fd: int) -> dict:
    """Returns what the lock file open at `fd` says. Raises `OSError` or `ValueError`."""
    os.lseek(fd, 0, os.SEEK_SET)
    raw = os.read(fd, LOCK_MAX_BYTES).decode("utf-8")
    try:
        held = json.loads(raw)
    except RecursionError as exc:
        raise ValueError("the lock file is nested too deeply") from exc
    return held if isinstance(held, dict) else {}
