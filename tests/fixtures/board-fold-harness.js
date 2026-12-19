// Drives how a work session shows on the pull requests it opened: a row on each of their
// cards, and one place that asks what the session waits on. The Work tab lists it either way.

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
  WORK_ERRORS = {};
  WORK_LOST = {};
  WORK_FOLDED = folded;
  ENDING_WORK.clear();
  FOLD_HOSTS = new Set(hosts.map(String));
}

// --- the Work tab lists every card ------------------------------------------
check("a run shown on its pull request's card keeps its own in Work", () => {
  setUp({ folded: { [RUN.id]: ["7"] }, hosts: [7] });
  const html = panelHtml();
  eq(html.includes(RUN.title) && html.includes(SAVED.prompt), true, "both cards are listed");
  eq(el("work").innerHTML.includes("No work in flight"), false, "a board with work reads as empty");
});

// --- the row the pull request's card carries -------------------------------
check("the footer says it is a work session, its state, and opens or deletes it", () => {
  setUp({ folded: { [RUN.id]: ["7"] }, hosts: [7] });
  const row = foldedRows(7);
  eq(row.includes("<b>Work session</b>"), true, "the footer does not say what it is");
  eq(row.includes(`data-todo="opensession" data-id="${RUN.id}"`), true, "the row offers no way into the session");
  eq(row.includes(`data-todo="delete" data-id="${RUN.id}"`), true, "the row offers no way to delete the session");
  eq(row.includes('aria-label="Delete this work session"'), true, "the icon button has no name");
});

check("the footer shows the title and the prompt, each once and only where it says something", () => {
  const lines = (run, show = {}) => {
    setUp({ folded: { [RUN.id]: ["7"] }, hosts: [7], todos: [{ ...RUN, title: null, ...run }] });
    STATE.settings = { queue_view: { show } };
    return [...foldedRows(7).matchAll(/class="fw(title|prompt)">([^<]*)</g)].map(m => `${m[1]}: ${m[2]}`).join(" | ");
  };
  const both = { auto_title: "Fold work cards", prompt: "/pr put the session on the card" };
  eq(lines(both), "title: Fold work cards | prompt: /pr put the session on the card", "a titled session");
  eq(lines(both, { prompt: false }), "title: Fold work cards", "with the prompt turned off");
  eq(lines(both, { title: false }), "prompt: /pr put the session on the card", "with the title turned off");
  eq(lines(both, { title: false, prompt: false }), "", "with both turned off");
  eq(lines({ auto_title: "Fold work cards", prompt: "/pr fold work cards." }), "title: Fold work cards", "a prompt that is the title");
  eq(lines({ prompt: "put the session on the card" }), "prompt: put the session on the card", "a session with no title");
  eq(lines({ prompt: "put the session on the card" }, { prompt: false }), "prompt: put the session on the card", "no title, and the prompt stands in for it");
});

check("the footer names the model after its provider's mark, and the facts turned on", () => {
  setUp({ folded: { [RUN.id]: ["7"] }, hosts: [7] });
  STATE.settings = { models: [{ id: "codex:gpt-6-luna", label: "GPT-6 Luna", agent: "codex" }] };
  WORK_CARDS = {};
  eq(foldedRows(7).includes("plogo") || foldedRows(7).includes("fwmodel"), false, "a session that has not answered claimed a provider");
  STATE.todos = [{ ...RUN, model: "codex:gpt-6-luna" }];
  eq(/plogo codex/.test(foldedRows(7)) && foldedRows(7).includes(">GPT-6 Luna<"), true, "the model its card asks for is not named");
  WORK_CARDS = { [RUN.id]: { facts: { agent: "claude", model: "claude-opus-5-5", said: "All done.", turns: 2, context: 48000 } } };
  eq(/plogo claude/.test(foldedRows(7)) && foldedRows(7).includes(">Opus 5.5<"), true, "the model that answered is not named");
  eq(/All done|2 messages|48k tokens|started/.test(foldedRows(7)), false, "a fact showed without being turned on");
  STATE.settings.queue_view = { show: { model: false, said: true, started: true, turns: true, context: true } };
  const row = foldedRows(7);
  eq(row.includes("fwmodel"), false, "the model stayed once turned off");
  eq(["All done.", "started ", "2 messages", "48k tokens"].every(w => row.includes(w)), true, "a fact turned on is missing");
  WORK_CARDS[RUN.id].facts.said = "Opened [#320](https://github.com/o/r/pull/320), see #7 and [the log](/tmp/run.log).";
  eq(foldedRows(7).includes('<span class="fwsaid">Opened #320, see #7 and the log.</span>'), true, "the last reply put a link in the button");
  WORK_CARDS = {};
});

check("the merge queue's Cards show menu turns a card's parts on and off", () => {
  setUp();
  STATE.settings = {};
  const pr = { number: 7, state: "OPEN", title: "open pull", branch: "feat/fold", additions: 3, deletions: 1, labels: ["web"] };
  const parts = () => [["feat/fold", "branch"], ["diffstat", "size"], [">web<", "labels"]].filter(([text]) => prCard(pr).includes(text)).map(([, part]) => part).join();
  eq(parts(), "branch,size,labels", "every part shows by default");
  for (const part of ["branch", "size", "labels"]) {
    STATE.settings.queue_view = { show: { [part]: false } };
    eq(parts().includes(part), false, `${part} stayed once turned off`);
  }
  WORK_MENU = "queue";
  const menu = workMenuHTML();
  eq(menu.includes('aria-checked="false" data-work-queue="labels"') && menu.includes('aria-checked="true" data-work-queue="title"'), true, "the menu does not say what is on");
  WORK_MENU = null;
});

check("a session in the footer has one state at a time", () => {
  const state = (run, set = () => {}) => {
    setUp({ folded: { [RUN.id]: ["7"] }, hosts: [7], todos: [{ ...RUN, ...run }] });
    set();
    const row = foldedRows(7);
    WORK_CHOOSING = {};
    return ["Working", "Idle", "Retrying", "Waits for you", "Checking…", "Ended", "Disconnected"].filter(w => row.includes(`</i><span>${w}`)).join()
      + (row.includes("Resume<svg") ? ", Resume" : ", Open");
  };
  eq(state({}), "Working, Open", "a running session");
  eq(state({}, () => { WORK_ATTENTION = { [RUN.id]: 50 }; }), "Idle, Open", "a session at its prompt");
  eq(state({}, () => { WORK_ATTENTION = { [RUN.id]: 50 }; WORK_CHOOSING = { [RUN.id]: { at: 50 } }; }), "Waits for you, Open", "a session on a menu");
  eq(state({}, () => { WORK_ERRORS = { [RUN.id]: { text: "Connection error", at: 50, tries: 1, retry_at: 60, needs_you: false } }; }), "Retrying, Open", "a session the board retries after an API error");
  eq(state({ running: false, session_unknown: true }), "Checking…, Open", "a session list not read yet");
  eq(state({ running: false }), "Ended, Resume", "an ended session");
  const lost = () => { WORK_LOST = { [RUN.id]: "It ran on <another> login." }; };
  eq(state({ running: false }, lost), "Disconnected, Resume", "a session the board could not reconnect to");
  eq(foldedRows(7).includes("It ran on &lt;another&gt; login."), true, "the footer does not say why the session was lost");
  eq(state({}, lost), "Working, Open", "a lost session that runs again");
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

check("an open card says once that its sessions are idle", () => {
  const card = () => prCard({ number: 7, state: "OPEN", title: "open pull" });
  setUp({ folded: { [RUN.id]: ["7"] }, hosts: [7] });
  WFLOW = { 7: { attention: 50 } };
  eq(card().includes("chip idle"), true, "the pull request's own idle sessions went unsaid");
  WORK_ATTENTION = { [RUN.id]: 50 };
  eq(card().includes("chip idle"), false, "the footer and the card both said idle");
  eq(card().includes("</i><span>Idle"), true, "the footer did not say idle");
});

// --- a run that opened several pull requests --------------------------------
check("a run with several pull requests has its row on each", () => {
  setUp({ folded: { [RUN.id]: ["7", "8"] }, hosts: [8] });
  eq(foldedRows(7).includes(RUN.title) && foldedRows(8).includes(RUN.title), true, "a pull request lost its row");
});

check("a question is asked on the open pull request, and by the run itself once that merged", () => {
  for (const [state, asked] of [["OPEN", false], ["MERGED", true]]) {
    setUp({ folded: { [RUN.id]: ["7"] }, hosts: [7] });
    STATE.pulls = [{ number: 7, state }];
    WORK_CHOOSING = { [RUN.id]: { at: 50 } };
    WFLOW = { 7: { choosing: { session: "work", at: 50 } } };
    eq(!!workNeed(RUN), asked, `with #7 ${state}, the run asking itself`);
    eq(panelHtml().includes("Waiting on a choice."), true, "its card in Work hid the question");
  }
  // A pull request asks one thing at a time, and its own converge comes first.
  setUp({ folded: { [RUN.id]: ["7"] }, hosts: [7] });
  STATE.pulls = [{ number: 7, state: "OPEN" }];
  WFLOW = { 7: { choosing: { session: "work", at: 50 }, converge: { stop: "needs-input", questions: ["Rebase?"] } } };
  eq([prNeed({ number: 7 }).ask, !!workNeed(RUN)].join(), "Rebase?,true", "the run's question was lost behind the converge's");
  WORK_CHOOSING = {};
});

check("an API error is asked on the open pull request, and by the run itself once that merged", () => {
  for (const [state, asked] of [["OPEN", false], ["MERGED", true]]) {
    setUp({ folded: { [RUN.id]: ["7"] }, hosts: [7] });
    STATE.pulls = [{ number: 7, state }];
    WORK_ERRORS = { [RUN.id]: { text: "Not logged in", at: 50, needs_you: true } };
    WFLOW = { 7: { api_error: { text: "Not logged in", at: 50, needs_you: true, session: "work" } } };
    eq(!!workNeed(RUN), asked, `with #7 ${state}, the run asking itself`);
  }
  eq(prNeed({ number: 7 }).todo, RUN.id, "the pull request's row did not open the work session");
  WORK_ERRORS = {};
});

check("a link from a board server older than the page still links the run", () => {
  setUp({ folded: { [RUN.id]: "7" }, hosts: [7] });
  eq(foldedRows(7).includes(RUN.title), true, "a single number was not read");
});

// --- what an unattributed run's own worktree waits on ----------------------
check("a plan waiting for approval moves the run to Needs you, and its card says so", () => {
  setUp();
  WORK_WAITS = { [RUN.id]: { plan: true } };
  const html = panelHtml();
  eq(html.includes("Plan to approve.</b> The plan is written") && html.includes('class="wc ask"'), true, "the card hid its plan");
  eq(html.includes("<i></i>Plan waits for you") && !html.includes("<i></i>Working"), true, "the card still read as merely working");
  eq((workNeed(RUN) || {}).kind, "plan", "the run was not asked for in Needs you");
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
  eq(panelHtml().includes('class="sdot run"><i></i>Working'), true, "the running card lost its state");
});

if (failures) {
  console.log(`FAIL: ${failures} fold check(s) failed`);
  process.exit(1);
}
