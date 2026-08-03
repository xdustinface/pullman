#!/usr/bin/env bash
# The PR session manager, driven against a real tmux on a throwaway socket.
#
# Real tmux rather than a mock, because everything worth asserting here is tmux
# behaviour: that a session survives, that a dead pane can be respawned without
# losing the session, that send-keys delivers a slash command literally. A mock
# would only assert that this file calls the functions this file calls.
set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
BOARD="$ROOT/scripts/board"
SOCKET="patchly-test-$$"
WORK=$(mktemp -d)
FAILED=0

cleanup() {
	tmux -L "$SOCKET" kill-server 2>/dev/null
	# The server exiting does not remove its socket file, and a test run per
	# push left dozens of them piling up under /tmp/tmux-<uid>/.
	rm -f "/private/tmp/tmux-$(id -u)/$SOCKET" "/tmp/tmux-$(id -u)/$SOCKET"
	rm -rf "$WORK"
}
trap cleanup EXIT

pass() { printf '  ok  %s\n' "$1"; }
fail() {
	printf '  NOT OK  %s\n' "$1"
	FAILED=$((FAILED + 1))
}

if ! command -v tmux >/dev/null 2>&1; then
	echo "board-sessions: tmux is not installed, skipping"
	exit 0
fi

# Every case drives the module the way the board does, through python.
py() { PYTHONPATH="$BOARD" python3 -c "$1" 2>&1; }

echo "== names =="
out=$(py "
import sessions
print(sessions.session_name(3049))
print(sessions.session_name(3049, 'review'))
print(sessions.parse_name('patchly-pr-3049'))
print(sessions.parse_name('patchly-pr-3049-review'))
print(sessions.parse_name('some-unrelated-session'))
")
[ "$(echo "$out" | sed -n 1p)" = "patchly-pr-3049" ] &&
	pass "a main session is named for its PR" || fail "main name wrong: $out"
[ "$(echo "$out" | sed -n 2p)" = "patchly-pr-3049-review" ] &&
	pass "a review session carries its kind" || fail "review name wrong: $out"
[ "$(echo "$out" | sed -n 3p)" = "('3049', 'main')" ] &&
	pass "a main name parses back" || fail "main parse wrong: $out"
[ "$(echo "$out" | sed -n 4p)" = "('3049', 'review')" ] &&
	pass "a review name parses back" || fail "review parse wrong: $out"
[ "$(echo "$out" | sed -n 5p)" = "None" ] &&
	pass "someone else's tmux session is not ours to touch" || fail "foreign parse wrong: $out"

out=$(py "
import sessions
for bad in ['not-a-number', '', '3049; rm -rf /']:
    try:
        sessions.session_name(bad); print('ACCEPTED', repr(bad))
    except sessions.SessionError: print('refused')
")
[ "$(echo "$out" | grep -c refused)" = "3" ] &&
	pass "a PR number that is not a number is refused before it reaches tmux" ||
	fail "bad PR accepted: $out"

echo "== lifecycle =="
out=$(py "
import sessions
from pathlib import Path
t = sessions.Tmux(socket='$SOCKET', keep=20)
print(len(t.sessions()))
name, started = t.ensure(3049, Path('$WORK'), 'sleep 300')
print(name, len(t.sessions()), started)
again, again_started = t.ensure(3049, Path('$WORK'), 'sleep 300')
print(again, len(t.sessions()), again_started)
")
[ "$(echo "$out" | sed -n 1p)" = "0" ] &&
	pass "no server running reads as no sessions, not an error" || fail "empty read wrong: $out"
[ "$(echo "$out" | sed -n 2p)" = "patchly-pr-3049 1 True" ] &&
	pass "opening a PR creates its session, and reports that it started it" || fail "create wrong: $out"
[ "$(echo "$out" | sed -n 3p)" = "patchly-pr-3049 1 False" ] &&
	pass "opening it again attaches the same one, and reports it did not start it" ||
	fail "re-open made a duplicate: $out"

echo "== the session survives its command exiting =="
out=$(py "
import sessions, time
from pathlib import Path
t = sessions.Tmux(socket='$SOCKET')
t.kill('patchly-pr-77')
t.create('patchly-pr-77', Path('$WORK'), 'true')
time.sleep(1)
print('alive-after-exit', t.exists('patchly-pr-77'))
print('dead-pane', t.dead('patchly-pr-77'))
t.ensure(77, Path('$WORK'), 'sleep 300')
time.sleep(0.5)
print('respawned', t.exists('patchly-pr-77'), t.dead('patchly-pr-77'))
")
[ "$(echo "$out" | grep -c 'alive-after-exit True')" = "1" ] &&
	pass "quitting the command does not destroy the session" || fail "session died: $out"
[ "$(echo "$out" | grep -c 'dead-pane True')" = "1" ] &&
	pass "and the pane reports that its process is gone" || fail "dead not seen: $out"
[ "$(echo "$out" | grep -c 'respawned True False')" = "1" ] &&
	pass "re-opening puts the command back without losing the session" ||
	fail "respawn wrong: $out"

echo "== review is replaced, not resumed =="
out=$(py "
import sessions
from pathlib import Path
t = sessions.Tmux(socket='$SOCKET')
a = t.restart(3049, Path('$WORK'), 'sleep 300', 'review')
first = [s.touched for s in t.sessions() if s.name == a][0]
import time; time.sleep(1.1)
b = t.restart(3049, Path('$WORK'), 'sleep 300', 'review')
second = [s.touched for s in t.sessions() if s.name == b][0]
print(a == b, second > first)
print('main-untouched', t.exists('patchly-pr-3049'))
")
[ "$(echo "$out" | sed -n 1p)" = "True True" ] &&
	pass "asking for a review again replaces it with a fresh one" ||
	fail "review not replaced: $out"
[ "$(echo "$out" | grep -c 'main-untouched True')" = "1" ] &&
	pass "and the PR's main session is left alone" || fail "review killed main: $out"

echo "== typing a command in =="
out=$(py "
import sessions, time
from pathlib import Path
t = sessions.Tmux(socket='$SOCKET')
t.kill('patchly-pr-88')
t.create('patchly-pr-88', Path('$WORK'), 'cat > $WORK/typed.txt')
time.sleep(0.6)
t.send('patchly-pr-88', '/check 3049')
time.sleep(0.6)
")
sleep 1
[ "$(head -1 "$WORK/typed.txt" 2>/dev/null)" = "/check 3049" ] &&
	pass "a slash command arrives literally, not read as tmux keys" ||
	fail "send-keys mangled it: [$(head -1 "$WORK/typed.txt" 2>/dev/null)]"

echo "== LRU =="
out=$(py "
import sessions
from pathlib import Path
t = sessions.Tmux(socket='$SOCKET', keep=3, quiet_floor=0)
for s in t.sessions(): t.kill(s.name)
for i, pr in enumerate([101, 102, 103, 104, 105]):
    t.create(sessions.session_name(pr), Path('$WORK'), 'sleep 300', now=1000.0 + i)
killed = t.prune()
live = sorted(s.pr for s in t.sessions())
print(len(live), live)
print(sorted(killed))
")
[ "$(echo "$out" | sed -n 1p)" = "3 ['103', '104', '105']" ] &&
	pass "over the limit, the warmest are what is kept" || fail "LRU kept wrong set: $out"
[ "$(echo "$out" | sed -n 2p)" = "['patchly-pr-101', 'patchly-pr-102']" ] &&
	pass "and it says which it evicted rather than them just vanishing" ||
	fail "eviction not reported: $out"

out=$(py "
import sessions
from pathlib import Path
t = sessions.Tmux(socket='$SOCKET', keep=3, quiet_floor=0)
t.ensure(103, Path('$WORK'), 'sleep 300')
t.ensure(106, Path('$WORK'), 'sleep 300')
print(sorted(s.pr for s in t.sessions()))
")
[ "$(echo "$out" | sed -n 1p)" = "['103', '105', '106']" ] &&
	pass "re-opening an old PR keeps it warm and evicts something colder" ||
	fail "touch did not protect it: $out"

echo "== eviction never interrupts work =="
# The one that matters. `touched` is set on create and on open and nowhere else,
# so the coldest session is the one nobody has *looked at* — which is precisely
# the one that has been left running. Evicting by that alone killed live work.
out=$(py "
import sessions, time
from pathlib import Path
t = sessions.Tmux(socket='$SOCKET', keep=1, quiet_floor=1.0)
for s in t.sessions(): t.kill(s.name)
# 201 is opened first, so it is the coldest and the plain LRU would take it —
# but it is the one doing the work. 202 is opened later and sits silent.
t.create(sessions.session_name(201), Path('$WORK'),
         'while true; do echo working; sleep 0.1; done', now=1000.0)
t.create(sessions.session_name(202), Path('$WORK'), 'sleep 300', now=2000.0)
# Long enough for the silent one to cross the floor while the busy one cannot.
time.sleep(2.2)
killed = t.prune()
print(sorted(killed))
print(sorted(s.pr for s in t.sessions()))
")
[ "$(echo "$out" | sed -n 1p)" = "['patchly-pr-202']" ] &&
	pass "the busy session survives even though it is the coldest" ||
	fail "eviction took the working session: $out"
[ "$(echo "$out" | sed -n 2p)" = "['201']" ] &&
	pass "and the idle one is what went instead" || fail "wrong survivor: $out"

out=$(py "
import sessions, time
from pathlib import Path
t = sessions.Tmux(socket='$SOCKET', keep=1, quiet_floor=1.0)
for s in t.sessions(): t.kill(s.name)
for pr in (203, 204):
    t.create(sessions.session_name(pr), Path('$WORK'),
             'while true; do echo working; sleep 0.1; done')
time.sleep(2.2)
print(t.prune())
print(len(t.sessions()))
")
[ "$(echo "$out" | sed -n 1p)" = "[]" ] &&
	pass "when everything over the cap is working, nothing is killed" ||
	fail "work was killed to satisfy the cap: $out"
[ "$(echo "$out" | sed -n 2p)" = "2" ] &&
	pass "and the pool is allowed over its limit rather than losing the work" ||
	fail "pool did not hold over the cap: $out"

echo "== the wheel reaches tmux's history =="
out=$(py "
import sessions
from pathlib import Path
t = sessions.Tmux(socket='$SOCKET')
t.ensure(555, Path('$WORK'), 'sleep 300')
print(t._run('show-options', '-g', 'mouse', check=False).strip())
print(t._run('show-options', '-g', 'history-limit', check=False).strip())
t.kill('patchly-pr-555')
")
[ "$(echo "$out" | sed -n 1p)" = "mouse on" ] &&
	pass "creating a session turns mouse mode on, so wheeling scrolls real history" ||
	fail "mouse: $out"
[ "$(echo "$out" | sed -n 2p)" = "history-limit 50000" ] &&
	pass "and the history is deep enough to be worth scrolling" || fail "history: $out"

echo "== reaping, so sessions cannot pile up =="
out=$(py "
import sessions
from pathlib import Path
t = sessions.Tmux(socket='$SOCKET', keep=20)
for s in t.sessions(): t.kill(s.name)
for pr in [201, 202, 203]:
    t.create(sessions.session_name(pr), Path('$WORK'), 'sleep 300', now=5000.0)
killed = t.reap(open_prs={'201', '203'})
print(sorted(s.pr for s in t.sessions()), sorted(killed))
")
[ "$(echo "$out" | sed -n 1p)" = "['201', '203'] ['patchly-pr-202']" ] &&
	pass "a session whose PR is no longer open is reaped" || fail "closed-PR reap wrong: $out"

out=$(py "
import sessions
from pathlib import Path
t = sessions.Tmux(socket='$SOCKET', keep=20)
before = sorted(s.pr for s in t.sessions())
killed = t.reap(open_prs=None)
print(before == sorted(s.pr for s in t.sessions()), killed)
")
[ "$(echo "$out" | sed -n 1p)" = "True []" ] &&
	pass "a failed GitHub read reaps nothing, rather than reading as no PRs are open" ||
	fail "unknown PR set killed sessions: $out"

out=$(py "
import sessions
from pathlib import Path
t = sessions.Tmux(socket='$SOCKET', keep=20)
for s in t.sessions(): t.kill(s.name)
t.create(sessions.session_name(301), Path('$WORK'), 'sleep 300', now=1000.0)
t.create(sessions.session_name(302), Path('$WORK'), 'sleep 300', now=9000.0)
killed = t.reap(ttl=3600, now=9000.0)
print(sorted(s.pr for s in t.sessions()), killed)
")
[ "$(echo "$out" | sed -n 1p)" = "['302'] ['patchly-pr-301']" ] &&
	pass "a session nobody has opened for a long time is reaped" || fail "TTL reap wrong: $out"

out=$(py "
import sessions
from pathlib import Path
t = sessions.Tmux(socket='$SOCKET', keep=2, quiet_floor=0)
for s in t.sessions(): t.kill(s.name)
for i, pr in enumerate([401, 402, 403, 404]):
    t.create(sessions.session_name(pr), Path('$WORK'), 'sleep 300', now=1000.0 + i)
killed = t.reap(open_prs={'401','402','403','404'})
print(sorted(s.pr for s in t.sessions()), sorted(killed))
")
[ "$(echo "$out" | sed -n 1p)" = "['403', '404'] ['patchly-pr-401', 'patchly-pr-402']" ] &&
	pass "and the count limit still bounds what survives the other two rules" ||
	fail "count bound wrong: $out"

out=$(py "
import sessions, subprocess
from pathlib import Path
t = sessions.Tmux(socket='$SOCKET')
for s in t.sessions(): t.kill(s.name)
r = subprocess.run(['tmux','-L','$SOCKET','list-sessions'], capture_output=True, text=True)
print('server-gone', r.returncode != 0)
")
[ "$(echo "$out" | grep -c 'server-gone True')" = "1" ] &&
	pass "killing the last session takes the tmux server with it, leaving nothing behind" ||
	fail "an empty tmux server was left running: $out"

echo "== selecting reads, copying is deliberate =="
# The drag used to be bound to `copy-pipe-and-cancel`: letting go copied and
# dropped the highlight, so the selection appeared to vanish and no text could
# be highlighted to *read* without overwriting the clipboard. The drag now only
# selects; Cmd+C is what copies.
out=$(py "
import sessions, time, subprocess
from pathlib import Path
t = sessions.Tmux(socket='$SOCKET')
name = sessions.session_name(902)
t.create(name, Path('$WORK'), \"sh -c 'echo MARKER-9F3A; cat'\")
time.sleep(0.8)
for table in ('copy-mode', 'copy-mode-vi'):
    keys = t._run('list-keys', '-T', table, check=False)
    line = [l for l in keys.splitlines() if 'MouseDragEnd1Pane' in l]
    print('bind', table, 'stop-selection' in (line[0] if line else ''))
# Stand in for the drag: enter copy-mode and select the line, as a drag leaves it.
t._run('copy-mode', '-t', name, check=False)
for key in ('top-line', 'begin-selection', 'end-of-line'):
    t._run('send-keys', '-t', name, '-X', key, check=False)
time.sleep(0.3)
print('held', t._run('display-message', '-p', '-t', name, '#{pane_in_mode}#{selection_present}', check=False).strip())
t.copy_selection(name)
time.sleep(0.4)
print('clip', 'MARKER-9F3A' in subprocess.run(['pbpaste'], capture_output=True, text=True).stdout)
print('kept', t._run('display-message', '-p', '-t', name, '#{selection_present}', check=False).strip())
t.copy_selection(sessions.session_name(903))
print('quiet', 'ok')
")
[ "$(echo "$out" | grep -c 'bind .* True')" = "2" ] &&
	pass "letting go of a drag stops the selection rather than copying and cancelling it" ||
	fail "drag-end binding: $out"
[ "$(echo "$out" | grep -c '^held 11$')" = "1" ] &&
	pass "and the highlight is still there afterwards, so it can be read" ||
	fail "selection did not survive the drag: $out"
[ "$(echo "$out" | grep -c '^clip True$')" = "1" ] &&
	pass "the deliberate copy puts the selection on the real clipboard" ||
	fail "copy did not reach the clipboard: $out"
[ "$(echo "$out" | grep -c '^kept 1$')" = "1" ] &&
	pass "and keeps the selection, so it can be copied again or extended" ||
	fail "copy cleared the selection: $out"
[ "$(echo "$out" | grep -c '^quiet ok$')" = "1" ] &&
	pass "copying with nothing selected is quiet, not an error" ||
	fail "empty copy raised: $out"

echo "== pasting arrives as one paste, not as typing =="
# Through a tmux buffer with `-p`, so the receiving program sees bracketed-paste
# markers. As bare keystrokes every newline would submit, which turns one
# multi-line paste into several messages.
out=$(py "
import sessions, time
from pathlib import Path
t = sessions.Tmux(socket='$SOCKET')
name = sessions.session_name(904)
t.create(name, Path('$WORK'), 'cat')
time.sleep(0.8)
t.paste(name, 'first line')
time.sleep(0.6)
pane = t._run('capture-pane', '-p', '-t', name, check=False)
print('landed', 'first line' in pane)
print('buffers', t._run('list-buffers', check=False).count(sessions.PASTE_BUFFER))
")
[ "$(echo "$out" | grep -c '^landed True$')" = "1" ] &&
	pass "pasted text reaches the pane" || fail "paste did not land: $out"
[ "$(echo "$out" | grep -c '^buffers 0$')" = "1" ] &&
	pass "and its buffer is consumed, so tmux's own buffer stack is left alone" ||
	fail "paste buffer leaked: $out"

echo "== typing waits for the prompt instead of guessing how long it takes =="
# The old code slept a flat 4s and typed. That budget was measured on an idle
# machine and then held on one running parallel builds, so it ran out exactly
# when the machine was busiest — and it failed silently: the whole line went
# into a program that was not listening, Enter landed on nothing, and the board
# reported the session started. A work session really did come up blank that way.
#
# What is asserted here is the *wait*, not the original loss. A shell stand-in
# cannot reproduce that loss: its tty line discipline buffers anything typed
# early and hands it over once the program starts, so text sent at 4s to a
# shell that wakes at 6s still arrives (measured). Claude's TUI puts the
# terminal in raw mode and drops what it is not ready for, which is why the
# board must not guess. So `slow` proves the wait tracks a real prompt however
# late it is drawn, and the bounded-timeout case proves it cannot hang.
out=$(py "
import sessions, time
from pathlib import Path
t = sessions.Tmux(socket='$SOCKET')

slow = sessions.session_name(905)
t.create(slow, Path('$WORK'), \"sh -c 'sleep 6; printf \\\"Model: x\\n\\\"; cat'\")
began = time.time()
ready = t.wait_until_ready(slow, 30.0)
print('ready', ready, round(time.time() - began) >= 5)
t.send(slow, '/pr the line that used to vanish')
time.sleep(1.0)
print('landed', 'used to vanish' in t._run('capture-pane', '-p', '-t', slow, check=False))

mute = sessions.session_name(906)
t.create(mute, Path('$WORK'), 'sleep 60')
began = time.time()
print('timeout', t.wait_until_ready(mute, 2.0), round(time.time() - began, 1) < 5)
")
[ "$(echo "$out" | grep -c '^ready True True$')" = "1" ] &&
	pass "the wait returns only once the prompt is really drawn, however long that takes" ||
	fail "wait_until_ready: $out"
[ "$(echo "$out" | grep -c '^landed True$')" = "1" ] &&
	pass "so a slow start no longer swallows the line the board types" ||
	fail "the typed line vanished: $out"
[ "$(echo "$out" | grep -c '^timeout False True$')" = "1" ] &&
	pass "and a program that never draws one is given up on, not waited for for ever" ||
	fail "unbounded wait: $out"

echo "== typing a line into a session =="

# A stand-in for Claude's input box: raw mode, a caret row that shows what has
# been typed, and Enter submitting it. Two knobs, one per fault this covers —
# how late the first redraw lands, and how many Enters are swallowed before one
# takes. A shell cannot stand in for either: its tty buffers what arrives early
# and hands it over whole, which is the opposite of what a raw-mode TUI does.
cat >"$WORK/box.py" <<'BOX'
import os, sys, termios, time, tty

late = float(os.environ.get("BOX_RENDER_DELAY", "0"))
swallow = int(os.environ.get("BOX_SWALLOW_ENTER", "0"))
buf, ran = "", []
fd = sys.stdin.fileno()
saved = termios.tcgetattr(fd)
tty.setraw(fd)


def draw():
    sys.stdout.write("\x1b[2J\x1b[H")
    for line in ran:
        sys.stdout.write("RAN " + line + "\r\n")
    sys.stdout.write("\r\n❯ " + buf + "\r\n")
    sys.stdout.flush()


draw()
try:
    while True:
        ch = sys.stdin.read(1)
        if not ch or ch == "\x03":
            break
        if ch in ("\r", "\n"):
            if swallow > 0:
                swallow -= 1
                continue
            if buf:
                ran.append(buf)
                buf = ""
            draw()
            continue
        buf += ch
        # The redraw a caller races: the keystrokes have arrived, the screen has
        # not caught up. Charged once, on the first character of a burst.
        if late:
            time.sleep(late)
            late = 0
        draw()
finally:
    termios.tcsetattr(fd, termios.TCSADRAIN, saved)
BOX

# A screen that catches up late must not be read as keystrokes that went
# missing. It was, and the line was typed a second time on top of the first —
# so the box held the prompt twice and what ran was the two of them joined.
out=$(BOX_RENDER_DELAY=1.5 py "
import sessions, time
from pathlib import Path
t = sessions.Tmux(socket='$SOCKET')
t.kill('patchly-pr-8801')
t.create('patchly-pr-8801', Path('$WORK'), 'python3 $WORK/box.py')
time.sleep(0.6)
t.send('patchly-pr-8801', '/pr make the widget blue')
time.sleep(0.6)
print(t.capture('patchly-pr-8801').count('RAN /pr make the widget blue'))
print('doubled' if 'blue/pr' in ' '.join(t.capture('patchly-pr-8801').split()) else 'once')
")
[ "$(echo "$out" | sed -n 1p)" = "1" ] &&
	pass "a late redraw does not make the board type the line again" || fail "late redraw: $out"
[ "$(echo "$out" | sed -n 2p)" = "once" ] &&
	pass "and the line that ran is the one that was asked for" || fail "doubled line: $out"

# Pressing Enter is not the same as the line having been submitted. A prompt
# left sitting in the box with the session reported as started is a silent
# failure whose only symptom is that nothing ever runs.
out=$(BOX_SWALLOW_ENTER=1 py "
import sessions, time
from pathlib import Path
t = sessions.Tmux(socket='$SOCKET')
t.kill('patchly-pr-8802')
t.create('patchly-pr-8802', Path('$WORK'), 'python3 $WORK/box.py')
time.sleep(0.6)
t.send('patchly-pr-8802', '/pr make the widget blue')
time.sleep(0.6)
print(t.capture('patchly-pr-8802').count('RAN /pr make the widget blue'))
")
[ "$(echo "$out" | sed -n 1p)" = "1" ] &&
	pass "an Enter that did not take is pressed again, so the line runs" || fail "swallowed Enter: $out"

# And exactly once when nothing went wrong: the second Enter is a repair, not a
# routine extra keystroke.
out=$(py "
import sessions, time
from pathlib import Path
t = sessions.Tmux(socket='$SOCKET')
t.kill('patchly-pr-8803')
t.create('patchly-pr-8803', Path('$WORK'), 'python3 $WORK/box.py')
time.sleep(0.6)
t.send('patchly-pr-8803', '/pr make the widget blue')
time.sleep(0.6)
print(t.capture('patchly-pr-8803').count('RAN'))
")
[ "$(echo "$out" | sed -n 1p)" = "1" ] &&
	pass "an ordinary send runs the line once" || fail "ordinary send: $out"

echo
if [ "$FAILED" -eq 0 ]; then
	echo "board-sessions: all checks passed"
else
	echo "board-sessions: $FAILED check(s) failed"
fi
exit "$((FAILED > 0))"
