"""The one directory the board keeps what it must not lose in.

Everything durable the board owns lives here: the saved work prompts and their
trash, each session's Claude conversation id, the review verdicts and the gate
logs. The directory is *named* — by `.board.toml`, by `--state-dir`, or by the
default below — and never derived from wherever the board happens to run.

That derivation is the whole reason this module exists. The todo list and the
workflow records each resolved through `git rev-parse --git-common-dir`, so
they agreed with each other and pointed at the main checkout. Claude, though,
files a transcript under the directory a session was *launched* in, which is a
different question with a different answer. A board started from a feature
worktree therefore held the right todo list, looked for its conversations in
the wrong folder, found none, and started empty ones under ids that already
pointed at real transcripts. The work survived on disk and was unreachable,
which to the person looking at it is indistinguishable from destroyed.

Three roots resolved three ways is the hazard; one named root is the fix.

**Transcripts stay where Claude puts them** (`~/.claude/projects/<launch dir>`).
They are Claude's, not the board's, and relocating them is not on the table.
What the board owes them is a *stable launch directory*, which is a separate
guarantee living in `todos.main_checkout`.

**One root, one directory per board.** The root is shared and each board gets a
subdirectory named after itself, rather than a single directory serving every
repo with per-repo keys inside each file. A board is copied to another project
as a unit, so its state should be movable, inspectable and deletable as a unit
too — "throw this project's board away" is `rm -rf` on one directory instead of
a surgical edit to files another project is still reading. The name comes from
`.board.toml`, which already has to identify the project for the header to be
right.
"""

from __future__ import annotations

import contextlib
import fcntl
import json
import os
import re
import secrets
import shutil
import time
from collections.abc import Iterable
from dataclasses import dataclass
from pathlib import Path

import backlog
import todos
import workflow

# Under the user's state root rather than beside the checkout, because the
# point is that no checkout owns it. `~/.config/ops-board` is already where a
# board looks for a config it was not given, so this sits in the sibling
# location for data that is written rather than authored.
DEFAULT_ROOT = "~/.local/state/ops-board"

# The one knob that moves the whole root, so a test never has to construct a
# path inside the real one.
#
# `hold_pool` is deliberately not under the adopted `--state-dir`, so before
# this existed a test that needed its own pool had no way to stay out of the
# developer's root: it had to create a directory beside their live board's and
# remove it afterwards. That `rm -rf` was built from the pool name, and one edit
# to that name pointed it at the real board and erased its todos, its trash and
# its workflow records. Pointing the root itself somewhere disposable leaves a
# test with nothing in the shared root to clean up, so the mistake has no path
# to the real data rather than a rule against taking it.
ROOT_ENV = "PATCHLY_BOARD_STATE_ROOT"


def state_root() -> Path:
    """The root every board's directory and pool lock sit under."""
    return Path(os.path.expanduser(os.environ.get(ROOT_ENV) or DEFAULT_ROOT))


TODOS_FILE = "todos.json"
TRASH_FILE = "todos-removed.json"
WORKFLOW_SUBDIR = "workflow"
# The per-session prompt queues, one file per subject. Its own subdirectory
# for the same reason the workflow records have one: a directory listing is
# how the board counts them, and mixing them in with the single-file stores
# would make that listing a filter instead.
BACKLOG_SUBDIR = "backlog"
LOCK_FILE = "board.lock"
# The pool lock's name, kept beside the default state directory rather than
# inside whichever one was adopted: see `hold_pool`.
POOL_LOCK_FILE = "pool.lock"
# Where a file dropped or pasted into the page is put so it has somewhere on
# disk to be named from. Under the state directory rather than the system temp,
# because the path is handed to Claude and typed into a session that may still
# be reading it an hour later — and a temp sweeper deleting it underneath is a
# file that vanishes between being named and being opened.
DROPS_SUBDIR = "drops"
# How long a dropped file is kept. Long enough to outlive the session that was
# given the path, short enough that the directory does not become an archive of
# every screenshot ever dragged in.
DROP_TTL_SECONDS = 7 * 24 * 3600
# What survives of the name the browser reported. Everything else becomes an
# underscore: the name reaches a shell command and a filesystem, and it is the
# one part of a drop that came from outside.
DROP_NAME_RE = re.compile(r"[^A-Za-z0-9._-]")
# Long enough for any real filename, short enough to stay under every path
# limit once the state directory is in front of it.
DROP_NAME_MAX = 96

# Resolved by `adopt`, like every other store here. `None` until then, so a
# drop arriving before a directory was named fails loudly instead of writing
# somewhere nobody chose.
DROPS_DIR: Path | None = None

# Where each store lived while it was derived from the main checkout, paired
# with its home now. Read once, when a state directory is first used, so an
# upgrade does not read as every saved prompt and every conversation id having
# been lost. The originals are copied rather than moved: a carry-forward that
# goes wrong should be re-runnable, and a few kilobytes is a cheap undo.
LEGACY_LAYOUT = (
    (".board-todos.json", TODOS_FILE),
    (".board-todos-removed.json", TRASH_FILE),
    (".board-state", WORKFLOW_SUBDIR),
)


@dataclass(frozen=True)
class StateReport:
    """What `adopt` found and did, for the launch line and the page."""

    dir: Path
    created: bool
    carried: tuple[str, ...]


def default_dir(name: str) -> Path:
    """This board's directory under the shared root."""
    return state_root() / name


def adopt(state_dir: Path, legacy_root: Path | None = None) -> StateReport:
    """Point every durable store at `state_dir`, carrying old state in once.

    Called before anything reads or writes, so the stores are never resolved
    twice and never resolved late. `legacy_root` is the main checkout the
    board used to keep its state beside; passing `None` skips the carry
    forward, which is what a test wants.
    """
    state_dir = Path(state_dir).expanduser()
    created = not state_dir.exists()
    state_dir.mkdir(parents=True, exist_ok=True)
    carried = _carry_forward(state_dir, legacy_root) if legacy_root else ()
    todos.STATE_DIR = state_dir
    workflow.WORKFLOW_DIR = state_dir / WORKFLOW_SUBDIR
    backlog.BACKLOG_DIR = state_dir / BACKLOG_SUBDIR
    global DROPS_DIR
    DROPS_DIR = state_dir / DROPS_SUBDIR
    return StateReport(dir=state_dir, created=created, carried=carried)


def store_drop(name: str, chunks: Iterable[bytes]) -> Path:
    """Put a dropped or pasted file on disk, and answer where it went.

    A file only reaches a Claude session as a path it can open, and the page
    has bytes rather than a location: a browser hands a dropped file's contents
    over but never says where it came from, and a pasted screenshot has no file
    behind it at all. So the bytes are written somewhere real and that is what
    gets typed.

    Each drop takes its own directory so the reported name can be kept as-is,
    which is what makes the path read as the thing it is rather than as a hash.
    Older drops are swept on the way past, since nothing else ever visits.

    The bytes arrive as chunks and are written as they come, so a large file is
    never held in memory whole. A failure part way removes the partial drop.
    """
    if DROPS_DIR is None:
        raise RuntimeError("no state directory has been adopted")
    safe = DROP_NAME_RE.sub("_", Path(name).name).lstrip(".")[:DROP_NAME_MAX]
    home = DROPS_DIR / f"{int(time.time())}-{secrets.token_hex(4)}"
    home.mkdir(parents=True, exist_ok=True)
    # A name that was nothing but separators, dots or control characters leaves
    # an empty string behind, and that would write over the directory itself.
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
    """Drop what is older than the TTL. Never fatal: this is housekeeping."""
    if DROPS_DIR is None:
        return
    cutoff = time.time() - DROP_TTL_SECONDS
    with contextlib.suppress(OSError):
        for home in DROPS_DIR.iterdir():
            with contextlib.suppress(OSError):
                if home.is_dir() and home.stat().st_mtime < cutoff:
                    shutil.rmtree(home, ignore_errors=True)


def _carry_forward(state_dir: Path, legacy_root: Path) -> tuple[str, ...]:
    """Copy in whatever the old checkout-relative layout still holds.

    Only ever fills a gap: anything already in the state directory wins, so a
    second run is a no-op and a board that has been used since the move is
    never overwritten by the stale copy it was migrated from.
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

    The board cannot tell "you have not saved anything yet" from "you are
    pointed at the wrong directory" — both render as a board with no prompts
    and no remembered conversations. So it does not guess: the page says the
    directory is empty and names it, and the reader decides which one it is.
    Rendering a blank board with live buttons instead is exactly how an
    earlier misresolution read as data loss.
    """
    root = Path(state_dir) if state_dir is not None else todos.STATE_DIR
    if root is None:
        return True
    if any((root / name).exists() for name in (TODOS_FILE, TRASH_FILE)):
        return False
    if any((root / WORKFLOW_SUBDIR).glob("pr-*.json")):
        return False
    # Counted too, or a directory holding nothing but backlogs reads as the
    # wrong directory and the page says so over the operator's own prompts.
    return not any((root / BACKLOG_SUBDIR).glob("*.json"))


class AlreadyRunning(Exception):
    """Another board already holds this state directory.

    Carries what the holder recorded about itself, so the refusal can name it
    rather than leaving the operator to hunt for a process.
    """

    def __init__(self, state_dir: Path, holder: dict, pool: str | None = None) -> None:
        self.state_dir = state_dir
        self.holder = holder
        # The project whose sessions are already claimed, when it was the pool
        # that refused rather than the directory. The two need different advice:
        # a fresh `--state-dir` is the way past the directory lock and is
        # exactly what must not get past this one.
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


# Held for the life of the process. The lock is the open file descriptor, so it
# has to outlive this function — a garbage-collected file object closes the fd
# and silently releases the lock, which is worse than never taking one.
_LOCK_FD: int | None = None
# The same, for the pool lock. Separate because the two guard different things
# and a board holds both for its whole life.
_POOL_LOCK_FD: int | None = None


def hold(state_dir: Path, url: str | None = None) -> None:
    """Claim this state directory for this process, or refuse to start.

    Two boards sharing a directory is not merely redundant: both reap sessions
    on their own timers and both write the same conversation-id and verdict
    records, so one can evict what the other is holding and the last writer
    silently wins. The board is a single-operator tool, so the second one is
    refused with the first one named.

    `flock` is what makes the refusal honest across a crash: the lock lives on
    the descriptor, so the kernel drops it the moment the holder dies, however
    it died. A pid file would have to guess whether a recorded pid is stale,
    and guessing wrong either strands the directory or lets a second board in.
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
    # The file records the URL with its token. The mode is set again because a
    # lock file left by an earlier run keeps whatever mode it was created with.
    os.fchmod(fd, 0o600)
    os.ftruncate(fd, 0)
    os.write(
        fd,
        json.dumps({"pid": os.getpid(), "started_at": time.time(), "url": url}).encode(),
    )
    os.fsync(fd)
    _LOCK_FD = fd


def hold_pool(name: str) -> None:
    """Claim the sessions named after `name` for this process, or refuse to start.

    The directory lock above guards the records. This guards the thing those
    records are about, and it is the one that matters: every session a board
    starts is named after its config's `name` (`sessions.adopt`), so two boards
    with the same name reap the same pool however their state directories were
    chosen. `--state-dir` moves the directory lock and moved the protection
    with it, so a second board started that way was admitted beside the first,
    and its reaper, judging a pool it had no cards for, collected fifteen live
    work sessions the running board was holding.

    So this one is deliberately *not* under the adopted directory. It sits at
    the default root under the board's name, which is what the sessions are
    named after, so it is the same file for every board of that name no matter
    where its records go. Boards with different names hold different pools.
    """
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
    global _POOL_LOCK_FD
    _POOL_LOCK_FD = fd


def note_url(url: str) -> None:
    """Record the URL the holder ended up serving, once it is known.

    The port is chosen after the lock is taken (the shell asks for an ephemeral
    one), so the holder's own address cannot be written at claim time — and a
    refusal that cannot say where the running board is leaves the operator with
    a pid and nothing to click.
    """
    if _LOCK_FD is None:
        return
    with contextlib.suppress(OSError):
        os.lseek(_LOCK_FD, 0, os.SEEK_SET)
        os.ftruncate(_LOCK_FD, 0)
        os.write(
            _LOCK_FD,
            json.dumps({"pid": os.getpid(), "started_at": time.time(), "url": url}).encode(),
        )
        os.fsync(_LOCK_FD)


def _read_holder(fd: int) -> dict:
    try:
        os.lseek(fd, 0, os.SEEK_SET)
        raw = os.read(fd, 4096).decode("utf-8")
        held = json.loads(raw)
    except (OSError, ValueError):
        return {}
    return held if isinstance(held, dict) else {}
