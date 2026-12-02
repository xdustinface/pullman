"use strict";

// ---------------------------------------------------------------------------
// Page chrome: theme + the fixture switch.
// ---------------------------------------------------------------------------
const qs = k => new URLSearchParams(location.search).get(k);
const el = id => document.getElementById(id);
const esc = s => String(s == null ? "" : s).replace(/[&<>"']/g, c =>
  ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));

// The URL if it may become a link, or "". A `javascript:` link would run in this
// page, which can type into every session. The scheme is read as a browser reads
// it: entities decoded, and the whitespace and control characters it skips removed.
const LINK_ENTITIES = {
  amp: "&", lt: "<", gt: ">", quot: '"', apos: "'", colon: ":", tab: "\t", newline: "\n",
};
// Each pass decodes one layer of entities. Bounded so a long `&amp;amp;…` chain
// costs linear time, and a URL still encoded past the bound is refused.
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

// `inner` as a link to `url` in a new tab, or `otherwise` when `safeHref` refuses
// the URL. An empty href would open the board's own page instead.
function extLink(url, attrs, inner, otherwise = `<span ${attrs}>${inner}</span>`) {
  const href = safeHref(url);
  return href ? `<a ${attrs} href="${esc(href)}" target="_blank" rel="noreferrer">${inner}</a>` : otherwise;
}

const FIXTURE = qs("fixture") === "1";
const SCENARIO = qs("scenario") === "calm" ? "calm" : "busy";

// The terminal's colours, read back out of the stylesheet so the palette is
// written in exactly one place. xterm takes a plain object rather than CSS, so
// without this the terminal is the one surface that cannot follow the theme —
// which is how it came to be a fixed dark panel sitting in a light page.
// Replaced by the terminal once it has been built. A hook rather than a
// reference to the terminal itself, because that binding is declared much
// further down and is still in its dead zone when the theme is first applied —
// naming it here would throw before the page had drawn anything at all.
let applyTermTheme = () => {};

// Whether the board's machine can serve a desktop control: the clipboard, or
// showing a path. A board that does not say is assumed able, as every board
// was before it could say.
function desktopCan(name) {
  return (((STATE && STATE.capabilities) || {}).desktop || {})[name] !== false;
}

// The tokens the config set over the stylesheet's own last time, so a theme
// that sets fewer of them clears the rest instead of keeping the other theme's.
let THEME_TOKENS = [];
// The project they came from, kept here because `setTheme` first runs while
// `STATE` is still in its dead zone.
let THEME_PROJECT = {};

// The project's `[theme]`, set on the root element over the stylesheet's own
// values. Inline, so it wins over both palette blocks, which is why it is
// re-applied whenever the theme flips.
function applyThemeTokens(project) {
  if (project) THEME_PROJECT = project;
  project = THEME_PROJECT;
  const theme = document.documentElement.getAttribute("data-theme") === "night" ? "night" : "day";
  const tokens = Object.assign({}, (project.theme || {})[theme]);
  const accent = (project.accent || {})[theme];
  if (accent) tokens.accent = accent;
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
  };
}

function setTheme(theme) {
  document.documentElement.setAttribute("data-theme", theme);
  // Remembered across restarts, so a night preference survives without anyone
  // appending a query parameter to the URL they open.
  try { localStorage.setItem("board.theme", theme); } catch (e) {}
  const url = new URL(location.href);
  url.searchParams.set("theme", theme);
  history.replaceState(null, "", url);
  el("chrome-theme").textContent = theme;
  applyThemeTokens();
  // The attribute above is what the new values hang off, so this is read after
  // it is set. A no-op until the terminal exists, which builds with the same
  // colours itself.
  applyTermTheme();
}
// Adopt whatever the head script already resolved, rather than deriving it a
// second time and risking the two disagreeing.
setTheme(document.documentElement.getAttribute("data-theme") === "night" ? "night" : "day");
el("chrome-theme").addEventListener("click", () =>
  setTheme(document.documentElement.getAttribute("data-theme") === "night" ? "day" : "night"));

// The demo board is a development aid, so its switch shows only on a page that
// was opened as the demo. There it cycles busy, calm, then back to live.
el("chrome-fixture").hidden = !FIXTURE;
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
// An age element re-renders from the clock every second without a full redraw.
const ageSpan = (since, cls, short) =>
  `<span class="age-live ${cls || ""}" data-since="${since == null ? "" : since}" data-short="${short ? 1 : 0}">${
    since == null ? "—" : (short ? fmtShort(now() - since) : fmtAge(now() - since))}</span>`;

// ---------------------------------------------------------------------------
// State
// ---------------------------------------------------------------------------
let STATE = null;
let ETAG = null;
// The board's own fingerprint of everything on it except how fresh each reading
// is, as of the last poll that was actually drawn. Null until the first one, so
// a page that has never rendered always renders.
let CONTENT_VERSION = null;
// When the deck was last drawn in full, and the longest it may go without being.
// The floor is what makes the skip above safe to be wrong: a repaint the hash
// did not ask for costs one render, and a repaint that never comes is a board
// showing yesterday.
let LAST_FULL_RENDER = 0;
const RENDER_FLOOR_MS = 8000;
// The page's own source version, as the server sees it on disk. Captured on the
// first poll so a later change can be noticed and reloaded into.
let PAGE_VERSION = null;
let RELOADING = false;
let FETCHED_AT = 0;
let CONNECTION = { ok: false, message: "connecting…", tone: "" };
let FIXTURE_STATE = null;

// The fixture's clock is frozen so two screenshots of the same theme compare
// byte for byte; the live board advances its own clock between polls.
const now = () => {
  if (!STATE) return Date.now() / 1000;
  return FIXTURE ? STATE.now : STATE.now + (Date.now() / 1000 - FETCHED_AT);
};
const panel = name => (STATE && STATE.panels && STATE.panels[name]) || { present: false, reason: "not reported" };
// Whether this board's config turns a feature on. Off until the board says so,
// so nothing unconfigured is drawn, not even for a moment.
const feature = name => !!(STATE && STATE.features && STATE.features[name]);
// The command a PR button types, filled in for `pr` as the server fills it in,
// or "" when the config gives it none.
function actionCommand(id, pr) {
  const command = (((STATE && STATE.project) || {}).actions || {})[id];
  if (!command) return "";
  const fill = { pr: pr ? pr.number : "", base: pr ? pr.base : "", branch: pr ? pr.branch : "" };
  return command.replace(/\{(pr|base|branch)\}/g, (m, k) => (fill[k] != null && fill[k] !== "" ? String(fill[k]) : m));
}
// This board's session names, as the board spells them. They start with the
// board's own name, so another board on the machine never shares one.
const sessionNames = () => (STATE && STATE.project && STATE.project.sessions) || {};
const prSessionName = (pr, kind) => {
  const prefix = sessionNames().pr_prefix;
  return prefix ? `${prefix}${pr}${kind === "main" ? "" : "-" + kind}` : null;
};

// Whether a branch is one a pull request lands on rather than stacks on: the
// trunk, or a branch matching one of `[github] trunk_patterns`. Unknown trunk
// means no comparison can be made, so nothing is called stacked on its strength.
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

const VERDICT_TONE = {
  mutated: "bad", failed: "bad", stale: "warn", skipped: "warn", blocked: "warn",
  superseded: "warn", unverified: "idle", no_worktree: "idle", verified: "ok",
  checks_passed: "ok", checks_failed: "bad", checks_running: "warn", checks_none: "idle",
};
const VERDICT_WORD = {
  mutated: "gate mutated the tree", failed: "gate failed", stale: "gate stale",
  skipped: "gate skipped", blocked: "gate never ran — machine busy",
  superseded: "gate stood down — newer revision",
  unverified: "not gated", no_worktree: "no worktree", verified: "gated",
  checks_passed: "checks passing", checks_failed: "checks failing", checks_running: "checks running",
  checks_none: "no checks",
};
// GitHub's review decision, worded on a board where GitHub decides the verdict.
const REVIEW_WORD = {
  APPROVED: "approved", CHANGES_REQUESTED: "changes requested", REVIEW_REQUIRED: "review required",
};

// "gate skipped" on its own reads as a hole in the gate. It is usually the
// opposite: a half with nothing in scope, which on an Android-only branch is
// the iOS half behaving exactly as it should. The detail says which half and
// why, but a detail is a tooltip and nobody hovers a tooltip to find out
// whether their branch is fine — measured on #4422, where the session read
// `gate: PASS` and the card read "gate skipped". So the half is lifted into
// the word. The verdict itself does not move: a skipped half is still not a
// pass, per the ruling a gate that never ran is never read as one (#2594).
//
// A pass on `just gate`'s fast tier is green, but it is not the evidence a full
// pass is, so the word says which (#8275).
//
// Where GitHub decides the verdict, the word is the checks' and the review's,
// and a board with no verdict source words the review alone.
function verdictWord(pr) {
  if (!feature("gate_verdicts")) {
    const review = REVIEW_WORD[pr.review] || "";
    if (!feature("check_verdicts")) return review;
    const failing = (pr.checks_failing || []).join(", ");
    const word = VERDICT_WORD[pr.verdict] || "";
    return [pr.verdict === "checks_failed" && failing ? `${word} (${failing})` : word, review]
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
/* Every chip carries the panel it speaks for, so `refreshStamps` can redraw it
   on its own. A poll whose only news is how fresh each reading is must not cost
   a rebuild of the deck, and this is the whole of what such a poll changes. */
function panelChip(p) {
  const key = p.name ? ` data-stamp="${esc(p.name)}"` : "";
  if (!p.present) return "";
  if (p.ts == null) return `<span class="chip warn"${key}>loading…</span>`;
  const stale = p.stale || (p.ttl && now() - p.ts > p.ttl * 2);
  return `<span class="chip ${stale ? "warn" : ""} mono"${key}>as of ${ageSpan(p.ts, "", true)} ago</span>`;
}

/* Every panel in the snapshot by its own name, the nested ones included: the
   extra lane pools and the device pools are panels in their own right, each
   with its own reading and its own chip. */
function panelsByName() {
  const out = {};
  const add = p => { if (p && p.name) out[p.name] = p; };
  const panels = (STATE && STATE.panels) || {};
  for (const key of Object.keys(panels)) {
    const panel = panels[key];
    add(panel);
    if (panel && Array.isArray(panel.data)) panel.data.forEach(add);
  }
  return out;
}

/* The freshness chips and the band, redrawn with the deck left alone.

   This is what a poll costs when nothing the reader can see has moved, which on
   a busy machine is most of them: the lane pool re-reads every second, so its
   stamp changes between every pair of polls while the lanes themselves sit
   still. Rebuilding the deck for that repainted a few hundred cards to put the
   same pixels back, and took the reader's hover and focus with it every time.

   The band is here because it is the other thing that genuinely moves on its
   own — the clock, and whether the board is still answering. */
/* Whether the deck has to be drawn again, given what the board says is on it.

   Three answers in one place so the floor cannot be lost in a later edit of the
   poll: a board that sends no version is drawn every time, a version that moved
   is drawn, and a version that has not moved is drawn anyway once the floor has
   passed. */
function repaintNeeded(version, drawn, sinceFullRender) {
  if (!version || version !== drawn) return true;
  return sinceFullRender >= RENDER_FLOOR_MS;
}

/* Why nothing in the ready column can merge, or "" when something can.

   Asked of what could land rather than of whether the column is empty. The
   emptiness test this replaced also required no gated pull request at all, so
   its own branch for gated ones could never be taken: a column of gated cards
   that every one needed a rebase said nothing, which is the case the message
   was written for. */
function cannotLandReason(flowReady, ready, green) {
  if (flowReady.length || ready.length) return "";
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
  return "Nothing verifies a pull request on this board: one up for review waits in Review, and a draft or one with changes requested stays in progress.";
}

function refreshStamps() {
  const by = panelsByName();
  document.querySelectorAll("[data-stamp]").forEach(node => {
    const p = by[node.getAttribute("data-stamp")];
    if (p) node.outerHTML = panelChip(p);
  });
  const lanes = (STATE.panels || {}).lanes;
  if (lanes && el("panel-machine")) dim("panel-machine", lanes);
  renderBand();
}

function panelNotes(p) {
  if (!p.present) return "";
  let html = "";
  if (p.error && p.ts != null) {
    html += `<div class="note warn"><b>Showing data from ${fmtAge(now() - p.ts)} ago.</b> `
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
