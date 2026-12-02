"use strict";

/* Whether the reader is holding a selection anywhere on the board.

   Every render below replaces markup wholesale, and replacing the node a
   selection lives in destroys the selection — so a poll landing mid-drag pulls
   the text out from under the reader. That is what makes copying anything here
   feel broken: the board repaints on a timer, so on a busy machine there is
   almost always one arriving. The runner had its own guard for this; the same
   reasoning applies to every panel, so it is answered once, here.

   Skipping a render is safe in a way that skipping a fetch would not be: the
   state behind it is already updated, so the next poll after the selection is
   released paints the current answer rather than a stale one. */
function selectionLive() {
  const sel = window.getSelection();
  if (!sel || sel.isCollapsed || !sel.rangeCount) return false;
  const node = sel.getRangeAt(0).commonAncestorContainer;
  const host = node.nodeType === 1 ? node : node.parentNode;
  return !!(host && host.closest && host.closest("#deck"));
}

/* Draws the whole board. Answers whether it did: a caller banking the version
   it has just drawn needs to know that the refusal below happened. */
function render(force) {
  if (!STATE) return false;
  // After the visibility flip, never before it: those two lines are what takes
  // the board off its loading screen, and a selection cannot exist until they
  // have run at least once.
  el("boot").hidden = true;
  el("deck").hidden = false;
  // A poll landing mid-drag would pull the text out from under whoever is
  // reading it, so an unasked-for repaint waits. A repaint somebody just asked
  // for by pressing a button does not: they acted, and the board owes them the
  // result rather than whatever the last poll drew.
  if (!force && selectionLive()) return false;
  renderBand();
  renderMachine();
  // Draws the work panel too, because which cards that panel holds is decided
  // by which pull-request cards the queue just drew.
  renderMergeQueue();
  // Both entry points follow one rule, so the board and a session can never
  // disagree about whether the runner is reachable.
  const noRuns = appRuns().length === 0;
  el("runnerbtn").hidden = noRuns;
  if (el("pv-runner")) el("pv-runner").hidden = noRuns;
  renderRunner();
  renderPRView();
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
}

function connection(ok, message, tone) {
  CONNECTION = { ok, message, tone: tone || "" };
  if (STATE) renderBand();
}

async function poll() {
  if (FIXTURE) {
    STATE = FIXTURE_STATE;
    FETCHED_AT = Date.now() / 1000;
    connection(true, `fixture · ${SCENARIO}`, "");
    render();
    return;
  }
  const seq = ++POLL_SEQ;
  try {
    refreshWorkflow();
    const headers = { "X-Board-Token": TOKEN };
    if (ETAG) headers["If-None-Match"] = ETAG;
    const res = await fetchWithin("/api/state", { headers, cache: "no-store" }, POLL_TIMEOUT_MS);
    if (res.status === 304) { settleRemovals(seq); connection(true, "up to date", ""); return; }
    if (res.status === 401) {
      connection(false, "wrong or missing token. Reopen the URL the board printed.", "bad");
      showBootError("This page needs the token the board printed when it started. Reopen that URL.");
      return;
    }
    if (!res.ok) { connection(false, `the board answered ${res.status}`, "bad"); return; }
    ETAG = res.headers.get("ETag");
    STATE = await res.json();
    FETCHED_AT = Date.now() / 1000;
    settleRemovals(seq);
    // This page outlives its own source: it polls for data for hours through
    // whatever stylesheet and script the tab happened to boot with, so an
    // edited board keeps rendering the old one and looks exactly like a fix
    // that did not work. When the file on disk differs from the one this tab
    // was served, reload — once, guarded, so a flapping version cannot put the
    // page in a reload loop.
    if (STATE.page_version) {
      if (!PAGE_VERSION) PAGE_VERSION = STATE.page_version;
      else if (STATE.page_version !== PAGE_VERSION && !RELOADING) {
        RELOADING = true;
        connection(true, "the board was updated — reloading", "");
        setTimeout(() => location.reload(), 250);
        return;
      }
    }
    connection(true, "live", "");
    // Nothing the deck draws has moved: repaint the freshness chips and stop
    // there. The board reports this separately from the ETag because the ETag
    // covers those chips on purpose and so never matches — see `content_version`
    // in server.py. A board that does not send one renders as it always did.
    //
    // Never for longer than the floor, though. This is an optimisation over a
    // hash of what the server sent, and anything the board draws that the hash
    // cannot see — a rendered age, a threshold the wall clock crosses, a fault
    // that skipped a render once — would otherwise sit wrong on screen until
    // the next real change, which on a quiet board is minutes. A full repaint
    // every few seconds keeps that bounded and still spares most of them.
    if (!repaintNeeded(STATE.content_version, CONTENT_VERSION,
                       performance.now() - LAST_FULL_RENDER)) {
      refreshStamps();
      return;
    }
    // Recorded only once the deck has actually been drawn. `render` declines
    // while the reader is holding a selection, and a version banked through
    // that refusal would have the next poll take the cheap path above over
    // content this page never painted.
    if (render()) {
      CONTENT_VERSION = STATE.content_version || null;
      LAST_FULL_RENDER = performance.now();
    }
    placeMagWarning();
    if (!FIT_REPORTED) { FIT_REPORTED = true; reportFit(); }
  } catch (err) {
    connection(false, "the board is not answering. Is it still running?", "bad");
  }
}

function showBootError(message) {
  if (STATE) return;
  el("boot").textContent = message;
  el("boot").hidden = false;
}
