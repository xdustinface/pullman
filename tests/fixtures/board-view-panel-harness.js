// The checks of an opened view's header and side panel, run by `tests/board-view-panel-test.sh`
// against the page's scripts with `?fixture=1`. Each prints `ok <name>` or `FAIL <name>: <detail>`.
const check = (name, ok, detail) => console.log(ok ? `ok ${name}` : `FAIL ${name}: ${detail === undefined ? "" : JSON.stringify(detail)}`);
const words = html => String(html).replace(/<svg[^]*?<\/svg>/g, "").replace(/<[^>]+>/g, " ").replace(/&#39;/g, "'").replace(/\s+/g, " ").trim();
const head = () => el("pv-acts").innerHTML, facts = () => el("pv-facts").innerHTML;
const card = () => (/<div class="pvstand[^]*?(?=<div class="pvown|<dl )/.exec(facts()) || [""])[0];
const filled = () => (head() + facts()).split(/class="(?:pvsplit go|rbtn go)"/).slice(1).map(part => words(part.replace(/^[^>]*>/, "")).split(" ")[0]).join(" ") || "nothing";

STATE = makeFixture(false);
takeWorkflow(STATE.workflow_api);
for (const [, id] of FRONT_VIEWS) el(id).hidden = id !== "prview";
const pull = number => STATE.pulls.find(p => p.number === number);
const show = (number, flow, fields = {}) => {
  PRVIEW = String(number);
  Object.assign(pull(number), fields);
  if (flow) WFLOW[number] = flow;
  renderPRView();
  return pull(number);
};

// --- how converge went ---------------------------------------------------------
const cv = more => ({ converge: { stage: "converge", running: false, stale: false, moved: false, at: now() - 120, ...more } });
const plain = { mergeable: "MERGEABLE", verdict: null, review: "REVIEW_REQUIRED", worktree: "/w/x" };
for (const [name, flow, tone, word, next] of [
  ["one never converged asks for it", {}, "idle", "Not converged yet", "Converge"],
  ["a run going on fills no button", { ...cv({ running: true, cycle: 2, budget: 5, phase: "fix" }), converge_session: "running" }, "run", "Converge is working", "nothing"],
  ["a finished run leaves nothing to do", cv({ stop: "ready", verdict: "READY" }), "ok", "Converge finished", "nothing"],
  ["one that left findings says so", cv({ stop: "max-cycles", verdict: "ADDRESS" }), "warn", "Converge left findings", "nothing"],
  ["a push after the run asks for another", cv({ stop: "ready", verdict: "READY", stale: true, moved: true }), "idle", "Changed since Converge", "Converge"],
  ["also after one that stopped without a verdict", cv({ stage: "publish", stop: "base-conflict", cycle: 1, stale: true, moved: true }), "idle", "Changed since Converge", "Converge"],
  ["a run that died says so", cv({ dead: true }), "bad", "Converge died mid-run", "nothing"],
  ["also with the dirty tree it left behind", cv({ dead: true, stale: true }), "bad", "Converge died mid-run", "nothing"],
  ["and with its session open again at the prompt", { ...cv({ dead: true }), converge_session: "idle" }, "bad", "Converge died mid-run", "nothing"],
  ["but not while the task's session works on", { ...cv({ dead: true }), work_session: "running" }, "run", "A task is working on this", "nothing"],
  ["an answer that was not applied stops a ready run", cv({ stop: "decision-unapplied", verdict: "READY" }), "warn", "Converge stopped", "nothing"],
  ["and one without a verdict", cv({ stop: "decision-unapplied" }), "warn", "Converge stopped", "nothing"],
  ["a gate that could not run is no clean finish", cv({ stop: "gate-blocked", verdict: "READY" }), "warn", "Converge could not run the gate", "nothing"],
  ["nor is a CI that could not run", cv({ stop: "gate-blocked", verdict: "READY", gate_kind: "ci" }), "warn", "Converge could not run CI", "nothing"],
  ["a bot that holds its approval outranks an earlier verdict", cv({ stop: "bot-held", verdict: "ADDRESS_FIRST" }), "warn", "Converge waits for the review bot", "Converge"],
  ["a missing bot review is not waited for", cv({ stop: "bot-silent" }), "warn", "Converge found no bot review", "Converge"],
  ["any other stop is named", cv({ stop: "odd-stop" }), "warn", "Converge stopped", "nothing"],
  ["also by the stamp that closed its run", cv({ stage: "publish", stop: "odd-stop", cycle: 1 }), "warn", "Converge stopped", "nothing"],
  ["a stop of the pr skill is none of converge", cv({ stage: "publish", stop: "ready-to-push", cycle: null }), "idle", "Not converged yet", "Converge"],
  ["a push after a run that died asks for another", cv({ dead: true, stale: true, moved: true }), "bad", "Converge died mid-run", "Converge"],
]) {
  const pr = show(409, flow, plain), state = convergeState(pr) || {};
  check(name, state.tone === tone && state.word === word && card().includes(word) && filled() === next, [state, filled(), words(card())]);
}
for (const [name, more, word, step] of [
  ["a stopped run", { stop: "stopped", cycle: 1 }, "Converge stopped, check the worktree", "stopped"],
  ["a run that left findings", { stop: "max-cycles", verdict: "ADDRESS" }, "Converge left findings", "needs you"],
  ["a contested run", { stop: "not-converging" }, "Converge contested", "stopped"],
  ["a run its base conflicts with", { stop: "base-conflict" }, "Converge stopped", "stopped"],
  ["a run whose fixer died", { stop: "fix-failed" }, "Converge stopped", "stopped"],
  ["a run without a bot review", { stop: "bot-silent" }, "Converge found no bot review", "needs you"],
  ["a ready run on an older tree", { stop: "ready", verdict: "READY", stale: true }, "Converge may be out of date", "stale"],
]) {
  const pr = show(409, { ...cv(more), converge_session: "running" }, plain);
  const got = [convergeState(pr).word, reviewStep(pr).word, card().includes("pv-act-converge")];
  check(`${name} stays while its session takes another turn`, JSON.stringify(got) === JSON.stringify([word, step, true]), got);
}
const launched = show(409, { converge_session: "running" }, plain);
check("a Converge that has recorded nothing yet reads as working", convergeState(launched).word === "Converge is working"
  && reviewStep(launched).word === "running" && !card().includes("pv-act-converge"), words(card()));
show(409, { converge_session: "idle", choosing: { session: "converge", kind: "question", at: now() - 5, text: "Which base?" } }, plain);
check("and its question is what the card and Needs you ask", words(card()).startsWith("Converge asks you")
  && words(card()).includes("Which base?") && prNeed(launched).ask === "Which base?", [words(card()), prNeed(launched)]);
show(409, cv({ stop: "<b>odd</b>" }), plain);
check("a stop the page does not know is named, escaped", card().includes("It ended with &lt;b&gt;odd&lt;/b&gt;."), card());
show(409, { ...cv({ running: true, cycle: 2, budget: 5, phase: "fix" }), converge_session: "running" }, plain);
check("a run going on counts its cycles and has no Converge button", words(card()).includes("cycle 2 of 5") && !card().includes("pv-act-converge"), words(card()));
show(405);
check("a question of converge stands in the card, escaped",
  words(card()).startsWith("Converge asks you") && words(card()).includes("Should the settings page keep the old URL as a redirect?"), words(card()));
show(401);
check("a conflict fills Rebase alone, though converge stopped on it", filled() === "Rebase" && card().includes("pv-act-converge"), [filled(), words(card())]);
show(412);
check("a pull request that is ready fills Merge alone, though it was never converged", filled() === "Merge" && card().includes("Not converged yet"), filled());
for (const [number, missing, left] of [[401, "rebase", "Merge"], [412, "merge", "Rebase"]]) {
  STATE.features[missing] = false;
  show(number);
  check(`a board without ${missing} does not fill ${left} in its place`, filled() === "nothing" && words(head()).includes(left), [filled(), words(head())]);
  STATE.features[missing] = true;
}
const unconverged = WFLOW["412"];
for (const [stop, next] of [["ready", "Merge"], ["gate-blocked", "Merge"], ["decision-unapplied", "nothing"],
  ["bot-held", "Converge"], ["bot-silent", "Converge"]]) {
  show(412, { ...unconverged, ...cv({ stop, verdict: "READY" }) });
  check(`with every check green, a run that stopped ${stop} fills ${next}`, filled() === next, [filled(), words(card())]);
}
for (const [name, flow] of [
  ["a run that died and left a dirty tree", cv({ dead: true, stale: true })],
  ["a run that died with its session open again", { ...cv({ dead: true }), converge_session: "idle" }],
]) {
  show(412, { ...unconverged, ...flow });
  check(`${name} keeps an approved pull request from ready`, card().includes("Converge died mid-run") && filled() === "nothing"
    && !words(head()).includes("Ready to merge"), [filled(), words(head()), words(card())]);
}
const STACKED = { ...plain, base: pull(415).branch };
for (const [name, flow, word, offered] of [
  ["one stacked on another open one waits for it", {}, "Converge waits for #415", false],
  ["also after a push", cv({ stop: "ready", verdict: "READY", stale: true, moved: true }), "Converge waits for #415", false],
  ["a finding left on it offers no run either", cv({ stop: "max-cycles", verdict: "ADDRESS" }), "Converge left findings", false],
  ["a run going on keeps its own state", { ...cv({ running: true, cycle: 2 }), converge_session: "running" }, "Converge is working", false],
  ["a base no open pull request holds keeps Converge", {}, "Not converged yet", true],
]) {
  const pr = show(409, flow, { ...STACKED, ...(offered ? { base: "feat/gone" } : {}) });
  const button = card().includes("pv-act-converge"), next = filled();
  RELATED_FOLDED = true;
  drawFacts();
  const tile = facts().includes('data-pv-act="converge"');
  RELATED_FOLDED = false;
  drawFacts();
  check(name, convergeState(pr).word === word && button === offered && tile === offered && next === (offered ? "Converge" : "nothing"),
    [convergeState(pr), button, tile, next]);
}
pull(409).base = "main";
const trunkHeaded = pull(415), { branch: headedBranch } = trunkHeaded;
trunkHeaded.branch = "main";
show(409, {}, plain);
check("a release pull request open from the trunk stacks nothing on it", card().includes("Not converged yet") && card().includes("pv-act-converge"), words(card()));
trunkHeaded.branch = headedBranch;
const { check_list, verdict, bucket } = pull(412);
Object.assign(STATE.features, { gate_verdicts: false, check_verdicts: true });
for (const [name, more, flow, word, next] of [
  ["a gate that could not run leaves one without checks unverified", {}, {}, "Reviewed, the gate could not run", "nothing"],
  ["and so does a CI that could not run", { gate_kind: "ci" }, {}, "Reviewed, CI could not run", "nothing"],
  ["also with a gate that passed on an older commit", {}, { gate: "passed", gate_stale: true }, "Reviewed, the gate could not run", "nothing"],
  ["until a gate passes on its head", {}, { gate: "passed" }, "Ready to merge", "Merge"],
]) {
  const pr = show(412, { ...unconverged, ...cv({ stop: "gate-blocked", verdict: "READY", ...more }), ...flow },
    { check_list: [], verdict: "checks_none", bucket: "active" });
  check(name, prStanding(pr).word === word && filled() === next && words(head()).includes("Ready to merge") === (next === "Merge"),
    [prStanding(pr), filled(), words(head())]);
}
Object.assign(STATE.features, { gate_verdicts: false, check_verdicts: false });
for (const [name, list, flow, word, next] of [
  ["without a verdict source, a green bucket does not stand in for the gate", [], {}, "Reviewed, the gate could not run", "nothing"],
  ["but passed checks do", check_list, {}, "Ready to merge", "Merge"],
  ["and so does a gate that passed on its head", [], { gate: "passed" }, "Ready to merge", "Merge"],
]) {
  const pr = show(412, { ...unconverged, gate: null, ...cv({ stop: "gate-blocked", verdict: "READY" }), ...flow },
    { check_list: list, verdict: "none", bucket: "green" });
  check(name, prStanding(pr).word === word && filled() === next, [prStanding(pr), filled()]);
}
Object.assign(STATE.features, { gate_verdicts: true, check_verdicts: false });
show(412, unconverged, { check_list, verdict, bucket });
check("one without a worktree or a run of its own has no card", convergeState({ ...pull(412), worktree: null }) === null, null);
STATE.features.converge = false;
check("nor has a board without converge", convergeState(pull(412)) === null, null);
STATE.features.converge = true;
PR_ACTION_ARMED.add("412:merge");
drawViewButtons();
check("a refused Merge asks for the second press, and is no longer filled", words(head()).endsWith("Merge anyway?") && filled() === "nothing", words(head()));
PR_ACTION_ARMED.delete("412:merge");
show(412);
const readyHead = words(head());
PRVIEW = "9999";
let undrawn = "";
try { drawViewButtons(); } catch (err) { undrawn = String(err); }
check("a pull request the board has no data for drops the buttons of the one before it",
  readyHead.includes("Merge") && !undrawn && head() === "", [readyHead, undrawn, words(head())]);

// --- stopping a run ------------------------------------------------------------
let SEQ = 0;
const run = { item: "w1", run: "wf_1", name: "converge", status: "running", started: 1000, ended: null, earlier: 0, outcome: null,
  phases: ["Review", "Verify", "Fix", "Verdict", "Gate"], budget: 5, bot: false, steps: [], findings: [] };
const sent = [];
agentCommand = c => sent.push(c);
const session = prSessionName(409, "converge");
const mountRun = agent => mountAgentView(el("pv-term"), { session, agent, model: "m1", models: [["m1", "One"]],
  events: [{ seq: ++SEQ, at: 1000, session, type: "state", state: "working" }, { seq: ++SEQ, at: 1001, session, type: "workflow", turn: "a", ...run }] });
const press = (html, detail) => {
  const [, attrs] = /<button class="(?:rbtn tiny stop|pvtool)" (data-agact="flowstop"[^>]*)>/.exec(html);
  const dataset = Object.fromEntries([...attrs.matchAll(/data-([a-z]+)="([^"]*)"/g)].map(m => [m[1], m[2]]));
  const button = { dataset, tagName: "BUTTON" };
  el("pv-related").dispatchEvent({ type: "click", detail, target: { closest: sel => (sel === "[data-agact]" ? button : null) } });
};
for (const [agent, name] of [["claude", "Claude"], ["codex", "Codex"], ["antigravity", "Antigravity"]]) {
  sent.length = 0;
  AGENT_SESSIONS = { [session]: { view: "agent", agent } };
  show(409, { ...cv({ running: true, cycle: 1, budget: 5 }), converge_session: "running" }, plain);
  mountRun(agent);
  press(card());
  const asked = words(card()).includes("Stop it Keep going") && !sent.length;
  press(card());
  check(`the panel stops a run of ${name} on the second press`, asked && JSON.stringify(sent) === '[{"command":"stop_workflow","item":"w1"}]', [asked, sent]);
  AGENT_SESSIONS[session].commands = ["send"];
  drawFacts();
  check(`a host of ${name} that cannot stop a run offers no Stop`, card().includes("Converge is working") && !card().includes("flowstop"), words(card()));
  delete AGENT_SESSIONS[session].commands;
  WFLOW["409"] = { ...cv({ stop: "stopped", cycle: 1 }), converge_session: "idle" };
  agentEvents([{ seq: ++SEQ, at: 1600, session, type: "workflow", turn: "a", ...run, status: "stopped", outcome: "user", ended: 1600 }]);
  drawFacts();
  check(`a stopped run of ${name} says so and offers Converge again`, words(card()).startsWith("Converge stopped, check the worktree")
    && card().includes("pv-act-converge") && !card().includes("flowstop"), words(card()));
  WFLOW["409"].converge_session = "running";
  drawFacts();
  check(`also while the session of ${name} goes on with another turn`, words(card()).startsWith("Converge stopped, check the worktree")
    && card().includes("pv-act-converge"), words(card()));
  WFLOW["409"].converge.stale = true;
  drawFacts();
  check(`and once that turn of ${name} edits a file`, words(card()).startsWith("Converge stopped, check the worktree")
    && card().includes("pv-act-converge"), words(card()));
  WFLOW["409"].converge.moved = true;
  drawFacts();
  check(`a commit in that turn of ${name} asks for another run`, words(card()).startsWith("Changed since Converge")
    && card().includes("pv-act-converge"), words(card()));
  const elsewhere = [reviewStep(pull(409)).word, (wfDisplay(409) || {}).label, prStanding(pull(409)).word];
  check(`which the queue and the standing of ${name} do not call a converge at work`, elsewhere[0] !== "running"
    && !/^converge running/.test(elsewhere[1]) && elsewhere[2] !== "Converge is working", elsewhere);
}
mountRun("antigravity");
WFLOW["409"] = {};
drawFacts();
check("the card follows the run the session shows, before the board reports it",
  words(card()).startsWith("Converge is working") && card().includes("flowstop") && !card().includes("pv-act-converge"), words(card()));
RELATED_FOLDED = true;
drawFacts();
check("the folded strip has the state and Stop", /class="pvtile s-run" data-view-fold/.test(facts()) && words(facts()).includes("Converge is working Stop"), words(facts()));
sent.length = 0;
press(facts(), 1);
press(facts(), 2);
const doubled = words(facts()).includes("Stop it") && !sent.length;
press(facts(), 1);
check("a double click on its Stop only asks, and a later click stops the run", doubled && JSON.stringify(sent) === '[{"command":"stop_workflow","item":"w1"}]', [doubled, sent]);
closeTerminal();
drawFacts();
check("a run in a terminal has no Stop", !facts().includes("flowstop") && !words(facts()).includes("Stop"), words(facts()));

// --- the folded strip ----------------------------------------------------------
PRVIEW_LIVE = ["main"];
show(409, {}, plain);
check("the strip has what is left to do, by name", words(facts()) === "Not converged yet Converge Gate PR Audit Zed Park", words(facts()));
el("pv-related").dispatchEvent({ type: "click", target: { closest: sel => (sel === "[data-view-fold]" ? {} : null) } });
check("its state opens the panel", !RELATED_FOLDED && facts().includes("<dl"), RELATED_FOLDED);

// --- the sessions --------------------------------------------------------------
const click = (sel, dataset = {}) => {
  const button = { dataset, getBoundingClientRect: () => ({ bottom: 0, left: 0, right: 0 }), closest: () => null };
  const target = { closest: s => (s === sel ? button : null) };
  for (const fn of document.listeners.click) fn({ target, preventDefault() {}, stopPropagation() {} });
};
globalThis.Element = class {};
click("[data-issue-menu]", { issueMenu: "setlabel", issueOne: "12" });
const labelsShown = !el("issue-menu").hidden;
click("[data-view-menu]", { viewMenu: "issue" });
check("the menu behind a split button closes an open issue menu", labelsShown && el("issue-menu").hidden && !el("view-menu").hidden,
  [labelsShown, el("issue-menu").hidden, el("view-menu").hidden]);
click("[data-text-menu]", { textMenu: "c1" });
check("and a comment's menu closes it in turn", el("view-menu").hidden && !el("text-menu").hidden,
  [el("view-menu").hidden, el("text-menu").hidden]);
closeTextMenu();
const row = name => words((new RegExp(`<dt>${name}</dt>(<dd>[^]*?</dd>)`).exec(facts()) || ["", ""])[1]);
show(409, { attention: now() - 720, own_sessions: { attention: now() - 720 } });
check("one session says how long it is idle and parks", row("Session") === "Idle for 12m Park", row("Session"));
show(409, { working: true, own_sessions: { working: true } });
check("or that it works", row("Session") === "Working Park", row("Session"));
show(409, { working: true, own_sessions: { attention: now() - 720 } });
check("a task at work beside it leaves it idle", row("Session") === "Idle for 12m Park", row("Session"));
const taskAsks = { session: "work", kind: "command", at: now() - 60, text: "make" };
show(409, { choosing: taskAsks, own_sessions: { attention: now() - 720 } });
check("and so does a task that asks", row("Session") === "Idle for 12m Park", row("Session"));
show(409, { choosing: taskAsks, own_sessions: { asks: true, attention: now() - 720 } });
check("its own question shows beside one of a task", row("Session") === "Waits for you Park", row("Session"));
PRVIEW_LIVE = ["main", "converge"];
show(409, {});
check("several are a switch between them", row("Session") === "main converge Park" && facts().split("data-view-kind").length === 3, row("Session"));
const realMount = mountTerminal, mounted = [];
mountTerminal = name => mounted.push(name);
PR_TAB = "files";
click("[data-view-kind]", { viewKind: "converge" });
check("and a press on one brings the Session tab forward with it", PR_TAB === "session" && mounted.join() === session, [PR_TAB, mounted]);
mountTerminal = realMount;
PRVIEW_LIVE = [];
show(409, {});
check("none offers to start one", row("Session") === "None open Start", row("Session"));

// --- the trunk-red lead --------------------------------------------------------
const trunkRed = STATE.panels.trunk_red, trunkData = trunkRed.data, byId = document.getElementById;
trunkRed.data = { ...trunkData, lead_session: "rocket-trunk-red" };
PRVIEW = "work:rocket-trunk-red";
renderPRView();
const leadTitle = el("pv-title").textContent;
trunkRed.data = null;
document.getElementById = id => (id === "pv-park" ? null : byId(id));
let threw = "";
try { renderPRView(); } catch (err) { threw = String(err); }
check("the lead's open view redraws once its panel has no data", leadTitle === "main-red lead" && !threw, [leadTitle, threw]);
document.getElementById = byId;
trunkRed.data = trunkData;

// --- a task --------------------------------------------------------------------
const task = STATE.todos.find(t => t.id === "2b3c4d5e6f70");
PRVIEW = "work:" + task.session;
renderPRView();
check("a task names its branch and when it started", row("Branch") === "feat/health-check" && /^Started .+ ago Remove$/.test(row("Task")), [row("Branch"), row("Task")]);
check("and has no pull request actions", head() === "" && !facts().includes("pvstand"), head());
STATE.worktrees = [...(STATE.worktrees || []), { branch: "feat/health-check", path: "/w/health" }];
const posted = [];
postJson = async (url, body) => { posted.push([url, body]); };
click("[data-pv-editor]");
check("its worktree opens in the editor by the card", JSON.stringify(posted) === `[["${API}pr/open-editor",{"work":"${task.id}"}]]`, posted);

(async () => {
  const closed = [];
  closePRView = () => closed.push("closed");
  const real = closeView;
  closeView = hash => closed.push(hash);
  toast = () => {};
  poll = async () => {};
  render = () => {};
  fetch = async () => ({ ok: true, status: 200, json: async () => ({ ok: true, message: "parked" }) });
  await todoAction("park", task.id);
  check("parking it closes its view", closed.join() === `work=${task.session}`, closed);
  closed.length = 0;
  let answer = false;
  askConfirm = async () => answer;
  await todoAction("remove", task.id, closePRView);
  check("a removal the reader cancels keeps the view", !closed.length, closed);
  answer = true;
  await todoAction("remove", task.id, closePRView);
  check("a confirmed one closes it", closed.join() === "closed", closed);
  closeView = real;
  console.log("ok the checks ran to their end");
})();
