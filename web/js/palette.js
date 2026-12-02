"use strict";

const PALETTE_LIMIT = 40;
// How far a subsequence may spread, as a multiple of the term's own length.
const SUBSEQUENCE_SPREAD = 3;

function openPalette() { el("palette").hidden = false; PAL_ACTIVE = 0; el("pq").value = ""; el("pq").focus(); renderPalette(); }
function closePalette() { el("palette").hidden = true; }

/* The span of the first greedy subsequence match, or -1. The span is what says
   how much of a match it really is: the same letters found inside one word mean
   something, the same letters smeared across a whole sentence do not. */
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

/* How well one term matches one field, and whether that match is a strong one.
   Position matters — a hit at the start of a title is a better answer than one
   buried at the end — and a hit that starts a word beats one that lands in the
   middle of a longer one. */
function fieldScore(hay, term, weight) {
  if (!hay) return { score: 0, strong: false };
  const at = hay.indexOf(term);
  if (at === 0) return { score: weight + 40, strong: true };
  if (at > 0) {
    const startsWord = !/[a-z0-9]/.test(hay[at - 1]);
    return { score: weight + (startsWord ? 25 : 0) - Math.min(at / 8, 12), strong: true };
  }
  // Subsequence is the last resort, and deliberately a weak one. Two characters
  // appear in order in almost any sentence, so a short term is not allowed to
  // match this way at all, and a wide span barely scores.
  if (term.length < 3) return { score: 0, strong: false };
  const span = subsequenceSpan(hay, term);
  if (span < 0) return { score: 0, strong: false };
  // And it has to stay near one word to count. "stkedit" landing inside "Stack
  // editor" is the abbreviation this is for; the same seven letters collected
  // one-per-word across a whole sentence is a coincidence, not a match.
  if (span > term.length * SUBSEQUENCE_SPREAD) return { score: 0, strong: false };
  return { score: Math.max(1, 22 - Math.round((span - term.length) / 3)), strong: false };
}

/* Scored per field rather than against one concatenated haystack. Joining the
   number, title and branch into a single string let a subsequence take a letter
   from each and call that a match, which is most of what made the results look
   unrelated. */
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

/* Ranked, not merely filtered. Every open PR is a candidate, so matching
   without ordering put dozens of incidental hits above the one being looked
   for. Each term is scored by *how* it matched and the rows are ordered by the
   total; a row only survives if every term hit it, so a second word narrows
   rather than widens. */
/* One ranking for every place pull requests are searched, so the queue and the
   run picker agree on what a query means. Returns a Map of number → score for
   the matches, or null for an empty query, which callers read as "show all".

   "#3049" is how a PR is written everywhere else on this page, so it has to
   work here: the haystack holds the bare number, and a literal "#" in the
   query matched nothing at all. */
function searchScores(query) {
  const q = (query || "").replace(/#/g, "").toLowerCase().split(/\s+/).filter(Boolean);
  if (!q.length) return null;
  const pulls = (STATE && STATE.pulls) || [];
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
  // A real match anywhere means the guesses are noise: once something matched
  // properly, subsequence-only rows are dropped rather than padding the list.
  const solid = hits.filter(h => h.strong);
  const shown = solid.length ? solid : hits;
  return new Map(shown.map(h => [h.p.number, h.score]));
}

/* The same ranking, for the cards that carry a prompt instead of a number.

   Work cards were not searched at all: a query narrowed every pull request
   column and left the work panel showing everything, so the one card being
   looked for sat in a list the search had just made harder to read.

   A card's searchable text is what the reader can see or wrote — its name and
   its prompt — never its id, which is twelve hex characters nobody types.
   Scored through the same `fieldScore` as a pull request title so a word means
   the same thing in both halves of the board, and returned keyed by id. */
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

/* Asking GitHub what the board could not answer.

   Only ever reached when a query is typed and *nothing* on the board matched
   it, which is what keeps this off the poll path: the board re-renders every
   couple of seconds and none of those are new questions. One state object,
   keyed by the query it belongs to, so a stale answer can never be drawn under
   a newer query — the reply is dropped unless the box still holds the words
   that asked for it.

   Debounced rather than per-keystroke, because a query is typed a letter at a
   time and every letter until the last one is a question nobody asked. */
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
  // The previous answer is dropped the moment the question changes, so the old
  // results never sit under new words while the new ones are still coming.
  GH_SEARCH = { query: wanted, state: "loading", results: [], open: null };
  clearTimeout(GH_SEARCH_TIMER);
  GH_SEARCH_TIMER = setTimeout(async () => {
    try {
      const res = await fetch(`/api/search?q=${encodeURIComponent(wanted)}`, {
        headers: { "X-Board-Token": TOKEN },
      });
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

/* A GitHub body, drawn rather than printed. Deliberately a short list — the
   same judgement the saved-conversation renderer makes: what is worth drawing
   in a description is emphasis, code, links and list markers, and anything
   cleverer mangles text that was never markup. Escaped first, so a body that
   contains HTML is read rather than run. */
function ghBody(text) {
  return esc(text || "")
    .replace(/^#{1,6}\s+(.*)$/gm, "<strong>$1</strong>")
    .replace(/\*\*([^*]+)\*\*/g, "<strong>$1</strong>")
    .replace(/`([^`\n]+)`/g, "<code>$1</code>")
    .replace(/\[([^\]]+)\]\((https?:[^)\s]+)\)/g, '<a href="$2" target="_blank" rel="noreferrer">$1</a>')
    .replace(/^- \[x\] /gm, "☑ ")
    .replace(/^- \[ \] /gm, "☐ ")
    .replace(/^[-*] /gm, "• ");
}

function ghRowHTML(r) {
  const kind = r.pull ? "pull request" : "issue";
  const glyph = r.pull ? "⑂" : "◉";
  const open = GH_SEARCH.open === r.number;
  const bits = [
    `#${r.number}`, `${kind} · ${r.state}`, r.author,
    r.comments ? `${r.comments} comment${r.comments === 1 ? "" : "s"}` : "",
  ].filter(Boolean);
  // GitHub answers in ISO and every age on this board is unix seconds, so it is
  // converted here rather than formatted a second way: `ageSpan` is what keeps
  // an age ticking without a redraw.
  const ts = r.updated ? Math.floor(Date.parse(r.updated) / 1000) : null;
  return `<div class="ghrow ${open ? "on" : ""}" data-gh-open="${r.number}">
      <div class="ic ${esc(r.state)}">${glyph}</div>
      <div class="mid"><h5>${esc(r.title)}</h5>
        <div class="meta">${bits.map(b => `<span>${esc(b)}</span>`).join("")}
          ${Number.isFinite(ts) ? `<span>updated ${ageSpan(ts, "", true)} ago</span>` : ""}
          ${(r.labels || []).map(l => `<span class="chip">${esc(l)}</span>`).join("")}</div></div>
    </div>${open ? ghOverviewHTML(r) : ""}`;
}

/* The overview: what the thing actually says, plus the two ways out of it.
   No board actions here — nothing on GitHub is on the board, and offering to
   act on it would be offering something this cannot do. */
function ghOverviewHTML(r) {
  const body = (r.body || "").trim();
  return `<div class="ghopen">
    <div class="obody">${body ? ghBody(body) : "<em>No description.</em>"}</div>
    ${r.truncated ? `<div class="omore">The description is longer — open it on GitHub for the rest.</div>` : ""}
    <div class="oacts">
      <a class="rbtn tiny" href="${esc(safeHref(r.url))}" target="_blank" rel="noreferrer">Open on GitHub ↗</a>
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
    </div>` + GH_SEARCH.results.map(ghRowHTML).join("");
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

/* Layer 2 lands the real trigger. Until the shared run script exists, this
   hands over the exact command rather than pretending to start a build: a
   button that silently did nothing would be worse than one that says so. */
/* Layer 2 lands the real trigger. Until the shared run script exists this hands
   the command over, which the toast has to say plainly: the palette closing on
   its own reads as "it started", and a slot that never changes then reads as a
   failure rather than as a step the user still has to take.

   Feedback goes through `toast`, not into the runner's own markup: the poll
   re-renders that markup every couple of seconds and would wipe the message
   before it had been read. */
function choosePR(number) {
  closePalette();
  return startRun({ pr: String(number) }, `#${number}`);
}

// The trunk, named by the board rather than by this page: which branch is trunk
// is the repo's business, and a hardcoded one here would be wrong for any other
// project this board is pointed at.
function trunkRef() {
  return (STATE && STATE.project && STATE.project.trunk) || null;
}

async function startRun(target, label) {
  const platform = RUNNER_DEV;
  rememberDevice(platform, RUN_DEVICE[platform]);
  toast(`starting ${label} on ${runLabel(platform)}\u2026`);
  try {
    const res = await fetch(`/api/run?t=${encodeURIComponent(TOKEN)}`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ platform, ...target,
        device: RUN_DEVICE[platform] || undefined }),
    });
    const body = await res.json().catch(() => ({}));
    if (res.ok && body.ok) {
      toast(body.message || `started ${label} on ${runLabel(platform)}`);
      // The run writes its status before it does anything slow, so pull the
      // next poll forward rather than leaving the slot on its old build for a
      // full interval after the user pressed the button.
      ETAG = null;
      poll();
    } else {
      toast(body.message || body.error || `the board could not start it (${res.status})`, null, true);
    }
  } catch (err) {
    toast(`the board could not reach the runner: ${err}`, null, true);
  }
}
