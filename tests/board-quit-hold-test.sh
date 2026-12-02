#!/usr/bin/env bash
# Guard that ⌘Q has to be held, since quitting ends every live session. The
# Quit item has no key equivalent, a local monitor watches for ⌘Q, and the hold
# is measured from the key's state because macOS withholds key-up while Command
# is down. Reads the source and builds nothing.
set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

SRC="$BOARD/shell/BoardShell.swift"

[[ -f $SRC ]] || { fail "$SRC is missing"; finish; }

# A menu shortcut quits on the way down, before any hold.
grep -qF 'keyEquivalent: "q"' "$SRC" &&
  fail "the Quit menu item binds ⌘Q, so it quits on the way down and the hold is never reached"

grep -qF 'private final class QuitHold' "$SRC" ||
  fail "QuitHold is gone; ⌘Q has nothing to hold"

grep -qF 'static let required: TimeInterval = 0.9' "$SRC" ||
  fail "the hold duration moved; if that is deliberate, move it here too"

# A press while the last hold winds down starts a fresh one.
grep -qF 'if hold.isCounting { return }' "$SRC" ||
  fail "a second press during a live hold restarts it, so the hold cannot be reached by holding"

grep -qF 'hold.abort()' "$SRC" ||
  fail "a hold winding down is not replaced, so ⌘Q is dead until its animation ends"

grep -qF 'if self?.quitHold === hold { self?.quitHold = nil }' "$SRC" ||
  fail "a replaced hold clears its successor when it finishes"

grep -qF 'addLocalMonitorForEvents' "$SRC" ||
  fail "nothing watches for ⌘Q, so the shortcut does nothing at all"

grep -qF 'CGEventSource.keyState' "$SRC" ||
  fail "the hold does not read the key's own state, so it cannot tell a hold from a press while Command is down"

# AppKit leaves the default run-loop mode while a key is held, so the timer
# runs in the common modes.
grep -qF 'RunLoop.main.add(ticking, forMode: .common)' "$SRC" ||
  fail "the hold's timer is not on the run loop's common modes, so it stops firing while the key is held"

# Matches the call, not a mention of it in a comment.
grep -qF 'Timer.scheduledTimer(' "$SRC" &&
  fail "the hold uses Timer.scheduledTimer(), which installs in the default run-loop mode only"

grep -qF '.flagsChanged' "$SRC" ||
  fail "releasing Command does not cancel the hold"

grep -qF 'event.isARepeat' "$SRC" ||
  fail "auto-repeat is not filtered, so holding ⌘Q restarts the hold instead of continuing it"

awk '/private func warn\(\)/,/^    \}/' "$SRC" | contains -F 'label.stringValue' ||
  fail "a quick press does not explain itself, so ⌘Q looks like a shortcut that does nothing"

# The panel never takes focus, which would end the hold it draws.
grep -qF 'nonactivatingPanel' "$SRC" ||
  fail "the progress panel can take focus, which ends the hold it is drawing"

[ "$FAILURES" -eq 0 ] && pass "⌘Q is held, measured from the key, and explains a tap"
finish
