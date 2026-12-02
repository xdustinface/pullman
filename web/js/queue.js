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

/* Which branch the pull request lands in. The trunk is the quiet default;
   any other base is a stacked pull request, which is exactly the thing /merge
   stops and warns about, so it is the case worth colouring. */
function baseChip(pr) {
  if (!pr.base) return "";
  const trunk = (panel("github").data || {}).trunk;
  const stacked = trunk && pr.base !== trunk;
  return ` <span class="basechip${stacked ? " stacked" : ""}">→ ${esc(pr.base)}</span>`;
}

/* A branch that no longer merges into its base, said as a badge.

   The one pull-request state that outranks everything else on the card: until
   it is resolved nothing else about the branch can proceed, and a gate result
   above it is answering a question about a tree that cannot land. It used to be
   the third word of the muted status line — "not gated · 158 behind dev ·
   conflicts" — where the thing that blocks the work read as smaller than the
   two facts that do not.

   Everywhere a pull request is drawn, not only in the Ready column, which was
   the one place a conflict already changed anything it looked like. */
function conflictChip(pr) {
  if (!pr || pr.mergeable !== "CONFLICTING") return "";
  const base = pr.base || "its base";
  return ` <span class="chip bad" title="This branch conflicts with ${esc(base)} and cannot be merged`
    + ` until that is resolved. Rebase it, or merge ${esc(base)} in.">conflicts</span>`;
}

// The head branch, on its own line. Shared by the cards and both hero variants
// so the three cannot drift on how a branch is shown or truncated.
function branchLine(pr) {
  if (!pr.branch) return "";
  const sha = pr.head_sha
    ? `<span class="prsha" title="Last commit ${esc(pr.head_sha)}">${esc(pr.head_sha.slice(0, 10))}</span>`
    : "";
  return `<div class="prbranch"><span class="prname" title="${esc(pr.branch)}">${esc(pr.branch)}</span>${sha}</div>`;
}

/* Cards hold still while you are reading them.

   The deck is re-sorted on every poll — two seconds — and the keys it sorts by
   move on their own: a session prints, a workflow rank changes, GitHub's own
   activity order shifts. So a card could slide out from under the pointer
   between deciding to click it and clicking, which is the whole annoyance.

   Two rules, and the first is the one that matters. While the pointer is over
   the deck, a card that was already there keeps the place it had; only cards
   that are genuinely new take a position, and they go to the end rather than
   pushing anything down. Move the pointer away and the next poll settles it
   into the real order.

   Order is remembered per column, because the same pull request legitimately
   sits at a different position in a different column. */
let DECK_ORDER = {};
let DECK_HELD = false;
// When the pointer was last seen moving over the deck, so a hold can expire.
let DECK_HELD_AT = 0;
// How long a hold outlives the last pointer movement over the deck.
const DECK_HOLD_MAX_MS = 15000;

// Bound once, on the deck rather than the document, so moving the pointer
// anywhere else on the page costs nothing. `pointerleave` rather than
// `pointerout`: the latter fires while crossing between two cards inside the
// deck, which would release the hold in the middle of a reach.
function holdDeckWhileReading() {
  const deck = el("buckets");
  if (!deck || deck.dataset.holdBound) return;
  deck.dataset.holdBound = "1";
  // Stamped on entry as well as on movement: a pointer that enters and then
  // rests on one card never fires a move, and an unstamped hold would expire
  // against the epoch on the very next sort — the freeze this guards, inverted
  // into a hold that never holds.
  deck.addEventListener("pointerenter", () => { DECK_HELD = true; DECK_HELD_AT = Date.now(); });
  deck.addEventListener("pointerleave", () => { DECK_HELD = false; });
  // Every other way a pointer stops being over the deck. `pointerleave` is the
  // only one of these the deck itself can see, and it is missed whenever the
  // pointer stops being the reason the cursor is there: a window switched away
  // from, a session opened over the top, a card that re-rendered out from under
  // the cursor. The hold then never lifts, and the queue's order is frozen
  // until something happens to fire a leave — which is why cards appeared to
  // update only when a session was opened or closed. A hold that cannot end on
  // its own is a stuck board, so every one of these ends it.
  addEventListener("blur", () => { DECK_HELD = false; });
  addEventListener("visibilitychange", () => { if (document.hidden) DECK_HELD = false; });
  // And a floor under all of it: reading a card is a matter of seconds, so a
  // hold older than this is not a reader, it is a leave that never arrived.
  deck.addEventListener("pointermove", () => { DECK_HELD_AT = Date.now(); });
}

function stableOrder(column, list) {
  const remembered = DECK_ORDER[column];
  if (DECK_HELD && Date.now() - DECK_HELD_AT > DECK_HOLD_MAX_MS) DECK_HELD = false;
  if (DECK_HELD && remembered) {
    const place = new Map(remembered.map((n, i) => [String(n), i]));
    // Unknown cards sort after every remembered one, keeping the order the
    // fresh sort gave them relative to each other — so a new arrival lands at
    // the end instead of anywhere in the middle.
    //
    // Their rank is a real number rather than `Infinity`: two unknowns would
    // then compare `Infinity - Infinity`, which is `NaN`, and a comparator
    // returning NaN orders them arbitrarily — the exact churn this exists to
    // remove, reintroduced only for the newest cards.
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

// A card's number, with a button that copies it as `#N`, the form a prompt or a
// commit message takes it in.
function prNumber(number) {
  return `<span class="prnum">#${number}</span><button class="copybtn" data-copy="#${number}"`
    + ` title="Copy #${number}" aria-label="Copy #${number}">${COPY_GLYPH}</button>`;
}

function prCard(pr, extraClass) {
  // A pull that left the open set but still has live sessions renders as a
  // merged card: purple, no verdict theatre, and a dismiss button — which is
  // the only thing that removes it (dismissing ends its sessions).
  const gone = pr.state && pr.state !== "OPEN";
  // Merged wears GitHub's purple; closed-without-merging wears its red. One
  // colour for both would claim a merge that never happened.
  const goneWord = pr.state === "MERGED" ? "Merged" : "Closed";
  const goneClass = pr.state === "MERGED" ? "merged" : "closedpr";
  const tone = VERDICT_TONE[pr.verdict] || "idle";
  const behind = pr.behind_trunk == null ? "" : `${pr.behind_trunk} behind`;
  // A merged card says it with colour alone: the purple wash and the chip are
  // the state, so it carries no status line.
  // A conflict is not in here: it has a badge of its own above, and saying it
  // in both places makes the badge read as a repeat rather than as the blocker.
  const state = gone
    ? ""
    : [verdictWord(pr), behind,
       pr.mergeable === "UNKNOWN" ? "merge state computing" : ""]
      .filter(Boolean).join(" · ");
  // The whole card opens the pull request. A separate button would be a second
  // thing to aim at for the action the card is already about; the links inside
  // it stop the click instead, so "open on GitHub" still means GitHub.
  const wf = wfDisplay(pr.number);
  const pinned = PINS.has(String(pr.number));
  // A gone pull request is done and holds its cell only for its live sessions,
  // so it draws as one line — the strip it was always meant to be — rather
  // than as a full card shouldering the ready queue down the column.
  if (gone) {
    const leave = WF_BUSY.has(String(pr.number))
      ? `<span class="stillworking" title="Its session is still printing. The exit ends every session this pull request has, so it waits until the work has stopped.">still working</span>`
      : `<button class="dismiss" data-pr-dismiss="${pr.number}" title="Remove this card and end its sessions">✕</button>`;
    return `<div class="card gonecard ${goneClass}" data-pr-open="${pr.number}"
        style="cursor:pointer" title="${esc(pr.title)}">
      <div class="n">${pinned ? `<span class="pinmark" title="Pinned to the top">${PIN_GLYPH}</span> ` : ""}${prNumber(pr.number)}<span class="chip ${goneClass}">${goneWord}</span>
        ${leave}</div>
      <h5>${esc(pr.title)}</h5></div>`;
  }
  // Never on a card that is already leaving. "Waiting on you" over a merged
  // card asks for something there is nothing left to do about.
  const stalled = (WFLOW[String(pr.number)] || {}).attention || null;
  return `<div class="card ${extraClass || ""} ${stalled ? "waiting" : ""} ${gone ? goneClass : wf ? "wf-" + wf.tone : ""}" data-pr-open="${pr.number}"
      style="cursor:pointer" title="${esc(feature("gate_verdicts") ? pr.verdict_detail : pr.title)}">
    <div class="n"><button
      class="pinbtn${pinned ? " on" : ""}" data-pr-pin="${pr.number}"
      title="${pinned ? "Let it fall back into order" : "Hold it at the top of this column"}">${PIN_GLYPH}</button>${prNumber(pr.number)}${pr.draft ? " · draft" : ""}${baseChip(pr)}${conflictChip(pr)}${
      gone ? `<span class="chip ${goneClass}">${goneWord}</span>${
        WF_BUSY.has(String(pr.number))
          ? `<span class="stillworking" title="Its session is still printing. The exit ends every session this pull request has, so it waits until the work has stopped.">still working</span>`
          : `<button class="dismiss" data-pr-dismiss="${pr.number}" title="Remove this card and end its sessions">✕</button>`
      }` : ""}</div>
    <h5>${esc(pr.title)}</h5>
    ${branchLine(pr)}
    ${gone ? "" : wfStrip(pr.number)}
    ${/* On a merged card too, unlike the strip above it. A merged card carries
          no status line by design, but a folded work card is not a status — it
          is the only way back to a session, and the merge session that keeps
          working after the merge is exactly the one worth reaching. */
      foldedRows(pr.number)}
    ${state ? `<div class="st t-${tone}">${esc(state)}</div>` : ""}
    <div class="foot">${stalled ? `<span class="chip accent" title="Its sessions have all been sitting at their prompt this long. Opening it does not reset this — only firing a prompt, or the session starting work again, does.">waiting ${ageSpan(stalled, "waitchip", true)}</span>` : ""}<span class="chip mono">+${pr.additions} −${pr.deletions}</span>
      <span class="chip mono">${ageSpan(pr.updated_ts, "", true)}</span>
      ${(pr.labels || []).slice(0, 3).map(l => `<span class="chip">${esc(l)}</span>`).join("")}
      ${extLink(pr.url, `class="chip open"`, "GitHub ↗", "")}</div></div>`;
}

// Whether the stale column is hidden. A per-reader preference, not board state:
// what has gone stale is the same for everyone, but whether it is worth a third
// of the queue's width is a matter of what you are doing today — and on the day
// you open the board, it usually is not. So the column starts hidden every time
// and the toggle lasts for as long as the board is open.
//
// Deliberately not remembered. Opening it to work through what has gone stale
// is a thing you do for the next ten minutes, not a standing preference, and a
// board that carried that choice forward for weeks would be answering a
// question nobody asked again.
let STALE_HIDDEN = true;
// Shown by default, unlike stale: a stacked pull request is live work, and the
// column it sits in is where its progress is read. Hiding is for the moment the
// stack is deep enough to bury everything else.
let STACKED_HIDDEN = false;

// A pull request aimed at another branch rather than at the trunk. `base` is
// what GitHub says it targets, so this needs no local branch and no guessing.
// An unknown trunk means the comparison cannot be made, and nothing is called
// stacked on the strength of a comparison that never happened.
function isStacked(p) {
  const trunk = ((STATE && STATE.project) || {}).trunk;
  return !!(trunk && p.base && p.base !== trunk);
}

/* The whole stack a pull request belongs to, as a tree from the bottom.

   Drawn from the pull that actually lands on the trunk rather than from the one
   being looked at, because the useful question is what the chain looks like, and
   a pull's own parents and children are not all of it: two pull requests are
   often based on the same branch, and a view rooted at one of them hides the
   other entirely. That sibling is exactly what decides merge order, so leaving
   it out would make the panel misleading in the case it exists for.

   Built from `base` and `branch` alone — what GitHub says each pull targets and
   carries — so no local branch is consulted and nothing is inferred from a name.
   A pull whose base is nobody's branch is the bottom whether that base is the
   trunk or a branch that has since merged, which is the honest answer: from
   here the board cannot tell those apart. */
function stackAround(pull) {
  const pulls = ((STATE && STATE.pulls) || []).filter(p => p.branch);
  const byBranch = new Map(pulls.map(p => [p.branch, p]));

  // Guarded against a cycle, which `base` pointing round a loop would otherwise
  // turn into a hang while the reader waits for a panel that never opens.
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

  // Claimed before recursing, so every pull based on one branch is taken as its
  // sibling rather than the first of them swallowing the rest as descendants.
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

/* One line per pull request, indented by depth, with the branch it carries and
   the one it targets already implied by its position. */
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

/* The newest commit on a branch, in the worktree and on the remote.

   Two rows only when they disagree, one when they match. A branch whose sides
   agree is the ordinary case and does not need saying twice — but when they
   differ it is nearly always work that was committed and never pushed, which is
   invisible everywhere else on this board and is exactly what a review or a
   gate then runs against the wrong commit for. */
function headRow(label, head, tone) {
  if (!head || !head.sha) return "";
  const sha = esc(head.sha.slice(0, 9));
  const subject = head.subject ? esc(head.subject) : "<span class=\"headdim\">not in this repository</span>";
  const when = head.ts ? ` · ${ageSpan(head.ts, "", true)} ago` : "";
  return `<div class="headrow${tone ? " " + tone : ""}">
    <span class="headlabel">${label}</span>
    <span class="headsha">${sha}</span>
    <span class="headsubject">${subject}</span><span class="headwhen">${when}</span>
  </div>`;
}

function renderHeads(pr) {
  const host = el("pv-heads");
  if (!host) return;
  const local = pr && pr.local_head;
  const remote = pr && pr.remote_head;
  if (!local && !remote) { host.innerHTML = ""; return; }
  // No worktree means nothing local to compare against, so the remote stands
  // alone rather than being reported as a difference from nothing.
  if (!local) { host.innerHTML = headRow("remote", remote, ""); return; }
  if (!remote) { host.innerHTML = headRow("local", local, ""); return; }
  if (local.sha === remote.sha) {
    host.innerHTML = headRow("pushed", local, "same");
    return;
  }
  host.innerHTML = headRow("local", local, "ahead") + headRow("remote", remote, "");
}

/* The branch's recent commits, in the drawer the History button opens. Read
   again only when a head moves, so the poll costs nothing while the branch sits
   still, and a commit landing while the drawer is open appears in it. */
let PR_HISTORY_HEAD = null;

async function refreshHistory(pr) {
  const host = el("pv-history");
  if (!host || host.hidden || !pr) return;
  const number = String(pr.number);
  const key = `${number}:${(pr.local_head || {}).sha || ""}:${(pr.remote_head || {}).sha || ""}`;
  if (key === PR_HISTORY_HEAD) return;
  PR_HISTORY_HEAD = key;
  if (!host.innerHTML) host.innerHTML = `<div class="empty">Reading the commits…</div>`;
  let body;
  try {
    const res = await fetch(`/api/pr-commits?number=${encodeURIComponent(number)}`);
    if (!res.ok) throw new Error(`the commits could not be read (${res.status})`);
    body = await res.json();
  } catch (err) {
    PR_HISTORY_HEAD = null;
    host.innerHTML = `<div class="empty">${esc(String(err.message || err))}</div>`;
    return;
  }
  // The reader may have moved to another pull request while this was in flight.
  if (String(PRVIEW) !== number || host.hidden) return;
  const commits = body.commits;
  if (commits == null) {
    host.innerHTML = `<div class="empty">This branch's commits are not in this repository yet.</div>`;
    return;
  }
  if (!commits.length) {
    host.innerHTML = `<div class="empty">No commits on this branch beyond ${esc(pr.base || "its base")}.</div>`;
    return;
  }
  const rows = commits.map(c => {
    const short = esc(c.sha.slice(0, 9));
    // An unpushed commit has no page on GitHub to link to.
    const page = !c.unpushed && safeHref(pr.url) && `${pr.url}/commits/${c.sha}`;
    const sha = extLink(page, `class="headsha"`, short);
    const when = c.ts ? ` · ${ageSpan(c.ts, "", true)} ago` : "";
    return `<div class="headrow${c.unpushed ? " ahead" : ""}">
      <span class="headlabel">${c.unpushed ? "local" : ""}</span>${sha}
      <span class="headsubject" title="${esc(c.subject)}">${esc(c.subject)}</span><span class="headwhen">${when}</span>
    </div>`;
  });
  const more = commits.length >= body.limit
    ? `<div class="headdim">The newest ${body.limit} are shown.</div>` : "";
  host.innerHTML = `<div class="historylist">${rows.join("")}${more}</div>`;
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
  // Where the whole stack lands. Named rather than assumed to be the trunk, so a
  // chain cut from a branch that has since gone is still shown truthfully.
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
  // Absent entirely when there are none: a control for a thing that is not
  // there is one more thing to read past.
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
  // The count rides on the button while the column is hidden, so hiding it is
  // never the same as not knowing what is in there.
  btn.textContent = STALE_HIDDEN ? `Stale ${count}` : "Hide stale";
  btn.title = STALE_HIDDEN
    ? `Show the stale column again — ${count} pull request${count === 1 ? "" : "s"} in it`
    : "Hide the stale column and give its width to the other two";
  btn.setAttribute("aria-pressed", STALE_HIDDEN ? "true" : "false");
}

// Split the open pull requests into the columns, each one appearing exactly
// once. Pure and free of the DOM so the invariant can be tested: stacked is
// removed first and lands only in progress, and nothing is drawn twice.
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

/* The queue, and then the work panel, in that order and never apart.

   Which work cards the panel draws depends on which pull-request cards the
   columns just decided to draw, so the panel cannot be rendered on its own
   without reading a set from the render before it. Everything that repaints the
   queue — the poll, the search box, both hide toggles — goes through here, and
   none of them repainted the work panel at all before this. */
function renderMergeQueue() {
  // Cleared before the columns, not after: the absent-provider path below
  // returns without drawing a single card, and an empty set is what says so.
  FOLD_HOSTS = new Set();
  renderQueueColumns();
  renderWork();
}

function renderQueueColumns() {
  const gh = panel("github");
  // Gate wording only on a board with a gate to word: without one, nothing is
  // ever green here and the caveat would explain a colour that never shows.
  const gated = feature("gate_verdicts");
  el("mq-caveat").textContent = gh.present && gated
    ? "Green here means a local gate artifact matches this exact tree. GitHub checks are shown but are not the source of truth."
    : "";
  el("mq-caveat").hidden = !el("mq-caveat").textContent;
  if (!gh.present) {
    // The whole column is hidden on a board with no merge queue configured.
    el("mq-sum").textContent = "";
    el("mq-total").textContent = "";
    el("b-ready").innerHTML = "";
    el("b-active").innerHTML = "";
    el("b-stale").innerHTML = "";
    el("c-ready").textContent = el("c-active").textContent = el("c-stale").textContent = "";
    renderStaleToggle(0);
    return;
  }
  const data = gh.data || {};
  // A removal waiting out its grace is drawn as already gone, because that is
  // what was asked for — the board is simply not told until the grace expires,
  // so bringing it back is the card reappearing rather than anything rebuilt.
  const all = (STATE.pulls || []).filter(p => !PENDING_DISMISS.has(String(p.number))
    && !REMOVING.has(String(p.number)));
  // Merged pulls with live sessions ride along in STATE.pulls; they never
  // compete in the open buckets or the pitches — they render as their own
  // purple strip until dismissed.
  const pulls = all.filter(p => !p.state || p.state === "OPEN");
  const readyNumbers = new Set(STATE.summary.ready || []);
  // A pull request in the workflow is placed by how far through it is, not by
  // being in it at all. Fully ticked, or one gate run short, is the merge
  // column's own question — "what can land next". A run still working, a
  // session left open, or a stop nobody has answered is the other column's:
  // those were all being offered as ready to merge, one of them while its run
  // was still editing the tree.
  // While a query is typed, every column narrows to its matches, ranked the
  // same way the run picker ranks them — one search, two places.
  const scores = searchScores((el("mqq") || {}).value || "");
  const narrowed = list => !scores
    ? list
    : list.filter(p => scores.has(p.number))
        .sort((a, b) => scores.get(b.number) - scores.get(a.number));
  const inFlow = p => !!wfDisplay(p.number);
  // A stacked pull request never reaches the ready column, however green it is:
  // merging one lands it in its parent's branch rather than in the trunk, so
  // offering it as ready invites an action that does not do what the column
  // says. It sits in progress until it is rebased onto the trunk, which is the
  // moment it becomes a real candidate. `is_ready` applies the same rule
  // server-side, so the sort and the column agree.
  //
  // Taken out of the set once, before anything else is picked from it, rather
  // than excluded per column. Excluding per column means every column has to
  // remember, and the first pass forgot twice: it skipped stacked ones only
  // where they were *not* already in the workflow, so a stacked pull request
  // with a review running stayed in the ready column and the Hide control never
  // reached it; and the stale column never excluded them at all, so one could
  // have been drawn in two places at once.
  const parts = partitionPulls(pulls, inFlow, isStacked);
  const stackedAll = narrowed(parts.stacked);
  const flow = narrowed(parts.flow
    .sort((a, b) => wfDisplay(a.number).rank - wfDisplay(b.number).rank || a.number - b.number));
  const green = narrowed(parts.green);
  const stacked = STACKED_HIDDEN ? [] : stackedAll;
  // Being in the workflow is not the same as being on the way out of it. The
  // ranks say which: 0 and 1 are a branch whose work is done and whose next
  // action is a merge or the gate that earns one, while 2 upwards is a run
  // still going, a session sitting open, or a stop nobody has answered. Only
  // the first belongs in a column titled Ready — a branch with a run actively
  // working on it was being offered as ready to merge while the run was still
  // editing the tree underneath it.
  const settled = p => ((wfDisplay(p.number) || {}).rank ?? 9) <= 1;
  // Being judged, as opposed to being built. A converge session open on a
  // branch — running or parked mid-cycle — and a review running are the same
  // kind of answer to "why is this not ready yet": somebody is deciding
  // whether it is good, not still writing it. They sit under Ready because
  // that is the order they happen in, and because the next thing to look at
  // when Ready is empty is what is nearly there.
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
  const ready = green.filter(p => readyNumbers.has(p.number))
    .sort((a, b) => (a.behind_trunk ?? 1e9) - (b.behind_trunk ?? 1e9) || a.number - b.number);

  // Bound here rather than at boot: the deck exists in the page markup, but a
  // listener attached before the first render would be re-attached on every
  // poll without the guard inside.
  holdDeckWhileReading();
  el("mq-total").innerHTML = `${pulls.length} open ${panelChip(gh)}`;
  const cleared = flow.filter(p => (wfDisplay(p.number) || {}).rank === 0).length;
  el("mq-sum").textContent = data.loading
    ? "asking GitHub…"
    : cleared
      ? `${cleared} reviewed${gated ? " and gated" : ""} — ready to merge`
      : flowActive.length
        ? `${flowActive.length} being worked on${gated ? ` · ${ready.length} gated awaiting review` : ""}`
        : !gated
          ? ""
          : green.length
            ? `${ready.length} gated — none reviewed yet`
            : "nothing has a matching gate artifact";
  // The column shows the workflow cards too, so its count must count them.
  el("c-ready").textContent = flowReady.length + green.length + merged.length + flowJudging.length;
  el("c-active").textContent = active.length;
  renderStackedToggle(stackedAll.length);
  el("c-stale").textContent = stale.length;
  renderStaleToggle(stale.length);

  let readyHtml = panelNotes(gh);
  if (data.loading) {
    readyHtml += `<div class="note"><b>Asking GitHub for the open pull requests.</b> `
      + `This takes a few seconds on a busy repo and never blocks the rest of the board.</div>`;
  }
  // Every pull request in this column renders as the same card. There used to
  // be a promoted one at the top — "Merge this next", or "Review this next"
  // where nothing had earned a merge pitch yet — drawn twice the size with its
  // own actions and lifted out of the list below it. It read as a different
  // kind of object rather than as the same queue with one item emphasised, and
  // the column is already ordered, so the top card is the next one either way.
  //
  // Nothing is lost by dropping it: a card opens the pull request on click, and
  // every action the promoted one carried lives there, on one surface, for all
  // of them rather than for whichever happened to be first.
  const empty = !merged.length && !flowReady.length && !green.length;
  // Nothing on the board matched at all — not this column, any of them. That is
  // the one question the board cannot answer from what it holds, so it asks
  // GitHub and the answer continues the column the search was typed into.
  // Asked of the score map rather than of this column, or a pull request
  // sitting in Stale would still send the reader to GitHub for something they
  // already have.
  const query = ((el("mqq") || {}).value || "").trim();
  // A work card matching counts as the board answering. GitHub is the fallback
  // for a query nothing here knows about, and sending the reader there while
  // the card they searched for is on screen beside the results is the board
  // failing to notice its own answer.
  const workMatched = (todoScores(query) || new Map()).size > 0;
  if (scores && scores.size === 0 && query && !workMatched) {
    ghSearchFor(query);
    readyHtml += ghResultsHTML(query);
  } else if (GH_SEARCH.state !== "idle") {
    // The search stopped being the empty one, so its answer stops being shown.
    GH_SEARCH = { query: "", state: "idle", results: [], open: null };
    clearTimeout(GH_SEARCH_TIMER);
  }
  if (scores) {
    if (empty && !(scores.size === 0 && query && !workMatched)) {
      // Named precisely, because with work cards searched too "nothing matches"
      // would be wrong on the common case: the match is in the panel below.
      readyHtml += workMatched
        ? `<div class="note">No open pull request matches that — the match is a work card, below.</div>`
        : `<div class="note">No open pull request here matches that.</div>`;
    }
  } else {
    const why = cannotLandReason(flowReady, ready, green);
    if (why) readyHtml += `<div class="note"><b>No pull request can land as it stands.</b> ${esc(why)}</div>`;
  }

  // Every card about to be drawn where it can be read, which is what a work
  // card is allowed to fold into. The stale column is the exception it exists
  // for: those cards are drawn either way and hidden with a class, so folding
  // into one while the column is hidden would take the session off the board.
  for (const p of [...merged, ...flowReady, ...green, ...flowJudging, ...active,
                   ...(STALE_HIDDEN ? [] : stale)]) {
    FOLD_HOSTS.add(String(p.number));
  }

  // One column, drawn in one pass. The groups are still the order everything
  // unpinned follows - what can land leads, and what is still being judged
  // follows in the same list rather than in a section of its own - but a pin
  // lifts a card over all of them below the merged rows. Pinning each group
  // separately meant a pin could only reach the top of whichever group its card
  // happened to sit in, so an unpinned card in an earlier group still drew
  // above a pinned one in a later group.
  readyHtml += readyColumn(
    stableOrder("merged", merged).map(p => [p, ""]),
    [
      ...stableOrder("flow", flowReady).map(p => [p, ""]),
      ...stableOrder("green", green).map(p => [p,
        readyNumbers.has(p.number) ? "" : p.mergeable === "CONFLICTING" ? "blocked" : "regate"]),
      ...stableOrder("review", flowJudging).map(p => [p, ""]),
    ],
  ).map(([p, cls]) => prCard(p, cls)).join("");
  el("b-ready").innerHTML = readyHtml;
  el("b-active").innerHTML = active.length
    ? pinnedPRs(stableOrder("active", active)).map(p => prCard(p)).join("")
    : stackedAll.length
      // Empty only because they are hidden, which is a different thing to say
      // than an empty column, and the button to bring them back is right there.
      ? `<div class="empty">${stackedAll.length} stacked, hidden</div>`
      : `<div class="empty">nothing in progress</div>`;
  el("b-stale").innerHTML = stale.length ? pinnedPRs(stableOrder("stale", stale)).map(p => prCard(p)).join("")
    : `<div class="empty">nothing has gone stale</div>`;
}
