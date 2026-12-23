#!/usr/bin/env bash
# Guard that typed input is never discarded in silence: every place the queue
# is emptied reports it, and a reconnect to the same session keeps the queue.
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# Takes a path so it can be pointed at a known-broken copy of the page.
HTML="${1:-$PAGE_SRC}"

[[ -f $HTML ]] || { fail "$HTML is missing"; finish; }

# The queue is emptied in `dropTermQueue`, which reports it, and in the flush's
# give-up, which reports the batch it lost. A new place must report too.
clears=$(grep -F 'TERM_QUEUE = [];' "$HTML" | grep -vcF 'let TERM_QUEUE' || true)
if [[ $clears -eq 2 ]]; then
  pass "the queue is emptied in exactly the 2 accounted-for places"
else
  fail "the queue is emptied in $clears places, expected 2 — a new one must either call dropTermQueue or report the loss itself"
fi

grep -qF 'function dropTermQueue(' "$HTML" ||
  fail "dropTermQueue is gone, so nothing reports discarded input"

awk '/function dropTermQueue\(/,/^}/' "$HTML" | contains -F 'toast(' ||
  fail "dropTermQueue does not toast, so a drop is silent"

awk '/function closeTerminal\(\)/,/^}/' "$HTML" | contains -F 'dropTermQueue(' ||
  fail "closeTerminal empties the queue without reporting it"

grep -qF 'dropTermQueue("the board moved to another session' "$HTML" ||
  fail "the flush drops the queue silently when the mounted session changed"

# A re-mount of the same session keeps the terminal, its queue and its
# scrollback. The server's backlog holds only part of what xterm shows.
awk '/function mountTerminal\(/,/^  closeTerminal\(\);/' "$HTML" |
  grep -qF 'if (TERM_SESSION === session && TERM) { attachTermStream(session, host)' ||
  fail "mountTerminal rebuilds the terminal on a re-mount of the same session, which throws away the reader's scrollback"

# The new stream resumes where the last one stopped.
awk '/function attachTermStream\(/,/^}/' "$HTML" | contains -F 'const from = TERM_CURSOR' ||
  fail "attachTermStream does not resume from where the last stream reached"

awk '/function attachTermStream\(/,/^}/' "$HTML" | contains -F '&from=' ||
  fail "attachTermStream never asks the server to resume, so every re-attach repaints the whole backlog"

grep -qF 'if (ev.lastEventId) TERM_CURSOR = ev.lastEventId;' "$HTML" ||
  fail "nothing records how far the stream has served this terminal, so there is no position to resume from"

awk '/function attachTermStream\(/,/^}/' "$HTML" | contains -F 'TERM.reset()' ||
  fail "a stream that comes back from a different pty leaves the dead session's transcript on screen"

# Output collected during an opening burst is written before a new burst is armed.
awk '/function termOpenArm\(/,/^}/' "$HTML" | contains -F 'termOpenFlush();' ||
  fail "termOpenArm empties the collected burst without writing it, so a reconnect drops output the server already sent"

# Opening a pull request brings its recent conversation back on its own.
grep -qF 'const revive = paused ? null : reviveOnOpen(ages);' "$HTML" ||
  fail "opening a pull request does not bring a recent conversation back on its own"

# Bounded in age, or every open would leave a Claude running behind it.
grep -qF 'const REVIVE_WITHIN_SECONDS' "$HTML" ||
  fail "the revive-on-open window is gone, so any conversation however old is revived on sight"

# The most recently written conversation wins over any preferred kind.
awk '/function newestSaved\(/,/^}/' "$HTML" | contains -F 'ages[a.kind] - ages[b.kind]' ||
  fail "newestSaved does not pick the most recently written conversation"

[ "$FAILURES" -eq 0 ] && pass "no path discards typed input without saying so"
finish
