"use strict";

// ---------------------------------------------------------------------------
// Up next: the agent view's stack of everything waiting to reach the agent
// ---------------------------------------------------------------------------
/* Claude's own queue comes first, since it reaches Claude at its next step inside the
   running turn. The session's backlog follows, one prompt per new turn. The backlog is
   read from `BACKLOG_DATA`, which the PR view's drawer code loads and posts to. */

const UPNEXT_GRIP = `<svg viewBox="0 0 8 13" fill="currentColor" aria-hidden="true"><circle cx="2" cy="2" r="1.2"/><circle cx="6" cy="2" r="1.2"/><circle cx="2" cy="6.5" r="1.2"/><circle cx="6" cy="6.5" r="1.2"/><circle cx="2" cy="11" r="1.2"/><circle cx="6" cy="11" r="1.2"/></svg>`;
// How long the board waits after a turn before it sends the top prompt, as `AUTOSEND_DELAY`.
const UPNEXT_WAIT_MS = 5000;
// How long after its due time a countdown waits for the sent prompt's turn before reading again.
const UPNEXT_LATE_MS = 3000;
let UPNEXT_TICK = null;
let UPNEXT_LOADING = false;
// Whether a read was asked for while one ran, so it runs once that one finishes.
let UPNEXT_AGAIN = false;
// The row being dragged, by id.
let UPNEXT_DRAG = null;

/* Whether the mounted agent view is the session the open PR view's backlog sends into, as
   `backlog_session` names it, so the stack stands in for the drawer. A PR view's converge or
   review session keeps the drawer, since its text would otherwise go to the main session. */
function upnextShown() {
  if (!AGENT_VIEW || AGENT_VIEW.pr !== PRVIEW || !PRVIEW) return false;
  const view = String(PRVIEW);
  return AGENT_VIEW.session === (view.startsWith("work:") ? view.slice(5) : prSessionName(PRVIEW, "main"));
}

/* The backlog the agent view queues into, or null when the view is not that backlog's session. */
function upnextSubject() {
  return upnextShown() ? backlogSubject() : null;
}

/* The backlog this view shows, or null while it is not loaded or belongs to another session. */
function upnextData() {
  const subject = upnextSubject();
  return subject && BACKLOG_SUBJECT === subject && BACKLOG_DATA ? BACKLOG_DATA : null;
}

/* Reads the view's backlog and draws the stack. One asked for while a read runs follows it,
   since the running read may predate what the new one is for, such as a countdown's `sends_at`. */
async function upnextLoad() {
  const v = AGENT_VIEW;
  const subject = upnextSubject();
  if (!subject) return;
  if (UPNEXT_LOADING) { UPNEXT_AGAIN = true; return; }
  UPNEXT_LOADING = true;
  try {
    v.upWhy = await loadBacklog(subject);
  } finally {
    UPNEXT_LOADING = false;
  }
  if (UPNEXT_AGAIN) { UPNEXT_AGAIN = false; return upnextLoad(); }
  upnextRefresh();
}

/* Draws the stack again, when the agent view shows. */
function upnextRefresh() {
  if (upnextShown()) upnextDraw(AGENT_VIEW);
}

/* Reads the backlog again once a turn starts or ends, since the board sends a prompt then. */
function upnextHeard(fresh) {
  if (fresh.some(ev => !ev.backfill && (ev.type === "turn.start" || ev.type === "turn.end"))) upnextLoad();
}

/* Seconds left before the top prompt goes by itself, or null while it waits for a press. */
function upnextLeft(data, v) {
  if (!data.sends_at || AGENT_BUSY.has(v.m.state) || v.upEdit) return null;
  return Math.max(0, Math.ceil(data.sends_at - Date.now() / 1000));
}

/* Whether turn `t` began after `item` was sent and has its prompt. */
function upnextFits(t, item) {
  return t.at >= (item.sent_at || 0) - 5 && !!t.prompt && String(t.prompt.text || "").trim() === String(item.prompt || "").trim();
}

/* The turn a sent prompt started: the first one after it was sent whose prompt it is. */
function upnextTurnOf(m, item) {
  return m.turns.find(t => upnextFits(t, item)) || null;
}

/* Whether turn `t` was started by a prompt the backlog sent. */
function upnextFrom(t) {
  const data = upnextData();
  return !!data && !!AGENT_VIEW && data.sent.some(item => upnextFits(t, item) && upnextTurnOf(AGENT_VIEW.m, item) === t);
}

function upnextEditHTML(text) {
  return `<div class="upedit"><div class="composefield"><textarea rows="1" data-upedit aria-label="Edit the prompt">${esc(text)}</textarea></div>`
    + `<div class="upeditbar"><span class="hint">↩ save · ⇧↩ new line · esc cancel</span><span class="sp"></span>`
    + `<button class="rbtn tiny" data-agact="up-cancel">Cancel</button><button class="rbtn tiny go" data-agact="up-save">Save</button></div></div>`;
}

/* One message in Claude's own queue. Only one Claude has listed can be taken back. */
function upnextSteerRow(text, item, v) {
  const acts = item == null ? "" : `<span class="hov">`
    + (upnextSubject() ? `<button class="rbtn tiny" data-agact="up-later" data-item="${esc(item)}"
      title="Take it out of this turn and queue it as a turn of its own">After this turn</button>` : "")
    + `<button class="agtaskx" data-agact="unqueue" data-item="${esc(item)}"
      title="Take this message back before ${esc(v.spec.name)} reads it" aria-label="Remove">×</button></span>`;
  return `<div class="upr st"><span class="grip"></span><span class="n">↳</span>`
    + `<div class="tx">${chipPaths(esc(text))}</div><span class="end">${acts}</span></div>`;
}

/* One queued prompt of the backlog at place `at`. The top one counts down after a turn. */
function upnextRow(item, at, data, v) {
  const items = data.items;
  const top = at === 0, last = at === items.length - 1;
  const idle = !AGENT_BUSY.has(v.m.state);
  const id = esc(item.id);
  if (v.upEdit === item.id) {
    return `<div class="upr q" data-up="${id}"><span class="grip"></span><span class="n">${at + 1}</span>${upnextEditHTML(item.prompt)}</div>`;
  }
  const left = top ? upnextLeft(data, v) : null;
  const now = `<button class="rbtn tiny" data-agact="up-now" data-id="${id}" title="Starts a turn with it at once">Send now</button>`;
  let end = `<span class="hov">`
    + `<button class="agtaskx ar" data-agact="up-move" data-id="${id}" data-delta="-1" title="Move it up" aria-label="Move it up"${top ? " disabled" : ""}>↑</button>`
    + `<button class="agtaskx ar" data-agact="up-move" data-id="${id}" data-delta="1" title="Move it down" aria-label="Move it down"${last ? " disabled" : ""}>↓</button>`
    + (idle && !top ? now : "")
    + `<button class="agtaskx" data-agact="up-remove" data-id="${id}" title="Remove" aria-label="Remove">×</button></span>`;
  if (left != null) {
    end += `<span class="stt go" data-upleft></span>`
      + `<button class="rbtn tiny" data-agact="up-skip" title="Keep it until the next turn ends">Not now</button>${now}`;
  } else if (top && idle) end += now;
  const bar = left != null ? `<span class="bar"></span>` : "";
  return `<div class="upr q${left != null ? " cd" : ""}" data-up="${id}" draggable="true">`
    + `<span class="grip" title="Drag to reorder">${UPNEXT_GRIP}</span><span class="n">${at + 1}</span>`
    + `<div class="tx" data-agact="up-edit" data-id="${id}" title="Click to edit">${chipPaths(esc(item.prompt))}</div>`
    + `<span class="end">${end}</span>${bar}</div>`;
}

/* One prompt the backlog sent, with the turn it started. */
function upnextSentRow(item, v) {
  const t = upnextTurnOf(v.m, item);
  const when = item.sent_at ? agentStamp(item.sent_at) : "";
  return `<div class="upr sent"><span class="grip"></span><span class="n">✓</span><div class="tx">${chipPaths(esc(item.prompt))}</div>`
    + `<span class="end"><span class="hov"><button class="rbtn tiny" data-agact="up-restore" data-id="${esc(item.id)}"
      title="Back to the top of Up next">Put back</button></span>`
    + (t ? `<button class="uplink" data-agact="up-turn" data-key="${esc(t.id)}" title="Show this turn">Turn ${t.n}</button>` : "")
    + `<span class="when">${when}</span></span></div>`;
}

/* Draws the stack into the dock. Left alone while the reader edits a row, so the field keeps its text. */
function upnextDraw(v) {
  const box = el("agv-upnext");
  if (!box) return;
  const data = upnextData();
  const items = data ? data.items : [];
  const sent = data ? data.sent : [];
  const steer = v.m.queued.map(q => [q.text, q.item]).concat(v.queued.map(text => [text, null]));
  const total = steer.length + items.length;
  const subject = upnextSubject();
  const why = subject && !data ? v.upWhy : "";
  if (v.upEdit && !items.some(i => i.id === v.upEdit)) v.upEdit = null;
  // An edit hides the countdown, so the top prompt must not go by itself, also when a turn ends during it.
  if (data && data.sends_at && v.upEdit) {
    data.sends_at = null;
    backlogPost({ action: "skip" }, true);
  }
  el("agv-later").hidden = !subject;
  const busy = AGENT_BUSY.has(v.m.state);
  if (subject && !el("agv-hint").hidden) {
    const later = shortcutLabel("queue");
    el("agv-hint").textContent = busy ? `${v.spec.busyHint} · ${later} after this turn` : `↩ send · ${later} later · ⇧↩ new line`;
  }
  const shown = box.querySelector("[data-upedit]");
  const editing = !!shown && shown.closest("[data-up]").dataset.up === v.upEdit;
  box.hidden = !total && !sent.length && !why;
  if (box.hidden || editing) return upnextTicking(data, v);
  const open = v.upOpen || items.findIndex(i => i.id === v.upEdit) > 0;
  let html = `<div class="upnh"><b>Up next</b>`
    + (total ? `<span class="cnt">${total}</span>` : why ? "" : `<span class="tip">Nothing waiting. ${esc(shortcutLabel("queue"))} in the box adds a prompt here</span>`)
    + (why ? `<span class="held">${esc(why)}</span>` : "")
    + (items.length && data.held ? `<span class="held">Held. Nothing goes until you send it</span>` : "")
    + `<span class="sp"></span>`
    + (sent.length ? `<button class="uplink${v.upSent ? " on" : ""}" data-agact="up-sent">${v.upSent ? "Hide sent" : `Sent (${sent.length})`}</button>` : "")
    + (items.length ? `<button class="rbtn tiny" data-agact="up-hold" aria-pressed="${!!data.held}"
      title="${data.held ? "Let the top prompt go by itself when a turn ends" : "Stop prompts from going by themselves"}">Hold</button>` : "")
    + `</div><div class="upns">`;
  if (steer.length) {
    html += `<div class="upcap" title="${esc(v.spec.name)} reads these between two of its steps, inside the running turn">At ${esc(v.spec.name)}'s next step</div>`
      + steer.map(([text, item]) => upnextSteerRow(text, item, v)).join("");
  }
  if (items.length) {
    if (steer.length || busy) html += `<div class="upcap" title="Each one starts a turn of its own once this one ends">After this turn</div>`;
    html += (open ? items : items.slice(0, 1)).map((item, at) => upnextRow(item, at, data, v)).join("");
    const rest = items.length - 1;
    if (rest > 0 && !open) {
      html += `<button class="agmore upmore" data-agact="up-open">${rest} more<span>${items.slice(1).map(i => esc(i.prompt)).join("  ·  ")}</span></button>`;
    } else if (rest > 0) html += `<button class="agmore upmore" data-agact="up-open">Show less</button>`;
  }
  if (v.upSent && sent.length) html += `<div class="upsent"><div class="upcap">Sent</div>${sent.map(item => upnextSentRow(item, v)).join("")}</div>`;
  html += `</div>`;
  if (box.dataset.html !== html) {
    box.innerHTML = html;
    box.dataset.html = html;
    const field = box.querySelector("[data-upedit]");
    if (field) {
      field.focus();
      field.setSelectionRange(field.value.length, field.value.length);
      upnextFit(field);
    }
    // Started part way through, so a redraw during the wait keeps the bar where it was.
    const bar = box.querySelector(".upr.cd .bar");
    if (bar) bar.style.animationDelay = `${Math.min(0, data.sends_at * 1000 - Date.now() - UPNEXT_WAIT_MS)}ms`;
  }
  upnextTicking(data, v);
}

/* Writes the seconds left into the countdown, from `sends_at`. */
function upnextShowLeft(data) {
  const left = document.querySelector("#agv-upnext [data-upleft]");
  if (left) left.textContent = `Sends in ${Math.max(0, Math.ceil(data.sends_at - Date.now() / 1000))}s`;
}

function upnextFit(field) {
  field.style.height = "auto";
  field.style.height = `${field.scrollHeight}px`;
}

/* Keeps the countdown's seconds current, and reads the backlog again once it is overdue. */
function upnextTicking(data, v) {
  const counting = !!data && upnextLeft(data, v) != null;
  if (!counting) { clearInterval(UPNEXT_TICK); UPNEXT_TICK = null; return; }
  upnextShowLeft(data);
  if (UPNEXT_TICK) return;
  UPNEXT_TICK = setInterval(() => {
    const d = upnextData();
    if (!upnextShown() || !d || !d.sends_at) { clearInterval(UPNEXT_TICK); UPNEXT_TICK = null; return; }
    const late = Date.now() - d.sends_at * 1000;
    if (late > UPNEXT_LATE_MS) { d.sends_at = null; upnextLoad(); return; }
    upnextShowLeft(d);
  }, 250);
}

const upnextShort = text => (text.length > 48 ? `${text.slice(0, 46).trimEnd()}…` : text);

/* Adds the composer's text to the end of the backlog. */
async function upnextLater(v) {
  const box = el("agv-in");
  if (box.holdFor(el("agv-later"), () => agentAct("later"))) return;
  const taken = box.value, prompt = taken.trim();
  if (!prompt) { box.focus(); return; }
  if (!upnextSubject()) { toast("this session has no saved card, so it keeps no backlog", null, true); return; }
  BACKLOG_SUBJECT = upnextSubject();
  if (!await backlogPost({ action: "add", prompt })) return;
  // What the reader typed while the board answered stays.
  if (box.value === taken) box.value = "";
  v.recall = null;
  agentKeepDraft();
  agentRenderSkills();
  agentFitComposer();
  box.focus();
  const data = upnextData();
  const added = data && data.items[data.items.length - 1];
  const row = added && (el("agv-upnext").querySelector(`[data-up="${added.id}"]`) || el("agv-upnext").querySelector(".upmore"));
  if (row) row.classList.add("flash");
}

/* Sends a queued prompt now. One below the top moves there first, since the board sends the top one. */
async function upnextSendNow(id) {
  const data = upnextData();
  const at = data ? data.items.findIndex(i => i.id === id) : -1;
  if (at < 0) return;
  if (at > 0 && !await backlogPost({ action: "move", id, delta: -at })) return;
  await backlogPost({ action: "run", id }, true);
}

/* Removes a queued prompt and offers to undo it. Returns whether it went. */
async function upnextRemove(id) {
  const data = upnextData();
  const at = data ? data.items.findIndex(i => i.id === id) : -1;
  if (at < 0) return false;
  const prompt = data.items[at].prompt;
  const subject = BACKLOG_SUBJECT;
  if (!await backlogPost({ action: "remove", id }, true, subject)) return false;
  toast(`Removed “${upnextShort(prompt)}”`, () => backlogPost({ action: "add", prompt, at }, true, subject));
  return true;
}

/* Saves the row being edited as `text`. Emptied, it is removed. The field stays open until
   the board has stored the change, so a failed save keeps the text. Returns whether it saved. */
async function upnextSave(v, text) {
  const id = v.upEdit;
  const prompt = String(text || "").trim();
  if (!await (prompt ? backlogPost({ action: "edit", id, prompt }, true) : upnextRemove(id))) return false;
  if (v.upEdit === id) v.upEdit = null;
  upnextRefresh();
  return true;
}

/* Opens row `id` for editing. Another row still open is saved first, and stays open when that fails. */
async function upnextEdit(v, id) {
  const field = el("agv-upnext").querySelector("[data-upedit]");
  if (field && v.upEdit && v.upEdit !== id && !await upnextSave(v, field.value)) return;
  v.upEdit = id;
  upnextRefresh();
}

/* Moves a message out of Claude's own queue to the end of the backlog. When Claude already took
   the message, the copy is removed from the backlog, so it never runs twice. */
async function upnextLaterSteer(v, item) {
  const q = v.m.queued.find(x => x.item === item);
  if (!q || !upnextSubject()) return;
  const subject = BACKLOG_SUBJECT = upnextSubject();
  if (!await backlogPost({ action: "add", prompt: q.text })) return;
  const data = upnextData();
  const added = data && data.items[data.items.length - 1];
  if (!await agentCommand({ command: "unqueue", item }) && added) {
    await backlogPost({ action: "remove", id: added.id }, true, subject);
  }
}

/* Runs one of the stack's actions. Returns whether `act` was one. */
function upnextAct(act, data, v) {
  if (!act.startsWith("up-") && act !== "later") return false;
  const id = data.id;
  if (act === "later") upnextLater(v);
  else if (act === "up-open") { v.upOpen = !v.upOpen; upnextDraw(v); }
  else if (act === "up-sent") { v.upSent = !v.upSent; upnextDraw(v); }
  else if (act === "up-hold") backlogPost({ action: "hold", held: !(upnextData() || {}).held }, true);
  else if (act === "up-skip") backlogPost({ action: "skip" }, true);
  else if (act === "up-now") upnextSendNow(id);
  else if (act === "up-move") backlogPost({ action: "move", id, delta: Number(data.delta) || 0 });
  else if (act === "up-remove") upnextRemove(id);
  else if (act === "up-restore") backlogPost({ action: "restore", id }, true);
  else if (act === "up-later") upnextLaterSteer(v, data.item);
  else if (act === "up-edit") upnextEdit(v, id);
  else if (act === "up-cancel") { v.upEdit = null; upnextDraw(v); }
  else if (act === "up-save") upnextSave(v, (el("agv-upnext").querySelector("[data-upedit]") || {}).value);
  else if (act === "up-turn") {
    v.open.delete(`-${data.key}`);
    v.open.add(data.key);
    agentRender(true);
    const row = [...v.host.querySelectorAll(".trow[data-key]")].find(b => b.dataset.key === data.key);
    if (row) row.scrollIntoView({ block: "center", behavior: "smooth" });
  }
  return true;
}

/* Keys in a row's edit field: Enter saves, Shift+Enter is a new line, Escape cancels. */
function upnextKey(ev, v) {
  if (!ev.target.matches || !ev.target.matches("[data-upedit]")) return false;
  if (ev.key === "Escape") { ev.preventDefault(); ev.stopPropagation(); upnextAct("up-cancel", {}, v); return true; }
  if (ev.key === "Enter" && !ev.shiftKey && !ev.isComposing) { ev.preventDefault(); upnextSave(v, ev.target.value); return true; }
  return false;
}

/* Wires the stack's dragging and its edit field's sizing onto `box`. */
function mountUpnext(v) {
  const box = el("agv-upnext");
  v.upOpen = false;
  v.upSent = false;
  v.upEdit = null;
  // Why the last read of the backlog failed, or "".
  v.upWhy = "";
  box.addEventListener("input", ev => { if (ev.target.matches("[data-upedit]")) upnextFit(ev.target); });
  const clear = () => box.querySelectorAll(".dropb, .dropa, .drag").forEach(r => r.classList.remove("dropb", "dropa", "drag"));
  box.addEventListener("dragstart", ev => {
    const row = ev.target.closest && ev.target.closest(".upr.q[data-up]");
    if (!row) return;
    UPNEXT_DRAG = row.dataset.up;
    ev.dataTransfer.effectAllowed = "move";
    ev.dataTransfer.setData("text/plain", UPNEXT_DRAG);
    requestAnimationFrame(() => row.classList.add("drag"));
  });
  box.addEventListener("dragover", ev => {
    const row = ev.target.closest(".upr.q[data-up]");
    if (!UPNEXT_DRAG || !row) return;
    ev.preventDefault();
    box.querySelectorAll(".dropb, .dropa").forEach(r => r.classList.remove("dropb", "dropa"));
    if (row.dataset.up === UPNEXT_DRAG) return;
    const r = row.getBoundingClientRect();
    row.classList.add(ev.clientY < r.top + r.height / 2 ? "dropb" : "dropa");
  });
  box.addEventListener("drop", ev => {
    const row = ev.target.closest(".upr.q[data-up]");
    const data = upnextData();
    const id = UPNEXT_DRAG;
    UPNEXT_DRAG = null;
    if (!id || !row || !data || row.dataset.up === id) { clear(); return; }
    ev.preventDefault();
    const from = data.items.findIndex(i => i.id === id);
    let to = data.items.findIndex(i => i.id === row.dataset.up) + (row.classList.contains("dropa") ? 1 : 0);
    if (to > from) to -= 1;
    clear();
    if (from >= 0 && to !== from) backlogPost({ action: "move", id, delta: to - from });
  });
  box.addEventListener("dragend", () => { UPNEXT_DRAG = null; clear(); });
  upnextLoad();
  labelBacklogToggle();
}
