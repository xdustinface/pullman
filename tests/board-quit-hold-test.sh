#!/usr/bin/env bash
# Guard that ⌘Q has to be held, since quitting ends every live session. The
# Quit item has no key equivalent, a local monitor watches for ⌘Q, and the hold
# is measured from the key's state because macOS withholds key-up while Command
# is down. Reads the source and builds nothing.
set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

RS="$PKG/shell/tauri/src/macos.rs"
JS="$PKG/shell/tauri/src/quit-hold.js"

for f in "$RS" "$JS"; do
  [[ -f $f ]] || { fail "$f is missing"; finish; }
done

grep -qF 'PredefinedMenuItem::quit' "$RS" &&
  fail "the menu uses the predefined Quit item, which binds ⌘Q and quits on the way down, before any hold"
grep -qF 'action(QUIT, &format!("Quit {name}"), None)' "$RS" ||
  fail "the Quit item has a shortcut, or is gone"
grep -qF 'const REQUIRED: Duration = Duration::from_millis(900);' "$RS" ||
  fail "the hold duration moved; if that is deliberate, move it here too"
grep -qF 'if h.counting {' "$RS" ||
  fail "a second press during a live hold restarts it, so the hold cannot be reached by holding"
grep -qF 'h.generation != generation' "$RS" ||
  fail "a replaced hold keeps ticking beside its successor"
grep -qF 'addLocalMonitorForEventsMatchingMask' "$RS" ||
  fail "nothing watches for ⌘Q, so the shortcut does nothing at all"
grep -qF 'CGEventSourceKeyState' "$RS" ||
  fail "the hold does not read the key's own state, so it cannot tell a hold from a press while Command is down"
grep -qF 'NSEventType::FlagsChanged' "$RS" ||
  fail "releasing Command does not cancel the hold"
grep -qF 'isARepeat' "$RS" ||
  fail "auto-repeat is not filtered, so holding ⌘Q restarts the hold instead of continuing it"
awk '/warn\(\) \{/' "$JS" | contains -F 'Keep ⌘Q held to quit' ||
  fail "a quick press does not explain itself, so ⌘Q looks like a shortcut that does nothing"
grep -qF 'pointerEvents: "none"' "$JS" ||
  fail "the progress strip can take the press, which ends the hold it is drawing"

[ "$FAILURES" -eq 0 ] && pass "⌘Q is held, measured from the key, and explains a tap"
finish
