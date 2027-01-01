"use strict";

/* --- the PR view's Commits tab ----------------------------------------------
   The branch's own commits from local git: a list to step through, and beside it the
   picked commit's message, its files and their diffs. */

// The open pull request's commits as `/api/pr-commits` answered. `key` names the heads and
// the base they were read at. `commits` is null when this repository lacks the head.
let PR_COMMITS = null;
// Each commit's files as `/api/pr-commit` answered, by hash. A commit never changes, so
// none is read twice.
const COMMIT_FILES = new Map();
// What the reader chose in the tab: the picked commit's hash, the filter, the commits already
// read, and the folded files, shown large diffs and whole indexes by commit. `drawn` names
// the diffs last drawn. Reset when another pull request opens.
const COMMITS_UI = { sel: null, q: "", seen: new Set(), fold: new Set(), shown: new Set(), all: new Set(), built: false, drawn: "" };
// How many files a commit's index lists before it offers the rest.
const COMMIT_INDEX = 8;
const COMMIT_ICONS = {
  copy: '<rect x="5.5" y="5.5" width="8" height="8" rx="1.5"/><path d="M10.5 5.5v-2c0-.55-.45-1-1-1h-6c-.55 0-1 .45-1 1v6c0 .55.45 1 1 1h2"/>',
  merge: '<circle cx="4.5" cy="3.75" r="1.75"/><circle cx="4.5" cy="12.25" r="1.75"/><circle cx="11.5" cy="8" r="1.75"/><path d="M4.5 5.5v5M4.75 5.5c.5 1.7 2.3 2.5 5 2.5"/>',
  up: '<path d="M4 10l4-4 4 4"/>',
  down: '<path d="M4 6l4 4 4-4"/>',
};

const countWord = (n, word) => `${n} ${word}${n === 1 ? "" : "s"}`;
const commitInline = text => esc(text).replace(/`([^`]+)`/g, "<code>$1</code>");
const commitDay = ts => (ts == null ? "" : recentDay(ts) || fmtDay(ts));
const commitKey = (sha, path) => `${sha} ${path}`;

function resetCommits() {
  PR_COMMITS = null;
  COMMIT_FILES.clear();
  Object.assign(COMMITS_UI, { sel: null, q: "", seen: new Set(), fold: new Set(), shown: new Set(), all: new Set(), built: false, drawn: "" });
}

/* Reads the commits of `pr`, again only once a head or the base moves. Read while the tab
   is hidden too, since the tab row shows their count. Retry when a fetch could supply missing objects. */
async function refreshCommits(pr) {
  if (!pr) {
    if (!PR_COMMITS) drawCommits();
    return;
  }
  const number = String(pr.number);
  const key = [number, (pr.local_head || {}).sha || "", (pr.remote_head || {}).sha || pr.head_sha || "", pr.base || "", pr.base_sha || ""].join(":");
  if (PR_COMMITS?.key === key && (PR_COMMITS.retryAt ?? Infinity) > Date.now()) return;
  // What the last read gave stays up while the next one runs.
  const held = PR_COMMITS?.number === number ? PR_COMMITS : { error: null };
  const request = PR_COMMITS = { ...held, key, number, retryAt: Infinity };
  drawCommits();
  let body, tooLarge = false;
  try {
    if (FIXTURE) body = { commits: ((FIXTURE_STATE && FIXTURE_STATE.pr_commits) || {})[number] || null, limit: 100 };
    else {
      const res = await fetchWithin(`${API}pr-commits?number=${encodeURIComponent(number)}`, { cache: "no-store" }, PR_FILES_TIMEOUT_MS);
      body = await res.json().catch(() => ({}));
      tooLarge = res.status === 413;
      if (!res.ok) throw new Error(body.error || `the commits could not be read (${res.status})`);
    }
  } catch (err) {
    if (PR_COMMITS !== request) return;
    // Retry transient failures on the next poll. A 413 needs a different range.
    PR_COMMITS = { key: tooLarge ? key : null, number, error: String(err.message || err) };
    PR_COMMIT_COUNT = null;
    renderPRTabs(viewPull(PRVIEW));
    drawCommits();
    return;
  }
  // The reader may have moved to another pull request, or a head may have moved, meanwhile.
  if (PR_COMMITS !== request) return;
  PR_COMMITS = { key, number, commits: body.commits, limit: body.limit, error: null };
  if (body.commits === null && !FIXTURE) PR_COMMITS.retryAt = Date.now() + 30000;
  if (String(PRVIEW) !== number) return;
  const n = body.commits ? body.commits.length : null;
  PR_COMMIT_COUNT = n == null ? null : n >= body.limit ? `${n}+` : n;
  renderPRTabs(viewPull(number));
  drawCommits();
}

/* Reads the files of commit `c` once, and draws them when `c` is still the picked one. */
async function readCommitFiles(c) {
  if (c.merge || COMMIT_FILES.has(c.sha)) return;
  const number = PR_COMMITS.number;
  const request = { loading: true };
  COMMIT_FILES.set(c.sha, request);
  let entry;
  try {
    let body;
    if (FIXTURE) body = { files: ((FIXTURE_STATE && FIXTURE_STATE.pr_commit) || {})[c.sha] || [] };
    else {
      const res = await fetchWithin(`${API}pr-commit?number=${encodeURIComponent(number)}&sha=${c.sha}`,
        { cache: "no-store" }, PR_FILES_TIMEOUT_MS);
      body = await res.json().catch(() => ({}));
      if (!res.ok) throw new Error(body.error || `the commit could not be read (${res.status})`);
    }
    entry = { files: (body.files || []).map(f => diffFile(f, FIXTURE ? ""
      : `${API}pr-commit-file?${new URLSearchParams({ number, sha: c.sha, path: f.path })}`)) };
  } catch (err) {
    entry = { error: String(err.message || err) };
  }
  // Another pull request may have opened meanwhile, which emptied the map.
  if (COMMIT_FILES.get(c.sha) !== request) return;
  COMMIT_FILES.set(c.sha, entry);
  if (COMMITS_UI.sel === c.sha) drawCommits();
}

/* A subject split at its conventional-commit prefix: `fix(api): cap the page` has the kind
   `fix`, the scope `api` and the title `Cap the page`. */
function commitTitle(subject) {
  const m = /^(\w+)(?:\(([^)]*)\))?!?: (.+)$/.exec(subject);
  const title = m ? m[3] : subject;
  // Only a plain word gets its capital, so `iOS` and an identifier stay as written.
  return { kind: m ? m[1] : "", scope: (m && m[2]) || "", title: /^[a-z]+\b/.test(title) ? title[0].toUpperCase() + title.slice(1) : title };
}

/* A commit message's body as paragraphs. A hard-wrapped paragraph flows again, while a
   list item and a trailer such as `Co-authored-by:` keep their own line. */
function commitProse(body) {
  const own = /^(?:[-*] |\d+[.)] |[\w-]+-by: )/;
  return String(body || "").split(/\n{2,}/).filter(p => p.trim()).map(p => {
    if (p.split("\n").every(line => /^(?: {4}|\t)/.test(line))) return `<pre>${esc(p)}</pre>`;
    const lines = [];
    for (const line of p.split("\n")) {
      if (!lines.length || own.test(line)) lines.push(line.trim());
      else lines[lines.length - 1] += ` ${line.trim()}`;
    }
    return lines.every(line => /^[-*] /.test(line))
      ? `<ul>${lines.map(line => `<li>${commitInline(line.slice(2))}</li>`).join("")}</ul>`
      : `<p>${lines.map(commitInline).join("<br>")}</p>`;
  }).join("");
}

/* What GitHub knows of each pushed commit, by hash: who wrote it and how its checks stand. */
function commitFacts() {
  const conv = (PR_CONV.get(String(PRVIEW)) || {}).data;
  return new Map(((conv && conv.timeline) || []).filter(e => e.kind === "commit" && e.sha).map(e => [e.sha, { ...e, checks: commitChecks(e) }]));
}

/* The commits the filter leaves, newest first. */
function shownCommits() {
  const q = COMMITS_UI.q.trim().toLowerCase();
  const list = (PR_COMMITS && PR_COMMITS.commits) || [];
  if (!q) return list;
  const facts = commitFacts();
  return list.filter(c => [c.subject, c.body, c.author, commitWho(c, facts.get(c.sha)), c.sha, ...c.paths].join("\n").toLowerCase().includes(q));
}

const commitWho = (c, gh) => (gh && gh.author) || c.author || "";
const commitAreas = c => c.areas.filter(Boolean).map(a => `<span class="cmarea">${esc(a)}</span>`);

function mergeSource(c, pr) {
  if (!c.brought) return "a merge";
  return c.from_base && pr && pr.base ? `${countWord(c.brought, "commit")} from ${pr.base}` : `${countWord(c.brought, "commit")} merged in`;
}

function commitRow(c, gh, pr) {
  const on = c.sha === COMMITS_UI.sel;
  const who = commitWho(c, gh);
  const areas = commitAreas(c);
  const state = c.unpushed ? `<span class="t-warn">not pushed</span>`
    : gh && gh.checks ? `<span class="cmck" title="Checks ${esc(CHECK_WORD[gh.checks] || gh.checks)}">${checkGlyph(gh.checks)}</span>` : "";
  const foot = c.merge
    ? `<span class="cmmerge">${pvIcon(COMMIT_ICONS.merge)}${esc(mergeSource(c, pr))}</span>`
    : `${areas.slice(0, 3).join("")}${areas.length > 3 ? `<span class="t-faint">+${areas.length - 3}</span>` : ""}<span class="sp"></span>`
      + `<span class="t-faint">${countWord(c.files, "file")}</span>${diffStat(c)}`;
  return `<button class="cmit${on ? " on" : ""}${COMMITS_UI.seen.has(c.sha) ? " seen" : ""}" data-cm="pick" data-sha="${esc(c.sha)}" aria-current="${on}">`
    + `<b>${commitInline(commitTitle(c.subject).title)}</b>`
    + `<span class="cmby">${pvAvatar(who, false, "xs")}<span class="nm">${esc(who)}</span><i>·</i><span>${c.ts == null ? "" : fmtClock(c.ts)}</span>`
    + `<span class="sp"></span>${state}<span class="mono cmhash">${esc(c.sha.slice(0, 7))}</span></span>`
    + `<span class="cmft">${foot}</span></button>`;
}

/* The list, grouped by day as GitHub groups it. */
function commitRows(shown, facts, pr) {
  if (!shown.length) return `<div class="empty">No commit matches.</div>`;
  const days = [];
  for (const c of shown) {
    const day = commitDay(c.ts);
    if (!days.length || days[days.length - 1].day !== day) days.push({ day, items: [] });
    days[days.length - 1].items.push(c);
  }
  const sum = (items, field) => items.reduce((n, c) => n + (c.merge ? 0 : c[field]), 0);
  const capped = !COMMITS_UI.q.trim() && shown.length >= PR_COMMITS.limit;
  return days.map(d => `<h4 class="cmday"><b>${esc(d.day || "Commits")}</b><span>${countWord(d.items.length, "commit")}</span><span class="sp"></span>`
    + `${diffStat({ additions: sum(d.items, "additions"), deletions: sum(d.items, "deletions") })}</h4>`
    + d.items.map(c => commitRow(c, facts.get(c.sha), pr)).join("")).join("")
    + (capped ? `<div class="cmend">The newest ${PR_COMMITS.limit} commits are listed.</div>` : "");
}

const commitPage = (c, pr) => (!c.unpushed && pr && safeHref(pr.url) ? `${pr.url.replace(/\/pull\/\d+$/, "")}/commit/${c.sha}` : "");

/* The index under a commit's message: how much it changed, where, and each file as a jump
   to its diff. A merge lists the files settled by hand in it. */
function commitIndex(c) {
  if (c.merge) {
    return c.paths.length ? `<div class="cmidx"><div class="t-mut">Settled by hand</div><div class="cmfs">${c.paths.map(path =>
      `<div class="cmfile" title="${esc(path)}">${pvIcon(FILE_ICONS.file)}${filePath({ path })}</div>`).join("")}</div></div>` : "";
  }
  const split = FILES_UI.mode === "split";
  const files = (COMMIT_FILES.get(c.sha) || {}).files || [];
  const all = COMMITS_UI.all.has(c.sha);
  const most = Math.max(1, ...files.map(f => f.additions + f.deletions));
  const jump = (f, i) => `<button class="cmfile" data-cm="jump" data-i="${i}" title="${esc(f.path)}">${pvIcon(FILE_ICONS.file)}${filePath({ path: f.path })}`
    + `${f.additions || f.deletions ? diffStat(f) : ""}<i class="cmsize"><i class="a" style="width:${46 * f.additions / most}px"></i><i class="d" style="width:${46 * f.deletions / most}px"></i></i></button>`;
  return `<div class="cmidx"><div class="cmsum"><b>${countWord(c.files, "file")}</b>${diffStat(c)}${diffBlocks(c)}<span class="cmareas">${commitAreas(c).join("")}</span><span class="sp"></span>
      <span class="pvseg"><button class="rbtn tiny" data-cm="mode" data-mode="unified" aria-pressed="${!split}">Unified</button>
        <button class="rbtn tiny" data-cm="mode" data-mode="split" aria-pressed="${split}">Split</button></span></div>
    ${files.length > 1 ? `<div class="cmfs">${files.slice(0, all ? files.length : COMMIT_INDEX).map(jump).join("")}</div>` : ""}
    ${files.length > COMMIT_INDEX ? `<button class="pvlink cmmore" data-cm="all">${all ? "Show fewer" : countWord(files.length - COMMIT_INDEX, "more file")}</button>` : ""}</div>`;
}

/* The picked commit's own card: what kind of change it is, its title, who made it and when,
   its message and its index. `at` is its place among the `shown` commits. */
function commitCard(c, gh, pr, at, shown) {
  const t = commitTitle(c.subject);
  const who = commitWho(c, gh);
  const tone = { failed: "bad", running: "warn", pending: "warn", passed: "ok" };
  const checks = gh && gh.checks && !c.unpushed
    ? `<span class="chip ${tone[gh.checks] || ""}">${checkGlyph(gh.checks)}checks ${esc(CHECK_WORD[gh.checks] || gh.checks)}</span>` : "";
  const note = c.merge ? `<p>${esc(c.brought ? `Brings in ${mergeSource(c, pr)}.` : "A merge.")}${c.files
    ? ` ${countWord(c.files, "file")} ${c.files === 1 ? "was" : "were"} settled by hand in it.` : ""}</p>` : "";
  const kind = c.merge ? "Merge" : esc(t.kind) + (t.scope ? `<i>·</i>${esc(t.scope)}` : "");
  return `<div class="cmcard"><div class="cmbar">${kind ? `<span class="cmkind">${kind}</span>` : ""}<span class="sp"></span>
      <span class="cmpos">${at + 1} of ${shown.length}</span>
      <span class="pvseg"><button class="rbtn tiny" data-cm="step" data-by="-1"${at ? "" : " disabled"} title="Newer commit (↑)">${pvIcon(COMMIT_ICONS.up)}</button>
        <button class="rbtn tiny" data-cm="step" data-by="1"${at + 1 < shown.length ? "" : " disabled"} title="Older commit (↓)">${pvIcon(COMMIT_ICONS.down)}</button></span>
      ${extLink(commitPage(c, pr), `class="rbtn tiny"`, "GitHub ↗", "")}</div>
    <h2>${commitInline(t.title)}</h2>
    <div class="cmbyl">${pvAvatar(who, false, "sm")}<b>${esc(who)}</b>${c.ts == null ? "" : `<span>committed ${ageSpan(c.ts, "", true)} ago</span>
      <span class="t-faint">${esc(commitDay(c.ts))} ${fmtClock(c.ts)}</span>`}
      <button class="pvsha mono" data-cm="copy" data-sha="${esc(c.sha)}" title="Copy the commit's hash">${esc(c.sha.slice(0, 7))}${pvIcon(COMMIT_ICONS.copy)}</button>
      ${checks}${c.unpushed ? `<span class="chip warn">not pushed</span>` : ""}</div>
    <div class="cmprose">${note}${commitProse(c.body) || (c.merge ? "" : `<p class="none">This commit has only a title.</p>`)}</div>
    ${commitIndex(c)}</div>`;
}

/* One file of commit `c` with its diff, as the Files changed tab draws one but only to read. */
function commitFile(c, f, i, budget) {
  const key = commitKey(c.sha, f.path);
  const folded = COMMITS_UI.fold.has(key);
  let body = "";
  if (!folded && !f.rows) {
    body = `<div class="pvfnote">${f.status === "renamed" && !f.additions && !f.deletions ? "Renamed without changes."
      : "No diff to show for this file. It is binary or too large."}</div>`;
  } else if (!folded && bigDiff(f) && !COMMITS_UI.shown.has(key)) {
    body = `<div class="pvfnote">A large diff${f.rows.length > FILES_BIG ? ` of ${f.rows.length} lines` : ""}. `
      + `<button class="rbtn tiny" data-cm="show" data-path="${esc(f.path)}">Show it</button></div>`;
  } else if (!folded) body = diffTable(f, FILES_UI.mode === "split", null, budget);
  const status = { added: `<span class="chip ok">new file</span>`, removed: `<span class="chip bad">deleted</span>` }[f.status] || "";
  return `<section class="pvfile${folded ? " folded" : ""}" data-cm-file="${i}">
    <header class="pvfh"><button class="pvfold" data-cm="fold" data-path="${esc(f.path)}" title="${folded ? "Show" : "Hide"} the diff">${pvIcon(FILE_ICONS.chev)}</button>
      ${filePath(f)}${status}<span class="sp"></span>${diffStat(f)}${diffBlocks(f)}</header>
    ${body}</section>`;
}

/* The picked commit's files, then the way on to the next older commit the filter shows. */
function commitDiffs(c, next, facts) {
  const entry = COMMIT_FILES.get(c.sha);
  let body;
  if (c.merge) body = "";
  else if (!entry || entry.loading) body = waitBlock("Reading the commit's files");
  else if (entry.error) body = `<div class="empty">${esc(entry.error)} <button class="rbtn tiny" data-cm="retry">Try again</button></div>`;
  else if (!entry.files.length) body = `<div class="empty">This commit changes no files.</div>`;
  else {
    const budget = { left: WORD_DIFF_BUDGET };
    body = entry.files.map((f, i) => commitFile(c, f, i, budget)).join("")
      + (c.files > entry.files.length ? `<div class="cmend">The first ${entry.files.length} of ${c.files} files are listed.</div>` : "");
  }
  if (!next) {
    const last = COMMITS_UI.q.trim() ? "The oldest commit the filter shows."
      : PR_COMMITS.commits.length >= PR_COMMITS.limit ? `The oldest of the newest ${PR_COMMITS.limit} commits.` : "The first commit of this branch.";
    return `${body}<div class="cmend">${last}</div>`;
  }
  const who = commitWho(next, facts.get(next.sha));
  return `${body}<button class="cmnext" data-cm="step" data-by="1"><span>Older commit ${pvIcon(COMMIT_ICONS.down)}</span>
    <b>${commitInline(commitTitle(next.subject).title)}</b>
    <span class="cmby">${pvAvatar(who, false, "xs")}${esc(who)}<i>·</i>${next.ts == null ? "" : `${esc(commitDay(next.ts))} ${fmtClock(next.ts)}`}<i>·</i>${next.merge ? "merge" : countWord(next.files, "file")}</span></button>`;
}

/* Draws the tab while it shows. The filter box is built once, so a redraw never takes the
   caret out of it, and the diffs are redrawn only when what they show changed. */
function drawCommits() {
  const pane = el("pv-commits");
  if (!pane || PR_TAB !== "commits") return;
  const held = PR_COMMITS && PR_COMMITS.number === String(PRVIEW) ? PR_COMMITS : null;
  const list = held ? held.commits : undefined;
  const pr = viewPull(PRVIEW);
  let blank = "";
  if (list == null && held?.error) blank = `<div class="empty">${esc(held.error)}</div>`;
  else if (list === undefined) blank = held || pr || viewPending() ? "wait" : viewMissing();
  else if (list === null) blank = `<div class="empty">This branch's commits are not in this repository yet.</div>`;
  else if (!list.length) blank = `<div class="empty">No commits on this branch beyond ${esc((pr && pr.base) || "its base")}.</div>`;
  if (blank) {
    // Compared before the wait block is built, whose markup differs with each moment it is built at.
    if (COMMITS_UI.built || COMMITS_UI.drawn !== blank) pane.innerHTML = `<div class="pvnarrow">${blank === "wait" ? waitBlock("Reading the commits") : blank}</div>`;
    Object.assign(COMMITS_UI, { built: false, drawn: blank });
    return;
  }
  if (!COMMITS_UI.built) {
    pane.innerHTML = `<div class="pvcommits"><nav class="cmlist">
        <div class="cmhead"><label class="fsearch">${pvIcon(FILE_ICONS.search)}<input id="cm-q" placeholder="Filter by message, file or hash" value="${esc(COMMITS_UI.q)}"></label>
          <span class="cmcount" id="cm-count"></span></div>
        <div class="cmrows" id="cm-rows"></div>
        <div class="cmkeys"><kbd>↑</kbd><kbd>↓</kbd> step through <kbd>/</kbd> filter</div></nav>
      <article class="cmread" id="cm-read"><div id="cm-card"></div><div id="cm-diffs"></div></article></div>`;
    Object.assign(COMMITS_UI, { built: true, drawn: "" });
  }
  const shown = shownCommits();
  if (shown.length && !shown.some(c => c.sha === COMMITS_UI.sel)) COMMITS_UI.sel = shown[0].sha;
  const facts = commitFacts();
  const at = shown.findIndex(c => c.sha === COMMITS_UI.sel);
  const c = shown[at];
  el("cm-count").textContent = COMMITS_UI.q.trim() ? `${shown.length} of ${list.length}` : String(list.length);
  patchHTML(el("cm-rows"), commitRows(shown, facts, pr));
  patchHTML(el("cm-card"), c ? commitCard(c, facts.get(c.sha), pr, at, shown) : "");
  const next = shown[at + 1];
  const entry = c && COMMIT_FILES.get(c.sha);
  const drawn = c ? JSON.stringify([c.sha, FILES_UI.mode, !entry || entry.loading ? "wait" : entry.error || "read", next && next.sha,
    next && commitWho(next, facts.get(next.sha)), shown.length, list.length, !!COMMITS_UI.q.trim(), ...COMMITS_UI.fold, ...COMMITS_UI.shown]) : "";
  if (drawn !== COMMITS_UI.drawn) {
    el("cm-diffs").innerHTML = c ? commitDiffs(c, next, facts) : "";
    COMMITS_UI.drawn = drawn;
  }
  if (!c) return;
  COMMITS_UI.seen.add(c.sha);
  readCommitFiles(c);
}

/* Picks commit `sha` and shows it from its top, with its row in sight. */
function pickCommit(sha) {
  if (sha === COMMITS_UI.sel) return;
  COMMITS_UI.sel = sha;
  drawCommits();
  el("cm-read").scrollTop = 0;
  const rows = el("cm-rows");
  const row = rows.querySelector(".cmit.on");
  if (!row) return;
  row.scrollIntoView({ block: "nearest" });
  // The focus follows the pick, so a keyboard's focus ring is not left on the row before.
  if (rows.contains(document.activeElement)) row.focus({ preventScroll: true });
}

/* Moves `by` commits down the list the filter shows, and stops at its ends. */
function stepCommit(by) {
  const shown = shownCommits();
  const at = shown.findIndex(c => c.sha === COMMITS_UI.sel);
  const to = shown[Math.max(0, Math.min(shown.length - 1, at + by))];
  if (to) pickCommit(to.sha);
}

/* Carries out a press on one of the tab's `data-cm` controls, given its `dataset`. */
function commitAct(d) {
  const sha = COMMITS_UI.sel;
  const flip = (set, key) => (set.has(key) ? set.delete(key) : set.add(key));
  if (d.cm === "pick") return pickCommit(d.sha);
  if (d.cm === "step") return stepCommit(Number(d.by));
  if (d.cm === "copy") return void copySelection(d.sha, d.sha.slice(0, 7));
  if (d.cm === "mode") FILES_UI.mode = d.mode;
  else if (d.cm === "fold") flip(COMMITS_UI.fold, commitKey(sha, d.path));
  else if (d.cm === "show") COMMITS_UI.shown.add(commitKey(sha, d.path));
  else if (d.cm === "all") flip(COMMITS_UI.all, sha);
  else if (d.cm === "retry") COMMIT_FILES.delete(sha);
  else if (d.cm === "jump") {
    const f = ((COMMIT_FILES.get(sha) || {}).files || [])[Number(d.i)];
    if (f) COMMITS_UI.fold.delete(commitKey(sha, f.path));
  }
  drawCommits();
  if (d.cm !== "jump") return;
  const read = el("cm-read");
  const file = read.querySelector(`[data-cm-file="${Number(d.i)}"]`);
  if (file) read.scrollTop = file.offsetTop - 8;
}

function wireCommitsPane(pane) {
  pane.addEventListener("click", ev => {
    const b = ev.target.closest("[data-cm], [data-expand]");
    if (!b) return;
    if (!b.dataset.expand) return void commitAct(b.dataset);
    expandDiff(b, () => COMMIT_FILES.get(COMMITS_UI.sel)?.files?.find(f => f.path === b.dataset.path), () => {
      // What is drawn is compared without the opened lines.
      COMMITS_UI.drawn = "";
      drawCommits();
    });
  });
  pane.addEventListener("input", ev => {
    if (ev.target.id !== "cm-q") return;
    COMMITS_UI.q = ev.target.value;
    drawCommits();
  });
}

/* Handles the Commits tab's keys: the arrows and `j` `k` step through the list, `/` goes to
   the filter and Escape leaves it. Whether it was one. */
function commitsKey(ev) {
  if (ev.metaKey || ev.ctrlKey || ev.altKey || frontView() !== "prview" || PR_TAB !== "commits" || !COMMITS_UI.built
    || !el("askdim").hidden || !el("pairdim").hidden) return false;
  const filter = el("cm-q");
  const filtering = ev.target === filter;
  if (!filtering && (isTyping(ev.target) || (ev.target && ev.target.tagName === "SELECT"))) return false;
  if (ev.key === "Escape" && filtering) {
    filter.value = COMMITS_UI.q = "";
    filter.blur();
    drawCommits();
    return true;
  }
  if (ev.key === "/" && !filtering) {
    filter.focus();
    return true;
  }
  // Shift with an arrow extends a selection.
  const by = ev.shiftKey ? 0 : { ArrowDown: 1, ArrowUp: -1, ...(filtering ? {} : { j: 1, k: -1 }) }[ev.key];
  if (!by) return false;
  stepCommit(by);
  return true;
}
