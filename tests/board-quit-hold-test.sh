#!/usr/bin/env bash
# Guard that ⌘Q has to be held, and that the pieces making that possible stay.
#
# The board is a window full of live sessions and quitting takes every one of
# them down. ⌘Q sits one key from ⌘W, which closes a view, so the slip is easy
# and expensive. It therefore requires a two-second hold.
#
# Four things have to hold together, and three of them fail silently:
#
#   1. The Quit menu item carries no key equivalent. A menu shortcut is delivered
#      once, on the way down, and quits there and then — restoring it would make
#      the hold unreachable while leaving all of its code in place, so nothing
#      would look wrong.
#   2. ⌘Q is watched for with a local monitor instead.
#   3. The hold is measured from the key's own state, not from key-up. macOS does
#      not deliver key-up while Command is held, so a release-driven hold would
#      wait for an event that never arrives and quit on every press.
#   4. Letting go of Command cancels, since that release *is* delivered.
#
# Reads the source and builds nothing. Run standalone:
#
#   bash scripts/tests/board-quit-hold-test.sh
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"

SRC="scripts/board/shell/BoardShell.swift"

status=0
fail() {
  printf 'FAIL: %s\n' "$1" >&2
  status=1
}

[[ -f $SRC ]] || { fail "$SRC is missing"; exit 1; }

# The one that would undo everything else without looking broken.
grep -qF 'keyEquivalent: "q"' "$SRC" &&
  fail "the Quit menu item binds ⌘Q again, so it quits on the way down and the hold is never reached"

grep -qF 'private final class QuitHold' "$SRC" ||
  fail "QuitHold is gone; ⌘Q has nothing to hold"

grep -qF 'static let required: TimeInterval = 0.9' "$SRC" ||
  fail "the hold duration moved; if that is deliberate, move it here too"

# Pressing again while the last one is winding down must start a fresh hold.
# Swallowed instead, ⌘Q reads as ignored for as long as somebody else's
# animation lasts, which is the one thing a shortcut must never do.
grep -qF 'if hold.isCounting { return }' "$SRC" ||
  fail "a second press during a live hold restarts it, so the hold cannot be reached by holding"

grep -qF 'hold.abort()' "$SRC" ||
  fail "a hold winding down is not replaced, so ⌘Q is dead until its animation ends"

grep -qF 'if self?.quitHold === hold { self?.quitHold = nil }' "$SRC" ||
  fail "a replaced hold clears its successor when it finishes"

grep -qF 'addLocalMonitorForEvents' "$SRC" ||
  fail "nothing watches for ⌘Q, so the shortcut does nothing at all"

# Measured from the key, not from an event macOS withholds.
grep -qF 'CGEventSource.keyState' "$SRC" ||
  fail "the hold no longer reads the key's own state, so it cannot tell a hold from a press while Command is down"

# The timing only works if the timer runs while a key is held, and that is
# precisely when AppKit leaves the run loop's default mode. `Timer.scheduledTimer`
# installs in the default mode alone, so the bar stalls part-filled and the hold
# is felt as far longer than the two seconds it asks for.
grep -qF 'RunLoop.main.add(ticking, forMode: .common)' "$SRC" ||
  fail "the hold's timer is not on the run loop's common modes, so it stops firing while the key is held"

# The call, not the word: the comment above the fix names it too, and matching
# that would fail on the very source that gets this right.
grep -qF 'Timer.scheduledTimer(' "$SRC" &&
  fail "the hold uses Timer.scheduledTimer(), which installs in the default run-loop mode only"

grep -qF '.flagsChanged' "$SRC" ||
  fail "releasing Command no longer cancels the hold"

# Auto-repeat is one press held, not a second press.
grep -qF 'event.isARepeat' "$SRC" ||
  fail "auto-repeat is not filtered, so holding ⌘Q restarts the hold instead of continuing it"

# A tap has to say why nothing happened, or ⌘Q reads as broken.
awk '/private func warn\(\)/,/^    \}/' "$SRC" | grep -qF 'label.stringValue' ||
  fail "a quick press no longer explains itself, so ⌘Q looks like a shortcut that does nothing"

# The panel must never take focus: the key being held belongs to the window
# underneath, and stealing first responder would end the hold by appearing.
grep -qF 'nonactivatingPanel' "$SRC" ||
  fail "the progress panel can take focus, which ends the hold it is drawing"

if [[ $status -eq 0 ]]; then
  echo "OK: ⌘Q is held, measured from the key, and explains a tap"
fi
exit "$status"
