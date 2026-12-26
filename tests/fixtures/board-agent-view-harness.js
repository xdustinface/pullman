// The agent view's checks, run by `tests/board-agent-view-test.sh` against the page's
// scripts with `?fixture=1`. Each prints `ok <name>` or `FAIL <name>: <detail>`.
const check = (name, ok, detail) => console.log(ok ? `ok ${name}` : `FAIL ${name}: ${detail === undefined ? "" : JSON.stringify(detail)}`);
const text = html => String(html).replace(/<[^>]+>/g, " ").replace(/&#39;/g, "'").replace(/\s+/g, " ").trim();
const sent = [];
agentCommand = c => sent.push(c);
// Every view starts with an empty backlog, rather than the fixture's.
loadBacklog = async subject => { BACKLOG_SUBJECT = subject; return ""; };
STATE = makeFixture(false);
// The agent view draws no account limits, so these checks leave the accounts out.
delete STATE.panels.accounts;
// The same day as the events, so their times carry no date.
STATE.now = 40000;
PRVIEW = "431";
for (const [, id] of FRONT_VIEWS) el(id).hidden = id !== "prview";

// A conversation built event by event, numbered as the driver numbers them.
let SEQ = 0;
const E = (type, fields = {}) => Object.assign({ seq: ++SEQ, at: 1000 + SEQ, session: "s", type }, fields);
// The PR view's main session, the one its backlog sends into.
const SESSION = "rocket-pr-431";
const mount = (agent, events, extra = {}) => {
  sent.length = 0;
  mountAgentView(el("pv-term"), Object.assign({ session: SESSION, agent, events, model: "m1",
    models: [["m1", "One"], ["m2", "Two"]] }, extra));
  return AGENT_VIEW;
};
const key = (k, more = {}) => agentKey(Object.assign({ key: k, target: { tagName: "BODY" }, preventDefault() {} }, more));
const bar = () => el("agv-bar").innerHTML;
const open = () => el("agv-col").innerHTML;
const past = () => el("agv-pastcol").innerHTML;
const all = () => past() + open();
// Opens the card of a turn the reader wrote in, as the link under its answer does.
const whole = id => agentAct("fold", { key: id, open: "0" });
// A turn's card and what follows it, without the reader's messages and the answers above it.
const inCard = (html = open()) => (html.includes('<div class="agturn') ? html.slice(html.indexOf('<div class="agturn')) : "");
// The history's own rail, up to the first card.
const onRail = (html = open()) => html.slice(0, html.length - inCard(html).length);
const pathNotice = (level, before, path, after) => `<div class="agquiet ${level}"><span>${before}<a class="pathlink" role="link"`
  + ` tabindex="0" data-agact="reveal" data-path="${path}">${path}</a>${after}</span></div>`;

// --- every event kind --------------------------------------------------------
SEQ = 0;
const base = [
  E("state", { state: "working" }),
  E("turn.start", { turn: "t1" }),
  E("message", { turn: "t1", item: "u1", role: "user", text: "/pr Make it **fast**" }),
  E("message.delta", { turn: "t1", item: "m1", text: "Looking " }),
  E("message.delta", { turn: "t1", item: "m1", text: "now." }),
];
let v = mount("claude", base);
check("a delta streams into one live message", /class="am live"/.test(open()) && text(open()).includes("Looking now."), open());
check("the prompt shows its skill as a token", open().includes('<span class="skill">/pr</span>'), open());
check("your message heads its turn as a row on the rail, so the turn's card leaves it out",
  /^<div class="agrow user">[^]*class="um" data-msg="u1"[^]*<span class="skill">\/pr<\/span> Make it/.test(open()) && !open().includes('class="ask"'), open());
check("a running turn has its card open under your message, with no link to open it",
  /class="agrow aside "[^]*class="agturn cur open"/.test(open()) && !open().includes("agwhole"), open());
check("a running turn's line says what it is doing", open().includes('<span class="got"><span class="chip accent">working</span> Writing</span>'), open());
check("the state chip says working", text(el("agv-note").innerHTML).includes("working"), el("agv-note").innerHTML);
agentEvents([
  E("message", { turn: "t1", item: "m1", role: "assistant", text: "Looking now, `fast` it is." }),
  E("tool.start", { turn: "t1", item: "c1", kind: "command", title: "make test", cwd: "/w" }),
  E("tool.output", { turn: "t1", item: "c1", text: "ok 1\n" }),
]);
check("a whole message replaces its deltas", !/class="am live"/.test(open()) && open().includes("<code>fast</code>"), open());
check("a short message becomes a note on the work once a step follows",
  /class="agnote"[^]*<code>fast<\/code>/.test(open()) && !open().includes('class="agrep"'), open());
check("a running command spins and says running", open().includes("ckspin") && text(open()).includes("make test running"), text(open()));
agentEvents([E("tool.end", { turn: "t1", item: "c1", kind: "command", title: "make test", cwd: "/w", status: "failed", exit_code: 2, output: "ok 1\nboom" })]);
check("a failed command shows its exit code", text(open()).includes("exit 2"), text(open()));
agentAct("fold", { key: "c1", open: "0" });
check("an opened command shows its output and directory", open().includes("boom") && open().includes("in /w"), open());
agentEvents([
  E("notice", { level: "warning", text: "Model set to `m2` by /a/config.toml now." }),
  E("usage", { turn: "t1", last: { total: 50000 } }),
  E("usage", { limits: { seven_day: { used_percentage: 72, resets_at: null } } }),
  E("usage", { turn: "t1", tokens: { total: 150000 }, cost_usd: 0.42, total_cost_usd: 1.5, context_window: 200000 }),
  E("message", { turn: "t1", item: "m2", role: "assistant", text: "Done, all green." }),
  E("turn.end", { turn: "t1", status: "completed" }),
  E("state", { state: "idle" }),
]);
check("a finished turn folds to your message, the answer and a link to the whole turn",
  text(open()) === "You 00:16 /pr Make it **fast** Claude 00:16 Done, all green. › The whole turn · 1 tool · 13.0s · $0.42" && !open().includes('class="agturn'), text(open()));
whole("t1");
check("a notice shows in the turn, its text and path link in one wrapper",
  open().includes(pathNotice("warning", "Model set to <code>m2</code> by ", "/a/config.toml", " now.")), open());
check("Claude's usage is the context of its last request and the cost, without the turn's total or the plan's limits",
  text(el("agv-usage").innerHTML) === "Context 25% $1.50", el("agv-usage").innerHTML);
check("an idle agent says it is ready", text(el("agv-note").innerHTML) === "idle Ready for a message", text(el("agv-note").innerHTML));
agentEvents([E("notice", { level: "error", text: "lost the connection to /a/agent.sock early", at: 1000 + SEQ + 7200 })]);
check("a notice between turns shows under the last one, in one wrapper too",
  open().includes(pathNotice("error", "lost the connection to ", "/a/agent.sock", " early")), open());
check("a notice that came long after the turn says how much later", text(open()).includes("2h later lost the connection"), text(open()));
agentEvents([E("state", { state: "starting" }),
  E("notice", { level: "error", text: "the session could not be started", at: 1000 + SEQ + 7300 }),
  E("state", { state: "exited" }), E("state", { state: "starting" }),
  E("notice", { level: "warning", text: "Codex's shared server could not be reached" })]);
check("a notice from starting the session again shows below the last turn",
  /agent\.sock[^]*shared server could not/.test(open()), open());
agentEvents([E("turn.start", { turn: "t2" }), E("message", { turn: "t2", item: "u2", role: "user", text: "Again" })]);
check("a notice from starting the session again shows in the turn that start serves, after its prompt",
  open().includes("shared server could not") && !past().includes("shared server could not")
  && /data-msg="u2"[^]*Again[^]*class="agturn cur open"[^]*shared server could not/.test(open()), [past(), open()]);
agentAct("fold", { key: "t1", open: "0" });
check("a notice between turns stays with the turn before it once the next one starts",
  past().includes("agent.sock") && !open().includes("agent.sock"), [past(), open()]);
check("a notice from a start that failed stays with the turn before it, not the turn a later start serves",
  past().includes("could not be started") && !open().includes("could not be started"), [past(), open()]);
agentEvents(base);
check("events already held are skipped by seq", v.events.length === SEQ, [v.events.length, SEQ]);
SEQ = 0;
mount("codex", [E("notice", { level: "error", text: "could not reach the shared server" }),
  E("turn.start", { turn: "n1" }), E("message", { turn: "n1", item: "un1", role: "user", text: "Hello" })]);
check("a notice from before the first turn shows above it",
  past().includes("could not reach the shared server") && !open().includes("could not reach"), [past(), open()]);

// --- folding turns and steps -----------------------------------------------------
SEQ = 0;
const turnA = [
  E("turn.start", { turn: "a" }),
  E("message", { turn: "a", item: "ua", role: "user", text: "First ask" }),
  E("tool.start", { turn: "a", item: "a1", kind: "tool", title: "Read src/x.rs" }),
  E("tool.end", { turn: "a", item: "a1", kind: "tool", title: "Read src/x.rs", status: "completed" }),
  E("tool.start", { turn: "a", item: "a2", kind: "file_change", title: "src/x.rs", changes: [{ path: "src/x.rs", change: "update" }] }),
  E("tool.end", { turn: "a", item: "a2", kind: "file_change", title: "src/x.rs", changes: [{ path: "src/x.rs", change: "update" }], status: "completed" }),
  E("usage", { turn: "a", tokens: { total: 10 }, cost_usd: 1.25, context_window: 100 }),
  E("message", { turn: "a", item: "ma", role: "assistant", text: "Fixed x.\n\nMore detail." }),
  E("turn.end", { turn: "a", status: "completed" }),
];
const turnB = [
  E("turn.start", { turn: "b" }),
  E("message", { turn: "b", item: "ub", role: "user", text: "Second ask" }),
  E("message", { turn: "b", item: "mb", role: "assistant", text: "On it." }),
  E("tool.start", { turn: "b", item: "b1", kind: "command", title: "cargo test", cwd: "/w" }),
  E("tool.end", { turn: "b", item: "b1", kind: "command", title: "cargo test", cwd: "/w", status: "completed", exit_code: 0 }),
  E("tool.start", { turn: "b", item: "b2", kind: "command", title: "cargo fmt", cwd: "/w" }),
  E("tool.end", { turn: "b", item: "b2", kind: "command", title: "cargo fmt", cwd: "/w", status: "completed", exit_code: 0 }),
  E("tool.start", { turn: "b", item: "b3", kind: "tool", title: "Grep TODO" }),
  E("tool.end", { turn: "b", item: "b3", kind: "tool", title: "Grep TODO", status: "completed" }),
  E("tool.start", { turn: "b", item: "b4", kind: "file_change", title: "a.rs, b.rs", changes: [{ path: "a.rs", change: "update" }, { path: "b.rs", change: "add" }] }),
  E("tool.end", { turn: "b", item: "b4", kind: "file_change", title: "a.rs, b.rs", changes: [{ path: "a.rs", change: "update" }, { path: "b.rs", change: "add" }], status: "completed" }),
  E("message", { turn: "b", item: "mb2", role: "assistant", text: "Between." }),
  E("tool.start", { turn: "b", item: "b5", kind: "command", title: "make lint", cwd: "/w" }),
];
v = mount("claude", turnA.concat(turnB));
check("the turn before the current one is your message and the whole answer, its work behind the link",
  /^You \S+ First ask Claude \S+ Fixed x\. More detail\. › The whole turn · 2 tools · 8\.0s · \$1\.25$/.test(text(past())) && !past().includes('class="agturn'), text(past()));
whole("a");
const line = text(inCard(past()));
check("the link opens the turn's card: its number, facts and files, without the message drawn above it",
  line.includes("Turn 1") && !line.includes("First ask") && !past().includes('class="got"') && text(past()).includes("› Hide the turn")
  && line.includes("2 tools · 8.0s · $1.25") && past().includes('<span class="files" title="x.rs">x.rs</span>'), past());
agentAct("fold", { key: "a", open: "1" });
check("and folds on a click", !past().includes('class="tbody"') && text(past()).includes("› The whole turn"), past());
whole("a");
check("a folded turn opens on a click, its work folded too", past().includes('class="tbody"')
  && text(past()).includes("Worked 3s Read a file, edited a file") && !past().includes('class="tlh"')
  && text(past()).includes("More detail."), text(past()));
agentAct("fold", { key: "a:w:a1", open: "0" });
check("a stretch of work opens apart from the run of steps under it", /data-key="a:w:a1" data-open="1"/.test(past())
  && /data-key="a:a1" data-open="0"/.test(past()), past());
agentAct("fold", { key: "a:w:a1", open: "1" });
agentAct("fold", { key: "a", open: "1" });
check("an opened turn folds again", !past().includes('class="tbody"'), past());
const tx = el("agv-tx");
Object.assign(tx, { scrollHeight: 1000, clientHeight: 500, scrollTop: 500 });
agentAct("fold", { key: "a", open: "0" });
check("opening a turn at the bottom keeps the scroll", tx.scrollTop === 500, tx.scrollTop);
agentAct("fold", { key: "a", open: "1" });
check("the open turn reads in full", open().includes('class="tbody"') && text(open()).includes("On it."), text(open()));
check("steps between two messages fold into one line",
  text(open()).includes("Ran 2 commands, searched once, edited 2 files") && !text(open()).includes("cargo fmt"), text(open()));
check("a lone step is its own row, not a group", text(open()).includes("Ran make lint running"), text(open()));
agentAct("fold", { key: "b:b1", open: "0" });
check("a folded run of steps opens on a click", text(open()).includes("cargo fmt") && text(open()).includes("Edited a.rs, b.rs 2 files"), text(open()));
agentEvents([
  E("tool.end", { turn: "b", item: "b5", kind: "command", title: "make lint", cwd: "/w", status: "completed", exit_code: 0 }),
  E("tool.start", { turn: "b", item: "b6", kind: "web_search", title: "rust backoff" }),
]);
check("the live run of steps shows the step it is on and folds the rest",
  text(open()).includes("Ran a command, searched the web › Searched rust backoff") && !text(open()).includes("make lint"), text(open()));
agentAct("fold", { key: "b:b5", open: "0" });
check("and opens to every step on a click", text(open()).includes("Ran make lint") && text(open()).includes("Searched rust backoff running"), text(open()));
agentAct("fold", { key: "b:b5", open: "1" });
agentEvents([
  E("tool.end", { turn: "b", item: "b6", kind: "web_search", title: "rust backoff", status: "completed" }),
  E("turn.end", { turn: "b", status: "interrupted" }),
]);
check("an interrupted turn says so under your message, and shows no answer it never gave",
  /^You \S+ Second ask › The whole turn · 6 tools · [\d.]+s Interrupted\.$/.test(text(open())) && open().includes('<span class="bad">Interrupted.</span>'), text(open()));
whole("b");
check("the ended turn's card keeps its notes in sight and folds the live run of steps", text(open()).includes("On it.")
  && text(open()).includes("Between.") && /data-key="b:b5" data-open="0"/.test(open()) && !text(open()).includes("rust backoff"), open());
agentEvents([
  E("turn.start", { turn: "c" }),
  E("message", { turn: "c", item: "uc", role: "user", text: "Third" }),
  E("turn.end", { turn: "c", status: "failed", error: "rate limited" }),
]);
check("a failed turn gives the error, with no link when there is nothing behind it", /^You \S+ Third Failed: rate limited$/.test(text(open())), text(open()));
check("earlier turns move above the newest one you wrote in", (past().match(/class="agrow user"/g) || []).length === 2
  && (open().match(/class="agrow user"/g) || []).length === 1, past());
v = mount("claude", v.events);
check("a turn that has ended starts with its card closed", !all().includes('class="agturn') && (all().match(/class="agwhole"/g) || []).length === 2, all());

// --- reports and the work between them -------------------------------------------
SEQ = 0;
const said = (turn, item, words, at, more = {}) => E("message", Object.assign({ turn, item, role: "assistant", text: words, at }, more));
const step = (turn, item, title, at, end = {}) => [
  E("tool.start", { turn, item, kind: "command", title, cwd: "/w", at }),
  E("tool.end", Object.assign({ turn, item, kind: "command", title, cwd: "/w", status: "completed", exit_code: 0, at: at + 60 }, end)),
];
const longest = "x".repeat(AGENT_NOTE_MAX);
const reports = html => (html.match(/class="agrep"/g) || []).length;
const stretch = id => new RegExp(`data-key="w:w:${id}" data-open="(\\d)"`).exec(open());
v = mount("claude", [
  E("state", { state: "working" }),
  E("turn.start", { turn: "w", at: 3000 }),
  E("message", { turn: "w", item: "uw", role: "user", text: "Go", at: 3000 }),
  said("w", "n1", "Reading <b>first</b>.", 3000),
  said("w", "blank", "  ", 3005),
  ...step("w", "s1", "make a", 3010),
  said("w", "n2", longest, 3100),
  ...step("w", "s2", "make b", 3110, { status: "failed", exit_code: 1 }),
  ...step("w", "s3", "make c", 3200, { status: "declined" }),
  said("w", "r1", `${longest}y`, 3300),
  ...step("w", "s4", "make d", 3400),
  said("w", "r2", "Two lines.\nSecond.", 3500),
  ...step("w", "s5", "make e", 3600),
  said("w", "r3", "Before your message.", 3700),
  E("message", { turn: "w", item: "uw2", role: "user", text: "And this", at: 3710 }),
  said("w", "n3", "Asking first.", 3720),
  E("tool.start", { turn: "w", item: "s6", kind: "command", title: "git push", cwd: "/w", at: 3730 }),
  E("approval.request", { request: "rw", turn: "w", item: "s6", kind: "command", title: "git push", cwd: "/w", choices: ["accept", "decline"], at: 3731 }),
]);
check("a message past the note length, one with a line break and one before your message are reports", reports(inCard()) === 3
  && text(open()).includes("Two lines. Second.") && text(open()).includes("Before your message."), text(open()));
check("a report reads beside the agent's name and its time", text(open()).includes(`Claude ${fmtClock(3300)} ${longest}y`), text(open()));
check("the work between two reports is one line: how long, what it did, how many notes and failures, and when",
  text(open()).includes(`${fmtClock(3000)} Worked 4m Ran 3 commands, 2 notes · 1 failed to ${fmtClock(3260)}`), text(open()));
check("work without a note names only its steps",
  text(open()).includes(`${fmtClock(3400)} › Worked 1m Ran a command to ${fmtClock(3460)}`), text(open()));
check("work with a few notes keeps them in sight and has nothing to fold", !stretch("n1") && !stretch("n3")
  && (open().match(/<div class="agworkh">/g) || []).length === 2 && open().includes("Reading"), text(open()));
check("work without a note folds to its line", stretch("s4")[1] === "0" && !text(open()).includes("make d"), text(open()));
check("the last work of a running turn shows its note and its step",
  /class="agnote"[^]*Asking first\./.test(open()) && text(open()).includes("git push needs approval")
  && text(open()).includes(`Working ${fmtShort(now() - 3720)}`), text(open()));
check("your message while it works stays outside the work", /class="um steer"[^]*And this[^]*Asking first/.test(inCard()), open());
check("each message of yours is on the history's rail, the first with what the agent reported before you wrote again",
  text(onRail()) === `You ${fmtClock(3000)} Go Claude ${fmtClock(3700)} Before your message. You ${fmtClock(3710)} sent while it worked And this`, text(onRail()));
const row = (kind, at, body) => `<div class="agrow sub ${kind}"><span class="at"><span>${at == null ? "" : agentStamp(at)}</span></span>`
  + `<span class="rail"><span><i></i></span></span><div class="body">${body}`;
check("notes sit on the rail with their times and the steps under them without, a message without words left out",
  open().includes(row("said", 3000, '<div class="agnote" data-said="n1">Reading &lt;b&gt;first&lt;/b&gt;.</div>')) && open().includes(row("steps", null, '<div class="tl k-command">'))
  && open().includes(row("steps", null, '<div class="grp">')) && text(open()).includes(`Ran make a 1m 00s › ${fmtClock(3100)} ${longest} Ran 2 commands`)
  && (open().match(/class="agnote"/g) || []).length === 3, open());
const rows = kind => (inCard().match(new RegExp(`class="agrow ${kind}"`, "g")) || []).length;
check("every entry of the turn is a row on the rail, marked by who it is from",
  rows("user") === 1 && rows("rep") === 3 && rows("work open bad") === 1 && rows("work") === 2 && rows("work open live") === 1
  && rows("aside ") === 0 && rows("ask") === 1, open());
check("no pause is written between entries less than four minutes apart", !/class="agrow aside gap/.test(open()), open());
check("the turn's markup carries no inline handler", !/\son\w+=/.test(open()), open());
agentAct("fold", { key: "w:w:s4", open: "0" });
agentEvents([
  E("approval.resolved", { request: "rw", decision: "accept", at: 3740 }),
  E("tool.end", { turn: "w", item: "s6", kind: "command", title: "git push", cwd: "/w", status: "completed", exit_code: 0, at: 3750 }),
  ...step("w", "s7", "make f", 3760),
]);
check("a settled approval leaves the work in one piece", text(open()).includes("Ran 2 commands, 1 note")
  && !text(open()).includes("Asked git push"), text(open()));
agentEvents([said("w", "r4", "Done.", 3900), E("turn.end", { turn: "w", status: "completed", at: 3900 }), E("state", { state: "idle" })]);
check("the last report after your last message is its answer",
  text(open()) === `You ${fmtClock(3000)} Go Claude ${fmtClock(3700)} Before your message. You ${fmtClock(3710)} sent while it worked And this Claude ${fmtClock(3900)} Done.`
    + ` › The whole turn · 7 tools · 15m 00s`, text(open()));
whole("w");
check("a turn with two messages of yours draws its card once", (open().match(/data-key="w" data-open="1"/g) || []).length === 2 && (open().match(/class="agturn/g) || []).length === 1, open());
check("a turn's last message is a report however short", reports(inCard()) === 4 && text(inCard()).includes(`Claude ${fmtClock(3900)} Done.`), text(open()));
check("the work of a finished turn keeps how the reader left it", stretch("s4")[1] === "1" && stretch("s5")[1] === "0", open());

SEQ = 0;
v = mount("codex", [
  E("turn.start", { turn: "w", at: 5000 }),
  E("message", { turn: "w", item: "uw", role: "user", text: "Go", at: 5000 }),
  said("w", "c1", "Checking the tests.", 5000, { phase: "commentary" }),
  ...step("w", "s1", "make a", 5010),
  said("w", "c2", "The tests pass.\n\nOne thing needs your call.", 5100, { phase: "commentary" }),
  ...step("w", "s2", "make b", 5110),
  said("w", "f1", "All done.", 5200, { phase: "final_answer" }),
  ...step("w", "s3", "make c", 5210),
  E("turn.end", { turn: "w", status: "completed", at: 5300 }),
]);
check("Codex's final answer is the answer, though a step follows it and a longer report came before",
  text(open()) === `You ${fmtClock(5000)} Go Codex ${fmtClock(5200)} All done. › The whole turn · 3 tools · 5m 00s`, text(open()));
whole("w");
check("Codex's commentary follows the same rule, and its final answer is always a report", reports(inCard()) === 2
  && text(open()).includes(`Codex ${fmtClock(5100)} The tests pass.`) && text(open()).includes(`Codex ${fmtClock(5200)} All done.`)
  && text(open()).includes("Ran a command, 1 note"), text(open()));

SEQ = 0;
v = mount("claude", [
  E("state", { state: "working" }),
  E("turn.start", { turn: "w", at: 6000 }),
  E("message", { turn: "w", item: "uw", role: "user", text: "Go", at: 6000 }),
  ...step("w", "s1", "make a", 6010),
  said("w", "r1", "Two lines.\nSecond.", 6100),
]);
check("work above a report in a running turn has ended", stretch("s1")[1] === "0"
  && text(open()).includes(`${fmtClock(6010)} › Worked 1m Ran a command to ${fmtClock(6070)}`) && !text(open()).includes("to now"), text(open()));
SEQ = 0;
v = mount("claude", [
  E("state", { state: "working" }),
  E("turn.start", { turn: "w", at: 7000 }),
  E("message", { turn: "w", item: "uw", role: "user", text: "Go", at: 7000 }),
  ...step("w", "s1", "make a", 7010),
  E("message.delta", { turn: "w", item: "n1", text: "Next ", at: 7100 }),
]);
check("work above a short line it may still use as a note stays open", stretch("s1")[1] === "1"
  && text(open()).includes(`Working ${fmtShort(now() - 7010)}`) && text(open()).includes("make a"), text(open()));
agentEvents([said("w", "n1", "Next I check b.", 7100)]);
check("and shows its step once that line is whole", text(open()).includes("make a") && text(open()).includes("Next I check b.")
  && text(open()).includes("Working"), text(open()));

SEQ = 0;
const noted = n => Array.from({ length: n }, (_, i) => [said("w", `p${i}`, `Note ${i}.`, 8000 + i * 100),
  ...step("w", `q${i}`, `make ${i}`, 8010 + i * 100)]).flat();
const has = (...words) => words.every(w => text(open()).includes(w));
v = mount("claude", [
  E("state", { state: "working" }),
  E("turn.start", { turn: "w", at: 8000 }),
  E("message", { turn: "w", item: "uw", role: "user", text: "Go", at: 8000 }),
  ...noted(7),
]);
check("running work of many notes shows them all", stretch("p0")[1] === "1" && has("Note 0.", "Note 3.", "Note 6."), text(open()));
agentAct("fold", { key: "w:w:p0", open: "1" });
check("closed, it keeps its first two and last two notes with the steps after each, and one row for the rest",
  has("Note 0.", "Note 1.", "Note 5.", "Note 6.") && !has("Note 2.") && !has("Note 3.") && !has("Note 4.") && !has("make 2")
  && /Note 1\.[^]*make 1[^]*Show 3 more notes · 3 steps[^]*Note 5\./.test(text(open())), text(open()));
agentEvents(step("w", "q7", "make 7", 8800));
check("work the reader closed stays closed as it goes on", stretch("p0")[1] === "0" && has("Show 3 more notes · 3 steps"), text(open()));
agentAct("fold", { key: "w:w:p0", open: "0" });
check("the row opens every note", stretch("p0")[1] === "1" && has("Note 2.", "Note 3.", "Note 4.") && !has("more notes"), text(open()));
agentEvents([E("turn.end", { turn: "w", status: "completed", at: 9000 }), E("state", { state: "idle" })]);
check("a turn that ends without a report folds to your message and the link", text(open()) === `You ${fmtClock(8000)} Go › The whole turn · 8 tools · 16m 40s`, text(open()));
whole("w");
check("and the work stays open once the turn ends", stretch("p0")[1] === "1", text(open()));
SEQ = 0;
v = mount("claude", [E("turn.start", { turn: "w", at: 8000 }), E("message", { turn: "w", item: "uw", role: "user", text: "Go", at: 8000 }),
  ...noted(6), E("turn.end", { turn: "w", status: "completed", at: 9000 })]);
whole("w");
check("finished work of many notes starts closed", stretch("p0")[1] === "0" && has("Show 2 more notes · 2 steps"), text(open()));
SEQ = 0;
v = mount("claude", [E("turn.start", { turn: "w", at: 8000 }), E("message", { turn: "w", item: "uw", role: "user", text: "Go", at: 8000 }),
  ...noted(5), E("turn.end", { turn: "w", status: "completed", at: 9000 })]);
whole("w");
check("five notes show in full, since hiding one would save nothing", !stretch("p0") && has("Note 0.", "Note 2.", "Note 4.")
  && !has("more notes"), text(open()));

// --- a reply cut off without a closing message --------------------------------
for (const agent of Object.keys(AGENT_SPECS)) {
  SEQ = base.at(-1).seq;
  const caret = () => all().includes('class="am live"');
  const note = () => text(el("agv-note").innerHTML);
  const stopped = () => !caret() && text(all()).includes("Looking now.") && !note().includes("Writing");
  mount(agent, base);
  agentEvents([E("usage", { turn: "t1", last: { total: 100 } }),
    E("message", { turn: "t1", item: "task", role: "user", origin: "task", text: "Build ended" }),
    E("tool.start", { turn: "t1", item: "sub", kind: "agent", title: "scan", detached: true })]);
  check(`${agent}: background activity leaves the typing caret alone`, caret() && note().includes("Writing"), note());
  agentEvents([E("message", { turn: "t1", item: "u2", role: "user", text: "Change course" })]);
  check(`${agent}: steering keeps the partial reply without its caret`, stopped(), text(all()));
  agentEvents([E("message.delta", { turn: "t1", item: "m2", text: "Instead" })]);
  check(`${agent}: only the fresh reply has a caret`,
    all().split('class="am live"').length === 2 && note().includes("Writing"), note());
  agentEvents([E("tool.start", { turn: "t1", item: "cmd", kind: "command", title: "make" })]);
  check(`${agent}: moving on to a command ends the stream`, stopped() && note().includes("Running make"), note());

  for (const status of ["completed", "interrupted", "failed"]) {
    mount(agent, [...base, E("turn.end", { turn: "t1", status })]);
    check(`${agent}: no caret in history after the turn ended as ${status}`, stopped(), text(all()));
  }
  mount(agent, [...base, E("state", { state: "exited" })]);
  check(`${agent}: an exit during a reply says how to resume it`,
    stopped() && note() === "exited Not running. A message resumes it", note());

  mount(agent, [...base, E("notice", { level: "warning", text: "Retrying", retry: true })]);
  check(`${agent}: a retry interrupts the reply`, stopped() && note().includes("Trying again"), note());
  agentEvents([E("retry.over", { turn: "t1" })]);
  check(`${agent}: a successful retry does not revive the caret`, stopped() && note().includes("Thinking"), note());
  agentEvents([E("message.delta", { turn: "t1", item: "m1", text: " More" })]);
  check(`${agent}: new words resume the stream`, caret() && text(all()).includes("Looking now. More"), text(all()));
}

// --- the row that ends the history while a turn runs --------------------------------
for (const agent of Object.keys(AGENT_SPECS)) {
  SEQ = 0;
  const ago = n => now() - n;
  const make = { turn: "w", item: "s1", kind: "command", title: "make a", cwd: "/w" };
  // The row's words when it is the last thing in the history, else "".
  const last = () => (open().includes('class="agrow sub now"') ? text(open().slice(open().lastIndexOf('<div class="agrow'))) : "");
  const step = (name, want, ...events) => {
    agentEvents(events);
    check(`${agent}: ${name}`, last() === want, text(open()));
  };
  mount(agent, [E("state", { state: "working" }), E("turn.start", { turn: "w", at: ago(301) }),
    E("message", { turn: "w", item: "uw", role: "user", text: "Go", at: ago(300) })]);
  step("before the first step the history ends with what the agent is on", "Thinking 5m");
  step("a running step says for how long", "Running 4m", E("tool.start", { ...make, at: ago(240) }));
  check(`${agent}: the row spins and its time ticks`, /class="agrow sub now"[^]*ckspin[^]*class="age-live/.test(open()), open());
  agentAct("fold", { key: "w", open: "1" });
  step("folding the running turn keeps the row", "Running 4m");
  step("what a command prints does not restart a time", "Running 4m", E("tool.output", { turn: "w", item: "s1", text: "a\n", at: ago(200) }));
  step("once the step ends the agent thinks", "Thinking 3m", E("tool.end", { ...make, status: "completed", exit_code: 0, at: ago(180) }));
  step("a message sent while it works takes no place at the end", "Thinking 3m", E("message", { turn: "w", item: "uw2", role: "user", text: "Also", at: ago(170) }));
  step("a report does not end the turn, nor does a notice", "Thinking 2m", said("w", "r1", "One.\n\nTwo.", ago(120)), E("notice", { level: "warning", text: "Something to know.", at: ago(110) }));
  step("a message read back from history does not turn its time back", "Thinking 2m", said("w", "r0", "One.\n\nTwo.", ago(300), { backfill: true }));
  step("a reply streams in, also past a background task's notice", "Writing 50s", E("message.delta", { turn: "w", item: "m1", text: "So ", at: ago(50) }),
    E("message", { turn: "w", item: "uw3", role: "user", origin: "task", text: "The build ended", at: ago(48) }));
  const beside = (item, at) => E("tool.start", { turn: "w", item, kind: "agent", title: "scan", detached: true, at });
  step("a subagent logged while it writes does not hide the reply", "Writing 50s", beside("d0", ago(50)));
  step("a reply your message cut off is no longer written", "Thinking 50s", E("message", { turn: "w", item: "uw4", role: "user", text: "Stop that", at: ago(45) }));
  for (const words of ["Claude is retrying: unknown", "Reconnecting... 2/5"]) {
    step(`"${words}" says it tries again, counted from the first notice`, "Trying again 40s",
      E("notice", { level: "warning", text: words, retry: true, at: ago(40) }), E("notice", { level: "warning", text: words, retry: true, at: ago(30) }));
    step("until the service answers", "Thinking 20s", E("retry.over", { turn: "w", at: ago(20) }));
  }
  step("a subagent's step is not the agent's own", "Thinking 20s", E("tool.start", { turn: "w", item: "x1", parent: "s1", kind: "command", title: "ls", at: ago(5) }));
  step("nor is a subagent working beside it", "Thinking 19s", beside("d1", ago(19)));
  const listed = E("tasks", { tasks: [{ task_id: "7", item: "b1", kind: "command", title: "make a", started: ago(18) }], at: ago(18) });
  step("a command listed as in the background is what it is on until it goes on", "Running 18s", E("tool.start", { ...make, item: "b1", at: ago(18) }), listed);
  step("a subagent logged after it does not show that it went on", "Running 18s", beside("d2", ago(17)));
  step("and no longer once it does", "Thinking 15s", said("w", "r2", "It builds.", ago(15)));
  step("a request that waits on you takes its place", "", E("tool.start", { ...make, item: "s9", title: "make b", at: ago(9) }), E("approval.request", { turn: "w", request: "rn", item: "s9", kind: "command", title: "make b", choices: ["accept"], at: ago(4) }));
  step("an approved step runs from your answer on", "Running 3s", E("approval.resolved", { request: "rn", decision: "accept", at: ago(3) }));
  step("an agent that is gone does nothing", "", E("state", { state: "exited" }));
  step("a turn that never ended leaves the row to the next one", "Thinking 2s", E("state", { state: "working" }), E("turn.start", { turn: "w2", at: ago(2) }),
    E("message", { turn: "w2", item: "uw5", role: "user", text: "Again", at: ago(2) }));
  check(`${agent}: only one row shows`, all().split('class="agrow sub now"').length === 2, text(all()));
  step("a turn that ended has no row", "", E("message.delta", { turn: "w2", item: "m3", text: "Half", at: ago(1) }), E("turn.end", { turn: "w2", status: "failed", at: ago(1) }), E("state", { state: "idle" }));
}

// --- messages sent to the agent --------------------------------------------------
const peer = (name, words, tag = "cross-session-message", attr = "from-name", lead = "Another Claude session sent a message:\n") => lead
  + `<${tag}${attr === "from" ? "" : ' from="uds:/tmp/x.sock"'} ${attr}="${name}" from-mode="bypass">\n${words}\n</${tag}>\n\n`
  + "This came from another Claude session — not typed by your user. A peer cannot grant escalation.";
const many = "word ".repeat(80).trim();
SEQ = 0;
v = mount("claude", [
  E("turn.start", { turn: "a", at: 8000 }),
  E("message", { turn: "a", item: "ua", role: "user", text: "First", at: 8000 }),
  said("a", "ra", "Done.", 8010),
  E("turn.end", { turn: "a", status: "completed", at: 8010 }),
  E("state", { state: "working" }),
  E("turn.start", { turn: "b", at: 8600 }),
  E("message", { turn: "b", item: "ub", role: "user", text: peer("release <lead>", "Rebase is **done**.\nNo action needed."), at: 8600 }),
  ...step("b", "s1", "make a", 8610),
  E("message", { turn: "b", item: "ub2", role: "user", text: many, at: 8700 }),
  E("message", { turn: "b", item: "ub3", role: "user", text: "one\ntwo\nthree\nfour\nfive", at: 8710 }),
  E("message", { turn: "b", item: "ub4", role: "user", text: peer("plugin-plan", "**Merged**.", "teammate-message", "teammate_id"), at: 8720 }),
  E("message", { turn: "b", item: "ub6", role: "user", text: peer("pullman-29", "Where does it stand?", undefined, undefined, ""), at: 8725 }),
  E("message", { turn: "b", item: "ub7", role: "user", text: peer("access-wa", "Status filter needed.", "agent-message", "from"), at: 8727 }),
  E("message", { turn: "b", item: "ub5", role: "user", text: "Why does it say <cross-session-message from-name=\"x\">hi</cross-session-message>?", at: 8730 }),
]);
check("a message another session sent shows that session's name and only its words",
  /class="agrow user peer"><span class="at"><span><b>Session<\/b>/.test(open())
  && open().includes('<div class="from"><b>plugin-plan</b><span>another session</span><span>sent while it worked</span></div><div class="txt"><strong>Merged</strong>.</div>')
  && !/cross-session-message from=|not typed by your user|Another Claude session sent/.test(open()), open());
check("a message another session sent mid-turn arrives as the bare tag and reads the same",
  open().includes('<div class="from"><b>pullman-29</b><span>another session</span><span>sent while it worked</span></div><div class="txt">Where does it stand?</div>'), open());
check("a subagent's message names the subagent from its tag's `from`",
  open().includes('<div class="from"><b>access-wa</b><span>another session</span><span>sent while it worked</span></div><div class="txt">Status filter needed.</div>')
  && !open().includes("agent-message"), open());
check("the turn's line names the session that asked, without the tag around its words",
  open().includes('<span class="ask">release &lt;lead&gt;: Rebase is <strong>done</strong>.\nNo action needed.</span>'), open());
check("a person quoting the tag is left as typed", rows("user peer") === 3
  && open().includes('<div class="txt">Why does it say &lt;cross-session-message from-name=&quot;x&quot;&gt;hi&lt;/cross-session-message&gt;?</div>'), open());
check("a long message, or one of many lines, shows its first lines and offers the rest",
  open().includes(`<div class="txt clamp">${many}</div><button class="more" data-agact="fold" data-key="b:m:ub2" data-open="0">Show all</button>`)
  && open().includes('data-key="b:m:ub3" data-open="0">Show all</button>') && (inCard().match(/class="more"/g) || []).length === 2, open());
check("what you sent into a turn another session started is on the history's rail, and what the sessions sent is not",
  (onRail().match(/class="um steer" data-msg="(\w+)"/g) || []).join().replace(/[^,]*data-msg="(\w+)"/g, "$1") === "ub2,ub3,ub5" && !onRail().includes("peer"), onRail());
agentAct("fold", { key: "b:m:ub2", open: "0" });
check("Show all opens it and offers to fold it again",
  open().includes(`<div class="txt">${many}</div><button class="more" data-agact="fold" data-key="b:m:ub2" data-open="1">Show less</button>`)
  && open().includes('data-key="b:m:ub3" data-open="0">Show all'), open());
check("a turn another session started after a rest says how long the session was idle",
  /class="tbody"><div class="agrow aside gap"><span class="at"><\/span><span class="rail"><\/span><div class="body">Idle for 10m<\/div><\/div><div class="agrow work/.test(open()), open());
check("no pause is written inside a turn under four minutes", (open().match(/class="agrow aside gap/g) || []).length === 1, open());
agentEvents([
  ...step("b", "s2", "make b", 8970),
  said("b", "rb", "Both built.\nNothing failed.", 9269),
  E("turn.end", { turn: "b", status: "completed", at: 9300 }),
  E("state", { state: "working" }),
  E("turn.start", { turn: "c", at: 9539 }),
  E("message", { turn: "c", item: "uc", role: "user", text: "Next", at: 9539 }),
]);
agentAct("fold", { key: "b", open: "0" });
check("a silence of four minutes inside a turn is written as time passed, a shorter one is not",
  text(past()).includes(`Why does it say`) && /<div class="agrow aside gap"><span class="at"><\/span><span class="rail"><\/span><div class="body">4m later<\/div><\/div><div class="agrow work/.test(past())
  && (past().match(/class="agrow aside gap/g) || []).length === 2, past());
check("a turn of your own a second short of four minutes after the last says nothing", !/class="agrow aside gap/.test(open()), open());
agentEvents([
  E("turn.end", { turn: "c", status: "completed", at: 9540 }),
  E("turn.start", { turn: "d", at: 9840 }),
  E("message", { turn: "d", item: "ud", role: "user", text: "And then", at: 9840 }),
  E("tool.start", { turn: "d", item: "sd", kind: "command", title: "make d", cwd: "/w", at: 9840 }),
]);
check("a turn of your own after a rest says how long the session waited for you",
  /class="tbody"><div class="agrow aside gap you"><span class="at"><\/span><span class="rail"><\/span><div class="body">Waited 5m for you<\/div><\/div><div class="agrow work/.test(open()), open());
agentEvents([
  E("turn.end", { turn: "d", status: "completed", at: 9841 }),
  E("turn.start", { turn: "e", at: 9842 }),
  E("message", { turn: "e", item: "ue", role: "user", text: "And now", at: 9842 }),
]);
check("the history's own rail writes no pause, since each message carries its time", !onRail(past()).includes("agrow aside gap") && !open().includes("gap"), past());
check("a turn with only your message is that message and what the agent is on, with no card and no link",
  text(open()) === `You ${fmtClock(9842)} And now Thinking ${fmtShort(now() - 9842)}`, text(open()));

// --- turns a background task started --------------------------------------------
SEQ = 0;
v = mount("claude", [
  E("turn.start", { turn: "k", at: 8000 }),
  E("message", { turn: "k", item: "uk", role: "user", text: "Monitor event: \"push\": `PUSH-EXIT=0`", origin: "task", at: 8000 }),
  said("k", "rk", "Pushed.", 8004), E("turn.end", { turn: "k", status: "completed", at: 8004 }),
  E("turn.start", { turn: "q", at: 8900 }), said("q", "rq", "Noted.", 8901), E("turn.end", { turn: "q", status: "completed", at: 8901 }),
  E("turn.start", { turn: "z", at: 9000 }), E("message", { turn: "z", item: "uz", role: "user", text: "Go on", at: 9000 }),
  E("message", { turn: "z", item: "uz2", role: "user", text: "Agent \"<scan>\" completed", origin: "task", at: 9010 }),
  E("state", { state: "working" })]);
const LINE = '<button class="agline';
const RUN = '<div class="agbtw';
const count = (html, what) => html.split(what).length - 1;
// When a fold starts and ends, as its line writes it.
const spanned = (from, to) => fmtClock(from) + (fmtClock(from) === fmtClock(to) ? "" : ` to ${fmtClock(to)}`);
check("the last report of turns the reader had no part in reads like an answer, under one dashed line for the turn before it",
  text(past()) === `› 1 earlier report ${spanned(8000, 8004)} Claude ${fmtClock(8901)} Noted. › The whole turn · 0 tools · 1.0s`
  && past().includes('title="1 background task"') && count(past(), RUN) === 1 && !past().includes(LINE) && !past().includes('class="agturn'), past());
agentAct("fold", { key: "run:k", open: "0" });
check("one press on that line shows the earlier report as text, on the rail",
  text(past()).includes(`Claude ${fmtClock(8004)} Pushed. › The whole turn · 0 tools · 4.0s Claude ${fmtClock(8901)} Noted.`) && count(past(), 'class="agrow rep"') === 2
  && !past().includes(LINE), past());
whole("k");
whole("q");
check("a turn a background task started names the task's notice as its prompt",
  past().includes('<span class="ask">Background task: Monitor event: &quot;push&quot;: <code>PUSH-EXIT=0</code></span>'), past());
check("a turn started with no notice says the agent started it", text(past()).includes("Claude started this turn on its own."), past());
agentAct("fold", { key: "k", open: "1" });
check("closing such a turn leaves its report", text(past()).includes("Pushed. › The whole turn") && count(past(), 'class="agturn open"') === 1, past());
check("a notice that arrives during a turn shows as the task's own row",
  /class="agrow user peer"><span class="at"><span><b>Task<\/b>/.test(open())
  && open().includes('<div class="from"><b>Background task</b><span>sent while it worked</span></div><div class="txt">Agent &quot;&lt;scan&gt;&quot; completed</div>'), open());
check("Up never brings back a background task's notice", agentSentTexts(v).join("|") === "Go on", agentSentTexts(v));

// --- runs of turns nobody sent -----------------------------------------------------
// A turn Claude started itself: a task's `notice` or nothing, a step, its report, its cost.
const woke = (id, at, report, more = {}) => [
  E("turn.start", { turn: id, at }),
  ...(more.notice ? [E("message", { turn: id, item: `u${id}`, role: "user", text: more.notice, origin: "task", at })] : []),
  E("tool.start", { turn: id, item: `c${id}`, kind: "command", title: `check ${id}`, at }),
  E("tool.end", { turn: id, item: `c${id}`, kind: "command", title: `check ${id}`, status: "completed", exit_code: 0, at: at + 1 }),
  ...(report == null ? [] : [said(id, `r${id}`, report, at + 2)]),
  ...(more.free ? [] : [E("usage", { turn: id, cost_usd: 0.1, at: at + 2 })]),
  E("turn.end", Object.assign({ turn: id, status: more.status || "completed", at: at + 3 }, more.error ? { error: more.error } : {})),
];
const asked = (id, at, words) => [E("turn.start", { turn: id, at }), E("message", { turn: id, item: `u${id}`, role: "user", text: words, at }),
  said(id, `r${id}`, "Done.", at + 1), E("turn.end", { turn: id, status: "completed", at: at + 2 })];
SEQ = 0;
v = mount("claude", [
  ...asked("u", 10000, "Watch it"),
  ...woke("w1", 10100, "No change. Builds compile."),
  ...woke("w2", 10200, "no change", { free: true }),
  ...woke("w3", 10300, "**No change.** Still waiting."),
  ...woke("w4", 10400, "- Uploaded `v1`.\nMore below.", { notice: 'Background command "Upload <b>" completed (exit code 0)' }),
  ...woke("w5", 10500, "No change!"),
  E("state", { state: "idle" })]);
const w4 = `Claude ${fmtClock(10402)} Uploaded v1 . More below. › The whole turn · 1 tool · 3.0s · $0.10`;
check("checks that found nothing new never stand as the last report, and fold to a faint line on either side of it",
  !past() && text(open()) === `You ${fmtClock(10000)} Watch it Claude ${fmtClock(10001)} Done. › The whole turn · 0 tools · 2.0s`
    + ` › 3 checks found nothing new ${spanned(10100, 10303)} ${w4} › 1 check found nothing new ${spanned(10500, 10503)}`
  && count(open(), 'class="agbtwh quiet"') === 2 && !open().includes(LINE), text(open()));
check("a fold's tip adds up what started its turns, its tools and what they cost", open().includes('title="3 wake-ups · 3 tools · $0.20"'), open());
agentAct("fold", { key: "run:w1", open: "0" });
check("an opened fold lists its turns, and those in a row that open with the same sentence as one, whatever its case or emphasis",
  count(open(), 'class="agline same"') === 1
  && text(open()).includes(`3 times No change. until ${fmtClock(10300)} 3 tools · $0.20`) && !text(open()).includes("Builds compile"), text(open()));
agentAct("fold", { key: "same:w1", open: "0" });
check("the folded turns open to a line each", text(open()).includes("No change. Builds compile.") && count(open(), LINE) === 4, text(open()));
check("a line carries no handler of its own", !/\son\w+=/.test(open()), open());
agentEvents(woke("w6", 10600, "No change!"));
check("what the reader opened stays open as another turn joins",
  text(open()).includes(`${w4} › 2 checks found nothing new`) && text(open()).includes("No change. Builds compile."), text(open()));
agentEvents([E("turn.start", { turn: "w7", at: 10700 })]);
check("a turn that has only begun leaves what is above it as it was",
  text(open()).includes("2 checks found nothing new") && text(open()).includes("No change. Builds compile.") && /class="agbtw open"[^]*class="agturn cur open bare"/.test(open()), text(open()));
agentEvents([E("tool.start", { turn: "w7", item: "cw7", kind: "command", title: "check w7", at: 10701 })]);
check("a running turn nobody sent is the last entry, drawn open, and the last report stays",
  text(open()).includes(w4) && text(open()).includes("2 checks found nothing new")
  && /class="agturn cur open"[^]*Claude started this turn on its own\./.test(open()) && open().includes(`<span class="mono">to now</span>`), open());
agentEvents([said("w7", "rw7", "Both builds are out.", 10702), E("turn.end", { turn: "w7", status: "completed", at: 10703 })]);
check("a new report takes the last one's place, which joins the earlier ones",
  text(open()).includes(`Done. › The whole turn · 0 tools · 2.0s › 1 earlier report ${spanned(10100, 10603)}`)
  && text(open()).endsWith(`Claude ${fmtClock(10702)} Both builds are out. › The whole turn · 1 tool · 3.0s`) && count(open(), 'class="agbtwh') === 3, text(open()));
check("the opened fold keeps the checks between two reports as faint lines", count(open(), 'class="agbtwh quiet"') === 2 && text(open()).includes(w4), text(open()));

// Which reports hold news. The rest fold to the faint line, with what each of them was.
for (const [words, quiet, tools] of [
  ["No change. Both builds still run.", true], ["Nothing new since the last look.", true], ["Nothing has changed.", true], ["Nothing to report.", true],
  ["No response requested.", true], ["**No change** on `main`.", true, 2],
  ["No changes since the last check.", true], ["- No change.", true], ["## Nothing new", true],
  ["That was the old watcher, already stopped.", true], ["The watch expired, so I restarted it.", true], ["That notice is from a leftover timer.", true],
  ["That watcher now reports the failed job too.", false, 1],
  ["The iOS test build succeeded.", false], ["The first review agrees with the plan.", false], ["Nothing beats a green run. All 12 jobs passed.", false],
  ["The gate is green. The old watch expired too.", false], ["No change. Should I keep watching?", false],
  ["No change to the gate, but two jobs failed.", false], ["No change. Both builds still run, but slowly.", true], [`No change in the gate. ${"The review found a bug. ".repeat(20)}`, false]]) {
  SEQ = 0;
  v = mount("claude", [...asked("u", 15000, "Watch it"), E("turn.start", { turn: "q1", at: 15100 }),
    ...Array.from({ length: tools || 0 }, (_, i) => step("q1", `sq${i}`, "make", 15101 + i)).flat(), said("q1", "rq1", words, 15200),
    E("turn.end", { turn: "q1", status: "completed", at: 15201 })]);
  check(`${quiet ? "no news" : "news"}: ${words.slice(0, 60)}`, text(open()).endsWith(`1 check found nothing new ${spanned(15100, 15201)}`) === quiet
    && (count(open(), 'class="agrow rep"') === 1) === quiet, text(open()));
}

// What has to stay in sight does, and what stopped short says so.
SEQ = 0;
v = mount("claude", [
  ...asked("u", 20000, "Watch it"),
  ...woke("a1", 20100, "Fine."),
  ...woke("a2", 20200, "Fine."),
  E("approval.request", { request: "r2", turn: "a2", item: "ca2", kind: "command", title: "git push", cwd: "/w", choices: ["accept", "decline"], at: 20204 }),
  ...woke("a3", 20300, "Fine."),
  ...woke("a4", 20400, "Partial.", { status: "failed", error: "rate limited" }),
  ...woke("a5", 20500, null),
  E("turn.start", { turn: "y", at: 20600 }), E("message", { turn: "y", item: "uy", role: "user", text: "ok", at: 20600 }),
  E("state", { state: "waiting_approval" })]);
check("a folded run keeps the turn that waits on the reader in sight, with its request",
  text(past()).includes(`› 1 earlier report ${spanned(20100, 20203)}`) && past().includes('title="2 wake-ups · 2 tools · $0.20"')
  && /class="agbtw">[^]*class="agturn open"[^]*data-agact="approve"[^]*class="agrow rep"/.test(past()) && !past().includes(LINE), past());
check("a turn that failed or said nothing is never the last report, and the line after it counts both",
  text(past()).endsWith(`Claude ${fmtClock(20302)} Fine. › The whole turn · 1 tool · 3.0s · $0.10 › 1 turn without a report · 1 turn failed ${spanned(20400, 20503)}`)
  && past().includes('<span class="bad">1 turn failed</span>'), text(past()));
agentAct("fold", { key: "quiet:a4", open: "0" });
check("a turn that failed says so on its line, in the colour of a failure",
  /class="agline bad"[^>]*data-key="a4"[^]*<span class="res">Failed: rate limited<\/span>/.test(past()), past());
check("a turn without a report says so", /data-key="a5"[^]*<span class="res">No report\.<\/span>/.test(past()), past());
agentAct("fold", { key: "run:a1", open: "0" });
check("the opened fold shows the turn in sight once, after the report before it",
  count(past(), 'class="agturn') === 1 && /Fine\.[^]*data-agact="approve"[^]*Fine\./.test(past()), past());

// A background agent asks between turns, so its request names no turn and lands in the last one.
SEQ = 0;
v = mount("claude", [
  ...asked("u", 25000, "Watch it"),
  ...woke("b1", 25100, "Fine."),
  ...woke("b2", 25200, "Fine."),
  E("approval.request", { request: "r3", item: "sub1", kind: "command", title: "git push", cwd: "/w", choices: ["accept", "decline"], at: 25300 }),
  E("state", { state: "waiting_approval" })]);
check("a request made between turns is in sight, though the turn that holds it has ended",
  /class="agturn cur open"[^]*data-agact="approve"/.test(open()), open());
agentEvents([E("approval.resolved", { request: "r3", decision: "accept" }), E("state", { state: "idle" })]);
check("the turn's report takes its place once the request is answered", !open().includes('class="agturn')
  && text(open()).endsWith(`› 1 earlier report ${spanned(25100, 25103)} Claude ${fmtClock(25202)} Fine. › The whole turn · 1 tool · 3.0s · $0.10`), open());

// An answer is the reader's own message, so a limit that ends the turn right after it hides neither.
const LIMIT = "You've hit your weekly limit";
for (const agent of ["claude", "codex"]) {
  const answeredWith = (resolved, before = []) => {
    SEQ = 0;
    v = mount(agent, [
      ...asked("u", 25400, "Watch it"),
      E("turn.start", { turn: "q", at: 25500 }),
      E("message", { turn: "q", item: "uq", role: "user", text: '<agent-message from="lead">look</agent-message>', at: 25500 }),
      ...before,
      E("approval.request", { request: "rq", turn: "q", kind: "question", title: "Leftovers", at: 25510,
        questions: [{ id: "How far?", header: "Leftovers", question: "How far?", multiple: true, options: [{ label: "Docs (Recommended)" }, { label: "Code" }] }] }),
      E("approval.resolved", { request: "rq", at: 25900, ...resolved }),
      E("turn.end", { turn: "q", status: "failed", error: LIMIT, at: 25901 }),
      E("turn.start", { turn: "c", at: 25905, prompt: "Your last turn was cut off by the account's usage limit." }),
      said("c", "rc", "Carrying on.", 25910), E("turn.end", { turn: "c", status: "completed", at: 25911 })]);
  };
  const row = `You ${fmtClock(25900)} answered Leftovers Docs, Code`;
  answeredWith({ decision: "accept", answers: { "How far?": ["Docs (Recommended)", "Code"] } }, [said("q", "rq1", "One thing is open.", 25505)]);
  check(`${agent}: an answer shows as your message though a limit ended its turn, after the report that led to it`,
    text(all()).includes(`${fmtClock(25505)} One thing is open. ${row} › The whole turn`) && text(all()).includes(`Failed: ${LIMIT}`) && !all().includes(RUN), text(all()));
  whole("q");
  check(`${agent}: the opened turn shows the answer where it was asked, without a second line for it`,
    text(inCard(all())).includes(row) && !all().includes("agdone"), text(all()));
  check(`${agent}: recalling the messages typed here leaves an answer out`, agentSentTexts(v).join() === "Watch it", agentSentTexts(v));
  for (const [what, resolved, line] of [["a log without the words", { decision: "accept" }, "Answered Leftovers"], ["a declined question", { decision: "decline" }, "Answered Leftovers: declined"]]) {
    answeredWith(resolved);
    check(`${agent}: ${what} leaves the turn folded`, all().includes(RUN) && text(all()).includes("1 turn failed") && !text(all()).includes("answered"), text(all()));
    agentAct("fold", { key: "run:q", open: "0" });
    agentAct("fold", { key: "quiet:q", open: "0" });
    whole("q");
    check(`${agent}: and ${what} says only what is known`, text(all()).includes(line) && !text(all()).includes("allowed"), text(all()));
  }
  const settled = (n, at) => [
    E("approval.request", { request: `rs${n}`, turn: "s", kind: "question", title: "Base", questions: [{ id: "b", header: `Base ${n}`, question: "Which?", options: [{ label: "main" }] }], at }),
    E("approval.resolved", { request: `rs${n}`, decision: "accept", answers: { b: "main" }, at: at + 1 })];
  SEQ = 0;
  v = mount(agent, [E("state", { state: "working" }), E("turn.start", { turn: "s", at: 25920 }),
    E("message", { turn: "s", item: "us", role: "user", text: '<agent-message from="lead">look</agent-message>', at: 25920 }),
    said("s", "rs1", "First thing is open.", 25921), ...settled(1, 25922), said("s", "rs2", "Second thing is open.", 25924), ...settled(2, 25925)]);
  check(`${agent}: while a turn runs on after your answers, the reports that led to them show once, in its card`,
    ["First", "Second"].every(which => count(text(all()), `${which} thing is open.`) === 1 && inCard(all()).includes(`${which} thing is open.`))
      && text(onRail(all())).includes("answered Base 1 main") && text(onRail(all())).includes("answered Base 2 main"), text(all()));
}
// Claude can open a turn on its own with a question.
SEQ = 0;
v = mount("claude", [E("turn.start", { turn: "w", at: 25950 }),
  E("approval.request", { request: "rw", turn: "w", kind: "question", title: "Base", questions: [{ id: "b", header: "Base", question: "Which?", options: [] }], at: 25951 }),
  E("turn.start", { turn: "x", at: 25960 }), E("message", { turn: "x", item: "ux", role: "user", text: "Next", at: 25960 }),
  E("approval.resolved", { request: "rw", decision: "accept", answers: { b: "main" }, at: 25970 })]);
check("an answer lands in the turn that asked, though a newer one runs", text(all()).indexOf("answered Base main") >= 0 && text(all()).indexOf("answered Base main") < text(all()).indexOf("Next"), text(all()));
whole("w");
check("a turn Claude opened with a question still says who started it", text(all()).includes("Claude started this turn on its own."), text(all()));

// The driver logs why the session died as a notice between turns, which lands in the last one.
SEQ = 0;
v = mount("claude", [
  ...asked("u", 26000, "Watch it"),
  ...woke("d1", 26100, "Fine."),
  ...woke("d2", 26200, "Fine."),
  E("notice", { level: "error", text: "lost the connection", at: 26300 }),
  E("state", { state: "exited" })]);
const died = html => count(html, 'class="agquiet error"') === 1 && text(html).includes("lost the connection");
check("an error logged in a turn nobody sent shows once under its report", /Fine\.[^]*class="agquiet error"/.test(open()) && !open().includes(LINE) && died(open()), open());
whole("d2");
check("the opened turn shows it once, inside its card", /class="agturn cur open"[^]*class="agquiet error"/.test(open()) && died(open()), open());

// A message from another session is none of the reader's, so its turn joins the run and keeps its card there.
SEQ = 0;
v = mount("claude", [
  ...woke("p1", 30000, "One."),
  E("turn.start", { turn: "p2", at: 30100 }),
  E("message", { turn: "p2", item: "up2", role: "user", text: '<cross-session-message from="x" from-name="lead">status?</cross-session-message>', at: 30100 }),
  said("p2", "rp2", "All good.", 30101), E("turn.end", { turn: "p2", status: "completed", at: 30102 }),
  ...woke("p3", 30200, "Two."),
  ...asked("p4", 30300, "thanks")]);
check("a turn another session sent joins the run, which counts it apart",
  text(past()) === `› 2 earlier reports · 1 message from another session ${spanned(30000, 30102)} Claude ${fmtClock(30202)} Two. › The whole turn · 1 tool · 3.0s · $0.10`
  && past().includes('title="1 wake-up · 1 tool · $0.10"'), past());
agentAct("fold", { key: "run:p1", open: "0" });
whole("p2");
check("its report keeps the other session's message behind the link", text(past()).includes("All good. › Hide the turn") && text(past()).includes("lead: status?"), past());

// What Pullman sends a session itself is nobody's typing, so it is never the reader's.
SEQ = 0;
const NUDGE = "Your last turn stopped on an error: rate limited. Check where you were and carry on with what was interrupted.";
v = mount("claude", [
  ...asked("e1", 35000, "Go on"),
  E("turn.start", { turn: "e2", at: 35600 }),
  E("message", { turn: "e2", item: "ue2", role: "user", text: NUDGE, at: 35600 }),
  E("message", { turn: "e2", item: "ue3", role: "user", text: "The question or approval you last waited on is no longer open, and the user never answered it.", at: 35601 }),
  said("e2", "re2", "Back at it.", 35602), E("turn.end", { turn: "e2", status: "completed", at: 35603 })]);
check("a turn Pullman started is none of the reader's, so only its report shows",
  text(open()) === `You ${fmtClock(35000)} Go on Claude ${fmtClock(35001)} Done. › The whole turn · 0 tools · 2.0s Claude ${fmtClock(35602)} Back at it. › The whole turn · 0 tools · 3.0s`,
  text(open()));
whole("e2");
check("a message Pullman sent itself names Pullman, on the turn's line and on the rail",
  text(open()).includes("Pullman: Your last turn stopped on an error: rate limited.") && text(open()).includes("Pullman 09:53 Pullman sent while it worked The question or approval"),
  text(open()));
check("the session idled before Pullman's message, it never waited for the reader", text(open()).includes("Idle for 10m") && !text(open()).includes("for you"), text(open()));
check("recalling the messages typed here skips Pullman's own", agentSentTexts(v).join() === "Go on", agentSentTexts(v));

SEQ = 0;
v = mount("codex", [...woke("x1", 40000, "One."), ...woke("x2", 40100, "Two."), ...asked("x3", 40200, "go")]);
check("Codex has no turns of its own making, so a turn without a prompt keeps its card",
  !past().includes("agrun") && !past().includes(LINE) && count(text(past()), "No prompt recorded.") === 2, text(past()));

SEQ = 0;
v = mount("claude", [...asked("u", 50000, "Watch it"), ...woke("s1", 50100, "No change."), ...woke("s2", 50200, "No change."), ...asked("y", 50300, "thanks"),
  ...asked("y2", 50400, "bye")]);
agentAct("task-show", { item: "cs1" });
check("showing a step opens the run, the folded turns and the turn it sits in",
  /data-key="run:s1" data-open="1"/.test(past()) && /data-key="same:s1" data-open="1"/.test(past()) && /data-key="s1" data-open="1"/.test(past())
  && /data-key="s2" data-open="0"/.test(past()) && text(past()).includes("check s1"), past());

SEQ = 0;
v = mount("claude", [...asked("u", 60000, "Watch it"), ...Array.from({ length: 300 }, (_, i) => woke(`m${i}`, 60100 + i * 10, `Update ${i}.`)).flat(),
  ...asked("y", 70000, "thanks"), ...asked("y2", 70100, "bye")]);
check("a long run draws as its one line and the last report, with no turn built behind it",
  count(past(), RUN) === 1 && !past().includes(LINE) && !inCard(past()) && text(past()).includes("› 299 earlier reports") && text(past()).includes("Update 299.")
  && !text(past()).includes("Update 298.") && past().includes('title="299 wake-ups · 299 tools · $29.90"'),
  text(past()).slice(0, 300));

location.search = "?fixture=1&watch=1";
mountAgentView(el("pv-term"), makeAgentFixture("claude"));
check("the fixture's watch shows the last news between your messages, with what came before and after it folded",
  count(all(), RUN) === 5 && text(past()).includes("Both iOS tests that failed in the full run pass when run alone") && text(past()).includes("› 1 earlier report · 1 message from another session")
  && text(open()).includes("sent while it worked dont give the build to the testers before i say so Claude")
  && /› 2 earlier reports · 1 turn failed [^›]* Claude [^›]* iOS 65 is uploaded to TestFlight[^›]*› The whole turn[^›]*› 4 checks found nothing new/.test(text(open())) && !all().includes(LINE), text(all()));
location.search = "?fixture=1";

// --- your messages and the answers to them ----------------------------------------
SEQ = 0;
const big = `${"Long answer. ".repeat(60)}\n\nThe end.`;
v = mount("claude", [
  E("turn.start", { turn: "y1", at: 80000 }), E("message", { turn: "y1", item: "uy1", role: "user", text: "First <b>", at: 80000 }),
  ...step("y1", "sy1", "make", 80001), said("y1", "ry1", big, 80070), E("turn.end", { turn: "y1", status: "completed", at: 80071 }),
  ...woke("o1", 80100, "No change."),
  // Pullman's own message heads a turn, and the reader writes into it while it runs.
  E("turn.start", { turn: "o2", at: 80200 }), E("message", { turn: "o2", item: "uo2", role: "user", text: NUDGE, at: 80200 }),
  ...step("o2", "so2", "check", 80201), said("o2", "no2", "Picking it up.", 80262), ...step("o2", "so3", "check again", 80263),
  E("message", { turn: "o2", item: "um", role: "user", text: "is it ok?", at: 80330 }),
  said("o2", "no3", "Checking.", 80331), ...step("o2", "so4", "status", 80332), said("o2", "ro2", "Yes, fine.", 80400),
  E("notice", { turn: "o2", level: "warning", text: "Claude is retrying: overloaded", retry: true, at: 80401 }),
  E("notice", { turn: "o2", level: "error", text: "lost the connection", at: 80402 }),
  E("turn.end", { turn: "o2", status: "completed", at: 80403 }),
  ...woke("o3", 80500, "API down", { status: "failed", error: "API down" }),
  ...asked("y2", 80600, "thanks"),
  ...asked("y3", 80700, "bye")]);
const yours = html => [...html.matchAll(/class="um[^"]*" data-msg="(\w+)"/g)].map(found => found[1]).join();
check("your messages are a turn's prompt and what you sent while one ran, never Pullman's own",
  v.m.turns.flatMap(agentMine).map(it => it.id).join() === "uy1,um,uy2,uy3" && yours(all()) === "uy1,um,uy2,uy3", yours(all()));
check("a message you sent into a turn nobody typed is on the rail with the report after it, not the note on the work",
  text(past()).includes(`You ${fmtClock(80330)} sent while it worked is it ok? Claude ${fmtClock(80400)} Yes, fine. › The whole turn · 3 tools`)
  && !text(past()).includes("Checking.") && !text(past()).includes("Picking it up."), text(past()));
check("an error the turn logged shows under the answer, and its other notices stay behind the link",
  /Yes, fine\.[^]*class="agquiet error"[^]*lost the connection/.test(past()) && !past().includes("retrying"), past());
check("the turn you wrote into is in no run, so each run counts only what is around it",
  count(past(), RUN) === 2 && text(past()).includes("› 1 check found nothing new") && text(past()).includes("› 1 turn failed"), text(past()));
check("an answer older than your last two is cut short and offers the rest",
  /class="agrep cut"[^]*data-key="ans:ry1" data-open="0">Show all<\/button>/.test(past()) && !text(past()).includes("The end.")
  && count(all(), 'class="agrep cut"') === 1 && count(all(), "Show all") === 1, past());
agentAct("fold", { key: "ans:ry1", open: "0" });
check("Show all gives the whole answer and offers to cut it again", text(past()).includes("The end.") && past().includes('data-key="ans:ry1" data-open="1">Show less</button>')
  && !past().includes("agrep cut"), past());
whole("o2");
check("the whole turn shows Pullman's message as what started it, and your message where it came in",
  /class="ask">Pullman: Your last turn stopped[^]*class="um steer" data-msg="um"[^]*Checking\./.test(inCard(past())) && text(past()).includes("› Hide the turn"), inCard(past()));
check("the history's markup carries no inline handler", !/\son\w+=/.test(all()), all());

const jump = () => el("agv-jump").innerHTML;
check("the rail beside the history has a mark per message of yours, hollow for one sent while a turn ran",
  !el("agv-jump").hidden && [...jump().matchAll(/<button( class="mid")? data-agact="jump" data-msg="(\w+)" aria-label/g)].map(f => f[2] + (f[1] ? "*" : "")).join() === "uy1,um*,uy2,uy3", jump());
check("its list shows each message and its time, escaped, with the rail's own mark beside it",
  text(jump()).startsWith(`Your messages 4 First &lt;b&gt; ${fmtClock(80000)} is it ok? ${fmtClock(80330)} thanks ${fmtClock(80600)}`)
  && /class="it mid" data-agact="jump" data-msg="um" title="Sent while a turn ran"><i><\/i>/.test(jump()) && !jump().includes("First <b>"), jump());
check("the rail carries no inline handler", !/\son\w+=/.test(jump()), jump());
{
  // The stand-in page lays nothing out, so the rows and where they sit are given.
  const tx = el("agv-tx"), find = tx.querySelectorAll, rect = tx.getBoundingClientRect, was = tx.scrollTop, height = tx.scrollHeight;
  let scrolled = 0;
  const landed = [];
  const fake = (msg, y) => ({ dataset: { msg }, closest: sel => (msg === "inner" ? {} : null),
    matches: sel => sel === (["rep", "inner"].includes(msg) ? ".agrow.rep" : ".um[data-msg]"), getBoundingClientRect: () => ({ top: y - scrolled }),
    classList: { remove() {}, add: name => landed.push(`${msg}:${name}`) }, offsetWidth: 0 });
  const laid = [fake("uy1", 100), fake("inner", 150), fake("um", 400), fake("uy2", 700), fake("uy3", 900)];
  tx.querySelectorAll = () => laid;
  tx.getBoundingClientRect = () => ({ top: 0 });
  Object.defineProperty(tx, "scrollTop", { configurable: true, get: () => scrolled, set: y => { scrolled = y; } });
  Object.defineProperty(tx, "scrollHeight", { configurable: true, get: () => 5000 });
  scrolled = 500;
  agentAct("jump", { msg: "uy1" });
  check("a mark jumps to its message, a little under the history's top, and flashes it", scrolled === 100 - AGENT_JUMP_TOP && landed.join() === "uy1:landed", [scrolled, landed]);
  agentAct("jump", { by: "1" });
  check("the step down goes to your next message, past a copy of one inside a turn's card", scrolled === 400 - AGENT_JUMP_TOP, scrolled);
  scrolled = 650;
  agentAct("jump", { by: "-1" });
  check("the step up goes to your message above what is in sight", scrolled === 400 - AGENT_JUMP_TOP, scrolled);
  scrolled = 900 - AGENT_JUMP_TOP;
  agentAct("jump", { by: "1" });
  check("past your last message the step down goes to the end", scrolled === 5000, scrolled);
  scrolled = 0;
  agentAct("jump", { by: "-1" });
  check("above your first message the step up stays put", scrolled === 0, scrolled);
  const lit = () => [v.here, v.over].join();
  const seen = y => { scrolled = y; tx.listeners.scroll.forEach(fn => fn()); return v.here; };
  check("the message the history is at is the one you jumped to or scrolled past, the first above it and the last at the end",
    [0, 400 - AGENT_JUMP_TOP, 650, 5000].map(seen).join() === "uy1,um,um,uy3", v.here);
  const bar = () => ["moving", "near"].filter(c => tx.classList.contains(c)).join();
  const ended = () => el("agv-jump").classList.contains("end");
  check("the step down is dimmed at the end, where nothing is below", ended() && (seen(650), !ended()), ended());
  tx.classList.remove("moving");
  seen(5000);
  check("following new text to the end leaves the scrollbar hidden", bar() === "", bar());
  let hide = () => {};
  const realSetTimeout = setTimeout;
  setTimeout = (fn, ms) => { if (ms === AGENT_BAR_MS) hide = fn; return 0; };
  seen(650);
  setTimeout = realSetTimeout;
  check("scrolling the history shows its scrollbar", bar() === "moving", bar());
  hide();
  check("the scrollbar hides again a moment after scrolling", bar() === "", bar());
  tx.getBoundingClientRect = () => ({ top: 0, right: 800 });
  const point = x => { tx.listeners.pointermove.forEach(fn => fn({ clientX: x })); return bar(); };
  check("pointing near the scrollbar shows it, and pointing at the text does not", [400, 795, 400].map(point).join("|") === "|near|", bar());
  point(795);
  tx.listeners.pointerleave.forEach(fn => fn());
  check("leaving the history hides the scrollbar again", bar() === "", bar());
  seen(5000);
  agentRender();
  check("a redraw keeps it lit, on its mark and in the list",
    count(jump(), 'class="here" data-agact="jump" data-msg="uy3"') === 1 && count(jump(), 'class="it here" data-agact="jump" data-msg="uy3"') === 1, jump());

  const rail = el("agv-jump"), box = el("agv-jrows"), marks = el("agv-jmarks");
  const over = (msg, inMarks, from, type = "mouseover") => {
    marks.contains = () => inMarks;
    rail.contains = node => node === "inside";
    rail.listeners[type].forEach(fn => fn({ target: { closest: () => (msg ? { dataset: { msg } } : null) }, relatedTarget: from }));
  };
  box.children = ["uy1", "um", "uy2", "uy3"].map((msg, i) => ({ dataset: { msg }, offsetTop: i * 100, offsetHeight: 100 }));
  Object.assign(box, { clientHeight: 200, scrollTop: 0 });
  over(null, false, null);
  check("the list opens at the message the history is at", box.scrollTop === 250, box.scrollTop);
  over("uy1", true, "inside");
  check("pointing at a mark lights its message and brings its row into sight", lit() === "uy3,uy1" && box.scrollTop === -50, [lit(), box.scrollTop]);
  box.scrollTop = 100;
  over("uy3", false, "inside");
  check("pointing at a row lights its mark and leaves the list where it is", lit() === "uy3,uy3" && box.scrollTop === 100, [lit(), box.scrollTop]);
  box.scrollTop = 0;
  over("uy1", false, null, "focusin");
  check("pressing a row focuses it from outside the rail and leaves the list where it is", lit() === "uy3,uy1" && box.scrollTop === 0, [lit(), box.scrollTop]);
  rail.listeners.mouseleave.forEach(fn => fn());
  check("leaving the rail lights only the message the history is at", v.here === "uy3" && v.over === null, lit());
  delete marks.contains;
  delete rail.contains;
  // A row of the history `y` down, whose top the view's edge cuts off at the history's end or not.
  const opens = (y, state, ...after) => {
    const rows = [fake("uy1", 50), fake("rep", y), ...after];
    tx.querySelectorAll = sel => rows.filter(r => sel.split(", ").some(r.matches));
    Object.defineProperty(tx, "scrollTop", { configurable: true, get: () => scrolled, set: top => { scrolled = Math.min(top, 4400); } });
    AGENT_VIEW.m.state = state;
    agentShowLatest();
    return scrolled;
  };
  const stood = AGENT_VIEW.m.state, lead = AGENT_JUMP_TOP + AGENT_REPORT_LEAD;
  check("a session opens at the first line of a last report too long to show whole, past a copy inside a turn's card",
    opens(3000, "idle") === 3000 - lead && opens(3000, "idle", fake("inner", 4990)) === 3000 - lead, scrolled);
  check("it opens at its end when the report fits, or while a turn runs", opens(4600, "idle") === 4400 && opens(3000, "working") === 4400, scrolled);
  check("it opens at its end when your last message came after the report", opens(3000, "idle", fake("uy3", 3500)) === 4400, scrolled);
  for (const [what, top, ...events] of [
    ["at its end when a newer turn failed", 4400, ...woke("e2", 80900, "API down", { status: "failed", error: "API down" })],
    ["at its end when a newer turn was interrupted", 4400, ...woke("e4", 81100, "Checking.", { status: "interrupted" })],
    ["at its end when an error came after the report", 4400, E("notice", { level: "error", text: "lost the connection" })],
    ["at the report when only quiet checks follow", 3000 - lead, ...woke("e7", 81400, "No change.")],
    ["at its end when starting the agent again failed", 4400, E("state", { state: "exited" }), E("notice", { level: "error", text: "could not start" })]]) {
    // Each case starts with a new report, so what went wrong in the one before is older than it.
    const turn = `rep${SEQ}`;
    agentEvents([...woke(turn, 80800, big), ...events].map(ev => Object.assign(ev, { seq: ++SEQ })));
    check(`it opens ${what}`, opens(3000, "idle") === top, scrolled);
  }
  AGENT_VIEW.m.state = stood;
  tx.querySelectorAll = find;
  tx.getBoundingClientRect = rect;
  delete tx.scrollTop;
  delete tx.scrollHeight;
  Object.assign(tx, { scrollTop: was, scrollHeight: height });
}

SEQ = 0;
const SHOT = "/srv/state/rocket/drops/1797500002-a1b2c3d4/pasted-2026-12-19-130502.png";
v = mount("claude", [...asked("f1", 81000, `${SHOT}\nlook at this`), ...asked("f2", 81100, `/check the log in /var/log/app/run.log ${SHOT}`)]);
{
  const listed = [...jump().matchAll(/<span class="tx">([^]*?)<\/span><span class="tm">/g)].map(found => found[1]);
  const chip = `<span class="filechip" data-file="${SHOT}">`;
  check("a file in a message is the same chip in the list as in the history, with the words after it",
    listed[0].startsWith(chip) && text(listed[0]).endsWith("look at this") && text(listed[0]).includes("Screen shot 13:05") && onRail().includes(`data-file="${SHOT}"`), listed);
  check("a skill is a token in the list, and a path that is no attached file is cut to its name",
    listed[1].startsWith('<span class="skill">/check</span> the log in run.log ') && listed[1].includes(chip), listed);
}

SEQ = 0;
v = mount("claude", [...asked("f3", 81200, "see #431 and [docs](https://example.com/a)"), ...asked("f4", 81300, "thanks")]);
check("a mention and a link are plain words in the list, since its row is a button",
  jump().includes('<span class="tx">see #431 and docs</span>') && !jump().includes("<a"), jump());

// A running turn nobody sent, with a message of yours in it, keeps its work in sight.
SEQ = 0;
v = mount("claude", [
  ...asked("u", 82000, "Watch it"),
  E("state", { state: "working" }),
  E("turn.start", { turn: "o", at: 82100 }), ...step("o", "so", "check", 82101),
  E("message", { turn: "o", item: "uo", role: "user", text: "and the docs", at: 82170 }),
  E("message.delta", { turn: "o", item: "mo", text: "Looking", at: 82171 })]);
check("a running turn you wrote into has its card open under your message, and no answer row yet",
  /data-msg="uo"[^]*class="agturn cur open"[^]*Claude started this turn on its own\.[^]*class="am live"/.test(open())
  && !onRail().includes('class="agrow rep"') && !open().includes("agwhole"), open());
agentEvents([E("approval.request", { request: "ro", turn: "o", kind: "question", title: "Which?", questions: [{ header: "Base", question: "Which base?", options: [{ label: "main" }] }], at: 82180 }),
  E("state", { state: "waiting_input" })]);
check("a question asked in it is in sight", open().includes("data-agask="), open());
agentAct("fold", { key: "o", open: "1" });
check("the reader can fold the turn that asks", !open().includes("data-agask="), open());
agentAct("showask");
check("and the bar's Show it opens it again", open().includes("data-agask="), open());
agentEvents([E("approval.resolved", { request: "ro", decision: "accept" }), said("o", "mo", "Docs are **done**.", 82200),
  E("turn.end", { turn: "o", status: "completed", at: 82201 }), E("state", { state: "idle" })]);
check("once it ends it folds to your message and the answer", text(open()).endsWith(`You ${fmtClock(82170)} sent while it worked and the docs Claude ${fmtClock(82171)} Docs are done . › The whole turn · 1 tool · 1m 41s`)
  && !open().includes('class="agturn'), text(open()));

// Codex names its final answer, which stays the answer when it comments on more work after it.
SEQ = 0;
v = mount("codex", [E("turn.start", { turn: "x", at: 82500 }), E("message", { turn: "x", item: "ux", role: "user", text: "Go", at: 82500 }),
  said("x", "fx", "All done.", 82510, { phase: "final_answer" }), ...step("x", "sx", "make", 82520),
  said("x", "cx", "Cleaning up.\nStill going.", 82590, { phase: "commentary" }), E("turn.end", { turn: "x", status: "interrupted", at: 82600 })]);
check("Codex's final answer is the answer though it said more after it, and the turn says it was interrupted",
  text(open()) === `You ${fmtClock(82500)} Go Codex ${fmtClock(82510)} All done. › The whole turn · 1 tool · 1m 40s Interrupted.`, text(open()));

// A failed turn's last words are its error, said once.
SEQ = 0;
v = mount("claude", [E("turn.start", { turn: "f", at: 83000 }), E("message", { turn: "f", item: "uf", role: "user", text: "Go", at: 83000 }), ...step("f", "sf", "make", 83001),
  said("f", "rf", "API down", 83070), E("turn.end", { turn: "f", status: "failed", error: "API down", at: 83071 })]);
check("a failed turn gives its error once, in the colour of a failure",
  text(open()) === `You ${fmtClock(83000)} Go › The whole turn · 1 tool · 1m 11s Failed: API down` && open().includes('<span class="bad">Failed: API down</span>'), text(open()));
check("one message of yours is nothing to jump between", el("agv-jump").hidden && !jump(), jump());

// A session nobody typed into shows its last report too.
SEQ = 0;
v = mount("claude", [
  E("turn.start", { turn: "p1", at: 84000 }),
  E("message", { turn: "p1", item: "up1", role: "user", text: '<cross-session-message from="x" from-name="lead">status?</cross-session-message>', at: 84000 }),
  said("p1", "rp1", "All good.", 84001), E("turn.end", { turn: "p1", status: "completed", at: 84002 }),
  ...woke("p2", 84100, "One."), ...woke("p3", 84200, "Two.")]);
check("a session without a message of yours shows its last report whole, under the fold",
  text(open()) === `› 2 earlier reports · 1 message from another session ${spanned(84000, 84103)} Claude ${fmtClock(84202)} Two. › The whole turn · 1 tool · 3.0s · $0.10`
  && !past() && !open().includes(LINE) && el("agv-jump").hidden, open());

// --- a turn read back from history ----------------------------------------------
SEQ = 0;
const history = [
  E("message", { turn: "h", item: "uh", role: "user", text: "Earlier", at: 400, backfill: true }),
  E("tool.end", { turn: "h", item: "h1", kind: "command", title: "make", cwd: "/w", status: "completed", exit_code: 0, at: 460, backfill: true }),
  E("turn.end", { turn: "h", status: "completed", at: 490, backfill: true }),
];
mount("claude", history);
check("a turn read back from history keeps the time it took", text(open()).includes("1 tool · 1m 30s"), text(open()));
whole("h");
check("work read back from history gives one time and no duration",
  text(open()).includes(`${fmtClock(460)} › Worked Ran a command`) && !text(open()).includes("Ran a command to ") && !/NaN|undefined/.test(open()), text(open()));
const read = agentFold(history);
check("a call read back from history gives no duration", agentToolMeta(read.turns[0].items[0], read) === "", agentToolMeta(read.turns[0].items[0], read));

// --- entries from another day ----------------------------------------------------
{
  const was = STATE.now;
  const local = (day, h, min) => new Date(2026, 11, day, h, min).getTime() / 1000;
  const turn = (id, at, end) => [
    E("turn.start", { turn: id, at }),
    E("message", { turn: id, item: `${id}u`, role: "user", text: `Ask ${id}`, at }),
    E("tool.start", { turn: id, item: `${id}c`, kind: "command", title: "make", cwd: "/w", at }),
    E("tool.end", { turn: id, item: `${id}c`, kind: "command", title: "make", cwd: "/w", status: "completed", exit_code: 0, at: end }),
    E("message", { turn: id, item: `${id}m`, role: "assistant", text: `Done ${id}.`, at: end }),
    E("turn.end", { turn: id, status: "completed", at: end }),
  ];
  STATE.now = local(14, 20, 0);
  SEQ = 0;
  mount("claude", [...turn("d1", local(12, 23, 50), local(13, 0, 20)), ...turn("d2", local(14, 19, 15), local(14, 19, 20))]);
  agentAct("fold", { key: "d1", open: "0" });
  check("a turn from another day shows its date under its time", text(past()).includes("You 23:50 Dec 12 Ask d1") && text(past()).includes("Turn 1 23:50 Dec 12"), text(past()));
  check("a message from another day shows its own date", text(past()).includes("Claude 00:20 Dec 13 Done d1."), text(past()));
  check("work that ran past midnight names the day it ended", text(past()).includes("to Dec 13 00:20"), text(past()));
  check("today's entries show no date", text(open()) === "You 19:15 Ask d2 Claude 19:20 Done d2. › The whole turn · 1 tool · 5m 00s" && !open().includes("mono day"), text(open()));
  check("a time names its full date on hover", past().includes('title="Sat, Dec 12, 2026, 23:50"'), past());
  STATE.now = local(15, 0, 1);
  tickAges();
  check("an idle view dates its entries once midnight passes", text(open()).includes("You 19:15 Dec 14 Ask d2 Claude 19:20 Dec 14 Done d2."), text(open()));
  STATE.now = was;
}

// --- a subagent ------------------------------------------------------------------
SEQ = 0;
v = mount("claude", [
  E("turn.start", { turn: "s" }),
  E("message", { turn: "s", item: "us", role: "user", text: "Review it" }),
  E("tool.start", { turn: "s", item: "ag", kind: "agent", title: "Review the change" }),
  E("tool.start", { turn: "s", item: "k1", parent: "ag", kind: "tool", title: "Read docs/sync.md" }),
  E("tool.end", { turn: "s", item: "k1", parent: "ag", kind: "tool", title: "Read docs/sync.md", status: "completed" }),
  E("tool.start", { turn: "s", item: "k2", parent: "ag", kind: "command", title: "cd /w && gh pr view", cwd: "/w" }),
]);
const turnS = agentCurrent(v.m);
check("a subagent's steps stay out of the turn's own items", turnS.items.length === 1 && turnS.items[0].sub.length === 2,
  turnS.items.map(i => i.id));
check("a running subagent is one line with the step it is on", !/k-agent open/.test(open())
  && text(open()).includes(`Review the change Ran gh pr view 2 steps · ${fmtShort(now() - turnS.items[0].at)} ›`) && !text(open()).includes("docs/sync.md"), text(open()));
agentAct("fold", { key: "ag", open: "0" });
check("opened while it runs, it lists its steps", text(open()).includes("Read docs/sync.md 1.0s › Ran cd /w &amp;&amp; gh pr view running"), text(open()));
agentAct("fold", { key: "ag", open: "1" });
check("a subagent's steps count toward the turn", agentToolCount(turnS) === 3, agentToolCount(turnS));
agentEvents([
  E("tool.end", { turn: "s", item: "k2", parent: "ag", kind: "command", title: "cd /w && gh pr view", cwd: "/w", status: "completed", exit_code: 0 }),
  E("tool.end", { turn: "s", item: "ag", kind: "agent", title: "Review the change", status: "completed",
    output: "## Verdict\nSound, but `docs` disagree.\n\n- see /Users/dev/V8p.mp4\n- <img src=x>" }),
]);
check("a finished subagent is one line with its step count", !/k-agent open/.test(open()) && text(open()).includes("Review the change 2 steps · 5.0s ›"), text(open()));
agentAct("fold", { key: "ag", open: "0" });
check("opened, it gives its answer as markdown, its paths linked and its markup escaped", open().includes("<h2>Verdict</h2>\n<p>Sound, but <code>docs</code> disagree.</p>")
  && open().includes('<li>see <a class="pathlink"') && open().includes("<li>&lt;img src=x&gt;</li>"), open());
check("its steps fold into one line above the answer",
  text(open()).includes("Ran a command, read a file › Verdict") && !text(open()).includes("docs/sync.md"), text(open()));
agentAct("fold", { key: "ag:steps", open: "0" });
check("and open on a click", text(open()).includes("Read docs/sync.md 1.0s"), text(open()));
agentAct("fold", { key: "ag", open: "1" });
agentEvents([
  E("tool.start", { turn: "s", item: "ag2", kind: "agent", title: "Push the change" }),
  E("tool.start", { turn: "s", item: "k3", parent: "ag2", kind: "command", title: "git push", cwd: "/w" }),
  E("approval.request", { request: "rs", turn: "s", item: "k3", kind: "command", title: "git push", cwd: "/w", choices: ["accept", "decline"] }),
]);
check("subagents in a live run stay one line each, and one waiting on you says so",
  text(open()).includes("Ran 2 subagents › Review the change 2 steps · 5.0s › Push the change Ran git push needs approval 1 step"), text(open()));
agentEvents([E("tool.end", { turn: "s", item: "ag2", kind: "agent", title: "Push the change", status: "completed" })]);
check("it still says so and reads as working once its call has ended",
  text(open()).includes("Push the change Ran git push needs approval 1 step")
  && /class="ckspin"[^>]*><\/svg><span class="t">Push the change/.test(open()), open());
agentEvents([E("approval.resolved", { request: "rs", decision: "accept" })]);
check("a settled approval for a subagent's step shows as that step alone",
  text(open()).includes("Ran git push 1 step") && !text(open()).includes("Asked git push"), text(open()));
agentEvents([E("tool.start", { turn: "s", item: "k4", kind: "command", title: "make lint", cwd: "/w" })]);
check("a subagent whose call ended before its steps still reads as working, beside the run's own step",
  text(open()).includes("Push the change Ran git push 1 step") && text(open()).includes("Ran make lint"), text(open()));
agentEvents([
  E("tool.end", { turn: "s", item: "k3", parent: "ag2", kind: "command", title: "git push", cwd: "/w", status: "completed" }),
  E("tool.start", { turn: "s", item: "ag3", kind: "agent", title: "Wait for it" }),
  E("approval.request", { request: "ra", turn: "s", item: "ag3", kind: "tool", title: "Wait for it", choices: ["accept", "decline"] }),
]);
check("a subagent whose own call waits on you is neither working nor done",
  /stroke-dasharray[^>]*><\/svg><span class="t">Wait for it<\/span><span class="m">0 steps · needs approval/.test(open()), open());
agentEvents([
  E("approval.resolved", { request: "ra", decision: "accept" }),
  E("tool.end", { turn: "s", item: "ag3", kind: "agent", title: "Wait for it", status: "failed", output: "Lost it." }),
]);
agentAct("fold", { key: "s:ag", open: "0" });
check("a failed subagent starts open in an opened run, without a line for steps it never took",
  /k-agent open[^]*<div class="agsub"><div class="am"><p>Lost it\.<\/p>/.test(open()), open());
agentEvents([
  E("tool.start", { turn: "s", item: "ag4", kind: "agent", title: "Check the docs" }),
  E("tool.start", { turn: "s", item: "k5", parent: "ag4", kind: "command", title: "make docs", cwd: "/w" }),
  E("tool.end", { turn: "s", item: "ag4", kind: "agent", title: "Check the docs", status: "failed" }),
]);
check("a failed subagent reads as failed although a step of it never ended",
  /aria-label="failing"[^>]*>(?:(?!<\/svg>)[^])*<\/svg><span class="t">Check the docs<\/span><span class="m bad">1 step · 2\.0s/.test(open()), open());
const inBackground = steps => new RegExp(`aria-label="background"[^>]*><circle[^>]*></svg><span class="t">Look around</span><span class="m">${steps}</span>`).test(open());
agentEvents([
  E("tool.start", { turn: "s", item: "ag5", kind: "agent", title: "Look around" }),
  E("tool.end", { turn: "s", item: "ag5", kind: "agent", title: "Look around", status: "completed", background: true }),
]);
check("a subagent working on after its call ended reads as neither passed nor timed", inBackground("0 steps"), open());
agentEvents([E("tool.start", { turn: "s", item: "k6", parent: "ag5", kind: "command", title: "ls docs", cwd: "/w" })]);
check("it reads as working during a step", text(open()).includes("Look around Ran ls docs 1 step · "), text(open()));
agentEvents([E("tool.end", { turn: "s", item: "k6", parent: "ag5", kind: "command", title: "ls docs", cwd: "/w", status: "completed" })]);
check("and not as passed between two", inBackground("1 step"), open());
agentEvents([
  E("tool.start", { turn: "s", item: "k7", parent: "ag5", kind: "command", title: "make docs", cwd: "/w" }),
  E("state", { state: "exited" }),
]);
check("a step the session exited on ends with it, without a spinner or a clock", inBackground("2 steps"), open());
const tagged = label => new RegExp(`aria-label="${label}"[^>]*>(?:(?!</svg>)[^])*</svg><span class="t">Keep going</span>`).test(open());
agentEvents([
  E("state", { state: "working" }),
  E("tool.start", { turn: "s", item: "ag6", kind: "agent", title: "Keep going" }),
  E("tool.start", { turn: "s", item: "k8", parent: "ag6", kind: "command", title: "make slow", cwd: "/w" }),
  E("state", { state: "exited" }),
]);
check("a subagent whose session exited reads as failed", tagged("failing"), open());
agentEvents([E("tool.start", { turn: "s", item: "k9", parent: "ag6", kind: "command", title: "make next", cwd: "/w" })]);
check("and as working again once it takes another step",
  /class="ckspin"[^>]*><\/svg><span class="t">Keep going/.test(open()) && text(open()).includes("Ran make next"), open());
agentEvents([
  E("tool.end", { turn: "s", item: "k9", parent: "ag6", kind: "command", title: "make next", cwd: "/w", status: "completed" }),
  E("tool.end", { turn: "s", item: "ag6", kind: "agent", title: "Keep going", status: "completed" }),
  E("tool.end", { turn: "s", item: "k8", parent: "ag6", kind: "command", title: "make slow", cwd: "/w", status: "failed", backfill: true }),
]);
check("and as passed once its call ends", tagged("passed"), open());

// --- the request bar and the questions -------------------------------------------
const question = { id: "q1", header: "Timeout", question: "30s or 20s?", other: true, secret: false,
  options: [{ label: "30s", description: "keep" }, { label: "20s", description: "change" }, { label: "Setting", description: "both" }] };
const asking = agent => {
  SEQ = 0;
  return [
    E("state", { state: "working" }),
    E("turn.start", { turn: "r" }),
    E("message", { turn: "r", item: "ur", role: "user", text: "Fix and push" }),
    E("message", { turn: "r", item: "mr", role: "assistant", text: "Tests pass.\n\nPushing now." }),
    E("tool.start", { turn: "r", item: "p", kind: "command", title: "git push origin x", cwd: "/w" }),
    E("approval.request", Object.assign({ request: "r1", turn: "r", item: "p", kind: "command", title: "git push origin x", cwd: "/w",
      choices: agent === "codex" ? ["accept", "accept_session", "decline", "cancel"] : ["accept", "accept_session", "decline"] },
      agent === "codex" ? { reason: "So CI reruns." } : {})),
    E("approval.request", { request: "r3", turn: "r", item: "e", kind: "file_change", title: "a.rs", choices: ["accept", "decline"] }),
    E("approval.request", { request: "r2", turn: "r", item: "q", kind: "question", title: "Timeout", choices: ["accept", "decline"], questions: [question] }),
    E("state", { state: "waiting_approval" }),
  ];
};
v = mount("claude", asking("claude"));
const b = text(bar());
check("the bar says the agent is stopped and points to the question",
  b.startsWith("Claude is stopped until you answer 2 requests and one question in the conversation below, from turn 1")
  && bar().includes('data-agact="showask"'), b);
check("the bar leaves the requests and the question to the conversation", !b.includes("git push") && !b.includes("30s or 20s?"), b);
const apcard = () => text(open().slice(open().indexOf('<div class="agask apcard"')));
check("the approvals wait as one card with a tab each, where the last was asked",
  (open().match(/class="agask apcard"/g) || []).length === 1 && apcard().startsWith("1 Run git push 2 Edit files"), apcard());
check("the open request leads with what it asks, then the command, where it runs and each answer with its key and what it does",
  apcard().includes("Run this command? git push origin x in /w y Allow Just this once. It asks again next time. "
    + "a Allow git push this session Until this session ends, nothing like it asks again. n Deny Claude is told no and carries on with the turn."), apcard());
check("a request without a reason gives none", !apcard().includes("Why it asks"), apcard());
check("the first request's tab starts open", /class="tab cur" data-agact="apptab" data-req="r1"/.test(open()), open());
check("the question waits as a card on the rail where it was asked",
  open().includes('class="agrow ask"') && text(open()).includes("Asks you Timeout Your pick is sent at once 30s or 20s? 1 30s keep 2 20s change 3 Setting both o"), text(open()));
const qcard = open().slice(open().indexOf('data-agask="r2"'));
check("a lone question taking one answer has no tabs and no Send", !qcard.includes('class="tabs"') && !qcard.includes('data-agact="asksend"') && !text(qcard).includes("Don't answer"), qcard);
check("the turn points nowhere else for an approval", !text(open()).includes("at the top") && text(open()).includes("needs approval"), text(open()));
check("the composer hides while the agent asks, and says how to go on", el("agv-cp").hidden
  && text(el("agv-note").innerHTML).includes("Answer Claude above to write to it again. Or stop the turn with esc"), el("agv-note").innerHTML);
check("the status line steps out of the hidden composer", el("agv-state").parentNode === el("agv-dock"), "");
check("the skill key cannot reach the hidden composer", !key("/"), "");

check("y allows", key("y") && sent.pop().decision === "accept");
check("a allows for the session", key("a") && JSON.stringify(sent.pop()) === '{"command":"approve","request":"r1","decision":"accept_session"}');
check("n denies", key("n") && sent.pop().decision === "decline");
check("x is not Claude's to take", !key("x") && !sent.length, sent);
check("2 picks the question's second option and sends it",
  key("2") && JSON.stringify(sent.pop()) === '{"command":"approve","request":"r2","decision":"accept","answers":{"q1":"20s"}}');
check("4 is past the options and does nothing", !key("4") && !sent.length, sent);
check("Tab opens the next request's tab", key("Tab") && v.tab === "r3" && /class="tab cur" data-agact="apptab" data-req="r3"/.test(open()), v.tab);
check("an answer the open request cannot take goes to the first that can", key("a") && sent.pop().request === "r1");
check("the arrows switch requests too", key("ArrowRight") && v.tab === "r3" && key("ArrowLeft") && v.tab === "r1", v.tab);
check("Shift-Tab moves back", key("Tab", { shiftKey: true }) && v.tab === "r3", v.tab);
check("y goes to the request whose tab is open", key("y") && sent.pop().request === "r3");
check("an answer lets the first request still waiting open", v.tab === null, v.tab);
let focused = null;
v.host.querySelector = sel => (sel === '[data-agown="r2"]' ? { focus() { focused = sel; } } : null);
check("o puts the cursor in the question's own answer", key("o") && focused === '[data-agown="r2"]', focused);
const ownField = (req, q, value) => ({ dataset: { agown: req, q: String(q) }, value, blur() {} });
const typeOwn = (req, q, value) => agentOwnInput({ target: ownField(req, q, value) });
const enterOwn = (req, q) => agentFieldKey({ key: "Enter", target: ownField(req, q, ""), preventDefault() {} });
typeOwn("r2", 0, "  25s  ");
check("typing an own answer picks it", text(open()).includes("Setting both") && /agopt own on/.test(open()), open());
enterOwn("r2", 0);
check("Enter sends a lone question's own answer trimmed",
  JSON.stringify(sent.pop()) === '{"command":"approve","request":"r2","decision":"accept","answers":{"q1":"25s"}}');
typeOwn("r2", 0, "   ");
enterOwn("r2", 0);
check("an empty own answer sends nothing", !sent.length, sent);
let left = false;
const field = id => ({ id, tagName: "TEXTAREA", closest: sel => (sel === ".agview" ? {} : null), blur() { left = true; } });
check("Esc in the composer goes on to stop a running turn and keeps the caret", !agentLeaveField(field("agv-in")) && !left);
check("Esc in a question's own answer leaves it and keeps the turn running", agentLeaveField(field("")) && left && !sent.length, sent);
check("Esc in a field outside the view is not the view's", !agentLeaveField({ tagName: "INPUT", closest: () => null, blur() {} }));
check("Esc outside a field is not taken", !agentLeaveField({ tagName: "BUTTON", closest: () => ({}), blur() {} }));
check("Esc stops the turn", (closeInnermostView(true), JSON.stringify(sent.pop()) === '{"command":"interrupt"}'));
el("palette").hidden = false;
closeInnermostView(true);
check("Esc closes a palette over a busy turn and leaves the turn running", el("palette").hidden && !sent.length, sent);
ACCOUNT_OPEN = true;
closeInnermostView(true);
check("Esc closes the accounts list over a busy turn and leaves the turn running", !ACCOUNT_OPEN && !sent.length, sent);
check("keys typed into a field are left alone", !key("y", { target: { tagName: "TEXTAREA" } }) && !sent.length, sent);
check("keys are left alone while a picker has focus", !key("n", { target: { tagName: "SELECT" } }) && !sent.length, sent);
check("keys with a modifier are left alone", !key("y", { metaKey: true }) && !sent.length, sent);
el("settings").hidden = false;
check("keys are left alone while another view is in front", !key("y") && !sent.length, sent);
el("settings").hidden = true;
agentAct("approve", { req: "r1", dec: "accept" });
check("a click on an answer sends it", sent.pop().decision === "accept");
agentAct("pick", { req: "r2", q: "0", opt: "0" });
check("a click on an option answers with its label", sent.pop().answers.q1 === "30s");

// As in a browser, the composer takes its height from the transcript and the scroll clamps.
let txTop = 0;
Object.defineProperties(tx, {
  clientHeight: { get: () => el("agv-cp").hidden ? 600 : 500, configurable: true },
  scrollTop: { get: () => txTop, set: t => { txTop = Math.max(0, Math.min(t, tx.scrollHeight - tx.clientHeight)); }, configurable: true },
});
tx.scrollTop = tx.scrollHeight;
check("the transcript waits at its bottom while the question is open", el("agv-cp").hidden && tx.scrollTop === 400, tx.scrollTop);
agentEvents([
  E("approval.resolved", { request: "r1", decision: "accept_session" }),
  E("approval.resolved", { request: "r3", decision: "accept" }),
  E("tool.end", { turn: "r", item: "p", kind: "command", title: "git push origin x", cwd: "/w", status: "completed", exit_code: 0 }),
  E("approval.resolved", { request: "r2", decision: null }),
  E("state", { state: "working" }),
]);
check("the bar empties once every request is resolved", el("agv-bar").hidden && bar() === "", bar());
check("the composer is back once nothing is asked", !el("agv-cp").hidden, "");
check("the status line is back in the composer with it", el("agv-state").parentNode === el("agv-cpbar"), "");
check("the transcript stays at its bottom as the composer comes back", tx.scrollTop === 500, tx.scrollTop);
check("keys answer nothing with nothing pending", !key("y") && !sent.length, sent);
check("an approved command shows as its tool row", text(open()).includes("Ran git push origin x") && !text(open()).includes("needs approval"), text(open()));
check("a question answered elsewhere says so", text(open()).includes("Answered Timeout: answered elsewhere, or no longer asked"), text(open()));
// The request bar sits above the transcript, so it moves the transcript's top edge.
const flatRect = tx.getBoundingClientRect;
tx.getBoundingClientRect = () => ({ top: el("agv-bar").hidden ? 0 : 40 });
tx.scrollTop = 200;
agentEvents([E("approval.request", { request: "r7", kind: "command", turn: "r", item: "p7", title: "make test", choices: ["accept", "decline"] })]);
check("a request bar that appears leaves the text of a reader further up in place", !el("agv-bar").hidden && tx.scrollTop === 240, tx.scrollTop);
agentEvents([E("approval.resolved", { request: "r7", decision: "accept" })]);
check("and so does one that leaves", el("agv-bar").hidden && tx.scrollTop === 200, tx.scrollTop);
tx.getBoundingClientRect = flatRect;

SEQ = 0;
v = mount("claude", [E("state", { state: "working" }), E("turn.start", { turn: "k" }),
  E("tool.start", { turn: "k", item: "k1", kind: "command", title: "make deploy", cwd: "/w" }),
  E("approval.request", { request: "rk", turn: "k", item: "k1", kind: "command", title: "make deploy", choices: ["accept", "decline"] }),
  E("state", { state: "waiting_approval" })]);
check("a command waiting on approval does not spin", !open().includes("ckspin") && text(open()).includes("needs approval"), text(open()));
check("an approval alone hides the composer too", el("agv-cp").hidden, "");
check("a lone approval has no tabs and says its pick is sent at once",
  !open().includes('class="tabs"') && text(open()).includes("Run a command Your pick is sent at once Run this command?"), text(open()));
agentEvents([E("approval.resolved", { request: "rk", decision: "accept" }), E("state", { state: "working" })]);
check("an approved command that still runs spins and says so", open().includes("ckspin") && text(open()).includes("make deploy running")
  && text(el("agv-note").innerHTML).includes("make deploy"), [text(open()), text(el("agv-note").innerHTML)]);

// A command a step per line, an edit as its diff, and the requests asked together kept as tabs until the last is answered.
const steps = cmd => agentSteps(cmd).map(x => x.text + (x.join ? ` ${x.join}` : ""));
check("a command splits into steps at new lines, ; && and ||",
  JSON.stringify(steps("cd /w; rm -rf x\ngit add -A && git commit -m 'a && b; c' || echo \"no; way\"")) === JSON.stringify(
    ["cd /w", "rm -rf x", "git add -A &&", "git commit -m 'a && b; c' ||", 'echo "no; way"']), steps("cd /w; rm -rf x"));
check("a step keeps what sits in $( ) and escaped marks", JSON.stringify(steps('rm "$(cat a; echo b)" && echo \\; done'))
  === JSON.stringify(['rm "$(cat a; echo b)" &&', "echo \\; done"]), steps('rm "$(cat a; echo b)" && echo \\; done'));
SEQ = 0;
v = mount("codex", [E("state", { state: "working" }), E("turn.start", { turn: "b" }),
  E("tool.start", { turn: "b", item: "b1", kind: "command", title: "cd /w && make\nmake test", cwd: "/w" }),
  E("approval.request", { request: "rb1", turn: "b", item: "b1", kind: "command", title: "cd /w && make\nmake test", cwd: "/w",
    description: "Build and test", choices: ["accept", "decline"] }),
  E("tool.start", { turn: "b", item: "b2", kind: "file_change", title: "a.rs",
    changes: [{ path: "src/a.rs", change: "update", added: 1, removed: 1, diff: "@@ -1,2 +1,2 @@\n fn a() {\n-  1\n+  2\n" }] }),
  E("approval.request", { request: "rb2", turn: "b", item: "b2", kind: "file_change", title: "Apply file changes", grant_root: "/w/src",
    choices: ["accept", "decline"] }),
  E("state", { state: "waiting_approval" })]);
check("a command shows a step per line with its program in bold, and Claude's or Codex's words for it",
  open().includes('<code class="apstep"><b>cd</b> /w<span class="j"> &amp;&amp;</span></code><code class="apstep"><b>make</b></code>')
  && apcard().includes("Run this command? Build and test"), open());
check("a tab names what its request does", apcard().startsWith("1 Run make 2 Edit a.rs"), apcard());
agentAct("apptab", { req: "rb2" });
check("an edit shows the diff its call carries, without line numbers",
  apcard().includes("Edit a.rs ? src/a.rs +1 -1 fn a() { - 1 + 2") && !/class="pvn"/.test(open()), apcard());
check("an edit names the folder Codex asks to write to", open().includes('<div class="apwhere">in /w/src</div></div>'), open());
agentEvents([E("approval.resolved", { request: "rb1", decision: "accept" })]);
check("an answered request keeps its tab with a tick", /class="tab done"[^>]*data-req="rb1"><span class="mk">✓/.test(open()), open());
agentAct("apptab", { req: "rb1" });
check("its tab says how it was answered", apcard().includes("Run this command? Allowed. One still waiting."), apcard());
agentEvents([E("approval.resolved", { request: "rb2", decision: "decline" }), E("state", { state: "working" })]);
check("the card goes once the last is answered", !open().includes("apcard") && v.batch.length === 0, open());
SEQ = 0;
v = mount("claude", [E("state", { state: "working" }), E("turn.start", { turn: "t" }),
  E("approval.request", { request: "rt1", turn: "t", item: "t1", kind: "permissions", title: "Read /etc/hosts",
    permissions: { tool: "Read", input: { file_path: "/etc/hosts" } }, choices: ["accept", "decline"] }),
  E("approval.request", { request: "rt2", turn: "t", item: "t2", kind: "permissions", title: "https://example.com/",
    permissions: { tool: "WebFetch", input: { url: "https://example.com/" } }, choices: ["accept", "decline"] }),
  E("approval.request", { request: "rt3", turn: "t", item: "t3", kind: "permissions", title: "docs/search",
    permissions: { tool: "mcp__docs__search", input: {} }, choices: ["accept", "decline"] }),
  E("state", { state: "waiting_approval" })]);
check("a tool request's tab names the tool, not its subject", apcard().startsWith("1 Use Read 2 Use WebFetch 3 Use search"), apcard());

v = mount("codex", asking("codex"));
check("Codex's card offers its own words and x", ["y Run Just", "a Run, and allow git push this session", "n Decline Codex is told no",
  "x Decline and stop Codex is told no and stops here."].every(x => apcard().includes(x)), apcard());
check("Codex's reason is why it asks", apcard().includes("Why it asks. So CI reruns."), apcard());
check("x declines and stops for Codex", key("x") && sent.pop().decision === "cancel");

// A subagent works on after the turn that spawned it, and its request is filed under that turn.
SEQ = 0;
v = mount("codex", [E("state", { state: "working" }), E("turn.start", { turn: "o" }),
  E("message", { turn: "o", item: "uo", role: "user", text: "Spawn a helper" }), E("turn.end", { turn: "o", status: "completed" }),
  E("turn.start", { turn: "n" }), E("message", { turn: "n", item: "un", role: "user", text: "Next" }),
  E("approval.request", { request: "ro", turn: "o", item: "s1", kind: "command", title: "make", cwd: "/w", choices: ["accept", "decline"] }),
  E("state", { state: "waiting_approval" })]);
check("an approval asked in a finished turn unfolds that turn to its card", past().includes('data-agask="ro"'), past());

// A request holding two questions: a tab each, then Review sends both together.
SEQ = 0;
v = mount("codex", [
  E("turn.start", { turn: "w" }),
  E("approval.request", { request: "r9", turn: "w", item: "w1", kind: "question", choices: ["accept", "decline"],
    questions: [question, { id: "q2", header: "Name", question: "Its name?", options: [], other: true, secret: true }] }),
  E("state", { state: "waiting_input" }),
]);
check("two questions get a tab each and Review", text(open()).includes("1 Timeout 2 Name ↩ Review") && open().includes('class="tab cur"'), text(open()));
check("a tab names its question in full on hover, since a long name is cut", open().includes('title="Timeout"><span class="mk">1</span><span class="name">Timeout</span>'), open());
check("the first tab shows the first question", text(open()).includes("30s or 20s?") && !text(open()).includes("Its name?"), text(open()));
check("the bar counts both questions", text(bar()).includes("2 questions in the conversation below"), text(bar()));
key("1");
check("an answer sends nothing yet and opens the next question",
  !sent.length && text(open()).includes("✓ Timeout") && text(open()).includes("Its name?") && open().includes('type="password"'), text(open()));
agentAct("asktab", { req: "r9", tab: "2" });
check("Review says what is left, and Submit waits for it",
  text(open()).includes("Check your answers Timeout 30s Name Not answered yet") && /data-agact="asksend"[^>]*disabled/.test(open()), text(open()));
check("Enter sends nothing while a question is unanswered", key("Enter") && !sent.length, sent);
check("the left arrow opens the question before", key("ArrowLeft") && text(open()).includes("Its name?"), text(open()));
{
  // A file on its way holds the question's field in place, and what was asked for happens once it landed.
  const find = v.host.querySelector;
  let go = null;
  const busyField = Object.assign(ownField("r9", 1, ""), { holdFor(button, then) { go = then; return true; } });
  v.host.querySelector = sel => (sel === '[data-agown="r9"]' ? busyField : null);
  const waits = act => { go = null; act(); return !!go && !sent.length && text(open()).includes("Its name?"); };
  check("Enter, a tab and Send wait for a file on its way", waits(() => agentFieldKey({ key: "Enter", target: busyField, preventDefault() {} }))
    && waits(() => agentAct("asksend", { req: "r9" })) && waits(() => agentAct("asktab", { req: "r9", tab: "2" })), text(open()));
  busyField.holdFor = () => false;
  go();
  check("and the tab opens once it landed", text(open()).includes("Check your answers"), text(open()));
  agentAct("asktab", { req: "r9", tab: "1" });
  agentFieldKey({ key: "Enter", shiftKey: true, target: busyField, preventDefault() {} });
  check("Shift-Enter in an own answer starts a new line", text(open()).includes("Its name?"), text(open()));
  v.host.querySelector = find;
}
typeOwn("r9", 1, "rocket");
enterOwn("r9", 1);
check("Enter in an own answer opens the next tab instead of sending",
  !sent.length && text(open()).includes("Check your answers Timeout 30s Name (hidden)") && !text(open()).includes("rocket"), text(open()));
check("the right arrow stops at Review", key("ArrowRight") && text(open()).includes("Check your answers"), text(open()));
key("Enter");
check("Enter on Review sends them all", JSON.stringify(sent.pop()) === '{"command":"approve","request":"r9","decision":"accept","answers":{"q1":"30s","q2":"rocket"}}');
agentEvents([E("approval.resolved", { request: "r9", decision: "accept", answers: { q1: "30s" } })]);
check("a secret answer stays hidden once resolved",
  text(open()).includes("answered 2 questions Timeout: 30s Name: (hidden)") && !text(open()).includes("rocket"), text(open()));

// A question taking several answers, and what Claude recommends.
SEQ = 0;
v = mount("claude", [
  E("turn.start", { turn: "m" }),
  E("approval.request", { request: "r7", turn: "m", item: "m1", kind: "question", choices: ["accept", "decline"],
    questions: [{ id: "Which should I file?", header: "Issues", multiple: true, other: true, secret: false,
      question: "Three things came up. Which should I file?",
      options: [{ label: "Flake (Recommended)", description: "Windows" }, { label: "Docs", description: "Not recommended. Slow" },
        { label: "Test", description: "Recommended. Small" }, { label: "Lint", description: "Recommended: quick" },
        { label: "Types", description: "Recommended because strict" }, { label: "Spelling", description: "Recommended." }] }] }),
  E("state", { state: "waiting_input" }),
]);
check("the question stands apart from what it rests on",
  open().includes('<div class="ask">Which should I file? <span class="any">Pick any</span></div><div class="ctx"><p>Three things came up.</p></div>'), open());
check("a recommended option is marked, not labelled so", text(open()).includes("Flake Windows Recommended 1 Docs Not recommended. Slow 2 "
  + "Test Small Recommended 3 Lint Quick Recommended 4 Types Recommended because strict 5 Spelling Recommended 6") && !text(open()).includes("(Recommended)"), text(open()));
key("1"); key("3"); key("2"); key("2");
check("numbers toggle a question taking several answers, and send nothing", !sent.length && (open().match(/agopt on/g) || []).length === 2, open());
check("a lone question taking several answers ends on Send", open().includes('data-agact="asksend"') && !open().includes('class="tabs"'), open());
check("Enter on a focused turn line or path link sends nothing",
  !key("Enter", { target: { tagName: "DIV", closest: () => ({}) } }) && !sent.length, sent);
key("Enter");
check("Enter sends every pick, with the label as Claude gave it",
  JSON.stringify(sent.pop()) === '{"command":"approve","request":"r7","decision":"accept","answers":{"Which should I file?":["Flake (Recommended)","Test"]}}');
check("Don't answer declines", (agentAct("approve", { req: "r7", dec: "decline" }), sent.pop().decision === "decline"));

// A `#2` that means row 2 of the message or the question is no mention. `#9` is past both lists.
SEQ = 0;
v = mount("claude", [
  E("turn.start", { turn: "n" }),
  E("message", { turn: "n", item: "mn", role: "assistant", text: "1. Flake\n2. Docs\n\nI will fix #2, then #9." }),
  E("tool.start", { turn: "n", item: "n1", kind: "command", title: "make docs", cwd: "/w" }),
  E("approval.request", { request: "r10", turn: "n", item: "n1", kind: "command", title: "make docs", choices: ["accept", "decline"] }),
  E("approval.request", { request: "r11", turn: "n", item: "n2", kind: "question", choices: ["accept", "decline"],
    questions: [{ id: "q1", header: "Order", question: "It found:\n1. Flake\n2. Docs\n\nI can start with #2 or #9. Fix #2 before #9?", other: true, secret: false,
      options: [{ label: "#2 first", description: "then #9" }, { label: "#9 first", description: "then #2" }] }] }),
  E("state", { state: "waiting_approval" }),
]);
const mentioned = html => Array.from(html.matchAll(/data-ref="[^"#]*#(\d+)"/g), x => x[1]).join(" ");
const card = open().slice(open().indexOf('class="agask"'));
check("a question and its options leave bare numbers as text", !mentioned(card) && text(card).includes("Fix #2 before #9"), card);

// The question leads wherever it stands in its text, and the rest follows it.
for (const [what, question, ask, ctx] of [
  ["a question in the middle", "Icons change. How should it read? Two ways fit. The board is ours.", "How should it read?",
    "<p>Icons change. Two ways fit. The board is ours.</p>"],
  ["a question in bold", "Icons change. **How should it read?** Two ways fit. The board is ours.", "<strong>How should it read?</strong>",
    "<p>Icons change. Two ways fit. The board is ours.</p>"],
  ["a question with a full stop in its code", "Should the hook run `ruff check .` (the whole tree) or only the staged files?",
    "Should the hook run <code>ruff check .</code> (the whole tree) or only the staged files?", ""],
  ["a question with a count after its code", "Should the hook run `ruff check .` (12 files) or only the staged ones?",
    "Should the hook run <code>ruff check .</code> (12 files) or only the staged ones?", ""],
  ["a question with a capital after its code", "Should the hook run `ruff check .` (CI does too) or only the staged ones?",
    "Should the hook run <code>ruff check .</code> (CI does too) or only the staged ones?", ""],
  ["a question with an example in it", "Should the hook run a formatter, e.g. `ruff format`, or leave the files alone?",
    "Should the hook run a formatter, e.g. <code>ruff format</code>, or leave the files alone?", ""],
  ["a question weighing one thing vs. another", "Should the base be `dev` vs. `main`?", "Should the base be <code>dev</code> vs. <code>main</code>?", ""],
  ["a run of questions in bold", "Two to settle. (1) **Merge now?** (2) **Squash?**", "Two to settle.",
    "<ol><li><strong>Merge now?</strong></li><li><strong>Squash?</strong></li></ol>"],
  ["a text with no question mark", "Two ways fit. Pick one.", "Pick one.", "<p>Two ways fit.</p>"],
  ["a question alone", "Which?", "Which?", ""],
  ["two questions in a row", "Should I merge now? Or wait for CI?", "Should I merge now? Or wait for CI?", ""],
  ["two questions among other words", "CI is green. Should I rebase first? Or merge it as it is? Main moved twice today.",
    "Should I rebase first? Or merge it as it is?", "<p>CI is green. Main moved twice today.</p>"],
  ["a question before a mention", "Should I merge now? #209 is green. Main moved twice today.", "Should I merge now?",
    `<p>${mdInline("#209 is green. Main moved twice today.")}</p>`],
  ["a question before a count", "Should I merge now? 3 checks are red. The rest passed.", "Should I merge now?", "<p>3 checks are red. The rest passed.</p>"],
  ["a question before a link", "Should I merge now? [#209](https://github.com/o/r/pull/209) is green. Main moved.", "Should I merge now?",
    `<p>${mdInline("[#209](https://github.com/o/r/pull/209) is green. Main moved.")}</p>`],
  ["a question before a lowercase word", "Should I merge now? pullman#209 is green. Main moved.", "Should I merge now?",
    `<p>${mdInline("pullman#209 is green. Main moved.")}</p>`],
  ["a question before a bullet", "Should I fix it?\n\n- The flake is on Windows. It blocks CI.", "Should I fix it?",
    "<p>- The flake is on Windows. It blocks CI.</p>"],
  ["a question before code with a question mark in it", "Should I merge now? The line reads `a ? b : c` today.", "Should I merge now?",
    "<p>The line reads <code>a ? b : c</code> today.</p>"],
  ["a question before a quoted prompt", 'Should I reword the dialog? It says "Delete this file? This cannot be undone." today.', "Should I reword the dialog?",
    `<p>${mdInline('It says "Delete this file? This cannot be undone." today.')}</p>`],
  ["a question before code holding a prompt", "Should I drop the prompt? It prints `Delete? [y/N]` today.", "Should I drop the prompt?",
    "<p>It prints <code>Delete? [y/N]</code> today.</p>"],
  ["a question before a closing quoted prompt", 'Should I reword the dialog? Users find it vague. It asks "Delete this file?"', "Should I reword the dialog?",
    `<p>${mdInline('Users find it vague. It asks "Delete this file?"')}</p>`],
  ["a question before a closing prompt in code", "Should I drop the prompt? CI hangs on it. It prints `Continue?`", "Should I drop the prompt?",
    "<p>CI hangs on it. It prints <code>Continue?</code></p>"],
  ["a question whose only mark is quoted", 'Users are lost. Should the dialog say "Delete this file?"', mdInline('Should the dialog say "Delete this file?"'),
    "<p>Users are lost.</p>"],
  ["a question in brackets", "CI is green. (Merge now?) Main moved twice today.", "(Merge now?)", "<p>CI is green. Main moved twice today.</p>"],
  ["a question between inch marks", 'Is the 5" icon right? The 3" one is smaller.', mdInline('Is the 5" icon right?'),
    `<p>${mdInline('The 3" one is smaller.')}</p>`],
  ["a question after a run ending in one", "The picks: (1) One. (2) Two? Go?", "Go?", "<p>The picks:</p><ol><li>One.</li><li>Two?</li></ol>"],
  ["a numbered run", "The picks: (1) CI only. No local run. (2) `fmt` first. Go with these?", "Go with these?",
    "<p>The picks:</p><ol><li>CI only. No local run.</li><li><code>fmt</code> first.</li></ol>"],
  ["words after a numbered run", "The picks: (1) One. (2) Two. Go? It ships today.", "Go?",
    "<p>The picks:</p><ol><li>One.</li><li>Two.</li></ol><p>It ships today.</p>"],
  ["numbers inside a sentence", "See (1) and (2) for why. Go?", "Go?", "<p>See (1) and (2) for why.</p>"],
  ["a run of questions", "Two to settle. (1) Merge now or wait? (2) Squash or rebase?", "Two to settle.",
    "<ol><li>Merge now or wait?</li><li>Squash or rebase?</li></ol>"],
  ["a question over a run of questions", "It broke. Which of these should I do: (1) fix the flake? (2) file it? (3) skip it? All three are cheap.",
    "Which of these should I do:", "<p>It broke.</p><ol><li>fix the flake?</li><li>file it?</li><li>skip it?</li></ol><p>All three are cheap.</p>"],
  ["a question after a run of questions", "Three ways: (1) fix the flake? (2) file it? (3) skip it? Which do you want?", "Which do you want?",
    "<p>Three ways:</p><ol><li>fix the flake?</li><li>file it?</li><li>skip it?</li></ol>"],
  ["a question after a lettered list of questions", "Two ways: (a) fix it here? (b) file it? Which do you want?", "Which do you want?",
    "<p>Two ways: (a) fix it here? (b) file it?</p>"],
  ["a question after a list of questions marked 1.", "Two ways: 1. Fix it here? 2. File it? Which do you want?", "Which do you want?",
    "<p>Two ways: 1. Fix it here? 2. File it?</p>"],
  ["a question after a bulleted list of questions", "Two ways:\n- Fix it here?\n- File it?\nWhich do you want?", "Which do you want?",
    "<p>Two ways:\n- Fix it here? - File it?</p>"],
  ["a lettered list of questions alone", "Two ways: (a) fix it here? (b) file it?", "Two ways:", "<p>(a) fix it here? (b) file it?</p>"],
  ["a list of questions marked 1. alone", "Two ways: 1. Fix it here? 2. File it?", "Two ways:", "<p>1. Fix it here? 2. File it?</p>"],
  ["questions marked 1. on their own lines", "1. Merge now or wait?\n2. Squash or rebase?", "1. Merge now or wait? 2. Squash or rebase?", ""],
  ["two questions after a lettered list", "Two ways: (a) Fix it. (b) File it. Should I pick? Or wait for you?", "Should I pick? Or wait for you?",
    "<p>Two ways: (a) Fix it. (b) File it.</p>"],
  ["a run whose items ask two questions each", "Two to settle. (1) Merge now? Or wait? (2) Squash? Or rebase?", "Two to settle.",
    "<ol><li>Merge now? Or wait?</li><li>Squash? Or rebase?</li></ol>"],
  ["a run whose last item asks nothing", "Which: (1) Merge now? (2) Wait.", "Which:", "<ol><li>Merge now?</li><li>Wait.</li></ol>"],
  ["a run whose items hold several sentences", "Two decisions. (1) The flake on Windows. Fix it here or file it? (2) The changelog. Add a line or skip it?",
    "Two decisions.", "<ol><li>The flake on Windows. Fix it here or file it?</li><li>The changelog. Add a line or skip it?</li></ol>"],
  ...[["1.", "2."], ["1)", "2)"], ["(a)", "(b)"], ["-", "-"]].flatMap(([one, two]) => {
    const list = `${one} The flake on Windows. Fix it here or file it?\n${two} The changelog. Add a line or skip it?`;
    return [
      [`a list marked ${one} whose items hold several sentences`, `Two to settle.\n${list}`, "Two to settle.", `<p>${list.replace("\n", " ")}</p>`],
      [`a question below a list marked ${one} whose items ask too`, `Two to settle:\n${list}\nShould I do both?`, "Should I do both?",
        `<p>Two to settle:\n${list.replace("\n", " ")}</p>`],
    ];
  }),
  ["a run with words after its question", "Which: (1) Merge now? It is green. (2) Wait. It is red.", "Which:",
    "<ol><li>Merge now? It is green.</li><li>Wait. It is red.</li></ol>"],
  ["a run with no words before it", "(1) Merge now? (2) Squash?", "(1) Merge now? (2) Squash?", ""],
  ["a run that skips a number", "Left: (1) One. (3) Three. Go?", "Go?", "<p>Left: (1) One. (3) Three.</p>"],
]) {
  SEQ = 0;
  v = mount("claude", [
    E("turn.start", { turn: "l" }),
    E("approval.request", { request: "r6", turn: "l", item: "l1", kind: "question", choices: ["accept"],
      questions: [{ id: "q1", header: "Lead", question, options: ["yes"], other: false, secret: false }] }),
    E("state", { state: "waiting_input" }),
  ]);
  check(`${what} leads with what is asked`,
    open().includes(`<div class="ask">${ask}</div>${ctx && `<div class="ctx">${ctx}</div>`}<div class="opts">`), open());
}

// A log written before options carried descriptions holds plain strings.
SEQ = 0;
v = mount("codex", [
  E("turn.start", { turn: "s" }),
  E("approval.request", { request: "r8", turn: "s", item: "s1", kind: "question", choices: ["accept", "decline"],
    questions: [{ id: "q1", header: "Pick", question: "Which?", options: ["red", "blue"], other: false, secret: false }] }),
  E("state", { state: "waiting_input" }),
]);
check("plain string options show as their labels, with no own answer when none is taken",
  text(open()).includes("Which? 1 red 2 blue") && !open().includes("data-agown"), text(open()));
check("a plain string option answers with itself",
  key("2") && JSON.stringify(sent.pop()) === '{"command":"approve","request":"r8","decision":"accept","answers":{"q1":"blue"}}');
check("o does nothing where no own answer is taken", !key("o"), "");

// A hosted workflow asks after the parent has finished reporting, even on an idle session.
for (const agent of ["codex", "antigravity"]) {
  SEQ = 0;
  const report = [
    E("turn.start", { turn: "report" }),
    E("message", { turn: "report", item: "report-in", role: "user", text: "Pullman's Converge workflow returned. The board stamped the result.\nReport it." }),
    E("message", { turn: "report", item: "report-out", role: "assistant", text: "One decision remains." }),
    E("turn.end", { turn: "report", status: "completed" }),
    E("approval.request", { turn: "report", request: "flow-decision-1", kind: "question", choices: ["accept", "decline"],
      questions: [{ id: "q1", header: "Scope", question: "The examples are hypothetical.\n\nExtend the filter?",
        options: [{ label: "Keep it", description: "Recommended. Leave the rule alone." }], other: true, secret: false }] }),
    E("state", { state: "idle" }),
  ];
  v = mount(agent, report);
  check(agent + " shows the question after the report", text(all()).includes("Extend the filter?") && all().includes('class="rec"') && all().includes("data-agown"), text(all()));
  check(agent + " can dismiss the lone question of an idle session",
    /data-agact="approve" data-req="flow-decision-1" data-dec="decline">Don't answer</.test(all())
      && (agentAct("approve", { req: "flow-decision-1", dec: "decline" }), JSON.stringify(sent.pop()) === '{"command":"approve","request":"flow-decision-1","decision":"decline"}'), all());
  check(agent + " sends a plain label to the host", key("1") && JSON.stringify(sent.pop()) === '{"command":"approve","request":"flow-decision-1","decision":"accept","answers":{"q1":"Keep it"}}');
  v = mount(agent, [...report, E("approval.resolved", { request: "flow-decision-1", decision: "accept" })]);
  check(agent + " reloads without another question", !agentAsking(v.m) && !all().includes("data-agown"), text(all()));
}

// --- queue for Claude, steer for Codex -------------------------------------------
SEQ = 0;
const idle = [E("turn.start", { turn: "i" }), E("message", { turn: "i", item: "ui", role: "user", text: "Wait" }), E("turn.end", { turn: "i", status: "completed" }), E("state", { state: "idle" })];
v = mount("claude", idle);
check("an idle composer sends", el("agv-send").textContent === "Send" && el("agv-stop").hidden, el("agv-send").textContent);
check("Esc does nothing with no turn running", (closeInnermostView(true), !sent.length), sent);
left = false;
check("Esc in the composer leaves it with no turn running", agentLeaveField(field("agv-in")) && left && !sent.length, sent);
agentSubmit("  /fixup now ");
check("a message to an idle agent starts a turn", JSON.stringify(sent.pop()) === '{"command":"send","text":"/fixup now"}');
check("the sent message shows as the prompt before the turn starts",
  v.m.turns.length === 2 && text(open()).includes("now") && !text(open()).includes("No prompt recorded"), open());
check("the agent reads as thinking under it at once", /Thinking \d+s$/.test(text(open())), text(open()));
agentEvents([E("turn.start", { turn: "s1" }), E("state", { state: "working" })]);
check("the turn the message started shows it until Claude echoes it",
  v.m.turns.length === 2 && v.m.turns[1].id === "s1" && v.m.turns[1].prompt.text === "/fixup now", v.m.turns);
agentEvents([E("message", { turn: "s1", item: "us1", role: "user", text: "/fixup now" })]);
check("the echo takes its place", !v.sent && v.m.turns[1].prompt.id === "us1" && !v.m.turns[1].items.length, v.m.turns[1]);
agentEvents([E("turn.end", { turn: "s1", status: "completed" }), E("state", { state: "idle" })]);
agentSubmit("no echo");
agentEvents([E("turn.start", { turn: "s2" }), E("turn.end", { turn: "s2", status: "completed" }), E("state", { state: "idle" })]);
check("a turn that ends without the echo drops the stand-in", !v.sent && v.m.turns.length === 2, v.m.turns);
agentSubmit("first");
sent.length = 0;
agentSubmit("second");
check("a second message sent before the turn starts joins that turn", JSON.stringify(sent) === '[{"command":"steer","text":"second"}]', sent);
check("a second message sent before the turn starts leaves the first as the prompt",
  v.sent.text === "first" && v.m.turns.length === 3 && v.m.turns[2].prompt.text === "first", v.m.turns);
agentEvents([E("turn.start", { turn: "s3" }), E("message", { turn: "s3", item: "us3", role: "user", text: "first" }),
  E("turn.end", { turn: "s3", status: "completed" }), E("state", { state: "idle" })]);
agentSubmit("lost");
agentEvents([E("state", { state: "exited" })]);
check("an agent that exits before the echo drops the stand-in", !v.sent, v.sent);
agentSubmit("resumed");
agentEvents([E("turn.start", { turn: "s4" }), E("state", { state: "working" })]);
check("the next message stands in for its own turn", v.m.turns[v.m.turns.length - 1].prompt.text === "resumed", v.m.turns);
agentEvents([E("message", { turn: "s4", item: "us4", role: "user", text: "resumed" }),
  E("turn.end", { turn: "s4", status: "completed" }), E("state", { state: "idle" })]);
sent.length = 0;
agentSubmit("   ");
check("an empty message sends nothing", !sent.length, sent);
agentEvents([E("state", { state: "working" })]);
check("a busy Claude composer queues", el("agv-send").textContent === "Queue"
  && el("agv-hint").textContent === `Sent at Claude's next step · ${shortcutLabel("queue")} after this turn`
  && !el("agv-stop").hidden, el("agv-send").textContent);
agentSubmit("and the docs");
check("a message to a busy Claude is sent to wait its turn", JSON.stringify(sent.pop()) === '{"command":"steer","text":"and the docs"}');
check("it waits in Up next as Claude's next step", !el("agv-upnext").hidden
  && text(el("agv-upnext").innerHTML) === "Up next 1 At Claude's next step ↳ and the docs", el("agv-upnext").innerHTML);
agentEvents([E("turn.start", { turn: "j" }), E("notice", { level: "warning", text: "Claude is retrying: overloaded", retry: true })]);
check("a turn the queued message started never says Claude started it",
  text(open()).includes("No prompt recorded.") && !text(open()).includes("on its own"), open());
agentEvents([E("message", { turn: "j", item: "uj", role: "user", text: "and the docs" })]);
check("the queued message leaves once Claude takes it", el("agv-upnext").hidden && !v.queued.length, v.queued);
check("words echoed after a notice are still the turn's prompt, not a message sent while it worked",
  v.m.turns.at(-1).prompt.text === "and the docs" && !text(open()).includes("No prompt recorded.") && !text(open()).includes("sent while it worked"), open());

// --- removing a queued message ------------------------------------------------------
const waiting = () => el("agv-upnext").innerHTML.split('<div class="upr st">').slice(1).map(text);
const listQueued = (...messages) => agentEvents([E("queued", { messages })]);
const [m1, m2, m3] = [["m1", "again"], ["m2", "again"], ["m3", "<b>last</b>"]].map(([item, said]) => ({ item, text: said }));
agentSubmit("again");
check("a message Claude has not listed yet cannot be removed", waiting().join("|") === "↳ again", waiting());
listQueued(m1);
check("Claude's list takes over the view's own copy", waiting().join("|") === "↳ again After this turn ×" && !v.queued.length, waiting());
agentSubmit("again");
agentSubmit("<b>last</b>");
listQueued(m1, m2);
listQueued(m1, m2, m3);
check("each listed message has its own Remove", waiting().length === 3 && !v.queued.length
  && ["m1", "m2", "m3"].every(item => el("agv-upnext").innerHTML.includes(`data-agact="unqueue" data-item="${item}"`)), el("agv-upnext").innerHTML);
check("a queued message is escaped", el("agv-upnext").innerHTML.includes("&lt;b&gt;last&lt;/b&gt;"), el("agv-upnext").innerHTML);
noteAttached("/a/notes.txt");
listQueued(m1, m2, m3, { item: "m4", text: "read /a/notes.txt" });
check("a file in a queued message shows as a chip", el("agv-upnext").innerHTML.includes('data-file="/a/notes.txt"'), el("agv-upnext").innerHTML);
listQueued(m1, m2, m3);
sent.length = 0;
agentAct("unqueue", { item: "m1" });
check("Remove asks for that one message, at once", JSON.stringify(sent) === '[{"command":"unqueue","item":"m1"}]', sent);
check("it stays until Claude drops it", waiting().length === 3, waiting());
listQueued(m2, m3);
check("only the removed one of two equal messages leaves", waiting().length === 2 && el("agv-upnext").innerHTML.includes('data-item="m2"'), waiting());
agentEvents([E("message", { turn: "j", item: "m3", role: "user", text: "again\n<b>last</b>" })]);
check("messages Claude joins stay until its list drops them", waiting().length === 2, waiting());
v = mount("claude", v.events);
check("the queue is back after the view is mounted again", waiting().length === 2, waiting());
listQueued();
check("and leaves with Claude's list", el("agv-upnext").hidden, waiting());
listQueued(m1);
agentSubmit("unlisted");
agentEvents([E("state", { state: "exited" })]);
check("a session that exits has nothing queued", el("agv-upnext").hidden && !v.queued.length, waiting());

// --- the prompt a new session starts with -------------------------------------------
SEQ = 0;
const upNext = () => (el("agv-upnext").hidden ? "" : text(el("agv-upnext").innerHTML));
const started = words => [E("state", { state: "starting" }), E("queued", { messages: [{ item: null, text: words }] })];
// How often the page shows `words`, in the history and above the composer.
const shows = words => (text(all()) + upNext()).split(words).length - 1;
v = mount("claude", started("/implement Add a --fast flag"));
check("a new session shows its prompt as waiting before Claude runs, with nothing to remove",
  upNext() === "Up next 1 Once Claude runs ↳ /implement Add a --fast flag" && !el("agv-upnext").innerHTML.includes("unqueue"), upNext());
check("a reload while Claude starts shows it again", (v = mount("claude", v.events), shows("--fast")) === 1, upNext());
agentEvents([E("state", { state: "idle" }), E("skills", { skills: [] })]);
check("it still waits once Claude is ready", shows("--fast") === 1 && !!upNext(), upNext());
agentEvents([E("turn.start", { turn: "p1" }), E("state", { state: "working" })]);
check("its turn shows it until Claude's echo", shows("--fast") === 1 && !upNext() && v.m.turns[0].prompt.text === "/implement Add a --fast flag", text(all()));
check("a reload before the echo shows it once", (v = mount("claude", v.events), shows("--fast")) === 1 && !upNext(), text(all()));
agentEvents([E("notice", { level: "warning", text: "Claude is retrying: overloaded", retry: true }),
  E("message", { turn: "p1", item: "up1", role: "user", text: "/implement\nAdd a --fast flag [Image #1]" })]);
check("the echo takes its place, also with other words", shows("--fast") === 1 && text(all()).includes("[Image #1]")
  && v.m.turns.length === 1 && v.m.turns[0].prompt.id === "up1" && !v.m.turns[0].items.some(i => i.t === "user"), v.m.turns);
check("a reload after the echo shows only the echo", (v = mount("claude", v.events), shows("--fast")) === 1 && !upNext(), text(all()));
v = mount("claude", [...started("Go on"), E("turn.start", { turn: "old", backfill: true }),
  E("message", { turn: "old", item: "uo", role: "user", text: "Earlier", backfill: true }), E("turn.end", { turn: "old", status: "completed", backfill: true })]);
check("a turn read back from history leaves it waiting", upNext().endsWith("↳ Go on") && v.m.turns[0].prompt.text === "Earlier", upNext());
agentEvents([E("turn.start", { turn: "e" }), E("turn.end", { turn: "e", status: "completed" }),
  E("turn.start", { turn: "p2" }), E("message", { turn: "p2", item: "up2", role: "user", text: "Go on" })]);
check("an empty turn before its own never shows it twice", shows("Go on") === 1 && v.m.turns.length === 2, v.m.turns);
v = mount("claude", [...started("Keep me"), E("turn.start", { turn: "f" }), E("turn.end", { turn: "f", status: "failed", error: "Not logged in" })]);
check("a first turn that fails without the echo keeps it", shows("Keep me") === 1 && text(all()).includes("Not logged in"), text(all()));
const failed = [...started("Keep me too"), E("notice", { level: "error", text: "the session could not be started: no claude" }), E("state", { state: "exited" })];
v = mount("claude", failed);
check("a start that fails shows the reason and keeps the prompt", text(all()).includes("could not be started: no claude")
  && upNext() === "Up next 1 Never reached Claude ↳ Keep me too", upNext() + text(all()));
agentEvents(started("Second try"));
check("the next start drops the one that never went", shows("Keep me too") === 0 && shows("Second try") === 1, upNext());
v = mount("codex", started("Use 20s"));
check("a new Codex session shows its prompt the same way", upNext() === "Up next 1 Once Codex runs ↳ Use 20s", upNext());
for (const agent of Object.keys(AGENT_SPECS)) {
  SEQ = 0;
  const echo = () => E("message", { turn: "o", item: "uo", role: "user", text: "Compact first" });
  v = mount(agent, agent === "antigravity" ? [E("turn.start", { turn: "o" }), echo()]
    : [E("turn.start", { turn: "o", prompt: "Compact first" }), E("state", { state: "working" })]);
  check(`a view opened on a running ${agent} turn shows its prompt before any echo`,
    shows("Compact first") === 1 && !text(all()).includes("No prompt recorded"), text(all()));
  if (agent === "antigravity") continue;
  agentEvents([echo()]);
  check(`the ${agent} echo takes its place`, shows("Compact first") === 1 && v.m.turns[0].prompt.id === "uo", text(all()));
}
SEQ = 0;
v = mount("claude", [E("turn.start", { turn: "b", prompt: "Run Pullman Converge for PR #7 in this worktree.\nRead the brief." })]);
check("a prompt Pullman sent names it before the echo", v.m.turns[0].prompt.from === "Pullman", v.m.turns[0].prompt);

// --- a turn with nothing in it ------------------------------------------------------
SEQ = 0;
// A turn of your own, then what an older log holds of a resume that lost a background agent: no notice names it.
const lost = (status, more = {}) => [
  E("turn.start", { turn: "a" }), E("message", { turn: "a", item: "ua", role: "user", text: "Build it" }), E("turn.end", { turn: "a", status: "completed" }),
  E("turn.start", { turn: "b" }), E("usage", { turn: "b", tokens: { total: 0 }, cost_usd: 0, total_cost_usd: 49.5 }),
  E("turn.end", Object.assign({ turn: "b", status }, more)), E("state", { state: "idle" })];
v = mount("claude", lost("completed"));
check("a completed turn with nothing in it is not drawn", v.m.turns.map(t => t.id).join() === "a" && !text(past() + open()).includes("No prompt recorded"), v.m.turns);
check("its usage still counts for the conversation", v.m.cost === 49.5, v.m.cost);
check("a turn with only a prompt has no blank body", text(open()).includes("Build it") && !open().includes('class="tbody"'), open());
const folds = html => html.includes('data-agact="fold"') || html.includes('role="button"') || html.includes("›");
check("nor a fold to open", !folds(open()) && !open().includes("agturn") && text(open()).endsWith("Build it"), open());
agentEvents([E("turn.start", { turn: "c" }), E("message", { turn: "c", item: "uc", role: "user", text: "Go on" })]);
check("it has none as an earlier turn either", !folds(past()) && !past().includes("agturn") && text(past()).endsWith("Build it"), past());
agentEvents([E("message.delta", { turn: "c", item: "mc", text: "Looking" })]);
check("a turn gains its fold with its first item", open().includes('data-agact="fold" data-key="c" data-open="1"'), open());
agentEvents([E("message", { turn: "c", item: "mc", role: "assistant", text: " " })]);
check("a message without words is nothing to open", !folds(open()), open());
check("the next turn takes its number", v.m.turns.length === 2 && v.m.turns[1].n === 2, v.m.turns);
for (const status of ["failed", "interrupted"]) {
  v = mount("claude", lost(status));
  check(`an empty ${status} turn is still drawn`, v.m.turns.length === 2 && v.m.turns[1].status === status, v.m.turns);
  check(`it has no fold when ${status}`, !folds(open()), open());
}
const longAsk = [E("turn.start", { turn: "l" }), E("message", { turn: "l", item: "ul", role: "user", text: "Why ".repeat(100) }),
  E("turn.end", { turn: "l", status: "interrupted" }), E("turn.start", { turn: "n" })];
v = mount("claude", longAsk);
check("a long prompt alone is cut on its row, which offers the rest",
  open().includes('data-key="l:m:ul" data-open="0">Show all</button>') && !inCard().includes('data-key="l"') && text(onRail()).endsWith("Show all Interrupted."), open());

// --- moving work to the background -------------------------------------------------
SEQ = 0;
const ctrlB = (more = {}) => key("b", Object.assign({ ctrlKey: true }, more));
v = mount("claude", [E("state", { state: "working" }), E("turn.start", { turn: "g" }),
  E("message", { turn: "g", item: "ug", role: "user", text: "Build it" })]);
check("Background sits beside Interrupt with its key", /id="agv-bg" data-agact="background" hidden>Background <span class="kbd">/.test(el("pv-term").innerHTML)
  && el("pv-term").innerHTML.includes(`${esc(keyLabel("ctrl+b"))}</span></button>`), el("pv-term").innerHTML);
check("Background hides while nothing runs", el("agv-bg").hidden === true && !ctrlB() && !sent.length, sent);
agentEvents([E("tool.start", { turn: "g", item: "g1", kind: "file_change", title: "a.rs" })]);
check("an edit is nothing to move to the background", el("agv-bg").hidden === true && !ctrlB() && !sent.length, sent);
agentEvents([E("tool.start", { turn: "g", item: "g2", kind: "command", title: "cargo build", cwd: "/w" })]);
check("Background shows while a command runs", el("agv-bg").hidden === false);
check("a modified Ctrl+B is left alone", !ctrlB({ shiftKey: true }) && !ctrlB({ metaKey: true }) && !sent.length, sent);
check("Ctrl+B moves it to the background", ctrlB() && JSON.stringify(sent.pop()) === '{"command":"background"}', sent);
check("Ctrl+B works from the message box too", ctrlB({ target: { tagName: "TEXTAREA" } }) && sent.pop().command === "background", sent);
el("settings").hidden = false;
check("Ctrl+B is left alone while another view is in front", !ctrlB() && !sent.length, sent);
el("settings").hidden = true;
agentAct("background");
check("a click on Background moves it", sent.pop().command === "background", sent);
agentEvents([E("tool.end", { turn: "g", item: "g2", kind: "command", title: "cargo build", cwd: "/w", status: "completed",
  output: "Command was manually backgrounded by user with ID: b1." })]);
check("Background hides once the command has moved", el("agv-bg").hidden === true && !ctrlB() && !sent.length, sent);
agentEvents([E("tool.start", { turn: "g", item: "g3", kind: "agent", title: "Review it" })]);
check("Background shows while a subagent runs", el("agv-bg").hidden === false);
agentEvents([E("tool.start", { turn: "g", item: "g4", kind: "command", title: "git push", cwd: "/w" }),
  E("approval.request", { request: "rg", turn: "g", item: "g4", kind: "command", title: "git push", choices: ["accept", "decline"] }),
  E("tool.end", { turn: "g", item: "g3", kind: "agent", title: "Review it", status: "completed" }),
  E("state", { state: "waiting_approval" })]);
check("a command still waiting on approval is nothing to move", el("agv-bg").hidden === true && !ctrlB() && !sent.length, sent);
agentEvents([E("approval.resolved", { request: "rg", decision: "accept" }), E("state", { state: "working" })]);
check("an approved command that still runs can be moved", el("agv-bg").hidden === false && ctrlB() && sent.pop().command === "background", sent);
AGENT_SESSIONS = { [SESSION]: { view: "agent", agent: "claude", outdated: true, commands: ["send", "background"] } };
agentRender();
check("a host on older code that takes Background shows its notice and Background", el("agv-old").hidden === false
  && el("agv-bg").hidden === false);
AGENT_SESSIONS = { [SESSION]: { view: "agent", agent: "claude", outdated: true, commands: ["send"] } };
agentRender();
check("a host that does not take Background offers none", el("agv-old").hidden === false
  && el("agv-bg").hidden === true && !ctrlB() && (agentAct("background"), !sent.length), sent);
AGENT_SESSIONS = {};
agentRender();
check("a current host shows no notice", el("agv-old").hidden === true && el("agv-bg").hidden === false);
v = mount("codex", [E("state", { state: "working" }), E("turn.start", { turn: "h" }),
  E("tool.start", { turn: "h", item: "h1", kind: "command", title: "cargo build", cwd: "/w" })]);
check("Codex has no Background", el("agv-bg").hidden === true && !ctrlB() && (agentAct("background"), !sent.length), sent);

v = mount("codex", [E("turn.start", { turn: "k" }), E("message", { turn: "k", item: "uk", role: "user", text: "go" }),
  E("state", { state: "working" })]);
check("a busy Codex composer steers", el("agv-send").textContent === "Steer"
  && el("agv-hint").textContent === `Added to the running turn · ${shortcutLabel("queue")} after this turn`, el("agv-send").textContent);
agentSubmit("use 20s");
check("a message to a busy Codex steers the turn", JSON.stringify(sent.pop()) === '{"command":"steer","text":"use 20s"}' && !v.queued.length, v.queued);
agentEvents([E("message", { turn: "k", item: "st", role: "user", text: "use 20s" })]);
check("a steered message shows in the turn, marked", /class="um steer"/.test(open()) && text(open()).includes("steered the running turn"), open());

// --- the composer's pickers and skills -------------------------------------------
agentAct("model", { value: "m2" });
check("the model picker sends set_model", JSON.stringify(sent.pop()) === '{"command":"set_model","model":"m2"}');
check("a model with no known levels shows no effort", el("agv-effort-chip").hidden === true);
const withoutLevels = STATE.settings;
STATE.settings = { ...withoutLevels, efforts: { m1: ["low", "ultra"], m2: ["low", "high"], codex: ["low"] },
  effort: "low", effort_defaults: { m2: "high" } };
agentRender();
check("the effort list holds the levels of the session's model and names no default level", !el("agv-effort-chip").hidden
  && text(el("agv-effort").innerHTML) === "Default Low High", el("agv-effort").innerHTML);
v.agent = "claude";
agentRender();
check("nor does it for a Claude session", text(el("agv-effort").innerHTML) === "Default Low High", el("agv-effort").innerHTML);
v.agent = "codex";
agentAct("effort", { value: "high" });
check("the effort picker sends set_effort", JSON.stringify(sent.pop()) === '{"command":"set_effort","effort":"high"}');
AGENT_SESSIONS = { [v.session]: { commands: ["set_model"] } };
agentRender();
check("a host that cannot switch effort shows none", el("agv-effort-chip").hidden === true);
AGENT_SESSIONS = {};
STATE.settings = withoutLevels;
agentAct("mode", { value: "never|read-only" });
check("Codex's mode is an approval policy and a sandbox",
  JSON.stringify(sent.pop()) === '{"command":"set_mode","mode":{"approval_policy":"never","sandbox":"read-only"}}');
el("agv-in").value = "$";
agentRenderSkills();
check("no skill comes up before the agent lists them", el("agv-skills").hidden, el("agv-skills").innerHTML);
const skill = (name, description, kind) => Object.assign({ name, description }, kind ? { kind } : {});
agentEvents([E("skills", { skills: [skill("pr", "Open a PR", "skill"), skill("fixup", "Fix comments", "skill")] })]);
check("a list the agent reports reaches a composer already on $", !el("agv-skills").hidden
  && text(el("agv-skills").innerHTML) === "Skills $pr Open a PR $fixup Fix comments", el("agv-skills").innerHTML);
el("agv-in").value = "$fi";
agentRenderSkills();
check("Codex skills come up on $", !el("agv-skills").hidden && text(el("agv-skills").innerHTML) === "Skills $fixup Fix comments", el("agv-skills").innerHTML);
el("agv-in").value = "/fi";
agentRenderSkills();
check("Codex skills do not come up on /", el("agv-skills").hidden);
v = mount("claude", idle);
agentAct("mode", { value: "plan" });
check("Claude's mode is a permission mode", JSON.stringify(sent.pop()) === '{"command":"set_mode","mode":{"permission_mode":"plan"}}');
// Claude's first list comes before any turn says which entry is a skill and which a command.
agentEvents([E("skills", { skills: [skill("pr", "Open a PR"), skill("compact", "Summarize"), skill("fixup", "Fix comments")] })]);
el("agv-in").value = "/";
agentRenderSkills();
check("Claude skills come up on /", text(el("agv-skills").innerHTML) === "Skills /pr Open a PR /compact Summarize /fixup Fix comments", el("agv-skills").innerHTML);
agentEvents([E("skills", { skills: [skill("pr", "Open a PR", "skill"), skill("compact", "Summarize", "command"), skill("fixup", "Fix comments", "skill")] })]);
check("a new list replaces the last, with Claude's commands after its skills", text(el("agv-skills").innerHTML)
  === "Skills /pr Open a PR /fixup Fix comments Commands /compact Summarize", el("agv-skills").innerHTML);
const composerKey = k => agentFieldKey({ key: k, target: el("agv-in"), preventDefault() {}, stopPropagation() {} });
composerKey("ArrowDown");
composerKey("ArrowDown");
composerKey("Enter");
check("the keys walk the list in the order it shows", el("agv-in").value === "/compact ", el("agv-in").value);
el("agv-in").value = "/f";
agentRenderSkills();
check("typing narrows the list", text(el("agv-skills").innerHTML) === "Skills /fixup Fix comments", el("agv-skills").innerHTML);
agentAct("skill", { skill: "pr" });
check("picking a skill fills it in", el("agv-in").value === "/pr ", el("agv-in").value);

// --- bringing back sent messages ---------------------------------------------------
SEQ = 0;
v = mount("claude", [
  E("turn.start", { turn: "r1" }), E("message", { turn: "r1", item: "r1u", role: "user", text: "first" }),
  E("turn.end", { turn: "r1", status: "completed" }),
  E("turn.start", { turn: "r2" }), E("message", { turn: "r2", item: "r2u", role: "user", text: "line one\nline two" }),
  E("message", { turn: "r2", item: "r2p", role: "user", text: peer("plan", "Merged.") }),
  E("message", { turn: "r2", item: "r2s", role: "user", text: "line one\nline two" }),
  E("state", { state: "working" })]);
agentSubmit("later");
const box = el("agv-in");
const caretAt = n => box.setSelectionRange(n, n);
box.value = "my draft";
caretAt(8);
composerKey("ArrowUp");
check("Up brings back a queued message first", box.value === "later" && box.selectionStart === 5, box.value);
composerKey("ArrowUp");
check("Up skips another session's message and a repeat", box.value === "line one\nline two" && box.selectionStart === 17, box.value);
composerKey("ArrowUp");
check("Up below the first line of a message moves the caret instead", box.value === "line one\nline two", box.value);
caretAt(0);
composerKey("ArrowDown");
check("Down above the last line of a message moves the caret instead", box.value === "line one\nline two", box.value);
composerKey("ArrowUp");
composerKey("ArrowUp");
check("Up stops at the oldest message", box.value === "first", box.value);
composerKey("ArrowDown");
composerKey("ArrowDown");
composerKey("ArrowDown");
check("Down past the newest message gives back the draft", box.value === "my draft" && v.recall === null, box.value);
composerKey("ArrowDown");
check("Down on the draft does nothing", box.value === "my draft", box.value);
box.setSelectionRange(0, 2);
composerKey("ArrowUp");
check("Up with text selected keeps the selection's meaning", box.value === "my draft", box.value);
caretAt(8);
agentFieldKey({ key: "ArrowUp", shiftKey: true, target: box, preventDefault() {}, stopPropagation() {} });
check("Shift+Up is left to the browser", box.value === "my draft", box.value);
composerKey("ArrowUp");
box.value = "later!";
box.dispatchEvent({ type: "input" });
composerKey("ArrowUp");
composerKey("ArrowDown");
check("typing ends the browsing, and the edit becomes the draft", box.value === "later!", box.value);
composerKey("ArrowUp");
agentAct("send");
composerKey("ArrowDown");
check("sending ends the browsing", box.value === "" && v.recall === null && sent.pop().text === "later", box.value);
v.host.clientHeight = 600;
box.scrollHeight = 120;
box.value = "a\nb\nc";
box.dispatchEvent({ type: "input" });
check("the composer grows with its text", box.style.height === "120px", box.style.height);
box.scrollHeight = 900;
box.dispatchEvent({ type: "input" });
check("the composer stops growing at half the view", box.style.height === "300px", box.style.height);
box.scrollHeight = 46;
agentAct("send");
sent.pop();
check("sending shrinks the composer back", box.style.height === "46px", box.style.height);
v.host.clientHeight = 0;
box.scrollHeight = 0;
agentFitComposer();
check("a composer in a hidden tab keeps its height", box.style.height === "46px", box.style.height);
v.host.clientHeight = 600;
agentEvents([E("skills", { skills: [skill("pr", "Open a PR"), skill("compact", "Summarize")] })]);
box.value = "/";
agentRenderSkills();
composerKey("ArrowUp");
check("an open skill list keeps the arrows", box.value === "/" && v.skill === 1, box.value);
// Rows wrap every ten characters here, as in a narrow composer.
const realRowTops = textRowTops;
textRowTops = (_, points) => points.map(p => Math.floor(p / 10));
agentSubmit("a sent message that wraps");
box.value = "a draft that wraps";
agentRenderSkills();
caretAt(15);
composerKey("ArrowUp");
check("Up below the first row of a wrapped line moves the caret instead", box.value === "a draft that wraps", box.value);
caretAt(4);
composerKey("ArrowUp");
check("Up on the first row of a wrapped line brings back a message", box.value === "a sent message that wraps", box.value);
caretAt(5);
composerKey("ArrowDown");
check("Down above the last row of a wrapped line moves the caret instead", box.value === "a sent message that wraps", box.value);
caretAt(22);
composerKey("ArrowDown");
check("Down on the last row of a wrapped line gives back the draft", box.value === "a draft that wraps", box.value);
textRowTops = realRowTops;

// --- a path in a message ----------------------------------------------------------
SEQ = 0;
const video = "/Users/dev/out/V8p.mp4";
const shown = [];
revealPath = p => shown.push(p);
v = mount("claude", [
  E("turn.start", { turn: "o" }),
  E("message", { turn: "o", item: "uo", role: "user", text: video + " won't play" }),
  E("message", { turn: "o", item: "mo", role: "assistant", text: "It plays." }),
  E("turn.end", { turn: "o", status: "completed" }),
  E("turn.start", { turn: "p" }),
  E("message", { turn: "p", item: "up", role: "user", text: "open " + video }),
  E("message", { turn: "p", item: "mp", role: "assistant", text: "It is open: `" + video + "`." }),
  E("message", { turn: "p", item: "us", role: "user", text: "/pr why " + video }),
  E("message", { turn: "p", item: "uv", role: "user", text: video + " won't play" }),
]);
const pathLink = `data-agact="reveal" data-path="${video}">${video}</a>`;
check("a path in the agent's message and in your own is a link, after a skill too", onRail().split(pathLink).length === 5 && inCard().split(pathLink).length === 4
  && open().includes(`<span class="skill">/pr</span> why <a class="pathlink"`), open());
check("an open turn's line links each path whole, outside a button",
  open().includes(`<div class="trow" role="button" tabindex="0" data-agact="fold" data-key="p" data-open="1">`)
  && agentTurnAsk(v.m.turns[1], v.spec, true) === `open <a class="pathlink" role="link" tabindex="0" ${pathLink}`, agentTurnAsk(v.m.turns[1], v.spec, true));
check("a folded turn's line cuts each path to its file name, and a message that starts with a path links all of it",
  !open().includes(`data-path="/dev/out/V8p.mp4"`) && agentTurnAsk(v.m.turns[0], v.spec, false) === "V8p.mp4 won&#39;t play"
  && past().includes(`<div class="txt"><a class="pathlink" role="link" tabindex="0" ${pathLink} won&#39;t play</div>`), open() + past());
const onLink = { closest: sel => (sel === "[data-agact]" ? { dataset: { agact: "reveal", path: video } } : null) };
agentClick({ target: onLink });
agentFieldKey({ key: "Enter", target: { dataset: { agact: "reveal", path: video } }, preventDefault() {} });
agentFieldKey({ key: "a", target: { dataset: { agact: "reveal", path: video } }, preventDefault() {} });
check("a click on the link shows the file, and so does Enter", shown.join() === [video, video].join(), shown);
window.getSelection = () => video.slice(0, 9);
agentClick({ target: onLink });
check("a click that ends a selection of the path shows nothing", shown.length === 2, shown);
const onAsk = { closest: sel => (sel === "[data-agact]" ? { tagName: "DIV", dataset: { agact: "fold", key: "p", open: "1" } } : null) };
agentClick({ target: onAsk });
check("a click that ends a selection of an open turn's prompt leaves the turn open", open().includes('data-key="p" data-open="1"'), open());
window.getSelection = () => null;
agentFieldKey({ key: "Enter", target: { tagName: "DIV", dataset: { agact: "fold", key: "p", open: "1" } }, preventDefault() {} });
check("Enter on an open turn's line folds it", open().includes('data-key="p" data-open="0"'), open());
agentAct("fold", { key: "p", open: "0" });

SEQ = 0;
const trip = "[the clip](/Users/dev/Field%20Trip/V8p.mp4)";
v = mount("claude", [
  E("turn.start", { turn: "o" }),
  E("message", { turn: "o", item: "uo", role: "user", text: `cut ${trip} and \`/Users/dev/Field Trip/V9.mp4\`` }),
  E("message", { turn: "o", item: "mo", role: "assistant", text: "Done." }),
  E("turn.end", { turn: "o", status: "completed" }),
  E("turn.start", { turn: "p" }),
  E("message", { turn: "p", item: "up", role: "user", text: "open " + trip }),
  E("approval.request", { turn: "p", request: "rp", kind: "command", title: "ls", reason: "To read " + trip, choices: ["accept"] }),
]);
const tripLink = `data-agact="reveal" data-path="/Users/dev/Field Trip/V8p.mp4" title="/Users/dev/Field Trip/V8p.mp4">the clip</a>`;
check("a markdown link to a local file shows the file from an open turn's line", open().includes(tripLink), open());
check("and from the reason of an approval", agentWhy(v.m.reqs.rp).includes(tripLink), agentWhy(v.m.reqs.rp));
const cutAsk = agentTurnAsk(v.m.turns[0], v.spec, false);
check("a folded turn's line keeps the link's label with no control in it, and cuts a spaced path to its file name",
  cutAsk === "cut the clip and <code>V9.mp4</code>", cutAsk);

// --- Codex's usage, the fixture and Settings -------------------------------------
SEQ = 0;
const later = now() + 3600;
v = mount("codex", [
  E("usage", { limits: { plan: "pro", five_hour: { used_percentage: 87, resets_at: later }, seven_day: { used_percentage: 12, resets_at: later } } }),
  E("turn.start", { turn: "u" }), E("message", { turn: "u", item: "uu", role: "user", text: "Build it" }),
  E("usage", { turn: "u", tokens: { total: 900000 }, last: { total: 25800 }, context_window: 258000 }),
  E("usage", { limits: { plan: "pro", five_hour: { used_percentage: 91, resets_at: later }, seven_day: { used_percentage: 12, resets_at: later } } }),
  E("turn.end", { turn: "u", status: "completed" }),
  E("turn.start", { turn: "w" }), E("message", { turn: "w", item: "uw", role: "user", text: "Test it" }),
  E("usage", { limits: { plan: "pro", five_hour: { used_percentage: 3, resets_at: later + 18000 }, seven_day: { used_percentage: 13, resets_at: later } } }),
  E("turn.end", { turn: "w", status: "completed" })]);
check("Codex's usage is the context alone, since the plan's limits are on the status bar", text(el("agv-usage").innerHTML) === "Context 10%", el("agv-usage").innerHTML);
check("a Codex turn says how much of the shortest limit it used", agentTurnSpend(v.m.turns[0]) === "5h +4%", agentTurnSpend(v.m.turns[0]));
check("a turn counts a window that reset during the turn from the reset", agentTurnSpend(v.m.turns[1]) === "5h +3%", agentTurnSpend(v.m.turns[1]));

for (const agent of ["claude", "codex"]) {
  openAgentFixture(agent);
  check(`the ${agent} message box names its agent by its mark`, el("pv-term").innerHTML.includes(`class="composechip" title="Model, from the next turn"><span class="plogo ${agent}`), "");
  const m = AGENT_VIEW.m;
  check(`the ${agent} fixture opens stopped on two requests`, m.state === "waiting_approval" && agentPending(m).length === 2
    && m.turns.length === 3, [m.state, agentPending(m).length]);
  check(`the ${agent} fixture's open turn shows a report and its work`, reports(open()) > 0 && open().includes('class="agwork'), text(open()));
  agentCommand = c => agentEvents(agentFixtureReply(AGENT_VIEW, c));
  key("y");
  key("1");
  key("1");
  key("ArrowRight");
  key("Enter");
  check(`the ${agent} fixture answers both`, !agentPending(AGENT_VIEW.m).length && AGENT_VIEW.m.state === "working", AGENT_VIEW.m.state);
  closeInnermostView(true);
  check(`the ${agent} fixture stops on Esc`, AGENT_VIEW.m.state === "idle" && agentCurrent(AGENT_VIEW.m).status === "interrupted", AGENT_VIEW.m.state);
  agentCommand = c => sent.push(c);
}
check("Settings lists the view's keys while it can be opened", text(shortcutsPane()).includes("Stop the agent's turn Agent view Esc"), text(shortcutsPane()));
check("Settings lists Ctrl+B for the view", text(shortcutsPane()).includes(`Move Claude's running command or subagent to the background Agent view ${keyLabel("ctrl+b")}`), text(shortcutsPane()));
agentViewOn = () => false;
check("Settings hides the view's keys while it cannot be opened", !text(shortcutsPane()).includes("Agent view"), text(shortcutsPane()));

// --- background tasks ---------------------------------------------------------
SEQ = 0;
const tasksTurn = [
  E("state", { state: "working" }), E("turn.start", { turn: "b1" }),
  E("message", { turn: "b1", item: "bu", role: "user", text: "Check both syncs in the background." }),
  E("tool.start", { turn: "b1", item: "ba", kind: "agent", title: "Check the masternode list sync" }),
  E("tool.end", { turn: "b1", item: "ba", kind: "agent", title: "Check the masternode list sync", status: "completed", background: true }),
  E("tool.start", { turn: "b1", item: "bc", kind: "command", title: "cargo test --workspace", cwd: "/w" }),
  E("tool.end", { turn: "b1", item: "bc", kind: "command", title: "cargo test --workspace", cwd: "/w", status: "completed", exit_code: 0, output: "Command running in background with ID: b1." }),
  E("tool.start", { turn: "b1", item: "bs", parent: "ba", kind: "tool", title: "Read mnlist.rs" }),
  E("message", { turn: "b1", item: "bm", role: "assistant", text: "Both are running in the background." }),
  E("turn.end", { turn: "b1", status: "completed" }), E("state", { state: "idle" }),
];
const listed = [{ item: "ba", kind: "agent", title: "Masternode list sync", started: 1004 }, { item: "bc", kind: "command", title: "Run the suite", started: 1006 }];
v = mount("claude", tasksTurn);
const tasksBox = () => el("agv-tasks").innerHTML;
const tasksFolded = () => !el("agv-tasks").hidden && tasksBox().includes('aria-expanded="false"') && !/class="agtask"|data-agact="task-stop"/.test(tasksBox());
check("nothing in the background shows no line", el("agv-tasks").hidden, tasksBox());
agentEvents([E("tasks", { tasks: listed })]);
check("one line counts what runs in the background and names it, with how long the longest has run",
  /1 agent and 1 command in the background Masternode list sync · Run the suite longest \S+/.test(text(tasksBox())), text(tasksBox()));
check("the status line leaves the count to that line", text(el("agv-note").innerHTML).trim() === "idle Ready for a message", text(el("agv-note").innerHTML));
check("the turn that started them says so under its answer", text(open()).endsWith("Both are running in the background. › The whole turn · 3 tools · 8.0s 1 agent and 1 command still working"), text(open()));
check("the list stays folded until the line is pressed", tasksFolded(), tasksBox());
agentAct("tasks");
check("the line opens one row per task with its kind, turn and step",
  tasksBox().includes('aria-expanded="true"') && text(tasksBox()).includes("1 agent and 1 command in the background") && text(tasksBox()).includes("Masternode list sync agent · Turn 1 · 1 step")
  && text(tasksBox()).includes("Read mnlist.rs") && text(tasksBox()).includes("Run the suite command · Turn 1") && text(tasksBox()).includes("cargo test --workspace"), text(tasksBox()));
agentAct("task-stop", { item: "ba" });
check("the first Stop asks again rather than stopping", !sent.length && text(tasksBox()).includes("Stop it"), sent);
agentAct("task-stop", { item: "ba" });
check("the second Stop stops that task", JSON.stringify(sent) === JSON.stringify([{ command: "stop_task", item: "ba" }]), sent);
sent.length = 0;
agentAct("task-stop", { item: "*" });
agentAct("task-stop", { item: "*" });
check("Stop all stops every task, after asking", JSON.stringify(sent) === JSON.stringify([{ command: "stop_task", item: "ba" }, { command: "stop_task", item: "bc" }]), sent);
AGENT_SESSIONS = { [SESSION]: { view: "agent", agent: "claude", commands: ["send"] } };
agentRender(true);
check("a host that cannot stop a task offers no Stop", !tasksBox().includes('data-agact="task-stop"'), tasksBox());
AGENT_SESSIONS = {};
agentEvents([E("state", { state: "working" }), E("turn.start", { turn: "b2" }), E("message", { turn: "b2", item: "b2u", role: "user", text: "Something else." }),
  E("turn.end", { turn: "b2", status: "completed" }), E("state", { state: "idle" })]);
check("the turn that started them still says how many work once a newer turn follows",
  text(past()).endsWith("The whole turn · 3 tools · 8.0s 1 agent and 1 command still working"), text(past()));
check("the open turn says nothing of them", !text(open()).includes("still working"), text(open()));
agentAct("task-show", { item: "ba" });
check("a task's name opens its turn down to the call that started it",
  tasksFolded() && /data-key="b1" data-open="1"/.test(past()) && past().includes('data-key="ba"'), past());
check("a subagent still listed reads as working, with the step it is on",
  /class="ckspin"[^>]*><\/svg><span class="t">Check the masternode list sync<\/span><span class="agnow"><span>Read<\/span><span class="t">mnlist.rs/.test(past()), past());
check("a command still listed reads as running in the background", text(past()).includes("Ran cargo test --workspace in the background"), text(past()));
agentEvents([E("tasks", { tasks: [listed[1]] })]);
check("a task that ended leaves the line and its turn's line, and the last one shows what it runs",
  text(tasksBox()).includes("1 command in the background Run the suite cargo test --workspace") && !text(tasksBox()).includes("Masternode")
  && text(past()).includes("1 command still working"), text(tasksBox()));
agentAct("tasks");
agentEvents([E("tasks", { tasks: listed })]);
check("an open list stays open as its tasks change", tasksBox().includes('aria-expanded="true"') && text(tasksBox()).includes("Masternode list sync agent"), text(tasksBox()));
agentEvents([E("tasks", { tasks: [] })]);
check("once nothing runs the line and the list go", el("agv-tasks").hidden && !text(past()).includes("still working"), tasksBox());
agentEvents([E("tasks", { tasks: [{ item: "ba", kind: "agent", title: "", started: 1004 }, { item: null, kind: "command", title: "", started: null }, { item: null, kind: "task", title: "<img src=x>", started: null }] })]);
check("new tasks arrive folded, an untitled one goes by its call or its kind, and a title is escaped",
  tasksFolded() && tasksBox().includes("Check the masternode list sync · Command · &lt;img src=x&gt;"), tasksBox());
agentEvents([E("turn.start", { turn: "b3" }), E("tool.start", { turn: "b3", item: "bd", kind: "command", title: "cd /w/tree && npm test" }),
  E("tool.end", { turn: "b3", item: "bd", kind: "command", title: "cd /w/tree && npm test", status: "completed", exit_code: 0 }), E("turn.end", { turn: "b3", status: "completed" })]);
const foldedAndOpen = task => {
  agentEvents([E("tasks", { tasks: [task] })]);
  const folded = text(tasksBox());
  agentAct("tasks");
  const opened = text(tasksBox());
  agentAct("tasks");
  return [folded, opened];
};
const inTree = foldedAndOpen({ item: "bd", kind: "command", title: "Run the page tests", started: 1010 });
check("a background command is shown without the `cd` it starts with, folded and open",
  inTree.every(line => line.includes("Run the page tests") && line.includes("npm test") && !line.includes("cd /w")), inTree);
for (const [item, command] of [["bc", "cargo test --workspace"], ["bd", "npm test"]]) {
  const untitled = foldedAndOpen({ item, kind: "command", title: "", started: 1010 });
  check(`an untitled command shows \`${command}\` once, folded and open`, untitled.every(line => line.split(command).length === 2 && !line.includes("cd /w")), untitled);
}
{
  const patch = patchHTML;
  let patched = [];
  patchHTML = (box, html) => { patched.push(box.id); patch(box, html); };
  const redraw = task => {
    patched = [];
    agentEvents([E("tasks", { tasks: [task] })]);
    return patched.includes("agv-tasks");
  };
  const folded = redraw(listed[0]);
  agentAct("tasks");
  const opened = redraw(listed[1]);
  agentAct("tasks");
  patchHTML = patch;
  check("a redraw patches the line in place, so it keeps the keyboard focus", folded && opened, { folded, opened });
}
agentEvents([E("state", { state: "exited" })]);
check("tasks end with the agent's process", el("agv-tasks").hidden, tasksBox());
mount("codex", [...tasksTurn, E("tasks", { tasks: [listed[1]] })]);
agentAct("tasks");
check("Codex lists the background command and links it to its turn", text(tasksBox()).includes("Run the suite command · Turn 1")
  && !text(tasksBox()).includes("reports on each one"), text(tasksBox()));
agentAct("task-stop", { item: "bc" });
agentAct("task-stop", { item: "bc" });
check("Stop sends the Codex tool call id", JSON.stringify(sent) === '[{"command":"stop_task","item":"bc"}]', sent);
agentEvents([E("tasks", { tasks: [listed[1], { ...listed[1], item: "bd" }] })]);
agentAct("task-stop", { item: "*" });
agentEvents([E("tasks", { tasks: [listed[1], { ...listed[1], item: "bd" }, { ...listed[1], item: "new" }] })]);
check("a changed list takes back the first press of Stop all", !tasksBox().includes("Stop all of them"), tasksBox());
agentAct("task-stop", { item: "*" });
check("Stop all asks again for the changed list", sent.length === 1 && tasksBox().includes("Stop all of them"), sent);
agentEvents([E("tasks", { tasks: [listed[1]] })]);
agentEvents([E("tasks", { tasks: [listed[1], { ...listed[1], item: "bd" }] })]);
check("a list that shrank and grew again comes back unarmed", !tasksBox().includes("Stop all of them"), tasksBox());
agentAct("task-stop", { item: "*" });
agentAct("task-stop", { item: "*" });
check("Codex Stop all sends the selected ids together", JSON.stringify(sent.at(-1)) === '{"command":"stop_task","items":["bc","bd"]}', sent);
check("words for several kinds", agentTaskWords([{ kind: "agent" }, { kind: "agent" }, { kind: "command" }, { kind: "monitor" }]) === "2 agents, 1 command and 1 task",
  agentTaskWords([{ kind: "agent" }, { kind: "agent" }, { kind: "command" }, { kind: "monitor" }]));

// --- a redraw keeps the reader's selection -----------------------------------
// A stand-in for the browser's nodes, as much of them as `patchChildren` reads.
class Node {
  constructor(name, attrs = {}, kids = []) {
    this.nodeType = name === "#text" ? 3 : 1;
    this.nodeName = name;
    this.nodeValue = null;
    this.attrs = Object.assign({}, attrs);
    this.childNodes = [];
    this.parent = null;
    kids.forEach(k => this.appendChild(k));
  }
  get attributes() { return Object.entries(this.attrs).map(([name, value]) => ({ name, value })); }
  get lastChild() { return this.childNodes[this.childNodes.length - 1] || null; }
  hasAttribute(k) { return k in this.attrs; }
  getAttribute(k) { return k in this.attrs ? this.attrs[k] : null; }
  setAttribute(k, val) { this.attrs[k] = String(val); }
  removeAttribute(k) { delete this.attrs[k]; }
  isEqualNode(o) {
    return o.nodeType === this.nodeType && o.nodeName === this.nodeName && o.nodeValue === this.nodeValue
      && JSON.stringify(o.attributes) === JSON.stringify(this.attributes)
      && o.childNodes.length === this.childNodes.length && o.childNodes.every((c, i) => c.isEqualNode(this.childNodes[i]));
  }
  appendChild(c) { if (c.parent) c.parent.removeChild(c); this.childNodes.push(c); c.parent = this; return c; }
  removeChild(c) { this.childNodes.splice(this.childNodes.indexOf(c), 1); c.parent = null; return c; }
  replaceChild(n, o) { if (n.parent) n.parent.removeChild(n); this.childNodes[this.childNodes.indexOf(o)] = n; n.parent = this; o.parent = null; return o; }
}
const T = s => Object.assign(new Node("#text"), { nodeValue: s });
const H = (name, attrs, ...kids) => new Node(name, attrs, kids);
{
  const prompt = T("Fix the copy bug");
  const said = H("DIV", { class: "ask" }, prompt);
  const step = T("running");
  const row = H("DIV", { class: "agrow live", "data-open": "1" }, step);
  const field = H("INPUT", { value: "" });
  const gone = H("SPAN", {}, T("spinner"));
  const tag = H("B", {}, T("x"));
  const box = H("DIV", {}, said, row, field, tag, gone);
  patchChildren(box, H("#fragment", {}, H("DIV", { class: "ask" }, T("Fix the copy bug")),
    H("DIV", { class: "agrow" }, T("finished")), H("INPUT", { value: "typed" }), H("I", {}, T("x")), H("P", {}, T("next"))));
  check("an unchanged part keeps its very nodes, so a selection in it survives",
    box.childNodes[0] === said && said.childNodes[0] === prompt, box.childNodes.map(n => n.nodeName));
  check("changed text is written into the node it was in", box.childNodes[1] === row && row.childNodes[0] === step
    && step.nodeValue === "finished", step.nodeValue);
  check("changed attributes are set on the kept node and dropped ones removed",
    JSON.stringify(row.attrs) === JSON.stringify({ class: "agrow" }), row.attrs);
  check("a form field that differs is replaced, so its typed value cannot linger",
    box.childNodes[2] !== field && box.childNodes[2].getAttribute("value") === "typed", box.childNodes[2].attrs);
  check("a node of another tag is replaced", box.childNodes[3] !== tag && box.childNodes[3].nodeName === "I", box.childNodes[3].nodeName);
  check("a new trailing node is added and nothing is left over",
    box.childNodes.length === 5 && box.childNodes[4].nodeName === "P" && box.childNodes[4].childNodes[0].nodeValue === "next", box.childNodes.length);
  const prompts = (key, words) => H("#fragment", {}, Object.assign(H("PROMPT-FIELD", { "data-keep": key }), { dataset: { keep: key }, textContent: words }));
  const typing = prompts("r1:0", ""), live = Object.assign(typing.childNodes[0], { value: "look at " });
  let sets = 0;
  Object.defineProperty(live, "value", { get: () => "look at ", set() { sets++; } });
  live.setAttribute("contenteditable", "true");
  patchChildren(typing, prompts("r1:0", "look at "));
  check("a prompt field keeps its node and its own attributes through a redraw", typing.childNodes[0] === live && live.hasAttribute("contenteditable") && !sets, sets);
  patchChildren(typing, prompts("r1:0", "other"));
  check("and takes a text that changed", typing.childNodes[0] === live && sets === 1, sets);
  patchChildren(typing, prompts("r1:1", ""));
  check("but gives way to another question's field", typing.childNodes[0] !== live, typing.childNodes[0].attrs);
  const same = box.childNodes[2];
  patchChildren(box, H("#fragment", {}, H("DIV", { class: "ask" }, T("Fix the copy bug"))));
  check("a shorter redraw drops the rest and keeps the first", box.childNodes.length === 1 && box.childNodes[0] === said && same.parent === null,
    box.childNodes.length);
}
{
  mount("claude", base);
  const tx = el("agv-tx");
  // Near the bottom, where a redraw follows new output down. The scroll still clamps as set up above.
  tx.scrollHeight = 2000;
  const held = tx.scrollHeight - tx.clientHeight - 20;
  const nearEnd = () => { tx.scrollTop = held; };
  const inside = { nodeType: 1, closest: sel => (sel === "#agv-tx" ? {} : null) };
  window.getSelection = () => ({ isCollapsed: false, rangeCount: 1, getRangeAt: () => ({ commonAncestorContainer: inside }) });
  nearEnd();
  agentRender();
  check("a selection in the transcript holds its scroll still", tx.scrollTop === held, tx.scrollTop);
  window.getSelection = () => null;
  nearEnd();
  agentRender();
  check("without a selection the transcript follows new output to its bottom", tx.scrollTop === held + 20, tx.scrollTop);
}

// --- the status line and the running turn's own ------------------------------------
{
  let watch = null;
  window.IntersectionObserver = IntersectionObserver = class {
    constructor(report, opts) { Object.assign(this, { report, opts, on: null }); watch = this; }
    observe(node) { this.on = node; }
    disconnect() { this.on = null; }
  };
  const col = el("agv-col"), note = el("agv-note");
  let chip = { chip: 1 };
  col.querySelector = () => chip;
  const told = () => note.classList.contains("told");
  const scrolled = (intersectionRatio, target = chip) => watch.report([{ target, intersectionRatio }]);
  mount("claude", base);
  check("the status line watches the row that ends the history", watch.on === chip && watch.opts.root === el("agv-tx"), watch.opts);
  scrolled(1);
  check("the status line hides while that row is in view", told() && text(note.innerHTML).includes("working"), note.className);
  agentRender();
  check("a redraw keeps it hidden", told() && watch.on === chip, note.className);
  scrolled(.2);
  check("it shows once that row is scrolled out of view", !told(), note.className);
  scrolled(1);
  const old = chip;
  chip = { chip: 2 };
  agentRender();
  check("a row drawn anew is watched in place of the old one", watch.on === chip, watch.on);
  scrolled(0, old);
  check("a late report on the old row changes nothing", told(), note.className);
  agentEvents([E("approval.request", { turn: "t1", request: "rs", item: "cs", kind: "command", title: "make deploy", choices: ["accept", "decline"] })]);
  check("a request shows the status line wherever the turn's line is", !told() && !watch.on && text(note.innerHTML).includes("Answer"), note.className);
  agentEvents([E("approval.resolved", { request: "rs", decision: "accept" })]);
  scrolled(1);
  chip = null;
  agentEvents([E("turn.end", { turn: "t1", status: "completed" }), E("state", { state: "idle" })]);
  check("an idle agent's status line shows", !told() && !watch.on && text(note.innerHTML).startsWith("idle"), [note.className, text(note.innerHTML)]);
  chip = { chip: 3 };
  mount("claude", base);
  const left = watch;
  closeAgentView();
  check("closing the view stops the watch", left.on === null, left.on);
  delete col.querySelector;
  window.IntersectionObserver = IntersectionObserver = undefined;
}

// --- Up next: the backlog in the agent view ---------------------------------------
(async () => {
  const settings = STATE.settings, said = [], realToast = toast;
  toast = message => said.push(message);
  STATE.settings = { ...settings, efforts: { m1: ["low", "ultra"], m2: ["low", "high"] } };
  mount("codex", [E("state", { state: "idle" })], { model: "m2", effort: "high" });
  check("a session opens on its own effort", el("agv-effort").value === "high", el("agv-effort").innerHTML);
  await agentSwitchModel("m1");
  check("a model without the level puts it back to the default and says so",
    JSON.stringify(sent.splice(0)) === '[{"command":"set_model","model":"m1"},{"command":"set_effort","effort":null}]'
      && el("agv-effort").value === "" && said.join() === "One has no High effort, so the level is back on the default", [sent, said]);
  agentAct("effort", { value: "low" });
  sent.length = 0;
  await agentSwitchModel("m2");
  check("a model that takes the level keeps it", JSON.stringify(sent.splice(0)) === '[{"command":"set_model","model":"m2"}]'
    && el("agv-effort").value === "low", [sent, el("agv-effort").value]);
  said.length = 0;
  await agentSwitchModel("m3");
  check("a model that is not listed keeps the level", JSON.stringify(sent.splice(0)) === '[{"command":"set_model","model":"m3"}]'
    && AGENT_VIEW.effort === "low" && !said.length, [sent, AGENT_VIEW.effort, said]);
  STATE.settings.efforts.m3 = [];
  await agentSwitchModel("m3");
  check("a model listed without levels drops it",
    JSON.stringify(sent.splice(0)) === '[{"command":"set_model","model":"m3"},{"command":"set_effort","effort":null}]'
      && AGENT_VIEW.effort === "" && said.length === 1, [sent, AGENT_VIEW.effort, said]);
  toast = realToast;
  STATE.settings = settings;
  const box = el("agv-in");
  const settled = () => new Promise(done => setTimeout(done, 5));
  // An earlier view's backlog read may still run, and a second one waits for it.
  await settled();
  const posted = [];
  const toasts = [];
  let loads = 0;
  backlogPost = async payload => { posted.push(payload); return true; };
  loadBacklog = async subject => { loads += 1; BACKLOG_SUBJECT = subject; return ""; };
  toast = (said, undo) => toasts.push({ said, undo });
  const stack = () => el("agv-upnext").innerHTML;
  const later = shortcutLabel("queue");
  for (const agent of Object.keys(AGENT_SPECS)) {
    box.listeners = {};
    BACKLOG_DATA = null;
    const skill = AGENT_SPECS[agent].sigil + "check";
    const prompt = agent === "antigravity" ? "then check" : skill;
    mount(agent, [E("state", { state: "working" }), E("turn.start", { turn: "running" }),
      E("message", { turn: "running", role: "user", item: "u", text: prompt }),
      E("skills", { skills: agent === "antigravity" ? [] : [{ name: "check" }] })]);
    await settled();
    box.value = prompt;
    agentRenderSkills();
    agentFieldKey({ key: "Enter", metaKey: KEY_MAC, ctrlKey: !KEY_MAC, target: box, preventDefault() {} });
    await settled();
    check(`${agent} queues with ${later} even with skill suggestions open and a busy turn`,
      !el("agv-later").hidden && !sent.length && posted.pop()?.prompt === prompt && !box.value, [posted, box.value, sent]);
    const queuedPrompt = agent === "codex" ? "/check" : prompt;
    if (agent !== "antigravity") {
      const suffix = "réviser\u0085notes";
      check(agent + " preserves a trailing byte order mark before checking translation",
        !upnextFits({ at: 1001, prompt: { text: skill } }, { sent_at: 1000, prompt: queuedPrompt + "\ufeff" }));
      check(agent + " matches a translated Unicode skill in older sent records",
        upnextFits({ at: 1001, prompt: { text: AGENT_VIEW.spec.sigil + suffix } },
          { sent_at: 1000, prompt: (agent === "claude" ? "$" : "/") + suffix }));
    }
    BACKLOG_DATA = { items: [], sent: [{ id: "previous", prompt: queuedPrompt, sent_at: 1000 }] };
    upnextRefresh();
    check(`${agent} marks a sent prompt even when history arrived first`, all().includes("sent from Up next"), all());
    agentEvents([E("turn.end", { turn: "running", status: "completed" }), E("turn.start", { turn: "again" }),
      E("message", { turn: "again", role: "user", item: "u2", text: prompt })]);
    await settled();
    const receipt = agent === "claude" ? { message: "u2" } : { turn: "again" };
    const resent = { id: "previous", prompt: queuedPrompt, sent_at: 1002, ...receipt };
    BACKLOG_DATA.sent = [resent];
    upnextRefresh();
    const model = AGENT_VIEW.m;
    check(agent + " links the resend to the exact turn and redraws its label",
      upnextTurnOf(model, resent)?.id === "again" && !upnextFrom(model.turns[0]) && upnextFrom(model.turns[1])
      && /data-msg="u2"[^]*sent from Up next/.test(all()), all());
  }
  for (const agent of Object.keys(AGENT_SPECS)) {
    const taking = agentCommand;
    let answer;
    agentCommand = c => { sent.push(c); return new Promise(done => { answer = done; }); };
    v = mount(agent, []);
    sent.length = 0;
    box.value = "first ask";
    agentAct("send");
    check(`${agent} empties the message box as it sends`, box.value === "" && sent[0]?.command === "send", [box.value, sent]);
    box.value = "typed since";
    if (agent === "antigravity") {
      agentAct("send");
      check("antigravity keeps a message it cannot take while a turn starts", sent.length === 1 && box.value === "typed since", [box.value, sent]);
    }
    answer(false);
    await settled();
    check(`${agent} gives a refused message back ahead of what was typed since`, box.value === "first ask\n\ntyped since", box.value);
    v.sent = null;
    box.value = "left behind";
    agentAct("send");
    const from = v.session;
    AGENT_VIEW = { ...v, session: "elsewhere" };
    box.value = "another draft";
    answer(false);
    await settled();
    check(`${agent} keeps a refused message as the draft of the session it was for`,
      agentDrafts()[from] === "left behind" && box.value === "another draft", [agentDrafts(), box.value]);
    AGENT_VIEW = v;
    v.sent = null;
    box.value = "sent before leaving";
    agentAct("send");
    v = mount(agent, []);
    box.value = "";
    answer(false);
    await settled();
    check(`${agent} gives a refused message back to a view of its session opened since`,
      box.value === "sent before leaving", [agentDrafts(), box.value]);
    agentCommand = taking;
    box.value = "";
    agentKeepDraft();
  }
  {
    const said = (id, at) => ({ id, at, prompt: { id: "p" + id, text: "go on" } });
    const asked = (id, sent_at, more) => ({ id, prompt: "go on", sent_at, ...more });
    const paired = (turns, items) => {
      BACKLOG_DATA = { items: [], sent: items };
      return items.map(item => upnextTurnOf({ turns }, item)?.id || null).join();
    };
    const [t1, t2] = [said("t1", 1001), said("t2", 1011)];
    check("two sends of the same words each link their own turn", paired([t1, t2], [asked("b", 1010), asked("a", 1000)]) === "t2,t1");
    check("words that fit two turns link neither", paired([said("early", 997), t1], [asked("a", 1000)]) === "");
    check("two sends never share one turn", paired([t1], [asked("a", 1000), asked("b", 1001)]) === ",");
    check("a receipt keeps its turn from a send known only by its words",
      paired([t1, t2], [asked("a", 1000), asked("b", 1010, { turn: "t2" })]) === "t1,t2");
  }
  BACKLOG_DATA = null;
  loads = 0;
  SEQ = 0;
  box.listeners = {};
  v = mount("claude", [E("state", { state: "working" }), E("turn.start", { turn: "b1" }),
    E("message", { turn: "b1", item: "ub1", role: "user", text: "first ask" }),
    E("turn.end", { turn: "b1", status: "completed" }), E("state", { state: "idle" })]);
  check("the view reads its backlog when it mounts", loads === 1 && BACKLOG_SUBJECT === "pr-431", loads);
  BACKLOG_DATA = { items: [{ id: "a", prompt: "update the docs" }, { id: "b", prompt: "run /check" }, { id: "c", prompt: "<b>rebase</b>" }],
    sent: [{ id: "s", prompt: "first ask", sent_at: 1001 }], held: false, sends_at: null };
  upnextRefresh();
  check("the backlog shows in Up next, the top prompt in full with Send now at rest",
    !el("agv-upnext").hidden && text(stack()).startsWith("Up next 3 Sent (1) Hold") && stack().includes('data-agact="up-now" data-id="a"')
    && stack().includes(">update the docs</div>") && !stack().includes("After this turn"), text(stack()));
  check("the rest fold to one row that names them, escaped", text(stack()).includes("2 more run /check · &lt;b&gt;rebase&lt;/b&gt;")
    && !stack().includes('data-up="b"'), text(stack()));
  check("Later sits beside Send, and the hint names its key", !el("agv-later").hidden
    && el("agv-hint").textContent === `↩ send · ${later} later · ⇧↩ new line`, el("agv-hint").textContent);
  check("the toolbar's backlog button gives way to the stack", el("pv-backlog-toggle").classList.contains("inagent"),
    el("pv-backlog-toggle").className);
  agentAct("up-open");
  check("opened, every prompt has its place and its moves", ["a", "b", "c"].every(id => stack().includes(`data-up="${id}"`))
    && stack().includes('data-delta="-1" title="Move it up" aria-label="Move it up" disabled')
    && stack().includes('data-agact="up-now" data-id="b"'), text(stack()));

  box.value = "  then push  ";
  agentFieldKey({ key: "Enter", metaKey: KEY_MAC, ctrlKey: !KEY_MAC, target: box, preventDefault() {} });
  await settled();
  check(`${later} adds the message box's text to the end of the backlog and empties the box`,
    JSON.stringify(posted.pop()) === '{"action":"add","prompt":"then push"}' && box.value === "", posted);
  box.value = "";
  agentAct("later");
  await settled();
  check("Later with an empty box adds nothing", !posted.length, posted);
  backlogPost = async payload => { posted.push(payload); box.value += " and more"; return true; };
  box.value = "first";
  agentAct("later");
  await settled();
  check("what is typed while Later saves stays in the box", posted.pop().prompt === "first" && box.value === "first and more", box.value);
  backlogPost = async payload => { posted.push(payload); return true; };
  const queued = BACKLOG_DATA;
  BACKLOG_DATA = { ...queued, items: [{ id: "f", prompt: "read /a/notes.txt" }], sent: [{ id: "g", prompt: "see /a/notes.txt", sent_at: 1001 }] };
  v.upSent = true;
  upnextRefresh();
  check("a file in a queued or sent prompt shows as a chip", stack().split('data-file="/a/notes.txt"').length === 3, stack());
  BACKLOG_DATA = queued;
  v.upSent = false;
  upnextRefresh();
  const holdFor = box.holdFor;
  let landed = null;
  box.holdFor = (button, go) => { landed = button === el("agv-later") ? go : null; return true; };
  box.value = "look at this";
  agentAct("later");
  await settled();
  check("Later waits for a file on its way, with the text left in the box", !!landed && !posted.length && box.value === "look at this", posted);
  box.holdFor = holdFor;
  landed();
  await settled();
  check("and adds the prompt once the file has landed",
    JSON.stringify(posted.pop()) === '{"action":"add","prompt":"look at this"}' && box.value === "", posted);

  agentAct("up-now", { id: "c" });
  await settled();
  check("Send now on a lower prompt moves it to the top, then sends it",
    JSON.stringify(posted.splice(0)) === '[{"action":"move","id":"c","delta":-2},{"action":"run","id":"c"}]', posted);
  agentAct("up-remove", { id: "b" });
  await settled();
  check("Remove takes it out at once and offers Undo", JSON.stringify(posted.pop()) === '{"action":"remove","id":"b"}'
    && toasts.at(-1).said === "Removed “run /check”" && !!toasts.at(-1).undo, toasts);
  toasts.at(-1).undo();
  check("Undo puts it back where it was", JSON.stringify(posted.pop()) === '{"action":"add","prompt":"run /check","at":1}', posted);

  BACKLOG_DATA.sends_at = Date.now() / 1000 + 4;
  upnextRefresh();
  check("after a turn the top prompt counts down, with Not now and Send now",
    /class="upr q cd" data-up="a"/.test(stack()) && stack().includes("data-upleft") && text(stack()).includes("Not now Send now"), text(stack()));
  agentAct("up-skip");
  check("Not now stops this turn's wait", JSON.stringify(posted.pop()) === '{"action":"skip"}', posted);
  agentAct("up-edit", { id: "a" });
  check("editing the top prompt stops its wait, so it never goes half changed",
    JSON.stringify(posted.pop()) === '{"action":"skip"}' && v.upEdit === "a" && stack().includes("data-upedit"), posted);
  upnextSave(v, "  update docs/sync.md  ");
  await settled();
  check("a saved edit keeps the prompt's place", JSON.stringify(posted.pop()) === '{"action":"edit","id":"a","prompt":"update docs/sync.md"}' && !v.upEdit, posted);
  // The stand-in DOM parses no HTML, so the edit field is built from the row as drawn.
  let drawn = "", field = null;
  el("agv-upnext").querySelector = sel => {
    if (sel !== "[data-upedit]") return null;
    if (drawn !== stack()) {
      drawn = stack();
      const row = /data-up="(\w+)"><span class="grip"><\/span>.*?data-upedit[^>]*>([^<]*)</.exec(drawn);
      field = row && Object.assign(document.createElement("textarea"), { value: row[2], closest: () => ({ dataset: { up: row[1] } }) });
    }
    return field;
  };
  const editField = () => el("agv-upnext").querySelector("[data-upedit]");
  agentAct("up-edit", { id: "a" });
  editField().value = "update docs/api.md";
  agentAct("up-edit", { id: "b" });
  await settled();
  check("opening a second row saves the first under its own id",
    JSON.stringify(posted.splice(0)) === '[{"action":"edit","id":"a","prompt":"update docs/api.md"}]' && v.upEdit === "b", posted);
  agentAct("up-save");
  await settled();
  check("and saves the second with its own text", JSON.stringify(posted.splice(0)) === '[{"action":"edit","id":"b","prompt":"run /check"}]', posted);
  const stored = backlogPost;
  backlogPost = async payload => { posted.push(payload); return false; };
  agentAct("up-edit", { id: "a" });
  editField().value = "typed while the board restarts";
  agentAct("up-save");
  upnextRefresh();
  await settled();
  agentAct("up-edit", { id: "b" });
  await settled();
  check("a save that fails keeps the field open with its text, also when another row is clicked",
    posted.splice(0).length === 2 && v.upEdit === "a" && editField().value === "typed while the board restarts", [v.upEdit, stack()]);
  backlogPost = stored;
  agentAct("up-cancel");
  agentAct("up-edit", { id: "a" });
  let arrive = null;
  editField().holdFor = (button, go) => { arrive = go; return true; };
  agentAct("up-save");
  await settled();
  check("saving an edit waits for a file on its way", !!arrive && !posted.length && v.upEdit === "a", posted);
  editField().holdFor = () => false;
  editField().value = "see /a/shot.png";
  arrive();
  await settled();
  check("and saves it once the file landed", JSON.stringify(posted.splice(0)) === '[{"action":"edit","id":"a","prompt":"see /a/shot.png"}]' && !v.upEdit, posted);
  agentAct("up-edit", { id: "a" });
  BACKLOG_DATA.sends_at = Date.now() / 1000 + 4;
  upnextRefresh();
  check("a turn that ends during the edit has its wait stopped too",
    JSON.stringify(posted.splice(0)) === '[{"action":"skip"}]' && !BACKLOG_DATA.sends_at && v.upEdit === "a", posted);
  agentAct("up-cancel");
  agentAct("up-edit", { id: "b" });
  BACKLOG_DATA.sends_at = Date.now() / 1000 + 4;
  upnextRefresh();
  check("editing a lower prompt stops the wait too, since the countdown hides during any edit",
    JSON.stringify(posted.splice(0)) === '[{"action":"skip"}]' && !BACKLOG_DATA.sends_at && v.upEdit === "b", posted);
  upnextSave(v, "   ");
  await settled();
  check("an edit emptied removes the prompt, with Undo", JSON.stringify(posted.pop()) === '{"action":"remove","id":"b"}', posted);
  agentEvents([E("state", { state: "working" })]);
  check("a busy agent shows no countdown, and the backlog waits after this turn",
    !/upr q cd/.test(stack()) && text(stack()).includes("After this turn 1 update the docs")
    && el("agv-hint").textContent === `Sent at Claude's next step · ${later} after this turn`, text(stack()));

  agentAct("up-hold");
  check("Hold stores the hold", JSON.stringify(posted.pop()) === '{"action":"hold","held":true}', posted);
  BACKLOG_DATA.held = true;
  upnextRefresh();
  check("a held backlog says nothing goes by itself", text(stack()).includes("Held. Nothing goes until you send it")
    && stack().includes('aria-pressed="true"'), text(stack()));

  agentEvents([E("queued", { messages: [{ item: "q1", text: "log the peer" }] })]);
  check("Claude's own queue comes first, apart from the backlog",
    text(stack()).includes("Up next 4 Held. Nothing goes until you send it Sent (1) Hold At Claude's next step ↳ log the peer After this turn ×"), text(stack()));
  sent.length = 0;
  agentAct("up-later", { item: "q1" });
  await settled();
  check("After this turn moves Claude's message to the backlog, then takes it back from Claude",
    JSON.stringify(posted.pop()) === '{"action":"add","prompt":"log the peer"}' && JSON.stringify(sent) === '[{"command":"unqueue","item":"q1"}]', sent);
  check("and keeps it there", !posted.length, posted);
  const command = agentCommand, kept = BACKLOG_DATA;
  agentCommand = async () => false;
  backlogPost = async payload => {
    posted.push(payload);
    if (payload.action === "add") BACKLOG_DATA = { ...kept, items: [...kept.items, { id: "n", prompt: payload.prompt }] };
    return true;
  };
  agentAct("up-later", { item: "q1" });
  await settled();
  check("a message Claude already took leaves no copy in the backlog",
    JSON.stringify(posted.splice(0)) === '[{"action":"add","prompt":"log the peer"},{"action":"remove","id":"n"}]', posted);
  agentCommand = command;
  backlogPost = stored;
  BACKLOG_DATA = kept;

  agentAct("up-sent");
  check("Sent lists what went, with the turn it started and Put back",
    stack().includes('data-agact="up-turn" data-key="b1"') && text(stack()).includes("✓ first ask Put back Turn 1"), text(stack()));
  check("and the message that started that turn says it came from Up next", all().includes('<div class="from"><span>sent from Up next</span></div>'), all());
  agentAct("up-restore", { id: "s" });
  check("Put back sends it to the top again", JSON.stringify(posted.pop()) === '{"action":"restore","id":"s"}', posted);

  loads = 0;
  agentEvents([E("turn.start", { turn: "b2" }), E("turn.end", { turn: "b2", status: "completed" })]);
  check("a turn starting or ending reads the backlog again, for what the board sent", loads === 1, loads);

  posted.length = 0;
  loads = 0;
  box.listeners = {};
  mount("claude", [], { session: "rocket-pr-431-converge" });
  box.value = "for the converge run";
  agentFieldKey({ key: "Enter", metaKey: KEY_MAC, ctrlKey: !KEY_MAC, target: box, preventDefault() {} });
  await settled();
  check("another session of the PR view shows no stack and no Later, and its shortcut queues nothing",
    el("agv-later").hidden && el("agv-upnext").hidden && !loads && !posted.length
    && !el("pv-backlog-toggle").classList.contains("inagent"), posted);

  BACKLOG_DATA = null;
  loads = 0;
  let why = "the backlog could not be read (409)";
  loadBacklog = async subject => {
    loads += 1;
    BACKLOG_SUBJECT = subject;
    if (!why) BACKLOG_DATA = { items: [{ id: "a", prompt: "update the docs" }], sent: [], held: false, sends_at: null };
    return why;
  };
  box.listeners = {};
  mount("claude", []);
  await settled();
  check("a backlog that cannot be read says why in Up next, after one read",
    !el("agv-upnext").hidden && text(stack()) === `Up next ${why}` && loads === 1, [loads, text(stack())]);
  why = "";
  labelBacklogToggle();
  await settled();
  check("and the next poll reads it again", loads === 2 && text(stack()).startsWith("Up next 1 Hold"), [loads, text(stack())]);

  BACKLOG_DATA = null;
  const before = PRVIEW;
  PRVIEW = "work:nocard";
  box.listeners = {};
  mount("claude", []);
  check("a session with no card keeps no backlog, so there is no Later and no stack",
    el("agv-later").hidden && el("agv-upnext").hidden, el("agv-later").hidden);
  PRVIEW = before;
  mount("antigravity", [], { model: "antigravity:neon", models: agentModels("antigravity", "antigravity:neon") });
  const googleView = el("pv-term").innerHTML;
  check("Google fixes the model and hides permission modes", googleView.includes('id="agv-model" disabled')
    && googleView.includes("Gemini 4 Neon") && googleView.includes('class="composechip" hidden'));

  // --- a pull request nothing runs for -----------------------------------------
  let review = {}, saved = null, started = null, reply = { ok: true, session: "rocket-pr-431", view: "agent", agent: "claude", mode: {} };
  const asked = [], answer = body => ({ ok: !!body && !body.error, json: async () => body || {} });
  fetch = async (url, opts) => {
    asked.push(String(url));
    if (url.startsWith("/api/resumable")) return answer(review);
    if (url.startsWith("/api/saved")) return answer(saved);
    if (url === "/api/session") { started = JSON.parse(opts.body); return answer(reply); }
    return answer({ sessions: [] });
  };
  el("pv-term").isConnected = true;
  renderPRView = showPRTab = () => {};
  STATE.settings.models.push({ id: "codex", label: "Codex default", agent: "codex" });
  let shows = "agent";
  agentViewOn = () => shows === "agent";
  prByNumber = () => ({ number: 431, branch: "fix/header-retry", worktree: "/w" });
  const note = () => text(el("agv-note").innerHTML);
  const shut = async () => { closeTerminal(); AGENT_SESSIONS = {}; started = null; asked.length = 0; box.value = ""; await showNoSession(); };
  const modes = { claude: { permission_mode: "plan" }, codex: {} };

  review = { modes, resumable: { main: 90000, review: 260000 } };
  const told = [["message", { turn: "t1", item: "u1", role: "user", text: "Why does it stall?" }],
    ["message", { turn: "t1", item: "m1", role: "assistant", text: "The timer starts too late." }],
    ["turn.end", { turn: "t1", status: "completed" }], ["state", { state: "exited" }]];
  SEQ = 0;
  STATE.settings.efforts = { opus: ["low", "high"], "claude-opus-5-5": ["low", "high"], haiku: ["low"], codex: ["low", "ultra"] };
  STATE.settings.effort_defaults = { opus: "low", haiku: "low" };
  Object.assign(STATE.settings, { model: "opus", effort: "high" });
  const levels = id => (el(`${id}-chip`).hidden ? "hidden" : `${text(el(id).innerHTML)} = ${el(id).value || "none"}`);
  saved = { agent: "claude", session: "rocket-pr-431", model: "claude-opus-5-5", effort: "high", mode: {}, events: told.map(([type, f]) => E(type, f)) };
  const showLatest = agentShowLatest;
  let opened = null;
  agentShowLatest = () => { opened = text(open()); showLatest(); };
  await shut();
  agentShowLatest = showLatest;
  check("a saved conversation opens at its last report too", !!opened && opened.includes("The timer starts too late."), opened);
  check("the newest saved conversation is asked for, and nothing is started",
    asked.some(u => u.includes("/api/saved?") && u.includes("kind=main") && !u.includes("cols")) && !started, asked);
  check("an old conversation shows in full, marked as not running",
    text(open()).includes("The timer starts too late.") && note().startsWith("not running Last written 1d") && note().includes("New conversation"), [note(), text(open())]);
  check("its composer says sending brings the agent back", box.placeholder === "Continue the conversation. Sending brings Claude back.", box.placeholder);
  check("it shows the effort it ran at", levels("agv-effort") === "Default Low High = high", levels("agv-effort"));
  agentAct("effort", { value: "low" });
  agentAct("mode", { value: "acceptEdits" });
  box.value = "go on";
  agentAct("send");
  check("a message waits in Up next while the agent starts", text(stack()).includes("Once Claude runs ↳ go on") && note().startsWith("starting Bringing Claude back") && !text(open()).includes("exited"), [note(), text(stack())]);
  box.value = "and more";
  agentAct("send");
  check("a second message waits in the composer until then", box.value === "and more", box.value);
  await settled();
  check("the message continues that conversation in the mode and effort picked",
    started.action === "open" && started.text === "go on" && started.effort === "low" && started.mode.permission_mode === "acceptEdits" && !started.model && !started.new && started.resume === true, started);
  agentEvents([...saved.events, E("state", { state: "starting" }), E("queued", { messages: [{ item: null, text: "go on" }] })]);
  const times = () => (text(open()) + text(stack())).split("go on").length - 1;
  check("the session's own view takes over and shows the message once", !AGENT_VIEW.rest && text(stack()).includes("Once Claude runs ↳ go on") && times() === 1, [text(open()), text(stack())]);
  agentEvents([E("turn.start", { turn: "t2" }), E("message", { turn: "t2", item: "u2", role: "user", text: "go on" })]);
  check("then as its turn's prompt", !text(stack()).includes("Once Claude runs") && AGENT_VIEW.m.turns.at(-1).prompt.text === "go on", text(stack()));

  const recorded = saved;
  saved = { ...recorded, model: "opus", effort: null };
  await shut();
  check("a saved conversation without a recorded effort names no level", levels("agv-effort") === "Default Low High = none", levels("agv-effort"));
  agentAct("model", { value: "haiku" });
  check("nor does it on another model", levels("agv-effort") === "Default Low = none", levels("agv-effort"));
  agentAct("effort", { value: "low" });
  agentAct("effort", { value: "" });
  check("nor once a pick is cleared", levels("agv-effort") === "Default Low = none", levels("agv-effort"));
  saved = recorded;

  review = { modes, resumable: { main: 260000, converge: 90000 } };
  reply = { error: "the worktree is busy" };
  await shut();
  box.value = "go on";
  agentAct("send");
  await settled();
  check("the newest kind is the one brought back, with no effort nobody picked", started.action === "reopen-converge" && !("effort" in started), started);
  agentAct("model", { value: "fable" });
  box.value = "go on";
  agentAct("send");
  await settled();
  check("a model that is not listed keeps the effort it ran at", started.model === "fable" && !("effort" in started)
    && AGENT_VIEW.effort === "high", [started, AGENT_VIEW.effort]);
  agentAct("model", { value: "haiku" });
  box.value = "go on";
  agentAct("send");
  await settled();
  check("a model without the effort it ran at asks for the default one", started.model === "haiku" && started.effort === ""
    && levels("agv-effort") === "Default Low = none", [started, levels("agv-effort")]);
  check("a refused start gives the message back", box.value === "go on" && note().startsWith("not running") && !text(open()).includes("go on"), [box.value, note()]);

  agentAct("rest-new");
  check("a new conversation starts from an empty view with a way back", text(open()).includes("Nothing is running on #431") && note().includes("Back to the last conversation"), note());
  box.value = "from scratch";
  agentAct("send");
  await settled();
  check("and replaces the old one", started.action === "open" && started.new === true && !started.resume && started.text === "from scratch", started);

  const retries = () => note().includes("Saved conversations could not be read. Try again") && !note().includes("Back to the last conversation");
  saved = null;
  await shut();
  check("a conversation that cannot be read offers to try again, not to go back", retries(), note());
  review = null;
  await shut();
  check("so does a failed read of what is saved", retries(), note());

  review = { modes };
  await shut();
  check("a session that never ran says where its first message starts it",
    note() === "not started Sending starts Claude in fix/header-retry 's worktree." && !started, note());
  check("it opens on the permission mode the board starts sessions in", el("agv-mode").value === "plan", el("agv-mode").value);
  check("a new session offers the default model's levels and names the board's default", levels("agv-effort") === "Default · High Low High = none", levels("agv-effort"));
  const mark = el("agv-model").previousElementSibling = document.createElement("span");
  box.value = "keep this draft";
  agentAct("mode", { value: "acceptEdits" });
  STATE.settings.model = "codex";
  renderModels();
  check("a new default changes the agent and permissions without losing the draft",
    note().includes("Sending starts Codex") && el("agv-mode").value === "on-request|workspace-write"
    && mark.outerHTML.includes('class="plogo codex') && box.value === "keep this draft" && box.placeholder.includes("$ for a skill"), note());
  STATE.settings.model = "codex:gpt-unlisted";
  renderModels();
  check("a Codex default missing from the model list still starts Codex",
    note().includes("Sending starts Codex") && box.placeholder.includes("$ for a skill"), [note(), box.placeholder]);
  STATE.settings.model = "opus";
  renderModels();
  check("switching back restores the starting mode", el("agv-mode").value === "plan", el("agv-mode").value);
  const modelPicker = el("agv-model");
  document.byId.set("agv-model", null);
  STATE.settings.model = "codex";
  let refreshError = null;
  try { renderModels(); } catch (error) { refreshError = error; }
  check("a starter whose markup is gone is left alone", !refreshError && AGENT_VIEW.agent === "claude", refreshError);
  document.byId.set("agv-model", modelPicker);
  STATE.settings.model = "opus";
  renderModels();
  agentAct("effort", { value: "high" });
  const toastBefore = toast;
  said.length = 0;
  toast = message => said.push(message);
  agentAct("model", { value: "fable" });
  check("a model that is not listed keeps the level picked and shows it", levels("agv-effort") === "Default High = high" && !said.length, [levels("agv-effort"), said]);
  agentAct("model", { value: "codex" });
  toast = toastBefore;
  check("picking a Codex model makes it Codex's view", AGENT_VIEW.agent === "codex" && note().includes("Sending starts Codex"), note());
  check("and drops the level Codex lacks and says so", levels("agv-effort") === "Default Low Ultra = none" && said.length === 1 && said[0].includes("has no High effort"), [levels("agv-effort"), said]);
  agentAct("effort", { value: "ultra" });
  box.value = "have a look";
  agentAct("send");
  await settled();
  check("the pick goes along with the first message", started.model === "codex" && started.effort === "ultra" && started.text === "have a look" && !started.mode && !("new" in started), started);

  review = { modes, resumable: { main: 600 } };
  reply = { ok: true, session: "rocket-pr-431", view: "agent", agent: "claude", mode: {} };
  PRVIEW_REVIVED = null;
  await shut();
  check("recent work is still brought back on its own", started && started.action === "open" && !started.text && !asked.some(u => u.startsWith("/api/saved")), [started, asked]);

  PRVIEW_REVIVED = null;
  prByNumber = () => ({ number: 431, state: "MERGED" });
  saved = { agent: "claude", session: "rocket-pr-431", mode: {}, events: [] };
  await shut();
  check("reading a recent merged conversation waits for a reply before restoring the worktree",
    !started && asked.some(u => u.startsWith("/api/saved")), [started, asked]);

  shows = "terminal";
  let written = "", disposed = 0, pressed = null;
  Terminal = class {
    constructor(options) { this.options = options; this.cols = 91; this.parser = { registerOscHandler() {} }; }
    registerLinkProvider() {}
    open() {}
    write(data) { written += data; }
    dispose() { disposed++; }
    attachCustomKeyEventHandler(fn) { pressed = fn; }
  };
  FONTS_READY = true;
  review = { modes, resumable: { converge: 90000 } };
  saved = { agent: "codex", text: "the saved words" };
  reply = { error: "no" };
  await shut();
  check("a terminal shows the saved conversation at its own width, read-only and without starting it",
    asked.some(u => u.includes("kind=converge") && u.includes("cols=91")) && written.startsWith("the saved words") && TERM.options.disableStdin && !started, [asked, written]);
  const strip = el("rest-bar").innerHTML;
  check("the line under it says how old it is and which agent goes on", text(strip).startsWith("not running Last written 1d") && strip.includes("Brings Codex back"), strip);
  pressed({ type: "keydown", key: "Enter" });
  await settled();
  check("Enter carries it on", started.action === "reopen-converge" && started.resume === true && !("text" in started), started);
  check("a refusal leaves it to be pressed again", !el("rest-go").disabled);
  review = { modes, resumable: { converge: 90000 } };
  saved = { agent: "antigravity", session: "rocket-pr-431-converge", model: "antigravity:neon", effort: null, mode: {}, events: told.map(([type, f]) => E(type, f)) };
  written = "";
  await shut();
  check("a saved conversation answered with events opens in the agent view instead of a blank terminal",
    asked.some(u => u.includes("kind=converge") && u.includes("cols=91")) && !TERM && !written
    && text(open()).includes("The timer starts too late.") && note().startsWith("not running"), [asked, written, note()]);
  saved = null;
  const card = () => el("pv-term").innerHTML;
  await shut();
  check("a conversation that cannot be read leaves the start card", disposed >= 2 && !TERM && card().includes("Start a session on #431"), disposed);
  const cardRetries = () => card().includes("Saved conversations could not be read") && card().includes(">Try again</button>") && !card().includes(">Back</button>");
  check("which says so and offers to try again", cardRetries(), card());

  // Each card leaves its listeners on the stand-in's elements, where the next one's would join them.
  const dropCard = () => { for (const id of ["start-text", "start-go", "start-cmd-x", "start-model", "start-effort"]) el(id).listeners = {}; };
  el("start-go").click();
  await settled();
  check("that card starts a new conversation, not the unread one", started.action === "open" && started.new === true, started);
  dropCard();
  review = null;
  await shut();
  check("a failed read of what is saved offers to try again too", cardRetries(), card());
  el("start-go").click();
  await settled();
  check("so does the card after a failed read of what is saved", started.action === "open" && started.new === true, started);

  dropCard();
  review = { modes };
  reply = { error: "no" };
  await shut();
  check("an empty card gives way to a session started elsewhere", !sessionBoxInUse());
  check("a terminal session starts from a card", card().includes("Start a session on #431") && el("start-word").textContent === "Start Claude" && el("start-mode").value === "plan", el("start-word").textContent);
  STATE.skills = { claude: [{ name: "check", kind: "skill" }] };
  const first = el("start-text");
  first.isConnected = true;
  first.value = "/check the diff";
  let undoFrom = null;
  first.dropHistory = () => { undoFrom = first.value; };
  first.dispatchEvent({ type: "input" });
  check("a card with a message in it does not", sessionBoxInUse());
  check("a command typed out becomes the tag", first.value === "the diff" && el("start-cmd-name").textContent === "/check" && !el("start-cmd").hidden, first.value);
  check("and no undo puts it back beside the tag", undoFrom === "the diff", undoFrom);
  const backspace = atStart => {
    first.atStart = () => atStart;
    first.dispatchEvent({ type: "keydown", key: "Backspace", preventDefault() {} });
    return el("start-cmd").hidden;
  };
  const tagGone = [backspace(false), backspace(true)];
  check("Backspace removes the tag only at the very start of the message", tagGone.join() === "false,true" && first.value === "the diff", tagGone);
  first.value = "/check the diff";
  first.dispatchEvent({ type: "input" });
  let fileLanded = null;
  first.holdFor = (button, go) => { fileLanded = button === el("start-word") ? go : null; return true; };
  started = null;
  el("start-go").click();
  await settled();
  check("Start waits for a file on its way", !!fileLanded && !started, started);
  first.holdFor = () => false;
  fileLanded();
  await settled();
  check("the card sends the command, the message and nothing unpicked", started.text === "/check the diff" && !started.model && !started.mode && !("effort" in started), started);
  check("a refused start leaves the card as it was", first.value === "the diff" && !el("start-go").disabled, first.value);
  // The stand-in DOM leaves the options in the card's markup.
  const picker = el("start-model");
  const menu = card().split('id="start-model"')[1].split("</select>")[0];
  picker.options = Array.from(menu.matchAll(/<option value="([^"]*)"[^>]*>([^<]*)<\/option>/g),
    ([, value, textContent]) => ({ value, textContent }));
  const pick = value => {
    picker.value = value;
    picker.dispatchEvent({ type: "change", target: picker });
  };
  pick("opus");
  const opus = STATE.settings.models.find(m => m.id === "opus");
  opus.label = "Opus 5.6";
  renderModels();
  check("a fuller name updates the selected model and Default without changing the pick",
    picker.value === "opus" && picker.options.find(o => o.value === picker.value)?.textContent === "Opus 5.6"
    && picker.options[0].textContent === "Default · Opus 5.6", picker.options);
  STATE.settings.model = "codex";
  renderModels();
  check("an explicit pick stays with Claude when Default changes to Codex",
    picker.value === "opus" && el("start-word").textContent === "Start Claude"
    && picker.options[0].textContent === "Default · Codex default", picker.options);
  STATE.settings.model = "opus";
  renderModels();
  pick("");
  el("start-mode").dispatchEvent({ type: "change", target: { value: "acceptEdits" } });
  STATE.settings.model = "codex";
  renderModels();
  check("the default updates the button, command and permissions together",
    picker.value === "" && el("start-word").textContent === "Start Codex" && el("start-cmd-name").textContent === "$check"
    && el("start-mode").value === "on-request|workspace-write", el("start-word").textContent);
  el("start-go").click();
  await settled();
  check("the first message uses the new agent's prefix and drops the previous mode",
    started.text === "$check the diff" && !started.model && !started.mode, started);
  STATE.settings.model = "";
  renderModels();
  check("clearing the default restores the plain label and Claude",
    picker.options[0].textContent === "Default" && el("start-word").textContent === "Start Claude", picker.options);
  pick("codex");
  check("a Codex model renames the card's button", el("start-word").textContent === "Start Codex" && el("start-cmd-name").textContent === "$check", el("start-word").textContent);
  check("the card offers that model's levels", levels("start-effort") === "Default Low Ultra = none", levels("start-effort"));
  el("start-effort").dispatchEvent({ type: "change", target: { value: "ultra" } });
  first.value = "";
  el("start-cmd-x").click();
  el("start-go").click();
  await settled();
  check("an empty start types nothing", !("text" in started) && started.model === "codex" && started.effort === "ultra", started);
})();
