"use strict";

// The log is a reading of the board's existing Chat conversation. Use the same
// message boundaries as the agent view, including a question sent mid-turn.
function askExchanges(m) {
  const rows = [];
  for (const t of m.turns) {
    const mine = agentMine(t);
    if (!mine.length) continue;
    const items = agentTurnItems(t, m);
    mine.forEach((msg, i) => {
      const end = mine[i + 1] ? items.indexOf(mine[i + 1]) : items.length;
      const said = agentAnswer(items, items.indexOf(msg) + 1, end)?.text || "";
      // A failed turn's last words can be its error, which the status already says.
      const answer = t.error && said.trim() === t.error ? "" : said;
      const stopped = agentStoppedShort(t) || (t.status === "running" ? "Thinking…" : "");
      // The turn's status belongs to its last question and to any question left unanswered.
      const status = i === mine.length - 1 || !answer ? stopped : "";
      rows.push({ id: JSON.stringify([t.id, i]), question: msg.text, at: msg.at, answer, status });
    });
  }
  return rows.reverse();
}

function askWorkPrompt(row) {
  return `Turn this idea into a change.\n\nQuestion\n${row.question}\n\nAnswer from Chat\n${row.answer}`;
}

function askRow(row, open) {
  const key = esc(row.id);
  return `<article class="askentry" data-exchange="${key}">
    <button class="askquestion" data-ask="toggle" aria-expanded="${open}">
      <span class="askchev" aria-hidden="true">›</span><span>${esc(row.question)}</span>
      <span class="asktime">${row.at ? agentStamp(row.at) : ""}</span>
    </button>${open ? `<div class="askreply">
      ${row.answer ? prMarkdown(row.answer) : ""}
      ${row.status || !row.answer ? `<p class="t-mut">${esc(row.status || "No reply recorded.")}</p>` : ""}
      <div class="askactions"><button class="btn" data-ask="follow">Follow up →</button>
        ${row.answer && !row.status ? '<button class="btn primary" data-ask="work">Turn into a task →</button>' : ""}</div>
    </div>` : ""}</article>`;
}

// Drafts remain on this page. Esc, opening the full log and switching tabs all
// leave the same question available. A fresh chat discards its reply target.
let ASK_DRAFT = "";
let ASK_REPLY = null;
let ASK_FOCUS = null;
let QUICK_ASK = null;

class AskPane {
  constructor(host, quick) {
    this.host = host;
    this.quick = quick;
    this.rows = [];
    this.selected = quick ? null : ASK_FOCUS;
    this.recent = false;
    this.loading = quick;
    host.scrollTop = 0;
    host.innerHTML = `<div class="askinner">
      <div class="askhead"><h2>${quick ? "Quick chat" : "What’s on your mind?"}</h2>
        ${quick ? `<button class="btn" data-ask="recent">Recent</button>
          <button class="btn" data-ask="expand">Open in Chat</button>` :
          `<button class="btn" data-ask="session">Full session</button>`}
        <button class="askclose" data-ask="close" aria-label="Close Chat">×</button>
      </div>
      ${quick ? "" : '<p class="askhint">Explore an idea here. Nothing goes to Tasks until you send it there.</p>'}
      <div class="askbox">
        <button class="asktarget" data-ask="clear" hidden></button>
        <textarea rows="${quick ? 1 : 2}" aria-label="Question" placeholder="Ask a quick question…"></textarea>
        <div class="askactions"><span class="askrepo">${esc(STATE?.project?.name || "")}</span>
          <span class="askhint">Enter to send</span>
          <button class="btn primary" data-ask="send" aria-label="Send question"><svg viewBox="0 0 20 20"
            aria-hidden="true"><path d="M10 17V3M4 9l6-6 6 6"/></svg></button>
        </div>
      </div>
      <div class="asknotice" role="status"></div>
      <div class="askhistory"></div>
    </div>`;
    this.field = host.querySelector("textarea");
    this.history = host.querySelector(".askhistory");
    this.notice = host.querySelector(".asknotice");
    this.sendButton = host.querySelector('[data-ask="send"]');
    this.restoreDraft();
    this.field.oninput = () => { ASK_DRAFT = this.field.value; };
    host.onclick = ev => {
      const action = ev.target.closest("[data-ask]")?.dataset.ask;
      if (!action) {
        if (quick && ev.target.closest("a")) closeQuickAsk();
        return;
      }
      const id = ev.target.closest("[data-exchange]")?.dataset.exchange;
      this.act(action, this.rows.find(r => r.id === id));
    };
    host.onkeydown = ev => {
      if (ev.isComposing || ev.keyCode === 229) return;
      if (quick) {
        ev.stopPropagation();
        if (shortcutIs("close", ev) || shortcutIs("ask", ev)) {
          ev.preventDefault();
          closeQuickAsk();
          return;
        }
      }
      if (ev.target === this.field && ev.key === "Enter" && !ev.shiftKey) {
        ev.preventDefault();
        this.send();
      }
    };
  }

  get mounted() {
    return this.quick ? QUICK_ASK === this : AGENT_VIEW?.askPane === this;
  }

  restoreDraft() {
    this.field.value = ASK_DRAFT;
    const tag = this.host.querySelector(".asktarget");
    tag.hidden = !ASK_REPLY;
    tag.textContent = ASK_REPLY ? `Following up on “${ASK_REPLY}”  ×` : "";
    this.field.placeholder = ASK_REPLY ? "Ask a follow-up…" : "Ask a quick question…";
  }

  update(m) {
    this.model = m;
    this.rows = askExchanges(m);
    const pending = agentPending(m).length;
    const busy = AGENT_BUSY.has(m.state) || this.sending;
    this.sendButton.disabled = !!(this.loading || pending || busy || this.unavailable);
    this.notice.textContent = this.unavailable || this.error || (this.loading ? "Opening Chat…"
      : pending ? "Open in Chat to answer the pending request."
      : busy ? "Thinking…" : "");
    this.host.querySelector(".askbox").hidden = !!(pending || this.unavailable);
    this.drawHistory();
  }

  drawHistory() {
    const rows = this.rows;
    const selected = this.selected === null ? rows[0]?.id : this.selected;
    const visible = this.quick && !this.recent ? rows.filter(r => r.id === selected) : rows;
    const label = visible.length && (!this.quick || this.recent) ? '<h3>Recent questions</h3>' : "";
    const html = label + visible.map(row => askRow(row, row.id === selected)).join("");
    if (html !== this.last) {
      this.history.innerHTML = html;
      this.last = html;
    }
  }

  async act(action, row) {
    if (action === "send") return this.send();
    if (action === "close") return this.quick ? closeQuickAsk() : closePRView();
    if (action === "session") return showAskSession(true);
    if (action === "expand") {
      ASK_FOCUS = this.selected;
      closeQuickAsk();
      if (AGENT_VIEW?.askPane && frontView() === "prview") {
        AGENT_VIEW.askPane.selected = ASK_FOCUS;
        showAskSession(false);
      } else openAsk(false);
      return;
    }
    if (action === "recent") {
      this.recent = !this.recent;
      this.host.querySelector('[data-ask="recent"]').textContent = this.recent ? "Back" : "Recent";
      this.drawHistory();
    }
    if (action === "toggle" && row) {
      const open = this.selected === null ? this.rows[0]?.id : this.selected;
      this.selected = open === row.id ? "" : row.id;
      this.drawHistory();
      this.history.querySelector('[aria-expanded="true"]')?.scrollIntoView({ block: "nearest" });
    }
    if (action === "clear" || (action === "follow" && row)) {
      ASK_REPLY = row ? row.question.slice(0, 180) : null;
      this.restoreDraft();
      this.field.focus();
    }
    if (action === "work" && row && row.answer && !row.status) {
      if (this.quick) closeQuickAsk();
      const box = el("todo-prompt");
      const prompt = askWorkPrompt(row);
      if (box.value.trim() && box.value !== prompt &&
          !await askConfirm("Replace your unsaved task prompt with this question and answer?", { ok: "Replace" })) return;
      todoAction("open");
      box.value = prompt;
      renderCompose();
      box.focus();
      box.setSelectionRange(0, 0);
    }
  }

  async send() {
    const draft = this.field.value.trim();
    if (!draft || this.sendButton.disabled) return;
    const text = ASK_REPLY ? `Following up on “${ASK_REPLY}”\n\n${draft}` : draft;
    const session = sessionNames().ask;
    this.sending = true;
    this.host.scrollTop = this.history.scrollTop = 0;
    this.error = "";
    this.selected = null;
    this.update(this.model);
    try {
      if (FIXTURE) askFixtureSend(text);
      else await postAgentCommand(session, { command: "send", text });
      if (ASK_DRAFT.trim() === draft) {
        ASK_DRAFT = "";
        ASK_REPLY = null;
        QUICK_ASK?.restoreDraft();
        AGENT_VIEW?.askPane?.restoreDraft();
      }
    } catch (err) {
      this.error = err.message;
      if (!this.mounted) toast(this.error, null, true);
    } finally {
      this.sending = false;
      if (this.mounted) this.update(this.model);
    }
  }
}

// The agent view still owns the live session, including approvals and all
// session controls. A pending request must never be hidden by the reading view.
function showAskSession(full) {
  const pane = AGENT_VIEW?.askPane;
  if (!pane) return;
  pane.full = full;
  renderAskLog(AGENT_VIEW);
  if (!pane.host.hidden) {
    pane.restoreDraft();
    pane.field.focus();
  }
}

function renderAskLog(v) {
  const pane = v.askPane;
  if (!pane) return;
  const pending = agentPending(v.m).length > 0;
  pane.host.hidden = !!pane.full || pending;
  el("ask-return").hidden = !pane.full || pending;
  if (!pane.host.hidden) pane.update(v.m);
  if (QUICK_ASK?.shared === v) QUICK_ASK.update(v.m);
}

function closeQuickAsk() {
  const pane = QUICK_ASK;
  if (!pane) return;
  QUICK_ASK = null;
  pane.stream?.close();
  clearTimeout(pane.batch);
  pane.host.close();
  pane.host.onclick = pane.host.onkeydown = pane.host.oncancel = null;
  pane.host.innerHTML = "";
  if (AGENT_VIEW?.askPane) AGENT_VIEW.askPane.restoreDraft();
}

// Opening a popup must not replace the PR's terminal, driver or view history.
// When Chat itself is mounted it can supply the events without another stream.
async function openQuickAsk() {
  if (QUICK_ASK || !STATE || !el("askdim").hidden || !el("compose").hidden) return;
  const host = el("ask-popup");
  const pane = QUICK_ASK = new AskPane(host, true);
  host.oncancel = ev => { ev.preventDefault(); closeQuickAsk(); };
  host.showModal();
  pane.field.focus();
  pane.update(agentFold([]));
  if (AGENT_VIEW?.askPane) {
    pane.shared = AGENT_VIEW;
    pane.loading = false;
    pane.update(AGENT_VIEW.m);
    return;
  }
  try {
    const info = await requestBoardSession(`${API}ask`, false);
    if (QUICK_ASK !== pane) return;
    noteSessionView(info.session, info);
    if (info.view !== "agent") {
      pane.unavailable = "Chat is running in a terminal. Open in Chat and choose Agent in the top bar for quick questions.";
      pane.update(pane.model);
      return;
    }
    if (FIXTURE) {
      pane.loading = false;
      pane.update(agentFold(ASK_FIXTURE));
      return;
    }
    pane.session = info.session;
    pane.events = [];
    followQuickAsk(pane);
  } catch (err) {
    if (QUICK_ASK !== pane) return;
    pane.unavailable = err.message;
    pane.update(pane.model);
  }
}

/* Follows Ask for the popup from the last event it holds, so a paused stream resumes where it stopped. */
function followQuickAsk(pane) {
  if (streamsPaused()) return;
  const { events } = pane;
  const stream = pane.stream = new EventSource(
    `${API}agent?session=${encodeURIComponent(pane.session)}&after=${events.at(-1)?.seq || 0}`);
  const current = () => QUICK_ASK === pane && pane.stream === stream;
  const draw = () => {
    pane.batch = null;
    if (QUICK_ASK === pane) pane.update(agentFold(events));
  };
  stream.onmessage = ev => {
    if (!current()) return;
    let event;
    try { event = JSON.parse(ev.data); } catch { return; }
    if (event.seq > (events.at(-1)?.seq || 0)) events.push(event);
    if (!pane.loading && !pane.batch) pane.batch = setTimeout(draw, 30);
  };
  stream.addEventListener("ready", () => {
    if (!current()) return;
    pane.loading = false;
    pane.error = "";
    draw();
  });
  stream.onerror = () => {
    if (!current()) return;
    pane.loading = true;
    pane.error = "Reconnecting…";
    pane.update(pane.model);
    // The browser reconnects by itself unless it closed the stream.
    if (stream.readyState === EventSource.CLOSED) {
      setTimeout(() => { if (current()) followQuickAsk(pane); }, AGENT_RETRY_MS);
    }
  };
}
