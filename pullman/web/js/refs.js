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
  open: ["Open pull request", "t-ok", OPEN_PR_PATH],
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
// The letters of Chinese, Japanese and Korean, which put no space around an address. For a regex class.
// `scx` also covers the `ー` that ends many Japanese words.
const CJK = String.raw`\p{scx=Han}\p{scx=Hiragana}\p{scx=Katakana}\p{scx=Hangul}`;
// Matches one character that ends a web address even with no space after it: a full stop, quote or
// bracket of any script. ASCII marks and `’` can occur inside an address, so they are left out.
const URL_END = String.raw`(?![\x00-\x7f’])[\p{Terminal_Punctuation}\p{Quotation_Mark}\p{Ps}\p{Pe}\p{Pi}\p{Pf}…‥—―]`;
// What follows the apostrophe of a possessive, as in "https://example.test/web's". In "Levi's-501" the
// word goes on, and before `…` it may.
const URL_POSSESSIVE = String.raw`s(?![/-]?[\p{L}\p{N}_…])`;
// Matches where a web address with a path ends even with no space after it: at `URL_END`, before a
// second address joined to it, or at a possessive `’s`.
const URL_STOP = String.raw`${URL_END}|[,;]https?://|’${URL_POSSESSIVE}`;
// A Chinese, Japanese or Korean letter right after a Latin letter or a digit. In a host or a
// GitHub URL such a letter starts the words that follow.
const URL_GLUED = String.raw`(?<=[\p{Script=Latin}\p{N}])[${CJK}]`;
// A mention in plain text: a GitHub URL, `owner/repo#123` or `#123`, each a word of its own.
// A URL can also follow Chinese, Japanese or Korean words or punctuation directly.
// Claude writes a pasted picture as `[Image #1]`, which is none. Nor is one cut short with `…`,
// whose number may be incomplete. The scan for the `…` ends at a Chinese, Japanese or Korean
// letter, which is no part of the number, and at the next URL, or many URLs joined by commas would take
// quadratic time.
const REF_TEXT = new RegExp(
  `(^|[\\s(\\["',]|(?<=${URL_END}|[${CJK}])(?=https?://))(?:${REF_URL}(?!\\d)(?!(?:(?!https?://)[^\\s<>"'\`)\\]${CJK}])*…)(/|[/?#](?:(?!${URL_STOP}|${URL_GLUED})[^\\s<>"'\`)\\]])*[\\w/-])?|(?:${REF_NAME}|(?<!\\[Image ))#${REF_NUMBER})(?![\\w…])`, "giu");
// A row its author numbered: `3.`, `3)`, `### 3.`, `**3.**` or `| 3 |`.
const REF_ROW = /^[ \t]*(?:(?:#{1,6}|[-*]) )?(?:\|[ \t]*\*{0,2}(\d{1,3})\*{0,2}[ \t]*\||\*{0,2}(\d{1,3})\*{0,2}[.)]\*{0,2}[ \t])/gm;
// Words that make the number after them a reference, and what joins it to the next one.
const REF_NAMED = /\b(?:PRs?|pull requests?|issues?|part of|closes|fixes|resolves)[\s:(]*$/i;
const REF_JOINED = /^(?:[\s,&]|and|or|to)+$/i;

const refBoardRepo = () => ((STATE && STATE.project) || {}).repo || "";
// Whether the page asks GitHub for statuses and popups.
const readsRefs = () => FIXTURE || feature("github");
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

/* Records a status the board knows from elsewhere, unless one was read already. GitHub is still
   asked when it is due, and a merge is final. */
function knowRef(key, state) {
  if (!REFS.has(key)) REFS.set(key, { state, at: 0 });
}

// The pull request a reference names when the board holds it, which is fresher than asking.
function refOnBoard(key) {
  const [repo, number] = key.split("#");
  return sameName(repo, refBoardRepo()) ? prByNumber(number) : null;
}

// A pull request the board holds, as a key of `REF_STATES`.
function pullState(pr) {
  const state = String(pr.state || "OPEN").toLowerCase();
  return state === "open" && pr.draft ? "draft" : state;
}

/* A reference's status: a key of `REF_STATES`, null when there is none to show, or undefined
   until the first answer. */
function refState(key) {
  const pr = refOnBoard(key);
  if (pr) return pullState(pr);
  if (!readsRefs()) return null;
  return (REFS.get(key) || {}).state;
}

// A status as the icon's `data-state`. "pending" keeps the icon's place, so that its arrival
// moves no text, and "none" gives the place up.
const refMark = state => (state === undefined ? "pending" : REF_STATES[state] ? state : "none");

function refIcon(state) {
  const [title, tone, path] = REF_STATES[state] || ["", "", ""];
  return `<svg class="ghicon ${tone}" viewBox="0 0 16 16" data-state="${refMark(state)}"`
    + (title ? ` role="img" aria-label="${title}"><path d="${path}"/></svg>` : ` aria-hidden="true"></svg>`);
}

// The block's colour for each status, GitHub's: green open, purple merged, red closed.
const REF_TONES = { open: "ok", issue_open: "ok", merged: "merged", issue_completed: "merged", closed: "bad" };

/* A status as a solid block with its icon and word, such as "Open" or "Merged", or nothing without one. */
function refChip(state) {
  if (!REF_STATES[state]) return "";
  const word = REF_STATES[state][0].replace(/ (pull request|issue)$/, "").replace(/^Issue closed/, "Closed");
  return `<span class="stblock ${REF_TONES[state] || ""}">${refIcon(state)}${word}</span>`;
}

/* A mention's attributes. `rest` is what its URL holds after the number. A plain mention of the
   board's own repo and a link to a review thread there get `data-mention`, which `openMention`
   opens in the board. */
function refAttrs(ref, rest) {
  const own = /^\/?(#discussion_r\d+)?$/.test(rest) && sameName(`${ref.owner}/${ref.repo}`, refBoardRepo());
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

// Only text with a known repository (e.g. a GitHub comment) can resolve a bare number.
// A conversation can span repositories, even when the board holds a PR with that number.
const boardRefs = text => ({ repo: refBoardRepo(), rows: numberedRows(text) });

/* Links every mention in `html`, as GitHub does: outside code, and a word of its own. `html`
   must be built from `esc`-ed text, so that every `<…>` in it is a tag. A bare `#3` up to
   `rows`, from `numberedRows`, means that row unless the words before it name a reference. */
function markRefs(html, { repo: defaultRepo = "", rows = 0 } = {}) {
  // `&#39;` is an escaped quote, not a mention.
  if (!/(^|[^&])#\d|github\.com\//i.test(html)) return html;
  const board = defaultRepo.split("/");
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
  settleRefCard();
  const keys = new Set();
  for (const link of document.querySelectorAll("a[data-ref]")) {
    const key = link.dataset.ref;
    const state = refState(key);
    const icon = link.querySelector(".ghicon");
    if (icon && icon.dataset.state !== refMark(state)) icon.outerHTML = refIcon(state);
    keys.add(key);
  }
  if (REF_BUSY || !readsRefs()) return;
  const asked = [...keys].filter(key => refDue(key) && !refOnBoard(key)).slice(0, REF_BATCH);
  if (!asked.length) return;
  REF_BUSY = true;
  let states = {};
  try {
    if (FIXTURE) states = FIXTURE_STATE.refs || {};
    else {
      const res = await fetchWithin(`${API}refs?${new URLSearchParams(asked.map(key => ["ref", key]))}`, {}, REF_TIMEOUT_MS);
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

// --- the popup on a mention ----------------------------------------------------------------
// Resting on a mention, or reaching it with the keyboard, shows what it is about. The popup
// sits outside every part of the page that redraws, and is asked for only once it opens.

// Long enough that a pointer crossing the text opens nothing, and asks GitHub for nothing.
const REF_CARD_OPEN_MS = 300;
// Long enough to move from the mention into the popup.
const REF_CARD_CLOSE_MS = 180;
// What was last read for each reference, by `refKey`: `{ card, at, asking, failed }`.
const REF_CARDS = new Map();
// The mention the popup is open on, where that was on screen, and the timer of the next change.
// `next` is the mention the timer is about to open, as `{ key, x, y }`. `dismissed` is the key
// of a mention that stays closed until the pointer leaves it. `closing` is whether the timer
// is about to close the popup. `focused` is the mention the keyboard asked the popup for.
const REF_POP = { key: null, link: null, at: null, timer: 0, next: null, dismissed: null, closing: false, focused: null };

/* The strip across the popup's top: whether an open pull request the board holds is ready for the
   reader, or what it waits on. */
function standingStrip(pr) {
  const { tone, word, detail, at } = prStanding(pr);
  return `<div class="stand t-${tone}"><span class="w">${stepIcon(tone)}<b>${esc(word)}</b></span>`
    + `${at ? ageSpan(at, "", true) : ""}${detail ? `<p>${detail}</p>` : ""}</div>`;
}

/* The popup's content for `key`. `card` is what `/api/ref` answered, or null before it has. */
function refCardHTML(key, card, failed) {
  const pr = refOnBoard(key);
  const state = refState(key) || (card && card.state);
  const strip = pr && (state === "open" || state === "draft") ? standingStrip(pr) : "";
  if (!card) return strip + (failed ? `<p class="t-mut">GitHub did not answer.</p>` : waitLine("Asking GitHub"));
  const [owner, repo] = card.repo.split("/");
  const checks = state === "open" || state === "draft" ? (pr && pr.check_list) || card.check_list || [] : [];
  const counts = checkCounts(checks);
  const foot = [
    card.author ? `${pvAvatar(card.author, card.bot, "xs")}${pvWho(card)}` : "",
    card.at == null ? "" : `${esc(card.event)} ${ageSpan(card.at, "", true)} ago`,
    card.additions == null ? "" : diffStat(card),
    counts.failed ? `<span class="t-bad">${counts.failed} failing</span>`
      : checks.length ? `${checks.filter(checkDone).length}/${checks.length} checks` : "",
    card.comments ? `${card.comments} comment${card.comments === 1 ? "" : "s"}` : "",
  ].filter(Boolean).map(part => `<span>${part}</span>`).join("");
  const branches = card.head && card.base
    ? `<div class="mono rbranch"><bdi>${esc(card.head)}</bdi> → <bdi>${esc(card.base)}</bdi></div>` : "";
  // Someone else wrote these texts, so `dir` keeps one that reads right to left to itself.
  return `${strip}<div class="top">${refIcon(state)}<span>${REF_STATES[state] ? REF_STATES[state][0] : ""}</span>
      <span class="name">${esc(refLabel({ owner, repo, number: key.split("#")[1] }))}</span></div>
    <b dir="auto">${esc(card.title).replace(/`([^`]+)`/g, "<code>$1</code>")}</b>
    ${branches}
    ${card.opening ? `<p dir="auto">${card.opening}</p>` : ""}
    <div class="foot">${foot}${(card.labels || []).map(l => `<bdi class="chip">${esc(l)}</bdi>`).join("")}</div>`;
}

/* Draws the popup above its mention, or below when there is no room. */
function drawRefCard() {
  const pop = el("refcard");
  const { card, failed } = REF_CARDS.get(REF_POP.key) || {};
  pop.innerHTML = refCardHTML(REF_POP.key, card, failed);
  pop.hidden = false;
  const at = REF_POP.at, size = pop.getBoundingClientRect(), gap = 7;
  const above = at.top - gap - size.height > 8;
  pop.classList.toggle("below", !above);
  pop.style.left = `${Math.max(10, Math.min(at.left - 12, innerWidth - size.width - 10))}px`;
  pop.style.top = `${above ? at.top - gap - size.height : at.bottom + gap}px`;
}

/* Reads what the popup shows, unless it was read lately or is being read. */
async function readRefCard(key) {
  const held = REF_CARDS.get(key) || {};
  if (held.asking || (held.card && Date.now() - held.at < REF_EVERY_MS)) return;
  REF_CARDS.set(key, { ...held, asking: true, failed: false });
  let card;
  try {
    if (FIXTURE) card = (FIXTURE_STATE.ref_cards || {})[key];
    else {
      const res = await fetchWithin(`${API}ref?${new URLSearchParams({ ref: key })}`, {}, REF_TIMEOUT_MS);
      if (res.ok) card = (await res.json()).card;
    }
  } catch (err) { /* the popup says so, and the next hover asks again */ }
  keepAvatars(card);
  REF_CARDS.set(key, card ? { card, at: Date.now() } : { card: held.card, at: 0, failed: card === undefined });
  // A null card is one GitHub hides. The icon follows either answer.
  if (card !== undefined) REFS.set(key, { state: card && card.state, at: Date.now() });
  if (REF_POP.key !== key) return;
  if (card === null) hideRefCard();
  else drawRefCard();
}

// A link that wraps has a box per line, and the popup sits at the first.
const refLinkBox = link => link.getClientRects()[0] || link.getBoundingClientRect();

function showRefCard(link) {
  const key = link.dataset.ref, { focused } = REF_POP;
  hideRefCard();
  Object.assign(REF_POP, { key, link, at: refLinkBox(link), focused });
  link.setAttribute("aria-describedby", "refcard");
  const reading = readRefCard(key);
  if (REF_POP.key === key) drawRefCard();
  return reading;
}

function stopRefTimer() {
  clearTimeout(REF_POP.timer);
  REF_POP.next = null;
  REF_POP.closing = false;
}

function hideRefCard() {
  stopRefTimer();
  if (REF_POP.link) REF_POP.link.removeAttribute("aria-describedby");
  Object.assign(REF_POP, { key: null, link: null, at: null, focused: null });
  el("refcard").hidden = true;
}

/* Escape closes the popup before anything else. Whether it did. */
function refCardEscape() {
  if (!REF_POP.key) return false;
  REF_POP.dismissed = REF_POP.key;
  hideRefCard();
  return true;
}

// The mention `target` is in, when there is something to show for it.
function refCardLink(target) {
  const link = target && target.closest && target.closest("a[data-ref]");
  return link && readsRefs() && refState(link.dataset.ref) !== null ? link : null;
}

/* The mention of `key` at a point on screen. A redraw replaces the link under a pointer that
   has not moved. */
function refLinkAt(key, x, y) {
  const link = refCardLink(document.elementFromPoint(x, y));
  return link && link.dataset.ref === key ? link : null;
}

/* Opens the popup on `link` once the pointer or the focus has stayed on it. A redraw under a
   resting pointer does not start the wait again, or steady redraws would never let it end. */
function awaitRefCard(link, x, y) {
  const key = link.dataset.ref, next = REF_POP.next;
  if (next && next.key === key && next.x === x && next.y === y) return;
  stopRefTimer();
  if (link === REF_POP.link) return;
  REF_POP.next = { key, x, y };
  REF_POP.timer = setTimeout(() => {
    REF_POP.next = null;
    const now = link.isConnected ? link : refLinkAt(key, x, y);
    if (now) showRefCard(now);
  }, REF_CARD_OPEN_MS);
}

/* Keeps the popup on its mention through a redraw, and closes it when the mention has gone or
   moved. A popup the pointer is in stays. */
function settleRefCard() {
  const { key, link, at } = REF_POP;
  if (!key || el("refcard").matches(":hover")) return;
  const now = link.isConnected ? link : refLinkAt(key, at.left + at.width / 2, at.top + at.height / 2);
  const box = now && refLinkBox(now);
  if (!box || Math.abs(box.top - at.top) > 2 || Math.abs(box.left - at.left) > 2) hideRefCard();
  else REF_POP.link = now;
}

/* Drops a pending open, or closes the popup shortly, once the pointer is off the mention. */
function leaveRefCard() {
  // Tabbing can scroll the page under a resting pointer, which looks like leaving.
  if (REF_POP.focused && REF_POP.focused === document.activeElement) return;
  // Steady redraws under a resting pointer would otherwise keep putting the close off.
  if (REF_POP.closing) return;
  stopRefTimer();
  if (!REF_POP.key) return;
  REF_POP.closing = true;
  REF_POP.timer = setTimeout(hideRefCard, REF_CARD_CLOSE_MS);
}

document.addEventListener("mouseover", ev => {
  if (el("refcard").contains(ev.target)) { stopRefTimer(); return; }
  settleRefCard();
  const link = refCardLink(ev.target);
  // A redraw under a resting pointer fires this too, for the link that replaced the old one.
  if (!link || link.dataset.ref !== REF_POP.dismissed) REF_POP.dismissed = null;
  if (link && !REF_POP.dismissed) {
    if (link !== REF_POP.focused) REF_POP.focused = null;
    awaitRefCard(link, ev.clientX, ev.clientY);
    return;
  }
  leaveRefCard();
});
// No `mouseover` follows when the pointer goes straight out of the window.
document.documentElement.addEventListener("mouseleave", leaveRefCard);
document.addEventListener("focusin", ev => {
  const link = refCardLink(ev.target);
  // A click focuses the link too, and is about to open it.
  if (!link || !link.matches(":focus-visible")) return;
  awaitRefCard(link, -1, -1);
  REF_POP.focused = link;
});
document.addEventListener("focusout", ev => { if (refCardLink(ev.target)) hideRefCard(); });
// Captured, since a handler further down may stop the event.
for (const type of ["mousedown", "click"]) {
  document.addEventListener(type, ev => {
    if (el("refcard").contains(ev.target)) return;
    const link = refCardLink(ev.target);
    if (link) REF_POP.dismissed = link.dataset.ref;
    hideRefCard();
  }, true);
}
document.addEventListener("scroll", settleRefCard, true);
