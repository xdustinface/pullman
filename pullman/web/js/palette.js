"use strict";

const PALETTE_LIMIT = 40;
// How far a subsequence may spread, as a multiple of the term's own length.
const SUBSEQUENCE_SPREAD = 3;

function openPalette() { el("palette").hidden = false; PAL_ACTIVE = 0; el("pq").value = ""; el("pq").focus(); renderPalette(); }
function closePalette() { el("palette").hidden = true; }

/* The span of the first greedy subsequence match, or -1. A narrow span means
   the letters sit inside one word rather than across a sentence. */
function subsequenceSpan(hay, term) {
  let i = 0;
  let start = -1;
  for (let k = 0; k < hay.length; k++) {
    if (hay[k] !== term[i]) continue;
    if (i === 0) start = k;
    if (++i === term.length) return k - start + 1;
  }
  return -1;
}

/* How well one term matches one field, and whether the match is strong. An
   early hit, and one at a word start, scores higher. */
function fieldScore(hay, term, weight) {
  if (!hay) return { score: 0, strong: false };
  const at = hay.indexOf(term);
  if (at === 0) return { score: weight + 40, strong: true };
  if (at > 0) {
    const startsWord = !/[a-z0-9]/.test(hay[at - 1]);
    return { score: weight + (startsWord ? 25 : 0) - Math.min(at / 8, 12), strong: true };
  }
  // Subsequence is a weak last resort: a short term never matches this way.
  if (term.length < 3) return { score: 0, strong: false };
  const span = subsequenceSpan(hay, term);
  if (span < 0) return { score: 0, strong: false };
  // It must stay near one word, as an abbreviation does.
  if (span > term.length * SUBSEQUENCE_SPREAD) return { score: 0, strong: false };
  return { score: Math.max(1, 22 - Math.round((span - term.length) / 3)), strong: false };
}

/* Scored per field, so a subsequence never takes letters from several fields. */
function scoreTerm(p, term) {
  if (/^\d+$/.test(term)) {
    const num = String(p.number);
    if (num === term) return { score: 1000, strong: true };
    if (num.startsWith(term)) return { score: 400, strong: true };
    if (num.includes(term)) return { score: 150, strong: true };
  }
  const title = fieldScore((p.title || "").toLowerCase(), term, 100);
  const branch = fieldScore((p.branch || "").toLowerCase(), term, 70);
  return title.score >= branch.score ? title : branch;
}

/* Ranks pull requests for a query, shared by every search on the page. Returns
   a Map of number to score, or null for an empty query. Every term must match,
   so a second word narrows. A "#" is dropped, since the number is stored bare.
   Searches the board's own pull requests unless given others. */
function searchScores(query, pulls) {
  const q = (query || "").replace(/#/g, "").toLowerCase().split(/\s+/).filter(Boolean);
  if (!q.length) return null;
  pulls = pulls || (STATE && STATE.pulls) || [];
  const hits = [];
  for (const p of pulls) {
    let total = 0;
    let strong = true;
    for (const term of q) {
      const hit = scoreTerm(p, term);
      if (!hit.score) { total = 0; break; }
      total += hit.score;
      strong = strong && hit.strong;
    }
    if (total) hits.push({ p, score: total, strong });
  }
  // Once anything matched properly, subsequence-only rows are dropped.
  const solid = hits.filter(h => h.strong);
  const shown = solid.length ? solid : hits;
  return new Map(shown.map(h => [h.p.number, h.score]));
}

/* The same ranking for work cards, over their name and prompt, keyed by id. */
function todoScores(query) {
  const q = (query || "").replace(/#/g, "").toLowerCase().split(/\s+/).filter(Boolean);
  if (!q.length) return null;
  const hits = [];
  for (const t of (STATE && STATE.todos) || []) {
    let total = 0;
    let strong = true;
    for (const term of q) {
      const name = fieldScore(String(cardName(t) || "").toLowerCase(), term, 100);
      const body = fieldScore(String(t.prompt || "").toLowerCase(), term, 70);
      const hit = name.score >= body.score ? name : body;
      if (!hit.score) { total = 0; break; }
      total += hit.score;
      strong = strong && hit.strong;
    }
    if (total) hits.push({ t, score: total, strong });
  }
  const solid = hits.filter(h => h.strong);
  const shown = solid.length ? solid : hits;
  return new Map(shown.map(h => [h.t.id, h.score]));
}

/* Asks GitHub only when nothing on the board matched the query, debounced. The
   state is keyed by its query, so a reply to an older query is dropped. */
const GH_SEARCH_DEBOUNCE_MS = 420;
const GH_SEARCH_MIN = 3;
let GH_SEARCH = { query: "", state: "idle", results: [], open: null };
let GH_SEARCH_TIMER = null;

function ghSearchFor(query) {
  const wanted = (query || "").trim();
  if (wanted.length < GH_SEARCH_MIN) {
    if (GH_SEARCH.state !== "idle") GH_SEARCH = { query: "", state: "idle", results: [], open: null };
    return;
  }
  if (GH_SEARCH.query === wanted) return;
  GH_SEARCH = { query: wanted, state: "loading", results: [], open: null };
  clearTimeout(GH_SEARCH_TIMER);
  GH_SEARCH_TIMER = setTimeout(async () => {
    try {
      const res = await fetch(`/api/search?q=${encodeURIComponent(wanted)}`);
      const body = await res.json().catch(() => ({}));
      // The box may have moved on while this was in flight.
      if (GH_SEARCH.query !== wanted) return;
      GH_SEARCH = { query: wanted, state: "done", results: body.results || [], open: null };
    } catch (err) {
      if (GH_SEARCH.query !== wanted) return;
      GH_SEARCH = { query: wanted, state: "done", results: [], open: null };
    }
    renderMergeQueue();
  }, GH_SEARCH_DEBOUNCE_MS);
}

/* Draws emphasis, code, links and list markers only, after escaping the body. */
function ghBody(text) {
  // Each fenced block sits at an odd index and stays as written. One without its closing
  // fence, as in a body that was cut, runs to the end.
  return markRefs(esc(text || "")
    .split(/(^[ \t]*```[^`\n]*$[\s\S]*?(?:^[ \t]*```[ \t]*$|(?![\s\S])))/m)
    .map((part, i) => i % 2 ? `<code>${part}</code>` : part
      .replace(/^#{1,6}\s+(.*)$/gm, "<strong>$1</strong>")
      .replace(/\*\*([^*]+)\*\*/g, "<strong>$1</strong>")
      .replace(/`([^`\n]+)`/g, "<code>$1</code>")
      .replace(/\[([^\]]+)\]\((https?:[^)\s]+)\)/g, '<a href="$2" target="_blank" rel="noreferrer">$1</a>')
      .replace(/^- \[x\] /gm, "☑ ")
      .replace(/^- \[ \] /gm, "☐ ")
      .replace(/^[-*] /gm, "• ")).join(""));
}

/* `open` draws the row's overview beneath it. */
function ghRowHTML(r, open) {
  const kind = r.pull ? "pull request" : "issue";
  const glyph = r.pull ? "⑂" : "◉";
  const bits = [
    `#${r.number}`, `${kind} · ${r.state}`, r.author,
    r.comments ? `${r.comments} comment${r.comments === 1 ? "" : "s"}` : "",
  ].filter(Boolean);
  // A closed-list row is dated by its closing, a search row by its last update.
  const when = r.closed ? r.state : "updated";
  // Converted to unix seconds, so `ageSpan` keeps the age ticking.
  const stamp = r.closed || r.updated;
  const ts = stamp ? Math.floor(Date.parse(stamp) / 1000) : null;
  return `<div class="ghrow ${open ? "on" : ""}" data-gh-open="${r.number}">
      <div class="ic ${esc(r.state)}">${glyph}</div>
      <div class="mid"><h5>${esc(r.title)}</h5>
        <div class="meta">${bits.map(b => `<span>${esc(b)}</span>`).join("")}
          ${Number.isFinite(ts) ? `<span>${esc(when)} ${ageSpan(ts, "", true)} ago</span>` : ""}
          ${(r.labels || []).map(l => `<span class="chip">${esc(l)}</span>`).join("")}</div></div>
    </div>${open ? ghOverviewHTML(r) : ""}`;
}

/* No board actions here: a GitHub-only result is not on the board. */
function ghOverviewHTML(r) {
  const body = (r.body || "").trim();
  return `<div class="ghopen">
    <div class="obody">${body ? ghBody(body) : "<em>No description.</em>"}</div>
    ${r.truncated ? `<div class="omore">The description is longer — open it on GitHub for the rest.</div>` : ""}
    <div class="oacts">
      ${extLink(r.url, `class="rbtn tiny"`, "Open on GitHub ↗", "")}
      <button class="rbtn tiny" data-copy="#${r.number}">Copy #${r.number}</button>
    </div></div>`;
}

function ghResultsHTML(query) {
  if (GH_SEARCH.state === "loading" || GH_SEARCH.query !== query) {
    return `<div class="ghnote"><span>Nothing on the board matches <b>${esc(query)}</b></span>
      <span class="sp"></span><span class="mono" style="font-size:10.5px">asking GitHub…</span></div>`;
  }
  if (!GH_SEARCH.results.length) {
    return `<div class="ghnote"><span>Nothing matches <b>${esc(query)}</b>, here or on GitHub</span></div>`;
  }
  return `<div class="ghnote">
      <span>Nothing on the board — <b>${GH_SEARCH.results.length}</b> on GitHub</span>
      <span class="sp"></span>
      <span class="mono" style="font-size:10.5px;color:var(--mut)">click one to read it</span>
    </div>` + GH_SEARCH.results.map(r => ghRowHTML(r, GH_SEARCH.open === r.number)).join("");
}

/* The merged and closed pull requests, a page at a time. `seq` changes with every
   fresh read, so a reply to an older filter or opening is dropped. */
let CLOSED = { which: "all", rows: [], next: null, state: "idle", error: "", open: null, seq: 0 };
const CLOSED_EMPTY = {
  all: "No merged or closed pull requests.",
  merged: "No merged pull requests.",
  closed: "No pull requests closed without merging.",
};

async function loadClosed(fresh) {
  if (fresh) {
    CLOSED = { which: CLOSED.which, rows: [], next: null, state: "idle", error: "", open: null,
      seq: CLOSED.seq + 1 };
  }
  if (CLOSED.state === "loading") return;
  const seq = CLOSED.seq;
  CLOSED.state = "loading";
  renderClosed();
  let body;
  try {
    const after = CLOSED.next ? `&after=${encodeURIComponent(CLOSED.next)}` : "";
    const res = await fetch(`/api/closed?state=${encodeURIComponent(CLOSED.which)}${after}`);
    body = await res.json().catch(() => ({}));
    if (!res.ok || !body.ok) body = { error: body.error || `the board refused this (${res.status})` };
  } catch (err) {
    body = { error: `the board did not answer: ${err.message || err}` };
  }
  if (seq !== CLOSED.seq) return;
  if (body.error) {
    // The cursor is kept, so trying again asks for the same page.
    CLOSED.state = "failed";
    CLOSED.error = body.error;
  } else {
    // A pull request touched between pages moves up the order and would come twice.
    const seen = new Set(CLOSED.rows.map(r => r.number));
    CLOSED.rows = CLOSED.rows.concat((body.results || []).filter(r => !seen.has(r.number)));
    CLOSED.next = body.next || null;
    CLOSED.state = "done";
  }
  renderClosed();
}

function closedHTML() {
  const rows = CLOSED.rows.map(r => ghRowHTML(r, CLOSED.open === r.number)).join("");
  if (CLOSED.state === "loading") return rows + `<div class="trashempty">asking GitHub…</div>`;
  if (CLOSED.state === "failed") {
    return rows + `<div class="trashempty">${esc(CLOSED.error)}
      <button class="rbtn tiny" data-closed="more">Try again</button></div>`;
  }
  if (CLOSED.next) return rows + `<button class="rbtn closedmore" data-closed="more">Load more</button>`;
  return rows || `<div class="trashempty">${CLOSED_EMPTY[CLOSED.which]}</div>`;
}

function renderClosed() {
  const list = el("closed-list");
  if (list) list.innerHTML = closedHTML();
  const chip = el("closed-count");
  if (chip) chip.textContent = CLOSED.rows.length ? `${CLOSED.rows.length}${CLOSED.next ? "+" : ""}` : "";
}

function closedAction(kind) {
  if (kind === "open") { el("closeddim").hidden = false; loadClosed(true); return; }
  if (kind === "close") { el("closeddim").hidden = true; return; }
  if (kind === "more") { loadClosed(false); return; }
  if (kind === "filter") { CLOSED.which = el("closed-state").value; loadClosed(true); }
}

function palettePRs() {
  const scores = searchScores(el("pq").value);
  const pulls = (STATE && STATE.pulls) || [];
  if (!scores) return pulls.slice(0, PALETTE_LIMIT);
  return pulls.filter(p => scores.has(p.number))
    .sort((a, b) => scores.get(b.number) - scores.get(a.number) || b.number - a.number)
    .slice(0, PALETTE_LIMIT);
}

function renderPalette() {
  const list = palettePRs();
  if (PAL_ACTIVE >= list.length) PAL_ACTIVE = Math.max(0, list.length - 1);
  el("presults").innerHTML = list.length ? list.map((p, i) => `
    <div class="prow" data-active="${i === PAL_ACTIVE ? 1 : 0}" data-runner-pr="${p.number}">
      <span class="pn">#${p.number}</span>
      <div style="flex:1;min-width:0">
        <div>${esc(p.title || "")}</div>
        <div class="mono" style="font-size:11px;color:var(--faint);margin-top:2px">${esc(p.branch || "")}</div>
      </div>
    </div>`).join("")
    : `<div class="phint" style="padding:16px 18px">No open PR matches that.</div>`;
}

/* Feedback goes through `toast`, because the poll re-renders the runner's markup. */
function choosePR(number) {
  closePalette();
  return startRun({ pr: String(number) }, `#${number}`);
}

function trunkRef() {
  return (STATE && STATE.project && STATE.project.trunk) || null;
}

/* The run this page last started, until it lands. `before` is the `since` of the run
   the lane held at the start, whose leftover status must not be read as this run's. */
let RUN_WATCH = null;

function laneRunSince(lane) {
  return (appRuns().find(r => r.platform === lane) || {}).since || null;
}

/* Says once that the watched run reached the device or failed. A run that restarts
   the board gives no other sign when the page it serves is unchanged. */
function settleRun() {
  if (!RUN_WATCH) return;
  const run = appRuns().find(r => r.platform === RUN_WATCH.lane);
  if (!run || (run.since || null) === RUN_WATCH.before) return;
  const where = runLabel(run.platform);
  if (run.phase === "running") toast(`${RUN_WATCH.label} is running on ${where}`);
  else if (run.phase === "failed" || run.phase === "abandoned") {
    const why = [run.step, ...(run.notes || [])].filter(Boolean).join(" · ");
    toast(`${RUN_WATCH.label} did not start on ${where}${why ? ": " + why : ""}`, null, true);
  } else if (run.live) return;
  RUN_WATCH = null;
}

async function startRun(target, label) {
  const platform = RUNNER_DEV;
  const before = laneRunSince(platform);
  rememberDevice(platform, RUN_DEVICE[platform]);
  toast(`starting ${label} on ${runLabel(platform)}\u2026`);
  try {
    const res = await fetch("/api/run", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ platform, ...target,
        device: RUN_DEVICE[platform] || undefined }),
    });
    const body = await res.json().catch(() => ({}));
    if (res.ok && body.ok) {
      toast(body.message || `started ${label} on ${runLabel(platform)}`);
      RUN_WATCH = { lane: platform, label, before };
      // The run writes its status first, so poll now rather than next interval.
      ETAG = null;
      poll();
    } else {
      toast(body.message || body.error || `the board could not start it (${res.status})`, null, true);
    }
  } catch (err) {
    toast(`the board could not reach the runner: ${err}`, null, true);
  }
}
