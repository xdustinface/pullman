"use strict";

// The server stores only overrides. Keep the two layers apart when editing defaults.
let PERSONAL_SCOPE = "repo";
const TEXT_SIZES = {
  ui_size: ["Interface", 12, 20, 14],
  reading_size: ["Chat & sessions", 12, 24, 15],
  code_size: ["Code & diffs", 10, 22, 13],
  term_size: ["Terminal", 10, 24, 12],
};
const FONT_CHOICES = {
  font: ["Interface font", { system: "System", humanist: "Humanist", serif: "Serif", mono: "Monospace" }],
  heading: ["Heading font", { system: "System", Georgia: "Georgia", Optima: "Optima", Arial: "Arial" }],
  mono: ["Code & terminal font", { system: "System", Menlo: "Menlo", Monaco: "Monaco", Consolas: "Consolas" }],
};
const personalLayers = () => boardSetting("personal") || { all: {}, repo: {} };
function personalValues(scope = "repo", layers = personalLayers()) {
  return scope === "repo" ? { ...layers.all, ...layers.repo } : layers.all;
}

function personalChange(layers, scope, patch) {
  const picks = { ...layers[scope] };
  for (const [key, value] of Object.entries(patch)) {
    if (value === null) delete picks[key];
    else picks[key] = value;
  }
  return { ...layers, [scope]: picks };
}

/* Puts a saved `patch` of the `scope` layer into `settings`, with the values that follow from it. */
function applyPersonal(settings, scope, patch) {
  // Without layers it is unknown whether the palette is the repo's own, so it stays.
  if (!settings.personal) {
    if ("mode" in patch) settings.mode = patch.mode || "system";
    return;
  }
  settings.personal = personalChange(settings.personal, scope, patch);
  const values = personalValues("repo", settings.personal);
  if ("palette" in patch) settings.palette = values.palette || PALETTES[0].id;
  if ("mode" in patch) settings.mode = values.mode || "system";
}

function savePersonal(patch, scope = PERSONAL_SCOPE) {
  const layers = personalLayers();
  const before = Object.fromEntries(Object.keys(patch).map(k => [k, layers[scope][k] ?? null]));
  const updated = personalChange(layers, scope, patch);
  if ("mode" in patch) {
    unpinTheme();
    // `previewSettings` paints only a mode that changed.
    setTheme();
  }
  const post = async (_, earlier) => {
    const result = FIXTURE ? { ok: true, message: "Preference saved" }
      : await postSetting({ personal: patch, scope }, earlier);
    if (result.ok) {
      if (FIXTURE) applyPersonal(STATE.settings, scope, patch);
      if (scope === "all") for (const read of REPO_READS.values()) {
        if (read.state) applyPersonal(read.state.settings ??= {}, scope, patch);
        if (read.tags) read.tags.state = null;
      }
    }
    return result;
  };
  const render = () => {
    renderSettings();
    followChatDefault();
  };
  return setBoardSetting("personal", updated, render, { post, undo: () => savePersonal(before, scope) });
}

function personalBar() {
  const name = HOSTED?.name || STATE.project?.name;
  const choices = [["all", "All repos"], ["repo", name ? name + " only" : "This repo"]];
  return `<div class="personal-bar"><div class="choices">${choices.map(([id, label]) =>
    `<button class="rtab" data-scope="${id}" aria-selected="${id === PERSONAL_SCOPE}">${esc(label)}</button>`).join("")}</div>`
    + `<span>${PERSONAL_SCOPE === "repo" ? "Only for you in this repo." : "Your defaults. Repo overrides stay in place."}</span></div>`;
}

function personalReset(key, label = "Use my default") {
  return key in personalLayers()[PERSONAL_SCOPE]
    ? `<button class="linkbtn" data-inherit="${key}">${PERSONAL_SCOPE === "all" ? "Reset" : label}</button>` : "";
}

/* `colour` as the `#rrggbb` a colour input takes, or `fallback` when it has no such form. */
function hexColour(colour, fallback) {
  const hex = /^#[0-9a-f]{6}$/i;
  if (!colour || hex.test(colour)) return colour || fallback;
  const paint = document.createElement("canvas").getContext?.("2d");
  if (!paint) return fallback;
  // A canvas keeps its earlier colour when it cannot read the new one.
  paint.fillStyle = fallback;
  paint.fillStyle = colour;
  return hex.test(paint.fillStyle) ? paint.fillStyle : fallback;
}

function appearancePane() {
  const p = personalValues(PERSONAL_SCOPE);
  const choice = (id, label, help, value, options) => settingRow({
    id, label, help, control: segmented(id, value, options), meta: [personalReset(id)].filter(Boolean),
  });
  const sizes = Object.entries(TEXT_SIZES).map(([key, [title, min, max, normal]]) => {
    const v = p[key] ?? normal;
    const step = (by, sign) => `<button class="rbtn" data-bump="${key}" data-by="${by}"
      aria-label="${by > 0 ? "Increase" : "Decrease"} ${title}"${v + by < min || v + by > max ? " disabled" : ""}>${sign}</button>`;
    return `<div class="type-size"><label for="size-${key}">${title}</label>
      <input type="range" id="size-${key}" data-appearance="${key}" min="${min}" max="${max}" step="0.5" value="${v}">
      <div>${step(-.5, "−")}<output for="size-${key}">${v} px</output>${step(.5, "+")}</div>
      <button class="linkbtn" data-inherit="${key}" title="Reset ${title}" aria-label="Reset ${title}"${key in personalLayers()[PERSONAL_SCOPE] ? "" : " disabled"}>↶</button></div>`;
  }).join("");
  const fonts = Object.entries(FONT_CHOICES).map(([id, [label, names]]) => {
    // A font picked for all repos is what a repo without its own pick gets, so it has no Default.
    const inherited = PERSONAL_SCOPE === "repo" && personalLayers().all[id];
    const options = inherited ? names : { "": "Default", ...names };
    return settingRow({
      id, label, meta: [personalReset(id)].filter(Boolean),
      control: `<select aria-label="${label}" class="rbtn" data-appearance="${id}">${Object.entries(options).map(([k, v]) =>
        `<option value="${k}"${k === (p[id] || "") ? " selected" : ""}>${v}</option>`).join("")}</select>`,
    });
  }).join("");
  const accents = ["day", "night"].map(mode => {
    const id = "accent_" + mode, label = MODE_LABELS[mode] + " accent";
    const colour = p[id] || STATE.project?.accent?.[mode];
    return settingRow({ id, label, help: colour || "Follows the palette", control:
      `<input type="color" aria-label="${label}" data-appearance="${id}" value="${hexColour(colour, mode === "day" ? "#356a3a" : "#9ad598")}">${personalReset(id)}` });
  }).join("");
  const origin = PERSONAL_SCOPE === "all" ? movedText("mode", v => MODE_LABELS[v] || v) : "";
  const theme = p.palette || (boardSetting("personal") ? PALETTES[0].id : THEME_PALETTE);
  const mode = p.mode || (boardSetting("personal") ? "system" : THEME_MODE);
  return personalBar() + `<div class="studio"><div>
    <div class="studio-head"><h2>Theme</h2>${personalReset("palette", "Use my default · " + paletteName(personalLayers().all.palette || PALETTES[0].id))}</div>
    ${paletteCards("palette", theme)}
    <div class="rows">${choice("mode","Mode",origin || "System follows your device.",mode,THEME_MODES.map(m=>[m,MODE_LABELS[m]]))}
    ${choice("labels","Label colours","GitHub shows each issue label’s own colour. Themed and Flat restyle PR and issue labels.",p.labels || "github",[["github","GitHub"],["themed","Themed"],["flat","Flat"]])}
    ${choice("density","Card spacing","Fit more cards in each column or give them room.",p.density || "roomy",[["compact","Compact"],["roomy","Roomy"]])}</div>
    <div class="studio-head"><h2>Text size</h2><button class="linkbtn" data-sizes-reset>Reset sizes</button></div>
    <div class="rows">${sizes}</div><h2>Fonts</h2><div class="rows">${fonts}</div>
    <h2>Custom accent</h2><div class="rows">${accents}</div></div>
    <aside class="samples"><small>Live preview</small>
      <div><strong>#428 · Ready to merge</strong><h3>Save filters across restarts</h3>
        ${issueLabel({name:"feature",color:"a2eeef"})} ${issueLabel({name:"web",color:"1d76db"})}<code>feat/saved-filters</code></div>
      <div class="sample-reading"><small>Chat</small><p>Where do we save the filters?</p>The Issues tab keeps your sort and grouping in this browser.</div>
      <div><small>Files changed</small><code>+ const view = readFilters();<br>+ showIssues(view);</code></div>
      <div><small>Terminal</small><code class="sample-terminal">❯ python3 -m pullman<br>main ▌</code></div>
    </aside></div>`;
}

const MODEL_JOBS = {
  work: ["New tasks", "Tasks created here, from Chat or from an issue."],
  "chat-question": ["Chat", "Read-only conversations and quick questions."],
  coordinator: ["Coordinator", "The next fresh coordinator conversation. Merge permissions stay separate."],
  main: ["PR sessions", "Opening a PR session, rebasing and starting a new conversation."],
  review: ["Review & fix", "Fix resumes the reviewer’s conversation."],
  converge: ["Converge", "The session that runs the review and fix cycle."],
  merge: ["Merge session", "Only when an agent handles the merge."],
  trunkred: ["Broken trunk repair", "The lead session when the base branch fails."],
  titles: ["Task titles", "Name new and imported tasks."],
  filing: ["Category suggestions & filing", "Suggest categories and file new tasks. Review columns uses Sonnet unless you pick a model."],
  remaining: ["What’s left?", "Find unfinished work in a session digest."],
};
const JOB_GROUPS = {
  main: ["work", "chat-question", "coordinator"],
  pulls: ["main", "review", "converge"],
  more: ["merge", "trunkred", "titles", "filing", "remaining"],
};
// The jobs that exist only while one of their board features is set up. `converge` is always
// offered, because `pullman context` reports its pick even without a Converge button.
const JOB_FEATURES = { coordinator: ["coordinator"], trunkred: ["trunk_red"], review: ["review", "fix"], merge: ["merge"] };
// The jobs that work on pull requests, which a board without `[github]` has none of.
const GITHUB_JOBS = ["main", "review", "merge"];
const jobOffered = job => (feature("github") || !GITHUB_JOBS.includes(job))
  && (!JOB_FEATURES[job] || JOB_FEATURES[job].some(feature));
let SETTINGS_JOB = "chat-question";
let SETTINGS_PROVIDER = "";
let SETTINGS_MORE = false;

function jobDefault(job, scope = "repo") {
  const { repo, all } = personalLayers(), key = "job_" + job;
  if (scope === "repo" && repo[key]) return [repo[key], "This repo"];
  if (all[key]) return [all[key], "All repos"];
  const configured = ["coordinator","converge"].includes(job) && boardSetting(job + "_model");
  if (configured) return [configured, "Configuration"];
  if (["review","merge","converge"].includes(job)) return [jobDefault("main",scope)[0], "PR sessions"];
  if (["titles","filing","remaining"].includes(job)) return [job === "remaining" ? "sonnet" : "haiku", "Built-in"];
  let base = boardSetting("model") || boardSetting("config_model") || "";
  if (claudeJob(job) && modelAgent(base) !== "claude") return [boardSetting("config_model") || "", "Claude fallback"];
  return [base, "Default model"];
}

const claudeJob = job => !["work","main","review","converge","merge"].includes(job);

function jobSummary(job, scope) {
  const [id, source] = jobDefault(job, scope);
  const agent = modelAgent(id, boardModels(), "");
  return `<span class="job-model">${providerLogo(agent, AGENT_SPECS[agent]?.name)}
    ${esc(modelName(id) || (claudeJob(job) ? "Claude default" : boardSetting("default_model_label") || "Claude default"))}
    <small>${source}</small></span>`;
}

function modelsPane() {
  const job = SETTINGS_JOB, key = "job_" + job;
  const selected = personalLayers()[PERSONAL_SCOPE][key];
  const [current] = jobDefault(job, PERSONAL_SCOPE);
  const google = ["work", "converge"].includes(job);
  const choices = boardModels().filter(m => (!m.work_only || google) && (!claudeJob(job) || m.agent === "claude"));
  const providers = [...new Set(choices.map(m => m.agent))];
  const vendor = SETTINGS_PROVIDER || modelAgent(current, boardModels(), "");
  const active = providers.includes(vendor) ? vendor : providers[0];
  const list = ids => `<div class="rows jobs">${ids.filter(jobOffered).map(id => {
    const [label, help] = MODEL_JOBS[id];
    return `<button data-job="${id}" aria-pressed="${job === id}"><span><b>${label}</b><small>${help}</small></span>
      ${jobSummary(id, PERSONAL_SCOPE)}</button>`;
  }).join("")}</div>`;
  return `<div class="rows">${modelRow(STATE.settings, settingsNow())}${effortRow(STATE.settings, settingsNow())}</div>`
    + personalBar() + `<div class="studio"><div>${list(JOB_GROUPS.main)}<h2>Pull requests</h2>${list(JOB_GROUPS.pulls)}
    <button class="more-jobs linkbtn" data-more-jobs aria-expanded="${SETTINGS_MORE}">${SETTINGS_MORE ? "▾" : "▸"} More defaults · Merge, repair and background jobs</button>
    ${SETTINGS_MORE ? list(JOB_GROUPS.more) : ""}</div>
    <aside class="model-picker rows"><h2>${MODEL_JOBS[job][0]}</h2><p>${MODEL_JOBS[job][1]}</p>
    ${job === "coordinator" ? '<button class="linkbtn" data-settings="nav" data-section="coordinator">Coordinator settings →</button>' : ""}
    <h3>Provider</h3><div class="vendors">${providers.map(id => `<button data-vendor="${esc(id)}" class="rbtn" aria-pressed="${id === active}">${providerLogo(id, AGENT_SPECS[id]?.name)}${esc(AGENT_SPECS[id]?.name || id)}</button>`).join("")}</div>
    <h3>Model</h3><button data-inherit="${key}" aria-pressed="${!selected}">${PERSONAL_SCOPE === "repo" ? "Inherit default" : "Automatic"}</button>
    ${choices.filter(m=>m.agent===active).map(m=>`<button data-job-model="${esc(m.id)}" aria-pressed="${selected === m.id}">${esc(m.label)}</button>`).join("")}
    ${selected && !choices.some(m=>m.id===selected) ? `<p>${esc(modelName(selected))} is unavailable here.</p>` : ""}
    <p>${claudeJob(job) ? "This job currently requires Claude." : google ? "Google requires Agent view and a linked account." : "Providers installed on this machine."}</p></aside></div>`;
}

/* Sets one text size, or goes back to the native ones for null. The stylesheet scales each
   surface's own size by the choice over its default. The live preview and the terminal use the
   size itself. */
function applyTextSize(key, size) {
  const root = document.documentElement, name = key.replace("_", "-");
  if (size) {
    root.style.setProperty("--" + name, size + "px");
    root.style.setProperty(`--${name}-scale`, size / TEXT_SIZES[key][3]);
  } else {
    root.style.removeProperty("--" + name);
    root.style.removeProperty(`--${name}-scale`);
  }
}

function applyAppearance(p) {
  const root = document.documentElement;
  root.setAttribute("data-labels", p.labels || "github");
  root.setAttribute("data-density", p.density || "roomy");
  for (const key of Object.keys(TEXT_SIZES)) applyTextSize(key, p[key]);
  const stack = (font, system, fallback) => (font === "system" ? system : font && `${font}, ${fallback}`);
  THEME_FONTS = {
    ui: { system: "var(--system)", humanist: "Optima, Candara, sans-serif", serif: "Georgia, serif", mono: "var(--mono)" }[p.font],
    mono: stack(p.mono, "var(--system-mono)", "monospace"),
    disp: stack(p.heading, "var(--system)", "var(--ui)"),
  };
  THEME_ACCENTS = { day: p.accent_day, night: p.accent_night };
  applyThemeTokens();
  applyTermTheme();
}

function labelTone(name) {
  let hash = 0;
  for (const letter of String(name)) hash = (31 * hash + letter.charCodeAt(0)) >>> 0;
  return ["ok", "accent", "bad", "warn", "run"][hash % 5];
}

function previewSettings() {
  const layers = boardSetting("personal");
  if (!layers) return;
  const editing = !el("settings").hidden && shownSection() === "appearance";
  const p = personalValues(editing ? PERSONAL_SCOPE : "repo", layers);
  const held = BOARD_SETTING_HELD.has("personal");
  const mode = editing || held ? p.mode || "system" : boardSetting("mode");
  const palette = editing || held ? p.palette || PALETTES[0].id : boardSetting("palette");
  if (mode !== THEME_MODE || palette !== THEME_PALETTE) setTheme(mode, palette);
  const next = JSON.stringify(p);
  if (next !== APPLIED_LOOK) {
    APPLIED_LOOK = next;
    applyAppearance(p);
  }
}
let APPLIED_LOOK = "";

function cardPartsPane(groups, key, shows) {
  return Object.entries(groups).map(([group, parts]) => `<h2>${esc(group)}</h2><div class="rows">`
    + Object.entries(parts).map(([part, [label]]) =>
      `<label class="part-choice"><input type="checkbox" data-part="${key}" value="${part}"${shows(part) ? " checked" : ""}>${esc(label)}</label>`
    ).join("") + "</div>").join("");
}

document.addEventListener("input", ev => {
  const t = ev.target;
  if (t.type === "range" && t.dataset.appearance) {
    t.nextElementSibling.querySelector("output").textContent = t.value + " px";
    applyTextSize(t.dataset.appearance, t.value);
  }
});
document.addEventListener("change", ev => {
  const t = ev.target, key = t.dataset?.appearance, part = t.dataset?.part;
  if (key) {
    savePersonal({ [key]: t.type === "range" ? Number(t.value) : t.value || null });
    if (t.type === "range") el(t.id)?.focus({ preventScroll: true });
  }
  if (part) {
    const value = boardSetting(part) || {};
    setBoardSetting(part, { ...value, show: { ...value.show, [t.value]: t.checked } }, () => {
      renderSettings();
      if (part === "work_view") renderWork(); else renderMergeQueue();
    });
  }
});
document.addEventListener("click", ev => {
  const btn = ev.target instanceof Element && ev.target.closest("#settings-pane button");
  if (!btn) return;
  const d = btn.dataset;
  if (d.scope) { PERSONAL_SCOPE = d.scope; SETTINGS_PROVIDER = ""; }
  else if (d.inherit) return savePersonal({ [d.inherit]: null });
  else if ("sizesReset" in d) return savePersonal(Object.fromEntries(Object.keys(TEXT_SIZES).map(k => [k, null])));
  else if (d.bump) return savePersonal({ [d.bump]: (personalValues(PERSONAL_SCOPE)[d.bump] ?? TEXT_SIZES[d.bump][3]) + Number(d.by) });
  else if (d.job) {
    SETTINGS_JOB = d.job;
    SETTINGS_PROVIDER = "";
    if (SETTINGS_SECTION !== "agents") {
      PERSONAL_SCOPE = "repo";
      settingsAction({ dataset: { settings: "nav", section: "agents" } });
    }
  } else if (d.vendor) SETTINGS_PROVIDER = d.vendor;
  else if (d.jobModel) return savePersonal({ ["job_" + SETTINGS_JOB]: d.jobModel });
  else if ("moreJobs" in d) {
    SETTINGS_MORE = !SETTINGS_MORE;
    if (!SETTINGS_MORE && JOB_GROUPS.more.includes(SETTINGS_JOB)) {
      SETTINGS_JOB = "chat-question";
      SETTINGS_PROVIDER = "";
    }
  } else return;
  renderSettings();
  if (d.job) document.querySelector(".model-picker")?.scrollIntoView({ block: "nearest" });
});
