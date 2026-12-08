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
from collections.abc import Iterable
from dataclasses import dataclass
from pathlib import Path

from . import backlog, todos, workflow

# Under the user's state root, because no checkout owns it.
DEFAULT_ROOT = "~/.local/state/pullman"
# Compatibility: the root before the rename, moved on start. Goes before publication.
LEGACY_ROOT = "~/.local/state/ops-board"

# Moves the whole root. Tests point it somewhere disposable, because the pool
# lock ignores `--state-dir` and would otherwise land beside the real boards.
ROOT_ENV = "PULLMAN_STATE_ROOT"
# Compatibility: the old name of `ROOT_ENV`, still read. Goes before publication.
LEGACY_ROOT_ENV = "PATCHLY_BOARD_STATE_ROOT"


def state_root() -> Path:
    """Returns the root every board's directory and pool lock sit under."""
    chosen = os.environ.get(ROOT_ENV) or os.environ.get(LEGACY_ROOT_ENV)
    return Path(os.path.expanduser(chosen or DEFAULT_ROOT))


def legacy_dir(name: str) -> Path | None:
    """Returns this board's directory under the old root while it is still a real directory.

    None once it has moved (a symlink is left behind), when it never existed, or
    when an environment variable chose the root, since nothing then moves.
    """
    if os.environ.get(ROOT_ENV) or os.environ.get(LEGACY_ROOT_ENV):
        return None
    old = Path(os.path.expanduser(LEGACY_ROOT)) / name
    return old if old.is_dir() and not old.is_symlink() else None


TODOS_FILE = "todos.json"
TRASH_FILE = "todos-removed.json"
WORKFLOW_SUBDIR = "workflow"
# Per-subject prompt queues, in their own subdirectory so a listing counts them.
BACKLOG_SUBDIR = "backlog"
LOCK_FILE = "board.lock"
# Lives under the default root, not the adopted directory: see `hold_pool`.
POOL_LOCK_FILE = "pool.lock"
# Files dropped or pasted into the page. Not the system temp, whose sweeper could
# delete a file a session has been given but not yet opened.
DROPS_SUBDIR = "drops"
DROP_TTL_SECONDS = 7 * 24 * 3600
# Characters replaced in a dropped file's name, which reaches a shell command.
DROP_NAME_RE = re.compile(r"[^A-Za-z0-9._-]")
DROP_NAME_MAX = 96

# Set by `adopt`. `None` until then, so an early drop fails instead of writing
# somewhere nobody chose.
DROPS_DIR: Path | None = None

# Checkout-relative store paths paired with their state-directory names. They are
# copied, not moved, on first use so a failed carry-forward can be re-run.
LEGACY_LAYOUT = (
    (".board-todos.json", TODOS_FILE),
    (".board-todos-removed.json", TRASH_FILE),
    (".board-state", WORKFLOW_SUBDIR),
)


@dataclass(frozen=True)
class StateReport:
    """What `adopt` found and did."""

    dir: Path
    created: bool
    carried: tuple[str, ...]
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


def default_dir(name: str) -> Path:
    """Returns this board's directory under the shared root."""
    return state_root() / name


def adopt(state_dir: Path, legacy_root: Path | None = None) -> StateReport:
    """Points every durable store at `state_dir`, carrying old state in once.

    Must run before any store is read or written. `legacy_root` is the checkout
    holding the old layout; `None` skips the carry-forward.
    """
    state_dir = Path(state_dir).expanduser()
    created = not state_dir.exists()
    tightened = private_dir(state_dir)
    carried = _carry_forward(state_dir, legacy_root) if legacy_root else ()
    todos.STATE_DIR = state_dir
    workflow.WORKFLOW_DIR = state_dir / WORKFLOW_SUBDIR
    backlog.BACKLOG_DIR = state_dir / BACKLOG_SUBDIR
    global DROPS_DIR
    DROPS_DIR = state_dir / DROPS_SUBDIR
    return StateReport(dir=state_dir, created=created, carried=carried, tightened=tightened)


def store_drop(name: str, chunks: Iterable[bytes]) -> Path:
    """Writes a dropped or pasted file to disk and returns its path.

    Each drop gets its own directory so the reported name can be kept. A failure
    part way removes the partial drop, and older drops are swept afterwards.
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
    _sweep_drops()
    return path


def _sweep_drops() -> None:
    """Removes drops older than `DROP_TTL_SECONDS`. Never raises."""
    if DROPS_DIR is None:
        return
    cutoff = time.time() - DROP_TTL_SECONDS
    with contextlib.suppress(OSError):
        for home in DROPS_DIR.iterdir():
            with contextlib.suppress(OSError):
                if home.is_dir() and home.stat().st_mtime < cutoff:
                    shutil.rmtree(home, ignore_errors=True)


def _carry_forward(state_dir: Path, legacy_root: Path) -> tuple[str, ...]:
    """Copies in what the old checkout-relative layout still holds.

    Anything already in the state directory wins, so a second run is a no-op.
    """
    carried: list[str] = []
    for old, new in LEGACY_LAYOUT:
        source, target = legacy_root / old, state_dir / new
        if target.exists() or not source.exists():
            continue
        with contextlib.suppress(OSError):
            if source.is_dir():
                shutil.copytree(source, target)
            else:
                shutil.copy2(source, target)
            carried.append(new)
    return tuple(carried)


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

    def __init__(
        self, state_dir: Path, holder: dict, pool: str | None = None, legacy: bool = False
    ) -> None:
        self.state_dir = state_dir
        self.holder = holder
        # Set when the pool lock refused, which a fresh `--state-dir` must not bypass.
        self.pool = pool
        # Compatibility: a board from before the rename holds it. Goes before publication.
        self.legacy = legacy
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
        if self.legacy:
            return (
                f"a board from before the rename to Pullman is still running on {self.state_dir}\n"
                f"  Holder: pid {pid if pid else 'unknown'}{since}.{where}\n"
                "  Pullman would reap the same sessions, and it moves that directory to its own\n"
                "  root on the first start, which cannot happen while the old board runs.\n"
                "  Quit the running board first."
            )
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


def hold(state_dir: Path, name: str, root: Path, url: str | None = None) -> None:
    """Claims this state directory for this process, or raises `AlreadyRunning`.

    The lock file names the board, its repo's main checkout `root` and its URL.
    `flock` is released by the kernel when the holder dies, so a crash never
    strands the directory.
    """
    global _LOCK_FD
    path = Path(state_dir).expanduser() / LOCK_FILE
    path.parent.mkdir(parents=True, exist_ok=True)
    fd = os.open(path, os.O_RDWR | os.O_CREAT, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError as exc:
        holder = _read_holder(fd)
        os.close(fd)
        raise AlreadyRunning(Path(state_dir), holder) from exc
    # The file records the URL with its token. A lock file left by an earlier run
    # keeps its old mode, so it is set again.
    os.fchmod(fd, 0o600)
    _HOLDER.clear()
    _HOLDER.update(name=name, root=str(Path(root).resolve()), started_at=time.time())
    _write_holder(fd, url)
    _LOCK_FD = fd


def _write_holder(fd: int, url: str | None) -> None:
    os.lseek(fd, 0, os.SEEK_SET)
    os.ftruncate(fd, 0)
    os.write(fd, json.dumps({"pid": os.getpid(), **_HOLDER, "url": url}).encode())
    os.fsync(fd)


def hold_pool(name: str) -> Path | None:
    """Claims the sessions named after `name` for this process, or raises `AlreadyRunning`.

    Sessions are named after the config's `name`, so two boards of the same name
    reap the same pool whatever their state directories. The lock therefore sits
    under the default root by name, never under the adopted directory.

    Returns the old directory when this start moved it under the new root.
    """
    global _POOL_LOCK_FD
    new_dir = state_root() / name
    old_dir = legacy_dir(name)
    if old_dir is None:
        fd, moved = _lock_pool(new_dir, name), None
    else:
        fd, moved = _hold_legacy_pool(old_dir, new_dir, name)
    os.ftruncate(fd, 0)
    os.write(fd, json.dumps({"pid": os.getpid(), "started_at": time.time(), "url": None}).encode())
    os.fsync(fd)
    _POOL_LOCK_FD = fd
    return moved


def _lock_pool(pool_dir: Path, name: str, legacy: bool = False) -> int:
    path = pool_dir / POOL_LOCK_FILE
    path.parent.mkdir(parents=True, exist_ok=True)
    fd = os.open(path, os.O_RDWR | os.O_CREAT, 0o644)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError as exc:
        holder = _read_holder(fd)
        os.close(fd)
        if legacy:
            holder = _peek_holder(pool_dir / LOCK_FILE) or holder
        raise AlreadyRunning(pool_dir, holder, pool=name, legacy=legacy) from exc
    return fd


# Compatibility: the old directory's pool lock, held for life when both directories
# exist, so a board from before the rename cannot start beside this one. Goes before publication.
_LEGACY_POOL_LOCK_FD: int | None = None


def _hold_legacy_pool(old_dir: Path, new_dir: Path, name: str) -> tuple[int, Path | None]:
    """Compatibility: moves `old_dir` to `new_dir` under its pool lock. Goes before publication.

    The old pool lock is taken first, so no board of the old layout can start
    mid-move. Its `board.lock` is then probed, since a running board writes there.
    A symlink at the old path keeps tools that still read it working.
    """
    global _LEGACY_POOL_LOCK_FD
    old_fd = _lock_pool(old_dir, name, legacy=True)
    try:
        _refuse_live_board(old_dir, name)
        if new_dir.exists():
            fd = _lock_pool(new_dir, name)
            _LEGACY_POOL_LOCK_FD, old_fd = old_fd, None
            return fd, None
        new_dir.parent.mkdir(parents=True, exist_ok=True)
        os.rename(old_dir, new_dir)
        try:
            os.symlink(new_dir, old_dir)
        except OSError:
            os.rename(new_dir, old_dir)
            raise
        # The descriptor follows the file, which now sits under `new_dir`.
        fd, old_fd = old_fd, None
        return fd, old_dir
    finally:
        if old_fd is not None:
            os.close(old_fd)


def _refuse_live_board(state_dir: Path, name: str) -> None:
    """Raises `AlreadyRunning` when a live process holds `state_dir`'s `board.lock`."""
    held = holder(state_dir)
    if held is not None:
        raise AlreadyRunning(state_dir, held, pool=name, legacy=True)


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


def _peek_holder(path: Path) -> dict:
    try:
        fd = os.open(path, os.O_RDONLY)
    except OSError:
        return {}
    try:
        return _read_holder(fd)
    finally:
        os.close(fd)


def note_url(url: str) -> None:
    """Records the URL the holder serves, which is known only after the lock is taken."""
    if _LOCK_FD is None:
        return
    with contextlib.suppress(OSError):
        _write_holder(_LOCK_FD, url)


def _read_holder(fd: int) -> dict:
    try:
        os.lseek(fd, 0, os.SEEK_SET)
        raw = os.read(fd, 4096).decode("utf-8")
        held = json.loads(raw)
    except (OSError, ValueError):
        return {}
    return held if isinstance(held, dict) else {}
