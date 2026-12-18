"use strict";

// ---------------------------------------------------------------------------
// The Pull requests tab: every author's pull requests, a numbered page at a time from
// GitHub's search, with the filters in a sidebar. Each filter becomes part of that search, so it works on a repo of
// any size.
// ---------------------------------------------------------------------------

// Whether the Pull requests tab is the one shown. `showDeck` sets it.
let PULLS_ON = false;
// The filters, as `/api/pulls` takes them. An empty value means any.
const PULL_DEFAULTS = { state: "open", author: "", review: "", checks: "", label: "", draft: "", sort: "updated", q: "" };
const PULL_SHOW = { ...PULL_DEFAULTS };
// The page shown and the answer for it. `seq` changes with every ask, so an older reply is dropped.
let PULLS = { page: 1, pages: 1, total: null, openTotal: null, rows: [], state: "idle", error: "", open: null, seq: 0, at: 0 };
// What the sidebar offers and how many each would show, for the filters `key` names.
let PULL_SIDE = { key: null, state: "idle", counts: {}, viewer: "", people: [], labels: [], at: 0 };
// Whether the sort menu is open.
let PULL_MENU = false;
let PULLS_TYPING = null;
// A tab left alone this long reads its page again when shown.
const PULLS_EVERY_MS = 120000;

const PULL_STATES = [["open", "Open"], ["merged", "Merged"], ["closed", "Closed"]];
const PULL_SORTS = { updated: "Recently updated", newest: "Newest", oldest: "Oldest", comments: "Most commented" };
// The sidebar's fixed filters: each one's values with their name and icon.
const PULL_PICKS = {
  review: { asks_you: ["Asks for your review", "person"], required: ["Waiting for a review", "eye", "warn"],
    changes: ["Changes requested", "changes", "bad"], approved: ["Approved", "passed", "ok"] },
  checks: { passed: ["Passing", "passed", "ok"], failed: ["Failing", "closed", "bad"], running: ["Running", "clock", "warn"] },
};
const PULL_REVIEWS = { APPROVED: ["Approved", "passed", "ok"], CHANGES_REQUESTED: ["Changes requested", "changes", "bad"],
  REVIEW_REQUIRED: ["Review required", "eye", "warn"] };
// The mark on a reviewer's picture: its tone, its drawing and what the picture's tooltip says.
const PULL_VERDICTS = {
  APPROVED: ["ok", '<path d="M3.5 8.5l3 3 6-7"/>', "approved"],
  CHANGES_REQUESTED: ["bad", '<path d="M4 8h8"/>', "requested changes"],
  REQUESTED: ["warn", '<path d="M8 4.5V8h3"/>', "was asked to review"],
  DISMISSED: ["", '<path d="M4 8h.1M8 8h.1M12 8h.1"/>', "had their review dismissed"],
};
// The pictures a row has room for.
const PULL_FACES = 3;

/* The filters as a query, without those named in `leave`. */
function pullQuery(leave, start = {}) {
  const query = new URLSearchParams(start);
  for (const [name, value] of Object.entries(PULL_SHOW)) if (value && !leave.includes(name)) query.set(name, value);
  return query;
}

/* One answer of the board, or `{error}` saying why there is none. */
async function askPulls(url) {
  try {
    const res = await fetch(url);
    const body = await res.json().catch(() => ({}));
    return res.ok && body.ok ? body : { error: body.error || `the board refused this (${res.status})` };
  } catch (err) {
    return { error: `the board did not answer: ${err.message || err}` };
  }
}

/* Reads `page` of the pull requests the filters match. */
async function loadPulls(page) {
  clearTimeout(PULLS_TYPING);
  const seq = PULLS.seq + 1;
  PULLS = { ...PULLS, page, state: "loading", error: "", open: null, seq };
  renderPulls();
  loadPullCounts();
  const body = FIXTURE ? FIXTURE_STATE.pull_list(PULL_SHOW, page) : await askPulls(`${API}pulls?${pullQuery([], { page: String(page) })}`);
  if (seq !== PULLS.seq) return;
  keepAvatars(body);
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

/* Reads the sidebar's counts, unless the ones for these filters are held. They take longer
   than a page, which does not wait for them. */
async function loadPullCounts() {
  const key = String(pullQuery(["sort"]));
  const held = PULL_SIDE.key === key;
  if (held && (PULL_SIDE.state === "loading" || (PULL_SIDE.state === "done" && Date.now() - PULL_SIDE.at < PULLS_EVERY_MS))) return;
  PULL_SIDE = { ...PULL_SIDE, key, state: "loading" };
  renderPulls();
  const body = FIXTURE ? FIXTURE_STATE.pull_counts(PULL_SHOW) : await askPulls(`${API}pulls/counts?${key}`);
  if (PULL_SIDE.key !== key) return;
  keepAvatars(body);
  PULL_SIDE = body.error ? { ...PULL_SIDE, state: "failed", counts: {}, error: body.error }
    : { ...body, key, state: "done", at: Date.now() };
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

/* Shows or hides the sort menu under its button. */
function openPullMenu(button) {
  if (closePullMenu()) return;
  PULL_MENU = true;
  const pop = el("pull-menu");
  pop.innerHTML = Object.entries(PULL_SORTS).map(([value, name]) =>
    `<button role="menuitemradio" aria-checked="${PULL_SHOW.sort === value}" data-pull-sort="${value}">`
    + `<span class="tick">${PULL_SHOW.sort === value ? "✓" : ""}</span><span>${name}</span></button>`).join("");
  pop.hidden = false;
  placeMenu(pop, button, true);
}

function closePullMenu() {
  if (!PULL_MENU) return false;
  PULL_MENU = false;
  el("pull-menu").hidden = true;
  return true;
}

/* Puts one filter on, or takes it off when it is on already. */
function pickPull(name, value) {
  PULL_SHOW[name] = PULL_SHOW[name] === value ? PULL_DEFAULTS[name] : value;
  refilterPulls(false);
}

function clearPullFilters() {
  Object.assign(PULL_SHOW, PULL_DEFAULTS, { state: PULL_SHOW.state, sort: PULL_SHOW.sort });
  el("prq").value = "";
  refilterPulls(false);
}

const pullsFiltered = () => Object.keys(PULL_DEFAULTS)
  .some(name => name !== "state" && name !== "sort" && PULL_SHOW[name] !== PULL_DEFAULTS[name]);

// The author filter that finds who wrote a row.
const pullAuthor = r => (r.bot ? `${r.author}[bot]` : r.author);

/* The people to filter by, as `{value, bot}`. Until the counts land, and for an author picked
   meanwhile, the ones on the page stand in. The reader has a button of their own, so their
   login is listed only while it is picked. */
function pullPeople() {
  const people = new Map(PULL_SIDE.people.map(p => [p.value, p]));
  const picked = PULL_SHOW.author;
  if (!people.size) PULLS.rows.forEach(r => { if (r.author) people.set(pullAuthor(r), { value: pullAuthor(r), bot: r.bot }); });
  if (picked && !picked.endsWith("@me") && !people.has(picked)) people.set(picked, { value: picked, bot: picked.endsWith("[bot]") });
  return [...people.values()].filter(p => p.value !== PULL_SIDE.viewer || p.value === picked);
}

function pullLabels() {
  const labels = new Map(PULL_SIDE.labels.map(l => [l.name, l]));
  if (!labels.size) PULLS.rows.forEach(r => (r.labels || []).forEach(l => labels.set(l.name, l)));
  if (PULL_SHOW.label && !labels.has(PULL_SHOW.label)) labels.set(PULL_SHOW.label, { name: PULL_SHOW.label, color: "" });
  return [...labels.values()];
}

function pullSideHTML() {
  const pick = (filter, value, name, icon) => ({
    attrs: `data-pull-filter="${filter}" data-value="${esc(value)}"`, name, icon,
    count: (PULL_SIDE.counts[filter] || {})[value], on: PULL_SHOW[filter] === value });
  const fixed = filter => Object.entries(PULL_PICKS[filter]).map(([value, [name, glyph, tone]]) => pick(filter, value, name, filterIcon(glyph, tone)));
  const me = PULL_SIDE.viewer;
  const failed = PULL_SIDE.state === "failed"
    ? `<div class="fnote" title="${esc(PULL_SIDE.error)}">The counts could not be read. <button class="pvlink" data-pull-recount>Try again</button></div>` : "";
  return failed
    + filterGroup("pull-state", "", PULL_STATES.map(([state, name]) =>
      ({ ...pick("state", state, name, refIcon(state)), attrs: `data-pull-state="${state}"` })))
    + filterGroup("pull-review", "Review", fixed("review"))
    + filterGroup("pull-checks", "Checks", fixed("checks"))
    + filterGroup("pull-author", "Author", [
      pick("author", "@me", me ? `${me} (you)` : "You", me ? pvAvatar(me, false, "xs") : filterIcon("person")),
      ...pullPeople().map(p => { const name = p.value.replace(/\[bot\]$/, ""); return pick("author", p.value, name, pvAvatar(name, p.bot, "xs")); }),
      pick("author", "-@me", "Everyone but you", filterIcon("people"))])
    + filterGroup("pull-label", "Label", pullLabels().map(l => pick("label", l.name, l.name, labelDot(l.color))))
    + (PULL_SHOW.state === "open" || PULL_SHOW.draft ? filterGroup("pull-draft", "Drafts",
      [pick("draft", "hide", "Hide drafts", refIcon("open")), pick("draft", "only", "Only drafts", refIcon("draft"))]) : "");
}

function renderPullBar() {
  const side = el("pull-side");
  side.classList.toggle("reading", PULL_SIDE.state === "loading");
  writeFilters(side, pullSideHTML());
  const many = PULLS.total === 1 ? "1 pull request" : `${Number(PULLS.total).toLocaleString()} pull requests`;
  issueWrite(el("pull-sum"), (PULLS.total == null || PULLS.state === "failed" ? "" : many)
    + (pullsFiltered() ? ` <button class="pvlink" data-pull-clear>Clear filters</button>` : ""));
  issueWrite(el("pull-order"), barButton(`data-pull-menu aria-haspopup="true" title="Sort the list"`, "sort", PULL_SORTS[PULL_SHOW.sort]));
}

/* --- rows --------------------------------------------------------------- */

const rowState = ([text, glyph, tone], title = "") =>
  `<span class="lst${tone ? ` ${tone}` : ""}"${title ? ` title="${esc(title)}"` : ""}>${filterIcon(glyph)}${text}</span>`;

/* What stands between a row and its merge: a conflict first, then the review. A row without
   `additions` is one whose facts GitHub did not answer, so its review is unknown. */
function pullReviewHTML(r) {
  if (r.state === "open" && r.conflict) return rowState(["Merge conflict", "conflict", "bad"]);
  if (PULL_REVIEWS[r.review] && (r.state === "open" || r.review !== "REVIEW_REQUIRED")) return rowState(PULL_REVIEWS[r.review]);
  return r.state === "open" && r.additions != null ? rowState(["No review required", "none", "off"]) : "";
}

function pullChecksHTML(r) {
  const { passed = 0, failed = 0, running = 0 } = r.check_counts || {};
  const title = `${passed} passed, ${failed} failed, ${running} running or waiting`;
  if (["failure", "error"].includes(r.checks)) return rowState([failed ? `${failed} failing` : "Checks fail", "closed", "bad"], title);
  if (["pending", "expected"].includes(r.checks)) {
    return rowState([running ? `${passed + failed} of ${passed + failed + running} checks done` : "Checks running", "clock", "warn"], title);
  }
  if (r.checks === "success") return rowState([passed ? `${passed} check${passed === 1 ? "" : "s"} passed` : "Checks pass", "passed", "ok"], title);
  return "";
}

function pullFacesHTML(r) {
  const all = r.reviewers || [];
  const faces = all.slice(0, PULL_FACES).map(who => {
    const [tone, path, says] = PULL_VERDICTS[who.state] || PULL_VERDICTS.DISMISSED;
    return `<span class="lface" title="${esc(who.author)} ${says}">${pvAvatar(who.author, who.bot, "xs").replace(/ title="[^"]*"/, "")}`
      + `<b class="${tone}"><svg viewBox="0 0 16 16" aria-hidden="true">${path}</svg></b></span>`;
  }).join("");
  const rest = all.slice(PULL_FACES).map(who => who.author);
  return `<span class="lfaces">${faces}${rest.length ? `<span class="t-mut" title="${esc(rest.join(", "))}">+${rest.length}</span>` : ""}</span>`;
}

/* One pull request. A row the board holds opens it, any other unfolds its description. */
function pullRowHTML(r, open) {
  const state = r.state === "open" && r.draft ? "draft" : r.state;
  const ts = Date.parse(r.closed || r.updated) / 1000;
  const did = !r.closed ? "updated" : r.state === "merged" ? "merged" : "closed";
  const trunk = ((STATE && STATE.project) || {}).trunk;
  const base = r.base && r.base !== trunk ? ` → ${esc(r.base)}` : "";
  const size = r.additions == null ? ""
    : `<span class="t-ok">+${r.additions}</span> <span class="t-bad">−${r.deletions || 0}</span>`;
  return listRow({ attrs: `data-pull-row="${r.number}"`, cls: open ? " on" : "", lead: refIcon(state),
    title: esc(r.title), full: r.title, number: r.number, labels: r.labels || [], author: r.author || "ghost", bot: r.bot,
    facts: [Number.isFinite(ts) && `<span>${did} ${issueAge(ts)} ago</span>`,
      r.head && `<span class="lbranch" title="${esc(r.head)} into ${esc(r.base || "")}">${esc(r.head)}${base}</span>`],
    side: `${pullFacesHTML(r)}<div class="lstate">${pullReviewHTML(r)}${pullChecksHTML(r)}</div>
    <div class="lsize"><span class="mono rdiff">${size}</span>${rowComments(r.comments)}</div>`,
  }) + (open ? ghOverviewHTML(r, stageButton(r, "rbtn tiny")) : "");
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
    html = waitBlock("Asking GitHub for the pull requests");
  } else if (!PULLS.rows.length) {
    html = `<div class="empty">No pull requests match these filters.</div>`;
  } else {
    html = PULLS.rows.map(r => pullRowHTML(r, PULLS.open === r.number)).join("") + pagerHTML(PULLS.page, PULLS.pages);
  }
  list.classList.toggle("reading", PULLS.state === "loading" && PULLS.rows.length > 0);
  issueWrite(list, html);
}

/* Handles a click inside the Pull requests tab, or answers false. */
function pullsClick(ev) {
  const t = ev.target;
  const menu = t.closest("[data-pull-menu]");
  if (menu) { openPullMenu(menu); return true; }
  closePullMenu();
  const sort = t.closest("[data-pull-sort]");
  if (sort) {
    if (PULL_SHOW.sort !== sort.dataset.pullSort) { PULL_SHOW.sort = sort.dataset.pullSort; refilterPulls(false); }
    return true;
  }
  const filter = t.closest("[data-pull-filter]");
  if (filter) { pickPull(filter.dataset.pullFilter, filter.dataset.value); return true; }
  if (t.closest("[data-pull-recount]")) { loadPullCounts(); return true; }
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
  if (ev.key === "/" && PULLS_ON && !frontView() && !ev.metaKey && !ev.ctrlKey && !ev.altKey && !isTyping(ev.target)) {
    el("prq").focus();
    return true;
  }
  if (ev.key !== "Escape") return false;
  if (closePullMenu()) return true;
  if (ev.target && ev.target.id === "prq" && ev.target.value) {
    ev.target.value = PULL_SHOW.q = "";
    refilterPulls(false);
    return true;
  }
  return false;
}
