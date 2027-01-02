"""Caps how many build lanes agents may use, by holding lanes from the board.

The cap is applied by writing ordinary slot files into the shared pool directory, so it binds
every worktree's copy of the slot script at once. Builds take the lowest free lane and the top
`reserve` lanes are the operator's, so holds go from the top of the agent range down.
"""

from __future__ import annotations

import contextlib
import os
import secrets
import shutil
import signal
import subprocess
import threading
import time
from collections.abc import Callable, Iterable, Iterator
from pathlib import Path

# Below this the operator's own build and an agent's cannot run at once.
MIN_LANES = 2
# How a held lane names itself in its slot file. The slot script also reads it to leave holds
# out of its compile-job share.
HOLD_LABEL = "board: lane cap"
# The pool's mutex directory. A claim checks a lane is free and writes its slot file inside it,
# so a hold written outside it could be overwritten.
LOCK_NAME = ".lock"
# A claim holds the mutex for a few file reads, so this only runs out on a wedge.
LOCK_WAIT_SECONDS = 1.0
# The pool's own age for a lock that never published a holder.
LOCK_STALE_SECONDS = 120
# One board process applies the cap from its timer and from the dialog at once,
# and two passes interleaving a release with a hold leave the wrong lanes held.
_APPLY_LOCK = threading.Lock()


def agent_cap(total: int, reserve: int) -> int:
    """Returns how many lanes agents may fill, never fewer than one, matching the pool's clamp."""
    return max(1, total - reserve)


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
    """Returns who holds lane `n`: its pid, when it started, and what it is doing."""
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
    """Holds the pool's mutex by the slot script's protocol. Yields whether to go ahead.

    The pid is written last, since it marks the lock published, then read back to settle a race.
    A dead holder's lock is left for the pool's waiters to reap, and the caller goes ahead
    without it. A live holder past the wait yields False.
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
    """Takes lane `n` for the board. False when something else already has it.

    A hold from an earlier board process, or a dead build's lane, is reclaimed under the pool's
    mutex, since the slot script would otherwise hand that lane to an agent.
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
        # `link` fails when the target exists, so two writers racing for one lane cannot both win.
        # A half-written slot file would read as a free lane, hence the temporary file.
        os.link(tmp, path)
        return True
    except OSError:
        return False
    finally:
        with contextlib.suppress(OSError):
            tmp.unlink()


def release(pool_dir: Path, n: int) -> bool:
    """Gives back a lane the board is holding, never one somebody else took."""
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


def plan(pool_dir: Path, total: int, pool_total: int, reserve: int) -> dict:
    """Returns what has to change for the agent range to be `agent_cap(total, reserve)` wide.

    That is the lanes to hold, the lanes to give back, and the builds standing where a hold must
    go, newest first, since the newest build has the least to lose.
    """
    wanted = agent_cap(total, reserve)
    agent_lanes = list(range(1, agent_cap(pool_total, reserve) + 1))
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


# How long a build gets after TERM before KILL, and how long its lane may take to come back.
TERM_GRACE_SECONDS = 2.0
RELEASE_WAIT_SECONDS = 5.0
# How long a lane script gets to give its lane back once its build is gone.
EXIT_WAIT_SECONDS = 1.0
# Short, since a queued build takes a freed lane within its own poll.
LANE_POLL_SECONDS = 0.05
# How many readings may look for children that were started before their parent was paused.
PAUSE_ROUNDS = 5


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


def _signal(pids: Iterable[int], sig: int) -> None:
    for pid in pids:
        with contextlib.suppress(OSError):
            os.kill(pid, sig)


def _pause(targets: list[tuple[int, str]], owner: int) -> list[tuple[int, str]]:
    """Pauses a build and returns `targets` with what they started since they were read.

    Lane script `owner` keeps running, since a shell takes a paused foreground run for suspended
    and moves it to the background.
    """
    for _ in range(PAUSE_ROUNDS):
        known = {pid for pid, _ in targets}
        _signal(known - {owner}, signal.SIGSTOP)
        rows = _process_table()
        if rows is None:
            break
        seen = _subtree_deepest_first(rows, owner)
        pids = {pid for pid, _ in seen}
        # One whose parent ended is no longer under `owner`, but still paused.
        targets = seen + [t for t in targets if t[0] not in pids]
        if pids <= known:
            break
    return targets


def _kill_left(targets: list[tuple[int, str]], roots: Iterable[int]) -> set[int]:
    """Sends KILL to each of `roots` still running its command in `targets`, with its children.

    Returns the targets still running. Unread, nothing is known to be the same command, so
    nothing is killed.
    """
    now = _process_table() or []
    live = {row["pid"]: row["command"] for row in now}
    left = {target for target, command in targets if live.get(target) == command}
    trees = [_subtree_deepest_first(now, root) for root in left.intersection(roots)]
    _signal({pid for tree in trees for pid, _ in tree}, signal.SIGKILL)
    return left


def evict(rows: list[dict], pid: int, sleep=time.sleep, poll=lambda: False) -> int:
    """Ends the build of lane script `pid`, children first. Returns how many it signalled.

    KILL reaches only processes still running the same command and what those started since, so
    a recycled pid is never hit. The lane script gets KILL only if it keeps its lane once its
    build is gone.
    `poll` runs throughout, so a caller can act the moment the lane is free. It returns whether
    the lane is free.
    """
    targets = _subtree_deepest_first(rows, pid)
    if not targets:
        return 0
    targets = _pause(targets, pid)
    pids = [target for target, _ in targets]
    _signal(pids, signal.SIGTERM)
    # A paused process gets its TERM only once it runs again.
    _signal(pids, signal.SIGCONT)
    for _ in range(round(TERM_GRACE_SECONDS / LANE_POLL_SECONDS)):
        poll()
        sleep(LANE_POLL_SECONDS)
    poll()
    if pid in _kill_left(targets, [target for target in pids if target != pid]):
        for _ in range(round(EXIT_WAIT_SECONDS / LANE_POLL_SECONDS)):
            if poll():
                return len(targets)
            sleep(LANE_POLL_SECONDS)
        _kill_left(targets, [pid])
    return len(targets)


def _process_table() -> list[dict] | None:
    """Returns every process's pid, parent and command, or None when it could not be read."""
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
    # The board itself is always running, so an empty table is a failed read.
    return rows or None


def apply(
    pool_dir: Path,
    total: int | Callable[[], int],
    pool_total: int,
    reserve: int,
    sleep=time.sleep,
    stop_lanes: object = (),
) -> dict:
    """Makes the lanes match `total`, stopping only the builds named in `stop_lanes`.

    Any other build keeps its lane until it finishes. Lanes are given back before any is taken.
    `total` may be a function, read under the lock, so a stored total is never applied stale.
    """
    with _APPLY_LOCK:
        wanted = total() if callable(total) else total
        return _apply(pool_dir, wanted, pool_total, reserve, sleep, stop_lanes)


def _apply(
    pool_dir: Path, total: int, pool_total: int, reserve: int, sleep, stop_lanes: object
) -> dict:
    wanted_stops = {int(n) for n in (stop_lanes or ())}
    steps = plan(pool_dir, total, pool_total, reserve)
    for lane in steps["release"]:
        release(pool_dir, lane)
    killed, unstopped = [], []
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
        # Lanes taken as each build ends, which is why the board re-applies the cap on a timer.
        "waiting": [h["lane"] for h in steps["evict"] if h["lane"] not in wanted_stops],
        "held": sorted(
            n for n in range(1, pool_total + 1) if (holder(pool_dir, n) or {}).get("ours")
        ),
        "killed": killed,
        # Named, but nothing could be signalled, so each keeps its lane until it ends.
        "unstopped": unstopped,
    }


def _take_freed_lane(pool_dir: Path, held: dict, total: int) -> bool | None:
    """Holds a stopped build's lane once it is free. None while it is still the build's.

    False once another build has taken the freed lane.
    """
    lane = held["lane"]
    current = holder(pool_dir, lane)
    if current is not None and current["pid"] != held["pid"]:
        return current["ours"] and current["pid"] == os.getpid()
    if current is not None and alive(held["pid"]):
        return None
    # A build that died without releasing leaves its file, which `hold` reclaims.
    return True if hold(pool_dir, lane, total) else None


def _tell_stopped(pool_dir: Path, pid: int) -> Path:
    """Leaves lane script `pid` the marker that says its build was stopped and did not fail."""
    marker = pool_dir / f".preempt-{pid}"
    scratch = pool_dir / f".publish-{os.getpid()}"
    scratch.write_text(f"{os.getpid()}\nthe board\nstopped\n", "utf-8")
    return scratch.replace(marker)


def _stop_and_take(pool_dir: Path, held: dict, total: int, sleep) -> bool:
    """Stops the build in a lane, telling its lane script, and holds the lane the instant it frees.

    False when nothing was signalled and the lane is still the build's.
    """
    taken: bool | None = None

    def take() -> bool:
        nonlocal taken
        if taken is None:
            taken = _take_freed_lane(pool_dir, held, total)
        return taken is not None

    rows = _process_table()
    if rows is None:
        return False
    try:
        # Before any signal, so the script finds it however fast its build ends.
        marker = _tell_stopped(pool_dir, held["pid"])
    except OSError:
        return False
    signalled = evict(rows, held["pid"], sleep=sleep, poll=take)
    for _ in range(round(RELEASE_WAIT_SECONDS / LANE_POLL_SECONDS)):
        if take():
            break
        sleep(LANE_POLL_SECONDS)
    if not alive(held["pid"]):
        with contextlib.suppress(OSError):
            marker.unlink()
    return signalled > 0 or taken is True
