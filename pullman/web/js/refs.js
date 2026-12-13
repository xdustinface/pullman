"use strict";

// ---------------------------------------------------------------------------
// Mentions of GitHub pull requests and issues
// ---------------------------------------------------------------------------
// A mention is drawn as a link with GitHub's status icon, `repo#123`, and the owner when it
// is not the board's own. `markRefs` writes the link while text is drawn, with the status
// known by then. `paintRefs` asks for the rest and updates the icons on screen.

// Each status in words, its colour class and its icon. The icons are GitHub's Octicons, MIT
// licensed: see vendor/LICENSE-octicons.txt.
const REF_STATES = {
  open: ["Open pull request", "t-ok",
    "M1.5 3.25a2.25 2.25 0 1 1 3 2.122v5.256a2.251 2.251 0 1 1-1.5 0V5.372A2.25 2.25 0 0 1 1.5 3.25Zm5.677-.177L9.573.677A.25.25 0 0 1 10 .854V2.5h1A2.5 2.5 0 0 1 13.5 5v5.628a2.251 2.251 0 1 1-1.5 0V5a1 1 0 0 0-1-1h-1v1.646a.25.25 0 0 1-.427.177L7.177 3.427a.25.25 0 0 1 0-.354ZM3.75 2.5a.75.75 0 1 0 0 1.5.75.75 0 0 0 0-1.5Zm0 9.5a.75.75 0 1 0 0 1.5.75.75 0 0 0 0-1.5Zm8.25.75a.75.75 0 1 0 1.5 0 .75.75 0 0 0-1.5 0Z"],
  draft: ["Draft pull request", "t-mut",
    "M3.25 1A2.25 2.25 0 0 1 4 5.372v5.256a2.251 2.251 0 1 1-1.5 0V5.372A2.251 2.251 0 0 1 3.25 1Zm9.5 14a2.25 2.25 0 1 1 0-4.5 2.25 2.25 0 0 1 0 4.5ZM2.5 3.25a.75.75 0 1 0 1.5 0 .75.75 0 0 0-1.5 0ZM3.25 12a.75.75 0 1 0 0 1.5.75.75 0 0 0 0-1.5Zm9.5 0a.75.75 0 1 0 0 1.5.75.75 0 0 0 0-1.5ZM14 7.5a1.25 1.25 0 1 1-2.5 0 1.25 1.25 0 0 1 2.5 0Zm0-4.25a1.25 1.25 0 1 1-2.5 0 1.25 1.25 0 0 1 2.5 0Z"],
  merged: ["Merged pull request", "t-merged",
    "M5.45 5.154A4.25 4.25 0 0 0 9.25 7.5h1.378a2.251 2.251 0 1 1 0 1.5H9.25A5.734 5.734 0 0 1 5 7.123v3.505a2.25 2.25 0 1 1-1.5 0V5.372a2.25 2.25 0 1 1 1.95-.218ZM4.25 13.5a.75.75 0 1 0 0-1.5.75.75 0 0 0 0 1.5Zm8.5-4.5a.75.75 0 1 0 0-1.5.75.75 0 0 0 0 1.5ZM5 3.25a.75.75 0 1 0 0 .005V3.25Z"],
  closed: ["Closed pull request", "t-bad",
    "M3.25 1A2.25 2.25 0 0 1 4 5.372v5.256a2.251 2.251 0 1 1-1.5 0V5.372A2.251 2.251 0 0 1 3.25 1Zm9.5 5.5a.75.75 0 0 1 .75.75v3.378a2.251 2.251 0 1 1-1.5 0V7.25a.75.75 0 0 1 .75-.75Zm-2.03-5.273a.75.75 0 0 1 1.06 0l.97.97.97-.97a.748.748 0 0 1 1.265.332.75.75 0 0 1-.205.729l-.97.97.97.97a.751.751 0 0 1-.018 1.042.751.751 0 0 1-1.042.018l-.97-.97-.97.97a.749.749 0 0 1-1.275-.326.749.749 0 0 1 .215-.734l.97-.97-.97-.97a.75.75 0 0 1 0-1.06ZM2.5 3.25a.75.75 0 1 0 1.5 0 .75.75 0 0 0-1.5 0ZM3.25 12a.75.75 0 1 0 0 1.5.75.75 0 0 0 0-1.5Zm9.5 0a.75.75 0 1 0 0 1.5.75.75 0 0 0 0-1.5Z"],
  issue_open: ["Open issue", "t-ok",
    "M8 9.5a1.5 1.5 0 1 0 0-3 1.5 1.5 0 0 0 0 3ZM8 0a8 8 0 1 1 0 16A8 8 0 0 1 8 0ZM1.5 8a6.5 6.5 0 1 0 13 0 6.5 6.5 0 0 0-13 0Z"],
  issue_completed: ["Issue closed as completed", "t-merged",
    "M11.28 6.78a.75.75 0 0 0-1.06-1.06L7.25 8.69 5.78 7.22a.75.75 0 0 0-1.06 1.06l2 2a.75.75 0 0 0 1.06 0l3.5-3.5ZM16 8A8 8 0 1 1 0 8a8 8 0 0 1 16 0Zm-1.5 0a6.5 6.5 0 1 0-13 0 6.5 6.5 0 0 0 13 0Z"],
  issue_skipped: ["Issue closed as not planned", "t-mut",
    "M8 0a8 8 0 1 1 0 16A8 8 0 0 1 8 0ZM1.5 8a6.5 6.5 0 1 0 13 0 6.5 6.5 0 0 0-13 0Zm9.78-2.22-5.5 5.5a.749.749 0 0 1-1.275-.326.749.749 0 0 1 .215-.734l5.5-5.5a.751.751 0 0 1 1.042.018.751.751 0 0 1 .018 1.042Z"],
};

const REF_NAME = "([a-z0-9][a-z0-9_-]{0,38})/([a-z0-9._-]{1,100})";
const REF_NUMBER = "([1-9]\\d{0,8})";
const REF_URL = `https?://github\\.com/${REF_NAME}/(?:pull|issues)/${REF_NUMBER}`;
const REF_HREF = new RegExp(`^${REF_URL}(?:([/?#].*))?$`, "i");
// A mention in plain text: a GitHub URL, `owner/repo#123` or `#123`, each a word of its own.
// Claude writes a pasted picture as `[Image #1]`, which is none.
const REF_TEXT = new RegExp(
  `(^|[\\s(\\["',])(?:${REF_URL}(/|[/?#][^\\s<>"'\`)\\]]*[\\w/-])?|(?:${REF_NAME}|(?<!\\[Image ))#${REF_NUMBER})(?!\\w)`, "gi");
// A row its author numbered: `3.`, `3)`, `### 3.`, `**3.**` or `| 3 |`.
const REF_ROW = /^[ \t]*(?:(?:#{1,6}|[-*]) )?(?:\|[ \t]*\*{0,2}(\d{1,3})\*{0,2}[ \t]*\||\*{0,2}(\d{1,3})\*{0,2}[.)]\*{0,2}[ \t])/gm;
// Words that make the number after them a reference, and what joins it to the next one.
const REF_NAMED = /\b(?:PRs?|pull requests?|issues?|part of|closes|fixes|resolves)[\s:(]*$/i;
const REF_JOINED = /^(?:[\s,&]|and|or|to)+$/i;

const refBoardRepo = () => ((STATE && STATE.project) || {}).repo || "";
const sameName = (a, b) => a.toLowerCase() === b.toLowerCase();
const refKey = ref => `${ref.owner}/${ref.repo}#${ref.number}`.toLowerCase();

/* `repo#123`, with the owner in front when it is not the board's own. */
function refLabel(ref) {
  const own = sameName(ref.owner, refBoardRepo().split("/")[0]);
  return `${own ? "" : `${ref.owner}/`}${ref.repo}#${ref.number}`;
}

/* What a URL points at inside the pull request or issue, as GitHub words it, or "". */
function refPart(rest) {
  if (/#(issuecomment|discussion_r|event)-?\d/.test(rest)) return " (comment)";
  if (/#pullrequestreview-\d/.test(rest)) return " (review)";
  const page = /^\/(\w+)/.exec(rest);
  return page ? ` (${page[1]})` : "";
}

// The status last read for each reference, by `refKey`, and when. It is null when there is
// none to show, such as for a number GitHub does not know.
const REFS = new Map();

// The pull request a reference names when the board holds it, which is fresher than asking.
function refOnBoard(key) {
  const [repo, number] = key.split("#");
  return sameName(repo, refBoardRepo()) ? prByNumber(number) : null;
}

/* A reference's status: a key of `REF_STATES`, null when there is none to show, or undefined
   until the first answer. */
function refState(key) {
  const pr = refOnBoard(key);
  if (pr) {
    const state = String(pr.state || "OPEN").toLowerCase();
    return state === "open" && pr.draft ? "draft" : state;
  }
  if (!FIXTURE && !feature("github")) return null;
  return (REFS.get(key) || {}).state;
}

// A status as the icon's `data-state`. "pending" keeps the icon's place, so that its arrival
// moves no text, and "none" gives the place up.
const refMark = state => (state === undefined ? "pending" : REF_STATES[state] ? state : "none");

function refIcon(state) {
  const [title, tone, path] = REF_STATES[state] || ["", "", ""];
  return `<svg class="ghicon ${tone}" viewBox="0 0 16 16" data-state="${refMark(state)}"`
    + (title ? ` role="img" aria-label="${title}"><title>${title}</title><path d="${path}"/></svg>` : ` aria-hidden="true"></svg>`);
}

/* A mention's attributes. `rest` is what its URL holds after the number. Only a plain mention
   of the board's own repo gets `data-mention`, which `openMention` opens in the board. */
function refAttrs(ref, rest) {
  const own = !rest.replace(/^\/$/, "") && sameName(`${ref.owner}/${ref.repo}`, refBoardRepo());
  return ` data-ref="${esc(refKey(ref))}"${own ? ` data-mention="${ref.number}"` : ""}`;
}

/* Adds the status icon to a link that leads to a pull request or issue, and writes a bare
   `#123` or URL in its text as the label. Any other words stay as written. */
function markLink(link) {
  const [, attrs, inner] = /^<a\b([^>]*)>([\s\S]*)<\/a>$/.exec(link);
  const href = unesc((/ href="([^"]*)"/.exec(attrs) || ["", ""])[1]);
  const found = REF_HREF.exec(href);
  if (!found) return link;
  const [, owner, repo, number, rest = ""] = found;
  const ref = { owner, repo, number };
  const label = esc(refLabel(ref));
  const text = unesc(inner) === href ? label + refPart(rest)
    : inner.replace(new RegExp(`(^|[\\s(\\[>])(?:(?:[\\w-]+/)?[\\w.-]+)?#${number}(?!\\w)`), `$1${label}`);
  const kept = attrs.replace(/ (?:class|data-mention)="[^"]*"/g, "");
  const cls = (/ class="([^"]*)"/.exec(attrs) || ["", ""])[1];
  return `<a class="ghref${/\s/.test(text) ? "" : " short"}${cls ? ` ${cls}` : ""}"${kept}${refAttrs(ref, rest)}>${refIcon(refState(refKey(ref)))}${text}</a>`;
}

/* Marks the mentions in HTML that GitHub rendered. GitHub has linked each one already, so the
   text between its links stays as it is. */
const markLinks = html => html.replace(/<a\b[^>]*>[\s\S]*?<\/a>/g, link => markLink(link));

/* How far `text` numbers its own rows, counting up from 1. Claude calls row 3 of its list `#3`. */
function numberedRows(text) {
  const rows = new Set(Array.from(String(text || "").matchAll(REF_ROW), m => Number(m[1] || m[2])));
  let last = 0;
  while (rows.has(last + 1)) last += 1;
  return last;
}

/* Links every mention in `html`, as GitHub does: outside code, and a word of its own. `html`
   must be built from `esc`-ed text, so that every `<…>` in it is a tag. A bare `#3` up to
   `rows`, from `numberedRows`, means that row unless the words before it name a reference. */
function markRefs(html, rows = 0) {
  // `&#39;` is an escaped quote, not a mention.
  if (!/(^|[^&])#\d|github\.com\//i.test(html)) return html;
  const board = refBoardRepo().split("/");
  let code = 0, before = "", named = false;
  return html.split(/(<a\b[^>]*>[\s\S]*?<\/a>|<[^>]*>)/).map((part, i) => {
    if (i % 2) {
      if (/^<(code|pre)\b/.test(part)) code += 1;
      else if (/^<\/(code|pre)>/.test(part)) code -= 1;
      before = (before + unesc(part.replace(/<[^>]*>/g, ""))).slice(-40);
      return code || !/^<a\b/.test(part) ? part : markLink(part);
    }
    const text = unesc(part);
    if (code || !part) {
      before = (before + text).slice(-40);
      return part;
    }
    let at = 0, seen = 0, out = "";
    for (const m of text.matchAll(REF_TEXT)) {
      const [all, lead, urlOwner, urlRepo, urlNumber, rest = "", owner = board[0], repo = board[1], number] = m;
      const ref = urlNumber ? { owner: urlOwner, repo: urlRepo, number: urlNumber } : { owner, repo, number };
      const start = m.index + lead.length;
      before = (before + text.slice(seen, start)).slice(-40);
      named = REF_NAMED.test(before) || (named && REF_JOINED.test(before));
      before = "";
      seen = m.index + all.length;
      const isRow = text[start] === "#" && Number(number) <= rows && !named;
      if (!ref.repo || isRow) continue;
      // GitHub sends an issues URL on to the pull request when the number is one.
      const href = urlNumber ? text.slice(start, m.index + all.length)
        : `https://github.com/${ref.owner}/${ref.repo}/issues/${ref.number}`;
      out += `${esc(text.slice(at, start))}<a class="ghref short" href="${esc(href)}" target="_blank" rel="noopener"${refAttrs(ref, rest)}>`
        + `${refIcon(refState(refKey(ref)))}${esc(refLabel(ref) + refPart(rest))}</a>`;
      at = m.index + all.length;
    }
    before = (before + text.slice(seen)).slice(-40);
    return out + esc(text.slice(at));
  }).join("");
}

// How long a status stands before it is asked for again. A merge is final.
const REF_EVERY_MS = 60000;
const refDue = key => {
  const held = REFS.get(key);
  return !held || (held.state !== "merged" && Date.now() - held.at >= REF_EVERY_MS);
};
// The most references one request may name, as the server allows.
const REF_BATCH = 50;
// Longer than the 30 seconds the server gives `gh`.
const REF_TIMEOUT_MS = 40000;
let REF_BUSY = false;

/* Updates the icon of every mention on screen, then asks for the statuses that are missing or
   old. Only the icon is replaced, so a selection in the text survives. Called every second. */
async function paintRefs() {
  if (document.hidden) return;
  const keys = new Set();
  for (const link of document.querySelectorAll("a[data-ref]")) {
    const key = link.dataset.ref;
    const state = refState(key);
    const icon = link.querySelector(".ghicon");
    if (icon && icon.dataset.state !== refMark(state)) icon.outerHTML = refIcon(state);
    keys.add(key);
  }
  if (REF_BUSY || !(FIXTURE || feature("github"))) return;
  const asked = [...keys].filter(key => refDue(key) && !refOnBoard(key)).slice(0, REF_BATCH);
  if (!asked.length) return;
  REF_BUSY = true;
  let states = {};
  try {
    if (FIXTURE) states = FIXTURE_STATE.refs || {};
    else {
      const res = await fetchWithin(`/api/refs?${new URLSearchParams(asked.map(key => ["ref", key]))}`, {}, REF_TIMEOUT_MS);
      if (res.ok) states = (await res.json()).states || {};
    }
  } catch (err) { /* a mention without its status is still a link, and it is asked for again */ }
  finally {
    REF_BUSY = false;
  }
  for (const key of asked) {
    REFS.set(key, { state: key in states ? states[key] : (REFS.get(key) || {}).state ?? null, at: Date.now() });
  }
}
