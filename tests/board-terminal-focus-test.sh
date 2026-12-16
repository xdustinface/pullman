#!/usr/bin/env bash
# Guard that opening a session puts the caret in it. The opening burst hides
# `.xterm`, and a hidden textarea silently refuses focus, so the focus attempt
# reports whether it worked, the mount latches on success, and the reveal
# tries again.
set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# Takes a path so the guard can be run against a known-broken copy.
HTML="${1:-$PAGE_SRC}"

[[ -f $HTML ]] || { fail "$HTML is missing"; finish; }

grep -qF '.pvterm.loading .xterm { visibility: hidden; }' "$HTML" ||
  fail "the opening burst does not hide .xterm. If that is deliberate, this guard and the visibility check in focusTerminal go with it"

# The board restyles xterm's own elements, so each class it names has to exist in the
# vendored xterm's stylesheet or script. A rename in an upgrade would otherwise drop the
# styling silently.
for class in $(grep -o '^\.pvterm [^{]*' "$PKG/web/board.css" | grep -o '\.xterm[a-z-]*\|\.scrollbar\|\.slider' | sort -u); do
  grep -qF -- "$class" "$PKG/web/vendor/xterm.css" "$PKG/web/vendor/xterm.js" ||
    fail "board.css styles $class, which the vendored xterm no longer has"
done

# The thumb is held in sight only while there is scrollback. xterm leaves a faded
# scrollbar marked `invisible fade` once the content fits again, so that class alone
# would paint a full-height thumb that scrolls nothing.
grep -qF '.pvterm.scrolls .xterm-scrollable-element > .scrollbar.vertical.invisible { opacity: 1;' "$PKG/web/board.css" ||
  fail "the scrollbar's thumb is not held in sight by the terminal's scrollback"
if have node "the scrollbar marking cannot be driven"; then
  OUT=$(page_js - 2>&1 <<'JS'
const handlers = [];
const buffer = { active: { baseY: 0 } };
Terminal = class {
  constructor() { this.options = {}; this.parser = { registerOscHandler() {} }; this.buffer = buffer; }
  loadAddon() {} registerLinkProvider() {} open() {} onData() {} dispose() {}
  attachCustomKeyEventHandler() {}
  onScroll(fn) { handlers.push(fn); } onWriteParsed(fn) { handlers.push(fn); } onResize(fn) { handlers.push(fn); }
};
requestAnimationFrame = () => {};
fillTermHistory = () => new Promise(() => {});
mountTerminal("s1");
const host = el("pv-term");
const scrolls = () => host.classList.contains("scrolls");
const follows = handlers.map(fn => {
  buffer.active.baseY = 5; fn(); const on = scrolls();
  buffer.active.baseY = 0; fn(); return on && !scrolls();
});
console.log("follows", handlers.length, ...follows);
buffer.active.baseY = 5; handlers[0](); closeTerminal();
console.log("closed", scrolls());
JS
  )
  printf '%s\n' "$OUT" | contains -xF "follows 3 true true true" ||
    fail "the terminal does not mark scrollback on each scroll, write and resize: $OUT"
  printf '%s\n' "$OUT" | contains -xF "closed false" ||
    fail "closing the terminal leaves the box marked as scrolling: $OUT"
fi

grep -qF 'function focusTerminal()' "$HTML" ||
  fail "focusTerminal is gone; the caret is being placed without checking it can be taken"

grep -qF 'getComputedStyle(screen).visibility === "hidden"' "$HTML" ||
  fail "focusTerminal does not refuse a hidden terminal, so it will silently fail during the opening burst"

grep -qF 'focused = focusTerminal()' "$HTML" ||
  fail "the mount latches focus on the attempt rather than on it having worked, so a refused first frame is never retried"

awk '/const reveal = \(\) => \{/,/\};/' "$HTML" | contains -F 'focusTerminal();' ||
  fail "revealing the terminal does not focus it, so a session whose burst outlives the first frame opens with the caret nowhere"

grep -qxF 'window.addEventListener("focus", focusSession);' "$HTML" ||
  fail "bringing the window to the front does not put the caret in the open session"

if grep -nF 'TERM.focus()' "$HTML" | grep -vF '`TERM.focus()`' | contains -vF '  TERM.focus();'; then
  fail "TERM.focus() is called somewhere other than inside focusTerminal"
fi

[ "$FAILURES" -eq 0 ] && pass "opening a session places the caret, and retries when the burst hid it"
finish
