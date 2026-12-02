"use strict";

// ---------------------------------------------------------------------------
// Todo: saved work prompts, each startable as a /pr session

/* A work session is a /pr run with no pull request yet, so the view is the
   session itself: title from the saved prompt, terminal underneath, none of
   the PR-keyed buttons that would have nothing to act on. */
// The model a new card is written for, remembered across reloads. The board's
// own default lives on the server; this is only this browser's last pick in the
// compose dialog, so it is the one half that belongs in local storage.
/* The card the compose sheet is editing, or null while it is writing a new one.

   The sheet is one dialog serving both, because a card's prompt, its /pr switch
   and its model are exactly the three things it already collects — a second
   dialog would be the same three fields drifting apart. This is what tells the
   Save button which it is, so it must be cleared on every path that closes the
   sheet: left set, the next New would silently overwrite the card last edited. */
let TODO_EDITING = null;

function boardModels() {
  return ((STATE && STATE.settings && STATE.settings.models) || []);
}

function modelName(id) {
  const found = boardModels().find(m => m.id === id);
  return found ? found.label : id;
}

// The empty value is a real choice in both dropdowns and means something
// different in each: on the board it is "whatever Claude is configured to use",
// on a card it is "whatever the board is set to". Both are the first option, so
// the default is what a dropdown falls back to rather than something to find.
function modelOptions(selected, emptyLabel) {
  const opts = [{ id: "", label: emptyLabel }].concat(boardModels());
  return opts.map(m =>
    `<option value="${esc(m.id)}"${m.id === (selected || "") ? " selected" : ""}>${esc(m.label)}</option>`
  ).join("");
}

// True while a board-default change is in flight. A poll landing in that window
// still carries the old value, and letting it write the dropdown back would
// undo the pick in front of the person who just made it.
let BOARD_MODEL_BUSY = false;
// Set while a lane change is in flight, so a poll landing mid-save does not put
// the dropdown back to the number the board has not accepted yet.
let BOARD_LANES_BUSY = false;

// Rebuilt only when the markup would actually change, like the device pickers:
// a poll landing while the list is open must not shut it.
function renderModels() {
  const boardSel = el("boardmodel");
  if (boardSel) {
    const current = (STATE && STATE.settings && STATE.settings.model) || "";
    const wanted = modelOptions(current, "Claude default");
    if (boardSel.innerHTML !== wanted) boardSel.innerHTML = wanted;
    // The rebuilt options carry `selected`, but a dropdown the user has already
    // touched holds its own value regardless — so the board's answer has to be
    // written on. This is what puts a refused change back where it was.
    if (!BOARD_MODEL_BUSY && boardSel.value !== current) boardSel.value = current;
  }
  const cardSel = el("todo-model");
  if (cardSel) {
    // Built around whatever the dialog holds, so a poll landing while the
    // prompt is being written keeps the pick rather than resetting it.
    const wanted = modelOptions(cardSel.value, "Board default");
    if (cardSel.innerHTML !== wanted) cardSel.innerHTML = wanted;
  }
}

async function setBoardModel(value) {
  const previous = (STATE && STATE.settings && STATE.settings.model) || "";
  BOARD_MODEL_BUSY = true;
  try {
    const res = await fetch("/api/settings", {
      method: "POST",
      headers: { "Content-Type": "application/json", "X-Board-Token": TOKEN },
      body: JSON.stringify({ model: value || null }),
    });
    const body = await res.json().catch(() => ({}));
    if (res.ok && body.ok) {
      // Carried locally as well as saved, so the dropdown is not put back to
      // the old value by the polls between now and the next snapshot.
      if (STATE && STATE.settings) STATE.settings.model = value || null;
      toast(body.message || "saved", previous === value ? null : () => setBoardModel(previous));
    } else {
      // Nothing local changes on a refusal, so the sync below is what puts the
      // dropdown back — a select left showing a rejected value is the one way
      // a setting can look applied while nothing behind it moved.
      toast(body.message || body.error || `the board refused this (${res.status})`, null, true);
    }
  } catch (err) {
    toast(`the board could not save that: ${err}`, null, true);
  }
  BOARD_MODEL_BUSY = false;
  renderModels();
  ETAG = null;
  poll();
}

/* The build-lane picker: every count the pool can offer, with what each one
   leaves an agent. The agent figure comes from the board rather than being
   worked out here, so the pool's reserve policy lives in one place. */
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

/* The builds standing in the lanes a new count would take.

   Read from the lanes panel the board already sends, so the dialog and the
   panel can never disagree about what is running where. A lane the board is
   already holding is not a build and never appears. */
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

/* Whether a lane change still has to be put to the operator.

   Its own function because getting it wrong is invisible: the first version
   asked again on the way back from the dialog, so Apply closed it and reopened
   it in the same breath and the button read as dead. Answered from the three
   things that decide it, and nothing else. */
function laneChangeNeedsAsking(wanted, previous, answered, runningCount) {
  if (answered) return false;
  if (!(wanted < previous)) return false;
  return runningCount > 0;
}

async function setBoardLanes(value, stop = [], answered = false) {
  const previous = (STATE && STATE.settings && STATE.settings.lanes) || null;
  const wanted = Number(value);
  // Lowering past a running build asks which ones to end rather than deciding
  // for the operator. With nothing in the way, or with the question already
  // answered in the dialog, there is nothing to ask about.
  const running = lanesInTheWay(wanted);
  if (laneChangeNeedsAsking(wanted, Number(previous), answered, running.length)) {
    openLaneDialog(wanted, running);
    return;
  }
  BOARD_LANES_BUSY = true;
  try {
    const res = await fetch("/api/settings", {
      method: "POST",
      headers: { "Content-Type": "application/json", "X-Board-Token": TOKEN },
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
  // Hidden rather than shown empty: a control that never does anything is one
  // more thing to read past on a board that is already dense.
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
    // A dismissed pull request. Its sessions are what the dismissal ended, so
    // there is never a live one to report; what it can offer back is the
    // conversations those sessions were holding, which is what the row says.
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
    // The two outcomes are genuinely different and the row has to say which:
    // a card whose session is still up comes back with its conversation, and
    // one past the undo window comes back as the prompt alone.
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
          ${t.plain ? `<span class="mono" title="Saved with the /pr switch off.">plain</span>` : ""}
          ${t.model ? `<span class="mono">${esc(modelName(t.model))}</span>` : ""}
        </div>
      </div>
      <button class="rbtn tiny go" data-todo="unremove" data-id="${esc(t.id)}">Put back</button>
    </div>`;
  }).join("");
}

// The board's session for asking anything: `sessions.ASK_NAME`. Always opened
// through the server, which brings it back when it is not running, so a reload
// or a board restart never leaves the view on a session that is gone.
const ASK_SESSION = "patchly-ask";

function openAsk(fresh) { return openBoardSession("/api/ask", "ask session", fresh); }
function openCoordinator(fresh) { return openBoardSession("/api/coordinator", "coordinator", fresh); }

async function openBoardSession(route, what, fresh) {
  try {
    const res = await fetch(route, {
      method: "POST",
      headers: { "Content-Type": "application/json", "X-Board-Token": TOKEN },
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

/* Put the compose sheet back to writing a new prompt.

   Called from every path that closes it, because what it is editing lives in a
   module variable rather than in the DOM: a sheet dismissed with Escape while
   editing would otherwise still be pointed at that card, and the next New would
   save over it under a heading that said "New work prompt". */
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
    // New always means new, whatever the sheet was last used for. Every close
    // path resets it already; this is the one that must hold even when the
    // sheet was dismissed by something that is not a close — opening a session
    // out from under it, or a reload restoring the view from the hash.
    composeReset();
    el("compose").hidden = false;
    setViewHash("todo");
    // Back to the default on every open: an opt-out is a per-prompt choice, and
    // one silently remembered from the last card would make /pr look broken.
    if (el("todo-pr")) el("todo-pr").checked = true;
    // The model too: it overrides the board's default for one prompt, and the
    // header holds the standing choice. Rebuilt here as well as on every poll
    // so a dialog opened before the first snapshot landed has its options.
    renderModels();
    if (el("todo-model")) el("todo-model").value = "";
    // It exists to write a prompt in, so it opens with the cursor in the box.
    // Anything else makes the first act on a surface for typing a click.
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
    // Said before it is saved rather than after. The prompt is what a start
    // types, so a card already running keeps the words its conversation was
    // given, and finding that out from the toast is finding out too late.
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
    // Straight through the same action the undo toast uses, so a card put back
    // from here and one put back from the toast can never behave differently.
    el("trashdim").hidden = true;
    await todoAction("restore", id);
    return;
  }
  if (kind === "opensession") {
    const item = ((STATE && STATE.todos) || []).find(t => t.id === id);
    if (!item || !item.session) return;
    // Through the server for a running session too, never straight to the
    // terminal. The server is what relaunches an idle session on its own
    // conversation — the resume that makes the visible screen whole — and a
    // direct mount silently skipped it, which left the reader attached to a
    // pane whose own viewport carries stale rows above its redraw region. A
    // session that is working, holds a draft, or has queued messages is left
    // alone by the server and this mounts it exactly as before.
    await todoAction("start", id);
    return;
  }
  let payload = null;
  // The card an edit just saved, so Start can follow through to it.
  let editedId = null;
  if (kind === "add" || kind === "addstart") {
    const box = el("todo-prompt");
    const prompt = (box.value || "").trim();
    if (!prompt) { toast("write the prompt first", null, true); return; }
    // `plain` rather than `pr`, so absent means the default and only the
    // opt-out travels — a stored card from before the switch stays a /pr card.
    const plain = !(el("todo-pr") || { checked: true }).checked;
    const model = (el("todo-model") || { value: "" }).value || null;
    if (TODO_EDITING) {
      payload = { action: "edit", id: TODO_EDITING, prompt, plain, model };
    } else {
      payload = { action: "add", prompt, start: kind === "addstart",
        plain,
        // Empty means the card follows the board's default, resolved when it
        // starts rather than copied onto the card now — so changing the default
        // still reaches the prompts sitting in the list unstarted.
        model };
    }
    // Remembered before the sheet is put back, because that is what clears it —
    // and pressing Start while editing has to save first and then start the card
    // it just saved, which needs the id the reset is about to drop.
    editedId = TODO_EDITING;
    box.value = "";
    // Emptied and dismissed together: the text is in `payload` now, so leaving
    // the card up would show a blank box over a board that already has the card.
    el("compose").hidden = true;
    composeReset();
    setViewHash("");
  } else if (kind === "rename") {
    const item = ((STATE && STATE.todos) || []).find(t => t.id === id);
    if (!item) { toast("that card is not on the board any more", null, true); return; }
    // Seeded with whatever it is called now, so renaming is an edit rather than
    // retyping from nothing, and clearing the box puts the prompt back.
    const title = prompt("Name this card. Leave it empty to go back to the prompt.",
      item.title || "");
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
    // A prompt is something the user wrote and cannot get back from anywhere
    // else, and Remove sits a few pixels from Open. Confirm, name what is
    // being removed, and warn when a live session hangs off it.
    const item = ((STATE && STATE.todos) || []).find(t => t.id === id);
    const what = item ? `\n\n“${item.prompt.slice(0, 160)}${item.prompt.length > 160 ? "…" : ""}”` : "";
    const live = item && item.running ? "\n\nIts /pr session keeps running — this only removes the card." : "";
    if (!confirm(`Remove this saved prompt?${what}${live}`)) return;
    if (confirmed) confirmed();
    payload = { action: "remove", id };
  }
  if (!payload) return;
  try {
    const res = await fetch(`/api/todo?t=${encodeURIComponent(TOKEN)}`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(payload),
    });
    const body = await res.json().catch(() => ({}));
    // A removal offers its undo in the toast: the prompt is kept aside on
    // disk, so taking it back is one press rather than retyping from memory.
    const undo = body.removed ? () => todoAction("restore", body.removed) : null;
    // Writing a prompt and pressing start means the session should go off and
    // do it, not that the reader wants to be taken into it — they are usually
    // queueing work, and being thrown into each one in turn is the opposite of
    // that. So the start says so and offers the way in rather than taking it.
    const started = res.ok && body.session && kind === "addstart";
    toast(body.message || body.error || `that did not work (${res.status})`,
      started ? () => openWorkSession(body.session) : undo,
      !(res.ok && body.ok),
      started ? "Open it" : null);
    ETAG = null;
    await poll();
    // The whole board, not just this panel. The cards in the overview are what
    // gets acted on next, and redrawing only the Todo list left them showing a
    // prompt that had just been removed.
    render(true);
    // Every other path here is somebody asking for a session by name — Open on
    // a card, or bringing a closed one back — so those still land in it.
    if (res.ok && body.session && kind !== "addstart") openWorkSession(body.session);
    // Start pressed while editing saves and then starts, because the button says
    // Start on a sheet holding an existing card and doing only half of that is
    // the card sitting there unstarted with no sign that anything was refused.
    if (res.ok && body.ok && editedId && kind === "addstart") {
      await todoAction("start", editedId);
    }
  } catch { toast("the board did not answer", null, true); }
}

/* Close a pull request's sessions and keep its card.

   The opposite of Remove, and deliberately next to it: Remove ends the sessions
   *and* takes the card away, and on a merged pull request it is the only exit.
   This ends the same processes and leaves everything that names them, because
   the board opened each conversation under an id it remembers — so the next
   open resumes rather than starts. It is refused on a merged card, whose card
   is drawn from those sessions and would go with them. */
async function parkPR(number) {
  try {
    const res = await fetch(`/api/pr/park?t=${encodeURIComponent(TOKEN)}`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ pr: String(number) }),
    });
    const body = await res.json().catch(() => ({}));
    if (!res.ok || !body.ok) { toast(body.error || `that did not work (${res.status})`, null, true); return; }
    toast(body.message || `#${number} parked`);
    // The terminal is attached to a session that has just been killed, so the
    // view is closed rather than left showing a pane nothing is writing to.
    if (String(PRVIEW) === String(number)) closePRView();
    ETAG = null;
    await poll();
    render(true);
  } catch { toast("the board did not answer", null, true); }
}

/* Put a dismissed pull request's card back.

   Not the same shape as undoing a work card. A work card is a record the board
   owns, so putting it back re-adds it; a merged pull request's card is drawn
   from its live sessions, so ending them is the removal and the board reopens
   them to bring it back. The conversations survive the sessions, so what comes
   back is the work, not an empty card. */
async function restorePR(number) {
  try {
    const res = await fetch(`/api/pr/restore?t=${encodeURIComponent(TOKEN)}`, {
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
   decides the new value from what it is showing, so the button is a toggle
   rather than two controls that can disagree with the card under them. */
async function pinPR(number) {
  const pr = String(number);
  const want = !PINS.has(pr);
  // Drawn before the board answers. The pins arrive with the workflow refresh,
  // which a busy board spaces out, so waiting for it left the card unmoved for
  // seconds and a second press read the old set and sent the same value again.
  const apply = value => {
    PIN_PENDING.set(pr, { want: value, at: Date.now() });
    if (value) PINS.add(pr);
    else PINS.delete(pr);
    renderMergeQueue();
    renderPRView();
  };
  apply(want);
  try {
    const res = await fetch(`/api/pr/pin?t=${encodeURIComponent(TOKEN)}`, {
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

// Drop the cached merge-queue read so the next poll goes to GitHub.
//
// The endpoint has existed since the board did, with nothing calling it. It is
// worth a control because this read is the one served from a cache measured in
// tens of seconds: everything else on the board is either local and cheap or
// pushed, so this is the only panel that can be confidently behind reality.
// The button says what it did rather than claiming freshness it cannot yet
// have — expiring the entry is not the same as the new answer being on screen,
// which lands on the following poll.
async function refreshMergeQueue() {
  const btn = el("mq-refresh");
  if (btn) btn.disabled = true;
  try {
    const res = await fetch(`/api/refresh?t=${encodeURIComponent(TOKEN)}`, {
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

/* How long a removal can be taken back. Long enough to notice the card has gone
   and reach for it, short enough that the board is not quietly holding an
   instruction nobody remembers giving. */
const DISMISS_GRACE_MS = 20000;
/* Removals waiting out their grace, by pull request number. The board is asked
   nothing until one expires, which is what makes taking it back a real undo
   rather than an attempt to rebuild what was destroyed: dismissing kills every
   session the pull request has, and no undo could bring those back. */
let PENDING_DISMISS = new Map();
/* Removals the board has been sent, by pull request number, to the last poll
   issued before it confirmed them, or null while it is still ending the
   sessions. Ending them takes seconds, and every poll answered in that time,
   or issued before the answer, still carries the card, so lifting the grace's
   hiding at the send drew it back for a moment before it went for good. */
let REMOVING = new Map();
let POLL_SEQ = 0;

/* Stop hiding the removals that a poll issued after their confirmation has now
   answered for: from here on the board's own list is the truth, including a
   card that came back because a session was started for it again. */
function settleRemovals(seq) {
  for (const [key, after] of REMOVING) {
    if (after !== null && seq > after) REMOVING.delete(key);
  }
}

/* Whether the keystroke belongs to a text box. A shortcut that fires over an
   input steals the meaning that box already has for it — ⌘Z in a field is undo,
   and the reader means the word they just typed, not a card. */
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
  // The button is the obvious way back and ⌘Z is the one that still works after
  // this has faded, which is most of the twenty seconds.
  toast(`#${key} removed — ⌘Z to bring it back`, () => undismissPR(key), false, "Bring back");
}

/* Take back the most recent removal still inside its grace. Most recent rather
   than all of them, because ⌘Z means the last thing done, and clearing several
   at once from one keystroke would be a surprise. */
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

/* Spend whatever is still waiting, on the way out of the page.

   A removal is a decision, and reloading is not how it gets taken back — ⌘Z
   and the toast's own button are. But the grace lived in this page alone, so a
   refresh destroyed the timer before it ever fired: the board was never told,
   the sessions were never ended, and the card came back on the next poll with
   nothing on screen to explain it. Readers here reload often, and the twenty
   seconds a removal sits waiting is exactly when they do.

   `keepalive` is the whole of what makes this work. A request started as the
   document goes away is cancelled with it otherwise, which is the same silence
   with an extra step in it. */
/* What a dismissal tells the board about the card it is removing.

   The title travels with it because the board cannot look it up afterwards:
   the card is gone from the open list, and a put-back list that can only say
   "#4467" asks the reader to remember what that was. Shared by both senders,
   which otherwise drift — one of them runs as the page is going away. */
function dismissBody(key) {
  const pr = (STATE && STATE.pulls || []).find(p => String(p.number) === String(key));
  return JSON.stringify({ pr: String(key), title: pr ? String(pr.title || "") : "" });
}

function flushPendingDismissals() {
  for (const [key, pending] of PENDING_DISMISS) {
    clearTimeout(pending.timer);
    try {
      fetch(`/api/pr/dismiss?t=${encodeURIComponent(TOKEN)}`, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: dismissBody(key),
        keepalive: true,
      });
    } catch (err) {
      // Leaving regardless: there is nowhere left to report this to.
    }
  }
  PENDING_DISMISS.clear();
}
// `pagehide` rather than `beforeunload`: it is the one WebKit fires reliably on
// a reload, and the board runs in a WKWebView.
addEventListener("pagehide", flushPendingDismissals);

async function reallyDismissPR(key) {
  PENDING_DISMISS.delete(key);
  REMOVING.set(key, null);
  try {
    const res = await fetch(`/api/pr/dismiss?t=${encodeURIComponent(TOKEN)}`, {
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
    // The card comes back on the next poll, since nothing was ever removed.
    REMOVING.delete(key);
    toast("the board did not answer, so it was not removed", null, true);
    render();
  }
}

async function stopRun() {
  const platform = RUNNER_DEV;
  toast(`stopping the ${runLabel(platform)} run…`);
  try {
    const res = await fetch(`/api/run/stop?t=${encodeURIComponent(TOKEN)}`, {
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
