"use strict";

// ---------------------------------------------------------------------------
// The coordinator's briefing
// ---------------------------------------------------------------------------
// The coordinator opens on a briefing built from its own files, not on its terminal:
// what changed, what it asks, what is ready and in which order, what is under way and its
// recent passes, over a message box docked as in a session. The terminal is one click away.
let COORD_TERM = false;
// Its recent passes, newest first, and the report they were read for.
let COORD_LOG = null;
let COORD_LOG_KEY = null;
// Passes the reader folded or unfolded, by start time. Only the newest starts open.
const COORD_FOLD = new Map();
// Answers sent from this page, by `coordKey`, each as `{ text, after }`. `after` is the last poll
// issued before the board confirmed the send. A later poll drops the answer, and from then on
// the question's own `answered` decides.
let COORD_ANSWERED = new Map();
// Sends still waiting on the board, by `coordKey`, or `COORD_MSG` for the message box.
// The board answers only once the paste shows on screen, so a second click would send twice.
const COORD_SENDING = new Set();
const COORD_MSG = "message";
// The question whose tab is open, by `coordKey`, or null for the first one still waiting.
let COORD_TAB = null;
// What the reader typed or kept on a question card, by `coordKey`. Kept out of the
// drawn markup, so typing never causes a redraw. `keepFields` keeps the open field through
// a redraw, and `restoreCoordInputs` fills in one that was not kept.
const COORD_OWN = new Map();
const COORD_KEEP = new Set();
const COORD_DRAWN = {};
const KEEP_RULING = "Keep this as a standing ruling.";

const isCoordSession = session => !!session && session === sessionNames().coordinator;
const coordState = () => (STATE && STATE.coordinator) || null;
const capFirst = s => (s ? s[0].toUpperCase() + s.slice(1) : s);
// A question's key. The same wording can be asked about two pull requests. The key is read back
// from an attribute, where the HTML parser turns each carriage return into a line feed.
const coordKey = need => `${need.pr}|${need.question}`.replace(/\r\n?/g, "\n");

/* Whether a question passes on what its pull request's own session asks, while that session still
   asks it or works on the answer. A quiet converge can still run, which `converge.running`
   or `converge_session` says. */
function coordRepeats(need) {
  const pr = need.from_session && need.pr && prByNumber(need.pr);
  if (!pr) return false;
  const ask = prNeed(pr), wf = WFLOW[String(need.pr)] || {};
  return (!!ask && ask.kind !== "merge") || !!wf.working || !!(wf.converge && wf.converge.running)
    || wf.converge_session === "running";
}

/* The answer a question got, here or on another page, or undefined. */
const coordAnswered = need => COORD_ANSWERED.get(coordKey(need))?.text ?? need.answered;

/* The questions that only the coordinator asks, and those of them not answered yet. */
const coordShown = c => (((c || {}).report || {}).needs_you || []).filter(n => !coordRepeats(n));
const coordWaiting = c => coordShown(c).filter(n => coordAnswered(n) == null);

/* The waiting questions as items of Needs you. A search, whose `scores` go by pull request,
   leaves out those about none. They carry no time, since a report does not say when each was
   first asked. */
function coordItems(scores = null) {
  return coordWaiting(coordState()).filter(n => !scores || scores.has(n.pr)).map(n => ({
    pr: n.pr ? prByNumber(n.pr) || { number: n.pr, title: "Pull request" } : null,
    need: { kind: "question", since: null, ask: coordQuestion(n.question).ask, coord: coordKey(n) },
  }));
}

/* The view's body: the briefing, and the terminal it hides until asked for. */
function coordViewHTML() {
  for (const id of Object.keys(COORD_DRAWN)) delete COORD_DRAWN[id];
  return `
    <div class="coordview" id="pv-coord"${COORD_TERM ? " hidden" : ""}><div class="agview">
      <div class="agscroll"><div class="agcol">
        <section id="cv-news" hidden></section>
        <section id="cv-needs" hidden></section>
        <section id="cv-ready" hidden></section>
        <section id="cv-way" hidden></section>
        <section id="cv-passes"></section>
      </div></div>
      <div class="agdock"><div class="agcol">
        <div class="cpstate"><div class="cpnote" id="cv-state"></div><span class="hint">↩ send · ⇧↩ new line</span></div>
        <div class="cp">
          <div class="composefield"><prompt-field id="cv-msg" placeholder="Message the coordinator"></prompt-field></div>
          <div class="cpbar"><span class="cvfacts" id="cv-facts"></span><span class="sp"></span>
            <span class="cpacts"><button class="rbtn tiny go" data-coact="send">Send</button></span></div>
        </div>
      </div></div>
    </div></div>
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
  coordDraw("cv-state", coordStatus(c, now()));
  coordDraw("cv-facts", coordFacts(c));
  coordDraw("cv-news", coordNews(c));
  coordDraw("cv-needs", coordNeeds(c), restoreCoordInputs);
  coordDraw("cv-ready", coordReady(c));
  coordDraw("cv-way", coordUnderWay(c));
  coordDraw("cv-passes", coordPasses());
  loadCoordLog(c);
}

/* The coordinator's report and wake lines describe this board's queue. Keep their
   local shorthand separate from free-form messages and questions. */
const coordShort = html => html.replaceAll(`>${esc(refBoardRepo().split("/").pop())}#`, ">#");
const coordMd = (text, mentions = true) => coordShort(mdInline(text, mentions, boardRefs(text)));
const coordRef = pr => coordMd(`#${pr}`);
const coordPRTitle = pr => esc((prByNumber(pr) || {}).title || "");
const coordHead = (title, count = "", note = "") => `<div class="cvhead"><h3>${title}</h3>`
  + `${count === "" ? "" : `<span class="cvcount">${count}</span>`}<span class="sp"></span><span class="cvsub">${note}</span></div>`;

/* A question as `{ask, ctx}`, its headline and its background, split as a session's questions
   are. One that asks nothing outright leads with its first sentence, which names the matter. */
function coordQuestion(text) {
  if (text.includes("?")) return agentAskSplit(text);
  const [ask = "", ...rest] = agentSentences(text.trim());
  return { ask, ctx: rest.length ? [rest.join(" ")] : [] };
}

/* Replaces a section only when its markup changed, so a poll leaves a card being typed in alone. */
function coordDraw(id, html, after) {
  const node = el(id);
  if (!node || COORD_DRAWN[id] === html) return;
  keepFields(node, () => { node.innerHTML = html; });
  node.hidden = !html;
  COORD_DRAWN[id] = html;
  if (after) after(node);
}

/* Puts back what the reader typed, in a box that was not kept through the redraw. */
function restoreCoordInputs(node) {
  const needs = ((coordState() || {}).report || {}).needs_you || [];
  node.querySelectorAll("[data-coown]").forEach(field => {
    const text = COORD_OWN.get(coordKey(needs[+field.dataset.coown])) || "";
    // Setting an equal text would drop the caret and any file still on its way.
    if (field.value !== text) field.value = text;
  });
}

/* What it is doing, for the line over the message box. */
function coordStatus(c, t) {
  const sup = c.supervisor || {};
  const passed = sup.passed_at ? `Last pass ${fmtShort(t - sup.passed_at)} ago` : "No pass yet";
  const next = sup.heartbeat_at > t ? `, next one in ${fmtShort(sup.heartbeat_at - t)} or when something changes` : "";
  const STATES = {
    resting: ["idle", "resting", passed + next],
    working: ["accent", "working", "On a pass. It reads your message once that ends"],
    asking: ["warn", "waiting", "It has a menu open. Open it in the terminal to answer"],
    moving: ["idle", "moving", "Moving accounts"],
    ended: ["bad", "not running", ""],
    absent: ["bad", "not running", ""],
  };
  // A status with an error and no state is a GitHub read that failed, not a failed start.
  let [tone, word, words] = !sup.state && sup.error ? ["bad", "stuck", `Cannot read pull requests: ${sup.error}`]
    : STATES[sup.state] || ["idle", "starting", ""];
  if (word === "not running") {
    words = [sup.error ? `Last start failed: ${sup.error}` : "", sup.next_spawn_at > t ? `Starts again in ${fmtShort(sup.next_spawn_at - t)}` : ""]
      .filter(Boolean).join(". ");
  }
  return `<span class="chip ${tone}">${word}</span><span title="${esc(words)}">${esc(words)}</span>`;
}

/* The merging switch and any machine problem, for the row under the message box. */
function coordFacts(c) {
  const problems = (((c.supervisor || {}).machine || {}).problems || []);
  return `<button class="cvswitch" role="switch" aria-checked="${!!c.merge}" data-coact="merging"`
    + ` title="Whether the coordinator merges what is ready by itself, one at a time"><i></i>${c.merge ? "Merges by itself" : "You merge"}</button>`
    + problems.map(p => `<span class="cvwarn">${esc(capFirst(p.text))}</span>`).join("");
}

// Items up to this many characters share a line. Longer ones take one each.
const COORD_SHORT = 50;

/* What its last pass changed, one short item each. A report written as prose shows a
   sentence each. */
function coordNews(c) {
  const summary = ((c.report || {}).summary || "").trim();
  if (!summary) return "";
  const items = summary.includes("\n") ? summary.split("\n").map(s => s.replace(/^\s*[-*]\s+/, "").trim()).filter(Boolean)
    : agentSentences(summary);
  return `<div class="cvnews${items.some(s => s.length > COORD_SHORT) ? " long" : ""}"><span class="cvsub">Last pass</span>`
    + items.map(s => `<span class="cvnew">${coordMd(s.replace(/\.$/, ""))}</span>`).join("") + `</div>`;
}

/* The pull requests ready to merge, in its merge order. */
function coordReadyNums(c) {
  const ready = (c.report || {}).merge_ready || [];
  const order = ((c.report || {}).merge_order || []).filter(n => ready.includes(n));
  return [...order, ...ready.filter(n => !order.includes(n))];
}

/* Why the board's queue will not merge each held pull request, by number. */
const coordHeld = c => new Map(((c.supervisor || {}).held || []).map(h => [String(h.pr), h.why]));

const coordRow = (mark, pr, note, end = "") => `<div class="cvrow">${mark}`
  + `<div class="t">${coordRef(pr)} <b title="${coordPRTitle(pr)}">${coordPRTitle(pr)}</b></div>`
  + `<div class="cvwhy">${note ? coordMd(note) : ""}</div>${end}</div>`;

function coordReady(c) {
  const ready = coordReadyNums(c);
  if (!ready.length) return "";
  const notes = (c.report || {}).notes || {};
  const held = coordHeld(c);
  const rows = ready.map((n, i) => coordRow(`<span class="pos">${i + 1}</span>`, n,
    held.has(String(n)) ? `Cannot merge: ${held.get(String(n))}` : notes[n],
    feature("merge") ? `<button class="rbtn${i ? "" : " go"}" data-coact="merge" data-pr="${n}">Merge</button>` : "")).join("");
  return coordHead("Ready to merge", ready.length, c.merge ? "It merges these itself, one at a time" : "Merging is off, so these wait for you")
    + `<div class="cvlist">${rows}</div>`;
}

/* Every other pull request it works on, with what each waits on. */
function coordUnderWay(c) {
  const ready = coordReadyNums(c).map(String);
  const notes = (c.report || {}).notes || {};
  const held = coordHeld(c);
  const asked = coordWaiting(c).filter(n => n.pr).map(n => String(n.pr));
  const nums = [...new Set([...held.keys(), ...Object.keys(notes), ...((STATE && STATE.coordinated) || []).map(String)])]
    .filter(n => !ready.includes(n));
  if (!nums.length) return "";
  const rows = nums.map(n => {
    const run = (prByNumber(n) || {}).pr_run || {};
    const tone = held.has(n) || asked.includes(n) ? "warn" : run.running ? "run" : "";
    const note = held.has(n) ? `Cannot merge: ${held.get(n)}` : notes[n] || (asked.includes(n) ? "Waits on your answer" : "");
    return coordRow(`<span class="cvdot ${tone}"></span>`, n, note);
  }).join("");
  return coordHead("Still under way", nums.length) + `<div class="cvlist">${rows}</div>`;
}

/* The question whose tab is open: the reader's pick while it is still asked, else the first
   one waiting, else the first. */
function coordOpenAsk(needs) {
  const picked = needs.findIndex(n => coordKey(n) === COORD_TAB);
  if (picked >= 0) return picked;
  return Math.max(needs.findIndex(n => coordAnswered(n) == null), 0);
}

function coordNeeds(c) {
  const needs = coordShown(c);
  if (!needs.length) return "";
  const waiting = coordWaiting(c).length;
  // A click names its question by its place in the report, which holds the hidden ones too.
  const place = need => c.report.needs_you.indexOf(need);
  const n = needs[coordOpenAsk(needs)], i = place(n);
  const tabs = needs.length < 2 ? "" : `<div class="tabs" role="tablist">${needs.map((q, k) => {
    const done = coordAnswered(q) != null;
    return `<button class="tab${q === n ? " cur" : ""}${done ? " done" : ""}" role="tab" aria-selected="${q === n}" data-coact="tab" data-q="${place(q)}">`
      + `<span class="mk">${done ? "✓" : k + 1}</span>${q.pr ? `#${q.pr}` : "General"}</button>`;
  }).join("")}</div>`;
  const about = n.pr ? `${coordRef(n.pr)} <span>${coordPRTitle(n.pr)}</span>` : "Not about one pull request";
  const { ask, ctx } = coordQuestion(n.question);
  const words = `<div><div class="ask">${mdInline(ask)}</div>`
    + `${ctx.length ? `<div class="ctx">${ctx.map(x => agentAskProse(x)).join("")}</div>` : ""}</div>`;
  const sent = coordAnswered(n);
  return coordHead("Needs you", waiting || "", waiting ? "" : "All answered")
    + `<div class="agask cvask" data-q="${i}">${tabs}<div class="cvabout">${about}</div><div class="cvsplit">${words}`
    + `<div>${sent != null ? `<div class="cvsent">✓ You answered: ${chipPaths(esc(sent))}</div>` : coordAnswers(n, i)}</div></div></div>`;
}

/* The answers to pick from, the reader's own words last, and whether to keep the answer. */
function coordAnswers(n, i) {
  const options = n.options || [], kept = COORD_KEEP.has(coordKey(n));
  const opts = options.map((o, k) => `<button class="agopt" data-coact="answer" data-q="${i}" data-opt="${k}">`
    + `<span class="mk">${k < 9 ? agentKeycap(k + 1) : ""}</span><span class="tx"><span class="l">${mdInline(o, false)}</span></span>`
    + `<span class="end">${k === 0 && options.length > 1 ? `<span class="rec">Recommended</span>` : ""}</span></button>`).join("");
  const own = `<div class="agopt own"><span class="mk">${agentKeycap("o")}</span><span class="tx">`
    + `<prompt-field data-coown="${i}" data-keep="${esc(coordKey(n))}" placeholder="${options.length ? "Write your own answer" : "Your answer"}"></prompt-field></span>`
    + `<span class="end">${agentKeycap("↩")} send</span></div>`;
  return `<div class="opts">${opts}${own}</div><div class="cvfoot">`
    + `<button class="cvkeep" aria-pressed="${kept}" data-coact="keep" data-q="${i}" title="It answers cases like this one by itself from then on">`
    + `${kept ? "✓ Kept as a standing ruling" : "Keep as a standing ruling"}</button>`
    + `<span class="sp"></span>${options.length ? "<span>Your pick is sent at once</span>" : ""}</div>`;
}

const COORD_KINDS = { start: "Started", heartbeat: "Routine check", log: "Logged" };

/* What started a pass. A message shows its own words, an answer only the answer. */
function coordPassTitle(p) {
  const woke = p.woke || [];
  if (p.kind === "message") return String(woke[0] || "").replace(/^Answer to your question[\s\S]*?\nMy answer: /, "Answered: ").split("\n")[0];
  if (p.kind !== "pass") return COORD_KINDS[p.kind] || p.kind;
  return woke.length === 1 ? woke[0].replace(/ @[0-9a-f]{7,40}\b/, "") : `${woke.length} changes`;
}

/* The log with each run of passes that did nothing as one entry holding their `count`. */
function coordFoldQuiet(log) {
  const out = [];
  for (const p of log) {
    const quiet = !p.lines.length && (p.kind === "pass" || p.kind === "heartbeat");
    const last = out[out.length - 1];
    if (quiet && last && last.count) last.count += 1;
    else out.push(quiet ? { at: p.at, count: 1 } : p);
  }
  return out;
}

function coordPasses() {
  const head = coordHead("What it did");
  if (COORD_LOG == null) return `${head}<p class="cvsub">Reading its log…</p>`;
  if (!COORD_LOG.length) return `${head}<p class="cvsub">Nothing logged yet.</p>`;
  const log = coordFoldQuiet(COORD_LOG);
  const newest = log.findIndex(p => !p.count);
  const rows = log.map((p, i) => {
    const when = `<span class="when">${sameDay(p.at, now()) ? "" : `${fmtDay(p.at)} `}${fmtClock(p.at)}</span>`;
    if (p.count) {
      return `<div class="cvpass quiet"><span class="chev"></span>${when}`
        + `<span class="what">${p.count === 1 ? "A pass" : `${p.count} passes`} with nothing to do</span></div>`;
    }
    const open = COORD_FOLD.has(p.at) ? COORD_FOLD.get(p.at) : i === newest;
    const n = p.lines.length;
    const row = `<button class="cvpass${open ? " open" : ""}" data-coact="fold" data-at="${p.at}">`
      + `<span class="chev">›</span>${when}`
      + `<span class="what">${p.kind === "message" ? "<em>You</em> " : ""}${chipPaths(coordMd(coordPassTitle(p), false))}</span>`
      + `<span class="n">${n ? `${n} action${n === 1 ? "" : "s"}` : ""}</span></button>`;
    if (!open) return row;
    const said = p.kind === "message" ? `<div class="cvyou">${chipPaths(mdInline(p.woke[0] || ""))}</div>` : "";
    const reply = p.reply ? `<div class="agrep cvreply"><div class="am">${mdBlocks(p.reply)}</div></div>` : "";
    // A pass woken by one change already names it in its title.
    const listed = p.kind === "start" || (p.kind === "pass" && p.woke.length > 1) ? p.woke : [];
    const woke = listed.length ? `<ul class="cvwoke">${listed.map(w => `<li>${coordMd(w)}</li>`).join("")}</ul>` : "";
    const lines = p.lines.map(l => `<li>${coordMd(l)}</li>`).join("");
    return row + `<div class="cvpassbody">${said}${reply}${woke}${lines ? `<ul class="cvlines">${lines}</ul>` : ""}</div>`;
  }).join("");
  return head + `<div class="cvlist">${rows}</div>`;
}

// How long the page keeps reading the log for a reply to the newest message, in seconds.
const COORD_REPLY_WAIT = 3600;

/* Reads its passes again once it has passed or reported since the last read. While the newest
   message has no reply, it also reads them at each check the board makes, since the
   coordinator writes its report before the words that end its turn. */
async function loadCoordLog(c) {
  const sup = c.supervisor || {};
  const last = (COORD_LOG || []).find(p => p.kind === "message");
  const waits = !!last && !last.reply && now() - last.at < COORD_REPLY_WAIT;
  const key = `${sup.passed_at}|${(c.report || {}).at}|${waits ? sup.checked_at : ""}`;
  if (key === COORD_LOG_KEY) return;
  COORD_LOG_KEY = key;
  if (FIXTURE) {
    COORD_LOG = (FIXTURE_STATE && FIXTURE_STATE.coordinator_log) || [];
    renderCoordView();
    return;
  }
  try {
    const res = await fetch(`${API}coordinator/log`);
    const body = await res.json();
    if (!body.ok) throw new Error(body.error || res.status);
    COORD_LOG = body.passes || [];
    renderCoordView();
  } catch (err) {
    // Read again on the next poll.
    COORD_LOG_KEY = null;
  }
}

/* Sends the coordinator a message. `answer` is the `{pr, question, text}` it answers a question with. */
async function tellCoordinator(text, answer) {
  if (FIXTURE) { toast("Sent to the coordinator"); return true; }
  try {
    const res = await fetch(`${API}coordinator/message`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ text, answer }),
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
    const given = { pr: need.pr, question: need.question, text: answer.trim() };
    if (!await tellCoordinator(coordAnswerText(need, given.text, COORD_KEEP.has(key)), given)) return;
  } finally {
    COORD_SENDING.delete(key);
  }
  COORD_ANSWERED.set(key, { text: answer.trim(), after: POLL_SEQ });
  COORD_OWN.delete(key);
  COORD_KEEP.delete(key);
  // On to the next question still waiting.
  COORD_TAB = null;
  renderCoordView();
  renderCoordinator();
  renderMergeQueue();
}

async function sendCoordMessage() {
  const box = el("cv-msg");
  if (box && box.holdFor(document.querySelector("[data-coact=send]"), sendCoordMessage)) return;
  if (!box || !box.value.trim() || COORD_SENDING.has(COORD_MSG)) return;
  const taken = box.value;
  COORD_SENDING.add(COORD_MSG);
  try {
    // A file added while the board answered shows only as a space in the value.
    if (await tellCoordinator(taken.trim()) && box.value === taken) {
      box.value = "";
      coordFitBox();
    }
  } finally {
    COORD_SENDING.delete(COORD_MSG);
  }
}

/* Sizes the message box to its text, up to a third of the view's height. */
function coordFitBox() {
  const host = el("pv-coord");
  if (host && host.clientHeight) growBox(el("cv-msg"), host.clientHeight / 3);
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

/* Where the question with `key` stands now, or -1. A new report can move or drop a question
   while a file is on its way. */
const coordAskIndex = key => (((coordState() || {}).report || {}).needs_you || []).findIndex(n => coordKey(n) === key);

/* Opens the tab of the question at `index`. */
function openCoordAsk(index) {
  const need = (((coordState() || {}).report || {}).needs_you || [])[index];
  if (need) openCoordTab(coordKey(need));
}

function openCoordTab(key) {
  // The next tab takes this one's field away, and a file on its way with it.
  if (awaitsFiles(document.querySelector("#pv-coord [data-coown]"), () => openCoordTab(key)) || coordAskIndex(key) < 0) return;
  COORD_TAB = key;
  renderCoordView();
}

/* Sends the own answer in `field` once its files have landed. */
function sendCoordOwn(field) {
  if (awaitsFiles(field, () => sendCoordOwn(field))) return;
  answerCoordinator(coordAskIndex(field.dataset.keep), field.value);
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
  else if (act === "merge") {
    if (!(ev.detail > 1)) mergeFromCoordinator(b.dataset.pr);
  }
  else if (act === "answer") {
    const need = (((coordState() || {}).report || {}).needs_you || [])[+b.dataset.q];
    if (need) answerCoordinator(+b.dataset.q, need.options[+b.dataset.opt] || "");
  } else if (act === "tab") openCoordAsk(+b.dataset.q);
  else if (act === "keep") {
    const need = (((coordState() || {}).report || {}).needs_you || [])[+b.dataset.q];
    if (!need) return;
    const key = coordKey(need);
    if (!COORD_KEEP.delete(key)) COORD_KEEP.add(key);
    renderCoordView();
  } else if (act === "fold") {
    const at = +b.dataset.at;
    COORD_FOLD.set(at, !b.classList.contains("open"));
    renderCoordView();
  }
});

document.addEventListener("input", ev => {
  const t = ev.target;
  if (!t.closest || !t.closest("#pv-coord")) return;
  if (t.id === "cv-msg") { coordFitBox(); return; }
  if (t.dataset.coown == null || coordAskIndex(t.dataset.keep) < 0) return;
  // Stays on the question being answered when a new one arrives.
  COORD_TAB = t.dataset.keep;
  COORD_OWN.set(COORD_TAB, t.value);
});

window.addEventListener("resize", coordFitBox);

/* Number keys pick an answer to the open question, `o` goes to its own words, and the left
   and right arrows move between questions. Enter sends own words and the message box, where
   Shift with Enter starts a new line. */
function coordKeydown(ev) {
  const host = el("pv-coord"), t = ev.target;
  if (!host || !t || host.hidden || frontView() !== "prview" || !el("askdim").hidden || !el("pairdim").hidden) return;
  // Safari gives the Enter that ends an IME composition only by its key code, 229.
  if (ev.isComposing || ev.keyCode === 229) return;
  if (t.dataset && t.dataset.coown != null && ev.key === "Enter" && !ev.shiftKey) {
    ev.preventDefault();
    sendCoordOwn(t);
    return;
  }
  if (t.id === "cv-msg" && ev.key === "Enter" && !ev.shiftKey) {
    ev.preventDefault();
    // Pressed again while files are on their way, the button calls the wait off. Enter does not.
    if (!t.held) sendCoordMessage();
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
  } else if (ev.key === "ArrowLeft" || ev.key === "ArrowRight") {
    ev.preventDefault();
    const c = coordState(), places = coordShown(c).map(n => c.report.needs_you.indexOf(n));
    openCoordAsk(places[places.indexOf(+card.dataset.q) + (ev.key === "ArrowRight" ? 1 : -1)]);
  }
}
document.addEventListener("keydown", coordKeydown);
