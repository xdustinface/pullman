"use strict";

/* Whether the reader holds a selection on the board. A render replaces markup
   wholesale, which would destroy it, and skipping one is safe because the next
   poll paints the state already fetched. */
function selectionLive() {
  const sel = window.getSelection();
  if (!sel || sel.isCollapsed || !sel.rangeCount) return false;
  const node = sel.getRangeAt(0).commonAncestorContainer;
  const host = node.nodeType === 1 ? node : node.parentNode;
  return !!(host && host.closest && host.closest("#deck"));
}

/* Draws the whole board, and returns whether it did. */
function render(force) {
  if (!STATE) return false;
  el("boot").hidden = true;
  el("deck").hidden = false;
  // A forced repaint follows a button press, so it never waits on a selection.
  if (!force && selectionLive()) return false;
  renderBand();
  renderMachine();
  // Also draws the work panel, whose cards depend on the pull-request cards drawn.
  renderMergeQueue();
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
    refreshWorkflow();
    return;
  }
  const seq = ++POLL_SEQ;
  try {
    refreshWorkflow();
    const headers = {};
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
    // A tab outlives its source, so reload once when the page on disk changed.
    // The guard keeps a flapping version from looping.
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
  } catch (err) {
    connection(false, "the board is not answering. Is it still running?", "bad");
  }
}

function showBootError(message) {
  if (STATE) return;
  el("boot").textContent = message;
  el("boot").hidden = false;
}
