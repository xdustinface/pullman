"use strict";

// ---------------------------------------------------------------------------
// Toast + actions
// ---------------------------------------------------------------------------
let toastTimer = null;
let undoFn = null;

function toast(text, undo, bad, label) {
  el("toast-text").textContent = text;
  el("toast").hidden = false;
  el("toast").classList.toggle("bad", !!bad);
  undoFn = undo || null;
  // The word on the button belongs to whatever offered the action. Undo is the
  // default because it was the only one for a long time, not because it is the
  // only thing an action can be.
  el("toast-undo").textContent = label || "Undo";
  el("toast-undo").style.display = undo ? "" : "none";
  clearTimeout(toastTimer);
  toastTimer = setTimeout(() => { el("toast").hidden = true; }, 6000);
}
el("toast-undo").addEventListener("click", () => {
  const fn = undoFn;
  el("toast").hidden = true;
  undoFn = null;
  if (fn) fn();
});

/* A script error on this page used to be completely invisible. It kills the
   function it happens in and nothing else, so the board goes on looking healthy
   while one thing quietly stopped working — a view that never finishes building,
   a terminal that never mounts and so never takes the caret. Inside an `async`
   function it is worse still: the throw becomes a rejected promise nobody reads,
   so it never even reaches the console.

   That is how reading an undeclared global went unnoticed. The read sat in the
   middle of `showNoSession`, which had already torn the terminal down before it
   got there, so opening a pull request left an empty pane that swallowed
   everything typed into it and said nothing. A board that reports it broke is
   worth far more than one that looks fine, so every escaped error is shown. */
const SCRIPT_ERRORS_SEEN = new Set();
function reportScriptError(err) {
  const detail = err && err.stack ? String(err.stack).split("\n").slice(0, 2).join(" ")
    : String(err && err.message ? err.message : err);
  // Deduped by text: the faults this catches sit in polls and re-fire every few
  // seconds, and a toast per tick would bury the board rather than describe it.
  if (SCRIPT_ERRORS_SEEN.has(detail)) return;
  SCRIPT_ERRORS_SEEN.add(detail);
  console.error(err);
  toast(`the board hit a script error, so something on this page has stopped working: ${detail}`,
    null, true);
}
window.addEventListener("error", ev => reportScriptError(ev.error || ev.message));
window.addEventListener("unhandledrejection", ev => reportScriptError(ev.reason));

async function reprioritize(pid, arrival, to, from, pool) {
  if (FIXTURE) {
    const queues = [FIXTURE_STATE.panels.lanes.data]
      .concat((FIXTURE_STATE.panels.lanes_extra.data || []).map(p => p.data));
    const waiter = queues.flatMap(q => (q && q.waiters) || [])
      .find(w => String(w.pid) === String(pid));
    if (waiter) waiter.priority = to;
    toast(`pid ${pid} moved to ${to} priority. Fixture, so nothing ran.`,
      from ? () => reprioritize(pid, arrival, from, null, pool) : null);
    render();
    return;
  }
  try {
    const res = await fetch("/api/reprioritize", {
      method: "POST",
      headers: { "Content-Type": "application/json", "X-Board-Token": TOKEN },
      // The pool travels with the request: with more than one queue, a rewrite
      // that does not name its own would land in the control script's default.
      body: JSON.stringify({
        pid: Number(pid), arrival: Number(arrival), priority: to, pool: pool || undefined,
      }),
    });
    const body = await res.json().catch(() => ({}));
    if (res.ok && body.ok) {
      toast(`pid ${pid} moved to ${to} priority`,
        from ? () => reprioritize(pid, arrival, from, null, pool) : null);
    } else {
      toast(body.message || body.error || `the control script refused this (${res.status})`, null, true);
    }
  } catch (err) {
    toast(`the board could not reach the control script: ${err}`, null, true);
  }
  ETAG = null;
  poll();
}

document.addEventListener("click", ev => {
  const td = ev.target.closest("[data-todo]");
  if (td) {
    todoAction(td.dataset.todo, td.dataset.id);
    return;
  }
  // Before the card-open handler: the dismiss button sits inside a clickable
  // card, and dismissing must never also open the view it is removing.
  const pin = ev.target.closest("[data-pr-pin]");
  if (pin) {
    ev.stopPropagation();
    pinPR(pin.dataset.prPin);
    return;
  }
  const park = ev.target.closest("[data-pr-park]");
  if (park) {
    ev.stopPropagation();
    parkPR(park.dataset.prPark);
    return;
  }
  const restore = ev.target.closest("[data-pr-restore]");
  if (restore) {
    ev.stopPropagation();
    restorePR(restore.dataset.prRestore);
    return;
  }
  const dis = ev.target.closest("[data-pr-dismiss]");
  if (dis) {
    ev.stopPropagation();
    dismissPR(dis.dataset.prDismiss);
    return;
  }
  // The overview is drawn as the row's sibling rather than inside it, so a
  // click on its buttons never reaches this and cannot fold it shut.
  const ghRow = ev.target.closest("[data-gh-open]");
  if (ghRow) {
    const n = Number(ghRow.dataset.ghOpen);
    GH_SEARCH.open = GH_SEARCH.open === n ? null : n;
    renderMergeQueue();
    return;
  }
  // Through the board's `pbcopy`, as a terminal copy is: the web view refuses
  // some clipboard writes outright, and the board says whether it landed.
  const copy = ev.target.closest("[data-copy]");
  if (copy) {
    copySelection(copy.getAttribute("data-copy"));
    return;
  }
  if (ev.target.closest("[data-stacked]")) { toggleStacked(); return; }
  if (ev.target.closest("[data-stale]")) { toggleStale(); return; }
  if (ev.target.closest("#askbtn")) { openAsk(false); return; }
  if (ev.target.closest("#coordbtn")) { openCoordinator(false); return; }
  if (ev.target.closest("#pv-fresh")) {
    if (PRVIEW === `work:${COORD_SESSION}`) openCoordinator(true); else openAsk(true);
    return;
  }
  if (ev.target.closest("#devred")) {
    const data = panel("dev_red").data || {};
    const lead = (data.supervisor || {}).lead;
    if (data.lead_session && lead && lead !== "absent") openWorkSession(data.lead_session);
    else toast("no dev-red lead session is running", null, true);
    return;
  }
  if (ev.target.closest("#mq-refresh")) { refreshMergeQueue(); return; }
  const prio = ev.target.closest("[data-prio]");
  if (prio) {
    reprioritize(prio.dataset.prio, prio.dataset.arrival, prio.dataset.to, prio.dataset.from,
      prio.dataset.pool);
    return;
  }
  // The runner's controls route through here for the same reason everything
  // else does: this whole script is an IIFE, so nothing in it is global and an
  // inline handler could never resolve the function it names.
  const act = ev.target.closest("[data-runner]");
  if (act) {
    runnerAction(act.dataset.runner);
    return;
  }
  const dev = ev.target.closest("[data-runner-dev]");
  if (dev) {
    RUNNER_DEV = dev.dataset.runnerDev;
    setViewHash(`runner=${RUNNER_DEV}`);
    // Forced: the other device's panel is different content at the same
    // signature slot, so the no-op guard would otherwise hold the old one.
    renderRunner(true);
    return;
  }
  const view = ev.target.closest("[data-log-view]");
  if (view) {
    LOG_VIEW = view.dataset.logView;
    // Choosing a view by hand pins it: the run may still change phase under the
    // reader, and yanking the log out from under someone who just asked for the
    // other half is worse than showing them a stale half.
    LOG_VIEW_PINNED = true;
    renderRunner(true);
    return;
  }
  const pick = ev.target.closest("[data-runner-pr]");
  if (pick) {
    choosePR(pick.dataset.runnerPr);
    return;
  }
  const laneAct = ev.target.closest("[data-lane]");
  if (laneAct) {
    const wanted = LANE_PENDING && LANE_PENDING.wanted;
    const stop = LANE_PENDING ? [...LANE_PENDING.lanes] : [];
    const apply = laneAct.dataset.lane === "apply";
    closeLaneDialog();
    if (apply && wanted) setBoardLanes(wanted, stop, true);
    return;
  }
  if (ev.target.closest("[data-pv=close]")) { closePRView(); return; }
  const viewKind = ev.target.closest("[data-view-kind]");
  if (viewKind) {
    const kind = viewKind.dataset.viewKind;
    mountTerminal(`patchly-pr-${PRVIEW}${kind === "main" ? "" : "-" + kind}`, true);
    renderPRView();
    return;
  }
  const past = ev.target.closest("[data-past]");
  if (past) {
    ev.stopPropagation();
    prAction(past.dataset.past === "converge" ? "reopen-converge" : "reopen-review",
      past.dataset.cid);
    return;
  }
  const bl = ev.target.closest("[data-bl]");
  if (bl) {
    ev.stopPropagation();
    backlogAction(bl.dataset.bl, bl.dataset.id);
    return;
  }
  const pvAct = ev.target.closest("[data-pv-act]");
  if (pvAct) { prAction(pvAct.dataset.pvAct); return; }
  const mergeB = ev.target.closest("[data-merge]");
  if (mergeB) {
    const pr = mergeB.dataset.merge;
    // The second click of a double click is the confirmation too, armed or
    // not: it often lands before the first click's re-render has finished.
    if (!mergeArmed(pr) && ev.detail < 2) {
      MERGE_ARMED = { pr: String(pr), until: Date.now() + 5000 };
      renderMergeQueue();
      renderPRView();
      // Disarm on its own if the second click never comes, so an armed button
      // is never lying in wait minutes later.
      setTimeout(() => {
        if (MERGE_ARMED && !mergeArmed(MERGE_ARMED.pr)) {
          MERGE_ARMED = null;
          renderMergeQueue();
          renderPRView();
        }
      }, 5200);
      return;
    }
    confirmMerge(pr);
    return;
  }
  const pvGate = ev.target.closest("[data-pv-gate]");
  if (pvGate) {
    const pr = PRVIEW;
    toast(`starting the gate for #${pr}…`);
    fetch("/api/gate", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ pr }),
    }).then(async res => {
      const body = await res.json().catch(() => ({}));
      toast(body.message || body.error || "gate request answered", null, !res.ok);
      refreshWorkflow(true);
    }).catch(err => toast(`the board could not start the gate: ${err}`, null, true));
    return;
  }
  const pvRun = ev.target.closest("[data-pv-devrun]");
  if (pvRun) {
    // Read the PR before closing: closing is what clears it. The run then goes
    // through the runner, which is the one place a build's state lives, so the
    // same run reads the same wherever it was opened from.
    const number = PRVIEW;
    const picked = (el("pv-device") || {}).value;
    if (!picked) { toast("no device is available to run on", null, true); return; }
    const lane = deviceLane(picked);
    RUN_DEVICE[lane] = picked;
    RUNNER_FROM_PR = number;
    RUNNER_DEV = lane;
    // Straight to the run. `choosePR` is what starts it; the runner screen was
    // only ever a detour, and the PR window stays open so the reader keeps the
    // thing they pressed the button from. The toast reports what happened.
    choosePR(number);
    return;
  }
  // The card is the affordance, but a link inside it still means that link.
  const card = ev.target.closest("[data-pr-open]");
  if (card && !ev.target.closest("a, button")) {
    openPRView(card.dataset.prOpen);
    return;
  }
  // Clicking the palette's backdrop, but not its card, dismisses it.
  if (ev.target.id === "palette") closePalette();
});
