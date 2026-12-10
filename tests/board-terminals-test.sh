#!/usr/bin/env bash
# The board's pseudo-terminals, against the real module and real ptys with a
# Python child standing in for the program.
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# Runs a Python probe. Each assertion prints one `ok` line, and anything else fails.
probe() {
    local what="$1" script="$2" out
    out=$(PYTHONPATH="$BOARD" python3 -c "$script" 2>&1)
    if [ "$out" = "ok" ]; then pass "$what"; else fail "$what (got: $out)"; fi
}

section "a trimmed backlog still describes the right terminal"

# A reader attaching after the trim must still be told the modes the program set
# at the top of the stream, or the terminal renders but cannot scroll.
probe "the modes survive a trim that discards the bytes that set them" '
import time
from pullman import terminals
terminals.BACKLOG_BYTES = 4096

child = (
    "import sys;"
    "sys.stdout.write(chr(27) + chr(91) + chr(63) + chr(49) + chr(48) + chr(52) + chr(57) + chr(104));"
    "sys.stdout.write(chr(27) + chr(91) + chr(63) + chr(49) + chr(48) + chr(48) + chr(54) + chr(104));"
    "sys.stdout.write(chr(120) * 20000);"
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

    # Only once: a reader already in the stream saw the real escapes.
    again, _ = term.read_from(cursor)
    if b"\x1b[?" in again:
        raise SystemExit("a mid-stream reader was sent the modes again: " + repr(again[:40]))
    print("ok")
finally:
    term.close()
'

probe "an untrimmed backlog is replayed as-is" '
import time
from pullman import terminals
terminals.BACKLOG_BYTES = 4096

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

# A mode turned back off is replayed off, or the reader keeps sending mouse events.
probe "a mode set and then reset is replayed as reset" '
import time
from pullman import terminals
terminals.BACKLOG_BYTES = 4096

child = (
    "import sys, time;"
    "sys.stdout.write(chr(27) + \"[?1000h\");"
    "sys.stdout.write(chr(27) + \"[?1000l\");"
    "sys.stdout.write(\"x\" * 20000);"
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

probe "every mode in a multi-parameter escape is carried" '
import time
from pullman import terminals
terminals.BACKLOG_BYTES = 4096

child = (
    "import sys, time;"
    "sys.stdout.write(chr(27) + \"[?1000;1002;1006h\");"
    "sys.stdout.write(\"x\" * 20000);"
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

# An escape can straddle a read boundary.
probe "an escape split across two reads is still seen" '
import time
from pullman import terminals
terminals.BACKLOG_BYTES = 4096

child = (
    "import sys, time;"
    "sys.stdout.write(chr(27) + \"[?10\"); sys.stdout.flush(); time.sleep(0.4);"
    "sys.stdout.write(\"49h\"); sys.stdout.flush();"
    "sys.stdout.write(\"x\" * 20000); sys.stdout.flush();"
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

section "a reader that falls behind never has bytes trimmed out from under it"

# The trim never cuts bytes a registered reader has not consumed.
probe "a lagging registered reader still receives every byte" '
import time
from pullman import terminals

terminals.BACKLOG_BYTES = 64 * 1024
child = (
    "import sys, time;"
    "sys.stdout.write(chr(97) * 300000); sys.stdout.flush();"
    "time.sleep(30)"
)
term = terminals.Terminal("probe", ["python3", "-c", child], strip_mouse=True)
try:
    rid = term.register_reader()
    # Do not read at all while the flood lands, which is the stalled browser.
    deadline = time.time() + 25
    while term.dropped + len(term.buffer) < 300000 and time.time() < deadline:
        time.sleep(0.05)
    if term.dropped:
        raise SystemExit(f"{term.dropped} bytes were trimmed past a registered reader")
    got, _ = term.read_from(None)
    if len(got) != 300000:
        raise SystemExit(f"the reader caught up to {len(got)} of 300000 bytes")
    print("ok")
finally:
    term.close()
'

probe "with nobody registered, the backlog stays bounded as before" '
import time
from pullman import terminals

terminals.BACKLOG_BYTES = 64 * 1024
child = (
    "import sys, time;"
    "sys.stdout.write(chr(97) * 300000); sys.stdout.flush();"
    "time.sleep(30)"
)
term = terminals.Terminal("probe", ["python3", "-c", child], strip_mouse=True)
try:
    deadline = time.time() + 25
    while term.dropped + len(term.buffer) < 300000 and time.time() < deadline:
        time.sleep(0.05)
    if not term.dropped:
        raise SystemExit("nothing was trimmed, so the bound did not apply")
    if len(term.buffer) > terminals.BACKLOG_BYTES:
        raise SystemExit(f"the buffer held {len(term.buffer)} bytes over the bound")
    print("ok")
finally:
    term.close()
'

# Past the runaway cap the trim proceeds over a stalled reader, reported as a gap.
probe "a reader that never consumes is overridden at the runaway cap" '
import time
from pullman import terminals

terminals.BACKLOG_BYTES = 64 * 1024
terminals.RUNAWAY_BACKLOG_BYTES = 128 * 1024
child = (
    "import sys, time;"
    "sys.stdout.write(chr(97) * 300000); sys.stdout.flush();"
    "time.sleep(30)"
)
term = terminals.Terminal("probe", ["python3", "-c", child], strip_mouse=True)
try:
    term.register_reader()
    deadline = time.time() + 25
    while term.dropped + len(term.buffer) < 300000 and time.time() < deadline:
        time.sleep(0.05)
    if not term.dropped:
        raise SystemExit("the runaway cap never overrode the stuck reader")
    print("ok")
finally:
    term.close()
'

section "the program never starts up believing it is 80x24"

# The child must read its intended size from the first instruction, never the
# fresh pty's 80x24. Repeated, since a race usually won passes a single run.
probe "the very first thing a child reads is the size it was created at" '
import time
from pullman import terminals

# Prints its window size before doing anything else, as the attach would read it.
child = (
    "import fcntl, struct, sys, termios, time;"
    "s = struct.unpack(chr(72)*4, fcntl.ioctl(0, termios.TIOCGWINSZ, bytes(8)));"
    "sys.stdout.write(\"SIZE %d %d\\n\" % (s[0], s[1])); sys.stdout.flush();"
    "time.sleep(30)"
)
seen = []
for _ in range(8):
    term = terminals.Terminal("probe", ["python3", "-c", child], size=(41, 192))
    try:
        deadline = time.time() + 20
        while b"SIZE" not in bytes(term.buffer) and time.time() < deadline:
            time.sleep(0.02)
        out = bytes(term.buffer).decode("utf-8", "replace")
        line = [ln for ln in out.splitlines() if "SIZE" in ln]
        if not line:
            raise SystemExit("the child never reported its size: " + repr(out[:120]))
        seen.append(line[0].strip())
    finally:
        term.close()
wrong = [s for s in seen if s != "SIZE 41 192"]
if wrong:
    raise SystemExit(
        str(len(wrong)) + " of " + str(len(seen)) + " runs started at the wrong size: " + repr(wrong)
    )
print("ok")
'

# The recorded size matches the child's, so a resize to that size is deduped.
probe "the terminal records the size its child set, clamped the same way" '
from pullman import terminals

term = terminals.Terminal("probe", ["python3", "-c", "import time; time.sleep(30)"], size=(41, 192))
try:
    if term.size != (41, 192):
        raise SystemExit("recorded " + repr(term.size) + ", not the size it was created at")
    # Out of range on both axes, to prove one clamp serves both places.
    huge = terminals.Terminal("probe2", ["python3", "-c", "import time; time.sleep(30)"], size=(9999, 1))
    try:
        if huge.size != (200, 20):
            raise SystemExit("clamped to " + repr(huge.size) + ", not the documented bounds")
    finally:
        huge.close()
    print("ok")
finally:
    term.close()
'

section "a re-attached reader carries on rather than repainting"

# A cursor at the live edge gets nothing, so a kept terminal is never redrawn twice.
probe "a cursor at the live edge is served nothing, while no cursor is served everything" '
from pullman import terminals

term = terminals.Terminal("probe", ["python3", "-c", "import time; time.sleep(30)"])
try:
    term.buffer.extend(b"hello there")
    whole, edge = term.read_from(None)
    if whole != b"hello there":
        raise SystemExit("a fresh reader was served " + repr(whole))
    again, still = term.read_from(edge)
    if again:
        raise SystemExit("a resumed reader was served " + repr(again) + " it already had")
    if still != edge:
        raise SystemExit("the resumed cursor moved to " + str(still))
    term.buffer.extend(b" and more")
    rest, _ = term.read_from(edge)
    if rest != b" and more":
        raise SystemExit("a resumed reader was served " + repr(rest))
    print("ok")
finally:
    term.close()
'

# An offset is honoured only for the pty it was measured in.
probe "a position from another pty is refused rather than trusted" '
from pullman import terminals

term = terminals.Terminal("probe", ["python3", "-c", "import time; time.sleep(30)"])
try:
    if term.resume_cursor(term.epoch + ":40") != 40:
        raise SystemExit("its own position was not honoured")
    for bad in ("deadbeef:40", "40", "", None, term.epoch + ":x"):
        if term.resume_cursor(bad) is not None:
            raise SystemExit("accepted " + repr(bad))
    print("ok")
finally:
    term.close()
'

section "history outlives the pty that produced it"

# A pty replays only what the session still holds, so the board keeps its own
# copy. The record ends where the live replay begins, so no seam shows twice.
probe "a replaced pty keeps the history its successor cannot replay" '
import pathlib, tempfile, time
from pullman import cache, terminals

tmp = pathlib.Path(tempfile.mkdtemp())
cache.cache_dir = lambda name: tmp

loud = ("import sys,time\n"
        "for i in range(200): sys.stdout.write(chr(65)+\"NCIENT-%d\\r\\n\" % i)\n"
        "sys.stdout.flush()\ntime.sleep(30)")
first = terminals.Terminal("probe", ["python3", "-c", loud])
deadline = time.time() + 15
while b"NCIENT-199" not in bytes(first.buffer) and time.time() < deadline:
    time.sleep(0.05)
if b"NCIENT-199" not in bytes(first.buffer):
    raise SystemExit("the first pty never printed")
first.close()

quiet = "import sys,time\nsys.stdout.write(\"RECENT\\r\\n\")\nsys.stdout.flush()\ntime.sleep(30)"
second = terminals.Terminal("probe", ["python3", "-c", quiet])
deadline = time.time() + 15
while b"RECENT" not in bytes(second.buffer) and time.time() < deadline:
    time.sleep(0.05)
try:
    live, _ = second.read_from(None)
    hist = second.history_before_this_pty()
    if b"NCIENT-7" in live:
        raise SystemExit("the new pty replayed the old one, so this proves nothing")
    if b"NCIENT-7" not in hist:
        raise SystemExit("the history lost what the live stream cannot replay")
    if b"RECENT" in hist:
        raise SystemExit("the history overlaps the live replay and would draw it twice")
    print("ok")
finally:
    second.close()
'

# Bytes trimmed off a long-lived pty's backlog are still served from the transcript.
probe "a pty that outlives its own backlog still serves what it dropped" '
import pathlib, tempfile, time
from pullman import cache, terminals

tmp = pathlib.Path(tempfile.mkdtemp())
cache.cache_dir = lambda name: tmp
# The trim is proportional, so a small backlog takes the same path as a large one.
terminals.BACKLOG_BYTES = 4096

burst = ("import sys\n"
         "for i in range(4000): sys.stdout.write(\"LINE-%04d\\r\\n\" % i)\n"
         "sys.stdout.flush()\nimport time; time.sleep(30)")
term = terminals.Terminal("rolled", ["python3", "-c", burst])
deadline = time.time() + 20
while time.time() < deadline:
    with term.lock:
        if term.dropped > 0 and b"LINE-3999" in bytes(term.buffer):
            break
    time.sleep(0.05)
try:
    with term.lock:
        dropped = term.dropped
    if dropped <= 0:
        raise SystemExit("the backlog never overran, so this proves nothing")

    live, _ = term.read_from(None)
    hist = term.history_before_this_pty()
    if b"LINE-0000" in live:
        raise SystemExit("the live replay still holds the oldest line; the backlog did not trim")
    if b"LINE-0000" not in hist:
        raise SystemExit("history dropped what the stream had already trimmed — the hole")
    # And the seam still meets exactly once.
    if b"LINE-3999" in hist:
        raise SystemExit("history ran into the live replay and would draw it twice")
    if b"LINE-3999" not in live:
        raise SystemExit("the newest line reached neither half")
    print("ok")
finally:
    term.close()
'

# The replay strips erase-display sequences, which would wipe everything above them.
probe "a replayed transcript cannot erase itself on the way in" '
from pullman import terminals

# Every spelling of erase-display, since a missed one still loses everything above it.
for spelling in (b"\x1b[J", b"\x1b[0J", b"\x1b[1J", b"\x1b[2J", b"\x1b[3J"):
    raw = b"OLD-LINE\r\n" + spelling + b"NEW-LINE\r\n"
    out = terminals.Terminal._replayable(raw)
    if b"OLD-LINE" not in out:
        raise SystemExit("the replay dropped the history it was meant to carry")
    if spelling in out:
        raise SystemExit("erase-display %r survived, so the replay still wipes itself" % spelling)
    if b"NEW-LINE" not in out:
        raise SystemExit("the replay lost what followed the clear")

# Cursor motion and colour stay: stripping them recovers nothing and breaks in-place updates.
keep = b"\x1b[31mRED\x1b[0m\r\n\x1b[2A\x1b[Hmoved\r\n"
if terminals.Terminal._replayable(keep) != keep:
    raise SystemExit("something other than erase-display was stripped")

# A `J` that is not an erase-display is left alone.
plain = b"a J in prose, and \x1b[38;5;9mcolour\x1b[0m\r\n"
if terminals.Terminal._replayable(plain) != plain:
    raise SystemExit("a bare J or an SGR sequence was mangled")
print("ok")
'

# A stream's first chunk is the session's repaint, whose clears would wipe the
# replayed history, so a reader can start at the live edge instead.
probe "the live edge skips the backlog entirely, and a live read still resumes from it" '
import pathlib, tempfile, time
from pullman import cache, terminals

tmp = pathlib.Path(tempfile.mkdtemp())
cache.cache_dir = lambda name: tmp

speak = ("import sys,time\n"
         "sys.stdout.write(\"BACKLOG\\r\\n\"); sys.stdout.flush()\n"
         "time.sleep(30)")
term = terminals.Terminal("edge", ["python3", "-c", speak])
deadline = time.time() + 15
while b"BACKLOG" not in bytes(term.buffer) and time.time() < deadline:
    time.sleep(0.05)
try:
    if b"BACKLOG" not in bytes(term.buffer):
        raise SystemExit("the pty never printed, so this proves nothing")

    edge = term.live_edge()
    # A reader starting at the edge gets none of the earlier screen paints.
    chunk, cursor = term.read_from(edge)
    if b"BACKLOG" in chunk:
        raise SystemExit("the backlog was replayed over the history after all")
    if cursor != edge:
        raise SystemExit("a reader at the edge was moved: %d != %d" % (cursor, edge))

    # The edge is a real position: reading from the front still hands over everything.
    whole, _ = term.read_from(None)
    if b"BACKLOG" not in whole:
        raise SystemExit("reading from the front stopped returning the backlog")
    if edge <= 0:
        raise SystemExit("the edge must be a real offset")

    # A reader at the frame edge gets the last screen paint, so an idle session still
    # shows its input box.
    with term.lock:
        term.buffer.extend(b"OLD-FRAME\x1b[2JCURRENT-FRAME")
    frame, _ = term.read_from(term.frame_edge())
    if not frame.startswith(b"\x1b[2J"):
        raise SystemExit("the frame edge does not land on the last paint boundary")
    if b"CURRENT-FRAME" not in frame or b"OLD-FRAME" in frame:
        raise SystemExit("the frame edge replays the wrong frame: %r" % frame[:40])
    # With no paint in the buffer it degrades to the live edge.
    term2 = terminals.Terminal("edge2", ["python3", "-c", speak])
    deadline = time.time() + 15
    while b"BACKLOG" not in bytes(term2.buffer) and time.time() < deadline:
        time.sleep(0.05)
    try:
        if term2.frame_edge() != term2.live_edge():
            raise SystemExit("with no frame the edge must be the live edge")
    finally:
        term2.close()
finally:
    term.close()
print("ok")
'

section "the trace records nothing unless asked for"

# Tracing keeps everything a session prints, secrets included, so it is opt-in.
probe "with no switch set nothing is traced, and the switch turns it on" '
import os, pathlib, subprocess, sys, tempfile
env = {k: v for k, v in os.environ.items() if k != "PULLMAN_TRACE"}
ask = "from pullman import terminals; print(terminals.TRACE_ENABLED)"
got = [subprocess.run([sys.executable, "-c", ask], env=dict(env, **extra), text=True,
                      capture_output=True).stdout.strip()
       for extra in ({}, {"PULLMAN_TRACE": "0"}, {"PULLMAN_TRACE": "1"})]
if got != ["False", "False", "True"]:
    raise SystemExit("unset, 0 and 1 gave " + repr(got))

from pullman import cache, terminals
with tempfile.TemporaryDirectory() as tmp:
    cache.cache_dir = lambda name: pathlib.Path(tmp)
    terminals.TRACE_ENABLED = False
    term = terminals.Terminal("probe", ["python3", "-c", "import time; time.sleep(30)"])
    try:
        term.trace(b"a secret")
        term.note("a reader note")
        if list(pathlib.Path(tmp).iterdir()):
            raise SystemExit("traced with the switch off: " + repr(os.listdir(tmp)))
    finally:
        term.close()
print("ok")
'

section "the trace can be lined up with the clock"

# The stamp index maps the page's loss reports to trace offsets, so it rolls with the trace.
probe "each stamp names a real offset in the trace beside it" '
import pathlib, tempfile
from pullman import cache, terminals

# A directory of its own, so a probe never writes into the trace of a real board.
with tempfile.TemporaryDirectory() as tmp:
    cache.cache_dir = lambda name: pathlib.Path(tmp)
    terminals.TRACE_ENABLED = True
    term = terminals.Terminal("probe", ["python3", "-c", "import time; time.sleep(30)"])
    try:
        term.trace(b"first chunk")
        term.traced_at = 0.0
        term.trace(b"second chunk")
        traced = pathlib.Path(tmp) / "probe.bin"
        index = pathlib.Path(tmp) / "probe.idx"
        stamps = [ln.split() for ln in index.read_text("utf-8").splitlines()]
        if len(stamps) != 2:
            raise SystemExit("wrote " + str(len(stamps)) + " stamps for two chunks")
        if int(stamps[-1][1]) != traced.stat().st_size:
            raise SystemExit("the last stamp names byte " + stamps[-1][1]
                             + " of a " + str(traced.stat().st_size) + " byte trace")
        if int(stamps[0][1]) != len(b"first chunk"):
            raise SystemExit("the first stamp names byte " + stamps[0][1])
        print("ok")
    finally:
        term.close()
'

probe "the index rolls with the trace it indexes" '
import pathlib, tempfile
from pullman import cache, terminals

with tempfile.TemporaryDirectory() as tmp:
    cache.cache_dir = lambda name: pathlib.Path(tmp)
    terminals.TRACE_ENABLED = True
    terminals.TRACE_MAX_BYTES = 64
    term = terminals.Terminal("probe", ["python3", "-c", "import time; time.sleep(30)"])
    try:
        for _ in range(4):
            term.traced_at = 0.0
            term.trace(b"x" * 40)
        traced = pathlib.Path(tmp) / "probe.bin"
        index = pathlib.Path(tmp) / "probe.idx"
        if not (pathlib.Path(tmp) / "probe.1.idx").is_file():
            raise SystemExit("the index did not roll with the trace")
        last = int(index.read_text("utf-8").splitlines()[-1].split()[1])
        if last != traced.stat().st_size:
            raise SystemExit("after the roll a stamp names byte " + str(last)
                             + " of a " + str(traced.stat().st_size) + " byte trace")
        print("ok")
    finally:
        term.close()
        terminals.TRACE_MAX_BYTES = 16 * 1024 * 1024
'

section "mouse reporting is filtered out where nothing needs it"

# Mouse reporting turns a drag into input instead of a selection. Stripping is
# opt-in, since a multiplexer in between makes the requests its own.
probe "a mouse-enable request never reaches a reader that strips them" '
import time
from pullman import terminals

child = (
    "import sys, time;"
    "sys.stdout.write(chr(27) + \"[?1049h\");"
    "sys.stdout.write(chr(27) + \"[?1000h\" + chr(27) + \"[?1002h\" + chr(27) + \"[?1006h\");"
    "sys.stdout.write(\"hello\");"
    "sys.stdout.flush();"
    "time.sleep(30)"
)
term = terminals.Terminal("probe", ["python3", "-c", child], strip_mouse=True)
try:
    deadline = time.time() + 20
    while b"hello" not in bytes(term.buffer) and time.time() < deadline:
        time.sleep(0.05)
    chunk, _ = term.read_from(None)
    for mode in (b"1000", b"1002", b"1006"):
        if b"\x1b[?" + mode in chunk:
            raise SystemExit("a mouse mode got through: " + repr(chunk))
    # The alternate screen must survive this filter.
    if b"\x1b[?1049h" not in chunk:
        raise SystemExit("the alternate screen was swallowed too: " + repr(chunk))
    if b"hello" not in chunk:
        raise SystemExit("the output itself was lost: " + repr(chunk))
    print("ok")
finally:
    term.close()
'

# A request split by a read boundary is two fragments that neither match alone.
probe "a mouse-enable request split across two reads is still filtered" '
import time
from pullman import terminals

child = (
    "import sys, time;"
    "sys.stdout.write(chr(27) + \"[?10\"); sys.stdout.flush(); time.sleep(0.5);"
    "sys.stdout.write(\"02h\" + \"hello\"); sys.stdout.flush();"
    "time.sleep(30)"
)
term = terminals.Terminal("probe", ["python3", "-c", child], strip_mouse=True)
try:
    deadline = time.time() + 20
    while b"hello" not in bytes(term.buffer) and time.time() < deadline:
        time.sleep(0.05)
    chunk, _ = term.read_from(None)
    if b"1002" in chunk or b"\x1b[?" in chunk:
        raise SystemExit("the split request was reassembled into the stream: " + repr(chunk))
    if b"hello" not in chunk:
        raise SystemExit("the output itself was lost: " + repr(chunk))
    print("ok")
finally:
    term.close()
'

# Only an unfinished escape is held back, briefly. Visible output passes at once.
probe "output is passed on immediately, with only the unfinished escape held" '
import time
from pullman import terminals

child = (
    "import sys, time;"
    "sys.stdout.write(\"done\" + chr(27) + \"[?20\"); sys.stdout.flush();"
    "time.sleep(30)"
)
term = terminals.Terminal("probe", ["python3", "-c", child], strip_mouse=True)
try:
    deadline = time.time() + 20
    while b"done" not in bytes(term.buffer) and time.time() < deadline:
        time.sleep(0.05)
    time.sleep(terminals.HELD_MODE_GRACE + 1)
    chunk, _ = term.read_from(None)
    if chunk != b"done":
        raise SystemExit("the reader saw more or less than the output: " + repr(chunk))
    print("ok")
finally:
    term.close()
'

# A fragment that cannot become a mode request is released on the same timer.
probe "a fragment that cannot become a mode request is still released" '
import time
from pullman import terminals

child = (
    "import sys, time;"
    "sys.stdout.write(\"done\" + chr(27) + \"[38;5\"); sys.stdout.flush();"
    "time.sleep(30)"
)
term = terminals.Terminal("probe", ["python3", "-c", child], strip_mouse=True)
try:
    deadline = time.time() + 20
    while b"done" not in bytes(term.buffer) and time.time() < deadline:
        time.sleep(0.05)
    deadline = time.time() + 20
    while b"38;5" not in bytes(term.buffer) and time.time() < deadline:
        time.sleep(0.05)
    chunk, _ = term.read_from(None)
    if chunk != b"done\x1b[38;5":
        raise SystemExit("the held fragment was not released intact: " + repr(chunk))
    print("ok")
finally:
    term.close()
'

# Holding the first half of a split request until the second arrives keeps the
# escape from reassembling in the reader after an idle gap.
probe "a mouse request split by a read boundary AND an idle gap is filtered" '
import time
from pullman import terminals

child = (
    "import sys, time;"
    "sys.stdout.write(chr(27) + \"[?1049;1000\"); sys.stdout.flush();"
    "time.sleep(" + str(terminals.HELD_MODE_GRACE + 1.5) + ");"
    "sys.stdout.write(\"h\" + \"hello\"); sys.stdout.flush();"
    "time.sleep(30)"
)
term = terminals.Terminal("probe", ["python3", "-c", child], strip_mouse=True)
try:
    deadline = time.time() + 30
    while b"hello" not in bytes(term.buffer) and time.time() < deadline:
        time.sleep(0.05)
    chunk, _ = term.read_from(None)
    if b"1000" in chunk:
        raise SystemExit("mouse reporting reached the reader switched on: " + repr(chunk))
    if b"hello" not in chunk:
        raise SystemExit("the output itself was lost: " + repr(chunk))
    if b"\x1b[?1049h" not in chunk:
        raise SystemExit("the alternate screen was dropped with it: " + repr(chunk))
    print("ok")
finally:
    term.close()
'

# A terminal that has not asked for the filter is untouched.
probe "a terminal that does not strip passes mouse reporting straight through" '
import time
from pullman import terminals

child = (
    "import sys, time;"
    "sys.stdout.write(chr(27) + \"[?1002h\" + \"hello\");"
    "sys.stdout.flush();"
    "time.sleep(30)"
)
term = terminals.Terminal("probe", ["python3", "-c", child])
try:
    deadline = time.time() + 20
    while b"hello" not in bytes(term.buffer) and time.time() < deadline:
        time.sleep(0.05)
    chunk, _ = term.read_from(None)
    if chunk != b"\x1b[?1002hhello":
        raise SystemExit("the stream was not passed through verbatim: " + repr(chunk))
    print("ok")
finally:
    term.close()
'

section "a terminal somebody is reading is never swept"

# A terminal that is only being read, never typed into, is not swept.
probe "a registered reader keeps its terminal, however long since anything was typed" '
import time
from pullman import terminals

pool = terminals.Terminals()
term = pool.open("probe", ["python3", "-c", "import time; time.sleep(30)"])
try:
    term.register_reader()
    # Older than any sweep would tolerate.
    term.touched = time.time() - 10_000
    gone = pool.sweep(timeout=90)
    if gone:
        raise SystemExit("swept " + repr(gone) + " out from under its reader")
    if not term.alive:
        raise SystemExit("the terminal was closed under its reader")
    print("ok")
finally:
    pool.close("probe")
'

probe "a terminal nobody is reading is still swept" '
import time
from pullman import terminals

pool = terminals.Terminals()
term = pool.open("probe", ["python3", "-c", "import time; time.sleep(30)"])
try:
    term.touched = time.time() - 10_000
    gone = pool.sweep(timeout=90)
    if gone != ["probe"]:
        raise SystemExit("an abandoned terminal was kept: " + repr(gone))
    print("ok")
finally:
    pool.close("probe")
'

probe "a reader mid-reconnect still holds its terminal" '
import time
from pullman import terminals

pool = terminals.Terminals()
term = pool.open("probe", ["python3", "-c", "import time; time.sleep(30)"])
try:
    rid = term.register_reader()
    # Between a stream ending and the browser coming back, the terminal is not swept either.
    term.drop_reader(rid)
    term.touched = time.time() - 10_000
    gone = pool.sweep(timeout=90)
    if gone:
        raise SystemExit("swept " + repr(gone) + " while its reader was reconnecting")
    print("ok")
finally:
    pool.close("probe")
'

probe "being read counts as activity" '
import time
from pullman import terminals

term = terminals.Terminal("probe", ["python3", "-c", "import time; time.sleep(30)"])
try:
    rid = term.register_reader()
    term.touched = time.time() - 10_000
    _, cursor = term.read_from(None)
    term.update_reader(rid, cursor)
    if time.time() - term.touched > 5:
        raise SystemExit("reading left the terminal looking idle")
    print("ok")
finally:
    term.close()
'

section "a resume cursor is only believed in the pty that issued it"

# An offset from another pty is refused rather than read as already up to date.
probe "two terminals do not share a cursor space, in this process or the next" '
import subprocess, sys
from pullman import terminals

a = terminals.Terminal("a", ["python3", "-c", "import time; time.sleep(5)"])
b = terminals.Terminal("b", ["python3", "-c", "import time; time.sleep(5)"])
try:
    if a.epoch == b.epoch:
        raise SystemExit("both terminals claim the same cursor space")
    # A board restarted in place counts its terminals from zero again.
    first = "from pullman import terminals; t = terminals.Terminal(*" + repr(("a", ["true"])) + "); print(t.epoch); t.close()"
    other = subprocess.run([sys.executable, "-c", first], capture_output=True, text=True).stdout.strip()
    if not other or other == a.epoch:
        raise SystemExit("the first terminal of another process shares this one: " + repr(other))
    print("ok")
finally:
    a.close()
    b.close()
'

probe "a cursor from an older pty is refused, and its own is kept" '
import time
from pullman import terminals

child = "import sys, time; sys.stdout.write(chr(120) * 5000); sys.stdout.flush(); time.sleep(30)"
term = terminals.Terminal("probe", ["python3", "-c", child])
try:
    deadline = time.time() + 20
    while len(term.buffer) < 5000 and time.time() < deadline:
        time.sleep(0.05)
    if len(term.buffer) < 5000:
        raise SystemExit("the output never arrived, so the probe proved nothing")

    if term.resume_cursor(term.epoch + ":120") != 120:
        raise SystemExit("a cursor from this pty was not honoured")
    for foreign in ("999:120", "120", "", None, term.epoch + ":x"):
        if term.resume_cursor(foreign) is not None:
            raise SystemExit("believed a cursor it could not vouch for: " + repr(foreign))

    # Refusing it repaints the reader from what the terminal holds.
    fresh, _ = term.read_from(term.resume_cursor("999:900000"))
    if len(fresh) < 5000:
        raise SystemExit("a refused cursor still cost the reader the backlog")
    skipped, _ = term.read_from(900000)
    if skipped:
        raise SystemExit("the probe is wrong: a stale offset returned data")
    print("ok")
finally:
    term.close()
'

section "a reader reconnecting does not lose the bytes in flight"

# The trim's floor holds while a browser reconnects and briefly has no reader registered.
probe "the floor survives the window between one stream and the next" '
import time
from pullman import terminals
terminals.BACKLOG_BYTES = 4096

child = (
    "import sys, time;"
    "time.sleep(1);"
    "sys.stdout.write(chr(120) * 200000);"
    "sys.stdout.flush();"
    "time.sleep(30)"
)
term = terminals.Terminal("probe", ["python3", "-c", "import time\n" + child])
try:
    # Registered and dropped before the flood, the shape of a reconnect.
    rid = term.register_reader()
    term.drop_reader(rid)

    # Measured on everything received, since the buffer length stays pinned at the bound.
    deadline = time.time() + 20
    while term.dropped + len(term.buffer) < 100000 and time.time() < deadline:
        time.sleep(0.05)
    if term.dropped + len(term.buffer) < 100000:
        raise SystemExit("the flood never arrived, so the probe proved nothing")
    if term.dropped:
        raise SystemExit(
            "trimmed " + str(term.dropped) + " bytes past a reader that was mid-reconnect"
        )
    print("ok")
finally:
    term.close()
'

probe "a parked reader stops holding the buffer once its grace is up" '
import time
from pullman import terminals
terminals.BACKLOG_BYTES = 4096
terminals.READER_GRACE_SECONDS = 0.0

child = (
    "import sys, time;"
    "time.sleep(1);"
    "sys.stdout.write(chr(120) * 200000);"
    "sys.stdout.flush();"
    "time.sleep(30)"
)
term = terminals.Terminal("probe", ["python3", "-c", "import time\n" + child])
try:
    rid = term.register_reader()
    term.drop_reader(rid)

    deadline = time.time() + 20
    while term.dropped == 0 and time.time() < deadline:
        time.sleep(0.05)
    if term.dropped == 0:
        raise SystemExit("a reader that never came back held the buffer open regardless")
    print("ok")
finally:
    term.close()
'

probe "a resuming reader is registered where it left off, not at the front" '
from pullman import terminals

child = "import time; time.sleep(30)"
term = terminals.Terminal("probe", ["python3", "-c", child])
try:
    term.dropped = 100
    rid = term.register_reader(400)
    if term.readers[rid] != 400:
        raise SystemExit("resumed at " + str(term.readers[rid]) + ", wanted 400")

    # A cursor older than what survives never drags the floor below the buffer held.
    stale = term.register_reader(7)
    if term.readers[stale] != 100:
        raise SystemExit("a stale cursor registered at " + str(term.readers[stale]))
    print("ok")
finally:
    term.close()
'

section "a filtered mouse request is still remembered"

# A filtered mouse request is still recorded, so the wheel reaches a program that asked.
probe "the request is recorded on the way out, and its reset taken back" '
from pullman import terminals
t = terminals.Terminal.__new__(terminals.Terminal)
t.mouse_tail = b""; t.mouse_tail_at = 0.0; t.wants_mouse = False
kept = t._strip_mouse_reporting(b"\x1b[?1049;1000;1002;1006h after")
if not t.wants_mouse:
    raise SystemExit("the mouse request was filtered without being remembered")
if kept != b"\x1b[?1049h after":
    raise SystemExit("the filter stopped keeping the modes that are not the mouse: " + repr(kept))
t._strip_mouse_reporting(b"\x1b[?1000l\x1b[?1006l")
if t.wants_mouse:
    raise SystemExit("turning reporting off left the board still thinking it was on")
plain = terminals.Terminal.__new__(terminals.Terminal)
plain.mouse_tail = b""; plain.mouse_tail_at = 0.0; plain.wants_mouse = False
plain._strip_mouse_reporting(b"\x1b[?2004h\x1b[?25l ordinary output")
if plain.wants_mouse:
    raise SystemExit("a session that never asked was read as having asked")
print("ok")'

section "a fresh terminal can say whether the far side is fullscreen"

# History decides record-or-nothing right after opening, so it waits for the
# attach's first bytes to see the alternate screen.
probe "the alternate screen is seen through the wait" '
from pullman import terminals
terms = terminals.Terminals()
t = terms.open("probe-alt-fs", ["/bin/sh", "-c", "printf \"\\033[?1049h\"; sleep 2"])
print("ok" if t.on_alternate_screen(wait=1.0) else "mode never seen")'

probe "plain output settles it as classic without waiting out the clock" '
import time
from pullman import terminals
terms = terminals.Terminals()
t = terms.open("probe-alt-classic", ["/bin/sh", "-c",
    "head -c 4000 /dev/zero | tr \"\\0\" x; sleep 2"])
start = time.monotonic()
if t.on_alternate_screen(wait=5.0):
    raise SystemExit("read a plain painter as fullscreen")
print("ok" if time.monotonic() - start < 4.0 else "waited the whole clock")'

probe "a silent session times out to classic" '
from pullman import terminals
terms = terminals.Terminals()
t = terms.open("probe-alt-silent", ["/bin/sh", "-c", "sleep 3"])
print("ok" if not t.on_alternate_screen(wait=0.2) else "silence read as fullscreen")'

section "a closed terminal leaves no zombie behind"

# Closing reaps the program's exit status once it has exited, leaving no zombie.
REAP_PROBE_HELPERS='
import os, subprocess, time
from pullman import terminals

def uncollected(terms):
    """The terminals whose program is still in the process table as our child."""
    out = subprocess.run(["ps", "-Ao", "pid=,ppid=,stat="], capture_output=True, text=True).stdout
    pids = {str(t.pid) for t in terms}
    return [row for row in out.splitlines() if row.split()[0] in pids and row.split()[1] == str(os.getpid())]

def collected(terms, within):
    deadline = time.time() + within
    while uncollected(terms):
        if time.time() >= deadline:
            return False
        time.sleep(0.05)
    return True
'

probe "closing running terminals collects every program" "$REAP_PROBE_HELPERS"'
terms = [terminals.Terminal("probe-reap", ["sleep", "60"]) for _ in range(5)]
time.sleep(0.3)
for t in terms:
    t.close()
print("ok" if collected(terms, 3.0) else f"left {uncollected(terms)}")'

probe "closing a terminal whose program already ended collects it" "$REAP_PROBE_HELPERS"'
term = terminals.Terminal("probe-reap-done", ["true"])
deadline = time.time() + 3
while term.alive and time.time() < deadline:
    time.sleep(0.05)
if term.alive:
    raise SystemExit("an ended program still read as alive")
term.close()
print("ok" if collected([term], 1.0) else f"left {uncollected([term])}")'

probe "a program that ignores the hangup is killed and collected" "$REAP_PROBE_HELPERS"'
terminals.REAP_GRACE = 0.5
term = terminals.Terminal("probe-reap-stubborn", ["/bin/sh", "-c", "trap \"\" HUP TERM; exec sleep 60"])
time.sleep(0.3)
term.close()
print("ok" if collected([term], 3.0) else f"left {uncollected([term])}")'

section "a terminal opens while another thread holds a lock"

# A forked child must start while another thread holds the warnings lock. The
# holder lets go after a second, since Python's fork warning waits on it too.
probe "the program starts while another thread holds the warnings lock" '
import threading, time, warnings
from pullman import terminals
held = threading.Event()
def hold():
    warnings._acquire_lock()
    held.set()
    time.sleep(1)
    warnings._release_lock()
# Python before 3.14 has no warnings lock, so there the program just has to start.
if hasattr(warnings, "_acquire_lock"):
    threading.Thread(target=hold, daemon=True).start()
    held.wait(5)
term = terminals.Terminal("probe-locked", ["sh", "-c", "printf started; sleep 5"])
deadline = time.time() + 5
while b"started" not in term.buffer and time.time() < deadline:
    time.sleep(0.05)
started = b"started" in term.buffer
term.close()
print("ok" if started else "the program never started")'

finish
