"use strict";

// ---------------------------------------------------------------------------
// The coordinator's briefing
// ---------------------------------------------------------------------------
// The coordinator opens on a briefing built from its own files, not on its terminal:
// what is ready and in which order, what it asks, what it said and its recent passes.
// The terminal stays one click away.
let COORD_TERM = false;
// Its recent passes, newest first, and the report they were read for.
let COORD_LOG = null;
let COORD_LOG_KEY = null;
// Passes the reader folded or unfolded, by start time. Only the newest starts open.
const COORD_FOLD = new Map();
// Answers sent, by `coordKey`, until the coordinator's report drops the question.
const COORD_ANSWERED = new Map();
// Sends still waiting on the board, by `coordKey`, or `COORD_MSG` for the message box.
// The board answers only once the paste shows on screen, so a second click would send twice.
const COORD_SENDING = new Set();
const COORD_MSG = "message";
// What the reader typed or ticked on a question card, by `coordKey`. Kept out of the
// drawn markup, so typing never causes a redraw. A redraw still replaces the inputs,
// so `restoreCoordInputs` puts this back, with the focus and caret.
const COORD_OWN = new Map();
const COORD_KEEP = new Set();
const COORD_DRAWN = {};
const KEEP_RULING = "Keep this as a standing ruling.";

const isCoordSession = session => !!session && session === sessionNames().coordinator;
const coordState = () => (STATE && STATE.coordinator) || null;
const capFirst = s => (s ? s[0].toUpperCase() + s.slice(1) : s);
// A question's key. The same wording can be asked about two pull requests.
const coordKey = need => `${need.pr}|${need.question}`;

/* The view's body: the briefing, and the terminal it hides until asked for. */
function coordViewHTML() {
  for (const id of Object.keys(COORD_DRAWN)) delete COORD_DRAWN[id];
  return `
    <div class="coordview" id="pv-coord"${COORD_TERM ? " hidden" : ""}>
      <div class="cvcol">
        <div class="cvstatus" id="cv-status"></div>
        <section id="cv-ready"></section>
        <section id="cv-needs" hidden></section>
        <section id="cv-said" hidden></section>
        <section id="cv-passes"></section>
        <div class="cvcompose">
          <textarea id="cv-msg" rows="2" placeholder="Tell the coordinator something. It reads it now, or after its current pass."></textarea>
          <button class="rbtn go" data-coact="send">Send</button>
        </div>
        <div class="cvscope" id="cv-scope"></div>
      </div>
    </div>
    <div class="rlogwrap term" id="pv-termwrap"${COORD_TERM ? "" : " hidden"}>
      <div id="pv-term" class="pvterm"></div>
    </div>`;
}

function renderCoordView() {
  const label = el("pv-coord-term");
  if (label) label.textContent = COORD_TERM ? "Show briefing" : "Open in terminal";
  const host = el("pv-coord");
  const c = coordState();
  if (!host || COORD_TERM || !c) return;
  const t = now();
  coordDraw("cv-status", coordStatus(c, t));
  coordDraw("cv-ready", coordReady(c));
  const active = document.activeElement;
  coordDraw("cv-needs", coordNeeds(c), node => restoreCoordInputs(node, active));
  coordDraw("cv-said", coordSaid(c, t));
  coordDraw("cv-passes", coordPasses());
  coordDraw("cv-scope", coordScope(c));
  loadCoordLog(c);
}

/* Replaces a section only when its markup changed, so a poll leaves a card being typed in alone. */
function coordDraw(id, html, after) {
  const node = el(id);
  if (!node || COORD_DRAWN[id] === html) return;
  node.innerHTML = html;
  node.hidden = !html;
  COORD_DRAWN[id] = html;
  if (after) after(node);
}

/* Puts back what the reader typed and ticked. The own-words box `active` was typed in
   gets its focus and caret back, found by its question, since a new question can
   shift the cards. */
function restoreCoordInputs(node, active) {
  const needs = ((coordState() || {}).report || {}).needs_you || [];
  node.querySelectorAll("[data-coown]").forEach(input => {
    input.value = COORD_OWN.get(coordKey(needs[+input.dataset.coown])) || "";
  });
  node.querySelectorAll("[data-cokeep]").forEach(box => {
    box.checked = COORD_KEEP.has(coordKey(needs[+box.dataset.cokeep]));
  });
  const key = active && active.dataset ? active.dataset.cokey : null;
  if (key == null) return;
  const back = [...node.querySelectorAll("[data-coown]")].find(input => input.dataset.cokey === key);
  if (!back || back === active) return;
  back.focus();
  back.setSelectionRange(active.selectionStart, active.selectionEnd);
}

function coordStatus(c, t) {
  const sup = c.supervisor || {};
  const STATES = {
    resting: ["", `<b>Resting</b>${sup.passed_at ? ` since its pass ${fmtShort(t - sup.passed_at)} ago` : ""}`],
    working: ["run", "<b>Working on a pass</b>"],
    asking: ["warn", "<b>It has a menu open.</b> Open it in the terminal to answer."],
    moving: ["idle", "<b>Moving accounts</b>"],
    ended: ["bad", "<b>Not running</b>"],
    absent: ["bad", "<b>Not running</b>"],
  };
  // A status with an error and no state is a GitHub read that failed, not a failed start.
  const unread = !sup.state && sup.error;
  let [dot, words] = unread ? ["bad", `<b>Cannot read pull requests</b>: ${esc(sup.error)}`]
    : STATES[sup.state] || ["idle", "<b>Starting</b>"];
  if (dot === "bad" && sup.next_spawn_at > t) words += `, starts again in ${fmtShort(sup.next_spawn_at - t)}`;
  const bits = [`<span class="cvdot ${dot}"></span><span>${words}</span>`];
  if (sup.state === "resting" && sup.heartbeat_at > t) bits.push(`<span>next heartbeat in ${fmtShort(sup.heartbeat_at - t)}</span>`);
  bits.push(`<span>merging is <b>${c.merge ? "on" : "off"}</b></span>`
    + `<button class="rbtn tiny" data-coact="merging">${c.merge ? "Turn off" : "Turn on"}</button>`);
  const chips = ((sup.machine || {}).problems || []).map(p => `<span class="chip warn">${esc(capFirst(p.text))}</span>`);
  if (sup.error && !unread) chips.push(`<span class="chip bad">Last start failed: ${esc(sup.error)}</span>`);
  return `<div class="cvline">${bits.join(`<span class="sep">·</span>`)}</div>`
    + (chips.length ? `<div class="cvline">${chips.join("")}</div>` : "");
}

function coordReady(c) {
  const r = c.report || {};
  const readyNums = r.merge_ready || [];
  const order = (r.merge_order || []).filter(n => readyNums.includes(n));
  const ready = [...order, ...readyNums.filter(n => !order.includes(n))];
  const notes = r.notes || {};
  const head = `<div class="cvhead"><h3>Ready to merge${ready.length > 1 ? ", in this order" : ""}</h3></div>`;
  const sub = !ready.length ? "Nothing is ready to merge."
    : c.merge ? "Merging is on, so it merges these itself, one at a time, on its next pass."
    : "Merging is off, so these wait for you.";
  const rows = ready.map((n, i) => {
    const pr = prByNumber(n) || {};
    const merge = feature("merge") ? `<button class="rbtn${i ? "" : " go"}" data-coact="merge" data-pr="${n}">Merge</button>` : "";
    return `<div class="cvrow"><span class="pos">${i + 1}</span><div class="tx">`
      + `<div class="t">${mdInline(`#${n}`)} ${esc(pr.title || "")}</div>`
      + (notes[n] ? `<div class="d">${mdInline(notes[n])}</div>` : "")
      + (pr.head_sha ? `<div class="m">head ${esc(String(pr.head_sha).slice(0, 9))}</div>` : "")
      + `</div>${merge}</div>`;
  }).join("");
  const held = (c.supervisor || {}).held || [];
  const heldNums = held.map(h => String(h.pr));
  const others = [
    ...held.map(h => `#${h.pr} is held: ${h.why}.`),
    ...Object.entries(notes).filter(([n]) => !ready.includes(+n) && !heldNums.includes(n)).map(([n, note]) => `#${n}: ${note}`),
  ];
  return head + `<p class="cvsub">${sub}</p>`
    + (rows ? `<div class="cvlist">${rows}</div>` : "")
    + (others.length ? `<ul class="cvothers">${others.map(o => `<li>${mdInline(o)}</li>`).join("")}</ul>` : "");
}

function coordNeeds(c) {
  const needs = (c.report || {}).needs_you || [];
  for (const k of [...COORD_ANSWERED.keys()]) if (!needs.some(n => coordKey(n) === k)) COORD_ANSWERED.delete(k);
  if (!needs.length) return "";
  const waiting = needs.filter(n => !COORD_ANSWERED.has(coordKey(n))).length;
  const cards = needs.map((n, i) => {
    const about = n.pr ? `${mdInline(`#${n.pr}`)} ${esc((prByNumber(n.pr) || {}).title || "")}` : "Not about one pull request";
    const sent = COORD_ANSWERED.get(coordKey(n));
    if (sent != null) {
      return `<div class="cvanswered"><span class="ok">✓</span><span>${about}</span>`
        + `<span class="a">Answered: ${esc(sent)}</span></div>`;
    }
    const opts = (n.options || []).map((o, k) => `<button class="agopt" data-coact="answer" data-q="${i}" data-opt="${k}">`
      + `<span class="mk">${k < 9 ? agentKeycap(k + 1) : ""}</span><span class="tx"><span class="l">${mdInline(o, false)}</span></span>`
      + `<span class="end">${k === 0 && n.options.length > 1 ? `<span class="rec">Recommended</span>` : ""}</span></button>`).join("");
    const own = `<label class="agopt own"><span class="mk">${agentKeycap("o")}</span><span class="tx">`
      + `<input data-coown="${i}" data-cokey="${esc(coordKey(n))}" type="text" placeholder="${(n.options || []).length ? "Write your own answer" : "Your answer"}"></span>`
      + `<span class="end">${agentKeycap("↩")} send</span></label>`;
    return `<div class="agask cvask" data-q="${i}">`
      + `<div class="head"><span>${about}</span><span class="hint">Your pick is sent at once</span></div>`
      + `<div class="ask">${mdInline(n.question)}</div>`
      + `<div class="opts">${opts}${own}</div>`
      + `<label class="cvkeep"><input type="checkbox" data-cokeep="${i}"> Keep this as a standing ruling, so it stops asking about cases like this</label>`
      + `</div>`;
  }).join("");
  return `<div class="cvhead"><h3>Needs you</h3><span class="cvcount">${waiting ? `${waiting} waiting` : "all answered"}</span></div>${cards}`;
}

function coordSaid(c, t) {
  const r = c.report || {};
  if (!r.summary) return "";
  const when = r.at ? `<span class="cvcount">${fmtShort(t - r.at)} ago</span>` : "";
  return `<div class="cvhead"><h3>What it said</h3>${when}</div><p class="cvsaid">${mdInline(r.summary)}</p>`;
}

const COORD_KINDS = { start: "Started", heartbeat: "Heartbeat", message: "Your message", log: "Logged" };

function coordPassTitle(p) {
  if (p.kind !== "pass") return COORD_KINDS[p.kind] || p.kind;
  return (p.woke || []).length === 1 ? `Woken: ${p.woke[0]}` : `Woken by ${(p.woke || []).length} changes`;
}

function coordPasses() {
  const head = `<div class="cvhead"><h3>Recent passes</h3></div>`;
  if (COORD_LOG == null) return `${head}<p class="cvsub">Reading its log…</p>`;
  if (!COORD_LOG.length) return `${head}<p class="cvsub">Nothing logged yet.</p>`;
  const rows = COORD_LOG.map((p, i) => {
    const open = COORD_FOLD.has(p.at) ? COORD_FOLD.get(p.at) : i === 0;
    const n = p.lines.length;
    const day = sameDay(p.at, now()) ? "" : `${fmtDay(p.at)} `;
    const row = `<button class="cvpass${open ? " open" : ""}" data-coact="fold" data-at="${p.at}">`
      + `<span class="chev">›</span><span class="when">${day}${fmtClock(p.at)}</span>`
      + `<span class="what">${mdInline(coordPassTitle(p), false)}</span>`
      + `<span class="n">${n ? `${n} action${n === 1 ? "" : "s"}` : "no actions"}</span></button>`;
    if (!open) return row;
    const said = p.kind === "message" ? `<div class="cvyou">${mdInline(p.woke[0] || "")}</div>` : "";
    // A pass woken by one change already names it in its title.
    const listed = p.kind === "start" || (p.kind === "pass" && p.woke.length > 1) ? p.woke : [];
    const woke = listed.length ? `<ul class="cvwoke">${listed.map(w => `<li>${mdInline(w)}</li>`).join("")}</ul>` : "";
    const lines = p.lines.map(l => `<li>${mdInline(l)}</li>`).join("");
    return row + `<div class="cvpassbody">${said}${woke}${lines ? `<ul class="cvlines">${lines}</ul>` : ""}</div>`;
  }).join("");
  return head + `<div class="cvpasses">${rows}</div>`;
}

function coordScope(c) {
  const sup = c.supervisor || {};
  if (sup.in_scope == null) return "";
  const alone = Object.entries(sup.left_alone || {}).map(([why, n]) => `${n} ${LEFT_ALONE[why] || why}`);
  return `${sup.in_scope} in scope.` + (alone.length ? ` Left alone: ${esc(alone.join(", "))}.` : "");
}

/* Reads its passes again once it has passed or reported since the last read. */
async function loadCoordLog(c) {
  const key = `${(c.supervisor || {}).passed_at}|${(c.report || {}).at}`;
  if (key === COORD_LOG_KEY) return;
  COORD_LOG_KEY = key;
  if (FIXTURE) {
    COORD_LOG = (FIXTURE_STATE && FIXTURE_STATE.coordinator_log) || [];
    renderCoordView();
    return;
  }
  try {
    const res = await fetch("/api/coordinator/log");
    const body = await res.json();
    if (!body.ok) throw new Error(body.error || res.status);
    COORD_LOG = body.passes || [];
    renderCoordView();
  } catch (err) {
    // Read again on the next poll.
    COORD_LOG_KEY = null;
  }
}

async function tellCoordinator(text) {
  if (FIXTURE) { toast("Sent to the coordinator"); return true; }
  try {
    const res = await fetch("/api/coordinator/message", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ text }),
    });
    const body = await res.json().catch(() => ({}));
    if (!res.ok || !body.ok) {
      toast(body.error || body.message || `the board refused this (${res.status})`, null, true);
      return false;
    }
    toast("Sent to the coordinator");
    COORD_LOG_KEY = null;
    return true;
  } catch (err) {
    toast(`the message did not reach the board: ${err.message || err}`, null, true);
    return false;
  }
}

/* The words an answer is sent as. The question goes with it, since the
   coordinator may be in a fresh conversation that never asked it. */
function coordAnswerText(need, answer, keep) {
  return [`Answer to your question${need.pr ? ` on #${need.pr}` : ""}: "${need.question}"`, `My answer: ${answer}`,
    ...(keep ? [KEEP_RULING] : [])].join("\n");
}

async function answerCoordinator(index, answer) {
  const need = (((coordState() || {}).report || {}).needs_you || [])[index];
  if (!need || !answer.trim()) return;
  const key = coordKey(need);
  if (COORD_SENDING.has(key)) return;
  COORD_SENDING.add(key);
  try {
    if (!await tellCoordinator(coordAnswerText(need, answer.trim(), COORD_KEEP.has(key)))) return;
  } finally {
    COORD_SENDING.delete(key);
  }
  COORD_ANSWERED.set(key, answer.trim());
  COORD_OWN.delete(key);
  COORD_KEEP.delete(key);
  renderCoordView();
}

async function sendCoordMessage() {
  const box = el("cv-msg");
  if (!box || !box.value.trim() || COORD_SENDING.has(COORD_MSG)) return;
  const text = box.value.trim();
  COORD_SENDING.add(COORD_MSG);
  try {
    if (await tellCoordinator(text) && box.value.trim() === text) box.value = "";
  } finally {
    COORD_SENDING.delete(COORD_MSG);
  }
}

async function toggleCoordMerging() {
  const c = coordState();
  if (!c) return;
  const result = await postSetting({ coordinator_merge: !c.merge });
  toast(result.message, null, !result.ok);
  if (!result.ok) return;
  c.merge = !c.merge;
  renderCoordView();
}

/* Swaps the briefing for the coordinator's terminal, and back. */
function toggleCoordTerm() {
  COORD_TERM = !COORD_TERM;
  el("pv-coord").hidden = COORD_TERM;
  el("pv-termwrap").hidden = !COORD_TERM;
  if (COORD_TERM) mountTerminal(sessionNames().coordinator, true);
  else closeTerminal();
  renderCoordView();
}

async function mergeFromCoordinator(pr) {
  // The merge runs in the pull request's own session, which comes to the front.
  await openPRView(pr);
  // The reader may have opened another pull request while this one loaded.
  if (String(PRVIEW) === String(pr)) startMerge();
}

document.addEventListener("click", ev => {
  if (ev.target.closest("#pv-coord-term")) { toggleCoordTerm(); return; }
  const b = ev.target.closest("[data-coact]");
  if (!b || !b.closest("#pv-coord")) return;
  const act = b.dataset.coact;
  if (act === "send") sendCoordMessage();
  else if (act === "merging") toggleCoordMerging();
  else if (act === "merge") mergeFromCoordinator(b.dataset.pr);
  else if (act === "answer") {
    const need = (((coordState() || {}).report || {}).needs_you || [])[+b.dataset.q];
    if (need) answerCoordinator(+b.dataset.q, need.options[+b.dataset.opt] || "");
  } else if (act === "fold") {
    const at = +b.dataset.at;
    COORD_FOLD.set(at, !b.classList.contains("open"));
    renderCoordView();
  }
});

document.addEventListener("input", ev => {
  const t = ev.target;
  if (!t.closest || !t.closest("#pv-coord")) return;
  const needs = ((coordState() || {}).report || {}).needs_you || [];
  if (t.dataset.coown != null && needs[+t.dataset.coown]) COORD_OWN.set(coordKey(needs[+t.dataset.coown]), t.value);
  if (t.dataset.cokeep != null && needs[+t.dataset.cokeep]) {
    const key = coordKey(needs[+t.dataset.cokeep]);
    if (t.checked) COORD_KEEP.add(key); else COORD_KEEP.delete(key);
  }
});

/* Number keys pick an answer on the first waiting question, `o` goes to its own words,
   Enter sends own words, and Cmd or Ctrl with Enter sends the message box. */
document.addEventListener("keydown", ev => {
  const host = el("pv-coord"), t = ev.target;
  if (!host || !t || host.hidden || frontView() !== "prview" || !el("askdim").hidden || !el("pairdim").hidden) return;
  // Safari gives the Enter that ends an IME composition only by its key code, 229.
  if (ev.isComposing || ev.keyCode === 229) return;
  if (t.dataset && t.dataset.coown != null && ev.key === "Enter") {
    ev.preventDefault();
    answerCoordinator(+t.dataset.coown, t.value);
    return;
  }
  if (t.id === "cv-msg" && ev.key === "Enter" && (ev.metaKey || ev.ctrlKey)) {
    ev.preventDefault();
    sendCoordMessage();
    return;
  }
  if (ev.metaKey || ev.ctrlKey || ev.altKey || (t.closest && t.closest("input, textarea, select, [contenteditable]"))) return;
  const card = host.querySelector(".cvask");
  if (!card) return;
  if (/^[1-9]$/.test(ev.key)) {
    const pick = card.querySelector(`[data-coact="answer"][data-opt="${+ev.key - 1}"]`);
    if (pick) { ev.preventDefault(); pick.click(); }
  } else if (ev.key === "o") {
    const own = card.querySelector("[data-coown]");
    if (own) { ev.preventDefault(); own.focus(); }
  }
});
