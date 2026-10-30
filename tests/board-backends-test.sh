#!/usr/bin/env bash
# Tests for the ops board's session backends (scripts/board/backends.py).
#
# The hazard this covers is a backend that answers a request without doing it.
# `PoolPolicy.ensure` asks a backend to put the command back when the session's
# process has exited, and reads no result — so a `relaunch` that reports success
# and changes nothing leaves the board certain a session is running while the
# reader is looking at the "this session was reclaimed" card.
#
# The pool half runs against a recording stand-in, so it needs nothing installed.
# The zmx half needs zmx and says so rather than passing quietly without it.
# Run standalone:
#
#   bash scripts/tests/board-backends-test.sh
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

section "the pool asks for a relaunch where it must, and hands over the directory"

# A backend cannot recreate a session without knowing where to start it, and
# `relaunch` used not to be told. That was invisible while every backend could
# restart a session in place, and became the whole fix the moment one could not.
probe "an exited session is relaunched, with the directory it belongs in" '
from pathlib import Path
import backends

class Recorder(backends.PoolPolicy):
    kind = "recorder"
    def __init__(self):
        self.calls = []
        self.is_there = True
        self.is_exited = True
    def live(self):
        return []
    def exists(self, name):
        return self.is_there
    def exited(self, name):
        return self.is_exited
    def create(self, name, cwd, command, now=None):
        self.calls.append(("create", name, str(cwd), command))
    def relaunch(self, name, cwd, command):
        self.calls.append(("relaunch", name, str(cwd), command))
    def touch(self, name, now=None):
        pass

r = Recorder()
name, started = r.ensure(41, Path("/tmp/wt"), "claude --resume x")
if not started:
    raise SystemExit("a relaunched session was not reported as started")
if r.calls != [("relaunch", "patchly-pr-41", "/tmp/wt", "claude --resume x")]:
    raise SystemExit("wrong call: " + repr(r.calls))
print("ok")
'

# The other two branches, so the fix cannot have widened what gets relaunched.
# A session sitting on a live process must be left strictly alone: relaunching
# that one would kill work in progress on a backend that recreates.
probe "a session whose process is alive is left alone" '
from pathlib import Path
import backends

class Recorder(backends.PoolPolicy):
    kind = "recorder"
    def __init__(self):
        self.calls = []
    def live(self):
        return []
    def exists(self, name):
        return True
    def exited(self, name):
        return False
    def create(self, name, cwd, command, now=None):
        self.calls.append("create")
    def relaunch(self, name, cwd, command):
        self.calls.append("relaunch")
    def touch(self, name, now=None):
        pass

r = Recorder()
name, started = r.ensure(41, Path("/tmp/wt"), "claude")
if started or r.calls:
    raise SystemExit("a live session was disturbed: " + repr((started, r.calls)))
print("ok")
'

probe "a session that is not there is created rather than relaunched" '
from pathlib import Path
import backends

class Recorder(backends.PoolPolicy):
    kind = "recorder"
    def __init__(self):
        self.calls = []
    def live(self):
        return []
    def exists(self, name):
        return False
    def exited(self, name):
        raise SystemExit("exited was asked about a session that does not exist")
    def create(self, name, cwd, command, now=None):
        self.calls.append(("create", name, str(cwd), command))
    def relaunch(self, name, cwd, command):
        self.calls.append("relaunch")
    def touch(self, name, now=None):
        pass

r = Recorder()
name, started = r.ensure("a26aeb60a56e", Path("/tmp/wt"), "claude", kind="work")
if not started:
    raise SystemExit("a fresh session was not reported as started")
if r.calls != [("create", "patchly-work-a26aeb60a56e", "/tmp/wt", "claude")]:
    raise SystemExit("wrong call: " + repr(r.calls))
print("ok")
'

section "a terminal's scrollback comes from the session, not from replayed bytes"

# The root cause of every "the history is cut off" report. A session *is* a
# terminal emulator: it has already turned the program's bytes into rendered
# lines, collapsing each repaint and applying each in-place update, which is why
# attaching to one in iTerm shows the whole history correctly.
#
# The board was replaying its own recording of the raw pty bytes instead, which
# is not a transcript but a stream of screen paints — writing it into a terminal
# re-executes every clear in it. Measured on one live session: the raw replay
# carried 1697 lines and 10 erase-display sequences; the session's own history
# gave 258 rendered lines and none.
#
# The seam is what this has to get right. The session's history includes the
# live screen and attaching replays that screen, so the tail is dropped — and
# dropped by comparison rather than by an offset, since both sides are rendered
# text. Verified exact against ten live sessions.
probe "the live screen is dropped from the history exactly once" '
import backends

class Fake(backends.PoolPolicy):
    kind = "fake"
    def __init__(self, history, screen):
        self._h, self._s = history, screen
    def text(self, name):
        return self._h
    def screen(self, name):
        return self._s

hist = "one\ntwo\nthree\nSCREEN-A\nSCREEN-B\n"
if Fake(hist, "SCREEN-A\nSCREEN-B\n").history_above_screen("x") != "one\ntwo\nthree":
    raise SystemExit("the repainted screen was not dropped from the history")

# The bug this shipped with: matching the non-blank rows while cutting the raw
# ones is off by however many blank rows the screen carries, which sent most of
# the repainted screen twice.
padded = "one\ntwo\n\nSCREEN-A\n\nSCREEN-B\n"
got = Fake(padded, "\n\nSCREEN-A\n\nSCREEN-B\n\n").history_above_screen("x")
if [l for l in got.split("\n") if l.strip()] != ["one", "two"]:
    raise SystemExit("blank rows shifted the cut: " + repr(got))

# A seam that cannot be found sends the history whole. A repeated screen is far
# better than a missing one, so this must never fall through to empty.
if Fake(hist, "SOMETHING ELSE\n").history_above_screen("x") != hist:
    raise SystemExit("an unmatched seam must send the history rather than nothing")
if Fake(hist, "").history_above_screen("x") != hist:
    raise SystemExit("no screen means nothing to drop, not nothing to send")
if Fake("", "SCREEN-A\n").history_above_screen("x") != "":
    raise SystemExit("no history is empty, and the caller falls back from there")
# `\r\n` is what a pty really emits, and it must not defeat the comparison.
if Fake("one\r\ntwo\r\nSCREEN-A\r\n", "SCREEN-A\r\n").history_above_screen("x") != "one\ntwo":
    raise SystemExit("carriage returns defeated the seam")
print("ok")
'

section "a window is raised only when the caller asked for one"

# The window is opened by a wrapper that asks *tmux* whether the session
# exists, so on a backend that is not tmux it can only ever fail. The page has
# always named `attach` on every call, so a default of true answered for
# nothing but callers who forgot the field — and what it gave them was an iTerm
# window over their screen announcing that the session it had just created did
# not exist.
probe "attach defaults to off, so a caller that says nothing gets no window" '
import inspect
import server

src = inspect.getsource(server.BoardHandler._session)
if "payload.get(\"attach\", True)" in src:
    raise SystemExit("attach is opt-out again, so any caller that forgets it raises a doomed window")
if "payload.get(\"attach\", False)" not in src:
    raise SystemExit("the attach decision is no longer a defaulted read, so this guard cannot see it")
print("ok")'

section "opening a session never kills it"

# The final ruling on the relaunch saga, from the operator directly: sessions
# stay active, always. The relaunch-on-open experiment killed an idle pane on
# every open so Claude could reprint the conversation — correct history, and it
# read as the board evicting sessions at random while also destroying any
# background process the pane held. Gone entirely: opening attaches, and the
# only pane the board ever launches is one whose Claude had already exited,
# which `ensure` brings back on its resume command.
probe "no open or mount path can reach a kill, and the machinery is gone" '
import inspect
import actions, server

for name in ("_resume_in_place", "resume_work_for_mount", "resumable_in_place", "PANE_COMPLETE"):
    if hasattr(actions, name):
        raise SystemExit(name + " is back — opening a session must never kill it")

src = inspect.getsource(actions.session_action) + inspect.getsource(actions._todo_start)
if ".kill(" in src:
    raise SystemExit("an open path calls kill(), so opening can cost a session its process")
hist = inspect.getsource(server.BoardHandler._term_history)
if "resume_work" in hist or ".kill(" in hist:
    raise SystemExit("the history endpoint can still relaunch a session")

# The fresh marker survives for the one launch the board still does: bringing
# back a pane whose Claude had exited. Said once, so a later reload of the same
# view gets the transcript rather than nothing for ever.
actions.mark_fresh("patchly-pr-7")
if not actions.consume_fresh("patchly-pr-7"):
    raise SystemExit("a fresh launch was not reported")
if actions.consume_fresh("patchly-pr-7"):
    raise SystemExit("fresh was reported twice for one launch")

# Every Claude the board launches scrubs the child-session marker and forces
# transcript persistence. The sessions run under the zmx daemon and inherit its
# environment, and a daemon started from an agent shell carries
# CLAUDE_CODE_CHILD_SESSION — under which Claude silently stops saving
# transcripts, so the conversation can never be resumed and the next open finds
# nothing: to the reader, the session was simply lost.
import pathlib, tempfile, workflow
workflow.WORKFLOW_DIR = pathlib.Path(tempfile.mkdtemp())
for fresh in (True, False):
    cmd, _ = actions._claude_command("7", "main", pathlib.Path("/tmp"), fresh)
    # Counted per launch, since a fresh command carries two: the one that
    # starts the conversation and the one that resumes it when run again.
    launches = cmd.count("claude --permission-mode")
    if not launches or cmd.count(actions.CLAUDE_ENV_GUARD + " claude --permission-mode") != launches:
        raise SystemExit("a board-launched Claude is missing the env scrub: " + cmd[:80])
if "-u CLAUDE_CODE_CHILD_SESSION" not in actions.CLAUDE_ENV_GUARD:
    raise SystemExit("the guard no longer strips the child marker")
if "CLAUDE_CODE_FORCE_SESSION_PERSISTENCE=1" not in actions.CLAUDE_ENV_GUARD:
    raise SystemExit("the guard no longer forces transcript persistence")

# The renderer, pinned per launch so it binds these sessions and not the
# operator terminal. The classic renderer repaints its tail in place and so
# leaves a scrollback holding only what scrolled off the top, which is what the
# board has to rebuild the conversation from; the fullscreen one draws on the
# alternate screen and keeps its own history. The disable switch is exported
# from the operator shell profile, inherited all the way down through the zmx
# daemon, and beats every other switch wherever it survives — so dropping it is
# half the fix and not optional.
if "CLAUDE_CODE_NO_FLICKER=1" not in actions.CLAUDE_ENV_GUARD:
    raise SystemExit("the guard no longer asks for the fullscreen renderer")
if "-u CLAUDE_CODE_DISABLE_ALTERNATE_SCREEN" not in actions.CLAUDE_ENV_GUARD:
    raise SystemExit("the inherited alt-screen disable is back, and it beats the request")
# Incremental frames are an update against a model of what the terminal already
# shows, and the terminal on the far end of the board is not the one the
# renderer is modelling: the bytes cross a pty, a backlog that can trim, a
# resume offset and a mode filter. A frame missed there is never corrected, and
# the leftovers stay on screen — the floating "Jump to bottom" button drawn
# nine times down a conversation whose own session holds exactly one.
if "CLAUDE_CODE_ALT_SCREEN_FULL_REPAINT=1" not in actions.CLAUDE_ENV_GUARD:
    raise SystemExit("frames are incremental again, so a dropped one leaves fragments on screen")
print("ok")
'

section "the first view of a session reads like every later one"

# The padding and the resume cursor are the two things that stop the attach's
# own repaint erasing the transcript underneath it, and both were measured
# against a terminal the history endpoint only ever *looked up*. On a first view
# there was none to find — the stream that creates it runs second — so the one
# view that most needed them was the only one served without them: the reader
# got their conversation and watched the tail of it vanish a frame later. Both
# paths now open through the same helper, so neither can be the one that skips
# it.
probe "the history and the stream open the same terminal, and opening still kills nothing" '
import inspect
import server

handler = server.BoardHandler
if not hasattr(handler, "_attached_terminal"):
    raise SystemExit("the shared open is gone — the two paths can drift apart again")

opener = inspect.getsource(handler._attached_terminal)
if ".kill(" in opener:
    raise SystemExit("the shared open calls kill(), so opening can cost a session its process")
if "terminals.open(" not in opener:
    raise SystemExit("the shared open no longer opens a terminal")

hist = inspect.getsource(handler._term_history)
if "_attached_terminal" not in hist:
    raise SystemExit("the history endpoint no longer opens the terminal it measures against")
# The terminal the padding and the cursor are measured against must come from
# the shared open, never from a lookup: a lookup returns nothing on a first view,
# which is the view that most needs them. A lookup is still allowed for asking
# about a terminal that may legitimately not exist yet — the alternate-screen
# check below is one — so this pins where `term` itself comes from.
if "term = self._attached_terminal" not in hist:
    raise SystemExit("the terminal the padding is measured against is no longer opened here")
if "term = self.server.terminals.get(" in hist:
    raise SystemExit("the history endpoint is back to a lookup that returns nothing on a first view")

stream = inspect.getsource(handler._term_stream)
if "_attached_terminal" not in stream:
    raise SystemExit("the stream no longer shares the open, so the two can attach differently")

# The padding and the cursor are what the terminal is fetched *for*. Losing
# either quietly reinstates the bug with the open still in place.
if "X-Board-Cursor" not in hist:
    raise SystemExit("the history endpoint no longer hands the stream a start position")

# And it must serve none of that to a session drawing on the alternate screen.
# Such a session keeps its own history and redraws all of it, so the record
# lands in the normal buffer underneath, where the reader finds it by scrolling:
# the conversation once as the board rebuilt it, the divider, then the same
# paragraphs again as the session drew them. This is the one case where the
# whole rebuilt half is the defect rather than the fix for one.
#
# Asked of the terminal it just opened, with a wait for the attach to speak —
# asked of a looked-up one, the first view of every fullscreen session read as
# classic and was served the record its own redraw then duplicated.
if "on_alternate_screen" not in hist:
    raise SystemExit("the history endpoint no longer stands aside for a full-screen session")
if hist.index("_attached_terminal") > hist.index("on_alternate_screen"):
    raise SystemExit("the alternate-screen question is asked before the terminal is opened")

import terminals
if "1049" not in inspect.getsource(terminals.Terminal.on_alternate_screen):
    raise SystemExit("the fullscreen answer no longer reads the alternate-screen mode")
class _Modes(terminals.Terminal):
    def __init__(self):
        self.modes = {}; self.mode_tail = b""
probe_term = _Modes()
probe_term._note_modes(b"\x1b[?1049;1000h")
if probe_term.modes.get(b"1049") != b"h":
    raise SystemExit("the alternate screen is no longer recorded, so the check above cannot fire")
probe_term._note_modes(b"\x1b[?1049l")
if probe_term.modes.get(b"1049") == b"h":
    raise SystemExit("leaving the alternate screen must hand the record back")
if "rows" not in hist:
    raise SystemExit("the history endpoint no longer pads under the transcript")

# One screenful, measured in rows. A terminal stores its size as (rows, cols),
# so reading the second element padded with the column count — four screenfuls
# on a normal window, which is the huge blank gap between the conversation and
# the live session under it.
import re
pad = re.search(r"rows = (.+)", hist)
if not pad or "size[0]" not in pad.group(1):
    raise SystemExit("the padding is not measured in rows: " + (pad.group(1) if pad else "gone"))
print("ok")
'

section "a pinned card's session is never reclaimed, and no count ever kills"

# Pinning is the operator saying they want that card kept, so the two reap
# rules that remain — closed pull request, and an operator-chosen TTL — both
# hold it back. And there is no third rule any more: the count bound killed the
# coldest parked session for every new one created past the cap, which is how a
# busy night destroyed a score of parked work sessions. However many sessions
# exist, a reap with nothing to say kills nothing.
probe "the reap rules spare pinned cards, and a bare reap over any count kills nothing" '
import pathlib, tempfile
import backends, sessions, todos

todos.STATE_DIR = pathlib.Path(tempfile.mkdtemp())
kept = todos.add("the one that matters")
doomed = todos.add("the other one")
todos.set_pinned(kept["id"], True)

class Recorder(backends.PoolPolicy):
    kind = "recorder"
    def __init__(self, live):
        self._live = live
        self.killed = []
    def live(self):
        return self._live
    def kill(self, name):
        self.killed.append(name)

def pool():
    return Recorder([
        sessions.Session(name=sessions.session_name(kept["id"], "work"),
                         pr=kept["id"], kind="work", touched=1.0),
        sessions.Session(name=sessions.session_name(doomed["id"], "work"),
                         pr=doomed["id"], kind="work", touched=1.0),
        sessions.Session(name="patchly-pr-99", pr="99", kind="main", touched=1.0),
    ])

pinned_name = sessions.session_name(kept["id"], "work")

# Sixty sessions, no ttl, no PR list: nothing may die.
r = Recorder([sessions.Session(name=f"patchly-pr-{n}", pr=str(n), kind="main", touched=1.0)
              for n in range(100, 160)])
r.reap()
if r.killed:
    raise SystemExit("a bare reap killed sessions — the count bound is back: " + repr(r.killed[:3]))
if hasattr(r, "prune") or hasattr(r, "_evictable") or hasattr(r, "working"):
    raise SystemExit("the count-bound machinery is back")

# The ttl rule still works, and pinned survives it.
r = pool()
r.reap(ttl=1.0, now=100000.0)
if pinned_name in r.killed:
    raise SystemExit("the ttl reclaimed a pinned session")
if sessions.session_name(doomed["id"], "work") not in r.killed:
    raise SystemExit("an unpinned abandoned session should still go")

# The closed-pull-request rule likewise, and a work session can never match it.
r = pool()
r.reap(open_prs={"99"})
if pinned_name in r.killed:
    raise SystemExit("the closed-PR rule reclaimed a pinned session")
if "patchly-pr-99" in r.killed:
    raise SystemExit("an open pull request lost its session")
print("ok")
'

section "a session outlives its card exactly as long as the card can come back"

# Removing a card deliberately leaves its session running, because restoring one
# keeps its id so the session re-links — an undo over a prompt somebody wrote and
# cannot reconstruct. The trash is bounded, though, so a card eventually falls
# out of it and the undo stops existing while the session runs on. Measured on
# this machine: 36 sessions whose cards were long gone, the oldest at 86 hours,
# holding enough between them to put a 32 GB machine into swap with no build
# running at all.
#
# So the rule is "can this card come back", never "is this card gone" — and
# never a count, which is the thing the operator ruled out.
probe "a card that can no longer be restored gives up its session, and no other does" '
import json, pathlib, tempfile, time
import todos, backends, sessions

state = pathlib.Path(tempfile.mkdtemp())
todos.STATE_DIR = state
(state / "todos.json").write_text(json.dumps([
    {"id": "live1", "prompt": "still on the board"},
    {"id": "pinned1", "prompt": "kept", "pinned": True},
]))
(state / "todos-removed.json").write_text(json.dumps([
    {"id": "trashed1", "prompt": "removed a moment ago", "removed_at": time.time()},
    {"id": "stale1", "prompt": "removed long ago",
     "removed_at": time.time() - todos.TRASH_UNDO_SECONDS - 60},
    {"id": "nostamp1", "prompt": "no stamp, so not ours to judge"},
]))

class Recorder(backends.PoolPolicy):
    kind = "recorder"
    def __init__(self, live):
        self._live, self.killed = live, []
    def live(self):
        return self._live
    def kill(self, name):
        self.killed.append(name)

def work(pr):
    return sessions.Session(name=sessions.session_name(pr, "work"), pr=pr,
                            kind="work", touched=time.time())

pool = Recorder([work("live1"), work("pinned1"), work("trashed1"), work("nostamp1"),
                 work("stale1"), work("forgotten1")])
killed = sorted(pool.reap())
want = sorted([sessions.session_name("stale1", "work"),
               sessions.session_name("forgotten1", "work")])
if killed != want:
    raise SystemExit("wrong sessions reclaimed: " + repr(killed))

# The count bound cannot answer this on its own: a card leaves the trash only
# once MAX_TRASH more are removed after it, so with a full trash an operator who
# removes one card waits days for its session. The undo is worth about as long
# as noticing the misclick takes, so it is bounded by time.
#
# And the card is not what expires. Its prompt stays restorable for as long as
# the trash holds it — only the running session is given up.
if not todos.was_removed("stale1"):
    raise SystemExit("releasing the session also dropped the card the operator can restore")

# The hazard this scoping closes. A work session is keyed by a todo id, which is
# never a pull request number, so an open_prs set can only ever fail to contain
# one: unscoped, the closed-PR rule reads every unpinned work session as
# belonging to a closed pull request and takes the lot the first time anybody
# wires the reap up with a real set.
pool = Recorder([work("live1"), work("trashed1")])
if pool.reap(open_prs={"3316"}) != []:
    raise SystemExit("work sessions were read as closed pull requests: " + repr(pool.killed))

# And the rule it is scoped away from still does its own job.
closed = sessions.Session(name=sessions.session_name("999", "main"), pr="999",
                          kind="main", touched=time.time())
pool = Recorder([closed])
if pool.reap(open_prs={"3316"}) != [closed.name]:
    raise SystemExit("a closed pull request kept its session: " + repr(pool.killed))
print("ok")
'

section "a zmx session is born at the width it will be read at"

# The transcript problem, at its root. Claude hard-wraps what it prints to the
# width the pty reports, so a pty created at one width and corrected to another
# makes the program repaint its screen into the scrollback beside the
# differently-wrapped copy it replaced. `preferred_size` used to answer with a
# fixed fallback, so every attach created a pty at 230 columns and the browser's
# first fit resized it immediately: one repaint per open, and a history written
# at as many widths as the session had been opened.
probe "the remembered size is what a session is created at, and an unchanged one writes nothing" '
import pathlib, tempfile
import todos, backends, sessions

todos.STATE_DIR = pathlib.Path(tempfile.mkdtemp())
b = backends.ZmxBackend()

if b.preferred_size() != sessions.FALLBACK_SIZE:
    raise SystemExit("with nothing remembered it must fall back")
if not b.remember_size(192, 42):
    raise SystemExit("a real size was not recorded")
if b.preferred_size() != (192, 42):
    raise SystemExit("a session would not be born at the remembered size: " + repr(b.preferred_size()))
# The attach case: the browser reports the size it already has. Nothing may move.
if b.remember_size(192, 42):
    raise SystemExit("an unchanged size was written again, so every attach pays a resize")
# A genuine window change is the one thing that should move it.
if not b.remember_size(150, 40) or b.preferred_size() != (150, 40):
    raise SystemExit("a real resize was not carried")
# Nonsense is refused rather than stored, or one bad report poisons every
# session created afterwards.
if b.remember_size(0, 0) or b.remember_size(-5, 10):
    raise SystemExit("a nonsense size was accepted")
if b.preferred_size() != (150, 40):
    raise SystemExit("a refused size still moved the remembered one")
print("ok")
'

# Without a state directory there is nowhere to keep it, which is a test or a
# board mid-startup. That must degrade to the fallback rather than raise: a
# missing memory costs one resize, an exception costs the terminal.
probe "no state directory degrades to the fallback rather than raising" '
import todos, backends, sessions

todos.STATE_DIR = None
b = backends.ZmxBackend()
if b.preferred_size() != sessions.FALLBACK_SIZE:
    raise SystemExit("expected the fallback, got " + repr(b.preferred_size()))
if b.remember_size(192, 42):
    raise SystemExit("claimed to record a size with nowhere to put it")
print("ok")
'

section "a zmx launch line a terminal would cut is refused"

# zmx types the command into a login shell before its line editor is up, and
# the terminal keeps only 1024 bytes of that line. The coordinator's launch
# crossed it, lost its Enter, and sat at a bash prompt the board read as a
# working session for hours.
probe "an over-long launch is refused before the session it replaces is killed" '
from pathlib import Path
import backends, sessions

class Recorder(backends.ZmxBackend):
    def __init__(self):
        super().__init__()
        self.calls = []
    def _run(self, *args, **kwargs):
        self.calls.append(args[0])
        return ""
    def exists(self, name):
        return False

b = Recorder()
for start in (lambda c: b.restart("1", Path("/tmp"), c, "main"),
              lambda c: b.relaunch("patchly-pr-1", Path("/tmp"), c),
              lambda c: b.create("patchly-pr-1", Path("/tmp"), c)):
    try:
        start("claude " + "x" * 1000)
    except sessions.SessionError:
        pass
    else:
        raise SystemExit("an over-long launch line was typed")
if b.calls:
    raise SystemExit("zmx was asked to act on a refused launch: " + repr(b.calls))
b.create("patchly-pr-1", Path("/tmp"), "claude " + "x" * 900)
if b.calls[0] != "run":
    raise SystemExit("a launch line that fits was refused: " + repr(b.calls))
print("ok")
'

section "zmx brings an ended session back for real"

if ! command -v zmx >/dev/null 2>&1; then
    echo "  --  skipped: zmx is not installed, so the backend it belongs to cannot be exercised"
else
    # The measured bug, pinned. `zmx run` into an ended session answers
    # `command sent!` and re-stamps `ended` immediately, so the only proof that
    # a relaunch worked is the session's own stamp afterwards — not the exit
    # code of the command that asked for it.
    #
    # The probe's session is named so it cannot parse as a board session: it
    # must never appear in `live()` and be swept up by a board running beside
    # the test.
    probe "a session whose command exited comes back alive, with no ended stamp" '
import os, time
from pathlib import Path
import backends, sessions

name = "zmxprobe-" + str(os.getpid())
b = backends.ZmxBackend()
if not b.available():
    raise SystemExit("zmx reported itself unavailable")
if sessions.parse_name(name):
    raise SystemExit("the probe name parses as a board session, so a board could sweep it")

try:
    b.create(name, Path("/tmp"), "true")
    deadline = time.time() + 15
    while not b.exited(name) and time.time() < deadline:
        time.sleep(0.1)
    if not b.exited(name):
        raise SystemExit("the probe command never registered as ended, so nothing was proved")

    b.relaunch(name, Path("/tmp"), "sleep 300")
    # Give a session that came back wrong every chance to say so: the failure
    # being fixed re-stamps `ended` immediately, not eventually.
    time.sleep(1.0)
    if not b.exists(name):
        raise SystemExit("the session was gone after a relaunch")
    if b.exited(name):
        raise SystemExit("the relaunched session is still stamped ended — it was written into a corpse")
    print("ok")
finally:
    b.kill(name)
'
fi

section "a backend switch does not lose sight of what the last backend holds"

# The board only ever lists the backend it is using, so a board that came back
# on another one reported fewer sessions than the machine carried and had no
# way to end the rest. Driven against stand-ins so it needs nothing installed
# and cannot touch a real pool.
STRANDED_SETUP='
import os
import backends, sessions

class Held(backends.PoolPolicy):
    kind = "held"
    killed = []
    def available(self):
        return True
    def live(self):
        return [sessions.Session(name="patchly-pr-7", pr="7", kind="main", touched=1.0)]
    def kill(self, name):
        Held.killed.append(name)

class Using(backends.PoolPolicy):
    kind = "using"
    def available(self):
        return True
    def live(self):
        raise SystemExit("the backend in use was listed as stranded")

class Missing(backends.PoolPolicy):
    kind = "missing"
    def available(self):
        return False
    def live(self):
        raise SystemExit("a backend that is not installed was asked for its sessions")

class Mute(backends.PoolPolicy):
    kind = "mute"
    def available(self):
        return True
    def live(self):
        raise sessions.SessionError("no answer")

backends.BACKENDS = {b.kind: b for b in (Using, Held, Missing, Mute)}
backends.DEFAULT_BACKEND = "using"
os.environ[backends.BACKEND_ENV] = "using"
'

probe "the sessions of the other backend are reported, and the silent ones passed over" "$STRANDED_SETUP"'
found = backends.stranded()
if list(found) != ["held"] or [s.name for s in found["held"]] != ["patchly-pr-7"]:
    raise SystemExit("wrong answer: " + repr(found))
print("ok")
'

probe "reclaiming ends exactly those, on the backend that holds them" "$STRANDED_SETUP"'
killed = backends.reclaim_stranded()
if killed != {"held": ["patchly-pr-7"]} or Held.killed != ["patchly-pr-7"]:
    raise SystemExit("wrong kill: " + repr((killed, Held.killed)))
print("ok")
'

echo
echo "== a prompt somebody wrote reaches Claude whole, once =="
# A long prompt typed as keystrokes was read by Claude's input box as a paste
# partway through: the front folded into a `[Pasted text #1]` placeholder, the
# rest arrived as typing, and the board, seeing neither the text nor its opening,
# typed it all again. Claude got the placeholder with its contents gone and the
# tail twice. The box below folds a long burst the same way and keeps a
# bracketed paste whole, as Claude's does.
out=$(PYTHONPATH="$ROOT/scripts/board" python3 -c "
import backends, sessions

FOLD = 200

class Box(backends.PoolPolicy):
    def __init__(self, lands=True, swallow_enter=0):
        self.buf, self.store, self.ran = '', {}, []
        self.lands, self.swallow_enter, self.pastes = lands, swallow_enter, 0
    def focus(self, name): return True
    def screen(self, name): return 'earlier output' + chr(10) + '❯ ' + self.buf.replace(chr(10), ' ')
    def _fold(self, text):
        n = len(self.store) + 1
        self.store[n] = text
        self.buf += '[Pasted text #%d]' % n
    def write(self, name, text):
        if len(text) > FOLD:
            self._fold(text[:FOLD]); self.buf += text[FOLD:]
        else:
            self.buf += text
    def paste(self, name, text):
        self.pastes += 1
        if not self.lands:
            return
        if len(text) > FOLD or chr(10) in text: self._fold(text)
        else: self.buf += text
    def submit(self, name):
        if self.swallow_enter:
            self.swallow_enter -= 1; return
        sent = self.buf
        for n, body in self.store.items():
            sent = sent.replace('[Pasted text #%d]' % n, body)
        self.ran.append(sent); self.buf, self.store = '', {}

prompt = 'we need to make few changes to the bulk logbook edit tool..' + chr(10) * 2 + chr(10).join(
    '- point %d about the add/remove buttons and the tool selector layout' % i for i in range(14))
box = Box()
ok = box.send_prompt('s', prompt, '/pr ')
print('whole', ok, box.ran == ['/pr ' + prompt])
short = Box()
short.send_prompt('s', 'fix the tiny thing', '/pr ')
print('short', short.ran)
lost = Box(lands=False)
print('lost', lost.send_prompt('s', prompt, '/pr '), lost.ran, lost.pastes)
late = Box(swallow_enter=1)
late.send_prompt('s', prompt)
print('enter', late.ran == [prompt])
# A short multi-line paste Claude keeps inline: the caret row shows only its
# first line, the rest sitting on the rows below it.
class Inline(Box):
    def screen(self, name): return 'earlier output' + chr(10) + '❯ ' + self.buf
    def paste(self, name, text):
        self.pastes += 1; self.buf += text
inline = Inline()
small = 'Fix the tab bar' + chr(10) * 2 + 'Also the rail'
print('inline', inline.send_prompt('s', small, '/pr '), inline.ran == ['/pr ' + small])
" 2>&1)
expect_line() { echo "$out" | grep -qxF -- "$1" && pass "$2" || fail "$2: $out"; }
expect_line "whole True True" "a long prompt arrives once, whole, line breaks and all, after its /pr"
expect_line "short ['/pr fix the tiny thing']" "a short one still arrives as typed"
expect_line "lost False [] 1" "a paste that never lands is reported, never submitted and never sent twice"
expect_line "enter True" "an Enter that did not take is pressed again, so the prompt still runs once"
expect_line "inline True True" "a short multi-line paste shown inline is seen to land by its first line, and runs once"

if [ "$FAILURES" -eq 0 ]; then
    echo "board-backends-test: all checks passed"
    exit 0
fi
echo "board-backends-test: $FAILURES check(s) failed" >&2
exit 1
