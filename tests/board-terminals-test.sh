#!/usr/bin/env bash
# Tests for the ops board's pseudo-terminals (scripts/board/terminals.py).
#
# The hazard this covers is a backlog that is a window rather than a transcript.
# A program announces the modes it wants once, at the top of the stream — Claude
# sends the alternate screen and mouse reporting in its first kilobyte — and the
# backlog trims its front once it overflows. A browser attaching after that trim
# would be handed a screenful of output and no word about the modes it belongs
# to, which reads as a terminal that renders fine and cannot scroll.
#
# The bound itself is set by each probe rather than written up to. The real
# backlog is megabytes, because on a fresh attach it is the whole of the
# reader's scrollback — a probe that flooded past that would be testing the
# machine's patience, not the trimming.
#
# Everything runs against the real module and real pseudo-terminals, with a
# Python child standing in for the program. No zmx, no network. Run standalone:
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

# A mode the program turned back off must be replayed off. Replaying the set
# alone would leave a reader reporting mouse events at a program that stopped
# asking for them, which is a screenful of escape gibberish typed into it.
probe "a mode set and then reset is replayed as reset" '
import time, terminals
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

# One escape can carry several modes, which is how programs often send them.
# Each is its own switch, so a reader has to be told about all of them.
probe "every mode in a multi-parameter escape is carried" '
import time, terminals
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

# The escapes arrive as bytes off a pty, not as messages, so one can land either
# side of a read boundary. A scan that only ever saw whole chunks would miss it
# and the reader would be told nothing about that mode.
probe "an escape split across two reads is still seen" '
import time, terminals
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

# The loss this guards against, measured on real sessions: Claude streams a
# message by repainting it, so a stalled browser fell behind hundreds of
# kilobytes in seconds, the backlog crossed its bound, and the trim cut off
# exactly the bytes the reader had not consumed — a contiguous hole in the
# middle of the transcript, top of a message gone, tail rendering perfectly.
probe "a lagging registered reader still receives every byte" '
import time, terminals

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
import time, terminals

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

# A reader that never consumes must not hold the buffer open without limit: a
# wedged renderer would otherwise grow it as fast as the session prints. Past
# the cap the trim proceeds over the reader, which is the one case the stream
# then reports as a labelled gap.
probe "a reader that never consumes is overridden at the runaway cap" '
import time, terminals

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

# The race this closes, and why it cost whole passages of transcript: the size
# used to be applied from the parent after `pty.fork`, which returns in both
# processes at once — so the child could reach `execvp` and the program could
# read its window size first. A fresh pty is 80x24, so the program hydrated its
# whole transcript into a 24-row terminal and everything that scrolled past
# during that hydration was gone from the reader's scrollback before the real
# size landed: a contiguous hole mid-transcript, text intact either side,
# different every run.
#
# Read from the program's own first instruction, which is the only place the
# answer matters. Repeated, because a race that is merely usually-won looks
# exactly like a fixed one in a single pass.
probe "the very first thing a child reads is the size it was created at" '
import time, terminals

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

# And the recorded size matches what the child applied, so the first resize the
# browser announces at that same size is deduped rather than costing a redraw.
probe "the terminal records the size its child set, clamped the same way" '
import terminals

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

# What the page relies on to keep a terminal across a re-attach. A stream that
# names no position is served the whole backlog from its oldest byte, which is
# right for a terminal being built from nothing and ruinous for one being kept:
# it would either double what is on screen or, once the backlog has rolled,
# replace a long transcript with a short one. Naming the position it reached has
# to hand back nothing at all.
probe "a cursor at the live edge is served nothing, while no cursor is served everything" '
import terminals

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

# The page hands its position back in a query rather than a header, so the same
# validation has to hold for the string it sends: honoured for this pty, refused
# for any other, since an offset means nothing in a buffer it was not measured
# in. Refused means a repaint, which is right — the pty is new.
probe "a position from another pty is refused rather than trusted" '
import terminals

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

# The fault this closes, and it is the one that kept coming back. A board
# terminal is a pty attached to the session, so it can only ever replay what the
# *session* still holds. Once that scrollback has rolled — or the pty was
# reclaimed while the session sat idle and re-attached later — the earlier
# transcript is gone before the board is ever asked for it. Measured on a real
# report: 209 KB delivered over six hours, 22 KB left in the session, and the
# terminal showed exactly that 22 KB. Nothing was lost in transit; there was
# nothing left to replay.
#
# So the board keeps its own copy, and the two must meet exactly once: the
# record ends where the live replay begins, or the reader sees the seam twice.
probe "a replaced pty keeps the history its successor cannot replay" '
import pathlib, tempfile, time, cache, terminals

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

# The half the pty boundary does not cover, and the one that was still losing
# history. `transcript_base` is where *this pty* opened, but the stream replays
# `buffer`, which is trimmed to BACKLOG_BYTES as the session runs. A pty that
# outlives its own backlog drops bytes off the front that were printed after
# `transcript_base` — so they sit past the end of what history would hand over
# and off the front of what the stream still holds, served by nothing, while the
# transcript file has held them the whole time.
#
# Measured on a live work session before this: a 2.59 MB transcript against a
# 2 MB backlog, so roughly 590 KB of the middle was unreachable. No pty is
# replaced in this probe, deliberately — one long-lived session is the case.
probe "a pty that outlives its own backlog still serves what it dropped" '
import pathlib, tempfile, time, cache, terminals

tmp = pathlib.Path(tempfile.mkdtemp())
cache.cache_dir = lambda name: tmp
# Small enough that a short burst overruns it; the trim is proportional, not
# absolute, so this is the same code path a 2 MB backlog takes.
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
    # And the seam still meets exactly once, which is what the boundary is for.
    if b"LINE-3999" in hist:
        raise SystemExit("history ran into the live replay and would draw it twice")
    if b"LINE-3999" not in live:
        raise SystemExit("the newest line reached neither half")
    print("ok")
finally:
    term.close()
'

# The one that actually lost the history, and the reason every earlier fix
# changed nothing: they were all about *which bytes to send*, and the bytes were
# always arriving. `ESC[<n>J` erases the display, Claude's full-screen UI emits
# it on every repaint, and writing a raw transcript into the terminal replays
# each of those clears — wiping everything written above it.
#
# Measured on the live converge session in the report: 311 KB served, 1697 lines
# in it, 10 erase-display sequences, the last at byte 175573, and 427 lines left
# on screen. Three quarters destroyed by the replay, with the server, the
# endpoint and the page all individually correct.
probe "a replayed transcript cannot erase itself on the way in" '
import terminals

# Every spelling of erase-display, since a stripper that misses one still loses
# everything above it.
for spelling in (b"\x1b[J", b"\x1b[0J", b"\x1b[1J", b"\x1b[2J", b"\x1b[3J"):
    raw = b"OLD-LINE\r\n" + spelling + b"NEW-LINE\r\n"
    out = terminals.Terminal._replayable(raw)
    if b"OLD-LINE" not in out:
        raise SystemExit("the replay dropped the history it was meant to carry")
    if spelling in out:
        raise SystemExit("erase-display %r survived, so the replay still wipes itself" % spelling)
    if b"NEW-LINE" not in out:
        raise SystemExit("the replay lost what followed the clear")

# Cursor motion and colour are deliberately left alone: stripping them recovers
# no extra line and turns the UI in-place counter updates into stray fragments.
keep = b"\x1b[31mRED\x1b[0m\r\n\x1b[2A\x1b[Hmoved\r\n"
if terminals.Terminal._replayable(keep) != keep:
    raise SystemExit("something other than erase-display was stripped")

# A `J` that is not an erase-display must not be touched, or the stripper is
# eating ordinary text and colour.
plain = b"a J in prose, and \x1b[38;5;9mcolour\x1b[0m\r\n"
if terminals.Terminal._replayable(plain) != plain:
    raise SystemExit("a bare J or an SGR sequence was mangled")
print("ok")
'

# The other half, and the one that runs last, so it was undoing the first. A
# stream's opening chunk is everything already buffered — replayed history — and
# attaching to a session makes it repaint, so that chunk opens with
# `ESC[2J ESC[H` and carries more clears inside. Written into the terminal those
# re-execute and wipe the history above them.
#
# Measured on the live work session in the report: a 95317-byte replay holding
# two erase-display sequences left 17 lines on screen out of 700, and the reader
# saw the first and last section of one message with everything between gone.
probe "the live edge skips the backlog entirely, and a live read still resumes from it" '
import pathlib, tempfile, time, cache, terminals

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
    # A reader starting at the edge is handed none of what came before it. That
    # is the point: those bytes are screen paints, and replaying them re-runs
    # every clear and cursor move in them — which either erases the rendered
    # scrollback written above or lands on top of it.
    chunk, cursor = term.read_from(edge)
    if b"BACKLOG" in chunk:
        raise SystemExit("the backlog was replayed over the history after all")
    if cursor != edge:
        raise SystemExit("a reader at the edge was moved: %d != %d" % (cursor, edge))

    # And it is a real position, not a sentinel: reading from the front still
    # hands over everything, so the fallback path is unaffected.
    whole, _ = term.read_from(None)
    if b"BACKLOG" not in whole:
        raise SystemExit("reading from the front stopped returning the backlog")
    if edge <= 0:
        raise SystemExit("the edge must be a real offset")

    # A reader starting at the frame edge gets exactly the last screen paint —
    # which is what stops an idle session rendering as a transcript over blank
    # space, since nothing else paints the input box until the program speaks.
    with term.lock:
        term.buffer.extend(b"OLD-FRAME\x1b[2JCURRENT-FRAME")
    frame, _ = term.read_from(term.frame_edge())
    if not frame.startswith(b"\x1b[2J"):
        raise SystemExit("the frame edge does not land on the last paint boundary")
    if b"CURRENT-FRAME" not in frame or b"OLD-FRAME" in frame:
        raise SystemExit("the frame edge replays the wrong frame: %r" % frame[:40])
    # With no paint in the buffer it degrades to the live edge, never to a
    # replay of raw history.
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

# It keeps everything a session prints, secrets included, so collecting it is a
# choice the operator makes, never a default.
probe "with no switch set nothing is traced, and the switch turns it on" '
import os, pathlib, subprocess, sys, tempfile
env = {k: v for k, v in os.environ.items() if k != "PATCHLY_BOARD_TRACE"}
ask = "import terminals; print(terminals.TRACE_ENABLED)"
got = [subprocess.run([sys.executable, "-c", ask], env=dict(env, **extra), text=True,
                      capture_output=True).stdout.strip()
       for extra in ({}, {"PATCHLY_BOARD_TRACE": "0"}, {"PATCHLY_BOARD_TRACE": "1"})]
if got != ["False", "False", "True"]:
    raise SystemExit("unset, 0 and 1 gave " + repr(got))

import cache, terminals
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

# The trace is a byte stream with no time in it, and the page stamps its own loss
# reports, so the two could not be read together: answering "did those bytes come
# back afterwards" meant hunting for repeated blocks by hand. The index makes it a
# lookup, and it is only worth having if its offsets point into the file they were
# measured in — so it rolls with the trace rather than outliving it.
probe "each stamp names a real offset in the trace beside it" '
import pathlib, tempfile, cache, terminals

# Pointed at a directory of its own, so a probe never writes into the evidence a
# real board is collecting.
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
import pathlib, tempfile, cache, terminals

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

# What the reader loses by honouring these is text selection: with mouse
# reporting on, a drag is delivered to the program instead of selecting, so the
# terminal stops behaving like a terminal. Off by default, because where a
# multiplexer sits in between the requests are its own and stripping them would
# break its scrolling instead.
probe "a mouse-enable request never reaches a reader that strips them" '
import time, terminals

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
    # The alternate screen is not this filter s business and must survive, or
    # the reader paints a full-screen interface into its scrollback.
    if b"\x1b[?1049h" not in chunk:
        raise SystemExit("the alternate screen was swallowed too: " + repr(chunk))
    if b"hello" not in chunk:
        raise SystemExit("the output itself was lost: " + repr(chunk))
    print("ok")
finally:
    term.close()
'

# The intermittent half of the bug. A request cut in half by a read boundary
# used to be two harmless-looking fragments, neither matching, so it passed
# straight through — which is why selection worked until suddenly it did not.
probe "a mouse-enable request split across two reads is still filtered" '
import time, terminals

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

# Held bytes are a guess that more is coming. When the program goes quiet
# instead, the guess normally expires, so the tail of the stream is not
# swallowed for as long as the session stays silent — which is most of the time.
#
# What is never held back is *output*. A fragment only ever begins at an ESC and
# runs through `[`, `?`, digits and semicolons, so the visible text ahead of it
# has already been passed on and the reader is waiting on nothing it could see.
probe "output is passed on immediately, with only the unfinished escape held" '
import time, terminals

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

# And the fragment that cannot become a private-mode request is still released
# on the same timer, because holding it buys nothing: an SGR colour reassembled
# a second late is a colour, not a terminal the reader has lost the wheel in.
probe "a fragment that cannot become a mode request is still released" '
import time, terminals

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

# The regression. The two halves of a split request are each filtered on their
# own and neither matches, so releasing the first one lets the escape reassemble
# in the reader with its mouse parameter intact — mouse reporting switched on in
# a terminal the board deliberately keeps it off in, costing the wheel and text
# selection both. It needs an idle gap longer than the grace between the halves,
# which is why the filter looked correct under every back-to-back test.
probe "a mouse request split by a read boundary AND an idle gap is filtered" '
import time, terminals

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

# And a terminal that has not asked for the filter is untouched, so the
# multiplexer path keeps the scrolling this would otherwise break.
probe "a terminal that does not strip passes mouse reporting straight through" '
import time, terminals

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

# The hole this closes, and the reason it was so hard to see. `touched` moves on
# input and on a stream connecting, never on output — so a session being watched
# rather than typed into looked idle the entire time it was busiest. The sweep
# then closed the pty under its live reader; the browser reconnected, a fresh
# attach replayed nothing, and everything printed in between was gone from that
# transcript for good, with the scrollback intact either side of it.
probe "a registered reader keeps its terminal, however long since anything was typed" '
import time, terminals

pool = terminals.Terminals()
term = pool.open("probe", ["python3", "-c", "import time; time.sleep(30)"])
try:
    term.register_reader()
    # Older than any sweep would tolerate, which before this was the whole test:
    # nothing about being read entered into it.
    term.touched = time.time() - 10_000
    gone = pool.sweep(timeout=90)
    if gone:
        raise SystemExit("swept " + repr(gone) + " out from under its reader")
    if not term.alive:
        raise SystemExit("the terminal was closed under its reader")
    print("ok")
finally:
    pool.close_all()
'

probe "a terminal nobody is reading is still swept" '
import time, terminals

pool = terminals.Terminals()
term = pool.open("probe", ["python3", "-c", "import time; time.sleep(30)"])
try:
    term.touched = time.time() - 10_000
    gone = pool.sweep(timeout=90)
    if gone != ["probe"]:
        raise SystemExit("an abandoned terminal was kept: " + repr(gone))
    print("ok")
finally:
    pool.close_all()
'

probe "a reader mid-reconnect still holds its terminal" '
import time, terminals

pool = terminals.Terminals()
term = pool.open("probe", ["python3", "-c", "import time; time.sleep(30)"])
try:
    rid = term.register_reader()
    # The stream has ended and the browser has not come back yet. Sweeping here
    # is the same loss as sweeping mid-read, arriving through the one window a
    # live-readers-only check would leave open.
    term.drop_reader(rid)
    term.touched = time.time() - 10_000
    gone = pool.sweep(timeout=90)
    if gone:
        raise SystemExit("swept " + repr(gone) + " while its reader was reconnecting")
    print("ok")
finally:
    pool.close_all()
'

probe "being read counts as activity" '
import time, terminals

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

# A cursor is a byte offset into one terminal's buffer and means nothing in
# another's. A browser reconnecting across a new pty — a board restart, a
# terminal re-created for any reason — hands back an offset from the old one,
# far past the end of the new buffer, which reads as "already up to date": the
# reader resumes at the live edge and everything the new terminal held is
# skipped. On screen that is a hole, with its own earlier scrollback above it
# and new output arriving below.
probe "two terminals do not share a cursor space" '
import terminals

a = terminals.Terminal("a", ["python3", "-c", "import time; time.sleep(5)"])
b = terminals.Terminal("b", ["python3", "-c", "import time; time.sleep(5)"])
try:
    if a.epoch == b.epoch:
        raise SystemExit("both terminals claim the same cursor space")
    print("ok")
finally:
    a.close()
    b.close()
'

probe "a cursor from an older pty is refused, and its own is kept" '
import time, terminals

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

    # And what refusing it buys: the reader is repainted from what the terminal
    # holds, rather than fast-forwarded past all of it. Taking the stale offset
    # at face value is what returned nothing at all.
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

# The hole this closes. A reader is registered per HTTP stream, so a browser
# re-establishing its event source has none for a moment — and the trim's floor
# applied only while a reader was registered, so that window ran over whatever
# was in flight. The reader came back, was fast-forwarded to what survived, and
# painted a contiguous hole into the middle of the transcript with nothing at
# all to say so.
probe "the floor survives the window between one stream and the next" '
import time, terminals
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
    # Registered and then dropped before the flood, which is exactly the shape of
    # a reconnect: the old stream has ended and the new one has not arrived.
    rid = term.register_reader()
    term.drop_reader(rid)

    # Measured on everything ever received, never on what the buffer still
    # holds: under the old trim the buffer stays pinned at the bound however
    # much arrives, so waiting on its length times out and reports that instead
    # of the loss actually under test.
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
import time, terminals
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
import terminals

child = "import time; time.sleep(30)"
term = terminals.Terminal("probe", ["python3", "-c", child])
try:
    term.dropped = 100
    rid = term.register_reader(400)
    if term.readers[rid] != 400:
        raise SystemExit("resumed at " + str(term.readers[rid]) + ", wanted 400")

    # A cursor older than what survives cannot be honoured, and must not drag the
    # floor back below the buffer the terminal actually holds.
    stale = term.register_reader(7)
    if term.readers[stale] != 100:
        raise SystemExit("a stale cursor registered at " + str(term.readers[stale]))
    print("ok")
finally:
    term.close()
'

section "a filtered mouse request is still remembered"

# The board takes the request out so click and drag keep selecting text in the
# browser, and that used to throw the fact away with it — leaving the wheel
# nothing to ask for but a page key, which scrolls half a screen at a time. The
# request is recorded as it is filtered, so the wheel can be delivered as the
# wheel to a program that is still listening for one.
probe "the request is recorded on the way out, and its reset taken back" '
import terminals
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

# The history request decides record-or-nothing on a terminal it just opened,
# before the reader thread has seen a byte. Waiting for the attach's first
# bytes is what lets the first view of a fullscreen session skip the record —
# read immediately, every first view said classic and served a record the
# session's own redraw then duplicated.
probe "the alternate screen is seen through the wait" '
import terminals
terms = terminals.Terminals()
t = terms.open("probe-alt-fs", ["/bin/sh", "-c", "printf \"\\033[?1049h\"; sleep 2"])
print("ok" if t.on_alternate_screen(wait=1.0) else "mode never seen")'

probe "plain output settles it as classic without waiting out the clock" '
import terminals, time
terms = terminals.Terminals()
t = terms.open("probe-alt-classic", ["/bin/sh", "-c",
    "head -c 4000 /dev/zero | tr \"\\0\" x; sleep 2"])
start = time.monotonic()
if t.on_alternate_screen(wait=5.0):
    raise SystemExit("read a plain painter as fullscreen")
print("ok" if time.monotonic() - start < 4.0 else "waited the whole clock")'

probe "a silent session times out to classic" '
import terminals
terms = terminals.Terminals()
t = terms.open("probe-alt-silent", ["/bin/sh", "-c", "sleep 3"])
print("ok" if not t.on_alternate_screen(wait=0.2) else "silence read as fullscreen")'

section "a closed terminal leaves no zombie behind"

# The leak this closes: `close` collected the program's exit status the instant
# after signalling it, before it had exited, and nothing asked again. Every idle
# sweep left one zombie on the board server, which grew past fifteen hundred.
REAP_PROBE_HELPERS='
import os, subprocess, time, terminals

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

# The board forks each pty from a server whose other threads hold locks at any
# moment. A child that ran code needing the warnings lock, as `os.execvp` does,
# waited for good and left the session's pane empty. The holder lets go after a
# second, because Python's own fork warning waits on the same lock in the parent.
probe "the program starts while another thread holds the warnings lock" '
import threading, time, warnings, terminals
held = threading.Event()
def hold():
    warnings._acquire_lock()
    held.set()
    time.sleep(1)
    warnings._release_lock()
threading.Thread(target=hold, daemon=True).start()
held.wait()
term = terminals.Terminal("probe-locked", ["sh", "-c", "printf started; sleep 5"])
deadline = time.time() + 5
while b"started" not in term.buffer and time.time() < deadline:
    time.sleep(0.05)
started = b"started" in term.buffer
term.close()
print("ok" if started else "the program never started")'

echo
if [ "$FAILURES" -eq 0 ]; then
    echo "board-terminals-test: all checks passed"
    exit 0
fi
echo "board-terminals-test: $FAILURES check(s) failed" >&2
exit 1
