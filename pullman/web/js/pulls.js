"use strict";

// ---------------------------------------------------------------------------
// The Pull requests tab: every author's pull requests, a numbered page at a time from
// GitHub's search. Each filter becomes part of that search, so it works on a repo of
// any size.
// ---------------------------------------------------------------------------

// Whether the Pull requests tab is the one shown. `showDeck` sets it.
let PULLS_ON = false;
// The filters, as `/api/pulls` takes them. An empty value means any.
const PULL_DEFAULTS = { state: "open", author: "", review: "", checks: "", label: "", draft: "", sort: "updated", q: "" };
const PULL_SHOW = { ...PULL_DEFAULTS };
// The page shown and the answer for it. `seq` changes with every ask, so an older reply is dropped.
let PULLS = { page: 1, pages: 1, total: null, openTotal: null, rows: [], state: "idle", error: "", open: null, seq: 0, at: 0 };
// The open filter menu's name, or null.
let PULL_MENU = null;
let PULLS_TYPING = null;
// A tab left alone this long reads its page again when shown.
const PULLS_EVERY_MS = 120000;

const PULL_STATES = [["open", "Open"], ["merged", "Merged"], ["closed", "Closed"]];
// Each menu's label, then its values with the words for them. The first value is the default.
const PULL_MENUS = {
  author: ["Author", { "": "Anyone", "@me": "You", "-@me": "Everyone but you" }],
  review: ["Review", { "": "Any", asks_you: "Asks for your review", approved: "Approved",
    changes: "Changes requested", required: "Waiting for a review" }],
  checks: ["Checks", { "": "Any", passed: "Passing", failed: "Failing", running: "Running" }],
  label: ["Label", { "": "Any" }],
  draft: ["Drafts", { "": "Shown", hide: "Hidden", only: "Only drafts" }],
  sort: ["Sort", { updated: "Recently updated", newest: "Newest", oldest: "Oldest", comments: "Most commented" }],
};
const REVIEW_WORDS = { APPROVED: ["approved", "t-ok"], CHANGES_REQUESTED: ["changes requested", "t-bad"],
  REVIEW_REQUIRED: ["review required", "t-mut"] };
const CHECK_DOTS = { success: ["t-ok", "Checks pass"], failure: ["t-bad", "Checks fail"], error: ["t-bad", "Checks fail"],
  pending: ["t-warn", "Checks running"], expected: ["t-warn", "Checks expected"] };

function pullsURL(page) {
  const query = new URLSearchParams({ page: String(page) });
  for (const [name, value] of Object.entries(PULL_SHOW)) if (value) query.set(name, value);
  return `/api/pulls?${query}`;
}

/* Reads `page` of the pull requests the filters match. */
async function loadPulls(page) {
  clearTimeout(PULLS_TYPING);
  const seq = PULLS.seq + 1;
  PULLS = { ...PULLS, page, state: "loading", error: "", open: null, seq };
  renderPulls();
  let body;
  try {
    body = FIXTURE ? FIXTURE_STATE.pull_list(PULL_SHOW, page) : null;
    if (!body) {
      const res = await fetch(pullsURL(page));
      body = await res.json().catch(() => ({}));
      if (!res.ok || !body.ok) body = { error: body.error || `the board refused this (${res.status})` };
    }
  } catch (err) {
    body = { error: `the board did not answer: ${err.message || err}` };
  }
  if (seq !== PULLS.seq) return;
  // A page past the end, once pull requests have closed, reads the last page instead.
  const last = body.pages || 1;
  if (!body.error && page > last && !(body.results || []).length) { loadPulls(last); return; }
  // The tab's count is the total of the unfiltered open ones, so only that read sets or drops it.
  const counted = PULL_SHOW.state === "open" && !pullsFiltered();
  PULLS = body.error
    ? { ...PULLS, state: "failed", error: body.error, openTotal: counted ? null : PULLS.openTotal }
    : { ...PULLS, state: "done", rows: body.results || [], total: body.total, pages: body.pages || 1, at: Date.now(),
      openTotal: counted ? body.total : PULLS.openTotal };
  renderPulls();
}

/* Shows a row's new draft state at once, since GitHub's search takes a while to say it. */
function stagePullRow(number, draft) {
  const row = PULLS.rows.find(r => String(r.number) === String(number));
  if (!row) return;
  row.draft = draft;
  renderPulls();
}

/* Reads the first page again after a filter changes. Typing waits for a pause. */
function refilterPulls(typed) {
  clearTimeout(PULLS_TYPING);
  if (typed) PULLS_TYPING = setTimeout(() => loadPulls(1), 400);
  else loadPulls(1);
}

/* Reads the page when the tab is shown and its answer is missing or old. */
function showPulls() {
  if (PULLS.state !== "loading" && (!PULLS.at || Date.now() - PULLS.at >= PULLS_EVERY_MS)) loadPulls(PULLS.page);
  else renderPulls();
}

function pullMenuButton(menu) {
  const [label, values] = PULL_MENUS[menu];
  const value = PULL_SHOW[menu];
  const shown = menu === "label" ? value : values[value] ?? value;
  const changed = value !== PULL_DEFAULTS[menu];
  return `<button class="rbtn tiny${changed ? " on" : ""}" data-pull-menu="${menu}" aria-haspopup="true"`
    + ` aria-expanded="${PULL_MENU === menu}">${label}${changed || menu === "sort" ? `: ${esc(shown)}` : ""} <span class="icar">▾</span></button>`;
}

function pullMenuHTML(menu) {
  const item = (value, html) => `<button role="menuitemradio" aria-checked="${PULL_SHOW[menu] === value}" data-pull-pick="${esc(value)}">`
    + `<span class="tick">${PULL_SHOW[menu] === value ? "✓" : ""}</span><span>${html}</span></button>`;
  const words = { ...PULL_MENUS[menu][1] };
  // People and labels on the page so far, since GitHub's search cannot list them all.
  const seen = (pick, out) => PULLS.rows.forEach(r => pick(r).forEach(v => { out[v.key] = v.html; }));
  if (menu === "author") seen(r => (r.author ? [{ key: r.author, html: esc(r.author) }] : []), words);
  if (menu === "label") {
    const known = (ISSUE_OPTIONS.labels || []).map(l => ({ key: l.name, html: issueLabel(l) }));
    known.forEach(v => { words[v.key] = v.html; });
    seen(r => (r.labels || []).map(l => ({ key: l.name, html: issueLabel(l) })), words);
  }
  if (PULL_SHOW[menu] && !(PULL_SHOW[menu] in words)) words[PULL_SHOW[menu]] = esc(PULL_SHOW[menu]);
  return Object.entries(words).map(([value, html]) => item(value, menu === "author" || menu === "label" ? html : esc(html))).join("");
}

function openPullMenu(button) {
  const menu = button.dataset.pullMenu;
  if (PULL_MENU === menu) { closePullMenu(); return; }
  PULL_MENU = menu;
  showPullMenu(button);
  renderPullBar();
  // The repo's labels, so a label missing from this page can be picked too.
  if (menu === "label") {
    loadIssueOptions().then(read => {
      const now = document.querySelector(`[data-pull-menu="${menu}"]`);
      if (read && PULL_MENU === menu && now) showPullMenu(now);
    });
  }
}

/* Draws the open menu under `button`. */
function showPullMenu(button) {
  const pop = el("pull-menu");
  pop.innerHTML = pullMenuHTML(PULL_MENU);
  pop.hidden = false;
  placeMenu(pop, button);
}

function closePullMenu() {
  if (!PULL_MENU) return false;
  PULL_MENU = null;
  el("pull-menu").hidden = true;
  renderPullBar();
  return true;
}

function pickPull(value) {
  const menu = PULL_MENU;
  closePullMenu();
  if (PULL_SHOW[menu] === value) return;
  PULL_SHOW[menu] = value;
  refilterPulls(false);
}

function clearPullFilters() {
  Object.assign(PULL_SHOW, PULL_DEFAULTS, { state: PULL_SHOW.state, sort: PULL_SHOW.sort });
  el("prq").value = "";
  refilterPulls(false);
}

const pullsFiltered = () => Object.keys(PULL_DEFAULTS)
  .some(name => name !== "state" && name !== "sort" && PULL_SHOW[name] !== PULL_DEFAULTS[name]);

function renderPullBar() {
  const total = PULLS.state === "done" ? PULLS.total : null;
  issueWrite(el("pull-state"), PULL_STATES.map(([state, name]) =>
    `<button data-pull-state="${state}" aria-pressed="${PULL_SHOW.state === state}">${refIcon(state)}${name}`
    + `${PULL_SHOW.state === state && total != null ? ` <span class="mono">${total}</span>` : ""}</button>`).join(""));
  issueWrite(el("pull-filters"), ["author", "review", "checks", "label", "draft"].map(pullMenuButton).join("")
    + (pullsFiltered() ? `<button class="pvlink" data-pull-clear>Clear filters</button>` : ""));
  issueWrite(el("pull-order"), pullMenuButton("sort"));
}

/* One pull request. A row the board holds opens it, any other unfolds its description. */
function pullRowHTML(r, open) {
  const state = r.state === "open" && r.draft ? "draft" : r.state;
  const [review, tone] = REVIEW_WORDS[r.review] || ["", ""];
  const [dot, checks] = CHECK_DOTS[r.checks] || ["", ""];
  const ts = Date.parse(r.closed || r.updated) / 1000;
  const size = r.additions == null ? ""
    : `<span class="t-ok">+${r.additions}</span> <span class="t-bad">−${r.deletions || 0}</span>`;
  return `<div class="irow pull plrow${open ? " on" : ""}" data-pull-row="${r.number}">
    ${refIcon(state)}<span class="mono inum">#${r.number}</span>
    <span class="ittl" title="${esc(r.title)}">${esc(r.title)}</span>
    <span class="ilabs">${(r.labels || []).map(issueLabel).join("")}</span>
    <span class="plwho">${esc(r.author || "")}</span>
    <span class="plrev ${tone}">${review}</span>
    <span class="plck ${dot}" title="${checks}">${dot ? "●" : ""}</span>
    <span class="mono rdiff">${size}</span>
    <span class="icm"${r.comments ? ` title="${r.comments} comment${r.comments === 1 ? "" : "s"}"` : ""}>${r.comments ? pvIcon(PV_GLYPH.comment) + r.comments : ""}</span>
    <span class="iago mono" title="${r.closed ? (r.state === "merged" ? "Merged" : "Closed") : "Last changed"}">${Number.isFinite(ts) ? issueAge(ts) : ""}</span>
  </div>${open ? ghOverviewHTML(r, stageButton(r, "rbtn tiny")) : ""}`;
}

/* The page numbers, GitHub's way: the first, the last, and two either side of this one. */
function pagerHTML(page, pages) {
  if (pages <= 1) return "";
  const shown = [...new Set([1, pages, ...[-2, -1, 0, 1, 2].map(d => page + d)])]
    .filter(n => n >= 1 && n <= pages).sort((a, b) => a - b);
  const parts = [];
  shown.forEach((n, i) => {
    if (i && n - shown[i - 1] > 1) parts.push(`<span class="gap">…</span>`);
    parts.push(`<button data-pull-page="${n}"${n === page ? ` aria-current="page"` : ""}>${n}</button>`);
  });
  return `<nav class="pager" aria-label="Pages">
    <button data-pull-page="${page - 1}"${page <= 1 ? " disabled" : ""}>‹ Previous</button>${parts.join("")}
    <button data-pull-page="${page + 1}"${page >= pages ? " disabled" : ""}>Next ›</button></nav>`;
}

function renderPulls() {
  document.querySelectorAll("[data-pull-count]").forEach(n => {
    n.textContent = PULL_SHOW.state === "open" && !pullsFiltered() && PULLS.openTotal != null ? PULLS.openTotal : "";
  });
  if (!PULLS_ON) return;
  renderPullBar();
  const list = el("pull-list");
  let html = "";
  if (PULLS.state === "failed") {
    html = `<div class="note"><b>The pull requests could not be read.</b> ${esc(PULLS.error)}
      <button class="rbtn tiny" data-pull-page="${PULLS.page}">Try again</button></div>`;
  } else if (PULLS.state === "loading" && !PULLS.rows.length) {
    html = `<div class="empty">Asking GitHub…</div>`;
  } else if (!PULLS.rows.length) {
    html = `<div class="empty">No pull requests match these filters.</div>`;
  } else {
    html = PULLS.rows.map(r => pullRowHTML(r, PULLS.open === r.number)).join("") + pagerHTML(PULLS.page, PULLS.pages);
  }
  list.classList.toggle("reading", PULLS.state === "loading");
  issueWrite(list, html);
}

/* Handles a click inside the Pull requests tab, or answers false. */
function pullsClick(ev) {
  const t = ev.target;
  const menu = t.closest("[data-pull-menu]");
  if (menu) { openPullMenu(menu); return true; }
  const pick = t.closest("[data-pull-pick]");
  if (pick) { pickPull(pick.dataset.pullPick); return true; }
  closePullMenu();
  const state = t.closest("[data-pull-state]");
  if (state) {
    if (PULL_SHOW.state !== state.dataset.pullState) { PULL_SHOW.state = state.dataset.pullState; refilterPulls(false); }
    return true;
  }
  if (t.closest("[data-pull-clear]")) { clearPullFilters(); return true; }
  const page = t.closest("[data-pull-page]");
  if (page && !page.disabled) {
    loadPulls(Number(page.dataset.pullPage));
    el("pull-list").scrollTop = 0;
    return true;
  }
  const row = t.closest("[data-pull-row]");
  if (row) {
    const n = Number(row.dataset.pullRow);
    if (prByNumber(n)) openPRView(n);
    else {
      PULLS.open = PULLS.open === n ? null : n;
      if (PULLS.open) readDescription(PULLS.rows.find(r => r.number === n), renderPulls);
      renderPulls();
    }
    return true;
  }
  return false;
}

/* Handles a key pressed in the Pull requests tab. Whether it was one. */
function pullsKey(ev) {
  if (ev.key !== "Escape") return false;
  if (closePullMenu()) return true;
  if (ev.target && ev.target.id === "prq" && ev.target.value) {
    ev.target.value = PULL_SHOW.q = "";
    refilterPulls(false);
    return true;
  }
  return false;
}
