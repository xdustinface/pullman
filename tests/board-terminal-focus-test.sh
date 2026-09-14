#!/usr/bin/env bash
# Guard that opening a session puts the caret in it.
#
# Opening a pull request is meant to land in its session, so the first thing
# typed reaches Claude. Two pieces of this file work against each other and only
# hold together on purpose:
#
#   - the opening burst hides `.xterm` (`visibility: hidden`) while it collects,
#     so a long scrollback is revealed already at the bottom rather than seen
#     scrolling past;
#   - the caret is placed on the first laid-out frame.
#
# `TERM.focus()` focuses xterm's helper textarea, and a textarea inside a
# `visibility: hidden` subtree cannot take focus: the call is accepted and does
# nothing. The burst is armed when the stream connects, which on a local server
# beats that frame — so the session rendered perfectly, the caret was never in
# it, and everything typed went to the page, where nothing reads it. It read as
# the board losing what you sent.
#
# So the focus attempt must report whether it worked, the caller must latch on
# that rather than on having tried, and the reveal must try again. Checked
# together because removing any one of them silently restores the fault.
#
# Run standalone:
#
#   bash scripts/tests/board-terminal-focus-test.sh
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"

# Takes a path so the guard can be run against a copy of a version known to be
# broken, which is the only way to know it catches anything.
HTML="${1:-scripts/board/web/index.html}"

status=0
fail() {
  printf 'FAIL: %s\n' "$1" >&2
  status=1
}

[[ -f $HTML ]] || { fail "$HTML is missing"; exit 1; }

# Fixed-string matching throughout: a script gets BSD grep, which has no -P.
grep -qF '.pvterm.loading .xterm { visibility: hidden; }' "$HTML" ||
  fail "the opening burst no longer hides .xterm — if that is deliberate, this guard and the visibility check in focusTerminal go with it"

grep -qF 'function focusTerminal()' "$HTML" ||
  fail "focusTerminal is gone; the caret is being placed without checking it can be taken"

grep -qF 'getComputedStyle(screen).visibility === "hidden"' "$HTML" ||
  fail "focusTerminal no longer refuses a hidden terminal, so it will silently fail during the opening burst"

grep -qF 'focused = focusTerminal()' "$HTML" ||
  fail "the mount latches focus on the attempt rather than on it having worked, so a refused first frame is never retried"

# The reveal is the first moment the terminal can take the caret at all, so it
# is where opening a session with any real scrollback actually lands it.
awk '/const reveal = \(\) => \{/,/\};/' "$HTML" | grep -qF 'focusTerminal();' ||
  fail "revealing the terminal no longer focuses it, so a session whose burst outlives the first frame opens with the caret nowhere"

# A bare focus call outside the helper would bypass every check above.
if grep -nF 'TERM.focus()' "$HTML" | grep -vF '`TERM.focus()`' | grep -qvF '  TERM.focus();'; then
  fail "TERM.focus() is called somewhere other than inside focusTerminal"
fi

if [[ $status -eq 0 ]]; then
  echo "OK: opening a session places the caret, and retries when the burst hid it"
fi
exit "$status"
