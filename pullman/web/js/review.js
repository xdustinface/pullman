"use strict";

/* --- writing to GitHub from the PR view -------------------------------------
   Comments, replies, resolves and reviews post as the board's `gh` user. A review's
   line comments wait on the page, kept in this browser, until it is submitted. */

const REVIEW_DRAFT_KEY = "board.reviewdrafts";
// What each review text box holds, by `repoKey` of its `data-pvr-draft` key. A redraw
// reads it from here, and the copy in this browser brings it back after a reload.
const REVIEW_DRAFTS = new Map(Object.entries(storedIn(REVIEW_DRAFT_KEY)));
// The drafts typed in this page, by the same key. The others came from storage, where another
// tab may have sent them since.
const REVIEW_TYPED = new Set();
// The comment box open under a diff line, as { number, head, path, line, side }, or null.
let REVIEW_BOX = null;
// Threads whose reply box is open, by thread id.
const REVIEW_REPLYING = new Set();
// The Review changes popover: the pull request it was opened on, and the event picked in it.
const REVIEW_POP = { number: null, open: false, event: "COMMENT" };
// Writes on their way to GitHub, by draft key, so a second press sends nothing.
const REVIEW_BUSY = new Set();
// Longer than the 30 seconds the server gives `gh`, so its own error arrives first.
const REVIEW_TIMEOUT_MS = 40000;
// Each review in progress, by repo and pull request: the head its comments were written
// on, and the comments.
const PENDING_REVIEW_KEY = "board.pendingreviews";

const reviewViewer = () => (STATE && STATE.project && STATE.project.viewer) || "";
const reviewMe = () => reviewViewer() || "you";
const reviewDraft = key => REVIEW_DRAFTS.get(repoKey(key)) || "";
const lineBoxKey = box => `line:${box.number}:${box.path}:${box.side}:${box.line}`;
const onLine = at => `${at.side === "LEFT" ? "L" : "R"}${at.line}`;

/* The object this browser keeps under `key`, empty when there is none to read. */
function storedIn(key) {
  try { return JSON.parse(localStorage.getItem(key) || "{}") || {}; } catch (e) { return {}; }
}
/* Returns `id` under this board's project. Boards under one host share storage, and so can a
   later board on the same port. One without a GitHub repo is told apart by its root. */
const repoKey = id => {
  const project = (STATE && STATE.project) || {};
  return `${project.repo || project.root || ""}#${id}`;
};

/* Keeps `text` as the draft of box `key`, or drops the draft when it is empty. */
function keepReviewDraft(key, text) {
  const id = repoKey(key);
  const drafts = storedIn(REVIEW_DRAFT_KEY);
  delete drafts[id];
  if (text) {
    REVIEW_DRAFTS.set(id, text);
    drafts[id] = text;
  } else {
    REVIEW_DRAFTS.delete(id);
    REVIEW_TYPED.delete(id);
  }
  // The latest draft goes last, so the ones dropped first are the longest untouched.
  const kept = Object.fromEntries(Object.entries(drafts).slice(-AGENT_DRAFT_MAX));
  try { localStorage.setItem(REVIEW_DRAFT_KEY, JSON.stringify(kept)); } catch (e) {}
}

/* Returns pull request `number`'s review in progress, empty when there is none. */
function pendingReview(number) {
  const held = storedIn(PENDING_REVIEW_KEY)[repoKey(number)];
  return held && Array.isArray(held.comments) ? held : { head: "", comments: [] };
}

/* Keeps `review` in this browser. Whether it could be stored. */
function savePendingReview(number, review) {
  const all = storedIn(PENDING_REVIEW_KEY);
  if (review.comments.length) all[repoKey(number)] = review;
  else delete all[repoKey(number)];
  try {
    localStorage.setItem(PENDING_REVIEW_KEY, JSON.stringify(all));
    return true;
  } catch (e) {
    return false;
  }
}

function addPendingComment(number, head, comment) {
  const review = pendingReview(number);
  const id = `pending-${Date.now().toString(36)}-${Math.random().toString(36).slice(2, 8)}`;
  return savePendingReview(number, { head, comments: [...review.comments, { id, ...comment, at: now() }] });
}

function dropPendingComments(number, ids) {
  const review = pendingReview(number);
  return savePendingReview(number, { ...review, comments: review.comments.filter(c => !ids.includes(c.id)) });
}

/* Whether `head` is another push than the diff shown, so its line numbers may not match. */
const olderPush = (number, head) => !!(head && PR_FILES && PR_FILES.number === number && PR_FILES.head && PR_FILES.head !== head);

/* The threads Files changed draws on `path`: the conversation's threads, then the
   comments of the review in progress. An outdated thread has no line in this diff, so
   only Conversation shows it. */
function fileThreads(number, path) {
  const conv = (PR_CONV.get(number) || {}).data;
  const live = ((conv && conv.timeline) || []).filter(e => e.kind === "thread" && !e.outdated && e.path === path && e.comments.length);
  const review = pendingReview(number);
  const old = olderPush(number, review.head);
  return [...live, ...review.comments.filter(c => c.path === path).map(c => ({
    id: c.id, pending: true, old, head: review.head, path, line: c.line, side: c.side,
    comments: [{ author: reviewMe(), bot: false, body: c.body, at: c.at }],
  }))];
}

/* The open comment box when it is on `path`, or null. */
function openLineBox(number, path) {
  if (!REVIEW_BOX || REVIEW_BOX.number !== number || REVIEW_BOX.path !== path) return null;
  return { ...REVIEW_BOX, old: olderPush(number, REVIEW_BOX.head) };
}

/* The threads and the open comment box on `path`, for a file with no diff lines to put
   them under. Empty when there are none. */
function loneComments(number, path) {
  const box = openLineBox(number, path);
  const html = fileThreads(number, path).map(t => pvThread(t, true)).join("") + (box ? reviewLineBox(box) : "");
  return html && `<div class="pvlone">${html}</div>`;
}

/* The files that hold a pending comment or the open box but are not in this diff, as
   after a push that reverts a file. */
function strayComments(files) {
  const number = PR_FILES.number;
  const shown = new Set(files.map(f => f.path));
  const paths = new Set(pendingReview(number).comments.map(c => c.path));
  if (REVIEW_BOX && REVIEW_BOX.number === number) paths.add(REVIEW_BOX.path);
  return [...paths].filter(path => !shown.has(path)).map(path =>
    `<section class="pvstray"><header class="pvfh"><span class="pvfpath">${esc(path)}</span><span class="t-mut">No longer in this diff</span></header>
      ${loneComments(number, path)}</section>`).join("");
}

/* A thread's last row: Reply and Resolve, the open reply box, or Delete for a comment
   of the review in progress. */
function reviewFoot(t) {
  const id = esc(t.id);
  if (t.pending) {
    const note = t.old ? `Written on line ${onLine(t)} of ${esc(t.head.slice(0, 7))}, an older push. It posts there when you submit your review.`
      : "Part of your review. It posts when you submit it.";
    return `<div class="pvth-foot"><span class="t-faint">${note}</span><span class="sp"></span>
      <button class="rbtn" data-pvr="discard" data-id="${id}">Delete</button></div>`;
  }
  const key = `reply:${t.id}`;
  if (REVIEW_REPLYING.has(t.id)) {
    const off = REVIEW_BUSY.has(key) ? " disabled" : "";
    return `<div class="pvth-foot col"><textarea class="pvta" data-pvr-draft="${esc(key)}" placeholder="Reply"${off}>${esc(reviewDraft(key))}</textarea>
      <div class="pvrow"><span class="sp"></span><button class="rbtn" data-pvr="reply-cancel" data-id="${id}"${off}>Cancel</button>
      <button class="rbtn go" data-pvr="reply-send" data-id="${id}"${off}>${off ? "Replying…" : "Reply"}</button></div></div>`;
  }
  return `<div class="pvth-foot"><button class="pvreplyfake" data-pvr="reply" data-id="${id}">Reply…</button>
    <button class="rbtn" data-pvr="resolve" data-id="${id}" data-resolved="${!t.resolved}"${REVIEW_BUSY.has(`resolve:${t.id}`) ? " disabled" : ""}>${
      t.resolved ? "Unresolve conversation" : "Resolve conversation"}</button></div>`;
}

/* The comment box under a diff line. */
function reviewLineBox(box) {
  const key = lineBoxKey(box);
  const off = REVIEW_BUSY.has(key) ? " disabled" : "";
  return `<div class="pvcompose">
    <div class="pvcompose-h">Comment on line <b class="mono">${onLine(box)}</b>${box.old ? ` of ${esc(box.head.slice(0, 7))}, an older push` : ""}</div>
    <textarea class="pvta" data-pvr-draft="${esc(key)}" placeholder="Leave a comment"${off}>${esc(reviewDraft(key))}</textarea>
    <div class="pvrow"><span class="t-faint">Markdown is supported.</span><span class="sp"></span>
      <button class="rbtn" data-pvr="compose-cancel"${off}>Cancel</button>
      <button class="rbtn" data-pvr="single"${off}>${off ? "Commenting…" : "Add single comment"}</button>
      <button class="rbtn go" data-pvr="pend"${off}>${pendingReview(box.number).comments.length ? "Add review comment" : "Start a review"}</button></div>
  </div>`;
}

/* The box at the end of a conversation, with `buttons` under it. */
function reviewCommentBox(number, buttons = `<button class="rbtn go" data-pvr="comment">Comment</button>`) {
  const key = `new:${number}`;
  return `<div class="pvtlend"></div>
    <div class="pvit pvnewc">${pvAvatar(reviewMe(), false)}<div class="pvcard"><div class="pvcard-h"><b>Add a comment</b></div>
      <div class="pvnewc-b"><textarea class="pvta tall" data-pvr-draft="${esc(key)}" placeholder="Leave a comment">${esc(reviewDraft(key))}</textarea>
      <div class="pvrow"><span class="t-faint">Markdown is supported.</span><span class="sp"></span>
        ${buttons}</div></div></div></div>`;
}

const reviewPopOpen = number => REVIEW_POP.open && REVIEW_POP.number === number;

function reviewButton(number) {
  const count = pendingReview(number).comments.length;
  return `<button class="rbtn go pvrev" data-pvr="pop" aria-haspopup="dialog">Review changes${
    count ? `<span class="pvpill" title="Pending comments">${count}</span>` : ""}<span class="pvcar">▾</span></button>`;
}

function reviewPopHTML(number) {
  if (!reviewPopOpen(number)) return "";
  const review = pendingReview(number);
  const count = review.comments.length;
  const key = `review:${number}`;
  const off = REVIEW_BUSY.has(key) ? " disabled" : "";
  const pr = viewPull(number);
  // GitHub refuses these two on your own pull request.
  const own = !!(reviewViewer() && pr && pr.author === reviewViewer());
  const option = (event, title, why) => {
    const no = own && event !== "COMMENT";
    return `<label class="pvradio${no ? " off" : ""}"><input type="radio" name="pvr-event" value="${event}" data-pvr="event"${
      REVIEW_POP.event === event ? " checked" : ""}${no ? " disabled" : off}><span><b>${title}</b><small>${no
      ? "Not possible on your own pull request." : why}</small></span></label>`;
  };
  return `<div class="pvpop" role="dialog" aria-label="Finish your review">
    <div class="pvpop-h"><b>Finish your review</b><span class="sp"></span><button class="pvx" data-pvr="pop" title="Close">×</button></div>
    <textarea class="pvta tall" data-pvr-draft="${esc(key)}" placeholder="Leave a comment"${off}>${esc(reviewDraft(key))}</textarea>
    ${option("COMMENT", "Comment", "Submit general feedback without explicit approval.")}
    ${option("APPROVE", "Approve", "Give feedback and approve these changes.")}
    ${option("REQUEST_CHANGES", "Request changes", "Submit feedback that must be addressed before merging.")}
    ${olderPush(number, review.head) ? `<div class="pvpop-note">Your pending comments were written on ${esc(review.head.slice(0, 7))}, an older push.
      They post on that push. GitHub refuses them if a force push replaced it.</div>` : ""}
    <div class="pvpop-f"><span class="t-faint">${!count ? "No line comments in this review."
      : count === 1 ? "1 pending comment goes with it." : `${count} pending comments go with it.`}</span><span class="sp"></span>
      <button class="rbtn" data-pvr="pop">Cancel</button>
      <button class="rbtn go" data-pvr="submit"${off}>${off ? "Submitting…" : "Submit review"}</button></div>
  </div>`;
}

/* Opens or closes the popover. Only the popover is drawn, since a click that closes it
   may be on something in the diff that a redraw would replace. */
function showReviewPop(open) {
  const number = String(PRVIEW);
  if (REVIEW_POP.number !== number) REVIEW_POP.event = "COMMENT";
  Object.assign(REVIEW_POP, { number, open });
  const host = el("pv-reviewpop");
  if (host) host.innerHTML = reviewPopHTML(number);
}

/* Escape closes the popover before anything else in the view. Whether it did. */
function reviewEscape() {
  if (PR_TAB !== "files" || !reviewPopOpen(String(PRVIEW)) || frontView() !== "prview") return false;
  showReviewPop(false);
  return true;
}

const reviewBoxes = key => [...document.querySelectorAll("#prviewbody [data-pvr-draft]")].filter(b => b.dataset.pvrDraft === key);

/* Where the caret is when it is in a review text box, for `putCaret` after a redraw. */
function heldCaret() {
  const at = document.activeElement;
  const key = at && at.dataset && at.dataset.pvrDraft;
  return key ? { key, from: at.selectionStart, to: at.selectionEnd } : null;
}

/* Puts the caret in the visible box of `caret.key`, at its end when no place is given. */
function putCaret(caret) {
  // The redraw may have moved the box the list of people hangs from.
  setTimeout(settlePeople);
  const box = caret && reviewBoxes(caret.key).find(b => !b.closest("[data-pv-pane]").hidden);
  if (!box || box === document.activeElement) return;
  box.focus({ preventScroll: caret.from != null });
  box.setSelectionRange(caret.from ?? box.value.length, caret.to ?? box.value.length);
}

/* Redraws both tabs that show review threads. */
function redrawReview(number) {
  if (String(PRVIEW) !== number) return;
  drawConversation(number);
  renderPRFiles(true);
  renderPRTabs(viewPull(number));
}

/* Sends one write through the board. `key` names its draft, which a failure leaves as
   typed. `apply` shows a write that landed in the conversation at once, and a read then
   brings GitHub's own. `done` clears up after it. Whether it landed. */
async function reviewSend(key, route, payload, apply, done = () => {}) {
  if (REVIEW_BUSY.has(key)) return false;
  const number = payload.pr;
  const hold = on => {
    if (on) REVIEW_BUSY.add(key);
    else REVIEW_BUSY.delete(key);
    redrawReview(number);
    // The box at the end of Conversation is not redrawn with the rest.
    for (const b of reviewBoxes(key)) b.disabled = on;
  };
  hold(true);
  let failed = null;
  if (!FIXTURE) {
    try {
      const res = await fetchWithin(route, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify(payload),
      }, REVIEW_TIMEOUT_MS);
      const body = await res.json().catch(() => ({}));
      if (!res.ok) throw new Error(body.error || `GitHub refused this (${res.status})`);
    } catch (err) {
      failed = err.name === "AbortError" ? "GitHub did not answer in time. Check the conversation before you send it again."
        : String(err.message || err);
    }
  }
  if (!failed) {
    const conv = (PR_CONV.get(number) || {}).data;
    if (conv) apply(conv);
    keepReviewDraft(key, "");
    for (const b of reviewBoxes(key)) b.value = "";
    done();
  }
  hold(false);
  if (failed) toast(failed, null, true);
  // Read after a failure too, since a write that timed out may have landed. With the view
  // closed, only a read under way is followed by another, since it may predate the write.
  const entry = PR_CONV.get(number);
  if (!FIXTURE && (String(PRVIEW) === number || (entry && entry.busy))) refreshConversation(number, viewPull(number), true);
  return !failed;
}

/* The draft's text, or null with a word to the reader when it is empty. */
function draftText(key, empty = "Write the comment first.") {
  const text = reviewDraft(key);
  if (text.trim()) return text;
  toast(empty, null, true);
  return null;
}

const myComment = body => ({ author: reviewMe(), bot: false, body, at: now() });

/* Lets `change` edit the thread `id` of a conversation, if it is still there. */
function onThread(conv, id, change) {
  const thread = conv.timeline.find(e => e.kind === "thread" && e.id === id);
  if (thread) change(thread);
}

// Numbers the entries shown before GitHub's own are read.
let REVIEW_SEQ = 0;

/* A thread as GitHub will answer it for a new comment on a line. */
function newThread({ path, line, side, body }) {
  const f = PR_FILES && (PR_FILES.files || []).find(x => x.path === path);
  const rows = (f && f.rows) || [];
  const i = diffAnchor(rows, line, side);
  return {
    kind: "thread", id: `new-${++REVIEW_SEQ}`, path, line, side, resolved: false, outdated: false, at: now(), comments: [myComment(body)],
    excerpt: rows.slice(Math.max(0, i - 3), i + 1).filter(r => r.type !== "hunk").map(r => ({ kind: r.type, old: r.old, new: r.new, text: r.text })),
  };
}

async function postComment(number) {
  const key = `new:${number}`;
  const body = draftText(key);
  return body != null && reviewSend(key, `${API}pr/comment`, { pr: number, body },
    conv => conv.timeline.push({ kind: "comment", ...myComment(body) }));
}

async function postReply(number, id) {
  const key = `reply:${id}`;
  const body = draftText(key, "Write the reply first.");
  return body != null && reviewSend(key, `${API}pr/reply`, { pr: number, thread: id, body },
    conv => onThread(conv, id, t => t.comments.push(myComment(body))), () => REVIEW_REPLYING.delete(id));
}

function setResolved(number, id, resolved) {
  return reviewSend(`resolve:${id}`, `${API}pr/resolve`, { pr: number, thread: id, resolved },
    conv => onThread(conv, id, t => { t.resolved = resolved; }), () => PR_CONV_OPEN.delete(id));
}

async function postLineComment(box) {
  const { number, head, path, line, side } = box;
  const body = draftText(lineBoxKey(box));
  return body != null && reviewSend(lineBoxKey(box), `${API}pr/line-comment`, { pr: number, head, path, line, side, body },
    // One on an older push may be outdated, which only GitHub knows.
    conv => { if (!olderPush(number, head)) conv.timeline.push(newThread({ path, line, side, body })); },
    () => { if (REVIEW_BOX === box) REVIEW_BOX = null; });
}

/* Moves the box's comment into the review in progress, which waits in this browser. */
function pendLineComment(box) {
  const { number, head, path, line, side } = box;
  const key = lineBoxKey(box);
  const body = draftText(key);
  if (body == null) return false;
  const review = pendingReview(number);
  // GitHub anchors every comment of a review to one commit.
  if (review.comments.length && review.head !== head) {
    toast(`Your pending comments are on another push, ${review.head.slice(0, 7)}. Submit or delete them first, or add this one as a single comment.`, null, true);
    return false;
  }
  if (!addPendingComment(number, head, { path, line, side, body })) {
    toast("This browser could not keep the comment. Add it as a single comment instead.", null, true);
    return false;
  }
  keepReviewDraft(key, "");
  REVIEW_BOX = null;
  redrawReview(number);
  return true;
}

async function submitReview(number) {
  const key = `review:${number}`;
  const review = pendingReview(number);
  const event = REVIEW_POP.event;
  const body = review.comments.length || event === "APPROVE" ? reviewDraft(key)
    : draftText(key, "Write a comment, or add one on a line first.");
  if (body == null) return false;
  const head = review.head || (PR_FILES && PR_FILES.head) || "";
  const comments = review.comments.map(({ path, line, side, body: text }) => ({ path, line, side, body: text }));
  const state = { COMMENT: "COMMENTED", APPROVE: "APPROVED", REQUEST_CHANGES: "CHANGES_REQUESTED" }[event];
  const ok = await reviewSend(key, `${API}pr/review`, { pr: number, head, event, body, comments }, conv => {
    conv.timeline.push({ kind: "review", state, ...myComment(body) });
    if (!olderPush(number, head)) conv.timeline.push(...comments.map(newThread));
  }, () => {
    dropPendingComments(number, review.comments.map(c => c.id));
    if (REVIEW_POP.number === number) Object.assign(REVIEW_POP, { open: false, event: "COMMENT" });
  });
  if (ok) toast(`Review submitted on #${number}`);
  return ok;
}

/* Shows a thread under its line in Files changed. */
function gotoThread(id, path) {
  if (!fileMatches({ path })) FILES_UI.filter = "";
  FILES_UI.fold.delete(path);
  FILES_UI.shown.add(path);
  showPRTab("files");
  const card = [...document.querySelectorAll("#pv-files [data-thread]")].find(c => c.dataset.thread === id);
  if (card) card.scrollIntoView({ block: "center" });
}

// What each `data-pvr` button does, given the button and the pull request's number.
const REVIEW_ACTIONS = {
  event: b => { REVIEW_POP.event = b.value; },
  pop: (b, number) => {
    showReviewPop(!reviewPopOpen(number));
    if (REVIEW_POP.open) putCaret({ key: `review:${number}` });
  },
  submit: (b, number) => submitReview(number),
  comment: (b, number) => postComment(number),
  reply: (b, number) => {
    REVIEW_REPLYING.add(b.dataset.id);
    // Keeps the reply box in sight when the thread is resolved or its round folds.
    PR_CONV_OPEN.add(b.dataset.id);
    redrawReview(number);
    putCaret({ key: `reply:${b.dataset.id}` });
  },
  "reply-cancel": (b, number) => {
    REVIEW_REPLYING.delete(b.dataset.id);
    redrawReview(number);
  },
  "reply-send": (b, number) => postReply(number, b.dataset.id),
  resolve: (b, number) => setResolved(number, b.dataset.id, b.dataset.resolved === "true"),
  compose: (b, number) => {
    REVIEW_BOX = { number, head: PR_FILES.head || "", path: b.dataset.path, line: Number(b.dataset.line), side: b.dataset.side };
    renderPRFiles(true);
    putCaret({ key: lineBoxKey(REVIEW_BOX) });
  },
  "compose-cancel": () => {
    REVIEW_BOX = null;
    renderPRFiles(true);
  },
  single: () => REVIEW_BOX && postLineComment(REVIEW_BOX),
  pend: () => REVIEW_BOX && pendLineComment(REVIEW_BOX),
  discard: (b, number) => {
    dropPendingComments(number, [b.dataset.id]);
    renderPRFiles(true);
  },
  goto: b => gotoThread(b.dataset.id, b.dataset.path),
  step: b => stepThread(Number(b.dataset.step)),
};

/* Clicks in Conversation and Files changed on what folds a thread or writes to GitHub.
   Whether it took the click. */
function reviewClick(ev) {
  const number = String(PRVIEW);
  if (REVIEW_POP.open && !ev.target.closest(".pvpop, .pvrev")) showReviewPop(false);
  const fold = ev.target.closest("[data-pv-fold]");
  const id = fold && fold.dataset.pvFold;
  if (id) {
    if (PR_CONV_OPEN.has(id)) PR_CONV_OPEN.delete(id);
    else PR_CONV_OPEN.add(id);
    redrawReview(number);
    return true;
  }
  const button = ev.target.closest("[data-pvr]");
  const act = button && REVIEW_ACTIONS[button.dataset.pvr];
  if (!act) return false;
  act(button, number);
  return true;
}

/* Keeps what is typed in a review box, so a redraw or a reload puts it back. A thread's
   reply box can be open in both tabs, so the other one follows. */
function reviewInput(ev) {
  const key = ev.target.dataset.pvrDraft;
  if (!key) return;
  REVIEW_TYPED.add(repoKey(key));
  keepReviewDraft(key, ev.target.value);
  for (const b of reviewBoxes(key)) if (b !== ev.target) b.value = ev.target.value;
}

/* --- changing a written text: copy its link, edit, hide, delete or react to it
   The same menu serves the PR view and the issue view. Each write goes through the
   view's home, as `prTaskHome` and `issueTaskHome` give it. */

// The open menu of a text: the text's id, its view's home, and whether it lists the reasons
// to hide the text, or the reactions to pick from.
let TEXT_MENU = null;
// Texts with their editor open, hidden texts the reader unfolded, and texts being written.
const TEXT_EDITING = new Set();
const TEXT_SHOWN = new Set();
const TEXT_BUSY = new Set();
// Why a comment can be hidden, as GitHub's `ReportedContentClassifiers` names it.
const HIDE_REASONS = [["SPAM", "Spam"], ["ABUSE", "Abuse"], ["OFF_TOPIC", "Off-topic"], ["OUTDATED", "Outdated"],
  ["DUPLICATE", "Duplicate"], ["RESOLVED", "Resolved"], ["LOW_QUALITY", "Low quality"]];

// Each reaction's emoji and name, by its name in GitHub's `ReactionContent`.
const REACTIONS = {
  THUMBS_UP: ["\u{1F44D}", "Thumbs up"], THUMBS_DOWN: ["\u{1F44E}", "Thumbs down"], LAUGH: ["\u{1F604}", "Laugh"],
  HOORAY: ["\u{1F389}", "Hooray"], CONFUSED: ["\u{1F615}", "Confused"], HEART: ["\u{2764}\u{FE0F}", "Heart"],
  ROCKET: ["\u{1F680}", "Rocket"], EYES: ["\u{1F440}", "Eyes"],
};

const textHome = node => (node.closest("#issueview") ? issueTaskHome() : prTaskHome());
const editKey = id => `edit:${id}`;
// The draft key of the text an edit started from.
const editBaseKey = id => `editbase:${id}`;
const findText = (home, id) => convTexts(home.data() || {}).find(t => t.id === id);

/* The "⋯" button that opens a text's menu, for a text GitHub gave a link. */
function pvMore(c) {
  if (!c || !c.id || !c.url) return "";
  return `<button class="wmore pvmore" data-text-menu="${esc(c.id)}" aria-haspopup="menu" aria-label="Copy link, edit, hide or delete"
    title="More"${TEXT_BUSY.has(c.id) ? " disabled" : ""}>⋯</button>`;
}

/* The reactions under a text, each a button that adds or takes off the viewer's own, after
   the button that lists them all. Nothing for a text with none that takes none. */
function pvReactions(c) {
  if (!c || !c.id) return "";
  const can = (c.can || []).includes("react"), off = !can || TEXT_BUSY.has(c.id) ? " disabled" : "";
  const given = (c.reactions || []).filter(r => REACTIONS[r.content]);
  if (!can && !given.length) return "";
  const add = can ? `<button class="pvreact add" data-text-act="smile" data-id="${esc(c.id)}" aria-haspopup="menu" aria-label="Add a reaction"
    title="Add a reaction"${off}>${pvIcon(PV_GLYPH.smile)}</button>` : "";
  return `<div class="pvreacts">${add}${given.map(r => {
    const [emoji, name] = REACTIONS[r.content];
    return `<button class="pvreact" data-text-act="react" data-id="${esc(c.id)}" data-reaction="${r.content}" aria-pressed="${r.mine}"
      aria-label="${name}, ${r.count}" title="${name}${r.mine ? ", with yours" : ""}"${off}><span>${emoji}</span>${r.count}</button>`;
  }).join("")}</div>`;
}

/* A text as it is drawn: its editor while it is edited, folded while it is hidden, or as written. */
function pvText(c) {
  const id = c.id && esc(c.id);
  if (c.id && TEXT_EDITING.has(c.id)) {
    const off = TEXT_BUSY.has(c.id) ? " disabled" : "";
    return `<div class="pvedit"><textarea class="pvta tall" data-pvr-draft="${esc(editKey(c.id))}"${off}>${esc(reviewDraft(editKey(c.id)))}</textarea>
      <div class="pvrow"><span class="t-faint">Markdown is supported.</span><span class="sp"></span>
        <button class="rbtn" data-text-act="cancel" data-id="${id}"${off}>Cancel</button>
        <button class="rbtn go" data-text-act="save" data-id="${id}"${off}>${off ? "Updating…" : "Update comment"}</button></div></div>`;
  }
  const shown = pvBody(c) + pvReactions(c);
  if (!c.hidden) return shown;
  const open = TEXT_SHOWN.has(c.id);
  const note = `<div class="pvhidden"><span>${c.hidden === "hidden" ? "This comment was hidden." : `This comment was marked as ${esc(c.hidden)}.`}</span>
    <button class="pvlink" data-text-act="show" data-id="${id}">${open ? "Hide comment" : "Show comment"}</button></div>`;
  return open ? note + shown : note;
}

function textMenuHTML() {
  const c = findText(TEXT_MENU.home, TEXT_MENU.id);
  if (!c) return "";
  const item = (act, name, extra = "") => `<button role="menuitem" data-text-act="${act}" data-id="${esc(c.id)}"${extra}>${name}</button>`;
  if (TEXT_MENU.reasons) {
    return `<div class="ipop-h">Hide as</div>`
      + HIDE_REASONS.map(([reason, name]) => item("hide", name, ` data-reason="${reason}"`)).join("");
  }
  if (TEXT_MENU.react) {
    const mine = content => (c.reactions || []).some(r => r.content === content && r.mine);
    return Object.entries(REACTIONS).map(([content, [emoji, name]]) => `<button role="menuitemcheckbox" aria-checked="${mine(content)}"
      aria-label="${name}" title="${name}" data-text-act="react" data-id="${esc(c.id)}" data-reaction="${content}">${emoji}</button>`).join("");
  }
  const can = c.can || [];
  const writes = [
    can.includes("edit") && item("edit", "Edit"),
    can.includes("hide") && (c.hidden ? item("unhide", "Unhide") : item("reasons", "Hide…")),
    can.includes("delete") && item("delete", "Delete", ` class="bad"`),
  ].filter(Boolean);
  return item("copy", "Copy link") + (writes.length ? `<hr>${writes.join("")}` : "");
}

function closeTextMenu() {
  if (!TEXT_MENU) return false;
  TEXT_MENU = null;
  el("text-menu").hidden = true;
  return true;
}

function showTextMenu(button) {
  const pop = el("text-menu");
  pop.innerHTML = textMenuHTML();
  pop.classList.toggle("reacts", !!TEXT_MENU.react);
  pop.hidden = false;
  placeMenu(pop, button, !TEXT_MENU.react);
}

/* Puts the caret in the shown text box of `caret.key`, in whichever view shows it, at its
   end when no place is given. */
function focusDraft(caret) {
  const box = caret && [...document.querySelectorAll("[data-pvr-draft]")].find(b => b.dataset.pvrDraft === caret.key && !b.closest("[hidden]"));
  if (!box || box === document.activeElement) return;
  box.focus({ preventScroll: caret.from != null });
  box.setSelectionRange(caret.from ?? box.value.length, caret.to ?? box.value.length);
}

/* Shows a change GitHub took in `data`, the view's last read, before the next read brings it. */
function applyText(data, c, act, sent, text) {
  if (act === "edit" || act === "react" || act === "unreact") Object.assign(c, text);
  else if (act === "hide") c.hidden = sent.reason.toLowerCase().replace(/_/g, "-");
  else if (act === "unhide") c.hidden = null;
  else if (act === "delete") {
    const timeline = data.timeline || [];
    const at = timeline.indexOf(c);
    if (at >= 0) timeline.splice(at, 1);
    for (const e of timeline) if (e.kind === "thread") e.comments = e.comments.filter(x => x !== c);
  }
}

/* Opens the editor of text `c`. An edit a reload interrupted goes on, and asks first when the
   text on GitHub is no longer the one it started from. */
async function editText(c, home) {
  const key = editKey(c.id), base = editBaseKey(c.id), now = c.body || "";
  const draft = reviewDraft(key), from = reviewDraft(base);
  let fresh = !draft || draft === from;
  if (!fresh && from !== now) {
    const pick = await askChoice("This comment changed on GitHub since you began your unsent edit. "
      + "Continue the edit? Updating the comment then replaces the newer text.",
      [{ value: "over", label: "Start over", danger: true }, { value: "go", label: "Continue my edit", focus: true }]);
    if (!pick) return;
    fresh = pick === "over";
  }
  if (fresh) keepReviewDraft(key, now);
  keepReviewDraft(base, now);
  TEXT_EDITING.add(c.id);
  home.draw();
  focusDraft({ key });
}

/* Closes the editor of text `id` and forgets its edit. */
function dropEdit(id) {
  TEXT_EDITING.delete(id);
  keepReviewDraft(editKey(id), "");
  keepReviewDraft(editBaseKey(id), "");
}

/* Sends the change `act` of text `id` to GitHub. A failure says why and leaves the
   text as drawn. Whether GitHub took it. */
async function changeText(home, id, act, sent = {}) {
  if (FIXTURE || TEXT_BUSY.has(id) || !findText(home, id)) return false;
  TEXT_BUSY.add(id);
  home.draw();
  let failed = null;
  try {
    const res = await fetchWithin(home.texts, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ ...home.name, id, act, digest: findText(home, id).digest, ...sent }),
    }, PR_TASK_TIMEOUT_MS);
    const body = await res.json().catch(() => ({}));
    if (!res.ok) throw new Error(body.error || `GitHub refused this (${res.status})`);
    // Looked up again, since a read may have replaced the text meanwhile.
    const data = home.data();
    const now = findText(home, id);
    if (now) applyText(data, now, act, sent, body.text);
    if (act === "edit") dropEdit(id);
  } catch (err) {
    failed = err.name === "AbortError" ? "GitHub did not answer in time. Check the text before you change it again."
      : String(err.message || err);
  }
  TEXT_BUSY.delete(id);
  if (failed) toast(failed, null, true);
  home.done(failed);
  return !failed;
}

// What each `data-text-act` button does, given the button, the text, its view's home and the
// menu that was open.
const TEXT_ACTIONS = {
  copy: (b, c) => copySelection(c.url, "link"),
  edit: (b, c, home) => editText(c, home),
  cancel: (b, c, home) => {
    dropEdit(c.id);
    home.draw();
  },
  save: async (b, c, home) => {
    const body = draftText(editKey(c.id));
    if (body == null) return;
    // Read before the question, so the server still refuses a change made while it is open.
    const base = editBaseKey(c.id), now = c.body || "", { digest } = c;
    if (now !== reviewDraft(base)) {
      if (!await askConfirm("This comment changed on GitHub since you began your edit. Updating it replaces the newer text.",
        { ok: "Replace it", danger: true })) return;
      keepReviewDraft(base, now);
    }
    changeText(home, c.id, "edit", { body, digest });
  },
  reasons: () => {
    if (!TEXT_MENU) return;
    TEXT_MENU.reasons = true;
    el("text-menu").innerHTML = textMenuHTML();
  },
  hide: (b, c, home) => changeText(home, c.id, "hide", { reason: b.dataset.reason }),
  unhide: (b, c, home) => changeText(home, c.id, "unhide"),
  delete: async (b, c, home) => {
    if (await askConfirm("Delete this comment? This cannot be undone.", { ok: "Delete", danger: true })) changeText(home, c.id, "delete");
  },
  smile: (b, c, home, menu) => {
    if (menu && menu.react && menu.id === c.id) return;
    TEXT_MENU = { id: c.id, home, react: true };
    showTextMenu(b);
  },
  react: (b, c, home) => {
    const { reaction } = b.dataset;
    const mine = (c.reactions || []).some(r => r.content === reaction && r.mine);
    changeText(home, c.id, mine ? "unreact" : "react", { reason: reaction });
  },
  show: (b, c, home) => {
    if (!TEXT_SHOWN.delete(c.id)) TEXT_SHOWN.add(c.id);
    home.draw();
  },
};

/* Handles a click on a text's "⋯" button, its menus, its reactions or its editor. Any other
   click closes the menu. Whether it was one. */
function textClick(ev) {
  const open = ev.target.closest("[data-text-menu]");
  if (open) {
    const id = open.dataset.textMenu;
    if (TEXT_MENU && TEXT_MENU.id === id && !TEXT_MENU.react) closeTextMenu();
    else {
      TEXT_MENU = { id, home: textHome(open) };
      showTextMenu(open);
    }
    return true;
  }
  const button = ev.target.closest("[data-text-act]");
  const menu = TEXT_MENU;
  if (!(button && button.dataset.textAct === "reasons")) closeTextMenu();
  if (!button) return false;
  const home = button.closest("#text-menu") && menu ? menu.home : textHome(button);
  const c = findText(home, button.dataset.id);
  if (c) TEXT_ACTIONS[button.dataset.textAct](button, c, home, menu);
  return true;
}

const textKey = ev => ev.key === "Escape" && closeTextMenu();
