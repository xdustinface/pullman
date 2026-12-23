"use strict";

// ---------------------------------------------------------------------------
// Todo: saved task prompts, each startable as a task session

/* The card the compose sheet is editing, or null for a new one. Cleared on every
   path that closes the sheet, or the next New would overwrite the last card edited. */
let TODO_EDITING = null;

// The repo a new prompt goes to under a host, or null for the repo on screen.
let COMPOSE_REPO = null;

function boardModels(state = STATE) {
  return ((state && state.settings && state.settings.models) || []);
}

function modelName(id, models = boardModels()) {
  const found = models.find(m => m.id === id);
  if (found) return found.label;
  // A release date can follow the version, as in `claude-haiku-4-5-20251001`.
  const claude = /^claude-([a-z]+)((?:-\d{1,2})+)(?:-\d{8})?$/.exec(id);
  return claude ? `${claude[1][0].toUpperCase()}${claude[1].slice(1)} ${claude[2].slice(1).replace(/-/g, ".")}` : id;
}

// Codex transcripts omit the prefix the board uses to distinguish its models.
function sessionModelName(agent, id) {
  if (agent === "codex") return boardModels().find(m => m.id === `codex:${id}`)?.label || id;
  return modelName(id);
}

/* The effort levels model `id` takes, in its agent's order. An empty id is Claude's default
   model and `codex` is Codex's. */
function modelEfforts(id, state = STATE) {
  return ((state && state.settings && state.settings.efforts) || {})[id || ""] || [];
}

/* The effort level model `id` runs at when neither a pick nor the board names one, or null while
   its agent has not told. */
function modelDefaultEffort(id, state = STATE) {
  return ((state && state.settings && state.settings.effort_defaults) || {})[id || ""] || null;
}

/* What an effort list calls its first option, which leaves the level to the default `level`. */
function defaultEffortLabel(level) {
  return withEffort("Default", level);
}

/* Whether model `id` is listed without the effort `level`. False for a model its agent has not
   listed, since nothing is known about its levels. */
function modelLacksEffort(id, level, state = STATE) {
  const efforts = (state && state.settings && state.settings.efforts) || {};
  return (id || "") in efforts && !modelEfforts(id, state).includes(level);
}

function effortLabel(level) {
  return level === "xhigh" ? "Extra high" : level[0].toUpperCase() + level.slice(1);
}

/* A model's name with the effort level beside it, when there is one. */
function withEffort(name, level) {
  return level ? `${name} · ${effortLabel(level)}` : name;
}

/* Fills the effort list `id` with `levels`, with `pick` chosen when it is one of them. The first
   option names `standard`, the level that applies without a pick. A model without levels hides
   the list's chip. */
function drawEffort(id, levels, pick, standard = null) {
  const sel = el(id), level = levels.includes(pick) ? pick : "";
  // No option is marked `selected`, since a browser reads that back as `selected=""`. The markup
  // would never match and each redraw would replace an open list.
  const wanted = effortOptions(levels, null, defaultEffortLabel(standard));
  if (sel.innerHTML !== wanted) sel.innerHTML = wanted;
  if (sel.value !== level) sel.value = level;
  el(`${id}-chip`).hidden = !levels.length;
}

/* Fills the effort list `id` for a session that would start on `model`. A `pick` stays in the list
   while the model is not listed, so it can be seen and cleared. The board's default level
   `standard` applies where the model takes it, else the model's own does. */
function drawStartEffort(id, model, pick, standard, state = STATE) {
  const levels = modelEfforts(model, state);
  if (pick && !levels.length && !modelLacksEffort(model, pick, state)) drawEffort(id, [pick], pick);
  else drawEffort(id, levels, pick, levels.includes(standard) ? standard : modelDefaultEffort(model, state));
}

/* The options of an effort list. The first one, `emptyLabel`, leaves the level to the default. */
function effortOptions(levels, selected, emptyLabel) {
  return ["", ...levels].map(level =>
    `<option value="${esc(level)}"${level === selected ? " selected" : ""}>${esc(level ? effortLabel(level) : emptyLabel)}</option>`).join("");
}

/* Says that a pick of `level` was dropped, since the model called `name` does not take it. */
function noEffortText(name, level) {
  return `${name || "This model"} has no ${effortLabel(level)} effort, so the level is back on the default`;
}

/* The model sessions start on when nothing else names one, or "" for Claude's own default. */
function defaultModel(settings) {
  return settings.model || settings.config_model || "";
}

/* The model and effort a card asks for, or "" when it leaves both to the board. */
function cardPick(t) {
  if (!t.model && !t.effort) return "";
  const s = (STATE && STATE.settings) || {}, id = t.model || personalValues().job_work || defaultModel(s);
  return withEffort(id ? modelName(id) : s.default_model_label || "Claude default", t.effort);
}

// The empty value means the installed agent's default on the board and "the board's default"
// on a card. It is the first option in both, ahead of each agent's models under its name.
function modelOptions(selected, emptyLabel, models = boardModels().filter(m => !m.work_only)) {
  const option = m =>
    `<option value="${esc(m.id)}"${m.id === (selected || "") ? " selected" : ""}>${esc(m.label)}</option>`;
  const groups = new Map();
  for (const m of models) groups.set(m.agent, (groups.get(m.agent) || "") + option(m));
  return option({ id: "", label: emptyLabel }) + [...groups].map(([agent, opts]) =>
    `<optgroup label="${esc((AGENT_SPECS[agent] || {}).name || agent)}">${opts}</optgroup>`).join("");
}

// The picks the page shows over the board's own settings, by key. `after` is the last poll
// issued before the board confirmed the pick, or null until it does. Polls up to that one
// can still carry the old value.
const BOARD_SETTING_HELD = new Map();

/* The repo and setting `key` names. `shop/palette` is another repo's, and a key alone is
   this page's board's. */
function settingAt(key) {
  const [, repo, name] = /^([A-Za-z0-9_.-]+)\/(\w+)$/.exec(key) || [];
  return repo ? { repo, name } : { repo: null, name: key };
}

/* The last snapshot of another repo, or this page's own for null. */
function repoState(repo) {
  return repo ? (REPO_READS.get(repo) || {}).state : STATE;
}

/* A setting as the page should show it: the held pick, else its board's value. */
function boardSetting(key) {
  if (BOARD_SETTING_HELD.has(key)) return BOARD_SETTING_HELD.get(key).value;
  const { repo, name } = settingAt(key);
  return ((repoState(repo) || {}).settings || {})[name];
}

/* `settings` with a saved `change` in it. A palette is also the repo's own pick in `personal`. */
function settingsWith(settings, { personal, scope, ...change }) {
  const next = { ...settings, ...change };
  if (personal) applyPersonal(next, scope, personal);
  else if (next.personal && "palette" in change) applyPersonal(next, "repo", { palette: change.palette });
  return next;
}

/* Puts a saved `change` into the snapshots read of the other repos: `repo`'s own, or every one
   for a setting they share. Their next read can be seconds away. */
function noteSaved(change, repo) {
  const shared = ((STATE && STATE.settings) || {}).shared || [];
  for (const [name, read] of REPO_READS) {
    if (!read.state || !(repo ? name === repo : Object.keys(change).some(key => shared.includes(key)))) continue;
    read.state.settings = settingsWith(read.state.settings, change);
    // Read in full next time, since the tag names the snapshot from before the save.
    if (read.tags) read.tags.state = null;
  }
}

/* Whether a pick for `key` still waits for the board's answer. */
function settingSaving(key) {
  return BOARD_SETTING_HELD.has(key) && BOARD_SETTING_HELD.get(key).after === null;
}

// Claude can answer after a session or Ask has opened. Update those options in place
// so a new label never changes the selection or drops a draft.
function refreshModelLabels(select) {
  let changed = false;
  for (const option of select?.options || []) {
    const label = option.value ? boardModels().find(m => m.id === option.value)?.label
      : option.textContent.startsWith(boardDefaultLabel()) ? boardDefaultLabel(personalValues().job_main || boardSetting("model")) : "";
    if (label && option.textContent !== label) {
      option.textContent = label;
      changed = true;
    }
  }
  return changed;
}

function boardDefaultLabel(id, models = boardModels()) {
  return id ? `Default · ${modelName(id, models)}` : "Default";
}

// Rebuilt only when the markup changes, so a poll never shuts the open list.
function renderModels(editModel = null) {
  renderComposeRepos();
  renderTodoCategory();
  refreshModelLabels(el("agv-model"));
  refreshModelLabels(el("start-model"));
  refreshStarterAgents();
  followChatDefault();
  for (const pane of [ASK_TAB, QUICK_ASK]) {
    if (pane && refreshModelLabels(pane.select)) pane.drawList(pane.visibleQuestions);
  }
  const cardSel = el("todo-model");
  if (cardSel) {
    // Built around the current pick, so a poll mid-edit keeps it.
    const board = taskDefault(), models = boardModels(composeState());
    const selected = editModel ?? cardSel.value;
    let wanted = modelOptions(selected, boardDefaultLabel(board, models), models);
    // A model the board no longer lists must never turn a saved prompt into a board-default prompt.
    if (selected && !models.some(m => m.id === selected)) {
      const label = selected === "antigravity:neon" ? "Gemini 4 Neon · check Google in Accounts" : `${esc(modelName(selected, models))} · not available`;
      wanted += `<option value="${esc(selected)}" selected disabled>${label}</option>`;
    }
    if (cardSel.innerHTML !== wanted) cardSel.innerHTML = wanted;
    if (TODO_CMD === null && STATE) {
      TODO_CMD = workPrefixCommand();
      if (unreadDraftRepo() && !el("todo-prompt").value) { renderCompose(); refreshCompose(); }
      else restoreCompose();
    } else { renderComposeModel(); renderComposeEffort(); }
  }
}

// Long enough for a lane change, which waits several seconds for each build it stops.
const SETTING_TIMEOUT_MS = 120000;

/* Sends `change` to the board, or to `repo`'s, once `earlier` is answered, so the last of two
   quick picks is stored last. Never rejects: a failure comes back as `{ok: false, message}`. */
async function postSetting(change, earlier, repo = null) {
  await earlier;
  // The demo has no server, so a pick lasts until the page is loaded again.
  if (FIXTURE) {
    if (!repo) STATE.settings = settingsWith(STATE.settings, change);
    noteSaved(change, repo);
    return { ok: true, message: "saved" };
  }
  try {
    const res = await fetchWithin(repo ? repoUrl(repo, "api/settings") : `${API}settings`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(change),
    }, SETTING_TIMEOUT_MS);
    const body = await res.json().catch(() => ({}));
    if (res.ok && body.ok) {
      noteSaved(change, repo);
      return { ok: true, message: `${repo ? `${repoLabel(repo)}: ` : ""}${body.message || "saved"}` };
    }
    return { ok: false, message: body.message || body.error || `the board refused this (${res.status})` };
  } catch (err) {
    return { ok: false, message: `the board could not save that: ${err}` };
  }
}

/* Saves a setting, then redraws with `render`. `key` names it as `settingAt` reads it. Empty is
   sent as null, the setting's "no preference". `said` replaces the board's message, `undo` replaces
   putting the previous value back, and `extra` is sent along with the setting. `quiet` says
   nothing when it worked, for a pick that shows on screen at once. `post` saves it somewhere
   other than the board, taking and answering what `postSetting` does. `own` is the repo's own
   pick behind a value that can be inherited, held for `ownPalette`. */
async function setBoardSetting(key, value, render, { said, undo, extra, quiet, own, post = postSetting } = {}) {
  const previous = boardSetting(key) || "";
  const earlier = BOARD_SETTING_HELD.get(key);
  const held = { value: value === false ? value : value || null, own, after: null };
  const { repo, name } = settingAt(key);
  held.saved = post({ [name]: held.value, ...extra }, earlier && earlier.saved, repo);
  BOARD_SETTING_HELD.set(key, held);
  render();
  const { ok, message } = await held.saved;
  if (ok) {
    held.after = POLL_SEQ;
    if (!quiet) toast(said || message,
      previous === value && own === undefined ? null : undo || (() => setBoardSetting(key, previous, render)));
  } else {
    // A newer pick stays on screen. Otherwise the last confirmed value comes back.
    if (BOARD_SETTING_HELD.get(key) === held) {
      if (earlier && earlier.after !== null) BOARD_SETTING_HELD.set(key, earlier);
      else BOARD_SETTING_HELD.delete(key);
    }
    toast(message, null, true);
  }
  render();
  ETAG = null;
  poll();
}

/* The editor a worktree opens in, as `{id, label}`, or null when none is installed. */
function boardEditor() {
  const s = (STATE && STATE.settings) || {};
  return (s.editors || []).find(e => e.id === boardSetting("editor")) || null;
}

/* The lane pools whose count this page sets: each pool the host keeps for every repo, else
   the board's own. `key` names a pick while it is saved, `reserve` is the pool's lanes that
   agents never use, and `kept` marks a board's pool the host keeps while this page is the board's. */
function lanePools() {
  const hosted = (HOST_MACHINE && HOST_MACHINE.lanes) || {};
  if (Object.keys(hosted).length) {
    return Object.entries(hosted).filter(([, p]) => p.max >= p.min).map(([name, p]) => ({
      key: `lanes:${name}`, name, host: true, dir: p.dir, max: p.max, min: p.min,
      saved: p.lanes, reserve: p.lanes - p.agents, others: p.others || [], kept: false }));
  }
  const s = (STATE && STATE.settings) || {};
  if (!s.lanes_max) return [];
  return [{ key: "lanes", name: null, host: false, dir: null, max: s.lanes_max, min: s.lanes_min || 2,
    saved: s.lanes, reserve: (s.lanes || 0) - (s.lanes_agents || 0), others: [], kept: !!s.lanes_host }];
}

function lanePool(key) {
  return lanePools().find(p => p.key === key) || null;
}

/* The count pool `p` is held to, a pick still being saved first. */
function laneValue(p) {
  return Number(boardSetting(p.key) || p.saved);
}

/* How many lanes agents get out of `total` in pool `p`. The reserve comes from the board or
   the host, so the pool's policy lives in one place. */
function laneAgents(total, p) {
  return Math.max(1, total - p.reserve);
}

/* The lanes panel's reading of pool `p`: the board's own, or the host's found by directory. */
function laneData(p) {
  if (!p.host) return panel("lanes").data || {};
  const main = machinePanel("lanes");
  const all = [main.data, ...((machinePanel("lanes_extra").data || []).map(x => x.data))];
  return all.find(d => d && d.dir === p.dir) || {};
}

/* The builds standing in the lanes a new count would take, read from the lanes
   panel so the two never disagree. */
function lanesInTheWay(wanted, p) {
  const agentsNow = laneAgents(p.saved, p);
  const agentsThen = laneAgents(wanted, p);
  return (laneData(p).slots || []).filter(slot =>
    slot.n > agentsThen && slot.n <= agentsNow && slot.occupied && slot.alive !== false
    && !String(slot.label || "").startsWith("board: lane cap"));
}

/* A build's worktree, with its repo when it sits under `<repo>/.claude/worktrees/`, since a
   host's pool holds every repo's builds. */
function laneOrigin(worktree) {
  const parts = String(worktree || "").replace(/\/+$/, "").split("/");
  const tree = parts[parts.length - 1] || "?";
  const at = parts.indexOf(".claude");
  return at > 0 ? `${tree} (${parts[at - 1]})` : tree;
}

/* Whether a lane change still has to be put to the operator. Answered from the
   three things that decide it, so Apply never asks again. */
function laneChangeNeedsAsking(wanted, previous, answered, runningCount) {
  if (answered) return false;
  if (!(wanted < previous)) return false;
  return runningCount > 0;
}

/* Sets pool `p` to `value` lanes, stopping the builds in lanes `stop`. Lowering it past
   running builds asks first, unless `answered`. */
async function setLanes(p, value, stop = [], answered = false) {
  const previous = laneValue(p);
  const wanted = Number(value);
  const running = lanesInTheWay(wanted, p);
  if (laneChangeNeedsAsking(wanted, previous, answered, running.length)) {
    askFewerLanes(p, wanted, running);
    return;
  }
  const post = p.host ? (change, earlier) => postHostLanes(p.name, change[p.key], change.stop, earlier) : postSetting;
  await setBoardSetting(p.key, wanted, renderSettings, {
    undo: () => { const now = lanePool(p.key); if (now) setLanes(now, previous); },
    extra: { stop },
    post,
  });
}

/* Sets a pool the host keeps, for every repo at once. Answers as `postSetting` does. */
async function postHostLanes(name, lanes, stop, earlier) {
  await earlier;
  try {
    const res = await fetchWithin(`${HOSTED.root}host/api/lanes`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ pool: name, lanes: Number(lanes), stop: stop || [] }),
    }, SETTING_TIMEOUT_MS);
    const body = await res.json().catch(() => ({}));
    if (res.ok && body.ok) {
      // Drawn at once, since the host's next machine reading can come after the board's poll.
      const kept = HOST_MACHINE && HOST_MACHINE.lanes && HOST_MACHINE.lanes[name];
      if (kept) Object.assign(kept, { lanes: body.total, agents: body.agents });
      return { ok: true, message: body.message || "saved" };
    }
    return { ok: false, message: body.error || body.message || `the host refused this (${res.status})` };
  } catch (err) {
    return { ok: false, message: `the host could not save that: ${err}` };
  }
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
          ${cardPick(t) ? `<span class="mono">${esc(cardPick(t))}</span>` : ""}
        </div>
      </div>
      <button class="rbtn tiny go" data-todo="unremove" data-id="${esc(t.id)}">Put back</button>
    </div>`;
  }).join("");
}

// An answer for a tool the reader has since left must not take the board back.
let BOARD_OPEN = 0;

// Always opened through the server, which brings the session back when it is not running.
function openCoordinator(fresh, hash = "") {
  // The fixture has no server to start it, and its briefing needs none.
  if (FIXTURE) return openWorkSession(sessionNames().coordinator);
  return openBoardSession(`${API}coordinator`, "coordinator", fresh, hash);
}

async function requestBoardSession(route, fresh) {
  const res = await fetch(route, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ fresh: !!fresh }),
  });
  const body = await res.json().catch(() => ({}));
  if (!res.ok || !body.session) throw new Error(body.error || `the board refused this (${res.status})`);
  return body;
}

/* `hash` is the view-hash a reload or a closed view is going back to. The answer then counts
   only while the page still waits on that hash, and a failure goes on to the view under it. */
async function openBoardSession(route, what, fresh, hash = "") {
  const opening = ++BOARD_OPEN;
  const waiting = () => location.hash === `#${hash}` && !shownHash();
  const failed = text => {
    toast(text, null, true);
    if (hash && waiting()) leaveView(hash);
  };
  try {
    const body = await requestBoardSession(route, fresh);
    if (fresh) toast(body.message);
    noteSessionView(body.session, body);
    if (opening !== BOARD_OPEN || (hash && !waiting())) return;
    openWorkSession(body.session);
  } catch (err) {
    failed(`the ${what} could not be opened: ${err.message || err}`);
  }
}

function openWorkSession(session, questions, chips) {
  el("compose").hidden = true;
  composeReset();
  enterView(`work=${session}`);
  PRVIEW = "work:" + session;
  // Opening it can start it, which records a pass the briefing has not read yet.
  el("prview").classList.toggle("boardtool", !!boardTool(`work=${session}`));
  if (isCoordSession(session)) COORD_LOG_KEY = null;
  el("prview").hidden = false;
  if (isAskSession(session)) {
    closeTerminal();
    mountAskTab(session, questions, chips);
    return;
  }
  renderPRView();
  // The coordinator shows its briefing, and its terminal only once asked for.
  if (isCoordSession(session) && !COORD_TERM) { closeTerminal(); return; }
  mountTerminal(session, true);
}

/* Put the compose sheet back to writing a new prompt. Called from every path that
   closes it, since a sheet dismissed mid-edit would otherwise save over that card. */
function composeReset() {
  el("todo-prompt").release();
  // A card's own text must not turn up as the next new prompt.
  if (TODO_EDITING) el("todo-prompt").value = "";
  TODO_EDITING = null;
  COMPOSE_REPO = null;
  const head = el("compose-head");
  if (head) head.innerHTML = `New task<span class="mono" data-keycap="new">${esc(shortcutLabel("new"))}</span>`;
  const note = el("compose-note");
  if (note) note.hidden = true;
  const save = el("todo-save");
  if (save) save.textContent = "Save";
  TODO_SKILLS_ALL = false;
  if (el("todo-skills")) el("todo-skills").hidden = true;
}

/* The new prompt being written on each repo's page, with its picks, kept in this browser so it
   outlives a reload. */
const COMPOSE_DRAFT_KEY = "board.composedrafts";
// The prompt this tab last stored or restored. Box text equal to it is not newer than the
// stored draft, which another tab may have replaced.
let COMPOSE_SYNCED = null;
// The box's text and picks while it has a file on its way, one that did not arrive, or one that
// landed beside another tab's draft. Storage keeps no draft of a box that holds only such a file.
let COMPOSE_FILE_DRAFT = null;

/* Whether the box last held a file and no text. */
const composeFileAlone = () => !!COMPOSE_FILE_DRAFT && !COMPOSE_FILE_DRAFT.text.trim();

/* Whether the box holds a file that is stored nowhere else: one that has not arrived, or one that
   landed beside a draft another tab stored. */
function composeHoldsFile() {
  const box = el("todo-prompt"), text = box.value;
  return unfinishedFiles(box) || (!!COMPOSE_FILE_DRAFT && !!text.trim() && text !== COMPOSE_SYNCED);
}

/* Whether the box holds a new prompt that was never stored, as when storing it failed. */
function composeUnstored() {
  const text = el("todo-prompt").value;
  return !TODO_EDITING && !!text.trim() && text !== COMPOSE_SYNCED;
}

function composeDraft() {
  return (STATE && storedIn(COMPOSE_DRAFT_KEY)[repoKey("new")]) || null;
}

/* Keeps what the open sheet holds as the draft, or drops the draft once the prompt is empty.
   An empty sheet leaves a draft that another tab stored. An edited card is no draft, since the
   card still has its text. Never called by a redraw, which can fall back to this page's repo
   while the draft's own is not read. When a file `landed` in the box, a draft that another tab
   stored stays and is offered, since nobody typed here. */
function keepComposeDraft(landed = false) {
  if (!STATE || TODO_EDITING || el("compose").hidden) return;
  const box = el("todo-prompt"), other = otherDraft();
  const draft = { repo: COMPOSE_REPO, text: box.value, cmd: TODO_CMD, model: el("todo-model").value,
    effort: el("todo-effort").value, category: el("todo-category").value };
  COMPOSE_FILE_DRAFT = (landed && other) || unfinishedFiles(box) ? draft : null;
  if (landed && other) { offerOtherDraft(); return; }
  if (!draft.text.trim() && other) return;
  storeComposeDraft(draft);
}

function storeComposeDraft(draft) {
  // Without a snapshot the project is unknown, and so is the draft's key.
  if (!STATE) return;
  const drafts = storedIn(COMPOSE_DRAFT_KEY);
  delete drafts[repoKey("new")];
  if (draft.text.trim()) drafts[repoKey("new")] = draft;
  try {
    localStorage.setItem(COMPOSE_DRAFT_KEY, JSON.stringify(drafts));
    // A blank box can still hold a file on its way, which must not count as a stored prompt.
    COMPOSE_SYNCED = draft.text.trim() ? draft.text : "";
  } catch (e) { /* forgotten on reload */ }
}

/* Forgets the draft of the prompt being sent. A draft another tab stored since then stays, and
   the next open shows it. */
function dropSentDraft() {
  const draft = composeDraft();
  if (draft && draft.text === COMPOSE_SYNCED) storeComposeDraft({ text: "" });
  COMPOSE_SYNCED = "";
}

/* The text of the new prompt not sent yet, or "". Box text equal to `COMPOSE_SYNCED` is not newer
   than the draft, and after a reload the box is empty, so the draft counts in both cases. A file
   that is not in the text yet does not count here, so callers check `unfinishedFiles` too. */
function unsentPrompt() {
  const text = el("todo-prompt").value;
  return (text.trim() && text !== COMPOSE_SYNCED ? text : (composeDraft() || { text: "" }).text).trim();
}

/* Fills the open sheet with the draft and its picks, unless the box holds a prompt
   that was never stored, which then becomes the draft. A box with a file that is stored nowhere
   else stays as it is and gets its own picks back. */
function restoreCompose() {
  const box = el("todo-prompt"), draft = composeDraft(), text = box.value;
  if (composeHoldsFile()) {
    const own = COMPOSE_FILE_DRAFT && { ...COMPOSE_FILE_DRAFT, text };
    if (own) fillCompose(own); else renderCompose();
    offerOtherDraft();
    // Another tab's draft stays, and a prompt that tab sent is not stored again.
    if (draft || text === COMPOSE_SYNCED) return;
    // The sheet can show this page's repo while the prompt's own is not read.
    if (own) storeComposeDraft(own); else keepComposeDraft();
    return;
  }
  COMPOSE_FILE_DRAFT = null;
  if (draft && (!text.trim() || text === draft.text || text === COMPOSE_SYNCED)) {
    COMPOSE_SYNCED = draft.text;
    fillCompose(draft);
    return;
  }
  // The text was stored and its draft is gone, so another tab sent or emptied this prompt.
  if (STATE && !draft && text && text === COMPOSE_SYNCED) {
    box.value = "";
    // The next prompt must not go to the repo or model picked for that one.
    pickComposeRepo(null);
  }
  renderCompose();
  // Text typed before the first snapshot is about to replace a draft that was never shown.
  const other = !TODO_EDITING && !el("compose").hidden && box.value.trim() ? otherDraft() : null;
  if (other) offerPrompt(other, "You had another unsent task prompt when you typed this one");
  keepComposeDraft();
}

/* The draft another tab stored, or null when the stored one is this tab's. */
function otherDraft() {
  const draft = composeDraft();
  return draft && draft.text !== COMPOSE_SYNCED ? draft : null;
}

/* Offers the draft another tab stored, which a box that keeps its file does not show. That tab
   can store newer text before the press, and this one can replace the draft with its own. */
function offerOtherDraft() {
  const draft = otherDraft();
  if (draft) offerPrompt(draft, "Another tab has a newer unsent task prompt. This one still holds a file", () => otherDraft() || draft);
}

/* The other repo the draft goes to while it is not read yet, or null. */
function unreadDraftRepo() {
  const { repo } = composeDraft() || {};
  return HOSTED && repo && !REPO_READS.has(repo) ? repo : null;
}

/* Offers the draft back when text typed before its repo is read is about to replace it. */
function offerUnreadDraft() {
  const repo = !TODO_EDITING && el("todo-prompt").value.trim() && unreadDraftRepo(), draft = repo && composeDraft();
  if (!draft || draft.text === COMPOSE_SYNCED) return;
  offerPrompt(draft, `Your unsent prompt for ${repoLabel(repo)} was still loading when you typed this one`);
}

/* Opens the sheet for a new prompt. The other repo its draft goes to is read first, since
   the sheet can only point at a repo it has read. It stays shut when the reader has opened
   something else by then. */
async function openCompose() {
  const opening = BOARD_OPEN, repo = unreadDraftRepo();
  if (repo) await readRepo(repo);
  if (opening === BOARD_OPEN) todoAction("open");
}

/* Shows in the open sheet the draft another tab stored, or empties it when that tab sent the
   prompt. Newer text in the sheet stays. So does a file that is stored nowhere else, and the
   other draft is offered then. */
async function refreshCompose() {
  const box = el("todo-prompt"), open = () => STATE && !TODO_EDITING && !el("compose").hidden;
  const synced = () => open() && !unfinishedFiles(box) && (!box.value.trim() || box.value === COMPOSE_SYNCED);
  const repo = synced() && unreadDraftRepo();
  if (repo) await readRepo(repo);
  if (synced()) restoreCompose();
  else if (open() && composeHoldsFile()) offerOtherDraft();
}

// Only a change made by another tab is heard here.
window.addEventListener("storage", ev => {
  if (ev.key === COMPOSE_DRAFT_KEY) refreshCompose();
  if (ev.key === ASK_DRAFT_KEY) refreshAskBoxes();
});

/* --- the command a prompt is typed after ------------------------------------ */

// The command the compose sheet's prompt is typed after, such as "/pr", or "" for none.
// Null while a sheet opened before the first snapshot waits to learn the work prefix.
let TODO_CMD = "";
// The row the command list marks, and whether a click on the command opened it with every row.
let TODO_SKILL = 0;
let TODO_SKILLS_ALL = false;

/* The snapshot of the repo the compose sheet writes to. */
function composeState() {
  const read = COMPOSE_REPO && REPO_READS.get(COMPOSE_REPO);
  return read ? read.state : STATE;
}

/* A setting of the repo the compose sheet writes to. */
function composeSetting(key) {
  const state = composeState();
  return state === STATE ? boardSetting(key) : ((state && state.settings) || {})[key];
}

function workPrefixCommand() {
  const state = composeState();
  return (((state && state.project) || {}).work_prefix || "").trim();
}

/* The agent model `id` runs on, the board's default model without one. No model is Claude,
   as on the board. `models` and `standard` are another repo's list and default. */
function modelAgent(id, models = boardModels(), standard = boardSetting("model")) {
  const wanted = id || standard || "";
  const found = models.find(m => m.id === wanted);
  if (found) return found.agent;
  return wanted === "antigravity:neon" ? "antigravity" : /^codex(:|$)/.test(wanted) ? "codex" : "claude";
}

/* The model a new task gets when its card picks none, or "" without a default. */
function taskDefault() {
  // Without the fallback `personalValues` would read the layers of the repo on screen.
  const layers = composeSetting("personal") || { all: {}, repo: {} };
  return personalValues("repo", layers).job_work || composeSetting("model");
}

/* The model the sheet's prompt would run on, or "" for Claude's own default. */
const composeModel = () => (el("todo-model") || { value: "" }).value
  || defaultModel({ model: taskDefault(), config_model: composeSetting("config_model") });

/* The agent the sheet's model runs on. */
const composeAgent = () => modelAgent((el("todo-model") || { value: "" }).value,
  boardModels(composeState()), taskDefault());

function composeSigil() {
  return (AGENT_SPECS[composeAgent()] || AGENT_SPECS.claude).sigil;
}

/* `cmd` written the way the sheet's agent calls a skill, as the board writes the work prefix. */
function composeCall(cmd) {
  return /^[/$][A-Za-z0-9]/.test(cmd) ? composeSigil() + cmd.slice(1) : cmd;
}

/* The commands and skills the sheet's agent last listed on the sheet's board, or `agent` on
   the board `state` is of. */
function composeSkills(agent = composeAgent(), state = composeState()) {
  return ((state && state.skills) || {})[agent] || [];
}

/* A saved card's command and the text after it. A plain card starts with a command only
   when its first word is one the agent listed, so a path is never read as one. */
function composeSplit(item) {
  const prefix = workPrefixCommand();
  if (!item.plain) return [prefix, item.prompt];
  const m = /^[/$]([\w:-]+)(?:\s+|$)/.exec(item.prompt);
  const known = m && (composeSkills().some(s => s.name === m[1]) || composeCall(m[0].trim()) === composeCall(prefix));
  return known ? [`/${m[1]}`, item.prompt.slice(m[0].length)] : ["", item.prompt];
}

/* The prompt to store for `text` under the sheet's command, and whether it skips the work
   prefix. A command alone is a prompt, the work prefix alone is not. */
function composePrompt(text) {
  const prefix = workPrefixCommand(), cmd = composeCall(TODO_CMD), body = text.trim();
  const asPrefix = !!prefix && cmd === composeCall(prefix);
  if (asPrefix || !cmd) return { prompt: body, plain: !!prefix && !asPrefix };
  return { prompt: `${cmd} ${body}`.trim(), plain: !!prefix };
}

/* The rows the command list shows, or null while it is shut. */
function composeSkillMatches() {
  if (composeAgent() === "antigravity") return null;
  const skills = composeSkills(), sigil = composeSigil();
  if (TODO_SKILLS_ALL) return skillMatches(skills, sigil, sigil);
  return TODO_CMD ? null : skillMatches(skills, sigil, el("todo-prompt").value);
}

function renderComposeSkills() {
  const box = el("todo-skills"), list = composeSkillMatches();
  box.hidden = !list || !list.length;
  if (box.hidden) return;
  TODO_SKILL = Math.min(TODO_SKILL, list.length - 1);
  renderSkillList(box, list, composeSigil(), TODO_SKILL, s => `data-todo="cmdset" data-id="${esc(s.name)}"`);
}

function renderComposeModel() {
  const logo = el("todo-model-logo");
  if (!logo) return;
  const agent = composeAgent();
  const wanted = providerLogo(agent, (AGENT_SPECS[agent] || {}).name);
  if (logo.innerHTML !== wanted) logo.innerHTML = wanted;
}

/* Offers the levels the sheet's model takes, with `pick` chosen unless the model lacks it. */
function renderComposeEffort(pick = el("todo-effort").value) {
  drawStartEffort("todo-effort", composeModel(), pick, composeSetting("effort"), composeState());
}

/* Puts a prompt's own model and effort in the sheet, or the board's defaults for none. */
function setComposePicks(model, effort) {
  el("todo-model").value = model || "";
  renderComposeEffort(effort || "");
}

/* Moves the command with the prompt's first line as the box scrolls, and cuts off the part
   that has scrolled past the box's top edge. */
function placeComposeCmd() {
  const tag = el("todo-cmd"), top = el("todo-prompt").scrollTop;
  tag.style.transform = top ? `translateY(${-top}px)` : "";
  tag.style.clipPath = top > tag.offsetTop ? `inset(${top - tag.offsetTop}px 0 0)` : "";
}

/* The tabs of the repos a new prompt can go to under a host: this one and every other one read,
   in the bar's order and with the bar's keys. */
function composeTabs() {
  if (!HOSTED || TODO_EDITING) return [];
  return repoTabs().filter(({ board }) => board.name === HOSTED.name || REPO_READS.has(board.name));
}

/* A tab per repo the prompt can go to, with the sheet in the picked repo's colours. */
function renderComposeRepos() {
  const row = el("compose-repos"), tabs = composeTabs();
  // A repo that stopped or left the bar is no longer read, so the prompt goes back to this one.
  if (COMPOSE_REPO && !tabs.some(t => t.board.name === COMPOSE_REPO)) {
    const gone = repoLabel(COMPOSE_REPO);
    pickComposeRepo(null);
    // A board that restarts can read as stopped too, so the writer is told before pressing Start.
    if (!el("compose").hidden) toast(`${gone} stopped or was hidden, so this prompt now goes to ${repoLabel(HOSTED.name)}`, null, true);
    return;
  }
  row.hidden = tabs.length < 2;
  const html = row.hidden ? "" : tabs.map(tab => `<button class="seg" role="tab" data-todo="repo" data-id="${esc(tab.board.name)}"`
    + ` aria-selected="${tab.board.name === (COMPOSE_REPO || HOSTED.name)}">${tabName(tab, { reserveBold: true })}${tabKey(tab)}</button>`).join("");
  if (row.innerHTML !== html) row.innerHTML = html;
  // Painted on every draw, so a change of theme reaches it too.
  if (HOSTED) paintAsRepo(el("compose-card"), COMPOSE_REPO);
}

/* Points the sheet at repo `name`, or this page's repo for null: its colours, its command, its
   models and its categories. */
function pickComposeRepo(name) {
  // A prompt waiting for its files would otherwise go to the new repo by itself.
  el("todo-prompt").release();
  COMPOSE_REPO = HOSTED && name !== HOSTED.name ? name : null;
  TODO_CMD = STATE ? workPrefixCommand() : null;
  TODO_SKILLS_ALL = false;
  renderModels();
  setComposePicks();
  el("todo-category").value = "";
  renderCompose();
}

/* Whether `kept` is the edited text of a card that is still on the board. */
const editsCard = kept => !!kept.id && ((STATE && STATE.todos) || []).some(t => t.id === kept.id);

/* Opens the sheet on `kept`, a prompt a board did not take. An edit opens on its card again,
   or as a new prompt once that card is gone. */
function reopenPrompt(kept) {
  if (editsCard(kept)) {
    composeReset();
    // Dropping what the box held was already confirmed, so the edit must not ask again.
    el("todo-prompt").value = "";
    COMPOSE_FILE_DRAFT = null;
    todoAction("edit", kept.id);
    fillCompose(kept);
    return;
  }
  const box = el("todo-prompt");
  // Replaced below, so the sheet must not open on the text and files it had.
  if (box.value !== kept.text) box.value = "";
  todoAction("open");
  fillCompose(kept);
  storeComposeDraft(kept);
}

/* Puts `kept`, a prompt with its repo and picks, in the open sheet. */
function fillCompose(kept) {
  const box = el("todo-prompt");
  // Writing the same text again would drop a file still on its way into the box.
  if (box.value !== kept.text) box.value = kept.text;
  // An edited card stays on this page's repo.
  if (!TODO_EDITING) pickComposeRepo(kept.repo);
  // A repo that stopped meanwhile leaves the sheet on this one, where its picks mean nothing.
  if (COMPOSE_REPO !== kept.repo) return;
  // A draft written before the first draw has no command yet, and keeps this repo's own.
  TODO_CMD = kept.cmd ?? TODO_CMD;
  // Rebuilt for the prompt's model, since a list without it would fall back to the default.
  renderModels(kept.model || "");
  setComposePicks(kept.model, kept.effort);
  el("todo-category").value = kept.category || "";
  renderCompose();
}

/* Whether opening `kept` would lose text or a file: changes to the card being edited, or a new
   prompt not sent yet. */
function losesText(kept) {
  if (composeHoldsFile()) return true;
  if (TODO_EDITING) {
    const text = el("todo-prompt").value, item = ((STATE && STATE.todos) || []).find(t => t.id === TODO_EDITING);
    if (text !== kept.text && text !== (item ? composeSplit(item)[1] : "")) return true;
  }
  // An edit leaves the draft alone, but takes the box from a prompt that is not stored.
  if (editsCard(kept)) return composeUnstored();
  // While a card is edited, the box has the card's text and only the draft has the new prompt.
  const unsent = (TODO_EDITING ? (composeDraft() || { text: "" }).text : unsentPrompt()).trim();
  return !!unsent && unsent !== kept.text.trim();
}

// Sends still running, and prompts waiting on a confirm, that a reload would lose.
let PROMPTS_HELD = 0;

/* Says `why` the prompt `kept` is not in the sheet, with a button that opens it. `newest` gives
   the prompt to open when that can change while the offer is shown. */
function offerPrompt(kept, why, newest = () => kept) {
  toast(why, async () => {
    PROMPTS_HELD++;
    try {
      if (!losesText(newest()) || await askConfirm("Replace your unsaved task prompt with this one?", { ok: "Replace" })) reopenPrompt(newest());
      // Only the toast still has the prompt.
      else offerPrompt(kept, why, newest);
    } finally { PROMPTS_HELD--; }
  }, true, "Open the prompt", Infinity);
}

/* Says why a board did not take `kept`, and gives the prompt back. `offer` leaves
   opening it to a press on the toast. */
function returnPrompt(kept, why, offer) {
  // A prompt begun since then is not written over unasked. An edit leaves the draft alone.
  const ask = offer || !el("compose").hidden || composeHoldsFile() || composeUnstored()
    || (!editsCard(kept) && !!unsentPrompt());
  if (ask) { offerPrompt(kept, why); return; }
  toast(why, null, true);
  reopenPrompt(kept);
}

/* Draws the command in front of the prompt, the way back to the work prefix once it is
   removed, and the command list. */
function renderCompose() {
  renderComposeRepos();
  // The board leaves the work prefix off a Google session, so the sheet hides it. The card still
  // keeps it for another model.
  const google = composeAgent() === "antigravity", call = composeCall(TODO_CMD);
  const cmd = google && call === composeCall(workPrefixCommand()) ? "" : call;
  const prefix = google ? "" : workPrefixCommand();
  el("todo-cmd").hidden = !cmd;
  el("todo-cmd-name").textContent = cmd;
  el("todo-cmd-add").hidden = !!cmd || !prefix;
  el("todo-cmd-add").textContent = `+ ${composeCall(prefix)}`;
  // The command sits over the first line, so that line starts after it.
  el("todo-prompt").style.textIndent = cmd ? `${(el("todo-cmd").offsetWidth || 0) + 6}px` : "";
  placeComposeCmd();
  renderComposeModel();
  renderComposeEffort();
  renderComposeSkills();
}

const COMPOSE_CMD_ACTS = {
  attach() { pickFiles(el("todo-prompt")); },
  cmdpick() {
    TODO_SKILLS_ALL = !TODO_SKILLS_ALL;
    const list = composeSkillMatches() || [];
    if (TODO_SKILLS_ALL && !list.length) {
      TODO_SKILLS_ALL = false;
      toast(composeAgent() === "antigravity" ? "Commands can't be picked for Gemini."
        : "No commands to pick yet. They show once a session on this board has started.");
    }
    TODO_SKILL = Math.max(0, list.findIndex(s => composeCall(`/${s.name}`) === composeCall(TODO_CMD)));
    renderComposeSkills();
    el("todo-prompt").focus();
  },
  cmdset(name) {
    // A command picked while typing replaces what was typed to find it.
    if (!TODO_SKILLS_ALL) el("todo-prompt").value = "";
    TODO_CMD = `/${name}`;
    TODO_SKILLS_ALL = false;
    renderCompose();
    keepComposeDraft();
    el("todo-prompt").focus();
  },
  cmdclear() {
    TODO_CMD = "";
    TODO_SKILLS_ALL = false;
    renderCompose();
    keepComposeDraft();
    el("todo-prompt").focus();
  },
  cmdadd() {
    TODO_CMD = workPrefixCommand();
    renderCompose();
    keepComposeDraft();
    el("todo-prompt").focus();
  },
  repo(name) {
    if (name !== (COMPOSE_REPO || HOSTED.name)) { pickComposeRepo(name); keepComposeDraft(); }
    el("todo-prompt").focus();
  },
};

/* Handles a key in the prompt box while the command list is open, and Backspace at the
   start, which removes the command. */
function composeKey(ev) {
  const list = el("todo-skills").hidden ? null : composeSkillMatches();
  if (list && list.length && !ev.isComposing) {
    const step = { ArrowDown: 1, ArrowUp: list.length - 1 }[ev.key];
    if (step) { TODO_SKILL = (TODO_SKILL + step) % list.length; renderComposeSkills(); ev.preventDefault(); return; }
    if ((ev.key === "Enter" && !ev.metaKey && !ev.ctrlKey) || ev.key === "Tab") {
      ev.preventDefault();
      ev.stopPropagation();
      COMPOSE_CMD_ACTS.cmdset(list[TODO_SKILL].name);
      return;
    }
    // Shuts the list, not the sheet.
    if (ev.key === "Escape") { TODO_SKILLS_ALL = false; el("todo-skills").hidden = true; ev.stopPropagation(); return; }
  }
  const box = ev.target;
  if (ev.key === "Backspace" && !el("todo-cmd").hidden && box.atStart()) {
    ev.preventDefault();
    COMPOSE_CMD_ACTS.cmdclear();
  }
}

el("todo-prompt").addEventListener("keydown", composeKey);
el("todo-prompt").addEventListener("scroll", placeComposeCmd);
el("todo-prompt").addEventListener("input", ev => {
  TODO_SKILL = 0;
  TODO_SKILLS_ALL = false;
  renderComposeSkills();
  // A file can land after the sheet was closed, when only the draft still has the prompt's picks.
  const shut = STATE && el("compose").hidden && !TODO_EDITING, draft = shut && composeDraft();
  if (!shut) { offerUnreadDraft(); keepComposeDraft(!!ev?.landed); }
  else if (draft && draft.text === COMPOSE_SYNCED) storeComposeDraft({ ...draft, text: el("todo-prompt").value });
  // The sheet held only this file, so there was no draft yet. One that another tab stored stays.
  else if (composeFileAlone()) {
    if (!draft) storeComposeDraft({ ...COMPOSE_FILE_DRAFT, text: el("todo-prompt").value });
  }
  // Another tab replaced or removed this prompt's draft, so the next open must not store it again.
  // Beside a replacement, a file that landed here is stored nowhere else, so the box stays unsynced.
  else if (COMPOSE_SYNCED && !(draft && COMPOSE_FILE_DRAFT)) COMPOSE_SYNCED = el("todo-prompt").value;
});
el("compose").addEventListener("change", () => keepComposeDraft());
el("todo-model").addEventListener("change", () => {
  const level = el("todo-effort").value, state = composeState();
  renderCompose();
  if (level && modelLacksEffort(composeModel(), level, state)) toast(noEffortText(modelName(composeModel(), boardModels(state)), level));
});
// A click anywhere else in the sheet shuts the full list.
el("compose").addEventListener("click", ev => {
  if (!TODO_SKILLS_ALL || ev.target.closest("#todo-skills, #todo-cmd-name")) return;
  TODO_SKILLS_ALL = false;
  renderComposeSkills();
});

/* Sends a card action to this repo's board, or to repo `repo`'s through the host. */
async function postTodo(payload, repo = null) {
  const res = await fetch(repo ? repoUrl(repo, "api/todo") : `${API}todo`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify(payload),
  });
  return { res, body: await res.json().catch(() => ({})) };
}

/* `opening` is `BOARD_OPEN` when the reader asked. The session this starts, or the prompt the
   board did not take, opens only while nothing else was opened since. It is offered otherwise. */
async function todoAction(kind, id, confirmed = null, opening = BOARD_OPEN) {
  if (kind === "workprs") { toggleWorkFold(WORK_UNFOLDED, id); return; }
  if (kind === "whatsleft") { askWhatsLeft(id); return; }
  if (kind === "workprompt") { toggleWorkFold(WORK_PROMPTS_OPEN, id); return; }
  if (kind === "open") {
    // Reset here too: the sheet can be dismissed without a close, by a session opened
    // over it or a reload restoring the view.
    composeReset();
    el("compose").hidden = false;
    navigate("todo");
    // The command is per prompt, so it goes back to the work prefix on every open.
    TODO_CMD = STATE ? workPrefixCommand() : null;
    // Rebuilt here too, for a dialog opened before the first snapshot.
    if (el("todo-category")) el("todo-category").value = "";
    renderModels();
    setComposePicks();
    restoreCompose();
    el("todo-prompt").focus();
    return;
  }
  if (kind === "edit") {
    if ((composeHoldsFile() || composeUnstored())
        && !await askConfirm("Your unsent task prompt has text or a file that is not saved. Editing this card drops it.",
          { ok: "Edit the card", danger: true })) return;
    const item = ((STATE && STATE.todos) || []).find(t => t.id === id);
    if (!item) { toast("that card is not on the board any more", null, true); return; }
    TODO_EDITING = id;
    COMPOSE_FILE_DRAFT = null;
    el("compose-head").textContent = "Edit task";
    el("todo-save").textContent = "Save";
    renderModels(item.model || "");
    setComposePicks(item.model, item.effort);
    [TODO_CMD, el("todo-prompt").value] = composeSplit(item);
    const note = el("compose-note");
    if (note) {
      note.hidden = !item.session;
      note.textContent = "This card's session already has the old prompt. "
        + "Editing changes what a later start would send, not the conversation running now.";
    }
    el("compose").hidden = false;
    navigate("todo");
    renderCompose();
    const box = el("todo-prompt");
    box.focus();
    box.setSelectionRange(box.value.length, box.value.length);
    return;
  }
  if (kind === "close") { el("compose").hidden = true; composeReset(); setViewHash(shownHash()); return; }
  if (Object.hasOwn(COMPOSE_CMD_ACTS, kind)) { COMPOSE_CMD_ACTS[kind](id); return; }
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
  if (kind === "delete") { await confirmDeleteWork(id); return; }
  let payload = null;
  let editedId = null;
  // Another repo's board, for a new prompt written for it.
  let repo = null;
  // The prompt as written, given back when the board does not take it.
  let kept = null;
  if (kind === "add" || kind === "addstart") {
    const box = el("todo-prompt");
    if (box.holdFor(el(kind === "add" ? "todo-save" : "todo-start"), () => todoAction(kind))) return;
    const { prompt, plain } = composePrompt(box.value || "");
    if (!prompt) { toast("write the prompt first", null, true); return; }
    const model = (el("todo-model") || { value: "" }).value || null;
    const effort = el("todo-effort").value || null;
    if (TODO_EDITING) {
      payload = { action: "edit", id: TODO_EDITING, prompt, plain, model, effort };
    } else {
      payload = { action: "add", prompt, start: kind === "addstart",
        plain, category: (el("todo-category") || { value: "" }).value || null,
        // Empty follows the board's default, resolved at start rather than copied now.
        model, effort };
    }
    // Kept before the reset clears them: Start while editing saves, then starts this card.
    editedId = TODO_EDITING;
    repo = TODO_EDITING ? null : COMPOSE_REPO;
    kept = { id: TODO_EDITING, repo, text: box.value, cmd: TODO_CMD, model, effort, category: payload.category };
    if (!TODO_EDITING) dropSentDraft();
    box.value = "";
    el("compose").hidden = true;
    composeReset();
    setViewHash(shownHash());
  } else if (kind === "rename") {
    const item = ((STATE && STATE.todos) || []).find(t => t.id === id);
    if (!item) { toast("that card is not on the board any more", null, true); return; }
    const title = await askText("Name this card. Leave it empty to go back to its automatic title.",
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
    const what = item ? `\n\n“${cardName(item)}”` : "";
    const live = item && item.running ? "\n\nIts session keeps running — this only removes the card." : "";
    if (!await askConfirm(`Remove this saved prompt?${what}${live}`, { ok: "Remove", danger: true })) return;
    if (confirmed) confirmed();
    payload = { action: "remove", id };
  }
  if (!payload) return;
  const from = repo ? `${repoLabel(repo)}: ` : "";
  const holds = kept ? 1 : 0;
  PROMPTS_HELD += holds;
  try {
    let { res, body } = await postTodo(payload, repo);
    if (!res.ok && body.retry) {
      if (!await askConfirm(body.error, { ok: "Start again" })) return;
      ({ res, body } = await postTodo({ ...payload, again: true }, repo));
    }
    const said = body.message || body.error || `that did not work (${res.status})`;
    if (kept && !res.ok) {
      // A start refused with 409 has usually saved the card, so a second press could save it twice.
      returnPrompt(kept, from + said, opening !== BOARD_OPEN || (payload.start && res.status === 409));
      if (repo) readBoards(); else { ETAG = null; await poll(); }
      return;
    }
    if (repo) {
      // Its card is on that repo's board, so that is where it opens.
      const started = body.session;
      toast(from + said, started ? () => openRepo(repo, `work=${body.session}`) : null,
        !body.ok, started ? "Open it" : null);
      readBoards();
      return;
    }
    // Taken, so a failure while drawing it must not offer the prompt again.
    kept = null;
    if (res.ok) noteSessionView(body.session, body);
    const undo = body.removed ? () => todoAction("restore", body.removed) : null;
    // A start from the sheet offers the way in rather than taking the reader there.
    const started = res.ok && body.session && kind === "addstart";
    toast(said, started ? () => openWorkSession(body.session) : undo, !(res.ok && body.ok), started ? "Open it" : null);
    ETAG = null;
    await poll();
    // The whole board: the overview cards may show the removed prompt too.
    render(true);
    if (res.ok && body.session && kind !== "addstart") {
      const open = () => openWorkSession(body.session);
      if (opening === BOARD_OPEN) open();
      else toast(said, open, !body.ok, "Open it");
    }
    if (res.ok && body.ok && editedId && kind === "addstart") {
      await todoAction("start", editedId, null, opening);
    }
  } catch {
    if (kept) returnPrompt(kept, `${from}the board did not answer`, opening !== BOARD_OPEN);
    else toast("the board did not answer", null, true);
  } finally { PROMPTS_HELD -= holds; }
}

/* Close a pull request's sessions and keep its card. The next open resumes their
   conversations. Refused on a closed card, which is drawn from those sessions. */
async function parkPR(number) {
  try {
    const res = await fetch(`${API}pr/park`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ pr: String(number) }),
    });
    const body = await res.json().catch(() => ({}));
    if (!res.ok || !body.ok) { toast(body.error || `that did not work (${res.status})`, null, true); return; }
    toast(body.message || `#${number} parked`);
    // The session was just ended, so the view closes rather than show a dead pane.
    closeView(`pr=${number}`);
    ETAG = null;
    await poll();
    render(true);
  } catch { toast("the board did not answer", null, true); }
}

/* Put a dismissed pull request's card back. The board reopens its sessions, with their
   conversations, since a closed card is drawn from them. */
async function restorePR(number) {
  try {
    const res = await fetch(`${API}pr/restore`, {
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
  if (await switchPR(`${API}pr/pin`, { pr, pinned: want }, apply, want)) refreshWorkflow(true);
}

/* Hands a pull request to the coordinator, or takes it back. `choice` is what the board
   stores. Undo passes the one from before the press, where null means none was made. */
async function handPR(number, want, choice = want) {
  const pr = String(number);
  const pull = (STATE.pulls || []).find(p => String(p.number) === pr);
  const before = pull?.handed ?? null;
  const apply = value => {
    HAND_PENDING.set(pr, { want: value, choice: value === want ? choice : before, at: Date.now() });
    renderMergeQueue();
    renderPRView();
  };
  if (!await switchPR(`${API}pr/hand`, { pr, handed: choice }, apply, want)) return;
  // A press before the next poll, such as Undo, reads this as its own `before`.
  if (pull) pull.handed = choice;
  // Undoing a first hand over returns the card to its default column, which can be Stale.
  const place = choice === null ? "where it was" : "in WIP";
  toast(want ? `#${pr} is with the coordinator, which picks it up on its next pass` : `#${pr} is back ${place}, and the coordinator leaves it alone`,
    () => handPR(pr, !want, before));
  ETAG = null;
  poll();
}

/* Draws a pull request's switch with `apply` at once, then asks the board, and puts it back
   when the board refuses. Returns whether the board took it. */
async function switchPR(route, payload, apply, want) {
  apply(want);
  let refused = "the board did not answer";
  try {
    const res = await fetch(route, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(payload),
    });
    const body = await res.json().catch(() => ({}));
    if (res.ok && body.ok) return true;
    refused = body.error || `that did not work (${res.status})`;
  } catch {}
  apply(!want);
  toast(refused, null, true);
  return false;
}

// Drop the cached merge-queue read so the next poll goes to GitHub. The new answer
// lands on the following poll, so the button does not claim freshness.
async function refreshMergeQueue() {
  const btn = el("mq-refresh");
  if (btn) btn.disabled = true;
  try {
    const res = await fetch(`${API}refresh`, {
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
/* Task cards whose session is being deleted, alone or with a removed pull request card, mapped like
   `REMOVING`. They stay off the board from the choice on, so one does not show again
   while the board ends it, and leave the map once a poll no longer carries them. */
let ENDING_WORK = new Map();
let POLL_SEQ = 0;
// The newest poll whose answer the page took.
let POLL_TAKEN = 0;

/* Lets go of every removal, pick and answer the board confirmed before poll `seq` was issued. */
function settleConfirmed(seq) {
  for (const [key, held] of BOARD_SETTING_HELD) {
    if (held.after !== null && seq > held.after) BOARD_SETTING_HELD.delete(key);
  }
  for (const removals of [REMOVING, ENDING_WORK]) {
    for (const [key, after] of removals) {
      if (after !== null && seq > after) removals.delete(key);
    }
  }
  for (const [key, { after }] of COORD_ANSWERED) {
    if (seq <= after) continue;
    COORD_ANSWERED.delete(key);
    // The question can wait again although the snapshot is unchanged, so the board must be redrawn.
    CONTENT_VERSION = null;
  }
}

/* A shortcut never fires over a text box, where ⌘Z already means undo the typing. */
function isTyping(target) {
  if (!target) return false;
  const tag = (target.tagName || "").toLowerCase();
  return tag === "input" || tag === "textarea" || target.isContentEditable === true;
}

/* Whether a task card's session may be in the middle of something. The board counts one as at
   rest only after a minute at its prompt, so a session that just finished still says yes. So
   does one stopped on a menu, an approval or a question, because its turn is still open, one
   whose plan waits for approval, and one with a workflow or a build in the background. */
function mayBeWorking(t) {
  return !!(t.running || t.session_unknown)
    && (!WORK_ATTENTION[t.id] || WORK_CHOOSING[t.id] || WORK_BACKGROUND.has(t.id)
      || !!(WORK_WAITS[t.id] || {}).plan);
}

/* The other pull requests on the board that still hold this task card. */
function otherPRs(t, number) {
  const key = String(number);
  return workPRs(t.id).filter(n => n !== key && !PENDING_DISMISS.has(n) && !REMOVING.has(n));
}

/* The task cards that go with this merged or closed card. One that is pinned, or has another pull
   request on the board, stays, even while a filter or a hidden column leaves that one undrawn. */
function leavingTodos(number) {
  return foldedTodos(number).filter(t => !t.pinned && !otherPRs(t, number).length);
}

/* Whether a merged or closed card holds back its exit, because a session still prints. One
   whose leaving task session may be working offers the exit, since that asks first. */
function exitWithheld(number) {
  return WF_BUSY.has(String(number)) && !leavingTodos(number).some(mayBeWorking);
}

/* Remove a merged or closed card. With task sessions that go with it, it first asks whether they
   go too. A session that stays is never offered for removal, only named with the reason. */
async function confirmDismissPR(number) {
  const key = String(number);
  if (PENDING_DISMISS.has(key)) return;
  const leaving = leavingTodos(key);
  if (!leaving.length) { dismissPR(key); return; }
  const staying = foldedTodos(key).filter(t => !leaving.includes(t));
  const one = leaving.length === 1;
  const live = leaving.some(mayBeWorking);
  const why = t => t.pinned ? "it is pinned" : `it is also on ${otherPRs(t, key).map(n => `#${n}`).join(", ")}`;
  const pick = await askChoice(
    `Remove #${key} and its task${one ? "" : "s"}?`
    + (live ? ` ${one ? "It" : "One"} may still be working, and removing it stops what it is doing.` : "")
    + (WF_BUSY.has(key) ? " The card's own sessions are still printing, and removing the card stops them." : "")
    + "\n\n" + leaving.map(t => `“${cardName(t)}”`).join("\n")
    + (staying.length ? "\n\n" + staying.map(t => `“${cardName(t)}” stays, ${why(t)}.`).join("\n") : ""),
    [{ value: "keep", label: one ? "Keep session" : "Keep sessions" },
     { value: "both", label: "Remove both", danger: true, focus: true }]);
  if (pick) dismissPR(key, pick === "both" ? leaving.map(t => t.id) : []);
}

/* `work` holds the ids of task cards whose sessions end with this one. */
function dismissPR(number, work = []) {
  const key = String(number);
  if (PENDING_DISMISS.has(key)) return;
  const kept = foldedTodos(key).length - work.length;
  PENDING_DISMISS.set(key, {
    at: Date.now(),
    timer: setTimeout(() => reallyDismissPR(key), DISMISS_GRACE_MS),
    work,
  });
  work.forEach(id => ENDING_WORK.set(id, null));
  ((STATE && STATE.todos) || []).filter(t => work.includes(t.id)).forEach(t => closeView(`work=${t.session}`));
  closeView(`pr=${key}`);
  render();
  const gone = !work.length ? "" : work.length === 1 ? " and its session" : " and its sessions";
  const stay = !kept ? "" : kept === 1 ? ", its session stays" : ", its sessions stay";
  toast(`#${key}${gone} removed${stay} — ${shortcutLabel("undo")} to bring ${gone ? "them" : "it"} back`,
    () => undismissPR(key), false, "Bring back");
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
  pending.work.forEach(id => ENDING_WORK.delete(id));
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
    pending.work.forEach(id => endWorkSession(id, true));
    try {
      fetch(`${API}pr/dismiss`, {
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

/* Delete one task session from the pull request card it is drawn on, after asking. */
async function confirmDeleteWork(id) {
  const item = ((STATE && STATE.todos) || []).find(t => t.id === id);
  if (!item) { toast("that session is not on the board any more", null, true); return; }
  const stops = item.running ? "It is still running, and anything it is doing stops. " : "";
  if (!await askConfirm(`Delete this task?\n\n“${cardName(item)}”\n\n${stops}`
    + "You can put it back from Recently deleted, and opening it then resumes the conversation.",
  { ok: "Delete", danger: true })) return;
  ENDING_WORK.set(id, null);
  render(true);
  if (await endWorkSession(id)) toast("task deleted", () => todoAction("restore", id));
}

/* Remove a task card and end its session, the way Park ends it, so a restore from
   the trash resumes the conversation. Returns whether the board did it. */
async function endWorkSession(id, keepalive = false) {
  try {
    const res = await fetch(`${API}todo`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ action: "remove", id, end: true }),
      keepalive,
    });
    const body = await res.json().catch(() => ({}));
    if (res.ok && body.ok) {
      ENDING_WORK.set(id, POLL_SEQ);
      ETAG = null;
      poll();
      return true;
    }
    toast(body.error || `could not delete its task (${res.status})`, null, true);
  } catch {
    toast("the board did not answer, so the task may not be deleted", null, true);
  }
  ENDING_WORK.delete(id);
  render(true);
  return false;
}

async function reallyDismissPR(key) {
  const pending = PENDING_DISMISS.get(key);
  PENDING_DISMISS.delete(key);
  ((pending && pending.work) || []).forEach(id => endWorkSession(id));
  REMOVING.set(key, null);
  try {
    const res = await fetch(`${API}pr/dismiss`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: dismissBody(key),
    });
    const body = await res.json().catch(() => ({}));
    if (res.ok && body.ok) {
      REMOVING.set(key, POLL_SEQ);
      if (body.warning) toast(body.warning, null, true);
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

async function stopRun(lane) {
  const platform = lane || RUNNER_DEV;
  toast(`stopping the ${runLabel(platform)} run…`);
  try {
    const res = await fetch(`${API}run/stop`, {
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
