"use strict";

// ---------------------------------------------------------------------------
// Merge queue
// ---------------------------------------------------------------------------
/* What the merge queue's "Cards show" offers, by what it belongs to: each part's words, and
   whether it is on until the reader says otherwise. */
const QUEUE_PARTS = {
  "Pull request": {
    branch: ["Branch", true],
    size: ["Lines changed", true],
    labels: ["Labels", true],
  },
  "Work session": {
    model: ["Model", true],
    title: ["Its title", true],
    prompt: ["Your prompt", true],
    said: ["What the agent said last", false],
    started: ["When it started", false],
    turns: ["Your messages", false],
    context: ["Conversation size", false],
  },
};
const queueShown = () => (boardSetting("queue_view") || { show: {} }).show;
const queueShows = part => queueShown()[part] ?? Object.assign({}, ...Object.values(QUEUE_PARTS))[part][1];
const showInQueue = part => setBoardSetting("queue_view", { show: { ...queueShown(), [part]: !queueShows(part) } }, renderMergeQueue, { quiet: true });

function shortPath(p) {
  if (!p) return "";
  const parts = String(p).split("/");
  return parts[parts.length - 1] || p;
}
function shortKey(k) {
  const s = String(k || "");
  return s.length > 14 ? s.slice(0, 6) + "…" + s.slice(-4) : s;
}

/* Which branch the pull request lands in. Only a stacked base is coloured, since
   merging it does not land on the trunk. */
function baseChip(pr) {
  if (!pr.base) return "";
  const stacked = !isTrunk(pr.base);
  return `<span class="basechip${stacked ? " stacked" : ""}" title="Merges into ${esc(pr.base)}">→ ${esc(pr.base)}</span>`;
}

/* Who opened the pull request. Named only while more than one person has one open,
   since on a one-author board it would repeat the same login on every card. */
function authorMark(pr) {
  if (!SHOW_AUTHORS || !pr.author) return "";
  return `<span class="prauthor" title="Opened by ${esc(pr.author)}">· ${esc(pr.author)}</span>`;
}

/* Whether the viewer may change a pull request's draft state. GitHub lets its author and
   anyone with write access do so. */
function canStage(pr) {
  const { viewer, can_write } = STATE.project || {};
  return !!can_write || (!!viewer && pr.author === viewer);
}

/* The button that marks a draft ready for review, or converts any other open pull request
   to a draft. Empty where the viewer may do neither. */
function stageButton(pr, cls) {
  const state = pullState(pr);
  if (!["open", "draft"].includes(state) || !canStage(pr)) return "";
  return state === "draft"
    ? `<button class="${cls}" data-pr-ready="${pr.number}" title="Mark it ready for review on GitHub">Mark ready</button>`
    : `<button class="${cls}" data-pr-draft="${pr.number}" title="Convert it to a draft on GitHub">To draft</button>`;
}

// Presses on Hand over and Take back, and drops, that the board has not confirmed yet.
const HAND_PENDING = new Map();

/* The pull requests the coordinator works on, as strings. */
function coordinatedPRs() {
  return withPending(HAND_PENDING, ((STATE && STATE.coordinated) || []).map(String));
}

/* Whether the operator took this pull request back, rather than it starting outside the
   coordinator's scope. */
function takenBack(pr) {
  return pr.handed === false || (HAND_PENDING.get(String(pr.number)) || {}).choice === false;
}

/* Whether the reader can hand this pull request over or take it back. The coordinator works
   in the branch's worktree and only on what targets the trunk, so it never takes one without
   a worktree or a stacked one. */
function canHand(pr) {
  return feature("coordinator") && !!pr && !!pr.worktree && !isStacked(pr) && (!pr.state || pr.state === "OPEN")
    && (STATE.pulls || []).some(p => p.number === pr.number);
}

/* The words and the hint on the button that moves a pull request to the other column. */
function handWords(pr) {
  return coordinatedPRs().has(String(pr.number))
    ? { label: "Take back", hint: "Move it to WIP, where the coordinator leaves it alone" }
    : { label: "Hand over", hint: "Move it to Coordinated. The coordinator rebases and converges it from its next pass on" };
}

function handButton(pr) {
  if (!canHand(pr)) return "";
  const { label, hint } = handWords(pr);
  return `<button class="rbtn tiny handbtn" data-pr-hand="${pr.number}" title="${hint}">${label}</button>`;
}

/* A branch that no longer merges into its base. A badge rather than a status word,
   because nothing else about the branch can proceed until it is resolved. */
function conflictChip(pr) {
  if (!pr || pr.mergeable !== "CONFLICTING") return "";
  const base = pr.base || "its base";
  return ` <span class="chip bad" title="This branch conflicts with ${esc(base)} and cannot be merged`
    + ` until that is resolved. Rebase it, or merge ${esc(base)} in.">conflicts</span>`;
}

/* The lines the pull request adds and removes, coloured like GitHub's own count. */
function diffStat(pr, cls = "") {
  if (!pr) return "";
  const add = Number(pr.additions) || 0;
  const del = Number(pr.deletions) || 0;
  const n = v => v.toLocaleString("en-US");
  return `<span class="diffstat${cls ? " " + cls : ""}" title="${n(add)} lines added, ${n(del)} removed">`
    + `<span class="add">+${n(add)}</span> <span class="del">−${n(del)}</span></span>`;
}

// Shared by the cards and both hero variants, so they truncate a branch alike.
function branchLine(pr) {
  if (!pr.branch || !queueShows("branch")) return "";
  const sha = pr.head_sha
    ? `<span class="prsha" title="Last commit ${esc(pr.head_sha)}">${esc(pr.head_sha.slice(0, 10))}</span>`
    : "";
  return `<div class="prbranch"><span class="prname" title="${esc(pr.branch)}">${esc(pr.branch)}</span>${sha}</div>`;
}

/* Cards hold still while the pointer is over the deck. The deck re-sorts on every
   poll, so a card could otherwise slide away between aiming and clicking. Known
   cards keep their place, new ones go to the end, and order is kept per column. */
let DECK_ORDER = {};
let DECK_HELD = false;
let DECK_HELD_AT = 0;
const DECK_HOLD_MAX_MS = 15000;

// `pointerleave`, not `pointerout`, which fires when crossing between cards.
function holdDeckWhileReading() {
  const deck = el("buckets");
  if (!deck || deck.dataset.holdBound) return;
  deck.dataset.holdBound = "1";
  // Stamped on entry too: a pointer resting on one card never fires a move.
  deck.addEventListener("pointerenter", () => { DECK_HELD = true; DECK_HELD_AT = Date.now(); });
  deck.addEventListener("pointerleave", () => { DECK_HELD = false; });
  // `pointerleave` is missed when the window loses focus or a card re-renders under
  // the cursor, and a hold that never lifts freezes the queue.
  addEventListener("blur", () => { DECK_HELD = false; });
  addEventListener("visibilitychange", () => { if (document.hidden) DECK_HELD = false; });
  // A hold older than this is a leave that never arrived.
  deck.addEventListener("pointermove", () => { DECK_HELD_AT = Date.now(); });
}

function stableOrder(column, list) {
  const remembered = DECK_ORDER[column];
  if (DECK_HELD && Date.now() - DECK_HELD_AT > DECK_HOLD_MAX_MS) DECK_HELD = false;
  if (DECK_HELD && remembered) {
    const place = new Map(remembered.map((n, i) => [String(n), i]));
    // New cards sort after every remembered one, in their fresh order. A finite rank,
    // because `Infinity - Infinity` is `NaN` and would order them arbitrarily.
    const rank = (p, i) =>
      place.has(String(p.number)) ? place.get(String(p.number)) : remembered.length + i;
    return list
      .map((p, i) => ({ p, r: rank(p, i) }))
      .sort((a, b) => a.r - b.r)
      .map(x => x.p);
  }
  DECK_ORDER[column] = list.map(p => p.number);
  return list;
}

// The pin, clock and GitHub mark on a pull request card. The GitHub mark is from GitHub's
// Octicons, MIT licensed: see vendor/LICENSE-octicons.txt.
const PIN_ICON = `<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">`
  + `<path d="M9.8 2.2l4 4-1.6.6-2.6 2.6.3 2.9-1.1 1.1L2.6 7.2l1.1-1.1 2.9.3 2.6-2.6z"/><path d="M5.2 10.8L2 14"/></svg>`;
const CLOCK_ICON = `<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" aria-hidden="true">`
  + `<circle cx="8" cy="8" r="6"/><path d="M8 4.8V8l2.2 1.4"/></svg>`;
const GITHUB_ICON = `<svg viewBox="0 0 16 16" fill="currentColor" aria-hidden="true"><path d="M8 0c4.42 0 8 3.58 8 8a8.013 8.013 0 0 1-5.45 7.59c-.4.08-.55-.17-.55-.38 0-.27.01-1.13.01-2.2 0-.75-.25-1.23-.54-1.48 1.78-.2 3.65-.88 3.65-3.95 0-.88-.31-1.59-.82-2.15.08-.2.36-1.02-.08-2.12 0 0-.67-.22-2.2.82-.64-.18-1.32-.27-2-.27-.68 0-1.36.09-2 .27-1.53-1.03-2.2-.82-2.2-.82-.44 1.1-.16 1.92-.08 2.12-.51.56-.82 1.28-.82 2.15 0 3.06 1.86 3.75 3.64 3.95-.23.2-.44.55-.51 1.07-.46.21-1.61.55-2.33-.66-.15-.24-.6-.83-1.23-.82-.67.01-.27.38.01.53.34.19.73.9.82 1.13.16.45.68 1.31 2.69.94 0 .67.01 1.3.01 1.49 0 .21-.15.45-.55.38A7.995 7.995 0 0 1 0 8c0-4.42 3.58-8 8-8Z"/></svg>`;

const BIN_GLYPH = `<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" aria-hidden="true">`
  + `<path d="M2.5 4.5h11M6 4.5v-2h4v2M4 4.5l.6 9h6.8l.6-9M6.8 7.2v3.8M9.2 7.2v3.8"/></svg>`;

const SESSION_ICON = `<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.4" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">`
  + `<rect x="1.8" y="2.8" width="12.4" height="10.4" rx="2"/><path d="m4.8 6.2 2 1.8-2 1.8M8.6 10h2.6"/></svg>`;
const CHEVRON_ICON = `<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">`
  + `<path d="M6 3.5 10.5 8 6 12.5"/></svg>`;

// The number is its own copy button, so a click copies it rather than opening the card.
function prNumber(number) {
  return `<button data-copy="#${number}" title="Copy #${number}" class="prnum">#${number}</button>`;
}

/* Whether a green gate pass ran too many commits behind the trunk to say anything about
   the merged result. */
function passTooOld(pr) {
  const warn = (panel("github").data || {}).behind_warn;
  return feature("gate_verdicts") && pr.bucket === "green" && pr.mergeable !== "CONFLICTING"
    && pr.behind_trunk != null && warn != null && pr.behind_trunk >= warn;
}

function prCard(pr, extraClass) {
  // The whole card opens the pull request. Links inside it stop the click, so they
  // still go to GitHub.
  const pinned = PINS.has(String(pr.number));
  // A merged card stays until Remove. A closed one stays while it has live sessions, which end
  // on Remove or once the board finds them all at rest. Its colour is its state, so it has no
  // status line.
  if (pr.state && pr.state !== "OPEN") {
    const goneWord = pr.state === "MERGED" ? "Merged" : "Closed";
    const goneClass = pr.state === "MERGED" ? "merged" : "closedpr";
    const leave = exitWithheld(pr.number)
      ? `<span class="stillworking" title="Its session is still printing. The exit ends every session this pull request has, so it waits until the work has stopped.">still working</span>`
      : `<button class="dismiss" data-pr-dismiss="${pr.number}" title="Remove this card and end its sessions">✕</button>`;
    return `<div class="card gonecard ${goneClass}" data-pr-open="${pr.number}"
        style="cursor:pointer" title="${esc(pr.title)}">
      <div class="n">${pinned ? `<span class="pinmark" title="Pinned to the top">${PIN_ICON}</span> ` : ""}${prNumber(pr.number)}<span class="chip ${goneClass}">${goneWord}</span>
        ${leave}</div>
      <h5>${esc(pr.title)}</h5>
      ${branchLine(pr)}
      ${foldedRows(pr.number)}</div>`;
  }
  const wf = wfDisplay(pr.number);
  // The footer already shows the state of a work session that stopped, so the card needs no idle chip.
  const told = foldedTodos(pr.number).some(t => t.running && WORK_ATTENTION[t.id]);
  const stalled = (!told && (WFLOW[String(pr.number)] || {}).attention) || null;
  const drags = panel("github").present && canHand(pr);
  // The strip shows what needs the reader, and any work in progress no Review or Gate step shows.
  const steps = cardSteps(pr);
  const shown = steps.some(s => s.tone === "run" && (s.key === "review" || s.key === "gate"));
  const strip = wf && (wf.rank === 2 || (wf.rank === 3 && !shown));
  return `<div class="card ${extraClass || ""} prcard" data-pr-open="${pr.number}"${drags ? ` draggable="true"` : ""}
      style="cursor:pointer" title="${esc(feature("gate_verdicts") || feature("check_verdicts") ? pr.verdict_detail : pr.title)}">
    <div class="n">${refIcon(pullState(pr))}${prNumber(pr.number)}${authorMark(pr)}${baseChip(pr)}${conflictChip(pr)}
      <span class="sp"></span>${queueShows("size") ? diffStat(pr) : ""}<button class="pinbtn${pinned ? " on" : ""}" data-pr-pin="${pr.number}"
      title="${pinned ? "Let it fall back into order" : "Hold it at the top of this column"}">${PIN_ICON}</button></div>
    <h5>${esc(pr.title)}</h5>
    ${branchLine(pr)}
    ${stepsRow(pr, steps)}
    ${cardChecks(pr)}
    ${strip ? wfStrip(pr.number) : ""}
    <div class="foot"><span class="age" title="Last updated">${CLOCK_ICON}${ageSpan(pr.updated_ts, "", true)}</span>
      ${stalled ? idleChip(stalled, "Its sessions have all sat at their prompt this long.") : ""}
      ${(queueShows("labels") ? cardLabels(pr) : []).slice(0, 3).map(l => `<span class="label">${esc(l)}</span>`).join("")}
      <span class="sp"></span>${extLink(pr.url, `class="ghlink" title="Open on GitHub"`, GITHUB_ICON, "")}${handButton(pr)}</div>
    ${foldedRows(pr.number)}</div>`;
}

/* --- a pull request's steps ---------------------------------------------
   Review, Gate, Checks and Merge as fixed cells under the title, so each sits in the same place
   on every card. The repo's own `[[github.steps]]` come before Merge. Gate shows only on a board
   whose local gate decides the verdict, since on any other the checks do. */

const GATE_WORD = {
  verified: "passed", failed: "failed", mutated: "mutated", stale: "stale", skipped: "skipped",
  blocked: "never ran", superseded: "stood down", unverified: "not run", no_worktree: "no worktree",
};

function reviewStep(pr) {
  const flow = WFLOW[String(pr.number)] || {}, cv = flow.converge || {};
  const wf = wfDisplay(pr.number);
  const said = String(cv.verdict || "").toUpperCase();
  const step = (tone, word) => ({ key: "review", label: "Review", tone, word,
    detail: wf ? wf.label : REVIEW_WORD[pr.review] || "Nothing has reviewed it yet" });
  // `wfDisplay` ranks a stop and a settled verdict above a live session, so this step does too.
  if (cv.stop === "needs-input" && !cv.stale) return step("warn", "asks you");
  // A failed gate is the Gate step's and the strip's to show, not a stopped review.
  if (wf && wf.rank === 2 && !wf.fromGate)
    return step(wf.tone, wf.word || (wf.tone === "bad" ? "stopped" : "needs you"));
  const settled = cv.stop && !cv.running && cv.verdict && !cv.stale;
  if (cv.running || (flow.converge_session === "running" && !settled) || flow.review === "running")
    return step("run", cv.running && cv.cycle ? `cycle ${cv.cycle}/${cv.budget || "?"}` : "running");
  if ((said === "READY" && !cv.stale) || (flow.review === "ready" && !flow.review_stale)) return step("ok", "ready");
  // A review of an older tree is owed again, so it outranks what GitHub says.
  if (flow.review_stale || (cv.stale && cv.stop && cv.verdict)) return step("warn", "stale");
  if (pr.review === "APPROVED") return step("ok", "approved");
  if (pr.review === "CHANGES_REQUESTED") return step("bad", "changes");
  return step("idle", "not yet");
}

function gateStep(pr) {
  if ((WFLOW[String(pr.number)] || {}).gate === "running")
    return { key: "gate", label: "Gate", tone: "run", word: "running", detail: "The local gate is running" };
  return { key: "gate", label: "Gate", tone: VERDICT_TONE[pr.verdict] || "idle",
    word: GATE_WORD[pr.verdict] || pr.verdict, detail: pr.verdict_detail || verdictWord(pr) };
}

// The self-review check is held out of `check_list`, so only the verdict tells that it waits or runs.
// `heldShown` says a step of the repo's own already reads that check.
function checksStep(pr, heldShown = false) {
  const list = pr.check_list || [];
  const failing = list.filter(c => c.state === "failed").map(checkLabel);
  const step = (tone, word, detail) => ({ key: "checks", label: "Checks", tone, word,
    detail: detail || (!list.length ? "No checks on the head commit"
      : failing.length ? `${checkSummary(list)}. Failing: ${failing.join(", ")}` : checkSummary(list)),
    open: list.length ? checksKey(pr.number, false) : null });
  if (!heldShown && pr.verdict === "checks_self_review")
    return step("warn", "self-review", pr.verdict_detail || VERDICT_WORD.checks_self_review);
  if (!heldShown && !list.length && pr.verdict === "checks_running")
    return step("run", "running", pr.verdict_detail || VERDICT_WORD.checks_running);
  if (!list.length) return step("idle", "none");
  const n = checkCounts(list), done = `${list.filter(checkDone).length}/${list.length}`;
  if (n.failed) return step("bad", `${n.failed} failing`);
  return step(n.running || n.pending || n.queued ? "run" : "ok", done);
}

function mergeStep(pr) {
  const base = pr.base || "its base", behind = pr.behind_trunk;
  const step = (tone, word, detail) => ({ key: "merge", label: "Merge", tone, word, detail });
  if (pr.mergeable === "CONFLICTING") return step("bad", "rebase", `Conflicts with ${base}. Rebase it, or merge ${base} in.`);
  if (pr.mergeable === "UNKNOWN") return step("run", "computing", "GitHub has its merge state computing, so whether it merges is not known yet");
  if (pr.base && !isTrunk(pr.base)) return step("warn", "stacked", `Targets ${base}, so merging it does not land on the trunk`);
  if (passTooOld(pr))
    return step("warn", `${behind} behind`, `The gate passed ${behind} commits behind ${base}, too far to say how the merged result behaves.`);
  if (behind) return step("ok", `${behind} behind`, `${behind} commits behind ${base}`);
  return step("ok", behind === 0 ? "up to date" : "mergeable", behind === 0 ? `Level with ${base}` : `Merges into ${base}`);
}

/* A `[[github.steps]]` step: its check's state, which its labels can overrule, and the first of
   its run buttons that fits the pull request while it is not done. */
function ownStep(pr, own) {
  const labels = pr.labels || [];
  const state = (pr.step_checks || {})[own.check];
  const [tone, word, detail] = own.done_label && labels.includes(own.done_label) ? ["ok", "done", `Labelled ${own.done_label}`]
    : state === "failed" ? ["bad", "failed", `${own.check} failed`]
    : own.waiting_label && labels.includes(own.waiting_label) ? ["warn", "your turn", `${own.check} waits on you`]
    : state === "passed" || state === "skipped" ? ["ok", "done", `${own.check} passed`]
    : state ? ["idle", CHECK_WORD[state] || state, `${own.check} is ${CHECK_WORD[state] || state}`]
    : ["idle", "not yet", `${own.check} has not reported on the head commit`];
  const press = tone === "ok" ? null : (own.buttons || [])
    .map(id => prActions().find(a => a.custom && a.id === id)).find(b => b && b.run && buttonFits(b, pr));
  return { key: `own-${own.name}`, label: own.name, tone, word,
    detail: press ? `${detail}. Click to run ${press.label}` : detail, run: press ? press.id : null };
}

// The labels a card lists, less those a step already reads.
function cardLabels(pr) {
  const read = new Set((((STATE && STATE.project) || {}).steps || []).flatMap(s => [s.waiting_label, s.done_label]));
  return (pr.labels || []).filter(l => !read.has(l));
}

function cardSteps(pr) {
  const project = (STATE && STATE.project) || {}, own = project.steps || [];
  const held = own.some(s => s.check === project.self_review_check);
  return [reviewStep(pr), feature("gate_verdicts") ? gateStep(pr) : null, checksStep(pr, held),
    ...own.map(s => ownStep(pr, s)), mergeStep(pr)].filter(Boolean);
}

const STEP_ICON = {
  ok: `<path d="M3.5 8.4l3 3 6-6.6"/>`,
  bad: `<path d="M4.5 4.5l7 7M11.5 4.5l-7 7"/>`,
  warn: `<path d="M8 2.5l6 10.5H2z"/><path d="M8 6.6v2.8M8 11.3v.1"/>`,
  run: `<circle cx="8" cy="8" r="3.2" fill="currentColor" stroke="none"/>`,
  idle: `<circle cx="8" cy="8" r="4.6" stroke-dasharray="2.2 2"/>`,
};
const stepIcon = tone => `<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.6"`
  + ` stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">${STEP_ICON[tone] || STEP_ICON.idle}</svg>`;

// A Checks cell opens the check list and a step with a run button presses it. Any other cell is
// a plain cell, so a click on it opens the pull request like the rest of the card.
function stepsRow(pr, steps = cardSteps(pr)) {
  return `<div class="steps" style="grid-template-columns: repeat(${steps.length}, minmax(0, 1fr))">${steps.map(s => {
    const press = s.open ? ` data-checks="${esc(s.open)}" aria-expanded="${CHECKS_OPEN.has(s.open)}"`
      : s.run ? ` data-step-run="${esc(s.run)}" data-pr="${pr.number}"` : "";
    const tag = press ? "button" : "div";
    return `<${tag} class="step t-${s.tone}${s.run ? " press" : ""}" data-step="${esc(s.key)}"${press} title="${esc(s.detail)}">`
      + `<span class="cap">${esc(s.label)}</span><span class="val">${stepIcon(s.tone)}<span>${esc(s.word)}</span></span></${tag}>`;
  }).join("")}</div>`;
}

// The card being dragged between Coordinated and WIP, by number.
let DRAGGED = null;

/* The column under a dragged card that would take it, and whether that hands it over. Null
   over any other column and over the one it is already in. */
function dropColumn(target) {
  const column = DRAGGED && target.closest && target.closest(".bucket.ready, .bucket.active");
  if (!column) return null;
  const want = column.classList.contains("ready");
  return want === coordinatedPRs().has(DRAGGED) ? null : { column, want };
}

function markDropColumn(column) {
  for (const node of document.querySelectorAll(".dropto")) if (node !== column) node.classList.remove("dropto");
  if (column) column.classList.add("dropto");
}

function endDrag() {
  if (!DRAGGED) return;
  DRAGGED = null;
  markDropColumn(null);
  renderMergeQueue();
}

document.addEventListener("dragstart", ev => {
  // A link inside the card drags as a link.
  if (!ev.target.matches || !ev.target.matches(".card[draggable]")) return;
  DRAGGED = ev.target.dataset.prOpen;
  ev.dataTransfer.effectAllowed = "move";
  ev.dataTransfer.setData("application/x-pullman-pr", DRAGGED);
});
document.addEventListener("dragover", ev => {
  const to = dropColumn(ev.target);
  markDropColumn(to && to.column);
  if (to) ev.preventDefault();
});
document.addEventListener("drop", ev => {
  const to = dropColumn(ev.target);
  if (!to) return;
  ev.preventDefault();
  const number = DRAGGED;
  endDrag();
  handPR(number, to.want);
});
document.addEventListener("dragend", endDrag);
// A drag whose end never arrived would hold the queue still.
document.addEventListener("pointerdown", endDrag);

// Whether the stale column is hidden. A per-reader choice that starts hidden and is
// deliberately not remembered across page loads.
let STALE_HIDDEN = true;
// Shown by default: a stacked pull request is live work.
let STACKED_HIDDEN = false;

// Whether the To review tab is the one shown. `showDeck` sets it.
let REVIEW_ON = false;

// Whether the cards name their author. Set on every draw of the columns.
let SHOW_AUTHORS = false;

function isStacked(p) {
  return !!p.base && !isTrunk(p.base);
}

/* The whole stack a pull request belongs to, as a tree from the bottom. Rooted at
   the pull that lands on the trunk, so siblings based on the same branch are shown:
   they decide merge order. Built from `base` and `branch` alone, so a base that is
   nobody's branch is the bottom whether it is the trunk or a merged branch. */
function stackAround(pull) {
  const pulls = ((STATE && STATE.pulls) || []).filter(p => p.branch);
  const byBranch = new Map(pulls.map(p => [p.branch, p]));

  // Guarded against a `base` cycle, which would otherwise hang.
  const walked = new Set([pull.number]);
  const path = [pull.number];
  let root = pull;
  while (root.base && byBranch.has(root.base)) {
    const parent = byBranch.get(root.base);
    if (walked.has(parent.number)) break;
    walked.add(parent.number);
    path.unshift(parent.number);
    root = parent;
  }

  // Claimed before recursing, so pulls on one branch are siblings, not descendants.
  const placed = new Set([root.number]);
  const node = (p) => ({
    pull: p,
    children: pulls
      .filter(c => c.base === p.branch && !placed.has(c.number))
      .map((c) => { placed.add(c.number); return c; })
      .map(node),
  });

  return { root, tree: node(root), depthOf: path.length - 1 };
}

function stackRow(pull, depth, current) {
  const here = pull.number === current;
  const mark = here ? ` <span class="stackhere">← you are here</span>` : "";
  const state = pull.draft ? " <span class=\"stackdim\">draft</span>" : "";
  return `<div class="stackrow${here ? " on" : ""}" style="padding-left:${depth * 18}px">
    <span class="stacknum">#${esc(String(pull.number))}</span>
    <span class="stackbranch">${esc(pull.branch || "")}</span>${state}${mark}
    <div class="stacktitle" style="padding-left:${depth * 18 + 18}px">${esc(pull.title || "")}</div>
  </div>`;
}

/* One head as a line of the commit chip's title: where it is, its sha and subject. */
function headLine(label, head) {
  return `${label} ${head.sha.slice(0, 9)}${head.subject ? ": " + head.subject : ""}`;
}

/* A chip saying whether the branch is pushed, from the newest commit in the
   worktree and on the remote. They differ nearly always because work was
   committed and never pushed. */
function renderHeads(pr) {
  const host = el("pv-heads");
  if (!host) return;
  const local = pr && pr.local_head && pr.local_head.sha ? pr.local_head : null;
  const remote = pr && pr.remote_head && pr.remote_head.sha ? pr.remote_head : null;
  const chip = (word, head, tone, lines) =>
    `<button class="chip mono pvhead${tone ? " " + tone : ""}" title="${esc([...lines, "Opens the history."].join("\n"))}">`
    + `${word} <b>${esc(head.sha.slice(0, 7))}</b></button>`;
  if (!local && !remote) host.innerHTML = "";
  else if (!local) host.innerHTML = chip("remote", remote, "", [headLine("Remote", remote)]);
  else if (!remote) host.innerHTML = chip("local", local, "", [headLine("Local", local)]);
  else if (local.sha === remote.sha) host.innerHTML = chip("pushed", local, "ok", [headLine("Pushed", local)]);
  else host.innerHTML = chip("not pushed", local, "warn", [headLine("Local", local), headLine("Remote", remote)]);
}

/* The branch's recent commits for the Commits tab, read again only when a head
   moves. Read while the tab is hidden too, since the tab row shows their count. */
let PR_HISTORY_HEAD = null;

async function refreshHistory(pr) {
  const host = el("pv-history");
  if (!host) return;
  if (!pr) {
    if (!PR_HISTORY_HEAD) host.innerHTML = pullsPending() ? waitBlock("Reading the commits") : NO_PULL;
    return;
  }
  const number = String(pr.number);
  const key = `${number}:${(pr.local_head || {}).sha || ""}:${(pr.remote_head || {}).sha || ""}`;
  if (key === PR_HISTORY_HEAD) return;
  PR_HISTORY_HEAD = key;
  if (!host.innerHTML || host.innerHTML === NO_PULL) host.innerHTML = waitBlock("Reading the commits");
  let body;
  try {
    if (FIXTURE) body = { commits: ((FIXTURE_STATE && FIXTURE_STATE.pr_commits) || {})[number] || null, limit: 30 };
    else {
      const res = await fetch(`${API}pr-commits?number=${encodeURIComponent(number)}`);
      if (!res.ok) throw new Error(`the commits could not be read (${res.status})`);
      body = await res.json();
    }
  } catch (err) {
    PR_HISTORY_HEAD = null;
    host.innerHTML = `<div class="empty">${esc(String(err.message || err))}</div>`;
    return;
  }
  // The reader may have moved to another pull request while this was in flight.
  if (String(PRVIEW) !== number) return;
  const commits = body.commits;
  PR_COMMIT_COUNT = commits ? commits.length : null;
  renderPRTabs(pr);
  if (commits == null) {
    host.innerHTML = `<div class="empty">This branch's commits are not in this repository yet.</div>`;
    return;
  }
  if (!commits.length) {
    host.innerHTML = `<div class="empty">No commits on this branch beyond ${esc(pr.base || "its base")}.</div>`;
    return;
  }
  const row = c => {
    const page = !c.unpushed && safeHref(pr.url) && `${pr.url}/commits/${c.sha}`;
    const when = c.ts ? `committed ${ageSpan(c.ts, "", true)} ago` : "";
    return `<div class="pvcommit${c.unpushed ? " ahead" : ""}">
      <div class="pvcommit-m"><div class="pvcommit-s" title="${esc(c.subject)}">${esc(c.subject)}</div>
        <div class="t-mut">${when}${c.unpushed ? " in the worktree" : ""}</div></div>
      ${c.unpushed ? `<span class="chip warn">not pushed</span>` : ""}
      ${extLink(page, `class="pvsha mono"`, esc(c.sha.slice(0, 7)))}
    </div>`;
  };
  // Grouped by day, newest first, as GitHub lists them.
  const day = ts => (ts ? new Date(ts * 1000).toLocaleDateString("en-US", { month: "short", day: "numeric", year: "numeric" }) : "");
  const groups = [];
  for (const c of commits) {
    const d = day(c.ts);
    if (!groups.length || groups[groups.length - 1].d !== d) groups.push({ d, items: [] });
    groups[groups.length - 1].items.push(c);
  }
  const more = commits.length >= body.limit
    ? `<div class="t-mut">The newest ${body.limit} are shown.</div>` : "";
  host.innerHTML = groups.map(g => `<div class="pvdayh">${g.d ? `Commits on ${esc(g.d)}` : "Commits"}</div>
    <div class="pvbox">${g.items.map(row).join("")}</div>`).join("") + more;
}

function renderStack(number) {
  const pull = pullByNumber(number);
  const host = el("pv-stack");
  if (!host) return;
  if (!pull) {
    host.innerHTML = pullsPending() ? waitLine("Reading") : NO_PULL;
    return;
  }
  const { root, tree, depthOf } = stackAround(pull);
  const trunk = ((STATE && STATE.project) || {}).trunk || "the trunk";
  // Named rather than assumed to be the trunk: the bottom's base may have gone.
  const foot = root.base || trunk;

  const lines = [`<div class="stackroot">${esc(foot)}</div>`];
  const walk = (node, at) => {
    lines.push(stackRow(node.pull, at, pull.number));
    for (const child of node.children) walk(child, at + 1);
  };
  walk(tree, 1);

  const total = countStack([tree]);
  const summary = total === 1
    ? `Nothing is stacked on this, and it targets ${esc(foot)} directly.`
    : `${total} pull requests in this stack, all landing on ${esc(foot)}. ` +
      `This one is ${depthOf === 0 ? "at the bottom" : `${depthOf} deep`}. ` +
      `Each one merges before anything indented under it.`;
  host.innerHTML =
    `<div class="stacksum">${summary}</div><div class="stacktree">${lines.join("")}</div>`;
}

function countStack(nodes) {
  return nodes.reduce((n, node) => n + 1 + countStack(node.children), 0);
}

function toggleStacked() {
  STACKED_HIDDEN = !STACKED_HIDDEN;
  renderMergeQueue();
}

function renderStackedToggle(count) {
  el("stacked-toggle").hidden = count === 0;
  renderShowToggle("stacked-toggle", !STACKED_HIDDEN, "Stacked", count, STACKED_HIDDEN
    ? `Show the ${count} pull request${count === 1 ? "" : "s"} aimed at another branch, in ${activeColumnTitle()}`
    : "Hide pull requests aimed at another branch rather than at the trunk");
}

// With a coordinator, the middle column holds what it leaves alone.
const activeColumnTitle = () => feature("coordinator") ? "WIP" : "In progress";

function toggleStale() {
  STALE_HIDDEN = !STALE_HIDDEN;
  renderMergeQueue();
}

// `count` is null until the pull requests have been read.
function renderStaleToggle(count) {
  el("buckets").classList.toggle("nostale", STALE_HIDDEN);
  renderShowToggle("stale-toggle", !STALE_HIDDEN, "Stale", count, STALE_HIDDEN
    ? `Show the stale column${count == null ? "" : `, ${count} pull request${count === 1 ? "" : "s"} in it`}`
    : "Hide the stale column and give its width to the other columns");
}

/* A toggle drawn as a checkbox, ticked while what it names shows, so its state reads
   without pressing it. */
function renderShowToggle(id, shown, label, count, title) {
  const btn = el(id);
  btn.innerHTML = `<span class="cbox" aria-hidden="true"><svg viewBox="0 0 12 12"><path d="M2.5 6.2 5 8.6 9.6 3.6"/></svg></span>${label} <span class="mono">${count ?? ""}</span>`;
  btn.title = title;
  btn.setAttribute("aria-checked", String(shown));
}

/* The To review tab: what `[review] command` names, a row each saying whose it is and
   why it waits on the reader. */
function renderReviewTab() {
  const all = (STATE && STATE.review_pulls) || [];
  document.querySelectorAll("[data-review-count]").forEach(n => { n.textContent = all.length || ""; });
  if (!REVIEW_ON) return;
  const rv = panel("review");
  const data = rv.data || {};
  const why = data.why || {};
  const scores = searchScores(el("rq").value || "", all);
  const pulls = !scores ? all
    : all.filter(p => scores.has(p.number)).sort((a, b) => scores.get(b.number) - scores.get(a.number));
  el("review-sum").textContent = data.loading ? ""
    : `${all.length} pull request${all.length === 1 ? "" : "s"} by other people ${all.length === 1 ? "waits" : "wait"} on your review`;
  let html = panelNotes(rv);
  html += data.loading
    ? rv.error ? "" : waitBlock("Asking which pull requests need your review", "This reads every open pull request, so it can take a while.")
    : pulls.length
    ? stableOrder("toreview", pulls).map(p => reviewRowHTML(p, why[String(p.number)] || "")).join("")
    : scores
      ? `<div class="empty">Nothing waiting on your review matches that.</div>`
      : `<div class="empty">Nothing is waiting on your review.</div>`;
  issueWrite(el("review-list"), html);
}

/* One pull request waiting on review. The row, and its Review button, open it on Files changed. */
function reviewRowHTML(p, why) {
  const behind = p.behind_trunk ? ` · ${p.behind_trunk} behind` : "";
  return `<div class="irow rrow" data-review-open="${p.number}" title="Open #${p.number} on Files changed">
    ${refIcon(pullState(p))}<span class="mono inum">#${p.number}</span>
    <span class="rmain"><span class="ittl">${esc(p.title)}</span>
      <span class="rwhy"><b>${esc(p.author || "")}</b>${why ? ` · ${esc(why)}` : ""}</span></span>
    <span class="ilabs">${(p.labels || []).map(name => issueLabel({ name })).join("")}</span>
    <span class="mono rbranch">${esc(p.branch || "")} → ${esc(p.base || "")}${behind}</span>
    <span class="mono rdiff"><span class="t-ok">+${p.additions || 0}</span> <span class="t-bad">−${p.deletions || 0}</span></span>
    <span class="iago mono" title="Last changed">${issueAge(p.updated_ts)}</span>
    <button class="rbtn tiny go" data-review-open="${p.number}">Review</button></div>`;
}

/* Opens a pull request waiting on review where its review happens, on Files changed. */
function openReview(number) {
  openPRView(number);
  showPRTab("files");
}

// Split the open pull requests into the columns, each exactly once. Pure, so the
// invariant can be tested.
function partitionPulls(pulls, inFlow, stackedTest) {
  const stacked = pulls.filter(stackedTest);
  const plain = pulls.filter(p => !stackedTest(p));
  return {
    stacked: stacked.slice().sort((a, b) => a.number - b.number),
    flow: plain.filter(inFlow),
    green: plain.filter(p => p.bucket === "green" && !inFlow(p)),
    active: plain.filter(p => p.bucket === "active" && !inFlow(p)),
    stale: plain.filter(p => p.bucket === "stale" && !inFlow(p)),
  };
}

/* The queue, then the Work tab, whose cards show the same pull requests. */
function renderMergeQueue() {
  // Redrawing would remove the dragged card from the page, which ends the drag.
  if (DRAGGED) return;
  // Cleared first: the absent-provider path below returns without drawing a card.
  FOLD_HOSTS = new Set();
  renderQueueColumns();
  renderReviewTab();
  renderWork();
}

/* The queue before GitHub has answered once. Only the work cards and other repos' asks under
   Needs you are known, so no column says it is empty. `#mq-wait` shows only while `#buckets` is `asking`. */
function drawQueueWait(readyHtml, needs) {
  document.querySelectorAll("[data-queue-count]").forEach(n => { n.textContent = ""; });
  for (const column of ["needs", "ready", "active", "stale"]) el(`c-${column}`).textContent = "";
  renderStackedToggle(0);
  renderStaleToggle(null);
  el("b-needs").innerHTML = !needs.length ? "" : needsShowsAll() ? needsByRepo(needs) : needsColumn(needs);
  writeTexts(el("b-ready"), readyHtml);
  el("b-active").innerHTML = el("b-stale").innerHTML = "";
  el("mq-wait").innerHTML = waitBlock("Asking GitHub for the open pull requests");
}

function renderQueueColumns() {
  const gh = panel("github");
  el("mq-caveat").textContent = gh.present ? verdictCaveat() : "";
  el("mq-why").hidden = !el("mq-caveat").textContent;
  if (el("mq-why").hidden) el("mq-caveat").hidden = true;
  const unread = pullsRead() !== "read";
  el("mq-fresh").innerHTML = unread ? "" : panelChip(gh);
  el("buckets").classList.toggle("asking", pullsPending());
  if (!gh.present) {
    el("b-ready").innerHTML = "";
    el("b-active").innerHTML = "";
    el("b-stale").innerHTML = "";
    el("b-needs").innerHTML = "";
    el("c-ready").textContent = el("c-active").textContent = el("c-stale").textContent = "";
    el("c-needs").textContent = "";
    document.querySelectorAll("[data-queue-count]").forEach(n => { n.textContent = ""; });
    renderStaleToggle(0);
    return;
  }
  const data = gh.data || {};
  SHOW_AUTHORS = new Set((STATE.pulls || [])
    .filter(p => (!p.state || p.state === "OPEN") && p.author).map(p => p.author)).size > 1;
  // With a coordinator, the two middle columns say who has each pull request.
  const coordinating = feature("coordinator");
  el("buckets").classList.toggle("coordinated", coordinating);
  el("h-ready").textContent = coordinating ? "Coordinated" : "Review";
  el("h-ready").title = coordinating ? "The coordinator rebases and converges these. Drag a card here to hand it over." : "";
  el("h-active").textContent = activeColumnTitle();
  el("h-active").title = coordinating ? "The coordinator leaves these alone. Drag a card here to take it back." : "";
  // A removal waiting out its grace is drawn as already gone.
  const all = (STATE.pulls || []).filter(p => !PENDING_DISMISS.has(String(p.number))
    && !REMOVING.has(String(p.number)));
  // Merged pulls with live sessions are drawn as their own strip, never in the open buckets.
  const open = all.filter(p => !p.state || p.state === "OPEN");
  // An open pull request that waits on the reader leaves its column for Needs you.
  const needOf = new Map(open.map(p => [p.number, prNeed(p)]));
  const pulls = open.filter(p => !needOf.get(p.number));
  const readyNumbers = new Set(STATE.summary.ready || []);
  const scores = searchScores((el("mqq") || {}).value || "");
  const narrowed = list => !scores
    ? list
    : list.filter(p => scores.has(p.number))
        .sort((a, b) => scores.get(b.number) - scores.get(a.number));
  const inFlow = p => !!wfDisplay(p.number);
  // A stacked pull request never reaches the ready column: merging it lands in its
  // parent's branch. Taken out once here rather than per column, so no column can
  // forget. `is_ready` applies the same rule on the server.
  const parts = partitionPulls(pulls, inFlow, isStacked);
  const stackedAll = narrowed(parts.stacked);
  const flow = narrowed(parts.flow
    .sort((a, b) => wfDisplay(a.number).rank - wfDisplay(b.number).rank || a.number - b.number));
  const green = narrowed(parts.green);
  const stacked = STACKED_HIDDEN ? [] : stackedAll;
  // Ranks 0 and 1 are done and wait only on a merge or a gate. Anything higher is a
  // run still going, a session open or an unanswered stop, and is not ready.
  const settled = p => ((wfDisplay(p.number) || {}).rank ?? 9) <= 1;
  // Being judged rather than built: a converge session open or a review running.
  // Next after Ready, since that is what is nearly there.
  const judging = p => {
    const wf = WFLOW[String(p.number)] || {};
    const cs = wf.converge_session;
    return wf.review === "running" || cs === "running" || cs === "idle" || cs === "stalled";
  };
  const flowReady = flow.filter(settled);
  const flowJudging = flow.filter(p => !settled(p) && judging(p));
  const flowActive = flow.filter(p => !settled(p) && !judging(p));
  const active = flowActive.concat(narrowed(parts.active)).concat(stacked);
  const stale = narrowed(parts.stale);
  const merged = narrowed(all.filter(p => p.state && p.state !== "OPEN"));
  const asking = narrowed(open.filter(p => needOf.get(p.number)));
  // What each column draws. With a coordinator, who has a pull request decides its column,
  // and how far along it is only decides its place there.
  let shown = { settled: flowReady, green, rest: flowJudging, active, stale };
  if (coordinating) {
    const held = coordinatedPRs();
    const theirs = p => held.has(String(p.number));
    const yours = p => !theirs(p);
    shown = {
      settled: flowReady.filter(theirs),
      green: green.filter(theirs),
      rest: [...flowJudging, ...active, ...stale].filter(theirs),
      // Stale is hidden by default, so a card taken back there would leave the page.
      active: [...flowReady, ...green, ...flowJudging, ...active, ...stale.filter(takenBack)].filter(yours),
      stale: stale.filter(p => yours(p) && !takenBack(p)),
    };
  }
  // Cards a work card may fold into. A hidden stale column is excluded: folding into
  // it would take the session off the board.
  for (const p of [...asking, ...merged, ...shown.settled, ...shown.green, ...shown.rest, ...shown.active,
                   ...(STALE_HIDDEN ? [] : shown.stale)]) {
    FOLD_HOSTS.add(String(p.number));
  }

  const wscores = todoScores((el("mqq") || {}).value || "");
  const needs = needItems(asking, ((STATE && STATE.todos) || []).filter(t => !wscores || wscores.has(t.id)));
  // The other repos' asks wait for this page's first snapshot, which the bar may have read before.
  if (HOSTED && REPO_READS.size && !REPO_NEEDS.size) takeRepoNeeds();
  const asks = needs.concat(otherRepoNeeds());
  let readyHtml = panelNotes(gh);
  // Nothing on the board matched in any column, so GitHub is asked. Checked against
  // the score map, or a pull request in Stale would still send the reader to GitHub.
  const query = ((el("mqq") || {}).value || "").trim();
  // A matching work card under Needs you counts as the board answering.
  const workMatched = needs.some(i => i.todo);
  if (!pullsPending() && scores && scores.size === 0 && query && !workMatched) {
    ghSearchFor(query);
    readyHtml += ghResultsHTML(query);
  } else if (GH_SEARCH.state !== "idle") {
    GH_SEARCH = { query: "", state: "idle", results: [], open: null };
    clearTimeout(GH_SEARCH_TIMER);
  }
  if (unread) { drawQueueWait(readyHtml, asks); return; }
  const ready = green.filter(p => readyNumbers.has(p.number))
    .sort((a, b) => (a.behind_trunk ?? 1e9) - (b.behind_trunk ?? 1e9) || a.number - b.number);

  // Bound here rather than at boot, and guarded, since this runs on every poll.
  holdDeckWhileReading();
  document.querySelectorAll("[data-queue-count]").forEach(n => { n.textContent = open.length || ""; });
  // The column holds the workflow cards too, so they count.
  el("c-ready").textContent = shown.settled.length + shown.green.length + merged.length + shown.rest.length;
  el("c-active").textContent = shown.active.length;
  el("c-needs").textContent = asks.length;
  // This repo's count on the bar follows its own asks.
  if (HOSTED) drawSysbar();
  renderStackedToggle(stackedAll.length);
  el("c-stale").textContent = shown.stale.length;
  renderStaleToggle(shown.stale.length);

  const empty = !merged.length && !shown.settled.length && !shown.green.length
    && !(coordinating && shown.rest.length);
  if (scores) {
    if (empty && !(scores.size === 0 && query && !workMatched)) {
      readyHtml += workMatched
        ? `<div class="note">No open pull request matches that. The match is a work card under Needs you.</div>`
        : `<div class="note">No open pull request here matches that.</div>`;
    }
  } else {
    // A pull request ready to merge now sits under Needs you, and can still land.
    const landable = asking.filter(p => needOf.get(p.number).kind === "merge");
    const why = cannotLandReason(flowReady.concat(landable), ready, green);
    if (why) readyHtml += `<div class="note"><b>No pull request can land as it stands.</b> ${esc(why)}</div>`;
  }

  // One list in group order, with pinned cards lifted above every group, not just
  // to the top of their own.
  readyHtml += readyColumn(
    stableOrder("merged", merged).map(p => [p, ""]),
    [
      ...stableOrder("flow", shown.settled).map(p => [p, ""]),
      ...stableOrder("green", shown.green).map(p => [p,
        readyNumbers.has(p.number) ? "" : p.mergeable === "CONFLICTING" ? "blocked" : "regate"]),
      // Only a pull request that passed is tinted green beside ones still being worked on.
      ...stableOrder("review", shown.rest).map(p => [p, coordinating ? "plain" : ""]),
    ],
  ).map(([p, cls]) => prCard(p, cls)).join("");
  writeTexts(el("b-ready"), readyHtml);
  el("b-needs").innerHTML = needsShowsAll() ? needsByRepo(asks) : needsColumn(asks);
  el("b-active").innerHTML = shown.active.length
    ? pinnedPRs(stableOrder("active", shown.active)).map(p => prCard(p)).join("")
    : STACKED_HIDDEN && stackedAll.length
      ? `<div class="empty">${stackedAll.length} stacked, hidden</div>`
      : `<div class="empty">nothing in progress</div>`;
  el("b-stale").innerHTML = shown.stale.length ? pinnedPRs(stableOrder("stale", shown.stale)).map(p => prCard(p)).join("")
    : `<div class="empty">nothing has gone stale</div>`;
}
