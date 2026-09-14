// Drives `assertInputModes()` (extracted from scripts/board/web/index.html).
//
// The page turns mouse reporting on for a backend that owns its own scrollback,
// because that is how the wheel reaches tmux's history. For a backend where the
// browser owns the scrollback the same assertion is exactly wrong: it hands the
// wheel and every drag to Claude, so the reader can neither scroll nor select.
//
// Which means the answer for a backend that has not announced itself yet is
// "assert nothing". Both callers run before the announcement can arrive — one an
// animation frame after mount, one when the connection opens, against a `kind`
// written into the stream after the headers — so treating unknown as tmux broke
// the first session opened on a fresh page and only that one, every later open
// reading an answer the previous stream had left behind.
//
// Nothing takes a mode back off once the reader's terminal has been told, so of
// the two defaults only silence is recoverable: a tmux session asserts the
// moment its backend lands.
let WRITTEN = "";
let TERM = { write: (s) => { WRITTEN += s; } };
let TERM_BACKEND = null;
let fails = 0;

// The mouse-reporting request itself. Matched rather than compared whole, so
// this does not fail over an unrelated mode joining the same escape.
const MOUSE = "1000h";

function run(name, backend, wantMouse) {
  TERM_BACKEND = backend;
  WRITTEN = "";
  assertInputModes();
  const got = WRITTEN.includes(MOUSE);
  if (got === wantMouse) { console.log("  ok  " + name); return; }
  fails++;
  console.log("  FAIL " + name + " — mouse reporting asserted: " + got +
    ", wanted " + wantMouse + " (wrote " + JSON.stringify(WRITTEN) + ")");
}

run("a backend that has not announced itself asserts nothing", null, false);
run("and neither does one whose announcement failed to parse", "", false);
run("a zmx session is left exactly as the application asked", "zmx", false);
run("an unrecognised backend is not assumed to want it either", "screen", false);
run("a tmux session gets its mouse modes", "tmux", true);

// The belt to that brace goes out with them, never on its own: it is what stops
// a wheel becoming arrow keys, and it only makes sense beside the request.
TERM_BACKEND = "tmux";
WRITTEN = "";
assertInputModes();
if (WRITTEN.includes("1007l")) {
  console.log("  ok  the alternate-scroll guard rides with them");
} else {
  fails++;
  console.log("  FAIL the alternate-scroll guard rides with them — wrote " + JSON.stringify(WRITTEN));
}

// A terminal that has gone away is not written into, whatever the backend says.
TERM = null;
TERM_BACKEND = "tmux";
assertInputModes();
console.log("  ok  a disposed terminal is not written into");

if (fails) process.exit(1);
