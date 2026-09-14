#!/usr/bin/env bash
# Guard that ⌘W closes the view in front and can never close the board.
#
# Three things have to stay true together, and each fails silently on its own:
#
#   1. The page claims ⌘W on the meta key alone. Every other shortcut here takes
#      either modifier, but Ctrl-W is delete-word-backwards in every readline
#      prompt — claiming it would break editing inside the terminals this board
#      exists to drive, and it would break them only while typing, which is the
#      worst place to find out.
#   2. The chain closes the innermost open thing and has no entry for the board.
#      That absence is the guarantee, not a guard: with nothing left to close the
#      key does nothing.
#   3. The terminal holds ⌘W back from the program, so it closes the view rather
#      than being typed into Claude.
#
# And the native shell must define no ⌘W of its own. It has no Close item today,
# which is what leaves the key free for the page. Adding a standard Window menu
# later would bind ⌘W to `performClose:` and shut the whole board — the exact
# thing the page's chain is careful never to do.
#
# Run standalone:
#
#   bash scripts/tests/board-close-shortcut-test.sh
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"

HTML="scripts/board/web/index.html"
SHELL_SRC="scripts/board/shell/BoardShell.swift"

status=0
fail() {
  printf 'FAIL: %s\n' "$1" >&2
  status=1
}

for f in "$HTML" "$SHELL_SRC"; do
  [[ -f $f ]] || { fail "$f is missing"; exit 1; }
done

# Fixed strings throughout: a script gets BSD grep, which has no -P.
COND='ev.metaKey && !ev.ctrlKey && !ev.altKey && ev.key.toLowerCase() === "w"'

# Twice: once in the page's keydown chain, once holding it back from the pty.
hits=$(grep -cF "$COND" "$HTML" || true)
[[ $hits -ge 2 ]] ||
  fail "⌘W is bound $hits time(s); it needs the page's chain and the terminal's hold-back, or it is typed into Claude instead of closing the view"

grep -qF 'ev.metaKey || ev.ctrlKey) && ev.key.toLowerCase() === "w"' "$HTML" &&
  fail "⌘W also accepts Ctrl-W, which is delete-word-backwards in the terminal"

# The chain, in the block that follows the binding: innermost first, ending at
# the pull request view, with the board itself deliberately absent.
chain=$(grep -A 8 -F "$COND" "$HTML" | head -20)
for fn in closePalette closeRunner closePRView; do
  printf '%s' "$chain" | grep -qF "$fn" ||
    fail "the ⌘W chain never calls $fn, so that view cannot be closed with it"
done

grep -qF 'window.close' "$HTML" &&
  fail "the page closes its own window somewhere; ⌘W must only ever close a view"

# The shell leaves the key alone. Both halves matter: a Close item bound to any
# key would shut the window, and one bound to "w" would take it from the page.
grep -qF 'keyEquivalent: "w"' "$SHELL_SRC" &&
  fail "$SHELL_SRC binds ⌘W in the menu bar, which takes it from the page and closes the board window"

grep -qF 'performClose' "$SHELL_SRC" &&
  fail "$SHELL_SRC gained a Close item; the board window is meant to be closed by quitting, not by ⌘W"

if [[ $status -eq 0 ]]; then
  echo "OK: ⌘W closes the innermost view, never the board"
fi
exit "$status"
