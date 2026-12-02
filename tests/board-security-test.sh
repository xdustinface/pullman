#!/usr/bin/env bash
# What the board keeps private: the lock file that records its tokenised URL,
# the temp folder its transcripts and traces go in, and the session cookie that
# stands in for the token in the browser.
#
# Everything runs in a work directory: HOME, TMPDIR and the state root all point
# into it, and the one server started is bound to an ephemeral loopback port
# with a stand-in board and no sessions. Run standalone:
#
#   bash scripts/tests/board-security-test.sh
set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
BOARD="$ROOT/scripts/board"
WORK=$(mktemp -d)
FAILED=0

cleanup() { chmod -R u+rwx "$WORK" 2>/dev/null; rm -rf "$WORK"; }
trap cleanup EXIT

pass() { printf '  ok  %s\n' "$1"; }
fail() { printf '  NOT OK  %s\n' "$1"; FAILED=$((FAILED + 1)); }

mkdir -p "$WORK/home" "$WORK/tmp"
py() {
    HOME="$WORK/home" TMPDIR="${TMPDIR_OVERRIDE:-$WORK/tmp}" PATCHLY_BOARD_STATE_ROOT="$WORK/root" \
        PYTHONPATH="$BOARD" python3 -c "$1" 2>&1
}

echo "== the lock file holding the tokenised URL is readable by its owner only =="
out=$(py "
import os, pathlib, stat, state
fresh = pathlib.Path('$WORK/fresh')
state.adopt(fresh)
state.hold(fresh, url='http://127.0.0.1:1/?t=secret')
print('fresh', oct(stat.S_IMODE((fresh / state.LOCK_FILE).stat().st_mode)))
")
[ "$out" = "fresh 0o600" ] && pass "a new lock file is created 0600" || fail "new lock: $out"

out=$(py "
import os, pathlib, stat, state
old = pathlib.Path('$WORK/old')
old.mkdir()
(old / state.LOCK_FILE).write_text('{}')
os.chmod(old / state.LOCK_FILE, 0o644)
state.adopt(old)
state.hold(old, url='http://127.0.0.1:1/?t=secret')
state.note_url('http://127.0.0.1:2/?t=secret')
print('old', oct(stat.S_IMODE((old / state.LOCK_FILE).stat().st_mode)))
")
[ "$out" = "old 0o600" ] \
    && pass "and one an earlier run left 0644 is tightened before the URL is written" \
    || fail "old lock: $out"

echo
if [ "$FAILED" -eq 0 ]; then echo "board-security: all checks passed"; else echo "board-security: $FAILED failed"; fi
[ "$FAILED" -eq 0 ]
