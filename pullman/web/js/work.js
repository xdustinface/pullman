"use strict";

// ---------------------------------------------------------------------------
// The Work tab: every work prompt in columns, with what its session has done
// ---------------------------------------------------------------------------
// Whether the Work tab shows in the merge queue's place.
let WORK_ON = false;
/* Per started card: its stage, its branch, every pull request its sessions opened and the
   facts of its conversation, from `/api/workflow`. */
let WORK_CARDS = {};
// The cards whose finished pull requests are listed rather than counted.
const WORK_UNFOLDED = new Set();

/* Each stage's name and its step on the bar, 0 for one that has no bar. */
const WORK_STAGES = {
  plan: ["Planning", 1],
  build: ["Building", 2],
  review: ["In review", 3],
  merged: ["Merged", 4],
  talk: ["Questions and research", 0],
  saved: ["Not started", 0],
};

/* The card's key in `WORK_STAGES`. A board server older than the page sends no stages. */
function workStage(t) {
  const stage = (WORK_CARDS[t.id] || {}).stage;
  return WORK_STAGES[stage] ? stage : t.session ? "talk" : "saved";
}

function stageBar(t) {
  const stage = workStage(t);
  const [word, at] = WORK_STAGES[stage];
  if (!at) return "";
  const steps = [1, 2, 3, 4].map(i =>
    `<i class="${i < at || stage === "merged" ? "on" : i === at ? "at" : ""}"></i>`).join("");
  const waits = stage === "plan" && (WORK_WAITS[t.id] || {}).plan;
  return `<div class="stg s-${stage}${waits ? " waits" : ""}" title="Plan, build, review, merge">`
    + `<span class="sb" aria-hidden="true">${steps}</span><span>${waits ? "Planning, waits for you" : word}</span></div>`;
}

const isOpenPR = p => p.state === "open" || p.state === "draft";

/* What an open pull request is up to, in a word or two, with its tone. */
function workPRWord(p) {
  if (p.state === "draft") return ["draft", "t-mut"];
  const pr = prByNumber(p.number) || {};
  if (pr.mergeable === "CONFLICTING") return ["conflicts", "t-bad"];
  if (pr.checks === "failed") return ["checks fail", "t-bad"];
  if (pr.checks === "running") return ["checks run", "t-warn"];
  if (pr.review === "CHANGES_REQUESTED") return ["changes asked", "t-warn"];
  if (pr.review === "APPROVED") return ["approved", "t-ok"];
  return ["to review", "t-mut"];
}

/* One pull request's line. `openMention` opens one on the board here, and GitHub has the rest. */
function workPRRow(p) {
  const [word, tone] = isOpenPR(p) ? workPRWord(p) : ["", ""];
  const url = (prByNumber(p.number) || {}).url || `https://github.com/${refBoardRepo()}/pull/${p.number}`;
  return `<a class="wpr" href="${esc(url)}" target="_blank" rel="noopener" data-mention="${p.number}" title="#${p.number} ${esc(p.title)}">`
    + `${refIcon(p.state)}<span class="mono">#${p.number}</span>`
    + `<span class="pt">${esc(p.title.replace(/^\w+(\([^)]*\))?!?: /, ""))}</span>`
    + (word ? `<span class="pw ${tone}">${word}</span>` : "") + "</a>";
}

/* Every pull request of a card: the open ones a line each, the finished ones counted until
   the count is clicked. A single finished one needs no count. */
function workPRList(t) {
  const prs = (WORK_CARDS[t.id] || {}).prs || [];
  if (!prs.length) return "";
  const done = prs.filter(p => !isOpenPR(p));
  const lines = prs.filter(isOpenPR).map(workPRRow);
  if (done.length === 1) lines.push(workPRRow(done[0]));
  else if (done.length) {
    const unfolded = WORK_UNFOLDED.has(t.id);
    const counts = ["merged", "closed"].map(state => [state, done.filter(p => p.state === state).length])
      .filter(([, n]) => n).map(([state, n]) => `<span>${refIcon(state)}${n} ${state}</span>`).join("");
    lines.push(`<button class="wsum" data-todo="workprs" data-id="${esc(t.id)}" aria-expanded="${unfolded}">`
      + `${counts}<span class="car">${unfolded ? "▴" : "▾"}</span></button>`);
    if (unfolded) lines.push(`<div class="wall">${done.map(workPRRow).join("")}</div>`);
  }
  return `<div class="wprs">${lines.join("")}</div>`;
}

/* --- what a card shows --------------------------------------------------- */

const WORK_BYS = { stage: "Stage", time: "Last opened" };
/* What "Cards show" offers: its words, and whether it is on until the reader says otherwise. */
const WORK_PARTS = {
  stage: ["Stage", true],
  prs: ["Pull requests", true],
  said: ["What the agent said last", true],
  branch: ["Its branch, while no pull request is open", true],
  gone: ["Conversation not found", true],
  context: ["Conversation size", false],
  turns: ["Your messages", false],
  subagents: ["Subagents used", false],
  files: ["Files it edited itself", false],
};
const workView = () => boardSetting("work_view") || { by: "stage", show: {} };
const workBy = () => (WORK_BYS[workView().by] ? workView().by : "stage");
const workShows = part => workView().show[part] ?? WORK_PARTS[part][1];
// Whether only the cards with an open pull request are shown.
let WORK_OPEN_ONLY = false;

const keepWorkView = change => setBoardSetting("work_view", { ...workView(), ...change }, renderWork, { quiet: true });

const workFacts = t => (WORK_CARDS[t.id] || {}).facts || {};
const workOpenPRs = t => ((WORK_CARDS[t.id] || {}).prs || []).filter(isOpenPR);
/* When a card was last opened or its conversation last written to, whichever is later. */
const workUsed = t => Math.max(workFacts(t).at || 0, t.started_at || 0) || t.created_at || 0;
const workCount = (n, word) => (n ? `<span>${n} ${word}${n === 1 ? "" : "s"}</span>` : "");

/* What the card's session asks, is doing or said last. */
function workSays(t) {
  const said = workFacts(t).said, ask = workAsk(t);
  if (ask) return `<b class="t-warn">${esc(NEED_KINDS[ask.kind].lead)}</b> ${said ? mdInline(said) : esc(ask.ask)}`;
  if (t.running && !WORK_ATTENTION[t.id]) return `<b class="t-ok">${said ? "Now:" : "Running"}</b> ${said ? mdInline(said) : ""}`;
  return said && workShows("said") ? mdInline(said) : "";
}

function workFactLine(t) {
  const facts = workFacts(t), branch = (WORK_CARDS[t.id] || {}).branch;
  return [
    t.session_unknown && `<span title="The board has not been able to read the session list yet, so it cannot say whether this one is running.">checking…</span>`,
    workShows("branch") && branch && !workOpenPRs(t).length && `<span class="mono br" title="The branch it worked on last">⎇ ${esc(branch)}</span>`,
    // Only when the card overrides the board's model.
    t.model && `<span title="This card was written for ${esc(modelName(t.model))}, overriding the board's default.">${esc(modelName(t.model))}</span>`,
    workShows("context") && facts.context && `<span title="How much the conversation holds. Every new message reads it again.">${Math.round(facts.context / 1000)}k tokens</span>`,
    workShows("turns") && workCount(facts.turns, "message"),
    workShows("subagents") && workCount(facts.subagents, "subagent"),
    workShows("files") && workCount(facts.files, "file"),
    workShows("gone") && facts.gone && !t.running && `<span title="Its saved conversation was not found on this machine, so it cannot be resumed.">conversation not found</span>`,
  ].filter(Boolean).join("");
}

function workCard(t) {
  const id = esc(t.id), says = workSays(t), failed = workWaitNote(WORK_WAITS[t.id]), facts = workFactLine(t);
  const open = t.session ? "opensession" : "edit";
  return `<div class="wc ${workAsk(t) ? "ask" : t.running ? "run" : ""}" data-todo="${open}" data-id="${id}">
    <div class="wt">${t.pinned ? `<span class="pp" title="Pinned">${PIN_GLYPH}</span>` : ""}
      <button class="wname" data-todo="${open}" data-id="${id}">${esc(cardName(t))}</button>
      <span class="age">${ageSpan(workUsed(t), "", true)}</span>
      <button class="wmore" data-work-menu="card" data-id="${id}" aria-label="Pin, name, edit or remove this card" title="Pin, name, edit or remove">⋯</button></div>
    ${workShows("stage") && workBy() !== "stage" ? stageBar(t) : ""}
    ${says ? `<div class="ws">${says}</div>` : ""}${failed ? `<div class="ws">${failed}</div>` : ""}
    ${workShows("prs") ? workPRList(t) : ""}${facts ? `<div class="wf">${facts}</div>` : ""}
    ${!t.session ? `<div><button class="rbtn tiny" data-todo="start" data-id="${id}">Start</button></div>`
      : t.running && !t.session_unknown ? `<div><button class="rbtn tiny" data-todo="park" data-id="${id}"
          title="Close this session and free its memory. The card stays and opening it resumes the conversation.">Park</button></div>` : ""}
  </div>`;
}

/* --- the columns --------------------------------------------------------- */

/* The column a card was last used in. A running session is in use. */
function workWhen(t) {
  if (t.running) return "Now";
  const used = workUsed(t), today = new Date(now() * 1000).setHours(0, 0, 0, 0) / 1000;
  if (used >= today) return "Today";
  const days = (now() - used) / 86400;
  return days < 7 ? "This week" : days < 30 ? "This month" : "Older";
}

/* The columns as `[name, cards]`, without the empty ones. Pinned cards lead a column, then
   those that ask, then running ones, then the last used. */
function workColumns(cards) {
  const [names, of] = workBy() === "time"
    ? [["Now", "Today", "This week", "This month", "Older"], workWhen]
    : [Object.values(WORK_STAGES).map(([name]) => name), t => WORK_STAGES[workStage(t)][0]];
  const rank = t => (t.pinned ? 0 : workAsk(t) ? 1 : t.running ? 2 : 3);
  const sorted = cards.slice().sort((a, b) => rank(a) - rank(b) || workUsed(b) - workUsed(a));
  return names.map(name => [name, sorted.filter(t => of(t) === name)]).filter(([, list]) => list.length);
}

/* Whether the find box's words lead to this card: its name and prompt as the merge queue's
   search ranks them, or the agent's last words and its pull requests. */
function workFinder(query) {
  const words = query.toLowerCase().split(/\s+/).filter(Boolean);
  if (!words.length) return null;
  const scores = todoScores(query) || new Map();
  return t => {
    const prs = ((WORK_CARDS[t.id] || {}).prs || []).map(p => `#${p.number} ${p.title}`);
    const text = [cardName(t), t.prompt, workFacts(t).said, ...prs].join(" ").toLowerCase();
    return scores.has(t.id) || words.every(w => text.includes(w));
  };
}

// Whether Work is on the page: its tab is picked, or there is no merge queue to show instead.
const workShown = () => WORK_ON || !feature("github");

function workEmpty(all) {
  if (all.length) {
    return `<div class="empty">No work card matches that.
      <br><button class="pvlink" data-work-clear>Show ${all.length === 1 ? "the one card" : `all ${all.length} cards`}</button></div>`;
  }
  // An empty state directory is named, since a board pointed at the wrong one looks just like this.
  const st = (STATE && STATE.state) || {};
  const lead = esc((((STATE && STATE.project) || {}).work_prefix || "").trim());
  return st.empty
    ? `<div class="empty">Nothing is saved in this board's state directory yet.
       <br><span class="mono">${esc(st.dir || "unknown")}</span>
       <br>If saved prompts and sessions were expected here, this board is pointed
       <br>somewhere else — set <span class="mono">[state] dir</span> in
       <span class="mono">.pullman.toml</span>, or pass <span class="mono">--state-dir</span>.</div>`
    : `<div class="empty">No work in flight.<br>Press <b>New…</b> to write a prompt${
      lead ? `<br>and start it as a <span class="mono">${lead}</span>` : ""}.</div>`;
}

function renderWork() {
  // A card whose session goes with its removed pull request card is off the board.
  const all = ((STATE && STATE.todos) || []).filter(t => !ENDING_WORK.has(t.id));
  const running = all.filter(t => t.running).length;
  document.querySelectorAll("[data-work-count]").forEach(n => {
    issueWrite(n, all.length ? `${all.length}${running ? ` · <i>${running} running</i>` : ""}` : "");
  });
  if (!workShown()) return;
  issueWrite(el("work-by"), Object.entries(WORK_BYS).map(([by, name]) =>
    `<button data-work-by="${by}" aria-pressed="${workBy() === by}">${name}</button>`).join(""));
  const withOpen = all.filter(t => workOpenPRs(t).length).length;
  if (!withOpen) WORK_OPEN_ONLY = false;
  issueWrite(el("work-open"), withOpen ? `<button class="rbtn tiny${WORK_OPEN_ONLY ? " on" : ""}" data-work-open aria-pressed="${WORK_OPEN_ONLY}">`
    + `${refIcon("open")}${withOpen} with an open PR</button>` : "");
  const found = workFinder(el("wq").value || "");
  const shown = all.filter(t => (!found || found(t)) && (!WORK_OPEN_ONLY || workOpenPRs(t).length));
  const host = el("work");
  const at = host.scrollLeft, tops = new Map([...host.querySelectorAll(".wcol")].map(c => [c.dataset.col, c.lastElementChild.scrollTop]));
  issueWrite(host, workColumns(shown).map(([name, cards]) => {
    const open = cards.reduce((n, t) => n + workOpenPRs(t).length, 0);
    return `<section class="wcol" data-col="${esc(name)}"><h3><span>${esc(name)}</span>${
      open ? `<span class="o" title="${open} open pull request${open === 1 ? "" : "s"}">${refIcon("open")}${open}</span>` : ""
    }<span class="c">${cards.length}</span></h3><div class="list">${cards.map(workCard).join("")}</div></section>`;
  }).join("") || workEmpty(all));
  host.scrollLeft = at;
  host.querySelectorAll(".wcol").forEach(c => { c.lastElementChild.scrollTop = tops.get(c.dataset.col) || 0; });
  tickAges();
}

/* --- menus, clicks and keys ---------------------------------------------- */

// The open menu: "show", or the id of the card whose actions it lists.
let WORK_MENU = null;

function closeWorkMenu() {
  if (!WORK_MENU) return false;
  WORK_MENU = null;
  el("work-menu").hidden = true;
  return true;
}

function workMenuHTML() {
  if (WORK_MENU === "show") {
    return Object.entries(WORK_PARTS).map(([part, [name]]) => `<button role="menuitemcheckbox" aria-checked="${workShows(part)}" data-work-show="${part}">`
      + `<span class="tick">${workShows(part) ? "✓" : ""}</span><span>${name}</span></button>`).join("");
  }
  const t = ((STATE && STATE.todos) || []).find(c => c.id === WORK_MENU);
  if (!t) return "";
  return [["pin", t.pinned ? "Unpin" : "Pin to the top"], ["rename", "Name…"], ["edit", "Edit the prompt…"], ["remove", "Remove"]]
    .map(([act, name]) => `<button role="menuitem" data-todo="${act}" data-id="${esc(t.id)}">${name}</button>`).join("");
}

function openWorkMenu(button) {
  const menu = button.dataset.workMenu === "card" ? button.dataset.id : "show";
  if (WORK_MENU === menu) { closeWorkMenu(); return; }
  WORK_MENU = menu;
  const pop = el("work-menu");
  pop.innerHTML = workMenuHTML();
  pop.hidden = false;
  placeMenu(pop, button);
}

/* Handles a click on the Work tab's bar or menus. Whether it was one. A card's own actions
   are `todoAction`'s. */
function workClick(ev) {
  const hit = name => ev.target.closest(`[data-work-${name}]`);
  const menu = hit("menu"), show = hit("show"), by = hit("by");
  if (menu) { openWorkMenu(menu); return true; }
  if (show) {
    keepWorkView({ show: { ...workView().show, [show.dataset.workShow]: !workShows(show.dataset.workShow) } });
    el("work-menu").innerHTML = workMenuHTML();
    return true;
  }
  closeWorkMenu();
  if (by) keepWorkView({ by: by.dataset.workBy });
  else if (hit("open")) { WORK_OPEN_ONLY = !WORK_OPEN_ONLY; renderWork(); }
  else if (hit("clear")) { WORK_OPEN_ONLY = false; el("wq").value = ""; renderWork(); }
  else return false;
  return true;
}

/* Handles a key pressed on the Work tab. Whether it was one. */
function workKey(ev) {
  if (ev.key === "Escape" && closeWorkMenu()) return true;
  if (ev.key === "Escape" && ev.target && ev.target.id === "wq") {
    if (ev.target.value) { ev.target.value = ""; renderWork(); }
    else ev.target.blur();
    return true;
  }
  if (ev.key !== "/" || ev.metaKey || ev.ctrlKey || ev.altKey || isTyping(ev.target) || !workShown() || frontView()) return false;
  el("wq").focus();
  return true;
}

function toggleWorkPRs(id) {
  if (!WORK_UNFOLDED.delete(id)) WORK_UNFOLDED.add(id);
  renderWork();
}
