"""Runs a command in one of a few slots, so only so many test suites run at once.

    python3 tests/suite_lock.py <lock prefix> <label> <command...>

Each slot is an `flock` on `<lock prefix>.<n>.lock`, held by this process while
the command runs as its child. The kernel drops it the moment this process exits,
so a killed or crashed suite never leaves its slot taken. A run that finds every
slot taken waits and says whose runs it waits for.
"""

from __future__ import annotations

import contextlib
import fcntl
import os
import signal
import subprocess
import sys
import time

SLOTS = 3
POLL_SECONDS = 2.0


def holder(lock) -> str:
    lock.seek(0)
    return lock.read().strip()


def take_free_slot(locks):
    for lock in locks:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return lock
        except BlockingIOError:
            pass
    return None


def acquire(locks):
    waited_for = ""
    started = time.monotonic()
    while (lock := take_free_slot(locks)) is None:
        holders = ", ".join(h for h in map(holder, locks) if h)
        if holders and holders != waited_for:
            print(
                f"all {len(locks)} test suite slots are taken, waiting for one of: {holders}",
                file=sys.stderr,
                flush=True,
            )
            waited_for = holders
        time.sleep(POLL_SECONDS)
    if waited_for:
        print(
            f"the test suite starts after waiting {time.monotonic() - started:.0f}s",
            file=sys.stderr,
            flush=True,
        )
    return lock


def main() -> int:
    prefix, label, *command = sys.argv[1:]
    with contextlib.ExitStack() as stack:
        locks = [stack.enter_context(open(f"{prefix}.{n}.lock", "a+")) for n in range(1, SLOTS + 1)]
        lock = acquire(locks)
        child = None
        stopped = None

        # A signal sent only to this process must stop the suite too, or it runs on outside a slot.
        def stop(signum, _frame):
            nonlocal stopped
            stopped = signum
            if child is not None:
                with contextlib.suppress(ProcessLookupError):
                    os.killpg(child.pid, signum)

        for sig in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT):
            signal.signal(sig, stop)
        lock.truncate(0)
        lock.write(f"{label} (pid {os.getpid()})\n")
        lock.flush()
        if stopped is not None:
            return 128 + stopped
        # The suite runs in its own process group, so a signal reaches the test script it runs too.
        child = subprocess.Popen(command, process_group=0)
        # A signal that arrived while `Popen` ran found no child to forward to.
        if stopped is not None:
            stop(stopped, None)
        code = child.wait()
        return 128 - code if code < 0 else code


if __name__ == "__main__":
    sys.exit(main())
