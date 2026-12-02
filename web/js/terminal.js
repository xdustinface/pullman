"use strict";

/* --- the terminal in the page --------------------------------------------
   xterm.js over a pseudo-terminal the board opens on `zmx attach`. zmx still
   owns the session, so closing this view detaches a client and changes nothing
   about the work going on inside it.

   Output arrives as server-sent events and keystrokes go back as ordinary
   POSTs. Base64 both ways, because terminal traffic is arbitrary bytes and an
   event stream is line-delimited text. */
let TERM = null;
let TERM_FIT = null;
let TERM_STREAM = null;
// Scrolling a program that owns its own screen, where the only step on offer is
// PgUp/PgDn — half a screen at a time, whether the reader wanted a line or a
// page. That coarseness is the whole difficulty, and the two obvious settings
// are both wrong: a key per wheel event spent five screens on one flick, and
// asking for several notches per key left a single notch doing nothing at all,
// which reads as broken rather than as slow.
//
// So it answers the first notch immediately and limits how often it may answer
// again. One notch of any device scrolls, and holding the wheel down scrolls at
// a bounded rate instead of however fast the device happens to report.
const WHEEL_PAGE = 80;
// Long enough that a flick cannot outrun the session, short enough to feel
// continuous while the wheel is moving.
const WHEEL_INTERVAL_MS = 45;
// The step when the far side can be sent the wheel itself, which is the whole
// difference: a program that asked for mouse events scrolls a line per event,
// against the half screen a page key is worth. Travel is spent one line per
// row of text, so the conversation moves with the finger rather than in
// half-screen jumps, and a gesture is capped so one hard flick cannot spend a
// hundred lines the reader then has to come back from.
const WHEEL_LINE_CAP = 12;
// Whether the session asked to be sent mouse events. The board filters that
// request out, to keep click and drag selecting text in the browser rather than
// inside the program — but the program is still listening for the wheel, and
// this is what says so.
let TERM_WANTS_MOUSE = false;
let TERM_SESSION = null;
let TERM_OBSERVER = null;
// The last size actually announced, so an unchanged one is not re-sent. Cleared
// whenever the stream reconnects, because that means a fresh pty on the far
// side which really does need telling again.
let TERM_SENT_ROWS = 0;
let TERM_SENT_COLS = 0;

/* Opening a session used to replay its whole history past the reader at speed.
   Not a memory problem and not a replay of anything stored here: `zmx attach`
   re-hydrates the session's scrollback into the pty in one go, the board reads
   it in 16 KB chunks, and the stream ships each chunk as it lands. Every one of
   those is a `write` into the terminal, every write is painted, and painting a
   few hundred of them in sequence *is* the scroll — the reader watches the
   history arrive instead of finding it already there.

   So the opening burst is collected here and written once. Intermediate states
   are never painted because they are never written, and the terminal is held
   invisible until that single write has been parsed, so "once" is a guarantee
   rather than a hope about how xterm slices a large write across frames.

   Only the opening is treated this way. Once the burst settles every chunk goes
   straight through, because after that each one is the session actually saying
   something and holding it back would be lag. */
let TERM_OPENING = false;
let TERM_OPEN_CHUNKS = [];
let TERM_OPEN_QUIET = null;
let TERM_OPEN_CAP = null;
/* How far into the session's output this terminal has been served, as the
   `<pty>:<offset>` the stream stamps every event with.

   Belongs to the terminal rather than to the stream, which is the whole point:
   a stream can be replaced under a terminal that is still showing everything it
   was sent, and the replacement has to carry on from the same byte. Without it
   the new stream starts at the oldest byte the server still holds and repaints
   from there — either duplicating what is on screen, or, once the backlog has
   rolled past what the terminal held, replacing a long transcript with a short
   one. Cleared with the terminal, since an offset means nothing to a new one. */
let TERM_CURSOR = null;
// How long without a chunk counts as the burst being over. Comfortably longer
// than the stream's own 50ms poll, so an ordinary gap between chunks of one
// hydration does not read as the end of it.
const TERM_OPEN_QUIET_MS = 160;
// And the ceiling, for a session that is talking when it is opened: its output
// never goes quiet, so nothing else would ever end the hold. Reaching this is
// the normal case for a live session, not a failure.
const TERM_OPEN_CAP_MS = 1500;

// Whether the monospace webfont has loaded, so a measurement of it can be
// trusted. A browser without the Font Loading API is treated as ready: waiting
// on a promise it will never resolve would leave the terminal at 80x24 for ever,
// which is worse than the mis-measure this guards against.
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
  // A promise that never settles would leave the terminal stuck at 80x24, which
  // is a far worse failure than the mis-measure the wait is avoiding. Waiting is
  // the optimisation here; running is the requirement.
  setTimeout(fontsAreReady, 3000);
}

/* Put the caret in the session, and say whether it went.

   `TERM.focus()` focuses xterm's helper textarea, and a textarea inside a
   `visibility: hidden` subtree cannot take focus at all: the call is accepted
   and does nothing. The opening burst hides `.xterm` for exactly as long as it
   is collecting, and it is armed when the stream connects — which on a local
   server beats the first animation frame, the frame the caret was being placed
   on. So the session rendered perfectly and the caret was never in it, and
   everything typed at a just-opened pull request went to the page instead,
   where nothing reads it. Reported as a boolean so the caller can keep trying
   rather than latching on an attempt that silently failed.

   Refused once the reader has put the caret somewhere themselves: revealing a
   slow session must not pull it out of a header field they have started
   typing into. `body` counts as nowhere, which is where it sits on open. */
function focusTerminal() {
  if (!TERM) return false;
  const host = el("pv-term");
  if (!host || !host.isConnected) return false;
  const screen = host.querySelector(".xterm");
  if (!screen || getComputedStyle(screen).visibility === "hidden") return false;
  const active = document.activeElement;
  if (active && active !== document.body && !host.contains(active)) return false;
  TERM.focus();
  return true;
}

/* Start collecting an opening burst. Armed per stream connect rather than per
   mount, because a reconnect is a fresh pty on the far side that hydrates all
   over again — the same burst, and the same reason not to paint it arriving. */
function termOpenArm(host) {
  // Anything already collected belongs to the stream that just ended, and is
  // written out rather than thrown away: a reconnect armed straight over the
  // top of it, so bytes the server had already sent were dropped before they
  // ever reached the screen.
  termOpenFlush();
  TERM_OPENING = true;
  TERM_OPEN_CHUNKS = [];
  clearTimeout(TERM_OPEN_QUIET);
  clearTimeout(TERM_OPEN_CAP);
  TERM_OPEN_QUIET = null;
  if (host) host.classList.add("loading");
  TERM_OPEN_CAP = setTimeout(termOpenFlush, TERM_OPEN_CAP_MS);
}

/* Write the collected burst as one, then show the terminal already at the
   bottom. Revealing from the write's own callback is what makes this a
   guarantee: xterm parses a large write in slices, and revealing before it has
   finished would put the slices back on screen — the same scroll, later. */
function termOpenFlush() {
  clearTimeout(TERM_OPEN_QUIET);
  clearTimeout(TERM_OPEN_CAP);
  TERM_OPEN_QUIET = TERM_OPEN_CAP = null;
  if (!TERM_OPENING) return;
  TERM_OPENING = false;
  const chunks = TERM_OPEN_CHUNKS;
  TERM_OPEN_CHUNKS = [];
  const reveal = () => {
    const host = el("pv-term");
    if (host) host.classList.remove("loading");
    if (TERM) TERM.scrollToBottom();
    // The first moment the terminal can actually take the caret, so this is
    // where opening a session usually lands it: the attempt on the opening
    // frame ran against a hidden `.xterm` and was refused.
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

/* Everything the stream delivers goes through here: collected while the opening
   burst is still arriving, straight to the terminal afterwards. Past the burst
   this is the session talking, and holding that back would be lag. */
/* Say that the page threw away bytes it had already been given.

   The server's trace proves what it sent, which is only half an answer: a gap
   reads the same whether the bytes never arrived or arrived and were dropped
   here. Every path on this side that discards output now says so, beside the
   trace, so the two can be read together instead of argued about.

   Fire-and-forget, and only on a discard, so it costs nothing in the ordinary
   case and cannot itself become a reason output stops. */
function noteTermLoss(session, reason, bytes) {
  if (!session) return;
  const note = `page dropped ${bytes} bytes: ${reason}`;
  console.warn(note);
  fetch("/api/term/note", {
    method: "POST",
    headers: { "Content-Type": "application/json", "X-Board-Token": TOKEN },
    body: JSON.stringify({ session, note }),
  }).catch(() => { /* the console line still stands */ });
}

function termReceive(bytes) {
  if (!TERM) {
    noteTermLoss(TERM_SESSION, "no terminal was mounted when output arrived", bytes.length);
    return;
  }
  if (!TERM_OPENING) { TERM.write(bytes); return; }
  TERM_OPEN_CHUNKS.push(bytes);
  clearTimeout(TERM_OPEN_QUIET);
  TERM_OPEN_QUIET = setTimeout(termOpenFlush, TERM_OPEN_QUIET_MS);
}

/* Open a link out of a session's transcript, in the real browser.

   One opener for both kinds of link the terminal produces — the bare URLs the
   web-links addon finds by pattern, and the marked-up ones Claude emits as OSC 8
   hyperlinks — because they were never going to stay in step otherwise: the
   addon's went through here and the hyperlinks fell to xterm's own handler,
   which is broken in this window, so half the links in a transcript worked and
   the more useful half did not.

   Opened straight from the click, with nothing asked first. A confirmation is
   what broke the other path: answering a modal spends the user gesture the
   browser requires, and the open that follows is refused. The window is the
   board's own, showing this machine's sessions, so a link in it is no more
   dangerous than the terminal it came from. */
function openTranscriptLink(uri) {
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

function mountTerminal(session, force) {
  const host = el("pv-term");
  if (!host || typeof Terminal === "undefined") return;
  // Reuse only when nothing has replaced the session behind that name. Review
  // kills and recreates its session, keeping the name, so reusing the old
  // attachment would leave a terminal wired to a pty that has already died.
  if (!force && TERM_SESSION === session && TERM) { fitTerminal(); return; }
  // A forced re-mount of the same session replaces the stream and keeps the
  // terminal. `force` exists because the session behind a name may have been
  // swapped for a new one, which the *stream* has to be re-opened to find out —
  // and rebuilding the terminal alongside it is what lost the transcript. A new
  // terminal starts empty and can only be refilled from the server's backlog,
  // which holds far less than the scrollback xterm was already showing, so
  // every re-mount silently cut the conversation back to the last couple of
  // megabytes. The stream resumes at the byte this reader reached, and clears
  // the screen only if the answer comes back from a different pty.
  if (TERM_SESSION === session && TERM) { attachTermStream(session, host); fitTerminal(); return; }
  closeTerminal();
  TERM_SESSION = session;
  host.innerHTML = "";

  TERM = new Terminal({
    convertEol: false,
    cursorBlink: true,
    // A marked-up link — `[#3316](https://…)`, which Claude writes as an OSC 8
    // hyperlink — is activated through here, not through the web-links addon
    // below, which only ever finds bare URLs by pattern. Left unset, xterm falls
    // back to its own handler, and that one cannot work in this window at all:
    // it asks for confirmation, then calls `window.open()` with no address and
    // assigns the location afterwards. The shell deliberately hands external
    // URLs to the real browser instead of opening a second web view, so that
    // call answers null, and xterm gives up with a line in the console. On
    // screen it was a dialog that asked, was answered, and did nothing.
    linkHandler: { activate: (ev, uri) => openTranscriptLink(uri) },
    // A literal stack, not `var(--mono)`: xterm measures the font itself and a
    // CSS custom property does not resolve in that measurement.
    fontFamily: '"Spline Sans Mono", ui-monospace, SFMono-Regular, Menlo, monospace',
    fontSize: 12,
    // Matched to what the session backend keeps, because this is now the only
    // scrollback there is: the wheel scrolls this buffer rather than asking the
    // program to scroll its own, so anything trimmed here is gone from the
    // reader's point of view however much the backend still holds.
    scrollback: 50000,
    // Read out of the stylesheet, so the terminal is the same palette as the
    // page it sits in and follows the theme with it rather than staying a fixed
    // dark panel in a light board.
    theme: termTheme(),
  });
  applyTermTheme = () => { TERM.options.theme = termTheme(); };
  if (window.FitAddon) { TERM_FIT = new window.FitAddon.FitAddon(); TERM.loadAddon(TERM_FIT); }
  // URLs in the output are clickable, iTerm-style: plain click or Cmd+click
  // both open in a new tab.
  if (window.WebLinksAddon) {
    TERM.loadAddon(new window.WebLinksAddon.WebLinksAddon((ev, uri) => openTranscriptLink(uri)));
  }
  TERM.registerLinkProvider({ provideLinks: (row, callback) => callback(pathLinks(row)) });
  // A program in the session can publish a copy as an OSC 52 escape, and this
  // is the receiving half: decode it into the real clipboard. A "?" payload is
  // the application asking to read the clipboard, which the page never answers.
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

  /* The wheel, for a program drawing on the alternate screen.

     There the reader has nothing of their own to scroll: an alternate buffer is
     one screen with no scrollback beneath it, and the conversation lives inside
     the program. A terminal in that state turns wheel events into cursor keys —
     the alternate scroll every terminal implements — so scrolling walks Claude's
     prompt history instead of its transcript, and Claude says so itself with
     "scroll wheel is sending arrow keys · use PgUp/PgDn to scroll".

     So the board sends what it asked for. Page keys rather than mouse
     reporting, because the alternative is telling the terminal to report the
     wheel — and that hands it every drag and click as well, which takes text
     selection and copy away from the reader to buy back scrolling. Keys cost
     nothing: the program is already asking to be scrolled that way. */
  let wheelTravel = 0;
  let wheelSpentAt = 0;
  host.addEventListener("wheel", ev => {
    if (TERM_SESSION !== session || !TERM) return;
    const buffer = TERM.buffer && TERM.buffer.active;
    if (!buffer || buffer.type !== "alternate") return;
    // A wheel that the program asked to have reported is its own business, and
    // sending keys as well would scroll twice for one notch.
    if (TERM.modes && TERM.modes.mouseTrackingMode !== "none") return;
    if (!ev.deltaY) return;
    ev.preventDefault();
    ev.stopPropagation();

    // Distance first, because the smallest step available here is half a screen
    // and one flick of a wheel is a burst of events: a key per event scrolled
    // several screens for a gesture meant to move a few lines. Travel is
    // accumulated and spent, so the reader gets half a screen per WHEEL_PAGE
    // pixels however their device chops that up — a trackpad's many small
    // deltas and a mouse's few large ones both arrive here.
    //
    // A wheel reports in pixels, lines or pages depending on the device, and
    // the three are not interchangeable: taking the raw number would make a
    // line-reporting mouse ~16x slower than a pixel-reporting one.
    const perLine = (TERM._core && TERM._core._renderService
      && TERM._core._renderService.dimensions.css.cell.height) || 17;
    const travelled = ev.deltaMode === 1 ? ev.deltaY * perLine
      : ev.deltaMode === 2 ? ev.deltaY * host.clientHeight
        : ev.deltaY;
    // A reversal is a new gesture, not a continuation of the last one.
    if (wheelTravel && Math.sign(travelled) !== Math.sign(wheelTravel)) wheelTravel = 0;
    wheelTravel += travelled;

    // The wheel itself, where the program asked for it. Sent as the escape a
    // terminal sends — the board only ever hid the *request* from the browser,
    // so the program is still listening — and it scrolls a line per event
    // rather than the half screen a page key is worth. That is the whole of
    // "the steps are too big": half a screen was the smallest thing a key
    // could ask for.
    if (TERM_WANTS_MOUSE) {
        const lines = Math.trunc(wheelTravel / perLine);
        if (!lines) return;
        wheelTravel -= lines * perLine;
        const up = lines < 0;
        const count = Math.min(Math.abs(lines), WHEEL_LINE_CAP);
        // Button 64 is a wheel-up press and 65 a wheel-down, in the SGR
        // encoding every terminal has spoken since 2012. The coordinates are
        // the cell under the pointer, and scrolling does not care which.
        queueTermInput(session, (up ? "\x1b[<64;1;1M" : "\x1b[<65;1;1M").repeat(count));
        return;
    }
    if (Math.abs(wheelTravel) < WHEEL_PAGE) return;

    // One key at a time, no faster than this. The excess travel is dropped
    // rather than banked, which is what stops a hard flick queueing keys the
    // session works through after the reader has already stopped — the thing
    // that made it feel like it was scrolling on its own.
    const now = Date.now();
    if (now - wheelSpentAt < WHEEL_INTERVAL_MS) return;
    wheelSpentAt = now;
    const up = wheelTravel < 0;
    wheelTravel = 0;
    queueTermInput(session, up ? "\x1b[5~" : "\x1b[6~");
  }, { capture: true, passive: false });

  // The browser's own paste event, which carries the text with it — no
  // clipboard permission, and it fires inside the gesture. Taken here rather
  // than letting xterm deliver it, because xterm would hand it over as ordinary
  // input and every newline in a multi-line paste would submit instead of
  // continuing. The board sends it as one bracketed paste instead.
  host.addEventListener("paste", (ev) => {
    const text = ev.clipboardData ? ev.clipboardData.getData("text") : "";
    ev.preventDefault();
    ev.stopPropagation();
    if (text && TERM_SESSION) sendPaste(TERM_SESSION, text);
  }, true);
  // A terminal opened into an element that has not been laid out yet measures
  // zero and settles on its 80x24 default, which is the full-width black box
  // with a small rectangle of output in the corner. So the first fit waits for
  // a frame in which the host has a size, and a ResizeObserver catches every
  // later change rather than relying on the window firing `resize`.
  //
  // The caret goes in on the same frame, and for the same reason: opening a
  // pull request should land in its session so the first thing typed reaches
  // Claude, and focusing an element that has not been laid out does not take.
  // Latched on the attempt having *worked* rather than on having been made, so
  // the retries below are what put the caret in when the first frame could not.
  let focused = false;
  const settle = () => {
    if (!TERM) return;
    if (!host.clientWidth || !host.clientHeight) { requestAnimationFrame(settle); return; }
    fitTerminal();
    if (!focused && TERM_SESSION === session) focused = focusTerminal();
  };
  requestAnimationFrame(settle);
  // Re-settle once the font is in, for the ordering where it lands after the
  // host has been laid out: `fitTerminal` refused to send a width until then,
  // so without this nothing would ask again.
  whenFontsReady(() => { if (TERM_SESSION === session) settle(); });
  // A backstop for the same class of fault: anything that changes metrics just
  // after mount (a scrollbar appearing, the header wrapping) gets one more fit.
  setTimeout(() => { if (TERM_SESSION === session) fitTerminal(); }, 350);
  if (window.ResizeObserver) {
    TERM_OBSERVER = new ResizeObserver(() => fitTerminal());
    TERM_OBSERVER.observe(host);
  }

  // Dropping a file types its path into the session, so an image or a log can
  // be handed to Claude by dragging it in.
  mountPathTarget(host, text => { if (TERM_SESSION === session) sendPaste(session, text); });

  // Everything typed goes straight through, including control keys: this is a
  // real terminal, so Ctrl-C must interrupt Claude rather than be swallowed by
  // the page as a copy shortcut.
  TERM.onData(data => queueTermInput(session, data));

  // Shift-Enter, as a newline rather than a second submit. A terminal has no
  // way to tell the two apart on its own — Enter is carriage return whatever
  // modifier is held, so both arrive as `\r` and Claude submits on each. The
  // escape that means "newline, do not submit" is `ESC` then `CR`, which is
  // what Claude's own `/terminal-setup` installs into iTerm2 and VS Code. This
  // is the same binding, for the terminal on this page.
  TERM.attachCustomKeyEventHandler(ev => {
    if (ev.type !== "keydown") return true;
    // Cmd+C and Cmd+V, as they behave in every other Mac application. The drag
    // only selects, so copying is deliberate rather than a side effect of
    // letting go — which means a selection made to *read* something never
    // overwrites whatever was on the clipboard.
    if (ev.metaKey && !ev.ctrlKey && !ev.altKey && ev.key === "c") {
      ev.preventDefault();
      termCopy();
      return false;
    }
    // ⌘W belongs to the page, which closes the view with it. Held back from the
    // program here so it is never typed into Claude; the document listener that
    // does the closing still runs, because `preventDefault` stops the default
    // action and not the event's journey up the page.
    if (ev.metaKey && !ev.ctrlKey && !ev.altKey && ev.key.toLowerCase() === "w") {
      ev.preventDefault();
      return false;
    }
    // ⌘Z and ⇧⌘Z do nothing here, as in any terminal. Let through, the app's
    // Undo would edit xterm's hidden input box and send the change to Claude.
    if (ev.metaKey && !ev.ctrlKey && !ev.altKey && ev.key.toLowerCase() === "z") {
      ev.preventDefault();
      return false;
    }
    // Cmd+V is deliberately NOT intercepted. Reading the clipboard from script
    // needs a permission Safari will not grant this far from a gesture, so the
    // page listens for the browser's own paste event instead — that carries the
    // text with it and needs no permission at all.
    if (ev.key !== "Enter") return true;
    if (!ev.shiftKey || ev.ctrlKey || ev.metaKey || ev.altKey) return true;
    queueTermInput(session, "\x1b\r");
    // Both halves are needed. Returning false stops xterm handling the key, but
    // the keypress still reaches the hidden textarea it reads input from, which
    // produces a second carriage return on its own — measured as `ESC CR` then
    // `CR`, so the line was continued and then submitted anyway.
    ev.preventDefault();
    return false;
  });

  // The board's own record of everything this session printed *before* this
  // terminal existed, written in ahead of the live stream.
  //
  // Without it the terminal can only ever show what the session still holds: a
  // pty attached to a session replays that session's scrollback, so once it has
  // rolled — or the pty was reclaimed while the session sat idle and re-attached
  // later — the earlier transcript is gone before the board is even asked. On a
  // real report the board had delivered 209 KB over six hours, the session held
  // the last 22 KB, and the terminal showed exactly that 22 KB.
  //
  // Awaited before attaching, or the live bytes would land above the history
  // they follow and the transcript would read out of order.
  fillTermHistory(session).then(() => {
    if (TERM_SESSION === session && TERM) attachTermStream(session, host);
  });
}

/* Write the board's record of this session into the terminal, oldest first.

   Bounded above by where the current pty began, so it meets the live stream's
   replay exactly once: the reader is handed each byte a single time rather than
   seeing the seam twice. A failure here is not fatal — the live stream still
   attaches and the reader gets the recent transcript, which is what they had
   before this existed. */
async function fillTermHistory(session) {
  try {
    const res = await fetch(`/api/term/history?session=${encodeURIComponent(session)}`);
    if (!res.ok) return;
    const bytes = new Uint8Array(await res.arrayBuffer());
    // The reader may have moved on while this was in flight; writing then would
    // put one session's history into another's terminal.
    if (TERM_SESSION !== session || !TERM) return;
    // Where the stream must start so it does not paint this history again. The
    // backlog behind that point is screen paints, not a transcript: replaying
    // it re-runs every clear and every absolute cursor move, which either wipes
    // the scrollback above it or lands on top of it and interleaves two
    // messages. Taken even when the history came back empty — the reason to
    // skip the backlog is that it is raw paints, not that we had something
    // better to show instead.
    const cursor = res.headers.get("X-Board-Cursor");
    if (cursor) TERM_CURSOR = cursor;
    if (!bytes.length) return;
    TERM.write(bytes);
  } catch (err) {
    // Reported rather than swallowed: a terminal that silently starts at the
    // wrong place is the exact failure this whole path exists to end.
    console.warn("the session's earlier history could not be loaded:", err);
  }
}

/* Open the output stream for a mounted terminal, resuming where the last one
   stopped when there was one.

   Split from the mount because the two are not the same event. A stream has to
   be replaced whenever the session behind a name may have been swapped, and the
   terminal it writes into does not: rebuilding that as well is what threw away
   the reader's history, since a new terminal can only be refilled from the
   server's backlog, and the backlog is a fraction of the scrollback xterm was
   holding. */
function attachTermStream(session, host) {
  if (TERM_STREAM) { TERM_STREAM.close(); TERM_STREAM = null; }
  // Where the last stream got to, so this one carries on from the same byte
  // instead of repainting everything the terminal already shows. Empty on a
  // terminal built from nothing, which is exactly when a full repaint is right.
  const from = TERM_CURSOR;
  const at = from ? `&from=${encodeURIComponent(from)}` : "";
  TERM_STREAM = new EventSource(`/api/term?session=${encodeURIComponent(session)}${at}`);
  TERM_STREAM.addEventListener("backend", (ev) => {
    if (TERM_SESSION !== session) return;
    let info = {};
    try { info = JSON.parse(ev.data) || {}; } catch (err) { info = {}; }
    TERM_WANTS_MOUSE = !!info.mouse;
    // The session was replaced behind its name, so this is a different pty and
    // what is on screen belongs to one that no longer exists. The server has
    // already refused the resume offset for the same reason and is about to
    // repaint from the new pty's first byte, so the old transcript is cleared
    // rather than left above it.
    if (from && info.epoch && info.epoch !== from.split(":")[0]) {
      TERM_CURSOR = null;
      if (TERM) TERM.reset();
    }
  });
  // Re-announce the size on every (re)connect, not just on layout changes: a
  // reconnect means the server opened a fresh pty, and a fresh pty is 80x24
  // until told otherwise — and after a board restart or idle sweep nothing
  // else would ever send the size again.
  TERM_STREAM.onopen = () => {
    if (TERM_SESSION !== session) return;
    // A reconnect is a fresh pty at its own default size, so the size it was
    // last told does not apply to it and the dedupe must not suppress this one.
    TERM_SENT_ROWS = TERM_SENT_COLS = 0;
    // And a fresh pty re-hydrates the whole scrollback, so the burst about to
    // arrive is collected rather than painted as it lands.
    termOpenArm(host);
    fitTerminal();
  };
  // Every handler checks the terminal is still the one this stream was opened
  // for. `closeTerminal` closes the stream, so a remount should stop these on
  // its own, but the handlers write into whatever terminal is current rather
  // than the one they were created beside — so anything still in flight would
  // land one session's output in another's window. The guard makes that
  // impossible rather than merely unlikely.
  TERM_STREAM.onmessage = ev => {
    if (TERM && TERM_SESSION === session) {
      // Kept for the next stream on this terminal. Recorded whether the bytes
      // are painted now or collected first, because both are bytes this reader
      // has been given and neither should arrive a second time.
      if (ev.lastEventId) TERM_CURSOR = ev.lastEventId;
      termReceive(termDecode(ev.data));
      return;
    }
    // Deliberate — this stream belongs to a terminal that is no longer mounted,
    // and writing it into whatever replaced it would be worse. Still recorded,
    // because from the reader's side it is output that was sent and never seen,
    // which is indistinguishable from the loss being chased.
    noteTermLoss(session, TERM ? "its stream outlived the mounted terminal"
      : "the terminal was gone when its stream delivered", termDecode(ev.data).length);
  };
  // The server could not keep every byte for this reader (it fell further
  // behind than the runaway cap allows), so there is a real hole in the stream
  // right here. Drawn as a seam rather than left silent: a labelled gap is a
  // fact, an unlabelled one reads as the session having lost the text.
  TERM_STREAM.addEventListener("gap", () => {
    if (TERM && TERM_SESSION === session) {
      termReceive(new TextEncoder().encode(
        "\r\n\x1b[2m— the view fell too far behind and some output could not be kept; " +
        "this session's transcript has a gap here —\x1b[0m\r\n"));
    }
  });
  TERM_STREAM.onerror = () => {
    if (TERM_SESSION !== session) return;
    // An EventSource reconnects by itself, so an error is usually a blip rather
    // than an ending. Only a stream it has given up on is worth reporting, and
    // saying so on every blip is what made a live session read as a dead one.
    if (TERM_STREAM && TERM_STREAM.readyState === EventSource.CLOSED && TERM) {
      // Ahead of the notice, or it would be written straight through while the
      // history it belongs after was still being collected — the end of the
      // session announced above the session.
      termOpenFlush();
      TERM.write("\r\n\x1b[2m— this session has ended —\x1b[0m\r\n");
    }
  };
}

// A terminal is a byte stream, so keystrokes need both order and delivery. They
// used to go out as one fire-and-forget POST each, which gives neither: parallel
// requests can arrive out of order, and a failed one was discarded silently, so
// what was typed simply never reached the session and nothing said so. One
// request at a time, in order, retried, and only reported once it has actually
// been given up on.
const TERM_SEND_RETRIES = 4;
// Comfortably under the server's own 4096-byte ceiling once encoded, and large
// enough that fast typing and pastes coalesce instead of queueing per key.
const TERM_SEND_CHUNK = 1024;
let TERM_QUEUE = [];
let TERM_SENDING = false;

function queueTermInput(session, data) {
  TERM_QUEUE.push(data);
  flushTermInput(session);
}

/* Throw away input that can no longer be delivered, and say so when there was
   any to throw away.

   Every other failure on this path already reports itself; these did not, and
   silence is the worst possible answer here. What was typed is gone, the board
   looks perfectly healthy, and the only clue is a reply that never comes — from
   the reader's side indistinguishable from the session simply being slow. It is
   also what made a genuinely unrelated fault take an afternoon to find, because
   "my message vanished" matched half a dozen causes and none of them announced
   itself. Quiet when the queue is empty, which is the ordinary case. */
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
      // The session is re-checked every pass: input queued for a terminal the
      // reader has since navigated away from belongs to nothing, and replaying
      // it into whatever they opened next would be worse than dropping it.
      // Dropped out loud, because it is still input that was typed and lost.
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
      for (let attempt = 0; attempt < TERM_SEND_RETRIES && !sent; attempt++) {
        if (attempt) await new Promise(r => setTimeout(r, 120 * attempt));
        try {
          const res = await fetch("/api/term/input", {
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
  // Character width comes from the font, so a fit measured before the webfont
  // has loaded reads the fallback and lands on the wrong column count. Fitting
  // again afterwards puts the screen right but cannot put the history right:
  // Claude wraps what it prints to the width it was told, so scrolling up
  // lands in a block of text wrapped half as wide as the pane around it. So
  // the size is not sent at all until the measurement can be trusted, rather
  // than sent wrong and corrected.
  if (!FONTS_READY) return;
  try { if (TERM_FIT) TERM_FIT.fit(); } catch (e) { /* not laid out yet */ }
  if (!TERM_SESSION) return;
  // Same reasoning for a repeat: every announced size is a pty resize and a
  // full redraw from whatever is running, and a redraw is what gets written to
  // the history. Re-announcing a size the far side already has buys nothing and
  // costs a duplicated screen in the scrollback.
  if (TERM.rows === TERM_SENT_ROWS && TERM.cols === TERM_SENT_COLS) return;
  TERM_SENT_ROWS = TERM.rows;
  TERM_SENT_COLS = TERM.cols;
  // The far side has to be told the size, or a full-screen interface draws to
  // 80x24 whatever the window is.
  fetch("/api/term/resize", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ session: TERM_SESSION, rows: TERM.rows, cols: TERM.cols }),
  }).catch(() => {});
}

// The clipboard write goes through the board, which pipes it to `pbcopy`.
// Neither browser route works here: a terminal selection reaches this handler
// long after the mouse gesture that made it, and Safari refuses a clipboard
// write that far from a user action. That refusal used to be swallowed and the
// toast shown regardless, so every copy reported success and left the clipboard
// untouched. Nothing is claimed now until the board says it landed.
async function copySelection(text) {
  const shown = text.length > 40 ? text.slice(0, 40) + "…" : text;
  try {
    const res = await fetch("/api/clipboard", {
      method: "POST",
      headers: { "Content-Type": "application/json", "X-Board-Token": TOKEN },
      body: JSON.stringify({ text }),
    });
    const body = await res.json().catch(() => ({}));
    if (res.ok && body.ok) toast(`Copied ${shown}`);
    else toast(body.error || `the copy did not reach the clipboard (${res.status})`, null, true);
  } catch (err) {
    toast(`the copy did not reach the clipboard: ${err}`, null, true);
  }
}

// The board's own bars move the window in the native shell, as a title bar
// does. The shell keeps a real title bar, but the page runs up underneath it,
// so only the strip it covers could drag: the lower part of the band took every
// press and the window would not move from it. A web view cannot mark a drag
// region, so the press is named to the shell, which starts the drag from it.
// Controls in a bar keep their own clicks, and in a browser there is no shell
// to ask, so this does nothing there.
//
// The strip above a bar moves it too. That is where the title bar sits, under
// the traffic lights, but the page paints it as its own top inset, so a press
// there landed on the surface behind the bar and the window stayed put. Only
// the stretch above the bar counts: the gaps between the columns below it are
// the page's.
const WINDOW_DRAG_MESSAGE = "windowDrag";
const WINDOW_DRAG_BARS = ".band, .runnerbar";
const WINDOW_DRAG_KEEPS = "button, select, input, textarea, a, label, .accts, .link, .rtabs";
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

document.addEventListener("mousedown", ev => {
  const shell = window.webkit && window.webkit.messageHandlers
    && window.webkit.messageHandlers[WINDOW_DRAG_MESSAGE];
  if (shell && startsWindowDrag(ev)) shell.postMessage(null);
});

// The selection as text somebody can paste somewhere else.
//
// `TERM.getSelection()` hands back the character grid: every row padded to the
// selection rectangle, each row carrying the left gutter the output was drawn
// with, and every line the terminal wrapped broken at the width it happened to
// be. Paste that into an email and it arrives indented and hard-wrapped at a
// column that meant something only inside the terminal.
//
// None of that is in the text — it is the grid the text was drawn on. So the
// selection is rebuilt from the buffer instead, which still knows two things
// the flattened string has lost:
//
//   * `isWrapped` marks a row as the continuation of the one above it, so the
//     rows the terminal split can be joined back into the line that was
//     written. A row the program ended itself is not flagged, and stays its
//     own line.
//   * the columns are still columns, so the indent every line shares is
//     removable without touching the indent that is real — a code block
//     nested inside a bullet keeps its shape, because only the *common* prefix
//     goes.
//
// Falls back to the raw selection if the buffer API is not there, since a
// slightly ugly copy beats none.
//
// The first of those two is only half the story on the alternate screen, which
// is where Claude's full-screen renderer draws. It lays out every row itself, so
// the terminal never wraps anything and never sets `isWrapped`: a paragraph
// arrives as rows the terminal believes are separate lines, broken at the pane
// width and carrying the message's gutter. `reflowScreenRows` rejoins those.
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
  // The glyphs Claude heads a message (⏺) and a status line (✻) with sit in the
  // gutter, so they go with it rather than holding every line's indent at zero.
  const lines = texts.map((l) => l.replace(/^(\s*)[⏺✻] /, "$1  "));

  // Measured over the lines that have content: a blank line has no indent to
  // speak of, and counting it as zero would make every dedent a no-op.
  const indents = lines
    .filter((l) => l.trim())
    .map((l) => (l.match(/^[ \t]*/) || [""])[0].length);
  const shared = indents.length ? Math.min.apply(null, indents) : 0;
  return lines.map((l) => (l.trim() ? l.slice(shared) : "")).join("\n");
}

// Where a paragraph or list item's text starts after its marker, and what starts
// a new one. A continuation row sits at the text column, never at the marker.
const SCREEN_ITEM_START = /^(?:[-*•⏺✻]|\d+[.)])\s/;

// Rows drawn by a program that wraps its own text, joined back into lines.
//
// A row carries on the one above when it sits at the paragraph's text column,
// does not start an item of its own, and its first word would not have fitted
// on the row above. That last test is the word-wrapper's own rule run
// backwards: it moves a word down only when there is no room for it, so a line
// that stopped with room to spare ended there on purpose.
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

// Cmd+C. The terminal owns the selection, so the page reads it directly. Silent
// when nothing is selected: Cmd+C with an empty selection is ordinary, not a
// failure.
async function termCopy() {
  const own = selectionAsText();
  if (own) await copySelection(own);
}

// Cmd+V. The clipboard is read here because only the page can read it, and the
// text is handed to the board to deliver as one bracketed paste — sent as
// keystrokes, every newline in a multi-line paste would submit instead of
// continuing.
async function termPaste(session) {
  let text = "";
  try {
    text = await navigator.clipboard.readText();
  } catch {
    // Safari refuses a clipboard read outside a gesture it recognises, and
    // there is no fallback that could read it another way — so say what is
    // missing rather than pasting nothing and looking broken.
    toast("the browser would not let the board read the clipboard", null, true);
    return;
  }
  if (!text) return;
  await sendPaste(session, text);
}

async function sendPaste(session, text) {
  try {
    const res = await fetch("/api/term/paste", {
      method: "POST",
      headers: { "Content-Type": "application/json", "X-Board-Token": TOKEN },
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

/* Dropping or pasting a file gives its path, the way dragging one into iTerm
   does — which is the form Claude Code reads, so an image dropped here is one
   it can open.

   The path cannot come from the drag. A browser hands over a dropped file's
   bytes and withholds where they came from: `File.name` is a bare filename with
   nothing to resolve it against, and WebKit sanitises the file URL out of the
   pasteboard, so `text/uri-list` arrives empty. A pasted screenshot is further
   still from having a path — there is no file behind it at all.

   So the bytes are sent to the board, which writes them under its own state
   directory and answers with where they went. That is a copy rather than the
   original, which is the trade: a real path that opens beats a location the
   page is never told. A drag that *does* carry one is used as-is, since naming
   the user's own file is better when it is on offer. */
function mountPathTarget(node, deliver) {
  const stop = ev => { ev.preventDefault(); ev.stopPropagation(); };
  node.addEventListener("dragover", ev => { stop(ev); ev.dataTransfer.dropEffect = "copy"; });
  node.addEventListener("drop", ev => { stop(ev); handOffFiles(ev.dataTransfer, deliver); });
  node.addEventListener("paste", ev => {
    // Only a file needs somewhere to live. A text paste is the browser's to
    // handle, and intercepting it here would break ordinary pasting.
    if (!ev.clipboardData || !(ev.clipboardData.files || []).length) return;
    stop(ev);
    handOffFiles(ev.clipboardData, deliver, true);
  });
}

async function handOffFiles(dt, deliver, pasted) {
  const paths = await transferPaths(dt, pasted);
  if (!paths.length) return;
  // Space-separated and each one quoted, so several files read as several
  // arguments and a path with a space in it stays one.
  deliver(paths.map(shellQuote).join(" ") + " ");
}

async function transferPaths(dt, pasted) {
  if (!dt) return [];
  const named = uriListPaths(dt);
  if (named.length) return named;
  // Taken before anything is awaited. The browser empties a paste's clipboard
  // data once its event has been dispatched, so after the pasteboard question
  // below a captured screenshot would be gone, and the fallback for a clipboard
  // the board could not read would find no file at all.
  const files = Array.from(dt.files || []);
  // A paste asks the board what is actually on the pasteboard before trusting
  // the bytes in hand. For a file copied rather than captured — picked up in
  // Finder, or arriving from a phone — macOS offers a reference and a promise,
  // and the page is handed the one thing it can be given synchronously: the
  // file's icon. Those bytes are a real PNG of the wrong picture, so nothing
  // here can tell they are wrong; the board reads the pasteboard itself.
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

/* Hand one file's bytes to the board and take back the path it wrote them to.
   Sent as its own body rather than encoded into a JSON field: a photo is
   megabytes, and base64 inside a control message would be a third larger again
   and would have to be held in memory twice to build. */
async function storeFile(file) {
  try {
    const res = await fetch(`/api/drop?name=${encodeURIComponent(file.name || "file")}`, {
      method: "POST",
      headers: { "Content-Type": "application/octet-stream", "X-Board-Token": TOKEN },
      body: file,
    });
    const body = await res.json().catch(() => ({}));
    if (res.ok && body.path) return body.path;
    toast(body.error || `that file did not reach the board (${res.status})`, null, true);
  } catch (err) {
    toast(`that file did not reach the board: ${err}`, null, true);
  }
  return null;
}

/* What the machine's own pasteboard says is being pasted, which the page is
   never told faithfully. Answering with nothing is ordinary — a clipboard
   holding a capture rather than a file, a machine that cannot be asked — and
   the caller falls back to the bytes it was handed. A failure is silent for
   the same reason: this is an attempt at something better, not the only way
   through. */
async function clipboardPaths() {
  try {
    const res = await fetch("/api/clipboard/files", { headers: { "X-Board-Token": TOKEN } });
    const body = await res.json().catch(() => ({}));
    return res.ok && Array.isArray(body.paths) ? body.paths : [];
  } catch (err) {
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

/* Splice text in at the caret, the way typing it would. Anything the user had
   selected is replaced, and the caret lands after what was inserted so they can
   keep writing. */
function insertAtCaret(box, text) {
  box.focus();
  // `insertText` puts the edit on the box's undo stack. Assigning `value` would
  // wipe that stack, so ⌘Z could no longer take back what was typed before.
  if (document.execCommand("insertText", false, text)) return;
  const at = box.selectionStart ?? box.value.length;
  box.setRangeText(text, at, box.selectionEnd ?? at, "end");
}

function shellQuote(path) {
  return /^[A-Za-z0-9_@%+=:,./-]+$/.test(path) ? path : "'" + path.replace(/'/g, "'\\''") + "'";
}

// A path in the output is not a link and the browser cannot make it one: a page
// served over http may not navigate to `file://`, and no web API reveals a file
// in Finder. So the match is made here and the reveal is done by the board, the
// same split the clipboard uses above.
//
// Two segments are required, so `/Users/kevin` is offered and `/ios-run` is not:
// slash commands are all over this output, and offering one as a path only earns
// an error toast when it turns out not to exist.
//
// A path under the home folder is offered as `~/…` too, with any number of
// segments, since no slash command starts with a tilde. Claude writes paths that
// way as often as it writes them in full, and matching only a leading `/` left
// every one of those plain text. The board expands the `~` when revealing it.
const PATH_RE = /(^|[\s'"`(<[])(~\/[^/\s'"`)>\]]+(?:\/[^/\s'"`)>\]]+)*|\/[^/\s'"`)>\]]+(?:\/[^/\s'"`)>\]]+)+)/g;
// Prose puts these after a path far more often than a name ends with one.
const PATH_TRAILING = /[.,;:!?]+$/;
// `file.swift:107` and `file.swift:107:4` are how this repo cites code, so that
// suffix is stripped rather than sent to `open`, which would only report that no
// such file exists. Finder cannot select a line, so the file itself is revealed.
const PATH_LINE_SUFFIX = /:\d+(?::\d+)?$/;

// Only the row's own text is searched, so a path wrapped across two rows is not
// offered. Stitching wrapped rows would have to guess where the path resumes,
// and a link that reveals the wrong thing is worse than one that is absent.
function pathLinks(row) {
  if (!TERM) return undefined;
  const buf = TERM.buffer.active;
  // `row` is already an absolute, 1-based buffer line — xterm's own
  // `OscLinkProvider` resolves the identical argument as `lines.get(e - 1)`.
  // Adding `viewportY` counted the scroll offset twice, so every lookup landed
  // on a different line than the one under the pointer and no link was ever
  // offered where the mouse was.
  const line = buf.getLine(row - 1);
  if (!line) return undefined;
  const text = line.translateToString(true);
  const links = [];
  PATH_RE.lastIndex = 0;
  let m;
  while ((m = PATH_RE.exec(text)) !== null) {
    const matched = m[2].replace(PATH_TRAILING, "");
    const path = matched.replace(PATH_LINE_SUFFIX, "");
    if (!path.includes("/", 1)) continue;
    const start = m.index + m[1].length;
    // The underline covers the cited line number too, since that is the whole
    // reference the eye reads as one thing.
    links.push({
      range: { start: { x: start + 1, y: row }, end: { x: start + matched.length, y: row } },
      text: path,
      activate: (ev, uri) => revealPath(uri),
    });
  }
  return links.length ? links : undefined;
}

async function revealPath(path) {
  try {
    const res = await fetch("/api/reveal", {
      method: "POST",
      headers: { "Content-Type": "application/json", "X-Board-Token": TOKEN },
      body: JSON.stringify({ path }),
    });
    const body = await res.json().catch(() => ({}));
    if (res.ok && body.ok) toast(body.message || `Showed ${path}`);
    else toast(body.error || `that path could not be shown (${res.status})`, null, true);
  } catch (err) {
    toast(`that path could not be shown: ${err}`, null, true);
  }
}

function closeTerminal() {
  // Held before anything is torn down: the reports below name the session that
  // lost the bytes, and `TERM_SESSION` is cleared halfway through this function
  // — read after that, every one of them would be addressed to nobody and
  // silently dropped by the very reporting meant to end silent drops.
  const closing = TERM_SESSION;
  if (TERM_OBSERVER) { TERM_OBSERVER.disconnect(); TERM_OBSERVER = null; }
  if (TERM_STREAM) { TERM_STREAM.close(); TERM_STREAM = null; }
  if (TERM) { TERM.dispose(); TERM = null; }
  TERM_FIT = null;
  TERM_SESSION = null;
  // Anything still queued has nowhere to go now, and is reported rather than
  // discarded quietly. Only a genuine move gets this far — a reconnect to the
  // same session keeps its terminal and never calls in here — so this only ever
  // speaks about input that really was lost.
  dropTermQueue("its terminal closed first");
  TERM_SENT_ROWS = TERM_SENT_COLS = 0;
  // Dropped rather than flushed: the terminal they were collected for has just
  // been disposed, so there is nothing to write them into. Leaving the timers
  // armed would fire a flush at whatever gets mounted next, and leaving the
  // class on would hide it. Said out loud, because these are bytes the server
  // sent and the reader never saw — which is the loss being chased.
  clearTimeout(TERM_OPEN_QUIET);
  clearTimeout(TERM_OPEN_CAP);
  TERM_OPEN_QUIET = TERM_OPEN_CAP = null;
  TERM_OPENING = false;
  if (TERM_OPEN_CHUNKS.length) {
    let lost = 0;
    for (const c of TERM_OPEN_CHUNKS) lost += c.length;
    noteTermLoss(closing, "its terminal closed while the opening burst was still collecting", lost);
  }
  TERM_OPEN_CHUNKS = [];
  // Meaningless to the next terminal, which starts empty and must be filled
  // from the oldest byte the server still holds rather than resumed into.
  TERM_CURSOR = null;
  const host = el("pv-term");
  if (host) host.classList.remove("loading");
}

window.addEventListener("resize", () => { if (TERM) fitTerminal(); });
