"use strict";
/* The session box of a pull request no agent runs for. It shows the last conversation in
   full, or where a new one starts, and opening it starts nothing by itself. The reader's
   first message starts the session. */

/* Conversations that can be brought back, and the action that does it. `review` and
   `converge` start a fresh conversation from their own button, so they need a way back to
   the old one. */
const REOPENABLE = [
  { kind: "main", action: "open" },
  { kind: "review", action: "reopen-review" },
  { kind: "converge", action: "reopen-converge" },
];

/* How recently a conversation must have been written to be revived just by
   opening its pull request, so browsing does not start a Claude for old work. */
const REVIVE_WITHIN_SECONDS = 12 * 60 * 60;

/* The most recently written conversation, which is the one to carry on, or null. */
function newestSaved(ages) {
  return REOPENABLE.filter(r => ages[r.kind] != null)
    .sort((a, b) => ages[a.kind] - ages[b.kind])[0] || null;
}

/* The conversation to revive on sight, when it is recent enough to be work in progress. */
function reviveOnOpen(ages) {
  const last = newestSaved(ages);
  return last && ages[last.kind] <= REVIVE_WITHIN_SECONDS ? last : null;
}

const savedReview = text => `<pre class="savedreview">${esc(text)}</pre>`;

/* Fills the session box of the open pull request, which has no live session. */
async function showNoSession() {
  const pr = PRVIEW;
  closeTerminal();
  const host = el("pv-term");
  if (!host) return;
  let saved = null;
  try {
    const res = await fetch(`${API}review?pr=${encodeURIComponent(pr)}`);
    if (res.ok) saved = await res.json();
  } catch (err) { /* a new session can still be started */ }
  const unread = !saved;
  saved = saved || {};
  // The reader may have moved on, or a terminal mounted during the fetch.
  if (PRVIEW !== pr || shownSession() || !host.isConnected) return;
  const ages = saved.resumable && typeof saved.resumable === "object" ? saved.resumable : {};
  const review = saved.text && (saved.review || {}).verdict ? saved.text : "";

  // Recent work is revived on sight, without a button. Once per pull request, so
  // the poll re-running this cannot stack a second launch.
  // A paused board refuses the launch, so a later open revives it.
  const paused = STATE && STATE.pause && STATE.pause.phase !== "running";
  // Browsing a merged card must not recreate the worktree its merge removed.
  const merged = prByNumber(pr)?.state === "MERGED";
  const revive = paused || merged ? null : reviveOnOpen(ages);
  if (revive && PRVIEW_REVIVED !== pr) {
    PRVIEW_REVIVED = pr;
    host.innerHTML = `<div class="savednote">Bringing this pull request's session back…</div>${review ? savedReview(review) : ""}`;
    // Only the reader starts a new conversation.
    if (!await prAction(revive.action, "", false, { resume: true }) && PRVIEW === pr && !shownSession()) showNoSession();
    return;
  }

  // What the box starts: the `action`, the conversation's `age` when it has one, the `modes`
  // a new session starts in by agent, and what the reader picked.
  const rest = { pr, review, modes: saved.modes || {}, action: "open", picks: {}, age: null, starting: false };
  const last = newestSaved(ages);
  if (last && await showSaved(host, Object.assign({}, rest, { action: last.action, age: ages[last.kind] }), last.kind)) return;
  // A conversation may exist that could not be read. The start then says `new`, so the board
  // does not resume it unseen.
  if (PRVIEW === pr && !shownSession() && host.isConnected) {
    showStart(host, last || unread ? Object.assign(restAnew(rest), { review, unread: true }) : rest);
  }
}

/* Shows the saved conversation of session `kind` in the view Settings chose, or in the agent
   view when the board answers with events. Returns false when the board has none to show. */
async function showSaved(host, rest, kind) {
  const inAgent = agentViewOn();
  const query = { pr: rest.pr, kind };
  let term = null;
  if (!inAgent) {
    if (typeof Terminal === "undefined") return false;
    host.innerHTML = `<div class="restbox"><div class="restterm" id="rest-term"></div><div class="restbar" id="rest-bar"></div></div>`;
    openTerm(el("rest-term"), true);
    term = TERM;
    // The board wraps the text to the width, which is known once the font is measured.
    await new Promise(whenFontsReady);
    if (TERM !== term) return true;
    fitTerminal();
    query.cols = TERM.cols;
  }
  let found = null;
  try {
    const res = await fetch(`${API}saved?${new URLSearchParams(query)}`);
    if (res.ok) found = await res.json();
  } catch (err) { /* told by the view that starts a new one */ }
  if (PRVIEW !== rest.pr || !host.isConnected || (inAgent ? shownSession() : TERM !== term)) return true;
  if (!found) { closeTerminal(); return false; }
  rest.agent = found.agent;
  if (!found.events) {
    // The cursor is hidden, since nothing can be typed here.
    TERM.write(`${found.text}\x1b[?25l`);
    TERM_OBSERVER = window.ResizeObserver ? new ResizeObserver(() => fitTerminal()) : null;
    if (TERM_OBSERVER) TERM_OBSERVER.observe(el("rest-term"));
    restBar(host, rest);
    return true;
  }
  mountAgentView(host, { session: found.session, agent: found.agent, model: found.model || "", effort: found.effort, mode: found.mode,
    models: agentModels(found.agent, found.model), events: found.events, rest });
  agentShowLatest();
  return true;
}

/* The line under a saved terminal conversation, with the button that carries it on. */
function restBar(host, rest) {
  const name = AGENT_SPECS[rest.agent].name;
  const bar = el("rest-bar");
  bar.innerHTML = `<span class="chip">not running</span><span>Last written ${esc(fmtShort(rest.age))} ago.</span>
    <span class="sp"></span><button class="linkbtn" id="rest-new">New conversation</button>
    <button class="rbtn go" id="rest-go" title="Brings ${esc(name)} back on this conversation">${providerLogo(rest.agent, name)}Continue <span class="mono">↵</span></button>`;
  const go = el("rest-go");
  const start = async () => {
    if (go.disabled) return;
    go.disabled = true;
    if (!await prAction(rest.action, "", true, restPicks(rest))) go.disabled = false;
  };
  go.addEventListener("click", start);
  el("rest-new").addEventListener("click", () => showStart(host, restAnew(rest)));
  TERM.attachCustomKeyEventHandler(ev => {
    if (ev.type === "keydown" && ev.key === "Enter") start();
    return ev.key !== "Enter";
  });
  if (caretFreeFor(host)) go.focus({ preventScroll: true });
}

/* `rest` for a new conversation beside the one it shows. */
const restAnew = rest => Object.assign({}, rest, { action: "open", age: null, picks: {}, review: "", anew: true });

/* Why the start of an `unread` rest offers to try again. */
const SAVED_UNREAD = "Saved conversations could not be read";

/* What a start sends along: the first message and what the reader picked. */
// `resume` keeps a message written under a shown conversation out of a new one.
const restPicks = (rest, text) => Object.assign({}, rest.picks, text ? { text } : {}, rest.anew ? { new: true } : {},
  rest.age != null ? { resume: true } : {});

/* Where a pull request's new session runs, as HTML. */
function restWhere(rest) {
  const p = prByNumber(rest.pr) || {};
  return p.worktree && p.branch ? `in <code>${esc(p.branch)}</code>'s worktree` : "in the main checkout";
}

const restModels = rest => modelOptions(rest.picks.model, boardDefaultLabel(personalValues().job_main || boardSetting("model")));

/* The model a new session would start on, or "" for Claude's own default. */
const restModel = rest => rest.picks.model
  || defaultModel({ model: personalValues().job_main || boardSetting("model"), config_model: boardSetting("config_model") });

/* Fills the effort list `id` for a new session. */
const restEffort = (id, rest) => drawStartEffort(id, restModel(rest), rest.picks.effort, boardSetting("effort"));

/* Takes a picked model, and drops a picked effort level it lacks. Returns whether another agent
   runs it, whose modes differ. */
function restPickModel(rest, id) {
  const before = rest.agent;
  if (id) rest.picks.model = id; else delete rest.picks.model;
  rest.agent = modelAgent(restModel(rest));
  const level = rest.picks.effort;
  if (level && modelLacksEffort(restModel(rest), level)) {
    delete rest.picks.effort;
    toast(noEffortText(modelName(restModel(rest)), level));
  }
  if (rest.agent === before) return false;
  delete rest.picks.mode;
  return true;
}

/* The board default can change under a mounted starter. Leave live and saved
   conversations with their own agent, and keep the composer and its draft in place. */
function refreshStarterAgents() {
  el("start-model")?.refreshAgent?.();
  const v = AGENT_VIEW;
  const rest = v?.rest;
  if (!rest || !el("agv-model") || rest.age != null || rest.starting || rest.picks.model) return;
  if (restPickModel(rest, "")) restChangeAgent(v); else agentRenderEffort(v);
}

const firstMessageHint = spec => `Your first message to ${spec.name}. ${spec.sigil} for a skill.`;

function restChangeAgent(v) {
  v.agent = v.rest.agent;
  const spec = AGENT_SPECS[v.agent];
  v.spec = spec;
  v.mode = spec.modeValue(v.rest.modes[v.agent]);
  v.inForce.mode = v.mode;
  const logo = el("agv-model").previousElementSibling;
  if (logo) logo.outerHTML = providerLogo(v.agent, spec.name);
  el("agv-mode-chip").title = spec.modeTitle;
  el("agv-mode").innerHTML = agentModeOptions(spec);
  el("agv-mode").value = v.mode;
  el("agv-in").placeholder = firstMessageHint(spec);
  agentRenderSkills();
  agentRender();
}

/* Shows where a session that never ran starts: the agent view with nothing in it yet, or
   the start card where Settings chose the terminal. */
function showStart(host, rest) {
  closeTerminal();
  rest.agent = modelAgent(restModel(rest));
  if (!agentViewOn()) { startCard(host, rest); return; }
  const spec = AGENT_SPECS[rest.agent];
  mountAgentView(host, { session: `${sessionNames().pr_prefix}${rest.pr}`, agent: rest.agent, model: "",
    mode: rest.picks.mode || rest.modes[rest.agent], models: [], rest });
  el("agv-model").innerHTML = restModels(rest);
  el("agv-in").placeholder = firstMessageHint(spec);
}

// ---------------------------------------------------------------------------
// In the agent view
// ---------------------------------------------------------------------------
/* Draws over the agent view what a session that is not running changes in it. */
function restDraw(v) {
  const { rest } = v, name = esc(v.spec.name), old = rest.age != null;
  const back = rest.anew ? `${rest.unread ? `<span>${SAVED_UNREAD}.</span>` : ""}
      <button class="linkbtn" data-agact="rest-back">${rest.unread ? "Try again" : "Back to the last conversation"}</button>` : "";
  el("agv-note").innerHTML = rest.starting
    ? `<span class="chip accent">starting</span><span>${old ? `Bringing ${name} back` : `Starting ${name}`}…</span>`
    : old
    ? `<span class="chip">not running</span><span>Last written ${esc(fmtShort(rest.age))} ago. Your message brings it back and continues this conversation.</span>
      <button class="linkbtn" data-agact="rest-new">New conversation</button>`
    : `<span class="chip">not started</span><span>Sending starts ${name} ${restWhere(rest)}.</span>${back}`;
  el("agv-send").disabled = rest.starting;
  if (old) el("agv-in").placeholder = `Continue the conversation. Sending brings ${v.spec.name} back.`;
  if (v.m.turns.length || rest.starting) return;
  el("agv-col").innerHTML = rest.review
    ? `<div class="savednote">The finished review's output, kept after its session ended. Your first message starts a new session.</div>${savedReview(rest.review)}`
    : `<div class="restempty"><div>${providerLogo(rest.agent, v.spec.name)}<h3>Nothing is running on #${esc(rest.pr)}</h3>
      <p>Your first message starts ${name} ${restWhere(rest)}. Pick its model and effort below first if you like.</p></div></div>`;
}

/* The agent view's controls that act differently while nothing runs. Returns whether `act`
   was one of them. */
function restAct(act, data, v) {
  const { rest } = v;
  // Kept in the composer, since the first message is still on its way.
  if (act === "send") return rest.starting;
  if (act === "rest-new") showStart(v.host, restAnew(rest));
  else if (act === "rest-back") showNoSession();
  else if (act === "model" && rest.age != null) {
    v.model = data.value;
    if (data.value) rest.picks.model = data.value; else delete rest.picks.model;
    if (agentLacksEffort(v)) {
      toast(noEffortText(modelName(data.value), v.effort));
      v.effort = rest.picks.effort = "";
    }
    agentRenderEffort(v);
  } else if (act === "model") {
    if (restPickModel(rest, data.value)) restChangeAgent(v); else agentRenderEffort(v);
  } else if (act === "effort") {
    v.effort = rest.picks.effort = data.value;
  } else if (act === "mode") {
    v.mode = data.value;
    rest.picks.mode = v.spec.modeOf(data.value);
  } else return false;
  return true;
}

/* Starts the session of view `v` on `text`. The message waits in Up next meanwhile, where the
   session's own view shows it until its turn starts. */
async function restStart(v, text) {
  const { rest } = v;
  rest.starting = true;
  v.queued = [text];
  v.m = Object.assign(agentFold(v.events), { state: "starting" });
  agentRender();
  let ok;
  PROMPTS_HELD++;
  try { ok = await prAction(rest.action, "", true, restPicks(rest, text)); }
  finally { PROMPTS_HELD--; }
  if (ok) return;
  agentGiveBack(v.session, text);
  if (AGENT_VIEW !== v) return;
  rest.starting = false;
  v.queued = [];
  v.m = agentFold(v.events);
  refreshStarterAgents();
  agentRender();
  agentFitComposer();
}

// ---------------------------------------------------------------------------
// The start card, in the terminal's place
// ---------------------------------------------------------------------------
/* Whether the start card is open with something written in it, which closing it would lose. */
function startCardUsed() {
  const box = el("start-text");
  return !!box && (!!box.value.trim() || !!box.querySelector("[data-chip]") || !el("start-cmd").hidden);
}

/* The card a terminal session starts from, built like the New task dialog. */
function startCard(host, rest) {
  // The command the first message starts with, without its sigil, and the marked row of the list.
  let cmd = "", at = 0;
  host.innerHTML = `<div class="startstage">
    ${rest.review ? `<div class="savednote">The finished review's output, kept after its session ended.</div>${savedReview(rest.review)}` : ""}
    <div class="composecard startcard" id="start-card">
    <div class="composehead">Start a session on #${esc(rest.pr)}<span>Runs ${restWhere(rest)}, in the terminal</span></div>
    <div class="composefield"><span class="composecmd" id="start-cmd" hidden><b class="mono" id="start-cmd-name"></b><button class="composecmd-x"
        id="start-cmd-x" title="Remove the command" aria-label="Remove the command"><svg viewBox="0 0 16 16" fill="none"
        stroke="currentColor" stroke-width="1.6" stroke-linecap="round" aria-hidden="true"><path d="M4.5 4.5l7 7M11.5 4.5l-7 7"/></svg></button></span>
      <prompt-field id="start-text"></prompt-field><div class="sk" id="start-skills" hidden></div></div>
    <div class="composeprops">
      <label class="composechip" title="Which model the session runs on"><span id="start-logo"></span><select id="start-model" aria-label="Model">${restModels(rest)}</select></label>
      <label class="composechip" id="start-effort-chip" title="Effort: how long the model thinks before it answers" hidden>${GAUGE_SVG}<select id="start-effort" aria-label="Effort"></select></label>
      <label class="composechip" title="What the session may do without asking">${SHIELD_SVG}<select id="start-mode" aria-label="Permissions"></select></label>
    </div>
    <div class="composeacts composefoot"><span class="composehint">${rest.unread ? SAVED_UNREAD : "Empty starts it with nothing typed"}</span><span class="sp"></span>
      ${rest.anew ? `<button class="rbtn" id="start-back">${rest.unread ? "Try again" : "Back"}</button>` : ""}
      <button class="rbtn go" id="start-go"><span id="start-word"></span> <span class="mono" data-keycap="start">${esc(shortcutLabel("start"))}</span></button></div>
  </div></div>`;
  const box = el("start-text"), list = el("start-skills"), go = el("start-go");
  const session = `${sessionNames().pr_prefix}${rest.pr}`;
  // The session's draft, such as a message the board refused after the reader left the card.
  let kept = agentDrafts()[session] || "";
  box.value = kept;
  const spec = () => AGENT_SPECS[rest.agent];
  const message = () => `${cmd ? `${spec().sigil}${cmd} ` : ""}${box.value}`;
  // Stores `text` over the draft the card opened with, so the next visit does not bring the old one
  // back. A draft kept since then holds other text and stays.
  const updateKept = text => {
    if (!kept || agentDrafts()[session] !== kept) return;
    agentSaveDraft(session, text);
    kept = agentDrafts()[session] || "";
  };
  const matches = () => (cmd ? null : skillMatches(composeSkills(rest.agent, STATE), spec().sigil, box.value)) || [];
  const drawSkills = () => {
    const found = matches();
    list.hidden = !found.length;
    at = Math.min(at, Math.max(0, found.length - 1));
    if (found.length) renderSkillList(list, found, spec().sigil, at, s => `data-start-cmd="${esc(s.name)}"`);
  };
  const draw = () => {
    // The button's words are about to change, so a prompt waiting for its files waits no more.
    box.release();
    el("start-logo").innerHTML = providerLogo(rest.agent, spec().name);
    el("start-word").textContent = `${rest.starting ? "Starting" : "Start"} ${spec().name}`;
    go.disabled = rest.starting;
    restEffort("start-effort", rest);
    box.placeholder = `First message for ${spec().name} (optional). ${spec().sigil} for a command.`;
    el("start-cmd").hidden = !cmd;
    el("start-cmd-name").textContent = spec().sigil + cmd;
    // The command sits over the first line, so that line starts after it.
    box.style.textIndent = cmd ? `${(el("start-cmd").offsetWidth || 0) + 6}px` : "";
    drawSkills();
  };
  const drawModes = () => {
    el("start-mode").innerHTML = agentModeOptions(spec());
    el("start-mode").value = spec().modeValue(rest.picks.mode || rest.modes[rest.agent]);
  };
  const setCmd = (name, text) => {
    cmd = name;
    // Setting an equal text would drop a file still on its way.
    if (box.value !== text) box.value = text;
    draw();
    updateKept(message());
    box.focus();
  };
  const start = async () => {
    if (rest.starting || box.holdFor(el("start-word"), start)) return;
    rest.starting = true;
    draw();
    const text = message().trim();
    let ok;
    PROMPTS_HELD++;
    try { ok = await prAction(rest.action, "", true, restPicks(rest, text)); }
    finally { PROMPTS_HELD--; }
    if (ok) { updateKept(""); return; }
    // A closed view leaves its markup in the page, so the box alone does not say the reader left.
    if (text && (PRVIEW !== rest.pr || !box.isConnected)) { updateKept(""); agentGiveBack({ session }, text); }
    rest.starting = false;
    if (box.isConnected) { model.refreshAgent(); draw(); }
  };
  box.addEventListener("input", () => {
    at = 0;
    // A command typed out becomes the tag, once the agent is known to have it.
    const typed = cmd ? null : /^[/$]([\w:-]+)\s/.exec(box.value);
    if (typed && typed[0][0] === spec().sigil && composeSkills(rest.agent, STATE).some(s => s.name === typed[1])) {
      cmd = typed[1];
      // Only the command goes, since a file behind it can still be on its way.
      const caret = Math.max(0, box.selectionStart - typed[0].length);
      box.setSelectionRange(0, typed[0].length);
      insertText(box, "");
      // An undo would put the command back beside its tag.
      box.dropHistory();
      box.setSelectionRange(caret, caret);
      draw();
    } else drawSkills();
    updateKept(message());
  });
  box.addEventListener("keydown", ev => {
    if (shortcutIs("start", ev)) { ev.preventDefault(); ev.stopPropagation(); if (!box.held) start(); return; }
    const found = list.hidden || ev.isComposing ? [] : matches();
    const step = found.length && { ArrowDown: 1, ArrowUp: found.length - 1 }[ev.key];
    if (step) { ev.preventDefault(); at = (at + step) % found.length; drawSkills(); }
    else if (found.length && (ev.key === "Enter" || ev.key === "Tab")) { ev.preventDefault(); setCmd(found[at].name, ""); }
    // Shuts the list, not the pull request.
    else if (found.length && ev.key === "Escape") { ev.stopPropagation(); list.hidden = true; }
    else if (ev.key === "Backspace" && cmd && box.atStart()) { ev.preventDefault(); setCmd("", box.value); }
  });
  list.addEventListener("click", ev => {
    const row = ev.target.closest("[data-start-cmd]");
    if (row) setCmd(row.dataset.startCmd, "");
  });
  el("start-cmd-x").addEventListener("click", () => setCmd("", box.value));
  const model = el("start-model");
  const pickModel = id => {
    if (!restPickModel(rest, id)) { restEffort("start-effort", rest); return; }
    drawModes();
    draw();
  };
  model.addEventListener("change", ev => pickModel(ev.target.value));
  model.refreshAgent = () => { if (!rest.starting && !rest.picks.model) pickModel(""); };
  el("start-effort").addEventListener("change", ev => { rest.picks.effort = ev.target.value; });
  el("start-mode").addEventListener("change", ev => { rest.picks.mode = spec().modeOf(ev.target.value); });
  if (rest.anew) el("start-back").addEventListener("click", showNoSession);
  go.addEventListener("click", start);
  drawModes();
  draw();
  if (caretFreeFor(host)) box.focus({ preventScroll: true });
}
