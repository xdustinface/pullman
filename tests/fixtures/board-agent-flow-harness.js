// The workflow card's checks, and the pinned converge card's, run by `tests/board-agent-view-test.sh` against the page's scripts
// with `?fixture=1`. Each prints `ok <name>` or `FAIL <name>: <detail>`.
const check = (name, ok, detail) => console.log(ok ? `ok ${name}` : `FAIL ${name}: ${detail === undefined ? "" : JSON.stringify(detail)}`);
const text = html => String(html).replace(/<[^>]+>/g, " ").replace(/&#39;/g, "'").replace(/\s+/g, " ").trim();
const sent = [];
agentCommand = c => sent.push(c);
// Every view starts with an empty backlog, rather than the fixture's.
loadBacklog = async subject => { BACKLOG_SUBJECT = subject; return ""; };
STATE = makeFixture(false);
PRVIEW = "431";
for (const [, id] of FRONT_VIEWS) el(id).hidden = id !== "prview";

let SEQ = 0;
// A tenth of a second apart, so however many there are, they all come before the runs end at 1600.
const E = (type, fields = {}) => Object.assign({ seq: ++SEQ, at: 1000 + SEQ / 10, session: "s", type }, fields);
const mount = (events, agent = "claude", session = "s") => {
  sent.length = 0;
  mountAgentView(el("pv-term"), { session, agent, events, model: "m1", models: [["m1", "One"]] });
  return AGENT_VIEW;
};
const open = () => el("agv-col").innerHTML;
const past = () => el("agv-pastcol").innerHTML;
// The slot below the conversation, where a converge run's card is pinned.
const pin = () => el("agv-flow").innerHTML;
// Presses the arrow that folds and opens the pinned card.
const pressPin = () => {
  const [, key, open] = pin().match(/class="flowchev"[^>]*data-key="([^"]*)" data-open="(\d)"/);
  agentAct("fold", { key, open });
};
const note = () => text(el("agv-note").innerHTML);
const turn = (id, say, reply = `Did ${id}.`) => [E("state", { state: "working" }), E("turn.start", { turn: id }),
  E("message", { turn: id, item: `${id}u`, role: "user", text: say }), E("message", { turn: id, item: `${id}m`, role: "assistant", text: reply }),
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
check("a run just started says so", card(pin()).startsWith("Converge Starting"), card(pin()));
pressPin();
agentEvents([run([step(1, "Review", "running", "", { models: ["Opus", "Sonnet"], agents: 2 })], [])]);
check("the reviewers show while they read", card(pin()).includes("Two reviewers are reading the change") && card(pin()).includes("cycle 1 of 5")
  && card(pin()).includes("Opus + Sonnet"), card(pin()));
check("a step not reached yet says what it waits for", card(pin()).includes("Gate after the verdict"), card(pin()));
agentEvents([E("workflow.now", { turn: "a", item: "w1", run: "wf_1", text: "cd /w && git diff <x>" })]);
check("the running agent's command shows without its cd", pin().includes("<code>git diff &lt;x&gt;</code>"), pin());
const review = step(1, "Review", "done", "2 to check");
agentEvents([run([review, step(1, "Verify", "running")], [find("1", "checking"), find("2", "checking")])]);
check("a step's command goes with the step", !pin().includes("git diff") && card(pin()).includes("Checking 2 findings"), card(pin()));
agentEvents([run([review, step(1, "Fix", "running")], [find("1", "fixing"), find("2", "rejected")])]);
check("a step the run passed over was not needed", card(pin()).includes("Verify not needed") && card(pin()).includes("Fixing 1 finding"), card(pin()));
check("the findings fold into what became of them", card(pin()).includes("2 findings 1 being fixed · 1 rejected") && !pin().includes("Thing"), card(pin()));
check("one card follows one run, pinned below the conversation", pin().split('class="flowcard').length === 2 && !el("agv-flow").hidden && !open().includes("flowcard"), pin());
check("the pinned run leaves nothing in the conversation", !open().includes("flowmark") && open().includes("Did a.") && !text(open()).includes("Converge"), text(open()));
check("the line above the message box says the run goes on", note() === "converging A message reaches Claude now and leaves the run going.", note());
agentEvents([run([review, step(1, "Fix", "running")], [find("1", "rejected")], { bot: true })]);
check("a bot run with nothing to fix replies to the review", card(pin()).startsWith("Converge Replying to the review"), card(pin()));
agentEvents([run([review, step(1, "Gate", "done", "Failed", { hold: true }), step(1, "Fix", "running")], [find("1", "rejected")], { bot: true })]);
check("a fix after a failed gate says so", card(pin()).startsWith("Converge Fixing what the gate found"), card(pin()));
agentEvents(turn("b", "How is it going?"));
check("a later turn leaves the card pinned", !past().includes("flowmark") && !open().includes("flowmark") && open().includes("Did b.")
  && card(pin()).startsWith("Converge Fixing what the gate found"), past());

// --- folds ---------------------------------------------------------------------
const fold = key => agentAct("fold", { key, open: "0" });
const held = step(2, "Verdict", "done", "1 to fix first", { hold: true });
v = mount([...turn("a", "/converge"), run([review, step(1, "Fix", "done", "1 fixed"), step(2, "Review", "done", "Nothing found"), held, step(2, "Fix", "running")],
  [find("1", "later"), find("2", "fixed", { commit: "abcdef1" }), find("3", "fixing", { by: ["the verdict"], cycle: 2 })])]);
pressPin();
fold("wf_1:finds");
check("what is being worked on comes first, what waits after it",
  pin().indexOf("Thing &lt;3&gt;") < pin().indexOf("Thing &lt;2&gt;") && pin().indexOf("Thing &lt;2&gt;") < pin().indexOf("Thing &lt;1&gt;"), text(pin()));
check("a fixed finding links its commit", /href="[^"]*\/commit\/abcdef1"[^>]*>abcdef1</.test(pin()), pin());
fold("wf_1:f3");
check("an opened finding says why, its ruling and who found it", card(pin()).includes("Why 3. The check: Seen. Show in Files changed Found by the verdict in cycle 2"), card(pin()));
check("a verdict that sends the branch back is marked", pin().includes('class="flowq hold"'), pin());
check("an earlier cycle folds into what it did", card(pin()).includes("Cycle 1 1 fixed") && !card(pin()).includes("Review 2 to check"), card(pin()));
fold("wf_1:past");
check("an opened cycle lists its steps", card(pin()).includes("Review 2 to check Opus · 1m Fix 1 fixed Opus · 1m"), card(pin()));
let shown = null;
showPRTab = tab => { shown = tab; };
scrollToFile = path => { shown += ` ${path}`; };
agentAct("flowfile", { path: "src/a.rs" });
check("a finding opens its file in Files changed", shown === "files src/a.rs", shown);

// --- stopping and carrying on ----------------------------------------------------
agentAct("flowstop", { item: "w1" });
check("Stop asks once first", !sent.length && card(pin()).includes("The step in progress is lost. Stop it Keep going"), card(pin()));
agentAct("flowkeep");
check("Keep going leaves the run alone", !sent.length && !card(pin()).includes("Stop it"), card(pin()));
agentAct("flowstop", { item: "w1", sure: "1" });
check("Stop it stops that run", JSON.stringify(sent) === '[{"command":"stop_workflow","item":"w1"}]', sent);
AGENT_SESSIONS = { s: { view: "agent", agent: "claude", outdated: true, commands: ["send"] } };
agentRender();
check("a host that cannot stop a run offers no Stop", pin().includes("flowcard") && !pin().includes('data-agact="flowstop"'), pin());
AGENT_SESSIONS = {};
const stopped = [review, step(1, "Fix", "stopped")];
agentEvents([run(stopped, [find("1", "open")], { status: "stopped", outcome: "user", ended: 1600 })]);
check("a stopped run says who stopped it, what is open and what it never reached", card(pin()).includes("Stopped by you") && card(pin()).includes("10m Carry on")
  && card(pin()).includes("Gate not reached") && card(pin()).includes("1 finding 1 still open"), card(pin()));
check("a stopped run leaves the line above the message box", note() === "idle Ready for a message", note());
sent.length = 0;
agentAct("flowagain", { run: "wf_1" });
check("Carry on asks Claude to resume that run", sent.length === 1 && sent[0].command === "send" && sent[0].text.includes("`wf_1`"), sent);
agentEvents([...turn("c", sent[0].text), run([review, step(1, "Fix", "running")], [find("1", "fixing")], { turn: "c", item: "w2", earlier: 600 })]);
check("a resumed run stays pinned and is no earlier run of its own", !past().includes("flowmark") && !open().includes("flowmark")
  && card(pin()).includes("Fixing 1 finding") && !pin().includes("History"), card(pin()));
check("Up skips the message Carry on sent Claude", agentSentTexts(v).join() === "/converge", agentSentTexts(v));
agentEvents([E("state", { state: "exited" })]);
check("a run ends with its session", card(pin()).includes("Stopped when the session ended") && card(pin()).includes("Fix stopped")
  && card(pin()).includes("1 still open") && card(pin()).includes("Carry on"), card(pin()));

// --- how a run ends ----------------------------------------------------------------
const whole = [review, step(1, "Fix", "done", "1 fixed"), step(2, "Review", "done", "Nothing found"), step(2, "Verdict", "done", "Ready"), step(2, "Gate", "done", "Passed")];
v = mount([...turn("a", "/converge"), run(whole, [find("1", "fixed")], { ...ended, outcome: "ready" })]);
pressPin();
check("a ready run drops its steps and keeps its cycles", pin().includes("flowcard done") && !pin().includes("flowstrip")
  && card(pin()) === "Converge Ready to merge 2 cycles 10m › 1 finding 1 fixed › All 2 cycles what each one found and did ›", card(pin()));
fold("wf_1:past");
check("each cycle says what it came to", card(pin()).includes("Cycle 1 1 fixed 2m") && card(pin()).includes("Cycle 2 verdict ready, gate passed 3m"), card(pin()));
v = mount([...turn("a", "/converge"), run([review, step(1, "Fix", "done", "1 for you")], [find("1", "ask")], { ...ended, outcome: "needs-input" })]);
check("a run with a question waits for the reader", pin().includes("flowcard ask") && card(pin()).includes("Waiting for your decision") && card(pin()).includes("1 needs you"), card(pin()));
agentEvents([...turn("b", "The first one."), run([], [], { turn: "b", item: "w2", run: "wf_2" })]);
check("a later run takes the slot and counts the one before it", card(pin()).startsWith("Converge Starting") && text(pin()).includes("History 1") && !pin().includes("Earlier runs"), card(pin()));
check("an earlier run's line opens it under History", past().split('class="flowmark').length === 2 && past().indexOf("flowmark") > past().indexOf("Did a.")
  && !open().includes("flowmark") && past().includes('<button class="flowmark" data-agact="flowpast" data-run="wf_1">') && text(past()).endsWith("1 cycle · 10m show below"), past());
agentAct("flowpast", { run: "wf_1" });
check("a later run ends the wait", card(pin()).includes("Earlier runs Turn 1 · ") && card(pin()).includes("Stopped for your decision · 1 put to you 1 cycle · 10m")
  && pin().split('class="flowold"').length === 2 && !pin().includes("flowagain"), card(pin()));
// The run ends at 1600, after every event the helpers stamp.
const parked = outcome => run([review, step(1, "Fix", "done", "1 for you")], [find("1", "ask")], { ...ended, outcome });
const asks = (agent, outcome, ...events) => mount([...turn("a", "/converge"), parked(outcome), ...events], agent);
const says = (words, more = {}) => E("message", Object.assign({ turn: "b", item: "bu", role: "user", text: words, at: 1700 }, more));
const asked = (decision, at = 1700, kind = "question", more = {}) => [E("approval.request", { turn: "b", request: "r1", item: "q1", kind, title: "Which one?", questions: [], at }),
  ...(decision ? [E("approval.resolved", { request: "r1", decision, at: at + 1, ...more })] : [])];
const report = () => says("Pullman's Converge workflow returned. The board stamped the result.\n{}", { item: "br" });
// Claude runs its workflow itself, so Pullman sends it no report.
for (const agent of ["claude", "codex", "antigravity"]) {
  const hosted = agent !== "claude";
  for (const [name, outcome, events, applies = true] of [
    ["a message", "needs-input", [says("The first one.")]],
    ["an answered question", "needs-input", asked("accept")],
    ["a message about more cycles", "needs-approval", [says("Two more.")]],
    ["an answer that keeps Converge paused", "needs-approval", asked("decline", 1700, "question", { replied: true }), hosted],
    ["a message about a lost decision", "decision-unapplied", [says("Drop it.")]],
    ["a message after Pullman's report", "needs-input", [report(), says("The first one.", { at: 1750 })], hosted],
  ]) {
    if (!applies) continue;
    v = asks(agent, outcome, ...events);
    check(`${agent}: ${name} ends the wait without a later run`, pin().includes("flowcard stopped") && card(pin()).startsWith("Converge Stopped, you replied")
      && card(pin()).includes("1 put to you"), card(pin()));
  }
  pressPin();
  fold("wf_1:finds");
  check(`${agent}: nothing on a run the reader replied to still needs them`, pin().includes('class="flowf put"') && !pin().includes("needs you"), pin());
  for (const [name, events, applies = true] of [
    ["an open question", [says("Hm."), ...asked(null)]],
    ["a declined question", asked("decline")],
    ["a question from before the run ended", asked("accept", 1500)],
    ["an earlier question answered after the run ended", [...asked(null, 1500), E("approval.resolved", { request: "r1", decision: "accept", answers: {}, at: 1700 })]],
    ["an allowed command", asked("accept", 1700, "command")],
    ["a task's notice", [says("Command completed", { origin: "task" })]],
    ["another session's message", [says('<cross-session-message from-name="x">Go on.</cross-session-message>')]],
    ["Pullman's report", [report()], hosted],
    ["a message before Pullman's report", [says("Is it done?", { at: 1650 }), report()], hosted],
  ]) {
    if (!applies) continue;
    v = asks(agent, "needs-input", ...events);
    check(`${agent}: ${name} leaves the run waiting`, pin().includes("flowcard ask") && card(pin()).includes("Converge Waiting for your decision")
      && card(pin()).includes("1 needs you"), card(pin()));
  }
  const receipt = agent === "claude" ? { message: "bu" } : { turn: "b" };
  for (const [name, saved, want] of [
    ["saved before the run ended leaves the run waiting", { created_at: 1500 }, "? Converge Waiting for your decision"],
    ["last edited before the run ended leaves the run waiting", { created_at: 1500, touched_at: 1550 }, "? Converge Waiting for your decision"],
    ["saved after the run ended ends the wait", { created_at: 1650 }, "Converge Stopped, you replied"],
    ["edited, put back or sent by hand after the run ended ends the wait", { created_at: 1500, touched_at: 1650 }, "Converge Stopped, you replied"],
  ]) {
    BACKLOG_DATA = null;
    // Only the PR view's main session shows the backlog.
    const starts = agent === "claude" ? [E("turn.start", { turn: "b", prompt: "Go on.", at: 1700 })] : [says("Go on.")];
    v = mount([...turn("a", "/converge"), parked("needs-input"), ...starts], agent, "rocket-pr-431");
    BACKLOG_SUBJECT = "pr-431";
    BACKLOG_DATA = { items: [], sent: [{ id: "l", prompt: "Go on.", ...saved, sent_at: 1700, ...receipt }] };
    upnextRefresh();
    check(`${agent}: a Later prompt ${name}`, card(pin()).startsWith(want), card(pin()));
    if (agent !== "claude") continue;
    agentEvents([says("Go on.")]);
    check(`claude: a Later prompt ${name} once Claude echoes it`, card(pin()).startsWith(want), card(pin()));
  }
  // Put back and the cap of the sent list remove a prompt's row, and `ran` still names what it started.
  const steered = [says("Command completed", { item: "bt", origin: "task" }), says("Go on.")];
  const taken = E("turn.start", { turn: "b", prompt: "Go on.", item: "bu", at: 1700 });
  for (const [name, events, at, want, applies = true] of [
    ["an old Later prompt no longer in the sent list leaves the run waiting", [says("Go on.")], 1500, "? Converge Waiting for your decision"],
    ["a Later prompt touched after the run ended ends the wait without its row", [says("Go on.")], 1650, "Converge Stopped, you replied"],
    ["an old Later prompt that lands in a task's turn leaves the run waiting", steered, 1500, "? Converge Waiting for your decision", !hosted],
    ["an old Later prompt Claude has yet to echo leaves the run waiting", [taken], 1500, "? Converge Waiting for your decision", !hosted],
    ["an old Later prompt leaves the run waiting once Claude echoes it", [taken, says("Go on.")], 1500, "? Converge Waiting for your decision", !hosted],
    ["a message typed into the turn of an old Later prompt ends the wait", [says("Go on."), says("The first one.", { item: "b2" })], 1500, "Converge Stopped, you replied"],
  ]) {
    if (!applies) continue;
    BACKLOG_DATA = null;
    v = mount([...turn("a", "/converge"), parked("needs-input"), ...events], agent, "rocket-pr-431");
    BACKLOG_SUBJECT = "pr-431";
    BACKLOG_DATA = { items: [], sent: [], ran: [{ ...receipt, at }] };
    agentRender(true);
    check(`${agent}: ${name}`, card(pin()).startsWith(want), card(pin()));
  }
  BACKLOG_DATA = null;
}
v = mount([...turn("a", "/converge"), parked("needs-input"), E("turn.start", { turn: "b", prompt: "Go on.", item: "bu", at: 1700 })], "claude", "rocket-pr-431");
BACKLOG_SUBJECT = "pr-431";
BACKLOG_DATA = { items: [], sent: [{ id: "l", prompt: "Go on.", created_at: 1500, sent_at: 1700, message: "other" }] };
upnextRefresh();
check("claude: a typed message with the words of an old Later prompt ends the wait before Claude echoes it",
  card(pin()).startsWith("Converge Stopped, you replied") && !upnextFrom(v.m.turns.find(t => t.id === "b")), card(pin()));
BACKLOG_DATA = null;
// Claude joins the messages it takes together into one prompt, under the newest one's item.
const waits = (at, ...texts) => E("queued", { messages: texts.map(text => ({ item: text, text })), at });
const takes = prompt => [E("queued", { messages: [], at: 1690 }), E("turn.start", { turn: "b", prompt, item: prompt.split("\n").pop(), at: 1690 })];
for (const [name, before, after, words, want] of [
  ["a message written before the run ended leaves the run waiting", [waits(1500, "How far?")], [], "How far?", "? Converge Waiting for your decision"],
  ["joined messages written before the run ended leave the run waiting", [waits(1500, "Hm.", "How far?")], [], "Hm.\nHow far?", "? Converge Waiting for your decision"],
  ["a message written after the run ended ends the wait", [], [waits(1650, "The first one.")], "The first one.", "Converge Stopped, you replied"],
  ["joined messages end the wait when the newest was written after the run ended", [waits(1500, "Hm.")], [waits(1650, "Hm.", "The first one.")],
    "Hm.\nThe first one.", "Converge Stopped, you replied"],
]) {
  v = mount([...turn("a", "/converge"), ...before, parked("needs-input"), ...after, ...takes(words)]);
  check(`claude: ${name} before Claude echoes it`, card(pin()).startsWith(want), card(pin()));
  agentEvents([says(words, { item: words.split("\n").pop() })]);
  check(`claude: ${name}`, card(pin()).startsWith(want), card(pin()));
}
v = mount([...turn("a", "/converge"), run([review], [], { ...ended, outcome: "gate-failed" })]);
check("a gate that did not finish is named", pin().includes("flowcard bad") && card(pin()).includes("The gate did not finish"), card(pin()));
const blocked = cycle => step(cycle, "Gate", "done", "Could not run", { hold: true });
v = mount([...turn("a", "/converge"), run([step(1, "Review", "done", "Nothing found"), step(1, "Verdict", "done", "Ready"), blocked(1), blocked(2)], [], { ...ended, outcome: "gate-blocked" })]);
pressPin();
check("a gate run again needed no new verdict", card(pin()).includes("The gate could not run") && card(pin()).includes("Verdict not needed ! Gate Could not run")
  && !card(pin()).includes("not reached"), card(pin()));
const failed = (cycle, why) => step(cycle, "Gate", "done", "Failed", { hold: true, why });
v = mount([...turn("a", "/converge"), run([review, failed(1, ["Old <b>reason</b>"]), failed(2, ["`a.rs` broke", "No simulator"])], [], { ...ended, outcome: "gate-blocked" })]);
pressPin();
check("a failed gate says why under the steps", card(pin()).includes("Gate Failed a.rs broke No simulator") && !card(pin()).includes("Old"), card(pin()));
fold("wf_1:past");
check("an earlier cycle says why its gate failed", pin().includes("Old &lt;b&gt;reason") && !pin().includes("<b>reason"), pin());
v = mount([...turn("a", "/converge"), run([review], [], { ...ended, outcome: "some-new-word" })]);
check("an ending the page does not know still reads", card(pin()).startsWith("Converge Finished"), card(pin()));

// --- the pinned card ---------------------------------------------------------------
check("the slot sits between the conversation and the dock",
  /<div class="agjump" id="agv-jump" hidden><\/div><\/div>\s*<div class="agflow" id="agv-flow" hidden><\/div>\s*<div class="agdock">/.test(el("pv-term").innerHTML));
v = mount(turn("a", "Hello"));
check("a session without a run leaves the slot hidden", el("agv-flow").hidden && pin() === "", pin());
const { findings: _f, budget: _b, bot: _o, ...launch } = run([], null, { phases: [] });
v = mount([...turn("a", "/converge"), launch]);
check("a converge run is pinned before its first step names it", card(pin()).startsWith("Converge Starting") && !open().includes("flowcard") && !open().includes("flowmark"), pin());
const going = [review, step(1, "Fix", "running")];
const three = () => [...turn("a", "/converge"), run(whole, [find("1", "fixed")], { ...ended, outcome: "ready" }),
  ...turn("b", "/converge"), run([review], [], { turn: "b", item: "w2", run: "wf_2", ...ended, outcome: "gate-failed" }),
  ...turn("c", "/converge"), run(going, [find("1", "fixing")], { turn: "c", item: "w3", run: "wf_3" })];
v = mount(three());
check("the newest run is pinned and History counts the earlier ones", card(pin()).startsWith("Converge Fixing 1 finding") && text(pin()).includes("History 2 Stop")
  && !pin().includes("Earlier runs"), card(pin()));
fold("flow:history");
check("History lists the earlier runs, newest first", pin().indexOf("The gate did not finish") > pin().indexOf("Earlier runs")
  && pin().indexOf("The gate did not finish") < pin().indexOf("Ready to merge") && card(pin()).includes("Ready to merge · 1 fixed 2 cycles · 10m")
  && !pin().includes("flowold"), card(pin()));
fold("wf_1:run");
check("an earlier run opens to what its card held", pin().split('class="flowold"').length === 2
  && text(pin().slice(pin().indexOf("flowold"))).includes("1 finding 1 fixed › All 2 cycles what each one found and did"), card(pin()));
check("an earlier run that ended has no buttons",pin().split('data-agact="flowstop"').length === 2 && !pin().includes("flowagain"), pin());
v = mount(three());
check("the card starts folded to one line with its steps, its findings and its buttons", !pin().includes("flowstrip") && !pin().includes("flowrows")
  && card(pin()).startsWith("Converge Fixing 1 finding Review Verify Fix Verdict Gate 1 being fixed cycle 1 of 5") && pin().includes('data-agact="flowstop"'), card(pin()));
agentAct("flowstop", { item: "w3" });
check("folded, Stop still asks first", !sent.length && card(pin()).includes("The step in progress is lost. Stop it Keep going"), card(pin()));
agentEvents([run(going, [find("1", "fixing")], { turn: "c", item: "w3", run: "wf_3", final_stop: true })]);
check("Stop says when the run cannot be resumed after it", card(pin()).includes("Stopping now ends this run for good. Stop it Keep going"), card(pin()));
agentAct("flowkeep");
agentEvents([run([review, step(1, "Fix", "done", "1 fixed"), step(2, "Review", "running")], [find("1", "fixed")], { turn: "c", item: "w3", run: "wf_3" })]);
check("a new step leaves the card folded", !pin().includes("flowstrip") && card(pin()).startsWith("Converge Reading the change"), card(pin()));
agentEvents([run([review, step(1, "Fix", "done", "1 fixed"), step(2, "Review", "stopped")], [find("1", "fixed")], { turn: "c", item: "w3", run: "wf_3", status: "stopped", outcome: "user", ended: 1600 })]);
check("a new status leaves the card folded", !pin().includes("flowstrip") && card(pin()).startsWith("Converge Stopped by you"), card(pin()));
v = mount(three());
pressPin();
check("the arrow shows the whole card", pin().includes("flowstrip") && pin().includes("flowrows"), card(pin()));
agentEvents([run(going, [find("1", "fixing")], { turn: "c", item: "w3", run: "wf_3", status: "stopped", outcome: "user", ended: 1600 })]);
check("a new status leaves an opened card open", pin().includes("flowstrip") && card(pin()).startsWith("Converge Stopped by you"), card(pin()));
pressPin();
check("the arrow folds it again", !pin().includes("flowstrip") && !pin().includes("flowrows"), card(pin()));
// As in a browser, the open card takes its height from the conversation and the scroll clamps.
const tx = el("agv-tx");
let txTop = 0;
tx.scrollHeight = 1000;
Object.defineProperties(tx, {
  clientHeight: { get: () => 500 - (pin().includes("flowstrip") ? 200 : 0) - (pin().includes("flownow") ? 40 : 0), configurable: true },
  scrollTop: { get: () => txTop, set: t => { txTop = Math.max(0, Math.min(t, tx.scrollHeight - tx.clientHeight)); }, configurable: true },
});
tx.scrollTop = 500;
pressPin();
check("opening the card keeps the newest lines in sight", tx.scrollTop === 700, tx.scrollTop);
tx.scrollTop = 200;
pressPin();
check("folding the card leaves a reader further up in place", tx.scrollTop === 200, tx.scrollTop);
pressPin();
tx.scrollTop = 700;
const inside = { nodeType: 1, closest: sel => (sel === "#agv-tx" ? {} : null) };
window.getSelection = () => ({ isCollapsed: false, rangeCount: 1, getRangeAt: () => ({ commonAncestorContainer: inside }) });
agentEvents([run(going, [find("1", "fixing")], { turn: "c", item: "w3", run: "wf_3" })]);
check("a card that grows leaves selected text in place", tx.clientHeight === 260 && tx.scrollTop === 700, [tx.clientHeight, tx.scrollTop]);
window.getSelection = () => null;
v = mount([...turn("a", "/converge"), run(going, [find("1", "fixing")]),
  ...turn("b", "/converge"), run([review], [], { turn: "b", item: "w2", run: "wf_2", ...ended, outcome: "gate-failed" })]);
check("a run still going stays pinned over a newer one that ended", card(pin()).startsWith("Converge Fixing 1 finding") && text(pin()).includes("History 1"), card(pin()));
v = mount([...turn("a", "/converge"), run(going, [find("1", "fixing")]),
  ...turn("b", "/converge"), run(going, [find("1", "fixing")], { turn: "b", item: "w2", run: "wf_2" })]);
fold("flow:history");
fold("wf_1:run");
check("an earlier run still going keeps its Stop", pin().includes('data-agact="flowstop" data-item="w1"') && pin().includes('data-agact="flowstop" data-item="w2"'), pin());

// --- any other workflow --------------------------------------------------------------
const other = (steps, phases, more = {}) => {
  const { findings, budget, bot, ...event } = run(steps, null, Object.assign({ name: "bug-sweep", phases }, more));
  return event;
};
v = mount([...turn("a", "Sweep it"), other([step(1, "Look", "done", "", { agents: 3 }), step(1, "Judge", "running")], ["Look", "Judge", "Write"])]);
check("another workflow shows its phases", card(open()).startsWith("Bug sweep Judge") && card(open()).includes("Look 3 agents Judge Opus Write not started")
  && !card(open()).includes("cycle"), card(open()));
check("its name stands above the message box", note().startsWith("running bug-sweep Judge."), note());
check("another workflow keeps its card in the conversation", open().includes("flowcard") && !open().includes("flowmark") && el("agv-flow").hidden && pin() === "", pin());
check("a turn stays in sight for the card under it, and may fold away over a pinned run's line", agentInSight(v.m.turns[0], v.m)
  && !agentInSight({ id: "a", status: "completed", items: [] }, agentFold([...turn("a", "/converge"), run(whole, [], { ...ended, outcome: "ready" })])));
const many = Array.from({ length: 8 }, (_, i) => `P${i}`);
v = mount([...turn("a", "Sweep it"), other(many.map(p => step(1, p, "done")), many, ended)]);
fold("wf_1:steps");
check("many phases fold into rows", !open().includes("flowstrip") && card(open()).includes("8 phases 8 agents") && card(open()).includes("P7 1 agent"), card(open()));

// --- the sample data -----------------------------------------------------------------
check("the sample data draws no run unasked", !makeAgentFixture("claude").events.some(e => e.type === "workflow"));
for (const [how, want] of [["1", "Fixing 1 finding"], ["done", "Ready to merge"], ["again", "History 1"]]) {
  location.search = `?fixture=1&flow=${how}`;
  mountAgentView(el("pv-term"), makeAgentFixture("claude"));
  check(`the sample run with flow=${how} draws`, card(pin()).includes(want), card(pin()));
}
location.search = "?fixture=1&flow=1";
mountAgentView(el("pv-term"), makeAgentFixture("claude"));
agentEvents(agentFixtureReply(AGENT_VIEW, { command: "stop_workflow", item: AGENT_VIEW.m.runs[0].item }));
check("the sample run can be stopped", card(pin()).includes("Stopped by you"), card(pin()));

// A hosted Converge starts from the agent's closing line. Only its own words are a report.
const marker = 'PULLMAN_CONVERGE {"base": "origin/dev"}';
const prologue = "Run Pullman Converge for PR #7 in this worktree.\nRead the brief.";
for (const agent of Object.keys(AGENT_SPECS)) {
  const show = (prompt, words, workflow = true) => {
    const events = [E("turn.start", { turn: "a", prompt }),
      ...words.map((text, i) => E("message", { turn: "a", item: "m" + i, role: "assistant", text,
        phase: agent === "codex" && i === words.length - 1 ? "final_answer" : null })),
      E("turn.end", { turn: "a", status: "completed" })];
    if (workflow && agent === "claude") events.splice(1, 0, E("tool.start", { turn: "a", item: "w1", kind: "tool", title: "Workflow" }));
    if (workflow) events.push(run([], []));
    mountAgentView(el("pv-term"), { session: "s", agent, events });
  };
  show("Explain this protocol", [marker], false);
  agentEvents([E("notice", { level: "error", text: "Sign in again." })]);
  check(agent + " keeps examples outside Converge", open().includes("PULLMAN_CONVERGE"), open());
  show(prologue, agent === "claude" ? ["Rebased."] : ["Rebased.", marker]);
  check(agent + " shows the update while the workflow runs", text(open()).includes("Rebased.") &&
    !open().includes("PULLMAN_CONVERGE") && card(pin()).startsWith("Converge Starting"), text(open()));
  agentAct("fold", { key: "a", open: "0" });
  check(agent + " keeps the handoff out of the expanded turn", text(open()).includes("Hide the turn") &&
    !open().includes("PULLMAN_CONVERGE"), text(open()));
  if (agent === "claude") {
    show("/converge", [marker]);
    check("Claude's native workflow leaves a quoted marker alone", open().includes("PULLMAN_CONVERGE"), open());
    continue;
  }
  const refused = "Converge: The tree changed. Start a fresh Converge from the PR card.";
  show("My answer to Converge\nApprove 5 more cycles", ["Checking for conflicts.", 'PULLMAN_CONVERGE {"approvedCycles": 5}'], false);
  agentEvents([E("notice", { level: "error", text: refused })]);
  check(agent + " shows the refusal and the answer without the handoff", text(open()).includes(refused) &&
    text(open()).includes("Approve 5 more cycles") && !open().includes("PULLMAN_CONVERGE"), text(open()));
  agentAct("fold", { key: "a", open: "0" });
  check(agent + " keeps the explanation in the expanded turn after a refusal", text(open()).includes("Checking for conflicts.") &&
    text(open()).includes(refused) && !open().includes("PULLMAN_CONVERGE"), text(open()));
  show(prologue, [marker + "\nPULLMAN_CONVERGE {}"], false);
  agentEvents([E("notice", { level: "error", text: refused }), E("notice", { level: "error", text: refused })]);
  check(agent + " strips only the closing line even with two notices", AGENT_VIEW.m.turns[0].items[0].text === marker, text(open()));
  show(prologue, ["Ready.\n`" + marker + "`\n"]);
  check(agent + " keeps the prose above the closing line", text(open()).includes("Ready.") &&
    !open().includes("PULLMAN_CONVERGE"), text(open()));
  const said = () => AGENT_VIEW.m.turns[0].items.findLast(it => it.t === "msg").text;
  for (const closing of ["```\n" + marker + "\n```", "```\n" + marker + "\n\n```", "```\n" + marker + "```", "`" + marker + " `"]) {
    show(prologue, ["Ready.\n" + closing]);
    check(agent + " removes the backticks around the handoff " + JSON.stringify(closing), said() === "Ready.", said());
  }
  const block = "Ready.\n```\ngit status\n```";
  show(prologue, [block + "\n" + marker]);
  check(agent + " keeps a code block above the handoff", said() === block, said());
  show(prologue, [marker]);
  check(agent + " needs no answer bubble for just a handoff", !open().includes('class="agrow rep"') &&
    !open().includes("PULLMAN_CONVERGE") && card(pin()).startsWith("Converge Starting"), text(open()));
}

// A board-hosted run uses the same pinned card on either provider.
for (const agent of ["codex", "antigravity"]) {
  const events = [...turn("a", "Converge"), run([step(4, "Gate", "running", "", { models: [agent] })], [])];
  mountAgentView(el("pv-term"), { session: "s", agent, events, models: [["m1", "One"]] });
  check(agent + " pins the gate and cycle count", card(pin()).includes("Running the gate") &&
    card(pin()).includes("cycle 4 of 5") && pin().includes('data-agact="flowstop"'), card(pin()));
  agentEvents([run([step(4, "Gate", "done", "Passed")], [], { ...ended, outcome: "ready" })]);
  check(agent + " settles the same card", card(pin()).includes("Ready to merge") &&
    !pin().includes('data-agact="flowstop"'), card(pin()));
  agentEvents([run([review], [], { ...ended, bot: true, outcome: "bot-pending" })]);
  check(agent + " shows outstanding review work", card(pin()).includes("Review items or replies need attention"), card(pin()));
  agentEvents([run([step(4, "Gate", "stopped")], [], { status: "stopped", outcome: "user", ended: 1600 })]);
  sent.length = 0;
  agentAct("flowagain", { run: "wf_1" });
  check(agent + " is asked to resume the board's run", pin().includes('data-agact="flowagain"') && sent.length === 1
    && sent[0].command === "send" && sent[0].text.endsWith("\nPULLMAN_CONVERGE {}"), sent);
  check(agent + " shows the resume request without its instructions", text(open()).includes("Resume the stopped Converge") &&
    !open().includes("PULLMAN_CONVERGE"), text(open()));
  const resumed = { turn: "b", item: "w2" };
  agentEvents([...turn("b", sent[0].text, "PULLMAN_CONVERGE {}"), run([], [], resumed)]);
  check(agent + " keeps the echoed request readable", text(open()).includes("Resume the stopped Converge") &&
    !open().includes("PULLMAN_CONVERGE"), text(open()));
  check(agent + " recalls only the message typed here on Up", agentSentTexts(AGENT_VIEW).join() === "Converge", agentSentTexts(AGENT_VIEW));
  agentEvents([run([step(4, "Gate", "failed")], [], { ...resumed, status: "failed", ended: 1600 })]);
  check(agent + " offers Carry on for a failed run", card(pin()).startsWith("Converge Failed")
    && pin().includes('data-agact="flowagain"'), card(pin()));
  agentEvents([run([step(4, "Fix", "failed")], [], { ...resumed, status: "failed", outcome: "interrupted", ended: 1600 })]);
  check(agent + " offers no Carry on for an interrupted write", !pin().includes('data-agact="flowagain"'), card(pin()));
  agentEvents([run([step(4, "Gate", "stopped")], [], { ...resumed, status: "stopped", outcome: "interrupted", ended: 1600 })]);
  check(agent + " offers no Carry on for a run whose board died", card(pin()).includes("Stopped")
    && !pin().includes('data-agact="flowagain"'), card(pin()));
  prAction = async () => false;
  AGENT_VIEW.rest = { pr: "431", agent, modes: {}, action: "open", picks: {}, age: 60, starting: false };
  agentAct("flowagain", { run: "wf_1" });
  const waiting = el("agv-upnext").innerHTML;
  check(agent + " waits in Up next without the resume instructions", waiting.includes("Resume the stopped Converge") &&
    !waiting.includes("PULLMAN_CONVERGE"), text(waiting));
}
// Both failed starts above answer in the last view, since the two share one session.
setTimeout(async () => {
  check("a failed start keeps the resume instructions out of the message box",
    AGENT_VIEW.rest.starting === false && !el("agv-in").value.includes("PULLMAN_CONVERGE"), el("agv-in").value);
  // Put back answers with the prompt queued again and `ran` in place of its row in `sent`.
  const row = { id: "l", prompt: "Go on.", created_at: 1500 };
  BACKLOG_DATA = null;
  mount([...turn("a", "/converge"), parked("needs-input"), says("Go on.")], "claude", "rocket-pr-431");
  BACKLOG_SUBJECT = "pr-431";
  BACKLOG_DATA = { items: [], sent: [{ ...row, sent_at: 1700, message: "bu" }] };
  upnextRefresh();
  poll = () => {};
  fetch = async () => ({ ok: true, json: async () => ({ ok: true, items: [{ ...row, touched_at: 1750 }], sent: [], ran: [{ message: "bu", at: 1500 }] }) });
  const restored = await backlogPost({ action: "restore", id: "l" }, true);
  check("an old Later prompt put back leaves the run waiting", restored && card(pin()).startsWith("? Converge Waiting for your decision"), card(pin()));
});
