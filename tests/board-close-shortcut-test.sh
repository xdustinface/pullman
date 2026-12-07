#!/usr/bin/env bash
# Guard that ⌘W closes the view in front and can never close the board. The
# page claims it on the meta key alone (Ctrl-W deletes a word in the terminal),
# the chain has no entry for the board, the terminal holds it back from the
# program, and the native shell binds no ⌘W of its own.
set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

HTML="$PAGE_SRC"
SHELL_SRC="$PKG/shell/BoardShell.swift"
TAURI_SRC="$PKG/shell/tauri/src/macos.rs"

for f in "$HTML" "$SHELL_SRC" "$TAURI_SRC"; do
  [[ -f $f ]] || { fail "$f is missing"; finish; }
done

COND='ev.metaKey && !ev.ctrlKey && !ev.altKey && ev.key.toLowerCase() === "w"'

hits=$(grep -cF "$COND" "$HTML" || true)
[[ $hits -ge 2 ]] ||
  fail "⌘W is bound $hits time(s); it needs the page's chain and the terminal's hold-back, or it is typed into Claude instead of closing the view"

grep -qF 'ev.metaKey || ev.ctrlKey) && ev.key.toLowerCase() === "w"' "$HTML" &&
  fail "⌘W also accepts Ctrl-W, which is delete-word-backwards in the terminal"

# The chain closes the innermost view first and ends at the pull request view.
chain=$(grep -A 8 -F "$COND" "$HTML" | head -20)
for fn in closePalette closeRunner closePRView; do
  printf '%s' "$chain" | contains -F "$fn" ||
    fail "the ⌘W chain never calls $fn, so that view cannot be closed with it"
done

grep -qF 'window.close' "$HTML" &&
  fail "the page closes its own window somewhere; ⌘W must only ever close a view"

grep -qF 'keyEquivalent: "w"' "$SHELL_SRC" &&
  fail "$SHELL_SRC binds ⌘W in the menu bar, which takes it from the page and closes the board window"

grep -qF 'performClose' "$SHELL_SRC" &&
  fail "$SHELL_SRC has a Close item, but the board window is meant to be closed by quitting, not by ⌘W"

grep -qE '(Cmd|CmdOrCtrl|Super)\+W"' "$TAURI_SRC" &&
  fail "$TAURI_SRC binds ⌘W in the menu bar, which takes it from the page and closes the board window"

grep -qF 'close_window' "$TAURI_SRC" &&
  fail "$TAURI_SRC has a Close item, but the board window is meant to be closed by quitting, not by ⌘W"

[ "$FAILURES" -eq 0 ] && pass "⌘W closes the innermost view, never the board"
finish
