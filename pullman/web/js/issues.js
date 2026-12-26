"use strict";

// ---------------------------------------------------------------------------
// Issues: the repo's issues in the merge queue's place, and one issue full-cover
// ---------------------------------------------------------------------------
// Whether the Issues tab is the one shown. `WORK_ON` is the Tasks tab's, and `showDeck` sets both.
let ISSUES_ON = false;
/* The open issues as the board last sent them. `version` names that answer, and the board
   leaves the rows out while it still holds the same one. */
let ISSUES = { rows: [], version: "", total: 0, closed: 0, reading: false, complete: false, error: null, at: 0, busy: false, again: "" };
// Closed issues, a page at a time. `seq` drops the answer to a read that was replaced.
let ISSUES_CLOSED = { rows: [], next: null, state: "idle", error: null, seq: 0 };
const ISSUES_EVERY_MS = 30000;
// Out of sight, only the count on the tab is kept.
const ISSUES_HIDDEN_MS = 300000;
// While the board still reads from GitHub, which shows each page as it lands.
const ISSUES_READING_MS = 1000;
const ISSUES_TIMEOUT_MS = 40000;

const ISSUE_VIEW_KEY = "board.issues";
const issueKept = (() => {
  try { return JSON.parse(localStorage.getItem(ISSUE_VIEW_KEY)) || {}; } catch { return {}; }
})();
// What the list shows. A set per dimension of `ISSUE_DIMS`, empty for no filter.
const ISSUE_SHOW = {
  state: "open", age: "", sort: issueKept.sort || "updated", group: issueKept.group || "",
  stand: new Set(), prio: new Set(), label: new Set(), type: new Set(), area: new Set(), author: new Set(), milestone: new Set(),
};
// The groups the reader folded, by name.
const ISSUE_FOLDED = new Set();
// The row the keyboard is on, and the issue open in the view, by number.
let ISSUE_AT = null;
let ISSUE_OPEN = null;
// Each opened issue as last read, by number.
const ISSUE_READS = new Map();

// The types a title's `type(area): ` prefix may name. Any other word there is an area.
const ISSUE_TYPES = new Set(["build", "bug", "chore", "ci", "design", "docs", "epic", "feat", "feature", "fix",
  "perf", "refactor", "research", "revert", "security", "style", "test"]);
const ISSUE_PREFIX = /^([A-Za-z]{2,16})(?:\(([^)]{1,60})\))?!?:\s+(?=\S)/;
const ISSUE_PRIORITY = /^(?:priority\s*[:/-]\s*(.+)|(p[0-4]))$/i;
const ISSUE_PRIORITY_RANK = { critical: 0, urgent: 0, highest: 0, p0: 0, high: 1, p1: 1, medium: 2, normal: 2, p2: 2,
  low: 4, p3: 4, lowest: 5, p4: 5 };
const ISSUE_DAY = 86400;

/* What a title's prefix says, as `{type, areas, prefix, text}`. Most issues carry their type
   and area there rather than in a label. */
function issueTitle(title) {
  const m = ISSUE_PREFIX.exec(title);
  if (!m) return { type: "", areas: [], prefix: "", text: title };
  const word = m[1].toLowerCase(), known = ISSUE_TYPES.has(word);
  const areas = (m[2] || "").toLowerCase().split(/[,/\s]+/).filter(Boolean);
  return { type: known ? word : "", areas: known ? areas : [word, ...areas], prefix: m[0], text: title.slice(m[0].length) };
}

// A row with what its title says, read once per row.
const issueRow = row => ({ ...row, ...issueTitle(row.title) });

const issueOpenState = i => i.state === "issue_open";
const issueStand = i => (i.pull ? "pull" : issueWork(i.number) ? "work" : "free");
const ISSUE_STANDS = { free: "Not started", work: "Has a task", pull: "Has a pull request" };
function issuePriority(i) {
  for (const l of i.labels) {
    const m = ISSUE_PRIORITY.exec(l.name);
    if (m) return (m[1] || m[2]).toLowerCase();
  }
  return "";
}

// Each filter: its name, the values an issue has in it, and the word for having none.
const ISSUE_DIMS = {
  stand: ["Where it stands", i => [issueStand(i)], ""],
  prio: ["Priority", i => [issuePriority(i)], "No priority"],
  label: ["Label", i => {
    const names = i.labels.map(l => l.name).filter(n => !ISSUE_PRIORITY.test(n));
    return names.length ? names : [""];
  }, "No label"],
  type: ["Type", i => [i.type], "No type"],
  area: ["Area", i => (i.areas.length ? i.areas : [""]), "No area"],
  author: ["Author", i => [i.author], "No author"],
  milestone: ["Milestone", i => [i.milestone || ""], "No milestone"],
};
const issueValue = (dim, value) => (dim === "stand" ? ISSUE_STANDS[value] : value) || ISSUE_DIMS[dim][2];
const ISSUE_AGES = {
  today: ["New in the last day", i => now() - i.created < ISSUE_DAY],
  week: ["Changed this week", i => now() - i.updated < 7 * ISSUE_DAY],
  quiet: ["Quiet for 60 days", i => now() - i.updated > 60 * ISSUE_DAY],
};
const priorityRank = word => ISSUE_PRIORITY_RANK[word] ?? 3;
const issueRank = i => priorityRank(issuePriority(i));
const ISSUE_SORTS = {
  updated: ["Recently changed", (a, b) => b.updated - a.updated],
  created: ["Newest", (a, b) => b.number - a.number],
  oldest: ["Oldest", (a, b) => a.number - b.number],
  priority: ["Priority", (a, b) => issueRank(a) - issueRank(b) || b.updated - a.updated],
  comments: ["Most discussed", (a, b) => b.comments - a.comments || b.updated - a.updated],
};
// How the list can be split, and the group each issue belongs to.
const ISSUE_GROUPS = {
  "": ["No groups", null],
  area: ["Area", i => i.areas.join(", ") || "No area"],
  type: ["Type", i => i.type || "No type"],
  priority: ["Priority", i => issuePriority(i) || "No priority"],
  milestone: ["Milestone", i => i.milestone || "No milestone"],
  stand: ["Where it stands", i => ISSUE_STANDS[issueStand(i)]],
  parent: ["Parent issue", i => (i.parent ? `#${i.parent.number} ${i.parent.title}`
    : i.parts ? `#${i.number} ${i.title}` : "No parent issue")],
};

const issueRows = () => (ISSUE_SHOW.state === "closed" ? ISSUES_CLOSED.rows : ISSUES.rows);
const issueByNumber = number => ISSUES.rows.concat(ISSUES_CLOSED.rows).find(i => String(i.number) === String(number)) || null;

/* Whether `number` is known to be an issue of this repo rather than a pull request. */
function isIssue(number) {
  return !!issueByNumber(number) || ISSUE_READS.has(String(number))
    || /^issue_/.test((REFS.get(`${refBoardRepo()}#${number}`.toLowerCase()) || {}).state || "");
}

/* Whether the list can be filtered or split by `dim`. A closed issue's row carries no `pull`, so
   where it stands is unknown. */
const issueDimOn = dim => dim !== "stand" || ISSUE_SHOW.state === "open";
const issueGroup = () => (issueDimOn(ISSUE_SHOW.group) ? ISSUE_SHOW.group : "");

/* Whether the filters let `i` through. `skip` leaves one out, for the counts beside its own values. */
function issuePasses(i, skip) {
  const words = (el("iq").value || "").toLowerCase().split(/[\s,]+/).filter(Boolean);
  const text = words.length ? `#${i.number} ${i.title} ${i.labels.map(l => l.name).join(" ")}`.toLowerCase() : "";
  // A list of numbers, as a check's report ends with, finds each of them.
  const numbers = words.length > 1 && words.every(w => /^#?\d+$/.test(w));
  return (numbers ? words.some(w => w.replace("#", "") === String(i.number)) : words.every(w => text.includes(w)))
    && (skip === "age" || !ISSUE_SHOW.age || ISSUE_AGES[ISSUE_SHOW.age][1](i))
    && Object.keys(ISSUE_DIMS).every(d => d === skip || !issueDimOn(d) || !ISSUE_SHOW[d].size || ISSUE_DIMS[d][1](i).some(v => ISSUE_SHOW[d].has(v)));
}

/* The issues the list shows, in its order, group by group. A folded group's are left out
   with `unfolded`, as the keyboard cannot reach them. */
function issueGroups(unfolded) {
  const list = issueRows().filter(i => issuePasses(i)).sort(ISSUE_SORTS[ISSUE_SHOW.sort] ? ISSUE_SORTS[ISSUE_SHOW.sort][1] : undefined);
  const groupOf = (ISSUE_GROUPS[issueGroup()] || [])[1];
  if (!groupOf) return [["", list]];
  const groups = new Map();
  for (const i of list) {
    const name = groupOf(i);
    if (!groups.has(name)) groups.set(name, []);
    groups.get(name).push(i);
  }
  // The largest first, and what has none last.
  return [...groups].filter(([name]) => !unfolded || !ISSUE_FOLDED.has(name))
    .sort((a, b) => /^No /.test(a[0]) - /^No /.test(b[0]) || b[1].length - a[1].length);
}
const issuesShown = () => issueGroups(true).flatMap(([, rows]) => rows);

/* Every value of `dim` with how many issues picking it would show. The order holds still while
   other filters change: the most frequent first, or priorities by rank, and "none" last. */
function issueCounts(dim) {
  const all = new Map([...ISSUE_SHOW[dim]].map(v => [v, 0])), counts = new Map();
  for (const i of issueRows()) {
    const passes = issuePasses(i, dim);
    for (const v of ISSUE_DIMS[dim][1](i)) {
      all.set(v, (all.get(v) || 0) + 1);
      if (passes) counts.set(v, (counts.get(v) || 0) + 1);
    }
  }
  const rank = v => (dim === "prio" ? priorityRank(v) : 0);
  return [...all].sort((a, b) => !a[0] - !b[0] || rank(a[0]) - rank(b[0]) || b[1] - a[1])
    .map(([v]) => [v, counts.get(v) || 0]);
}

/* The icon of one value in the sidebar. Where an issue stands is told by its icon's colour,
   in the rows too. */
function issueValueIcon(dim, value, colors, bots) {
  if (dim === "stand") return `<span class="fstand ${value}">${refIcon("issue_open")}</span>`;
  if (!value) return filterIcon("none", "faint");
  if (dim === "label") return labelDot(colors.get(value));
  if (dim === "author") return pvAvatar(value, bots.has(value), "xs");
  if (dim === "prio") {
    const rank = priorityRank(value);
    return rank < 2 ? filterIcon("push", rank ? "warn" : "bad") : filterIcon(rank > 3 ? "low" : "medium", "faint");
  }
  return filterIcon({ type: "tag", area: "folder", milestone: "flag" }[dim], "faint");
}

function issueSideHTML() {
  const open = ISSUES.complete ? ISSUES.rows.length : ISSUES.total || null;
  const colors = new Map(issueRows().flatMap(i => i.labels.map(l => [l.name, l.color])));
  const bots = new Set(issueRows().filter(i => i.bot).map(i => i.author));
  const states = [["open", "Open", "issue_open", open], ["closed", "Closed", "issue_completed", ISSUES.closed || null]];
  // A filter nothing in the repo uses, such as milestones, is left out.
  const dims = Object.keys(ISSUE_DIMS).filter(d => (d === "stand" ? issueDimOn(d)
    : ISSUE_SHOW[d].size || issueRows().some(i => ISSUE_DIMS[d][1](i).some(Boolean))));
  return filterGroup("issue-state", "", states.map(([state, name, icon, count]) =>
    ({ attrs: `data-issue-state="${state}"`, name, count, icon: refIcon(icon), on: ISSUE_SHOW.state === state })))
    + dims.map(d => filterGroup(`issue-${d}`, ISSUE_DIMS[d][0], issueCounts(d).map(([v, count]) =>
      ({ attrs: `data-issue-filter="${d}" data-value="${esc(v)}"`, name: issueValue(d, v), count,
        icon: issueValueIcon(d, v, colors, bots), on: ISSUE_SHOW[d].has(v) })))).join("")
    + filterGroup("issue-age", "Activity", Object.entries(ISSUE_AGES).map(([v, [name, test]]) =>
      ({ attrs: `data-issue-filter="age" data-value="${v}"`, name, icon: filterIcon("clock", "faint"),
        count: issueRows().filter(i => issuePasses(i, "age") && test(i)).length, on: ISSUE_SHOW.age === v })));
}

/* --- drawing the list --------------------------------------------------- */

const issueLabel = l => `<span class="ilab" data-tone="${labelTone(l.name)}"><i${/^[0-9a-f]{6}$/i.test(l.color) ? ` style="background:#${l.color}"` : ""}></i>${esc(l.name)}</span>`;
const issueAge = at => fmtShort(Math.max(0, now() - at));
const issueParts = i => (i.parts ? `<span class="iparts" title="${i.parts[0]} of ${i.parts[1]} parts done"><i style="width:${Math.round(100 * i.parts[0] / i.parts[1])}%"></i></span>`
  + `<span class="mono t-faint">${i.parts[0]}/${i.parts[1]}</span>` : "");
// The pull request that closes an issue. `openMention` opens one the board holds.
const issuePull = (p, cls, inner) => extLink(p.url, `class="${cls}" data-mention="${esc(p.number)}" title="${esc(p.title)}"`, inner);

// The task card an issue is in, which opens its session once it has one.
function issueWorkChip(number) {
  const card = issueWork(number);
  if (!card) return "";
  return card.session
    ? `<button class="chip iwork accent" data-issue-session="${esc(card.id)}" title="Open its session: ${esc(cardName(card))}">Has a task</button>`
    : `<span class="chip accent" title="${esc(cardName(card))}">Has a task</span>`;
}

const issueRowHTML = i => listRow({ attrs: `data-issue="${i.number}"`,
  cls: ` ${issueStand(i)}${String(i.number) === String(ISSUE_AT) ? " at" : ""}${ISSUE_PICKED.has(i.number) ? " on" : ""}`,
  lead: issueBox(`data-issue-box="${i.number}"`, ISSUE_PICKED.has(i.number), `Select #${i.number}`) + refIcon(i.state),
  title: `<span class="ipre">${esc(i.prefix)}</span>${esc(i.text)}`, full: i.title, number: i.number, labels: i.labels,
  author: i.author, bot: i.bot,
  facts: [`<span>${i.closed ? "closed" : "updated"} ${issueAge(i.closed || i.updated)} ago</span>`,
    i.milestone && `<span class="lmile" title="Milestone">${pvIcon(PV_GLYPH.flag)}${esc(i.milestone)}</span>`,
    i.parent && `<span title="${esc(i.parent.title)}">part of #${esc(i.parent.number)}</span>`],
  side: `<div class="lstate">${i.pull ? issuePull(i.pull, "chip ipull", `${refIcon(i.pull.state)}#${esc(i.pull.number)}`) : issueWorkChip(i.number)}${
    i.parts ? `<span class="lst">${issueParts(i)}</span>` : ""}</div><div class="lsize">${rowComments(i.comments)}</div>` });

function issueListHTML() {
  const closed = ISSUE_SHOW.state === "closed";
  const read = closed ? ISSUES_CLOSED : ISSUES;
  const error = read.error ? `<div class="note"><b>The issues could not be read.</b> ${esc(read.error)}
    <button class="rbtn tiny" data-issues="${closed ? "more" : "refresh"}">Try again</button></div>` : "";
  const reading = closed ? read.state === "loading" : !read.complete && !read.error;
  const rows = issueGroups().map(([name, list]) => {
    if (!name) return list.map(issueRowHTML).join("");
    const shut = ISSUE_FOLDED.has(name);
    return `<div class="igrp">${issueBox(`data-issue-boxes="${esc(name)}"`, allPicked(list), `Select every issue under ${name}`)}`
      + `<button data-issue-fold="${esc(name)}" aria-expanded="${!shut}"><span class="icar">${shut ? "▸" : "▾"}</span>${esc(name)}<span class="mono">${list.length}</span></button></div>`
      + (shut ? "" : list.map(issueRowHTML).join(""));
  }).join("");
  const none = reading ? waitBlock("Reading the issues from GitHub")
    : read.error ? ""
    : read.rows.length ? `<div class="empty">No issue matches. <button class="pvlink" data-issues="clear">Clear the search and filters</button></div>`
    : `<div class="empty">This repo has no ${closed ? "closed" : "open"} issues.</div>`;
  const more = closed && read.next && read.state !== "loading"
    ? `<button class="rbtn closedmore" data-issues="more">Load more</button><div class="empty">The search and filters look at the ${read.rows.length} read so far.</div>`
    : closed && reading && rows ? `<div class="empty">${waitLine("Reading more from GitHub")}</div>` : "";
  return error + (rows || none) + more;
}

const issueMenuButton = (menu, text) =>
  `<button class="rbtn tiny" data-issue-menu="${menu}" aria-haspopup="true">${esc(text)} <span class="icar">▾</span></button>`;

const issuesFiltered = () => !!(el("iq").value || "").trim() || !!ISSUE_SHOW.age
  || Object.keys(ISSUE_DIMS).some(d => issueDimOn(d) && ISSUE_SHOW[d].size);

function issueSummary() {
  const read = issueRows().length;
  if (ISSUE_SHOW.state === "closed") {
    if (!issuesFiltered()) return manyIssues(ISSUES.closed || read);
    return `${issueRows().filter(i => issuePasses(i)).length} of ${read} read so far`;
  }
  if (!ISSUES.complete) return ISSUES.error ? "" : `reading ${ISSUES.rows.length} of ${ISSUES.total || "…"}`;
  if (issuesFiltered()) return `${issueRows().filter(i => issuePasses(i)).length} of ${manyIssues(read)}`;
  const free = ISSUES.rows.filter(i => issueStand(i) === "free").length;
  const fresh = ISSUES.rows.filter(ISSUE_AGES.today[1]).length;
  return `${ISSUES.rows.length} open, ${free} not started${fresh ? `, ${fresh} new today` : ""}`;
}

/* Writes `html` into `host` unless it is there already, so a read that changed nothing keeps
   the reader's selection and hover. */
function issueWrite(host, html, write = (node, text) => { node.innerHTML = text; }) {
  // `tickAges` keeps a drawn age current, so one that only grew older is no change.
  const drawn = html.replace(/(<span class="age-live [^>]*>)[^<]*/g, "$1");
  if (host.dataset.html === drawn) return;
  host.dataset.html = drawn;
  write(host, html);
}

function renderIssues() {
  const open = ISSUES.complete ? String(ISSUES.rows.length) : ISSUES.total ? String(ISSUES.total) : "";
  document.querySelectorAll("[data-issue-count]").forEach(n => { n.textContent = open; });
  if (!ISSUES_ON) return;
  const repo = refBoardRepo();
  el("issue-new").href = `https://github.com/${repo}/issues/new`;
  el("issue-sum").textContent = issueSummary();
  el("issue-clear").hidden = !issuesFiltered();
  const group = issueGroup();
  issueWrite(el("issue-order"), barButton(`data-issue-menu="group" aria-haspopup="true" title="Split the list into groups"`, "group",
    group ? `By ${ISSUE_GROUPS[group][0].toLowerCase()}` : "Group", !!group)
    + barButton(`data-issue-menu="sort" aria-haspopup="true" title="Sort the list"`, "sort", (ISSUE_SORTS[ISSUE_SHOW.sort] || ISSUE_SORTS.updated)[0]));
  // One closed or moved meanwhile is in no list to act on.
  const held = new Set(issueRows().map(i => i.number));
  for (const n of ISSUE_PICKED) if (!held.has(n)) ISSUE_PICKED.delete(n);
  el("issue-bar").hidden = ISSUE_PICKED.size > 0;
  el("issue-bulk").hidden = !ISSUE_PICKED.size;
  issueWrite(el("issue-bulk"), issueBulkHTML());
  writeFilters(el("issue-side"), issueSideHTML());
  issueWrite(el("issue-list"), issueListHTML());
}

/* --- reading the list --------------------------------------------------- */

async function loadIssues(fresh = false) {
  // The answer under way may be from before a change, or not a fresh one, so another read follows it.
  if (ISSUES.busy) {
    ISSUES.again = fresh || ISSUES.again === "fresh" ? "fresh" : "read";
    return;
  }
  Object.assign(ISSUES, { busy: true, again: "" });
  try {
    let body;
    if (FIXTURE) body = { ...FIXTURE_STATE.issues, version: "1", reading: false, complete: true, error: null };
    else {
      const res = await fetchWithin(`${API}issues?have=${ISSUES.version}${fresh ? "&fresh=1" : ""}`, { cache: "no-store" }, ISSUES_TIMEOUT_MS);
      body = await res.json().catch(() => ({}));
      // The page is read from disk, so it can be newer than the board process behind it.
      if (res.status === 404) throw new Error("The running board is older than this page. Restart the board to read issues.");
      if (!res.ok) throw new Error(body.error || `The board answered ${res.status}.`);
    }
    const { issues, version, total, closed, reading, complete, error } = body;
    Object.assign(ISSUES, { version, total, closed, reading, complete, error });
    keepAvatars(body);
    if (issues) ISSUES.rows = issues.map(issueRow);
  } catch (err) {
    Object.assign(ISSUES, { reading: false, error: String(err.message || err) });
  }
  ISSUES.busy = false;
  ISSUES.at = Date.now();
  renderIssues();
  if (ISSUE_OPEN) renderIssueBar();
  if (ISSUES.again) loadIssues(ISSUES.again === "fresh");
}

async function loadClosedIssues(fresh) {
  if (fresh) ISSUES_CLOSED = { rows: [], next: null, state: "idle", error: null, seq: ISSUES_CLOSED.seq + 1 };
  if (ISSUES_CLOSED.state === "loading") return;
  const read = ISSUES_CLOSED;
  Object.assign(read, { state: "loading", error: null });
  renderIssues();
  try {
    let body;
    if (FIXTURE) body = { issues: FIXTURE_STATE.issues.closed_issues, next: null };
    else {
      const after = read.next ? `&after=${encodeURIComponent(read.next)}` : "";
      const res = await fetchWithin(`${API}issues?state=closed${after}`, { cache: "no-store" }, ISSUES_TIMEOUT_MS);
      body = await res.json().catch(() => ({}));
      if (!res.ok) throw new Error(body.error || `The board answered ${res.status}.`);
    }
    keepAvatars(body);
    // One touched between two pages moves up the order and would come twice.
    const seen = new Set(read.rows.map(i => i.number));
    read.rows = read.rows.concat(body.issues.filter(i => !seen.has(i.number)).map(issueRow));
    read.next = body.next;
  } catch (err) {
    read.error = String(err.message || err);
  }
  read.state = "done";
  if (read === ISSUES_CLOSED) renderIssues();
}

/* Reads what is on screen again once it is old. Called every second. */
function refreshIssues() {
  if (document.hidden) return;
  issueWorkChanged();
  if (FIXTURE && ISSUES.at) return;
  if (ISSUE_OPEN) readIssue(ISSUE_OPEN);
  if (!feature("github")) return;
  const every = ISSUES.reading ? ISSUES_READING_MS : ISSUES_ON ? ISSUES_EVERY_MS : ISSUES_HIDDEN_MS;
  if (!ISSUES.busy && Date.now() - ISSUES.at >= every) loadIssues();
}

// The main panel's tab, kept for a reload of this browser tab. The hash cannot hold it
// while a view such as a pull request is open over the panel.
const DECK_KEY = "board.deck";
const deckKept = () => {
  try { return sessionStorage.getItem(DECK_KEY); } catch { return null; } // storage may be blocked
};

// The main panel's tab, also while a view lies over it.
const deckShown = () => workShown() ? "work"
  : REVIEW_ON ? "review" : PULLS_ON ? "pulls" : ISSUES_ON ? "issues" : "queue";

// Tool views keep the panel underneath, including its filters and scroll position.
function selectBoardTab(hash = "") {
  const tab = boardTool(hash) || deckShown();
  document.querySelectorAll("[data-board-tab]").forEach(b => {
    b.setAttribute("aria-selected", String(b.dataset.boardTab === tab));
  });
}

/* Shows one of the main panel's tabs: "queue", "review", "pulls", "issues" or "work". */
function showDeck(tab) {
  REVIEW_ON = tab === "review" && feature("to_review");
  PULLS_ON = tab === "pulls" && feature("github");
  ISSUES_ON = tab === "issues";
  WORK_ON = tab === "work";
  try { sessionStorage.setItem(DECK_KEY, tab); } catch { /* storage may be blocked */ }
  closeIssueMenu();
  closePullMenu();
  closeWorkMenu();
  navigate("");
  layoutDeck();
  renderIssues();
  renderReviewTab();
  if (PULLS_ON) showPulls();
  renderWork();
  if (ISSUES_ON && (!ISSUES.at || Date.now() - ISSUES.at >= ISSUES_EVERY_MS)) loadIssues();
}

/* --- menus -------------------------------------------------------------- */

// The open menu's name, or null, and the issues a menu that changes them is for.
let ISSUE_MENU = null;
let ISSUE_MENU_FOR = [];

function closeIssueMenu() {
  if (!ISSUE_MENU) return false;
  ISSUE_MENU = null;
  el("issue-menu").hidden = true;
  return true;
}

function issueMenuHTML(menu) {
  const item = (value, html, count, on) => `<button role="menuitemcheckbox" aria-checked="${!!on}" data-issue-pick="${esc(value)}">`
    + `<span class="tick">${on ? "✓" : ""}</span><span>${html}</span>${count == null ? "" : `<span class="mono">${count}</span>`}</button>`;
  if (menu === "setlabel" || menu === "setmilestone") return issueSetMenuHTML(menu, item);
  if (menu === "sort") return Object.entries(ISSUE_SORTS).map(([v, [name]]) => item(v, name, null, ISSUE_SHOW.sort === v)).join("");
  return Object.entries(ISSUE_GROUPS).filter(([v]) => issueDimOn(v)).map(([v, [name]]) => item(v, name, null, issueGroup() === v)).join("");
}

function openIssueMenu(button) {
  const menu = button.dataset.issueMenu;
  if (ISSUE_MENU === menu) { closeIssueMenu(); return; }
  ISSUE_MENU = menu;
  ISSUE_MENU_FOR = button.dataset.issueOne ? [Number(button.dataset.issueOne)] : [...ISSUE_PICKED];
  if (/^set/.test(menu)) readIssueOptions(button);
  showIssueMenu(button);
}

/* Draws the open menu under its button, or above it when there is no room. */
function showIssueMenu(button) {
  const pop = el("issue-menu");
  pop.innerHTML = issueMenuHTML(ISSUE_MENU);
  pop.hidden = false;
  placeMenu(pop, button);
}

// Puts a shown menu under its button, inside the window. `right` lines up their right edges.
function placeMenu(pop, button, right = false) {
  const at = button.getBoundingClientRect(), size = pop.getBoundingClientRect();
  pop.style.top = `${Math.max(8, Math.min(at.bottom + 5, innerHeight - size.height - 8))}px`;
  pop.style.left = `${Math.max(8, Math.min(right ? at.right - size.width : at.left, innerWidth - size.width - 8))}px`;
}

/* Applies a menu's pick. */
function pickIssueMenu(value) {
  const menu = ISSUE_MENU;
  closeIssueMenu();
  if (/^set/.test(menu)) { pickIssueSet(menu, value, ISSUE_MENU_FOR); return; }
  ISSUE_SHOW[menu] = value;
  try { localStorage.setItem(ISSUE_VIEW_KEY, JSON.stringify({ sort: ISSUE_SHOW.sort, group: ISSUE_SHOW.group })); } catch { /* storage may be blocked */ }
  renderIssues();
}

/* Puts one filter on, or takes it off when it is on already. Several values of a filter show
   the issues with any of them. */
function pickIssueFilter(dim, value) {
  if (dim === "age") ISSUE_SHOW.age = ISSUE_SHOW.age === value ? "" : value;
  else if (!ISSUE_SHOW[dim].delete(value)) ISSUE_SHOW[dim].add(value);
  el("issue-list").scrollTop = 0;
  renderIssues();
}

function clearIssueFilters() {
  for (const dim of Object.keys(ISSUE_DIMS)) ISSUE_SHOW[dim].clear();
  ISSUE_SHOW.age = "";
  el("iq").value = "";
}

/* --- one issue ---------------------------------------------------------- */

/* `step` shows it in place of the open issue, so closing it does not go back to that one. */
function openIssue(number, step = false) {
  if (step) setViewHash(`issue=${number}`);
  else enterView(`issue=${number}`);
  ISSUE_OPEN = String(number);
  ISSUE_AT = ISSUE_OPEN;
  closeIssueMenu();
  closeViewMenu();
  el("issueview").hidden = false;
  el("iv-body").scrollTop = 0;
  drawIssue();
  renderIssues();
  readIssue(ISSUE_OPEN);
}

function closeIssue() {
  const open = ISSUE_OPEN;
  hideIssue();
  if (open) leaveView(`issue=${open}`);
}

function hideIssue() {
  closeIssueMenu();
  closeViewMenu();
  if (!ISSUE_OPEN) return;
  ISSUE_OPEN = null;
  // The draft can change while the view is closed, so the next open draws the box from it again.
  delete el("iv-say").dataset.drawn;
  el("issueview").hidden = true;
}

/* Reads one issue when it was never read or the last read is a few seconds old. */
async function readIssue(number) {
  const held = ISSUE_READS.get(number);
  if (held && (held.busy || !convOld(held))) return;
  const entry = { at: Date.now(), busy: true, data: held ? held.data : null, error: null };
  ISSUE_READS.set(number, entry);
  try {
    if (FIXTURE) {
      const { issues, closed_issues } = FIXTURE_STATE.issues;
      const row = issues.concat(closed_issues).find(i => String(i.number) === number);
      entry.data = { ...row, description: { body: "" }, timeline: [], children: [], pulls: [], ...FIXTURE_STATE.issue_details[number] };
    } else {
      const res = await fetchWithin(`${API}issue?number=${number}`, { cache: "no-store" }, ISSUES_TIMEOUT_MS);
      const body = await res.json().catch(() => ({}));
      if (!res.ok) throw new Error(body.error || `status ${res.status}`);
      if (body.is_pull) {
        ISSUE_READS.delete(number);
        if (ISSUE_OPEN === number) showIssueAsPull(number);
        return;
      }
      // With `again`, this answer may be older than a write made meanwhile. The next read replaces it.
      if (!entry.again || !entry.data) entry.data = body;
    }
  } catch (err) {
    entry.error = `The issue could not be read: ${String(err.message || err)}.`;
  }
  entry.busy = false;
  entry.at = entry.again ? 0 : Date.now();
  const data = entry.data || {};
  for (const [who, url] of Object.entries(data.avatars || {})) PR_AVATARS.set(who, url);
  // Known here already, so each link has its icon and opens in the board at once.
  for (const ref of [data.parent, ...(data.children || []), ...(data.pulls || []), ...(data.timeline || []).map(e => e.ref)]) {
    const at = ref && REF_HREF.exec(ref.url);
    if (at) REFS.set(refKey({ owner: at[1], repo: at[2], number: at[3] }), { state: ref.state, at: Date.now() });
  }
  if (ISSUE_OPEN !== number) return;
  // A redraw drops any selected text, so one that changes nothing is skipped.
  if (held && held.data && !held.error && !entry.error && convKey(held.data) === convKey(entry.data)) renewSignatures(entry.data);
  else drawIssue();
}

/* Opens the pull request that has the open issue view's number. It takes the view's place, so
   closing it goes back to where the issue was opened from. */
function showIssueAsPull(number) {
  hideIssue();
  setViewHash(`pr=${number}`, viewsUnder().filter(h => h !== `issue=${number}`));
  openPRView(number);
}

/* Reads an issue again after a write. A read under way may predate it, so another follows. */
function rereadIssue(number) {
  const read = ISSUE_READS.get(number);
  if (read && read.busy) { read.again = true; return; }
  if (read) read.at = 0;
  readIssue(number);
}

/* Has issues changed on GitHub read again when next opened, and the open one now. */
function issuesWritten(numbers) {
  for (const number of numbers) {
    const read = ISSUE_READS.get(String(number));
    // A read under way may predate the change, so it reads again after.
    if (read) Object.assign(read, { at: 0, again: read.busy });
  }
  if (ISSUE_OPEN && numbers.includes(Number(ISSUE_OPEN))) readIssue(ISSUE_OPEN);
}

const issueLink = ref => markRefs(extLink(ref.url, `class="pvlink"`, `<span class="mono">#${esc(ref.number)}</span> ${esc(ref.title)}`));

function issueTimelineItem(e) {
  const line = (glyph, html, tone) => pvEvent(glyph, e, html, { tone });
  if (e.kind === "labels") {
    const words = [["added", e.added], ["removed", e.removed]].filter(([, l]) => l.length)
      .map(([word, l]) => `${word} ${l.map(issueLabel).join(" ")}`).join(" and ");
    return line("tag", words);
  }
  if (e.kind === "milestone") return line("flag", `${e.on ? "added this to" : "took this off"} the <b>${esc(e.title)}</b> milestone`);
  if (e.kind === "renamed") return line("draft", `changed the title from <s>${esc(e.before)}</s> to <b>${esc(e.after)}</b>`);
  if (e.kind === "mentioned") return line("comment", `${e.closes ? "linked a pull request that closes this," : "mentioned this in"} ${issueLink(e.ref)}`);
  if (e.kind === "closed") {
    const skipped = e.reason === "not_planned" || e.reason === "duplicate";
    const how = e.reason ? ` as ${e.reason.replace("_", " ")}` : "";
    return line(skipped ? "closed" : "check", `closed this${how}${e.ref ? ` in ${issueLink(e.ref)}` : ""}`, skipped ? "" : "merged");
  }
  return pvTimelineItem(e, null);
}

/* Open issues with the same type and first area as `i`, which often belong in one change. */
function relatedIssues(i) {
  if (!i.type || !i.areas.length) return [];
  return ISSUES.rows.filter(o => o.number !== i.number && o.type === i.type && o.areas[0] === i.areas[0])
    .sort(ISSUE_SORTS.updated[1]).slice(0, 5);
}

/* The open issue from its last read, else from its row, else only its number. */
function issueData() {
  const held = (ISSUE_READS.get(ISSUE_OPEN) || {}).data;
  const row = issueByNumber(ISSUE_OPEN);
  return held ? { ...issueRow(held), pull: row ? row.pull : held.pull } : row;
}

/* The view's top bar and the card on who works on the issue. Both follow the list as well as the
   issue's own reads. */
function renderIssueBar() {
  const i = issueData();
  el("iv-num").textContent = `#${ISSUE_OPEN}`;
  el("iv-title").textContent = i ? i.title : "";
  el("iv-title").title = i ? i.title : "";
  el("iv-gh").href = `https://github.com/${refBoardRepo()}/issues/${ISSUE_OPEN}`;
  issueWrite(el("iv-pill"), i ? refChip(i.state) : (ISSUE_READS.get(ISSUE_OPEN) || {}).error ? "" : waitLine("Reading the issue"));
  issueWrite(el("iv-acts"), i ? issueActsHTML(i) : "");
  issueWrite(el("iv-stand"), issueStandHTML(i));
  // An issue opened from a mention may not be in the list.
  el("iv-step").hidden = !ISSUES_ON || !issuesShown().some(o => String(o.number) === ISSUE_OPEN);
}

function drawIssue() {
  const caret = heldCaret();
  renderIssueBar();
  const i = issueData();
  const { data, error } = ISSUE_READS.get(ISSUE_OPEN) || {};
  const text = data && data.description;
  const head = i ? `${pvWho(i)} opened this issue ${pvAgo(i.created)}` : "<b>Description</b>";
  const body = text && (pvSaid(text) || TEXT_EDITING.has(text.id)) ? pvText(text)
    : !text && !error ? waitBlock("Reading the description")
    : `<div class="empty">${text ? "This issue has no description." : "The description could not be read."}</div>${pvReactions(text)}`;
  const section = (name, html) => (html ? `<section><h4>${name}</h4>${html}</section>` : "");
  const links = refs => refs.map(ref => `<div class="pvsr">${issueLink(ref)}</div>`).join("");
  const pulls = data ? data.pulls : i && i.pull ? [i.pull] : [];
  const near = i ? relatedIssues(i) : [];
  const children = (data && data.children) || [];
  const done = children.filter(c => c.state !== "issue_open").length;
  writeTexts(el("iv-tl"), `<div class="pvit">${pvAvatar((i && i.author) || "?", i && i.bot)}<div class="pvcard desc"><div class="pvcard-h">${head}${pvMore(text)}</div><div class="pvcard-b">${body}</div></div></div>
      ${error ? `<div class="pvtlnote">${esc(error)}</div>` : data ? "" : `<div class="pvtlnote">${waitLine("Reading the timeline")}</div>`}
      ${((data && data.timeline) || []).map(issueTimelineItem).join("")}`);
  drawIssueSay(i);
  focusDraft(caret);
  const none = (read, words) => (read || error ? `<span class="t-mut">${words}</span>` : waitLine("Reading"));
  const edit = menu => ` <button class="pvlink" data-issue-menu="${menu}" data-issue-one="${ISSUE_OPEN}" aria-haspopup="true">Edit</button>`;
  issueWrite(el("iv-side"), `${section("Pull requests", links(pulls) || none(data, "None yet."))}
      ${section("Task", i && issueWork(i.number) && `<div class="pvsr">${issueWorkChip(i.number)} ${esc(cardName(issueWork(i.number)))}</div>`)}
      ${section(`Labels${edit("setlabel")}`, `<div class="pvchips">${((i && i.labels) || []).map(issueLabel).join("") || none(i, "None yet.")}</div>`)}
      ${section(`Milestone${edit("setmilestone")}`, (i && i.milestone && esc(i.milestone)) || none(i, "None."))}
      ${section("Part of", data && data.parent && links([data.parent]))}
      ${section(`Parts, ${done} of ${children.length} done`, links(children))}
      ${section("Looks related", near.length && links(near) + `<div class="t-faint">Same type and area.</div>`)}`);
}

/* --- clicks and keys ---------------------------------------------------- */

/* Moves the row the keyboard is on, or the open issue, by `by`. */
function stepIssue(by) {
  const list = issuesShown();
  if (!list.length) return;
  const at = list.findIndex(i => String(i.number) === String(ISSUE_AT));
  const to = list[Math.max(0, Math.min(list.length - 1, at < 0 ? 0 : at + by))].number;
  if (ISSUE_OPEN) { if (String(to) !== ISSUE_OPEN) openIssue(to, true); }
  else { ISSUE_AT = to; renderIssues(); }
  const row = document.querySelector("#issue-list .irow.at");
  if (row) row.scrollIntoView({ block: "nearest" });
}

const ISSUE_ACTS = {
  close: closeIssue,
  refresh: () => { loadIssues(true); if (ISSUE_SHOW.state === "closed") loadClosedIssues(true); },
  more: () => loadClosedIssues(false),
  clear: () => { clearIssueFilters(); renderIssues(); },
};

/* Handles a click in the issue list, its menus or the issue view. Whether it was one. */
function issueClick(ev) {
  const hit = name => ev.target.closest(`[data-${name}]`);
  const menu = hit("issue-menu"), pick = hit("issue-pick");
  if (menu) { openIssueMenu(menu); return true; }
  if (pick) { pickIssueMenu(pick.dataset.issuePick); return true; }
  closeIssueMenu();
  if (issueActClick(ev)) return true;
  const act = hit("issues"), step = hit("issue-step"), state = hit("issue-state"), filter = hit("issue-filter"), fold = hit("issue-fold");
  if (act) ISSUE_ACTS[act.dataset.issues]();
  else if (step) stepIssue(Number(step.dataset.issueStep));
  else if (state) {
    ISSUE_SHOW.state = state.dataset.issueState;
    ISSUE_PICKED.clear();
    if (ISSUE_SHOW.state === "closed") loadClosedIssues(true);
    else renderIssues();
  } else if (filter) pickIssueFilter(filter.dataset.issueFilter, filter.dataset.value);
  else if (fold) {
    if (!ISSUE_FOLDED.delete(fold.dataset.issueFold)) ISSUE_FOLDED.add(fold.dataset.issueFold);
    renderIssues();
  } else {
    const row = hit("issue");
    if (!row || ev.target.closest("a, button, label")) return false;
    openIssue(row.dataset.issue);
  }
  return true;
}

/* Handles a key pressed in the issue list or the issue view. Whether it was one. */
function issueKey(ev) {
  const search = ev.target && ev.target.id === "iq";
  if (ev.key === "Escape" && closeIssueMenu()) return true;
  if (ev.key === "Escape" && search) {
    if (ev.target.value) { ev.target.value = ""; renderIssues(); }
    else ev.target.blur();
    return true;
  }
  const front = frontView();
  if (ev.metaKey || ev.ctrlKey || ev.altKey || isTyping(ev.target) || !(front === "issue" || (ISSUES_ON && !front))) return false;
  if (ev.key === "j" || ev.key === "k") { if (ISSUES_ON) stepIssue(ev.key === "j" ? 1 : -1); return ISSUES_ON; }
  if (front) return false;
  if (ev.key === "/") { if (!ISSUE_PICKED.size) el("iq").focus(); return true; }
  // A filter or a fold may have hidden the row.
  const atShown = issuesShown().some(i => String(i.number) === String(ISSUE_AT));
  if (ev.key === "x" && atShown) { pickIssue(Number(ISSUE_AT), false); return true; }
  if (ev.key === "Escape" && ISSUE_PICKED.size) { ISSUE_PICKED.clear(); renderIssues(); return true; }
  // A focused control answers Enter itself.
  if (ev.key === "Enter" && atShown && !(ev.target.closest && ev.target.closest("a, button, [tabindex]"))) { openIssue(ISSUE_AT); return true; }
  return false;
}
