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
  ["a run that died says so", cv({ dead: true }), "bad", "Converge died mid-run", "nothing"],
  ["also with the dirty tree it left behind", cv({ dead: true, stale: true }), "bad", "Converge died mid-run", "nothing"],
  ["a review bot that holds its approval is no clean finish", cv({ stage: "publish", stop: "bot-held", cycle: 1 }), "warn", "Converge stopped", "nothing"],
  ["a push after a stop without a verdict asks for another", cv({ stop: "bot-held", cycle: 1, stale: true, moved: true }), "idle", "Changed since Converge", "Converge"],
  ["a stop of the pr skill is none of converge", cv({ stage: "publish", stop: "ready-to-push", cycle: null }), "idle", "Not converged yet", "Converge"],
]) {
  const pr = show(409, flow, plain), state = convergeState(pr) || {};
  check(name, state.tone === tone && state.word === word && card().includes(word) && filled() === next, [state, filled(), words(card())]);
}
show(409, { ...cv({ running: true, cycle: 2, budget: 5, phase: "fix" }), converge_session: "running" }, plain);
check("a run going on counts its cycles and has no Converge button", words(card()).includes("cycle 2 of 5") && !card().includes("pv-act-converge"), words(card()));
show(409, cv({ stop: "<b>odd</b>", cycle: 1 }), plain);
check("a stop the page does not know is named, escaped", card().includes("It ended with &lt;b&gt;odd&lt;/b&gt;, check its session."), card());
for (const [name, flow] of [["never converged", {}], ["changed since", cv({ stop: "ready", verdict: "READY", stale: true, moved: true })]]) {
  const stacked = show(409, flow, { ...plain, base: pull(412).branch });
  check(`a stacked one ${name} offers no Converge and says what it waits for`,
    !facts().includes("pv-act-converge") && filled() === "nothing" && words(card()).includes("once #412 has merged"), [filled(), words(card())]);
  check(`nor does its folded panel, ${name}`, !pullTiles(stacked).includes('data-pv-act="converge"'), pullTiles(stacked));
}
STATE.review_pulls = [...(STATE.review_pulls || []), { number: 9001, branch: "feat/theirs", base: "main", state: "OPEN" }];
show(409, {}, { base: "feat/theirs" });
check("one stacked on a pull request to review waits for that one", filled() === "nothing" && words(card()).includes("once #9001 has merged"), [filled(), words(card())]);
STATE.review_pulls.pop();
show(409, {}, { base: "release/2" });
check("a base that is no open pull request's branch keeps Converge", filled() === "Converge", filled());
for (const [name, fields, base] of [["a fork's branch of that name", { fork: true }, "feat/x"], ["the trunk itself", {}, "main"]]) {
  const kept = pull(412).branch;
  Object.assign(pull(412), { branch: base, ...fields });
  show(409, {}, { base });
  check(`${name} as another's branch keeps Converge`, filled() === "Converge", filled());
  Object.assign(pull(412), { branch: kept, fork: false });
}
show(409, {}, { base: "main" });
show(405);
check("a question of converge stands in the card, escaped",
  words(card()).startsWith("Converge asks you") && words(card()).includes("Should the settings page keep the old URL as a redirect?"), words(card()));
show(401);
check("a conflict fills Rebase alone, though converge stopped on it", filled() === "Rebase" && card().includes("pv-act-converge"), [filled(), words(card())]);
show(412);
check("a pull request that is ready fills Merge alone, though it was never converged", filled() === "Merge" && card().includes("Not converged yet"), filled());
// The header, the card and the queue follow one rule on a converge that stopped short of ready.
const reviewed = WFLOW["412"], ready412 = { local_head: null, remote_head: null, bot_approved: false, ci_passed: true, hold: null, ...pull(412) }, SHORT = "Converge stopped", DONE = "Converge finished",
  OUTDATED = ["Changed since Converge", "Converge may be out of date"];
for (const [name, more, flow, fields, word, merges] of [
  ["an answer that was not applied", { stop: "decision-unapplied" }, {}, {}, SHORT, false],
  ["a gate that could not run", { stop: "gate-blocked" }, {}, { bucket: "active", verdict: "blocked" }, SHORT, false],
  ["the same gate, passed since", { stop: "gate-blocked" }, { gate: "passed" }, {}, DONE, true],
  ["CI that could not run", { stop: "gate-blocked", gate_kind: "ci" }, {}, { verdict: "none", check_list: [] }, SHORT, false],
  ["the same CI, passed since", { stop: "gate-blocked", gate_kind: "ci" }, {}, { verdict: "none" }, DONE, true],
  ["a review bot that has not approved", { stop: "bot-held" }, {}, { review: "REVIEW_REQUIRED" }, SHORT, false],
  ["a review bot that stayed silent", { stop: "bot-silent" }, {}, { review: "REVIEW_REQUIRED" }, SHORT, false],
  ["an approval that is not the review bot's for this commit", { stop: "bot-silent" }, {}, { review: "APPROVED" }, SHORT, false],
  ["a review bot that approved since", { stop: "bot-held" }, {}, { bot_approved: true }, DONE, true],
  ["an outstanding reply despite bot approval and green CI", { stop: "bot-pending" }, { gate: "passed" }, { bot_approved: true, ci_passed: true }, SHORT, false],
  ["a review bot that approved a run without a verdict", { stop: "bot-held", verdict: null }, { review: null }, { bot_approved: true, review: "REVIEW_REQUIRED" }, DONE, true],
  ["a review bot that approved a commit whose CI never ran", { stop: "bot-held", verdict: null }, { review: null }, { verdict: "none", bot_approved: true, ci_passed: false }, DONE, false],
  ["the same on a board that goes by the checks", { stop: "bot-silent", verdict: null }, { review: null }, { verdict: "checks_passed", bot_approved: true, ci_passed: false }, DONE, false],
  ["the same with the gate passed by hand", { stop: "bot-silent", verdict: null }, { review: null, gate: "passed" }, { verdict: "none", bot_approved: true, ci_passed: false }, DONE, true],
  ["CI that could not run, with the review bot's check passed", { stop: "gate-blocked", gate_kind: "ci" }, {}, { verdict: "none", ci_passed: false }, SHORT, false],
  ["a push after a stop without a verdict", { stop: "needs-approval", verdict: null, stale: true, moved: true }, { review: null }, { review: "APPROVED" }, "Changed since Converge", false],
  ["a review bot's approval over uncommitted edits", { stop: "bot-held", verdict: null, stale: true }, { review: null }, { bot_approved: true, review: "APPROVED" }, "Converge may be out of date", false],
  ["a gate run again by hand that failed, with CI passed", { stop: "gate-blocked" }, { gate: "failed" }, { verdict: "checks_passed" }, SHORT, false],
  ["the same gate, failed on an older commit", { stop: "gate-blocked" }, { gate: "failed", gate_stale: true }, { verdict: "checks_passed" }, DONE, true],
  ["a bot's approval of an older commit than the worktree's", { stop: "bot-silent", verdict: null }, {},
    { bot_approved: true, review: "APPROVED", local_head: { sha: "a".repeat(40) }, remote_head: { sha: "b".repeat(40) } }, SHORT, false],
  ["a silent review bot over uncommitted edits", { stop: "bot-silent", verdict: null, stale: true, moved: false }, {}, { review: "APPROVED" }, SHORT, false],
  ["a question over uncommitted edits", { stop: "needs-input", verdict: null, stale: true }, { converge_session: "idle" }, { review: "APPROVED" }, "Converge asks you", false],
  ["a spent budget over uncommitted edits", { stop: "needs-approval", verdict: null, stale: true }, { converge_session: "idle" }, { review: "APPROVED" }, "Converge used up its cycles", false],
  ["a contested run over uncommitted edits", { stop: "not-converging", verdict: null, stale: true }, { converge_session: "idle" }, { review: "APPROVED" }, "Converge contested", false],
  ["a finished run whose pull request the server holds back", { stop: "ready" }, {}, { hold: "changes were requested" }, DONE, false],
  ["a run that died after it committed a fix", { stop: null, verdict: null, dead: true, stale: true, moved: true }, { review: null, converge_session: "ended" }, { review: "APPROVED" }, "Changed since Converge", false],
  ["a run that died in a dirty tree", { stop: null, dead: true, stale: true }, { converge_session: "idle" }, {}, "Converge died mid-run", false],
]) {
  STATE.features.gate_verdicts = !("verdict" in fields);
  const pr = show(412, { ...reviewed, gate: null, ...cv({ verdict: "READY", cycle: 1, ...more }), ...flow }, { ...ready412, ...fields });
  const got = [card().includes(word), filled() === (merges ? "Merge" : OUTDATED.includes(word) ? "Converge" : "nothing"), words(head()).includes("Ready to merge") === merges,
    (reviewStep(pr).tone === "ok") === (word === DONE), (workPRStatus({ number: 412, state: "open" })[1] === "Ready to merge") === merges];
  check(`${name} ${merges ? "leaves it ready" : "keeps it from ready"}, in the header, the card and the queue`, got.every(Boolean),
    [got, filled(), words(head()), words(card()), prStanding(pr)]);
  if (more.stop === "gate-blocked" && !merges)
    check(`${name} is named in the card`, words(card()).includes(`Its ${more.gate_kind === "ci" ? "CI" : "gate"} ${flow.gate === "failed" ? "failed" : "could not run"}`), words(card()));
}
show(412, { ...reviewed, gate: "failed", ...cv({ stop: "gate-blocked", verdict: "READY", cycle: 1 }) }, { ...ready412, bucket: "active", verdict: "blocked" });
check("a blocked gate that was run again and failed says so", words(card()).includes("Its gate failed"), words(card()));
// Its review is settled, so only the gate that runs again holds it back.
STATE.features.gate_verdicts = false;
const rerun = show(412, { ...reviewed, ...cv({ stop: "gate-blocked", verdict: "READY", cycle: 1 }), gate: "running", converge_session: "idle" },
  { ...ready412, verdict: "none", check_list: [] });
check("a gate that runs again keeps it from ready on a board without a Gate step",
  prStanding(rerun).word === "The gate is running" && !words(head()).includes("Ready to merge") && filled() === "nothing", [prStanding(rerun), words(head()), filled()]);
const broke = show(412, { ...reviewed, gate: "failed", ...cv({ stop: "ready", verdict: "READY", cycle: 1 }) }, { ...ready412, verdict: "checks_passed" });
check("and so does one started by hand that failed after a finished run",
  prStanding(broke).word === "Gate failed" && !words(head()).includes("Ready to merge") && filled() === "nothing", [prStanding(broke), words(head()), filled()]);
STATE.features.gate_verdicts = true;
for (const [name, remote, merges] of [["that differ from GitHub", "b".repeat(40), false], ["that GitHub has", "a".repeat(40), true]]) {
  const pr = show(412, { ...reviewed, review: "ready", gate: "passed", ...cv({ stop: "ready", verdict: "READY" }) },
    { ...ready412, local_head: { sha: "a".repeat(40) }, remote_head: { sha: remote } });
  check(`reviewed commits ${name} ${merges ? "leave" : "keep"} it ${merges ? "ready" : "from ready"}`,
    words(head()).includes("Ready to merge") === merges && (merges || prStanding(pr).word === "Reviewed, not in step with GitHub"), [words(head()), prStanding(pr)]);
  check(`and a task card ${merges ? "says so" : "does not call it ready"} too`,
    (workPRStatus({ number: 412, state: "open" })[1] === "Ready to merge") === merges, workPRStatus({ number: 412, state: "open" }));
  const need = prNeed(pr);
  check(`and those ${name} ${merges ? "ask" : "do not ask"} for a merge in Needs you`, (!!need && need.kind === "merge") === merges, [need, wfDisplay(412)]);
}
const held = show(412, { ...reviewed, review: "ready", gate: "passed", ...cv({ stop: "ready", verdict: "READY" }) }, { ...ready412, hold: "a review is still required" });
check("Needs you names the server's reason for one it holds back", mergeHolds(held) === "A review is still required", [mergeHolds(held), prNeed(held)]);
check("and the step's own when one has it", mergeHolds({ ...held, draft: true, hold: "it is a draft" }) === "Still a draft", mergeHolds({ ...held, draft: true, hold: "it is a draft" }));
const passing = { name: "unit", state: "passed" };
show(412, reviewed, { local_head: null, remote_head: null, ...ready412, check_list: [passing],
  display_checks: [passing, { name: "flaky", state: "failed" }] });
check("a failed check the board ignores leaves it ready", words(head()).includes("Ready to merge") && filled() === "Merge", [words(head()), filled()]);
show(412, reviewed, { display_checks: null, ...ready412 });
for (const [number, missing] of [[401, "rebase"], [412, "merge"]]) {
  STATE.features[missing] = false;
  show(number);
  check(`a board without ${missing} fills no other button in its place`, filled() === "nothing", [filled(), words(head())]);
  STATE.features[missing] = true;
}
show(412);
check("one without a worktree or a run of its own has no card", convergeState({ ...pull(412), worktree: null }) === null, null);
STATE.features.converge = false;
check("nor has a board without converge", convergeState(pull(412)) === null, null);
STATE.features.converge = true;
PR_ACTION_ARMED.add("412:merge");
drawViewButtons();
check("a refused Merge asks for the second press, and is no longer filled", words(head()).endsWith("Merge anyway?") && filled() === "nothing", words(head()));
const realAction = prAction, merges = [];
prAction = id => merges.push(id);
MERGE_FIRED = { pr: "412", at: Date.now() };
startMerge();
check("and that press counts at once", merges.join() === "merge", merges);
PR_ACTION_ARMED.delete("412:merge");
startMerge();
check("while the second click of a double click does not", merges.length === 1, merges);
prAction = realAction;
MERGE_FIRED = null;

// --- stopping a run ------------------------------------------------------------
let SEQ = 0;
const run = { item: "w1", run: "wf_1", name: "converge", status: "running", started: 1000, ended: null, earlier: 0, outcome: null,
  phases: ["Review", "Verify", "Fix", "Verdict", "Gate"], budget: 5, bot: false, steps: [], findings: [] };
const sent = [];
agentCommand = c => sent.push(c);
const session = prSessionName(409, "converge");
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
  mountAgentView(el("pv-term"), { session, agent, model: "m1", models: [["m1", "One"]],
    events: [{ seq: ++SEQ, at: 1000, session, type: "state", state: "working" }, { seq: ++SEQ, at: 1001, session, type: "workflow", turn: "a", ...run }] });
  press(card());
  const asked = words(card()).includes("Stop it Keep going") && !sent.length;
  press(card());
  check(`the panel stops a run of ${name} on the second press`, asked && JSON.stringify(sent) === '[{"command":"stop_workflow","item":"w1"}]', [asked, sent]);
  AGENT_SESSIONS[session].commands = ["send"];
  drawFacts();
  check(`a host of ${name} that cannot stop a run offers no Stop`, card().includes("Converge is working") && !card().includes("flowstop"), words(card()));
  delete AGENT_SESSIONS[session].commands;
  const ended = { seq: ++SEQ, at: 1600, session, type: "workflow", turn: "a", ...run, status: "stopped", outcome: "user", ended: 1600 };
  agentEvents([ended]);
  drawFacts();
  check(`a stopped run of ${name} says so at once and offers Converge again`, words(card()).startsWith("Converge stopped")
    && card().includes("pv-act-converge") && !card().includes("flowstop"), words(card()));
  agentEvents([{ ...ended, ...run, seq: ++SEQ, item: "w2", run: "wf_2" }]);
}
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
check("a double click on its Stop only asks", words(facts()).includes("Stop it") && !sent.length, [words(facts()), sent]);
const lost = facts().includes('title="The step in progress is lost"');
agentEvents([{ seq: ++SEQ, at: 1700, session, type: "workflow", turn: "a", ...run, item: "w2", run: "wf_2", final_stop: true }]);
drawFacts();
check("its title says what stopping costs", lost && facts().includes('title="Stopping now ends this run for good"'), facts());
closeTerminal();
drawFacts();
check("a run in a terminal has no Stop", !facts().includes("flowstop") && !words(facts()).includes("Stop"), words(facts()));

// --- asking on the side --------------------------------------------------------
const list = () => words(el("aside-list").innerHTML);
const mainSession = prSessionName(409, "main");
const mountMain = (agent, ...events) => mountAgentView(el("pv-term"), { session: mainSession, agent, model: "m1", models: [["m1", "One"]],
  events: events.map(([type, fields]) => ({ seq: ++SEQ, at: 1000 + SEQ, session: mainSession, type, ...fields })) });
const hear = (type, fields) => agentEvents([{ seq: ++SEQ, at: 1000 + SEQ, session: mainSession, type, ...fields }]);
const typed = (key, more = {}) => {
  const ev = { type: "keydown", key, target: el("aside-in"), kept: true, preventDefault() {}, stopPropagation() { this.kept = false; }, ...more };
  el("aside-in").id = "aside-in";
  el("pv-aside").dispatchEvent(ev);
  return ev.kept;
};
for (const [agent, name] of [["claude", "Claude"], ["codex", "Codex"]]) {
  sent.length = 0;
  AGENT_SESSIONS = { [mainSession]: { view: "agent", agent } };
  show(409, {}, plain);
  mountMain(agent, ["state", { state: "working" }], ["turn.start", { turn: "t1" }]);
  check(`${name} can be asked on the side, and the pane starts closed`, !el("aside-toggle").hidden && el("pv-aside").hidden, [el("aside-toggle").hidden, el("pv-aside").hidden]);
  asideToggle();
  check(`its pane says what ${name} answers from`, !el("pv-aside").hidden && list().includes(`${name} answers from what this session already knows`)
    && el("aside-note").textContent.endsWith("It keeps working."), list());
  closeInnermostView(true);
  const shut = el("pv-aside").hidden && !sent.length;
  closeInnermostView(true);
  check(`Escape outside the pane closes it, and only the next one stops ${name}`, shut && JSON.stringify(sent) === '[{"command":"interrupt"}]', [shut, sent]);
  sent.length = 0;
  asideToggle();
  el("aside-in").value = "Why <b>macOS</b>?";
  typed("Enter", { shiftKey: true });
  const early = sent.length;
  typed("Enter");
  const [command] = sent;
  check(`Enter asks ${name} and Shift+Enter does not`, !early && sent.length === 1 && command.command === "aside" && command.text === "Why <b>macOS</b>?"
    && /^[\w-]{1,64}$/.test(command.thread) && el("aside-in").value === "", sent);
  ASIDE_ASKING = "";
  hear("aside", { aside: "a1", thread: command.thread, question: "Why <b>macOS</b>?" });
  check("an open question waits, escaped, and holds the next one back", el("aside-list").innerHTML.includes("Why &lt;b&gt;macOS&lt;/b&gt;?")
    && list().includes("Answering from what the session knows") && el("aside-go").disabled, el("aside-list").innerHTML);
  hear("aside", { aside: "a1", thread: command.thread, answer: "The runner is **slow**." });
  check("its answer replaces the wait, and the conversation has neither", list().includes("The runner is slow . Send to session Copy")
    && !el("aside-go").disabled && !(el("agv-pastcol").innerHTML + el("agv-col").innerHTML).includes("macOS"), list());
  sent.length = 0;
  asideAct("send", { id: "a1" });
  asideAct("send", { id: "a1" });
  check("Send to session passes both on, once", sent.length === 1 && sent[0].text === asideMessage({ question: "Why <b>macOS</b>?", answer: "The runner is **slow**." })
    && list().includes("Sent to the session"), sent);
  ASIDE_SENT.clear();
  sent.length = 0;
  asideAsk("And Linux?");
  check("a follow-up stays in its thread", sent.length === 1 && sent[0].thread === command.thread, sent);
  ASIDE_ASKING = "";
  hear("aside", { aside: "a3", thread: command.thread, question: "And Linux?" });
  asideAct("new");
  const starters = () => [el("aside-list").innerHTML.split(/data-aside="starter" disabled/).length - 1, el("aside-list").innerHTML.split(/data-aside="starter">/).length - 1].join();
  const held = [starters(), el("aside-note").textContent];
  hear("aside", { aside: "a3", thread: command.thread, answer: "Faster." });
  const freed = [starters(), el("aside-note").textContent];
  check("New names the open question it hides and holds the starters until its answer", held.join() === "2,0,The question before is still being answered."
    && freed.join() === "0,2,Not in the session's context. It keeps working.", [held, freed]);
  asideAsk("Something else");
  check("New starts another thread with an empty pane", sent[1].thread !== command.thread && list().startsWith("Ask without interrupting"), [sent, list()]);
  ASIDE_ASKING = "";
  hear("aside", { aside: "a2", thread: sent[1].thread, question: "Something else" });
  hear("state", { state: "exited" });
  check("a session that ends marks the open question and refuses another", list().includes("The session ended before it answered.")
    && el("aside-in").disabled && el("aside-note").textContent.includes(`${name} is not running`), [list(), el("aside-note").textContent]);
  check("Escape closes the pane and goes no further", !typed("Escape") && el("pv-aside").hidden && !el("aside-toggle").hidden, el("pv-aside").hidden);
  asideToggle();
  const folded = RELATED_FOLDED;
  foldRelated();
  check("the side panel's button closes the pane and leaves the panel as it was", el("pv-aside").hidden && RELATED_FOLDED === folded, RELATED_FOLDED);
  asideToggle();
  mountMain(agent);
  const before = list();
  hear("aside", { aside: "b1", thread: "earlier", question: "Before?" });
  hear("aside", { aside: "b1", thread: "earlier", answer: "Long ago." });
  sent.length = 0;
  asideAsk("And since?");
  ASIDE_ASKING = "";
  check("a history that arrives in an open pane shows its questions, and a follow-up joins them", before.startsWith("Ask without interrupting")
    && list().includes("Long ago.") && sent[0].thread === "earlier", [before, list(), sent]);
  asideAct("new");
  asideAsk("Afresh");
  ASIDE_ASKING = "";
  const { thread: fresh } = sent[1];
  hear("aside", { aside: "b2", thread: fresh, question: "Afresh" });
  hear("aside", { aside: "b2", thread: fresh, answer: "Yes." });
  const own = list();
  hear("aside", { aside: "b3", thread: "elsewhere", question: "From another page" });
  check("a thread begun in another page takes over once New's has a question", own.includes("Afresh")
    && list().includes("From another page") && !list().includes("Afresh"), [own, list()]);
  asideToggle();
  AGENT_SESSIONS[mainSession].commands = ["send"];
  mountMain(agent, ["state", { state: "idle" }]);
  asideToggle();
  check(`${name} on older Pullman code asks for a restart`, el("aside-in").disabled && el("aside-note").textContent.includes("older Pullman code"), el("aside-note").textContent);
  setAgentSessions({ [mainSession]: { view: "agent", agent, commands: ["send", "aside"] } });
  check("and takes questions once a poll finds it restarted", !el("aside-in").disabled && !el("aside-note").textContent.includes("older Pullman code"), el("aside-note").textContent);
  asideToggle();
  closeAgentView();
  check("no view, no button", el("aside-toggle").hidden && el("pv-aside").hidden, el("aside-toggle").hidden);
  ASIDE_THREADS.clear();
}
AGENT_SESSIONS = { [mainSession]: { view: "agent", agent: "antigravity" } };
mountMain("antigravity", ["state", { state: "idle" }]);
check("Antigravity cannot be asked on the side", el("aside-toggle").hidden && !asideToggle() && el("pv-aside").hidden, el("aside-toggle").hidden);
closeAgentView();
AGENT_SESSIONS = {};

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
const MENUS = ["issue-menu", "view-menu", "text-menu"], menus = () => MENUS.filter(id => !el(id).hidden).join();
MENUS.forEach(id => { el(id).hidden = true; });
const opened = [["[data-issue-menu]", { issueMenu: "setlabel", issueOne: "12" }], ["[data-view-menu]", { viewMenu: "issue" }],
  ["[data-text-menu]", { textMenu: "c1" }]].map(([sel, dataset]) => { click(sel, dataset); return menus(); });
check("opening one menu closes the one before it", opened.join(" ") === "issue-menu view-menu text-menu", opened);
closeTextMenu();
const row = name => words((new RegExp(`<dt>${name}</dt>(<dd>[^]*?</dd>)`).exec(facts()) || ["", ""])[1]);
TERM_SESSION = prSessionName(409, "main");
show(409, { attention: now() - 720 });
check("one session says how long it is idle and parks", row("Session") === "Idle for 12m Park", row("Session"));
show(409, { working: true });
check("or that it works", row("Session") === "Working Park", row("Session"));
TERM_SESSION = "";
show(409, {});
check("one that is not on screen can be opened", row("Session") === "main Park" && facts().includes('data-view-kind="main"'), row("Session"));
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
trunkRed.data = null;
document.getElementById = id => (id === "pv-park" ? null : byId(id));
let threw = "";
try { renderPRView(); } catch (err) { threw = String(err); }
check("the lead's open view redraws once its panel has no data", !threw, threw);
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
  const take = agentCommand;
  for (const agent of ["claude", "codex"]) {
    AGENT_SESSIONS = { [mainSession]: { view: "agent", agent } };
    show(409, {}, plain);
    mountMain(agent, ["state", { state: "idle" }], ["aside", { aside: "s1", thread: "t", question: "Why?" }], ["aside", { aside: "s1", thread: "t", answer: "So." }]);
    asideToggle(true);
    agentCommand = async () => false;
    asideAct("send", { id: "s1" });
    const during = list();
    await new Promise(done => setTimeout(done, 0));
    check(`an answer ${agent} refuses can be sent again`, during.includes("Sent to the session") && list().includes("Send to session")
      && !list().includes("Sent to the session") && el("agv-in").value.includes("Your answer: So."), [during, list(), el("agv-in").value]);
    agentCommand = take;
    sent.length = 0;
    asideAct("send", { id: "s1" });
    await new Promise(done => setTimeout(done, 0));
    check(`and one ${agent} takes stays marked`, sent.length === 1 && list().includes("Sent to the session"), [sent, list()]);
    ASIDE_SENT.clear();
    sent.length = 0;
    const launch = prAction, quiet = toast, launches = [], told = [];
    prAction = action => { launches.push(action); return new Promise(() => {}); };
    toast = text => told.push(text);
    mountMain(agent, ["aside", { aside: "s1", thread: "t", question: "Why?" }], ["aside", { aside: "s1", thread: "t", answer: "So." }]);
    const { rest } = Object.assign(AGENT_VIEW, { rest: { pr: "409", agent, modes: {}, action: "open", picks: {}, age: 60, starting: false } });
    agentSubmit("Go on");
    asideAct("send", { id: "s1" });
    await new Promise(done => setTimeout(done, 0));
    check(`an answer passed on while ${agent} starts leaves its launch alone and can be sent again`, launches.join() === "open" && !sent.length
      && rest.starting && AGENT_VIEW.queued.join() === "Go on" && told.length === 1 && told[0].includes("still starting")
      && list().includes("Send to session") && !list().includes("Sent to the session"), [launches, sent, rest, AGENT_VIEW.queued, told, list()]);
    prAction = launch;
    toast = quiet;
    asideToggle(false);
    closeAgentView();
  }
  console.log("ok the checks ran to their end");
})();
