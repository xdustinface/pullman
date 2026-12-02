"""How many build lanes this machine offers, set from the board.

`scripts/build-slot.sh` caps concurrent builds, and its total is a constant in
the script with an env override. Neither reaches the fleet: every worktree runs
its *own* checkout of that script, and most sit on branches cut before any
given change, so a new config knob would be read by almost none of them. What
they do share is the pool directory, because that is one path on the machine.

So the cap is applied by holding lanes rather than by configuring them. The
board writes ordinary slot files of its own, and a lane holding one is a lane
nothing else can take — whatever version of the script asks, and whichever
worktree asks from. Lowering the number therefore binds instantly and
everywhere, which a constant never could.

Which lanes to hold follows from how the pool is filled. Builds take the lowest
free lane, and an agent counts free lanes only within its own cap of
`total - RESERVED_LANES`, so the top lanes are the operator's interactive
reserve without being marked. Holding from the top of the *agent* range down
therefore takes lanes away from agents first and leaves that reserve intact.

Writes go through a temporary file and a rename: a half-written slot file reads
as a free lane, which is the one failure this pool must never have.
"""

from __future__ import annotations

import contextlib
import os
import secrets
import shutil
import subprocess
import threading
import time
from collections.abc import Callable, Iterator
from pathlib import Path

# The pool's own policy, mirrored from `build-slot.sh`. Changing it there means
# changing it here, which `scripts/tests/board-lane-cap-test.sh` enforces.
RESERVED_LANES = 2
# The smallest cap worth offering. Below this the machine cannot run the
# operator's own build and an agent's at the same time, which is the pool's
# whole purpose.
MIN_LANES = 2
# How a held lane names itself, so `just build-slots` and the board agree about
# who is holding it and why. `build-slot.sh` also reads it to leave holds out of
# its compile-job share. A copy of that script on a branch cut before it learned
# to does not, and divides its jobs by every hold as if it were a build: under a
# lowered cap such a build runs slower than the cap alone would make it.
HOLD_LABEL = "board: lane cap"
# The pool's mutex, the directory `scripts/lib/pool-lock.sh` takes around every
# claim. An acquirer checks a lane is free and writes its slot file inside it,
# so a hold written outside it can land between the two and be overwritten.
LOCK_NAME = ".lock"
# How long a hold waits for that mutex before leaving the lane to the next pass.
# A claim's section is a few file reads, so this only runs out on a wedge.
LOCK_WAIT_SECONDS = 1.0
# The pool's own age for a lock that never published a holder.
LOCK_STALE_SECONDS = 120
# One board process applies the cap from its timer and from the dialog at once,
# and two passes interleaving a release with a hold leave the wrong lanes held.
_APPLY_LOCK = threading.Lock()


def agent_cap(total: int) -> int:
    """How many lanes an agent may fill at a total of `total`.

    The pool's own clamp, repeated rather than inferred: an agent always sees at
    least one lane however low the total goes, or lowering the cap would stop
    every agent build instead of slowing it.
    """
    return max(1, total - RESERVED_LANES)


def _slot(pool_dir: Path, n: int) -> Path:
    return pool_dir / f"slot-{n}"


def _read(path: Path) -> list[str] | None:
    try:
        return path.read_text("utf-8").splitlines()
    except OSError:
        return None


def _stamp(text: str) -> float:
    try:
        return float(text.strip())
    except ValueError:
        return 0.0


def holder(pool_dir: Path, n: int) -> dict | None:
    """Who holds lane `n`: its pid, when it started, and what it is doing."""
    lines = _read(_slot(pool_dir, n))
    if not lines or not lines[0].strip().isdigit():
        return None
    return {
        "lane": n,
        "pid": int(lines[0].strip()),
        "since": _stamp(lines[1]) if len(lines) > 1 else 0.0,
        "label": lines[2].strip() if len(lines) > 2 else "",
        "worktree": lines[3].strip() if len(lines) > 3 else "",
        "branch": lines[4].strip() if len(lines) > 4 else "",
        "ours": len(lines) > 2 and lines[2].startswith(HOLD_LABEL),
    }


def alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    return True


def _lock_pid(lock: Path) -> int | None:
    try:
        text = (lock / "pid").read_text("utf-8").strip()
    except OSError:
        return None
    return int(text) if text.isdigit() else None


def _lock_age(lock: Path) -> float:
    try:
        stamp = float((lock / "ts").read_text("utf-8").strip())
    except (OSError, ValueError):
        try:
            stamp = lock.stat().st_mtime
        except OSError:
            return 0.0
    return time.time() - stamp


@contextlib.contextmanager
def _pool_lock(pool_dir: Path) -> Iterator[bool]:
    """Hold the pool's mutex by its own protocol. Yields whether to go ahead.

    The writes follow `global_lock`: timestamp and nonce before the pid, since
    the pid is what marks the lock published, then the pid read back to settle
    a race for it. A lock whose holder is gone is not stolen here, because the
    pool's waiters reap it by a protocol of their own; the hold goes ahead
    without it, as it did before there was a lock to take. A live holder past
    the wait leaves the lane to the next pass.
    """
    lock = pool_dir / LOCK_NAME
    me = str(os.getpid())
    deadline = time.monotonic() + LOCK_WAIT_SECONDS
    while True:
        try:
            lock.mkdir()
        except FileExistsError:
            pid = _lock_pid(lock)
            if (pid is not None and not alive(pid)) or (
                pid is None and _lock_age(lock) > LOCK_STALE_SECONDS
            ):
                yield True
                return
            if time.monotonic() >= deadline:
                yield False
                return
            time.sleep(0.05)
            continue
        except OSError:
            yield False
            return
        nonce = f"{me}-{int(time.time())}-{secrets.token_hex(4)}"
        with contextlib.suppress(OSError):
            (lock / "ts").write_text(f"{int(time.time())}\n", "utf-8")
            (lock / "nonce").write_text(f"{nonce}\n", "utf-8")
            (lock / "pid").write_text(f"{me}\n", "utf-8")
        if _lock_pid(lock) == os.getpid():
            break
    try:
        yield True
    finally:
        if _lock_pid(lock) == os.getpid():
            shutil.rmtree(lock, ignore_errors=True)


def hold(pool_dir: Path, n: int, total: int) -> bool:
    """Take lane `n` for the board. False when something else already has it.

    A hold left by an earlier board process is reclaimed rather than counted as
    held: it carries the pid of a board that has since gone, and `build-slot.sh`
    reaps a dead owner's lane and claims it in the same step, so leaving it
    would let an agent fill a capped lane after every board restart. A build
    whose owner is gone is reclaimed the same way, and only here, under the
    pool's mutex: unlinked outside it, the file could already be a new build's.
    """
    with contextlib.suppress(OSError):
        pool_dir.mkdir(parents=True, exist_ok=True)
    with _pool_lock(pool_dir) as go:
        return go and _hold_locked(pool_dir, n, total)


def _hold_locked(pool_dir: Path, n: int, total: int) -> bool:
    path = _slot(pool_dir, n)
    if path.exists():
        held = holder(pool_dir, n)
        if held is None or held["pid"] == os.getpid():
            return False
        if not held["ours"] and alive(held["pid"]):
            return False
        with contextlib.suppress(OSError):
            path.unlink()
    body = "\n".join(
        [
            str(os.getpid()),
            str(int(time.time())),
            f"{HOLD_LABEL} {total}",
            str(pool_dir),
            "-",
            "0",
        ]
    )
    tmp = path.with_suffix(f".tmp-{os.getpid()}-{n}")
    try:
        tmp.write_text(body + "\n", "utf-8")
        # `link` rather than `replace`: it fails when the target exists, so two
        # writers racing for one lane cannot both believe they took it.
        os.link(tmp, path)
        return True
    except OSError:
        return False
    finally:
        with contextlib.suppress(OSError):
            tmp.unlink()


def release(pool_dir: Path, n: int) -> bool:
    """Give back a lane the board is holding. Never one somebody else took."""
    with _pool_lock(pool_dir) as go:
        if not go:
            return False
        held = holder(pool_dir, n)
        if held is None or not held["ours"]:
            return False
        with contextlib.suppress(OSError):
            _slot(pool_dir, n).unlink()
            return True
        return False


def plan(pool_dir: Path, total: int, pool_total: int) -> dict:
    """What has to change for the agent range to be `agent_cap(total)` wide.

    Returns the lanes to hold, the lanes to give back, and the builds that are
    standing where a held lane needs to be — newest first, because a build that
    started a minute ago has the least to lose and is the one the operator means
    when they say to make room now.
    """
    wanted = agent_cap(total)
    agent_lanes = list(range(1, agent_cap(pool_total) + 1))
    keep = agent_lanes[:wanted]
    take = agent_lanes[wanted:]

    to_release = [n for n in agent_lanes if n in keep and (holder(pool_dir, n) or {}).get("ours")]
    to_hold, standing = [], []
    for n in take:
        held = holder(pool_dir, n)
        if held is None:
            to_hold.append(n)
        elif held["ours"] and held["pid"] == os.getpid():
            continue
        elif held["ours"]:
            to_hold.append(n)
        elif not alive(held["pid"]):
            # A dead owner's lane is the pool's to reap, not a build to kill.
            to_hold.append(n)
        else:
            standing.append(held)
    standing.sort(key=lambda h: h["since"], reverse=True)
    return {"wanted": wanted, "hold": to_hold, "release": to_release, "evict": standing}


# How long a build gets to die politely before it is killed outright, and how
# long its lane may take to come back after that. The pool's own teardown uses
# the same two-pass shape: TERM the subtree deepest-first, pause, then KILL only
# what is still there *and* still the same command, so a pid recycled onto a
# stranger in between is never signalled.
TERM_GRACE_SECONDS = 2.0
RELEASE_WAIT_SECONDS = 5.0
# How often a stopped build's lane is looked at while it dies. A queued build
# polls every two seconds and takes the lowest free lane, which is the one just
# freed, so a lane taken only once the grace is over is usually a waiter's.
LANE_POLL_SECONDS = 0.05


def _subtree_deepest_first(rows: list[dict], root: int) -> list[tuple[int, str]]:
    kids: dict[int, list[int]] = {}
    by_pid: dict[int, dict] = {}
    for row in rows:
        kids.setdefault(row["ppid"], []).append(row["pid"])
        by_pid[row["pid"]] = row
    out: list[tuple[int, str]] = []

    def walk(pid: int, depth: int) -> None:
        for child in kids.get(pid, []):
            walk(child, depth + 1)
        if pid in by_pid:
            out.append((depth, pid, by_pid[pid]["command"]))

    walk(root, 0)
    out.sort(key=lambda item: -item[0])
    return [(pid, command) for _, pid, command in out]


def evict(rows: list[dict], pid: int, sleep=time.sleep, poll=lambda: None) -> int:
    """End the build holding a lane, children first. Returns how many it signalled.

    `poll` runs throughout the grace, so a caller can act on the build's exit
    the moment it happens rather than once the grace is over.
    """
    targets = _subtree_deepest_first(rows, pid)
    if not targets:
        return 0
    for target, _ in targets:
        with contextlib.suppress(OSError):
            os.kill(target, 15)
    for _ in range(round(TERM_GRACE_SECONDS / LANE_POLL_SECONDS)):
        poll()
        sleep(LANE_POLL_SECONDS)
    poll()
    # Unread, nothing is known to be the same command, so nothing is killed.
    live = {row["pid"]: row["command"] for row in _process_table() or []}
    for target, command in targets:
        if live.get(target) == command:
            with contextlib.suppress(OSError):
                os.kill(target, 9)
    return len(targets)


def _process_table() -> list[dict] | None:
    """Every process's pid, parent and command, or None when it could not be read.

    An empty answer would read as a build with nothing left to stop, and the
    operator would be told it was stopped while it kept its lane.
    """
    try:
        out = subprocess.run(
            ["ps", "-Ao", "pid=,ppid=,command="],
            capture_output=True,
            text=True,
            timeout=15,
            check=False,
        ).stdout
    except (OSError, subprocess.SubprocessError):
        return None
    rows = []
    for line in out.splitlines():
        parts = line.split(None, 2)
        if len(parts) == 3 and parts[0].isdigit() and parts[1].isdigit():
            rows.append({"pid": int(parts[0]), "ppid": int(parts[1]), "command": parts[2]})
    # The board itself is always running, so a table with nothing in it is a
    # failed read rather than an empty machine.
    return rows or None


def apply(
    pool_dir: Path,
    total: int | Callable[[], int],
    pool_total: int,
    sleep=time.sleep,
    stop_lanes: object = (),
) -> dict:
    """Make the lanes match `total`, stopping only the builds named in `stop_lanes`.

    Nothing is killed unless it was asked for by lane number. A build left
    running keeps its lane, and the lane is taken the moment it finishes, so the
    cap arrives either at once or by attrition depending on what the operator
    chose to end. That is also what makes a board restart safe: it re-applies
    with nothing named, so a build older than this board is never its business.

    Order matters: a lane is given back before any is taken, so raising the
    number never passes through a moment of holding more than it should.

    A caller applying the stored total rather than one it was just handed passes
    a function, read only once the lock is held. Read before it, the total can
    be one the dialog has since replaced and applied: re-held after a raise to
    the whole pool, those lanes are never given back, since no later pass runs
    once nothing is capped.
    """
    with _APPLY_LOCK:
        wanted = total() if callable(total) else total
        return _apply(pool_dir, wanted, pool_total, sleep, stop_lanes)


def _apply(pool_dir: Path, total: int, pool_total: int, sleep, stop_lanes: object) -> dict:
    wanted_stops = {int(n) for n in (stop_lanes or ())}
    steps = plan(pool_dir, total, pool_total)
    for lane in steps["release"]:
        release(pool_dir, lane)
    killed, unstopped = [], []
    # A board coming back up applies the cap it was left with, and a build that
    # has been running since before it restarted is not what the operator was
    # asking to stop when they set that number. So a restart takes the free
    # lanes and waits for the rest.
    for held in [h for h in steps["evict"] if h["lane"] in wanted_stops]:
        if _stop_and_take(pool_dir, held, total, sleep):
            killed.append(held)
        else:
            unstopped.append(held)
    for lane in steps["hold"]:
        hold(pool_dir, lane, total)
    return {
        "total": total,
        "agents": steps["wanted"],
        # The lanes still carrying a build the operator chose to let finish.
        # They are taken as each one ends, which is why the board re-applies the
        # cap on a timer rather than only when the number is changed.
        "waiting": [h["lane"] for h in steps["evict"] if h["lane"] not in wanted_stops],
        "held": sorted(
            n for n in range(1, pool_total + 1) if (holder(pool_dir, n) or {}).get("ours")
        ),
        "killed": killed,
        # Named, but nothing could be signalled. Each keeps its lane until it
        # ends, like a build in `waiting`.
        "unstopped": unstopped,
    }


def _take_freed_lane(pool_dir: Path, held: dict, total: int) -> bool | None:
    """Hold a stopped build's lane once it is free. None while it is still the build's.

    False once another build has it: the pool hands a freed lane to the next
    waiter within one poll, so the file seen here may already be a new build's.
    """
    lane = held["lane"]
    current = holder(pool_dir, lane)
    if current is not None and current["pid"] != held["pid"]:
        return current["ours"] and current["pid"] == os.getpid()
    if current is not None and alive(held["pid"]):
        return None
    # A build gone without its own release leaves its file behind, which `hold`
    # reclaims under the pool's mutex.
    return True if hold(pool_dir, lane, total) else None


def _stop_and_take(pool_dir: Path, held: dict, total: int, sleep) -> bool:
    """Stop the build in a lane and hold the lane the instant it frees.

    False when nothing was signalled and the lane is still the build's, so a
    build left running is never reported as stopped.
    """
    taken: bool | None = None

    def take() -> None:
        nonlocal taken
        if taken is None:
            taken = _take_freed_lane(pool_dir, held, total)

    rows = _process_table()
    if rows is None:
        return False
    signalled = evict(rows, held["pid"], sleep=sleep, poll=take)
    for _ in range(round(RELEASE_WAIT_SECONDS / LANE_POLL_SECONDS)):
        take()
        if taken is not None:
            break
        sleep(LANE_POLL_SECONDS)
    # A build already gone by the time the table was read leaves nothing to
    # signal, and its lane is the board's once it is held.
    return signalled > 0 or taken is True
