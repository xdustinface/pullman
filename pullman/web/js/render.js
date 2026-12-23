"use strict";

/* Whether the reader holds a selection inside `within`, the board unless named. A board
   render replaces markup wholesale, which would destroy it, and skipping one is safe
   because the next poll paints the state already fetched. */
function selectionLive(within = "#deck") {
  const sel = window.getSelection();
  if (!sel || sel.isCollapsed || !sel.rangeCount) return false;
  const node = sel.getRangeAt(0).commonAncestorContainer;
  const host = node.nodeType === 1 ? node : node.parentNode;
  return !!(host && host.closest && host.closest(within));
}

// A failed first poll finishes without a snapshot. A later poll can supply it.
let firstRenderDone;
const FIRST_RENDER = new Promise(done => { firstRenderDone = done; });

/* Draws the whole board, and returns whether it did. */
function render(force) {
  if (!STATE) return false;
  el("boot").hidden = true;
  el("deck").classList.remove("starting");
  el("deck").hidden = false;
  // A forced repaint follows a button press, so it never waits on a selection.
  if (!force && selectionLive()) return false;
  renderBand();
  renderMachine();
  // Also draws the Tasks tab.
  renderMergeQueue();
  const noRuns = appRuns().length === 0;
  el("runnerbtn").hidden = noRuns;
  const running = appRuns().filter(run => run.live).length;
  el("runner-count").textContent = running || "";
  el("runnerbtn").title = running ? `App runner · ${running} active` : "App runner";
  if (el("pv-runner")) el("pv-runner").hidden = noRuns;
  if (BOARD_KEYS_SHOWN) showBoardKeys(true);
  renderRunner();
  renderPRView();
  firstRenderDone();
  return true;
}

function tickAges() {
  if (!STATE) return;
  const t = now();
  document.querySelectorAll(".age-live").forEach(node => {
    const since = node.getAttribute("data-since");
    if (!since) return;
    node.textContent = node.getAttribute("data-short") === "1"
      ? fmtShort(t - Number(since))
      : fmtAge(t - Number(since));
  });
  document.querySelectorAll(".until-live").forEach(node => {
    const until = node.getAttribute("data-until");
    if (until) node.textContent = fmtAge(Number(until) - t);
  });
  // Nothing else redraws an idle conversation, and after midnight its times need their day.
  // The view outlives its markup while another pull request view mounts.
  if (AGENT_VIEW && el("agv-tx") && !sameDay(AGENT_VIEW.drawn, t)) agentRender();
}

function connection(ok, message, tone) {
  CONNECTION = { ok, message, tone: tone || "" };
  if (STATE) renderBand();
}

/* How long the board may go unanswered before it reads as down. A board restarting
   in place is back sooner. */
const BOARD_OUTAGE_GRACE_MS = 6000;
// When the first unanswered request was sent, or 0 while the board answers.
let BOARD_OUT_SINCE = 0;

function boardUnreachable(asked) {
  if (!BOARD_OUT_SINCE) BOARD_OUT_SINCE = asked;
  if (Date.now() - BOARD_OUT_SINCE < BOARD_OUTAGE_GRACE_MS) connection(false, "reconnecting…", "");
  else connection(false, "the board is not answering. Is it still running?", "bad");
}

// The poll asking the board now, and the one queued to start once it ends.
let POLL_RUNNING = null;
let POLL_QUEUED = null;

/* Reads the board's snapshot and draws it. Only one poll asks at a time, so a slow board is
   not asked again every tick. A call meanwhile waits for one queued poll, which starts once
   the running one ends, so a caller always sees an answer asked after its call. */
function poll() {
  if (!POLL_RUNNING) {
    POLL_RUNNING = pollOnce().finally(() => { POLL_RUNNING = null; });
    return POLL_RUNNING;
  }
  if (!POLL_QUEUED) POLL_QUEUED = POLL_RUNNING.then(() => { POLL_QUEUED = null; return poll(); });
  return POLL_QUEUED;
}

async function pollOnce() {
  if (FIXTURE) {
    STATE = FIXTURE_STATE;
    FETCHED_AT = Date.now() / 1000;
    connection(true, `fixture · ${SCENARIO}`, "");
    render();
    refreshWorkflow();
    return;
  }
  const seq = ++POLL_SEQ;
  try {
    refreshWorkflow();
    const headers = {};
    if (ETAG) headers["If-None-Match"] = ETAG;
    const asked = Date.now();
    let res;
    try {
      res = await fetchWithin(`${API}state${stateQuery()}`, { headers, cache: "no-store" }, POLL_TIMEOUT_MS);
    } catch (err) {
      boardUnreachable(asked);
      return;
    }
    BOARD_OUT_SINCE = 0;
    if (res.status === 304) {
      POLL_TAKEN = Math.max(POLL_TAKEN, seq);
      settleConfirmed(seq);
      if (reloadForNewPage()) return;
      if (!CONTENT_VERSION) drawState();
      connection(true, "up to date", "");
      return;
    }
    if (res.status === 401) {
      connection(false, "wrong or missing token. Reopen the URL the board printed.", "bad");
      showBootError("This page needs the token the board printed when it started. Reopen that URL.");
      return;
    }
    if (!res.ok) { connection(false, `the board answered ${res.status}`, "bad"); return; }
    const state = await res.json();
    const fetched = Date.now() / 1000;
    if (!STATE) await SPLASH_HELD;
    // Polls can overlap, and a slow one would put back what a newer answer replaced.
    if (seq < POLL_TAKEN) return;
    POLL_TAKEN = seq;
    ETAG = res.headers.get("ETag");
    STATE = state;
    FETCHED_AT = fetched;
    settleConfirmed(seq);
    if (reloadForNewPage()) return;
    drawState();
  } catch (err) {
    connection(false, "the board is not answering. Is it still running?", "bad");
  }
}

// How long after the last keystroke a reload may interrupt.
const TYPING_PAUSE_MS = 5000;
let LAST_TYPED = -Infinity;
document.addEventListener("input", () => { LAST_TYPED = performance.now(); }, true);
// A terminal cancels the keys it takes, so no `input` event follows them.
document.addEventListener("keydown", ev => {
  if (ev.target?.closest?.(".xterm")) LAST_TYPED = performance.now();
}, true);
// These boxes bring their text back after a reload from storage, so `holdsUnstoredDraft` compares
// them with it. An open line box does not come back, so it holds the reload while it has text.
const DRAFT_BOXES = "#agv-in, [data-pvr-draft]";
// A configuration field starts with its saved value, so `filesDrafted` tells whether it was edited.
const WRITING_BOXES = "textarea:not([data-file-key]), prompt-field, input.askinput, input[data-agown], input[data-coown], #acct-code";
// Prompt boxes that come back with their tab or drawer. A closed Up next has none left.
const TAB_BOXES = "#pv-backlog prompt-field, #agv-upnext:not([hidden]) [data-upedit]";

/* The questions of the open agent, and of the coordinator, that still wait for an answer. */
const waitingRequests = () => (AGENT_VIEW ? agentPending(AGENT_VIEW.m) : []);
const waitingNeeds = () => (((coordState() || {}).report || {}).needs_you || []).filter(n => coordAnswered(n) == null);

/* Whether a question still waiting has an own answer typed. A card draws only its open tab's
   box, so the answers on its other tabs are looked up where they are kept. */
function holdsOwnAnswer() {
  const typed = text => !!String(text || "").trim();
  if (waitingRequests().some(r => Object.values((AGENT_VIEW.asks[r.request] || {}).own || {}).some(typed))) return true;
  return waitingNeeds().some(n => typed(COORD_OWN.get(coordKey(n))));
}

/* Whether the agent composer, or a review box typed in, holds text that a reload would not bring
   back. Another tab can have replaced or dropped its stored draft, or storing it failed. A review
   box counts off screen too, since it is drawn again from `REVIEW_DRAFTS`. The open line box
   counts even when stored, since its line can be gone from the diff after a push. */
function holdsUnstoredDraft() {
  // A text box turns the CRLF of a comment from GitHub into a plain newline.
  const plain = text => String(text || "").replace(/\r\n?/g, "\n").trim();
  const unstored = (text, stored) => !!plain(text) && plain(text) !== plain(stored);
  const v = AGENT_VIEW;
  // A recalled message is never stored, only the draft it took the place of.
  if (v && unstored(v.recall ? v.recall.draft : el("agv-in")?.value, agentDrafts()[v.session])) return true;
  if (REVIEW_BOX && reviewDraft(lineBoxKey(REVIEW_BOX)).trim()) return true;
  const drafts = storedIn(REVIEW_DRAFT_KEY);
  return [...REVIEW_TYPED].some(id => unstored(REVIEW_DRAFTS.get(id), drafts[id]));
}

/* Whether `box` has a file that did not arrive, which only this page can send again. */
const lostFile = box => !!box?.files?.("failed").length;

/* Whether the answer box of a question still waiting has such a file, on screen or not. The box
   of an answered question can stay in the page. */
function answerLostFile() {
  return [...document.querySelectorAll("prompt-field[data-coown], prompt-field[data-agown]")].filter(lostFile)
    .some(({ dataset }) => (dataset.agown !== undefined
      ? waitingRequests().some(r => String(r.request) === dataset.agown)
      : waitingNeeds().some(n => coordKey(n) === dataset.keep)));
}

/* Whether a reload now would interrupt typing, stop an upload, empty an open form or lose a
   prompt that only this page holds. */
function isWriting() {
  if (performance.now() - LAST_TYPED < TYPING_PAUSE_MS) return true;
  if (document.querySelector("[data-attaching]") || [...CHIPS.values()].some(c => c.state === "sending")) return true;
  if (PROMPTS_HELD || TOAST_STAYS || filesDrafted()) return true;
  // The draft of a review, comment or edit being sent is dropped only once GitHub took it.
  if (REVIEW_BUSY.size || TEXT_BUSY.size || ISSUE_SAYING.size) return true;
  if (holdsOwnAnswer() || holdsUnstoredDraft()) return true;
  // Text of a Chat box that is not in storage, or its file that did not arrive, on screen or not.
  if ([...ASK_DRAFTS.values()].some(draft => draft.text.trim()) || [ASK_TAB, QUICK_ASK].some(pane => lostFile(pane?.field))) return true;
  // A draft keeps only text, and the New task sheet keeps its file, or text not stored, while shut.
  if (composeHoldsFile() || composeUnstored() || (AGENT_VIEW && lostFile(el("agv-in")))) return true;
  // Hidden behind the coordinator's terminal or another tab, these boxes keep their text.
  // The markup of a closed view stays in the page, but its text can never come back.
  if (PRVIEW_BUILT && (startCardUsed() || el("cv-msg")?.value.trim() || lostFile(el("cv-msg")) || answerLostFile())) return true;
  // One of these opens with the saved prompt in it, which is no unsent text.
  if (PRVIEW_BUILT && [...document.querySelectorAll(TAB_BOXES)].some(box =>
    (box.value.trim() && box.value !== box.defaultValue) || lostFile(box))) return true;
  // A file that did not arrive is a chip without text.
  return [...document.querySelectorAll(WRITING_BOXES)].some(box =>
    (box.value.trim() || box.querySelector("[data-chip]")) && box.getClientRects().length && !box.matches(DRAFT_BOXES) && !box.closest(".xterm"));
}

/* Reloads once when the page on disk changed, since a tab outlives its source. Waits while
   something is being written. Returns whether the page is about to reload. */
function reloadForNewPage() {
  if (!STATE || !STATE.page_version) return false;
  if (!PAGE_VERSION) PAGE_VERSION = STATE.page_version;
  if (STATE.page_version === PAGE_VERSION || RELOADING || isWriting()) return false;
  RELOADING = true;
  connection(true, "the board was updated, reloading", "");
  setTimeout(() => location.reload(), 250);
  return true;
}

/* Draws the snapshot in `STATE` once it is taken as current. */
function drawState() {
  connection(true, "live", "");
  settleRun();
  // Nothing the deck draws has moved, so only the freshness chips repaint. A
  // full repaint still runs every few seconds, for what the hash cannot see,
  // such as an age crossing a threshold.
  if (!repaintNeeded(STATE.content_version, CONTENT_VERSION,
                     performance.now() - LAST_FULL_RENDER)) {
    refreshStamps();
    return;
  }
  // Recorded only once drawn, since `render` declines during a selection.
  if (render()) {
    CONTENT_VERSION = STATE.content_version || null;
    LAST_FULL_RENDER = performance.now();
  }
  placeMagWarning();
}

function showBootError(message) {
  if (STATE) return;
  el("boot").textContent = message;
  el("boot").hidden = false;
}
