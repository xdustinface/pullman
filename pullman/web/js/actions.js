"use strict";

// ---------------------------------------------------------------------------
// Toast + actions
// ---------------------------------------------------------------------------
let toastTimer = null;
let undoFn = null;

function toast(text, undo, bad, label, seconds = 6) {
  el("toast-text").textContent = text;
  el("toast").hidden = false;
  el("toast").classList.toggle("bad", !!bad);
  undoFn = undo || null;
  el("toast-undo").textContent = label || "Undo";
  el("toast-undo").style.display = undo ? "" : "none";
  clearTimeout(toastTimer);
  toastTimer = setTimeout(() => { el("toast").hidden = true; }, seconds * 1000);
}
el("toast-undo").addEventListener("click", () => {
  const fn = undoFn;
  el("toast").hidden = true;
  undoFn = null;
  if (fn) fn();
});

/* The page's own confirm and prompt. A desktop shell's web view may not draw the
   native ones, and Tauri's on macOS answers every confirm with false unseen. */
let ASK_OPEN = null;

// Resolves to true or false, or with `value` set, to the text entered or null.
// With `choices` it shows one button per choice in place of OK, and resolves to the
// `value` of the one pressed, or null on Cancel.
// `list` items, each `{ name, note }`, are drawn as entries below the question.
function askOpen(text, { ok = "OK", cancel = "Cancel", danger = false, value = null, choices = null, list = [] } = {}) {
  // A second question answers the first with a cancel.
  askClose(false);
  const typing = value !== null;
  const input = el("ask-input");
  el("ask-text").textContent = text;
  el("ask-list").hidden = !list.length;
  el("ask-list").innerHTML = list.map(i =>
    `<div><dt>${esc(i.name)}</dt>${i.note ? `<dd>${esc(i.note)}</dd>` : ""}</div>`).join("");
  input.hidden = !typing;
  input.value = typing ? value : "";
  el("ask-ok").textContent = ok;
  el("ask-ok").className = `rbtn ${danger ? "stop" : "go"}`;
  el("ask-ok").hidden = !!choices;
  el("ask-cancel").textContent = cancel;
  const picks = (choices || []).map(c => {
    const btn = document.createElement("button");
    btn.className = c.danger ? "rbtn stop" : "rbtn";
    btn.textContent = c.label;
    btn.dataset.askChoice = c.value;
    btn.addEventListener("click", () => askClose(true, c.value));
    return btn;
  });
  el("ask-choices").replaceChildren(...picks);
  el("ask-card").setAttribute("role", typing ? "dialog" : "alertdialog");
  const back = document.activeElement;
  el("askdim").hidden = false;
  if (typing) { input.focus(); input.select(); }
  else if (picks.length) (picks.find((_, i) => choices[i].focus) || picks[0]).focus();
  else el("ask-ok").focus();
  return new Promise(resolve => { ASK_OPEN = { resolve, typing, choosing: picks.length > 0, back }; });
}

function askClose(yes, choice = null) {
  const open = ASK_OPEN;
  if (!open) return;
  ASK_OPEN = null;
  el("askdim").hidden = true;
  if (open.back && typeof open.back.focus === "function") open.back.focus();
  open.resolve(open.choosing ? (yes ? choice : null)
    : open.typing ? (yes ? el("ask-input").value : null) : yes);
}

function askConfirm(text, opts = {}) { return askOpen(text, { ...opts, value: null }); }
function askText(label, value = "", opts = {}) { return askOpen(label, { ...opts, value: String(value) }); }
function askChoice(text, choices, opts = {}) { return askOpen(text, { ...opts, value: null, choices }); }

el("ask-ok").addEventListener("click", () => askClose(true));
el("ask-cancel").addEventListener("click", () => askClose(false));
// Capture phase, so no key reaches the board's shortcuts or the view behind.
document.addEventListener("keydown", ev => {
  if (!ASK_OPEN) return;
  ev.stopPropagation();
  if (ev.key === "Escape") {
    ev.preventDefault();
    askClose(false);
  } else if (ev.key === "Enter" && !ev.isComposing) {
    ev.preventDefault();
    const pick = ev.target && ev.target.dataset && ev.target.dataset.askChoice;
    if (ASK_OPEN.choosing) askClose(pick != null, pick);
    else askClose(ev.target !== el("ask-cancel"));
  } else if (ev.key === "Tab") {
    ev.preventDefault();
    const stops = [el("ask-input"), el("ask-cancel"), ...el("ask-choices").children, el("ask-ok")]
      .filter(n => !n.hidden);
    const at = stops.indexOf(document.activeElement);
    const step = ev.shiftKey ? stops.length - 1 : 1;
    stops[at < 0 ? (ev.shiftKey ? stops.length - 1 : 0) : (at + step) % stops.length].focus();
  }
}, true);

/* Every escaped script error is shown. One kills only the function it is in,
   and inside an `async` function it never reaches the console, so the board
   would otherwise look healthy while part of it has stopped working. */
const SCRIPT_ERRORS_SEEN = new Set();
function reportScriptError(err) {
  const message = String(err && err.message ? err.message : err);
  const frames = err && err.stack ? String(err.stack).split("\n").filter(Boolean) : [];
  // WebKit's stack holds only the frames, so the message goes in front of them there.
  const lines = frames.length && frames[0].includes(message) ? frames : [message, ...frames];
  const detail = lines.slice(0, 3).join(" ");
  // Deduped by text, because a fault in a poll re-fires every few seconds.
  if (SCRIPT_ERRORS_SEEN.has(detail)) return;
  SCRIPT_ERRORS_SEEN.add(detail);
  console.error(err);
  toast(`the board hit a script error, so something on this page has stopped working: ${detail}`,
    null, true);
}
window.addEventListener("error", ev => reportScriptError(ev.error || ev.message));
window.addEventListener("unhandledrejection", ev => reportScriptError(ev.reason));

/* Moves a waiter up or down its queue: through the host for a pool it keeps, else through
   the board's control script. */
async function reprioritize(pid, arrival, to, from, pool, host = false) {
  if (FIXTURE) {
    const queues = [FIXTURE_STATE.panels.lanes.data]
      .concat((FIXTURE_STATE.panels.lanes_extra.data || []).map(p => p.data));
    const waiter = queues.flatMap(q => (q && q.waiters) || [])
      .find(w => String(w.pid) === String(pid));
    if (waiter) waiter.priority = to;
    toast(`pid ${pid} moved to ${to} priority. Fixture, so nothing ran.`,
      from ? () => reprioritize(pid, arrival, from, null, pool, host) : null);
    render();
    return;
  }
  try {
    const res = await fetch(host ? `${HOSTED.root}host/api/reprioritize` : `${API}reprioritize`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      // Named, or with several queues the rewrite lands in the default one.
      body: JSON.stringify({
        pid: Number(pid), arrival: Number(arrival), priority: to, pool: pool || undefined,
      }),
    });
    const body = await res.json().catch(() => ({}));
    if (res.ok && body.ok) {
      toast(`pid ${pid} moved to ${to} priority`,
        from ? () => reprioritize(pid, arrival, from, null, pool, host) : null);
    } else {
      toast(body.message || body.error || `the control script refused this (${res.status})`, null, true);
    }
  } catch (err) {
    toast(`the board could not reach the control script: ${err}`, null, true);
  }
  ETAG = null;
  poll();
}

// Pull requests whose ready or draft request has not been answered, so a second click sends nothing.
const READY_PENDING = new Set();

/* Marks a draft ready for review, or with `draft` converts an open one to a draft. Marking a
   stacked one ready asks first, since merging it lands in another open branch rather
   than the trunk. */
async function readyPR(number, draft = false) {
  const key = String(number);
  if (READY_PENDING.has(key)) return;
  const pr = prByNumber(key);
  if (!draft && pr && isStacked(pr)) {
    const trunk = (STATE.project || {}).trunk || "the trunk";
    if (!await askConfirm(`#${key} is stacked on ${pr.base}, which is not merged yet. Marking it ready`
      + ` asks for a review now, and merging it lands in ${pr.base} rather than ${trunk}.`
      + ` Mark it ready anyway?`, { ok: "Mark ready" })) return;
  }
  const done = draft ? "is a draft now" : "is ready for review";
  const act = draft ? `convert #${key} to a draft` : `mark #${key} ready`;
  READY_PENDING.add(key);
  try {
    const res = await fetch(`${API}pr/ready`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(draft ? { pr: key, draft: true } : { pr: key }),
    });
    const body = await res.json().catch(() => ({}));
    if (res.ok && body.ok) {
      toast(body.message || `#${key} ${done}`);
      stagePullRow(key, draft);
    }
    else toast(body.error || `the board could not ${act} (${res.status})`, null, true);
  } catch (err) {
    toast(`the board could not ${act}: ${err}`, null, true);
  } finally {
    READY_PENDING.delete(key);
  }
  ETAG = null;
  poll();
}

// Pull requests with a configured command running, keyed "<pr>:<button id>".
const RUN_PENDING = new Set();

/* Runs the `[[actions.buttons]]` entry `id` that has a `run`, on pull request `number`,
   after its confirm. Anything that offers that button calls this with its id. */
/* Whether a configured button applies to `pr`. One with `when` applies only while the pull
   request is open in that state. `waiting` is the reader's own pull request while a step that
   names the button waits on its author. */
function buttonFits(spec, pr) {
  if (!spec.when) return true;
  if (!pr || (pr.state && pr.state !== "OPEN")) return false;
  if (spec.when !== "waiting") return (spec.when === "draft") === !!pr.draft;
  const { steps = [], viewer } = (STATE && STATE.project) || {};
  return !!viewer && pr.author === viewer
    && steps.some(s => (s.buttons || []).includes(spec.id) && (pr.waiting_steps || []).includes(s.name));
}

async function runButton(id, number) {
  const key = `${number}:${id}`;
  const spec = prActions().find(a => a.id === id);
  if (!spec || !spec.run || RUN_PENDING.has(key)) return;
  const pr = prByNumber(number);
  if (spec.confirm && !await askConfirm(fillTemplate(spec.confirm, pr), { ok: spec.label })) return;
  RUN_PENDING.add(key);
  toast(`${spec.label} on #${number}…`);
  try {
    // The head the confirm showed, so the server refuses a run on a commit pushed since.
    const head = (pr && pr.head_sha) || "";
    await postJson(`${API}pr/run`, { pr: String(number), id, head }, `${spec.label} could not run on #${number}`);
  } finally {
    RUN_PENDING.delete(key);
  }
  ETAG = null;
  poll();
}

/* A press on a PR view button: a configured run, or a session action after any confirm. */
async function pressPRButton(id) {
  const spec = prActions().find(a => a.id === id) || {};
  if (spec.run) return runButton(id, PRVIEW);
  if (spec.confirm && !await askConfirm(fillTemplate(spec.confirm, viewPull(PRVIEW)), { ok: spec.label })) return;
  return prAction(id);
}

// The buttons whose second press goes ahead with what the board refused.
const FORCES_ON_SECOND = "[data-pv-act],[data-pv-merge],[data-pv-switch],[data-past],[data-bl=run],[data-reask]";

document.addEventListener("click", ev => {
  if (openMention(ev) || otherRepoClick(ev) || boardLinkClick(ev)) {
    // What the link opened would lie under the file viewer.
    if (el("picview").open) closePicture();
    return;
  }
  if (textClick(ev)) { closeViewMenu(); return; }
  const viewMenu = ev.target.closest("[data-view-menu]");
  if (viewMenu) { closeIssueMenu(); closeWorkMenu(); openViewMenu(viewMenu); return; }
  closeViewMenu();
  // A refusal can arrive between the two clicks, and a double click must not confirm it.
  if (ev.detail > 1 && ev.target.closest(FORCES_ON_SECOND)) return;
  const runOn = ev.target.closest("[data-run-on]");
  if (runOn) { pickRun(runOn.dataset.runLane, runOn.dataset.runOn); return; }
  const taskRemove = ev.target.closest("[data-task-remove]");
  if (taskRemove) {
    // Left only once the removal is confirmed: a cancel keeps the reader in the task.
    todoAction("remove", taskRemove.dataset.taskRemove, () => closeView(prViewHash()));
    return;
  }
  const deck = ev.target.closest("[data-deck]");
  if (deck) { pressDeck(deck.dataset.deck); return; }
  if (filterClick(ev) || workClick(ev) || issueClick(ev) || pullsClick(ev)) return;
  // A link in a task card's ask opens that link, not the session.
  const td = ev.target.closest("[data-todo]");
  if (td && !ev.target.closest("a[href]")) {
    if (td.dataset.todo === "open") openCompose();
    else todoAction(td.dataset.todo, td.dataset.id);
    return;
  }
  // Before the card-open handler, so dismissing never also opens the card.
  const pin = ev.target.closest("[data-pr-pin]");
  if (pin) {
    ev.stopPropagation();
    pinPR(pin.dataset.prPin);
    return;
  }
  const stepRun = ev.target.closest("[data-step-run]");
  if (stepRun) {
    ev.stopPropagation();
    runButton(stepRun.dataset.stepRun, stepRun.dataset.pr);
    return;
  }
  const hand = ev.target.closest("[data-pr-hand]");
  if (hand) {
    ev.stopPropagation();
    handPR(hand.dataset.prHand, !coordinatedPRs().has(hand.dataset.prHand));
    return;
  }
  const ready = ev.target.closest("[data-pr-ready]");
  if (ready) {
    ev.stopPropagation();
    readyPR(ready.dataset.prReady);
    return;
  }
  const toDraft = ev.target.closest("[data-pr-draft]");
  if (toDraft) {
    ev.stopPropagation();
    readyPR(toDraft.dataset.prDraft, true);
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
    confirmDismissPR(dis.dataset.prDismiss);
    return;
  }
  const ghRow = ev.target.closest("[data-gh-open]");
  if (ghRow) {
    const n = Number(ghRow.dataset.ghOpen);
    GH_SEARCH.open = GH_SEARCH.open === n ? null : n;
    if (GH_SEARCH.open) readDescription(GH_SEARCH.results.find(r => r.number === n), renderMergeQueue);
    renderMergeQueue();
    return;
  }
  // Through the board's clipboard tool, since the web view refuses some writes.
  const copy = ev.target.closest("[data-copy]");
  if (copy) {
    copySelection(copy.getAttribute("data-copy"));
    return;
  }
  if (ev.target.closest("[data-stacked]")) { toggleStacked(); return; }
  if (ev.target.closest("[data-stale]")) { toggleStale(); return; }
  const review = ev.target.closest("[data-review-open]");
  if (review) { openReview(review.dataset.reviewOpen); return; }
  if (ev.target.closest("#mq-why")) {
    const open = el("mq-caveat").hidden;
    el("mq-caveat").hidden = !open;
    el("mq-why").setAttribute("aria-expanded", String(open));
    return;
  }
  if (ev.target.closest("#askbtn")) { openAsk(false); return; }
  if (ev.target.closest("#coordbtn")) { openCoordinator(false); return; }
  if (ev.target.closest("#pv-fresh")) {
    openCoordinator(true);
    return;
  }
  if (ev.target.closest("#cleanupbtn")) { explainCleanup(); return; }
  if (ev.target.closest("#trunkred")) {
    const lead = trunkRedLead();
    if (lead) openWorkSession(lead);
    else toast(`no ${trunkRedName()}-red lead session is running`, null, true);
    return;
  }
  if (ev.target.closest("#mq-refresh")) { refreshMergeQueue(); return; }
  const prio = ev.target.closest("[data-prio]");
  if (prio) {
    reprioritize(prio.dataset.prio, prio.dataset.arrival, prio.dataset.to, prio.dataset.from,
      prio.dataset.pool, prio.dataset.host === "1");
    return;
  }
  const stop = ev.target.closest("[data-mstop]");
  if (stop) { machineStop(stop.dataset.mstop, stop.dataset.key); return; }
  const next = ev.target.closest("[data-next]");
  if (next) { pickNext(next.dataset.of, next.dataset.next === "add" ? Infinity : null); return; }
  if (ev.target.closest("[data-mmore]")) { MACH_ALL = !MACH_ALL; renderMachine(); return; }
  const lanes = ev.target.closest("[data-mlanes]");
  if (lanes) {
    if (lanes.getAttribute("aria-disabled") === "true") return;
    const pool = lanePool(lanes.dataset.pool);
    if (pool) { setLanes(pool, laneValue(pool) + Number(lanes.dataset.mlanes)); renderMachine(); }
    return;
  }
  const act = ev.target.closest("[data-runner]");
  if (act) {
    runnerAction(act.dataset.runner);
    return;
  }
  const dev = ev.target.closest("[data-runner-dev]");
  if (dev) {
    RUNNER_DEV = dev.dataset.runnerDev;
    setViewHash(`runner=${RUNNER_DEV}`);
    // Forced, or the unchanged-signature guard keeps the other device's panel.
    renderRunner(true);
    return;
  }
  const view = ev.target.closest("[data-log-view]");
  if (view) {
    LOG_VIEW = view.dataset.logView;
    // Choosing a view by hand pins it, even when the run changes phase.
    LOG_VIEW_PINNED = true;
    renderRunner(true);
    return;
  }
  const pick = ev.target.closest("[data-runner-pr]");
  if (pick) {
    choosePR(pick.dataset.runnerPr);
    return;
  }
  if (ev.target.closest("[data-pv=close]")) { closePRView(); return; }
  const agentPick = ev.target.closest("[data-pv-agent]");
  if (agentPick) { openAgentFixture(agentPick.dataset.pvAgent); return; }
  const viewSwitch = ev.target.closest("[data-pv-switch]");
  if (viewSwitch) { switchView(viewSwitch.dataset.session, viewSwitch.dataset.view); return; }
  const viewKind = ev.target.closest("[data-view-kind]");
  if (viewKind) {
    const kind = viewKind.dataset.viewKind;
    const name = prSessionName(PRVIEW, kind);
    if (name) {
      if (PR_TAB !== "session") showPRTab("session");
      mountTerminal(name, true);
    }
    renderPRView();
    return;
  }
  const past = ev.target.closest("[data-past]");
  if (past) {
    ev.stopPropagation();
    prAction(`reopen-${past.dataset.past}`, past.dataset.cid);
    return;
  }
  const bl = ev.target.closest("[data-bl]");
  if (bl) {
    ev.stopPropagation();
    backlogAction(bl.dataset.bl, bl.dataset.id);
    return;
  }
  const pvAct = ev.target.closest("[data-pv-act]");
  if (pvAct) { pressPRButton(pvAct.dataset.pvAct); return; }
  if (ev.target.closest("[data-pv-merge]")) { startMerge(); return; }
  const pvGate = ev.target.closest("[data-pv-gate]");
  if (pvGate) {
    const pr = PRVIEW;
    toast(`starting the gate for #${pr}…`);
    fetch(`${API}gate`, {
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
  if (ev.target.closest("[data-pv-editor]")) {
    const pr = prByNumber(PRVIEW), task = RELATED && RELATED.pulls && RELATED.cards[0];
    if (!pr && !task) return;
    if (pr && !pr.worktree) toast(`checking #${pr.number} out into a new worktree…`);
    postJson(`${API}pr/open-editor`, pr ? { pr: pr.number } : { work: task.id }, "the worktree could not be opened");
    return;
  }
  if (ev.target.closest("[data-pv-devrun]")) { pressRun(); return; }
  const checks = ev.target.closest("[data-checks]");
  if (checks) {
    toggleChecks(CHECKS_OPEN, checks.dataset.checks);
    return;
  }
  const rerun = ev.target.closest("[data-rerun]");
  if (rerun) {
    rerunChecks(PRVIEW, rerun.dataset.rerun, rerun.dataset.job);
    return;
  }
  const allChecks = ev.target.closest("[data-checks-all]");
  if (allChecks) {
    toggleChecks(CHECKS_ALL, allChecks.dataset.checksAll);
    return;
  }
  const machine = ev.target.closest("[data-machine]");
  if (machine) {
    // A second press on the bar's unit closes the drawer it opened.
    showMachine(machine.dataset.machine === "open" && el("panel-machine").hidden);
    return;
  }
  // A Needs you row opens the pull request on the session that asked. One whose session no
  // longer asks has it asked again first, or carries on with an answer already given, so the
  // view opens on the session that runs.
  const ask = ev.target.closest("[data-need-pr]");
  if (ask) {
    const { needPr, needSession, reask } = ask.dataset;
    if (reask) askAgain(API, reask).then(opens => opens && openPRView(needPr, needSession));
    else openPRView(needPr, needSession);
    return;
  }
  const coordAsk = ev.target.closest("[data-need-coord]");
  if (coordAsk) {
    COORD_TAB = coordAsk.dataset.needCoord;
    openCoordinator(false);
    return;
  }
  // Another repo's question is asked again there through the host, or its session carries on
  // with an answer already given. Then its row opens that repo.
  const elsewhere = ev.target.closest("[data-other-repo][data-reask]");
  if (elsewhere) {
    const { otherRepo, otherView, reask } = elsewhere.dataset;
    askInRepo(otherRepo, otherView, reask);
    return;
  }
  // The card is the affordance, but a link inside it still means that link, and
  // its check list is read rather than clicked through.
  const card = ev.target.closest("[data-pr-open]");
  if (card && !ev.target.closest("a, button, .cklist")) {
    openPRView(card.dataset.prOpen);
    return;
  }
  // Clicking the palette's backdrop, but not its card, dismisses it.
  if (ev.target.id === "palette") closePalette();
});
