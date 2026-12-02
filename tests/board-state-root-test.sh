#!/usr/bin/env bash
# Keep the board's tests out of the developer's real state root.
#
# `state.hold_pool` claims a project's *sessions* at a fixed path under the
# project's name in the shared root, deliberately outside whatever `--state-dir`
# adopted, because that is the only way one board can see another. A test that
# needed a pool of its own therefore had no way to stay outside the developer's
# root: it created a directory beside their live board's and removed it after.
#
# That teardown was `rm -rf "$HOME/.local/state/ops-board/$POOL_NAME"`, and one
# edit to `POOL_NAME` while checking the test still detected a refusal pointed it
# at the running board and erased its todos, its trash and its workflow records.
# Deleting the lock was worse than deleting the data: the running board keeps its
# open descriptor while the next board creates a fresh file and is admitted
# beside it, which is the second board reaping live sessions that `hold_pool`
# exists to prevent.
#
# `PATCHLY_BOARD_STATE_ROOT` moves the whole root, pool lock included, so a test
# points it at its own work directory and has nothing in the shared root to name,
# create or clean up. This guards that: the shared root may be named only where
# it is defined and documented, and never from a test, so the mistake has no path
# to the real data rather than a rule against making it.
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# Python rather than grep: the literals below contain `.` and `-`, and `grep` on
# this machine may be ugrep, whose defaults have silently broken literal guards
# before. This needs no regex at all.
if python3 - <<'PY'
import os
import pathlib
import subprocess
import sys

ROOT_LITERAL = ".local/state/ops-board"
ENV_KNOB = "PATCHLY_BOARD_STATE_ROOT"

# Where naming the real root is the point: the constant itself, the flag's help
# text, the documented example, and this guard, which cannot search for a
# literal without holding one. Every other occurrence is a script acting on the
# path rather than a string a reader sees, which is the thing being forbidden.
root = pathlib.Path(os.environ["ROOT"])
board = pathlib.Path(os.environ["BOARD"]).relative_to(root)
ALLOWED = {
    (board / "state.py").as_posix(),
    (board / "cli.py").as_posix(),
    (board / "board.example.toml").as_posix(),
    "tests/board-state-root-test.sh",
}

# Tracked files only, and prose excluded: a document naming the root is telling
# a reader where it is, not acting on it.
tracked = subprocess.run(
    ["git", "-C", str(root), "ls-files"], capture_output=True, text=True, check=True
).stdout.split()
files = [root / f for f in tracked if not f.endswith(".md")]

failures = []
for path in files:
    if not path.is_file() or path.suffix in (".png", ".jpg", ".ico"):
        continue
    try:
        text = path.read_text()
    except (OSError, UnicodeDecodeError):
        continue
    rel = path.relative_to(root).as_posix()
    for n, line in enumerate(text.splitlines(), 1):
        if ROOT_LITERAL not in line:
            continue
        if rel in ALLOWED:
            continue
        failures.append(
            f"{rel}:{n} names the shared state root. Set {ENV_KNOB} to a "
            f"disposable directory instead:\n      {line.strip()[:110]}"
        )

# A recursive delete aimed at a board state root, wherever it got the path from.
# The rule above already keeps the literal out of tests, so this catches the
# variable-built form that has no literal to match on.
for path in files:
    if path.suffix != ".sh":
        continue
    try:
        text = path.read_text()
    except (OSError, UnicodeDecodeError):
        continue
    for n, line in enumerate(text.splitlines(), 1):
        stripped = line.strip()
        if stripped.startswith("#"):
            continue
        words = stripped.split()
        if "rm" not in words:
            continue
        after = words[words.index("rm") + 1 :]
        recursive = any(w.startswith("-") and "r" in w.lower() for w in after)
        if recursive and "ops-board" in stripped:
            failures.append(
                f"{path.relative_to(root).as_posix()}:{n} removes a path under a board state root. "
                f"Point {ENV_KNOB} at a work directory and delete that instead:"
                f"\n      {stripped[:110]}"
            )

for f in failures:
    print(f"  {f}", file=sys.stderr)
sys.exit(1 if failures else 0)
PY
then
	pass "no script names or deletes the developer's real state root"
else
	fail "a script names or deletes the developer's real state root"
fi

# The guard is only worth having if the knob it points people at actually moves
# the root. Asserting the behaviour, not the spelling: a rename that left the
# tests naming a dead variable would otherwise pass here and isolate nothing.
probe=$(
	PATCHLY_BOARD_STATE_ROOT="/tmp/board-state-root-probe" python3 - <<'PY' 2>&1
import os
import sys

sys.path.insert(0, os.environ["BOARD"])
import state

print(state.default_dir("probe"))
PY
)
if [ "$probe" = /tmp/board-state-root-probe/probe ]; then
	pass "the state root follows PATCHLY_BOARD_STATE_ROOT"
else
	fail "PATCHLY_BOARD_STATE_ROOT did not move the root (got: $probe)"
fi

finish
