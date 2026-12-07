"use strict";

// ---------------------------------------------------------------------------
// Todo: saved work prompts, each startable as a work session

/* The card the compose sheet is editing, or null for a new one. Cleared on every
   path that closes the sheet, or the next New would overwrite the last card edited. */
let TODO_EDITING = null;

function boardModels() {
  return ((STATE && STATE.settings && STATE.settings.models) || []);
}

function modelName(id) {
  const found = boardModels().find(m => m.id === id);
  return found ? found.label : id;
}

// The empty value means the installed agent's default on the board and "the board's default"
// on a card. It is the first option in both.
function modelOptions(selected, emptyLabel) {
  const opts = [{ id: "", label: emptyLabel }].concat(boardModels());
  return opts.map(m =>
    `<option value="${esc(m.id)}"${m.id === (selected || "") ? " selected" : ""}>${esc(m.label)}</option>`
  ).join("");
}

// The board settings with a change in flight, so a poll does not undo the pick.
const BOARD_SETTING_BUSY = new Set();
// Set while a lane change is in flight, so a poll does not undo the pick.
let BOARD_LANES_BUSY = false;

// Rebuilt only when the markup changes, so a poll never shuts the open list.
function renderModels() {
  const boardSel = el("boardmodel");
  if (boardSel) {
    const current = (STATE && STATE.settings && STATE.settings.model) || "";
    const wanted = modelOptions(current,
      (STATE && STATE.settings && STATE.settings.default_model_label) || "Claude default");
    if (boardSel.innerHTML !== wanted) boardSel.innerHTML = wanted;
    // A touched dropdown keeps its own value, so the board's answer is written on.
    if (!BOARD_SETTING_BUSY.has("model") && boardSel.value !== current) boardSel.value = current;
  }
  const cardSel = el("todo-model");
  if (cardSel) {
    // Built around the current pick, so a poll mid-edit keeps it.
    const wanted = modelOptions(cardSel.value, "Board default");
    if (cardSel.innerHTML !== wanted) cardSel.innerHTML = wanted;
  }
}

/* Saves a board-wide dropdown's pick, then redraws it with `render`. Empty is
   sent as null, the setting's "no preference". */
async function setBoardSetting(key, value, render) {
  const previous = (STATE && STATE.settings && STATE.settings[key]) || "";
  BOARD_SETTING_BUSY.add(key);
  try {
    const res = await fetch("/api/settings", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ [key]: value || null }),
    });
    const body = await res.json().catch(() => ({}));
    if (res.ok && body.ok) {
      // Carried locally too, so polls before the next snapshot do not undo it.
      if (STATE && STATE.settings) STATE.settings[key] = value || null;
      toast(body.message || "saved",
        previous === value ? null : () => setBoardSetting(key, previous, render));
    } else {
      // A refusal changes nothing locally, so the sync below puts the dropdown back.
      toast(body.message || body.error || `the board refused this (${res.status})`, null, true);
    }
  } catch (err) {
    toast(`the board could not save that: ${err}`, null, true);
  }
  BOARD_SETTING_BUSY.delete(key);
  render();
  ETAG = null;
  poll();
}

function setBoardModel(value) {
  return setBoardSetting("model", value, renderModels);
}

/* The editor a worktree opens in, as `{id, label}`, or null when none is installed. */
function boardEditor() {
  const s = (STATE && STATE.settings) || {};
  return (s.editors || []).find(e => e.id === s.editor) || null;
}

// Hidden on a machine with no editor the board can open.
function renderEditor() {
  const sel = el("boardeditor");
  if (!sel) return;
  const s = (STATE && STATE.settings) || {};
  const editors = s.editors || [];
  sel.hidden = !editors.length;
  const wanted = editors.map(e =>
    `<option value="${esc(e.id)}"${e.id === s.editor ? " selected" : ""}>${esc(e.label)}</option>`
  ).join("");
  if (sel.innerHTML !== wanted) sel.innerHTML = wanted;
  if (!BOARD_SETTING_BUSY.has("editor") && s.editor && sel.value !== s.editor) sel.value = s.editor;
}

/* The build-lane picker. What each count leaves an agent comes from the board, so
   the pool's reserve policy lives in one place. */
function renderLanes() {
  const sel = el("boardlanes");
  if (!sel) return;
  const s = (STATE && STATE.settings) || {};
  if (!s.lanes_max) { sel.hidden = true; return; }
  sel.hidden = false;
  const opts = [];
  for (let n = s.lanes_min || 2; n <= s.lanes_max; n++) {
    opts.push(`<option value="${n}"${n === s.lanes ? " selected" : ""}>${n} lane${n === 1 ? "" : "s"}</option>`);
  }
  const wanted = opts.join("");
  if (sel.innerHTML !== wanted) sel.innerHTML = wanted;
  if (!BOARD_LANES_BUSY && Number(sel.value) !== s.lanes) sel.value = String(s.lanes);
  sel.title = `${s.lanes} of ${s.lanes_max} build lanes, ${s.lanes_agents} of them for agents`
    + " — lowering this stops what is building in the lanes it takes, newest first.";
}

/* The builds standing in the lanes a new count would take, read from the lanes
   panel so the two never disagree. */
function lanesInTheWay(wanted) {
  const s = (STATE && STATE.settings) || {};
  const data = (panel("lanes").data) || {};
  const agentsNow = s.lanes_agents || 0;
  const agentsThen = Math.max(1, wanted - (s.lanes - agentsNow));
  return (data.slots || []).filter(slot =>
    slot.n > agentsThen && slot.n <= agentsNow && slot.occupied && slot.alive !== false
    && !String(slot.label || "").startsWith("board: lane cap"));
}

let LANE_PENDING = null;

function openLaneDialog(wanted, running) {
  LANE_PENDING = { wanted, lanes: new Set() };
  el("lane-summary").textContent = `${wanted} lanes · ${running.length} building`;
  el("lane-list").innerHTML = running
    .sort((a, b) => (b.since || 0) - (a.since || 0))
    .map(slot => {
      const tree = String(slot.worktree || "").split("/").pop() || "?";
      return `<label class="lanerow"><input type="checkbox" data-lane-pick="${slot.n}">`
        + `<span class="lanewhat"><b>${esc(slot.label || "a build")}</b>`
        + `<span class="mono">${esc(tree)}${slot.branch ? " · " + esc(slot.branch) : ""}</span></span>`
        + `<span class="mono lanewhen">${ageSpan(slot.since, "", true)}</span></label>`;
    }).join("")
    + `<div class="note">Ticked builds are stopped now. The rest keep their lane, `
    + `and the board takes it as each one finishes.</div>`;
  el("lanedim").hidden = false;
  tickAges();
}

function closeLaneDialog() {
  el("lanedim").hidden = true;
  LANE_PENDING = null;
  renderLanes();
}

/* Whether a lane change still has to be put to the operator. Answered from the
   three things that decide it, so Apply never reopens the dialog it closed. */
function laneChangeNeedsAsking(wanted, previous, answered, runningCount) {
  if (answered) return false;
  if (!(wanted < previous)) return false;
  return runningCount > 0;
}

async function setBoardLanes(value, stop = [], answered = false) {
  const previous = (STATE && STATE.settings && STATE.settings.lanes) || null;
  const wanted = Number(value);
  const running = lanesInTheWay(wanted);
  if (laneChangeNeedsAsking(wanted, Number(previous), answered, running.length)) {
    openLaneDialog(wanted, running);
    return;
  }
  BOARD_LANES_BUSY = true;
  try {
    const res = await fetch("/api/settings", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ lanes: wanted, stop }),
    });
    const body = await res.json().catch(() => ({}));
    if (res.ok && body.ok) {
      if (STATE && STATE.settings) STATE.settings.lanes = wanted;
      toast(body.message || "saved", previous === wanted ? null : () => setBoardLanes(previous));
    } else {
      toast(body.message || body.error || `the board refused this (${res.status})`, null, true);
    }
  } catch (err) {
    toast(`the board could not save that: ${err}`, null, true);
  }
  BOARD_LANES_BUSY = false;
  renderLanes();
  ETAG = null;
  poll();
}

function renderTrash() {
  const items = (STATE && STATE.trash) || [];
  const btn = el("trashbtn");
  if (btn) btn.hidden = items.length === 0;
  const chip = el("trash-count");
  if (chip) chip.textContent = items.length ? `${items.length}` : "";
  const list = el("trash-list");
  if (!list) return;
  if (!items.length) {
    list.innerHTML = `<div class="trashempty">Nothing has been removed recently.</div>`;
    return;
  }
  list.innerHTML = items.map(t => {
    // Its sessions were ended, so the row offers the conversations they held.
    if (t.pr) {
      const kinds = (t.kinds || []).length
        ? `<span class="chip closed" title="Putting it back reopens ${(t.kinds || []).join(", ")}, each resuming where it stopped.">reopens ${(t.kinds || []).join(", ")}</span>`
        : `<span class="chip" title="Nothing resumable was open when this was removed, so it comes back as a fresh session.">no conversation held</span>`;
      return `
    <div class="trashrow">
      <div class="what">
        <b>#${esc(t.pr)}${t.title ? ` ${esc(t.title)}` : ""}</b>
        <div class="meta">
          ${t.removed_at ? `removed ${ageSpan(t.removed_at)}` : ""}
          ${kinds}
        </div>
      </div>
      <button class="rbtn tiny go" data-pr-restore="${esc(t.pr)}">Put back</button>
    </div>`;
    }
    const keeps = t.running
      ? `<span class="chip" title="Its session is still running, so restoring puts you back in that conversation.">session live</span>`
      : t.session
        ? `<span class="chip closed" title="Its session has ended. Restoring brings the card back, and opening it resumes the conversation from disk.">session ended</span>`
        : `<span class="chip" title="This card was never started.">never started</span>`;
    return `
    <div class="trashrow">
      <div class="what">
        <b>${esc(cardName(t))}</b>
        <div class="meta">
          ${t.removed_at ? `removed ${ageSpan(t.removed_at)}` : ""}
          ${keeps}
          ${t.plain ? `<span class="mono" title="Saved to run in a plain Claude session.">plain</span>` : ""}
          ${t.model ? `<span class="mono">${esc(modelName(t.model))}</span>` : ""}
        </div>
      </div>
      <button class="rbtn tiny go" data-todo="unremove" data-id="${esc(t.id)}">Put back</button>
    </div>`;
  }).join("");
}

// Always opened through the server, which brings the session back when it is not running.
function openAsk(fresh) { return openBoardSession("/api/ask", "ask session", fresh); }
function openCoordinator(fresh) { return openBoardSession("/api/coordinator", "coordinator", fresh); }

async function openBoardSession(route, what, fresh) {
  try {
    const res = await fetch(route, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ fresh: !!fresh }),
    });
    const body = await res.json().catch(() => ({}));
    if (!res.ok || !body.session) {
      toast(body.error || `the board refused this (${res.status})`, null, true);
      return;
    }
    if (fresh) toast(body.message);
    openWorkSession(body.session);
  } catch (err) {
    toast(`the ${what} could not be opened: ${err.message || err}`, null, true);
  }
}

function openWorkSession(session) {
  el("compose").hidden = true;
  composeReset();
  PRVIEW = "work:" + session;
  setViewHash(`work=${session}`);
  el("prview").hidden = false;
  renderPRView();
  mountTerminal(session, true);
}

/* Put the compose sheet back to writing a new prompt. Called from every path that
   closes it, since a sheet dismissed mid-edit would otherwise save over that card. */
function composeReset() {
  TODO_EDITING = null;
  const head = el("compose-head");
  if (head) head.innerHTML = 'New work prompt<span class="mono">\u2318N</span>';
  const note = el("compose-note");
  if (note) note.hidden = true;
  const save = el("todo-save");
  if (save) save.textContent = "Save";
}

async function todoAction(kind, id, confirmed = null) {
  if (kind === "open") {
    // Reset here too: the sheet can be dismissed without a close, by a session opened
    // over it or a reload restoring the view.
    composeReset();
    el("compose").hidden = false;
    setViewHash("todo");
    // The work-prefix opt-out is per prompt, so it resets on every open.
    if (el("todo-pr")) el("todo-pr").checked = true;
    // Rebuilt here too, for a dialog opened before the first snapshot.
    renderModels();
    if (el("todo-model")) el("todo-model").value = "";
    el("todo-prompt").focus();
    return;
  }
  if (kind === "edit") {
    const item = ((STATE && STATE.todos) || []).find(t => t.id === id);
    if (!item) { toast("that card is not on the board any more", null, true); return; }
    TODO_EDITING = id;
    el("compose-head").textContent = "Edit work prompt";
    el("todo-save").textContent = "Save";
    el("todo-prompt").value = item.prompt;
    if (el("todo-pr")) el("todo-pr").checked = !item.plain;
    renderModels();
    if (el("todo-model")) el("todo-model").value = item.model || "";
    const note = el("compose-note");
    if (note) {
      note.hidden = !item.session;
      note.textContent = "This card's session already has the old prompt. "
        + "Editing changes what a later start would send, not the conversation running now.";
    }
    el("compose").hidden = false;
    setViewHash("todo");
    const box = el("todo-prompt");
    box.focus();
    box.setSelectionRange(box.value.length, box.value.length);
    return;
  }
  if (kind === "close") { el("compose").hidden = true; composeReset(); setViewHash(""); return; }
  if (kind === "trash") { renderTrash(); el("trashdim").hidden = false; return; }
  if (kind === "trashclose") { el("trashdim").hidden = true; return; }
  if (kind === "unremove") {
    // Through the same action as the undo toast, so both behave alike.
    el("trashdim").hidden = true;
    await todoAction("restore", id);
    return;
  }
  if (kind === "opensession") {
    const item = ((STATE && STATE.todos) || []).find(t => t.id === id);
    if (!item || !item.session) return;
    // Through the server even when running: it relaunches an idle session on its
    // own conversation, which a direct mount would skip.
    await todoAction("start", id);
    return;
  }
  let payload = null;
  let editedId = null;
  if (kind === "add" || kind === "addstart") {
    const box = el("todo-prompt");
    const prompt = (box.value || "").trim();
    if (!prompt) { toast("write the prompt first", null, true); return; }
    // `plain` rather than `pr`, so only the opt-out travels and absent means the default.
    const plain = !(el("todo-pr") || { checked: true }).checked;
    const model = (el("todo-model") || { value: "" }).value || null;
    if (TODO_EDITING) {
      payload = { action: "edit", id: TODO_EDITING, prompt, plain, model };
    } else {
      payload = { action: "add", prompt, start: kind === "addstart",
        plain,
        // Empty follows the board's default, resolved at start rather than copied now.
        model };
    }
    // Kept before the reset clears it: Start while editing saves, then starts this card.
    editedId = TODO_EDITING;
    box.value = "";
    el("compose").hidden = true;
    composeReset();
    setViewHash("");
  } else if (kind === "rename") {
    const item = ((STATE && STATE.todos) || []).find(t => t.id === id);
    if (!item) { toast("that card is not on the board any more", null, true); return; }
    const title = await askText("Name this card. Leave it empty to go back to the prompt.",
      item.title || "", { ok: "Rename" });
    if (title === null) return;
    payload = { action: "rename", id, title };
  } else if (kind === "pin") {
    const item = ((STATE && STATE.todos) || []).find(t => t.id === id);
    if (!item) { toast("that card is not on the board any more", null, true); return; }
    payload = { action: "pin", id, pinned: !item.pinned };
  } else if (kind === "start") payload = { action: "start", id };
  else if (kind === "park") payload = { action: "park", id };
  else if (kind === "restore") payload = { action: "restore", id };
  else if (kind === "remove") {
    // Remove sits next to Open, so it confirms and warns about a live session.
    const item = ((STATE && STATE.todos) || []).find(t => t.id === id);
    const what = item ? `\n\n“${item.prompt.slice(0, 160)}${item.prompt.length > 160 ? "…" : ""}”` : "";
    const live = item && item.running ? "\n\nIts session keeps running — this only removes the card." : "";
    if (!await askConfirm(`Remove this saved prompt?${what}${live}`, { ok: "Remove", danger: true })) return;
    if (confirmed) confirmed();
    payload = { action: "remove", id };
  }
  if (!payload) return;
  try {
    const res = await fetch("/api/todo", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(payload),
    });
    const body = await res.json().catch(() => ({}));
    const undo = body.removed ? () => todoAction("restore", body.removed) : null;
    // A start from the sheet offers the way in rather than taking the reader there.
    const started = res.ok && body.session && kind === "addstart";
    toast(body.message || body.error || `that did not work (${res.status})`,
      started ? () => openWorkSession(body.session) : undo,
      !(res.ok && body.ok),
      started ? "Open it" : null);
    ETAG = null;
    await poll();
    // The whole board: the overview cards may show the removed prompt too.
    render(true);
    if (res.ok && body.session && kind !== "addstart") openWorkSession(body.session);
    if (res.ok && body.ok && editedId && kind === "addstart") {
      await todoAction("start", editedId);
    }
  } catch { toast("the board did not answer", null, true); }
}

/* Close a pull request's sessions and keep its card. The next open resumes their
   conversations. Refused on a merged card, which is drawn from those sessions. */
async function parkPR(number) {
  try {
    const res = await fetch("/api/pr/park", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ pr: String(number) }),
    });
    const body = await res.json().catch(() => ({}));
    if (!res.ok || !body.ok) { toast(body.error || `that did not work (${res.status})`, null, true); return; }
    toast(body.message || `#${number} parked`);
    // The session was just ended, so the view closes rather than show a dead pane.
    if (String(PRVIEW) === String(number)) closePRView();
    ETAG = null;
    await poll();
    render(true);
  } catch { toast("the board did not answer", null, true); }
}

/* Put a dismissed pull request's card back. A merged card is drawn from its live
   sessions, so the board reopens them, with their conversations. */
async function restorePR(number) {
  try {
    const res = await fetch("/api/pr/restore", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ pr: String(number) }),
    });
    const body = await res.json().catch(() => ({}));
    if (!res.ok || !body.ok) { toast(body.error || `that did not work (${res.status})`, null, true); return; }
    toast(body.message || `#${number} is back`);
    ETAG = null;
    await poll();
    renderTrash();
    render(true);
  } catch { toast("the board did not answer", null, true); }
}

/* Hold a pull request at the top of its column, or let it fall back. The board
   decides the new value, so the button cannot disagree with the card. */
async function pinPR(number) {
  const pr = String(number);
  const want = !PINS.has(pr);
  // Drawn before the board answers, since the pins arrive with a slower refresh and
  // a second press would otherwise send the same value again.
  const apply = value => {
    PIN_PENDING.set(pr, { want: value, at: Date.now() });
    if (value) PINS.add(pr);
    else PINS.delete(pr);
    renderMergeQueue();
    renderPRView();
  };
  apply(want);
  try {
    const res = await fetch("/api/pr/pin", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ pr, pinned: want }),
    });
    const body = await res.json().catch(() => ({}));
    if (!res.ok || !body.ok) {
      apply(!want);
      toast(body.error || `that did not work (${res.status})`, null, true);
      return;
    }
    refreshWorkflow(true);
  } catch {
    apply(!want);
    toast("the board did not answer", null, true);
  }
}

// Drop the cached merge-queue read so the next poll goes to GitHub. The new answer
// lands on the following poll, so the button does not claim freshness.
async function refreshMergeQueue() {
  const btn = el("mq-refresh");
  if (btn) btn.disabled = true;
  try {
    const res = await fetch("/api/refresh", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ provider: "github" }),
    });
    const body = await res.json().catch(() => ({}));
    if (res.ok && body.ok) toast("re-reading the merge queue…");
    else toast(body.error || `could not refresh it (${res.status})`, null, true);
    ETAG = null;
    await poll();
  } catch {
    toast("the board did not answer", null, true);
  } finally {
    if (btn) btn.disabled = false;
  }
}

const DISMISS_GRACE_MS = 20000;
/* Removals waiting out their grace, by pull request number. The board is told only
   when one expires, because dismissing ends sessions that no undo could restore. */
let PENDING_DISMISS = new Map();
/* Removals sent to the board, mapped to the last poll issued before it confirmed
   them, or null while it ends the sessions. Polls in that window still carry the card. */
let REMOVING = new Map();
let POLL_SEQ = 0;

function settleRemovals(seq) {
  for (const [key, after] of REMOVING) {
    if (after !== null && seq > after) REMOVING.delete(key);
  }
}

/* A shortcut never fires over a text box, where ⌘Z already means undo the typing. */
function isTyping(target) {
  if (!target) return false;
  const tag = (target.tagName || "").toLowerCase();
  return tag === "input" || tag === "textarea" || target.isContentEditable === true;
}

function dismissPR(number) {
  const key = String(number);
  if (PENDING_DISMISS.has(key)) return;
  PENDING_DISMISS.set(key, {
    at: Date.now(),
    timer: setTimeout(() => reallyDismissPR(key), DISMISS_GRACE_MS),
  });
  if (PRVIEW === key) closePRView();
  render();
  toast(`#${key} removed — ⌘Z to bring it back`, () => undismissPR(key), false, "Bring back");
}

/* Only the most recent removal: ⌘Z means the last thing done. */
function undoLastDismiss() {
  let newest = null;
  for (const [key, pending] of PENDING_DISMISS) {
    if (!newest || pending.at > PENDING_DISMISS.get(newest).at) newest = key;
  }
  if (!newest) return false;
  undismissPR(newest);
  return true;
}

function undismissPR(key) {
  const pending = PENDING_DISMISS.get(key);
  if (!pending) return;
  clearTimeout(pending.timer);
  PENDING_DISMISS.delete(key);
  render();
  toast(`#${key} is back`);
}

/* What a dismissal tells the board. The title travels with it, because the board
   cannot look it up once the card has left the open list. */
function dismissBody(key) {
  const pr = (STATE && STATE.pulls || []).find(p => String(p.number) === String(key));
  return JSON.stringify({ pr: String(key), title: pr ? String(pr.title || "") : "" });
}

/* Spend whatever is still waiting as the page goes away, since the grace timer dies
   with it. `keepalive` keeps the request from being cancelled with the document. */
function flushPendingDismissals() {
  for (const [key, pending] of PENDING_DISMISS) {
    clearTimeout(pending.timer);
    try {
      fetch("/api/pr/dismiss", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: dismissBody(key),
        keepalive: true,
      });
    } catch (err) {
      // The page is going away, so there is nowhere to report this.
    }
  }
  PENDING_DISMISS.clear();
}
// `pagehide`, not `beforeunload`: WebKit fires it reliably on a reload.
addEventListener("pagehide", flushPendingDismissals);

async function reallyDismissPR(key) {
  PENDING_DISMISS.delete(key);
  REMOVING.set(key, null);
  try {
    const res = await fetch("/api/pr/dismiss", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: dismissBody(key),
    });
    const body = await res.json().catch(() => ({}));
    if (res.ok && body.ok) {
      REMOVING.set(key, POLL_SEQ);
    } else {
      REMOVING.delete(key);
      toast(body.message || body.error || `could not remove it (${res.status})`, null, true);
    }
    ETAG = null;
    poll();
  } catch {
    REMOVING.delete(key);
    toast("the board did not answer, so it was not removed", null, true);
    render();
  }
}

async function stopRun() {
  const platform = RUNNER_DEV;
  toast(`stopping the ${runLabel(platform)} run…`);
  try {
    const res = await fetch("/api/run/stop", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ platform }),
    });
    const body = await res.json().catch(() => ({}));
    toast(body.message || body.error || `could not stop it (${res.status})`, null, !(res.ok && body.ok));
    ETAG = null;
    poll();
  } catch (err) {
    toast(`the board could not reach the runner: ${err}`, null, true);
  }
}
