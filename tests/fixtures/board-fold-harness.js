// Drives the page's own fold decision: when a `/pr` run's work card collapses
// into the card of the pull request it opened, and — the half that matters —
// every way it comes straight back.
//
// The rule the board depends on is that nothing is ever removed on the absence
// of evidence. A card folds only where the server positively resolved the run
// to a pull request AND the queue actually drew that pull request's card
// somewhere a reader can see it. Lose either and the work card is exactly where
// it was, because the alternative is a running session with no surface at all.

let failures = 0;
function check(name, fn) {
  try {
    fn();
    console.log("  ok  " + name);
  } catch (err) {
    failures++;
    console.log("FAIL: " + name + "\n      " + err.message);
  }
}
function eq(actual, expected, what) {
  if (actual !== expected) throw new Error(`${what}: expected ${expected}, got ${actual}`);
}

// --- the page's surroundings, stubbed to the little these functions touch ---
function esc(s) { return String(s); }
function ageSpan(ts) { return `<span class="age-live">${ts}</span>`; }
function tickAges() {}
const PIN_GLYPH = "\u{1F4CC}";
let STATE = null;
const NODES = {};
function el(id) {
  if (!NODES[id]) NODES[id] = { textContent: "", innerHTML: "" };
  return NODES[id];
}

const RUN = { id: "a1b2c3d4e5f6", prompt: "fold the work card", title: "fold the work card",
              session: "patchly-work-a1b2c3d4e5f6", running: true, started_at: 100, created_at: 90 };
const SAVED = { id: "ffffffffffff", prompt: "not started yet", session: null, running: false,
                created_at: 90 };

function panelHtml() {
  renderWork();
  return NODES.work.innerHTML;
}

function setUp({ folded = {}, hosts = [], todos = [RUN, SAVED] } = {}) {
  STATE = { todos };
  WFLOW = {};
  WORK_ATTENTION = {};
  WORK_FOLDED = folded;
  FOLD_HOSTS = new Set(hosts.map(String));
}

// --- the fold itself -------------------------------------------------------
check("a run resolved to a drawn card folds out of the work panel", () => {
  setUp({ folded: { [RUN.id]: "7" }, hosts: [7] });
  eq(foldsIntoCard(RUN.id), true, "the run folds");
  const html = panelHtml();
  eq(html.includes(RUN.title), false, "the work panel still drew the folded card");
  eq(html.includes(SAVED.prompt), true, "the panel dropped a card that never folded");
});

check("and the panel says why it is empty rather than calling live work absent", () => {
  setUp({ folded: { [RUN.id]: "7" }, hosts: [7], todos: [RUN] });
  const html = panelHtml();
  eq(html.includes("No work in flight"), false, "a running /pr run was reported as no work at all");
  eq(html.includes("shown on the pull request"), true, "the empty panel never says where the work went");
});

// --- and every way it must come back ---------------------------------------
check("a run the server could not attribute keeps its own card", () => {
  setUp({ folded: {}, hosts: [7] });
  eq(foldsIntoCard(RUN.id), false, "an unattributed run folded anyway");
  eq(panelHtml().includes(RUN.title), true, "an unattributed run lost its card");
});

check("a pull request whose card was not drawn does not swallow the card", () => {
  setUp({ folded: { [RUN.id]: "7" }, hosts: [] });
  eq(foldsIntoCard(RUN.id), false, "the run folded into a card nobody drew");
  eq(panelHtml().includes(RUN.title), true, "the run lost its card to a card that is not on screen");
});

check("attribution to one pull request never folds into another", () => {
  setUp({ folded: { [RUN.id]: "7" }, hosts: [8] });
  eq(foldsIntoCard(RUN.id), false, "the run folded against the wrong number");
});

check("a run whose session has ended folds and keeps saying so", () => {
  const ended = { ...RUN, running: false };
  setUp({ folded: { [ended.id]: "7" }, hosts: [7], todos: [ended] });
  eq(foldsIntoCard(ended.id), true, "an ended run stopped folding");
  eq(foldedState(ended).word.includes("ended"), true, "an ended session is not named as ended");
});

// --- the row the pull request's card carries -------------------------------
check("the folded row carries the run's name, its state and a way in", () => {
  setUp({ folded: { [RUN.id]: "7" }, hosts: [7] });
  const row = foldedRows(7);
  eq(row.includes(RUN.title), true, "the row does not name the run");
  eq(row.includes("/pr running"), true, "the row does not say the run is running");
  eq(row.includes('data-todo="opensession"'), true, "the row offers no way into the session");
  eq(row.includes(`data-id="${RUN.id}"`), true, "the row's Open button names no session");
});

check("a card carrying nothing draws no row at all", () => {
  setUp({ folded: { [RUN.id]: "7" }, hosts: [7] });
  eq(foldedRows(8), "", "a pull request drew a row for somebody else's run");
  setUp({ folded: {}, hosts: [7] });
  eq(foldedRows(7), "", "a pull request drew a row for an unattributed run");
});

check("the row reports its own wait only where the card is not already reporting it", () => {
  setUp({ folded: { [RUN.id]: "7" }, hosts: [7] });
  WORK_ATTENTION = { [RUN.id]: 50 };
  eq(foldedRows(7).includes("waiting"), true, "a waiting session was silent on the card");
  WFLOW = { 7: { attention: 50 } };
  eq(foldedRows(7).includes("waiting"), false, "the same wait was reported twice on one card");
});

if (failures) {
  console.log(`FAIL: ${failures} fold check(s) failed`);
  process.exit(1);
}
