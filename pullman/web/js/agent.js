"use strict";

// ---------------------------------------------------------------------------
// The agent view: a session drawn from the driver's events (`docs/agent-driver.md`)
// instead of from its terminal. The history is the reader's own messages and the answers
// to them on one rail. A turn's work sits behind a link under its answer, the turns the
// reader had no part in fold into one line between, and what waits on the reader sits in
// a bar at the top.
// ---------------------------------------------------------------------------

// What differs between the agents. The view names these and nothing else.
const AGENT_SPECS = {
  claude: {
    name: "Claude", sigil: "/", busySend: "Queue", busyHint: "Sent at Claude's next step",
    modes: [["default", "Ask before acting"], ["acceptEdits", "Accept edits"], ["plan", "Plan only"],
      ["auto", "Auto"], ["dontAsk", "Refuse unless allowed"], ["bypassPermissions", "Never ask"]],
    modeTitle: "Permission mode, from the next turn",
    modeOf: value => ({ permission_mode: value }),
    modeValue: mode => (mode || {}).permission_mode || "default",
    run: "Allow", stop: "Deny", backgrounds: true, asides: true,
  },
  antigravity: {
    name: "Google Antigravity", sigil: "/", busySend: "Send", busyHint: "Use Later to queue a message",
    modes: [], modeTitle: "", modeValue: () => "",
    run: "Allow", stop: "Deny",
  },
  codex: {
    name: "Codex", sigil: "$", busySend: "Steer", busyHint: "Added to the running turn",
    modes: [["on-request|workspace-write", "On request · write"], ["untrusted|workspace-write", "Every command · write"],
      ["never|workspace-write", "Never ask · write"], ["on-request|read-only", "On request · read only"],
      ["never|danger-full-access", "Never ask · full access"]],
    modeTitle: "Approval policy and sandbox, from the next turn",
    modeOf: value => { const [approval_policy, sandbox] = value.split("|"); return { approval_policy, sandbox }; },
    modeValue: mode => `${(mode || {}).approval_policy || "on-request"}|${(mode || {}).sandbox || "workspace-write"}`,
    run: "Run", stop: "Decline", asides: true,
  },
};

// The single keys that answer a request, as `approve` decisions.
const AGENT_DECISION_KEYS = { y: "accept", a: "accept_session", n: "decline", x: "cancel" };
const AGENT_BUSY = new Set(["working", "waiting_approval", "waiting_input"]);
// The longest message that can still be a note on the work, in characters.
const AGENT_NOTE_MAX = 260;
// A message sent to the agent longer than this, or of more lines, shows its first lines.
const AGENT_SENT_MAX = 320;
const AGENT_SENT_LINES = 4;
// A silence of this many seconds between two entries of a turn is written out.
const AGENT_PAUSE = 240;
// A finished stretch of work shows this many of its first notes and of its last ones.
const AGENT_WORK_EDGE = 2;
// A long answer that is cut short renders only this many of its characters.
const AGENT_ANSWER_CUT = 1200;
// How far under the history's top edge a jump puts the reader's message, in pixels.
const AGENT_JUMP_TOP = 14;
// How much of what comes before a long report stays in sight above it when a session opens, in pixels.
const AGENT_REPORT_LEAD = 32;
// How long the history's scrollbar stays in sight after scrolling, in milliseconds, and how near
// its edge the pointer brings it back, in pixels.
const AGENT_BAR_MS = 1000;
const AGENT_BAR_NEAR = 24;
// How much of a message the list of the reader's messages holds, well past the lines it shows.
const AGENT_LISTED_MAX = 2000;
// What started a turn nobody sent: its word on the turn's line, then how a run counts it.
const AGENT_CAUSES = {
  command: ["Command", "1 finished command", "# finished commands"],
  agent: ["Agent", "1 finished agent", "# finished agents"],
  workflow: ["Workflow", "1 finished workflow", "# finished workflows"],
  task: ["Task", "1 background task", "# background tasks"],
  own: ["Woke up", "1 wake-up", "# wake-ups"],
};
// Claude's notice that a background task ended: which kind, its name, then how it went.
const AGENT_TASK_NOTICE = /^(Background command|Agent|Dynamic workflow) "(.*)" (completed|finished|failed|was stopped|is waiting)\b/;
// Matched at the start only, so a person quoting the tag mid-sentence is untouched. A message
// that arrived mid-turn is replayed as the bare tag, without the sentence before it.
const AGENT_PEER_LEAD = /^\s*(?:Another Claude session sent a message:\s*)?<(?:cross-session-message|teammate-message|agent-message)\b/;
const AGENT_PEER = /<(cross-session-message|teammate-message|agent-message)\b((?:[^>"]|"[^"]*")*)>([\s\S]*?)<\/\1>/g;
// The attribute that names the sender, by tag. A cross-session message's `from` is a socket path.
const AGENT_PEER_NAME = { "cross-session-message": "from-name", "teammate-message": "teammate_id", "agent-message": "from" };
// How the messages Pullman itself sends a session start, after a turn stopped short, a restart
// interrupted a question or its answer, or a pause ended. The log does not mark them, so their
// words tell them from the reader's.
const AGENT_BOARD_LEAD = /^(?:Your last turn (?:stopped on an error|was cut off)\b|The question or approval you last waited on is no longer open\b|The user answered the question you last waited on\b|Pullman paused this session\b)/;
// How a report that nothing changed opens, and one on a notice from a watch that is over. Agents say
// the second without looking at anything, so after a step the same words are about the work.
const AGENT_SAME = /^(?:no changes?|nothing (?:new|(?:has |have )?changed|to (?:do|report))|no response requested)\b/i;
const AGENT_STALE = /^(?:(?:that|this|another)\b.*\b(?:notice|watch(?:er|es)?|timer|monitor|leftover)\b|the\b.*\b(?:watch(?:er)?|monitor|timer)\b.*\b(?:expir|tim(?:ed|ing) out|clos(?:ed|ing)|ended|ran out|running out))/i;
// A report longer than this has something to say, however it opens.
const AGENT_QUIET_MAX = 400;
const AGENT_STATE_WORD = {
  starting: "starting", working: "working", waiting_approval: "waiting on you", waiting_input: "waiting on you",
  idle: "idle", exited: "exited", error: "error",
};
const AGENT_STATE_TONE = { starting: "accent", working: "accent", waiting_approval: "warn", waiting_input: "warn", error: "bad" };

// The mounted view, or null. One at a time, in the PR view's session box.
let AGENT_VIEW = null;
const CLIP_SVG = `<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.3" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M12.6 7.4l-4.9 4.9a2.9 2.9 0 0 1-4.1-4.1l5.3-5.3a1.9 1.9 0 0 1 2.7 2.7l-5.2 5.2a.9.9 0 0 1-1.3-1.3l4.6-4.5"/></svg>`;
const GAUGE_SVG = `<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.3" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M2.6 12a6.2 6.2 0 1 1 10.8 0M8 9.4l2.8-3.2"/></svg>`;
const SHIELD_SVG = `<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.4" stroke-linejoin="round" aria-hidden="true"><path d="M8 1.8 3 3.7v4c0 3 2.1 5.3 5 6.5 2.9-1.2 5-3.5 5-6.5v-4z"/></svg>`;
// The board's driver sessions by name, each `{agent, model, mode}`, as the board last
// reported them.
let AGENT_SESSIONS = {};
// When an answer other than the poll last named each session's view, as `performance.now()`.
// A poll asked before that answer is older than it and keeps the named view.
const SESSION_VIEW_NOTED = new Map();
// The mounted view's event stream, and the events it delivered that are not drawn yet.
let AGENT_STREAM = null;
let AGENT_INBOX = [];
// Whether the events are held until the board says the mounted view's history has all been sent.
let AGENT_HOLD = false;
// How long a stream the browser gave up on waits before it is opened again.
const AGENT_RETRY_MS = 2000;
// When a busy session refused a view switch or restart, by `<session>:<view>` or `<session>:restart`.
// A second press within `VIEW_SWITCH_FORCE_MS` forces it. A later one asks again, since other work
// may run by then.
const VIEW_SWITCH_ARMED = new Map();
const VIEW_SWITCH_FORCE_MS = 30000;
// The sessions the board is moving to the other view, each with the view it moves to.
const VIEW_MOVES = new Map();
// The loader over the session box while a session moves or its agent starts.
let MOVE_WAIT = null;

/* Whether new sessions start in the agent view, as Settings chose. */
function agentViewOn() {
  return boardSetting("session_view") === "agent";
}

/* The session the session box shows, in either view, or "". */
function shownSession() {
  return TERM_SESSION || (AGENT_VIEW && AGENT_VIEW.session) || "";
}

// ---------------------------------------------------------------------------
// Folding the events into turns
// ---------------------------------------------------------------------------
/* The conversation `events` describe: its state, its turns with their items, the
   requests by id in arrival order, and the latest usage. `sent` is a message the reader
   sent that the agent has not echoed yet, as `{text, at, after}`. */
function agentFold(events, sent) {
  const m = { state: "idle", turns: [], reqs: {}, order: [], usage: null, limits: null, cost: null, notes: [], held: [], skills: [], runs: [], tasks: [], queued: [], asides: [] };
  // `asks` holds the item of each request.
  const tools = {}, msgs = {}, asks = {};
  // When each message that waited in Claude's queue was written, by item. `wrote` on a message is that time.
  const waited = new Map();
  let writing = null;
  // The next live turn takes the notices logged while the process was down or starting. A turn
  // read back from history never does, since nobody started it from here.
  const claim = t => { t.notes.push(...m.held); m.held = []; };
  // A message without an `item` is the prompt a start waits to send. Its turn shows it until the
  // agent's echo takes its place, whatever the agent made of the words.
  const launching = q => q.item == null;
  const standsIn = t => !!t.prompt && t.prompt.id === "launch";
  const turnOf = (id, at) => {
    let t = m.turns.find(x => x.id === id);
    if (!t) {
      // `before` is the plan's limits as the turn started, so its line can say what it used.
      // `beat` is when the agent last did something, and `retry` since when it cannot reach its service.
      t = { id, n: m.turns.length + 1, at, end: null, status: "running", prompt: null, items: [],
        notes: [], cost: null, before: m.limits, limits: null, error: null, beat: at, retry: null };
      m.turns.push(t);
    }
    return t;
  };
  for (const ev of events) {
    const t = ev.turn != null ? turnOf(ev.turn, ev.at) : m.turns[m.turns.length - 1] || null;
    if (m.held.length && ev.turn != null && !ev.backfill) claim(t);
    // An event read back from history can be dated before one already logged.
    if (t && agentBeats(ev)) Object.assign(t, { beat: Math.max(t.beat, ev.at), retry: null });
    if (ev.type === "state") {
      // Notices still held when another start begins came from a start that served no turn.
      if (ev.state === "starting" && m.held.length) { (t ? t.items : m.notes).push(...m.held); m.held = []; }
      m.state = ev.state;
      if (!AGENT_BUSY.has(m.state)) writing = null;
      if (ev.state === "starting") m.queued = [];
      if (ev.state === "exited") {
        // A crashed process logs no resolution, and the process that resumes it never asked.
        for (const id of m.order) if (m.reqs[id].decision === undefined) m.reqs[id].decision = null;
        // A process that is gone logs no end for the calls it was on. `lost` marks those.
        for (const tl of Object.values(tools)) if (tl.status === "running") Object.assign(tl, { status: "failed", end: ev.at, lost: true });
        flowsLost(m, ev.at);
        for (const a of m.asides) if (a.answer == null && !a.error) a.error = "The session ended before it answered.";
        // Claude's background tasks and the messages it queued end with its process. A prompt
        // the start never sent stays, so its words are not lost.
        m.tasks = [];
        m.queued = m.queued.filter(launching);
      }
    } else if (ev.type === "turn.start" && !ev.backfill) {
      // The agent echoes a prompt only once it has handled it, so the turn shows the words the
      // driver sent until then.
      const said = ev.prompt ? ev : m.queued.find(launching);
      // Claude joins the messages it takes together, and the newest one ends the prompt and names its echo.
      const last = [...waited.values()].findLast(q => `\n${ev.prompt || ""}`.endsWith(`\n${q.text}`));
      if (said && !t.prompt) t.prompt = Object.assign({ t: "user", id: "launch", item: ev.item, at: ev.at, wrote: last?.at }, agentSent(ev.prompt || said.text));
      m.queued = m.queued.filter(q => !launching(q));
    } else if (ev.type === "turn.end" && t) {
      Object.assign(t, { status: ev.status, end: ev.at, error: ev.error || null, limits: m.limits });
      // A Claude resumed after losing a background agent opens and ends a turn without doing anything.
      // Older logs lack the notice that names the agent, so the turn has no prompt either. The
      // notices it claimed go back to `held` for the next live turn.
      if (t.status === "completed" && (!t.prompt || standsIn(t)) && !t.items.length) {
        m.turns.splice(m.turns.indexOf(t), 1);
        m.held.unshift(...t.notes);
      }
    } else if (ev.type === "message.delta" && t) {
      let it = msgs[ev.item];
      if (!it) { it = msgs[ev.item] = { t: "msg", id: ev.item, text: "", at: ev.at }; t.items.push(it); }
      it.text += ev.text;
      writing = it;
    } else if (ev.type === "message" && t && ev.role === "user") {
      const it = Object.assign({ t: "user", id: ev.item, at: ev.at, wrote: waited.get(ev.item)?.at }, agentSentBy(ev));
      waited.delete(ev.item);
      // The first words of a turn are its prompt. Any later ones steered it. A notice can come
      // before the prompt, since Claude retries a failing request before it echoes the words.
      if (standsIn(t) || !t.prompt && t.items.every(i => i.t === "note")) t.prompt = it;
      else t.items.push(Object.assign(it, { steer: true }));
    } else if (ev.type === "message" && t) {
      let it = msgs[ev.item];
      if (!it) { it = msgs[ev.item] = { t: "msg", id: ev.item, at: ev.at }; t.items.push(it); }
      if (writing === it) writing = null;
      Object.assign(it, { text: ev.text, phase: ev.phase || null });
    } else if (ev.type.startsWith("tool.") && t) {
      let tl = tools[ev.item];
      // A subagent's own steps name the tool call that started it.
      const caller = ev.parent != null ? tools[ev.parent] : null;
      if (!tl) {
        // A call read back from history logs only its end, so when it started is unknown.
        const at = ev.type === "tool.end" ? null : ev.at;
        tl = tools[ev.item] = { t: "tool", id: ev.item, status: "running", at, end: null, output: "", sub: [] };
        (caller ? caller.sub : t.items).push(tl);
      }
      if (ev.type === "tool.end") tl.lost = false;
      else {
        // Codex's daemon keeps a subagent running after `exited`, so one heard from again works
        // on. The driver then ends each of its steps that did not go on.
        for (const x of [tl, ...tl.sub, caller]) if (x && x.lost) Object.assign(x, { status: "running", end: null, lost: false });
      }
      if (ev.type === "tool.output") { tl.output += ev.text; continue; }
      const { type, seq, at, session, turn, item, parent, backfill, ...details } = ev;
      Object.assign(tl, { light: false }, details);
      // `cut` is the full length of an output the history holds only the start of, and `seq`
      // names the event the board has the whole of.
      if (type === "tool.end") tl.end = at;
      if (type === "tool.end" && "output" in ev) Object.assign(tl, { seq, cut: ev.cut || null });
    } else if (ev.type === "approval.request") {
      const { type, seq, session, ...r } = ev;
      m.reqs[ev.request] = Object.assign(r, { decision: undefined });
      m.order.push(ev.request);
      // The request keeps its call, so an edit shows the changes the call carries.
      if (tools[ev.item]) {
        tools[ev.item].asked = ev.request;
        m.reqs[ev.request].tool = tools[ev.item];
      }
      if (t) t.items.push(asks[ev.request] = { t: "req", id: `req:${ev.request}`, request: ev.request });
    } else if (ev.type === "approval.resolved") {
      const r = m.reqs[ev.request];
      if (r) Object.assign(r, { decision: ev.decision, settled: ev.at, replied: !!ev.replied });
      // An answer is the reader's own words, so it becomes a message of theirs where it was asked.
      if (asks[ev.request] && ev.answers) {
        Object.assign(asks[ev.request], { t: "user", at: ev.at, text: agentGivenWords(r, ev.answers), answered: agentAskedName(r) });
      }
    } else if (ev.type === "usage") {
      if (ev.limits) m.limits = ev.limits;
      if (ev.limits && t && t.status === "running") t.limits = ev.limits;
      // Only the last request's tokens fill the context. `tokens` counts a whole turn or thread.
      if (ev.last) m.usage = Object.assign({}, m.usage, { tokens: ev.last });
      if (ev.context_window) m.usage = Object.assign({}, m.usage, { window: ev.context_window });
      if (ev.total_cost_usd != null) m.cost = ev.total_cost_usd;
      if (t && ev.cost_usd != null) t.cost = (t.cost || 0) + ev.cost_usd;
    } else if (ev.type === "workflow") {
      flowFold(m, ev, t);
    } else if (ev.type === "workflow.now") {
      const run = m.runs.find(r => r.run === ev.run);
      if (run) run.doing = ev.text;
    } else if (ev.type === "skills") {
      m.skills = ev.skills || [];
    } else if (ev.type === "tasks") {
      m.tasks = ev.tasks || [];
    } else if (ev.type === "queued") {
      m.queued = ev.messages || [];
      for (const q of m.queued) if (!launching(q) && !waited.has(q.item)) waited.set(q.item, { text: q.text, at: ev.at });
    } else if (ev.type === "aside") {
      const { aside: id, thread, question, answer, error } = ev;
      if (question != null) m.asides.push({ id, thread, question });
      else Object.assign(m.asides.find(a => a.id === id) || {}, { answer, error });
    } else if (ev.type === "notice") {
      // A refused handoff logs this error instead of a workflow (see converge.Host.catch_up).
      if (t?.status === "completed" && ev.level === "error" && ev.text.startsWith("Converge: ")) flowHandoff(t);
      // A notice between turns follows the turn before it, so a newer turn never reads as its cause.
      // One logged while the process is down or starting comes from starting it again, so `held`
      // keeps it for the turn that start serves.
      const note = { t: "note", id: `note:${ev.seq}`, at: ev.at, level: ev.level, text: ev.text };
      if (t && ev.retry) {
        t.retry ??= ev.at;
        writing = null;
      }
      (!t ? m.notes : m.state === "exited" || m.state === "starting" ? m.held : t.items).push(note);
    }
  }
  if (sent) {
    // Claude echoes a prompt only once it has handled it, seconds into the turn, so the
    // turn the message started shows the words sent until then. `after` counts the turns
    // there were when it was sent, so an older turn never takes it.
    const last = m.turns[m.turns.length - 1];
    const t = m.turns.length > sent.after && last.status === "running" ? last : turnOf(`sent:${sent.at}`, sent.at);
    if (m.held.length) claim(t);
    if (!t.prompt) t.prompt = { t: "user", id: "sent", at: sent.at, text: flowPrompt(sent.text) };
  }
  // A reply cut off by a steer or the end of a turn may never get a closing message.
  // Only the agent's latest step in the current turn can still be streaming.
  const current = agentCurrent(m);
  if (writing && current && current.status === "running" && current.items.findLast(agentOwnStep) === writing) writing.live = true;
  return m;
}

/* Whether `ev` is the agent itself getting on with its turn. A subagent's steps, a message sent to
   the agent, a notice and a call's output, which a command in the background prints too, are not. */
const agentBeats = ev => ev.parent == null && (["tool.start", "tool.end", "message.delta", "approval.resolved", "retry.over"].includes(ev.type)
  || (ev.type === "message" && ev.role !== "user") || (ev.type === "usage" && !!ev.last));

/* What a user message says and, when the reader did not send it, who did: another session by
   its name, or Pullman. Claude wraps another session's message in a tag and follows it with a
   standing caution to the model, neither of which is the sender's words. */
function agentSent(text) {
  const raw = flowPrompt(String(text || ""));
  // The board sends the full workflow result back for the report. The pinned card
  // already holds the details, and the JSON is not a message from the reader.
  if (raw.startsWith("Pullman's Converge workflow returned. The board stamped the result.\n"))
    return { text: "Converge returned its result for the report.", from: "Pullman", board: true, report: true };
  const launch = /^(Run Pullman Converge for PR #\d+) in this worktree\.\nRead /.exec(raw);
  if (launch) return { text: launch[1], from: "Pullman", board: true };
  if (AGENT_BOARD_LEAD.test(raw)) return { text: raw, from: "Pullman", board: true };
  if (!AGENT_PEER_LEAD.test(raw)) return { text: raw };
  const found = [...raw.matchAll(AGENT_PEER)];
  if (!found.length) return { text: raw };
  const name = new RegExp(`(?:^|\\s)${AGENT_PEER_NAME[found[0][1]]}="([^"]*)"`).exec(found[0][2]);
  return { text: found.map(f => f[3].trim()).join("\n\n"), from: (name && name[1]) || "Another session" };
}

/* A user message as `agentSent` reads it. A background task's notice names that as its sender. */
const agentSentBy = ev => (ev.origin === "task" ? { text: String(ev.text || ""), from: "Background task", task: true } : agentSent(ev.text));

const agentPending = m => m.order.map(id => m.reqs[id]).filter(r => r.decision === undefined);
/* Whether a request waits for an answer. A subagent or a Converge run can ask while the agent's
   own turn is over. The composer is hidden meanwhile. */
const agentAsking = m => agentPending(m).length > 0;
const agentCurrent = m => m.turns[m.turns.length - 1] || null;

// ---------------------------------------------------------------------------
// Words
// ---------------------------------------------------------------------------
const agentCap = s => s.replace(/^./, c => c.toUpperCase());
const agentCount = (n, one, many) => (n === 1 ? one : many.replace("#", n));

/* A duration in seconds, tenths under a minute as a test run reports them. */
function agentDur(sec) {
  if (sec == null || sec < 0) return "";
  return sec < 60 ? `${sec.toFixed(1)}s` : fmtAge(sec);
}

/* A command without the `cd` it starts with, which would hide the command where the line is cut. */
const agentBareCommand = command => command.replace(/^cd \S+\s*(;|&&)\s*/, "");

/* A tool call's verb and subject. A plain tool names itself first, as in `Read path`. */
function agentVerb(tl) {
  if (tl.kind === "command") return ["Ran", tl.title];
  if (tl.kind === "file_change") {
    const change = ((tl.changes || [])[0] || {}).change;
    return [{ add: "Created", delete: "Deleted" }[change] || "Edited", tl.title];
  }
  if (tl.kind === "agent") return ["Agent", tl.title];
  if (tl.kind === "web_search") return ["Searched", tl.title];
  if (tl.kind === "mcp") return ["Called", tl.title];
  if (tl.kind === "image") return ["Viewed", tl.title];
  const [name, ...rest] = String(tl.title || "").split(" ");
  return [name, rest.join(" ")];
}

/* What a run of steps did, as one line: "Ran 2 commands, edited a file, ran a subagent". */
function agentStepWords(tools) {
  const count = test => tools.filter(test).length;
  const name = tl => agentVerb(tl)[0];
  const files = new Set(tools.filter(tl => tl.kind === "file_change").flatMap(tl => (tl.changes || []).map(c => c.path)));
  const plain = tl => tl.kind === "tool" && !["Read", "Grep", "Glob"].includes(name(tl));
  const parts = [
    [count(tl => tl.kind === "command"), "ran a command", "ran # commands"],
    [count(tl => tl.kind === "tool" && name(tl) === "Read"), "read a file", "read # files"],
    [count(tl => tl.kind === "tool" && ["Grep", "Glob"].includes(name(tl))), "searched once", "searched # times"],
    [files.size, "edited a file", "edited # files"],
    [count(tl => tl.kind === "web_search"), "searched the web", "searched the web # times"],
    [count(tl => tl.kind === "agent"), "ran a subagent", "ran # subagents"],
    [count(tl => plain(tl) || tl.kind === "mcp" || tl.kind === "image"), "used a tool", "used # tools"],
  ];
  return agentCap(parts.filter(([n]) => n).map(([n, one, many]) => agentCount(n, one, many)).join(", "));
}

const agentToolCount = t => t.items.filter(i => i.t === "tool").reduce((n, tl) => n + 1 + tl.sub.length, 0);
/* Whether turn `t`'s tool count may be short, because its subagents' steps come with the older part. */
const agentToolsLoading = t => !!AGENT_VIEW.until && t.items.some(i => i.t === "tool" && i.kind === "agent");

/* The files a turn changed, by base name, in the order it first touched them. */
function agentFiles(t) {
  const paths = t.items.filter(i => i.t === "tool" && i.kind === "file_change")
    .flatMap(tl => (tl.changes || []).map(c => c.path));
  return [...new Set(paths)].map(p => String(p).split("/").pop());
}

function agentStateChip(m) {
  return `<span class="chip ${AGENT_STATE_TONE[m.state] || ""}">${esc(AGENT_STATE_WORD[m.state] || m.state)}</span>`;
}

/* Whether a tool call waits on an approval nobody has answered yet. */
const agentToolWaiting = (tl, m) => !!tl.asked && !!m.reqs[tl.asked] && m.reqs[tl.asked].decision === undefined;
/* Whether a tool call runs, which one approved and still going does too. */
const agentToolRunning = (tl, m) => tl.status === "running" && !agentToolWaiting(tl, m);
/* Whether a tool call started a task that still runs in the background. */
const agentInBackground = (tl, m) => m.tasks.some(task => task.item === tl.id);

/* The tool call `item` of the conversation itself, not of a subagent, or null. */
function agentCall(m, item) {
  for (const t of m.turns) {
    const tl = t.items.find(i => i.t === "tool" && i.id === item);
    if (tl) return tl;
  }
  return null;
}

/* The background tasks started by a call of turn `t`. */
const agentTurnTasks = (t, m) => m.tasks.filter(task => t.items.some(i => i.t === "tool" && i.id === task.item));

/* Background tasks counted by kind: "2 agents and 1 command". */
function agentTaskWords(tasks) {
  const kind = task => (task.kind === "agent" || task.kind === "command" ? task.kind : "task");
  return andList(["agent", "command", "task"].map(k => [tasks.filter(task => kind(task) === k).length, k])
    .filter(([n]) => n).map(([n, k]) => agentCount(n, `1 ${k}`, `# ${k}s`)));
}

/* The agent's own steps and the reader's words. A detached subagent works beside the
   agent and its call can be logged late, as can a background task's notice. */
const agentOwnStep = i => (i.t === "tool" && !i.detached) || i.t === "msg" || (i.t === "user" && !i.task);

/* What turn `t` is on: a word, since when, and the newest call it runs, if any. */
function agentStep(t, m) {
  if (!t || t.status !== "running") return { word: "thinking", at: null };
  if (t.retry != null) return { word: "trying again", at: t.retry };
  const own = t.items.filter(agentOwnStep);
  const last = own.at(-1);
  if (last && last.t === "msg" && last.live) return { word: "writing", at: last.at };
  // Codex lists a command as in the background while it still waits on it. Only a later step or
  // reply shows that it went on.
  const wentOn = tl => agentInBackground(tl, m) && own.slice(own.indexOf(tl) + 1).some(i => i.t !== "user");
  const running = own.filter(i => i.t === "tool" && agentToolRunning(i, m) && !wentOn(i));
  if (!running.length) return { word: "thinking", at: t.beat };
  // A call that needed approval runs from the answer on.
  const since = running.map(tl => (tl.asked && m.reqs[tl.asked].settled) || tl.at);
  return { word: "running", at: Math.min(...since), tool: running.at(-1) };
}

/* What the agent is doing right now, in a few words. */
function agentNowDoing(m) {
  const { word, tool } = agentStep(agentCurrent(m), m);
  if (word === "writing") return word;
  if (tool) return `${word} ${agentVerb(tool)[1]}`;
  const waiting = agentPending(m).length;
  if (waiting) return `waiting for ${waiting === 1 ? "your answer" : `${waiting} answers`}`;
  if (m.state === "starting") return "starting up. A message waits until it runs";
  if (m.state === "exited") return "not running. A message resumes it";
  if (m.state === "error") return "stopped on an error";
  return AGENT_BUSY.has(m.state) ? word : "ready for a message";
}

/* Why a turn stopped short, or "" for a turn that ran to its end. */
function agentStoppedShort(t) {
  if (t.status === "failed") return `Failed${t.error ? `: ${t.error}` : "."}`;
  return t.status === "interrupted" ? "Interrupted." : "";
}

// ---------------------------------------------------------------------------
// Rendering
// ---------------------------------------------------------------------------
/* Whether the reader opened (`key`) or closed (`-key`) a fold, else `dflt`. A fold whose
   `items` hold the tool call picked in the list of background tasks is marked open, even
   over the reader's fold, so every fold on the way to the call opens and stays open. */
function agentOpen(key, dflt, items) {
  const open = AGENT_VIEW ? AGENT_VIEW.open : new Set();
  if (items && AGENT_VIEW && AGENT_VIEW.reveal != null && items.some(i => i.id === AGENT_VIEW.reveal)) {
    open.delete(`-${key}`);
    open.add(key);
  }
  if (open.has(key)) return true;
  if (open.has(`-${key}`)) return false;
  return !!dflt;
}

function agentToolMeta(tl, m) {
  if (agentToolWaiting(tl, m)) return "needs approval";
  if (tl.status === "running") return "running";
  if (tl.status === "declined") return "declined";
  const dur = tl.end != null && tl.at != null ? agentDur(tl.end - tl.at) : "";
  if (tl.kind === "command") {
    return [tl.exit_code != null && tl.exit_code !== 0 ? `exit ${tl.exit_code}` : "", dur].filter(Boolean).join(" · ");
  }
  if (tl.kind === "file_change" && (tl.changes || []).length > 1) return agentCount(tl.changes.length, "", "# files");
  return dur;
}

const PATH_LINK = `<a class="pathlink" role="link" tabindex="0" data-agact="reveal"`;

/* Wraps each file path in `html` in a link that shows the file, as the terminal
   does, and makes `mdInline`'s links to local files such links. `html` must be built
   from `esc`-ed text: every `<…>` in it is then a tag the page wrote, and the text
   between two tags unescapes to what was written. */
function linkPaths(html) {
  if (!desktopCan("reveal")) return html;
  let inLink = false, afterClose = false;
  return html.split(/(<[^>]*>)/).map((part, i, parts) => {
    if (i % 2) {
      inLink = part !== "</a>" && (inLink || /^<a[\s>]/.test(part));
      afterClose = part.startsWith("</");
      return part.replace(/^<a(?= data-path=)/, PATH_LINK);
    }
    if (inLink || !part) return part;
    const text = unesc(part);
    // `<code>x</code>/a/b` is one word to the reader, so `/a/b` is not a path there.
    const paths = findPaths(text, parts[i - 1] === "<code>").filter(found => found.start || !afterClose);
    if (!paths.length) return part;
    let at = 0, out = "";
    for (const { start, end, path } of paths) {
      // No `href`, which would navigate the page. The click is `agentAct`'s.
      out += `${esc(text.slice(at, start))}${PATH_LINK}`
        + ` data-path="${esc(path)}">${esc(text.slice(start, end))}</a>`;
      at = end;
    }
    return out + esc(text.slice(at));
  }).join("");
}

const agentInline = text => linkPaths(mdInline(text));

// `.agquiet` is a flex row, so the span keeps text and links wrapping as one run.
const agentNotice = note => `<div class="agquiet ${esc(note.level || "")}"><span>${agentInline(note.text)}</span></div>`;

/* The step a run of them is on: one waiting for an approval, else the newest one running,
   else the last. */
function agentStepNow(steps, m) {
  const newest = [...steps].reverse();
  const step = newest.find(s => agentToolWaiting(s, m)) || newest.find(s => agentToolRunning(s, m)) || newest[0];
  if (!step) return "";
  const [verb, subject] = agentVerb(step);
  return `<span class="agnow"><span>${esc(verb)}</span><span class="t">${esc(agentBareCommand(subject))}</span>`
    + `${agentToolWaiting(step, m) ? `<span class="t-warn">needs approval</span>` : ""}</span>`;
}

/* A subagent as one line with the step it is on. Opened, it gives its answer, under its
   steps folded into one line. */
function agentSubRow(tl, m, dflt) {
  const open = agentOpen(tl.id, dflt);
  // A call can end while its subagent still works: Codex ends one once the subagent is spawned,
  // and Claude one it moves to the background. `background` marks those, and their end says
  // nothing about the subagent's. A call that failed ended the subagent too, so a step whose
  // end was never logged does not count.
  const running = agentToolRunning(tl, m) || agentInBackground(tl, m) || (tl.status === "completed" && tl.sub.some(s => s.status === "running"));
  const took = running ? (tl.at != null ? ageSpan(tl.at, "", true) : "") : tl.background ? "" : esc(agentToolMeta(tl, m));
  const { until } = AGENT_VIEW;
  const meta = [until ? "" : agentCount(tl.sub.length, "1 step", "# steps"), took].filter(Boolean).join(" · ");
  const state = running ? "running" : agentToolWaiting(tl, m) ? "pending"
    : { failed: "failed", declined: "skipped" }[tl.status] || (tl.background ? "background" : "passed");
  const steps = tl.sub.length > 1 ? agentGroup(tl.sub, `${tl.id}:steps`, m, false, running)
    : tl.sub.map(s => agentToolRow(s, m, false)).join("");
  const answer = tl.output ? `<div class="am">${linkPaths(mdBlocks(tl.output))}</div>` : "";
  return `<div class="tl k-agent${open ? " open" : ""}">`
    + `<button class="tlh" data-agact="fold" data-key="${esc(tl.id)}" data-open="${open ? 1 : 0}">`
    + `${checkGlyph(state)}<span class="t">${esc(tl.title)}</span>${running && !open ? agentStepNow(tl.sub, m) : ""}`
    + `<span class="m${tl.status === "failed" ? " bad" : ""}">${meta}</span><span class="chev">›</span></button>`
    + `${open ? `<div class="agsub">${steps + answer || `<div class="agquiet">${until ? "Loading the steps…" : "No steps yet."}</div>`}</div>` : ""}</div>`;
}

/* Says that a drawn output is cut, and notes it for `agentLoadOutputs`. */
function agentCutNote(tl) {
  const v = AGENT_VIEW;
  if (!v.outputs.has(tl.seq)) v.outputs.set(tl.seq, "wanted");
  const { error } = v.outputs.get(tl.seq);
  const shown = `Showing the first ${tl.output.length.toLocaleString("en-US")} of ${tl.cut.toLocaleString("en-US")} characters.`;
  if (!error) return `<div class="agquiet"><span>${shown} Loading the rest…</span></div>`;
  return `<div class="agquiet error"><span>${shown} The rest could not be loaded: ${esc(error)}</span>`
    + `<button class="agmore" data-agact="output" data-seq="${esc(tl.seq)}">Try again</button></div>`;
}

/* Fetches the whole of the next cut output that was drawn. It takes the cut one's place in the
   held events, so every later fold has it. One at a time, since a group opens all its failed
   steps at once and the board reads through the log for each. */
async function agentLoadOutputs(v) {
  const states = [...v.outputs];
  const next = states.find(([, state]) => state === "wanted");
  if (!next || states.some(([, state]) => state === "loading")) return;
  const [seq] = next;
  v.outputs.set(seq, "loading");
  try {
    const output = await fetchAgentOutput(v.session, seq);
    Object.assign(v.events.find(ev => ev.seq === seq), { output, cut: null });
    v.outputs.delete(seq);
    v.m = agentFold(v.events, v.sent);
  } catch (err) {
    v.outputs.set(seq, { error: err.message });
  }
  if (AGENT_VIEW === v) agentRender(true);
}

async function fetchAgentOutput(session, seq) {
  const res = await fetch(`${API}agent/output?session=${encodeURIComponent(session)}&seq=${seq}`)
    .catch(err => { throw new Error(`the board could not be reached: ${err}`); });
  const body = await res.json().catch(() => ({}));
  if (!res.ok || !body.ok) throw new Error(body.error || `the board refused it (${res.status})`);
  return body.output;
}

function agentToolBody(tl, m) {
  const parts = [];
  if (tl.kind === "file_change") {
    parts.push(`<div class="agfiles">${(tl.changes || []).map(c =>
      `<div><span class="ch">${esc(c.change || "update")}</span>${esc(c.path)}</div>`).join("")}</div>`);
  }
  if (tl.output) parts.push(`<pre class="agout">${esc(tl.output)}</pre>`);
  if (tl.cut) parts.push(agentCutNote(tl));
  if (tl.cwd) parts.push(`<div class="agcwd">in ${esc(tl.cwd)}</div>`);
  return `<div class="tlb">${parts.join("") || `<div class="agquiet">${tl.light ? "Loading…" : "No output."}</div>`}</div>`;
}

/* One tool call. `dflt` is whether it starts open. */
function agentToolRow(tl, m, dflt) {
  if (tl.kind === "agent") return agentSubRow(tl, m, dflt);
  const open = agentOpen(tl.id, dflt);
  const [verb, subject] = agentVerb(tl);
  const behind = agentInBackground(tl, m);
  const glyph = agentToolRunning(tl, m) || behind ? checkGlyph("running")
    : tl.status === "failed" ? checkGlyph("failed") : tl.status === "declined" ? checkGlyph("skipped") : "";
  const meta = behind ? "in the background" : agentToolMeta(tl, m);
  return `<div class="tl k-${esc(tl.kind)}${open ? " open" : ""}">`
    + `<button class="tlh" data-agact="fold" data-key="${esc(tl.id)}" data-open="${open ? 1 : 0}">`
    + `<span class="v">${esc(verb)}</span>${glyph}<span class="t">${esc(subject)}</span>`
    + `<span class="m${tl.status === "failed" ? " bad" : ""}">${esc(meta)}</span><span class="chev">›</span></button>`
    + `${open ? agentToolBody(tl, m) : ""}</div>`;
}

/* A run of steps, folded into one line. A `live` one also shows its subagents and the step
   it is on. `dflt` is whether it starts open, which a live run of subagents alone does. */
function agentGroup(tools, key, m, live, dflt = live && tools.every(tl => tl.kind === "agent")) {
  const open = agentOpen(key, dflt, tools);
  const running = tools.some(tl => agentToolRunning(tl, m) || agentInBackground(tl, m));
  const failed = tools.some(tl => tl.status === "failed");
  const row = tl => agentToolRow(tl, m, tl.status === "failed");
  const agents = tools.filter(tl => tl.kind === "agent"), steps = tools.filter(tl => tl.kind !== "agent");
  const busy = steps.some(tl => tl.status === "running");
  const body = open ? `<div class="grpb${steps.length ? "" : " subs"}">${tools.map(row).join("")}</div>`
    : live && steps.length ? `<div class="grpb subs">${agents.map(row).join("")}${busy || !agents.length ? agentStepNow(steps, m) : ""}</div>` : "";
  return `<div class="grp${open ? " open" : ""}">`
    + `<button class="grph" data-agact="fold" data-key="${esc(key)}" data-open="${open ? 1 : 0}">`
    + `${running ? checkGlyph("running") : failed ? checkGlyph("failed") : ""}<span>${esc(agentStepWords(tools))}</span>`
    + `<span class="chev">›</span></button>${body}</div>`;
}

/* When something happened: the time, with the day on a line under it unless that is today. */
function agentStamp(at) {
  const full = new Date(at * 1000).toLocaleDateString("en-US", { weekday: "short", month: "short", day: "numeric", year: "numeric" });
  return `<span class="mono" title="${esc(`${full}, ${fmtClock(at)}`)}">${esc(fmtClock(at))}</span>`
    + (sameDay(at, now()) ? "" : `<span class="mono day">${esc(fmtDay(at))}</span>`);
}

/* One entry of an open turn on the rail: who it is from and when in the gutter, the
   rail's mark, then the entry itself. */
function agentRow(cls, who, at, body) {
  const time = at != null ? agentStamp(at) : "";
  return `<div class="agrow ${cls}"><span class="at"><span>${who ? `<b>${esc(who)}</b>` : ""}${time}</span></span>`
    + `<span class="rail"><span><i></i></span></span><div class="body">${body}</div></div>`;
}

/* A line beside the rail that is no entry of its own: a pause, a request, a notice. */
function agentAside(cls, body) {
  return `<div class="agrow aside ${cls}"><span class="at"></span><span class="rail"></span><div class="body">${body}</div></div>`;
}

/* Splits off the skill a message starts with, as `[skill, rest]`, or `["", text]`. */
function agentSkill(text, spec) {
  const skill = new RegExp(`^(\\${spec.sigil}[\\w:-]+)(?=\\s|$)`).exec(text);
  return skill ? [skill[1], text.slice(skill[1].length)] : ["", text];
}

const agentSkillChip = skill => `<span class="skill">${esc(skill)}</span>`;

/* Whether a message is too long to show whole unasked. An answer may run `times` as long. */
const agentLong = (text, times = 1) => text.length > times * AGENT_SENT_MAX || text.split("\n").length > times * AGENT_SENT_LINES;

/* A message sent to the agent, by the reader, another session, a task or Pullman. A long one shows
   its first lines, so it cannot push the reports and the work out of sight. */
function agentUserRow(it, t, spec) {
  const [skill, rest] = agentSkill(it.text, spec);
  const body = linkPaths(chipPaths(skill ? agentSkillChip(skill) + esc(rest) : mdInline(it.text), true));
  const long = agentLong(it.text);
  const key = `${t.id}:m:${it.id}`;
  const all = !long || agentOpen(key, false);
  const from = [it.from ? `<b>${esc(it.from)}</b>${it.task || it.board ? "" : "<span>another session</span>"}` : "",
    it.answered != null ? `<span>answered ${esc(it.answered)}</span>` : "",
    it.steer ? `<span>${spec === AGENT_SPECS.codex ? "steered the running turn" : "sent while it worked"}</span>` : "",
    it === t.prompt && upnextFrom(t) ? "<span>sent from Up next</span>" : ""].join("");
  const more = long ? `<button class="more" data-agact="fold" data-key="${esc(key)}" data-open="${all ? 1 : 0}">${all ? "Show less" : "Show all"}</button>` : "";
  return agentRow(`user${it.from ? " peer" : ""}`, it.task ? "Task" : it.board ? "Pullman" : it.from ? "Session" : "You", it.at,
    `<div class="um${it.steer ? " steer" : ""}" data-msg="${esc(it.id)}">${from ? `<div class="from">${from}</div>` : ""}`
    + `<div class="txt${all ? "" : " clamp"}">${body}</div>${more}</div>`);
}

const AGENT_DECIDED = {
  accept: "allowed", accept_session: "allowed for this session", decline: "declined", cancel: "declined, turn stopped",
};

/* What a question request asked about, in a few words. */
function agentAskedName(r) {
  const qs = r.questions || [];
  return qs.length > 1 ? `${qs.length} questions` : (qs[0] || {}).header || r.title || "Question";
}

/* The reader's `answers` to request `r`. Those to several questions get a line each. */
function agentGivenWords(r, answers) {
  const qs = (r.questions || []).filter(q => q.secret || answers[q.id] != null);
  return qs.map(q => (r.questions.length > 1 ? `${q.header || q.question}: ` : "") + agentAnswerWords(q, answers[q.id])).join("\n");
}

/* A request once it is settled, where no tool row or message of the reader's already shows it. A
   null decision was made elsewhere, so the reader's own pick may never have arrived. */
function agentResolved(r) {
  const word = r.decision ? AGENT_DECIDED[r.decision] : "answered elsewhere, or no longer asked";
  if (r.kind === "question") {
    // An older log says that a question was answered, but not how.
    const how = r.decision === "accept" ? "" : `: <b>${esc(word)}</b>`;
    return `<div class="agdone"><span class="v">Answered</span>${esc(agentAskedName(r))}${how}</div>`;
  }
  return `<div class="agdone"><span class="v">Asked</span>${esc(r.title)}: <b>${esc(word)}</b></div>`;
}

/* Whether a message is shaped like a note: a short single paragraph. Codex names its
   final answer, which is never a note. */
function agentNoteShaped(it) {
  const text = String(it.text || "").trim();
  return it.phase !== "final_answer" && !text.includes("\n") && text.length <= AGENT_NOTE_MAX;
}

/* Whether the message at `i` of `items` is a report to the reader. A message shaped
   like a note and said just before a step is a note on the work instead. */
function agentIsReport(items, i) {
  const it = items[i];
  if (it.live || !agentNoteShaped(it)) return true;
  const next = items[i + 1];
  return !next || next.t !== "tool";
}

/* The first and last time known among a stretch's notes and steps. A step read back
   from history has no start. */
function agentSpan(parts) {
  const at = parts.flatMap(p => (p.t === "tool" ? [p.at, p.end] : [p.at])).filter(x => x != null);
  return at.length ? [Math.min(...at), Math.max(...at)] : [null, null];
}

/* The work between two reports: one line on the rail saying how long it took, what it
   did and when, then its notes on cards with the steps after each as small lines. A
   finished stretch of many notes shows only its first and last few until the reader
   opens it. A stretch without notes shows only its line until opened. `last` marks a
   stretch that has not ended, which stays open while the turn runs. */
function agentWorkHTML(parts, t, m, last) {
  const live = t.status === "running";
  const tools = parts.filter(p => p.t === "tool");
  const running = tools.some(tl => [tl, ...tl.sub].some(x => x.status === "running"));
  const working = live && (last || running);
  const key = `${t.id}:w:${parts[0].id}`;
  const notes = parts.filter(p => p.t !== "tool");
  // Hiding a single note behind a row of its own would save nothing.
  const trims = notes.length > 2 * AGENT_WORK_EDGE + 1;
  const foldable = !notes.length || trims;
  const open = foldable && agentOpen(key, working, parts);
  const [from, to] = agentSpan(parts);
  const took = working ? (from != null ? ageSpan(from, "", true) : "") : to > from ? esc(fmtShort(to - from)) : "";
  const ended = from == null ? "" : `${sameDay(from, to) ? "" : `${fmtDay(to)} `}${fmtClock(to)}`;
  const until = from == null ? "" : working ? "to now" : ended !== fmtClock(from) ? `to ${ended}` : "";
  const failed = tools.filter(tl => tl.status === "failed").length;
  const did = [agentStepWords(tools), agentCount(notes.length, "1 note", "# notes")].filter((w, i) => i === 0 || notes.length).join(", ");
  const line = `<span class="w">${working ? "Working" : "Worked"}${took ? ` ${took}` : ""}</span>`
    + `<span class="s">${esc(did)}${failed ? ` · <span class="bad">${failed} failed</span>` : ""}</span>`
    + `<span class="m">${esc(until)}</span>`;
  const head = foldable
    ? `<button class="agworkh" data-agact="fold" data-key="${esc(key)}" data-open="${open ? 1 : 0}"><span class="chev">›</span>${line}</button>`
    : `<div class="agworkh"><span class="chev"></span>${line}</div>`;
  const out = [agentRow(`work${open || !foldable ? " open" : ""}${failed ? " bad" : ""}${working ? " live" : ""}`, "", from, head)];
  if (!notes.length && !open) return out.join("");
  // Folded, the notes between the first and the last few give way to one row that opens them.
  const hidden = trims && !open ? new Set(notes.slice(AGENT_WORK_EDGE, -AGENT_WORK_EDGE)) : new Set();
  // A step belongs with the note before it, so it hides with that note.
  let skipped = false;
  const shown = new Set(parts.filter(p => {
    if (p.t !== "tool") skipped = hidden.has(p);
    return !skipped;
  }));
  const steps = parts.length - shown.size - hidden.size;
  let run = [];
  const flush = end => {
    if (!run.length) return;
    out.push(agentRow("sub steps", "", null, run.length === 1
      ? agentToolRow(run[0], m, false)
      : agentGroup(run, `${t.id}:${run[0].id}`, m, live && last && end)));
    run = [];
  };
  for (const p of parts) {
    if (p === notes[AGENT_WORK_EDGE] && hidden.size) {
      flush(false);
      out.push(agentRow("sub rest", "", null, `<button class="agmore" data-agact="fold" data-key="${esc(key)}" data-open="0">`
        + `Show ${hidden.size} more notes${steps ? `<span> · ${agentCount(steps, "1 step", "# steps")}</span>` : ""}</button>`));
    }
    if (!shown.has(p)) continue;
    if (p.t === "tool") { run.push(p); continue; }
    flush(false);
    out.push(agentRow("sub said", "", p.at, `<div class="agnote" data-said="${esc(p.id)}">${agentInline(p.text.trim())}</div>`));
  }
  flush(true);
  return out.join("");
}

/* Something the agent said to the reader, on the rail. A long one shows its start unless it is
   `full` or the reader asked for all of it. `meta` goes on the line under it, `below` after that. */
function agentAnswerRow(it, spec, full, meta = "", below = "") {
  const key = `ans:${it.id}`;
  const long = !full && !it.live && agentLong(it.text, 2);
  const all = !long || agentOpen(key, false);
  // Only the start of a cut answer is rendered, so a long history stays quick to draw.
  const start = it.text.slice(0, AGENT_ANSWER_CUT);
  const text = all ? it.text : start.slice(0, start.lastIndexOf(" ") + 1 || AGENT_ANSWER_CUT);
  const more = long ? `<button class="agmore" data-agact="fold" data-key="${esc(key)}" data-open="${all ? 1 : 0}">${all ? "Show less" : "Show all"}</button>` : "";
  return agentRow("rep", spec.name, it.at, `<div class="agrep${all ? "" : " cut"}" data-said="${esc(it.id)}"><div class="am${it.live ? " live" : ""}">${linkPaths(mdBlocks(text))}</div></div>`
    + (more || meta ? `<div class="agmeta">${more}${meta}</div>` : "") + below);
}

/* The row that ends the history while a turn runs: what the agent is on and for how long. The agents
   log nothing while they think or write a command, so without it the history reads as finished. */
function agentNowRow(m) {
  const t = agentCurrent(m);
  // A message just sent stands in for its turn before the agent reports that it works.
  const sent = m.state === "idle" && !!t && !!t.prompt && t.prompt.id === "sent";
  if (!t || t.status !== "running" || (m.state !== "working" && !sent) || agentPending(m).length) return "";
  const { word, at } = agentStep(t, m);
  return agentRow("sub now", "", null, `<div class="agnow">${checkGlyph("running")}<span>${agentCap(word)}</span>${ageSpan(at, "", true)}</div>`);
}

/* A silence between two entries, written out. Before a turn's first words the session
   was at rest, waiting for whoever sent them. Inside a turn only the time is known. */
function agentPause(sec, before) {
  if (!(sec >= AGENT_PAUSE)) return "";
  if (!before) return agentAside("gap", `${esc(fmtShort(sec))} later`);
  return before.from ? agentAside("gap", `Idle for ${esc(fmtShort(sec))}`) : agentAside("gap you", `Waited ${esc(fmtShort(sec))} for you`);
}

/* The items of a turn that draw something. A settled request shows as its step, and a
   message without words shows nothing. A subagent's step can still be loading (see `_light_event`). */
function agentTurnItems(t, m) {
  const asked = new Set(t.items.flatMap(i => (i.t === "tool" ? [i, ...i.sub] : [])).map(tl => tl.asked));
  const loading = r => !!AGENT_VIEW?.until && r.parent != null && r.kind !== "question" && !r.tool;
  const inStep = r => r.decision !== undefined && (asked.has(r.request) || loading(r));
  return t.items.filter(it => !(it.t === "req" && inStep(m.reqs[it.request]))
    && !(it.t === "msg" && !it.live && !String(it.text || "").trim()));
}

/* A turn's items on one rail. A report reads in full beside the agent's name and the
   time. The notes and steps between two reports fold into one line. `prev` is the
   turn before it. */
function agentTurnBody(t, m, spec, prev) {
  const items = agentTurnItems(t, m);
  // Each chunk is `[html, from, to]`, or a stretch of work as `{ parts }`.
  const chunks = [];
  // The prompt heads the turn's line, so the rail starts with what came after it.
  if (t.prompt) {
    const rest = prev && prev.end != null && t.prompt.at != null ? t.prompt.at - prev.end : 0;
    chunks.push([agentPause(rest, t.prompt), t.prompt.at, t.prompt.at]);
  }
  // The notices from starting the session for this turn came before its prompt, so they mark no pause.
  for (const it of t.notes) chunks.push([agentAside("", agentNotice(it))]);
  // `tail` is the stretch of work no report has ended yet.
  let work = null, tail = null;
  const last = agentApprovals(m).at(-1);
  items.forEach((it, i) => {
    const r = it.t === "req" ? m.reqs[it.request] : null;
    if (r && r.decision === undefined && r.kind !== "question" && r !== last) return;
    if (it.t === "tool" || (it.t === "msg" && !agentIsReport(items, i))) {
      if (!work) chunks.push(tail = work = { parts: [] });
      work.parts.push(it);
      return;
    }
    work = null;
    if (it.t === "req") {
      if (r.decision === undefined) chunks.push([agentRow("ask", "Asks you", null, r.kind === "question" ? agentAskCard(r) : agentApprovalCard(m, spec))]);
      else chunks.push([agentAside("", agentResolved(r))]);
    } else if (it.t === "msg") {
      // A message shaped like a note at the end of a running turn can still become a note
      // on the work above it, so that work has not ended yet.
      if (!(t.status === "running" && i === items.length - 1 && agentNoteShaped(it))) tail = null;
      chunks.push([agentAnswerRow(it, spec, true), it.at, it.at]);
    } else if (it.t === "user") chunks.push([agentUserRow(it, t, spec), it.at, it.at]);
    else if (it.t === "note") chunks.push([agentAside("", agentNotice(it)), it.at, it.at]);
  });
  let end = null;
  return chunks.map(c => {
    const [html, from, to] = c.parts ? [agentWorkHTML(c.parts, t, m, c === tail), ...agentSpan(c.parts)] : c;
    const gap = end != null && from != null ? agentPause(from - end, null) : "";
    if (to != null) end = to;
    return gap + html;
  }).join("");
}

/* What a turn cost, or how much of the plan's shortest limit it used, for the turn's line. */
function agentTurnSpend(t) {
  if (t.cost != null) return `$${t.cost.toFixed(2)}`;
  for (const [key, name] of AGENT_WINDOWS) {
    const a = t.before && t.before[name], b = t.limits && t.limits[name];
    if (!a || !b) continue;
    const used = b.used_percentage - a.used_percentage;
    // Less than before means the window reset during the turn.
    return `${key} +${Math.round(used < 0 ? b.used_percentage : used)}%`;
  }
  return "";
}

/* Whether nobody sent turn `t`: a background task's notice started it, or Claude did with no
   prompt at all. Claude echoes a prompt before it answers, so a turn that opens with its own
   work had none. */
function agentAuto(t, spec) {
  if (t.prompt) return !!t.prompt.task;
  const first = t.items.find(i => i.t !== "note");
  return spec === AGENT_SPECS.claude && !!first && (first.t !== "user" || first.answered != null);
}

/* The messages the reader sent in turn `t`, oldest first: its prompt, any sent while it ran, and
   their answers to its questions. */
const agentMine = t => (t.prompt ? [t.prompt] : []).concat(t.items.filter(i => i.t === "user")).filter(i => !i.from);

/* Whether the reader had no part in turn `t`: nobody sent it, or another session, a task or
   Pullman did, and the reader wrote nothing while it ran. */
const agentApart = (t, spec) => !agentMine(t).length && (agentAuto(t, spec) || !!(t.prompt && t.prompt.from));

/* What started a turn nobody sent, as `{ kind, name, bad }`. `kind` is a key of `AGENT_CAUSES`.
   Only a notice in Claude's own words names its task, so any other one is a plain task. */
function agentCause(t) {
  if (!t.prompt) return { kind: "own", name: "", bad: false };
  const found = AGENT_TASK_NOTICE.exec(t.prompt.text.split("\n")[0]);
  if (!found) return { kind: "task", name: "", bad: false };
  const kind = { "Background command": "command", Agent: "agent", "Dynamic workflow": "workflow" }[found[1]];
  return { kind, name: found[2], bad: found[3] === "failed" || found[3] === "was stopped" };
}

/* Text `s` without the heading, list or quote mark it opens with. */
const agentUnmarked = s => s.replace(/^(#{1,6}|[-*+>])\s+/, "");

/* The first line of the last thing the agent said in turn `t`, without the mark of a
   heading, a list or a quote, or "". */
function agentReport(t) {
  const said = t.items.filter(i => i.t === "msg" && String(i.text || "").trim()).at(-1);
  const line = said ? said.text.trim().split("\n")[0] : "";
  return agentUnmarked(line);
}

/* The sentence turn `t`'s report opens with, as plain text, or "". */
function agentOpening(t) {
  return agentReport(t).replace(/\*\*|`/g, "").split(/(?<=[.!?:])\s/)[0];
}

/* A turn's facts for its line: its tools, how long it took and what it cost. */
function agentTurnFacts(t) {
  return [agentToolsLoading(t) ? "" : agentCount(agentToolCount(t), "1 tool", "# tools"),
    t.status === "running" ? "running" : agentDur(t.end - t.at), agentTurnSpend(t)].filter(Boolean).join(" · ");
}

/* Whether turn `t` runs or holds a request the reader has not answered. A request made between
   turns names no turn, so the turn that holds it counts. */
const agentActive = (t, m) => t.status === "running" || t.items.some(i => i.t === "req" && m.reqs[i.request].decision === undefined);

/* Whether turn `t` has to stay in sight wherever it sits: it is active, or a workflow's card
   hangs under it. A pinned run's card sits below the conversation, so its turn may fold. */
const agentInSight = (t, m) => agentActive(t, m) || m.runs.some(r => r.after === t.id && !flowPins(r));

/* The error notices `turns` logged, each drawn, for showing under a fold that hides them. */
const agentErrors = turns => turns.flatMap(t => t.notes.concat(t.items))
  .filter(it => it.t === "note" && it.level === "error").map(it => agentNotice(it));

/* A message's words for a line, with its skill as a token and its files as chips. Any other path
   is cut to its file name, which is what tells one message from another. With `open` it is linked
   whole, as the rail does. */
function agentWords(said, spec, open = false) {
  const [skill, rest] = agentSkill(said, spec);
  let at = 0, text = "";
  const attached = open ? [] : attachedIn(rest);
  for (const { start, end } of open ? [] : findPaths(rest)) {
    // Drawn as a chip, which needs the whole path.
    if (attached.some(f => f.start <= start && end <= f.end)) continue;
    // A Markdown link's destination is not shown, and cutting it would change its target.
    if (/\]\(<?$/.test(rest.slice(0, start))) continue;
    const path = rest.slice(start, end);
    text += rest.slice(at, start) + path.slice(path.lastIndexOf("/") + 1);
    at = end;
  }
  text += rest.slice(at);
  const body = (skill ? agentSkillChip(skill) : "") + chipPaths(mdInline(text, open), open);
  return open ? linkPaths(body) : body;
}

/* A turn's prompt for its line. */
function agentTurnAsk(t, spec, open) {
  if (!t.prompt) {
    return `<span class="t-faint">${agentAuto(t, spec) ? `${esc(spec.name)} started this turn on its own.` : "No prompt recorded."}</span>`;
  }
  return (t.prompt.from ? `${esc(t.prompt.from)}: ` : "") + agentWords(t.prompt.text, spec, open);
}

/* A turn's card. Its line says what was asked, how it is going or why it stopped short, and its
   facts. Its body is `agentTurnBody`. The newest two turns start unfolded, and so does a turn
   holding a request not yet answered, since a subagent can ask in a turn that has ended.
   An open turn's line is no `<button>`, since its prompt holds links and text to select. A turn
   with nothing more to show than its line has no fold. A turn nobody sent folds to
   `agentLineHTML` instead, and starts folded unless it is active. A folded turn's errors show
   under its line. `under` draws the card open under the reader's own messages, which
   `agentExchangeHTML` drew, so the line leaves out a prompt of theirs. */
function agentTurnHTML(t, m, spec, current, under) {
  const auto = agentAuto(t, spec);
  const bare = !under && !auto && !agentTurnItems(t, m).length && !t.notes.length && !(t.prompt && agentLong(t.prompt.text));
  const at = m.turns.indexOf(t);
  const dflt = agentActive(t, m) || (!auto && at >= m.turns.length - 2);
  const open = under || bare || agentOpen(t.id, dflt, t.items);
  const errors = open ? "" : agentErrors([t]).join("");
  if (auto && !open) return agentLineHTML(t, m) + errors;
  const tag = open ? "div" : "button";
  const fold = bare ? "" : `${open ? ` role="button" tabindex="0"` : ""} data-agact="fold" data-key="${esc(t.id)}" data-open="${open ? 1 : 0}"`;
  const files = agentFiles(t);
  const body = open ? agentTurnBody(t, m, spec, m.turns[at - 1]) : "";
  const behind = t.status === "running" ? [] : agentTurnTasks(t, m);
  const got = t.status === "running" ? `${agentStateChip(m)} ${esc(agentCap(agentNowDoing(m)))}`
    : behind.length ? `<span class="agbehind">${checkGlyph("running")}${esc(agentTaskWords(behind))} still working</span>`
    : esc(agentStoppedShort(t));
  const facts = agentTurnFacts(t);
  const ask = under && t.prompt && !t.prompt.from ? "" : `<span class="ask">${agentTurnAsk(t, spec, open)}</span>`;
  return `<div class="agturn${current ? " cur" : ""}${open ? " open" : ""}${bare ? " bare" : ""}">`
    + `<${tag} class="trow"${fold}><span class="chev">${bare ? "" : "›"}</span>`
    + `<span class="n">Turn ${t.n}${agentStamp(t.at)}</span>`
    + `<span class="what">${ask}${got ? `<span class="got">${got}</span>` : ""}`
    + `${upnextFrom(t) ? `<span class="got upfrom">Sent from Up next</span>` : ""}</span>`
    + `<span class="facts">${esc(facts)}${files.length ? `<span class="files" title="${esc(files.join(", "))}">${esc(files.join(", "))}</span>` : ""}</span></${tag}>`
    + `${body ? `<div class="tbody">${body}</div>` : ""}</div>${errors}`;
}

/* A folded turn nobody sent, as one line: when, what started it, the first line of what the
   agent reported, and its facts. A task's name leads the report when the notice gave one. */
function agentLineHTML(t, m) {
  const cause = agentCause(t);
  const short = agentStoppedShort(t);
  const report = agentReport(t);
  const behind = agentTurnTasks(t, m);
  const name = cause.name ? `<span class="of">${esc(cause.name)}:</span> ` : "";
  const still = behind.length ? `<span class="agbehind">${checkGlyph("running")}${esc(agentTaskWords(behind))} still working</span> ` : "";
  return `<button class="agline${short || cause.bad ? " bad" : ""}" data-agact="fold" data-key="${esc(t.id)}" data-open="0">`
    + `<span class="chev">›</span><span class="tm">${agentStamp(t.at)}</span><span class="why">${esc(AGENT_CAUSES[cause.kind][0])}</span>`
    + `<span class="res">${still}${name}${short ? esc(short) : report ? mdInline(report, false) : "No report."}</span>`
    + `<span class="facts">${esc(agentTurnFacts(t))}</span></button>`;
}

/* The tools and the cost of the turns `run`, added up. A plan's limits do not add up, so a
   run without costs shows its tools alone. */
function agentRunFacts(run) {
  const paid = run.filter(t => t.cost != null);
  const tools = run.reduce((n, t) => n + agentToolCount(t), 0);
  return [tools && !run.some(agentToolsLoading) ? agentCount(tools, "1 tool", "# tools") : "",
    paid.length ? `$${paid.reduce((n, t) => n + t.cost, 0).toFixed(2)}` : ""].filter(Boolean).join(" · ");
}

/* An opened run's turns, each drawn by `one`. Turns in a row whose reports open with the same
   sentence said nothing new, so they fold into one line with their count. A turn that stopped
   short, logged an error, has no report or has to stay in sight never joins them. */
function agentSameHTML(run, m, one) {
  const groups = [];
  for (const t of run) {
    const alone = agentInSight(t, m) || agentStoppedShort(t) || agentErrors([t]).length;
    const key = alone ? "" : agentOpening(t).replace(/[.!?:]$/, "").toLowerCase();
    const last = groups.at(-1);
    if (key && last && last.key === key) last.turns.push(t);
    else groups.push({ key, turns: [t] });
  }
  return groups.map(({ turns }) => {
    if (turns.length === 1) return one(turns[0]);
    const key = `same:${turns[0].id}`;
    const open = agentOpen(key, false, turns.flatMap(t => t.items));
    return `<button class="agline same${open ? " open" : ""}" data-agact="fold" data-key="${esc(key)}" data-open="${open ? 1 : 0}">`
      + `<span class="chev">›</span><span class="tm">${agentStamp(turns[0].at)}</span><span class="why">${turns.length} times</span>`
      + `<span class="res">${esc(agentOpening(turns[0]))}<span class="till">until ${esc(fmtClock(turns.at(-1).at))}</span></span>`
      + `<span class="facts">${esc(agentRunFacts(turns))}</span></button>`
      + (open ? `<div class="aglines in">${turns.map(one).join("")}</div>` : "");
  }).join("");
}

/* Whether turn `t`, which reported `words`, found nothing new. A question to the reader is news, and
   so is an exception named in the opening sentence. */
function agentQuiet(t, words) {
  const plain = agentUnmarked(words.replace(/\*\*|`/g, "").trim());
  const opening = plain.split(/(?<=[.!?:])\s/)[0];
  if (plain.length > AGENT_QUIET_MAX || plain.includes("?") || /\b(?:but|except|however)\b/i.test(opening)) return false;
  return AGENT_SAME.test(plain) || (!agentToolCount(t) && AGENT_STALE.test(opening));
}

/* What turn `t` has to tell the reader, or null: a turn that still runs, stopped short, said nothing
   or found nothing new has no news. */
function agentNews(t, m) {
  if (agentActive(t, m) || agentStoppedShort(t)) return null;
  const items = agentTurnItems(t, m);
  const said = agentAnswer(items, 0, items.length);
  return said && !agentQuiet(t, said.text) ? said : null;
}

/* Turns in a row the reader had no part in, as one line beside the rail: how many reports it holds
   and what else came in, dashed, or a faint line when none has news. Opening it shows each report on
   the rail, and the turns without news as a list. Under the closed line show the errors its turns
   logged and any turn that has to stay in sight. Turns that all have to are drawn without a line. */
function agentFoldHTML(turns, key, v) {
  if (!turns.length) return "";
  const { m, spec } = v;
  const cur = agentCurrent(m);
  const one = t => agentTurnHTML(t, m, spec, t === cur) + flowsAfter(t, v);
  const kept = turns.filter(t => agentInSight(t, m));
  const list = html => (html ? `<div class="aglines">${html}</div>` : "");
  if (kept.length === turns.length) return agentAside("", list(turns.map(one).join("")));
  const open = agentOpen(key, false, turns.flatMap(t => t.items));
  const news = turns.filter(t => agentNews(t, m));
  const own = turns.filter(t => agentAuto(t, spec));
  const peers = turns.filter(t => t.prompt && t.prompt.from && !t.prompt.task && !t.prompt.board);
  const done = turns.filter(t => !agentActive(t, m));
  const failed = done.filter(t => t.status === "failed").length;
  const cut = done.filter(t => t.status === "interrupted").length;
  const rest = done.filter(t => !news.includes(t) && !peers.includes(t) && !agentStoppedShort(t));
  const quiet = rest.filter(t => agentReport(t)).length;
  const behind = turns.flatMap(t => agentTurnTasks(t, m));
  const words = [news.length ? agentCount(news.length, "1 earlier report", "# earlier reports") : "",
    peers.length ? agentCount(peers.length, "1 message from another session", "# messages from other sessions") : "",
    !news.length && quiet ? `${agentCount(quiet, "1 check", "# checks")} found nothing new` : "",
    !news.length && rest.length > quiet ? `${agentCount(rest.length - quiet, "1 turn", "# turns")} without a report` : "",
    failed ? `<span class="bad">${agentCount(failed, "1 turn", "# turns")} failed</span>` : "",
    cut ? `${agentCount(cut, "1 turn", "# turns")} interrupted` : "",
    behind.length ? `<span class="agbehind">${checkGlyph("running")}${esc(agentTaskWords(behind))} still working</span>` : ""].filter(Boolean).join(" · ");
  const kinds = Object.keys(AGENT_CAUSES).map(k => [own.filter(t => agentCause(t).kind === k).length, k]).filter(([n]) => n)
    .sort((a, b) => b[0] - a[0]).map(([n, k]) => agentCount(n, AGENT_CAUSES[k][1], AGENT_CAUSES[k][2]));
  const first = turns[0], last = turns.at(-1);
  const ended = last.status === "running" ? "now" : fmtClock(last.end != null ? last.end : last.at);
  const until = ended === fmtClock(first.at) ? "" : `<span class="mono">to ${esc(ended)}</span>`;
  const line = `<button class="agbtwh${news.length ? "" : " quiet"}" data-agact="fold" data-key="${esc(key)}" data-open="${open ? 1 : 0}" title="${esc(kinds.concat(agentRunFacts(turns) || []).join(" · "))}">`
    + `<span class="chev">›</span><span class="s">${words}</span><span class="tm">${agentStamp(first.at)}${until}</span></button>`;
  const errors = open ? "" : agentErrors(turns.filter(t => !kept.includes(t))).join("");
  const under = !open ? list(kept.map(one).join("")) : news.length ? "" : list(agentSameHTML(turns, m, one));
  return agentAside("", `<div class="agbtw${open ? " open" : ""}">${line}${errors}${under}</div>`)
    + (open && news.length ? agentReportsHTML(turns, v) : "");
}

/* The reports among `turns` on the rail, in order, with the turns without news between two of them
   as one line. */
function agentReportsHTML(turns, v) {
  let html = "", quiet = [];
  const flush = () => {
    if (quiet.length) html += agentFoldHTML(quiet, `quiet:${quiet[0].id}`, v);
    quiet = [];
  };
  for (const t of turns) {
    const said = agentNews(t, v.m);
    if (!said) { quiet.push(t); continue; }
    flush();
    html += agentOutcomeHTML(t, said, v, true);
  }
  flush();
  return html;
}

/* The turns the reader had no part in between two they wrote in. The last report with news reads like
   any answer, whole when `full`, since that is where the work stands. The turns before it and those
   after it fold into a line each. */
function agentRunHTML(run, v, full) {
  const at = run.findLastIndex(t => agentNews(t, v.m));
  if (at < 0) return agentFoldHTML(run, `run:${run[0].id}`, v);
  const after = run.slice(at + 1);
  return agentFoldHTML(run.slice(0, at), `run:${run[0].id}`, v) + agentOutcomeHTML(run[at], agentNews(run[at], v.m), v, full)
    + (after.length ? agentFoldHTML(after, `quiet:${after[0].id}`, v) : "");
}

/* The conversation's turns in order as stretches: one turn, or a run of turns the reader had
   no part in. */
function agentStretches(m, spec) {
  const out = [];
  for (const t of m.turns) {
    const last = out.at(-1);
    if (last && agentApart(t, spec) && agentApart(last[0], spec)) last.push(t);
    else out.push([t]);
  }
  return out;
}

/* The answer to a message of the reader's among a turn's `items` from `from` up to `to`: the
   last report there, or null. Codex names its final answer, which counts before any other. */
function agentAnswer(items, from, to) {
  const said = items.slice(from, to).filter((it, i) => it.t === "msg" && agentIsReport(items, from + i));
  return said.findLast(it => it.phase === "final_answer") || said.at(-1) || null;
}

/* What turn `t` came to: what the agent `said` on the rail, or null for no words. The turn's work
   sits behind a link under it, which opens the turn's card. A turn that runs or waits on the
   reader starts with its card open in place of those words, so its work is in sight. What must not
   hide behind the link follows: why the turn stopped short, an error it logged, and a workflow's
   card. `full` shows long words whole. */
function agentOutcomeHTML(t, said, v, full) {
  const { m, spec } = v;
  const more = agentTurnItems(t, m).length > 0 || t.notes.length > 0;
  const active = agentActive(t, m);
  const open = more && agentOpen(t.id, active, t.items);
  const short = agentStoppedShort(t);
  // A failed turn's last words are its error, which the line under them already says.
  if (said && t.error && said.text.trim() === t.error) said = null;
  const behind = t.status === "running" ? [] : agentTurnTasks(t, m);
  const link = !more || (active && open) ? ""
    : `<button class="agwhole${open ? " open" : ""}" data-agact="fold" data-key="${esc(t.id)}" data-open="${open ? 1 : 0}"><span class="chev">›</span>`
      + `${open ? "Hide the turn" : `The whole turn · ${esc(agentTurnFacts(t))}`}</button>`;
  const meta = link + (short ? `<span class="bad">${esc(short)}</span>` : "")
    + (behind.length ? `<span class="agbehind">${checkGlyph("running")}${esc(agentTaskWords(behind))} still working</span>` : "");
  const card = open ? agentTurnHTML(t, m, spec, t === agentCurrent(m), true) : "";
  const html = said && !(active && open) ? agentAnswerRow(said, spec, full, meta, card)
    : meta || card ? agentAside("", (meta ? `<div class="agmeta">${meta}</div>` : "") + card) : "";
  const errors = open ? [] : agentErrors([t]);
  const flows = flowsAfter(t, v);
  return html + errors.map(note => agentAside("", note)).join("") + (flows ? agentAside("", flows) : "");
}

/* A turn the reader wrote in: each of their messages on the rail, then the answer to it, the last
   one with what the turn came to. A turn they only answered a question in starts with the report
   that led to it, unless the open card of an active turn shows that report already. `full` shows a
   long answer whole. */
function agentExchangeHTML(t, v, full) {
  const { m, spec } = v;
  const items = agentTurnItems(t, m), mine = agentMine(t);
  const inCard = agentActive(t, m) && agentOpen(t.id, true, t.items);
  const led = !inCard && mine[0].answered != null ? agentAnswer(items, 0, items.indexOf(mine[0])) : null;
  return (led ? agentAnswerRow(led, spec, full) : "") + mine.map((msg, n) => {
    const next = mine[n + 1];
    const said = agentAnswer(items, items.indexOf(msg) + 1, next ? items.indexOf(next) : items.length);
    // What the agent said just before the reader wrote again is rarely an answer, so only a report shows there.
    return agentUserRow(msg, t, spec) + (!next ? agentOutcomeHTML(t, said, v, full)
      : said && !(inCard && next.answered != null) ? agentAnswerRow(said, spec, full) : "");
  }).join("");
}

/* The words a decision button carries. A session-wide yes names what it covers. */
function agentChoice(r, decision, spec) {
  const run = r.kind === "command" ? spec.run : "Allow";
  const scope = r.scope || (r.kind === "command" ? String(r.title || "").split(/\s+/).slice(0, 2).join(" ") : "");
  if (decision === "accept") return esc(run);
  if (decision === "accept_session") {
    if (!scope) return `${esc(run)} for this session`;
    return `${run === "Allow" ? "Allow" : `${esc(run)}, and allow`} <code>${esc(scope)}</code> this session`;
  }
  return decision === "cancel" ? `${esc(spec.stop)} and stop` : esc(spec.stop);
}

/* The reason the agent gave for a request, if any. */
const agentWhy = r => (r.reason ? `<b>Why it asks.</b> ${agentInline(r.reason)}` : "");

/* An option's label. A log written before options carried descriptions holds plain strings. */
const agentOptLabel = o => (typeof o === "string" ? o : (o || {}).label);
const agentOptNote = o => (o && typeof o === "object" && o.description) || "";

// Stands among a question's picks for the reader's own words.
const AGENT_OWN = "\u0000own";
// Claude marks the option it would pick by ending its label so.
const AGENT_RECOMMENDED = /\s*\(Recommended\)\s*$/;
// Sometimes it opens the description with the word instead. "Recommended because…" is prose.
const AGENT_RECOMMENDED_LEAD = /^\s*Recommended(?:[.:]\s+|[.:]?\s*$)/;

/* What the reader has given request `r` so far: the tab open, the options picked per
   question, and any words of their own. */
function agentAsk(r) {
  const asks = AGENT_VIEW ? AGENT_VIEW.asks : {};
  return (asks[r.request] = asks[r.request] || { tab: 0, pick: {}, own: {} });
}

/* A question's answer as the driver takes it: a list for a question taking several,
   else one string. Empty while nothing is given. */
function agentAnswerOf(r, q) {
  const a = agentAsk(r);
  const own = String(a.own[q.id] || "").trim();
  const picks = (a.pick[q.id] || []).map(l => (l === AGENT_OWN ? own : l)).filter(Boolean);
  return q.multiple ? picks : picks[0] || "";
}
const agentAnswered = (r, q) => agentAnswerOf(r, q).length > 0;
const agentAnswerWords = (q, a) => (q.secret ? "(hidden)" : (Array.isArray(a) ? a : [a]).map(x => x.replace(AGENT_RECOMMENDED, "")).join(", "));

/* Whether request `r` is sent by its first pick: one question taking one answer. */
const agentAskOnce = r => (r.questions || []).length === 1 && !r.questions[0].multiple;

// Quoted or bold words can end in a full stop mid-sentence, so after them only a capital or a
// numbered item starts a new sentence. A full stop closing code, as in `ruff check .`, never ends one.
// Nor does the one in "e.g.", "i.e.", "vs." or "cf.", or in a list marker such as "2.". A plain
// question mark ends one whatever follows, unless a space stands before it, as in `a ? b : c`.
const AGENT_SENTENCE_END = /(?<=\S\?)\s+|(?<=[.!?])(?<!\b(?:[Ee]\.g|[Ii]\.e|vs|cf)\.)(?<!(?:^|\n|[.:;!?]["')*`]*\s)\s*\d{1,2}\.)\s+(?=[A-Z`*"(])|(?<=[.!?]["')*]+)\s+(?=["'*`(]*[A-Z]|\(\d{1,2}\)\s)/;

// Inline code or double-quoted words. A `"` right after a letter or digit, as in 5", opens no quote.
const AGENT_QUOTED = /`[^`]+`|(?<!\w)"(?=\S)[^"]*(?<=\S)"(?!\w)/g;

/* A text's sentences. Code and quoted words stay whole, whatever marks they hold. */
function agentSentences(text) {
  const masked = text.replace(AGENT_QUOTED, x => x.replace(/\s/g, "_"));
  let end = 0;
  return masked.split(AGENT_SENTENCE_END).map(x => {
    const start = masked.indexOf(x, end);
    end = start + x.length;
    return text.slice(start, end);
  });
}

// A numbered run inside a paragraph, as "Two picks: (1) This. (2) That."
const AGENT_NUMBERED = /(?:^|(?<=[.:;!?]["')*`]*))\s*\((\d{1,2})\)\s+/;

// The marks opening a list's items, one per style: "(1)", "1." or "1)", "(a)" or "a)", and "-" or "*".
const AGENT_LIST_MARKS = [
  AGENT_NUMBERED,
  /(?:^|(?<=[.:;!?]["')*`]*)\s+)(\d{1,2})[.)]\s+/,
  /(?:^|(?<=[.:;!?]["')*`]*)\s+)\(?([a-z])\)\s+/i,
  /(?:^|(?<=[.:;!?]["')*`]*)\s+)([-*])\s+/,
];

// An item opening with a question in a list marked "(a)", "a)", "1.", "1)" or "-".
const AGENT_ASKING_ITEM = /(?:^|\n\s*|[.:;!?]["')*`]*\s+)(?:\(?[a-z]\)|\d{1,2}[.)]|[-*])\s(?:[^.!?]|[.!?](?=\S))*\?/i;

// A sentence asking in its own words: its question mark ends it, or the quotes or brackets around all of it do.
const AGENT_ASKS = /\?\**$|^\**(?:"[^"]*\?\**"|'[^']*\?\**'|`[^`]*\?`|\([^)]*\?\**\))\**$/;

/* The split of a text whose question `said[at]` belongs to a list marked by `mark`, or null when it
   does not. An item cannot lead, so the words before the list do and the list stays whole. */
function agentAskList(said, asks, at, mark) {
  const marked = said.map(x => mark.test(x)), first = marked.indexOf(true), last = marked.lastIndexOf(true);
  // The last question is an item's when it opens one, or when an earlier item asks something too. But when
  // the last item opens with its own question, and no earlier item asks after its first sentence, it is not.
  const closing = at > last && asks[last] && !asks.slice(first, last).some((ask, i) => ask && !marked[first + i]);
  if (!marked[at] && (closing || !asks.slice(first, last).includes(true))) return null;
  // The last item ends at its question when every item before it does. Else it runs to the end.
  const endOnAsk = at >= last && said.slice(first, last).every((_, i) => asks[first + i] || !marked[first + i + 1]);
  const end = endOnAsk ? at + 1 : said.length;
  const upTo = said.slice(0, end).join(" "), run = agentNumbered(upTo, mark);
  if (!run) return null;
  const intro = agentAskSplit(run.lead), list = upTo.slice(run.lead.length).trim();
  return { ctx: [...intro.ctx, intro.ask && list, said.slice(end).join(" ")].filter(Boolean), ask: intro.ask || list };
}

/* What a question rests on, as paragraphs, and the sentence that asks it: the last one
   ending in a question mark, else the last one. Questions directly before it lead with it. */
function agentAskSplit(text) {
  const whole = String(text || "").trim(), said = agentSentences(whole);
  // A sentence ending in a quoted prompt, as in `It asks "Delete this file?"`, asks only when no other does.
  const ends = said.some(x => AGENT_ASKS.test(x)) ? AGENT_ASKS : /\?["')*`]*$/;
  const asks = said.map(x => ends.test(x));
  const at = asks.includes(true) ? asks.lastIndexOf(true) : said.length - 1;
  // Words on their own line below a list's last item end the list, so a question there leads.
  const item = said.findLastIndex((x, i) => i <= at && AGENT_LIST_MARKS.some(m => m.test(x)));
  let pos = 0;
  const below = said.findIndex((x, i) => {
    const start = whole.indexOf(x, pos);
    pos = start + x.length;
    return item >= 0 && i > item && i <= at && whole[start - 1] === "\n";
  });
  for (const mark of below < 0 ? AGENT_LIST_MARKS : []) {
    const split = agentAskList(said, asks, at, mark);
    if (split) return split;
  }
  // A question closing a list leads alone. The questions before it belong to the list's items.
  const closesList = below < 0 && AGENT_ASKING_ITEM.test(said.slice(0, at).join(" ")) && !AGENT_ASKING_ITEM.test(said[at]);
  let from = at;
  while (!closesList && from > Math.max(below, 0) && asks[at] && asks[from - 1] && !AGENT_NUMBERED.test(said[from - 1])) from--;
  const before = said.slice(0, from).join(" "), after = said.slice(at + 1).join(" ");
  // Words after the question would read as part of a list's last entry.
  const ctx = agentNumbered(before) ? [before, after] : [[before, after].filter(Boolean).join(" ")];
  return { ctx: ctx.filter(Boolean), ask: said.slice(from, at + 1).join(" ") };
}

/* A text's list marked by `mark` as `{ lead, items }`, or null when it holds none counting up from 1 or "a". */
function agentNumbered(text, mark = AGENT_NUMBERED) {
  const [lead, ...rest] = text.split(mark);
  const nums = rest.filter((_, i) => i % 2 === 0), items = rest.filter((_, i) => i % 2);
  const counts = (n, i) => /[-*]/.test(n) || Number(n) === i + 1 || n.toLowerCase() === String.fromCharCode(97 + i);
  return items.length > 1 && nums.every(counts) ? { lead, items } : null;
}

function agentAskProse(text) {
  const run = agentNumbered(text);
  if (!run) return `<p>${agentInline(text)}</p>`;
  return `${run.lead ? `<p>${agentInline(run.lead)}</p>` : ""}<ol>${run.items.map(x => `<li>${agentInline(x)}</li>`).join("")}</ol>`;
}

const agentKeycap = k => `<span class="kbd">${esc(k)}</span>`;

/* The approvals still waiting. Questions are asked on their own card. */
const agentApprovals = m => agentPending(m).filter(r => r.kind !== "question");

/* The bar: the agent is stopped until its requests are answered. It points to them,
   since they sit in the conversation where they were asked. */
function agentBarHTML(m, spec) {
  const reqs = agentPending(m);
  if (!reqs.length) return "";
  const rows = agentApprovals(m).length;
  const asked = reqs.filter(r => r.kind === "question").reduce((n, r) => n + Math.max(1, (r.questions || []).length), 0);
  const t = m.turns.find(x => x.id === reqs[0].turn);
  const what = [rows ? agentCount(rows, "one request", "# requests") : "", asked ? agentCount(asked, "one question", "# questions") : ""]
    .filter(Boolean).join(" and ");
  return `<div class="blockh"><b>${esc(spec.name)} is stopped until you answer</b>`
    + `<span>${what} in the conversation below${t ? `, from turn ${t.n}` : ""}</span>`
    + `<button class="rbtn tiny show" data-agact="showask">Show ${rows + asked === 1 ? "it" : "them"}</button>`
    + `<button class="rbtn tiny stop" data-agact="interrupt">Stop the turn instead ${agentKeycap("esc")}</button></div>`;
}

// ---------------------------------------------------------------------------
// Approvals
// ---------------------------------------------------------------------------
const AGENT_REQ_KIND = { command: "Run a command", file_change: "Edit files", permissions: "Use a tool" };
// What each answer does, under its words.
const AGENT_DECISION_NOTES = {
  // Codex keeps a permissions grant for the rest of the turn.
  accept: (spec, r) => (r.kind === "permissions" && spec === AGENT_SPECS.codex ? "For the rest of this turn." : "Just this once. It asks again next time."),
  accept_session: () => "Until this session ends, nothing like it asks again.",
  decline: spec => `${spec.name} is told no and carries on with the turn.`,
  cancel: spec => `${spec.name} is told no and stops here.`,
};

/* A shell command's steps, split at new lines, `;`, `&&` and `||` outside quotes and
   `$( )`. Each is `{ text, join }`, `join` being the `&&` or `||` after it. */
function agentSteps(cmd) {
  const out = [];
  let cur = "", sq = false, dq = false, depth = 0;
  const cut = join => {
    if (cur.trim()) out.push({ text: cur.trim(), join });
    else if (out.length && join) out[out.length - 1].join = join;
    cur = "";
  };
  for (let i = 0; i < cmd.length; i++) {
    const c = cmd[i], two = cmd.slice(i, i + 2);
    if (c === "\\" && !sq) { cur += two; i++; continue; }
    if (c === "'" && !dq) sq = !sq;
    else if (c === '"' && !sq) dq = !dq;
    else if (!sq && two === "$(") { depth++; cur += two; i++; continue; }
    else if (!sq && c === ")" && depth) depth--;
    else if (!sq && !dq && !depth && (two === "&&" || two === "||")) { cut(two); i++; continue; }
    else if (!sq && !dq && !depth && (c === ";" || c === "\n")) { cut(""); continue; }
    cur += c;
  }
  cut("");
  return out;
}

/* The folder a request runs in or asks to write to, as the foot of its box. */
const agentWhereHTML = where => (where ? `<div class="apwhere">in ${esc(where)}</div>` : "");

/* A command a step per line, its program in bold, and where it runs. */
function agentCommandHTML(r) {
  return `<div class="apbox">${agentSteps(String(r.title || "")).map(st => {
    const [prog, ...rest] = st.text.split(" ");
    return `<code class="apstep"><b>${esc(prog)}</b>${rest.length ? ` ${esc(rest.join(" "))}` : ""}`
      + `${st.join ? `<span class="j"> ${esc(st.join)}</span>` : ""}</code>`;
  }).join("")}${agentWhereHTML(r.cwd || r.grant_root)}</div>`;
}

/* The files an edit request changes. Codex names them only on the call it asks about. */
const agentChangesOf = r => r.changes || (r.tool && r.tool.changes) || [];

/* Whether an edit request's changes may still come with the older part of the history. */
const agentChangesLoading = r => r.kind === "file_change" && !agentChangesOf(r).length && !!AGENT_VIEW.until;
/* Whether answer `d` to a request can be given now. An edit is never accepted unseen. */
const agentMayAnswer = (r, d) => (r.choices || []).includes(d) && !(d.startsWith("accept") && agentChangesLoading(r));

/* The changes an edit makes, as each file's diff, and the folder Codex asks to write to.
   Claude's edits count lines from the start of the text they replace, so no line numbers show. */
function agentChangesHTML(r) {
  const changes = agentChangesOf(r), where = agentWhereHTML(r.grant_root);
  if (!changes.length) return `<div class="apbox"><code class="apstep">${agentChangesLoading(r) ? "Loading the changes…" : esc(r.title)}</code>${where}</div>`;
  return changes.map((c, i) => {
    const rows = parsePatch(c.diff || "").filter(x => x.type !== "hunk").map(x => Object.assign({ kind: x.type }, x));
    return `<div class="apdiff"><div class="apfile"><span>${esc(c.path)}</span>`
      + `<span>${c.added != null ? `<em class="t-ok">+${c.added}</em> <em class="t-bad">-${c.removed}</em>` : esc(c.change || "")}</span></div>`
      + `${pvExcerpt(rows, { anchor: false, numbers: false })}${i === changes.length - 1 ? where : ""}</div>`;
  }).join("");
}

/* What a tool or a grant asks for, a line per field. */
function agentInputHTML(r) {
  const p = r.permissions || {};
  const given = p.input || (p.tool ? {} : p);
  const show = x => (typeof x === "string" ? x : JSON.stringify(x));
  return `<div class="apbox">${p.tool ? `<code class="apstep"><b>${esc(r.title)}</b></code>` : ""}`
    + Object.entries(given).map(([k, x]) => `<div class="apfield"><span>${esc(k)}</span><code>${esc(show(x))}</code></div>`).join("") + "</div>";
}

function agentApprovalLead(r) {
  if (r.kind === "command") return "Run this command?";
  if (r.kind === "file_change") {
    const changes = agentChangesOf(r);
    return changes.length === 1 ? `Edit <code>${esc(changes[0].path.split("/").pop())}</code>?` : "Make these edits?";
  }
  return r.permissions && r.permissions.tool ? "Use this tool?" : "Grant these permissions?";
}

/* A request's tab: what it does, in a few words. */
function agentApprovalTab(r) {
  if (r.kind === "command") {
    const steps = agentSteps(String(r.title || ""));
    const st = steps.find(x => !/^cd\s/.test(x.text)) || steps[0] || { text: "" };
    return `Run ${st.text.split(/\s+/).slice(0, 2).join(" ")}`;
  }
  if (r.kind === "file_change") {
    const changes = agentChangesOf(r);
    return changes.length === 1 ? `Edit ${changes[0].path.split("/").pop()}` : "Edit files";
  }
  return r.permissions && r.permissions.tool ? `Use ${String(r.permissions.tool).split("__").pop()}` : String(r.title || "Grant permissions");
}

/* One request: what it asks, why, what it would run or change, and one list of
   answers, each with its key and what it does. */
function agentApprovalBody(r, spec) {
  const keyOf = Object.fromEntries(Object.entries(AGENT_DECISION_KEYS).map(([k, d]) => [d, k]));
  const what = r.kind === "command" ? agentCommandHTML(r) : r.kind === "file_change" ? agentChangesHTML(r) : agentInputHTML(r);
  const ctx = [r.description ? esc(r.description) : "", agentWhy(r)].filter(Boolean);
  const opts = (r.choices || []).filter(d => agentMayAnswer(r, d)).map(d => `<button class="agopt ap${d === "accept" ? " go" : d === "decline" || d === "cancel" ? " no" : ""}"`
    + ` data-agact="approve" data-req="${esc(r.request)}" data-dec="${esc(d)}"><span class="mk">${agentKeycap(keyOf[d])}</span>`
    + `<span class="tx"><span class="l">${agentChoice(r, d, spec)}</span><span class="d">${esc(AGENT_DECISION_NOTES[d](spec, r))}</span></span>`
    + `<span class="end"></span></button>`).join("");
  return `<div class="ask">${agentApprovalLead(r)}</div>${ctx.map(x => `<div class="ctx">${x}</div>`).join("")}${what}`
    + `<div class="opts">${opts}</div>`;
}

/* The approvals asked together, kept until the last is answered so each tab can show
   how it was answered. */
function agentBatch(v) {
  const waiting = agentApprovals(v.m);
  if (!waiting.length) v.batch = [];
  for (const r of waiting) if (!v.batch.includes(r.request)) v.batch.push(r.request);
  return v.batch.map(id => v.m.reqs[id]);
}

/* The request whose tab is open: the one picked, else the first still waiting. */
function agentTabReq(v) {
  const rs = agentBatch(v);
  return rs.find(r => r.request === v.tab) || rs.find(r => r.decision === undefined) || null;
}

/* The approvals waiting as one card. Several get a tab each, as the question card has,
   and a pick is sent at once and opens the next. */
function agentApprovalCard(m, spec) {
  const v = AGENT_VIEW, rs = agentBatch(v), cur = agentTabReq(v);
  if (!cur) return "";
  const many = rs.length > 1, left = rs.filter(r => r.decision === undefined).length;
  const head = many ? `<div class="tabs">${rs.map((r, i) => {
    const done = r.decision !== undefined;
    return `<button class="tab${r === cur ? " cur" : ""}${done ? " done" : ""}" data-agact="apptab" data-req="${esc(r.request)}">`
      + `<span class="mk">${done ? "✓" : i + 1}</span>${esc(agentApprovalTab(r))}</button>`;
  }).join("")}</div>` : `<div class="head"><span>${esc(AGENT_REQ_KIND[cur.kind] || "Allow")}</span><span class="hint">Your pick is sent at once</span></div>`;
  const body = cur.decision === undefined ? agentApprovalBody(cur, spec)
    : `<div class="ask">${agentApprovalLead(cur)}</div><div class="ctx apdone">${agentCap(cur.decision ? AGENT_DECIDED[cur.decision] : "no longer asked")}. ${agentCount(left, "One", "#")} still waiting.</div>`;
  const foot = many ? `<div class="foot apfoot"><span>${left > 1 ? "Your pick is sent at once, then the next opens" : "Your pick is sent at once"}</span>`
    + `<span>${agentKeycap("←")} ${agentKeycap("→")} switch request</span></div>` : "";
  return `<div class="agask apcard" data-agask="${esc(cur.request)}">${head}${body}${foot}</div>`;
}

/* One question of request `r`: what it asks, what that rests on, then one list with each
   option and its description, and a last row for the reader's own words. */
function agentAskBody(r, qi) {
  const q = r.questions[qi], a = agentAsk(r);
  const asked = q.question || r.title;
  const { ctx, ask } = agentAskSplit(asked);
  const picked = a.pick[q.id] || [];
  const req = esc(r.request);
  const opts = (q.options || []).map((o, k) => {
    const label = agentOptLabel(o), said = agentOptNote(o), key = k < 9 ? agentKeycap(k + 1) : "";
    const lead = AGENT_RECOMMENDED_LEAD.test(said), note = lead ? agentCap(said.replace(AGENT_RECOMMENDED_LEAD, "")) : said;
    const rec = lead || AGENT_RECOMMENDED.test(label) ? `<span class="rec">Recommended</span>` : "";
    return `<button class="agopt${picked.includes(label) ? " on" : ""}" data-agact="pick" data-req="${req}" data-q="${qi}" data-opt="${k}">`
      + `<span class="mk">${q.multiple ? `<i class="box"></i>` : key}</span><span class="tx"><span class="l">${mdInline(label.replace(AGENT_RECOMMENDED, ""))}</span>`
      + `${note ? `<span class="d">${mdInline(note)}</span>` : ""}</span><span class="end">${rec}${q.multiple ? key : ""}</span></button>`;
  }).join("");
  const none = !(q.options || []).length;
  const val = a.own[q.id] || "";
  const attrs = `data-agown="${req}" data-q="${qi}" placeholder="${none ? "Your answer" : "Write your own answer"}"`;
  const own = q.other === false && !none ? "" : `<div class="agopt own${picked.includes(AGENT_OWN) ? " on" : ""}">`
    + `<span class="mk">${agentKeycap("o")}</span><span class="tx">${q.secret ? `<input type="password" ${attrs} value="${esc(val)}">`
      : `<prompt-field ${attrs} data-keep="${req}:${qi}">${esc(val)}</prompt-field>`}</span>`
    + `<span class="end">${val.trim() ? `${agentKeycap("↩")} ${r.questions.length > 1 ? "next" : "send"}` : ""}</span></div>`;
  return `<div class="ask">${agentInline(ask)}${q.multiple ? ` <span class="any">Pick any</span>` : ""}</div>`
    + `${ctx.length ? `<div class="ctx">${ctx.map(x => agentAskProse(x)).join("")}</div>` : ""}`
    + `<div class="opts">${opts}${own}</div>`;
}

/* The last step of several questions: every answer, each opening its own tab. */
function agentAskReview(r) {
  return `<div class="ask">Check your answers</div><div class="revlist">` + r.questions.map((q, qi) => {
    const given = agentAnswered(r, q);
    return `<button class="revrow" data-agact="asktab" data-req="${esc(r.request)}" data-tab="${qi}">`
      + `<span class="h">${esc(q.header || `Question ${qi + 1}`)}</span>`
      + `<span class="a${given ? "" : " none"}">${given ? chipPaths(esc(agentAnswerWords(q, agentAnswerOf(r, q)))) : "Not answered yet"}</span></button>`;
  }).join("") + "</div>";
}

/* The card's last line: the way on, or Send once there is nothing left. A lone question taking
   one answer is sent by its pick, so it needs only a way to dismiss it while no turn runs to stop. */
function agentAskFoot(r) {
  const qs = r.questions, a = agentAsk(r), req = esc(r.request);
  const dismiss = (r.choices || []).includes("decline")
    ? `<button class="rbtn" data-agact="approve" data-req="${req}" data-dec="decline">Don't answer</button>` : "";
  if (agentAskOnce(r)) return dismiss && !agentMayRun(AGENT_VIEW) ? `<div class="foot">${dismiss}</div>` : "";
  const tab = (to, words) => `<button class="rbtn" data-agact="asktab" data-req="${req}" data-tab="${to}">${words}</button>`;
  const back = qs.length > 1 && a.tab ? tab(a.tab - 1, "Back") : "";
  if (qs.length > 1 && a.tab < qs.length) {
    return `<div class="foot"><span class="sp"></span>${back}`
      + `${tab(a.tab + 1, `${a.tab + 1 < qs.length ? "Next" : "Review"} ${agentKeycap("→")}`)}</div>`;
  }
  const left = qs.filter(x => !agentAnswered(r, x)).length;
  return `<div class="foot">${dismiss}<span class="sp"></span>`
    + `<span class="left">${left ? `${left} of ${qs.length} not answered` : qs.length > 1 ? "All answered" : ""}</span>${back}`
    + `<button class="rbtn go" data-agact="asksend" data-req="${req}"${left ? " disabled" : ""}>Send ${agentKeycap("↩")}</button></div>`;
}

/* A request's questions as a card where the agent asked them. Several get a tab each and
   a Review tab, as the terminal shows them. */
function agentAskCard(r) {
  const qs = r.questions || [], a = agentAsk(r);
  a.tab = Math.min(a.tab, qs.length);
  const many = qs.length > 1;
  const head = many ? `<div class="tabs">${qs.map((q, qi) => `<button class="tab${a.tab === qi ? " cur" : ""}${agentAnswered(r, q) ? " done" : ""}"`
    + ` data-agact="asktab" data-req="${esc(r.request)}" data-tab="${qi}" title="${esc(q.header || "")}"><span class="mk">${agentAnswered(r, q) ? "✓" : qi + 1}</span>`
    + `<span class="name">${esc(q.header || `Question ${qi + 1}`)}</span></button>`).join("")}<button class="tab rev${a.tab === qs.length ? " cur" : ""}"`
    + ` data-agact="asktab" data-req="${esc(r.request)}" data-tab="${qs.length}"><span class="mk">↩</span>Review</button></div>`
    : `<div class="head"><span>${esc((qs[0] || {}).header || r.title || "Question")}</span>`
      + `${agentAskOnce(r) && (qs[0].options || []).length ? `<span class="hint">Your pick is sent at once</span>` : ""}</div>`;
  const why = r.reason ? `<div class="ctx">${agentWhy(r)}</div>` : "";
  const body = !qs.length ? "" : many && a.tab === qs.length ? agentAskReview(r) : agentAskBody(r, many ? a.tab : 0);
  return `<div class="agask" data-agask="${esc(r.request)}">${head}${why}${body}${qs.length ? agentAskFoot(r) : ""}</div>`;
}

// The limit windows a session reports by their short name and their label, shortest first.
const AGENT_WINDOWS = [["5h", "five_hour", "5 hours"], ["wk", "seven_day", "Weekly"]];

/* How full the context window is, with a short bar, then what the conversation cost (Claude).
   The account's limits are on the status bar, so the session's line keeps only its own numbers. */
function agentUsageHTML(v) {
  const m = v.m, u = m.usage;
  let html = "";
  if (u && u.window && u.tokens && u.tokens.total != null) {
    const pct = Math.min(100, Math.round(u.tokens.total / u.window * 100));
    const tone = accountTone(pct);
    const k = n => `${Math.round(n / 1000)}k`;
    html += `<span class="ctx" title="The conversation fills ${pct}% of the context window: ${k(u.tokens.total)} of ${k(u.window)} tokens">`
      + `<span class="k">Context</span><b class="${tone}">${pct}%</b><span class="bar"><i class="${tone}" style="width:${pct}%"></i></span></span>`;
  }
  if (m.cost != null) html += `<span class="cost" title="What this conversation has cost">$${m.cost.toFixed(2)}</span>`;
  return html;
}

/* Draws Context and the cost again on each poll, since a session at rest has no events to redraw it. */
function agentRenderUsage() {
  if (!AGENT_VIEW || !el("agv-usage")) return;
  const box = el("agv-usage"), html = agentUsageHTML(AGENT_VIEW);
  if (box.dataset.html === html) return;
  box.innerHTML = html;
  box.dataset.html = html;
}

// ---------------------------------------------------------------------------
// The view
// ---------------------------------------------------------------------------
/* What each session's composer holds unsent, kept in this browser so it outlives closing
   the view and reloading the page. Storage that cannot be read just means no memory. */
const AGENT_DRAFT_KEY = "board.agentdrafts";
const AGENT_DRAFT_MAX = 50;
function agentDrafts() {
  try { return JSON.parse(localStorage.getItem(AGENT_DRAFT_KEY) || "{}") || {}; } catch (e) { return {}; }
}

/* Keeps `text` as the draft of `session`, or drops the draft when `text` is empty. */
function agentSaveDraft(session, text) {
  const drafts = agentDrafts();
  delete drafts[session];
  if (text.trim()) drafts[session] = text;
  // The latest draft goes last, so the sessions dropped first are the longest untouched.
  const kept = Object.fromEntries(Object.entries(drafts).slice(-AGENT_DRAFT_MAX));
  try { localStorage.setItem(AGENT_DRAFT_KEY, JSON.stringify(kept)); } catch (e) {}
}

/* Keeps what the open view's composer holds as its session's draft. */
function agentKeepDraft() {
  if (AGENT_VIEW) agentSaveDraft(AGENT_VIEW.session, el("agv-in").value);
}

/* Gives back a message `session` refused: to its composer, or to its draft when its view is no
   longer open. It goes ahead of what was typed since and leaves the caret in that text. A draft
   set aside while browsing sent messages comes back with it. */
function agentGiveBack(session, text) {
  // The reader never typed this one, and Carry on can be pressed again.
  if (flowIsResume(text)) return;
  const ahead = held => (held && held.trim() ? `${text}\n\n${held}` : text);
  // The same session may have been closed and opened again meanwhile.
  if (AGENT_VIEW && AGENT_VIEW.session === session) {
    const box = el("agv-in");
    const { recall } = AGENT_VIEW;
    const { selectionStart: from, selectionEnd: to } = box;
    const typed = !recall && !!box.value.trim();
    box.value = ahead(recall ? recall.draft : box.value);
    const moved = text.length + 2;
    if (typed) box.setSelectionRange(from + moved, to + moved);
    AGENT_VIEW.recall = null;
    agentKeepDraft();
    agentRenderSkills();
    agentFitComposer();
  } else agentSaveDraft(session, ahead(agentDrafts()[session]));
}

const agentModeOptions = spec => spec.modes.map(([id, label]) =>
  `<option value="${esc(id)}">${esc(label)}</option>`).join("");

/* Mounts the view in `host` for one session. `opts` carries `session`, `agent`
   (`claude` or `codex`), `model`, `effort`, `mode`, the `models` it offers, and the `events`
   logged so far. `rest` is set while no agent runs the session, see `notrunning.js`. */
function mountAgentView(host, opts) {
  closeTerminal();
  const spec = AGENT_SPECS[opts.agent] || AGENT_SPECS.claude;
  AGENT_VIEW = {
    pr: PRVIEW, session: opts.session, agent: opts.agent, spec, host,
    model: opts.model, effort: opts.effort || "", mode: spec.modeValue(opts.mode), models: opts.models || [],
    events: [], m: agentFold([]), open: new Set(), batch: [], tab: null, queued: [], sent: null, asks: {}, skill: 0,
    recall: null, caretAuto: false, keysHeld: 0, stopping: null, tasksOpen: false, taskStop: null, reveal: null,
    // Cut outputs drawn, by `seq`: "wanted", "loading", or `{error}` once the fetch failed.
    outputs: new Map(),
    statusWatch: null, statusChip: null, here: null, over: null, barTimer: null,
    rest: opts.rest || null, unshown: false,
    // Where the part of the log starts that the view holds whole, while the steps before it lack their details.
    until: 0, closing: new AbortController(),
  };
  AGENT_VIEW.inForce = { model: AGENT_VIEW.model, effort: AGENT_VIEW.effort, mode: AGENT_VIEW.mode };
  host.innerHTML = `<div class="agview">
    <div class="block" id="agv-bar" hidden></div>
    <div class="agmain"><div class="agscroll" id="agv-tx"><div class="agcol"><div id="agv-pastcol"></div><div id="agv-col"></div></div></div>
      <div class="agwait">${waitBlock("Opening the agent view")}</div>
      <div class="agjump" id="agv-jump" hidden></div></div>
    <div class="agflow" id="agv-flow" hidden></div>
    <div class="agdock"><div class="agcol" id="agv-dock">
      <div class="agtasks" id="agv-tasks" hidden></div>
      <div class="upn" id="agv-upnext" hidden></div>
      <div class="cp" id="agv-cp">
        <div class="cpq" id="agv-old" hidden><div class="agquiet warn">This session runs older Pullman code, so newer features are missing. It restarts by itself once it is idle with nothing running in the background and the board runs the current code, unless it has set itself a timer.
          <button class="rbtn tiny" data-agact="restart" title="Resumes the same conversation on the board's current code. Anything it runs in the background stops, and a timer it set is lost.">Restart</button></div></div>
        <div class="sk" id="agv-skills" hidden></div>
        <div class="composefield"><prompt-field id="agv-in" placeholder="Message ${esc(spec.name)}.${opts.agent === "antigravity" ? "" : ` ${esc(spec.sigil)} for a skill.`}"></prompt-field></div>
        <div class="cpbar" id="agv-cpbar">
          <label class="composechip" title="${opts.agent === "antigravity" ? "Gemini 4 Neon" : "Model, from the next turn"}">${providerLogo(opts.agent, spec.name)}<select id="agv-model"${opts.agent === "antigravity" ? " disabled" : ""} aria-label="Model">${AGENT_VIEW.models.map(([v, l]) =>
            `<option value="${esc(v)}">${esc(l)}</option>`).join("")}</select></label>
          <label class="composechip" id="agv-effort-chip" title="Effort, from the next turn: how long the model thinks before it answers" hidden>${GAUGE_SVG}<select id="agv-effort" aria-label="Effort"></select></label>
          <label class="composechip"${spec.modes.length ? "" : " hidden"} id="agv-mode-chip" title="${esc(spec.modeTitle)}">${SHIELD_SVG}<select id="agv-mode" aria-label="Permissions">${agentModeOptions(spec)}</select></label>
          <button class="attachbtn" data-agact="attach" title="Attach a file at the cursor" aria-label="Attach a file">${CLIP_SVG}</button>
          <div class="cpstate" id="agv-state"><div class="cpnote" id="agv-note"></div><span class="hint" id="agv-hint"></span><span class="agus" id="agv-usage"></span></div>
          <span class="cpacts" id="agv-acts"><button class="rbtn tiny" id="agv-bg" data-agact="background" hidden>Background ${agentKeycap(keyLabel("ctrl+b"))}</button>
          <button class="rbtn tiny stop" id="agv-stop" data-agact="interrupt">Interrupt ${agentKeycap("esc")}</button>
          <button class="rbtn tiny" id="agv-later" data-agact="later" hidden title="Add it to Up next, to go after this turn">Later ${agentKeycap(shortcutLabel("queue"))}</button>
          <button class="rbtn tiny go" id="agv-send" data-agact="send">Send</button></span>
        </div>
      </div>
    </div></div>
  </div>`;
  el("agv-model").value = AGENT_VIEW.model || "";
  el("agv-mode").value = AGENT_VIEW.mode;
  el("agv-in").value = agentDrafts()[opts.session] || "";
  host.addEventListener("click", agentClick);
  host.addEventListener("keydown", agentFieldKey);
  host.addEventListener("input", agentOwnInput);
  host.addEventListener("compositionend", agentOwnInput);
  el("agv-in").addEventListener("input", () => {
    if (!AGENT_VIEW) return;
    AGENT_VIEW.skill = 0;
    AGENT_VIEW.caretAuto = false;
    AGENT_VIEW.recall = null;
    agentRenderSkills();
    agentKeepDraft();
    agentFitComposer();
  });
  // A click in the composer, or its caret leaving, makes any caret there the reader's own.
  // A window or tab losing focus also blurs the composer, but leaves it the active element.
  const ownCaret = () => { if (AGENT_VIEW) AGENT_VIEW.caretAuto = false; };
  el("agv-in").addEventListener("pointerdown", ownCaret);
  el("agv-in").addEventListener("blur", () => { if (document.activeElement !== el("agv-in")) ownCaret(); });
  el("agv-model").addEventListener("change", ev => agentAct("model", { value: ev.target.value }));
  el("agv-effort").addEventListener("change", ev => agentAct("effort", { value: ev.target.value }));
  el("agv-mode").addEventListener("change", ev => agentAct("mode", { value: ev.target.value }));
  const tx = el("agv-tx");
  tx.addEventListener("scroll", agentScrolled);
  tx.addEventListener("pointermove", ev => tx.classList.toggle("near", ev.clientX > tx.getBoundingClientRect().right - AGENT_BAR_NEAR));
  tx.addEventListener("pointerleave", () => tx.classList.remove("near"));
  const rail = el("agv-jump"), leave = () => { if (AGENT_VIEW) agentLight(AGENT_VIEW, "over", null); };
  rail.addEventListener("mouseover", agentJumpOver);
  rail.addEventListener("focusin", agentJumpOver);
  rail.addEventListener("mouseleave", leave);
  rail.addEventListener("focusout", leave);
  mountUpnext(AGENT_VIEW);
  agentWatchStatus(AGENT_VIEW);
  agentEvents(opts.events || []);
  agentFitComposer();
  const box = el("agv-in");
  if (caretFreeFor(host) && focusComposer()) box.setSelectionRange(box.value.length, box.value.length);
}

/* Sizes a text box to its text, up to `limit` pixels. Past that it scrolls. */
function growBox(box, limit) {
  // A box at its old height reports at least that height, so it could never shrink.
  box.style.height = "auto";
  box.style.height = `${Math.min(box.scrollHeight, Math.floor(limit))}px`;
}

/* Sizes the composer to its text, up to half the view's height. Past that it scrolls. */
function agentFitComposer() {
  const v = AGENT_VIEW;
  const cp = el("agv-cp");
  // The view outlives its markup while another pull request view mounts.
  // A hidden box, or one in a hidden tab, reports no height, so it is sized when it shows again.
  if (!v || !cp || cp.hidden || !v.host.clientHeight) return;
  const box = el("agv-in");
  agentPinned(el("agv-tx"), () => growBox(box, v.host.clientHeight / 2));
}

window.addEventListener("resize", agentFitComposer);

/* Puts the caret in the composer, and says whether it went. Refused while a request waits,
   so the request bar's single keys answer it. */
function focusComposer() {
  if (agentAsking(AGENT_VIEW.m)) return false;
  el("agv-in").focus({ preventScroll: true });
  AGENT_VIEW.caretAuto = true;
  return true;
}

function closeAgentView() {
  agentUnfollow();
  if (!AGENT_VIEW) return;
  if (AGENT_VIEW.statusWatch) AGENT_VIEW.statusWatch.disconnect();
  AGENT_VIEW.host.removeEventListener("click", agentClick);
  AGENT_VIEW.host.removeEventListener("keydown", agentFieldKey);
  AGENT_VIEW.host.removeEventListener("input", agentOwnInput);
  AGENT_VIEW.host.removeEventListener("compositionend", agentOwnInput);
  AGENT_VIEW.closing.abort();
  AGENT_VIEW = null;
  asideDraw();
  labelBacklogToggle();
}

/* Whether the session's host runs older code than the board. */
const agentOutdated = v => !!(AGENT_SESSIONS[v.session] || {}).outdated;

/* Whether the session's host takes `command`. Only a Claude host names the commands it takes. */
function agentHostTakes(v, command) {
  const commands = (AGENT_SESSIONS[v.session] || {}).commands;
  return !Array.isArray(commands) || commands.includes(command);
}

/* The session's model as the effort lists name it. */
const agentModelKey = v => v.model || (v.agent === "claude" ? "" : v.agent);

/* The effort levels the session's model takes, or none when its host cannot switch them. */
function agentEfforts(v) {
  return agentHostTakes(v, "set_effort") ? modelEfforts(agentModelKey(v)) : [];
}

/* Whether the session has an effort level that its model lacks and its host can clear. */
function agentLacksEffort(v) {
  return !!v.effort && agentHostTakes(v, "set_effort") && modelLacksEffort(agentModelKey(v), v.effort);
}

/* Offers the levels of the session's model, or those a session not started yet could start at. */
function agentRenderEffort(v) {
  if (v.rest && v.rest.age == null) restEffort("agv-effort", v.rest);
  // Names no default level: a conversation without one can run at its agent's own or at the one in Settings.
  else drawEffort("agv-effort", agentEfforts(v), v.effort);
}

/* Whether the open turn runs a command or subagent the agent can move to the background. */
function agentCanBackground(v) {
  const t = agentCurrent(v.m);
  return !!v.spec.backgrounds && agentHostTakes(v, "background") && AGENT_BUSY.has(v.m.state) && !!t && t.status === "running"
    && t.items.some(i => i.t === "tool" && agentToolRunning(i, v.m) && (i.kind === "command" || i.kind === "agent"));
}

/* Whether a turn may run in view `v`. A held history does not say yet. */
const agentMayRun = v => AGENT_HOLD || AGENT_BUSY.has(v.m.state);

/* Offers to interrupt while a turn may run, and disables Antigravity's Send for as long. */
function agentRenderMayRun(v) {
  // The view outlives its markup while another pull request view mounts.
  const stop = el("agv-stop"), send = el("agv-send");
  if (stop) stop.hidden = !agentMayRun(v);
  if (send && v.agent === "antigravity") send.disabled = agentMayRun(v);
}

/* Whether the view is mounted and in front, so its keys may answer. */
function agentViewLive() {
  // On another tab the view is out of sight, so its keys must not answer or interrupt.
  return !!AGENT_VIEW && !VIEW_MOVES.has(AGENT_VIEW.session)
    && AGENT_VIEW.pr === PRVIEW && frontView() === "prview" && PR_TAB === "session";
}

/* Drops one message `text` from those the view holds as queued. Returns whether it held one. */
function agentUnhold(v, text) {
  const at = v.queued.indexOf(text);
  if (at >= 0) v.queued.splice(at, 1);
  return at >= 0;
}

/* Counts the turns there were when the message still waiting for its echo was sent, once the
   history that came in since is held. */
function agentCountSent(v) {
  if (v.sent) v.sent.after = agentFold(v.events).turns.filter(t => t.at < v.sent.at).length;
}

/* Takes events from the driver. One already held, by `seq`, is skipped, so history
   and the live stream may overlap. `held` marks the history a new view held back. */
function agentEvents(list, held) {
  const v = AGENT_VIEW;
  if (!v) return;
  const last = v.events.length ? v.events[v.events.length - 1].seq : 0;
  const fresh = list.filter(ev => ev.seq > last);
  if (!fresh.length && v.events.length) return;
  // A spread of a whole long history can overflow the call stack.
  for (const ev of fresh) v.events.push(ev);
  // A queued message leaves the composer once the agent takes it. A sent one stands in
  // as the prompt until the agent echoes it, a turn ends without the echo, or the agent stops.
  let listed = v.m.queued;
  // The reader can send while the history is held, and what it logged before that settles nothing.
  const settleSent = ev => { if (!held || !v.sent || ev.at >= v.sent.at) v.sent = null; };
  for (const ev of fresh) {
    // History logged while the agent starts is older than the message sent.
    if (ev.backfill) continue;
    if (ev.type === "message" && ev.role === "user") {
      agentUnhold(v, ev.text);
      settleSent(ev);
    } else if (ev.type === "queued") {
      // The agent's own list takes over from the copy the view held meanwhile.
      for (const q of ev.messages) if (!listed.some(old => old.item === q.item)) agentUnhold(v, q.text);
      listed = ev.messages;
      // The board steers a message sent into a running turn, and Claude then lists it as queued.
      if (v.sent && listed.some(q => q.item != null && q.text === v.sent.text)) settleSent(ev);
    } else if (ev.type === "turn.end") settleSent(ev);
    else if (ev.type === "state" && (ev.state === "exited" || ev.state === "error")) {
      settleSent(ev);
      v.queued = [];
    }
  }
  // `after` was counted while the view held no turns yet.
  if (held) agentCountSent(v);
  v.m = agentFold(v.events, v.sent);
  // The composer hides while the agent asks, so its caret goes too and single keys answer the
  // request. A reader who may be typing there has their next keys held first.
  if (agentAsking(v.m) && document.activeElement === el("agv-in")) {
    if (!v.caretAuto) v.keysHeld = Date.now() + AGENT_KEYS_HELD_MS;
    v.caretAuto = false;
    el("agv-in").blur();
  }
  agentRender();
  // A new list reaches a list already open.
  if (fresh.some(ev => ev.type === "skills")) agentRenderSkills();
  upnextHeard(fresh);
}

/* Keeps a scroller at its bottom while the reader is already there. Drawing around the
   scroller can resize it. `hold` follows no new text, but still keeps the last lines in sight
   for a reader at the bottom. `still` keeps the text where it was on screen, as it stays for
   a reader further up. */
function agentPinned(box, draw, hold, still) {
  const atEnd = box.scrollHeight - box.scrollTop - box.clientHeight < 60;
  const top = box.scrollTop, edge = box.getBoundingClientRect().top, seen = box.clientHeight;
  draw();
  const moved = atEnd && !still ? seen - box.clientHeight : box.getBoundingClientRect().top - edge;
  box.scrollTop = atEnd && !hold && !still ? box.scrollHeight : top + (moved || 0);
}

/* Draws the view. `hold` keeps the transcript's scroll, so a fold the reader clicks
   stays in sight. */
function agentRender(hold) {
  const v = AGENT_VIEW;
  if (!v) return;
  // A secret answer's plain input keeps its focus and caret across a redraw.
  const active = document.activeElement;
  const own = active && active.dataset && active.dataset.agown != null ? active : null;
  // The request bar and the composer come and go with a question and resize the
  // transcript, so the pin spans them too.
  // A selection in the transcript holds it still, so the text never moves under the pointer.
  agentPinned(el("agv-tx"), () => keepFields(v.host, () => agentDraw(v)), hold, selectionLive("#agv-tx"));
  agentLightHere();
  const back = own && v.host.querySelector(`[data-agown="${own.dataset.agown}"][data-q="${own.dataset.q}"]`);
  if (back && back !== own) {
    back.focus();
    back.setSelectionRange(own.selectionStart, own.selectionEnd);
  }
  asideDraw();
}

/* Draws the status line. While the history is held, the session's state is not known yet. */
function agentRenderNote(v) {
  const { m, spec } = v, note = el("agv-note");
  // The view outlives its markup while another pull request view mounts.
  if (!note) return;
  const asks = agentAsking(m), flow = flowNote(m, spec);
  note.innerHTML = (AGENT_HOLD
    ? "<span>Reading the history</span>"
    : asks
    ? `<span class="t-warn">Answer ${esc(spec.name)} above to write to it again.</span>${agentMayRun(v) ? `<span>Or stop the turn with ${agentKeycap("esc")}</span>` : ""}`
    : flow || `${agentStateChip(m)}<span>${esc(agentCap(agentNowDoing(m)))}</span>`);
  agentFollowStatus(v, !AGENT_HOLD && !v.rest && !asks && !flow);
}

/* Draws the request bar, the transcript and the dock of view `v`. */
function agentDraw(v) {
  const { m, spec } = v;
  v.drawn = now();
  const reqs = agentPending(m);
  agentBatch(v);
  const bar = el("agv-bar");
  const html = agentBarHTML(m, spec);
  bar.hidden = !reqs.length;
  if (bar.dataset.html !== html) {
    bar.innerHTML = html;
    bar.dataset.html = html;
  }
  const pinned = flowPinHTML(v);
  el("agv-flow").hidden = !pinned;
  patchHTML(el("agv-flow"), pinned);
  const cur = agentCurrent(m);
  const yours = m.turns.filter(t => agentMine(t).length);
  const stretches = agentStretches(m, spec);
  // A history without a message of the reader's or a run has no rail to hang its cards beside.
  const beside = yours.length || stretches.some(s => agentApart(s[0], spec)) ? html => agentAside("", html) : html => html;
  // The newest turn the reader wrote in heads the lower box, with all that came after it. The
  // rest sits above it in the same scroller, so it shows only when the reader scrolls back up.
  const chunks = [];
  let from = 0;
  for (const s of stretches) {
    const t = s[0];
    if (yours.includes(t)) {
      from = chunks.length;
      chunks.push(agentExchangeHTML(t, v, yours.indexOf(t) >= yours.length - 2));
    } else if (agentApart(t, spec)) chunks.push(agentRunHTML(s, v, !yours.length || yours.at(-1).n < t.n));
    else chunks.push(beside(agentTurnHTML(t, m, spec, t === cur) + flowsAfter(t, v)));
  }
  if (!yours.length) from = Math.max(0, chunks.length - 1);
  // The notes from before the first turn come first.
  const missing = v.until ? `<div class="agquiet">Loading the steps of earlier turns…</div>` : "";
  patchHTML(el("agv-pastcol"), missing + m.notes.map(agentNotice).join("") + chunks.slice(0, from).join(""));
  patchHTML(el("agv-col"), chunks.slice(from).join("") + m.held.map(agentNotice).join("") + agentNowRow(m));
  const mine = yours.flatMap(agentMine);
  el("agv-jump").hidden = mine.length < 2;
  patchHTML(el("agv-jump"), mine.length < 2 ? "" : agentJumpHTML(mine, v));
  const busy = AGENT_BUSY.has(m.state);
  // While the agent asks, the composer gives way, so the answers are the only way on.
  const asking = agentAsking(m);
  const cp = el("agv-cp");
  const shown = cp.hidden && !asking;
  // The status line sits in the composer, so it steps out while the composer is hidden.
  if (cp.hidden !== asking) {
    if (asking) el("agv-dock").insertBefore(el("agv-state"), cp);
    else el("agv-cpbar").insertBefore(el("agv-state"), el("agv-acts"));
  }
  cp.hidden = asking;
  if (shown) agentFitComposer();
  agentRenderNote(v);
  agentDrawTasks(v);
  agentRenderMayRun(v);
  agentRenderHost(v);
  const held = el("agv-in").held;
  if (!held || held.button !== el("agv-send")) el("agv-send").textContent = busy ? spec.busySend : "Send";
  el("agv-hint").hidden = asking;
  el("agv-hint").textContent = busy ? spec.busyHint : "↩ send · ⇧↩ new line";
  agentRenderUsage();
  upnextDraw(v);
  if (v.rest) restDraw(v);
  agentLoadOutputs(v);
  // The side panel says what the agent does now and offers to stop its converge.
  drawFacts();
}

const agentJumpArrow = d => `<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="${d}"/></svg>`;

/* The rail beside the history: a mark for each of `mine`, the reader's messages, which jumps to
   it. A message sent while a turn ran has a hollow mark. Hovering the rail lists them beside the
   same marks, and two buttons step to the one above or below what is in sight. */
function agentJumpHTML(mine, v) {
  const line = it => labelPaths(it.text.trim()).split("\n")[0].slice(0, AGENT_SENT_MAX);
  const button = (it, cls, rest) => {
    const all = [cls, it.steer ? "mid" : "", it.id === v.here ? "here" : "", it.id === v.over ? "over" : ""].filter(Boolean).join(" ");
    return `<button${all ? ` class="${all}"` : ""} data-agact="jump" data-msg="${esc(it.id)}"${rest}</button>`;
  };
  return `<div class="agjlist"><div class="h"><b>Your messages</b><span>${mine.length}</span></div><div class="agjrows" id="agv-jrows">`
    + mine.map(it => button(it, "it", `${it.steer ? ` title="Sent while a turn ran"` : ""}><i></i>`
      + `<span class="tx">${agentWords(it.text.trim().slice(0, AGENT_LISTED_MAX), v.spec)}</span><span class="tm">${esc(fmtClock(it.at))}</span>`)).join("") + `</div></div>`
    + `<div class="agjmarks" id="agv-jmarks">${mine.map(it => button(it, "", ` aria-label="${esc(`Your message at ${fmtClock(it.at)}: ${line(it)}`)}">`)).join("")}</div>`
    + `<div class="agjnav"><button data-agact="jump" data-by="-1" title="Your message above" aria-label="Your message above">${agentJumpArrow("M4 10l4-4 4 4")}</button>`
    + `<button data-agact="jump" data-by="1" title="Your message below" aria-label="Your message below">${agentJumpArrow("M4 6l4 4 4-4")}</button></div>`;
}

/* Lights message `id`, or none, on its mark and in the list: `here` is the one the history is at,
   `over` the one under the pointer. */
function agentLight(v, as, id) {
  if (v[as] === id) return;
  v[as] = id;
  for (const b of el("agv-jump").querySelectorAll("[data-msg]")) b.classList.toggle(as, b.dataset.msg === id);
}

const agentAtEnd = tx => tx.scrollHeight - tx.scrollTop - tx.clientHeight < 2;

/* Shows the history's scrollbar for a moment. Following new text also scrolls, but always to the
   end, so a scroll that lands there does not bring the scrollbar up. */
function agentScrolled() {
  const v = AGENT_VIEW, tx = el("agv-tx");
  if (!v || !tx) return;
  agentLightHere();
  if (agentAtEnd(tx)) return;
  tx.classList.add("moving");
  clearTimeout(v.barTimer);
  v.barTimer = setTimeout(() => tx.classList.remove("moving"), AGENT_BAR_MS);
}

/* Lights the message whose exchange is at the top of what is in sight, or the last one at the end,
   where the step down is dimmed. */
function agentLightHere() {
  const v = AGENT_VIEW, tx = el("agv-tx");
  if (!v || !tx || el("agv-jump").hidden) return;
  const rows = agentMineRows(), off = agentJumpOff();
  const atEnd = agentAtEnd(tx);
  el("agv-jump").classList.toggle("end", atEnd);
  const row = atEnd ? rows.at(-1) : rows.findLast(r => off(r) <= 2) || rows[0];
  agentLight(v, "here", row ? row.dataset.msg : null);
}

/* Follows the pointer or the focus over the rail. The list opens at the message the history is at,
   and a mark brings its own row into sight. A row never scrolls the list, since pressing it can focus
   it and a list that moves under the pointer loses the click. */
function agentJumpOver(ev) {
  const v = AGENT_VIEW;
  if (!v) return;
  const b = ev.target.closest("[data-msg]");
  agentLight(v, "over", b ? b.dataset.msg : null);
  const at = b ? (el("agv-jmarks").contains(b) ? v.over : null) : el("agv-jump").contains(ev.relatedTarget) ? null : v.here;
  const box = el("agv-jrows"), row = at != null && [...box.children].find(r => r.dataset.msg === at);
  if (!row || (row.offsetTop >= box.scrollTop && row.offsetTop + row.offsetHeight <= box.scrollTop + box.clientHeight)) return;
  box.scrollTop = row.offsetTop - (box.clientHeight - row.offsetHeight) / 2;
}

/* The reader's messages in the history. A turn's card draws its messages again, so only the rows
   on the history's own rail count. */
const agentMineRows = () => [...el("agv-tx").querySelectorAll(".um[data-msg]")].filter(row => !row.closest(".agturn"));

/* Measures how far a row is below where a jump puts it. */
function agentJumpOff() {
  const edge = el("agv-tx").getBoundingClientRect().top + AGENT_JUMP_TOP;
  return row => row.getBoundingClientRect().top - edge;
}

/* Scrolls the history to the reader's message `id`. Without one it steps by `by` to their message
   above (`-1`) or below (`1`) the top of what is in sight, and past the last one to the end. */
function agentJump(id, by) {
  const tx = el("agv-tx"), rows = agentMineRows(), off = agentJumpOff();
  const row = id != null ? rows.find(r => r.dataset.msg === id) : by < 0 ? rows.findLast(r => off(r) < -2) : rows.find(r => off(r) > 2);
  if (!row) {
    if (by > 0) tx.scrollTop = tx.scrollHeight;
    return;
  }
  tx.scrollTop += off(row);
  // Removed and added again with a layout between, so a second jump to the same message flashes too.
  row.classList.remove("landed");
  void row.offsetWidth;
  row.classList.add("landed");
}

/* Hides the status line's chip and words while the row that ends the history, which says the same, is in view. */
function agentWatchStatus(v) {
  if (!window.IntersectionObserver) return;
  const note = el("agv-note");
  v.statusWatch = new IntersectionObserver(seen => {
    const last = seen.filter(x => x.target === v.statusChip).at(-1);
    if (last) note.classList.toggle("told", last.intersectionRatio >= .5);
  }, { root: el("agv-tx"), threshold: .5 });
}

/* Watches the row that ends the history as drawn now. Without one, or unless the status line
   `repeats` it, the status line shows. */
function agentFollowStatus(v, repeats) {
  const chip = repeats ? el("agv-col").querySelector(".agrow.now") : null;
  if (!v.statusWatch || chip === v.statusChip) return;
  v.statusWatch.disconnect();
  v.statusChip = chip;
  if (chip) v.statusWatch.observe(chip);
  else el("agv-note").classList.remove("told");
}

/* What to call a background task: its title, its call's, or just its kind. */
const agentTaskName = (task, call) => agentBareCommand(task.title || (call && call.title) || agentCap(task.kind || "task"));

/* The step a background task is on, or the command it runs unless its name already is that command. */
function agentTaskNow(task, call, m) {
  if (task.kind === "agent") return agentStepNow(call ? call.sub : [], m) || `<span class="t-faint">${AGENT_VIEW.until ? "Loading its steps…" : "Starting"}</span>`;
  const command = agentBareCommand((call && call.title) || "");
  return command && command !== agentTaskName(task, call) ? `<code>${esc(command)}</code>` : "";
}

/* The line that counts what runs in the background and opens its list. Folded, it also names
   the tasks and says how long the longest has run. A single task has room for its step too. */
function agentTasksLine(v) {
  const { tasks } = v.m;
  const call = task => (task.item != null ? agentCall(v.m, task.item) : null);
  const names = tasks.map(task => esc(agentTaskName(task, call(task)))).join(" · ");
  const now = tasks.length === 1 ? agentTaskNow(tasks[0], call(tasks[0]), v.m) : "";
  const since = tasks.map(task => task.started).filter(at => at != null);
  const took = since.length ? `${tasks.length > 1 ? "longest " : ""}${ageSpan(Math.min(...since), "", true)}` : "";
  return `<button class="agtaskt" data-agact="tasks" aria-expanded="${v.tasksOpen}">${checkGlyph("running")}`
    + `<b>${esc(agentTaskWords(tasks))} in the background</b>`
    + (v.tasksOpen ? "" : `<span class="what"><span class="names">${names}</span>${now ? `<span class="now">${now}</span>` : ""}</span>${took ? `<span class="m">${took}</span>` : ""}`)
    + `<span class="chev">›</span></button>`;
}

/* One background task: what it is, where it started, how long it has run, and the step it is on. */
function agentTaskRow(task, v) {
  const m = v.m;
  const call = task.item != null ? agentCall(m, task.item) : null;
  const t = call && m.turns.find(x => x.items.includes(call));
  const steps = call && task.kind === "agent" ? call.sub : [];
  const facts = [task.kind, t ? `Turn ${t.n}` : "", steps.length && !v.until ? agentCount(steps.length, "1 step", "# steps") : ""].filter(Boolean).map(esc)
    .concat(task.started != null ? [ageSpan(task.started, "", true)] : []).join(" · ");
  const now = agentTaskNow(task, call, m);
  const title = esc(agentTaskName(task, call));
  const name = call ? `<button class="name" data-agact="task-show" data-item="${esc(task.item)}" title="Show it in its turn">${title}</button>`
    : `<span class="name">${title}</span>`;
  const sure = v.taskStop === task.item;
  const stop = task.item != null && agentHostTakes(v, "stop_task")
    ? `<button class="rbtn tiny${sure ? " stop" : ""}" data-agact="task-stop" data-item="${esc(task.item)}">${sure ? "Stop it" : "Stop"}</button>` : "";
  return `<div class="agtask">${checkGlyph("running")}${name}<span class="m">${facts}</span><span class="now">${now}</span>${stop}</div>`;
}

/* The tasks a Stop on `item` ends, where `*` is every one listed. */
function agentStopItems(v, item) {
  return v.m.tasks.map(task => task.item).filter(id => id != null && (item === "*" || id === item));
}

/* Whether the reader pressed Stop on `item` once, and it still ends the same tasks. */
function agentStopArmed(v, item) {
  const items = agentStopItems(v, item);
  return v.taskStop === item && items.length === v.stopSelection.length && items.every(id => v.stopSelection.includes(id));
}

/* What runs in the background, above the message box: one line, and the list under it once opened. */
function agentDrawTasks(v) {
  const box = el("agv-tasks");
  const tasks = v.m.tasks;
  if (!tasks.length) v.tasksOpen = false;
  if (v.taskStop != null && !agentStopArmed(v, v.taskStop)) v.taskStop = null;
  box.hidden = !tasks.length;
  box.classList.toggle("open", v.tasksOpen);
  if (!v.tasksOpen) {
    patchHTML(box, tasks.length ? `<div class="agtaskh">${agentTasksLine(v)}</div>` : "");
    return;
  }
  const stoppable = tasks.filter(task => task.item != null).length > 1 && agentHostTakes(v, "stop_task");
  const all = v.taskStop === "*";
  const note = tasks.some(task => task.stale) ? "Showing the last known commands. Pullman will check again."
    : v.spec.backgrounds ? `${v.spec.name} reports on each one when it is back. A message reaches ${v.spec.name} meanwhile.`
    : `You can keep messaging ${v.spec.name} while these commands run.`;
  patchHTML(box, `<div class="agtaskh">${agentTasksLine(v)}`
    + `${stoppable ? `<button class="rbtn tiny${all ? " stop" : ""}" data-agact="task-stop" data-item="*">${all ? "Stop all of them" : "Stop all"}</button>` : ""}</div>`
    + `<div class="agtaskl">${tasks.map(task => agentTaskRow(task, v)).join("")}</div>`
    + `<div class="agtaskf">${esc(note)}</div>`);
}

/* Shows the notice of a host on older code, and Background when the host can take it. */
function agentRenderHost(v) {
  el("agv-old").hidden = !agentOutdated(v);
  el("agv-bg").hidden = !agentCanBackground(v);
  agentRenderEffort(v);
}

// ---------------------------------------------------------------------------
// The board's sessions
// ---------------------------------------------------------------------------
/* Takes the board's driver sessions from a poll asked at `askedAt`. A session the terminal
   shows moves to the agent view once the board reports it driven. A view named after the
   poll was asked stays, or a launch would open a terminal only to swap it out. So does the
   view of a session that is moving, until the board answers the move. */
function setAgentSessions(found, askedAt) {
  const next = Object.assign({}, found);
  for (const [name, at] of SESSION_VIEW_NOTED) {
    if (askedAt == null || at < askedAt) SESSION_VIEW_NOTED.delete(name);
  }
  for (const name of [...SESSION_VIEW_NOTED.keys(), ...VIEW_MOVES.keys()]) {
    if (AGENT_SESSIONS[name]) next[name] = AGENT_SESSIONS[name];
    else delete next[name];
  }
  AGENT_SESSIONS = next;
  // The view outlives its markup while another pull request view mounts.
  if (AGENT_VIEW && el("agv-old")) {
    agentRenderHost(AGENT_VIEW);
    asideDraw();
  }
  // Something else started the session, such as another window.
  const rest = AGENT_VIEW && AGENT_VIEW.rest;
  if (rest && !rest.starting && next[AGENT_VIEW.session]) mountAgentSession(AGENT_VIEW.session);
  if (!TERM_SESSION || !AGENT_SESSIONS[TERM_SESSION]) return;
  mountAgentSession(TERM_SESSION);
}

/* Records which view the board shows session `name` in, from `info.view`. An answer that
   names the view, such as a launch's, is newer than the last poll. */
function noteSessionView(name, info) {
  if (!name || !info || !info.view) return;
  if (info.view === "agent") AGENT_SESSIONS[name] = info;
  else delete AGENT_SESSIONS[name];
  SESSION_VIEW_NOTED.set(name, performance.now());
}

/* Opens a driver session in the session box and follows its events. */
function mountAgentSession(session) {
  const host = el("pv-term");
  if (!host || (AGENT_VIEW && AGENT_VIEW.session === session && AGENT_STREAM)) return;
  const info = AGENT_SESSIONS[session] || {};
  const model = info.model === info.agent ? "" : info.model || "";
  mountAgentView(host, { session, agent: info.agent, model, effort: info.effort, mode: info.mode,
    models: agentModels(info.agent, info.model) });
  coverMove(session);
  labelViewSwitch();
  agentFollow(AGENT_VIEW);
}

/* The models the view's picker offers for `agent`, as `[value, label]`. The empty value
   is the agent's own default, which the board's list names by the agent's id. The session's
   model is offered even when the board's list lacks it. */
function agentModels(agent, model) {
  if (agent === "antigravity") return [["antigravity:neon", "Gemini 4 Neon"]];
  const own = agent === "codex" ? "codex" : "claude";
  const listed = boardModels().filter(c => c.agent === own && c.id !== own).map(c => [c.id, c.label]);
  if (model && model !== own && !listed.some(([id]) => id === model)) listed.push([model, modelName(model)]);
  return [["", `${(AGENT_SPECS[agent] || AGENT_SPECS.claude).name} default`], ...listed];
}

/* Follows the view's session from the last event it holds, once it runs. The browser reconnects a
   dropped stream by itself and resumes after the last id it got. A stream it gave up
   on is opened again. A history cut off before `ready` stays held in the inbox, since half of
   one would read as the session's current state. */
function agentFollow(v) {
  if (FIXTURE || !v || v.rest || streamsPaused()) return;
  if (!AGENT_HOLD) agentDrain();
  if (AGENT_STREAM) AGENT_STREAM.close();
  const { seq: last } = AGENT_INBOX.at(-1) || v.events.at(-1) || { seq: 0 };
  const recent = last ? "" : "&recent=1";
  const stream = new EventSource(`${API}agent?session=${encodeURIComponent(v.session)}&after=${last}${recent}`);
  AGENT_STREAM = stream;
  // A view without its whole history keeps its transcript hidden until the board's `ready` ends
  // the history, so the history is drawn once instead of scrolling past as it arrives. A busy
  // machine can take seconds to send it, so no timer ends the wait.
  if (!v.events.length) {
    v.host.classList.add("loading");
    AGENT_HOLD = true;
    agentRenderNote(v);
    agentRenderMayRun(v);
    upnextRefresh();
  }
  // A long history comes without the details of the steps in its older part.
  stream.addEventListener("recent", ev => {
    if (AGENT_STREAM === stream) v.until = JSON.parse(ev.data).until;
  });
  stream.addEventListener("ready", () => {
    if (AGENT_STREAM !== stream) return;
    agentRelease();
  });
  stream.onmessage = ev => {
    if (AGENT_STREAM !== stream) return;
    try { AGENT_INBOX.push(JSON.parse(ev.data)); } catch (err) { return; }
    // A history arrives as thousands of events, and each draw folds them all, so
    // whatever arrived together is drawn once.
    if (AGENT_INBOX.length === 1 && !AGENT_HOLD) setTimeout(agentDrain, 0);
  };
  stream.onerror = () => {
    if (AGENT_STREAM !== stream || stream.readyState !== EventSource.CLOSED) return;
    setTimeout(() => { if (AGENT_STREAM === stream && AGENT_VIEW === v) agentFollow(v); }, AGENT_RETRY_MS);
  };
}

/* Draws the history a new view held back and shows its transcript, at where the session stands. */
function agentRelease() {
  if (!AGENT_HOLD) return;
  AGENT_HOLD = false;
  agentDrain(true);
  if (!AGENT_VIEW) return;
  AGENT_VIEW.host.classList.remove("loading");
  // An empty history draws nothing.
  agentRenderNote(AGENT_VIEW);
  agentRenderMayRun(AGENT_VIEW);
  upnextRefresh();
  clearMoveWait();
  // Behind another tab the transcript has no height and takes no scroll.
  AGENT_VIEW.unshown = !AGENT_VIEW.host.clientHeight;
  agentShowLatest();
  // Not at once, so a reader who only looks through sessions costs the board nothing, unless an
  // edit waits for its changes.
  const wait = agentPending(AGENT_VIEW.m).some(agentChangesLoading) ? 0 : AGENT_RETRY_MS;
  if (AGENT_VIEW.until) setTimeout(agentLoadEarlier, wait, AGENT_VIEW);
}

/* Fetches the older part of the history whole, with the details it came without, and tries again
   until the board answers. */
async function agentLoadEarlier(v) {
  if (AGENT_VIEW !== v) return;
  let earlier = null;
  try {
    const res = await fetch(`${API}agent/earlier?session=${encodeURIComponent(v.session)}&until=${v.until}`, { signal: v.closing.signal });
    if (res.ok) earlier = (await res.json()).events;
  } catch (err) { /* the board is away, or the view closed */ }
  if (AGENT_VIEW !== v) return;
  if (!earlier) {
    setTimeout(agentLoadEarlier, AGENT_RETRY_MS, v);
    return;
  }
  const last = earlier.length ? earlier.at(-1).seq : 0;
  v.events = earlier.concat(v.events.filter(ev => ev.seq > last));
  v.until = 0;
  agentCountSent(v);
  v.m = agentFold(v.events, v.sent);
  agentKeepPlace(agentRender);
}

/* Runs `draw`, which changes the history around what is in sight, and keeps the reader's place: at
   the end, unless they have text selected, else at the first message in sight that is still drawn,
   else as far from the end as before. */
function agentKeepPlace(draw) {
  const tx = el("agv-tx");
  const follow = agentAtEnd(tx) && !selectionLive("#agv-tx"), below = tx.scrollHeight - tx.scrollTop;
  const rows = () => [...tx.querySelectorAll("[data-said], .um[data-msg]")];
  // A turn's card draws its messages again.
  const key = row => `${!!row.closest(".agturn")}:${row.dataset.said || row.dataset.msg}`;
  const box = row => row.getBoundingClientRect();
  const edge = box(tx).top;
  const seen = rows().filter(row => box(row).bottom > edge).map(row => [key(row), box(row).top]);
  draw();
  if (follow) return;
  const drawn = new Map(rows().map(row => [key(row), row]));
  const kept = seen.find(([id]) => drawn.has(id));
  if (kept) tx.scrollTop += box(drawn.get(kept[0])).top - kept[1];
  else tx.scrollTop = tx.scrollHeight - below;
}

/* Scrolls to the history's end, or to the first line of its last report when that is too long to
   show whole and follows the reader's last message. The end is what counts while a turn runs or
   waits on the reader, and when a turn stopped short or logged an error since the last news. */
function agentShowLatest() {
  const tx = el("agv-tx");
  if (!tx) return;
  tx.scrollTop = tx.scrollHeight;
  const { m } = AGENT_VIEW;
  if (AGENT_BUSY.has(m.state)) return;
  const since = m.turns.slice(Math.max(0, m.turns.findLastIndex(t => agentNews(t, m))));
  if (since.some(agentStoppedShort) || agentErrors(since).length || m.held.some(n => n.level === "error")) return;
  const last = [...tx.querySelectorAll(".agrow.rep, .um[data-msg]")].findLast(r => !r.closest(".agturn"));
  if (!last || !last.matches(".agrow.rep")) return;
  const above = agentJumpOff()(last) - AGENT_REPORT_LEAD;
  if (above < 0) tx.scrollTop += above;
}

/* Draws the events that wait in the inbox. `held` marks them as the history a new view held back. */
function agentDrain(held) {
  const list = AGENT_INBOX;
  AGENT_INBOX = [];
  if (list.length) agentEvents(list, held);
}

function agentUnfollow() {
  if (AGENT_STREAM) AGENT_STREAM.close();
  AGENT_STREAM = null;
  AGENT_INBOX = [];
  AGENT_HOLD = false;
}

/* Labels the switch that moves the shown session to its other view. The
   coordinator and the trunk-red lead run only in a terminal, so they get no button. A session
   that is moving already shows as in the view it moves to. */
function labelViewSwitch() {
  const b = el("pv-switch");
  if (!b) return;
  const session = shownSession();
  const fixed = isCoordSession(session) || session === (panel("trunk_red").data || {}).lead_session;
  b.hidden = FIXTURE || fixed || !session || !!(AGENT_VIEW && AGENT_VIEW.rest)
    || AGENT_SESSIONS[session]?.agent === "antigravity" || !!AGENT_SESSIONS[session]?.hosted;
  if (b.hidden) return;
  const shows = VIEW_MOVES.get(session) || (AGENT_SESSIONS[session] ? "agent" : "terminal");
  const view = shows === "agent" ? "terminal" : "agent";
  b.disabled = VIEW_MOVES.has(session);
  b.dataset.session = session;
  b.dataset.view = view;
  el("pv-current").textContent = view === "agent" ? "Terminal" : "Agent";
  b.textContent = view === "agent" ? "Agent" : "Terminal";
  b.title = "Ends this view's process and resumes the same conversation in the other view";
}

/* Covers the session box with a loader that says `view` is opening. */
function drawMoveWait(view) {
  if (MOVE_WAIT) MOVE_WAIT.remove();
  MOVE_WAIT = document.createElement("div");
  MOVE_WAIT.className = "pvmove";
  MOVE_WAIT.innerHTML = waitBlock(view === "agent" ? "Opening the agent view" : "Opening the terminal");
  el("pv-term").appendChild(MOVE_WAIT);
}

/* Takes the loader off the session box. It stays while the board still moves the shown
   session, whose old view may only now finish loading under it. */
function clearMoveWait() {
  if (!MOVE_WAIT || VIEW_MOVES.has(shownSession())) return;
  MOVE_WAIT.remove();
  MOVE_WAIT = null;
  el("pv-term").classList.remove("moving");
}

/* Covers the old view of `session` with a loader while the board moves the session. */
function coverMove(session) {
  if (!VIEW_MOVES.has(session)) return;
  // Keys typed now must not reach the process that is ending.
  if (document.activeElement) document.activeElement.blur();
  drawMoveWait(VIEW_MOVES.get(session));
  el("pv-term").classList.add("moving");
}

/* Shows the move of the shown `session` to `view` before the board has answered it. The old
   view stays mounted under the loader, for a move the board refuses. */
function showMove(session, view) {
  VIEW_MOVES.set(session, view);
  if (shownSession() !== session) return;
  if (PR_TAB !== "session") showPRTab("session");
  coverMove(session);
  labelViewSwitch();
}

/* Ends what `showMove` shows, once the board has answered. */
function endMove(session) {
  VIEW_MOVES.delete(session);
  if (shownSession() !== session) return;
  clearMoveWait();
  // A refused move can leave the old terminal still opening, and hidden until it has drawn. An
  // agent view has its own loader, which leaves the composer in reach.
  if (el("pv-term").classList.contains("loading") && !AGENT_VIEW) drawMoveWait("terminal");
  labelViewSwitch();
}

/* Moves `session` to `view` on the same conversation, and shows it there. `restart` runs
   it in a new process even when it already shows in `view`. A busy session is refused
   until a second press soon after. */
async function switchView(session, view, restart = false) {
  if (VIEW_MOVES.has(session)) return;
  const key = `${session}:${restart ? "restart" : view}`;
  const force = performance.now() - (VIEW_SWITCH_ARMED.get(key) ?? -Infinity) < VIEW_SWITCH_FORCE_MS;
  if (!restart) showMove(session, view);
  let body = {};
  let ok = false;
  try {
    const res = await fetch(`${API}agent`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ session, command: restart ? "restart" : "move", view, force }),
    });
    body = await res.json().catch(() => ({}));
    ok = res.ok && body.ok;
  } catch (err) {
    body = { error: `the board could not reach the session: ${err}` };
  }
  // A move can start while a restart is pending, and only its own answer ends it.
  if (!restart) endMove(session);
  VIEW_SWITCH_ARMED.delete(key);
  if (!ok && body.retry) VIEW_SWITCH_ARMED.set(key, performance.now());
  const done = restart ? "the session restarted on the board's current code"
    : `the session moved to the ${view === "agent" ? "agent view" : "terminal"}`;
  toast(ok ? done : body.error || `the session could not be ${restart ? "restarted" : "moved"}`, null, !ok);
  const shown = shownSession() === session;
  if (!ok) {
    if (shown) focusSession();
    return;
  }
  noteSessionView(session, body);
  if (shown) {
    // A workflow answer asked for mid-move could find the session gone or new.
    PRVIEW_LIVE_AT = performance.now();
    mountTerminal(session, true);
    if (!restart && el("pv-term").classList.contains("loading") && !AGENT_VIEW) drawMoveWait(view);
  }
  labelViewSwitch();
  // The session lists show the move at once rather than at the next interval.
  ETAG = null;
  poll();
  refreshWorkflow(true);
}

// ---------------------------------------------------------------------------
// Commands
// ---------------------------------------------------------------------------
/* Sends a picked `model`, `effort` or `mode`. Shows the one in force again when the session refuses it. */
async function agentSwitch(key, value, command) {
  const v = AGENT_VIEW;
  v[key] = value;
  if (await agentCommand(command)) { v.inForce[key] = value; return; }
  // A later pick is still being answered, and the view can be gone by now.
  if (v[key] !== value) return;
  v[key] = v.inForce[key];
  if (AGENT_VIEW === v) el(`agv-${key}`).value = v[key] || "";
}

/* Switches the model, and puts an effort level the new one does not take back to the default. */
async function agentSwitchModel(model) {
  const v = AGENT_VIEW;
  await agentSwitch("model", model, { command: "set_model", model });
  if (AGENT_VIEW !== v) return;
  agentRenderEffort(v);
  if (!agentLacksEffort(v)) return;
  toast(noEffortText((v.models.find(([id]) => id === (v.model || "")) || [])[1], v.effort));
  await agentSwitch("effort", "", { command: "set_effort", effort: null });
}

async function postAgentCommand(session, command) {
  const res = await fetch(`${API}agent`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ session, ...command }),
  }).catch(err => { throw new Error(`the board could not reach the session: ${err}`); });
  const body = await res.json().catch(() => ({}));
  if (!res.ok || !body.ok) throw new Error(body.error || `the session refused ${command.command} (${res.status})`);
}

/* Sends one contract command to the session's driver. Its effect arrives as events.
   Returns whether the session took it. */
async function agentCommand(command) {
  const v = AGENT_VIEW;
  if (!v) return false;
  if (FIXTURE) { agentEvents(agentFixtureReply(v, command)); return true; }
  try {
    await postAgentCommand(v.session, command);
    return true;
  } catch (err) {
    toast(err.message, null, true);
  }
  // A message the agent never took leaves the queue above the composer, or the turn.
  const unheld = command.command === "steer" && agentUnhold(v, command.text);
  const unsent = command.command === "send" && v.sent && v.sent.text === command.text;
  if (unsent) {
    v.sent = null;
    v.m = agentFold(v.events);
  }
  if ((unheld || unsent) && AGENT_VIEW === v) agentRender();
  return false;
}

/* Sends the reader's message, and gives a refused one back. Returns whether the session took it. */
async function agentDeliver(v, command) {
  const took = await agentCommand(command);
  if (took === false) agentGiveBack(v.session, command.text);
  return took;
}

/* Sends what the composer holds: a new turn when the agent is free, else steered into
   the running turn. Claude takes a steered message between two steps, so it waits in
   the composer until then. The promise it returns holds whether the message was taken. */
function agentSubmit(text) {
  const v = AGENT_VIEW;
  text = String(text || "").trim();
  if (!v || !text) return Promise.resolve(false);
  if (v.rest && v.rest.starting) {
    toast(`${v.spec.name} is still starting. Send this once it runs.`, null, true);
    return Promise.resolve(false);
  }
  if (v.rest) return restStart(v, text);
  let taken;
  // A message sent before the first one's turn starts joins that turn.
  if (AGENT_BUSY.has(v.m.state) || v.sent) {
    if (v.agent !== "codex") v.queued.push(text);
    taken = agentDeliver(v, { command: "steer", text });
  } else {
    v.sent = { text, at: Date.now() / 1000, after: v.m.turns.length };
    v.m = agentFold(v.events, v.sent);
    taken = agentDeliver(v, { command: "send", text });
  }
  agentRender();
  return taken;
}

/* Picks option `k` of question `qi`, or the reader's own words for `AGENT_OWN`. One
   question taking one answer is sent at once. Of several, a single answer opens the next. */
function agentPick(r, qi, k) {
  const q = (r.questions || [])[qi];
  const label = k === AGENT_OWN ? AGENT_OWN : q && agentOptLabel((q.options || [])[k]);
  if (!label) return;
  const a = agentAsk(r);
  const cur = a.pick[q.id] || [];
  a.pick[q.id] = !q.multiple ? [label] : cur.includes(label) ? cur.filter(x => x !== label) : [...cur, label];
  if (label === AGENT_OWN) { agentRender(true); agentFocusOwn(r); return; }
  if (agentAskOnce(r)) { agentAnswerSend(r); return; }
  if (!q.multiple && r.questions.length > 1) a.tab = qi + 1;
  agentRender(true);
}

const agentOwnField = r => AGENT_VIEW.host.querySelector(`[data-agown="${r.request}"]`);

/* Puts the cursor in the open question's own answer. Returns whether there was one. */
function agentFocusOwn(r) {
  const box = agentOwnField(r);
  if (box) box.focus();
  return !!box;
}

/* Sends every answer of request `r`, once each of its questions has one. */
function agentAnswerSend(r) {
  const v = AGENT_VIEW;
  const qs = r.questions || [];
  if (!qs.length || !qs.every(q => agentAnswered(r, q))) return;
  const answers = Object.fromEntries(qs.map(q => [q.id, agentAnswerOf(r, q)]));
  // Cleared once sent, so a refused answer can be given again.
  delete v.asks[r.request];
  agentCommand({ command: "approve", request: r.request, decision: "accept", answers });
}

/* Keeps the reader's own words for a question as they type, picked while they hold any.
   A redraw replaces a secret answer's field, so an IME composition is kept only once it ends. */
function agentOwnInput(ev) {
  if (ev.isComposing) return;
  const d = ev.target.dataset || {};
  const r = AGENT_VIEW && d.agown != null ? AGENT_VIEW.m.reqs[d.agown] : null;
  const q = r && (r.questions || [])[Number(d.q)];
  if (!q) return;
  const a = agentAsk(r);
  a.own[q.id] = ev.target.value;
  const rest = (a.pick[q.id] || []).filter(x => x !== AGENT_OWN && q.multiple);
  a.pick[q.id] = ev.target.value.trim() ? [...rest, AGENT_OWN] : rest;
  agentRender(true);
}

/* Runs one of the view's actions. `data` is the clicked element's dataset or the
   key's equivalent. */
function agentAct(act, data = {}) {
  const v = AGENT_VIEW;
  if (!v) return;
  const r = data.req != null ? v.m.reqs[data.req] : null;
  if (flowAct(act, data, v) || upnextAct(act, data, v)) return;
  if (v.rest && restAct(act, data, v)) return;
  if (act === "fold") {
    v.open.delete(data.key);
    v.open.delete(`-${data.key}`);
    v.open.add(data.open === "1" || data.open === 1 ? `-${data.key}` : data.key);
    agentRender(true);
  } else if (act === "approve" && r && r.decision === undefined && agentMayAnswer(r, data.dec)) {
    v.tab = null;
    agentCommand({ command: "approve", request: r.request, decision: data.dec });
  } else if (act === "apptab" && r) {
    v.tab = r.request;
    agentRender(true);
  } else if (act === "pick" && r && r.decision === undefined) {
    agentPick(r, Number(data.q) || 0, data.opt === "own" ? AGENT_OWN : Number(data.opt));
  } else if (act === "asktab" && r && r.decision === undefined) {
    // The next tab takes this one's field away, and a file on its way with it.
    if (awaitsFiles(agentOwnField(r), () => agentAct(act, data))) return;
    agentAsk(r).tab = Math.max(0, Math.min(Number(data.tab) || 0, (r.questions || []).length));
    agentRender(true);
  } else if (act === "asksend" && r && r.decision === undefined) {
    if (awaitsFiles(agentOwnField(r), () => agentAct(act, data))) return;
    agentAnswerSend(r);
  } else if (act === "showask") {
    // The reader may have folded the turn that asks, and its card is the only way on.
    for (const t of v.m.turns) if (agentActive(t, v.m)) v.open.delete(`-${t.id}`);
    agentRender(true);
    const card = v.host.querySelector("[data-agask]");
    if (card) card.scrollIntoView({ block: "start", behavior: "smooth" });
  } else if (act === "interrupt" && agentMayRun(v)) {
    agentCommand({ command: "interrupt" });
  } else if (act === "background" && agentCanBackground(v)) {
    agentCommand({ command: "background" });
  } else if (act === "jump") {
    agentJump(data.msg, Number(data.by));
  } else if (act === "tasks") {
    v.tasksOpen = !v.tasksOpen && v.m.tasks.length > 0;
    v.taskStop = null;
    agentRender(true);
  } else if (act === "task-show") {
    v.reveal = data.item;
    v.tasksOpen = false;
    agentRender(true);
    v.reveal = null;
    const row = [...v.host.querySelectorAll("button[data-key]")].find(b => b.dataset.key === data.item);
    if (row) row.scrollIntoView({ block: "center", behavior: "smooth" });
  } else if (act === "task-stop") {
    // The first press asks, since what the task has done so far is lost.
    if (!agentStopArmed(v, data.item)) {
      v.taskStop = data.item;
      v.stopSelection = agentStopItems(v, data.item);
    } else {
      v.taskStop = null;
      const items = v.stopSelection;
      if (v.agent === "codex" && items.length > 1) agentCommand({ command: "stop_task", items });
      else for (const item of items) agentCommand({ command: "stop_task", item });
    }
    agentRender(true);
  } else if (act === "unqueue") {
    agentCommand({ command: "unqueue", item: data.item });
  } else if (act === "restart" && agentOutdated(v)) {
    switchView(v.session, "agent", true);
  } else if (act === "output") {
    v.outputs.delete(Number(data.seq));
    agentRender(true);
  } else if (act === "picture") {
    openPicture(data.path);
  } else if (act === "reveal") {
    revealPath(data.path);
  } else if (act === "send") {
    // Antigravity takes no message while it works or starts a turn.
    if (v.agent === "antigravity" && (agentMayRun(v) || v.sent)) return;
    const box = el("agv-in");
    if (box.holdFor(el("agv-send"), () => agentAct("send"))) return;
    agentSubmit(box.value);
    box.value = "";
    v.recall = null;
    agentKeepDraft();
    agentRenderSkills();
    agentFitComposer();
  } else if (act === "attach") {
    pickFiles(el("agv-in"));
  } else if (act === "skill") {
    el("agv-in").value = `${v.spec.sigil}${data.skill} `;
    agentKeepDraft();
    agentRenderSkills();
    agentFitComposer();
    el("agv-in").focus();
  } else if (act === "model") {
    agentSwitchModel(data.value);
  } else if (act === "effort") {
    agentSwitch("effort", data.value, { command: "set_effort", effort: data.value || null });
  } else if (act === "mode") {
    agentSwitch("mode", data.value, { command: "set_mode", mode: v.spec.modeOf(data.value) });
  }
}

function agentClick(ev) {
  // A link in a row opens that link and leaves the row alone.
  if (ev.target.closest("a[href]")) return;
  const b = ev.target.closest("[data-agact]");
  // A drag across text outside a button, such as a path or an open turn's prompt, is a
  // selection to copy, not a click.
  if (b && b.tagName !== "BUTTON" && String(window.getSelection() || "")) return;
  // A busy session refuses the first press on Restart, and a double click must not confirm that.
  if (b && b.dataset.agact === "restart" && ev.detail > 1) return;
  if (b) agentAct(b.dataset.agact, b.dataset);
}

// ---------------------------------------------------------------------------
// The skill list and the keys
// ---------------------------------------------------------------------------
/* The skills in `skills` named by what `typed` holds after `sigil`, then the commands,
   or null when `typed` is not a skill name yet. */
function skillMatches(skills, sigil, typed) {
  if (typed[0] !== sigil || !/^.[\w:-]*$/.test(typed)) return null;
  const found = skills.filter(s => String(s.name).startsWith(typed.slice(1)));
  return found.filter(s => s.kind !== "command").concat(found.filter(s => s.kind === "command"));
}

/* Fills the skill list `box` with `list`, marking the row at `on`. `pick` returns the
   data attributes of a row's button. */
function renderSkillList(box, list, sigil, on, pick) {
  const group = s => (s.kind === "command" ? "Commands" : "Skills");
  box.innerHTML = list.map((s, i) => {
    const head = !i || group(list[i - 1]) !== group(s) ? `<div class="skh">${group(s)}</div>` : "";
    return head
      + `<button ${pick(s)} data-on="${i === on ? 1 : 0}">`
      + `<span class="n">${esc(sigil + s.name)}</span><span class="d" title="${esc(s.description || "")}">${esc(s.description || "")}</span></button>`;
  }).join("");
  const row = box.querySelector('[data-on="1"]');
  if (row && row.scrollIntoView) row.scrollIntoView({ block: "nearest" });
}

/* The skills matching what the composer holds, then the commands, or null when it
   is not a skill yet. */
function agentSkillMatches() {
  const v = AGENT_VIEW;
  if (!v) return null;
  // A session that never ran listed none of its own yet.
  const skills = v.m.skills.length ? v.m.skills : composeSkills(v.agent);
  return skillMatches(skills, v.spec.sigil, el("agv-in").value);
}

function agentRenderSkills() {
  const v = AGENT_VIEW;
  const list = agentSkillMatches();
  const box = el("agv-skills");
  box.hidden = !list || !list.length;
  if (box.hidden) return;
  v.skill = Math.min(v.skill, list.length - 1);
  renderSkillList(box, list, v.spec.sigil, v.skill, s => `data-agact="skill" data-skill="${esc(s.name)}"`);
}

/* The messages typed into this session, oldest first, with the ones still queued last.
   Carry on's message and one another session or a background task sent in are left out,
   and a repeat follows only a different one. */
function agentSentTexts(v) {
  const typed = v.events.filter(ev => ev.type === "message" && ev.role === "user" && !flowIsResume(ev.text))
    .map(agentSentBy).filter(m => !m.from).map(m => m.text);
  const queued = v.m.queued.map(q => q.text).concat(v.queued).filter(t => !flowIsResume(t));
  return typed.concat(queued).filter((t, i, all) => t !== all[i - 1]);
}

/* Steps the composer to the previous (`-1`) or next (`1`) message sent in this session,
   as Claude's terminal does on Up and Down. It moves only from the first row up or the
   last row down, wrapped rows included, so the arrows still move the caret inside a longer
   message. Past the newest message the composer gets back what was typed before. Returns
   whether it moved. */
function agentRecall(step) {
  const v = AGENT_VIEW;
  const box = el("agv-in");
  const caret = box.selectionStart;
  if (caret !== box.selectionEnd) return false;
  const edge = step < 0 ? box.value.slice(0, caret) : box.value.slice(caret);
  if (edge.includes("\n")) return false;
  const ends = step < 0 ? [0, caret] : [caret, box.value.length];
  if (ends[0] !== ends[1]) {
    const [from, to] = textRowTops(box, ends);
    if (from !== to) return false;
  }
  const sent = agentSentTexts(v);
  const at = (v.recall ? v.recall.at : sent.length) + step;
  if (at < 0 || at > sent.length || (at === sent.length && !v.recall)) return false;
  const recall = v.recall || { draft: box.value };
  box.value = at === sent.length ? recall.draft : sent[at];
  v.recall = at === sent.length ? null : Object.assign(recall, { at });
  v.caretAuto = false;
  agentFitComposer();
  box.setSelectionRange(box.value.length, box.value.length);
  return true;
}

/* Takes the own answer in `field` as given: sends a lone question, else opens the next tab. */
function agentOwnDone(field) {
  const r = AGENT_VIEW && AGENT_VIEW.m.reqs[field.dataset.agown];
  if (!r || r.decision !== undefined || awaitsFiles(field, () => agentOwnDone(field))) return;
  if (r.questions.length === 1) { agentAnswerSend(r); return; }
  agentAsk(r).tab = Number(field.dataset.q) + 1;
  field.blur();
  agentRender(true);
}

/* Keys inside the view's own fields: the composer and a question's own answer. */
function agentFieldKey(ev) {
  const v = AGENT_VIEW;
  // Safari gives the Enter that ends an IME composition only by its key code, 229.
  if (!v || ev.keyCode === 229 || upnextKey(ev, v)) return;
  const own = ev.target.dataset && ev.target.dataset.agown;
  if (own != null && ev.key === "Enter" && !ev.shiftKey && !ev.isComposing) {
    ev.preventDefault();
    agentOwnDone(ev.target);
    return;
  }
  // A path link or an open turn's line is no `<button>`, so the browser does not click it on Enter.
  if (ev.target.dataset && ev.target.dataset.agact && ev.target.tagName !== "BUTTON" && ev.key === "Enter") {
    agentAct(ev.target.dataset.agact, ev.target.dataset);
    return;
  }
  if (ev.target.id !== "agv-in") return;
  // Later takes the whole prompt even when Enter alone would complete a skill name.
  if (upnextSubject() && shortcutIs("queue", ev)) {
    ev.preventDefault();
    if (!el("agv-in").held) agentAct("later");
    return;
  }
  const list = agentSkillMatches();
  if (list && list.length && !el("agv-skills").hidden) {
    const step = { ArrowDown: 1, ArrowUp: list.length - 1 }[ev.key];
    if (step) { v.skill = (v.skill + step) % list.length; agentRenderSkills(); ev.preventDefault(); return; }
    if (ev.key === "Enter" || ev.key === "Tab") {
      ev.preventDefault();
      agentAct("skill", { skill: list[v.skill].name });
      return;
    }
    if (ev.key === "Escape") { el("agv-skills").hidden = true; ev.stopPropagation(); return; }
  }
  const plain = !ev.shiftKey && !ev.altKey && !ev.ctrlKey && !ev.metaKey && !ev.isComposing;
  const step = { ArrowUp: -1, ArrowDown: 1 }[ev.key];
  if (step && plain && agentRecall(step)) { ev.preventDefault(); return; }
  if (ev.key === "Enter" && !ev.shiftKey && !ev.isComposing) {
    ev.preventDefault();
    // Pressed again while files are on their way, the button calls the wait off. Enter does not.
    if (!el("agv-in").held) agentAct("send");
  }
}

/* Leaves a text field of the agent view on Escape. Returns whether it did. The composer
   keeps its caret while a turn may run, since Escape stops the turn then. */
function agentLeaveField(target) {
  if (!AGENT_VIEW || !isTyping(target)) return false;
  if (!target.closest || !target.closest(".agview")) return false;
  if (target.id === "agv-in" && agentMayRun(AGENT_VIEW)) return false;
  target.blur();
  return true;
}

// How long the reader must pause before a key answers a request that took the composer from them.
const AGENT_KEYS_HELD_MS = 1000;

/* Drops the keys of a reader still typing as a request hides the composer, so none of them
   answers it. Each one starts the pause again. Escape still stops the turn. */
function agentHoldKey(ev) {
  const v = AGENT_VIEW;
  if (!agentViewLive() || Date.now() >= v.keysHeld || !agentAsking(v.m)) return;
  if (ev.key === "Escape" || ev.metaKey || ev.ctrlKey || ev.altKey || isTyping(ev.target)) return;
  v.keysHeld = Date.now() + AGENT_KEYS_HELD_MS;
  ev.preventDefault();
  ev.stopPropagation();
}

/* The view's single keys, outside any text field. Answers go to the request whose tab
   is open when they fit it, else to the first request they fit. Ctrl+B is taken anywhere in the
   view, as Claude's terminal takes it, but only while something can go to the background.
   Returns whether `ev` was used. */
function agentKey(ev) {
  if (ev.ctrlKey && !ev.metaKey && !ev.altKey && !ev.shiftKey && String(ev.key).toLowerCase() === "b") {
    if (!agentViewLive() || !agentCanBackground(AGENT_VIEW)) return false;
    ev.preventDefault();
    agentAct("background");
    return true;
  }
  if (!agentViewLive() || ev.metaKey || ev.ctrlKey || ev.altKey) return false;
  const v = AGENT_VIEW;
  // A focused select would also take the key as type-ahead and change the model or mode.
  const tag = String((ev.target && ev.target.tagName) || "").toLowerCase();
  if (isTyping(ev.target) || tag === "select") return false;
  if (ev.key === v.spec.sigil && !el("agv-cp").hidden) { el("agv-in").focus(); return true; }
  const rows = agentApprovals(v.m), tabs = agentBatch(v), cur = agentTabReq(v);
  const toTab = step => {
    v.tab = tabs[(tabs.indexOf(cur) + step + tabs.length) % tabs.length].request;
    agentRender(true);
    return true;
  };
  if (ev.key === "Tab" && tabs.length > 1) {
    ev.preventDefault();
    return toTab(ev.shiftKey ? -1 : 1);
  }
  if (agentAskKey(ev, agentPending(v.m).find(r => r.kind === "question"))) return true;
  // The arrows switch requests once no question with several tabs has taken them.
  const step = tabs.length > 1 && { ArrowLeft: -1, ArrowRight: 1 }[ev.key];
  if (step) {
    ev.preventDefault();
    return toTab(step);
  }
  const decision = AGENT_DECISION_KEYS[ev.key];
  if (!decision) return false;
  const mine = cur && cur.decision === undefined ? cur : rows[0];
  const fits = r => (r.choices || []).includes(decision);
  const target = mine && fits(mine) ? mine : rows.find(fits);
  if (!target) return false;
  agentAct("approve", { req: target.request, dec: decision });
  return true;
}

/* The keys of the first question waiting: a number picks, o goes to the reader's own
   answer, the arrows move between questions, and Enter sends once nothing is left. */
function agentAskKey(ev, r) {
  const qs = (r && r.questions) || [];
  if (!qs.length) return false;
  const a = agentAsk(r);
  const qi = qs.length > 1 ? a.tab : 0;
  const q = qs[qi];
  const n = /^[1-9]$/.test(ev.key) ? Number(ev.key) : 0;
  if (q && n && n <= (q.options || []).length) { agentAct("pick", { req: r.request, q: qi, opt: n - 1 }); return true; }
  if (q && ev.key === "o" && agentFocusOwn(r)) { ev.preventDefault(); return true; }
  const step = qs.length > 1 && { ArrowLeft: -1, ArrowRight: 1 }[ev.key];
  if (step) {
    ev.preventDefault();
    agentAct("asktab", { req: r.request, tab: a.tab + step });
    return true;
  }
  const last = qs.length > 1 ? a.tab === qs.length : q.multiple;
  // A focused button, link or `data-agact` control already acts on its own Enter.
  const owned = ev.target && ev.target.closest && ev.target.closest("button, a, [data-agact]");
  if (ev.key === "Enter" && last && !owned) {
    agentAct("asksend", { req: r.request });
    return true;
  }
  return false;
}

document.addEventListener("keydown", agentHoldKey, true);
document.addEventListener("keydown", agentKey);

/* Opens the fixture's session of `agent` in the PR view, for screenshots. */
function openAgentFixture(agent) {
  if (!FIXTURE || !el("pv-term")) return;
  mountAgentView(el("pv-term"), makeAgentFixture(agent));
}
