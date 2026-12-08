#!/usr/bin/env bash
# Keep the board's tests out of the developer's real state root, where a live
# board keeps its data and pool lock. The shared root may be named only where
# it is defined and documented, and a test moves it with
# `PULLMAN_STATE_ROOT` instead.
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# Python rather than grep, so no grep flavour can change what a literal matches.
if python3 - <<'PY'
import os
import pathlib
import subprocess
import sys

# The old root is still a real root while boards move out of it.
ROOT_LITERALS = (".local/state/pullman", ".local/state/ops-board")
ENV_KNOB = "PULLMAN_STATE_ROOT"

# Where naming the real root is the point: its definition, help text, the
# example config and this guard.
root = pathlib.Path(os.environ["ROOT"])
board = pathlib.Path(os.environ["PKG"]).relative_to(root)
ALLOWED = {
    (board / "state.py").as_posix(),
    (board / "commands.py").as_posix(),
    (board / "board.example.toml").as_posix(),
    "tests/board-state-root-test.sh",
}

# Tracked files only, and prose excluded.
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
        if not any(literal in line for literal in ROOT_LITERALS):
            continue
        if rel in ALLOWED:
            continue
        failures.append(
            f"{rel}:{n} names the shared state root. Set {ENV_KNOB} to a "
            f"disposable directory instead:\n      {line.strip()[:110]}"
        )

# A recursive delete aimed at a board state root, however its path was built.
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
        if recursive and ("ops-board" in stripped or "state/pullman" in stripped):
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

# The variable must really move the root, not just be spelled right. The old name
# still moves it, and the new one wins over it.
root_of() {
	env -u PULLMAN_STATE_ROOT "$@" python3 -c '
import os, sys
sys.path.insert(0, os.environ["BOARD"])
from pullman import state
print(state.default_dir("probe"))' 2>&1
}
for case in \
	"PULLMAN_STATE_ROOT=/tmp/new-root|/tmp/new-root/probe|the state root follows PULLMAN_STATE_ROOT" \
	"PATCHLY_BOARD_STATE_ROOT=/tmp/old-root|/tmp/old-root/probe|and its old name, PATCHLY_BOARD_STATE_ROOT" \
	"PULLMAN_STATE_ROOT=/tmp/new-root PATCHLY_BOARD_STATE_ROOT=/tmp/old-root|/tmp/new-root/probe|and the new name wins over the old one"; do
	IFS='|' read -r assigns want what <<<"$case"
	# shellcheck disable=SC2086 # each assignment is its own word
	got=$(root_of $assigns)
	[ "$got" = "$want" ] && pass "$what" || fail "$what (got: $got)"
done


# Other users must not read saved prompts, verdicts or conversation ids.
WORK=$(mktemp -d)
private_py() {
	PYTHONPATH="$BOARD" PULLMAN_STATE_ROOT="$WORK/root" python3 -c "
import os, pathlib, stat
from pullman import state
work = pathlib.Path('$WORK')
mode = lambda p: oct(stat.S_IMODE(p.stat().st_mode))
$1" 2>&1
}
out=$(private_py "
fresh = state.private_dir(state.state_root())
report = state.adopt(state.default_dir('probe'))
print(fresh, mode(state.state_root()), mode(report.dir), report.created, report.tightened)")
[ "$out" = "False 0o700 0o700 True False" ] \
	&& pass "a new state root and state directory are created 0700" || fail "fresh: $out"

out=$(private_py "
(work / 'open').mkdir(mode=0o755)
os.chmod(work / 'open', 0o755)
(work / 'open' / 'todos.json').write_text('[]')
os.chmod(work / 'open' / 'todos.json', 0o644)
report = state.adopt(work / 'open')
print(report.tightened, mode(work / 'open'), mode(work / 'open' / 'todos.json'))")
[ "$out" = "True 0o700 0o644" ] \
	&& pass "an existing 0755 state directory is tightened, and the files in it are left alone" \
	|| fail "tighten: $out"

# Another user's directory cannot be made without root, so this process is told it
# runs as a different uid: the directory it finds is then owned by someone else.
out=$(private_py "
(work / 'foreign').mkdir(mode=0o755)
real = os.getuid()
os.getuid = lambda: real + 1
try:
    state.adopt(work / 'foreign'); print('ACCEPTED')
except PermissionError:
    print('refused', mode(work / 'foreign'))")
[ "$out" = "refused 0o755" ] \
	&& pass "a state directory another user owns is refused and left as it is" || fail "foreign: $out"

out=$(private_py "
(work / 'target').mkdir(mode=0o755)
os.chmod(work / 'target', 0o755)
(work / 'link').symlink_to(work / 'target')
report = state.adopt(work / 'link')
print(report.tightened, mode(work / 'target'), (work / 'link').is_symlink())")
[ "$out" = "True 0o700 True" ] \
	&& pass "a symlinked state directory has its target tightened, and the link stays" \
	|| fail "symlink: $out"
rm -rf "$WORK"

finish
