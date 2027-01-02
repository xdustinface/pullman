"use strict";

// ---------------------------------------------------------------------------
// Page chrome: theme and the fixture switch.
// ---------------------------------------------------------------------------
const qs = k => new URLSearchParams(location.search).get(k);
const el = id => document.getElementById(id);
const esc = s => String(s == null ? "" : s).replace(/[&<>"']/g, c =>
  ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
// Joins words as a sentence lists them: "a, b and c".
const andList = words => (words.length > 1 ? `${words.slice(0, -1).join(", ")} and ${words.at(-1)}` : words.join(""));
// Turns `esc`-ed text back into what was written.
const unesc = s => s.replace(/&(amp|lt|gt|quot|#39);/g, (e, name) =>
  ({ amp: "&", lt: "<", gt: ">", quot: '"', "#39": "'" }[name]));

// The URL if it may become a link, or "". A `javascript:` link could type into
// every session, so the scheme is read as a browser reads it.
const LINK_ENTITIES = {
  amp: "&", lt: "<", gt: ">", quot: '"', apos: "'", colon: ":", tab: "\t", newline: "\n",
};
// Bounded, so a URL still encoded past the last pass is refused.
const LINK_DECODE_PASSES = 4;
function safeHref(url) {
  const raw = String(url == null ? "" : url);
  let seen = raw, prev, passes = 0;
  do {
    if (passes++ === LINK_DECODE_PASSES) return "";
    prev = seen;
    seen = seen.replace(/&(?:#x([0-9a-f]+)|#(\d+)|([a-z]+));?/gi, (m, hex, dec, name) => {
      if (hex || dec) return String.fromCodePoint(Math.min(parseInt(hex || dec, hex ? 16 : 10), 0x10ffff));
      return LINK_ENTITIES[name.toLowerCase()] ?? m;
    });
  } while (seen !== prev);
  const scheme = /^([a-z][a-z0-9+.-]*):/i.exec(seen.replace(/[\u0000-\u0020\u007f]/g, ""));
  return !scheme || /^(https?|mailto)$/i.test(scheme[1]) ? raw : "";
}

// `inner` as a link in a new tab, or `otherwise` when `safeHref` refuses the URL.
function extLink(url, attrs, inner, otherwise = `<span ${attrs}>${inner}</span>`) {
  const href = safeHref(url);
  return href ? `<a ${attrs} href="${esc(href)}" target="_blank" rel="noreferrer">${inner}</a>` : otherwise;
}

// The row being dragged in a list `mountSort` sorts, as `{ box, id }`, or null.
let SORTING = null;

/* Lets the rows of `box` that match `rows` be dragged into another order. `idOf` names a row, and
   `move(id, beside, after)` puts one right before or after another. `across` is for rows that
   run sideways. */
function mountSort(box, rows, idOf, move, across) {
  const rowOf = ev => (ev.target.closest ? ev.target.closest(rows) : null);
  const unmark = marks => marks.forEach(mark => box.querySelectorAll(`.${mark}`).forEach(r => r.classList.remove(mark)));
  box.addEventListener("dragstart", ev => {
    const row = rowOf(ev);
    if (!row) return;
    SORTING = { box, id: idOf(row) };
    ev.dataTransfer.effectAllowed = "move";
    ev.dataTransfer.setData("application/x-pullman-row", SORTING.id);
    requestAnimationFrame(() => row.classList.add("drag"));
  });
  box.addEventListener("dragover", ev => {
    const row = rowOf(ev);
    if (!SORTING || SORTING.box !== box || !row) return;
    ev.preventDefault();
    unmark(["dropb", "dropa"]);
    if (idOf(row) === SORTING.id) return;
    const r = row.getBoundingClientRect();
    const before = across ? ev.clientX < r.left + r.width / 2 : ev.clientY < r.top + r.height / 2;
    row.classList.add(before ? "dropb" : "dropa");
  });
  const end = () => { SORTING = null; unmark(["dropb", "dropa", "drag"]); };
  box.addEventListener("drop", ev => {
    const row = rowOf(ev), from = SORTING;
    if (!from || from.box !== box || !row) return;
    ev.preventDefault();
    const beside = idOf(row), after = row.classList.contains("dropa");
    end();
    if (beside !== from.id) move(from.id, beside, after);
  });
  box.addEventListener("dragend", end);
  // A drag whose end never arrived would hold the list still.
  box.addEventListener("pointerdown", end);
}

/* Makes `box` hold `html` and keeps every node that already matches. A selection, caret or
   inner scroll in an unchanged part survives, where setting `innerHTML` would drop it. */
function patchHTML(box, html) {
  if (!box.firstChild) { box.innerHTML = html; return; }
  const next = document.createElement("template");
  next.innerHTML = html;
  patchChildren(box, next.content);
}

/* Makes the children of `old` match those of `next`, pair by pair in order. A form field
   is kept only when equal, because its typed value no longer follows its attribute. A prompt
   field is kept when it has the same `data-keep` key, with its caret and files on their way. */
function patchChildren(old, next) {
  const want = [...next.childNodes];
  want.forEach((node, i) => {
    const have = old.childNodes[i];
    if (!have) old.appendChild(node);
    else if (have.isEqualNode(node)) return;
    else if (have.nodeType === 3 && node.nodeType === 3) have.nodeValue = node.nodeValue;
    else if (have.nodeName === "PROMPT-FIELD" && node.nodeName === "PROMPT-FIELD" && have.dataset.keep && have.dataset.keep === node.dataset.keep) {
      // Setting an equal text would drop the caret and any file still on its way.
      if (!have.composing && have.value !== node.textContent) have.value = node.textContent;
    }
    else if (have.nodeType === 1 && have.nodeName === node.nodeName && !/^(INPUT|TEXTAREA|SELECT|PROMPT-FIELD)$/.test(have.nodeName)) {
      [...have.attributes].forEach(a => { if (!node.hasAttribute(a.name)) have.removeAttribute(a.name); });
      [...node.attributes].forEach(a => { if (have.getAttribute(a.name) !== a.value) have.setAttribute(a.name, a.value); });
      patchChildren(have, node);
    } else old.replaceChild(node, have);
  });
  while (old.childNodes.length > want.length) old.removeChild(old.lastChild);
}

// A page opened from disk has no board to ask, so it always shows the demo.
const FIXTURE = qs("fixture") === "1" || location.protocol === "file:";
const SCENARIO = qs("scenario") === "calm" ? "calm" : "busy";

// Replaced once the terminal is built. A hook, because the terminal's binding is
// still in its temporal dead zone when the theme is first applied.
let applyTermTheme = () => {};
// The accents and fonts picked in Settings, which win over the project's own.
let THEME_ACCENTS = {};
let THEME_FONTS = {};

// Whether the board's machine can serve a desktop control. Unsaid means able.
function desktopCan(name) {
  return (((STATE && STATE.capabilities) || {}).desktop || {})[name] !== false;
}

// Set last time, so a theme that sets fewer clears the rest.
let THEME_TOKENS = [];
// Kept here, because `setTheme` first runs before `STATE` exists.
let THEME_PROJECT = {};

/* The theme the page shows now, `day` or `night`. */
const shownTheme = () => (document.documentElement.getAttribute("data-theme") === "night" ? "night" : "day");

/* The colours `project` sets over its palette in the theme shown now, its accent included. */
function projectTokens(project) {
  const theme = shownTheme();
  const tokens = Object.assign({}, ((project || {}).theme || {})[theme]);
  const accent = ((project || {}).accent || {})[theme];
  if (accent) tokens.accent = accent;
  return tokens;
}

// Inline on the root element, so it wins over both palette blocks.
function applyThemeTokens(project) {
  if (project) THEME_PROJECT = project;
  const tokens = projectTokens(THEME_PROJECT);
  const custom = THEME_ACCENTS[shownTheme()];
  if (custom) tokens.accent = custom;
  for (const [name, font] of Object.entries(THEME_FONTS)) if (font) tokens[name] = font;
  const style = document.documentElement.style;
  for (const name of THEME_TOKENS) if (!(name in tokens)) style.removeProperty(`--${name}`);
  for (const [name, value] of Object.entries(tokens)) style.setProperty(`--${name}`, value);
  THEME_TOKENS = Object.keys(tokens);
}

function termTheme() {
  const css = getComputedStyle(document.documentElement);
  const read = (name, fallback) => css.getPropertyValue(name).trim() || fallback;
  return {
    background: read("--term-bg", "#13161a"),
    foreground: read("--term-fg", "#d9dde2"),
    cursor: read("--term-cursor", "#79aaf2"),
    selectionBackground: read("--term-sel", "#2a3a52"),
    // One colour in every state, as the scrollbar has no hover look elsewhere on the page.
    scrollbarSliderBackground: read("--line2", "#3a4250"),
    scrollbarSliderHoverBackground: read("--line2", "#3a4250"),
    scrollbarSliderActiveBackground: read("--line2", "#3a4250"),
  };
}

/* Paints `mode` (`system`, `day` or `night`) in `palette`, and caches both for a
   page opened without the board. */
function setTheme(mode = THEME_MODE, palette = THEME_PALETTE) {
  THEME_MODE = THEME_MODES.includes(mode) ? mode : "system";
  THEME_PALETTE = knownPalette(palette) ? palette : PALETTES[0].id;
  document.documentElement.setAttribute("data-theme", THEME_PINNED || resolveTheme(THEME_MODE));
  document.documentElement.setAttribute("data-palette", THEME_PALETTE);
  try {
    localStorage.setItem("board.theme", THEME_MODE);
    localStorage.setItem("board.palette", THEME_PALETTE);
  } catch (e) {}
  applyThemeTokens();
  // After the attributes are set, since the new values hang off them.
  applyTermTheme();
}
setTheme();

/* Takes the board's mode and palette, picked in another window or before a reload. */
function syncTheme() {
  if (boardSetting("personal")) return previewSettings();
  const mode = boardSetting("mode") || THEME_MODE;
  const palette = boardSetting("palette") || THEME_PALETTE;
  if (mode !== THEME_MODE || palette !== THEME_PALETTE) setTheme(mode, palette);
}

/* A picked mode ends the hold `?pin=` put on the page. */
function unpinTheme() {
  if (!THEME_PINNED) return;
  THEME_PINNED = null;
  const url = new URL(location.href);
  url.searchParams.delete("pin");
  history.replaceState(history.state, "", url);
}

if (window.matchMedia) {
  const dark = window.matchMedia("(prefers-color-scheme: dark)");
  const follow = () => { if (THEME_MODE === "system") setTheme(); };
  if (dark.addEventListener) dark.addEventListener("change", follow);
}

// Cycles busy, calm, then back to live. From disk, where nothing is live, back to busy.
el("chrome").hidden = !FIXTURE;
el("chrome-fixture").textContent = `fixture · ${SCENARIO}`;
el("chrome-fixture").addEventListener("click", () => {
  const url = new URL(location.href);
  if (SCENARIO === "busy") { url.searchParams.set("scenario", "calm"); }
  else { url.searchParams.delete("fixture"); url.searchParams.delete("scenario"); }
  location.href = url.toString();
});

// ---------------------------------------------------------------------------
// Formatting. Every age is derived from an absolute timestamp and the clock, so
// the payload itself never carries one and can be served from an ETag.
// ---------------------------------------------------------------------------
const pad = n => String(n).padStart(2, "0");

function fmtAge(sec) {
  if (sec == null) return "—";
  sec = Math.max(0, Math.round(sec));
  if (sec < 60) return `${sec}s`;
  if (sec < 3600) return `${Math.floor(sec / 60)}m ${pad(sec % 60)}s`;
  if (sec < 86400) return `${Math.floor(sec / 3600)}h ${pad(Math.floor((sec % 3600) / 60))}m`;
  return `${Math.floor(sec / 86400)}d`;
}
function fmtShort(sec) {
  if (sec == null) return "—";
  sec = Math.max(0, Math.round(sec));
  if (sec < 60) return `${sec}s`;
  if (sec < 3600) return `${Math.round(sec / 60)}m`;
  if (sec < 86400) return `${Math.floor(sec / 3600)}h`;
  return `${Math.floor(sec / 86400)}d`;
}
function fmtClock(ts) {
  const d = new Date(ts * 1000);
  return `${pad(d.getHours())}:${pad(d.getMinutes())}`;
}
const sameDay = (a, b) => new Date(a * 1000).toDateString() === new Date(b * 1000).toDateString();
const recentDay = ts => (sameDay(ts, now()) ? "Today" : sameDay(ts, now() - 86400) ? "Yesterday" : "");
const fmtDay = ts => new Date(ts * 1000).toLocaleDateString("en-US", { month: "short", day: "numeric" });
// An age element re-renders from the clock every second without a full redraw.
const ageSpan = (since, cls, short) =>
  `<span class="age-live ${cls || ""}" data-since="${since == null ? "" : since}" data-short="${short ? 1 : 0}">${
    since == null ? "—" : (short ? fmtShort(now() - since) : fmtAge(now() - since))}</span>`;

// ---------------------------------------------------------------------------
// State
// ---------------------------------------------------------------------------
let STATE = null;
let ETAG = null;
// The board's fingerprint of everything but freshness, as last drawn.
let CONTENT_VERSION = null;
// The floor bounds how long a wrong skip can leave the deck stale.
let LAST_FULL_RENDER = 0;
const RENDER_FLOOR_MS = 8000;
// The page's source version on disk, captured on the first poll.
let PAGE_VERSION = null;
let RELOADING = false;
let FETCHED_AT = 0;
let CONNECTION = { ok: false, message: "connecting…", tone: "" };
let FIXTURE_STATE = null;

// The fixture's clock is frozen, so screenshots compare byte for byte.
const now = () => {
  if (!STATE) return Date.now() / 1000;
  return FIXTURE ? STATE.now : STATE.now + (Date.now() / 1000 - FETCHED_AT);
};
const panel = name => (STATE && STATE.panels && STATE.panels[name]) || { present: false, reason: "not reported" };
// Off until the board says so, so nothing unconfigured is ever drawn.
const feature = name => !!(STATE && STATE.features && STATE.features[name]);
// The command a PR button types, filled in as the server fills it, or "".
function actionCommand(id, pr) {
  const command = (((STATE && STATE.project) || {}).actions || {})[id];
  return command ? fillTemplate(command, pr) : "";
}

// `text` with each `{field}` the pull request knows filled in, and the rest left as written.
function fillTemplate(text, pr) {
  const fill = pr ? { pr: pr.number, base: pr.base, branch: pr.branch, head: pr.head_sha } : {};
  return text.replace(/\{(pr|base|branch|head)\}/g, (m, k) => (fill[k] != null && fill[k] !== "" ? String(fill[k]) : m));
}
const sessionNames = () => (STATE && STATE.project && STATE.project.sessions) || {};
const prSessionName = (pr, kind) => {
  const prefix = sessionNames().pr_prefix;
  return prefix ? `${prefix}${pr}${kind === "main" ? "" : "-" + kind}` : null;
};

// Whether a pull request lands on this branch rather than stacks on it. With no
// known trunk nothing is called stacked.
function isTrunk(branch) {
  const project = (STATE && STATE.project) || {};
  if (!project.trunk || !branch) return true;
  const glob = p => new RegExp("^" + p.replace(/[.+^${}()|[\]\\]/g, "\\$&")
    .replace(/\*/g, ".*").replace(/\?/g, ".") + "$");
  return branch === project.trunk || (project.trunk_patterns || []).some(p => glob(p).test(branch));
}

// The trunk a red-trunk panel speaks of, as the server names it.
function trunkRedName(p) {
  return ((p || panel("trunk_red")).data || {}).trunk || ((STATE && STATE.project) || {}).trunk || "trunk";
}

// The session of the trunk-red lead while there is one to attach to, or "".
function trunkRedLead() {
  const data = panel("trunk_red").data || {};
  const lead = (data.supervisor || {}).lead;
  return lead && lead !== "absent" ? data.lead_session || "" : "";
}

const VERDICT_TONE = {
  mutated: "bad", failed: "bad", stale: "warn", skipped: "warn", blocked: "warn",
  superseded: "warn", unverified: "idle", no_worktree: "idle", verified: "ok",
  checks_passed: "ok", checks_failed: "bad", checks_running: "warn", checks_none: "idle",
  checks_waiting: "warn",
};
const VERDICT_WORD = {
  mutated: "gate mutated the tree", failed: "gate failed", stale: "gate stale",
  skipped: "gate skipped", blocked: "gate could not run",
  superseded: "gate replaced by a newer run",
  unverified: "not gated", no_worktree: "no worktree", verified: "gated",
  checks_passed: "checks passing", checks_failed: "checks failing", checks_running: "checks running",
  checks_none: "no checks", checks_waiting: "waiting on its author",
};
// GitHub's review decision, worded on a board where GitHub decides the verdict.
const REVIEW_WORD = {
  APPROVED: "approved", CHANGES_REQUESTED: "changes requested", REVIEW_REQUIRED: "review required",
};

// A skipped verdict names the skipped half, which usually just had nothing in
// scope. It still never reads as a pass. A fast-tier pass says so.
function verdictWord(pr) {
  if (!feature("gate_verdicts")) {
    const review = REVIEW_WORD[pr.review] || "";
    if (!feature("check_verdicts")) return review;
    const failing = (pr.checks_failing || []).join(", ");
    const word = VERDICT_WORD[pr.verdict] || "";
    const steps = (pr.waiting_steps || []).join(", ");
    return [pr.verdict === "checks_failed" && failing ? `${word} (${failing})`
      : pr.verdict === "checks_waiting" && steps ? `waiting on ${steps}` : word, review]
      .filter(Boolean).join(" · ");
  }
  const word = VERDICT_WORD[pr.verdict] || pr.verdict;
  if (pr.verdict === "verified" && (pr.gates || []).some(g => g.tier === "fast")) return `${word} (fast)`;
  if (pr.verdict !== "skipped") return word;
  const half = /`([^`]+)`/.exec(pr.verdict_detail || "");
  return half ? `${half[1]} ${word}` : word;
}

// ---------------------------------------------------------------------------
// Panel chrome: age, staleness and the two kinds of nothing.
// ---------------------------------------------------------------------------
/* Each chip names its panel, so `refreshStamps` can redraw it alone. */
function panelChip(p) {
  const key = p.name ? ` data-stamp="${esc(p.name)}"` : "";
  if (!p.present) return "";
  if (p.ts == null) return `<span class="chip warn"${key}>loading…</span>`;
  const stale = p.stale || (p.ttl && now() - p.ts > p.ttl * 2);
  return `<span class="chip ${stale ? "warn" : ""} mono"${key}>as of ${ageSpan(p.ts, "", true)} ago</span>`;
}

/* What an empty place shows while its data is read. `what` says what is read: `waitBlock`
   for a whole panel, with `more` under it, and `waitLine` within a line of text. */
const waitBlock = (what, more = "") =>
  `<div class="ghwait">${fan()}<b>${what}</b>${more ? `<span>${more}</span>` : ""}</div>`;
const waitLine = what => `<span class="ghwait line">${fan()}${what}</span>`;

// How the first read of the pull requests stands. A failed one is retried, so the panel
// still says `loading` then.
const pullsRead = () => {
  const gh = panel("github");
  return !(gh.data || {}).loading ? "read" : gh.error ? "failed" : "asking";
};
// Whether a pull request the board lacks may still come from that read.
const pullsPending = () => pullsRead() === "asking";
const NO_PULL = `<div class="empty">This pull request is not in the board's current read.</div>`;

/* Every panel in the snapshot by name, nested pool panels included, with the host's machine
   panels in place of the board's. */
function panelsByName() {
  const out = {};
  const add = p => { if (p && p.name) out[p.name] = p; };
  const panels = { ...((STATE && STATE.panels) || {}), ...((HOST_MACHINE && HOST_MACHINE.panels) || {}) };
  for (const key of Object.keys(panels)) {
    const panel = panels[key];
    add(panel);
    if (panel && Array.isArray(panel.data)) panel.data.forEach(add);
  }
  return out;
}

/* Whether the deck must be drawn again: no version, a moved version, or the
   floor passed. */
function repaintNeeded(version, drawn, sinceFullRender) {
  if (!version || version !== drawn) return true;
  return sinceFullRender >= RENDER_FLOOR_MS;
}

/* Why nothing in the ready column can merge, or "" when something can. `held` is the finished
   pull requests GitHub will not merge as they are. */
function cannotLandReason(flowReady, ready, green, held = []) {
  if (flowReady.length || ready.length) return "";
  if (held.length) return "Every finished pull request is still a draft or conflicts with the trunk.";
  if (feature("gate_verdicts")) {
    return green.length
      ? "Every gated pull request needs a rebase or a fresh gate run first."
      : "No open pull request has a gate artifact matching its current tree.";
  }
  if (feature("check_verdicts")) {
    return green.length
      ? "Every pull request with passing checks still needs a review, or does not merge cleanly."
      : "No open pull request has its checks passing.";
  }
  return green.length
    ? "Every pull request up for review still needs a review, or does not merge cleanly."
    : "No open pull request is up for review.";
}

/* The merge queue's one-sentence note on where its verdict comes from. */
function verdictCaveat() {
  if (feature("gate_verdicts")) {
    return "Green here means a local gate artifact matches this exact tree. GitHub checks are shown but are not the source of truth.";
  }
  if (feature("check_verdicts")) {
    const required = (panel("github").data || {}).required_checks || [];
    return required.length
      ? `Green here means the required GitHub checks (${required.join(", ")}) passed on the head commit.`
      : "Green here means every GitHub check passed on the head commit. A pull request with no checks is never green.";
  }
  return "Nothing verifies a pull request on this board: green means it is up for review, and a draft or one with changes requested is not.";
}

/* Redraws the freshness chips and the band, leaving the deck alone. */
function refreshStamps() {
  const by = panelsByName();
  document.querySelectorAll("[data-stamp]").forEach(node => {
    const p = by[node.getAttribute("data-stamp")];
    if (p) node.outerHTML = panelChip(p);
  });
  if (el("panel-machine")) dim("panel-machine", machinePanel("lanes"));
  renderBand();
}

function panelNotes(p) {
  if (!p.present) return "";
  let html = "";
  if (p.error && p.ts != null) {
    html += `<div class="note warn"><b>Showing data from ${ageSpan(p.ts)} ago.</b> `
      + `The last refresh failed: ${esc(p.error)}</div>`;
  } else if (p.error) {
    html += `<div class="note bad"><b>This panel has no data at all.</b> ${esc(p.error)}</div>`;
  }
  return html;
}

function dim(id, p) {
  const node = el(id);
  const stale = p.present && (p.stale || (p.ts != null && p.ttl && now() - p.ts > p.ttl * 3));
  node.classList.toggle("dim", !!stale);
}
