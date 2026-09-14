#!/usr/bin/env bash
# Guard that typed input is never discarded in silence.
#
# Keystrokes are queued and posted to the session one batch at a time. Most of
# that path already reports a failure, but two places used to empty the queue
# without a word: closing a terminal, and noticing mid-flush that the reader had
# moved on. What was typed was gone, the board looked perfectly healthy, and the
# only symptom was a reply that never came — from the reader's side, exactly
# like a slow session.
#
# That silence is also what made an unrelated fault cost an afternoon: "my
# message vanished" matched half a dozen causes and not one of them said so.
#
# Two things are checked:
#
#   1. Every place the queue is emptied either reports it or hands it on. The
#      count is asserted so a new silent drop has to come here and justify
#      itself rather than being added quietly.
#   2. A reconnect to the same session carries the queue across. A forced
#      re-mount is not the reader leaving, so input typed while the stream was
#      re-establishing must survive it — otherwise "reported" only means being
#      told what was lost.
#
# Run standalone:
#
#   bash scripts/tests/board-input-loss-test.sh
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# Takes a path so it can be pointed at a known-broken copy of the page. A guard
# that has never been seen to fail is a guard nobody has checked.
HTML="${1:-$ROOT/scripts/board/web/index.html}"

status=0
fail() {
  printf 'FAIL: %s\n' "$1" >&2
  status=1
}
pass() { printf '  ok  %s\n' "$1"; }

[[ -f $HTML ]] || { fail "$HTML is missing"; exit 1; }

# The two sanctioned places the queue is emptied, both accounted for:
#   - inside `dropTermQueue`, which toasts whenever there was anything to lose
#   - the give-up in the flush, which toasts unconditionally because the batch
#     it lost has already left the queue and would not be counted otherwise
# There used to be a third, a hand-over in `mountTerminal` that emptied the queue
# before tearing the terminal down and put it back afterwards. It is gone because
# a re-mount of the same session no longer tears anything down — and while it
# stood, a move to a *different* session emptied the queue on the way past, so
# `closeTerminal` found nothing to report and typed input went quietly.
# The declaration reads as an assignment too, so it is filtered out by name.
clears=$(grep -F 'TERM_QUEUE = [];' "$HTML" | grep -vcF 'let TERM_QUEUE' || true)
if [[ $clears -eq 2 ]]; then
  pass "the queue is emptied in exactly the 2 accounted-for places"
else
  fail "the queue is emptied in $clears places, expected 2 — a new one must either call dropTermQueue or report the loss itself"
fi

grep -qF 'function dropTermQueue(' "$HTML" ||
  fail "dropTermQueue is gone, so nothing reports discarded input"

# It has to actually say something, not just clear.
awk '/function dropTermQueue\(/,/^}/' "$HTML" | grep -qF 'toast(' ||
  fail "dropTermQueue no longer toasts, so a drop is silent again"

# Closing a terminal reports what it strands.
awk '/function closeTerminal\(\)/,/^}/' "$HTML" | grep -qF 'dropTermQueue(' ||
  fail "closeTerminal empties the queue without reporting it"

# So does giving up mid-flush because the reader moved on.
grep -qF 'dropTermQueue("the board moved to another session' "$HTML" ||
  fail "the flush drops the queue silently when the mounted session changed"

# A reconnect is not a departure: the terminal survives it, and with it the
# queue, the scrollback and everything already on screen. This is the one that
# matters most, because the loss it prevents is silent and large — a rebuilt
# terminal can only be refilled from the server's backlog, which holds a
# fraction of what xterm was showing, so the top of a long transcript simply
# stopped existing every time a button re-mounted the session.
awk '/function mountTerminal\(/,/^  closeTerminal\(\);/' "$HTML" |
  grep -qF 'if (TERM_SESSION === session && TERM) { attachTermStream(session, host)' ||
  fail "mountTerminal rebuilds the terminal on a re-mount of the same session, which throws away the reader's scrollback"

# And the replacement stream picks up where the last one stopped, or it repaints
# the backlog into a terminal that already shows it.
awk '/function attachTermStream\(/,/^}/' "$HTML" | grep -qF 'const from = TERM_CURSOR' ||
  fail "attachTermStream does not resume from where the last stream reached"

awk '/function attachTermStream\(/,/^}/' "$HTML" | grep -qF '&from=' ||
  fail "attachTermStream never asks the server to resume, so every re-attach repaints the whole backlog"

grep -qF 'if (ev.lastEventId) TERM_CURSOR = ev.lastEventId;' "$HTML" ||
  fail "nothing records how far the stream has served this terminal, so there is no position to resume from"

# A session replaced behind its name is a different pty, and its predecessor's
# output must not be left above the new one's.
awk '/function attachTermStream\(/,/^}/' "$HTML" | grep -qF 'TERM.reset()' ||
  fail "a stream that comes back from a different pty leaves the dead session's transcript on screen"

# The same rule in the other direction. Output arriving during the opening burst
# is collected rather than painted, and arming a fresh burst used to empty that
# collection — so a reconnect, which arms one, threw away bytes the server had
# already sent. Flushed first instead, because they belong to the stream that
# just ended and are the reader's history either way.
awk '/function termOpenArm\(/,/^}/' "$HTML" | grep -qF 'termOpenFlush();' ||
  fail "termOpenArm empties the collected burst without writing it, so a reconnect drops output the server already sent"

# Work in progress is brought back by opening the pull request, not by finding a
# button. A conversation left behind a button on a pull request the reader was
# working on ten minutes ago is the same silence as a dropped byte: the work is
# there, and nothing on screen says so.
grep -qF 'const revive = reviveOnOpen(ages);' "$HTML" ||
  fail "opening a pull request no longer brings a recent conversation back on its own"

# Bounded, or opening five pull requests leaves a Claude running behind each —
# which is exactly what openPRView refuses to do for new sessions.
grep -qF 'const REVIVE_WITHIN_SECONDS' "$HTML" ||
  fail "the revive-on-open window is gone, so any conversation however old is revived on sight"

# Most recently written wins. A preferred kind would bring back last week's
# review over the converge session running an hour ago.
awk '/function reviveOnOpen\(/,/^}/' "$HTML" | grep -qF 'ages[a.kind] - ages[b.kind]' ||
  fail "reviveOnOpen no longer picks the most recently written conversation"

if [[ $status -eq 0 ]]; then
  echo "OK: no path discards typed input without saying so"
fi
exit "$status"
