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

# A new terminal stays hidden while its history loads, and the history is written with
# the stream's replay in one write, so the reader never watches it scroll past.
if have node "the opening of a terminal cannot be driven"; then
  OUT=$(page_js - 2>&1 <<'JS'
const writes = [];
Terminal = class {
  constructor() { this.options = {}; this.modes = {}; this.parser = { registerOscHandler() {} }; this.buffer = { active: { baseY: 0 } }; }
  loadAddon() {} registerLinkProvider() {} open() {} onData() {} dispose() {} focus() {}
  attachCustomKeyEventHandler() {} onScroll() {} onWriteParsed() {} onResize() {} reset() {} scrollToBottom() {}
  write(data, done) { writes.push(typeof data === "string" ? data : new TextDecoder().decode(data)); if (done) done(); }
};
requestAnimationFrame = () => {};
const streams = [];
EventSource = class { constructor(url) { this.url = url; this.readyState = 0; streams.push(this); } addEventListener(type, fn) { this[type] = fn; } close() { this.readyState = 2; } };
EventSource.CLOSED = 2;
let history = null;
fetch = url => url.includes("term/history")
  ? new Promise(done => { history = () => done({ ok: true, headers: { get: () => null }, arrayBuffer: async () => new TextEncoder().encode("past\r\n").buffer }); })
  : Promise.resolve({ ok: true, json: async () => ({}) });
const later = ms => new Promise(done => setTimeout(done, ms));
const host = el("pv-term");
const hidden = () => host.classList.contains("loading");
const send = (stream, text) => stream.onmessage({ data: btoa(text), lastEventId: "" });
(async () => {
  mountTerminal("s1");
  console.log("mounted", hidden(), writes.length);
  history();
  await later(5);
  const stream = streams[0];
  console.log("history", hidden(), writes.length, !!stream);
  stream.onopen();
  send(stream, "screen");
  console.log("opened", hidden(), writes.length);
  await later(TERM_OPEN_QUIET_MS + 50);
  console.log("revealed", hidden(), JSON.stringify(writes));
  writes.length = 0;
  stream.onopen();
  send(stream, "again");
  stream.onopen();
  console.log("reconnect", JSON.stringify(writes));
  closeTerminal();
  for (const state of [2, 0]) {
    writes.length = 0;
    mountTerminal("s2");
    history();
    await later(5);
    const failing = streams[streams.length - 1];
    failing.readyState = state;
    failing.onerror();
    console.log("failed", state, hidden(), JSON.stringify(writes));
    closeTerminal();
  }
  // An agent just launched in the terminal: the shell speaks first, and the agent much later.
  fetch = async () => ({ ok: true, headers: { get: () => null }, arrayBuffer: async () => new ArrayBuffer(0) });
  const hello = (stream, epoch) => stream.backend({ data: JSON.stringify({ epoch, launched: true }) });
  const loaders = () => host.children.filter(c => c.className === "pvmove").length;
  const starting = async () => {
    writes.length = 0;
    mountTerminal("s4", true);
    await later(5);
    const launched = streams[streams.length - 1];
    launched.onopen();
    hello(launched, "a");
    send(launched, "$ claude");
    return launched;
  };
  const launched = await starting();
  await later(TERM_START_QUIET_MS + 50);
  console.log("shell", hidden(), loaders());
  launched.onopen();
  await later(5);
  console.log("reconnected", hidden());
  TERM.modes.sendFocusMode = true;
  send(launched, "agent");
  await later(TERM_OPEN_QUIET_MS + 50);
  console.log("agent up", hidden());
  await later(TERM_START_QUIET_MS);
  console.log("agent drawn", hidden(), loaders(), JSON.stringify(writes));
  // A launch under the same name, such as a new review, reuses the open terminal.
  TERM_CURSOR = "a:9";
  TERM.reset = () => { TERM.modes = {}; };
  mountTerminal("s4", true);
  const again = streams[streams.length - 1];
  again.onopen();
  hello(again, "b");
  send(again, "$ claude");
  await later(TERM_START_QUIET_MS + 50);
  console.log("launched again", again !== launched, hidden());
  // An agent that works on its prompt at once keeps printing.
  TERM.modes.sendFocusMode = true;
  const working = setInterval(() => send(again, "."), 50);
  await later(TERM_OPEN_CAP_MS + 200);
  clearInterval(working);
  console.log("working agent", hidden(), loaders());
  closeTerminal();
  const timeout = setTimeout, caps = [];
  setTimeout = (fn, ms) => ms === TERM_START_CAP_MS ? caps.push(fn) : timeout(fn, ms);
  await starting();
  setTimeout = timeout;
  console.log("failed launch", hidden(), caps.length);
  caps[0]();
  console.log("gave up", hidden(), JSON.stringify(writes));
  closeTerminal();
  const opened = streams.length;
  fetch = async () => ({ ok: false, json: async () => ({ error: "that session runs in the agent view", view: "agent", agent: "codex" }) });
  mountAgentSession = session => { closeTerminal(); console.log("moved", session, AGENT_SESSIONS[session].agent); };
  writes.length = 0;
  mountTerminal("s3");
  await later(5);
  console.log("refused", streams.length - opened, JSON.stringify(writes));
})();
JS
  )
  for want in "shell true 1" "reconnected true" "agent up true" 'agent drawn false 0 ["$ claude","agent"]' \
    "launched again true true" "working agent false 0" \
    "failed launch true 1" 'gave up false ["$ claude"]'; do
    printf '%s\n' "$OUT" | contains -xF "$want" ||
      fail "a terminal does not stay hidden until the agent launched in it has drawn (wanted '$want'): $OUT"
  done
  for want in "moved s3 codex" "refused 0 []"; do
    printf '%s\n' "$OUT" | contains -xF "$want" ||
      fail "a terminal refused for an agent session does not move to the agent view (wanted '$want'): $OUT"
  done
  for want in "mounted true 0" "history true 0 true" "opened true 0" 'revealed false ["past\r\nscreen"]' 'reconnect ["again"]'; do
    printf '%s\n' "$OUT" | contains -xF "$want" ||
      fail "a new terminal does not hold its history for the opening burst (wanted '$want'): $OUT"
  done
  printf '%s\n' "$OUT" | contains -xF 'failed 2 false ["past\r\n","\r\n\u001b[2m— this session has ended —\u001b[0m\r\n"]' ||
    fail "a stream that ends before it opens leaves the history hidden: $OUT"
  printf '%s\n' "$OUT" | contains -xF 'failed 0 false ["past\r\n"]' ||
    fail "a stream that fails before it opens and retries leaves the history hidden: $OUT"
fi

grep -qF 'function focusTerminal()' "$HTML" ||
  fail "focusTerminal is gone; the caret is being placed without checking it can be taken"

grep -qF 'getComputedStyle(screen).visibility === "hidden"' "$HTML" ||
  fail "focusTerminal does not refuse a hidden terminal, so it will silently fail during the opening burst"

grep -qF 'focused = focusTerminal()' "$HTML" ||
  fail "the mount latches focus on the attempt rather than on it having worked, so a refused first frame is never retried"

awk '/const reveal = \(\) => \{/,/focusTerminal\(\);/' "$HTML" | contains -F 'clearMoveWait();' ||
  fail "revealing the terminal does not take a move's loader off before placing the caret"

awk '/const reveal = \(\) => \{/,/\};/' "$HTML" | contains -F 'focusTerminal();' ||
  fail "revealing the terminal does not focus it, so a session whose burst outlives the first frame opens with the caret nowhere"

grep -qxF 'window.addEventListener("focus", focusSession);' "$HTML" ||
  fail "bringing the window to the front does not put the caret in the open session"

if grep -nF 'TERM.focus()' "$HTML" | grep -vF '`TERM.focus()`' | contains -vF '  TERM.focus();'; then
  fail "TERM.focus() is called somewhere other than inside focusTerminal"
fi

[ "$FAILURES" -eq 0 ] && pass "opening a session places the caret, and retries when the burst hid it"
finish
