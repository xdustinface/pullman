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

# The two namespaces must not be able to name each other's sessions. A name
# that parses is one that spells itself again, and `patchly-pr-<n>-work` broke
# that: it parsed, and rebuilding it produced `patchly-work-<n>` — a different
# session, in the other namespace. `_wanted_session` rebuilds every name it is
# handed, so that is a request for one session served from another.
out=$(py "
import sessions
print(sessions.parse_name('patchly-pr-3343-work'))
print(sessions.session_name('a26aeb60a56e', 'work'))
print(sessions.parse_name('patchly-work-a26aeb60a56e'))
crossed = []
for name in ['patchly-pr-3049', 'patchly-pr-3049-review', 'patchly-work-a26aeb60a56e',
             'patchly-ask', 'patchly-dev-red-lead']:
    pr, kind = sessions.parse_name(name)
    if sessions.session_name(pr, kind) != name:
        crossed.append(name)
print('crossed', crossed)
")
[ "$(echo "$out" | sed -n 1p)" = "None" ] &&
	pass "a PR session cannot claim the work kind, which is the other namespace" ||
	fail "pr-work parse wrong: $out"
[ "$(echo "$out" | sed -n 2p)" = "patchly-work-a26aeb60a56e" ] &&
	pass "and a real work session is still named for its todo" || fail "work name wrong: $out"
[ "$(echo "$out" | sed -n 3p)" = "('a26aeb60a56e', 'work')" ] &&
	pass "and parses back" || fail "work parse wrong: $out"
[ "$(echo "$out" | sed -n 4p)" = "crossed []" ] &&
	pass "every name the board owns spells itself again" || fail "round trip broken: $out"

# The board's own sessions, keyed by no card: one fixed name each, and no pull
# request can borrow their kind to reach one.
out=$(py "
import sessions
print(sessions.session_name(sessions.ASK_ID, sessions.ASK_KIND))
print(sessions.parse_name('patchly-ask'))
print(sessions.parse_name('patchly-pr-7-ask'), sessions.parse_name('patchly-pr-7-devred'))
try:
    sessions.session_name('7', sessions.ASK_KIND); print('ACCEPTED')
except sessions.SessionError: print('refused')
")
[ "$(echo "$out" | sed -n 1p)" = "patchly-ask" ] &&
	pass "the ask session has one fixed name" || fail "ask name wrong: $out"
[ "$(echo "$out" | sed -n 2p)" = "('ask', 'ask')" ] &&
	pass "which parses back as the board's own, so its terminal can be opened" || fail "ask parse wrong: $out"
[ "$(echo "$out" | sed -n 3p)" = "None None" ] &&
	pass "a PR session cannot claim a fixed session's kind" || fail "pr-fixed parse wrong: $out"
[ "$(echo "$out" | sed -n 4p)" = "refused" ] &&
	pass "and nothing but its own id names a fixed session" || fail "ask id accepted: $out"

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
t = sessions.Tmux(socket='$SOCKET')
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

echo "== the pool never kills for a count =="
# The count bound is gone by the operator's ruling: it evicted the coldest
# parked session for every new one created past the cap, so a busy night that
# opened a fleet of converge sessions silently destroyed the parked work
# sessions beside them. However many sessions exist, creating more kills none,
# a bare reap kills none, and the machinery that enforced the bound is gone so
# it cannot quietly return.
out=$(py "
import sessions
from pathlib import Path
t = sessions.Tmux(socket='$SOCKET')
for s in t.sessions(): t.kill(s.name)
for i, pr in enumerate([101, 102, 103, 104, 105]):
    t.create(sessions.session_name(pr), Path('$WORK'), 'sleep 300', now=1000.0 + i)
print(sorted(s.pr for s in t.sessions()))
print(hasattr(t, 'prune') or hasattr(t, '_evictable') or hasattr(t, 'working'))
print(sorted(t.reap()), len(t.sessions()))
for s in t.sessions(): t.kill(s.name)
")
[ "$(echo "$out" | sed -n 1p)" = "['101', '102', '103', '104', '105']" ] &&
	pass "every session survives however many exist" || fail "creation evicted something: $out"
[ "$(echo "$out" | sed -n 2p)" = "False" ] &&
	pass "the count-bound machinery is gone, so it cannot quietly return" ||
	fail "prune/_evictable/working is back: $out"
[ "$(echo "$out" | sed -n 3p)" = "[] 5" ] &&
	pass "a bare reap kills nothing" || fail "reap killed for a count: $out"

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
t = sessions.Tmux(socket='$SOCKET')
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
t = sessions.Tmux(socket='$SOCKET')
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
t = sessions.Tmux(socket='$SOCKET')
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
t = sessions.Tmux(socket='$SOCKET')
for s in t.sessions(): t.kill(s.name)
for i, pr in enumerate([401, 402, 403, 404]):
    t.create(sessions.session_name(pr), Path('$WORK'), 'sleep 300', now=1000.0 + i)
killed = t.reap(open_prs={'401','402','403','404'})
print(sorted(s.pr for s in t.sessions()), sorted(killed))
")
[ "$(echo "$out" | sed -n 1p)" = "['401', '402', '403', '404'] []" ] &&
	pass "every open pull request keeps its session — no count bounds the survivors" ||
	fail "the count bound is back: $out"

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

echo "== a scrolled-up pane still takes what is sent to it =="
# Scrolling puts the pane in copy-mode, where bare keys are commands rather than
# input: a slash opens copy-mode's own search prompt, and everything typed after
# it disappears into that box instead of reaching the program. Every path that
# puts text into a pane has to leave the mode first, and a paste is one of those
# — a dropped file's path begins with a slash, which is exactly the trigger.
out=$(py "
import sessions, time
from pathlib import Path
t = sessions.Tmux(socket='$SOCKET')
t.kill('patchly-pr-8810')
t.create('patchly-pr-8810', Path('$WORK'), 'cat')
time.sleep(0.5)
t.enable_scrolling()
t._run('copy-mode', '-t', 'patchly-pr-8810')
print('in-mode', t._run('display-message', '-p', '-t', 'patchly-pr-8810', '#{pane_in_mode}').strip())
print('left', t.leave_copy_mode('patchly-pr-8810'))
print('after', t._run('display-message', '-p', '-t', 'patchly-pr-8810', '#{pane_in_mode}').strip())
")
[ "$(echo "$out" | sed -n 1p)" = "in-mode 1" ] &&
	pass "scrolling up puts the pane in copy-mode, as the wheel is meant to" ||
	fail "copy-mode not entered: $out"
[ "$(echo "$out" | sed -n 2p)" = "left True" ] &&
	pass "and leaving it reports that it cancelled one" || fail "leave not reported: $out"
[ "$(echo "$out" | sed -n 3p)" = "after 0" ] &&
	pass "and the pane is out of the mode afterwards" || fail "still in mode: $out"

# A paste is the other way text reaches a pane, and it needs the same guard: a
# dropped file's path begins with a slash, which in copy-mode opens the search
# prompt rather than reaching the program.
out=$(py "
import sessions, time
from pathlib import Path
t = sessions.Tmux(socket='$SOCKET')
t.kill('patchly-pr-8811')
t.create('patchly-pr-8811', Path('$WORK'), 'cat')
time.sleep(0.5)
t.enable_scrolling()
t._run('copy-mode', '-t', 'patchly-pr-8811')
print('before', t._run('display-message', '-p', '-t', 'patchly-pr-8811', '#{pane_in_mode}').strip())
t.paste('patchly-pr-8811', '/Users/kevin/shot.png ')
time.sleep(0.4)
print('after', t._run('display-message', '-p', '-t', 'patchly-pr-8811', '#{pane_in_mode}').strip())
print('landed', '/Users/kevin/shot.png' in t.capture('patchly-pr-8811'))
")
[ "$(echo "$out" | sed -n 1p)" = "before 1" ] &&
	pass "a pane scrolled up is in copy-mode when the paste arrives" || fail "setup: $out"
[ "$(echo "$out" | sed -n 2p)" = "after 0" ] &&
	pass "pasting leaves copy-mode first, like typing does" || fail "paste left the pane in a mode: $out"
[ "$(echo "$out" | sed -n 3p)" = "landed True" ] &&
	pass "so a dropped path reaches the program instead of its search prompt" ||
	fail "the pasted path never arrived: $out"


echo "== a frozen view is something the board can see =="
# A pane scrolled up stops following its output, so the stream goes quiet and
# the terminal reads as stale — with nothing to say the view is paused rather
# than the work finished. The board has to be able to ask.
#
# Being in a mode and being scrolled back are two different questions, and the
# board needs them apart: a drag that only selects leaves the pane in copy-mode
# sitting at the bottom, and reporting that as "you have scrolled up" puts a bar
# on screen contradicting what the reader can plainly see.
out=$(py "
import sessions, time
from pathlib import Path
t = sessions.Tmux(socket='$SOCKET')
t.kill('patchly-pr-8820')
t.create('patchly-pr-8820', Path('$WORK'), 'cat')
time.sleep(0.5)
t.enable_scrolling()
print('live', t.view_state('patchly-pr-8820'))
# Scrolling back needs somewhere to scroll back to, and a fresh pane has no
# history at all — so fill one, through the cat the session is running.
t._run('send-keys', '-t', 'patchly-pr-8820', '-l', ''.join('line %d\n' % i for i in range(120)))
time.sleep(0.6)
t._run('copy-mode', '-t', 'patchly-pr-8820')
print('bottom', t.view_state('patchly-pr-8820'))
t._run('send-keys', '-t', 'patchly-pr-8820', '-X', 'scroll-up')
t._run('send-keys', '-t', 'patchly-pr-8820', '-X', 'scroll-up')
in_mode, scroll = t.view_state('patchly-pr-8820')
print('scrolled', in_mode, scroll > 0)
t.leave_copy_mode('patchly-pr-8820')
print('resumed', t.view_state('patchly-pr-8820'))
print('gone', t.view_state('patchly-pr-no-such-session'))
")
[ "$(echo "$out" | sed -n 1p)" = "live (False, 0)" ] &&
	pass "a pane following its output reads as not paused" || fail "live: $out"
[ "$(echo "$out" | sed -n 2p)" = "bottom (True, 0)" ] &&
	pass "and one in a mode at the bottom is in a mode without being scrolled back" ||
	fail "bottom: $out"
[ "$(echo "$out" | sed -n 3p)" = "scrolled True True" ] &&
	pass "and one actually scrolled back says so" || fail "scrolled: $out"
[ "$(echo "$out" | sed -n 4p)" = "resumed (False, 0)" ] &&
	pass "and following again once it is resumed" || fail "resumed: $out"
[ "$(echo "$out" | sed -n 5p)" = "gone (False, 0)" ] &&
	pass "a session that is not there is not a pause, since a claimed one is worse than a missed one" ||
	fail "missing session: $out"


echo "== a session is created at the size it will be read at =="
# tmux bakes the width a line was written at into the scrollback and never
# reflows it. A session left running detached writes its whole history at
# `default-size`, so a default that disagrees with the browser's real terminal
# means every one of those lines spills its tail onto the next row the moment
# anyone scrolls back — which reads as a corrupted terminal rather than as a
# size disagreement. So what the browser reports is what new sessions get.
out=$(py "
import sessions
from pathlib import Path
t = sessions.Tmux(socket='$SOCKET')
t._run('set-option', '-gu', sessions.SIZE_OPTION, check=False)
t.enable_scrolling(force=True)
print('fallback', t.preferred_size())
print('changed', t.remember_size(192, 42))
print('remembered', t.preferred_size())
print('default-size', t._run('show-options', '-gv', 'default-size', check=False).strip())
print('again', t.remember_size(192, 42))
print('nonsense', t.remember_size(0, 0), t.preferred_size())
t.kill('patchly-pr-8830')
t.create('patchly-pr-8830', Path('$WORK'), 'cat')
print('created', t._run('display-message', '-p', '-t', 'patchly-pr-8830', '#{window_width}').strip())
")
[ "$(echo "$out" | sed -n 1p)" = "fallback (230, 50)" ] &&
	pass "a server no browser has reported to falls back to a generous size" || fail "fallback: $out"
[ "$(echo "$out" | sed -n 2p)" = "changed True" ] &&
	pass "and the first report is recorded" || fail "not recorded: $out"
[ "$(echo "$out" | sed -n 3p)" = "remembered (192, 42)" ] &&
	pass "and read back as what sessions should be created at" || fail "not read back: $out"
[ "$(echo "$out" | sed -n 4p)" = "default-size 192x42" ] &&
	pass "and it is tmux's own default-size, so a detached session starts there" ||
	fail "default-size not moved: $out"
[ "$(echo "$out" | sed -n 5p)" = "again False" ] &&
	pass "re-announcing the same size costs nothing" || fail "unchanged size rewritten: $out"
[ "$(echo "$out" | sed -n 6p)" = "nonsense False (192, 42)" ] &&
	pass "and a nonsense size is refused rather than baked into every new session" ||
	fail "nonsense accepted: $out"
[ "$(echo "$out" | sed -n 7p)" = "created 192" ] &&
	pass "so a session created with nobody watching is already the right width" ||
	fail "created at the wrong width: $out"

# And it stays that width. `window-size latest` made every attach and detach a
# resize, a resize makes a full-screen program repaint its whole transcript, and
# tmux writes that repaint into the scrollback — which is the text shredded into
# a narrow column that no scrollbar can make readable and tmux never reflows.
out=$(py "
import sessions
t = sessions.Tmux(socket='$SOCKET')
w = lambda: t._run('display-message', '-p', '-t', 'patchly-pr-8830', '#{window_width}').strip()
print('mode', t._run('show-options', '-t', 'patchly-pr-8830', '-v', 'window-size', check=False).strip())
print('pinned', w())
# What an attaching client of another size would do, if anything could.
t._run('resize-window', '-t', 'patchly-pr-8830', '-x', '111', '-y', '30', check=False)
print('forced', w())
t.remember_size(150, 40)
print('followed', w(), t.preferred_size())
")
[ "$(echo "$out" | sed -n 1p)" = "mode manual" ] &&
	pass "a session's size is pinned rather than following whoever attached last" ||
	fail "still following clients: $out"
[ "$(echo "$out" | sed -n 2p)" = "pinned 192" ] &&
	pass "and pinned at the size the browser reported" || fail "pinned wrong: $out"
[ "$(echo "$out" | sed -n 3p)" = "forced 111" ] &&
	pass "a deliberate resize still works, since that is how the browser is followed" ||
	fail "deliberate resize refused: $out"
[ "$(echo "$out" | sed -n 4p)" = "followed 150 (150, 40)" ] &&
	pass "and a real change to the browser's size is carried to sessions that already exist" ||
	fail "existing session not carried: $out"


echo "== nothing in copy-mode opens a prompt =="
# Scrolling puts the pane in copy-mode, where bare keys are tmux commands: a
# slash gives "(search up)", `f` gives "(jump forward)". From the page that is a
# box nothing explains, swallowing everything typed after it, in a terminal the
# reader believes is their session. tmux's search is a real feature and this is
# not the place for it.
out=$(py "
import sessions
t = sessions.Tmux(socket='$SOCKET')
t.enable_scrolling()
opens = []
for table in ('copy-mode', 'copy-mode-vi'):
    for line in t._run('list-keys', '-T', table, check=False).splitlines():
        if 'command-prompt' in line:
            opens.append(line.split()[3])
print('prompt-openers', sorted(set(opens)))
wheel = [l for l in t._run('list-keys', '-T', 'copy-mode', check=False).splitlines() if 'WheelUpPane' in l]
print('wheel-kept', bool(wheel))
")
[ "$(echo "$out" | sed -n 1p)" = "prompt-openers []" ] &&
	pass "no key left in copy-mode can open a prompt over the session" ||
	fail "a prompt-opening key survived: $out"
[ "$(echo "$out" | sed -n 2p)" = "wheel-kept True" ] &&
	pass "and the wheel still scrolls, which is what copy-mode is for" || fail "wheel lost: $out"


echo "== the server's settings are applied once, not on every attach =="
# Every option and binding is a separate tmux process and there are sixty-odd of
# them, so running the set on every terminal attach cost seconds on a loaded
# machine — with the terminal blank the whole time, because the stream sends
# nothing until it returns. They are global and outlive the board, so once per
# tmux server is all they need.
out=$(py "
import sessions, time
t = sessions.Tmux(socket='$SOCKET')
t.enable_scrolling()
print('marked', t.setup_done())
t._run('set-option', '-g', 'mouse', 'off', check=False)
s = time.time()
t.enable_scrolling()
print('skipped', t._run('show-options', '-gv', 'mouse', check=False).strip(), round(time.time() - s, 2) < 0.5)
t.enable_scrolling(force=True)
print('forced', t._run('show-options', '-gv', 'mouse', check=False).strip())
t._run('set-option', '-gu', sessions.SETUP_OPTION, check=False)
print('forgotten', t.setup_done())
t._run('set-option', '-g', 'mouse', 'off', check=False)
t.enable_scrolling()
print('reapplied', t._run('show-options', '-gv', 'mouse', check=False).strip())
")
[ "$(echo "$out" | sed -n 1p)" = "marked True" ] &&
	pass "applying the settings marks the server as carrying them" || fail "marked: $out"
[ "$(echo "$out" | sed -n 2p)" = "skipped off True" ] &&
	pass "so a second call does nothing, cheaply" || fail "a marked server re-applied the set: $out"
[ "$(echo "$out" | sed -n 3p)" = "forced on" ] &&
	pass "and force re-applies them anyway" || fail "force did not apply: $out"
[ "$(echo "$out" | sed -n 4p)" = "forgotten False" ] &&
	pass "a server that has lost the mark is not carrying them" || fail "forgotten: $out"
[ "$(echo "$out" | sed -n 5p)" = "reapplied on" ] &&
	pass "so a restarted tmux server gets them back without being asked" ||
	fail "a fresh server was left without the settings: $out"

echo
if [ "$FAILED" -eq 0 ]; then
	echo "board-sessions: all checks passed"
else
	echo "board-sessions: $FAILED check(s) failed"
fi
exit "$((FAILED > 0))"
