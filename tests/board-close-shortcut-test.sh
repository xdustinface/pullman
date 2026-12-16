#!/usr/bin/env bash
# Guard that ⌘W closes the view in front and can never close the board. The
# page claims it on the meta key alone (Ctrl-W deletes a word in the terminal),
# the chain has no entry for the board, the terminal holds it back from the
# program, and the native shell binds no ⌘W of its own.
set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

HTML="$PAGE_SRC"
TAURI_SRC="$PKG/shell/tauri/src/macos.rs"

for f in "$HTML" "$TAURI_SRC"; do
  [[ -f $f ]] || { fail "$f is missing"; finish; }
done

grep -qF '{ id: "close", label: "Close the open view", where: "Anywhere", keys: "meta+w",' "$PKG/web/js/keys.js" ||
  fail "close is not ⌘W alone by default in the keymap, so Ctrl-W, delete-word in the terminal, could close a view"

grep -A2 'id="pv-runner"' "$HTML" | contains 'class="rbtn pvclose" data-pv="close" aria-label="Close" data-keytitle="close Close"' &&
  grep -A3 'id="pv-runner"' "$HTML" | contains -F '</div>' ||
  fail "the pull request view's top bar does not end with its × close button"
grep -qF 'pvback' "$HTML" "$PKG/web/board.css" &&
  fail "the pull request view still has a Board button at its left"

if have node "the close chain cannot be driven"; then
  OUT=$(page_js - 2>&1 <<'JS'
const views = ["panel-machine", "issuedlg", "compose", "catdim", "trashdim", "closeddim", "palette", "settings", "runner", "issueview", "prview"];
const shut = () => views.forEach(id => { el(id).hidden = true; });
const closed = [];
closePalette = () => closed.push("palette");
closeRunner = () => closed.push("runner");
closePRView = () => closed.push("prview");
closeSettings = () => closed.push("settings");
closeIssue = () => closed.push("issueview");
for (const id of ["palette", "settings", "runner", "issueview", "prview"]) { shut(); el(id).hidden = false; closeInnermostView(); }
shut(); el("palette").hidden = false; el("prview").hidden = false; closeInnermostView();
console.log("closed", closed.join(" "));
shut(); el("panel-machine").hidden = false; el("prview").hidden = false; closed.length = 0; closeInnermostView();
console.log("drawer", el("panel-machine").hidden, closed.length);
console.log("ctrl", shortcutIs("close", { key: "w", code: "KeyW", ctrlKey: true }),
  shortcutIs("close", { key: "w", code: "KeyW", metaKey: true }));
shut(); closed.length = 0; closeInnermostView(); console.log("board", closed.length);
JS
)
  printf '%s\n' "$OUT" | contains -xF "closed palette settings runner issueview prview palette" ||
    fail "the close chain does not shut each view, innermost first: $OUT"
  printf '%s\n' "$OUT" | contains -xF "drawer false 1" ||
    fail "close shuts the machine drawer under the pull request view rather than the view in front of it: $OUT"
  printf '%s\n' "$OUT" | contains -xF "ctrl false true" ||
    fail "close answers Ctrl-W, which is delete-word-backwards in the terminal: $OUT"
  printf '%s\n' "$OUT" | contains -xF "board 0" ||
    fail "close with nothing open does something, where it must leave the board alone: $OUT"

  # The terminal's own key handler, driven as xterm would call it. `true` lets the
  # session have the press, `false` holds it back for the board.
  OUT=$(page_js - 2>&1 <<'JS'
let onKey = null;
Terminal = class {
  constructor() { this.options = {}; this.parser = { registerOscHandler() {} }; }
  loadAddon() {} registerLinkProvider() {} open() {} onData() {} dispose() {}
  onScroll() {} onWriteParsed() {} onResize() {}
  attachCustomKeyEventHandler(fn) { onKey = fn; }
};
requestAnimationFrame = () => {};
fillTermHistory = () => new Promise(() => {});
mountTerminal("s1");
const press = (mods, key) => onKey({ type: "keydown", key, code: "Key" + key.toUpperCase(),
  preventDefault() {}, ctrlKey: mods.includes("ctrl"), altKey: mods.includes("alt"),
  shiftKey: false, metaKey: mods.includes("meta") });
console.log("default", press("meta", "w"), press("ctrl", "w"), press("alt", "w"));
boardSetting = key => key === "keys" ? { close: "alt+w" } : undefined;
console.log("alt", press("alt", "w"), press("alt", "b"), press("ctrl", "w"));
JS
)
  printf '%s\n' "$OUT" | contains -xF "default false true true" ||
    fail "the terminal does not hold ⌘W back for the board, or keeps Ctrl-W or an unbound Alt key from the session: $OUT"
  printf '%s\n' "$OUT" | contains -xF "alt false true true" ||
    fail "the terminal does not hold the board's ⌘ or Alt shortcuts back, so Close moved to Alt+W is typed into the session too: $OUT"
fi

grep -qF 'window.close' "$HTML" &&
  fail "the page closes its own window somewhere; ⌘W must only ever close a view"

grep -qE '(Cmd|CmdOrCtrl|Super)\+W"' "$TAURI_SRC" &&
  fail "$TAURI_SRC binds ⌘W in the menu bar, which takes it from the page and closes the board window"

grep -qF 'close_window' "$TAURI_SRC" &&
  fail "$TAURI_SRC has a Close item, but the board window is meant to be closed by quitting, not by ⌘W"

[ "$FAILURES" -eq 0 ] && pass "⌘W closes the innermost view, never the board"
finish
