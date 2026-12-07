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

grep -qF '{ id: "close", label: "Close the open view", where: "Anywhere", keys: "meta+w",' "$PKG/web/js/keys.js" ||
  fail "close is not ⌘W alone by default in the keymap, so Ctrl-W, delete-word in the terminal, could close a view"

grep -qF 'if (ev.metaKey && KEYMAP.some(s => !s.field && shortcutIs(s.id, ev, s.id === "undo"))) {' \
  "$PKG/web/js/terminal.js" ||
  fail "the terminal does not hold the board's ⌘ shortcuts back, so ⌘W is typed into the session instead of closing the view"

if have node "the close chain cannot be driven"; then
  OUT=$(page_js - 2>&1 <<'JS'
const views = ["compose", "trashdim", "closeddim", "palette", "settings", "runner", "prview"];
const shut = () => views.forEach(id => { el(id).hidden = true; });
const closed = [];
closePalette = () => closed.push("palette");
closeRunner = () => closed.push("runner");
closePRView = () => closed.push("prview");
closeSettings = () => closed.push("settings");
for (const id of ["palette", "settings", "runner", "prview"]) { shut(); el(id).hidden = false; closeInnermostView(); }
shut(); el("palette").hidden = false; el("prview").hidden = false; closeInnermostView();
console.log("closed", closed.join(" "));
console.log("ctrl", shortcutIs("close", { key: "w", code: "KeyW", ctrlKey: true }),
  shortcutIs("close", { key: "w", code: "KeyW", metaKey: true }));
shut(); closed.length = 0; closeInnermostView(); console.log("board", closed.length);
JS
)
  printf '%s\n' "$OUT" | contains -xF "closed palette settings runner prview palette" ||
    fail "the close chain does not shut each view, innermost first: $OUT"
  printf '%s\n' "$OUT" | contains -xF "ctrl false true" ||
    fail "close answers Ctrl-W, which is delete-word-backwards in the terminal: $OUT"
  printf '%s\n' "$OUT" | contains -xF "board 0" ||
    fail "close with nothing open does something, where it must leave the board alone: $OUT"
fi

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
