#!/usr/bin/env bash
# The board must not outlive whatever started it, even when nothing gets to run.
#
# Driven against a real server and a real SIGKILL, because the whole point of
# this guarantee is the path where no cleanup code executes. The shell's quit
# handler, its signal traps and `stop()` are all irrelevant on `SIGKILL`, so a
# test that exercised them would assert the one thing that was never in doubt.
#
# What an orphan costs, and why this is worth a test of its own: the stray
# server keeps serving the board on its old port and keeps holding the state
# directory, so the next app start is refused and the user is left looking at a
# board from hours ago, restarting an app that cannot replace it. That is far
# worse than a stray process, because it looks like the restart worked.
#
# The stand-in parent is Python holding a `Popen(stdin=PIPE)`, which is exactly
# what the Swift shell does with `Process` and its lifeline pipe. It must not be
# a shell using `exec`, and must not pass the pipe through a process
# substitution: `exec` makes the "parent" the board itself, so killing it proves
# nothing, and `<(...)` leaves the write end held by a third process that
# survives the parent, so end-of-file never arrives. Both were tried; both make
# this test pass whether or not the guarantee holds.
set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
WORK=$(mktemp -d)
FAILED=0

# The boards below are their own project, in a root of their own.
#
# `hold_pool` claims a project's sessions under the project name in the shared
# root, deliberately outside the state directory, so every board of a project
# contends however its records were moved -- which is the point of that guard
# and exactly what `--state-dir` must not get past. Inheriting the repo's config
# therefore made these boards contend with the developer's own running board,
# the normal state of this machine, and they were refused at startup. What the
# test then measured was not the refusal: `parent.py` never reaps its child, so
# a board that exits immediately is a zombie, and `kill -0` on a zombie
# succeeds. Three checks passed against a board that had never served anything,
# and only the control below reported it.
#
# `PATCHLY_BOARD_STATE_ROOT` moves the whole root, pool lock included, into the
# work directory. Nothing this test writes is in the real root, so the teardown
# is the `rm -rf "$WORK"` it already does and there is no shared path here to
# get wrong.
export PATCHLY_BOARD_STATE_ROOT="$WORK/root"
POOL_NAME="board-orphan-test"
cat > "$WORK/board.toml" <<TOML
name = "$POOL_NAME"
repo_root = "$ROOT"
TOML

cleanup() {
	[ -n "${PARENT_PID:-}" ] && kill -9 "$PARENT_PID" 2>/dev/null
	[ -n "${BOARD_PID:-}" ] && kill -9 "$BOARD_PID" 2>/dev/null
	[ -n "${CTRL_PARENT:-}" ] && kill -9 "$CTRL_PARENT" 2>/dev/null
	[ -n "${CTRL_BOARD:-}" ] && kill -9 "$CTRL_BOARD" 2>/dev/null
	rm -rf "$WORK"
}
trap cleanup EXIT

pass() { printf '  ok  %s\n' "$1"; }
fail() {
	printf '  NOT OK  %s\n' "$1"
	FAILED=$((FAILED + 1))
}

# Waits for a condition rather than sleeping a guessed interval: the watchdog
# wakes the moment the pipe closes, so a fixed sleep would be either flaky or
# slow, and a slow test nobody runs is worth nothing.
await_gone() {
	local pid=$1 deadline=$((SECONDS + ${2:-15}))
	while kill -0 "$pid" 2>/dev/null; do
		[ $SECONDS -ge $deadline ] && return 1
		sleep 0.2
	done
	return 0
}

await_line() {
	local file=$1 needle=$2 deadline=$((SECONDS + ${3:-25}))
	until grep -qF -- "$needle" "$file" 2>/dev/null; do
		[ $SECONDS -ge $deadline ] && return 1
		sleep 0.2
	done
	return 0
}

await_file() {
	local file=$1 deadline=$((SECONDS + ${2:-25}))
	while [ ! -s "$file" ]; do
		[ $SECONDS -ge $deadline ] && return 1
		sleep 0.2
	done
	return 0
}

cat > "$WORK/parent.py" <<'PARENT'
"""Stand in for the native shell: spawn the board and hold its stdin open."""
import subprocess
import sys
import time

root, state, flags = sys.argv[1], sys.argv[2], sys.argv[3:]
argv = [sys.executable, root + "/scripts/board", "--no-open", "--port", "0",
        "--state-dir", state, *flags]
with open(state + "/err.log", "wb") as err:
    # stdin=PIPE is the whole contract: this process holds the write end, so
    # the kernel closes it when this process dies, however it dies.
    child = subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=err, stderr=err)
with open(state + "/board.pid", "w") as fh:
    fh.write(str(child.pid))
time.sleep(100000)
PARENT

start_board() {
	local state=$1
	shift
	mkdir -p "$state"
	# Detached from this function's stdout, or the command substitution that
	# captures the pid waits for end-of-file on a pipe the backgrounded parent
	# holds open for its whole life, and the caller hangs instead of running.
	python3 "$WORK/parent.py" "$ROOT" "$state" --config "$WORK/board.toml" "$@" \
		> /dev/null 2>&1 &
	echo $!
}

echo "== a board started with --exit-with-parent dies with its parent =="

PARENT_PID=$(start_board "$WORK/state" --exit-with-parent)
await_file "$WORK/state/board.pid" 25
BOARD_PID=$(cat "$WORK/state/board.pid" 2>/dev/null)

# Not `kill -0`: the pid came from `Popen`, and an exited child of a parent that
# never reaps it stays a zombie that answers to signals. Serving is what this
# claims, so it waits for the board to say it is serving.
if [ -n "$BOARD_PID" ] && await_line "$WORK/state/err.log" " on http://" 25; then
	pass "the board starts and serves"
else
	fail "the board never came up: $(tail -3 "$WORK/state/err.log" 2>/dev/null)"
	echo "board-orphan-test: 1 check(s) failed"
	exit 1
fi

# The case the old design could not cover. Nothing in the parent runs after
# this, so only the kernel closing the pipe can stop the child.
kill -9 "$PARENT_PID" 2>/dev/null
if await_gone "$BOARD_PID" 15; then
	pass "and stops on its own when the parent is SIGKILLed, leaving no orphan"
else
	fail "the board outlived a SIGKILLed parent (pid $BOARD_PID still running)"
fi

# An orphan's real damage is the lock it keeps, so prove the directory is free
# by claiming it again. This is what was refused for hours.
if python3 "$ROOT/scripts/board" --config "$WORK/board.toml" \
	--state-dir "$WORK/state" --dump-state > /dev/null 2>"$WORK/second.log"; then
	pass "and its state directory is free for the next board to claim"
else
	fail "the state directory is still held: $(tail -2 "$WORK/second.log")"
fi

echo "== and the test is only meaningful because the flag is what does it =="

# The control. Without the flag the same kill leaves the board running, which is
# the bug this exists to stop coming back — and proof that the check above is
# measuring the watchdog rather than the harness killing the board directly.
CTRL_PARENT=$(start_board "$WORK/control")
await_file "$WORK/control/board.pid" 25
CTRL_BOARD=$(cat "$WORK/control/board.pid" 2>/dev/null)
kill -9 "$CTRL_PARENT" 2>/dev/null
if [ -n "$CTRL_BOARD" ] && ! await_gone "$CTRL_BOARD" 6; then
	pass "without it the board survives, so the check above is real"
	kill -9 "$CTRL_BOARD" 2>/dev/null
else
	fail "the board stopped without the flag, so this test proves nothing"
fi

echo "== without the flag, nothing changes for a board run by hand =="

# `just board` from a terminal must be unaffected: its parent shell exiting is
# not a reason to stop, and a board that quit when its launching shell did
# would be a new bug traded for the old one.
OUT=$(python3 - "$ROOT" <<'PY' 2>&1
import sys
sys.path.insert(0, sys.argv[1] + "/scripts/board")
import cli
print("default", cli.build_parser().parse_args([]).exit_with_parent)
print("flag", cli.build_parser().parse_args(["--exit-with-parent"]).exit_with_parent)
PY
)
[ "$(echo "$OUT" | sed -n 1p)" = "default False" ] \
	&& pass "the watchdog is off unless asked for" || fail "default: $OUT"
[ "$(echo "$OUT" | sed -n 2p)" = "flag True" ] \
	&& pass "and on when it is" || fail "flag: $OUT"

# The shell is the only caller that may rely on this, so it has to actually ask.
SHELL_SRC="$ROOT/scripts/board/shell/BoardShell.swift"
grep -q -- '--exit-with-parent' "$SHELL_SRC" \
	&& pass "the native shell starts its board with the flag" \
	|| fail "the shell does not pass --exit-with-parent"
grep -q "process.standardInput = lifelinePipe" "$SHELL_SRC" \
	&& pass "and hands it the pipe the guarantee depends on" \
	|| fail "the shell does not give the child the lifeline pipe"

if [ "$FAILED" -eq 0 ]; then
	echo "board-orphan-test: all checks passed"
else
	echo "board-orphan-test: $FAILED check(s) failed"
	exit 1
fi
