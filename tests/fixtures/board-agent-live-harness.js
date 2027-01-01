// The agent view wired to the board, run by `tests/board-agent-view-test.sh` against the page's
// scripts without the fixture. Each check prints `ok <name>` or `FAIL <name>: <detail>`.
const check = (name, ok, detail) => console.log(ok ? `ok ${name}` : `FAIL ${name}: ${detail === undefined ? "" : JSON.stringify(detail)}`);
const later = ms => new Promise(done => setTimeout(done, ms));

const streams = [];
// Off while a check holds back the board's end-of-history marker.
let AUTO_READY = true;
EventSource = class {
  constructor(url) { this.url = url; this.readyState = 1; this.listeners = {}; streams.push(this); }
  addEventListener(type, fn) {
    this.listeners[type] = fn;
    if (type === "ready" && AUTO_READY) queueMicrotask(fn);
  }
  close() { this.readyState = 2; }
};
EventSource.CLOSED = 2;
const posts = [];
const gets = [];
let finishBacklog;
let backlogReply = new Promise(resolve => { finishBacklog = resolve; });
let answer = { ok: true, status: 200, body: { ok: true, result: null } };
fetch = async (url, opts) => {
  if (url === "/api/backlog?subject=pr-7") return { ok: true, json: () => backlogReply };
  if (/^\/api\/agent\/(output|earlier)/.test(url)) gets.push(url);
  else posts.push([url, JSON.parse(opts.body)]);
  const given = await answer;
  if (given instanceof Error) throw given;
  return { ok: given.ok, status: given.status, json: async () => given.body };
};
const toasts = [];
toast = (text, undo, bad) => toasts.push([text, !!bad]);
const saved = [];
setBoardSetting = (key, value) => saved.push([key, value]);

STATE = makeFixture(false);
for (const [, id] of FRONT_VIEWS) el(id).hidden = id !== "prview";
let SEQ = 0;
const E = (type, fields = {}) => Object.assign({ seq: ++SEQ, at: 1000 + SEQ, session: "rocket-pr-7", type }, fields);
const deliver = (stream, ...events) => events.forEach(ev => stream.onmessage({ data: JSON.stringify(ev) }));
let draws = 0;
const drawEvents = agentEvents;
agentEvents = (...args) => { draws++; drawEvents(...args); };

(async () => {
  // --- the setting ------------------------------------------------------------
  STATE.settings.session_view = "terminal";
  check("the agent view is off while Settings chooses the terminal", !agentViewOn(), STATE.settings);
  const row = settingsSections().find(x => x.id === "sessions").rows.join("");
  check("Settings shows the session view as a choice of two", row.includes('data-key="session_view" data-value="terminal"')
    && row.includes('data-key="session_view" data-value="agent"') && row.includes("Agent view"), row);
  settingsAction({ dataset: { settings: "pick", key: "session_view", value: "agent" } });
  check("picking the agent view saves it with the board", JSON.stringify(saved) === '[["session_view","agent"]]', saved);
  STATE.settings.session_view = "agent";
  check("the agent view is on once Settings chooses it", agentViewOn() && settingsNow().session_view === "agent", settingsNow());

  // --- a terminal session moves to the agent view once the board drives it -------
  PRVIEW = "7";
  TERM_SESSION = "rocket-pr-7";
  AUTO_READY = false;
  setAgentSessions({ "rocket-pr-7": { view: "agent", agent: "codex", model: "codex:gpt-6-luna",
    mode: { approval_policy: "never", sandbox: "danger-full-access" } } });
  const first = streams[0];
  check("a driven session mounts the agent view and follows its events from the start",
    AGENT_VIEW && AGENT_VIEW.session === "rocket-pr-7" && AGENT_VIEW.agent === "codex" && !TERM_SESSION
    && streams.length === 1 && first.url === "/api/agent?session=rocket-pr-7&after=0&recent=1", [streams.map(s => s.url), TERM_SESSION]);
  // The fixture's board offers Claude's models only, so the session's own model is added.
  check("the view offers the agent's default and the session's model, never the other agent's",
    JSON.stringify(AGENT_VIEW.models.map(m => m[0])) === '["","codex:gpt-6-luna"]' && AGENT_VIEW.mode === "never|danger-full-access",
    [AGENT_VIEW.models, AGENT_VIEW.mode]);
  PR_TAB = "checks";
  check("the view's keys go quiet while another tab of the PR view is shown", !agentViewLive(), PR_TAB);
  PR_TAB = "session";
  check("and answer again on the Session tab", agentViewLive(), PR_TAB);
  mountTerminal("rocket-pr-7", true);
  check("opening the session again keeps its stream", streams.length === 1 && first.readyState === 1, streams.length);

  const pane = el("pv-term");
  const tx = el("agv-tx");
  draws = 0;
  deliver(first, E("state", { state: "idle" }), E("skills", { skills: [{ name: "release-notes", description: "Draft release notes", kind: "skill" }] }),
    E("turn.start", { turn: "t1" }));
  await later(5);
  deliver(first, E("message", { turn: "t1", item: "u1", role: "user", text: "Rename the flag" }),
    E("message.delta", { turn: "t1", item: "m1", text: "On it" }));
  await later(5);
  check("a new view's history is held and its transcript hidden until the board says it is all sent",
    draws === 0 && !AGENT_VIEW.events.length && pane.classList.contains("loading"), [draws, pane.className]);
  tx.scrollHeight = 900;
  first.listeners.ready();
  check("the held history is drawn once on the board's ready, shown at its end",
    draws === 1 && AGENT_VIEW.events.length === 5 && !pane.classList.contains("loading") && tx.scrollTop === 900,
    [draws, AGENT_VIEW.events.length, pane.className, tx.scrollTop]);
  const labelled = () => el("agv-col").innerHTML.includes("sent from Up next");
  check("history arrives before the backlog GET", !labelled());
  let finishAgain;
  const secondRead = new Promise(resolve => { finishAgain = resolve; });
  upnextLoad();
  backlogReply = secondRead;
  finishBacklog({ items: [], sent: [{ id: "q", turn: "t1", prompt: "Rename the flag", sent_at: 1003 }] });
  await later(5);
  check("the late backlog GET labels the visible turn even during a follow-up GET", labelled() && UPNEXT_LOADING, el("agv-col").innerHTML);
  finishAgain(BACKLOG_DATA);
  await later(5);
  AUTO_READY = true;
  el("agv-in").value = "$re";
  agentRenderSkills();
  check("the composer offers the skills the session's stream lists", !el("agv-skills").hidden
    && el("agv-skills").innerHTML.includes("$release-notes") && el("agv-skills").innerHTML.includes("Draft release notes"), el("agv-skills").innerHTML);
  el("agv-in").value = "";
  deliver(first, E("message.delta", { turn: "t1", item: "m1", text: "." }));
  await later(5);

  // --- every command goes to the board ------------------------------------------
  posts.length = 0;
  const body = () => posts[posts.length - 1][1];
  AGENT_VIEW.m.state = "idle";
  agentSubmit("Rename it to --fast");
  agentAct("interrupt");
  check("a message to an idle agent is a send, and nothing is interrupted while it rests",
    JSON.stringify(posts) === JSON.stringify([["/api/agent", { session: "rocket-pr-7", command: "send", text: "Rename it to --fast" }]]), posts);
  deliver(first, E("turn.start", { turn: "t2" }), E("message", { turn: "t2", item: "u2", role: "user", text: "Rename it to --fast" }),
    E("state", { state: "working" }),
    E("approval.request", { request: "r1", kind: "command", turn: "t2", item: "c1", title: "make test", choices: ["accept", "decline"] }),
    E("approval.request", { request: "r2", kind: "question", turn: "t2", item: "q1", title: "Which?", choices: ["accept"],
      questions: [{ id: "q", header: "Pick", question: "Which?", options: ["A", "B"] }] }));
  await later(5);
  agentSubmit("and the docs");
  check("a message to a working agent steers it", body().command === "steer" && body().text === "and the docs", body());
  agentAct("interrupt");
  check("interrupt is posted", body().command === "interrupt", body());
  agentAct("approve", { req: "r1", dec: "decline" });
  check("an approval is posted with its decision", body().command === "approve" && body().request === "r1" && body().decision === "decline", body());
  agentAct("pick", { req: "r2", q: 0, opt: 1 });
  check("a question's answer is posted", body().command === "approve" && JSON.stringify(body().answers) === '{"q":"B"}', body());
  agentAct("model", { value: "codex:gpt-6-luna" });
  check("a model is posted", body().command === "set_model" && body().model === "codex:gpt-6-luna", body());
  agentAct("mode", { value: "on-request|read-only" });
  check("a mode is posted as the agent takes it", body().command === "set_mode"
    && JSON.stringify(body().mode) === '{"approval_policy":"on-request","sandbox":"read-only"}', body());
  check("every command names the session", posts.every(([url, b]) => url === "/api/agent" && b.session === "rocket-pr-7"), posts);

  // --- a refusal is said, and a refused message leaves the queue ---------------------
  AGENT_VIEW.agent = "claude";
  answer = { ok: false, status: 409, body: { error: "that session has no agent running" } };
  toasts.length = 0;
  agentSubmit("one more thing");
  check("Claude queues a message while it works", AGENT_VIEW.queued.includes("one more thing"), AGENT_VIEW.queued);
  await later(5);
  check("a refused command is said", JSON.stringify(toasts) === '[["that session has no agent running",true]]', toasts);
  check("a refused message leaves the queue", !AGENT_VIEW.queued.length, AGENT_VIEW.queued);
  check("a refused steer returns to the composer", el("agv-in").value === "one more thing", el("agv-in").value);
  el("agv-in").value = "";
  agentKeepDraft();
  for (const [key, first, second, kept] of [["mode", "never|read-only", "never|danger-full-access", "on-request|read-only"],
    ["model", "codex:gpt-6", "codex:gpt-6-sol", "codex:gpt-6-luna"]]) {
    for (const value of [first, second]) {
      el(`agv-${key}`).value = value;
      agentAct(key, { value });
    }
    await later(5);
    check(`a refused ${key} leaves the picker on the one in force`,
      el(`agv-${key}`).value === kept && AGENT_VIEW[key] === kept, [el(`agv-${key}`).value, AGENT_VIEW[key]]);
  }
  AGENT_VIEW.m.queued = [{ item: "m1", text: "one more thing" }];
  toasts.length = 0;
  agentAct("unqueue", { item: "m1" });
  check("removing a queued message is posted with its id", body().command === "unqueue" && body().item === "m1", body());
  await later(5);
  check("a refused removal is said and keeps the message", toasts.length === 1 && AGENT_VIEW.m.queued.length === 1, toasts);
  AGENT_VIEW.m.state = "idle";
  agentSubmit("never taken");
  const standIn = () => AGENT_VIEW.m.turns.some(t => t.prompt && t.prompt.text === "never taken");
  check("a sent message shows as the prompt at once", standIn(), AGENT_VIEW.m.turns);
  await later(5);
  check("a refused message leaves the turn", !standIn() && !AGENT_VIEW.sent, AGENT_VIEW.m.turns);
  check("the refused message returns to the composer", el("agv-in").value === "never taken", el("agv-in").value);
  AGENT_VIEW.m.state = "idle";
  agentSubmit("refused again");
  el("agv-in").value = "new draft";
  await later(5);
  check("a refused message goes ahead of newer typing", el("agv-in").value === "refused again\n\nnew draft", el("agv-in").value);
  el("agv-in").value = "half written";
  agentKeepDraft();
  for (const resume of [FLOW_RESUME, flowResumeRun("wf_1")]) {
    AGENT_VIEW.m.state = "idle";
    agentSubmit(resume);
    await later(5);
    check("a refused Carry on leaves the draft alone: " + resume.split("\n")[0], posts[posts.length - 1][1].text === resume
      && el("agv-in").value === "half written" && agentDrafts()[AGENT_VIEW.session] === "half written", [el("agv-in").value, agentDrafts()]);
  }
  AGENT_VIEW.m.state = "idle";
  agentSubmit("refused beside the skill list");
  el("agv-in").value = "$re";
  agentRenderSkills();
  const offered = !el("agv-skills").hidden;
  await later(5);
  check("a refused message closes the skill list it lands above", offered && el("agv-skills").hidden
    && el("agv-in").value === "refused beside the skill list\n\n$re", [offered, el("agv-skills").hidden, el("agv-in").value]);
  AGENT_VIEW.m.state = "idle";
  agentSubmit("refused while browsing");
  el("agv-in").value = "an older message";
  AGENT_VIEW.recall = { draft: "my draft", at: 0 };
  await later(5);
  const returned = "refused while browsing\n\nmy draft";
  check("a refused message keeps the draft set aside while browsing",
    el("agv-in").value === returned && agentDrafts()[AGENT_VIEW.session] === returned, [el("agv-in").value, agentDrafts()]);
  check("a refused message ends the browsing through sent messages", AGENT_VIEW.recall === null, AGENT_VIEW.recall);
  el("agv-in").value = "";
  agentKeepDraft();
  agentSubmit("first refused");
  agentSubmit("second refused");
  await later(5);
  check("two refused messages both return", el("agv-in").value === "second refused\n\nfirst refused", el("agv-in").value);
  el("agv-in").value = "";
  agentKeepDraft();
  const asked = AGENT_VIEW;
  agentSubmit("asked before leaving");
  AGENT_VIEW = Object.assign({}, asked, { session: "rocket-pr-8" });
  await later(5);
  check("a message refused after a view switch is kept as its session's draft",
    agentDrafts()["rocket-pr-7"] === "asked before leaving" && !el("agv-in").value, [agentDrafts(), el("agv-in").value]);
  agentGiveBack("rocket-pr-7", "and another");
  check("a second refusal adds to that draft", agentDrafts()["rocket-pr-7"] === "and another\n\nasked before leaving", agentDrafts());
  AGENT_VIEW = asked;
  el("agv-in").value = "";
  agentKeepDraft();
  answer = { ok: true, status: 200, body: { ok: true } };

  // --- the stream resumes after the last event it held ------------------------------
  first.readyState = 2;
  first.onerror();
  await later(AGENT_RETRY_MS + 100);
  const again = streams[streams.length - 1];
  check("a stream the browser gave up on is opened again after the last event held",
    streams.length === 2 && again.url === `/api/agent?session=rocket-pr-7&after=${SEQ}`, streams.map(s => s.url));
  deliver(first, E("notice", { level: "info", text: "late" }));
  await later(5);
  check("a stream that was replaced is not read", !AGENT_VIEW.events.some(e => e.text === "late"), AGENT_VIEW.events.length);
  deliver(again, AGENT_VIEW.events[AGENT_VIEW.events.length - 1], E("notice", { level: "info", text: "resumed" }));
  await later(5);
  check("an event already held is not drawn twice", AGENT_VIEW.events.length === SEQ - 1
    && AGENT_VIEW.events.filter(e => e.text === "resumed").length === 1, [AGENT_VIEW.events.length, SEQ]);
  check("a view that already shows its history is not hidden while its stream reopens", !pane.classList.contains("loading"), pane.className);

  // --- a host on older code offers a restart ------------------------------------------------
  check("a current host shows no notice", el("agv-old").hidden === true, el("agv-old").hidden);
  setAgentSessions({ "rocket-pr-7": { view: "agent", agent: "codex", outdated: true } });
  check("a host on older code shows its notice at the next poll", el("agv-old").hidden === false
    && el("pv-term").innerHTML.includes('data-agact="restart"'), el("agv-old").hidden);
  {
    const [mountReal, pollReal, workflowReal] = [mountTerminal, poll, refreshWorkflow];
    mountTerminal = poll = refreshWorkflow = () => {};
    posts.length = 0;
    toasts.length = 0;
    answer = { ok: true, status: 200, body: { ok: true, session: "rocket-pr-7", view: "agent", agent: "codex" } };
    const button = { tagName: "BUTTON", dataset: { agact: "restart" } };
    const press = detail => agentClick({ detail, target: { closest: sel => (sel === "[data-agact]" ? button : null) } });
    press(2);
    press(1);
    await later(5);
    check("Restart runs the session again in the agent view", JSON.stringify(posts.map(([, b]) => [b.command, b.view, b.force]))
      === '[["restart","agent",false]]' && JSON.stringify(toasts) === `[["the session restarted on the board's current code",false]]`, [posts, toasts]);
    [mountTerminal, poll, refreshWorkflow] = [mountReal, pollReal, workflowReal];
  }
  setAgentSessions({ "rocket-pr-7": { view: "agent", agent: "codex" } });
  check("the notice leaves once the host runs current code", el("agv-old").hidden === true, el("agv-old").hidden);
  posts.length = 0;
  agentAct("restart");
  await later(5);
  check("a current host is not restarted", !posts.length, posts);

  // --- the top bar moves the shown session to the other view --------------------------------
  // The button sits in the PR view's top bar and is labelled on every render.
  const button = el("pv-switch");
  AGENT_SESSIONS["rocket-pr-7"].hosted = true;
  labelViewSwitch();
  check("a Converge the board hosts is offered no terminal", button.hidden, button.hidden);
  delete AGENT_SESSIONS["rocket-pr-7"].hosted;
  labelViewSwitch();
  check("the header offers the terminal for a session in the agent view", !button.hidden
    && button.textContent === "Terminal" && el("pv-current").textContent === "Agent" && button.dataset.view === "terminal", [button.hidden, button.textContent]);
  const mounted = [];
  const mountReal = mountTerminal;
  mountTerminal = (name, force) => mounted.push([name, force]);
  const refreshed = [];
  const [pollReal, workflowReal] = [poll, refreshWorkflow];
  poll = () => refreshed.push("state");
  refreshWorkflow = force => refreshed.push(force ? "workflow" : "workflow, throttled");
  posts.length = 0;
  const waits = () => pane.children.filter(c => c.className === "pvmove").map(c => /<b>(.*?)<\/b>/.exec(c.innerHTML)[1]);
  const holdAnswer = () => { let settle; answer = new Promise(done => { settle = done; }); return settle; };
  const old = AGENT_VIEW;
  // A loader that is up before the move, such as a launch's, is replaced and leaves with it.
  drawMoveWait("terminal");
  let tellBoard = holdAnswer();
  let move = switchView("rocket-pr-7", "terminal");
  check("a press shows the terminal's loader over the old view before the board answers",
    JSON.stringify(waits()) === '["Opening the terminal"]' && pane.classList.contains("moving") && AGENT_VIEW === old
    && el("pv-current").textContent === "Terminal" && button.disabled && !mounted.length, [waits(), pane.className, mounted]);
  check("no key answers for a session that is moving", !agentViewLive(), agentViewLive());
  await switchView("rocket-pr-7", "agent");
  check("a second press during the move is ignored", posts.length === 1, posts);
  setAgentSessions({}, performance.now() + 1);
  check("a poll that finds the session gone mid-move leaves the old view's entry", !!AGENT_SESSIONS["rocket-pr-7"], AGENT_SESSIONS);
  tellBoard({ ok: false, status: 409, body: { error: "the session is busy: it is working. Press again to move it", retry: true } });
  await move;
  check("a refused move gives the old view back", !waits().length && !pane.classList.contains("moving") && AGENT_VIEW === old
    && el("pv-current").textContent === "Agent" && !button.disabled && !mounted.length, [waits(), pane.className, mounted]);
  answer = { ok: false, status: 409, body: { error: "the session is busy: it is working. Press again to move it", retry: true } };
  const clock = performance.now();
  performance.now = () => clock + VIEW_SWITCH_FORCE_MS;
  await switchView("rocket-pr-7", "terminal");
  delete performance.now;
  check("a press long after the refusal asks again", posts.length === 2 && posts[1][1].force === false, posts);
  answer = { ok: true, status: 200, body: { ok: true, session: "rocket-pr-7", view: "terminal" } };
  await switchView("rocket-pr-7", "terminal");
  check("a busy session moves on the second press, which forces it", JSON.stringify(posts.slice(1).map(([, b]) => [b.command, b.view, b.force]))
    === '[["move","terminal",false],["move","terminal",true]]', posts);
  check("the moved session is shown in the terminal, and the header offers the agent view back",
    JSON.stringify(mounted) === '[["rocket-pr-7",true]]' && !waits().length && !AGENT_SESSIONS["rocket-pr-7"]
    && button.textContent === "Agent" && el("pv-current").textContent === "Terminal" && button.dataset.view === "agent", [mounted, button.textContent]);
  check("only the move that went through refreshes the session lists at once",
    JSON.stringify(refreshed) === '["state","workflow"]', refreshed);
  mountTerminal = mountReal;
  // The other way, with a poll that finds the session in the agent view before the board answers.
  closeTerminal();
  TERM_SESSION = "rocket-pr-7";
  termOpenHold(pane);
  answer = { ok: false, status: 409, body: { error: "the session is busy" } };
  await switchView("rocket-pr-7", "agent");
  check("a move refused while the terminal still opens shows the terminal's loader again",
    JSON.stringify(waits()) === '["Opening the terminal"]' && !pane.classList.contains("moving") && !button.disabled, [waits(), pane.className, button.disabled]);
  termOpenFlush();
  check("that loader leaves once the terminal is shown", !waits().length && !pane.classList.contains("loading"), [waits(), pane.className]);
  tellBoard = holdAnswer();
  move = switchView("rocket-pr-7", "agent");
  setAgentSessions({ "rocket-pr-7": { view: "agent", agent: "codex" } }, performance.now() + 1);
  check("a poll mid-move does not open the agent view early",
    JSON.stringify(waits()) === '["Opening the agent view"]' && !AGENT_VIEW, [waits(), AGENT_VIEW && AGENT_VIEW.session]);
  AUTO_READY = false;
  tellBoard({ ok: true, status: 200, body: { ok: true, session: "rocket-pr-7", view: "agent", agent: "codex" } });
  await move;
  check("the move's loader leaves the new agent view's composer in reach while its history loads",
    AGENT_VIEW.session === "rocket-pr-7" && !waits().length && pane.classList.contains("loading") && !pane.classList.contains("moving"), [waits(), pane.className]);
  streams[streams.length - 1].listeners.ready();
  check("the new view is shown once its history is drawn", !waits().length && !pane.classList.contains("loading"), [waits(), pane.className]);
  // A move that starts while the board still restarts the session.
  const tellRestart = holdAnswer();
  const restart = switchView("rocket-pr-7", "agent", true);
  tellBoard = holdAnswer();
  move = switchView("rocket-pr-7", "terminal");
  tellRestart({ ok: true, status: 200, body: { ok: true, session: "rocket-pr-7", view: "agent", agent: "codex" } });
  await restart;
  check("a restart answered mid-move leaves the move running",
    JSON.stringify(waits()) === '["Opening the terminal"]' && pane.classList.contains("moving") && button.disabled
    && VIEW_MOVES.get("rocket-pr-7") === "terminal", [waits(), pane.className, button.disabled, [...VIEW_MOVES]]);
  // The reader opens another session before the board answers.
  closeTerminal();
  TERM_SESSION = "rocket-pr-8";
  labelViewSwitch();
  check("a session opened mid-move has no loader of the other's", !waits().length && !button.disabled, [waits(), button.disabled]);
  mountTerminal("rocket-pr-7", true);
  check("going back mid-move covers the old view again", AGENT_VIEW.session === "rocket-pr-7"
    && JSON.stringify(waits()) === '["Opening the terminal"]' && pane.classList.contains("moving") && button.disabled, [waits(), pane.className, button.disabled]);
  tellBoard({ ok: false, status: 409, body: { error: "the session is busy" } });
  await move;
  check("a move refused while the old view loads its history leaves that view's composer in reach", AGENT_VIEW.session === "rocket-pr-7"
    && !waits().length && pane.classList.contains("loading") && !pane.classList.contains("moving") && !button.disabled, [waits(), pane.className, button.disabled]);
  streams[streams.length - 1].listeners.ready();
  check("the old view is uncovered once its history is drawn", !waits().length && !pane.classList.contains("loading"), [waits(), pane.className]);
  tellBoard = holdAnswer();
  move = switchView("rocket-pr-7", "terminal");
  closeTerminal();
  TERM_SESSION = "rocket-pr-8";
  tellBoard({ ok: true, status: 200, body: { ok: true, session: "rocket-pr-7", view: "terminal" } });
  await move;
  check("the move that ends then leaves the open session alone", TERM_SESSION === "rocket-pr-8" && !waits().length && !VIEW_MOVES.size, [TERM_SESSION, waits()]);
  TERM_SESSION = null;
  AGENT_SESSIONS["rocket-pr-7"] = { view: "agent", agent: "codex" };
  mountAgentSession("rocket-pr-7");
  pauseSessionStream();
  check("a page hidden while a history loads keeps it held", pane.classList.contains("loading") && AGENT_HOLD && !AGENT_STREAM, pane.className);
  resumeSessionStream();
  streams[streams.length - 1].listeners.ready();
  check("and uncovers the view once the resumed stream is ready", !pane.classList.contains("loading") && !AGENT_HOLD, pane.className);
  AUTO_READY = true;
  poll = pollReal;
  refreshWorkflow = workflowReal;
  panel("trunk_red").data.lead_session = "rocket-trunk-red";
  for (const name of [sessionNames().coordinator, "rocket-trunk-red"]) {
    button.hidden = false;
    TERM_SESSION = name;
    labelViewSwitch();
    check(`the board's own ${name} offers no other view`, button.hidden, button.hidden);
  }
  TERM_SESSION = null;
  AGENT_SESSIONS["rocket-pr-7"] = { view: "agent", agent: "codex" };

  // --- the session's view follows the board's answers ----------------------------------
  noteSessionView("rocket-pr-7", { view: "terminal" });
  check("an answer naming the terminal drops the session from the agent view's list", !AGENT_SESSIONS["rocket-pr-7"], AGENT_SESSIONS);
  noteSessionView("rocket-pr-8", { view: "agent", agent: "claude" });
  check("an answer naming the agent view adds the session", AGENT_SESSIONS["rocket-pr-8"].agent === "claude", AGENT_SESSIONS);
  // A poll asked before those answers is older than them, so it keeps both views.
  AGENT_SESSIONS = {};
  const askedBefore = performance.now() - 1;
  noteSessionView("rocket-pr-9", { view: "agent", agent: "claude" });
  noteSessionView("rocket-pr-10", { view: "terminal" });
  setAgentSessions({ "rocket-pr-10": { view: "agent", agent: "codex" } }, askedBefore);
  check("a poll asked before a launch keeps the views the launch named",
    (AGENT_SESSIONS["rocket-pr-9"] || {}).agent === "claude" && !AGENT_SESSIONS["rocket-pr-10"], AGENT_SESSIONS);
  setAgentSessions({ "rocket-pr-10": { view: "agent", agent: "codex" } }, performance.now() + 1);
  check("a poll asked after them is taken as it is",
    !AGENT_SESSIONS["rocket-pr-9"] && (AGENT_SESSIONS["rocket-pr-10"] || {}).agent === "codex", AGENT_SESSIONS);
  AGENT_SESSIONS = { "rocket-pr-8": { view: "agent", agent: "claude" } };
  // --- opening history never launches an agent ------------------------------------
  const opened = [];
  const openReal = openWorkSession;
  openWorkSession = name => opened.push(name);
  const ask = sessionNames().ask + "-abababababab";
  const question = { session: ask, title: "My question", replies: 1, at: 1000, agent: "claude", model: "sonnet" };
  const listed = { ok: true, questions: [question] };
  answer = { ok: true, status: 200, body: listed };
  await openAsk(false);
  check("Chat opens its newest question from history", posts.at(-1)[1].action === "list"
    && JSON.stringify(opened) === JSON.stringify([ask]), opened);
  openWorkSession = openReal;

  // --- what the composer holds unsent outlives the view ---------------------------
  const box = el("agv-in");
  const typed = AGENT_VIEW.session;
  box.value = "Half a thought";
  box.dispatchEvent({ type: "input", target: box });
  closeTerminal();
  check("closing the view closes its stream", !AGENT_VIEW && again.readyState === 2 && !AGENT_STREAM, again.readyState);
  // The stand-in keeps one element per id, so the box is emptied as a fresh mount would be.
  box.value = "";
  mountAgentSession("rocket-pr-8");
  check("another session's composer opens empty", box.value === "", box.value);
  closeTerminal();
  let caret = 0;
  box.focus = () => { caret++; };
  mountAgentSession(typed);
  check("reopening a session gives back what its composer held unsent", box.value === "Half a thought", box.value);
  check("an opened session puts the caret at the end of its composer",
    caret === 1 && box.selectionStart === box.value.length && box.selectionEnd === box.value.length,
    [caret, box.selectionStart, box.selectionEnd]);
  closeTerminal();
  const elsewhere = el("pq");
  document.activeElement = elsewhere;
  mountAgentSession(typed);
  check("a caret the reader already put elsewhere stays there", caret === 1, caret);
  document.activeElement = null;
  delete box.focus;
  check("the draft is kept in this browser, so a reload keeps it too",
    JSON.parse(localStorage.getItem("board.agentdrafts"))[typed] === "Half a thought", localStorage.getItem("board.agentdrafts"));
  agentAct("send");
  closeTerminal();
  box.value = "stale";
  mountAgentSession(typed);
  check("a sent message leaves no draft behind", box.value === "" && localStorage.getItem("board.agentdrafts") === "{}",
    [box.value, localStorage.getItem("board.agentdrafts")]);
  closeTerminal();

  // --- a history that takes the board long to send -------------------------------------
  AUTO_READY = false;
  mountAgentSession("rocket-pr-8");
  const slow = streams[streams.length - 1];
  const slowEvent = (type, fields) => E(type, { session: "rocket-pr-8", ...fields });
  draws = 0;
  deliver(slow, slowEvent("state", { state: "idle" }), slowEvent("turn.start", { turn: "t8" }));
  await later(TERM_OPEN_CAP_MS + 200);
  deliver(slow, slowEvent("message", { turn: "t8", item: "u8", role: "user", text: "Go on" }));
  await later(5);
  check("a history still arriving after seconds stays held, its transcript hidden",
    draws === 0 && pane.classList.contains("loading"), [draws, pane.className]);
  const note = () => el("agv-note").innerHTML;
  const reading = "<span>Reading the history</span>";
  check("the status line claims no state while the history is held", note() === reading, note());
  AGENT_VIEW.agent = "antigravity";
  box.value = "Wait for me";
  posts.length = 0;
  agentAct("send");
  check("Antigravity's composer keeps its text while the history is held", !posts.length && box.value === "Wait for me", [posts, box.value]);
  AGENT_VIEW.agent = "claude";
  box.value = "";
  const composer = { id: "agv-in", tagName: "TEXTAREA", closest: () => pane, blur() {} };
  const kept = !agentLeaveField(composer);
  agentAct("interrupt");
  check("a session can be interrupted while its history is held, with Escape in the composer too", kept && !el("agv-stop").hidden
    && posts.length === 1 && posts[0][1].command === "interrupt", [kept, el("agv-stop").hidden, posts]);
  // The history is cut off inside an old turn that waits on an approval, first by a hidden page
  // and then by a stream the browser gives up on.
  deliver(slow, slowEvent("state", { state: "working" }),
    slowEvent("approval.request", { request: "r8", kind: "command", turn: "t8", item: "c8", title: "make test", choices: ["accept", "decline"] }));
  let rest = slow;
  for (const [how, cut] of [
    ["a hidden page", async () => { pauseSessionStream(); resumeSessionStream(); }],
    ["a closed stream", async () => { rest.readyState = 2; rest.onerror(); await later(AGENT_RETRY_MS + 100); }],
  ]) {
    await cut();
    const next = streams[streams.length - 1];
    check(`a history cut off by ${how} stays held, and the stream resumes after its last event`, next !== rest && draws === 0
      && !AGENT_VIEW.events.length && el("agv-bar").hidden && pane.classList.contains("loading")
      && next.url === `/api/agent?session=rocket-pr-8&after=${SEQ}`, [next.url, draws, el("agv-bar").hidden, pane.className]);
    posts.length = 0;
    AGENT_VIEW.sent = null;
    agentSubmit("Still there?");
    check(`a message sent after ${how} cut it off is a send`, posts.length === 1 && posts[0][1].command === "send", posts);
    rest = next;
    deliver(rest, slowEvent("message.delta", { turn: "t8", item: "m8", text: "On it. " }));
    await later(5);
    agentDraw(AGENT_VIEW);
    check(`a redraw after ${how} cut it off claims no state either`, note() === reading, note());
  }
  deliver(rest, slowEvent("approval.resolved", { request: "r8", decision: "accept" }),
    slowEvent("turn.end", { turn: "t8", status: "completed" }), slowEvent("state", { state: "idle" }));
  tx.scrollTop = 0;
  rest.listeners.ready();
  check("and is drawn once, at its end", draws === 1 && AGENT_VIEW.events.length === 10
    && !pane.classList.contains("loading") && tx.scrollTop === tx.scrollHeight, [draws, AGENT_VIEW.events.length, pane.className, tx.scrollTop]);
  check("and the status line then says where the session stands", note().includes(">idle<") && note().includes("Ready for a message"), note());
  check("and an idle session then offers no interrupt", el("agv-stop").hidden && agentLeaveField(composer), el("agv-stop").hidden);
  deliver(rest, slowEvent("state", { state: "working" }));
  await later(5);
  check("then the view follows the stream", draws === 2 && AGENT_VIEW.events.length === 11, [draws, AGENT_VIEW.events.length]);
  // The history is in while another tab is shown, so its transcript has no height.
  closeTerminal();
  mountAgentSession("rocket-pr-8");
  const unseen = streams[streams.length - 1];
  deliver(unseen, slowEvent("state", { state: "idle" }));
  const renderReal = renderPRView;
  renderPRView = () => {};
  showPRTab("checks");
  unseen.listeners.ready();
  tx.scrollTop = 0;
  pane.clientHeight = 600;
  showPRTab("session");
  check("a history that came in behind another tab opens at its end", tx.scrollTop === tx.scrollHeight, tx.scrollTop);
  tx.scrollTop = 100;
  showPRTab("checks");
  showPRTab("session");
  check("a later visit to the tab keeps the reader's place", tx.scrollTop === 100, tx.scrollTop);
  pane.clientHeight = 0;
  renderPRView = renderReal;
  closeTerminal();
  const sessionBefore = AGENT_SESSIONS["rocket-pr-7"];
  AGENT_SESSIONS["rocket-pr-7"] = { view: "agent", agent: "antigravity" };
  BACKLOG_SUBJECT = "pr-7";
  BACKLOG_DATA = { items: [{ id: "a", prompt: "update the docs" }], sent: [], held: false, sends_at: null };
  const upnext = () => el("agv-upnext").innerHTML;
  const offersNow = () => upnext().includes('data-agact="up-now"');
  for (const [what, history] of [["an empty history", []], ["an idle session's history", [E("state", { state: "idle" })]]]) {
    mountAgentSession("rocket-pr-7");
    const held = streams[streams.length - 1];
    deliver(held, ...history);
    check(`Antigravity's Send and Up next's Send now wait for ${what}`, AGENT_HOLD && el("agv-send").disabled
      && upnext().includes("update the docs") && !offersNow(), [el("agv-send").disabled, upnext()]);
    check(`the status line claims no state before ${what}`, note() === reading, note());
    held.listeners.ready();
    check(`and both are offered after ${what}`, !el("agv-send").disabled && offersNow(), [el("agv-send").disabled, upnext()]);
    check(`and says it is ready after ${what}`, note().includes("Ready for a message"), note());
    closeTerminal();
  }
  BACKLOG_DATA = null;
  AGENT_SESSIONS["rocket-pr-7"] = sessionBefore;
  mountAgentSession("rocket-pr-8");
  closeTerminal();
  check("closing a view whose history is held drops the hold", !AGENT_HOLD && !pane.classList.contains("loading"), [AGENT_HOLD, pane.className]);

  // --- a long history comes without the steps of its older part -------------------------
  const open = [slowEvent("turn.start", { turn: "l1" }), slowEvent("message", { turn: "l1", item: "ul1", role: "user", text: "Build it" })];
  const step = slowEvent("tool.end", { turn: "l1", item: "cl1", kind: "command", title: "make", status: "completed", output: "built" });
  const lately = [slowEvent("turn.end", { turn: "l1", status: "completed" }), slowEvent("turn.start", { turn: "l2" }),
    slowEvent("message", { turn: "l2", item: "ul2", role: "user", text: "Test it" })];
  const older = () => `${el("agv-pastcol").innerHTML}${el("agv-col").innerHTML}`;
  const openLong = (history = [...open, ...lately]) => {
    mountAgentSession("rocket-pr-8");
    const long = streams[streams.length - 1];
    long.listeners.recent({ data: '{"until":700}' });
    deliver(long, ...history);
    long.listeners.ready();
    return long;
  };
  gets.length = 0;
  answer = { ok: false, status: 500, body: { error: "gone" } };
  let long = openLong();
  check("the conversation shows before its older steps are asked for", older().includes("Build it") && older().includes("Test it")
    && older().includes("Loading the steps of earlier turns") && !gets.length, [older(), gets]);
  await later(AGENT_RETRY_MS + 100);
  check("the older steps are asked for once it shows", JSON.stringify(gets) === '["/api/agent/earlier?session=rocket-pr-8&until=700"]', gets);
  answer = { ok: true, status: 200, body: { ok: true, events: [...open, step] } };
  agentSubmit("And ship it");
  deliver(long, slowEvent("message", { turn: "l2", item: "ml2", role: "assistant", text: "Testing." }));
  await later(5);
  tx.scrollHeight = 1000;
  tx.clientHeight = 300;
  tx.scrollTop = 200;
  const drawAll = agentRender;
  agentRender = () => { drawAll(); tx.scrollHeight = 1400; };
  await later(AGENT_RETRY_MS + 100);
  agentRender = drawAll;
  check("a failed read is tried again, and the older steps join the turn they belong to", gets.length === 2 && !older().includes("Loading the steps")
    && AGENT_VIEW.m.turns[0].items[0].output === "built", [gets, AGENT_VIEW.m.turns]);
  check("what came in meanwhile stays, in order", AGENT_VIEW.events.every((ev, i, all) => !i || ev.seq > all[i - 1].seq)
    && older().includes("Testing."), AGENT_VIEW.events.map(ev => ev.seq));
  check("and so does a message sent meanwhile, as the newest turn", AGENT_VIEW.m.turns.length === 3 && AGENT_VIEW.sent.after === 2
    && AGENT_VIEW.m.turns[2].prompt.text === "And ship it", [AGENT_VIEW.sent, AGENT_VIEW.m.turns.length]);
  check("and the reader keeps their place", tx.scrollTop === 600, tx.scrollTop);
  // Where each message is before and after a draw, by its top edge, "card" for one in a turn's card.
  const placed = (...rows) => () => rows.map(([said, top, card]) => ({ dataset: { said }, closest: () => card || null,
    getBoundingClientRect: () => ({ top, bottom: top + 20 }) }));
  const keptAt = (from, before, after) => {
    tx.scrollTop = from;
    tx.querySelectorAll = before;
    agentKeepPlace(() => { tx.querySelectorAll = after; });
    delete tx.querySelectorAll;
    return tx.scrollTop;
  };
  const places = [
    keptAt(200, placed(["above", -50], ["report", 10], ["below", 90]), placed(["above", -20], ["report", 310], ["below", 990])),
    keptAt(200, placed(["gone", 10], ["next", 90]), placed(["next", 190])),
    keptAt(200, placed(["twice", 10, "card"]), placed(["twice", 500], ["twice", 30, "card"])),
  ];
  check("by the first message in sight that is still drawn, in the same card", JSON.stringify(places) === "[500,300,220]", places);
  const liveSelection = selectionLive;
  const atEnd = [false, true].map(held => {
    selectionLive = () => held;
    return keptAt(tx.scrollHeight - tx.clientHeight, placed(["report", 10]), placed(["report", 310]));
  });
  selectionLive = liveSelection;
  check("a reader at the end is left there, and selected text stays in place", JSON.stringify(atEnd) === "[1100,1400]", atEnd);
  tx.scrollHeight = tx.clientHeight = tx.scrollTop = 0;
  closeTerminal();
  gets.length = 0;
  openLong();
  closeTerminal();
  mountAgentSession("rocket-pr-8");
  await later(AGENT_RETRY_MS + 100);
  check("a view closed before then asks for nothing", !gets.length, gets);
  closeTerminal();
  let give;
  answer = new Promise(done => { give = done; });
  openLong();
  const left = AGENT_VIEW;
  await later(AGENT_RETRY_MS + 100);
  closeTerminal();
  mountAgentSession("rocket-pr-8");
  give({ ok: true, status: 200, body: { ok: true, events: [...open, step] } });
  await later(5);
  check("an answer for a view closed since is dropped", gets.length === 1 && left.closing.signal.aborted && !AGENT_VIEW.events.length
    && left.until === 700 && left.events.length === open.length + lately.length, [gets, AGENT_VIEW.events, left.until, left.events.length]);
  closeTerminal();
  const edit = (item, path, fields) => slowEvent("tool.start", { turn: "l3", item, kind: "file_change", title: path,
    changes: [{ path, change: "add", added: 1, removed: 0, diff: "@@ -0,0 +1 @@\n+a\n" }], ...fields });
  const asks = (request, item, fields) => slowEvent("approval.request", { turn: "l3", request, item, kind: "file_change",
    title: "Apply file changes", choices: ["accept", "decline"], ...fields });
  const begun = slowEvent("message", { turn: "l3", item: "ul3", role: "user", text: "Edit it" });
  const command = slowEvent("tool.end", { turn: "l3", item: "cl3", kind: "command", title: "make", status: "completed" });
  const agent = slowEvent("tool.start", { turn: "l3", item: "sl3", kind: "agent", title: "Look" });
  const own = edit("el3", "own.rs"), hidden = edit("es3", "hidden.rs", { parent: "sl3" });
  const requests = [asks("own", "el3"), asks("hidden", "es3", { parent: "sl3" })];
  const stepRows = () => AGENT_VIEW.m.turns[0].items.filter(i => ["cl3", "sl3"].includes(i.id)).map(tl => agentToolRow(tl, AGENT_VIEW.m, true)).join("");
  const facts = () => [agentTurnFacts(AGENT_VIEW.m.turns[0]), agentRunFacts(AGENT_VIEW.m.turns)];
  const card = () => older().slice(older().indexOf('<div class="agask apcard"'));
  gets.length = posts.length = 0;
  answer = new Promise(done => { give = done; });
  openLong([begun, { ...command, light: true }, agent, { ...own, light: true }, ...requests]);
  check("older steps read as loading, not as empty", stepRows().includes("Loading…") && stepRows().includes("Loading the steps…")
    && !/No output|No steps|0 steps/.test(stepRows()), stepRows());
  const [turn] = AGENT_VIEW.m.turns;
  const alone = agentTurnFacts({ ...turn, items: turn.items.filter(i => i.kind !== "agent") });
  check("a turn's tools are counted only once its subagents' steps are there", !/tool/.test(facts().join()) && alone.includes("2 tools"), [facts(), alone]);
  check("an edit in the older part shows its diff and can be accepted", card().includes('class="apdiff"') && card().includes('data-dec="accept"'), card());
  agentAct("apptab", { req: "hidden" });
  agentAct("approve", { req: "hidden", dec: "accept" });
  await later(5);
  check("a subagent's edit cannot be accepted before its changes show, only declined", card().includes("Loading the changes…")
    && !card().includes('data-dec="accept"') && card().includes('data-dec="decline"') && !posts.length, [card(), posts]);
  give({ ok: true, status: 200, body: { ok: true, events: [begun, command, agent, own, hidden, ...requests] } });
  await later(5);
  check("the older part is fetched at once for it, and then it can be accepted", gets.length === 1 && card().includes("hidden.rs")
    && card().includes('class="apdiff"') && card().includes('data-dec="accept"'), [gets, card()]);
  check("and a step without output says so again", stepRows().includes("No output.") && stepRows().includes("1 step"), stepRows());
  check("and the subagent's steps count", facts().every(f => f.includes("4 tools")), facts());
  closeTerminal();
  const settled = request => slowEvent("approval.resolved", { turn: "l3", request, decision: "accept" });
  const run = (request, title) => asks(request, `step-${request}`, { parent: "sl3", kind: "command", title });
  openLong([begun, agent, slowEvent("message", { turn: "l3", item: "nl3", role: "assistant", text: "Looking around." }),
    run("ran", "make lint"), settled("ran"), { ...command, light: true },
    asks("which", "step-which", { parent: "sl3", kind: "question", title: "Which one" }), settled("which"), run("waits", "make deploy")]);
  const items = agentTurnItems(AGENT_VIEW.m.turns[0], AGENT_VIEW.m);
  check("a subagent's settled request draws no line while its step loads, so the note before it stays a note",
    !older().includes(">Asked</span>") && !agentIsReport(items, items.findIndex(i => i.id === "nl3")), [older(), items]);
  check("but an answered question and a request that waits still show", older().includes(">Answered</span>Which one")
    && card().includes("<b>make</b> deploy"), [older(), card()]);
  closeTerminal();
  answer = { ok: true, status: 200, body: { ok: true } };
  gets.length = 0;

  // --- a message sent while the history loads ------------------------------------------
  const words = "Also the docs";
  const shown = () => AGENT_VIEW.m.turns.filter(t => t.prompt && t.prompt.text === words).map(t => t.id);
  const sendHeld = () => {
    mountAgentSession("rocket-pr-8");
    const held = streams[streams.length - 1];
    agentSubmit(words);
    deliver(held, slowEvent("state", { state: "working" }), slowEvent("turn.start", { turn: "o1" }),
      slowEvent("message", { turn: "o1", item: "uo1", role: "user", text: "Go on" }),
      slowEvent("turn.end", { turn: "o1", status: "completed" }), slowEvent("state", { state: "exited" }), slowEvent("state", { state: "idle" }));
    return held;
  };
  const afterSend = () => Date.now() / 1000 + 5;
  const echo = () => [slowEvent("turn.start", { turn: "o2", at: afterSend() }),
    slowEvent("message", { turn: "o2", item: "uo2", role: "user", text: words, at: afterSend() })];
  let loading = sendHeld();
  loading.listeners.ready();
  check("a message sent while the history loads still shows once older messages and turn ends are drawn",
    shown().length === 1 && AGENT_VIEW.m.turns.length === 2 && AGENT_VIEW.sent.after === 1, [shown(), AGENT_VIEW.sent]);
  deliver(loading, ...echo());
  await later(5);
  check("and its echo takes its place", JSON.stringify(shown()) === '["o2"]' && AGENT_VIEW.m.turns.length === 2 && !AGENT_VIEW.sent,
    [shown(), AGENT_VIEW.sent]);
  closeTerminal();
  loading = sendHeld();
  deliver(loading, ...echo());
  loading.listeners.ready();
  check("an echo inside the held history takes its place too", JSON.stringify(shown()) === '["o2"]' && AGENT_VIEW.m.turns.length === 2
    && !AGENT_VIEW.sent, [shown(), AGENT_VIEW.sent]);
  closeTerminal();
  loading = sendHeld();
  deliver(loading, slowEvent("turn.start", { turn: "o3" }), slowEvent("queued", { messages: [{ item: "q1", text: words }], at: afterSend() }));
  loading.listeners.ready();
  check("a message Claude queued meanwhile shows in the queue alone", !shown().length && !AGENT_VIEW.sent && AGENT_VIEW.m.queued.length === 1,
    [shown(), AGENT_VIEW.m.queued]);
  closeTerminal();
  AUTO_READY = true;

  // --- a long output the history cut is fetched once its step is open -----------------
  mountAgentSession("rocket-pr-8");
  deliver(streams[streams.length - 1], E("turn.start", { turn: "t8" }),
    E("tool.start", { turn: "t8", item: "big", kind: "command", title: "make test" }),
    E("tool.end", { turn: "t8", item: "big", kind: "command", title: "make test", status: "completed", exit_code: 0, output: "the start", cut: 50000 }));
  const cutSeq = SEQ;
  await later(5);
  const column = () => el("agv-col").innerHTML;
  check("a cut output is not fetched while its step is closed", !gets.length && !column().includes("the start"), gets);
  let reply;
  answer = new Promise(done => { reply = done; });
  agentAct("fold", { key: "big", open: "0" });
  check("an opened step shows the output's start, says it is cut and fetches the rest once",
    column().includes("the start") && column().includes("Showing the first 9 of 50,000 characters. Loading the rest…")
    && JSON.stringify(gets) === JSON.stringify([`/api/agent/output?session=rocket-pr-8&seq=${cutSeq}`]), [gets, column()]);
  reply({ ok: false, status: 404, body: { error: "the log is <gone>" } });
  await later(5);
  deliver(streams[streams.length - 1], E("usage", { turn: "t8", last: { total: 5 } }));
  await later(5);
  check("a failed fetch says so, keeps the start and is not repeated by itself", gets.length === 1 && column().includes("the start")
    && column().includes("could not be loaded: the log is &lt;gone&gt;") && column().includes(`data-agact="output" data-seq="${cutSeq}"`), [gets, column()]);
  answer = { ok: true, status: 200, body: { ok: true, output: "the start and all the rest" } };
  agentAct("output", { seq: String(cutSeq) });
  await later(5);
  check("trying again shows the whole output", gets.length === 2 && column().includes("the start and all the rest")
    && !column().includes("Showing the first"), [gets, column()]);
  deliver(streams[streams.length - 1], E("usage", { turn: "t8", last: { total: 6 } }));
  await later(5);
  agentAct("fold", { key: "big", open: "1" });
  agentAct("fold", { key: "big", open: "0" });
  check("a fetched output stays whole when more arrives or its step opens again",
    gets.length === 2 && column().includes("the start and all the rest"), [gets, column()]);
  gets.length = 0;
  const failed = n => E("tool.end", { turn: "t8", item: `f${n}`, kind: "command", title: "ls", status: "failed", exit_code: 1, output: "no", cut: 9000 });
  answer = new Promise(done => { reply = done; });
  deliver(streams[streams.length - 1], failed(1), failed(2));
  await later(5);
  agentAct("fold", { key: "t8:big", open: "0" });
  check("steps that open together fetch their outputs one after the other", gets.length === 1, gets);
  reply({ ok: true, status: 200, body: { ok: true, output: "no such file" } });
  await later(5);
  check("and all of them arrive", gets.length === 2 && column().split("no such file").length === 3, [gets, column()]);
  answer = { ok: true, status: 200, body: { ok: true, result: null } };
  closeTerminal();

  // --- a request in the history takes the caret back from the composer ---------------
  box.focus = () => { document.activeElement = box; };
  box.blur = () => { document.activeElement = null; };
  // The page's own markup starts this panel hidden. Open, it would take the Escape below.
  el("update-panel").hidden = el("repo-menu").hidden = true;
  // As in a browser, a key stopped in the capture phase reaches no listener after it.
  const press = (key, target = document.body) => {
    let on = true;
    const ev = { key, code: "", target, ctrlKey: false, altKey: false, shiftKey: false, metaKey: false,
      preventDefault() {}, stopPropagation() { on = false; } };
    const all = document.listeners.keydown;
    all.slice(0, all.capturing).forEach(fn => fn(ev));
    if (on) all.slice(all.capturing).forEach(fn => fn(ev));
    return on;
  };
  for (const agent of Object.keys(AGENT_SPECS)) {
    AGENT_SESSIONS["rocket-pr-8"] = { view: "agent", agent };
    mountAgentSession("rocket-pr-8");
    check(`${agent}: a session with nothing to answer opens with the caret in its composer`, document.activeElement === box, document.activeElement === box);
    deliver(streams[streams.length - 1], E("state", { state: "working" }),
      E("approval.request", { request: "r9", kind: "command", turn: "t9", item: "c9", title: "rm -rf build", choices: ["accept", "decline"] }));
    await later(5);
    check(`${agent}: a request arriving with the history takes the caret out of the composer`, document.activeElement !== box, document.activeElement === box);
    posts.length = 0;
    check(`${agent}: so y answers the request instead of typing into the composer`,
      press("y") && posts.length === 1
      && posts[0][1].command === "approve" && posts[0][1].request === "r9", posts);
    // A subagent or a Converge run can ask while the session's own turn is over.
    deliver(streams[streams.length - 1], E("approval.resolved", { request: "r9", decision: "accept" }), E("state", { state: "idle" }));
    await later(5);
    const back = focusComposer() && !el("agv-cp").hidden;
    posts.length = 0;
    deliver(streams[streams.length - 1],
      E("approval.request", { request: "r13", kind: "command", turn: "t9", item: "c13", title: "rm -rf build", choices: ["accept", "decline"] }));
    await later(5);
    check(`${agent}: a request between turns hides the composer and takes its caret`,
      back && AGENT_VIEW.m.state === "idle" && el("agv-cp").hidden && document.activeElement !== box,
      [back, AGENT_VIEW.m.state, el("agv-cp").hidden, document.activeElement === box]);
    check(`${agent}: its status line asks for the answer and offers no Escape`,
      el("agv-note").innerHTML.includes("above to write to it again.") && !el("agv-note").innerHTML.includes(agentKeycap("esc")), el("agv-note").innerHTML);
    check(`${agent}: y answers it`, press("y") && posts.length === 1
      && posts[0][1].command === "approve" && posts[0][1].request === "r13", posts);
    deliver(streams[streams.length - 1], E("approval.resolved", { request: "r13", decision: "accept" }));
    await later(5);
    check(`${agent}: and the composer comes back once it is answered`, !el("agv-cp").hidden, el("agv-cp").hidden);
    closeTerminal();
    for (const [how, move] of [
      ["clicks into", () => box.dispatchEvent({ type: "pointerdown", target: box })],
      ["tabs back into", () => {
        document.activeElement = null;
        box.dispatchEvent({ type: "blur", target: box });
        document.activeElement = box;
      }],
      ["brings back a sent message in", () => {
        agentEvents([E("message", { session: "rocket-pr-8", role: "user", text: "fix the tests" })]);
        agentFieldKey({ key: "ArrowUp", target: box, preventDefault() {}, stopPropagation() {} });
      }],
    ]) {
      mountAgentSession("rocket-pr-8");
      const placed = document.activeElement === box;
      move();
      box.value = "also check the";
      posts.length = 0;
      deliver(streams[streams.length - 1], E("state", { state: "working" }),
        E("approval.request", { request: "r10", kind: "command", turn: "t10", item: "c10", title: "rm -rf build", choices: ["accept", "decline"] }));
      await later(5);
      check(`${agent}: a request hides the composer of a reader who ${how} it and keeps their words`,
        placed && document.activeElement !== box && el("agv-cp").hidden && box.value === "also check the",
        [placed, document.activeElement === box, el("agv-cp").hidden, box.value]);
      const clock = Date.now, at = clock();
      const pressAt = (ms, key, target) => {
        Date.now = () => at + ms;
        return press(key, target);
      };
      const closes = [], closeReal = closeInnermostView;
      closeInnermostView = escape => closes.push(escape);
      check(`${agent}: the next keys of a reader who ${how} it answer nothing`,
        !pressAt(0, "y") && !pressAt(900, "y") && !pressAt(1800, "y") && !posts.length, posts);
      check(`${agent}: Escape and an answer's own field still take them`, pressAt(1900, "Escape") && JSON.stringify(closes) === "[true]"
        && pressAt(1900, "y", { tagName: "TEXTAREA" }) && !posts.length, [closes, posts]);
      closeInnermostView = closeReal;
      check(`${agent}: and a key after a pause answers the request`, pressAt(3000, "y") && posts.length === 1 && posts[0][1].request === "r10", posts);
      Date.now = clock;
      deliver(streams[streams.length - 1], E("approval.resolved", { request: "r10", decision: "accept" }));
      await later(5);
      check(`${agent}: the composer comes back with the words left in it`, !el("agv-cp").hidden && box.value === "also check the", box.value);
      box.value = "";
      closeTerminal();
      document.activeElement = null;
    }
  }
  AGENT_SESSIONS["rocket-pr-8"] = { view: "agent", agent: "claude" };
  // A switch to another window blurs the composer but leaves it the page's active element.
  mountAgentSession("rocket-pr-8");
  box.dispatchEvent({ type: "blur", target: box });
  deliver(streams[streams.length - 1], E("state", { state: "working" }),
    E("approval.request", { request: "r11", kind: "command", turn: "t11", item: "c11", title: "rm -rf build", choices: ["accept", "decline"] }));
  await later(5);
  check("a request arriving while the reader is in another window still takes the caret out of the composer",
    document.activeElement !== box, document.activeElement === box);
  closeTerminal();

  // --- the window coming to the front puts the caret in the open session -------------
  const pressed = { tagName: "BUTTON", blur() { document.activeElement = document.body; } };
  const field = { tagName: "INPUT" };
  const picker = { tagName: "SELECT" };
  const cover = id => [() => { el(id).hidden = false; }, () => { el(id).hidden = true; }];
  const tab = [() => { PR_TAB = "checks"; }, () => { PR_TAB = "session"; }];
  const selected = [() => { window.getSelection = () => "rm -rf build"; }, () => { window.getSelection = () => null; }];
  const nothing = [() => {}, () => {}];
  el("askdim").hidden = el("pairdim").hidden = true;
  const returns = (kind, taken) => {
    for (const [what, from, [set, unset], takes] of [
      ["nothing focused", document.body, nothing, true],
      ["a button focused", pressed, nothing, true],
      ["a text field focused", field, nothing, false],
      ["a dropdown focused", picker, nothing, false],
      ["text selected", document.body, selected, false],
      ["another tab shown", document.body, tab, false],
      ["Settings in front", document.body, cover("settings"), false],
      ["a question dialog open", document.body, cover("askdim"), false],
      ["the pairing dialog open", document.body, cover("pairdim"), false],
    ]) {
      document.activeElement = from;
      set();
      focusSession();
      check(`back in the window with ${what}, the ${kind} ${takes ? "takes" : "leaves"} the caret`,
        takes ? taken() : document.activeElement === from, (document.activeElement || {}).tagName);
      unset();
    }
  };
  mountAgentSession("rocket-pr-8");
  returns("composer", () => document.activeElement === box);
  document.activeElement = document.body;
  focusSession();
  deliver(streams[streams.length - 1], E("state", { state: "working" }),
    E("approval.request", { request: "r12", kind: "command", turn: "t12", item: "c12", title: "rm -rf build", choices: ["accept", "decline"] }));
  await later(5);
  check("a request takes the caret back out after a return put it there", document.activeElement !== box, document.activeElement === box);
  focusSession();
  check("back in the window with a request waiting, the composer leaves the caret", document.activeElement !== box, document.activeElement === box);
  closeTerminal();
  const screen = {};
  pane.isConnected = true;
  pane.querySelector = () => screen;
  TERM = { focus() { document.activeElement = screen; }, dispose() {} };
  returns("terminal", () => document.activeElement === screen);
  TERM = null;
  delete pane.isConnected;
  delete pane.querySelector;
  document.activeElement = null;
  delete box.focus;
  delete box.blur;

  // --- the top bar's button follows the shown session ------------------------------------
  Terminal = class {
    constructor() { this.options = {}; this.parser = { registerOscHandler() {} }; this.buffer = { active: { baseY: 0 } }; }
    loadAddon() {} registerLinkProvider() {} open() {} onData() {} dispose() {}
    attachCustomKeyEventHandler() {} onScroll() {} onWriteParsed() {} onResize() {}
  };
  requestAnimationFrame = () => {};
  fillTermHistory = () => new Promise(() => {});
  AGENT_SESSIONS = { "rocket-pr-8": { view: "agent", agent: "claude" } };
  for (const [name, view] of [["rocket-pr-8", "terminal"], ["rocket-pr-9", "agent"]]) {
    mountTerminal(name);
    check(`opening ${name} points the top bar's button at it`, !button.hidden && button.dataset.session === name
      && button.dataset.view === view, [button.hidden, button.dataset]);
  }
  closeTerminal();
  check("closing the session takes the button away", button.hidden, button.hidden);

  // A hosted page opens its streams again once it is back in sight.
  const had = streams.length;
  mountAgentView(el("pv-term"), { session: "rocket-pr-9", agent: "claude", rest: { pr: "9", picks: {}, modes: {}, age: 90000 } });
  resumeSessionStream();
  check("a session that is not running gets no stream", streams.length === had, streams.length - had);
  mountAgentSession("rocket-pr-9");
  check("so its own view takes over once it starts", !AGENT_VIEW.rest && streams.length === had + 1, [AGENT_VIEW.rest, streams.length - had]);
  closeTerminal();

  // The popup owns a second stream. The mounted PR and its keys stay behind it.
  const dialog = el("ask-popup");
  dialog.querySelector = sel => el("quick-" + sel);
  dialog.showModal = () => { dialog.open = true; };
  dialog.close = () => { dialog.open = false; };
  el("askdim").hidden = el("compose").hidden = true;
  AUTO_READY = true;
  const under = PRVIEW;
  await openQuickAsk();
  const quick = QUICK_ASK;
  check("Quick Ask opens fresh over the same PR", dialog.open && PRVIEW === under && !quick.session, PRVIEW);
  check("Quick Ask uses the paste-aware prompt field", dialog.innerHTML.includes("<prompt-field") && quick.field === dialog.querySelector("prompt-field"));
  const beforeUpload = posts.length;
  let landed;
  quick.field.holdFor = (button, go) => { landed = go; return true; };
  quick.field.value = "My question";
  quick.select.value = "sonnet";
  quick.select.onchange();
  answer = { ok: true, status: 200, body: { ...listed, session: ask } };
  await quick.send();
  check("a pending attachment holds the send", !!landed && posts.length === beforeUpload);
  delete quick.field.holdFor;
  quick.field.value += "\n/drops/1234-abcdabcd/screenshot.png";
  quick.field.oninput();
  await landed();
  await later(5);
  let stream = streams.at(-1);
  check("a new question sends its model without a session", posts.at(-1)[1].model === "sonnet"
    && !posts.at(-1)[1].session && posts.at(-1)[1].text.endsWith("screenshot.png") && stream.url.includes("session=" + ask), posts.at(-1));
  const q = E("message", { role: "user", item: "question", turn: "turn", text: "My question" });
  deliver(stream, q, q, E("message", { role: "assistant", item: "reply", turn: "turn", text: "My answer" }),
    E("turn.end", { turn: "turn", status: "completed" }));
  await later(60);
  check("overlapping history appears once in Quick chat", quick.rows.length === 1 && quick.rows[0].answer === "My answer", quick.rows);
  const held = quick.events.at(-1), count = streams.length;
  pauseSessionStream();
  check("a page out of sight closes the popup's stream", stream.readyState === 2 && dialog.open, stream.readyState);
  resumeSessionStream();
  stream = streams.at(-1);
  deliver(stream, held);
  await later(60);
  check("the popup resumes from its last event without repeating a question", streams.length === count + 1
    && stream.url === `/api/agent?session=${ask}&after=${held.seq}` && quick.rows.length === 1, [stream.url, quick.rows]);
  stream.readyState = 2;
  stream.onerror();
  check("a popup stream the browser gave up on says it is reconnecting", quick.loading
    && quick.notice.textContent === "Reconnecting…", quick.notice.textContent);
  await later(AGENT_RETRY_MS + 100);
  stream = streams.at(-1);
  check("the popup opens that stream again after its last event", streams.length === count + 2
    && stream.url === `/api/agent?session=${ask}&after=${held.seq}` && !quick.loading
    && quick.notice.textContent !== "Reconnecting…", [streams.length - count, stream.url, quick.notice.textContent]);
  quick.field.value = "One more";
  quick.field.oninput();
  answer = { ok: false, status: 409, body: { error: "Refused" } };
  await quick.send();
  check("a refused send leaves the question ready to retry", quick.field.value === "One more"
    && quick.notice.textContent === "Refused", quick.notice.textContent);
  answer = new TypeError("Failed to fetch");
  await quick.send();
  check("a send that never arrives says the session could not be reached", quick.field.value === "One more"
    && quick.notice.textContent === "the board could not reach the session: TypeError: Failed to fetch", quick.notice.textContent);
  answer = { ok: true, status: 200, body: { ...listed, session: ask } };
  await quick.send();
  check("the retry sends only to Chat", posts.at(-1)[1].session === ask && posts.at(-1)[1].text === "One more"
    && quick.field.value === "", posts.at(-1));
  closeInnermostView(true);
  check("closing the popup releases only its stream", !dialog.open && !QUICK_ASK && stream.readyState === 2
    && PRVIEW === under, PRVIEW);
  await openQuickAsk();
  QUICK_ASK.show(ask, [question]);
  stream = streams.at(-1);
  stream.readyState = 2;
  stream.onerror();
  const reopened = streams.length;
  closeQuickAsk();
  await later(AGENT_RETRY_MS + 100);
  check("a popup closed before the retry opens no stream", !QUICK_ASK && streams.length === reopened, streams.length - reopened);

  const log = el("ask-log");
  log.querySelector = sel => el("log-" + sel);
  PRVIEW = "work:" + ask;
  mountAskTab(ask, [question]);
  check("the tab uses the same prompt field", ASK_TAB.field === log.querySelector("prompt-field"));
  ASK_TAB.field.value = "Draft reply";
  ASK_TAB.field.oninput();
  ASK_TAB.show(askNew(), [question]);
  check("a fresh question has a separate draft", !ASK_TAB.field.value, ASK_TAB.field.value);
  ASK_TAB.show(ask, [question]);
  check("switching back restores the reply", ASK_TAB.field.value === "Draft reply", ASK_TAB.field.value);

  // A new question follows the Chat default until the reader picks a model for it.
  const recordSetting = setBoardSetting;
  setBoardSetting = (key, value, render) => { STATE.settings[key] = value; render(); };
  const chatDefault = model => savePersonal({ "job_chat-question": model }, "all");
  const picked = ASK_TAB.select;
  ASK_TAB.show(askNew(), [question]);
  chatDefault("opus");
  check("an open new question takes a changed Chat default", picked.value === "opus", picked.value);
  ASK_TAB.field.value = "Half a question";
  ASK_TAB.field.oninput();
  chatDefault("haiku");
  check("with text typed too, which stays", picked.value === "haiku" && ASK_TAB.field.value === "Half a question",
    [picked.value, ASK_TAB.field.value]);
  STATE.settings.personal = { all: { "job_chat-question": "sonnet" }, repo: {} };
  renderModels();
  check("a poll brings a default changed in another window", picked.value === "sonnet", picked.value);
  picked.innerHTML = "an open list";
  renderModels();
  check("a poll without a change leaves the list alone", picked.innerHTML === "an open list", picked.innerHTML);
  for (const model of ["opus", ""]) {
    picked.value = model;
    picked.onchange();
    ASK_TAB.field.oninput();
    chatDefault("haiku");
    ASK_TAB.show(askNew(), [question]);
    check(`a picked ${model || "Claude default"} stays when the Chat default changes`, picked.value === model, picked.value);
    chatDefault("sonnet");
  }
  ASK_DRAFTS.delete(askNew());
  ASK_TAB.show(ask, [question]);
  chatDefault("opus");
  check("an existing conversation keeps its model", picked.value === "sonnet", picked.value);
  setBoardSetting = recordSetting;

  ASK_TAB.show(sessionNames().ask, []);
  check("the old shared conversation opens read only", ASK_TAB.archive && log.querySelector(".askbox").hidden);
  ASK_TAB.show(ask, [question]);
  const newer = { ...question, session: sessionNames().ask + "-cdcdcdcdcdcd" };
  const chatOpens = async questions => {
    const shown = [], last = askLast();
    openWorkSession = name => shown.push(name);
    answer = { ok: true, status: 200, body: { ok: true, questions } };
    await openAsk(false);
    openWorkSession = openReal;
    keepAskLast(last);
    return shown.join();
  };
  check("Chat opens the question read last again", await chatOpens([newer, question]) === ask, askLast());
  check("or the newest once that one is gone", await chatOpens([newer]) === newer.session, askLast());
  keepViews({ queue: ["pr=7"] });
  setViewHash("pr=7");
  check("the page's state keeps the last one for a reload", history.state.ask === ask
    && await chatOpens([newer, question]) === ask, history.state);
  ASK_TAB.show(askNew(), [question]);
  check("and a question not sent yet", await chatOpens([newer, question]) === askNew(), askLast());
  ASK_TAB.show(ask, [question]);
  openQuickAsk();
  check("a fresh Quick chat leaves the question read last", QUICK_ASK && await chatOpens([newer, question]) === ask, askLast());
  // Sends a new question from `pane` and does `meanwhile` before the board answers.
  const sendWhile = async (pane, meanwhile) => {
    pane.field.value = "A new question";
    const reply = holdAnswer(), sent = pane.send();
    meanwhile();
    reply({ ok: true, status: 200, body: { ok: true, questions: [newer, question], session: newer.session } });
    await sent;
  };
  await sendWhile(QUICK_ASK, closeQuickAsk);
  check("Chat opens the question asked from a Quick chat closed since", await chatOpens([question, newer]) === newer.session, askLast());
  ASK_TAB.show(askNew(), [question]);
  await sendWhile(ASK_TAB, () => ASK_TAB.show(ask, [question]));
  check("a question sent from Chat does not replace the one moved to meanwhile", await chatOpens([newer, question]) === ask, askLast());
  const before = posts.length;
  await ASK_TAB.act("work", { question: "My question", answer: "My answer" });
  check("the handoff only opens an editable new task prompt", !el("compose").hidden
    && el("todo-prompt").value.includes("My answer") && posts.length === before, el("todo-prompt").value);
  await todoAction("close");
  check("canceling keeps Chat open and starts nothing", !log.hidden && posts.length === before, posts);
  // As after a reload, when only the draft holds the prompt.
  el("todo-prompt").value = "";
  const replaced = [];
  askConfirm = async text => { replaced.push(text); return false; };
  await ASK_TAB.act("work", { question: "Another question", answer: "Another answer" });
  check("the handoff asks before it replaces a prompt only the draft holds", replaced.length === 1 && el("compose").hidden
    && composeDraft().text.includes("My answer"), [replaced, composeDraft()]);
  closeTerminal();
})();
