#!/usr/bin/env bash
# Tests for the ops board's pseudo-terminals (scripts/board/terminals.py).
#
# The hazard this covers is a backlog that is a window rather than a transcript.
# A program announces the modes it wants once, at the top of the stream — tmux
# sends the alternate screen and mouse reporting in its first kilobyte — and the
# backlog trims its front once it overflows. A browser attaching after that trim
# would be handed a screenful of output and no word about the modes it belongs
# to, which reads as a terminal that renders fine and cannot scroll.
#
# Everything runs against the real module and real pseudo-terminals, with a
# Python child standing in for the program. No tmux, no network. Run standalone:
#
#   bash scripts/tests/board-terminals-test.sh
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
BOARD="$ROOT/scripts/board"
FAILURES=0

fail() { echo "FAIL: $*" >&2; FAILURES=$((FAILURES + 1)); }
pass() { echo "  ok  $*"; }
section() { echo; echo "== $* =="; }

# Run a Python probe against the real module. Each prints one `ok`-prefixed line
# per assertion, or anything else to fail the check that wraps it.
probe() {
    local what="$1" script="$2" out
    out=$(PYTHONPATH="$BOARD" python3 -c "$script" 2>&1)
    if [ "$out" = "ok" ]; then pass "$what"; else fail "$what (got: $out)"; fi
}

section "a trimmed backlog still describes the right terminal"

# The whole failure in one probe: a child that announces its modes, then floods
# past the backlog bound so the announcement is trimmed away. What a fresh
# reader receives has to still carry the modes, or the terminal it paints into
# is not the one the program thinks it is talking to.
probe "the modes survive a trim that discards the bytes that set them" '
import time, terminals

child = (
    "import sys;"
    "sys.stdout.write(chr(27) + chr(91) + chr(63) + chr(49) + chr(48) + chr(52) + chr(57) + chr(104));"
    "sys.stdout.write(chr(27) + chr(91) + chr(63) + chr(49) + chr(48) + chr(48) + chr(54) + chr(104));"
    "sys.stdout.write(chr(120) * 400000);"
    "sys.stdout.flush();"
    "time.sleep(30)"
)
term = terminals.Terminal("probe", ["python3", "-c", "import time\n" + child])
try:
    deadline = time.time() + 20
    while term.dropped == 0 and time.time() < deadline:
        time.sleep(0.05)
    if term.dropped == 0:
        raise SystemExit("nothing was ever trimmed, so the probe proved nothing")

    retained = bytes(term.buffer)
    if b"\x1b[?1049h" in retained or b"\x1b[?1006h" in retained:
        raise SystemExit("the escapes were still in the backlog, so no trim was exercised")

    chunk, cursor = term.read_from(None)
    if not chunk.startswith(b"\x1b[?1049h\x1b[?1006h"):
        raise SystemExit("a fresh reader got no modes: " + repr(chunk[:40]))

    # And only once. A reader already in the stream was there for the real
    # escapes, so repeating them would switch screens under a live terminal.
    again, _ = term.read_from(cursor)
    if b"\x1b[?" in again:
        raise SystemExit("a mid-stream reader was sent the modes again: " + repr(again[:40]))
    print("ok")
finally:
    term.close()
'

# An untrimmed backlog still holds the real escapes, so synthesising a second
# copy would be pure noise ahead of them.
probe "an untrimmed backlog is replayed as-is" '
import time, terminals

term = terminals.Terminal("probe", ["python3", "-c", "import sys, time; sys.stdout.write(chr(27) + \"[?1049h\" + \"hello\"); sys.stdout.flush(); time.sleep(30)"])
try:
    deadline = time.time() + 20
    while b"hello" not in bytes(term.buffer) and time.time() < deadline:
        time.sleep(0.05)
    chunk, _ = term.read_from(None)
    if chunk != b"\x1b[?1049hhello":
        raise SystemExit("the backlog was not replayed verbatim: " + repr(chunk))
    print("ok")
finally:
    term.close()
'

section "what is replayed is the current state, not the first thing seen"

# A mode the program turned back off must be replayed off. Replaying the set
# alone would leave a reader reporting mouse events at a program that stopped
# asking for them, which is a screenful of escape gibberish typed into it.
probe "a mode set and then reset is replayed as reset" '
import time, terminals

child = (
    "import sys, time;"
    "sys.stdout.write(chr(27) + \"[?1000h\");"
    "sys.stdout.write(chr(27) + \"[?1000l\");"
    "sys.stdout.write(\"x\" * 400000);"
    "sys.stdout.flush();"
    "time.sleep(30)"
)
term = terminals.Terminal("probe", ["python3", "-c", child])
try:
    deadline = time.time() + 20
    while term.dropped == 0 and time.time() < deadline:
        time.sleep(0.05)
    if term.dropped == 0:
        raise SystemExit("nothing was ever trimmed, so the probe proved nothing")
    chunk, _ = term.read_from(None)
    if not chunk.startswith(b"\x1b[?1000l"):
        raise SystemExit("expected the reset, got: " + repr(chunk[:40]))
    print("ok")
finally:
    term.close()
'

# One escape can carry several modes, which is how tmux sends them. Each is its
# own switch, so a reader has to be told about all of them.
probe "every mode in a multi-parameter escape is carried" '
import time, terminals

child = (
    "import sys, time;"
    "sys.stdout.write(chr(27) + \"[?1000;1002;1006h\");"
    "sys.stdout.write(\"x\" * 400000);"
    "sys.stdout.flush();"
    "time.sleep(30)"
)
term = terminals.Terminal("probe", ["python3", "-c", child])
try:
    deadline = time.time() + 20
    while term.dropped == 0 and time.time() < deadline:
        time.sleep(0.05)
    if term.dropped == 0:
        raise SystemExit("nothing was ever trimmed, so the probe proved nothing")
    chunk, _ = term.read_from(None)
    if not chunk.startswith(b"\x1b[?1000h\x1b[?1002h\x1b[?1006h"):
        raise SystemExit("a mode was dropped: " + repr(chunk[:40]))
    print("ok")
finally:
    term.close()
'

# The escapes arrive as bytes off a pty, not as messages, so one can land either
# side of a read boundary. A scan that only ever saw whole chunks would miss it
# and the reader would be told nothing about that mode.
probe "an escape split across two reads is still seen" '
import time, terminals

child = (
    "import sys, time;"
    "sys.stdout.write(chr(27) + \"[?10\"); sys.stdout.flush(); time.sleep(0.4);"
    "sys.stdout.write(\"49h\"); sys.stdout.flush();"
    "sys.stdout.write(\"x\" * 400000); sys.stdout.flush();"
    "time.sleep(30)"
)
term = terminals.Terminal("probe", ["python3", "-c", child])
try:
    deadline = time.time() + 20
    while term.dropped == 0 and time.time() < deadline:
        time.sleep(0.05)
    if term.dropped == 0:
        raise SystemExit("nothing was ever trimmed, so the probe proved nothing")
    chunk, _ = term.read_from(None)
    if not chunk.startswith(b"\x1b[?1049h"):
        raise SystemExit("the split escape was missed: " + repr(chunk[:40]))
    print("ok")
finally:
    term.close()
'

echo
if [ "$FAILURES" -eq 0 ]; then
    echo "board-terminals-test: all checks passed"
    exit 0
fi
echo "board-terminals-test: $FAILURES check(s) failed" >&2
exit 1
