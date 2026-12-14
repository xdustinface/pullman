// The workflow card's checks, run by `tests/board-agent-view-test.sh` against the page's scripts
// with `?fixture=1`. Each prints `ok <name>` or `FAIL <name>: <detail>`.
const check = (name, ok, detail) => console.log(ok ? `ok ${name}` : `FAIL ${name}: ${detail === undefined ? "" : JSON.stringify(detail)}`);
const text = html => String(html).replace(/<[^>]+>/g, " ").replace(/&#39;/g, "'").replace(/\s+/g, " ").trim();
const sent = [];
agentCommand = c => sent.push(c);
STATE = makeFixture(false);
PRVIEW = "431";
for (const [, id] of FRONT_VIEWS) el(id).hidden = id !== "prview";

let SEQ = 0;
const E = (type, fields = {}) => Object.assign({ seq: ++SEQ, at: 1000 + SEQ, session: "s", type }, fields);
const mount = events => {
  sent.length = 0;
  mountAgentView(el("pv-term"), { session: "s", agent: "claude", events, model: "m1", models: [["m1", "One"]] });
  return AGENT_VIEW;
};
const open = () => el("agv-col").innerHTML;
const past = () => el("agv-pastcol").innerHTML;
const note = () => text(el("agv-note").innerHTML);
const turn = (id, say) => [E("state", { state: "working" }), E("turn.start", { turn: id }),
  E("message", { turn: id, item: `${id}u`, role: "user", text: say }), E("message", { turn: id, item: `${id}m`, role: "assistant", text: `Did ${id}.` }),
  E("turn.end", { turn: id, status: "completed" }), E("state", { state: "idle" })];
const step = (cycle, phase, state, result = "", more = {}) =>
  Object.assign({ cycle, phase, state, result, models: ["Opus"], agents: 1, seconds: state === "done" ? 60 : null, hold: false }, more);
const find = (id, state, more = {}) =>
  Object.assign({ id, cycle: 1, state, title: `Thing <${id}>`, file: "src/a.rs", line: 7, severity: "warning", by: ["Opus"], why: `Why ${id}.`, ruled: "Seen.", commit: null }, more);
const run = (steps, findings, more = {}) => E("workflow", Object.assign({ turn: "a", item: "w1", run: "wf_1", name: "converge", status: "running",
  started: 1000, ended: null, earlier: 0, outcome: null, phases: ["Review", "Verify", "Fix", "Verdict", "Gate"], budget: 5, bot: false, steps, findings }, more));
const card = html => text((html.match(/<div class="flowcard[^]*/) || [""])[0]);
const ended = { status: "completed", ended: 1600 };

// --- a run going on ------------------------------------------------------------
let v = mount([...turn("a", "/converge"), run([], [])]);
check("a run just started says so", card(open()).startsWith("Converge Starting"), card(open()));
agentEvents([run([step(1, "Review", "running", "", { models: ["Opus", "Sonnet"], agents: 2 })], [])]);
check("the reviewers show while they read", card(open()).includes("Two reviewers are reading the change") && card(open()).includes("cycle 1 of 5")
  && card(open()).includes("Opus + Sonnet"), card(open()));
check("a step not reached yet says what it waits for", card(open()).includes("Gate after the verdict"), card(open()));
agentEvents([E("workflow.now", { turn: "a", item: "w1", run: "wf_1", text: "cd /w && git diff <x>" })]);
check("the running agent's command shows without its cd", open().includes("<code>git diff &lt;x&gt;</code>"), open());
const review = step(1, "Review", "done", "2 to check");
agentEvents([run([review, step(1, "Verify", "running")], [find("1", "checking"), find("2", "checking")])]);
check("a step's command goes with the step", !open().includes("git diff") && card(open()).includes("Checking 2 findings"), card(open()));
agentEvents([run([review, step(1, "Fix", "running")], [find("1", "fixing"), find("2", "rejected")])]);
check("a step the run passed over was not needed", card(open()).includes("Verify not needed") && card(open()).includes("Fixing 1 finding"), card(open()));
check("the findings fold into what became of them", card(open()).includes("2 findings 1 being fixed · 1 rejected") && !open().includes("Thing"), card(open()));
check("one card follows one run", open().split('class="flowcard').length === 2, open());
check("the card sits under the turn that started it", open().indexOf("flowcard") > open().indexOf("Did a."), open());
check("the line above the message box says the run goes on", note() === "converging Fixing 1 finding. A message reaches Claude now and leaves the run going.", note());
agentEvents([run([review, step(1, "Fix", "running")], [find("1", "rejected")], { bot: true })]);
check("a bot run with nothing to fix replies to the review", card(open()).startsWith("Converge Replying to the review") && note().startsWith("converging Replying to the review."), card(open()));
agentEvents([run([review, step(1, "Gate", "done", "Failed", { hold: true }), step(1, "Fix", "running")], [find("1", "rejected")], { bot: true })]);
check("a fix after a failed gate says so", card(open()).startsWith("Converge Fixing what the gate found"), card(open()));
agentEvents(turn("b", "How is it going?"));
check("a later turn goes below the card", past().includes("flowcard") && !open().includes("flowcard") && open().includes("Did b."), past());

// --- folds ---------------------------------------------------------------------
const fold = key => agentAct("fold", { key, open: "0" });
const held = step(2, "Verdict", "done", "1 to fix first", { hold: true });
v = mount([...turn("a", "/converge"), run([review, step(1, "Fix", "done", "1 fixed"), step(2, "Review", "done", "Nothing found"), held, step(2, "Fix", "running")],
  [find("1", "later"), find("2", "fixed", { commit: "abcdef1" }), find("3", "fixing", { by: ["the verdict"], cycle: 2 })])]);
fold("wf_1:finds");
check("what is being worked on comes first, what waits after it",
  open().indexOf("Thing &lt;3&gt;") < open().indexOf("Thing &lt;2&gt;") && open().indexOf("Thing &lt;2&gt;") < open().indexOf("Thing &lt;1&gt;"), text(open()));
check("a fixed finding links its commit", /href="[^"]*\/commit\/abcdef1"[^>]*>abcdef1</.test(open()), open());
fold("wf_1:f3");
check("an opened finding says why, its ruling and who found it", card(open()).includes("Why 3. The check: Seen. Show in Files changed Found by the verdict in cycle 2"), card(open()));
check("a verdict that sends the branch back is marked", open().includes('class="flowq hold"'), open());
check("an earlier cycle folds into what it did", card(open()).includes("Cycle 1 1 fixed") && !card(open()).includes("Review 2 to check"), card(open()));
fold("wf_1:past");
check("an opened cycle lists its steps", card(open()).includes("Review 2 to check Opus · 1m Fix 1 fixed Opus · 1m"), card(open()));
let shown = null;
showPRTab = tab => { shown = tab; };
scrollToFile = path => { shown += ` ${path}`; };
agentAct("flowfile", { path: "src/a.rs" });
check("a finding opens its file in Files changed", shown === "files src/a.rs", shown);

// --- stopping and carrying on ----------------------------------------------------
agentAct("flowstop", { item: "w1" });
check("Stop asks once first", !sent.length && card(open()).includes("The step in progress is lost. Stop it Keep going"), card(open()));
agentAct("flowkeep");
check("Keep going leaves the run alone", !sent.length && !card(open()).includes("Stop it"), card(open()));
agentAct("flowstop", { item: "w1", sure: "1" });
check("Stop it stops that run", JSON.stringify(sent) === '[{"command":"stop_workflow","item":"w1"}]', sent);
AGENT_SESSIONS = { s: { view: "agent", agent: "claude", outdated: true, commands: ["send"] } };
agentRender();
check("a host that cannot stop a run offers no Stop", !open().includes('data-agact="flowstop"'), open());
AGENT_SESSIONS = {};
const stopped = [review, step(1, "Fix", "stopped")];
agentEvents([run(stopped, [find("1", "open")], { status: "stopped", outcome: "user", ended: 1600 })]);
check("a stopped run says who stopped it, what is open and what it never reached", card(open()).includes("Stopped by you") && card(open()).includes("10m Carry on")
  && card(open()).includes("Gate not reached") && card(open()).includes("1 finding 1 still open"), card(open()));
check("a stopped run leaves the line above the message box", note() === "idle Ready for a message", note());
sent.length = 0;
agentAct("flowagain", { run: "wf_1" });
check("Carry on asks Claude to resume that run", sent.length === 1 && sent[0].command === "send" && sent[0].text.includes("`wf_1`"), sent);
agentEvents([...turn("c", "Resume it"), run([review, step(1, "Fix", "running")], [find("1", "fixing")], { turn: "c", item: "w2", earlier: 600 })]);
check("a resumed run moves its card to the turn that resumed it", !past().includes("flowcard") && card(open()).includes("Fixing 1 finding"), card(open()));
agentEvents([E("state", { state: "exited" })]);
check("a run ends with its session", card(open()).includes("Stopped when the session ended") && card(open()).includes("Fix stopped")
  && card(open()).includes("1 still open") && card(open()).includes("Carry on"), card(open()));

// --- how a run ends ----------------------------------------------------------------
const whole = [review, step(1, "Fix", "done", "1 fixed"), step(2, "Review", "done", "Nothing found"), step(2, "Verdict", "done", "Ready"), step(2, "Gate", "done", "Passed")];
v = mount([...turn("a", "/converge"), run(whole, [find("1", "fixed")], { ...ended, outcome: "ready" })]);
check("a ready run drops its steps and keeps its cycles", open().includes("flowcard done") && !open().includes("flowstrip")
  && card(open()) === "Converge Ready to merge 2 cycles 10m 1 finding 1 fixed › All 2 cycles what each one found and did ›", card(open()));
fold("wf_1:past");
check("each cycle says what it came to", card(open()).includes("Cycle 1 1 fixed 2m") && card(open()).includes("Cycle 2 verdict ready, gate passed 3m"), card(open()));
v = mount([...turn("a", "/converge"), run([review, step(1, "Fix", "done", "1 for you")], [find("1", "ask")], { ...ended, outcome: "needs-input" })]);
check("a run with a question waits for the reader", open().includes("flowcard ask") && card(open()).includes("Waiting for your decision") && card(open()).includes("1 needs you"), card(open()));
agentEvents([...turn("b", "The first one."), run([], [], { turn: "b", item: "w2", run: "wf_2" })]);
check("a later run ends the wait", past().includes("flowcard stopped") && card(past()).includes("Stopped for your decision"), card(past()));
v = mount([...turn("a", "/converge"), run([review], [], { ...ended, outcome: "gate-failed" })]);
check("a gate that did not finish is named", open().includes("flowcard bad") && card(open()).includes("The gate did not finish"), card(open()));
const blocked = cycle => step(cycle, "Gate", "done", "Could not run", { hold: true });
v = mount([...turn("a", "/converge"), run([step(1, "Review", "done", "Nothing found"), step(1, "Verdict", "done", "Ready"), blocked(1), blocked(2)], [], { ...ended, outcome: "gate-blocked" })]);
check("a gate run again needed no new verdict", card(open()).includes("The gate could not run") && card(open()).includes("Verdict not needed ! Gate Could not run")
  && !card(open()).includes("not reached"), card(open()));
v = mount([...turn("a", "/converge"), run([review], [], { ...ended, outcome: "some-new-word" })]);
check("an ending the page does not know still reads", card(open()).startsWith("Converge Finished"), card(open()));

// --- any other workflow --------------------------------------------------------------
const other = (steps, phases, more = {}) => {
  const { findings, budget, bot, ...event } = run(steps, null, Object.assign({ name: "bug-sweep", phases }, more));
  return event;
};
v = mount([...turn("a", "Sweep it"), other([step(1, "Look", "done", "", { agents: 3 }), step(1, "Judge", "running")], ["Look", "Judge", "Write"])]);
check("another workflow shows its phases", card(open()).startsWith("Bug sweep Judge") && card(open()).includes("Look 3 agents Judge Opus Write not started")
  && !card(open()).includes("cycle"), card(open()));
check("its name stands above the message box", note().startsWith("running bug-sweep Judge."), note());
const many = Array.from({ length: 8 }, (_, i) => `P${i}`);
v = mount([...turn("a", "Sweep it"), other(many.map(p => step(1, p, "done")), many, ended)]);
fold("wf_1:steps");
check("many phases fold into rows", !open().includes("flowstrip") && card(open()).includes("8 phases 8 agents") && card(open()).includes("P7 1 agent"), card(open()));

// --- the sample data -----------------------------------------------------------------
check("the sample data draws no run unasked", !makeAgentFixture("claude").events.some(e => e.type === "workflow"));
for (const [how, want] of [["1", "Fixing 1 finding"], ["done", "Ready to merge"]]) {
  location.search = `?fixture=1&flow=${how}`;
  mountAgentView(el("pv-term"), makeAgentFixture("claude"));
  check(`the sample run with flow=${how} draws`, card(open()).includes(want), card(open()));
}
location.search = "?fixture=1&flow=1";
mountAgentView(el("pv-term"), makeAgentFixture("claude"));
agentEvents(agentFixtureReply(AGENT_VIEW, { command: "stop_workflow", item: AGENT_VIEW.m.runs[0].item }));
check("the sample run can be stopped", card(open()).includes("Stopped by you"), card(open()));
