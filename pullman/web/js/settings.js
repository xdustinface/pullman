"use strict";

// ---------------------------------------------------------------------------
// Settings: a full-cover view with its sections down the left. Each change
// applies at once, with the toast's Undo. The sections are grouped as Personal,
// Machine and Repository. Under a host, Repo shortcuts follows with one page per
// repo, and `<repo>/<key>` names another repo's setting. A feature that is not set
// up says why, with the config lines that turn it on.
// ---------------------------------------------------------------------------
let SETTINGS_SECTION = "appearance";
// A confirm or a choice unfolded under its row: `{kind: "prompts", key}`,
// `{kind: "lanes", pool, value, picks, running}`, `{kind: "key", id, keys, conflict, swap}`
// or `{kind: "account", id, busy}`.
let SETTINGS_FOLD = null;
// The shortcut waiting for its new keys.
let SETTINGS_RECORDING = null;
// Each value as Settings opened, so a changed row offers to go back to it.
let SETTINGS_INITIAL = {};
// Each repo's own palette as Settings opened, null where it followed All repos.
let SETTINGS_PALETTES = {};
// The markup last drawn, so a poll that changes nothing never shuts an open list.
let SETTINGS_DRAWN = "";
// The section list last drawn. A browser reads its icons back in other markup, so
// `innerHTML` never equals it.
let SETTINGS_NAV_DRAWN = "";

const SETTINGS_FIX = {
  lanes: '[[pools]]\nkind    = "slots"\nname    = "build lanes"\n'
    + 'dir     = "$TMPDIR/my-build-slots"\ntotal   = 4\nreserve = 1',
  accounts: "[accounts]\nenabled = true",
  coordinator: "[coordinator]\nenabled = true",
};

const MODE_LABELS = { system: "System", day: "Day", night: "Night" };

/* The key of setting `name` in `repo`, or of this page's own board when it is null. */
const repoKeyOf = (repo, name) => (repo ? `${repo}/${name}` : name);
/* The repos with a page in Settings besides this one. */
const otherSettingsRepos = () => (HOSTED ? barOrder().map(b => b.name).filter(name => name !== HOSTED.name) : []);

/* What belongs to a repo, as `settingsNow` names it. */
function repoSettingsNow(repo) {
  const key = name => repoKeyOf(repo, name), merge = boardSetting(key("coordinator_merge"));
  return {
    [key("prompts")]: boardSetting(key("prompts")) === "off" ? "off" : "on",
    [key("palette")]: boardSetting(key("palette")) || PALETTES[0].id,
    [key("work_view")]: (boardSetting(key("work_view")) || {}).by || "stage",
    [key("filing")]: boardSetting(key("filing")) === "off" ? "off" : "on",
    [key("coordinator_merge")]: typeof merge === "boolean" ? (merge ? "on" : "off") : null,
  };
}

function settingsNow() {
  return {
    model: boardSetting("model") || "",
    effort: boardSetting("effort") || "",
    session_view: boardSetting("session_view") === "agent" ? "agent" : "terminal",
    editor: boardSetting("editor") || "",
    keep_drops: personalLayers().all.keep_drops || "week",
    lanes: boardSetting("lanes") || null,
    mode: boardSetting("mode") || "system",
    ...repoSettingsNow(null),
    ...Object.assign({}, ...otherSettingsRepos().filter(repoState).map(repoSettingsNow)),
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

/* "applies now" or "applies next session", and whether that is in every repo. */
function appliesText(key, when) {
  return `applies ${when}${(((STATE || {}).settings || {}).shared || []).includes(key) ? ", in every repo" : ""}`;
}

/* Which repo the value every repo shares was taken from, and what `label` calls the others'
   values, until it is next changed. Only the mode can come from none. Not escaped. */
function movedText(key, label) {
  const move = (((STATE || {}).settings || {}).moved || {})[key];
  if (!move || BOARD_SETTING_HELD.has(key)) return "";
  const named = repo => (HOSTED ? repoLabel(repo) : repo);
  return [move.from ? `taken from ${named(move.from)}` : "follows the system, since your repos did not agree",
    ...Object.entries(move.others || {}).map(([repo, value]) => `${named(repo)} had ${label(value)}`)].join(", ");
}

/* The meta words of a shared setting: when it applies, and where its value came from. */
function sharedMeta(key, when, label) {
  const from = movedText(key, label);
  return [appliesText(key, when), ...(from ? [esc(from)] : [])];
}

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

function modelRow(s, now) {
  const models = boardModels().filter(m => !m.work_only);
  // A saved exact Claude version can be absent from the aliases the board offers.
  if (now.model?.startsWith("claude-") && !models.some(m => m.id === now.model)) {
    models.push({ id: now.model, label: modelName(now.model), agent: "claude" });
  }
  const unset = HOSTED ? `with nothing set: each repo's <code class="cfg">[claude] model</code>, else the agent's own default`
    : s.config_model ? `with nothing set: ${esc(modelName(s.config_model))}, ${fromConfig("[claude] model")}`
    : "with nothing set: the agent's own default";
  return settingRow({
    id: "model", label: "Default model",
    help: "Used when a task prompt or a PR button names no model.",
    control: `<select class="rbtn tiny" data-setting="model">`
      + `${modelOptions(now.model, s.default_model_label || "Claude default", models)}</select>`,
    meta: [...sharedMeta("model", "next session", modelName), unset],
    reset: resetTo("model", v => (v ? modelName(v) : s.default_model_label || "Claude default")),
  });
}

function effortRow(s, now) {
  const model = defaultModel({ ...s, model: now.model });
  const levels = modelEfforts(model);
  // A stored level stays in the list, since it still applies to every model that takes it.
  const shown = now.effort && !levels.includes(now.effort) ? [...levels, now.effort] : levels;
  const lacks = now.effort && modelLacksEffort(model, now.effort);
  const label = v => (v ? effortLabel(v) : "Default");
  return settingRow({
    id: "effort", label: "Default effort",
    help: "How long the model thinks before it answers. Used when a task names no level.",
    control: `<select class="rbtn tiny" data-setting="effort">${effortOptions(shown, now.effort, defaultEffortLabel(modelDefaultEffort(model)))}</select>`,
    meta: [...sharedMeta("effort", "next session", label),
      ...(lacks ? ["the default model does not take this level and runs at its own default"] : []),
      "with nothing set: the model's own default"],
    reset: resetTo("effort", label),
    off: shown.length ? null : { why: "The default model lists no effort levels." },
  });
}

/* Permission prompts, of `repo` or of this page's own board. */
function promptsRow(repo, s, now) {
  const key = repoKeyOf(repo, "prompts");
  const mode = s.config_permission_mode
    ? `${esc(s.config_permission_mode)}, ${fromConfig("[claude] permission_mode")}`
    : "Claude's normal prompting";
  return settingRow({
    id: key, label: "Permission prompts",
    help: "On: each session asks before it runs a command or changes a file. Off: sessions act "
      + "without asking, which is faster but lets them run anything on this machine. Off also "
      + "starts Codex without approvals or sandbox.",
    control: segmented(key, now[key], [["on", "On"], ["off", "Off"]]),
    meta: ["applies next session", `with nothing set: ${mode}`],
    reset: resetTo(key, v => (v === "off" ? "Off" : "On")),
    fold: SETTINGS_FOLD && SETTINGS_FOLD.kind === "prompts" && SETTINGS_FOLD.key === key ? promptsFold() : "",
  });
}

const KEEP_DROPS_LABELS = { week: "1 week", month: "1 month", quarter: "3 months", year: "1 year", forever: "Forever" };
const SESSION_VIEW_LABELS = { terminal: "Terminal", agent: "Agent view" };

function sessionsRows(s, now) {
  const editors = s.editors || [];
  return [settingRow({
    id: "session_view", label: "Session view",
    help: "Terminal shows each session in its agent's own terminal. Agent view draws the conversation "
      + "on the page, with each approval and question as buttons. A running session keeps the view it started in.",
    control: segmented("session_view", now.session_view, Object.entries(SESSION_VIEW_LABELS)),
    meta: [...sharedMeta("session_view", "next session", v => SESSION_VIEW_LABELS[v] || v),
      "with nothing set: Terminal, or Agent view without zmx"],
    reset: resetTo("session_view", v => SESSION_VIEW_LABELS[v]),
  }), settingRow({
    id: "editor", label: "Open worktrees in",
    help: "Lists only the editors installed on this machine.",
    control: `<select class="rbtn tiny" data-setting="editor">` + editors.map(e =>
      `<option value="${esc(e.id)}"${e.id === now.editor ? " selected" : ""}>${esc(e.label)}</option>`).join("")
      + `</select>`,
    meta: editors.length ? [...sharedMeta("editor", "now", v => (editors.find(e => e.id === v) || {}).label || v), `with nothing set: ${esc(editors[0].label)}, the first one installed`] : [],
    reset: resetTo("editor", v => ((editors.find(e => e.id === v) || {}).label || v)),
    off: editors.length ? null : { why: "No editor the board can open is installed on this machine." },
  }), settingRow({
    id: "keep_drops", label: "Keep dropped files",
    help: "How long the board keeps its copy of a file you drop, paste or attach. Older copies are deleted "
      + "for good when you add the next file. A longer time takes more disk space.",
    control: `<select class="rbtn tiny" data-setting="keep_drops">` + Object.entries(KEEP_DROPS_LABELS).map(([id, label]) =>
      `<option value="${id}"${id === now.keep_drops ? " selected" : ""}>${label}</option>`).join("") + `</select>`,
    meta: ["applies from the next file, in every repo", "with nothing set: 1 week"],
    reset: resetTo("keep_drops", v => KEEP_DROPS_LABELS[v]),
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
function paletteCards(key, chosen) {
  return `<div class="swatches" role="radiogroup" aria-label="Theme">` + PALETTES.map(p =>
    `<button class="swatch" role="radio" data-palette="${p.id}" data-settings="pick" data-key="${key}"`
    + ` data-value="${p.id}" aria-checked="${p.id === chosen}">`
    + `<span class="sw-board"><span class="sw-card"><b>Aa</b><i class="sw-accent"></i></span>`
    + `<span class="sw-dots"><i class="sw-ok"></i><i class="sw-warn"></i><i class="sw-bad"></i></span></span>`
    + `<span class="sw-name">${esc(p.label)}</span></button>`).join("") + `</div>`;
}

const paletteName = id => (PALETTES.find(p => p.id === id) || {}).label || id;

/* The theme of `repo`, or of this page's own board. */
function paletteRow(repo, now) {
  const key = repoKeyOf(repo, "palette"), was = SETTINGS_PALETTES[key];
  const inherited = boardSetting(repoKeyOf(repo, "personal"))?.all.palette;
  return settingRow({
    id: key, label: "Theme",
    help: "The board's colours. Each theme has a day and a night version, which Mode picks between.",
    wide: paletteCards(key, now[key]),
    meta: ["applies now"],
    reset: key in SETTINGS_PALETTES && ownPalette(key) !== was ? paletteName(was || inherited || PALETTES[0].id) : null,
  });
}

/* The colour the repo's file sets, or no row when it sets none. */
function accentRows(repo, state) {
  const accent = (state.project || {}).accent || {};
  if (!accent.day && !accent.night) return [];
  const override = repo ? "open this repo to override it in its Appearance" : "override it in Appearance";
  return [settingRow({
    id: "accent", label: "Project colour",
    help: "Part of the project's identity, so it lives in the repo's file. It replaces the theme's own accent.",
    control: `<span class="mono t-mut">${esc([accent.day && `${accent.day} day`, accent.night && `${accent.night} night`].filter(Boolean).join(", "))}</span>`,
    meta: [`${fromConfig("[theme] accent_day, accent_night")}, ${override}`],
  })];
}

/* What Tasks shows and what the coordinator may do, in `repo` or on this page's own board. */
function workflowRows(repo, s, now) {
  const key = name => repoKeyOf(repo, name);
  const onOff = [["on", "On"], ["off", "Off"]], onOffLabel = v => (v === "off" ? "Off" : "On");
  const names = (s.categories || []).map(c => c.name);
  const rows = [
    settingRow({
      id: key("work_view"), label: "Task columns", help: "What the columns of the Tasks tab stand for.",
      control: segmented(key("work_view"), now[key("work_view")], Object.entries(WORK_BYS)),
      meta: ["applies now"],
      reset: resetTo(key("work_view"), v => WORK_BYS[v]),
    }),
    settingRow({
      id: key("categories"), label: "Task categories", help: "Added, renamed and ordered in the Tasks tab, with its columns on Category.",
      control: `<span class="t-mut">${esc(names.join(", "))}</span>`,
      off: names.length ? null : { why: "This repo has no task categories yet." },
    }),
  ];
  if (names.length) {
    rows.push(settingRow({
      id: key("filing"), label: "Claude files new cards",
      help: `Claude ${modelName(s.personal?.repo?.job_filing || s.personal?.all?.job_filing || "haiku", s.models)} puts each new card into one of the categories. It never adds a category and never moves a card you placed.`,
      control: segmented(key("filing"), now[key("filing")], onOff),
      meta: ["applies to the next card"],
      reset: resetTo(key("filing"), onOffLabel),
    }));
  }
  const merge = now[key("coordinator_merge")];
  rows.push(settingRow({
    id: key("coordinator_merge"), label: "Coordinator merges",
    help: "On: the coordinator merges the merge queue itself. Off: it leaves merging to you.",
    control: segmented(key("coordinator_merge"), merge, onOff),
    meta: ["applies from its next pass", `with nothing set: ${fromConfig("[coordinator] merge")}`],
    reset: resetTo(key("coordinator_merge"), onOffLabel),
    off: merge ? null : { why: "This repo has no coordinator.", fix: SETTINGS_FIX.coordinator },
  }));
  return rows;
}

const repoSection = name => `repo/${name}`;

/* A repo's own page: what only its board goes by. */
function repoPage(board, now) {
  const repo = board.name === HOSTED.name ? null : board.name;
  const state = repoState(repo);
  const page = { id: repoSection(board.name), label: repoLabel(board.name), repo: true };
  if (!state) {
    const why = board.running ? "This repo's board has not answered yet."
      : "This repo's board is not running. Open the repo from its tab to start it, and its settings show here.";
    return { ...page, aside: board.running ? "waiting" : "stopped", blurb: "What applies to this repo alone.",
      rows: [settingRow({ id: "stopped", label: "Settings", off: { why } })] };
  }
  const s = state.settings || {};
  return { ...page, blurb: "What applies to this repo alone, kept with its board.",
    rows: [paletteRow(repo, now), ...accentRows(repo, state), promptsRow(repo, s, now), ...workflowRows(repo, s, now)] };
}

function shortcutsPane() {
  const rows = KEYMAP.filter(sc => !sc.agent || agentViewOn()).map(sc => {
    const binding = bindingOf(sc.id);
    const recording = SETTINGS_RECORDING === sc.id;
    const fold = SETTINGS_FOLD && SETTINGS_FOLD.kind === "key" && SETTINGS_FOLD.id === sc.id ? SETTINGS_FOLD : null;
    const blocked = !recording && !fold && BOARD_KEYS.includes(sc.id) && keyConflict(sc.id, binding);
    const cap = recording ? `<span class="kbd rec">Press the new keys, Esc to cancel</span>`
      : `<button class="kbd${fold || blocked ? " bad" : ""}" data-settings="record" data-id="${sc.id}"
          title="Click, then press the new keys">${esc(keyLabel(fold ? fold.keys : binding))}</button>`;
    const sharer = sc.shares && chordsOf(bindingOf(sc.shares)).some(c => chordsOf(binding).includes(c))
      ? `Shares ${keyLabel(binding)} with ${shortcut(sc.shares).label}. The ${sc.where.toLowerCase()} takes it while it is open.` : "";
    const warning = blocked ? `${blocked.text} Click the key cap to choose other keys.` : "";
    const note = [warning, sharer, sc.note].filter(Boolean).join(" ");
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

/* Every section, each with its rows or its whole pane drawn, in the order the list shows them.
   This repo's own settings have their sections here, and under a host they also show on its page. */
function settingsSections() {
  const s = (STATE && STATE.settings) || {};
  const now = settingsNow();
  const keysFrom = movedText("keys", () => "its own");
  const workflow = workflowRows(null, s, now);
  const merge = workflow.pop();
  return [
    { id: "appearance", label: "Appearance", pane: appearancePane,
      keywords: "theme colours labels palette mode font size density terminal accent", blurb: "Choose how Pullman looks for you." },
    { id: "agents", label: "Models", pane: modelsPane,
      keywords: ["provider model effort coordinator.model chat review fix merge converge claude codex titles filing",
        ...Object.keys(MODEL_JOBS).filter(jobOffered).map(job => MODEL_JOBS[job][0])].join(" "),
      blurb: "Choose the provider and model for new sessions. Existing conversations keep their provider." },
    ...(feature("github") ? [{ id: "layout", label: "Board layout", blurb: "Choose what appears on queue cards in this repo.",
      keywords: "queue branch labels pull request", pane: () => cardPartsPane(QUEUE_PARTS, "queue_view", queueShows) }] : []),
    { id: "tasks", label: "Tasks", blurb: "Organise your tasks in this repo.", keywords: "categories filing column cards",
      pane: () => `<div class="rows">${workflow.join("")}</div>` + cardPartsPane({"Task cards": WORK_PARTS}, "work_view", workShows) },
    { id: "sessions", label: "Sessions", blurb: "How sessions open, where you edit worktrees and how long dropped files are kept.", rows: sessionsRows(s, now) },
    { id: "shortcuts", label: "Shortcuts", keywords: "keyboard bindings keys",
      blurb: "Every key the board answers to. The terminal and system shortcuts are fixed."
        + (keysFrom ? ` They apply in every repo, ${keysFrom}.` : ""), pane: shortcutsPane },
    ...(HOSTED ? [{ id: "repos", group: "Machine", label: "Repos", keywords: "checkout folder tab hide pin bar", pane: reposPane,
      blurb: "The repos Pullman runs a board for, and which of them keep a tab on the bar." }] : []),
    feature("accounts")
      ? { id: "accounts", group: "Machine", label: "Accounts", keywords: "claude codex google add account sign in usage limits", pane: accountsPane,
        blurb: "The accounts sessions can run on. Each keeps its own sign-in, and they share your conversations and settings." }
      : { id: "accounts", group: "Machine", label: "Accounts", keywords: "claude codex google add account sign in usage limits", blurb: "The accounts sessions can run on.", rows: [settingRow({
        id: "accounts", label: "Agent accounts", help: "Which account sessions run on, and how much of each account's limits is used.",
        off: { why: "Accounts are turned off in this board's config.", fix: SETTINGS_FIX.accounts } })] },
    { id: "lanes", group: "Machine", label: "Build lanes", blurb: "How many builds may run at once on this machine.", rows: lanesRows() },
    { id: "general", group: "Repository", label: "General", blurb: "Choose how sessions work and which branches this board tracks.", rows: [promptsRow(null, s, now)] },
    { id: "coordinator", group: "Repository", label: "Coordinator", keywords: "merge agent",
      blurb: "Only for you in this repo.", rows: [...(feature("coordinator") ? [settingRow({
        id: "coordinator-model", label: "Next fresh conversation", help: "Running and resumed sessions keep their model.",
        control: jobSummary("coordinator", "repo") + '<button class="linkbtn" data-job="coordinator">Change in Models →</button>',
      })] : []), merge] },
    ...configurationSections(),
    ...(HOSTED ? barOrder().map(board => ({ ...repoPage(board, now), group: "Repo shortcuts" })) : []),
  ];
}

/* The section on screen. Appearance stands in for a repo's page until the bar lists that repo,
   for Board layout while `[github]` is off, and for a configuration section with no keys. */
function shownSection() {
  const unlisted = HOSTED && SETTINGS_SECTION.startsWith(repoSection(""))
    && !barOrder().some(b => repoSection(b.name) === SETTINGS_SECTION);
  const empty = Object.hasOwn(FILE_SECTIONS, SETTINGS_SECTION) && !sectionKeys(SETTINGS_SECTION).length;
  return unlisted || empty || (SETTINGS_SECTION === "layout" && !feature("github")) ? "appearance" : SETTINGS_SECTION;
}

const SETTINGS_ICONS = {
  appearance: "M12 3a9 9 0 1 0 0 18c3 0-1-5 2-5h3a5 5 0 0 0 4-5c0-4-4-8-9-8ZM7 11h1m2-4h1m4 1h1",
  agents: "M5 7h14v12H5zM12 3v4m-4 5h1m6 0h1M2 11v4m20-4v4",
  layout: "M3 3h7v7H3zM14 3h7v7h-7zM3 14h7v7H3zM14 14h7v7h-7z",
  tasks: "M4 6l2 2 4-4M4 16l2 2 4-4M13 7h8m-8 10h8",
  sessions: "M3 4h18v16H3zM7 9l3 3-3 3m6 0h4",
  shortcuts: "M2 6h20v12H2zM6 10h1m4 0h1m4 0h1M8 14h8",
  repos: "M5 3h13v18H7a2 2 0 0 1-2-2V3zm0 14h13M9 7h5",
  accounts: "M8 9a4 4 0 1 0 8 0 4 4 0 1 0-8 0M4 21v-1a8 5 0 0 1 16 0v1",
  lanes: "M3 4h18v6H3zM3 14h18v6H3zM6 7h1m-1 10h1",
  coordinator: "M9 3h6v6H9zM3 16h6v5H3zM15 16h6v5h-6zM6 16v-4h12v4M12 9v3",
};
/* Text as the search compares it, with either apostrophe matching the other. */
const searchText = text => text.replace(/’/g, "'").replace(/\s+/g, " ").trim().toLowerCase();

/* What a section says on screen, plus its keywords. */
function sectionText(x) {
  const drawn = [x.group || "Personal", x.label, x.keywords, configurationKeywords(x.id), ...(x.rows || []), x.pane ? x.pane() : ""];
  return searchText(unesc(drawn.join(" ").replace(/<[^>]*>/g, " ")));
}

function settingsNavigation(sections, current) {
  const query = searchText(el("settings-search").value || "");
  let group = "", html = "";
  for (const x of sections) {
    const title = x.group || "Personal";
    if (query && !sectionText(x).includes(query)) continue;
    if (group !== title) {
      html += `<div class="grouph">${title}</div>`;
      group = title;
    }
    const unset = x.rows?.every(r => r.includes('class="srow off"'));
    const icon = SETTINGS_ICONS[x.id] || "M5 4h14v16H5zM9 9h6m-6 5h6";
    html += `<button data-settings="nav" data-section="${esc(x.id)}" aria-selected="${x.id === current.id}">
      <svg aria-hidden="true" viewBox="0 0 24 24"><path d="${icon}"/></svg><span>${esc(x.label)}</span>`
      + (unset ? `<span class="aside">${x.aside || "not set up"}</span>` : "") + "</button>";
  }
  return html || '<div class="empty">No matching settings</div>';
}

el("settings-search").addEventListener("input", renderSettings);
el("settings-search").addEventListener("keydown", ev => {
  if (ev.key === "Enter") el("settings-nav").querySelector("button")?.click();
});

/* A selector for the control `node` by what stays the same across redraws, or "" when it has
   no such attribute. Card part checkboxes differ only in their value. */
function controlSelector(node) {
  const named = [...node.attributes].filter(({ name }) =>
    name === "id" || name.startsWith("data-") || (name === "value" && node.dataset.part));
  return named.length ? node.tagName + named.map(a => `[${a.name}="${CSS.escape(a.value)}"]`).join("") : "";
}

function renderSettings() {
  syncTheme();
  renderKeyHints();
  const node = el("settings");
  if (!node || node.hidden || !STATE) return;
  const sections = settingsSections();
  const shown = shownSection();
  const current = sections.find(x => x.id === shown);
  const nav = settingsNavigation(sections, current);
  const pane = `<h1>${esc(current.label)}</h1><p class="blurb">${esc(current.blurb)}</p>`
    + (current.rows ? `<div class="rows">${current.rows.join("")}</div>` : current.pane()) + configurationPane(current.id);
  if (nav + pane === SETTINGS_DRAWN) return;
  if (document.activeElement?.dataset?.fileKey && !FILE_EDIT.busy && sectionKeys(current.id).includes(document.activeElement.dataset.fileKey)) return;
  SETTINGS_DRAWN = nav + pane;
  // A limit read meanwhile redraws the accounts, which must not lose a half-pasted code.
  const typed = el("acct-code"), code = typed && typed.value, focused = typed && typed === document.activeElement;
  const caret = typed && typed.selectionStart;
  el("settings-body").classList.toggle("wide", current.id === "accounts");
  if (nav !== SETTINGS_NAV_DRAWN) el("settings-nav").innerHTML = SETTINGS_NAV_DRAWN = nav;
  const box = el("settings-pane"), active = document.activeElement;
  const selector = box.contains(active) ? controlSelector(active) : "";
  box.innerHTML = pane;
  const control = selector && box.querySelector(selector);
  if (control) {
    // A size's step and reset buttons go disabled at its limits, so its slider takes the focus.
    const next = control.disabled ? el("size-" + (control.dataset.bump || control.dataset.inherit)) : control;
    next?.focus({ preventScroll: true });
  }
  if (code || focused) {
    const again = el("acct-code");
    // Only within one sign-in, or a key could reach another account. Never into another kind of
    // field either, which could show a key that was hidden.
    if (again && again.type === typed.type && again.dataset.for === typed.dataset.for) {
      again.value = code;
      if (focused) { again.focus(); again.setSelectionRange(caret, caret); }
    }
  }
  tickAges();
}

function openSettings(section) {
  if (el("settings").hidden) {
    SETTINGS_INITIAL = settingsNow();
    SETTINGS_PALETTES = Object.fromEntries(Object.keys(SETTINGS_INITIAL)
      .filter(key => settingAt(key).name === "palette").map(key => [key, ownPalette(key)]));
    PERSONAL_SCOPE = "repo";
    // Refresh externally edited files on reopen, keeping any unsaved work.
    if (!FILE_EDIT.busy && !filesDrafted()) {
      Object.assign(FILE_EDIT, { view: null, targets: {}, error: "", saved: "" });
    }
    el("settings-search").value = "";
    // A terminal left focused under the view would take every key pressed in Settings.
    const focused = document.activeElement;
    if (focused && focused !== document.body) focused.blur();
  }
  // A repo's page can be asked for before the host's list names the repo.
  if (section && (settingsSections().some(x => x.id === section) || (HOSTED && section.startsWith(repoSection("")))))
    SETTINGS_SECTION = section;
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
  syncTheme();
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

/* Turning prompts off asks first, under its row. `key` names the repo's setting. */
function askPromptsOff(key) {
  const { repo } = settingAt(key);
  const own = HOSTED && repoSection(HOSTED.name);
  openSettings(repo ? repoSection(repo) : SETTINGS_SECTION === own ? own : "general");
  SETTINGS_FOLD = { kind: "prompts", key };
  renderSettings();
}

function setPrompts(key, value) {
  SETTINGS_FOLD = null;
  return setBoardSetting(key, value, renderSettings,
    { undo: value === "on" ? () => askPromptsOff(key) : () => setPrompts(key, "on") });
}

/* Lowering pool `p`'s count past running builds asks which to stop, under its row. */
function askFewerLanes(p, wanted, running) {
  // The machine drawer can ask too, and it would cover the question.
  showMachine(false);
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

/* The palette a repo picked itself, or null while it follows the All repos theme. */
function ownPalette(key) {
  const held = BOARD_SETTING_HELD.get(key);
  if (held) return held.own;
  const layers = boardSetting(repoKeyOf(settingAt(key).repo, "personal"));
  return layers ? layers.repo.palette ?? null : boardSetting(key);
}

/* Saves a repo's palette. `restore` puts back an earlier `ownPalette`, where null follows the
   All repos theme again. */
function pickPalette(key, value, restore = false) {
  const { repo } = settingAt(key), before = ownPalette(key);
  const layers = boardSetting(repoKeyOf(repo, "personal"));
  const shown = value || layers?.all.palette || PALETTES[0].id;
  const patch = restore && layers ? { personal: { palette: value }, scope: "repo" } : null;
  return setBoardSetting(key, shown, renderSettings, {
    said: `${repo ? repoLabel(repo) : "the board"} uses the ${paletteName(shown)} theme`,
    undo: () => pickPalette(key, before, true),
    post: (change, earlier, at) => postSetting(patch || change, earlier, at),
    own: value,
  });
}

/* Saves what the Tasks tab's columns stand for, keeping what its cards show. */
function pickWorkColumns(key, by) {
  const before = boardSetting(key) || { by: "stage", show: {} };
  const draw = () => { renderSettings(); if (!settingAt(key).repo) renderWork(); };
  return setBoardSetting(key, { ...before, by }, draw,
    { said: `the Tasks tab's columns are by ${WORK_BYS[by].toLowerCase()}`, undo: () => pickWorkColumns(key, before.by) });
}

function pickCoordinatorMerge(key, value) {
  return setBoardSetting(key, value === "on", renderSettings,
    { undo: () => pickCoordinatorMerge(key, value === "on" ? "off" : "on") });
}

/* Saves the default model. The board clears a default effort the new model lacks, so Undo then
   restores both. */
function pickModel(value) {
  const before = boardSetting("model") || "", effort = boardSetting("effort");
  const clears = effort && modelLacksEffort(defaultModel({ ...STATE.settings, model: value }), effort);
  return setBoardSetting("model", value, renderSettings, clears ? {
    undo: () => setBoardSetting("model", before, renderSettings, { extra: { effort }, undo: () => pickModel(value) }),
  } : {});
}

/* Saves `value` for the setting `key`, asking first where its setting asks. */
function pickSetting(key, value) {
  const { name } = settingAt(key);
  if (name === "prompts") { if (value === "off") askPromptsOff(key); else setPrompts(key, value); }
  else if (name === "model") pickModel(value);
  else if (name === "mode") pickMode(value);
  else if (name === "palette") pickPalette(key, value);
  else if (name === "work_view") pickWorkColumns(key, value);
  else if (name === "keep_drops") savePersonal({ keep_drops: value }, "all");
  else if (name === "coordinator_merge") pickCoordinatorMerge(key, value);
  else setBoardSetting(key, value, renderSettings);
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
    el("settings-search").value = "";
    SETTINGS_SECTION = act.dataset.section;
    SETTINGS_FOLD = null;
    SETTINGS_RECORDING = null;
    setViewHash(`settings=${SETTINGS_SECTION}`);
    renderSettings();
    el("settings-body").scrollTop = 0;
  } else if (what === "pick") {
    const key = act.dataset.key, value = act.dataset.value;
    if (shownSection() === "appearance" && ["mode", "palette", "labels", "density"].includes(key) && boardSetting("personal")) {
      return savePersonal({ [key]: value });
    }
    const current = settingAt(key).name === "palette" ? ownPalette(key) : settingsNow()[key];
    if (value === current && key !== "mode") return;
    pickSetting(key, value);
  } else if (what === "prompts-off" && SETTINGS_FOLD) setPrompts(SETTINGS_FOLD.key, "off");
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
    if (lanePool(key)) setLanes(lanePool(key), was);
    else if (key in SETTINGS_PALETTES) pickPalette(key, SETTINGS_PALETTES[key], true);
    else pickSetting(key, was);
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
  if (t.matches("select[data-setting]")) pickSetting(t.dataset.setting, t.value);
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
