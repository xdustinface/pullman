"use strict";

// ---------------------------------------------------------------------------
// Settings: a full-cover view with its sections down the left. Each change
// applies at once, with the toast's Undo, and is kept with the board. A feature
// that is not set up says why, with the config lines that turn it on.
// ---------------------------------------------------------------------------
let SETTINGS_SECTION = "agents";
// A confirm or a choice unfolded under its row: `{kind: "prompts"}`,
// `{kind: "lanes", pool, value, picks, running}`, `{kind: "key", id, keys, conflict, swap}`
// or `{kind: "account", id, busy}`.
let SETTINGS_FOLD = null;
// The shortcut waiting for its new keys.
let SETTINGS_RECORDING = null;
// Each value as Settings opened, so a changed row offers to go back to it.
let SETTINGS_INITIAL = {};
// The markup last drawn, so a poll that changes nothing never shuts an open list.
let SETTINGS_DRAWN = "";

const SETTINGS_FIX = {
  lanes: '[[pools]]\nkind    = "slots"\nname    = "build lanes"\n'
    + 'dir     = "$TMPDIR/my-build-slots"\ntotal   = 4\nreserve = 1',
  accounts: "[accounts]\nenabled = true",
};

const MODE_LABELS = { system: "System", day: "Day", night: "Night" };

function settingsNow() {
  return {
    model: boardSetting("model") || "",
    prompts: boardSetting("prompts") === "off" ? "off" : "on",
    session_view: boardSetting("session_view") === "agent" ? "agent" : "terminal",
    editor: boardSetting("editor") || "",
    lanes: boardSetting("lanes") || null,
    mode: boardSetting("mode") || "system",
    palette: boardSetting("palette") || PALETTES[0].id,
    ...Object.fromEntries(lanePools().filter(p => p.host).map(p => [p.key, laneValue(p)])),
  };
}

/* "Reset to …" for a row whose value moved since Settings opened, else null. */
function resetTo(key, label) {
  const was = SETTINGS_INITIAL[key];
  return was !== undefined && was !== settingsNow()[key] ? label(was) : null;
}

function settingRow({ id, label, help, control = "", wide = "", meta = [], reset = null, off = null, fold = "" }) {
  const metaLine = meta.length || reset
    ? `<div class="meta"><span class="grow">${meta.join(" · ")}</span>`
      + (reset ? `<button class="linkbtn" data-settings="reset" data-key="${id}"
          title="Back to the value it had when Settings opened">Reset to ${esc(reset)}</button>` : "")
      + `</div>`
    : "";
  const unset = off
    ? `<div class="unav"><div class="why">${esc(off.why)}</div>`
      + (off.fix ? `<div class="fix"><pre class="cfg">${esc(off.fix)}</pre>`
        + `<button class="rbtn tiny" data-copy="${esc(off.fix)}">Copy</button></div>` : "")
      + `</div>`
    : "";
  return `<div class="srow${off ? " off" : ""}" data-row="${id}">`
    + `<div><div class="lbl">${esc(label)}</div>${help ? `<div class="help">${esc(help)}</div>` : ""}</div>`
    + `<div class="ctl">${off ? "" : control}</div>${wide ? `<div class="wide">${wide}</div>` : ""}`
    + `${off ? "" : metaLine}${unset}${fold}</div>`;
}

function segmented(key, value, options) {
  return `<div class="choices" role="radiogroup">` + options.map(([id, label]) =>
    `<button class="rtab" role="radio" data-settings="pick" data-key="${key}" data-value="${id}"`
    + ` aria-checked="${id === value}" aria-selected="${id === value}">${esc(label)}</button>`).join("")
    + `</div>`;
}

const fromConfig = key => `from <code class="cfg">${esc(key)}</code>`;

function promptsFold() {
  return `<div class="sfold">
    <div class="head">Turn prompts off?</div>
    <div class="composenote">With prompts on, each session asks before it runs a command or changes
      a file, so nothing happens without your approval. With prompts off, sessions act without
      asking, which is faster but lets them run anything on this machine.</div>
    <div class="composenote">The switch applies to sessions started after it. A running session
      keeps the mode it started with.</div>
    <div class="composeacts"><span class="sp"></span>
      <button class="rbtn" data-settings="cancel">Cancel</button>
      <button class="rbtn go" data-settings="prompts-off">Turn prompts off</button></div>
  </div>`;
}

function lanesFold(fold) {
  const n = fold.picks.size;
  const rows = fold.running.slice().sort((a, b) => (b.since || 0) - (a.since || 0)).map(slot => {
    const tree = laneOrigin(slot.worktree);
    return `<label class="lanerow"><input type="checkbox" data-settings-lane="${slot.n}"`
      + `${fold.picks.has(slot.n) ? " checked" : ""}>`
      + `<span class="lanewhat"><b>${esc(slot.label || "a build")}</b>`
      + `<span class="mono">lane ${slot.n} · ${esc(tree)}${slot.branch ? " · " + esc(slot.branch) : ""}</span></span>`
      + `<span class="mono lanewhen">${ageSpan(slot.since, "", true)}</span></label>`;
  }).join("");
  return `<div class="sfold">
    <div class="head">Fewer build lanes<span class="mono">${fold.value} lanes · ${fold.running.length} building</span></div>
    ${rows}
    <div class="note">Ticked builds are stopped now. The rest keep their lane, and the ${fold.pool === "lanes" ? "board" : "host"} takes it as each one finishes.</div>
    <div class="composeacts"><span class="sp"></span>
      <button class="rbtn" data-settings="cancel">Cancel</button>
      <button class="rbtn go" data-settings="lanes-apply">${n ? `Stop ${n} and apply` : "Apply, stopping nothing"}</button></div>
  </div>`;
}

function agentsRows(s, now) {
  const promptsMode = s.config_permission_mode
    ? `${esc(s.config_permission_mode)}, ${fromConfig("[claude] permission_mode")}`
    : "Claude's normal prompting";
  return [
    settingRow({
      id: "model", label: "Default model",
      help: "Used when a work prompt or a PR button names no model.",
      control: `<select class="rbtn tiny" data-setting="model">`
        + `${modelOptions(now.model, s.default_model_label || "Claude default")}</select>`,
      meta: ["applies next session", s.config_model
        ? `with nothing set: ${esc(modelName(s.config_model))}, ${fromConfig("[claude] model")}`
        : "with nothing set: the agent's own default"],
      reset: resetTo("model", v => (v ? modelName(v) : s.default_model_label || "Claude default")),
    }),
    settingRow({
      id: "prompts", label: "Permission prompts",
      help: "On: each session asks before it runs a command or changes a file. Off: sessions act "
        + "without asking, which is faster but lets them run anything on this machine. Off also "
        + "starts Codex without approvals or sandbox.",
      control: segmented("prompts", now.prompts, [["on", "On"], ["off", "Off"]]),
      meta: ["applies next session", `with nothing set: ${promptsMode}`],
      reset: resetTo("prompts", v => (v === "off" ? "Off" : "On")),
      fold: SETTINGS_FOLD && SETTINGS_FOLD.kind === "prompts" ? promptsFold() : "",
    }),
  ];
}

const SESSION_VIEW_LABELS = { terminal: "Terminal", agent: "Agent view" };

function sessionsRows(s, now) {
  const editors = s.editors || [];
  return [settingRow({
    id: "session_view", label: "Session view",
    help: "Terminal shows each session in its agent's own terminal. Agent view draws the conversation "
      + "on the page, with each approval and question as buttons. A running session keeps the view it started in.",
    control: segmented("session_view", now.session_view, Object.entries(SESSION_VIEW_LABELS)),
    meta: ["applies next session", "with nothing set: Terminal, or Agent view without zmx"],
    reset: resetTo("session_view", v => SESSION_VIEW_LABELS[v]),
  }), settingRow({
    id: "editor", label: "Open worktrees in",
    help: "Lists only the editors installed on this machine.",
    control: `<select class="rbtn tiny" data-setting="editor">` + editors.map(e =>
      `<option value="${esc(e.id)}"${e.id === now.editor ? " selected" : ""}>${esc(e.label)}</option>`).join("")
      + `</select>`,
    meta: editors.length ? ["applies now", `with nothing set: ${esc(editors[0].label)}, the first one installed`] : [],
    reset: resetTo("editor", v => ((editors.find(e => e.id === v) || {}).label || v)),
    off: editors.length ? null : { why: "No editor the board can open is installed on this machine." },
  })];
}

function lanesRows() {
  const pools = lanePools();
  if (!pools.length) {
    return [settingRow({
      id: "lanes", label: "Build lanes", help: "How many builds may run at once.",
      off: { why: "This repo has no build lane pool, so there are no lanes to share.", fix: SETTINGS_FIX.lanes },
    })];
  }
  return pools.map(laneCountRow);
}

/* One pool's count, with a stepper. A pool the host keeps applies to every repo. */
function laneCountRow(p) {
  const label = p.name ? `Build lanes: ${p.name}` : "Build lanes";
  if (p.kept) {
    return settingRow({ id: p.key, label, help: "How many builds may run at once.",
      off: { why: "The host keeps these lanes for every repo, so change them on the host's page." } });
  }
  const fold = SETTINGS_FOLD && SETTINGS_FOLD.kind === "lanes" ? SETTINGS_FOLD : null;
  const mine = fold && fold.pool === p.key ? fold : null;
  const v = mine ? mine.value : laneValue(p);
  const lock = !!fold || settingSaving(p.key);
  const help = (p.reserve > 0
    ? `${p.reserve === 1 ? "One lane is" : `${p.reserve} lanes are`} held back for your own builds, the rest go to agents.`
    : "Every lane goes to agents.")
    + (p.others.length ? ` Pid ${p.others.join(", ")} also holds lanes here, so restart that board.` : "");
  return settingRow({
    id: p.key, label, help,
    control: `<span class="detail mono">${v} of ${p.max} lanes, ${laneAgents(v, p)} for agents</span>`
      + `<span class="stepper"><button class="rbtn tiny" data-settings="step" data-step="-1" data-pool="${esc(p.key)}" aria-label="Fewer lanes"`
      + `${lock || v <= p.min ? " disabled" : ""}>−</button>`
      + `<span class="num mono">${v}</span>`
      + `<button class="rbtn tiny" data-settings="step" data-step="1" data-pool="${esc(p.key)}" aria-label="More lanes"`
      + `${lock || v >= p.max ? " disabled" : ""}>+</button></span>`,
    meta: [p.host ? "applies now, in every repo" : "applies now", `with nothing set: ${p.max}, the pool's total`],
    reset: resetTo(p.key, String),
    fold: mine ? lanesFold(mine) : "",
  });
}

/* A card per palette, drawn in that palette's own colours by its `data-palette`. */
function paletteCards(chosen) {
  return `<div class="swatches" role="radiogroup" aria-label="Theme">` + PALETTES.map(p =>
    `<button class="swatch" role="radio" data-palette="${p.id}" data-settings="pick" data-key="palette"`
    + ` data-value="${p.id}" aria-checked="${p.id === chosen}">`
    + `<span class="sw-board"><span class="sw-card"><b>Aa</b><i class="sw-accent"></i></span>`
    + `<span class="sw-dots"><i class="sw-ok"></i><i class="sw-warn"></i><i class="sw-bad"></i></span></span>`
    + `<span class="sw-name">${esc(p.label)}</span></button>`).join("") + `</div>`;
}

function appearanceRows(now) {
  const accent = ((STATE && STATE.project) || {}).accent || {};
  const paletteName = id => (PALETTES.find(p => p.id === id) || {}).label || id;
  const rows = [
    settingRow({
      id: "palette", label: "Theme",
      help: "The board's colours. Each theme has a day and a night version, which Mode picks between.",
      wide: paletteCards(now.palette),
      meta: ["applies now"],
      reset: resetTo("palette", paletteName),
    }),
    settingRow({
      id: "mode", label: "Mode",
      help: "System follows the machine's appearance. Kept with the board, so the app window keeps it across launches.",
      control: segmented("mode", now.mode, THEME_MODES.map(m => [m, MODE_LABELS[m]])),
      meta: ["applies now"],
      reset: resetTo("mode", v => MODE_LABELS[v]),
    }),
  ];
  if (accent.day || accent.night) {
    rows.push(settingRow({
      id: "accent", label: "Project colour",
      help: "Part of the project's identity, so it lives in the repo's file. It replaces the theme's own accent.",
      control: `<span class="mono t-mut">${esc([accent.day && `${accent.day} day`, accent.night && `${accent.night} night`].filter(Boolean).join(", "))}</span>`,
      meta: [`${fromConfig("[theme] accent_day, accent_night")}, change it in the repo's file`],
    }));
  }
  return rows;
}

function shortcutsPane() {
  const rows = KEYMAP.map(sc => {
    const binding = bindingOf(sc.id);
    const recording = SETTINGS_RECORDING === sc.id;
    const fold = SETTINGS_FOLD && SETTINGS_FOLD.kind === "key" && SETTINGS_FOLD.id === sc.id ? SETTINGS_FOLD : null;
    const cap = recording ? `<span class="kbd rec">Press the new keys, Esc to cancel</span>`
      : `<button class="kbd${fold ? " bad" : ""}" data-settings="record" data-id="${sc.id}"
          title="Click, then press the new keys">${esc(keyLabel(fold ? fold.keys : binding))}</button>`;
    const sharer = sc.shares && chordsOf(bindingOf(sc.shares)).some(c => chordsOf(binding).includes(c))
      ? `Shares ${keyLabel(binding)} with ${shortcut(sc.shares).label}. The ${sc.where.toLowerCase()} takes it while it is open.` : "";
    const note = [sharer, sc.note].filter(Boolean).join(" ");
    const reset = binding !== sc.keys && !recording && !fold
      ? `<button class="linkbtn" data-settings="keyreset" data-id="${sc.id}">Reset to ${esc(keyLabel(sc.keys))}</button>` : "";
    let html = `<tr${fold ? ` class="hasfold"` : ""}><td>${esc(sc.label)}${note ? `<div class="sub">${esc(note)}</div>` : ""}</td>`
      + `<td class="where">${esc(sc.where)}</td><td class="k">${cap}${reset}</td></tr>`;
    if (fold) {
      const c = fold.conflict;
      html += `<tr class="foldtr"><td colspan="3"><div class="sfold">
        <div class="head">${esc(c.text)}</div>
        <div class="composenote">${fold.swap
          ? `Swapping gives “${esc(c.other.label)}” ${esc(keyLabel(binding))} instead.`
          : `Click the key cap to try other keys. Cancel keeps ${esc(keyLabel(binding))}.`}</div>
        <div class="composeacts"><span class="sp"></span>
          <button class="rbtn" data-settings="cancel">Cancel</button>
          ${fold.swap ? `<button class="rbtn go" data-settings="swap">Swap with “${esc(c.other.label)}”</button>` : ""}</div>
      </div></td></tr>`;
    }
    return html;
  }).join("");
  const inApp = document.documentElement.classList.contains("shell");
  const fixed = FIXED_KEYS.filter(k => (!k.app || inApp) && (!k.agent || agentViewOn())).map(k =>
    `<tr><td>${esc(k.label)}</td><td class="where">${esc(k.where)}</td>`
    + `<td class="k"><span class="kbd">${esc(k.keys || keyLabel(k.binding))}</span></td></tr>`).join("");
  return `<table class="keys"><thead><tr><th>Command</th><th>Where it works</th><th>Keys</th></tr></thead>`
    + `<tbody>${rows}</tbody></table>`
    + `<div class="grouph">Fixed</div><table class="keys fixed"><tbody>${fixed}</tbody></table>`;
}

/* Every section, each with its rows or its whole pane drawn, in the order the list shows them. */
function settingsSections() {
  const s = (STATE && STATE.settings) || {};
  const now = settingsNow();
  return [
    { id: "agents", label: "Agents", blurb: "What the board's sessions run on, and how much they may do without asking.",
      rows: agentsRows(s, now) },
    { id: "sessions", label: "Sessions", blurb: "How a session shows, and where a pull request's worktree opens.",
      rows: sessionsRows(s, now) },
    { id: "lanes", label: "Build lanes", blurb: "How many builds may run at once on this machine.", rows: lanesRows() },
    feature("accounts")
      ? { id: "accounts", label: "Accounts", pane: accountsPane,
        blurb: "The accounts sessions can run on. Each keeps its own sign-in, and they share your conversations and settings." }
      : { id: "accounts", label: "Accounts", blurb: "The accounts sessions can run on.", rows: [settingRow({
        id: "accounts", label: "Agent accounts", help: "Which account sessions run on, and how much of each account's limits is used.",
        off: { why: "Accounts are turned off in this board's config.", fix: SETTINGS_FIX.accounts } })] },
    { id: "appearance", label: "Appearance", blurb: "How the board looks in this window and every other.",
      rows: appearanceRows(now) },
    { id: "shortcuts", label: "Shortcuts",
      blurb: "Every key the board answers to. The ones the terminal or the system need are fixed.", pane: shortcutsPane },
  ];
}

function renderSettings() {
  syncTheme();
  renderKeyHints();
  const node = el("settings");
  if (!node || node.hidden || !STATE) return;
  const sections = settingsSections();
  const current = sections.find(x => x.id === SETTINGS_SECTION) || sections[0];
  const unset = x => !!x.rows && x.rows.every(r => r.includes('class="srow off"'));
  const nav = sections.map(x =>
    `<button data-settings="nav" data-section="${x.id}" aria-selected="${x.id === current.id}"`
    + `${unset(x) ? ` class="unset"` : ""}>${esc(x.label)}`
    + `${unset(x) ? `<span class="aside">not set up</span>` : ""}</button>`).join("")
    + `<div class="navfoot">Kept in the board's own settings. Your <code class="cfg">.pullman.toml</code> is never `
    + `rewritten: it only gives the values used while nothing is set here.</div>`;
  const pane = `<h1>${esc(current.label)}</h1><p class="blurb">${esc(current.blurb)}</p>`
    + (current.rows ? `<div class="rows">${current.rows.join("")}</div>` : current.pane());
  if (nav + pane === SETTINGS_DRAWN) return;
  SETTINGS_DRAWN = nav + pane;
  // A limit read meanwhile redraws the accounts, which must not lose a half-pasted code.
  const typed = el("acct-code"), code = typed && typed.value, focused = typed && typed === document.activeElement;
  el("settings-body").classList.toggle("wide", current.id === "accounts");
  el("settings-nav").innerHTML = nav;
  el("settings-pane").innerHTML = pane;
  if (code || focused) {
    const again = el("acct-code");
    if (again) { again.value = code; if (focused) again.focus(); }
  }
  tickAges();
}

function openSettings(section) {
  if (el("settings").hidden) {
    SETTINGS_INITIAL = settingsNow();
    // A terminal left focused under the view would take every key pressed in Settings.
    const focused = document.activeElement;
    if (focused && focused !== document.body) focused.blur();
  }
  if (section && settingsSections().some(x => x.id === section)) SETTINGS_SECTION = section;
  enterView(`settings=${SETTINGS_SECTION}`);
  el("settings").hidden = false;
  SETTINGS_DRAWN = "";
  renderSettings();
}

function closeSettings() {
  hideSettings();
  leaveView("settings");
}

function hideSettings() {
  el("settings").hidden = true;
  SETTINGS_FOLD = null;
  SETTINGS_RECORDING = null;
}

/* Folds away what Escape should close inside Settings first. Whether it did. */
function settingsEscape() {
  // A view open over Settings closes first.
  if (frontView() !== "settings" || !SETTINGS_FOLD) return false;
  SETTINGS_FOLD = null;
  renderSettings();
  return true;
}

/* Turning prompts off asks first, under its row. */
function askPromptsOff() {
  openSettings("agents");
  SETTINGS_FOLD = { kind: "prompts" };
  renderSettings();
}

function setPrompts(value) {
  SETTINGS_FOLD = null;
  return setBoardSetting("prompts", value, renderSettings,
    { undo: value === "on" ? askPromptsOff : () => setPrompts("on") });
}

/* Lowering pool `p`'s count past running builds asks which to stop, under its row. */
function askFewerLanes(p, wanted, running) {
  openSettings("lanes");
  SETTINGS_FOLD = { kind: "lanes", pool: p.key, value: wanted, picks: new Set(), running };
  renderSettings();
}

/* Picking a mode also ends the hold `?pin=` put on the page, even when the board
   already has that mode. */
function pickMode(value) {
  unpinTheme();
  if (value === settingsNow().mode) { setTheme(value); return null; }
  return setBoardSetting("mode", value, renderSettings);
}

function pickPalette(value) {
  const label = (PALETTES.find(p => p.id === value) || {}).label || value;
  return setBoardSetting("palette", value, renderSettings, { said: `the board uses the ${label} theme` });
}

/* Saves the shortcuts with `changes` applied, saying `said` with an Undo. */
function saveKeys(changes, said) {
  const previous = keysWith({});
  SETTINGS_FOLD = null;
  return setBoardSetting("keys", keysWith(changes), renderSettings,
    { said, undo: () => setBoardSetting("keys", previous, renderSettings) });
}

/* Moves shortcut `id` to the keys `binding`, or unfolds why it cannot have them. */
function rebind(id, binding) {
  const sc = shortcut(id);
  const before = bindingOf(id);
  const within = (a, b) => chordsOf(a).every(c => chordsOf(b).includes(c));
  // A press its default already answers is stored as the default.
  if (within(binding, sc.keys)) binding = sc.keys;
  if (within(binding, before)) { SETTINGS_FOLD = null; renderSettings(); return; }
  const conflict = keyConflict(id, binding);
  if (conflict) {
    // A swap is offered only when both commands' new keys clash with nothing after it.
    const swap = conflict.kind === "taken"
      && !keyConflict(conflict.other.id, before, { [id]: binding })
      && !keyConflict(id, binding, { [conflict.other.id]: before });
    SETTINGS_FOLD = { kind: "key", id, keys: binding, conflict, swap };
    renderSettings();
    return;
  }
  saveKeys({ [id]: binding }, `“${sc.label}” is now ${keyLabel(binding)}`);
}

function settingsAction(act) {
  const what = act.dataset.settings;
  if (what === "open") openSettings();
  else if (what === "close") closeSettings();
  else if (what === "nav") {
    SETTINGS_SECTION = act.dataset.section;
    SETTINGS_FOLD = null;
    SETTINGS_RECORDING = null;
    setViewHash(`settings=${SETTINGS_SECTION}`);
    renderSettings();
    el("settings-body").scrollTop = 0;
  } else if (what === "pick") {
    const key = act.dataset.key, value = act.dataset.value;
    if (value === settingsNow()[key] && key !== "mode") return;
    if (key === "prompts" && value === "off") { SETTINGS_FOLD = { kind: "prompts" }; renderSettings(); }
    else if (key === "prompts") setPrompts(value);
    else if (key === "mode") pickMode(value);
    else if (key === "palette") pickPalette(value);
    else if (key === "session_view") setBoardSetting(key, value, renderSettings);
  } else if (what === "prompts-off") setPrompts("off");
  else if (what === "cancel") { SETTINGS_FOLD = null; renderSettings(); }
  else if (what === "step") {
    const p = lanePool(act.dataset.pool);
    if (!p) return;
    const now = laneValue(p);
    const wanted = Math.min(p.max, Math.max(p.min, now + Number(act.dataset.step)));
    if (wanted !== now) setLanes(p, wanted);
  } else if (what === "lanes-apply" && SETTINGS_FOLD && SETTINGS_FOLD.kind === "lanes") {
    const { pool, value, picks } = SETTINGS_FOLD;
    SETTINGS_FOLD = null;
    const p = lanePool(pool);
    if (p) setLanes(p, value, [...picks], true);
  } else if (what === "reset") {
    const key = act.dataset.key, was = SETTINGS_INITIAL[key];
    if (key === "prompts") { if (was === "off") askPromptsOff(); else setPrompts("on"); }
    else if (lanePool(key)) setLanes(lanePool(key), was);
    else if (key === "mode") pickMode(was);
    else if (key === "palette") pickPalette(was);
    else setBoardSetting(key, was, renderSettings);
  } else if (what === "record") {
    SETTINGS_RECORDING = act.dataset.id;
    SETTINGS_FOLD = null;
    renderSettings();
  } else if (what === "keyreset") rebind(act.dataset.id, shortcut(act.dataset.id).keys);
  else if (what === "swap" && SETTINGS_FOLD && SETTINGS_FOLD.swap) {
    const me = shortcut(SETTINGS_FOLD.id), other = SETTINGS_FOLD.conflict.other;
    const mine = bindingOf(me.id), theirs = SETTINGS_FOLD.keys;
    saveKeys({ [me.id]: theirs, [other.id]: mine },
      `“${me.label}” is now ${keyLabel(theirs)}, “${other.label}” is now ${keyLabel(mine)}`);
  }
}

document.addEventListener("click", ev => {
  const act = ev.target instanceof Element ? ev.target.closest("[data-settings]") : null;
  if (act) settingsAction(act);
});

document.addEventListener("change", ev => {
  const t = ev.target;
  if (!(t instanceof Element)) return;
  if (t.matches("select[data-setting]")) setBoardSetting(t.dataset.setting, t.value, renderSettings);
  else if (t.matches("[data-settings-lane]") && SETTINGS_FOLD && SETTINGS_FOLD.kind === "lanes") {
    const lane = Number(t.dataset.settingsLane);
    if (t.checked) SETTINGS_FOLD.picks.add(lane); else SETTINGS_FOLD.picks.delete(lane);
    renderSettings();
  }
});

// Capture phase, so the keys being recorded never reach the board's own shortcuts.
document.addEventListener("keydown", ev => {
  if (!SETTINGS_RECORDING) return;
  ev.preventDefault();
  ev.stopImmediatePropagation();
  if (ev.key === "Escape") { SETTINGS_RECORDING = null; renderSettings(); return; }
  const binding = bindingFromEvent(ev);
  if (!binding) return;
  const id = SETTINGS_RECORDING;
  SETTINGS_RECORDING = null;
  rebind(id, binding);
}, true);
