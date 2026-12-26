"use strict";

// ---------------------------------------------------------------------------
// Side questions: a pane beside a session that asks it without joining its conversation
// ---------------------------------------------------------------------------
/* The session's log holds each question and its answer as `aside` events, so the pane draws
   from the agent view's fold and every open page shows the same. The pane stands in for the
   side panel while it is open. */

// The sessions whose pane is open, and what is typed but not asked, by session.
const ASIDE_OPEN = new Set();
const ASIDE_DRAFTS = new Map();
// The thread New began in a session, until its first question is in the log.
const ASIDE_THREADS = new Map();
// The answers passed on to their session.
const ASIDE_SENT = new Set();
// The session a question is on its way to, before the log has it.
let ASIDE_ASKING = "";
const ASIDE_STARTERS = ["What are you doing right now?", "What is left to do?"];

const asideNewThread = () => `${Date.now().toString(36)}-${Math.random().toString(36).slice(2, 10)}`;

/* The mounted agent view when its session takes side questions, else null. */
function asideView() {
  const v = AGENT_VIEW;
  return v && v.spec.asides && v.pr && v.pr === PRVIEW ? v : null;
}

function asideThread(v) {
  const begun = ASIDE_THREADS.get(v.session);
  if (begun && !v.m.asides.some(a => a.thread === begun)) return begun;
  ASIDE_THREADS.delete(v.session);
  const last = v.m.asides[v.m.asides.length - 1];
  return last ? last.thread : asideNewThread();
}

/* The questions of the thread the pane shows. */
function asideRows(v) {
  const thread = asideThread(v);
  return v.m.asides.filter(a => a.thread === thread);
}

/* Why the session cannot be asked now, or "". */
function asideRefusal(v) {
  if (v.rest || v.m.state === "exited") return `${v.spec.name} is not running. Send it a message to start it, then ask here.`;
  if (v.m.state === "starting") return `${v.spec.name} is starting.`;
  if (!agentHostTakes(v, "aside")) return "This session runs older Pullman code. Restart it to ask here.";
  return "";
}

const asideUnanswered = row => row.answer == null && !row.error;
const asideWaits = v => ASIDE_ASKING === v.session || v.m.asides.some(asideUnanswered);

function asideRow(row) {
  const sent = ASIDE_SENT.has(row.id);
  const reply = row.answer != null
    ? `${mdBlocks(row.answer)}<div class="asideacts"><button class="rbtn tiny" data-aside="send" data-id="${esc(row.id)}"${sent ? " disabled" : ""}>${sent ? "Sent to the session" : "Send to session"}</button>
      <button class="rbtn tiny" data-aside="copy" data-id="${esc(row.id)}">Copy</button></div>`
    : row.error ? `<p class="asidebad">${esc(row.error)}</p>`
    : `<p class="asidewait"><i></i>Answering from what the session knows…</p>`;
  return `<article class="asiderow"><div class="asideq">${esc(row.question)}</div><div class="asidea">${reply}</div></article>`;
}

/* Draws the pane and its button, or hides both where nothing can be asked. */
function asideDraw() {
  const v = asideView(), pane = el("pv-aside"), button = el("aside-toggle"), open = !!v && ASIDE_OPEN.has(v.session);
  button.hidden = !v;
  button.setAttribute("aria-expanded", String(open));
  pane.hidden = !open;
  if (!open) return;
  const box = el("aside-in"), list = el("aside-list");
  if (pane.dataset.session !== v.session) {
    pane.dataset.session = v.session;
    box.value = ASIDE_DRAFTS.get(v.session) || "";
    list.innerHTML = "";
  }
  const rows = asideRows(v), refusal = asideRefusal(v), waits = asideWaits(v);
  // The session answers one question at a time, and New can put the open one out of sight.
  const elsewhere = v.m.asides.some(asideUnanswered) && !rows.some(asideUnanswered);
  // Follows a new question and its answer, unless the reader scrolled back up.
  const end = !list.firstChild || list.scrollHeight - list.clientHeight - list.scrollTop < 60;
  patchHTML(list, rows.map(asideRow).join("") || `<div class="asideempty"><b>Ask without interrupting</b>
    <p>${esc(v.spec.name)} answers from what this session already knows. It opens no files and runs nothing.</p>
    ${refusal ? "" : ASIDE_STARTERS.map(q => `<button class="rbtn tiny" data-aside="starter"${waits ? " disabled" : ""}>${esc(q)}</button>`).join("")}</div>`);
  if (end) list.scrollTop = list.scrollHeight;
  el("aside-new").hidden = !rows.length;
  el("aside-note").textContent = refusal || (elsewhere && "The question before is still being answered.")
    || (AGENT_BUSY.has(v.m.state) ? "Not in the session's context. It keeps working." : "Not in the session's context.");
  box.placeholder = rows.length ? "Ask a follow-up…" : "Ask about this session…";
  box.disabled = !!refusal;
  el("aside-go").disabled = !!refusal || waits;
  growBox(box, 160);
}

/* Opens or closes the pane. Returns whether there was one to open or close. */
function asideToggle(open) {
  const v = asideView();
  if (!v) return false;
  const next = open ?? !ASIDE_OPEN.has(v.session);
  if (next) ASIDE_OPEN.add(v.session); else ASIDE_OPEN.delete(v.session);
  asideDraw();
  el(next ? "aside-in" : "aside-toggle").focus();
  return true;
}

/* Closes an open pane, which shows the side panel again. Returns whether one was open. */
function asideClose() {
  return !el("pv-aside").hidden && asideToggle(false);
}

async function asideAsk(text) {
  const v = asideView(), question = String(text || "").trim();
  if (!v || !question || asideRefusal(v) || asideWaits(v)) return;
  const box = el("aside-in"), typed = box.value, thread = asideThread(v);
  ASIDE_ASKING = v.session;
  if (typed.trim() === question) {
    box.value = "";
    ASIDE_DRAFTS.delete(v.session);
  }
  asideDraw();
  const took = await agentCommand({ command: "aside", text: question, thread });
  ASIDE_ASKING = "";
  // A refused question goes back to its session, unless something else was typed meanwhile.
  if (!took && !ASIDE_DRAFTS.get(v.session)) {
    ASIDE_DRAFTS.set(v.session, question);
    if (el("pv-aside").dataset.session === v.session) box.value = question;
  }
  asideDraw();
}

/* What the session is told when the reader passes an answer on. It has seen neither part. */
const asideMessage = row => `I asked you this on the side, so it is not in our conversation yet. Please take it into account.\n\nMy question: ${row.question}\n\nYour answer: ${row.answer}`;

function asideAct(act, data = {}) {
  const v = asideView();
  if (!v) return;
  const row = v.m.asides.find(a => a.id === data.id);
  if (act === "ask") asideAsk(el("aside-in").value);
  else if (act === "close") asideToggle(false);
  else if (act === "new") {
    ASIDE_THREADS.set(v.session, asideNewThread());
    asideDraw();
    el("aside-in").focus();
  } else if (act === "copy" && row) copySelection(row.answer, "answer");
  else if (act === "send" && row && !ASIDE_SENT.has(row.id)) {
    ASIDE_SENT.add(row.id);
    agentSubmit(asideMessage(row)).then(took => {
      if (took) return;
      ASIDE_SENT.delete(row.id);
      asideDraw();
    });
    asideDraw();
  }
}

el("aside-toggle").addEventListener("click", () => asideToggle());
el("pv-aside").addEventListener("click", ev => {
  const button = ev.target.closest("[data-aside]");
  if (!button) return;
  if (button.dataset.aside === "starter") asideAsk(button.textContent);
  else asideAct(button.dataset.aside, button.dataset);
});
el("aside-in").addEventListener("input", ev => {
  const session = el("pv-aside").dataset.session;
  if (ev.target.value) ASIDE_DRAFTS.set(session, ev.target.value); else ASIDE_DRAFTS.delete(session);
  growBox(ev.target, 160);
});
el("pv-aside").addEventListener("keydown", ev => {
  if (ev.isComposing || ev.keyCode === 229) return;
  if (ev.key === "Escape") {
    // Kept from the page, where Escape would stop the session's turn.
    ev.preventDefault();
    ev.stopPropagation();
    asideToggle(false);
  } else if (ev.key === "Enter" && !ev.shiftKey && ev.target.id === "aside-in") {
    ev.preventDefault();
    asideAct("ask");
  }
});
