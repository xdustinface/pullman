"use strict";

/* --- the terminal in the page --------------------------------------------
   xterm.js over a pty the board opens on `zmx attach`. zmx owns the session, so
   closing this view only detaches a client. Output arrives as server-sent events
   and keys go back as POSTs, base64 both ways since an event stream is text. */
let TERM = null;
let TERM_FIT = null;
let TERM_STREAM = null;
// Scrolling a full-screen program whose only step is PgUp/PgDn. The first notch
// answers at once and later ones are rate-limited.
const WHEEL_PAGE = 80;
const WHEEL_INTERVAL_MS = 45;
// The per-gesture cap when the program takes wheel events, which scroll a line
// each, so one hard flick cannot run a hundred lines.
const WHEEL_LINE_CAP = 12;
// Whether the session asked for mouse events. The board filters that request
// out so drag still selects text, but the program still listens for the wheel.
let TERM_WANTS_MOUSE = false;
let TERM_SESSION = null;
let TERM_OBSERVER = null;
// Takes the terminal's listeners off its box again. The box outlives the terminal,
// so a listener left on it would answer for the next session as well.
let TERM_UNMOUNT = [];
// The last size announced, so an unchanged one is not re-sent. Cleared on
// reconnect, since a fresh pty needs telling again.
let TERM_SENT_ROWS = 0;
let TERM_SENT_COLS = 0;

/* Whether the opening burst is being collected. `zmx attach` replays the whole
   scrollback at once, so it is written in one go while the terminal stays hidden,
   rather than scrolling past the reader. Later chunks go straight through. */
let TERM_OPENING = false;
let TERM_OPEN_CHUNKS = [];
let TERM_OPEN_QUIET = null;
let TERM_OPEN_CAP = null;
/* How far into the session's output this terminal has been served, as the
   `<pty>:<offset>` the stream stamps on each event. Kept on the terminal so a
   replacement stream resumes from the same byte rather than repainting. */
let TERM_CURSOR = null;
// How long without a chunk ends the burst. Longer than the stream's own poll, so
// an ordinary gap between chunks does not end it.
const TERM_OPEN_QUIET_MS = 160;
// The ceiling, for a session that is talking when opened and never goes quiet.
const TERM_OPEN_CAP_MS = 1500;
/* Whether the terminal waits for an agent that was just launched in it. Its output is
   written to the hidden terminal as it arrives, and shown once the agent drew its screen. */
let TERM_STARTING = false;
// Whether the agent the terminal waits for has taken the terminal over.
let TERM_AGENT_SEEN = false;
// Longer than an agent pauses between taking the terminal and drawing in it.
const TERM_START_QUIET_MS = 400;
// The ceiling, so a launch that failed shows what the shell said.
const TERM_START_CAP_MS = 8000;

// Whether the monospace webfont has loaded, so measuring it can be trusted.
// Without the Font Loading API it counts as ready, rather than waiting forever.
let FONTS_READY = !(document.fonts && document.fonts.ready);
const FONT_WAITERS = [];
function whenFontsReady(fn) {
  if (FONTS_READY) { fn(); return; }
  FONT_WAITERS.push(fn);
}
function fontsAreReady() {
  FONTS_READY = true;
  while (FONT_WAITERS.length) FONT_WAITERS.shift()();
}
if (!FONTS_READY) {
  document.fonts.ready.then(fontsAreReady);
  // A promise that never settles would leave the terminal stuck at 80x24.
  setTimeout(fontsAreReady, 3000);
}

/* Whether the caret may be moved into `host`: it sits nowhere yet, or already inside it. */
function caretFreeFor(host) {
  const active = document.activeElement;
  return !active || active === document.body || host.contains(active);
}

/* Put the caret in the session, and say whether it went. A hidden `.xterm`
   refuses focus during the opening burst, so callers retry. Refused once the
   reader has put the caret elsewhere. */
function focusTerminal() {
  if (!TERM) return false;
  const host = el("pv-term");
  if (!host || !host.isConnected) return false;
  const screen = host.querySelector(".xterm");
  if (!screen || getComputedStyle(screen).visibility === "hidden") return false;
  if (!caretFreeFor(host)) return false;
  TERM.focus();
  return true;
}

/* Hide a new terminal while its history loads. The first stream's burst keeps
   what this collects, so the history and the replay are revealed together. */
function termOpenHold(host) {
  TERM_OPENING = true;
  TERM_OPEN_CHUNKS = [];
  if (host) host.classList.add("loading");
}

/* Start collecting an opening burst. Armed per stream connect, since a reconnect
   is a fresh pty that replays everything again. */
function termOpenArm(host) {
  // Nothing is collected while an agent starts, so a reconnect leaves the wait as it is.
  if (TERM_STARTING && TERM_OPEN_CAP) return;
  // A cap is set only while a stream's burst collects. What that burst holds belongs
  // to the stream that just ended and is written out, not dropped. Without a cap,
  // the collected bytes are the history `termOpenHold` waited for, and stay.
  if (TERM_OPEN_CAP) termOpenFlush();
  TERM_OPENING = true;
  clearTimeout(TERM_OPEN_QUIET);
  clearTimeout(TERM_OPEN_CAP);
  TERM_OPEN_QUIET = null;
  if (host) host.classList.add("loading");
  TERM_OPEN_CAP = setTimeout(termOpenFlush, TERM_OPEN_CAP_MS);
}

/* Keeps an opening terminal hidden under the loader until the agent that was just launched in
   it has drawn. */
function termAwaitAgent() {
  TERM_STARTING = true;
  TERM_AGENT_SEEN = false;
  // Output is no longer collected from here on, so what was collected goes first.
  for (const chunk of TERM_OPEN_CHUNKS.splice(0)) TERM.write(chunk);
  clearTimeout(TERM_OPEN_QUIET);
  clearTimeout(TERM_OPEN_CAP);
  // An agent that is up already may print nothing more.
  TERM_OPEN_QUIET = setTimeout(termOpenSettled, TERM_START_QUIET_MS);
  TERM_OPEN_CAP = setTimeout(termOpenFlush, TERM_START_CAP_MS);
  if (!MOVE_WAIT) drawMoveWait("terminal");
}

/* Whether an agent has taken the terminal over from the shell that launched it. Claude and
   Codex both ask for focus reports and the alternate screen, and a shell asks for neither. */
function termAgentUp() {
  return !!TERM && (TERM.modes.sendFocusMode || TERM.buffer.active.type === "alternate");
}

/* Shortens the wait once the agent is up, since an agent launched on a prompt works at once
   and may not go quiet. */
function termAgentSeen() {
  if (!TERM_STARTING || TERM_AGENT_SEEN || !termAgentUp()) return;
  TERM_AGENT_SEEN = true;
  clearTimeout(TERM_OPEN_CAP);
  TERM_OPEN_CAP = setTimeout(termOpenFlush, TERM_OPEN_CAP_MS);
}

/* Ends the opening burst once the output went quiet, unless the agent is still starting. */
function termOpenSettled() {
  if (!TERM_STARTING || termAgentUp()) termOpenFlush();
}

/* Write the collected burst as one, then show the terminal at the bottom.
   Revealed from the write's callback, because xterm parses a large write in
   slices and revealing earlier would show them. */
function termOpenFlush() {
  clearTimeout(TERM_OPEN_QUIET);
  clearTimeout(TERM_OPEN_CAP);
  TERM_OPEN_QUIET = TERM_OPEN_CAP = null;
  if (!TERM_OPENING) return;
  TERM_OPENING = TERM_STARTING = false;
  const chunks = TERM_OPEN_CHUNKS;
  TERM_OPEN_CHUNKS = [];
  const reveal = () => {
    const host = el("pv-term");
    if (host) host.classList.remove("loading");
    clearMoveWait();
    if (TERM) TERM.scrollToBottom();
    // The first moment the terminal can take the caret: while hidden it is refused.
    focusTerminal();
  };
  if (!TERM || !chunks.length) {
    if (chunks.length) {
      let lost = 0;
      for (const c of chunks) lost += c.length;
      noteTermLoss(TERM_SESSION, "the burst was collected but the terminal had gone", lost);
    }
    reveal();
    return;
  }
  let total = 0;
  for (const c of chunks) total += c.length;
  const joined = new Uint8Array(total);
  let at = 0;
  for (const c of chunks) { joined.set(c, at); at += c.length; }
  TERM.write(joined, reveal);
}

/* Everything the stream delivers: collected during the opening burst, straight to
   the terminal afterwards. */
/* Report bytes the page dropped after receiving them, so the server's trace and
   the page's side can be read together. Fire-and-forget, and only on a discard. */
function noteTermLoss(session, reason, bytes) {
  if (!session) return;
  const note = `page dropped ${bytes} bytes: ${reason}`;
  console.warn(note);
  fetch(`${API}term/note`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ session, note }),
  }).catch(() => { /* the console line still stands */ });
}

function termReceive(bytes) {
  if (!TERM) {
    noteTermLoss(TERM_SESSION, "no terminal was mounted when output arrived", bytes.length);
    return;
  }
  if (!TERM_OPENING) { TERM.write(bytes); return; }
  if (TERM_STARTING) TERM.write(bytes, termAgentSeen);
  else TERM_OPEN_CHUNKS.push(bytes);
  clearTimeout(TERM_OPEN_QUIET);
  TERM_OPEN_QUIET = setTimeout(termOpenSettled, TERM_STARTING ? TERM_START_QUIET_MS : TERM_OPEN_QUIET_MS);
}

/* Opens a transcript link, for both bare URLs and OSC 8 hyperlinks: in this board or
   another repo's when it leads there, else in the real browser. `ev` is the click, if there was
   one: a modifier key or a button other than the main one skips the other repo's board. The
   desktop app has no tabs, so a task link opens there all the same.
   No confirmation: it would spend the gesture the browser requires. */
function openTranscriptLink(uri, ev = {}) {
  const modified = ev.button || ev.metaKey || ev.ctrlKey || ev.shiftKey || ev.altKey;
  if (openBoardLink(uri, !modified || document.documentElement.classList.contains("shell"))) return;
  if (!modified && openInOtherRepo(uri, true)) return;
  if (safeHref(uri)) window.open(uri, "_blank", "noopener");
}

function termDecode(b64) {
  const raw = atob(b64);
  const bytes = new Uint8Array(raw.length);
  for (let i = 0; i < raw.length; i++) bytes[i] = raw.charCodeAt(i);
  return bytes;
}

function termEncode(text) {
  const bytes = new TextEncoder().encode(text);
  let raw = "";
  for (const b of bytes) raw += String.fromCharCode(b);
  return btoa(raw);
}

/* Opens the page's terminal in `host`, with the board's font, theme, links and copying. */
function openTerm(host, readOnly = false) {
  TERM = new Terminal({
    disableStdin: readOnly,
    convertEol: false,
    cursorBlink: !readOnly,
    // OSC 8 hyperlinks open here: xterm's own handler calls `window.open()`, which
    // the native shell answers with null.
    linkHandler: { activate: (ev, uri) => openTranscriptLink(uri, ev) },
    // `--mono` read out as a literal stack: xterm measures the font itself and cannot
    // resolve a CSS custom property.
    fontFamily: getComputedStyle(document.documentElement).getPropertyValue("--mono").trim()
      || "ui-monospace, SFMono-Regular, Menlo, monospace",
    fontSize: parseFloat(getComputedStyle(document.documentElement).getPropertyValue("--term-size")) || 12,
    // The wheel scrolls this buffer, so it is the reader's only scrollback.
    scrollback: 50000,
    // Read from the stylesheet, so the terminal follows the page's theme.
    theme: termTheme(),
  });
  applyTermTheme = () => {
    if (!TERM) return;
    TERM.options.theme = termTheme();
    const css = getComputedStyle(document.documentElement);
    const size = parseFloat(css.getPropertyValue("--term-size")) || 12;
    const family = css.getPropertyValue("--mono").trim();
    if (size !== TERM.options.fontSize || (family && family !== TERM.options.fontFamily)) {
      TERM.options.fontSize = size;
      if (family) TERM.options.fontFamily = family;
      fitTerminal();
    }
  };
  if (window.FitAddon) { TERM_FIT = new window.FitAddon.FitAddon(); TERM.loadAddon(TERM_FIT); }
  if (window.WebLinksAddon) {
    TERM.loadAddon(new window.WebLinksAddon.WebLinksAddon((ev, uri) => openTranscriptLink(uri, ev)));
  }
  TERM.registerLinkProvider({ provideLinks: (row, callback) => callback(pathLinks(row)) });
  // OSC 52 is a program publishing a copy: decode it into the clipboard. A "?"
  // payload asks to read the clipboard, which the page never answers.
  TERM.parser.registerOscHandler(52, data => {
    const payload = data.slice(data.indexOf(";") + 1);
    if (!payload || payload === "?") return true;
    try {
      const bytes = Uint8Array.from(atob(payload), ch => ch.charCodeAt(0));
      const text = new TextDecoder().decode(bytes);
      if (text) copySelection(text);
    } catch { /* a malformed payload is dropped, never fatal to the stream */ }
    return true;
  });
  TERM.open(host);
}

/* Shows `session` in the session box, in the view the board runs it in. */
function mountTerminal(session, force) {
  // A session the board drives through its agent's events has no terminal to show.
  if (AGENT_SESSIONS[session]) { mountAgentSession(session); return; }
  const host = el("pv-term");
  if (!host || typeof Terminal === "undefined") return;
  // Reuse only when nothing replaced the session behind the name. Review recreates
  // its session under the same name, and the old attachment's pty is dead.
  if (!force && TERM_SESSION === session && TERM) { fitTerminal(); return; }
  // A forced re-mount keeps the terminal and replaces only the stream, which
  // resumes at the byte the reader reached.
  if (TERM_SESSION === session && TERM) { attachTermStream(session, host); fitTerminal(); return; }
  closeTerminal();
  TERM_SESSION = session;
  labelViewSwitch();
  host.innerHTML = "";

  openTerm(host);
  const onHost = (type, fn, opts) => {
    host.addEventListener(type, fn, opts);
    TERM_UNMOUNT.push(() => host.removeEventListener(type, fn, opts));
  };

  /* The wheel, for a program drawing on the alternate screen. There it would send
     arrow keys and walk the prompt history, so the board sends page keys instead.
     Mouse reporting would also take every drag and click, and with it text selection. */
  let wheelTravel = 0;
  let wheelSpentAt = 0;
  onHost("wheel", ev => {
    if (TERM_SESSION !== session || !TERM) return;
    const buffer = TERM.buffer && TERM.buffer.active;
    if (!buffer || buffer.type !== "alternate") return;
    // A program that asked for the wheel gets it reported, and keys too would scroll
    // twice.
    if (TERM.modes && TERM.modes.mouseTrackingMode !== "none") return;
    if (!ev.deltaY) return;
    ev.preventDefault();
    ev.stopPropagation();

    // Travel accumulates and is spent at half a screen per WHEEL_PAGE pixels, with
    // line and page deltas converted to pixels first.
    const perLine = (TERM._core && TERM._core._renderService
      && TERM._core._renderService.dimensions.css.cell.height) || 17;
    const travelled = ev.deltaMode === 1 ? ev.deltaY * perLine
      : ev.deltaMode === 2 ? ev.deltaY * host.clientHeight
        : ev.deltaY;
    // A reversal is a new gesture, not a continuation of the last one.
    if (wheelTravel && Math.sign(travelled) !== Math.sign(wheelTravel)) wheelTravel = 0;
    wheelTravel += travelled;

    // The wheel itself, where the program asked for it: a line per event rather than
    // half a screen per page key.
    if (TERM_WANTS_MOUSE) {
        const lines = Math.trunc(wheelTravel / perLine);
        if (!lines) return;
        wheelTravel -= lines * perLine;
        const up = lines < 0;
        const count = Math.min(Math.abs(lines), WHEEL_LINE_CAP);
        // SGR mouse encoding: button 64 is wheel up, 65 wheel down. The cell does not
        // matter for scrolling.
        queueTermInput(session, (up ? "\x1b[<64;1;1M" : "\x1b[<65;1;1M").repeat(count));
        return;
    }
    if (Math.abs(wheelTravel) < WHEEL_PAGE) return;

    // One key at a time, no faster than this. Excess travel is dropped, so a hard
    // flick does not queue keys that scroll on after the reader stops.
    const now = Date.now();
    if (now - wheelSpentAt < WHEEL_INTERVAL_MS) return;
    wheelSpentAt = now;
    const up = wheelTravel < 0;
    wheelTravel = 0;
    queueTermInput(session, up ? "\x1b[5~" : "\x1b[6~");
  }, { capture: true, passive: false });

  // Taken from the paste event, which needs no clipboard permission, and sent as
  // one bracketed paste so newlines do not submit.
  onHost("paste", (ev) => {
    // A file is left to the path target below, which types where it went.
    if (pastesFiles(ev.clipboardData)) return;
    const text = ev.clipboardData ? ev.clipboardData.getData("text") : "";
    ev.preventDefault();
    ev.stopPropagation();
    if (text && TERM_SESSION) sendPaste(TERM_SESSION, text);
  }, true);
  // An element not yet laid out measures zero and xterm settles on 80x24, so the
  // first fit waits for a frame in which the host has a size, and a ResizeObserver
  // catches later changes. The caret goes in on that frame too, latched on success.
  let focused = false;
  const settle = () => {
    if (!TERM) return;
    if (!host.clientWidth || !host.clientHeight) { requestAnimationFrame(settle); return; }
    fitTerminal();
    if (!focused && TERM_SESSION === session) focused = focusTerminal();
  };
  requestAnimationFrame(settle);
  // Re-settle once the font is in, since `fitTerminal` sends no width before then.
  whenFontsReady(() => { if (TERM_SESSION === session) settle(); });
  // A backstop for metrics that change just after mount, such as a scrollbar.
  setTimeout(() => { if (TERM_SESSION === session) fitTerminal(); }, 350);
  if (window.ResizeObserver) {
    TERM_OBSERVER = new ResizeObserver(() => fitTerminal());
    TERM_OBSERVER.observe(host);
  }

  // Dropping a file types its path into the session.
  TERM_UNMOUNT.push(mountPathTarget(host, text => { if (TERM_SESSION === session) sendPaste(session, text); }));

  // Everything typed goes straight through, so Ctrl-C interrupts Claude rather than
  // copying.
  TERM.onData(data => queueTermInput(session, data));

  // Whether the buffer holds scrollback, which keeps the scrollbar's thumb in sight.
  const markScrolls = () => { if (TERM) host.classList.toggle("scrolls", TERM.buffer.active.baseY > 0); };
  TERM.onScroll(markScrolls);
  TERM.onWriteParsed(markScrolls);
  TERM.onResize(markScrolls);

  // Shift-Enter as a newline rather than a submit. Enter is `\r` with any modifier,
  // so the newline is sent as `ESC CR`, the binding Claude's `/terminal-setup`
  // installs in other terminals.
  TERM.attachCustomKeyEventHandler(ev => {
    if (ev.type !== "keydown") return true;
    // Cmd+C copies, as in other Mac apps. A drag only selects, so a selection made to
    // read something never overwrites the clipboard.
    if (ev.metaKey && !ev.ctrlKey && !ev.altKey && ev.key === "c") {
      ev.preventDefault();
      termCopy();
      return false;
    }
    // A board shortcut held with ⌘ or Alt is never typed into the session. `preventDefault`
    // leaves the page's own listener running. One without either goes to the session,
    // so a Ctrl key always reaches it.
    if ((ev.metaKey || ev.altKey) && KEYMAP.some(s => !s.field && !BOARD_KEYS.includes(s.id)
        && shortcutIs(s.id, ev, s.id === "undo"))) {
      ev.preventDefault();
      return false;
    }
    // ⌘Z and ⇧⌘Z do nothing here. Otherwise the app's Undo would edit xterm's hidden
    // input and send the change.
    if (ev.metaKey && !ev.ctrlKey && !ev.altKey && ev.key.toLowerCase() === "z") {
      ev.preventDefault();
      return false;
    }
    // Cmd+V is not intercepted: reading the clipboard from script needs a permission
    // the web view refuses, so the paste event above handles it.
    if (ev.key !== "Enter") return true;
    if (!ev.shiftKey || ev.ctrlKey || ev.metaKey || ev.altKey) return true;
    queueTermInput(session, "\x1b\r");
    // Both are needed: returning false stops xterm, but the keypress still reaches
    // its hidden textarea and would submit a second `CR`.
    ev.preventDefault();
    return false;
  });

  // The board's record of what this session printed before this terminal existed,
  // since a fresh pty replays only what the session still holds. Awaited before
  // attaching, so live bytes land after the history.
  termOpenHold(host);
  coverMove(session);
  fillTermHistory(session).then(() => {
    if (TERM_SESSION === session && TERM) attachTermStream(session, host);
  });
}

/* Add the board's record of this session to the opening burst, oldest first, up
   to where the current pty began so it meets the live replay without overlap. */
async function fillTermHistory(session) {
  try {
    const res = await fetch(`${API}term/history?session=${encodeURIComponent(session)}`);
    if (!res.ok) {
      const info = await res.json().catch(() => ({}));
      if (TERM_SESSION !== session || info.view !== "agent") return;
      // The page asked before it knew the session runs in the agent view.
      noteSessionView(session, info);
      mountAgentSession(session);
      return;
    }
    const bytes = new Uint8Array(await res.arrayBuffer());
    // The reader may have moved on to another session's terminal.
    if (TERM_SESSION !== session || !TERM) return;
    // Where the stream starts so it does not repaint this history. The backlog before
    // it is raw screen paints, so it is skipped even when the history is empty.
    const cursor = res.headers.get("X-Board-Cursor");
    if (cursor) TERM_CURSOR = cursor;
    if (!bytes.length) return;
    TERM_OPEN_CHUNKS.push(bytes);
  } catch (err) {
    // Reported, since a terminal starting at the wrong place is what this prevents.
    console.warn("the session's earlier history could not be loaded:", err);
  }
}

/* Open the output stream for a mounted terminal, resuming where the last one
   stopped. Separate from the mount because a stream is replaced whenever the
   session behind a name may have changed, and the terminal is kept. */
function attachTermStream(session, host) {
  if (TERM_STREAM) { TERM_STREAM.close(); TERM_STREAM = null; }
  if (streamsPaused()) return;
  // Where the last stream got to. Empty on a new terminal, which wants a full
  // repaint.
  const from = TERM_CURSOR;
  const at = from ? `&from=${encodeURIComponent(from)}` : "";
  TERM_STREAM = new EventSource(`${API}term?session=${encodeURIComponent(session)}${at}`);
  TERM_STREAM.addEventListener("backend", (ev) => {
    if (TERM_SESSION !== session) return;
    let info = {};
    try { info = JSON.parse(ev.data) || {}; } catch (err) { info = {}; }
    TERM_WANTS_MOUSE = !!info.mouse;
    // The session was replaced behind its name and the server repaints from the new
    // pty, so the old transcript is cleared.
    if (from && info.epoch && info.epoch !== from.split(":")[0]) {
      TERM_CURSOR = null;
      if (TERM) TERM.reset();
    }
    if (info.launched && TERM) termAwaitAgent();
  });
  // Re-announce the size on every connect: a reconnect is a fresh pty at 80x24, and
  // nothing else would send the size again.
  TERM_STREAM.onopen = () => {
    if (TERM_SESSION !== session) return;
    // Reset the dedupe, since the fresh pty was never told a size.
    TERM_SENT_ROWS = TERM_SENT_COLS = 0;
    // A fresh pty replays the whole scrollback, so collect the burst.
    termOpenArm(host);
    fitTerminal();
  };
  // Every handler checks the terminal is still the one this stream was opened
  // for, so late output never lands in another session's window.
  TERM_STREAM.onmessage = ev => {
    if (TERM && TERM_SESSION === session) {
      // Kept for the next stream, whether the bytes are painted now or collected.
      if (ev.lastEventId) TERM_CURSOR = ev.lastEventId;
      termReceive(termDecode(ev.data));
      return;
    }
    // This stream's terminal is gone, so its output is dropped and reported.
    noteTermLoss(session, TERM ? "its stream outlived the mounted terminal"
      : "the terminal was gone when its stream delivered", termDecode(ev.data).length);
  };
  // The server fell too far behind to keep every byte for this reader, so the hole
  // is drawn as a labelled seam.
  TERM_STREAM.addEventListener("gap", () => {
    if (TERM && TERM_SESSION === session) {
      termReceive(new TextEncoder().encode(
        "\r\n\x1b[2m— the view fell too far behind and some output could not be kept; " +
        "this session's transcript has a gap here —\x1b[0m\r\n"));
    }
  });
  TERM_STREAM.onerror = () => {
    if (TERM_SESSION !== session) return;
    // A stream that fails before it opens shows the history held for it.
    if (!TERM_OPEN_CAP) termOpenFlush();
    // An EventSource reconnects by itself, so only a stream it gave up on is
    // reported.
    if (TERM_STREAM && TERM_STREAM.readyState === EventSource.CLOSED && TERM) {
      // Flush first, so the notice lands after the history it follows.
      termOpenFlush();
      TERM.write("\r\n\x1b[2m— this session has ended —\x1b[0m\r\n");
    }
  };
}

/* Whether the page holds its streams closed: a hosted page out of sight, since every repo's
   page shares the host's connections, or one on its way to another repo. */
function streamsPaused() {
  return Boolean(HOSTED) && (document.hidden || Boolean(REPO_NAVIGATION));
}

/* Closes the shown session's stream and keeps its terminal or agent view, so a page out of
   sight holds no connection to the board. */
function pauseSessionStream() {
  if (TERM_STREAM) { TERM_STREAM.close(); TERM_STREAM = null; }
  // A partly sent history stays held, and the resumed stream sends the rest of it.
  if (!AGENT_HOLD) agentDrain();
  if (AGENT_STREAM) { AGENT_STREAM.close(); AGENT_STREAM = null; }
  for (const pane of [ASK_TAB, QUICK_ASK]) pane?.pause();
}

/* Opens the shown session's stream again, from where the closed one stopped. */
function resumeSessionStream() {
  if (TERM && TERM_SESSION && !TERM_STREAM) attachTermStream(TERM_SESSION, el("pv-term"));
  if (AGENT_VIEW && !AGENT_STREAM) agentFollow(AGENT_VIEW);
  for (const pane of [ASK_TAB, QUICK_ASK]) pane?.resume();
}

// Keystrokes need order and delivery, so they go one request at a time, in order,
// retried, and are reported only once given up on.
const TERM_SEND_RETRIES = 4;
// Under the server's request ceiling once encoded, and large enough that fast
// typing and pastes coalesce.
const TERM_SEND_CHUNK = 1024;
let TERM_QUEUE = [];
let TERM_SENDING = false;

function queueTermInput(session, data) {
  TERM_QUEUE.push(data);
  flushTermInput(session);
}

/* Drop input that can no longer be delivered, and report it when there was any,
   since typed input that vanishes silently looks like a slow session. */
function dropTermQueue(why) {
  if (!TERM_QUEUE.length) return;
  TERM_QUEUE = [];
  toast(`what you typed was not sent to the session — ${why}`, null, true);
}

async function flushTermInput(session) {
  if (TERM_SENDING) return;
  TERM_SENDING = true;
  try {
    while (TERM_QUEUE.length) {
      // Input queued for a terminal the reader has left belongs to nothing, so it is
      // dropped, and reported.
      if (TERM_SESSION !== session) {
        dropTermQueue("the board moved to another session before it went");
        return;
      }
      let batch = "";
      while (TERM_QUEUE.length && batch.length + TERM_QUEUE[0].length <= TERM_SEND_CHUNK) {
        batch += TERM_QUEUE.shift();
      }
      if (!batch) batch = TERM_QUEUE.shift();
      let sent = false;
      // An unreachable board is retried for as long as the page takes it to be
      // reconnecting, so keys typed while it restarts in place still arrive.
      const began = Date.now();
      for (let attempt = 0; !sent && (attempt < TERM_SEND_RETRIES
          || Date.now() - began < BOARD_OUTAGE_GRACE_MS); attempt++) {
        if (attempt) await new Promise(r => setTimeout(r, Math.min(120 * attempt, 480)));
        try {
          const res = await fetch(`${API}term/input`, {
            method: "POST",
            headers: { "Content-Type": "application/json" },
            body: JSON.stringify({ session: session, data: termEncode(batch) }),
          });
          if (res.ok) sent = true;
          else if (res.status < 500) {
            // A refusal is an answer: retrying it just repeats the same refusal.
            const body = await res.json().catch(() => ({}));
            toast(body.error || `the session refused that input (${res.status})`, null, true);
            sent = true;
          }
        } catch (err) { /* network-level, so worth another go */ }
      }
      if (!sent) {
        TERM_QUEUE = [];
        toast("the board could not deliver what you typed — it was not sent to the session",
          null, true);
        return;
      }
    }
  } finally {
    TERM_SENDING = false;
  }
}

function fitTerminal() {
  if (!TERM) return;
  // Character width comes from the font, and Claude wraps its output to the width
  // it was told. So no size is sent until the webfont is measured, rather than a
  // wrong one corrected later.
  if (!FONTS_READY) return;
  try { if (TERM_FIT) TERM_FIT.fit(); } catch (e) { /* not laid out yet */ }
  if (!TERM_SESSION) return;
  // Each announced size redraws the screen into the history, so a repeat is
  // skipped.
  if (TERM.rows === TERM_SENT_ROWS && TERM.cols === TERM_SENT_COLS) return;
  TERM_SENT_ROWS = TERM.rows;
  TERM_SENT_COLS = TERM.cols;
  // The far side has to be told the size, or a full-screen interface draws to
  // 80x24 whatever the window is.
  fetch(`${API}term/resize`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ session: TERM_SESSION, rows: TERM.rows, cols: TERM.cols }),
  }).catch(() => {});
}

// The clipboard write goes through the board, which hands it to the system's
// clipboard tool. The web view refuses a clipboard write this far from a user
// gesture, so nothing is claimed until the board says it landed.
async function copySelection(text, name) {
  const shown = name || (text.length > 40 ? text.slice(0, 40) + "…" : text);
  try {
    const res = await fetch(`${API}clipboard`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ text }),
    });
    const body = await res.json().catch(() => ({}));
    if (res.ok && body.ok) toast(`Copied ${shown}`);
    else toast(body.error || `the copy did not reach the clipboard (${res.status})`, null, true);
  } catch (err) {
    toast(`the copy did not reach the clipboard: ${err}`, null, true);
  }
}

// The board's bars move the window in the native shell, as a title bar does. A
// web view cannot mark a drag region, so a press asks the shell to start a drag.
// Controls keep their clicks, and the strip above a bar counts, but not the gaps
// below it.
const WINDOW_DRAG_BARS = ".sysbar, .band, .runnerbar";
const WINDOW_DRAG_KEEPS = ".seg, button, select, input, textarea, a, label, summary, .link, .rtabs, .repotabs";
const WINDOW_DRAG_SURFACES = ".deck, .runner";

function startsWindowDrag(ev) {
  if (ev.button !== 0 || ev.detail > 1) return false;
  const target = ev.target instanceof Element ? ev.target : null;
  if (!target) return false;
  if (target.matches(WINDOW_DRAG_SURFACES)) {
    const bar = target.firstElementChild;
    return !!(bar && ev.clientY < bar.getBoundingClientRect().top);
  }
  return !!(target.closest(WINDOW_DRAG_BARS) && !target.closest(WINDOW_DRAG_KEEPS));
}

// How this window is dragged: the native shell's window API, or nothing in a browser.
function windowDragger() {
  const tauri = window.__TAURI__ && window.__TAURI__.window;
  return tauri ? () => tauri.getCurrentWindow().startDragging() : null;
}

document.addEventListener("mousedown", ev => {
  const drag = windowDragger();
  if (drag && startsWindowDrag(ev)) drag();
});

// The selection as text that pastes cleanly. `TERM.getSelection()` returns the
// padded, hard-wrapped grid, so the text is rebuilt from the buffer: wrapped rows
// joined, the common indent removed, and alternate-screen rows reflowed.
function selectionAsText() {
  if (!TERM || !TERM.hasSelection || !TERM.hasSelection()) return "";
  const raw = TERM.getSelection();
  const pos = TERM.getSelectionPosition && TERM.getSelectionPosition();
  const buf = TERM.buffer && TERM.buffer.active;
  if (!pos || !buf || !buf.getLine) return raw;

  const rows = [];
  let logical = "";
  for (let y = pos.start.y; y <= pos.end.y; y++) {
    const line = buf.getLine(y);
    if (!line) continue;
    // Only the first and last rows are partial; the rows between are whole.
    const from = y === pos.start.y ? pos.start.x : 0;
    const to = y === pos.end.y ? pos.end.x : line.length;
    // Not trimmed here: a trim mid-line would eat the space between the last
    // word of one row and the first of the next.
    logical += line.translateToString(false, from, to);
    const next = y < pos.end.y ? buf.getLine(y + 1) : null;
    if (!next || !next.isWrapped) {
      // The whole row beside the selected part: how far it reached and where
      // its text starts are what tell a wrapped row from a line that ended.
      rows.push({ text: logical.replace(/\s+$/, ""), full: line.translateToString(true) });
      logical = "";
    }
  }
  if (!rows.length) return raw;
  const texts = buf.type === "alternate" ? reflowScreenRows(rows, TERM.cols) : rows.map((r) => r.text);
  // The ⏺ and ✻ glyphs that head a message sit in the gutter, so they go with it.
  const lines = texts.map((l) => l.replace(/^(\s*)[⏺✻] /, "$1  "));

  // Over lines with content only: a blank line counted as zero would cancel every
  // dedent.
  const indents = lines
    .filter((l) => l.trim())
    .map((l) => (l.match(/^[ \t]*/) || [""])[0].length);
  const shared = indents.length ? Math.min.apply(null, indents) : 0;
  return lines.map((l) => (l.trim() ? l.slice(shared) : "")).join("\n");
}

// Where a paragraph or list item's text starts after its marker, and what starts
// a new one. A continuation row sits at the text column, never at the marker.
const SCREEN_ITEM_START = /^(?:[-*•⏺✻]|\d+[.)])\s/;

// Rows drawn by a program that wraps its own text, joined back into lines. A row
// continues the one above when it sits at the text column, starts no item, and
// its first word would not have fitted above, as a word-wrapper would decide.
function reflowScreenRows(rows, width) {
  const out = [];
  let body = -1;
  let reached = 0;
  for (const row of rows) {
    const rest = row.full.trimStart();
    const lead = row.full.length - rest.length;
    const word = rest.split(/\s/, 1)[0];
    if (out.length && rest && lead === body && !SCREEN_ITEM_START.test(rest)
        && reached + 1 + word.length > width) {
      out[out.length - 1] += " " + row.text.trimStart();
    } else {
      out.push(row.text);
      const marker = rest.match(SCREEN_ITEM_START);
      body = rest ? lead + (marker ? marker[0].length : 0) : -1;
    }
    reached = row.full.length;
  }
  return out;
}

// Cmd+C. Silent when nothing is selected.
async function termCopy() {
  const own = selectionAsText();
  if (own) await copySelection(own);
}

// Delivered by the board as one bracketed paste, so newlines do not submit.
async function sendPaste(session, text) {
  try {
    const res = await fetch(`${API}term/paste`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ session, text }),
    });
    const body = await res.json().catch(() => ({}));
    if (!res.ok || !body.ok) {
      toast(body.error || `the paste did not land (${res.status})`, null, true);
    }
  } catch (err) {
    toast(`the paste did not reach the board: ${err}`, null, true);
  }
}

/* Dropping or pasting a file types its path, the form Claude Code reads. A
   browser hides a dropped file's path, so the bytes go to the board, which writes
   a copy and answers with its path. A drag naming a path uses it as-is. Returns
   a function that stops `node` taking them. */
function mountPathTarget(node, deliver) {
  const stop = ev => { ev.preventDefault(); ev.stopPropagation(); };
  const take = (ev, dt, pasted) => { stop(ev); handOffFiles(node, dt, deliver, pasted); };
  const listeners = {
    dragover: ev => { stop(ev); ev.dataTransfer.dropEffect = "copy"; },
    drop: ev => take(ev, ev.dataTransfer),
    // A text paste is the browser's to handle.
    paste: ev => { if (pastesFiles(ev.clipboardData)) take(ev, ev.clipboardData, true); },
  };
  // Capture, so a terminal takes a pasted file before xterm reads it as text.
  for (const [type, fn] of Object.entries(listeners)) node.addEventListener(type, fn, true);
  return () => { for (const [type, fn] of Object.entries(listeners)) node.removeEventListener(type, fn, true); };
}

/* Whether a paste is for its files rather than its text. Word, Excel and Numbers
   put an image of the copied text beside the text and its HTML, and the Finder
   adds no HTML, so a paste carrying HTML and text stays a text paste. */
function pastesFiles(dt) {
  if (!dt || !(dt.files || []).length) return false;
  return !(Array.from(dt.types || []).includes("text/html") && dt.getData("text"));
}

/* Refuses a file dragged over anything but a path target, whose own listeners
   stop the event before it gets here. The window would otherwise leave the board
   to show the dropped file. */
function refuseStrayFile(ev) {
  if (!ev.dataTransfer || !Array.from(ev.dataTransfer.types || []).includes("Files")) return;
  ev.preventDefault();
  ev.dataTransfer.dropEffect = "none";
}

/* `node` carries `data-attaching` while its files are on their way, so the wait
   shows. A count, since a second file can land before the first is done. */
async function handOffFiles(node, dt, deliver, pasted) {
  // A prompt field shows the wait on the file itself.
  if (node.attach) { await node.attach(dt, pasted); return; }
  const attaching = step => {
    const left = Number(node.dataset.attaching || 0) + step;
    if (left > 0) node.dataset.attaching = String(left);
    else delete node.dataset.attaching;
  };
  attaching(1);
  let paths;
  try {
    paths = await transferPaths(dt, pasted);
  } finally {
    attaching(-1);
  }
  if (!paths.length) return;
  // Each path quoted and space-separated, so several files read as several
  // arguments.
  deliver(paths.map(shellQuote).join(" ") + " ");
}

async function transferPaths(dt, pasted) {
  if (!dt) return [];
  const named = uriListPaths(dt);
  if (named.length) return named;
  // Taken before anything is awaited: the browser empties a paste's data once its
  // event has been dispatched.
  const files = Array.from(dt.files || []);
  // A paste asks the board what is on the system pasteboard first. For a file
  // copied rather than captured, the page is handed only the file's icon as a PNG,
  // which it cannot tell from a real picture.
  if (pasted) {
    const resolved = await clipboardPaths();
    if (resolved.length) return resolved;
  }
  if (!files.length) {
    toast("that drop had no file in it", null, true);
    return [];
  }
  const stored = [];
  for (const file of files) {
    const path = await storeFile(file);
    if (path) stored.push(path);
  }
  return stored;
}

/* Send one file's bytes to the board and return the path it wrote. A raw body
   rather than base64 in JSON, since a photo is megabytes. `onProgress` gets the share
   sent so far, which `fetch` cannot tell, and `signal` stops it. */
function sendFile(file, { onProgress, signal } = {}) {
  return new Promise((resolve, reject) => {
    const req = new XMLHttpRequest();
    req.open("POST", `${API}drop?name=${encodeURIComponent(file.name || "file")}`);
    req.setRequestHeader("Content-Type", "application/octet-stream");
    req.upload.onprogress = ev => { if (onProgress && ev.lengthComputable) onProgress(ev.loaded / ev.total); };
    req.onload = () => {
      let body = {};
      try { body = JSON.parse(req.responseText) || {}; } catch (e) { /* the status says what it can */ }
      if (req.status === 200 && body.path) resolve(body.path);
      else reject(new Error(body.error || `that file did not reach the board (${req.status})`));
    };
    req.onerror = () => reject(new Error("that file did not reach the board"));
    req.onabort = () => reject(new Error("sending was stopped"));
    if (signal) signal.addEventListener("abort", () => req.abort());
    req.send(file);
  });
}

/* Returns the path the board stored `file` at, or null once it has said why not. */
async function storeFile(file) {
  try {
    return await sendFile(file);
  } catch (err) {
    toast(err.message, null, true);
    return null;
  }
}

/* Chat needs stored copies. If copying fails, the browser's bytes could be a Finder
   icon, so only fall back to them when the board found nothing on the pasteboard. */
async function clipboardPaths(store = false) {
  try {
    const res = await fetch(`${API}clipboard/files`, {
      method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ store }),
    });
    const body = await res.json();
    if (!res.ok || !Array.isArray(body.paths)) throw new Error(body.error || "Could not read the clipboard");
    return body.paths;
  } catch (err) {
    if (store) throw err;
    return [];
  }
}

/* The locations a drag names outright, when it names any. Kept for the drags
   and the browsers that still publish one, so those cost no copy. */
function uriListPaths(dt) {
  const raw = dt.getData ? (dt.getData("text/uri-list") || dt.getData("URL") || "") : "";
  return raw.split(/[\r\n]+/)
    .map(line => line.trim())
    .filter(line => line.startsWith("file://"))
    .map(line => { try { return decodeURIComponent(new URL(line).pathname); } catch { return ""; } })
    .filter(Boolean);
}

/* Splice text in at the caret, as typing would, replacing any selection. */
function insertAtCaret(box, text) {
  box.focus();
  const at = box.selectionStart ?? box.value.length;
  // A path typed onto the word before it reads as part of that word, not as a path.
  if (at && !/\s/.test(box.value[at - 1])) text = " " + text;
  insertText(box, text);
}

/* Types `text` into `box`, which has the focus, over any selection. */
function insertText(box, text) {
  if (box.insert) { box.insert(text); return; }
  // `insertText` puts the edit on the box's undo stack. Assigning `value` would
  // wipe that stack, so ⌘Z could no longer take back what was typed before.
  if (document.execCommand("insertText", false, text)) return;
  const at = box.selectionStart ?? box.value.length;
  box.setRangeText(text, at, box.selectionEnd ?? at, "end");
}

function shellQuote(path) {
  return /^[A-Za-z0-9_@%+=:,./-]+$/.test(path) ? path : "'" + path.replace(/'/g, "'\\''") + "'";
}

// A path in the output becomes a link the board reveals, since a page cannot open
// `file://`. Two segments are required, so `/Users/dev` is offered and a slash
// command like `/review` is not. A `~/…` path is offered at any depth.
const PATH_RE = /(^|[\s'"`(<[])(~\/[^/\s'"`)>\]]+(?:\/[^/\s'"`)>\]]+)*|\/[^/\s'"`)>\]]+(?:\/[^/\s'"`)>\]]+)+)/g;
// Prose puts these after a path far more often than a name ends with one.
const PATH_TRAILING = /[.,;:!?]+$/;
// A `file:12` or `file:12:4` citation is stripped to the file, since a file
// manager cannot select a line.
const PATH_LINE_SUFFIX = /:\d+(?::\d+)?$/;

/* Whether `text`, all of a quoted or code-formatted span, is one path with spaces in it.
   A command with arguments or a sentence can start with a path too, so anything that
   could be one is refused. */
function isSpacedPath(text) {
  const [, head, rest] = /^(\S+) (.+)$/.exec(text.replace(PATH_LINE_SUFFIX, "")) || [];
  return !!rest
    // A cited line or punctuation ends the path too, as in `/a/Dockerfile:12: See y.md`.
    && !/\/(?:s?bin|libexec)\/[^/]+$|[:,]$|:\d+$/.test(head)
    && /^(?:[\p{Lu}\d(]|[-&] )/u.test(rest)
    && !/ (?:--?\w|[/~])|[\\|;<>$*="`]/.test(rest)
    // A word that ends in an extension ends the path, as in `/a/run.sh Debug/x` or `/a/x.md:12: See y.md`.
    && !/[^/ ]\.[a-z]\w*(?:[.:,]\S*)? /i.test(`${head} ${rest}`)
    && /\/|\.[a-z]\w*$/i.test(rest);
}

/* The file a Markdown link's destination names, or "" when it names none on this
   machine. The line suffix goes before decoding, so an encoded `#` stays in the name. */
function localPath(dest) {
  const url = /^file:(?:\/\/(?:localhost)?)?(\/(?!\/)[^?#]*)/i.exec(dest);
  const raw = url ? url[1] : /^(?:~\/|\/(?!\/))/.test(dest) ? dest.replace(/#L\d+(?:C\d+)?(?:-L?\d+(?:C\d+)?)?$/, "") : "";
  let path = raw.replace(PATH_LINE_SUFFIX, "");
  try { path = decodeURIComponent(path); } catch { /* A bare `%` in a name is no escape. */ }
  return /[\u0000-\u001f\u007f]/.test(path) ? "" : path;
}

/* Returns the paths in `text` as `{ start, end, path }`. `start` and `end` bound
   the link's text, which keeps a line number. `path` is the file alone. `code` says
   that `text` is all of a code span, whose backticks are gone. */
function findPaths(text, code = false) {
  const found = [];
  PATH_RE.lastIndex = 0;
  let m;
  while ((m = PATH_RE.exec(text)) !== null) {
    const start = m.index + m[1].length;
    const close = code && !start ? text.length : /['"`]/.test(m[1]) ? text.indexOf(m[1], start) : -1;
    const whole = text.slice(start, Math.max(start, close)).replace(PATH_TRAILING, "");
    // A quote mark with a letter after it is an apostrophe, not the end.
    const spaced = isSpacedPath(whole) && !/\w/.test(text[close + 1] || "");
    if (spaced) PATH_RE.lastIndex = close;
    const matched = spaced ? whole.replace(/\/+$/, "") : m[2].replace(PATH_TRAILING, "");
    const path = matched.replace(PATH_LINE_SUFFIX, "");
    if (!path.includes("/", 1)) continue;
    found.push({ start, end: start + matched.length, path });
  }
  return found;
}

// Only the row's own text is searched, so a path wrapped across rows is not
// offered rather than guessed at.
function pathLinks(row) {
  if (!TERM || !desktopCan("reveal")) return undefined;
  const buf = TERM.buffer.active;
  // `row` is already an absolute, 1-based buffer line, the same argument xterm's
  // `OscLinkProvider` resolves. Do not add `viewportY`.
  const line = buf.getLine(row - 1);
  if (!line) return undefined;
  const links = findPaths(line.translateToString(true)).map(({ start, end, path }) => ({
    range: { start: { x: start + 1, y: row }, end: { x: end, y: row } },
    text: path,
    activate: (ev, uri) => revealPath(uri),
  }));
  return links.length ? links : undefined;
}

/* Hands a path to one of the board's desktop actions, toasts its answer and returns whether it
   went through. `failed` opens the toast when the board gives no reason of its own. */
async function postJson(route, payload, failed, quiet) {
  try {
    const res = await fetch(route, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(payload),
    });
    const body = await res.json().catch(() => ({}));
    if (res.ok && body.ok) {
      if (!quiet) toast(body.message || "done");
      return true;
    }
    toast(body.error || `${failed} (${res.status})`, null, true);
  } catch (err) {
    toast(`${failed}: ${err}`, null, true);
  }
  return false;
}

function revealPath(path) {
  return postJson(`${API}reveal`, { path }, "that path could not be shown");
}

function closeTerminal() {
  closeAskTab();
  // The session box shows a terminal or the agent view, never both.
  closeAgentView();
  // Held before teardown, since `TERM_SESSION` is cleared below and the loss
  // reports need the session name.
  const closing = TERM_SESSION;
  if (TERM_OBSERVER) { TERM_OBSERVER.disconnect(); TERM_OBSERVER = null; }
  TERM_UNMOUNT.splice(0).forEach(undo => undo());
  if (TERM_STREAM) { TERM_STREAM.close(); TERM_STREAM = null; }
  if (TERM) { TERM.dispose(); TERM = null; }
  TERM_FIT = null;
  TERM_SESSION = null;
  labelViewSwitch();
  // Queued input has nowhere to go now, so it is reported. A reconnect to the
  // same session never calls this.
  dropTermQueue("its terminal closed first");
  TERM_SENT_ROWS = TERM_SENT_COLS = 0;
  // Dropped rather than flushed, since their terminal was just disposed, and
  // reported.
  clearTimeout(TERM_OPEN_QUIET);
  clearTimeout(TERM_OPEN_CAP);
  TERM_OPEN_QUIET = TERM_OPEN_CAP = null;
  TERM_OPENING = TERM_STARTING = false;
  if (TERM_OPEN_CHUNKS.length) {
    let lost = 0;
    for (const c of TERM_OPEN_CHUNKS) lost += c.length;
    noteTermLoss(closing, "its terminal closed while the opening burst was still collecting", lost);
  }
  TERM_OPEN_CHUNKS = [];
  // Meaningless to the next terminal, which starts empty.
  TERM_CURSOR = null;
  const host = el("pv-term");
  if (host) host.classList.remove("loading", "scrolls");
  clearMoveWait();
}

window.addEventListener("resize", () => { if (TERM) fitTerminal(); });
