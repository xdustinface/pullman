// Drives the page's fold decision: a work session's card folds into its pull
// request's card only when the server resolved that pull request and the queue
// drew its card. Otherwise the work card stays, so a running session never
// loses its surface.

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

const RUN = { id: "a1b2c3d4e5f6", prompt: "fold the work card", title: "fold the work card",
              session: "rocket-work-a1b2c3d4e5f6", running: true, started_at: 100, created_at: 90 };
const SAVED = { id: "ffffffffffff", prompt: "not started yet", session: null, running: false,
                created_at: 90 };

function panelHtml() {
  renderWork();
  return el("work").innerHTML;
}

function setUp({ folded = {}, hosts = [], todos = [RUN, SAVED] } = {}) {
  STATE = { todos, panels: { github: { present: true } } };
  WFLOW = {};
  WORK_ATTENTION = {};
  WORK_WAITS = {};
  WORK_FOLDED = folded;
  ENDING_WORK.clear();
  FOLD_HOSTS = new Set(hosts.map(String));
}

// --- the fold itself -------------------------------------------------------
check("a run resolved to a drawn card folds out of the work panel", () => {
  setUp({ folded: { [RUN.id]: ["7"] }, hosts: [7] });
  eq(foldsIntoCard(RUN), true, "the run folds");
  const html = panelHtml();
  eq(html.includes(RUN.title), false, "the work panel still drew the folded card");
  eq(html.includes(SAVED.prompt), true, "the panel dropped a card that never folded");
});

check("and the panel says why it is empty rather than calling live work absent", () => {
  setUp({ folded: { [RUN.id]: ["7"] }, hosts: [7], todos: [RUN] });
  const html = panelHtml();
  eq(html.includes("No work in flight"), false, "a running work session was reported as no work at all");
  eq(html.includes("shown on the pull request"), true, "the empty panel never says where the work went");
});

// --- and every way it must come back ---------------------------------------
check("a run the server could not attribute keeps its own card", () => {
  setUp({ folded: {}, hosts: [7] });
  eq(foldsIntoCard(RUN), false, "an unattributed run folded anyway");
  eq(panelHtml().includes(RUN.title), true, "an unattributed run lost its card");
});

check("a pull request whose card was not drawn does not swallow the card", () => {
  setUp({ folded: { [RUN.id]: ["7"] }, hosts: [] });
  eq(foldsIntoCard(RUN), false, "the run folded into a card nobody drew");
  eq(panelHtml().includes(RUN.title), true, "the run lost its card to a card that is not on screen");
});

check("attribution to one pull request never folds into another", () => {
  setUp({ folded: { [RUN.id]: ["7"] }, hosts: [8] });
  eq(foldsIntoCard(RUN), false, "the run folded against the wrong number");
});

check("a run whose session has ended folds and keeps saying so", () => {
  const ended = { ...RUN, running: false };
  setUp({ folded: { [ended.id]: ["7"] }, hosts: [7], todos: [ended] });
  eq(foldsIntoCard(ended), true, "an ended run stopped folding");
  eq(foldedState(ended).word.includes("ended"), true, "an ended session is not named as ended");
});

// --- the row the pull request's card carries -------------------------------
check("the folded row carries the run's name, its state, a way in and a delete", () => {
  setUp({ folded: { [RUN.id]: ["7"] }, hosts: [7] });
  const row = foldedRows(7);
  eq(row.includes(RUN.title), true, "the row does not name the run");
  eq(row.includes("session running"), true, "the row does not say the run is running");
  eq(row.includes(`data-todo="opensession" data-id="${RUN.id}"`), true, "the row offers no way into the session");
  eq(row.includes(`data-todo="delete" data-id="${RUN.id}"`), true, "the row offers no way to delete the session");
  eq(row.includes('aria-label="Delete this work session"'), true, "the icon button has no name");
});

check("a card carrying nothing draws no row at all", () => {
  setUp({ folded: { [RUN.id]: ["7"] }, hosts: [7] });
  eq(foldedRows(8), "", "a pull request drew a row for somebody else's run");
  setUp({ folded: {}, hosts: [7] });
  eq(foldedRows(7), "", "a pull request drew a row for an unattributed run");
  setUp({ folded: { [RUN.id]: ["7"] }, hosts: [7] });
  ENDING_WORK.set(RUN.id, null);
  eq(foldedRows(7), "", "a session being deleted kept its row");
});

check("a merged card carries its folded run, and only its own", () => {
  setUp({ folded: { [RUN.id]: ["7"] }, hosts: [7, 8] });
  const card = n => prCard({ number: n, state: "MERGED", title: "merged pull" });
  eq(card(7).includes(`data-id="${RUN.id}"`), true, "the merged card hid the run folded into it");
  eq(card(8).includes("foldwork"), false, "a merged card drew a run that is not its own");
  WFLOW = { 7: { attention: 50 } };
  WORK_ATTENTION = { [RUN.id]: 50 };
  eq(card(7).includes("chip idle"), true, "an idle session was silent on its merged card");
});

check("a merged card holds back its exit while a session prints, unless its own work session may be working", () => {
  const exit = () => prCard({ number: 7, state: "MERGED", title: "merged pull" }).includes("data-pr-dismiss");
  setUp({ folded: { [RUN.id]: ["7"] }, hosts: [7] });
  WF_BUSY = new Set(["7"]);
  eq(exit(), true, "a working work session hid the exit that asks about it");
  WORK_ATTENTION = { [RUN.id]: 50 };
  eq(exit(), false, "another session's work was cut off without a question");
  setUp({ hosts: [7] });
  eq(exit(), false, "a busy card with no work session offered its exit");
  setUp({ folded: { [RUN.id]: ["7"] }, hosts: [7], todos: [{ ...RUN, pinned: true }] });
  eq(exit(), false, "a pinned run, which stays, offered an exit that asks nothing");
  WF_BUSY = new Set();
  eq(exit(), true, "a quiet merged card offered no exit");
});

check("the row reports its own wait only where the card is not already reporting it", () => {
  setUp({ folded: { [RUN.id]: ["7"] }, hosts: [7] });
  WORK_ATTENTION = { [RUN.id]: 50 };
  eq(foldedRows(7).includes("chip idle"), true, "an idle session was silent on the card");
  WFLOW = { 7: { attention: 50 } };
  eq(foldedRows(7).includes("chip idle"), false, "the same wait was reported twice on one card");
});

// --- a run that opened several pull requests --------------------------------
check("a run with several pull requests has its row on each, and folds while one is drawn", () => {
  setUp({ folded: { [RUN.id]: ["7", "8"] }, hosts: [8] });
  eq(foldedRows(7).includes(RUN.title) && foldedRows(8).includes(RUN.title), true, "a pull request lost its row");
  eq(foldsIntoCard(RUN), true, "the run stayed in Work although its second pull request is drawn");
});

check("a pinned run stays in Work and keeps its row on the pull request", () => {
  const pinned = { ...RUN, pinned: true };
  setUp({ folded: { [RUN.id]: ["7"] }, hosts: [7], todos: [pinned] });
  eq(panelHtml().includes(RUN.title), true, "the pinned run left Work");
  eq(foldedRows(7).includes(RUN.title), true, "the pinned run lost its row");
});

check("a question is asked on the open pull request, and by the run itself once that merged", () => {
  for (const [state, asked] of [["OPEN", false], ["MERGED", true]]) {
    setUp({ folded: { [RUN.id]: ["7"] }, hosts: [7] });
    STATE.pulls = [{ number: 7, state }];
    WORK_CHOOSING = new Set([RUN.id]);
    eq(!!workNeed(RUN), asked, `with #7 ${state}, the run asking itself`);
  }
  WORK_CHOOSING = new Set();
});

check("a link from a board server older than the page still folds the run", () => {
  setUp({ folded: { [RUN.id]: "7" }, hosts: [7] });
  eq(foldsIntoCard(RUN), true, "a single number was not read");
});

// --- what an unattributed run's own worktree waits on ----------------------
check("a plan waiting for approval moves the run to Needs you, and its card says so", () => {
  setUp();
  WORK_WAITS = { [RUN.id]: { plan: true } };
  const html = panelHtml();
  eq(html.includes("shown under Needs you") && html.includes("nydim"), true, "the card never pointed at Needs you");
  eq(html.includes("open it to follow along"), false, "the card still read as merely running");
  eq((workNeed(RUN) || {}).kind, "plan", "the run was not asked for in Needs you");
  STATE.panels = {};
  eq(panelHtml().includes("Plan to approve.</span> The plan is written"), true, "without the queue the card hid its plan");
});

check("a failed gate in its worktree says so, with the gate's own detail", () => {
  setUp();
  WORK_WAITS = { [RUN.id]: { verdict: "failed", detail: "the `lint` gate exited 1" } };
  const html = panelHtml();
  eq(html.includes("gate failed</span>, the `lint` gate exited 1"), true, "the card hid the failed gate");
  eq(workNeed(RUN), null, "a gate failure read as a plan");
});

check("a card whose worktree waits on nothing keeps its usual state", () => {
  setUp();
  eq(panelHtml().includes("open it to follow along"), true, "the running card lost its state");
});

if (failures) {
  console.log(`FAIL: ${failures} fold check(s) failed`);
  process.exit(1);
}
