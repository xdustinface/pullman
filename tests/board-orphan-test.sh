#!/usr/bin/env bash
# The board must not outlive whatever started it, even when the parent is
# SIGKILLed and no cleanup code runs.
#
# The stand-in parent is Python holding a `Popen(stdin=PIPE)`, as the native
# shell does. A shell `exec` or a `<(...)` pipe would make the test pass
# whether or not the guarantee holds.
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

WORK=$(mktemp -d)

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
}
on_exit cleanup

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
"""Stand in for the native shell: spawn the board, hold its stdin open and read its stderr."""
import shutil
import subprocess
import sys
import threading
import time

board, state, flags = sys.argv[1], sys.argv[2], sys.argv[3:]
argv = [sys.executable, board, "--no-open", "--port", "0",
        "--state-dir", state, *flags]
# The kernel closes both pipes when this process dies, however it dies, so the
# board's last words go to a stderr nobody reads any more.
child = subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.DEVNULL,
                         stderr=subprocess.PIPE)
with open(state + "/board.pid", "w") as fh:
    fh.write(str(child.pid))
with open(state + "/err.log", "wb", buffering=0) as err:
    threading.Thread(target=shutil.copyfileobj, args=(child.stderr, err, 1), daemon=True).start()
    time.sleep(100000)
PARENT

start_board() {
	local state=$1
	shift
	mkdir -p "$state"
	# Detached from stdout, or the command substitution waits on the parent for ever.
	python3 "$WORK/parent.py" "$BOARD" "$state" --config "$WORK/board.toml" "$@" \
		> /dev/null 2>&1 &
	echo $!
}

echo "== a board started with --exit-with-parent dies with its parent =="

PARENT_PID=$(start_board "$WORK/state" --exit-with-parent)
await_file "$WORK/state/board.pid" 25
BOARD_PID=$(cat "$WORK/state/board.pid" 2>/dev/null)

# Not `kill -0`, since an unreaped child stays a zombie that answers to signals.
if [ -n "$BOARD_PID" ] && await_line "$WORK/state/err.log" " on http://" 25; then
	pass "the board starts and serves"
else
	fail "the board never came up: $(tail -3 "$WORK/state/err.log" 2>/dev/null)"
	finish
fi

kill -9 "$PARENT_PID" 2>/dev/null
if await_gone "$BOARD_PID" 15; then
	pass "and stops on its own when the parent is SIGKILLed, leaving no orphan"
else
	fail "the board outlived a SIGKILLed parent (pid $BOARD_PID still running)"
fi

# An orphan would keep the state directory locked, so claim it again.
if python3 "$BOARD" --config "$WORK/board.toml" \
	--state-dir "$WORK/state" --dump-state > /dev/null 2>"$WORK/second.log"; then
	pass "and its state directory is free for the next board to claim"
else
	fail "the state directory is still held: $(tail -2 "$WORK/second.log")"
fi

echo "== and the test is only meaningful because the flag is what does it =="

# The control: without the flag the same kill leaves the board running.
CTRL_PARENT=$(start_board "$WORK/control")
await_file "$WORK/control/board.pid" 25
CTRL_BOARD=$(cat "$WORK/control/board.pid" 2>/dev/null)
# Once it serves, or its startup lines fail to write and end it for another reason.
await_line "$WORK/control/err.log" " on http://" 25
kill -9 "$CTRL_PARENT" 2>/dev/null
if [ -n "$CTRL_BOARD" ] && ! await_gone "$CTRL_BOARD" 6; then
	pass "without it the board survives, so the check above is real"
	kill -9 "$CTRL_BOARD" 2>/dev/null
else
	fail "the board stopped without the flag, so this test proves nothing"
fi

echo "== without the flag, nothing changes for a board run by hand =="

# A board started by hand does not stop when its launching shell exits.
OUT=$(python3 - "$BOARD" <<'PY' 2>&1
import sys
sys.path.insert(0, sys.argv[1])
from pullman import cli
print("default", cli.build_parser().parse_args([]).exit_with_parent)
print("flag", cli.build_parser().parse_args(["--exit-with-parent"]).exit_with_parent)
PY
)
[ "$(echo "$OUT" | sed -n 1p)" = "default False" ] \
	&& pass "the watchdog is off unless asked for" || fail "default: $OUT"
[ "$(echo "$OUT" | sed -n 2p)" = "flag True" ] \
	&& pass "and on when it is" || fail "flag: $OUT"

SHELL_SRC="$PKG/shell/BoardShell.swift"
grep -q -- '--exit-with-parent' "$SHELL_SRC" \
	&& pass "the native shell starts its board with the flag" \
	|| fail "the shell does not pass --exit-with-parent"
grep -q "process.standardInput = lifelinePipe" "$SHELL_SRC" \
	&& pass "and hands it the pipe the guarantee depends on" \
	|| fail "the shell does not give the child the lifeline pipe"

RUST_SRC="$PKG/shell/tauri/src/main.rs"
grep -q -- '"--exit-with-parent"' "$RUST_SRC" \
	&& pass "the Tauri shell starts its board with the flag" \
	|| fail "the Tauri shell does not pass --exit-with-parent"
grep -q '\.stdin(Stdio::piped())' "$RUST_SRC" \
	&& pass "and holds a pipe on its stdin" \
	|| fail "the Tauri shell does not give the child a stdin pipe to hold"

finish
