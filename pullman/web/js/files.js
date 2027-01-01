"use strict";

/* --- the PR view's Files changed tab ----------------------------------------
   GitHub's diff of the pushed head: a file tree, one card per file with a Viewed
   tick, unified or split. Viewed ticks are GitHub's own, so they match github.com. */

// The open pull request's files, as `/api/pr-files` answered.
let PR_FILES = null;
// The last good answer for each of the pull requests viewed last, by number, so going back to
// one shows its files at once.
const FILES_HELD = new Map();
const FILES_HELD_MAX = 5;
// Counts up as files reads start and Viewed ticks settle, to tell which came first.
let FILES_CLOCK = 0;
// The last Viewed tick on each file, by `tickKey`. `settled` is the `FILES_CLOCK` at which
// its POST ended. A read that started before that may answer without the tick. `accepted`
// is a promise of the state GitHub holds once that POST ended.
const VIEWED_TICKS = new Map();
const tickKey = (number, path) => `${number} ${path}`;
// What the reader chose in the tab. Reset when another pull request opens.
const FILES_UI = { number: null, mode: "unified", filter: "", tree: true, fold: new Set(), shown: new Set(), closed: new Set(), active: null,
  // The files whose old version shows in the unified view, and those that show their code.
  side: new Map(), code: new Set() };
// The diff of a file with more lines than this waits for a click, so a big pull request stays quick.
const FILES_BIG = 400;
// So does one with more text than this, such as a minified file's few very long lines.
const FILES_BIG_CHARS = 100000;
// Lines opened by hand do not count, so opening some never folds the diff away.
const bigDiff = f => !!f.rows && (f.rows.filter(r => !r.extra).length > FILES_BIG || f.patch.length > FILES_BIG_CHARS);
// How many hidden lines one press opens, as on GitHub.
const EXPAND_LINES = 20;
// Longer than the server gives `gh` for one page of Viewed states and the patches, or for a tick.
const PR_FILES_TIMEOUT_MS = 120000;

const FILE_ICONS = {
  file: '<path d="M3.25 1.75h6.5l3 3v9.5h-9.5z"/><path d="M9.5 1.75V5h3.25"/>',
  folder: '<path d="M1.75 3.25c0-.55.45-1 1-1h3.5l1.5 1.75h5.5c.55 0 1 .45 1 1v7.75c0 .55-.45 1-1 1H2.75c-.55 0-1-.45-1-1z"/>',
  check: '<path d="M3 8.5l3 3 7-7"/>',
  chev: '<path d="M6 4l4 4-4 4"/>',
  tree: '<rect x="1.75" y="2.25" width="12.5" height="11.5" rx="1.5"/><path d="M6 2.25v11.5"/>',
  search: '<circle cx="7" cy="7" r="4.5"/><path d="M10.5 10.5 14 14"/>',
  up: '<path d="M8 10V2.5M5 5.25l3-3 3 3M2.5 13h1.75M7.1 13h1.8M11.75 13h1.75"/>',
  down: '<path d="M8 6v7.5M5 10.75l3 3 3-3M2.5 3h1.75M7.1 3h1.8M11.75 3h1.75"/>',
  all: '<path d="M8 5.5V1.25M5.75 3.25L8 1l2.25 2.25M8 10.5v4.25M5.75 12.75L8 15l2.25-2.25M2.5 8h1.75M7.1 8h1.8M11.75 8h1.75"/>',
};

/* Resets the tab's choices for pull request `number`, and brings back the files held for it. */
function resetFilesUI(number) {
  if (FILES_UI.number === number) return;
  Object.assign(FILES_UI, { number, filter: "", active: null });
  FILES_UI.fold = new Set();
  FILES_UI.shown = new Set();
  FILES_UI.closed = new Set();
  FILES_UI.side = new Map();
  FILES_UI.code = new Set();
  // Without the board's head nothing tells whether held files are current.
  PR_FILES = (prByNumber(number)?.head_sha && FILES_HELD.get(number)) || null;
  for (const f of PR_FILES?.files || []) if (f.viewed) FILES_UI.fold.add(f.path);
}

/* Holds the files `read` found, in place of the pull request read longest ago. */
function holdFiles(read) {
  FILES_HELD.delete(read.number);
  FILES_HELD.set(read.number, read);
  if (FILES_HELD.size > FILES_HELD_MAX) FILES_HELD.delete(FILES_HELD.keys().next().value);
}

/* Reads the files of `pr`, again when its head or base moves. `fresh` reads them for the
   same head too, so a tick made on github.com shows. Draws the tab when it shows.
   `asked` is the board's head at the read, which can be older or newer than GitHub's. */
async function refreshPRFiles(pr, fresh = false) {
  // GitHub can return the diff even if the separate detail read fails.
  if (!pr && (FIXTURE || !feature("github") || !/^\d+$/.test(String(PRVIEW)))) return;
  const number = String(pr?.number ?? PRVIEW);
  resetFilesUI(number);
  const have = PR_FILES && PR_FILES.number === number;
  const base = pr?.base || "", baseSha = pr?.base_sha || "";
  const moved = have && ((base && PR_FILES.base && base !== PR_FILES.base)
    || (baseSha && PR_FILES.baseSha && baseSha !== PR_FILES.baseSha));
  const asked = pr?.head_sha;
  // Whether the diff shown is read again for the head and base it was asked for. Any other
  // stays up marked `old`, which takes its review controls away until the new one is read.
  // A first read can start before the pull request's details name its head.
  const same = have && (!asked || (asked === PR_FILES.head && !PR_FILES.old) || asked === PR_FILES.asked
    || (PR_FILES.loading && !PR_FILES.asked && !PR_FILES.head))
    && (!moved || (base === PR_FILES.base && baseSha === PR_FILES.askedBase));
  if (have && PR_FILES.loading && !moved && same) return;
  if (moved) {
    // A stale board base must not keep refreshing a more recent GitHub response.
    if (!fresh && PR_FILES.askedBase === baseSha && PR_FILES.base === base
      && PR_FILES.asked === pr?.head_sha && now() - PR_FILES.at < 60) return;
    fresh = true;
  }
  // A failed read is tried again after a minute, never on every poll.
  if (have && !moved && same && PR_FILES.error && now() - PR_FILES.at < 60) return;
  if (have && !PR_FILES.error && !fresh) {
    if (!pr?.head_sha || (PR_FILES.head === pr.head_sha && !PR_FILES.old)) {
      if (base) PR_FILES.base = base;
      if (baseSha) PR_FILES.baseSha = baseSha;
      return;
    }
    // GitHub answered another head, so asking again before the board's head moves rarely helps.
    if (PR_FILES.asked === pr.head_sha && now() - PR_FILES.at < 60) return;
  }
  const prev = new Map(((have && PR_FILES.files) || []).map(f => [f.path, f]));
  // An empty list would claim that the new diff changes no files.
  const keep = have && PR_FILES.files && (same || PR_FILES.files.length > 0);
  const request = PR_FILES = { number, base, baseSha, askedBase: baseSha, asked, loading: true,
    files: keep ? PR_FILES.files : null, head: keep ? PR_FILES.head : null,
    // The base the files shown were read for. `baseSha` already names the new one.
    diffBase: keep ? PR_FILES.diffBase : null, old: !!keep && (!same || !!PR_FILES.old) };
  if (have && !same && String(PRVIEW) === number) {
    // Reopened on the new diff, the popover would submit a review written for the old one.
    REVIEW_POP.open = false;
    renderPRFiles(true);
    renderPRTabs(viewPull(PRVIEW));
  }
  const started = ++FILES_CLOCK;
  let body;
  try {
    if (FIXTURE) body = { ...(((FIXTURE_STATE && FIXTURE_STATE.pr_files) || {})[number] || { files: [] }), head: pr.head_sha };
    else {
      const res = await fetchWithin(`${API}pr-files?number=${encodeURIComponent(number)}${fresh ? "&fresh=1" : ""}`,
        { cache: "no-store" }, PR_FILES_TIMEOUT_MS);
      body = await res.json().catch(() => ({}));
      if (!res.ok) throw new Error(body.error || `the files could not be read (${res.status})`);
    }
  } catch (err) {
    // Settled even once the view closed, so reopening it does not wait on a read that ended.
    if (PR_FILES !== request) return;
    PR_FILES = { number, base, baseSha, askedBase: baseSha, asked, error: String(err.message || err),
      files: request.files, head: request.head, diffBase: request.diffBase, old: request.old, at: now() };
    if (String(PRVIEW) !== number) return;
    renderPRFiles(true);
    renderPRTabs(viewPull(PRVIEW));
    return;
  }
  if (PR_FILES !== request) return;
  const files = (body.files || []).slice().sort(fileTreeOrder).map(f => diffFile(f, f.blob ? versionUrl(f) : "", prev.get(f.path)));
  for (const f of files) {
    const tick = VIEWED_TICKS.get(tickKey(number, f.path));
    if (tick && started < tick.settled) f.viewed = tick.on;
  }
  // A file folds once it turns viewed and opens once its tick is gone, as on GitHub. One the
  // reader folded or unfolded by hand stays as it is.
  for (const f of files) {
    const was = prev.get(f.path);
    if (f.viewed && !(was && was.viewed)) FILES_UI.fold.add(f.path);
    else if (was && was.viewed && !f.viewed) FILES_UI.fold.delete(f.path);
  }
  PR_FILES = { number, base, askedBase: baseSha, baseSha: body.base || baseSha, diffBase: body.base || baseSha,
    head: body.head || asked, asked, at: now(), files,
    // GitHub can still answer the old head or base just after a move.
    old: request.old && !!asked && !!body.head && body.head === request.head
      && (body.head !== asked || (!!baseSha && !!body.base && body.base === request.diffBase && body.base !== baseSha)) };
  holdFiles(PR_FILES);
  if (String(PRVIEW) !== number) return;
  if (request.head && PR_FILES.head !== request.head) REVIEW_POP.open = false;
  renderPRFiles(true);
  renderPRTabs(viewPull(PRVIEW));
}

/* GitHub's tree order: folders before files at every level, then by name. */
function fileTreeOrder(a, b) {
  const x = a.path.split("/"), y = b.path.split("/");
  for (let i = 0; ; i++) {
    const xd = i < x.length - 1, yd = i < y.length - 1;
    if (xd !== yd) return xd ? -1 : 1;
    // The exact name breaks a tie, so `Foo` and `foo` each keep their files together.
    const c = x[i].toLowerCase().localeCompare(y[i].toLowerCase()) || x[i].localeCompare(y[i]);
    if (c || !xd) return c;
  }
}

/* File `f` as the board answered it, with the rows of its patch. `url` is where its whole text
   is read once a hidden line is opened. Without one, and without the demo's own text, its
   hunks cannot be expanded. Lines opened in `was`, the file of the read before, stay open
   while its diff is the same. */
function diffFile(f, url, was = null) {
  if (was && was.patch === f.patch && was.blob === f.blob) return { ...f, rows: was.rows, marked: was.marked, text: was.text };
  const lines = typeof f.text === "string" ? textLines(f.text) : null;
  return { ...f, rows: f.patch ? parsePatch(f.patch) : null, text: url || lines ? { url, lines, reading: false } : null };
}

/* The lines of a file's `text`, split as git splits them. */
function textLines(text) {
  const lines = text.split("\n");
  if (!lines[lines.length - 1]) lines.pop();
  return lines;
}

/* Parses a unified `patch` into rows: `hunk` headers, then `ctx`, `add` and `del`
   lines with their old and new line numbers. A header's `at` numbers its first line, and a
   line that ends its file without a newline has `ends`. */
function parsePatch(patch) {
  const rows = [];
  let o = 0, n = 0;
  for (const raw of String(patch).replace(/\n$/, "").split("\n")) {
    // The context can hold a line separator, which `.` does not match.
    const hm = /^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@ ?([^]*)$/.exec(raw);
    if (hm) {
      // A side without lines is numbered by the line before it.
      o = +hm[1] + (hm[2] === "0" ? 1 : 0);
      n = +hm[3] + (hm[4] === "0" ? 1 : 0);
      rows.push({ type: "hunk", text: raw, context: hm[5], at: { old: o, new: n } });
      continue;
    }
    // "\ No newline at end of file" belongs to the line above, not to either side.
    if (raw.startsWith("\\")) {
      const last = rows[rows.length - 1];
      if (last && last.type !== "del") last.ends = true;
      continue;
    }
    const c = raw[0], text = raw.slice(1);
    if (c === "+") rows.push({ type: "add", old: null, new: n++, text });
    else if (c === "-") rows.push({ type: "del", old: o++, new: null, text });
    else rows.push({ type: "ctx", old: o++, new: n++, text });
  }
  return rows;
}

/* The unchanged lines of `f` hidden above row `i`, a hunk's header, or below the last row
   when `i` is past it. `from` is the first one's new number, and `shift` leads from a new
   number to the old one. Below the last row the `count` is Infinity until the text is read,
   since a patch does not say how long its file is. */
function hiddenLines(f, i) {
  const header = f.rows[i], last = f.rows[i - 1];
  let k = i - 1;
  while (k >= 0 && f.rows[k].new == null) k--;
  const from = k < 0 ? 1 : f.rows[k].new + 1;
  if (header) return { from, count: header.at.new - from, shift: header.at.old - header.at.new };
  // A hunk ends with three unchanged lines unless its file ends sooner.
  const open = !last.ends && f.rows.length > 3 && f.rows.slice(-3).every(r => r.type === "ctx");
  return { from, count: f.text.lines ? f.text.lines.length + 1 - from : open ? Infinity : 0, shift: last.old - last.new };
}

/* Opens up to `EXPAND_LINES` of the lines hidden above row `i` of `f`, whose text is read: the
   ones next to the hunk below with `up`, else the ones next to the hunk above. */
function revealLines(f, i, up) {
  const gap = hiddenLines(f, i), n = Math.max(0, Math.min(EXPAND_LINES, gap.count)), header = f.rows[i];
  const first = up ? gap.from + gap.count - n : gap.from;
  const opened = Array.from({ length: n }, (_, k) => (
    { type: "ctx", old: first + k + gap.shift, new: first + k, text: f.text.lines[first + k - 1], extra: true }));
  f.rows.splice(up ? i + 1 : i, 0, ...opened);
  if (header && n === gap.count) f.rows.splice(f.rows.indexOf(header), 1);
  else if (header && up) header.at = { old: header.at.old - n, new: header.at.new - n };
  renumberHunks(f.rows);
}

/* Writes each hunk's header again for the lines now under it. */
function renumberHunks(rows) {
  const span = (at, n) => (n === 1 ? `${at}` : `${n ? at : at - 1},${n}`);
  rows.forEach((h, i) => {
    if (h.type !== "hunk") return;
    let olds = 0, news = 0;
    for (let j = i + 1; j < rows.length && rows[j].type !== "hunk"; j++) {
      if (rows[j].type !== "add") olds++;
      if (rows[j].type !== "del") news++;
    }
    h.text = `@@ -${span(h.at.old, olds)} +${span(h.at.new, news)} @@${h.context ? ` ${h.context}` : ""}`;
  });
}

/* Opens the lines behind the pressed expand button `b`, and reads the file's text first when
   it is not known yet. `find` returns the file as shown now, and `draw` draws it again. */
async function expandDiff(b, find, draw) {
  const f = find(), at = Number(b.dataset.at), up = b.dataset.expand === "up";
  if (!f || !f.text || f.text.reading) return;
  const text = f.text;
  let failed = "";
  if (!text.lines) {
    text.reading = true;
    draw();
    try {
      const res = await fetchWithin(text.url, { cache: "no-store" }, PR_FILES_TIMEOUT_MS);
      if (!res.ok) throw new Error((await res.json().catch(() => ({}))).error || `the file could not be read (${res.status})`);
      text.lines = textLines(await res.text());
    } catch (err) {
      failed = String(err.message || err);
    }
    text.reading = false;
  }
  if (text.lines) revealLines(f, at, up);
  // The reader may have moved on, or a push replaced the diff, while the text was read.
  if (find()?.text !== text) return;
  if (failed) toast(failed, null, true);
  draw();
}

/* Sets `marks`, the changed words, on the removed and added lines among `rows`. GitHub marks
   them only where a change removes as many lines as it adds, pairing them in order. */
function markWords(rows, budget) {
  for (let i = 0; i < rows.length;) {
    let j = i;
    while (j < rows.length && (rows[j].type === "del" || rows[j].type === "add")) j++;
    const dels = rows.slice(i, j).filter(r => r.type === "del"), adds = rows.slice(i, j).filter(r => r.type === "add");
    if (dels.length && dels.length === adds.length) {
      dels.forEach((d, k) => { [d.marks, adds[k].marks] = wordDiff(d.text, adds[k].text, budget); });
    }
    i = Math.max(j, i + 1);
  }
}

// Past this many tokens a pair is not diffed and its whole changed middle is marked.
const WORD_DIFF_MAX = 1000;
// The diff steps one draw may spend on changed words, about half a second of work.
// Once they are spent, every later pair has its whole changed middle marked.
const WORD_DIFF_BUDGET = 1000000;

/* The changed stretches of a removed line `a` and of the added line `b` it pairs with,
   as `[from, to)` offsets, the way GitHub marks them. A run of letters, digits and `_`
   is one token and any other character is a token of its own. The common start and end
   are dropped before a Myers diff, and an unchanged stretch of two characters or less
   between two changes counts as changed. Each step is taken from `budget.left`. */
function wordDiff(a, b, budget) {
  const tok = s => s.match(/[\p{L}\p{N}_]+|[^]/gu) || [];
  const A = tok(a), B = tok(b);
  let p = 0, q = 0;
  while (p < A.length && p < B.length && A[p] === B[p]) p++;
  while (q < A.length - p && q < B.length - p && A[A.length - 1 - q] === B[B.length - 1 - q]) q++;
  const x = A.slice(p, A.length - q), y = B.slice(p, B.length - q);
  const keepX = new Array(x.length).fill(false), keepY = new Array(y.length).fill(false);
  if (x.length && y.length && x.length + y.length <= WORD_DIFF_MAX) {
    const trace = [], v = { 1: 0 };
    let done = false;
    for (let d = 0; !done && budget.left > 0; d++) {
      budget.left -= d + 1;
      for (let k = -d; k <= d && !done; k += 2) {
        let i = k === -d || (k !== d && v[k - 1] < v[k + 1]) ? v[k + 1] : v[k - 1] + 1, j = i - k;
        while (i < x.length && j < y.length && x[i] === y[j]) { i++; j++; }
        v[k] = i;
        done = i >= x.length && j >= y.length;
      }
      trace.push({ ...v });
    }
    // An unfinished diff has no edit path to follow.
    if (!done) trace.length = 0;
    // Back along the edit path. Each diagonal run is one unchanged stretch, and the
    // middle starts and ends with a change, so every stretch sits between two.
    let i = x.length, j = y.length;
    for (let d = trace.length - 1; d >= 0; d--) {
      const k = i - j, prev = trace[d - 1];
      const down = d > 0 && (k === -d || (k !== d && prev[k - 1] < prev[k + 1]));
      const from = d === 0 ? 0 : down ? prev[k + 1] : prev[k - 1] + 1;
      const kept = x.slice(from, i).join("").length > 2;
      for (; i > from; i--, j--) keepX[i - 1] = keepY[j - 1] = kept;
      if (d && down) j--; else if (d) i--;
    }
  }
  const ranges = (toks, keep) => {
    const out = [];
    let at = toks.slice(0, p).join("").length;
    keep.forEach((k, n) => {
      const len = toks[p + n].length, last = out[out.length - 1];
      if (!k) { if (last && last[1] === at) last[1] += len; else out.push([at, at + len]); }
      at += len;
    });
    return out;
  };
  return [ranges(A, keepX), ranges(B, keepY)];
}

// Keywords shared by the languages a repo most often holds. A word that is a keyword
// in one and a name in another is coloured either way, which reads fine in a diff.
const HL_WORDS = new Set(("as async await break case catch class const continue crate def default del do elif else enum "
  + "export extends false fn for from func function go if impl import in interface is lambda let loop match mod move mut "
  + "new nil None not null or pass pub raise return self Self static struct super switch this throw true True False try "
  + "type typeof undefined use var where while with yield").split(" "));
const HL_HASH = /\.(py|sh|bash|zsh|rb|toml|ya?ml|cfg|conf|ini|pl|r|mk)$|(^|\/)(Makefile|Dockerfile|justfile)$/i;
// Limits the colouring work and markup of one very long line, such as minified code.
const HL_MAX_CHARS = 2000;

/* Escaped HTML for one line of `path`, with comments, strings, keywords, numbers and
   type names wrapped in `hl-*` spans, and the changed stretches in `marks` in `pvword`
   spans inside those. Lines are coloured alone, so a block comment or a string
   spanning lines colours only the lines that show its delimiter. A line longer than
   `HL_MAX_CHARS` keeps its marks but gets no colours. */
function highlightLine(text, path, marks = []) {
  const piece = (from, to) => {
    let html = "";
    for (const [s, e] of marks) {
      if (e <= from || s >= to) continue;
      html += esc(text.slice(from, Math.max(s, from))) + `<span class="pvword">${esc(text.slice(Math.max(s, from), Math.min(e, to)))}</span>`;
      from = Math.min(e, to);
    }
    return html + esc(text.slice(from, to));
  };
  if (text.length > HL_MAX_CHARS) return piece(0, text.length);
  if (/\.(md|markdown|txt|rst)$/i.test(path)) {
    let html = "", from = 0;
    for (const m of text.matchAll(/`[^`]+`/g)) {
      html += piece(from, m.index) + `<span class="hl-str">${piece(m.index, m.index + m[0].length)}</span>`;
      from = m.index + m[0].length;
    }
    html += piece(from, text.length);
    return /^#+ /.test(text) ? `<span class="hl-kw">${html}</span>` : html;
  }
  // A line opening with `*` and then a space or `/` continues a block comment. `*x = y` is code.
  const comment = HL_HASH.test(path) ? "#.*$" : "\\/\\/.*$|\\/\\*.*?(?:\\*\\/|$)|^\\s*\\*(?=\\s|\\/|$).*$";
  // In Rust a quote opens only a one-character literal, so a lifetime such as `'a` stays code.
  const quoted = /\.rs$/i.test(path) ? "'(?:\\\\.[^']*|[^'\\\\])'" : "'(?:[^'\\\\]|\\\\.)*'";
  // The last alternative and the `s` flag keep this linear. Without them, each escaped quote outside
  // a string, or each comment opener before a carriage return, scans the rest of the line in vain.
  const re = new RegExp(`(${comment})|("(?:[^"\\\\]|\\\\.)*"|${quoted}|\`[^\`]*\`)|\\b([A-Za-z_][A-Za-z0-9_]*)\\b|\\b(\\d[\\d_.xa-fA-F]*)\\b|\\\\["'\`\\\\]`, "gs");
  let out = "", last = 0, m;
  while ((m = re.exec(text))) {
    if (!m[0]) { re.lastIndex++; continue; }
    let cls = "";
    if (m[1]) cls = "com";
    else if (m[2]) cls = "str";
    else if (m[3]) cls = HL_WORDS.has(m[3]) ? "kw" : /^[A-Z][a-z0-9]/.test(m[3]) ? "ty" : "";
    else if (m[4]) cls = "num";
    out += piece(last, m.index) + (cls ? `<span class="hl-${cls}">${piece(m.index, re.lastIndex)}</span>` : piece(m.index, re.lastIndex));
    last = re.lastIndex;
  }
  return out + piece(last, text.length);
}

/* Pairs removed and added lines side by side for the split view. `at` is the row of a pair
   that is one row on both sides. */
function splitPairs(rows) {
  const out = [];
  for (let i = 0; i < rows.length;) {
    const r = rows[i];
    if (r.type === "hunk" || r.type === "ctx") { out.push({ l: r, r, at: i }); i++; continue; }
    const dels = [], adds = [];
    while (i < rows.length && rows[i].type === "del") dels.push(rows[i++]);
    while (i < rows.length && rows[i].type === "add") adds.push(rows[i++]);
    for (let k = 0; k < Math.max(dels.length, adds.length); k++) out.push({ l: dels[k] || null, r: adds[k] || null });
  }
  return out;
}

/* The index in `rows` of the line a comment on `line` and `side` sits on, or -1. LEFT
   numbers the lines as before the change, RIGHT as after it. */
function diffAnchor(rows, line, side) {
  const left = side === "LEFT";
  return rows.findIndex(r => r.type !== "hunk" && (left ? r.type !== "add" && r.old === line : r.type !== "del" && r.new === line));
}

/* What sits under the rows of file `f`'s diff: its review threads and the open comment box,
   by the row each belongs to. What has no row in this diff is under null. */
function fileNotes(f, split) {
  const number = PR_FILES.number;
  const under = new Map();
  const put = (at, html) => {
    const r = at.old ? null : f.rows[diffAnchor(f.rows, at.line, at.side)] || null;
    under.set(r, `${under.get(r) || ""}<tr class="pvtrow"><td colspan="${split ? 4 : 3}">${html}</td></tr>`);
  };
  for (const t of fileThreads(number, f.path)) put(t, pvThread(t, true));
  const box = openLineBox(number, f.path);
  if (box) put(box, reviewLineBox(box));
  return under;
}

/* The buttons that open the lines of `f` hidden above row `i`, or below the last row when `i` is
   past it, as GitHub offers them. */
function expandButtons(f, i) {
  const count = f.text ? hiddenLines(f, i).count : 0;
  if (count <= 0) return "";
  const ways = i === f.rows.length ? ["down"] : !i ? ["up"] : count <= EXPAND_LINES ? ["all"] : ["down", "up"];
  return ways.map(way => `<button class="pvexpand" data-expand="${way}" data-path="${esc(f.path)}" data-at="${i}"
    title="Expand ${way}" aria-label="Expand ${way}"${f.text.reading ? " disabled" : ""}>${pvIcon(FILE_ICONS[way])}</button>`).join("");
}

/* One file's diff, side by side with `split`. `notes` is what `fileNotes` gave, drawn under its
   rows and at the diff's end, with a `+` on each line to comment there. Without it the diff is
   only read. The first draw of a file marks its changed words, and files drawn together share
   one `budget` for that. */
function diffTable(f, split, notes = null, budget = { left: WORD_DIFF_BUDGET }) {
  if (!f.marked) {
    markWords(f.rows, budget);
    f.marked = true;
  }
  const after = (...rows) => (notes ? [...new Set(rows.filter(Boolean))].map(r => notes.get(r) || "").join("") : "");
  const mark = { add: "+", del: "-", ctx: " " };
  // GitHub's API refuses a comment on a line outside the diff, and with it the whole review.
  const plus = (r, side) => (notes && !PR_FILES?.old && !r.extra ? `<button class="pvplus" data-pvr="compose" data-path="${esc(f.path)}" data-line="${side === "LEFT" ? r.old : r.new}"
    data-side="${side}" title="Comment on this line">+</button>` : "");
  const code = (r, side, cls = "") => `<td class="pvc ${r.type}${cls}">${plus(r, side)}<span class="pvmk">${mark[r.type]}</span>${highlightLine(r.text, f.path, r.marks) || "<br>"}</td>`;
  const hunk = (r, i) => `<tr class="pvhunk"><td class="pvn">${expandButtons(f, i)}</td><td class="pvc" colspan="${split ? 3 : 2}">`
    + `${r ? `<span class="pvhh">${esc(r.text.replace(/ @@ [^]*$/, " @@"))}</span> ${esc(r.context || "")}` : ""}</td></tr>`;
  let body = "";
  if (split) {
    const half = (r, which) => r
      ? `<td class="pvn ${r.type}">${(which === "l" ? r.old : r.new) ?? ""}</td>${code(r, which === "l" ? "LEFT" : "RIGHT", which === "l" ? " lhalf" : "")}`
      : `<td class="pvn empty"></td><td class="pvc empty${which === "l" ? " lhalf" : ""}"></td>`;
    for (const p of splitPairs(f.rows)) {
      body += p.l && p.l.type === "hunk" ? hunk(p.l, p.at) : `<tr class="pvline">${half(p.l, "l")}${half(p.r, "r")}</tr>${after(p.l, p.r)}`;
    }
  } else {
    for (const [i, r] of f.rows.entries()) {
      body += r.type === "hunk" ? hunk(r, i)
        : `<tr class="pvline"><td class="pvn ${r.type}">${r.old ?? ""}</td><td class="pvn ${r.type}">${r.new ?? ""}</td>${code(r, r.type === "del" ? "LEFT" : "RIGHT")}</tr>${after(r)}`;
    }
  }
  if (expandButtons(f, f.rows.length)) body += hunk(null, f.rows.length);
  body += (notes && notes.get(null)) || "";
  const cols = split ? `<col class="n"><col><col class="n"><col>` : `<col class="n"><col class="n"><col>`;
  return `<table class="pvdiff ${split ? "split" : "unified"}"><colgroup>${cols}</colgroup><tbody>${body}</tbody></table>`;
}

const elementAt = node => (node && node.nodeType !== 1 ? node.parentElement : node);

/* The side of the diff that `node` is on. Only a split diff has an old one. */
function diffSide(node) {
  const cell = node.closest(".pvdiff.split tr.pvline > td");
  return cell && cell.cellIndex < 2 ? "old" : "new";
}

const QUOTED_CELL = ".pvexcerpt td.pvc", DIFF_CELL = ".pvdiff tr.pvline > td.pvc:not(.empty)";

/* The ranges of `sel`, all of them as one, and the element where the drag began. Firefox splits
   a selection around text that cannot be selected, and its anchor belongs to only one part.
   It also keeps selections made with Ctrl or Cmd apart, so the joined range can hold more. */
function selectedRange(sel) {
  const parts = Array.from({ length: sel.rangeCount }, (_, i) => sel.getRangeAt(i));
  const range = parts[0].cloneRange(), last = parts[parts.length - 1];
  range.setEnd(last.endContainer, last.endOffset);
  const forward = parts.some(p => p.startContainer === sel.anchorNode && p.startOffset === sel.anchorOffset);
  return { parts, range, start: elementAt(forward ? range.startContainer : range.endContainer) };
}

/* The cells of code that `sel` reaches, only quoted ones when it starts on a quoted line. None
   when it starts in a comment or outside a diff, so that text is copied as usual. */
function selectedCode(sel) {
  if (!sel || sel.isCollapsed || !sel.rangeCount) return [];
  const { parts, range, start } = selectedRange(sel), shared = elementAt(range.commonAncestorContainer);
  if (!start || !shared) return [];
  const quoted = start.closest(".pvexcerpt");
  if (!quoted && (!start.closest(".pvdiff") || start.closest(".pvtrow"))) return [];
  const code = quoted ? QUOTED_CELL : DIFF_CELL, side = diffSide(start), only = shared.closest(code);
  return (only ? [only] : [...shared.querySelectorAll(code)]).filter(c => parts.some(p => p.intersectsNode(c))
    && !c.closest(".pvtrow, [hidden]") && (!c.closest(".split") || diffSide(c) === side));
}

/* One cell's code without its mark, and which part of it the selection's ranges `parts` hold. */
function selectedLine(cell, parts) {
  const upTo = (node, offset) => {
    const part = document.createRange();
    part.setStart(cell, 0);
    part.setEnd(node, offset);
    const copy = part.cloneContents();
    for (const extra of copy.querySelectorAll(".pvplus, .pvmk")) extra.remove();
    // The parser turns the `\r` that ends a line of a CRLF file into a `\n`.
    return copy.textContent.replace(/\n$/, "");
  };
  const text = upTo(cell, cell.childNodes.length);
  const own = parts.filter(p => p.intersectsNode(cell)), first = own[0], last = own[own.length - 1];
  return {
    text,
    from: cell.contains(first.startContainer) ? upTo(first.startContainer, first.startOffset).length : 0,
    to: cell.contains(last.endContainer) ? upTo(last.endContainer, last.endOffset).length : text.length,
  };
}

/* The code of the selected lines as text. */
function diffText(reached) {
  // A selection of whole lines ends at the start of the next one, which is not part of it.
  const lines = reached.filter((l, i) => l.to || (!l.text && i < reached.length - 1));
  return lines.map(l => l.text.slice(l.from, l.to)).join("\n");
}

document.addEventListener("copy", ev => {
  if (ev.defaultPrevented || ev.target.closest?.("textarea, input")) return;
  const sel = window.getSelection(), cells = selectedCode(sel);
  if (!cells.length) return;
  ev.preventDefault();
  const { parts } = selectedRange(sel);
  ev.clipboardData.setData("text/plain", diffText(cells.map(c => selectedLine(c, parts))));
});

let PRESSING = false; // the primary button is down, so a selection that starts now is a drag or a click

document.addEventListener("pointerdown", ev => {
  if (!ev.button) PRESSING = true;
  // Shift extends the selection, which stays on the side where it began.
  if (ev.shiftKey) return;
  const quoted = ev.target.closest(".pvexcerpt");
  const code = quoted || (ev.target.closest(".pvdiff") && !ev.target.closest(".pvtrow"));
  const side = code && (quoted ? "quote" : diffSide(ev.target)), page = document.documentElement.dataset;
  // A right click never narrows the selection, so what Select All took stays whole for Copy.
  if (code && (!ev.button || side === page.diffSide)) page.diffSide = side;
  else delete page.diffSide;
});
for (const type of ["pointerup", "pointercancel"]) document.addEventListener(type, () => { PRESSING = false; });
// Select All may select anything, whatever was clicked before.
document.addEventListener("selectstart", () => {
  if (!PRESSING) delete document.documentElement.dataset.diffSide;
});

/* How many comments sit on file `f`, the pending ones too, as an icon and a count. */
function fileTalk(f, cls = "") {
  const n = fileThreads(PR_FILES.number, f.path).reduce((sum, t) => sum + t.comments.length, 0);
  return n ? `<span class="pvtalk${cls ? " " + cls : ""}" title="${n} ${n === 1 ? "comment" : "comments"}">${pvIcon(PV_GLYPH.comment)}${n}</span>` : "";
}
const fileMatches = f => !FILES_UI.filter.trim() || f.path.toLowerCase().includes(FILES_UI.filter.trim().toLowerCase());

/* A file's path with its folders dimmed, and the path it was renamed from. */
function filePath(f) {
  const dir = f.path.slice(0, f.path.lastIndexOf("/") + 1);
  return `<span class="pvfpath" title="${esc(f.path)}"><span>${esc(dir)}</span>${esc(f.path.slice(dir.length))}</span>`
    + (f.previous ? `<span class="t-faint" title="Renamed from ${esc(f.previous)}">← ${esc(f.previous)}</span>` : "");
}

function fileCard(f, budget) {
  const folded = FILES_UI.fold.has(f.path);
  let body = "";
  if (!folded) {
    const split = FILES_UI.mode === "split";
    body = showsPreview(f) ? previewBody(f) + loneComments(PR_FILES.number, f.path)
      : !f.rows
      ? `<div class="pvfnote">${fileNote(f)} ${filesOnGitHub()}</div>${loneComments(PR_FILES.number, f.path)}`
      : bigDiff(f) && !FILES_UI.shown.has(f.path)
        ? `<div class="pvfnote">A large diff${f.rows.length > FILES_BIG ? ` of ${f.rows.length} lines` : ""}. <button class="rbtn tiny" data-pvf="show" data-path="${esc(f.path)}">Show it</button></div>`
        : diffTable(f, split, fileNotes(f, split), budget);
  }
  return `<section class="pvfile${folded ? " folded" : ""}" data-file="${esc(f.path)}"${fileMatches(f) ? "" : " hidden"}>
    <header class="pvfh"><button class="pvfold" data-pvf="fold" data-path="${esc(f.path)}" title="${folded ? "Show" : "Hide"} the diff">${pvIcon(FILE_ICONS.chev)}</button>
      ${filePath(f)}
      ${fileStat(f)}<span class="sp"></span>${fileTalk(f, "big")}${folded ? "" : previewTools(f)}
      <label class="pvviewed"><input type="checkbox" data-pvf="viewed" data-path="${esc(f.path)}"${f.viewed ? " checked" : ""}${PR_FILES.old ? " disabled" : ""}>Viewed</label></header>
    ${body}</section>`;
}

function fileTreeHTML(files) {
  const shown = files.filter(fileMatches);
  if (!shown.length) return `<div class="t-mut">No file matches “${esc(FILES_UI.filter)}”.</div>`;
  return fileTreeRows(shown, {
    isClosed: path => FILES_UI.closed.has(path), filtered: !!FILES_UI.filter.trim(),
    dirAttrs: path => `data-pvf="dir" data-path="${esc(path)}"`,
    fileRow: (f, depth) => `<button class="pvtr file${f.viewed ? " viewed" : ""}${FILES_UI.active === f.path ? " on" : ""}" style="--d:${depth}"
        data-pvf="goto" data-path="${esc(f.path)}" title="${esc(f.path)}">${pvIcon(f.viewed ? FILE_ICONS.check : FILE_ICONS.file)}
        <span class="nm">${esc(f.path.split("/").pop())}</span>${fileTalk(f)}<span class="pvtstat">${fileTreeStat(f)}</span></button>`,
  });
}

// The diff and session outputs share folder layout, with independent controls and state.
function fileTreeRows(shown, { isClosed, filtered, dirAttrs, fileRow }) {
  const root = { dirs: new Map(), files: [] };
  for (const f of shown) {
    let at = root;
    for (const d of f.path.split("/").slice(0, -1)) {
      if (!at.dirs.has(d)) at.dirs.set(d, { dirs: new Map(), files: [] });
      at = at.dirs.get(d);
    }
    at.files.push(f);
  }
  // Folders that hold only one other folder share a row, as on GitHub.
  const dirRow = (name, sub, depth, parent) => {
    let up = "";
    while (!sub.files.length && sub.dirs.size === 1) {
      up += `${name}/`;
      [[name, sub]] = sub.dirs;
    }
    const path = parent + up + name;
    // A filter shows every match, so every folder stays open and its button is disabled.
    const open = filtered || !isClosed(path);
    return `<button class="pvtr dir${open ? " open" : ""}" style="--d:${depth}" ${dirAttrs(path)} title="${esc(path)}"
      aria-expanded="${open}"${filtered ? " disabled" : ""}>${pvIcon(FILE_ICONS.chev)}${pvIcon(FILE_ICONS.folder)}<span class="nm">${
      up ? `<span class="up">${esc(up.slice(0, -1))}</span><span class="leaf">/${esc(name)}</span>` : `<span class="leaf">${esc(name)}</span>`
    }</span></button>${open ? walk(sub, depth + 1, `${path}/`) : ""}`;
  };
  const walk = (nd, depth, parent) => [...nd.dirs].map(([name, sub]) => dirRow(name, sub, depth, parent)).join("")
    + nd.files.map(f => fileRow(f, depth)).join("");
  return walk(root, 0, "");
}

function filesTopHTML(files) {
  const pr = viewPull(PRVIEW) || {};
  const seen = files.filter(f => f.viewed).length;
  const local = headsDiffer(pr);
  const head = PR_FILES.head ? PR_FILES.head.slice(0, 7) : "";
  return `<button class="rbtn pvtreebtn${FILES_UI.tree ? " on" : ""}" data-pvf="tree" title="${FILES_UI.tree ? "Hide" : "Show"} the file tree">${pvIcon(FILE_ICONS.tree)}</button>
    <span class="t-mut">Changes from all commits${head ? ` on <span class="pvsha mono">${esc(head)}</span>` : ""}</span>
    ${local ? `<span class="t-faint">${esc(pr.local_head.sha.slice(0, 7))} in the worktree differs from GitHub, so this diff may not match it.</span>` : ""}
    ${PR_FILES.old ? `<span class="t-warn">This diff is out of date.${PR_FILES.loading ? " Reading the new one…" : ""}</span>` : ""}
    ${PR_FILES.error ? `<span class="t-warn">Could not refresh: ${esc(PR_FILES.error)}</span>` : ""}
    <span class="sp"></span>
    <span class="pvprog" title="Files you marked as viewed on GitHub"><i><b style="width:${files.length ? 100 * seen / files.length : 0}%"></b></i>${seen} of ${files.length} files viewed</span>
    <span class="pvseg"><button class="rbtn tiny" data-pvf="mode" data-mode="unified" aria-pressed="${FILES_UI.mode === "unified"}">Unified</button>
      <button class="rbtn tiny" data-pvf="mode" data-mode="split" aria-pressed="${FILES_UI.mode === "split"}">Split</button></span>
    ${reviewButton(PR_FILES.number)}`;
}

/* Draws the tab while it shows. `full` redraws the diffs and the tree too, keeping
   their scroll. */
function renderPRFiles(full = false) {
  const pane = el("pv-files");
  if (!pane || PR_TAB !== "files") return;
  // While the PR details load, `PR_FILES` can still hold the one viewed before.
  const mine = PR_FILES && PR_FILES.number === String(PRVIEW);
  if (!mine || (PR_FILES.loading && !PR_FILES.files)) {
    pane.innerHTML = `<div class="pvnarrow">${mine || viewPull(PRVIEW) || viewPending() ? waitBlock("Reading the files from GitHub")
      : viewMissing()}</div>`;
    return;
  }
  const files = PR_FILES.files;
  if (!files || !files.length) {
    pane.innerHTML = `<div class="pvnarrow"><div class="empty">${esc(PR_FILES.error || "This pull request changes no files.")}</div></div>`;
    return;
  }
  const diffs = pane.querySelector(".pvdiffs");
  // A new or changed review thread redraws the diffs it sits in.
  const threads = unsigned(JSON.stringify(files.map(f => fileThreads(PR_FILES.number, f.path))));
  if (!full && diffs && pane.dataset.threads === threads) {
    const top = pane.querySelector(".pvftop");
    const html = filesTopHTML(files);
    // Left alone while unchanged, so a poll never takes the focus or a click from its buttons.
    if (top.dataset.html !== html) {
      top.innerHTML = html;
      top.dataset.html = html;
    }
    return;
  }
  pane.dataset.threads = threads;
  const caret = heldCaret();
  const keep = diffs ? diffs.scrollTop : 0;
  const list = pane.querySelector(".pvtreelist");
  const keepTree = list ? list.scrollTop : 0;
  const filter = pane.querySelector("[data-pvf-filter]");
  const typing = filter && document.activeElement === filter;
  const budget = { left: WORD_DIFF_BUDGET };
  keepPreviews(pane, () => writeTexts(pane, `<div class="pvfiles">
    <div class="pvftop">${filesTopHTML(files)}</div>
    <div id="pv-reviewpop">${reviewPopHTML(PR_FILES.number)}</div>
    <div class="pvfgrid${FILES_UI.tree ? "" : " notree"}">
      ${FILES_UI.tree ? `<nav class="pvtree"><label class="pvfilter">${pvIcon(FILE_ICONS.search)}
        <input data-pvf-filter placeholder="Filter files…" value="${esc(FILES_UI.filter)}"></label>
        <div class="pvtreelist">${fileTreeHTML(files)}</div></nav>` : ""}
      <div class="pvdiffs">${files.map(f => fileCard(f, budget)).join("")}${strayComments(files)}</div>
    </div></div>`));
  const fresh = pane.querySelector(".pvdiffs");
  if (fresh) {
    fresh.scrollTop = keep;
    fresh.addEventListener("scroll", trackActiveFile, { passive: true });
  }
  const tree = pane.querySelector(".pvtreelist");
  if (tree) tree.scrollTop = keepTree;
  const input = typing && pane.querySelector("[data-pvf-filter]");
  if (input) {
    input.focus();
    input.setSelectionRange(input.value.length, input.value.length);
  }
  putCaret(caret);
  trackActiveFile();
}

/* The tree marks the file at the top of the diff column. */
function trackActiveFile() {
  const pane = el("pv-files");
  const diffs = pane && pane.querySelector(".pvdiffs");
  if (!diffs) return;
  let cur = null;
  for (const sec of diffs.querySelectorAll(".pvfile:not([hidden])")) {
    if (sec.offsetTop - diffs.offsetTop - diffs.scrollTop <= 24) cur = sec.dataset.file;
  }
  const first = diffs.querySelector(".pvfile:not([hidden])");
  FILES_UI.active = cur || (first ? first.dataset.file : null);
  for (const b of pane.querySelectorAll(".pvtr.file")) b.classList.toggle("on", b.dataset.path === FILES_UI.active);
}

/* Where the card of `path` sits in the diff column, or null while it is not drawn. */
function fileSpot(path) {
  const pane = el("pv-files");
  const diffs = pane && pane.querySelector(".pvdiffs");
  const sec = diffs && [...diffs.querySelectorAll(".pvfile")].find(s => s.dataset.file === path);
  return sec ? { diffs, top: sec.offsetTop - diffs.offsetTop, height: sec.offsetHeight } : null;
}

function scrollToFile(path) {
  const spot = fileSpot(path);
  if (spot) spot.diffs.scrollTop = spot.top;
  trackActiveFile();
}

/* Redraws after the reader folded or unfolded `path`. Folding a file they are scrolled
   inside goes to its header, since the old scroll would now land in a later file. */
function redrawFold(path) {
  const spot = fileSpot(path);
  const inside = spot && spot.top < spot.diffs.scrollTop && spot.diffs.scrollTop < spot.top + spot.height;
  renderPRFiles(true);
  if (inside && FILES_UI.fold.has(path)) scrollToFile(path);
}

/* Ticks or unticks a file on GitHub. The page changes at once and goes back to the last
   state GitHub accepted if it refuses. */
async function setFileViewed(path, viewed) {
  // Looked up each time, since a read that ends meanwhile replaces the file objects.
  const find = () => PR_FILES && PR_FILES.files && PR_FILES.files.find(x => x.path === path);
  if (!find()) return;
  const number = PR_FILES.number;
  const key = tickKey(number, path);
  const last = VIEWED_TICKS.get(key);
  const before = last && last.settled === Infinity ? last.accepted : find().viewed;
  const tick = { on: viewed, settled: Infinity, accepted: null };
  VIEWED_TICKS.set(key, tick);
  const apply = on => {
    const f = find();
    if (f) f.viewed = on;
    if (on) FILES_UI.fold.add(path);
    else FILES_UI.fold.delete(path);
    redrawFold(path);
  };
  apply(viewed);
  if (FIXTURE) return;
  const post = async () => {
    // Waits for the file's previous POST, since two at once can reach GitHub in either order.
    const held = await before;
    try {
      const res = await fetchWithin(
        `${API}pr/viewed`,
        {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ pr: number, path, viewed }),
        },
        PR_FILES_TIMEOUT_MS,
      );
      const body = await res.json().catch(() => ({}));
      if (!res.ok) throw new Error(body.error || `GitHub refused (${res.status})`);
      return viewed;
    } catch (err) {
      // A newer tick of this file decides what shows.
      if (VIEWED_TICKS.get(key) === tick) {
        tick.on = held;
        if (PR_FILES && PR_FILES.number === number) apply(held);
        else for (const f of FILES_HELD.get(number)?.files || []) if (f.path === path) f.viewed = held;
      }
      toast(String(err.message || err), null, true);
      return held;
    } finally {
      tick.settled = ++FILES_CLOCK;
    }
  };
  tick.accepted = post();
  await tick.accepted;
}

function wireFilesPane(pane) {
  pane.addEventListener("click", ev => {
    if (reviewClick(ev)) return;
    const b = ev.target.closest("[data-pvf], [data-expand]");
    if (!b || b.dataset.pvf === "viewed") return;
    const path = b.dataset.path;
    if (b.dataset.expand) {
      expandDiff(b, () => PR_FILES?.files?.find(f => f.path === path), () => renderPRFiles(true));
      return;
    }
    const act = b.dataset.pvf;
    if (act === "fold") {
      if (FILES_UI.fold.has(path)) FILES_UI.fold.delete(path);
      else FILES_UI.fold.add(path);
      redrawFold(path);
    } else if (act === "show") {
      FILES_UI.shown.add(path);
      renderPRFiles(true);
    } else if (act === "picture") {
      openChangedPicture(b.closest(".pvfile").dataset.file, b.dataset.side);
    } else if (act === "side") {
      flipPreview(b.closest(".pvfile"), path, b.dataset.to);
    } else if (act === "code") {
      if (b.dataset.to === "code") FILES_UI.code.add(path);
      else FILES_UI.code.delete(path);
      renderPRFiles(true);
    } else if (act === "mode") {
      FILES_UI.mode = b.dataset.mode;
      renderPRFiles(true);
    } else if (act === "tree") {
      FILES_UI.tree = !FILES_UI.tree;
      renderPRFiles(true);
    } else if (act === "dir") {
      if (FILES_UI.filter.trim()) return;
      if (FILES_UI.closed.has(path)) FILES_UI.closed.delete(path);
      else FILES_UI.closed.add(path);
      redrawTree(pane);
    } else if (act === "goto") {
      FILES_UI.fold.delete(path);
      renderPRFiles(true);
      scrollToFile(path);
    }
  });
  // Neither bubbles, so both are caught on the way down.
  for (const type of ["load", "loadedmetadata"]) pane.addEventListener(type, previewLoaded, true);
  pane.addEventListener("error", previewFailed, true);
  pane.addEventListener("change", ev => {
    taskChange(ev);
    const box = ev.target.closest("[data-pvf=\"viewed\"]");
    if (box) setFileViewed(box.dataset.path, box.checked);
  });
  pane.addEventListener("input", ev => {
    reviewInput(ev);
    if (!ev.target.matches("[data-pvf-filter]")) return;
    FILES_UI.filter = ev.target.value;
    for (const sec of pane.querySelectorAll(".pvfile")) {
      const f = PR_FILES.files.find(x => x.path === sec.dataset.file);
      sec.hidden = !f || !fileMatches(f);
    }
    redrawTree(pane);
  });
}

/* Redraws the tree alone, so the diffs keep their scroll. */
function redrawTree(pane) {
  pane.querySelector(".pvtreelist").innerHTML = fileTreeHTML(PR_FILES.files);
  trackActiveFile();
}
