"use strict";

// ---------------------------------------------------------------------------
// A broken trunk: what is broken, the task cards that fix it and what waits for that
// ---------------------------------------------------------------------------
// The trunk a broken-trunk panel speaks of, as the server names it.
function trunkRedName(p) {
  return ((p || panel("trunk_red")).data || {}).trunk || ((STATE && STATE.project) || {}).trunk || "trunk";
}

/* The open breakages, or null while they cannot be read. */
function trunkClaims() {
  const p = panel("trunk_red");
  return p.present && p.ok ? (p.data || {}).claims || [] : null;
}

const trunkSupervisor = () => (panel("trunk_red").data || {}).supervisor || {};
/* What the board last did about a card that fixes the trunk: its `state`, `step`, `error` and the
   open fix that is `ready`. */
const trunkTask = t => (trunkSupervisor().tasks || {})[t.id] || {};

/* The open breakages a card fixes. */
function claimsOf(t) {
  return (trunkClaims() || []).filter(c => (t.claims || []).includes(String(c.id)));
}

/* Whether a card fixes something that is still broken. While the record cannot be read, every
   unfinished one counts. */
function fixesTrunk(t) {
  return !!(t.claims || []).length && !t.finished_at && (!trunkClaims() || claimsOf(t).length > 0);
}

/* The fix of a card that waits for the reader, or null. A session still at work may merge it itself. */
function readyFix(t) {
  const ready = fixesTrunk(t) && trunkTask(t).ready;
  const pr = ready && !(t.running && !WORK_ATTENTION[t.id]) && !workAsk(t) && prByNumber(ready);
  return pr && (!pr.state || pr.state === "OPEN") ? pr : null;
}

const fixOnPR = pr => ((STATE && STATE.todos) || []).find(t => (readyFix(t) || {}).number === pr.number);

/* The button on a ready fix. It opens the pull request, and merges it there when nothing holds it. */
function fixButton(pr) {
  const held = mergeHolds(pr);
  return `<button class="rbtn tiny go" data-fix="${pr.number}"${held ? ` title="${esc(held)}"` : " data-fix-merge"}>${held ? "Review" : "Merge"} #${pr.number}</button>`;
}

/* Whether a pull request's review stopped because the trunk is broken and still waits for it. */
function heldByTrunk(pr) {
  const cv = (WFLOW[String(pr.number)] || {}).converge || {};
  return cv.stop === "base-broken" && !cv.running && (heldTrunkRedClaims(cv.trunk_red_claims || []) || []).length > 0;
}

/* The pull requests that wait for any of these breakages, by number. */
function heldUpBy(ids) {
  return ((STATE && STATE.pulls) || []).filter(pr => heldByTrunk(pr)
    && heldTrunkRedClaims(WFLOW[String(pr.number)].converge.trunk_red_claims || []).some(id => ids.includes(id)))
    .map(pr => pr.number);
}

const joinWords = words => (words.length < 2 ? words.join("") : `${words.slice(0, -1).join(", ")} and ${words[words.length - 1]}`);

/* Since which change these breakages are there, and what they hold up. */
function trunkCause(claims) {
  const seen = new Set();
  const since = claims.map(c => c.broke).filter(b => b && !seen.has(b.sha) && seen.add(b.sha))
    .map(b => `<span title="${esc(b.subject)}">${b.pr ? `#${b.pr}` : esc(b.sha.slice(0, 9))}, merged ${ageSpan(b.at, "", true)} ago</span>`);
  const held = heldUpBy(claims.map(c => String(c.id)));
  const lines = [since.length && `Broken since ${joinWords(since)}`, held.length && `Holds up ${joinWords(held.map(n => `#${n}`))}`].filter(Boolean);
  return lines.length ? `<div class="wcause">${lines.join("<br>")}</div>` : "";
}

/* What a card that fixes the trunk waits on while no session of it runs, as `workState` answers, or null. */
function trunkTaskState(t) {
  if (!fixesTrunk(t) || t.running || t.session_unknown) return null;
  const { step, next_spawn_at: next, error } = trunkTask(t);
  if (t.parked) return { tone: "ended", word: "Parked", why: "You parked it, so the board does not start it again. Opening it does." };
  if (!(panel("trunk_red").data || {}).lead_enabled) return null;
  if (step === "elsewhere") return { tone: "idle", word: "Another session fixes it", why: "" };
  const wait = next - now();
  return { tone: error ? "warn" : "idle", word: wait > 60 ? `Starts again in ${fmtShort(wait)}` : "Starts shortly", why: error || "" };
}

/* The breakages that no card fixes. */
function looseClaims() {
  const taken = new Set(((STATE && STATE.todos) || []).filter(t => !t.finished_at && !ENDING_WORK.has(t.id)).flatMap(t => t.claims || []));
  return (trunkClaims() || []).filter(c => !taken.has(String(c.id)));
}

/* Where a breakage without a card stands, as a tone and words. */
function looseState(c) {
  const sup = trunkSupervisor();
  if ((sup.elsewhere || {})[c.id]) return ["run", "Another session fixes it"];
  if (!(panel("trunk_red").data || {}).lead_enabled) return ["idle", c.status === "suspected" ? "Maybe broken" : "Broken"];
  // The board saw it and made no card, since the reader removed the one it had.
  return (sup.open || []).includes(String(c.id)) && !sup.error ? ["ended", "You removed its task"] : ["idle", "Gets a task shortly"];
}

function looseCard(c) {
  const targets = (c.targets || []).map(x => x && x.target).filter(Boolean), [tone, word] = looseState(c);
  const name = [c.half, targets[0]].filter(Boolean).join(", ") || String(c.id);
  const fix = prByNumber((trunkSupervisor().elsewhere || {})[c.id]);
  return `<div class="wc claim"><div class="wt"><span class="wname">${esc(name)}${targets.length > 1 ? ` and ${targets.length - 1} more` : ""}</span>`
    + `${c.created_at ? `<span class="age">${ageSpan(c.created_at, "", true)}</span>` : ""}</div>
    <div class="wst"><span class="sdot ${tone}"><i></i>${word}</span></div>
    ${fix ? `<div class="wprs">${workPRBox({ number: fix.number, title: fix.title, state: fix.draft ? "draft" : "open" })}</div>` : ""}${trunkCause([c])}</div>`;
}

/* The Tasks tab's first column while the trunk is broken, or "". `shown` are the cards the search
   leaves, and `searching` hides the breakages that have none. */
function trunkColumn(shown, searching) {
  const cards = shown.filter(fixesTrunk), loose = searching ? [] : looseClaims();
  if (!cards.length && !loose.length) return "";
  return `<section class="wcol fixing" data-col="Fixing"><h3><span>Fixing ${esc(trunkRedName())}</span><span class="c">${cards.length + loose.length}</span></h3>`
    + `<div class="list">${cards.map(workCard).join("")}${loose.map(looseCard).join("")}</div></section>`;
}

/* Whether the trunk works, as a tone and words for the top bar. Null on a board without
   `[trunk_red]`, and before the first answer. */
function trunkState() {
  const p = panel("trunk_red"), claims = trunkClaims();
  if (!p.present || (!claims && !p.error)) return null;
  if (!claims) return { tone: "idle", word: "not known", why: p.error };
  if (!claims.length) return { tone: "ok", word: "works", why: "Nothing is known to be broken." };
  const why = claims.map(c => `${c.id}${c.status === "suspected" ? " (not confirmed)" : ""}`).join(", ");
  const cards = ((STATE && STATE.todos) || []).filter(t => fixesTrunk(t) && !ENDING_WORK.has(t.id));
  const broken = claims.every(c => c.status === "suspected") ? "may be broken" : "broken";
  if (cards.some(t => readyFix(t) || workAsk(t))) return { tone: "warn", word: `${broken}, needs you`, why };
  const { lead_enabled, supervisor } = p.data || {};
  const fixed = cards.some(t => t.running) || Object.keys((supervisor || {}).elsewhere || {}).length
    || (lead_enabled && !(supervisor || {}).error && cards.some(t => !t.parked));
  return { tone: "bad", word: fixed ? `${broken}, being fixed` : broken, why };
}

/* The trunk's name in the top bar with whether it works, or "" when the board does not watch it. A
   click opens the Tasks tab. */
function trunkBadge() {
  const state = trunkState();
  return state ? `<button class="trunkstate" data-trunk title="${esc(state.why)}"><i class="${state.tone}"></i>${esc(trunkRedName())} ${state.word}</button>` : "";
}
