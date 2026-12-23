"use strict";

// Keep the agent view’s message boundaries, including questions sent mid-turn.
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

function askRow(row) {
  return `<article class="askentry" data-exchange="${esc(row.id)}">
    <div class="askmine">${chipPaths(esc(row.question), true)}</div>
    <div class="askreply">
      <div class="askwho">Chat ${row.at ? `<span>${agentStamp(row.at)}</span>` : ""}</div>
      ${row.answer ? mdBlocks(row.answer) : ""}
      ${row.status || !row.answer ? `<p class="t-mut">${esc(row.status || "No reply recorded.")}</p>` : ""}
      ${row.answer && !row.status ? `<div class="askactions"><button class="btn" data-ask="copy">Copy</button>
        <button class="btn" data-ask="work">Turn into a task →</button></div>` : ""}
    </div></article>`;
}

let ASK_TAB = null;
let QUICK_ASK = null;
const ASK_DRAFT_KEY = "board.askdrafts";
// Drafts the browser's storage does not hold, by `repoKey` of their session: a model picked for
// an empty box, text that could not be stored, or text a file landed in beside another draft.
const ASK_DRAFTS = new Map();
// The text and model this tab last showed or kept for each question, by the same key. A stored
// draft that differs comes from another tab. The model is undefined until one is picked.
const ASK_SYNCED = new Map();
// The message being sent for each question, by the same key: the `text` its draft holds until the
// answer, and the `files` in that text which landed too late to be sent.
const ASK_SENDING = new Map();

/* Returns what the box of `session` holds unsent and the model picked for it. Storage is read
   each time, since another tab can send or replace the draft. */
function askDraft(session) {
  const id = repoKey(session), own = ASK_DRAFTS.get(id);
  return own?.text.trim() ? own : storedIn(ASK_DRAFT_KEY)[id] || own;
}

/* Keeps `draft` as what the box of `session` holds, or forgets that when none is given. An empty
   box leaves a draft that another tab stored. `before` is given when a file landed in the box: the
   text it held until then. A stored draft with other text was written elsewhere and stays. */
function keepAskDraft(session, draft = null, before = null) {
  const id = repoKey(session), drafts = storedIn(ASK_DRAFT_KEY);
  const text = draft?.text || "", shown = ASK_SYNCED.get(id);
  if (draft) ASK_DRAFTS.set(id, draft); else ASK_DRAFTS.delete(id);
  ASK_SYNCED.set(id, { text, model: draft?.model });
  if (draft && !text.trim() && drafts[id] && drafts[id].text !== shown?.text) return;
  if (before !== null && drafts[id] && drafts[id].text.trim() !== before.trim()) return;
  delete drafts[id];
  if (text.trim()) drafts[id] = draft;
  // The latest draft goes last, so the ones dropped first are the longest untouched.
  const kept = Object.fromEntries(Object.entries(drafts).slice(-AGENT_DRAFT_MAX));
  try {
    localStorage.setItem(ASK_DRAFT_KEY, JSON.stringify(kept));
    if (text.trim()) ASK_DRAFTS.delete(id);
  } catch (e) { /* forgotten on reload */ }
}

/* Adds `files`, the text of each file that landed, to the draft of `session`. */
function joinAskDraft(session, files) {
  const draft = askDraft(session);
  keepAskDraft(session, { text: [(draft?.text || "").trim(), ...files].filter(Boolean).join(" "), model: draft?.model });
}

/* Forgets the draft of `session` once `text` is sent. Newer text in this tab, or a draft another
   tab stored, stays. So do `files`, which are part of `text` but landed too late to be sent. */
function dropSentAskDraft(session, text, files = []) {
  const id = repoKey(session), drafts = storedIn(ASK_DRAFT_KEY);
  const sent = draft => draft?.text.trim() === text;
  const own = sent(ASK_DRAFTS.get(id)), stored = sent(drafts[id]);
  if (own) ASK_DRAFTS.delete(id);
  if (sent(ASK_SYNCED.get(id))) ASK_SYNCED.set(id, { text: "" });
  if (stored) {
    delete drafts[id];
    try { localStorage.setItem(ASK_DRAFT_KEY, JSON.stringify(drafts)); } catch (e) { /* it comes back on reload */ }
  }
  if (files.length && (own || stored)) joinAskDraft(session, files);
}

const askNew = () => `${sessionNames().ask}-new`;

function isAskSession(name) {
  const base = sessionNames().ask;
  return !!base && !!name && (name === base || name === askNew()
    || (name.startsWith(`${base}-`) && /^[0-9a-f]{12}$/.test(name.slice(base.length + 1))));
}

async function askRequest(action, data = {}) {
  if (FIXTURE) return askFixture(action, data);
  const res = await fetch(`${API}ask`, {
    method: "POST", headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ action, ...data }),
  }).catch(err => { throw new Error(`the board could not reach the session: ${err}`); });
  const body = await res.json().catch(() => ({}));
  if (!res.ok || !body.ok) throw new Error(body.error || `Cannot ${action} questions (${res.status})`);
  return body;
}

// Reading history never launches a driver. Only a sent message needs one.
async function openAsk(fresh, hash = "", requested = "") {
  const opening = ++BOARD_OPEN;
  const wanted = () => opening === BOARD_OPEN && (!hash || (location.hash === `#${hash}` && !shownHash()));
  try {
    const { questions } = await askRequest("list");
    if (!wanted()) return;
    const session = requested || (!fresh && questions.find(q => q.session !== sessionNames().ask)?.session) || askNew();
    openWorkSession(questions.some(q => q.session === session) ? session : askNew(), questions);
  } catch (err) {
    toast(err.message, null, true);
    if (hash && wanted()) leaveView(hash);
  }
}

function askDelete(session) {
  return `<button class="askdelete" data-ask="delete" data-session="${esc(session)}"
    aria-label="Delete question" title="Delete question">${BIN_GLYPH}</button>`;
}

function askList(questions, session, quick) {
  let group = "";
  return questions.map(q => {
    const day = recentDay(q.at) || "Earlier";
    const heading = group === day ? "" : `<h3>${day}</h3>`;
    group = day;
    const active = q.session === session;
    const state = AGENT_BUSY.has(q.state) || q.state === "starting" ? '<b class="askrunning">Thinking…</b>'
      : q.replies ? agentCount(q.replies, "1 reply", "# replies") : "No reply";
    const label = modelName(q.model) || AGENT_SPECS[q.agent]?.name || "";
    return `${heading}<div class="askitem${active ? " selected" : ""}">
      <button data-ask="select" data-session="${esc(q.session)}" aria-current="${active}">
        <strong>${esc(promptWords(q.title))}</strong>
        <span>${label ? `${esc(label)} · ` : ""}${state} · ${ageSpan(q.at, "", true)}</span>
      </button>${quick ? "" : askDelete(q.session)}</div>`;
  }).join("");
}

class AskPane {
  constructor(host, quick) {
    this.host = host;
    this.quick = quick;
    this.questions = [];
    this.rows = [];
    this.searchId = this.readId = 0;
    host.innerHTML = `<div class="askinner">
      <aside class="askside">
        <div class="askhead"><h2>Questions</h2><button class="btn primary" data-ask="new">＋ New question</button></div>
        <button class="btn askback" data-ask="recent">‹ Back to conversation</button>
        <input type="search" class="logfilter" aria-label="Search questions and answers" placeholder="Search questions and answers">
        <div class="askthreads"></div>
      </aside>
      <div class="askmain">
        <div class="askhead">
          <button class="btn askrecent" data-ask="recent">Questions</button>
          <h2>${quick ? "Quick chat" : esc(STATE?.project?.name || "Chat")}</h2>
          <span class="askscope" title="Chat can read project files, attachments and board status, and search the public web. Changes require a task.">${SHIELD_SVG} Read only</span>
          ${quick ? '<button class="btn" data-ask="expand">Open in Chat ↗</button>' : '<span class="askremove"></span>'}
          <button class="askclose" data-ask="close" aria-label="Close Chat">×</button>
        </div>
        <div class="askhistory" tabindex="0" aria-label="Conversation"></div>
        <div class="asknotice" role="status"></div>
        <div class="askbox">
          <prompt-field data-upload-only placeholder="Ask a question…"></prompt-field>
          <div class="askactions">
            <button class="attachbtn" data-ask="attach" title="Attach files" aria-label="Attach files">${CLIP_SVG}</button>
            <label class="composechip"><select aria-label="Model"></select></label>
            <span class="askhint">Shift + Enter for a new line</span>
            <button class="btn" data-ask="stop" hidden>Stop</button>
            <button class="btn primary" data-ask="send">Ask ↑</button>
          </div>
        </div>
      </div>
    </div>`;
    const find = s => host.querySelector(s);
    this.field = find("prompt-field");
    this.history = find(".askhistory");
    this.notice = find(".asknotice");
    this.select = find("select");
    this.search = find("input");
    this.sendButton = find('[data-ask="send"]');
    this.stopButton = find('[data-ask="stop"]');
    this.field.oninput = ev => {
      if (!ev?.landed) { this.keep(); return; }
      this.landed ||= { before: this.held, files: [] };
      this.landed.files.push(ev.landed);
      this.held = this.field.value;
      this.refreshDraft();
    };
    this.select.onchange = () => this.keep(this.select.value);
    this.search.oninput = () => {
      clearTimeout(this.debounce);
      this.searchId++;
      this.debounce = setTimeout(() => this.refresh(), 160);
    };
    host.onclick = ev => {
      const b = ev.target.closest("[data-ask]");
      if (!b) {
        if (quick && ev.target.closest("a")) closeQuickAsk();
        return;
      }
      const id = b.closest("[data-exchange]")?.dataset.exchange;
      this.act(b.dataset.ask, this.rows.find(r => r.id === id), b.dataset.session)
        .catch(err => toast(err.message, null, true));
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
        if (!this.field.held) this.send();
      }
    };
  }

  get mounted() { return (this.quick ? QUICK_ASK : ASK_TAB) === this; }

  /* Shows question `key` with its draft. The box also takes the files `chips` names, which were
     added to the box this question was sent from. */
  show(key, questions, chips = []) {
    this.pause();
    // Set once the stream was cut, when a whole reply from another tab can have been missed.
    this.cut = false;
    this.keepLanded();
    this.key = key;
    this.session = key === askNew() ? "" : key;
    this.archive = key === sessionNames().ask;
    this.error = "";
    this.events = [];
    this.model = null;
    this.last = null;
    this.search.value = "";
    this.searchId++;
    this.host.classList.remove("recent");
    this.host.querySelector(".askrecent").setAttribute("aria-expanded", "false");
    this.questions = questions;
    this.drawList(questions);
    this.fillDraft(chips);
    this.field.setAttribute("placeholder", this.session ? "Ask a follow-up…" : "Ask a question, paste a log or drop a file…");
    this.sendButton.textContent = this.session ? "Reply ↑" : "Ask ↑";
    this.field.setAttribute("aria-label", this.session ? "Follow up in this conversation" : "New question");
    if (!this.quick) this.host.querySelector(".askremove").innerHTML = this.session ? askDelete(key) : "";
    this.loading = !!this.session && !FIXTURE;
    this.update(agentFold(FIXTURE ? askFixtureEvents(key) : []));
    this.resume();
    if (!this.archive) this.field.focus();
    else this.history.focus();
  }

  /* The model picked for this question, else the conversation's own or the Chat default. */
  wantedModel() {
    const picked = ASK_SYNCED.get(repoKey(this.key))?.model ?? this.questions.find(q => q.session === this.key)?.model;
    return picked ?? (this.session ? "" : personalValues()["job_chat-question"] || "");
  }

  /* Selects `wantedModel` once it changed. An unchanged list stays as it is, since redrawing would
     close it while open. */
  followModel() {
    if (!this.sending && this.select.value !== this.wantedModel()) this.pickModel(this.wantedModel());
  }

  /* Writes `text` and the files `chips` names in the box. `held` is what the box last held. */
  write(text, chips) {
    writeFieldText(this.field, text, chips);
    this.held = this.field.value;
    this.landed = null;
  }

  /* Keeps what the box holds as the draft. A draft holds a model only once the reader picks one,
     so typing never pins the default. `before` is as for `keepAskDraft`. */
  keep(model = ASK_SYNCED.get(repoKey(this.key))?.model, before = null) {
    this.held = this.field.value;
    this.landed = null;
    keepAskDraft(this.key, { text: this.held, model }, before);
  }

  /* Keeps the text as it is with the files in `landed`. They landed while the box could not
     follow a newer draft: `files` is the text of each, and `before` the box's text without them.
     Files kept beside a text that is being sent are noted in `ASK_SENDING`. */
  keepLanded() {
    if (!this.landed) return;
    const { before, files } = this.landed, sending = ASK_SENDING.get(repoKey(this.key));
    this.keep(undefined, before);
    if (before.trim() !== sending?.text) return;
    sending.text = this.held.trim();
    sending.files.push(...files);
  }

  /* Empties the box when it still holds `text`, which was sent. A file not in the text yet stays. */
  clearSent(text) {
    if (this.field.value.trim() !== text) return;
    this.field.release();
    this.write("");
  }

  /* Puts the question's draft and its model in the box, with the files `chips` names. */
  fillDraft(chips = []) {
    const saved = askDraft(this.key);
    ASK_SYNCED.set(repoKey(this.key), { text: saved?.text || "", model: saved?.model });
    this.pickModel(this.wantedModel());
    this.field.release();
    this.write(saved?.text || "", chips);
  }

  /* Picks model `id` in the list, which offers it even when the board no longer does. */
  pickModel(id) {
    const choices = boardModels().filter(m => m.agent === "claude");
    if (id && !choices.some(m => m.id === id)) choices.push({ id, label: modelName(id), agent: "claude" });
    this.select.innerHTML = modelOptions(id, "Claude default", choices);
    this.select.value = id;
  }

  /* Shows the draft the popup or another tab stored, or empties the box when it was sent there.
     The box keeps its files: one that landed joins the draft. Text not kept yet stays, and so does
     text that is being sent or waits for a file to be sent. */
  refreshDraft() {
    if (this.sending || this.field.held || this.field.value !== this.held) return;
    // The popup may be typed in, so a box under it on the same question follows once it closes.
    if (this !== QUICK_ASK && this.key === QUICK_ASK?.key) return;
    const synced = ASK_SYNCED.get(repoKey(this.key)), draft = askDraft(this.key), text = (draft?.text || "").trim();
    if (this.landed) {
      if (text === this.landed.before.trim()) { this.keepLanded(); return; }
      joinAskDraft(this.key, this.landed.files);
    } else if (text === this.held.trim() && (!draft || draft.model === synced?.model)) return;
    this.fillDraft(unfinishedChips(this.field));
  }

  drawList(items) {
    this.visibleQuestions = items;
    this.watchReplies();
    this.host.querySelector(".askthreads").innerHTML = askList(items, this.key, this.quick)
      || `<p class="t-mut">${this.search.value ? "No questions match." : "Your questions will appear here."}</p>`;
  }

  watchReplies() {
    clearTimeout(this.poll);
    if (!FIXTURE && !streamsPaused() && this.visibleQuestions.some(q => q.session !== this.session
        && (q.state === "starting" || AGENT_BUSY.has(q.state)))) {
      this.poll = setTimeout(() => this.refresh(), 3000);
    }
  }

  /* Reads every question, and selects the model this conversation runs on by now. */
  async readQuestions() {
    const id = ++this.readId, before = this.questions;
    const { questions } = await askRequest("list");
    // A reply sent since then brought a newer list, with the model it was sent with.
    if (this.mounted && id === this.readId && this.questions === before) {
      this.questions = questions;
      this.followModel();
    }
    return questions;
  }

  /* Lists the questions the search finds. `replied` also reads the ones it leaves out, since this
     conversation can be among them. */
  async refresh(replied = false) {
    const id = ++this.searchId, query = this.search.value;
    try {
      const [all, found] = await Promise.all([
        replied || !query ? this.readQuestions() : null,
        query ? askRequest("list", { query }) : null,
      ]);
      if (this.mounted && id === this.searchId) this.drawList(found ? found.questions : all);
    } catch (err) {
      if (this.mounted && id === this.searchId) this.notice.textContent = err.message;
    }
  }

  update(m) {
    const wasBusy = this.model && (AGENT_BUSY.has(this.model.state) || this.model.state === "starting");
    this.model = m;
    this.rows = askExchanges(m);
    const busy = AGENT_BUSY.has(m.state) || m.state === "starting";
    if (wasBusy && !busy && !this.loading) this.refresh(true);
    this.sendButton.disabled = !!(this.loading || busy || this.sending);
    this.sendButton.hidden = busy;
    this.stopButton.hidden = !busy;
    this.select.disabled = !!(this.loading || this.sending || busy);
    this.host.querySelector(".askbox").hidden = this.archive;
    const failure = m.state === "exited" && [...m.notes, ...m.held].reverse().find(n => n.level === "error");
    this.notice.textContent = this.error || (this.archive ? "Earlier shared conversation · Read only"
      : this.loading ? "Opening question…" : failure?.text || (busy && !this.rows[0]?.status ? "Thinking…" : ""));
    const queued = m.queued.find(q => q.item == null);
    const html = !this.session ? `<div class="askempty"><h2>What’s on your mind?</h2>
      <p>Ask about your project, attach a file or search the web. Turn an answer into a task when you’re ready.</p></div>`
      : this.rows.slice().reverse().map(askRow).join("")
        + (queued && !this.rows.length ? `<div class="askmine">${esc(queued.text)}</div>` : "");
    if (html !== this.last) {
      const h = this.history, end = this.last == null || h.scrollHeight - h.clientHeight - h.scrollTop < 60;
      h.innerHTML = this.last = html;
      if (end) h.scrollTop = h.scrollHeight;
    }
  }

  async act(action, row, session) {
    if (action === "send") return this.send();
    if (action === "attach") return pickFiles(this.field);
    if (action === "stop") return askRequest("stop", { session: this.session });
    if (action === "copy") return copySelection(row.answer, "answer");
    if (action === "close") return this.quick ? closeQuickAsk() : closePRView();
    if (action === "recent") {
      const open = this.host.classList.toggle("recent");
      this.host.querySelector(".askrecent").setAttribute("aria-expanded", String(open));
      if (open) {
        this.search.focus();
        await this.refresh();
      }
      return;
    }
    if (action === "new" || action === "select") {
      const key = session || askNew();
      if (!this.quick) return openAsk(!session, "", key);
      return this.show(key, this.visibleQuestions);
    }
    if (action === "expand") {
      const key = this.key;
      closeQuickAsk();
      return openAsk(false, "", key);
    }
    if (action === "delete") {
      const q = this.questions.find(x => x.session === session) || this.visibleQuestions.find(x => x.session === session);
      if (!q) return;
      const label = promptWords(q.title).slice(0, 96);
      if (!await askConfirm(`Delete “${label}” and all its replies from Pullman? This stops any running answer. Provider history stays intact.`,
        { ok: "Delete question", danger: true })) return;
      await askRequest("delete", { session });
      keepAskDraft(session);
      if (!this.mounted) return;
      if (this.key === session) return openAsk(false);
      return this.refresh();
    }
    if (action === "work" && row?.answer && !row.status) {
      if (this.quick) closeQuickAsk();
      const box = el("todo-prompt");
      const prompt = askWorkPrompt(row);
      const unsent = unsentPrompt();
      if ((unfinishedFiles(box) || (unsent && unsent !== prompt.trim())) &&
          !await askConfirm("Replace your unsaved task prompt with this question and answer?", { ok: "Replace" })) return;
      // Set first, so the sheet opens on it and not on the draft it replaces.
      box.value = prompt;
      // Given up above, so the sheet must not offer it back.
      storeComposeDraft({ text: "" });
      // Not stored yet, even when an earlier draft had the same text.
      COMPOSE_SYNCED = COMPOSE_FILE_DRAFT = null;
      todoAction("open");
      box.focus();
      box.setSelectionRange(0, 0);
    }
  }

  async send() {
    if (this.archive || this.sendButton.disabled) return;
    if (this.field.holdFor(this.sendButton, () => this.send())) {
      // The wait was called off, or a file did not arrive.
      if (!this.field.held) this.refreshDraft();
      return;
    }
    const text = this.field.value.trim();
    if (!text) return;
    this.keepLanded();
    const key = this.key, opening = BOARD_OPEN;
    let taken = false;
    this.sending = true;
    const sending = { text, files: [] };
    ASK_SENDING.set(repoKey(key), sending);
    this.error = "";
    this.update(this.model);
    PROMPTS_HELD++;
    try {
      const { session, questions } = await askRequest("send", {
        session: this.session, text, model: this.select.value,
        files: [...this.field.querySelectorAll("[data-file]")].map(n => n.dataset.file).filter(Boolean),
      });
      taken = true;
      dropSentAskDraft(key, sending.text, sending.files);
      // The Chat tab and the popup can show the same question.
      for (const pane of [ASK_TAB, QUICK_ASK]) {
        if (!pane || pane === this || pane.key !== key || pane.sending) continue;
        pane.clearSent(text);
        pane.refreshDraft();
        // The conversation runs on the model just sent.
        pane.questions = questions;
        pane.pickModel(pane.wantedModel());
      }
      if (!this.mounted || this.key !== key) return;
      if (!this.session && (this.quick || opening === BOARD_OPEN)) {
        // A file added while this was sent goes along to the new conversation.
        const chips = unfinishedChips(this.field);
        if (this.landed) keepAskDraft(session, { text: this.landed.files.join(" ") });
        this.landed = null;
        if (this.quick) this.show(session, questions, chips);
        else openWorkSession(session, questions, chips);
      } else {
        this.clearSent(text);
        this.questions = questions;
        if (this.search.value) this.refresh();
        else this.drawList(questions);
        this.history.scrollTop = this.history.scrollHeight;
        if (FIXTURE) this.update(agentFold(askFixtureEvents(key)));
        // The reader opened something else meanwhile, such as the New task sheet over this chat.
        if (!this.session) toast("Your question was sent", () => openWorkSession(session, questions), false, "Open it");
      }
    } catch (err) {
      this.error = err.message;
      if (!this.mounted) toast(this.error, null, true);
    } finally {
      PROMPTS_HELD--;
      this.sending = false;
      ASK_SENDING.delete(repoKey(key));
      if (this.mounted) {
        this.update(this.model);
        // A refused text stays in the box, also over a draft another tab stored meanwhile.
        if (taken) this.refreshDraft(); else this.keepLanded();
      }
    }
  }

  pause() {
    this.cut = true;
    clearTimeout(this.poll);
    this.stream?.close();
    this.stream = null;
    clearTimeout(this.batch);
    this.batch = null;
  }

  resume() {
    this.watchReplies();
    if (!FIXTURE && this.session && !this.stream && !streamsPaused()) followAsk(this);
  }

  dispose() {
    this.pause();
    this.keepLanded();
    clearTimeout(this.debounce);
    this.host.onclick = this.host.onkeydown = null;
    this.host.innerHTML = "";
  }
}

function followChatDefault() {
  for (const pane of [ASK_TAB, QUICK_ASK]) pane?.followModel();
}

function mountAskTab(session, questions, chips) {
  const host = el("ask-log");
  host.hidden = false;
  ASK_TAB = new AskPane(host, false);
  ASK_TAB.show(session, questions, chips);
}

function closeAskTab() {
  if (!ASK_TAB) return;
  ASK_TAB.dispose();
  ASK_TAB.host.hidden = true;
  ASK_TAB = null;
}

function closeQuickAsk() {
  if (!QUICK_ASK) return;
  QUICK_ASK.host.close();
  QUICK_ASK.dispose();
  QUICK_ASK = null;
  if (ASK_TAB) {
    ASK_TAB.refreshDraft();
    ASK_TAB.pickModel(ASK_TAB.wantedModel());
    if (FIXTURE) ASK_TAB.update(agentFold(askFixtureEvents(ASK_TAB.key)));
    ASK_TAB.refresh();
  }
}

function refreshAskBoxes() {
  for (const pane of [ASK_TAB, QUICK_ASK]) pane?.refreshDraft();
}

function openQuickAsk() {
  if (QUICK_ASK || !STATE || !el("askdim").hidden || !el("compose").hidden) return;
  const host = el("ask-popup");
  QUICK_ASK = new AskPane(host, true);
  host.oncancel = ev => { ev.preventDefault(); closeQuickAsk(); };
  host.showModal();
  QUICK_ASK.show(askNew(), ASK_TAB?.questions || []);
}

/* Follows Ask from the last event it holds, so a paused stream resumes where it stopped. */
function followAsk(pane) {
  if (streamsPaused()) return;
  const { events } = pane;
  const stream = pane.stream = new EventSource(
    `${API}agent?session=${encodeURIComponent(pane.session)}&after=${events.at(-1)?.seq || 0}`);
  const current = () => pane.mounted && pane.stream === stream;
  const draw = () => {
    pane.batch = null;
    if (current()) pane.update(agentFold(events));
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
    if (!pane.cut) return;
    pane.cut = false;
    pane.refresh(true);
  });
  stream.onerror = () => {
    if (!current()) return;
    pane.cut = true;
    pane.loading = true;
    pane.error = "Reconnecting…";
    pane.update(pane.model);
    // The browser reconnects by itself unless it closed the stream.
    if (stream.readyState === EventSource.CLOSED) {
      setTimeout(() => { if (current()) followAsk(pane); }, AGENT_RETRY_MS);
    }
  };
}
