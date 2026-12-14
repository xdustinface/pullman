"use strict";

// ---------------------------------------------------------------------------
// Merge queue
// ---------------------------------------------------------------------------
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
  return ` <span class="basechip${stacked ? " stacked" : ""}">→ ${esc(pr.base)}</span>`;
}

/* Who opened the pull request. Named only while more than one person has one open,
   since on a one-author board it would repeat the same login on every card. */
function authorMark(pr) {
  if (!SHOW_AUTHORS || !pr.author) return "";
  return ` · <span title="Opened by ${esc(pr.author)}">${esc(pr.author)}</span>`;
}

/* A draft, with the button that marks it ready for review when it is the viewer's own. */
function draftMark(pr) {
  if (!pr.draft) return "";
  const viewer = (STATE.project || {}).viewer;
  if (!viewer || pr.author !== viewer) return " · draft";
  return ` · draft <button class="readybtn" data-pr-ready="${pr.number}"`
    + ` title="Mark it ready for review on GitHub">mark ready</button>`;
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
  if (!pr.branch) return "";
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

const COPY_GLYPH = `<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" aria-hidden="true">`
  + `<rect x="5.5" y="5.5" width="8" height="8" rx="1.5"/><path d="M10.5 5.5v-2a1.5 1.5 0 0 0-1.5-1.5H4a1.5 1.5 0 0 0-1.5 1.5V9A1.5 1.5 0 0 0 4 10.5h1.5"/></svg>`;

const BIN_GLYPH = `<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" aria-hidden="true">`
  + `<path d="M2.5 4.5h11M6 4.5v-2h4v2M4 4.5l.6 9h6.8l.6-9M6.8 7.2v3.8M9.2 7.2v3.8"/></svg>`;

function prNumber(number) {
  return `<span class="prnum">#${number}</span><button class="copybtn" data-copy="#${number}"`
    + ` title="Copy #${number}" aria-label="Copy #${number}">${COPY_GLYPH}</button>`;
}

/* Whether a green gate pass ran too many commits behind the trunk to say anything about
   the merged result. */
function passTooOld(pr) {
  const warn = (panel("github").data || {}).behind_warn;
  return feature("gate_verdicts") && pr.bucket === "green" && pr.mergeable !== "CONFLICTING"
    && pr.behind_trunk != null && warn != null && pr.behind_trunk >= warn;
}

/* `note` is a line under the title, such as why the pull request waits on the reader. `lead`
   heads a Needs you card with its ask, and replaces the workflow line. `act` is its action. */
function prCard(pr, extraClass, note, { lead = "", act = "" } = {}) {
  // The whole card opens the pull request. Links inside it stop the click, so they
  // still go to GitHub.
  const pinned = PINS.has(String(pr.number));
  // A merged card stays until Remove. A closed one stays while it has live sessions, which end
  // on Remove or once the board finds them all at rest. Its colour is its state, so it has no
  // status line.
  if (pr.state && pr.state !== "OPEN") {
    const goneWord = pr.state === "MERGED" ? "Merged" : "Closed";
    const goneClass = pr.state === "MERGED" ? "merged" : "closedpr";
    const leave = WF_BUSY.has(String(pr.number))
      ? `<span class="stillworking" title="Its session is still printing. The exit ends every session this pull request has, so it waits until the work has stopped.">still working</span>`
      : `<button class="dismiss" data-pr-dismiss="${pr.number}" title="Remove this card and end its sessions">✕</button>`;
    return `<div class="card gonecard ${goneClass}" data-pr-open="${pr.number}"
        style="cursor:pointer" title="${esc(pr.title)}">
      <div class="n">${pinned ? `<span class="pinmark" title="Pinned to the top">${PIN_GLYPH}</span> ` : ""}${prNumber(pr.number)}<span class="chip ${goneClass}">${goneWord}</span>
        ${leave}</div>
      <h5>${esc(pr.title)}</h5>
      ${/* A work card folds into this card while it is drawn, so its row shows here. */
        foldedRows(pr.number, false)}</div>`;
  }
  const tone = VERDICT_TONE[pr.verdict] || "idle";
  const behind = pr.behind_trunk == null ? ""
    : passTooOld(pr)
    ? `<span class="t-warn" title="The gate passed this far behind ${esc(pr.base || "the trunk")}, too far to say how the merged result behaves.">${pr.behind_trunk} behind</span>`
    : `${pr.behind_trunk} behind`;
  // A conflict has its own badge and is not repeated here. `behind` is markup already.
  const state = [esc(verdictWord(pr)), behind,
                 pr.mergeable === "UNKNOWN" ? "merge state computing" : ""]
    .filter(Boolean).join(" · ");
  const wf = wfDisplay(pr.number);
  const stalled = (WFLOW[String(pr.number)] || {}).attention || null;
  // A card under Needs you stays there whoever has it, so only its button moves it. The review
  // list replaces the columns, so a card in it has nowhere to be dragged.
  const drags = !lead && needsDrawn() && canHand(pr);
  return `<div class="card ${extraClass || ""} ${wf ? "wf-" + wf.tone : ""}" data-pr-open="${pr.number}"${drags ? ` draggable="true"` : ""}
      style="cursor:pointer" title="${esc(feature("gate_verdicts") || feature("check_verdicts") ? pr.verdict_detail : pr.title)}">
    ${lead}
    <div class="n"><button
      class="pinbtn${pinned ? " on" : ""}" data-pr-pin="${pr.number}"
      title="${pinned ? "Let it fall back into order" : "Hold it at the top of this column"}">${PIN_GLYPH}</button>${prNumber(pr.number)}${authorMark(pr)}${draftMark(pr)}${baseChip(pr)}${conflictChip(pr)}</div>
    <h5>${esc(pr.title)}</h5>
    ${note ? `<div class="why">${esc(note)}</div>` : ""}
    ${branchLine(pr)}
    ${lead ? "" : wfStrip(pr.number)}
    ${foldedRows(pr.number)}
    ${state ? `<div class="st t-${tone}">${state}</div>` : ""}
    ${cardChecks(pr)}
    ${act}
    <div class="foot">${stalled && !lead ? idleChip(stalled, "Its sessions have all sat at their prompt this long.") : ""}${diffStat(pr, "chip mono")}
      <span class="chip mono">${ageSpan(pr.updated_ts, "", true)}</span>
      ${(pr.labels || []).slice(0, 3).map(l => `<span class="chip">${esc(l)}</span>`).join("")}
      ${extLink(pr.url, `class="chip open"`, "GitHub ↗", "")}${handButton(pr)}</div></div>`;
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
  for (const node of document.querySelectorAll(".bucket.dropto")) if (node !== column) node.classList.remove("dropto");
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

// Whether the queue shows only the pull requests waiting on the reader's review.
// A per-reader choice that, like the stale column, is not remembered across loads.
let REVIEW_ONLY = false;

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
  if (!host || !pr) return;
  const number = String(pr.number);
  const key = `${number}:${(pr.local_head || {}).sha || ""}:${(pr.remote_head || {}).sha || ""}`;
  if (key === PR_HISTORY_HEAD) return;
  PR_HISTORY_HEAD = key;
  if (!host.innerHTML) host.innerHTML = `<div class="empty">Reading the commits…</div>`;
  let body;
  try {
    if (FIXTURE) body = { commits: ((FIXTURE_STATE && FIXTURE_STATE.pr_commits) || {})[number] || null, limit: 30 };
    else {
      const res = await fetch(`/api/pr-commits?number=${encodeURIComponent(number)}`);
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
    host.innerHTML = `<div class="empty">This pull request is not in the board's current read.</div>`;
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
  const btn = el("stacked-toggle");
  if (!btn) return;
  btn.hidden = count === 0;
  btn.textContent = STACKED_HIDDEN ? `Stacked ${count}` : "Hide stacked";
  btn.title = STACKED_HIDDEN
    ? `Show the ${count} stacked pull request${count === 1 ? "" : "s"} again`
    : "Hide pull requests aimed at another branch rather than at the trunk";
  btn.setAttribute("aria-pressed", STACKED_HIDDEN ? "true" : "false");
}

function toggleStale() {
  STALE_HIDDEN = !STALE_HIDDEN;
  renderMergeQueue();
}

function renderStaleToggle(count) {
  const btn = el("stale-toggle");
  if (!btn) return;
  el("buckets").classList.toggle("nostale", STALE_HIDDEN);
  // The count rides on the button while the column is hidden.
  btn.textContent = STALE_HIDDEN ? `Stale ${count}` : "Hide stale";
  btn.title = STALE_HIDDEN
    ? `Show the stale column again — ${count} pull request${count === 1 ? "" : "s"} in it`
    : "Hide the stale column and give its width to the other two";
  btn.setAttribute("aria-pressed", STALE_HIDDEN ? "true" : "false");
}

function toggleReview() {
  REVIEW_ONLY = !REVIEW_ONLY;
  renderMergeQueue();
}

function renderReviewToggle(count) {
  const btn = el("review-toggle");
  if (!btn) return;
  btn.hidden = !feature("to_review");
  btn.textContent = REVIEW_ONLY ? "Show queue" : `To review ${count}`;
  btn.title = REVIEW_ONLY
    ? "Show the merge queue's columns again"
    : `Show only the ${count} pull request${count === 1 ? "" : "s"} waiting on your review`;
  btn.setAttribute("aria-pressed", REVIEW_ONLY ? "true" : "false");
}

/* The review list in place of the columns: what `[review] command` names, each
   card saying whose it is and why it waits on the reader. */
function renderReviewList() {
  const rv = panel("review");
  const data = rv.data || {};
  const why = data.why || {};
  const all = STATE.review_pulls || [];
  const scores = searchScores((el("mqq") || {}).value || "", all);
  const pulls = !scores ? all
    : all.filter(p => scores.has(p.number)).sort((a, b) => scores.get(b.number) - scores.get(a.number));
  el("c-ready").textContent = pulls.length;
  el("mq-sum").textContent = data.loading
    ? "asking which pull requests need your review…"
    : `${all.length} waiting on your review`;
  let html = panelNotes(rv);
  if (data.loading) {
    html += `<div class="note"><b>Running the review command.</b> `
      + `It reads every open pull request, so it can take a while.</div>`;
  }
  const note = p => [p.author ? `by ${p.author}` : "", why[String(p.number)] || ""]
    .filter(Boolean).join(" · ");
  html += pulls.length
    ? stableOrder("toreview", pulls).map(p => prCard(p, "", note(p))).join("")
    : scores
      ? `<div class="empty">nothing waiting on your review matches that</div>`
      : `<div class="empty">nothing is waiting on your review</div>`;
  el("b-ready").innerHTML = html;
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

/* The queue, then the work panel. Which work cards the panel draws depends on the
   pull-request cards just drawn, so they always render together. */
function renderMergeQueue() {
  // Redrawing would remove the dragged card from the page, which ends the drag.
  if (DRAGGED) return;
  // Cleared first: the absent-provider path below returns without drawing a card.
  FOLD_HOSTS = new Set();
  renderQueueColumns();
  renderWork();
}

function renderQueueColumns() {
  const gh = panel("github");
  const gated = feature("gate_verdicts");
  const checked = feature("check_verdicts");
  el("mq-caveat").textContent = gh.present ? verdictCaveat() : "";
  el("mq-caveat").hidden = !el("mq-caveat").textContent;
  el("closed-btn").hidden = !gh.present;
  if (!gh.present) {
    el("mq-sum").textContent = "";
    el("mq-total").textContent = "";
    el("b-ready").innerHTML = "";
    el("b-active").innerHTML = "";
    el("b-stale").innerHTML = "";
    el("b-needs").innerHTML = "";
    el("c-ready").textContent = el("c-active").textContent = el("c-stale").textContent = "";
    el("c-needs").textContent = "";
    renderStaleToggle(0);
    return;
  }
  const data = gh.data || {};
  const reviewing = REVIEW_ONLY && feature("to_review");
  // The review list's note already says whose each card is.
  SHOW_AUTHORS = !reviewing && new Set((STATE.pulls || [])
    .filter(p => (!p.state || p.state === "OPEN") && p.author).map(p => p.author)).size > 1;
  el("buckets").classList.toggle("reviewonly", reviewing);
  // With a coordinator, the two middle columns say who has each pull request.
  const coordinating = feature("coordinator") && !reviewing;
  el("buckets").classList.toggle("coordinated", coordinating);
  el("h-ready").textContent = reviewing ? "To review" : coordinating ? "Coordinated" : "Review";
  el("h-ready").title = coordinating ? "The coordinator rebases and converges these. Drag a card here to hand it over." : "";
  el("h-active").textContent = coordinating ? "WIP" : "In progress";
  el("h-active").title = coordinating ? "The coordinator leaves these alone. Drag a card here to take it back." : "";
  el("stale-toggle").hidden = reviewing;
  renderReviewToggle((STATE.review_pulls || []).length);
  if (reviewing) {
    el("stacked-toggle").hidden = true;
    holdDeckWhileReading();
    renderReviewList();
    return;
  }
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
  const needs = [
    ...asking.map(pr => ({ pr, need: needOf.get(pr.number) })),
    ...((STATE && STATE.todos) || []).filter(t => !wscores || wscores.has(t.id))
      .map(todo => ({ todo, need: workNeed(todo) })).filter(i => i.need),
  ];
  const ready = green.filter(p => readyNumbers.has(p.number))
    .sort((a, b) => (a.behind_trunk ?? 1e9) - (b.behind_trunk ?? 1e9) || a.number - b.number);

  // Bound here rather than at boot, and guarded, since this runs on every poll.
  holdDeckWhileReading();
  el("mq-total").innerHTML = `${open.length} open ${panelChip(gh)}`;
  const cleared = flow.filter(p => (wfDisplay(p.number) || {}).rank === 0).length;
  const passed = gated ? "gated" : checked ? "passing" : "";
  const landing = needs.filter(i => NEED_KINDS[i.need.kind].tier === "ready").length;
  el("mq-sum").textContent = data.loading
    ? "asking GitHub…"
    : needs.length
      ? `${needs.length} need${needs.length === 1 ? "s" : ""} you, ${needs.length - landing} stopped and ${landing} ready to merge`
    : cleared
      ? `${cleared} reviewed${gated ? " and gated" : checked ? " with checks passing" : ""} — ready to merge`
      : flowActive.length
        ? `${flowActive.length} being worked on${passed ? ` · ${ready.length} ${passed} awaiting review` : ""}`
        : !passed
          ? ""
          : green.length
            ? `${ready.length} ${passed} — none reviewed yet`
            : gated ? "nothing has a matching gate artifact" : "nothing has its checks passing";
  // The column holds the workflow cards too, so they count.
  el("c-ready").textContent = shown.settled.length + shown.green.length + merged.length + shown.rest.length;
  el("c-active").textContent = shown.active.length;
  el("c-needs").textContent = needs.length;
  renderStackedToggle(stackedAll.length);
  el("c-stale").textContent = shown.stale.length;
  renderStaleToggle(shown.stale.length);

  let readyHtml = panelNotes(gh);
  if (data.loading) {
    readyHtml += `<div class="note"><b>Asking GitHub for the open pull requests.</b> `
      + `This takes a few seconds on a busy repo and never blocks the rest of the board.</div>`;
  }
  const empty = !merged.length && !shown.settled.length && !shown.green.length
    && !(coordinating && shown.rest.length);
  // Nothing on the board matched in any column, so GitHub is asked. Checked against
  // the score map, or a pull request in Stale would still send the reader to GitHub.
  const query = ((el("mqq") || {}).value || "").trim();
  // A matching work card counts as the board answering.
  const workMatched = (todoScores(query) || new Map()).size > 0;
  if (scores && scores.size === 0 && query && !workMatched) {
    ghSearchFor(query);
    readyHtml += ghResultsHTML(query);
  } else if (GH_SEARCH.state !== "idle") {
    GH_SEARCH = { query: "", state: "idle", results: [], open: null };
    clearTimeout(GH_SEARCH_TIMER);
  }
  if (scores) {
    if (empty && !(scores.size === 0 && query && !workMatched)) {
      readyHtml += workMatched
        ? `<div class="note">No open pull request matches that — the match is a work card, below.</div>`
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
  el("b-ready").innerHTML = readyHtml;
  el("b-needs").innerHTML = needsColumn(needs);
  el("b-active").innerHTML = shown.active.length
    ? pinnedPRs(stableOrder("active", shown.active)).map(p => prCard(p)).join("")
    : STACKED_HIDDEN && stackedAll.length
      ? `<div class="empty">${stackedAll.length} stacked, hidden</div>`
      : `<div class="empty">nothing in progress</div>`;
  el("b-stale").innerHTML = shown.stale.length ? pinnedPRs(stableOrder("stale", shown.stale)).map(p => prCard(p)).join("")
    : `<div class="empty">nothing has gone stale</div>`;
}
