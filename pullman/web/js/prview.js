"use strict";

/* --- one pull request ----------------------------------------------------
   Every session button reaches the PR's own agent session. */
let PRVIEW = null;
// The pull request the markup was built for. A poll then updates only the text,
// so the element the terminal lives in survives.
let PRVIEW_BUILT = null;
// Guards the revive on open, so a poll re-running `showNoSession` cannot launch a
// second one. Keyed by number, so coming back to a pull request revives again.
let PRVIEW_REVIVED = null;
// The kinds of session this pull request has live, so the view can say so.
let PRVIEW_LIVE = [];
// When `PRVIEW_LIVE` was last read or a launch from this page ended. A workflow answer asked
// for earlier is out of date. Infinity while the view still reads its sessions.
let PRVIEW_LIVE_AT = 0;
/* Per pull request: running reviews, verdicts and gate runs. Refreshed on its own,
   since a verdict can land while the rest of the state answers 304. */
let WFLOW = {};
/* Todo id -> when its session started waiting. Keyed by the card, since the pull
   request a task session opened is a separate card with its own marker. */
let WORK_ATTENTION = {};
let WORK_ERRORS = {};
// Why the board could not reconnect to a task card's session after a restart, by card id.
let WORK_LOST = {};
// What a task card's own worktree waits on, by todo id: a plan to approve or a failed gate.
let WORK_WAITS = {};
// Todo id -> what its session asks, for one at a menu, an approval or a question.
let WORK_CHOOSING = {};
// Todo ids on a merged or closed card whose session rests but may run something in the background.
let WORK_BACKGROUND = new Set();
/* Todo id -> the pull requests its task session opened or works on, that one first. Each of
   their cards has a row for the session. */
let WORK_FOLDED = {};
/* The pull requests whose cards are drawn in a visible column. Only such a card can ask for
   what its task session waits on. */
let FOLD_HOSTS = new Set();
/* The whole last workflow answer as one string, so a change in any part of it
   triggers a re-render. */
let WFLOW_SIG = "";
/* Pull requests with a session still printing. A merged or closed card's exit ends
   its sessions, so `exitWithheld` may hold it back meanwhile. */
let WF_BUSY = new Set();
// Pull request numbers held at the top of their column, as strings.
let PINS = new Set();
const PIN_PENDING = new Map();
const PENDING_MS = 15000;
/* The pull requests the board lists, with the presses made here laid over them. A press in
   `pending` is held until the board's answer agrees, so an in-flight refresh cannot flip the
   card back. Each entry lapses. */
function withPending(pending, fromBoard) {
  const held = new Set(fromBoard);
  const now = Date.now();
  for (const [pr, { want, at }] of pending) {
    if (held.has(pr) === want || now - at > PENDING_MS) { pending.delete(pr); continue; }
    if (want) held.add(pr);
    else held.delete(pr);
  }
  return held;
}
/* What a run can target per lane, and the target each lane last used.
   `DEVICE_ERRORS` says why a lane's list could not be read. */
let DEVICES = {};
let DEVICE_ERRORS = {};
let RUN_DEVICE = {};

function appRunLanes() {
  return (STATE && STATE.appRunLanes) || [];
}
function appRunLane(id) {
  return appRunLanes().find(l => l.id === id) || {};
}

/* The running lanes in the server's order, read from its answer rather than named
   here. */
function deviceLanes() {
  return Object.keys(DEVICES);
}

async function fetchDevices(quiet) {
  try {
    const res = await fetch(`${API}devices`);
    if (!res.ok) return;
    const body = await res.json();
    DEVICES = body.devices || {};
    DEVICE_ERRORS = body.errors || {};
    // Each lane gets a target until something is picked, and a pick whose device has
    // gone is replaced, so a run never targets a missing device.
    for (const lane of deviceLanes()) {
      const picked = RUN_DEVICE[lane];
      if ((!picked || !DEVICES[lane].some(d => d.id === picked)) && DEVICES[lane].length) {
        RUN_DEVICE[lane] = laneTarget(lane).id;
      }
    }
    renderRunner(!quiet);
    renderPRView();
  } catch (err) { /* the pickers keep what they had */ }
}

/* Reads the devices again while the App runner is open, so one that drops off is caught before
   a run. A read runs device tools or the repo's runner, so only a page on screen asks. */
function refreshDevices() {
  if (FIXTURE || document.hidden || !feature("appruns") || el("runner").hidden) return;
  fetchDevices(true);
}

/* The device each lane last ran on, kept in this browser. Storage that cannot be
   read just means no memory. */
const LAST_DEVICE_KEY = "board.lastdevice";
function lastDevices() {
  let held = {};
  try { held = JSON.parse(localStorage.getItem(LAST_DEVICE_KEY) || "{}") || {}; } catch (e) { return {}; }
  // Entries carry the name as well as the id, so a device that dropped off can still
  // be named. Older entries are the id alone.
  const out = {};
  for (const [lane, v] of Object.entries(held)) {
    if (typeof v === "string") out[lane] = { id: v, name: v, virtual: false };
    else if (v && v.id) out[lane] = { id: v.id, name: v.name || v.label || v.id, virtual: !!v.virtual };
  }
  return out;
}
function rememberDevice(lane, id) {
  if (!lane || !id) return;
  const device = (DEVICES[lane] || []).find(d => d.id === id);
  const entry = { id, name: device ? device.name : id, virtual: !!(device && device.virtual) };
  try { localStorage.setItem(LAST_DEVICE_KEY, JSON.stringify({ ...lastDevices(), [lane]: entry })); } catch (e) {}
}

/* Which physical phone a device id names. A wireless adb id is
   `adb-<serial>-<suffix>._adb-tls-connect._tcp`, and the suffix can change when
   the phone is paired again, so two ids carrying one serial are one phone. */
function phoneKey(id) {
  const m = /^adb-([0-9A-Za-z]+)-/.exec(id || "");
  return m ? m[1] : id;
}
function findDevice(devices, id) {
  return devices.find(d => d.id === id) || devices.find(d => phoneKey(d.id) === phoneKey(id)) || null;
}

/* Markup describing the device a lane would run on, or "". A lane that pairs
   phones offers to pair again, any other lane only reports. */
function deviceWarning(lane) {
  if (DEVICE_ERRORS[lane]) {
    return `<div class="note warn"><span><b>The devices could not be listed.</b> ${esc(DEVICE_ERRORS[lane])}</span></div>`;
  }
  const devices = DEVICES[lane] || [];
  const target = devices.find(d => d.id === RUN_DEVICE[lane]) || laneTarget(lane);
  if (target && target.state === "unavailable") {
    return `<div class="note warn"><span><b>${esc(target.name)} is not available.</b> `
      + `Check it is on, unlocked and connected, then run again.</span></div>`;
  }
  if (!appRunLane(lane).pair) return "";
  const pair = `<button class="rbtn" data-runner="pair">Pair phone</button>`;
  const last = lastDevices()[lane];
  if (last && last.virtual) return "";
  if (last && !findDevice(devices, last.id)) {
    const instead = devices.find(d => d.id === RUN_DEVICE[lane]);
    return `<div class="note warn"><span><b>${esc(last.name)} is not connected.</b> `
      + `If it is on and on this Wi-Fi, it needs pairing again.`
      + `${instead ? ` Until then a run goes to ${esc(instead.name)}.` : ""}</span>${pair}</div>`;
  }
  if (!last && !devices.some(d => !d.virtual)) {
    return `<div class="note warn"><span><b>No phone is connected.</b> Pair one to run on it.</span>${pair}</div>`;
  }
  return "";
}

function renderDeviceWarning(lane) {
  const node = el("runnerwarn");
  if (!node) return;
  const html = deviceWarning(lane);
  if (node.innerHTML !== html) node.innerHTML = html;
  node.hidden = !html;
}

/* The device a lane offers first: the last one used if attached, else the
   preferred one, else the first real device, else the first. */
function laneTarget(lane) {
  const devices = DEVICES[lane] || [];
  const last = lastDevices()[lane];
  const want = appRunLane(lane).preferred;
  return (last && findDevice(devices, last.id))
    || (want && devices.find(d => d.id.includes(want)))
    || devices.find(d => !d.virtual) || devices[0] || null;
}

/* Where a pull request likely wants to run: the one lane whose `pr_labels`
   match, else the default lane, else the first. Null when neither offers a device. */
function defaultRunTarget(labels) {
  const lanes = appRunLanes();
  if (!lanes.length) return null;
  const hits = lanes.filter(l => (l.pr_labels || []).some(x => (labels || []).includes(x)));
  const fallback = lanes.find(l => l.default) || lanes[0];
  const lane = [hits.length === 1 ? hits[0] : fallback, fallback].find(l => laneTarget(l.id));
  return lane ? { lane: lane.id, id: laneTarget(lane.id).id } : null;
}

function deviceOptions(lane) {
  return (DEVICES[lane] || []).map(d =>
    `<option value="${esc(d.id)}"${RUN_DEVICE[lane] === d.id ? " selected" : ""}>${esc(d.name)}</option>`
  ).join("");
}

/* Merges the open pull request on one click. The session running the merge comes
   to the front, so a merge started by accident can be interrupted there. A second
   click within a few seconds is dropped, or a double click would merge twice. A refused
   merge asks for the second click, so that one counts at once. */
let MERGE_FIRED = null;

function startMerge() {
  const pr = String(PRVIEW);
  if (!PR_ACTION_ARMED.has(`${pr}:merge`) && MERGE_FIRED && MERGE_FIRED.pr === pr && Date.now() - MERGE_FIRED.at < 3000) return;
  MERGE_FIRED = { pr, at: Date.now() };
  prAction("merge");
}

// Fired from `poll` without waiting, so this keeps a slow answer from having the
// next one launched on top of it.
let WFLOW_INFLIGHT = false;
// The earliest the next automatic refresh may go out, scaled by how long the last
// one took. A button press ignores it.
let WFLOW_NEXT_AT = 0;
const WFLOW_MAX_GAP_MS = 30000;
// Settles once the first workflow answer, or its failure, is in. Only that answer says
// which sessions open in the agent view, so the boot's view restore waits for it.
let firstWorkflowDone = null;
const FIRST_WORKFLOW = new Promise(done => { firstWorkflowDone = done; });

async function refreshWorkflow(force) {
  if (WFLOW_INFLIGHT) return;
  if (!force && performance.now() < WFLOW_NEXT_AT) return;
  WFLOW_INFLIGHT = true;
  const startedAt = performance.now();
  let body = null;
  // Only the request is guarded. Renders run below, so their errors reach the
  // page's reporter instead of this `catch`.
  try {
    if (FIXTURE) body = FIXTURE_STATE.workflow_api || {};
    else {
      const res = await fetchWithin(`${API}workflow`,
        { cache: "no-store" }, POLL_TIMEOUT_MS);
      if (res.ok) body = await res.json();
    }
  } catch (err) { /* the queue keeps its last colouring */ }
  // Always, or a flag left set would stop the refresh for the life of the page.
  finally {
    WFLOW_INFLIGHT = false;
    const took = performance.now() - startedAt;
    WFLOW_NEXT_AT = performance.now() + Math.min(WFLOW_MAX_GAP_MS, took);
  }
  firstWorkflowDone();
  if (body) applyWorkflow(body, startedAt);
}

/* Takes a `/api/workflow` answer asked for at `askedAt` and draws what it changed. */
function applyWorkflow(body, askedAt) {
  setAgentSessions(body.agent_sessions, askedAt);
  takePRSessions(body.pr_sessions, askedAt);
  // The whole answer, not just the workflow: which pull requests are busy changes
  // on its own.
  const fresh = JSON.stringify([body.workflow || {}, body.busy || [],
                                body.pins || [], body.work_attention || {},
                                body.work_folded || {}, body.work_waits || {}, body.work_choosing || {},
                                body.work_errors || {}, body.work_lost || {},
                                body.work_background || [], body.work_cards || {},
                                body.account_move || null,
                                body.account_watch || null]);
  if (fresh === WFLOW_SIG) { refreshArtifacts(); return; }
  WFLOW_SIG = fresh;
  takeWorkflow(body);
  PINS = withPending(PIN_PENDING, (body.pins || []).map(String));
  ACCOUNT_MOVE = body.account_move || null;
  ACCOUNT_WATCH = body.account_watch || null;
  // The deck first: where a card sits matters more than the header chip.
  renderMergeQueue();
  renderPRView();
  if (STATE) { renderCoordinator(); renderAccounts(); renderSettings(); }
}

/* Takes the live session kinds by pull request from an answer asked for at `askedAt`, so the
   open view shows a session something else started. The new session is attached only when the
   one on screen is no longer live, or ended and started again under the same name. */
function takePRSessions(found, askedAt) {
  if (!found || !PRVIEW || PRVIEW.startsWith("work:") || askedAt < PRVIEW_LIVE_AT) return;
  if (prActionRunning(PRVIEW) || VIEW_MOVES.has(shownSession())) return;
  const live = found[PRVIEW] || [];
  const started = live.filter(k => !PRVIEW_LIVE.includes(k));
  if (!started.length && live.length === PRVIEW_LIVE.length) return;
  const shown = openSessionKind(PRVIEW);
  const kind = ["converge", shown].find(k => started.includes(k)) || started[0];
  const attach = kind && (!live.includes(shown) || started.includes(shown));
  // A selection or a start card in use only delays the attach: the next answer finds these kinds started again.
  const wait = attach && (selectionLive("#pv-term") || startCardUsed());
  PRVIEW_LIVE = PRVIEW_LIVE.filter(k => live.includes(k)).concat(wait ? [] : started);
  if (attach && !sessionBoxInUse()) mountTerminal(prSessionName(PRVIEW, kind), true);
  renderPRView();
}

/* Whether the reader has an unsent draft or a selection in the session box. */
function sessionBoxInUse() {
  return selectionLive("#pv-term") || !!(AGENT_VIEW && agentDrafts()[AGENT_VIEW.session]) || startCardUsed();
}

/* Sets what each pull request and task card waits on from a `/api/workflow` answer. */
function takeWorkflow(body) {
  WFLOW = body.workflow || {};
  WORK_ATTENTION = body.work_attention || {};
  WORK_ERRORS = body.work_errors || {};
  WORK_LOST = body.work_lost || {};
  WORK_FOLDED = body.work_folded || {};
  WORK_WAITS = body.work_waits || {};
  WORK_CARDS = body.work_cards || {};
  WORK_CHOOSING = body.work_choosing || {};
  WORK_BACKGROUND = new Set(body.work_background || []);
  WF_BUSY = new Set((body.busy || []).map(String));
}

/* How much of a review a converge verdict actually is. Empty for a review the
   board itself ran, which has no areas — only converge narrows. */
function reviewScopeSuffix(wf) {
  const cv = wf.converge;
  if (!cv || cv.stop !== "ready" || !cv.area_total) return "";
  if (!cv.classified) return " (scope not recorded)";
  return cv.areas && cv.areas.length < cv.area_total
    ? ` (${cv.areas.length} of ${cv.area_total} areas)`
    : ` (all ${cv.area_total} areas)`;
}

/* How long ago the run last stamped, or "" under the floor. Stamps come only at
   phase boundaries, so an old one would otherwise read as current. */
const WF_STAMP_FLOOR_SECONDS = 90;
function wfStampAge(run) {
  const at = run && run.at;
  if (!at) return "";
  const age = now() - at;
  return age < WF_STAMP_FLOOR_SECONDS ? "" : ` · ${fmtShort(age)} ago`;
}

/* The claims a `base-broken` stop still waits on, matching the server's
   `held_by`. A stop naming none waits on every open claim. Null while the record
   is unreadable. */
function heldTrunkRedClaims(named) {
  const p = panel("trunk_red");
  if (!p.present || !p.ok) return null;
  const open = ((p.data || {}).claims || []).map(c => String(c.id));
  return named.length ? named.filter(id => open.includes(id)) : open;
}

/* Converge stops that only a person can clear, and what that person does. */
const CONVERGE_FAILED = {
  failed: "converge failed, check its session",
  stopped: "converge stopped, check the worktree",
  "base-conflict": "converge stopped: conflicts with its base, rebase it",
  "bot-pending": "converge stopped: review items or replies need attention, check its session",
  "fix-failed": "converge stopped: fixer died, check the worktree",
  "gate-failed": "converge stopped: gate agent died, check the worktree",
  "verdict-failed": "converge stopped: verdict agent died, check the worktree",
  "decision-unapplied": "converge stopped: an answer was not applied, check its session",
};
// The same stops for a run whose gate is the pull request's CI.
const CONVERGE_FAILED_CI = {
  "gate-failed": "converge stopped: CI agent died, check the worktree",
};

// The stops that end a run cleanly or ask the reader, each drawn in its own way.
const CONVERGE_KNOWN = ["ready", "needs-input", "needs-approval", "not-converging", "base-broken"];
// Stops short of ready, whatever the verdict says. Its gate or the review bot can still clear one.
const CONVERGE_SHORT = {
  "gate-blocked": "converge stopped: its gate could not run, check its session",
  "bot-held": "converge stopped: the review bot has not approved, check its session",
  "bot-silent": "converge stopped: no review from the bot, check its session",
};
// The same stops for a run whose gate is the pull request's CI.
const CONVERGE_SHORT_CI = {
  "gate-blocked": "converge stopped: its CI could not run, run it again",
};

// The stops that wait on the review bot, which come before the gate.
const BOT_STOPS = ["bot-held", "bot-silent"];

/* Whether what a run stopped short of has come since. */
function convergeCleared(wf, pr) {
  if (wf.converge.stop !== "gate-blocked")
    return BOT_STOPS.includes(wf.converge.stop) && !!pr.bot_approved && !headsDiffer(pr);
  return (wf.gate === "running" && !wf.gate_stale) || gateProven(wf, pr);
}

/* Whether a gate passed on this head. The review bot's own check is part of the checks, so green
   checks alone do not prove one. */
function gateProven(wf, pr) {
  if (handGateFailed(wf)) return false;
  if (wf.gate === "passed" && !wf.gate_stale) return true;
  if (feature("gate_verdicts")) return pr.bucket === "green";
  return !!pr.ci_passed && (pr.verdict === "none" ? checksStep(pr).tone === "ok" : pr.bucket === "green");
}

// Whether a gate started on the board failed on this head, where no gate artifact decides that.
function handGateFailed(wf) {
  return !feature("gate_verdicts") && wf.gate === "failed" && !wf.gate_stale;
}

/* Whether the branch has other files than its converge left behind. Only a converge counts cycles.
   One that died short of a stop can have committed a fix nothing reviewed. */
function convergeOutdated(cv) {
  if (cv.dead) return !!cv.moved && cv.stage === "converge";
  return !!(cv.stale && cv.stop && (cv.verdict || cv.cycle != null));
}

/* Why the converge of a pull request stopped before it was ready, or "". Uncommitted edits also read
   as stale, so only a commit past the run clears the stop. */
function convergeFailure(number) {
  const wf = WFLOW[String(number)] || {}, cv = wf.converge;
  if (!cv || !cv.stop || cv.moved) return "";
  const failed = (cv.gate_kind === "ci" && CONVERGE_FAILED_CI[cv.stop]) || CONVERGE_FAILED[cv.stop];
  if (failed) return failed;
  const short = (cv.gate_kind === "ci" && CONVERGE_SHORT_CI[cv.stop]) || CONVERGE_SHORT[cv.stop];
  if (short) {
    if (convergeCleared(wf, prByNumber(number) || {})) return "";
    return cv.stop === "gate-blocked" && wf.gate === "failed" && !wf.gate_stale ? "converge stopped: its gate failed, see its log" : short;
  }
  // Without a verdict, a stop the page does not know is no clean end. Only a converge counts cycles.
  return cv.cycle == null || cv.verdict || CONVERGE_KNOWN.includes(cv.stop) ? "" : `converge stopped: it ended with ${cv.stop}, check its session`;
}

/* The phase a run record names. A gate on the pull request's CI reads as CI, since
   "gate" reads as a local build. */
function wfPhase(cv) {
  return cv.phase === "gate" && cv.gate_kind === "ci" ? "CI" : cv.phase;
}

/* The phase, plus how long the run has queued for a device. A device wait holds no
   build lane, so without this a run stuck behind another's simulator looks idle. */
function wfPhaseWait(cv, number) {
  const phase = wfPhase(cv);
  const wait = deviceWait(number);
  return phase && wait ? `${phase} · waiting for ${wait}` : phase;
}

// A live device-pool ticket from this pull request's worktree, as "<pool> <age>".
function deviceWait(number) {
  const pull = pullByNumber(number);
  if (!pull || !pull.worktree) return null;
  for (const pool of machinePanel("pools").data || []) {
    const w = ((pool.data || {}).waiters || []).find(t => t.alive && t.worktree === pull.worktree);
    if (w) return w.arrival != null ? `${pool.title} ${fmtShort(now() - w.arrival)}` : pool.title;
  }
  return null;
}

/* When the board next prompts a session an API error stopped, or that it already has. */
function apiRetryWhen(err) {
  const tried = err.tries ? `, tried ${err.tries} time${err.tries === 1 ? "" : "s"}` : "";
  return (err.retry_at ? `retrying in ${fmtShort(err.retry_at - now())}` : "told to carry on") + tried;
}

/* Whether the newest commit of a pull request's worktree is not the one on GitHub. Either side
   can be the newer one. */
function headsDiffer(pr) {
  const [local, remote] = [pr.local_head, pr.remote_head].map(head => head && head.sha);
  return !!local && !!remote && local !== remote;
}

// The `label` is plain text, so whatever draws it escapes it.
function wfDisplay(number) {
  const wf = WFLOW[String(number)];
  if (!wf) return null;
  const ticks = [];
  // A converge review covers only the areas it classified, so the tick shows the
  // share: READY across two areas is a weaker claim than READY across six.
  if (wf.review === "ready") ticks.push(`review ✓${reviewScopeSuffix(wf)}`);
  if (wf.gate === "passed" && !wf.gate_stale) ticks.push("gate ✓");
  // Converge state from two sources: the session (live, but only running or ended)
  // and the artifact (the detail, and the only source for why a run stopped).
  const cv = wf.converge || null;
  const cs = wf.converge_session || null;
  // The task session, resolved by the server from the number it
  // labelled itself with.
  const ws = wf.work_session || null;
  // `ended` means its Claude exited. A live process is the one thing that can
  // contradict an artifact claiming the run died.
  const workAlive = ws === "running" || ws === "idle";
  const parked = cv && !cv.moved ? cv.stop : null;
  // The trunk-red lead fixes the trunk and the board restarts this converge, so it
  // is never drawn as waiting on the reader.
  if (cv && cv.stop === "base-broken" && !cv.running) {
    const named = cv.trunk_red_claims || [];
    const held = heldTrunkRedClaims(named);
    const trunk = trunkRedName();
    if (held && !held.length) {
      const sweep = ((panel("trunk_red").data || {}).supervisor || {}).cards || {};
      const refused = (sweep.refused || {})[String(number)];
      return { tone: "idle", label: refused
        ? `${trunk} is fixed, but converge could not restart yet: ${refused.replace(/\.$/, "")}. The board tries again shortly`
        : `${trunk} is fixed, converge restarts shortly`, ticks, rank: 3, restarts: true };
    }
    const claims = (held || named).join(", ");
    return { tone: "idle", label: `waiting on ${trunk}${claims ? ` (${claims})` : ""}, restarts once it is fixed`,
      ticks, rank: 3 };
  }
  if (parked === "not-converging")
    return { tone: "bad", label: "converge contested — do not re-run", ticks, rank: 2 };
  if (parked === "needs-input")
    return { tone: "warn", label: "converge: waiting on a decision — answer in its session", ticks, rank: 2 };
  if (parked === "needs-approval")
    return { tone: "warn", label: "converge: cycle budget spent — approve more or take over", ticks, rank: 2 };
  // The board prompts a session an API error stopped to carry on. Only an error no retry clears,
  // or one that outlasted the retries, waits on the reader.
  const err = wf.api_error;
  if (err && err.needs_you)
    return { tone: "bad", label: `stopped on an API error: ${err.text}`, ticks, rank: 2 };
  if (err)
    return { tone: "warn", label: `stopped on an API error, ${apiRetryWhen(err)}`, ticks, rank: 2, word: "retrying" };
  const failed = convergeFailure(number);
  if (failed) return { tone: CONVERGE_FAILED[cv.stop] ? "bad" : "warn", label: failed, ticks, rank: 2 };
  // A settled artifact outranks a live session, which stays open and printing long
  // after the verdict. Liveness can contradict a run that claims it died
  // (`workAlive` below), never one that finished.
  if (cs && cv && !cv.stale && cv.stop && !cv.running && cv.verdict) {
    // Only READY moves the card on. Unaddressed findings stay in the workflow.
    const done = String(cv.verdict).toUpperCase() === "READY";
    return done
      ? { tone: "ok", label: "converge ✓ ready · session open", ticks, rank: 1 }
      : { tone: "warn", label: "converge: address the findings · session open",
          ticks, rank: 2, claim: "Findings to address" };
  }
  // No session of its own means the converge runs in the pull request's main
  // session. `cv.running` needs a live owner pid, so it is liveness enough.
  const hostedConverge = !cs && cv && cv.running && cv.stage === "converge";
  // A run queued for a device writes nothing while it waits, which is not a stall.
  const queued = cs === "stalled" && cv && cv.running && deviceWait(number);
  if (cs === "running" || hostedConverge || queued) {
    // Detail from the artifact only while it agrees the run is live. Otherwise it
    // describes the previous run.
    const where = cv && cv.running && cv.cycle
      ? `cycle ${cv.cycle}/${cv.budget || "?"} · ${wfPhaseWait(cv, number) || "running"}`
      : cv && cv.running ? (wfPhaseWait(cv, number) || cv.stage || "running") : null;
    const age = cv && cv.running ? wfStampAge(cv) : "";
    return { tone: "warn", label: where ? `converge — ${where}…${age}` : "converge running…", ticks, rank: 3 };
  }
  // The task session ranks below converge, the more specific claim, and above anything
  // settled. The stage comes from the artifact and liveness from the session.
  if (ws === "running") {
    const stage = cv && cv.running ? (wfPhaseWait(cv, number) || cv.stage) : null;
    const age = cv && cv.running ? wfStampAge(cv) : "";
    return { tone: "warn", label: stage ? `task — ${stage}…${age}` : "a task is working on this…", ticks, rank: 3 };
  }
  // A live run whose transcripts have not been written for an hour, judged by the
  // server, since the session waits at its prompt while the workflow works.
  if (cs === "stalled") {
    const where = cv && (wfPhase(cv) || cv.stage) || "its run";
    return { tone: "warn", label: `converge at ${where} has stopped moving${wfStampAge(cv)}`, ticks, rank: 2,
      word: "stalled" };
  }
  // A converge that died leaves a dirty tree, so only a commit past it clears the warning.
  if (cv && cv.dead && cv.stage === "converge" && !cv.moved)
    return { tone: "bad", label: "converge died mid-run: look at the worktree before you run it again", ticks, rank: 2 };
  if (cs === "idle")
    return { tone: "idle", label: "converge session open, not running", ticks, rank: 4 };
  // Named from the artifact's stage, since most task sessions never converge. Only
  // while the artifact is about the current tree and no live session contradicts
  // "died", which is inferred from an owner pid that no longer answers.
  if (cv && cv.dead && !cv.stale && !workAlive)
    return { tone: "bad", label: `${cv.stage || "a run"} died mid-run — worktree state unknown`, ticks, rank: 2 };
  // A task session that is there but idle: a parked run, which is news only when
  // nothing has a verdict yet.
  if (ws === "idle" && !ticks.length && !wf.review && !wf.gate)
    return { tone: "idle", label: "task open, not running", ticks, rank: 4 };
  // A finished work run may never have converged, and then the review and gate state below is
  // what counts.
  if (cv && convergeOutdated(cv))
    return cv.dead ? { tone: "warn", label: "converge died, and the branch has changed since: run it again", ticks, rank: 4 }
      : { tone: "warn", label: `${cv.stage || "a run"} judged an older tree — ${cv.stale_reason || "re-run it"}`, ticks, rank: 4 };
  if (cs === "ended" && !cv)
    return { tone: "idle", label: "converge session ended — nothing recorded", ticks, rank: 4 };
  if (wf.gate === "running")
    return { tone: "warn", label: [...ticks, "gate running…"].join(" · "), ticks, rank: 3 };
  if (wf.review === "address")
    return { tone: "bad", label: "review: address findings first", ticks, rank: 2, claim: "Findings to address" };
  if (wf.gate === "stopped" && !wf.gate_stale)
    return { tone: "warn", label: [...ticks, "gate stopped by pause — re-run it"].join(" · "), ticks, rank: 4 };
  if (wf.gate === "failed" && !wf.gate_stale)
    return { tone: "bad", label: [...ticks, "gate failed — see its log"].join(" · "), ticks, rank: 2, fromGate: true };
  // Neither judged the branch. The run's exit code carries no reason, but its artifact can.
  if ((wf.gate === "blocked" || wf.gate === "superseded") && !wf.gate_stale) {
    // Read per label, since the pull request's verdict can come from its checks or a worse label.
    const gates = (prByNumber(number) || {}).gates || [];
    const own = gates.find(g => g.verdict === wf.gate), later = gates.find(g => g.since);
    const why = own ? own.detail : later ? later.since
      : wf.gate === "blocked" ? "gate could not run, see its log" : "gate replaced by a newer run";
    return { tone: "warn", label: [...ticks, why].join(" · "), ticks, rank: 4 };
  }
  const pr = prByNumber(number) || {};
  if (wf.review === "ready" && headsDiffer(pr))
    return { tone: "warn", label: "the reviewed commit is not the one on GitHub", ticks, rank: 1 };
  // A local gate and review cannot stand in for the project's named reviewers.
  const { missing_approvers: missing, approvals_error: error, merge_blockers: blockers } = pr;
  if (ticks.length === 2 && error) return { tone: "warn", label: error, ticks, rank: 1 };
  if (ticks.length === 2 && missing && missing.length)
    return { tone: "warn", label: `waiting for approval from ${missing.join(", ")}`, ticks, rank: 1 };
  if (ticks.length === 2 && blockers && blockers.length)
    return { tone: "warn", label: blockers.join(", "), ticks, rank: 1 };
  if (ticks.length === 2)
    return { tone: "ok", label: `${ticks[0]} · gate ✓ — ready to merge`, ticks, rank: 0 };
  if (wf.review === "ready")
    return { tone: "ok", label: feature("gate") ? "review ✓ — run the gate?" : "review ✓", ticks, rank: 1 };
  if (wf.gate === "passed") return { tone: "ok", label: "gate ✓ — review?", ticks, rank: 1 };
  return null;
}

function wfStrip(number) {
  const d = wfDisplay(number);
  return d ? `<div class="wfstrip t-${d.tone}">${esc(d.label)}</div>` : "";
}

/* What a folded task card's session is doing, in one state: the tone of its dot, its words as
   HTML and the tooltip that explains them. Words with markup also come as plain text in `label`. */
function foldedState(t) {
  const idle = WORK_ATTENTION[t.id], err = WORK_ERRORS[t.id];
  if (workAsk(t)) return { tone: "warn", word: "Waits for you", why: workAsk(t).ask };
  if (t.session_unknown) return { tone: "idle", word: "Checking…", why: "The board has not read the session list yet." };
  if (!t.running && WORK_LOST[t.id]) return { tone: "warn", word: "Disconnected", why: WORK_LOST[t.id] };
  if (!t.running) return { tone: "ended", word: "Ended", why: "Opening it resumes the conversation." };
  if (err) return { tone: "warn", word: "Retrying", why: `Stopped on an API error, ${apiRetryWhen(err)}.` };
  if (idle) return { tone: "idle", word: `Idle ${ageSpan(idle, "", true)}`, label: `Idle ${fmtShort(now() - idle)}`,
    why: `It has sat at its prompt this long. ${IDLE_NOTE}` };
  return { tone: "run", word: "Working", why: "" };
}

/* The pull requests a task card's session opened or works on, as strings. A board server
   older than the page sends one number instead of a list. */
function workPRs(id) {
  return [].concat(WORK_FOLDED[id] || []).map(String);
}

/* The task cards the server links to this pull request, drawn on its card or not.
   One being deleted is left out. */
function foldedTodos(number) {
  return ((STATE && STATE.todos) || []).filter(t =>
    workPRs(t.id).includes(String(number)) && !ENDING_WORK.has(t.id));
}

/* The lines under a footer row's first one, as the merge queue's "Cards show" picks them. A
   session without a title shows its prompt for both. */
function foldedLines(t) {
  const facts = workFacts(t), named = t.title || t.auto_title;
  const title = queueShows("title") && named ? named : "";
  const prompt = !named ? (queueShows("title") || queueShows("prompt") ? promptWords(t.prompt || "") : "")
    : !queueShows("prompt") ? "" : title ? promptBesideTitle(t) : promptWords(t.prompt || "");
  const counts = [
    queueShows("started") && t.started_at && `<span>started ${ageSpan(t.started_at, "", true)} ago</span>`,
    queueShows("turns") && workCount(facts.turns, "message"),
    queueShows("context") && facts.context && `<span>${Math.round(facts.context / 1000)}k tokens</span>`,
  ].filter(Boolean).join(" · ");
  return [
    title && `<span class="fwtitle">${esc(title)}</span>`,
    prompt && `<span class="fwprompt">${esc(prompt)}</span>`,
    queueShows("said") && facts.said && `<span class="fwsaid">${mdInline(facts.said, false)}</span>`,
    counts && `<span class="fwcounts">${counts}</span>`,
  ].filter(Boolean).join("");
}

/* The provider's mark, model and effort of a footer row. A session that has not answered yet has
   only what its card asks for, and a plain mark when it asks for none. */
function foldedModel(t) {
  const facts = workFacts(t), asked = boardModels().find(m => m.id === t.model);
  const agent = facts.agent || (asked && asked.agent);
  const name = facts.model ? withEffort(sessionModelName(facts.agent, facts.model), facts.effort) : cardPick(t);
  return { mark: agent ? providerLogo(agent, agent) : SESSION_ICON,
    name: queueShows("model") && name ? `<span class="fwmodel">${esc(name)}</span>` : "" };
}

/* The task sessions that opened this pull request or work on it, as its card's footer. A row opens its session. */
function foldedRows(number) {
  const rows = foldedTodos(number).map(t => {
    const st = foldedState(t), model = foldedModel(t), open = `data-todo="opensession" data-id="${esc(t.id)}"`;
    return `<div class="fwrow" ${open} title="${esc(`Open the task “${cardName(t)}”. ${st.why}`.trim())}">
      <button class="fwopen" ${open}>${model.mark}
        <span class="fwlines"><span class="fwhead"><b>Task</b>${model.name}
          <span class="fwstate ${st.tone}"><i class="cvdot ${st.tone}"></i><span>${st.word}</span></span></span>${foldedLines(t)}</span>
        <span class="fwgo">${t.running || t.session_unknown ? "Open" : "Resume"}${CHEVRON_ICON}</span></button>
      <button class="fwbin" data-todo="delete" data-id="${esc(t.id)}"
        title="Delete this task" aria-label="Delete this task">${BIN_GLYPH}</button></div>`;
  });
  return rows.length ? `<div class="foldwork">${rows.join("")}</div>` : "";
}

// Every button but Claude types the command `[actions]` gives it, and is not
// drawn on a board whose config gives it none.
const PR_ACTIONS = [
  { id: "open", label: "Claude", hint: "Open this PR's session" },
  { id: "converge", label: "Converge", hint: "Review-and-fix loop until the verdict is ready, in the branch's worktree" },
  { id: "rebase", label: "Rebase", hint: "Rebase onto the base branch" },
];

// The built-in buttons, then the ones `[[actions.buttons]]` adds after them.
function prActions() {
  const custom = (((STATE && STATE.project) || {}).buttons || []).map(b => ({ ...b, custom: true }));
  return PR_ACTIONS.concat(custom);
}

function prActionHint(spec, pr) {
  if (spec.run) return spec.hint ? `${spec.hint}. Runs ${fillTemplate(spec.run, pr)}` : `Runs ${fillTemplate(spec.run, pr)}`;
  const typed = spec.id === "open" ? "" : actionCommand(spec.id, pr);
  if (!typed) return spec.hint;
  return spec.hint ? `${spec.hint}. Types ${typed}` : `Types ${typed}`;
}

// A pull request waiting on the reader's review opens the same view.
function prByNumber(number) {
  const same = p => String(p.number) === String(number);
  return ((STATE && STATE.pulls) || []).find(same)
    || ((STATE && STATE.review_pulls) || []).find(same) || null;
}

// Only the open view can use this read. Keep prByNumber and the board's lists unchanged
// so looking at a PR never makes it a queue card or a target for board commands.
let PR_DETAIL = null;
const viewDetail = number => PR_DETAIL?.number === String(number) && String(PRVIEW) === String(number) ? PR_DETAIL : null;
const finishedPull = pr => pr?.state === "MERGED" || pr?.state === "CLOSED";
function viewPull(number) {
  const listed = prByNumber(number), detail = viewDetail(number)?.pull;
  const pr = listed || detail;
  if (pr?.checks_known === false) return { ...pr, check_list: [] };
  if (pr?.display_checks) return { ...pr, check_list: pr.display_checks };
  return pr || null;
}
function viewPending() {
  const detail = viewDetail(PRVIEW);
  return detail ? detail.busy && !detail.pull && !detail.error : pullsPending();
}
// A failed read cannot confirm an empty list.
function viewFieldsMissing() {
  const detail = viewDetail(PRVIEW);
  if (detail) return !detail.pull || !!detail.error;
  return !viewPull(PRVIEW);
}
const viewMissing = () => viewDetail(PRVIEW)?.error ? `<div class="empty">${esc(PR_DETAIL.error)}</div>` : NO_PULL;

// Whether a PR on neither list can still open here. The sample data holds only some.
const readsPull = number => feature("github") && /^\d+$/.test(number) && (!FIXTURE || !!FIXTURE_STATE?.pr_detail?.[number]);

async function readPRDetail(number) {
  if (FIXTURE) return FIXTURE_STATE.pr_detail[number];
  const res = await fetchWithin(`${API}pr-detail?number=${number}`, { cache: "no-store" }, PR_CONV_TIMEOUT_MS);
  const body = await res.json().catch(() => ({}));
  if (!res.ok || String(body.pull?.number) !== String(number))
    throw new Error(body.error || "GitHub could not read this pull request");
  return body.pull;
}

async function refreshPRDetail() {
  const number = String(PRVIEW);
  if (prByNumber(number) || !readsPull(number)) {
    PR_DETAIL = null;
    return;
  }
  const held = viewDetail(number);
  if (held?.busy || (held && Date.now() < held.next)) return;
  const entry = PR_DETAIL = { number, busy: true, pull: held?.pull, error: held?.error };
  try {
    entry.pull = await readPRDetail(number);
    entry.error = null;
  } catch (err) {
    entry.error = `Could not read pull request #${number}: ${err.message || err}`;
  }
  entry.busy = false;
  entry.next = Date.now() + 30000;
  if (viewDetail(number) !== entry) return;
  if (held && held.error === entry.error && JSON.stringify(held.pull) === JSON.stringify(entry.pull)) return;
  renderPRView();
}

/* The open view lives in the URL hash so a refresh returns to it. `replaceState`
   keeps it out of the back button's history. `under` goes into the page's state. */
function setViewHash(hash, under = viewsUnder()) {
  // The prompt sheet lies over a view, whose tab stays selected.
  selectBoardTab(hash === "todo" ? shownHash() : hash);
  const url = new URL(location.href);
  url.hash = hash || (REVIEW_ON ? "review" : PULLS_ON ? "pulls" : ISSUES_ON ? "issues" : WORK_ON ? "worktab" : "");
  history.replaceState({ ...history.state, under: under.filter(h => viewId(h) !== viewId(hash)) }, "", url);
}

/* Sets the view-hash for a move the reader made, which drops an Ask or Coordinator answer
   still on its way. `setViewHash` alone keeps that answer wanted. */
function navigate(hash, under) {
  BOARD_OPEN++;
  setViewHash(hash, under);
}

/* The view-hashes closing the open view goes back through, the last one first. Each view
   is listed once. The page's state holds them, so they survive a reload. */
function viewsUnder() {
  return (history.state || {}).under || [];
}

/* The view-hashes each tab of the main panel was left with, by tab, the one in front last. They
   are in the page's state too. */
function viewsKept() {
  return (history.state || {}).kept || {};
}

function keepViews(kept) {
  history.replaceState({ ...history.state, kept }, "", location.href);
}

/* The kind of session each pull request view was left on, by `viewId`. It is in the page's state too. */
function kindsKept() {
  return (history.state || {}).kinds || {};
}

/* Called before the open view changes. A pull request left before its session attached keeps
   the kind it had. */
function keepSessionKind() {
  const kind = openSessionKind(PRVIEW);
  if (!kind) return;
  const kinds = { ...kindsKept(), [viewId(prViewHash())]: kind };
  history.replaceState({ ...history.state, kinds }, "", location.href);
}

/* The part of a view-hash that names the view, without a PR's tab, the runner's device
   or the section of Settings. */
function viewId(hash) {
  return hash.replace(/^(runner|settings)=.*/, "$1").replace(/\/.*/, "");
}

/* The tab of the board tool a view-hash names: "runner", "ask" or "coord". "" for any other view. */
function boardTool(hash) {
  const { coordinator } = sessionNames();
  return RUNNER_HASH.test(hash) ? "runner" : hash === `work=${coordinator}` ? "coord"
    : hash.startsWith("work=") && isAskSession(hash.slice(5)) ? "ask" : "";
}

/* The view-hash of the view in front, or "" when only the main panel shows. A sheet over
   a view does not count. */
function shownHash() {
  const shown = id => !el(id).hidden;
  if (shown("settings")) return `settings=${SETTINGS_SECTION}`;
  if (shown("runner")) return `runner=${RUNNER_DEV}`;
  if (ISSUE_OPEN && shown("issueview")) return `issue=${ISSUE_OPEN}`;
  return PRVIEW && shown("prview") ? prViewHash() : "";
}

/* Called before a view opens, while the one it opens from still shows. Closing the new view
   returns to that one, but a board tool takes the place of another one. Settings opens over
   any view and an issue over a pull request. Any other view is hidden. */
function enterView(hash) {
  const from = shownHash(), id = viewId(hash);
  const replaces = boardTool(from) && boardTool(hash);
  // A reload opens the view its hash already names, with nothing shown yet.
  const reloads = !from && viewId(location.hash.slice(1)) === id;
  keepSessionKind();
  navigate(hash, replaces || reloads ? viewsUnder() : from ? [...viewsUnder(), from] : []);
  closeViewMenu();
  if (id === "settings") return;
  hideSettings();
  if (id === "runner") hidePRView();
  else el("runner").hidden = true;
  if (!id.startsWith("issue=")) hideIssue();
}

/* Called once the view `hash` names is hidden. Goes back to the view it was opened from,
   or only forgets it when another view is in front. */
function leaveView(hash) {
  const at = location.hash.slice(1);
  const under = viewsUnder().filter(h => viewId(h) !== viewId(hash));
  if (viewId(at) !== viewId(hash)) { setViewHash(at, under); return; }
  // Before the view under it opens, which can wait on an answer of its own.
  BOARD_OPEN++;
  goBack(under);
}

/* Shows the last of the view-hashes `under` whose session still runs, with the others under it. */
function goBack(under) {
  const shown = h => viewId(h) === viewId(shownHash());
  let back = under.pop();
  while (back && !shown(back) && sessionEnded(back)) back = under.pop();
  if (back && !shown(back)) openViewForHash(back, true, kindsKept()[viewId(back)]);
  // The chat session and the coordinator show only once the board has answered.
  setViewHash(shownHash() || back || "", under);
}

/* Closes every open view and the machine drawer at once, so the main panel shows. */
function showBoard() {
  showMachine(false);
  if (!shownHash()) return;
  hideSettings();
  el("runner").hidden = true;
  hideIssue();
  hidePRView();
  navigate("", []);
}

/* Answers a press of one of the main panel's tabs. A tab comes back with the views it was left
   with. The selected tab closes its views and shows its list. */
function pressDeck(tab) {
  // Until a reload has restored the panel's tab, only storage names it.
  const from = viewsRestored ? deckShown() : deckKept() || "queue";
  // The chat session and the coordinator are named in the hash before they show.
  const front = shownHash() || location.hash.slice(1);
  const views = [...viewsUnder(), front].filter(h => !DECK_HASHES.includes(h));
  const kept = { ...viewsKept(), [from]: views };
  const back = tab === from && !boardTool(front) ? [] : kept[tab] || [];
  // A board tool has a tab of its own, so it comes back only under another view.
  while (back.length && (boardTool(back.at(-1)) || sessionEnded(back.at(-1)))) back.pop();
  delete kept[tab];
  keepSessionKind();
  showBoard();
  showDeck(tab);
  keepViews(kept);
  goBack(back);
}

/* Whether a view-hash names a session the board does not know to be running. Attaching to
   an ended one would start an empty shell in its place. */
function sessionEnded(hash) {
  const session = (hash.match(/^work=(.+)$/) || [])[1];
  const { coordinator } = sessionNames();
  // The board starts these two again itself.
  if (!session || !STATE || isAskSession(session) || session === coordinator) return false;
  if (session === (panel("trunk_red").data || {}).lead_session) return !trunkRedLead();
  const card = (STATE.todos || []).find(t => t.session === session);
  return !card || (!card.running && !card.session_unknown);
}

// The runner hash carries its tab so a reload returns to that device. A bare
// `runner` is still accepted.
const RUNNER_HASH = /^runner(?:=([A-Za-z0-9_.-]+))?$/;

// The PR view's tab follows a slash. Session, the tab it opens on, is left out.
const PR_HASH = /^pr=(?=\d{1,9}(?:\/|$))0*([1-9]\d*)(?:\/([a-z]+))?$/;

/* The hash for what the PR view shows. A task session shows there too, without tabs. */
function prViewHash() {
  const work = String(PRVIEW).match(/^work:(.+)$/);
  if (work) return `work=${work[1]}`;
  return `pr=${PRVIEW}${PR_TAB === "session" ? "" : `/${PR_TAB}`}`;
}

// The hashes of the main panel's tabs, and none, which names no tab.
const DECK_HASHES = ["", "issues", "review", "pulls", "worktab"];

/* Opens the view a view-hash names, for a reload and for going back to it. `back` is false
   for a view opened anew, whose answer then counts wherever the page is by then. `kind` names
   the session a pull request attaches first. */
function openViewForHash(h, back = true, kind = "") {
  const pr = h.match(PR_HASH);
  const work = h.match(/^work=([A-Za-z0-9_.-]+)$/);
  const runner = h.match(RUNNER_HASH);
  const settings = h.match(/^settings(?:=([a-z]+(?:\/[A-Za-z0-9_.-]+)?))?$/);
  if (pr) { openPRView(pr[1], kind); if (pr[2]) showPRTab(pr[2]); }
  else if (work && isAskSession(work[1])) openAsk(false, back ? h : "", work[1]);
  else if (work && work[1] === sessionNames().coordinator) openCoordinator(false, back ? h : "");
  else if (work) openWorkSession(work[1]);
  else if (runner) { if (runner[1]) RUNNER_DEV = runner[1]; openRunner(); }
  else if (settings) openSettings(settings[1]);
  else if (h === "issues" || h === "review" || h === "pulls") showDeck(h);
  // Never `#work`, which is the id of the cards' element and would scroll to it.
  else if (h === "worktab") showDeck("work");
  else if (/^issue=\d+$/.test(h)) openIssue(h.slice(6));
  else if (h === "todo") openCompose();
  else setViewHash("");
}

/* A view open over the main panel hides which panel tab was under it, so that tab
   comes back first. A hash naming a panel tab, or none, decides it alone. */
function restoreView() {
  const kept = takeKeptView();
  const h = location.hash.replace(/^#/, "") || kept;
  // Without a hash the panel opens on the merge queue, so an older tab must not come back later.
  if (!h) try { sessionStorage.removeItem(DECK_KEY); } catch { /* storage may be blocked */ }
  const deck = deckKept();
  if (!DECK_HASHES.includes(h)) {
    if (deck || /^issue=/.test(h)) showDeck(deck || "issues");
    setViewHash(h);
  }
  openViewForHash(h);
}

/* `kind` names the session to attach first, such as the one a Needs you row asks from. */
async function openPRView(number, kind = "") {
  // Opened from its hash, as another repo's Needs you row does, it attaches the session that asks.
  const pull = !kind && prByNumber(number);
  kind = kind || (pull && (prNeed(pull) || {}).session) || "";
  closeAskTab();
  enterView(`pr=${number}`);
  // A linked PR replaces the session host. Detach before waiting for its session list,
  // so the view switch cannot act on the conversation we just left.
  if (PRVIEW !== String(number) && shownSession()) closeTerminal();
  PRVIEW = String(number);
  el("prview").classList.remove("boardtool");
  PRVIEW_LIVE = [];
  PRVIEW_LIVE_AT = Infinity;
  el("prview").hidden = false;
  renderPRView();
  // `?agent=claude` or `?agent=codex` opens the fixture's agent view, for screenshots.
  if (FIXTURE && qs("agent")) { openAgentFixture(qs("agent")); return; }
  // Attach what this pull request already has and start nothing, so browsing leaves
  // no Claude running. A running converge comes first, then newest first.
  try {
    const res = await fetch(`${API}sessions?pr=${encodeURIComponent(number)}`);
    const body = await res.json();
    if (PRVIEW !== String(number)) return;
    const running = !!(((prByNumber(number) || {}).pr_run || {}).running);
    const rank = s => (kind && s.kind === kind ? 2 : running && s.kind === "converge" ? 1 : 0);
    for (const s of body.sessions || []) noteSessionView(s.name, s);
    const live = (body.sessions || []).slice()
      .sort((a, b) => rank(b) - rank(a) || b.touched - a.touched);
    PRVIEW_LIVE = live.map(s => s.kind);
    PRVIEW_LIVE_AT = performance.now();
    if (live.length) mountTerminal(live[0].name, true);
    else showNoSession();
    renderPRView();
  } catch (err) {
    // The buttons still work, and the next workflow answer brings the sessions.
    if (PRVIEW === String(number)) PRVIEW_LIVE_AT = 0;
  }
}

/* A chart of the app's `vitals cpu=… mem=…` log lines, drawn under the run
   controls. Inline SVG, so there is no charting library to vendor. */
function sparkline(values, klass) {
  const points = values.filter(v => typeof v === "number" && isFinite(v));
  if (points.length < 2) return "";
  const hi = Math.max.apply(null, points);
  const lo = Math.min.apply(null, points);
  // A flat series gets a floor, so it sits along the bottom rather than reading as
  // a peak.
  const span = hi - lo > 0.0001 ? hi - lo : 1;
  const w = 100, h = 28;
  const path = points.map((v, i) => {
    const x = (i / (points.length - 1)) * w;
    const y = h - ((v - lo) / span) * h;
    return `${x.toFixed(2)},${y.toFixed(2)}`;
  }).join(" ");
  // `preserveAspectRatio=none` so the line stretches to whatever width the row
  // gets, rather than being letterboxed in the middle of it.
  return `<svg class="spark ${klass}" viewBox="0 0 ${w} ${h}" preserveAspectRatio="none"
    aria-hidden="true"><polyline points="${path}"/></svg>`;
}

function vitalsRow(label, values, unit, klass) {
  const points = values.filter(v => typeof v === "number" && isFinite(v));
  if (!points.length) return "";
  const last = points[points.length - 1];
  const peak = Math.max.apply(null, points);
  // One decimal at every size, so a slow leak shows as a steady climb rather than
  // a sudden step.
  return `<div class="vrow">
    <span class="vlabel">${esc(label)}</span>
    ${sparkline(values, klass)}
    <span class="vnow mono">${last.toFixed(1)}${esc(unit)}</span>
    <span class="vpeak mono" title="Peak over the samples held">peak ${peak.toFixed(1)}${esc(unit)}</span>
  </div>`;
}

function renderVitals() {
  const host = el("pv-vitals");
  if (!host) return;
  // This pull request's run, whichever lane it was started on.
  const runs = appRuns().filter(r => String(r.pr || "") === String(PRVIEW) && (r.vitals || []).length);
  const run = runs.sort((a, b) => (b.vitals || []).length - (a.vitals || []).length)[0];
  if (!run) { host.hidden = true; host.innerHTML = ""; return; }
  const samples = run.vitals || [];
  const at = key => samples.map(s => s[key]);
  const thermal = (samples[samples.length - 1] || {}).thermal;
  // Named rather than coloured alone: "serious" is the one worth reading as a
  // word, and a reader should not have to know which shade means what.
  const hot = thermal && thermal !== "nominal"
    ? `<span class="chip ${thermal === "critical" ? "bad" : "warn"}">${esc(thermal)}</span>` : "";
  const threads = at("threads").filter(v => typeof v === "number");
  const rows = [
    vitalsRow("CPU", at("cpu"), "%", "s-cpu"),
    vitalsRow("Memory", at("mem"), " MB", "s-mem"),
  ].filter(Boolean).join("");
  if (!rows) { host.hidden = true; host.innerHTML = ""; return; }
  host.hidden = false;
  host.innerHTML = `<div class="vhead">
      <span class="t">Vitals</span>
      <span class="vmeta mono">${samples.length} sample${samples.length === 1 ? "" : "s"}${
        threads.length ? ` · ${threads[threads.length - 1]} threads` : ""}</span>
      ${hot}
      <span class="sp"></span>
      <span class="vmeta">${esc(runLabel(run.platform))}</span>
    </div>${rows}`;
}

function closePRView() {
  const hash = prViewHash();
  hidePRView();
  leaveView(hash);
}

/* Closes the pull request or task session `hash` names, since it was removed or its session
   ended. One waiting under another view or on another tab is only forgotten, so going back
   does not reopen it. */
function closeView(hash) {
  keepViews(Object.fromEntries(Object.entries(viewsKept())
    .map(([tab, views]) => [tab, views.filter(h => viewId(h) !== viewId(hash))])));
  const kinds = { ...kindsKept() };
  delete kinds[viewId(hash)];
  history.replaceState({ ...history.state, kinds }, "", location.href);
  if (PRVIEW && viewId(prViewHash()) === viewId(hash)) hidePRView();
  leaveView(hash);
}

function hidePRView() {
  if (!PRVIEW) return;
  el("prview").hidden = true;
  RELATED = null;
  closeViewMenu();
  closeArtifactMenu();
  hidePeek();
  if (el("picview").open) closePicture();
  // An armed override stays with its view, so it never fires on a pull request
  // nobody is looking at.
  [...PR_ACTION_ARMED].filter(k => k.startsWith(`${PRVIEW}:`))
    .forEach(k => PR_ACTION_ARMED.delete(k));
  PRVIEW = null;
  PR_DETAIL = null;
  PRVIEW_BUILT = null;
  PR_TAB = "session";
  REVIEW_POP.open = false;
  hidePeople();
  PRVIEW_REVIVED = null;
  closeTerminal();
}

// A link to a local file gets no `href`, which would open a board URL. `linkPaths` makes
// it a control where the agent view can show the file.
const MD_LOCAL_LINK = /\[([^\]]+)\]\((?:&lt;((?:\/(?!\/)|~\/|file:).*?)&gt;|((?:\/(?!\/)|~\/|file:)(?:[^()\n]|\([^()\n]*\))*?))(?:(?<! ) +&quot;(?:(?!&quot;)[^\n])*&quot;)?\)/gi;

// Punctuation that belongs to the sentence when it ends a web address.
const URL_TRAILING = "?!.,:;*_~’–〜～";
// An apostrophe inside a word of a web address. Any other one is a closing quote or a possessive.
const URL_APOSTROPHE = String.raw`&#39;(?!${URL_POSSESSIVE})(?=[\p{L}\p{N}_])`;
// A pair of brackets inside a web address in `esc`-ed text. It can hold one more level of pairs.
const URL_PAIR = [["\\(", "\\)"], ["\\[", "\\]"], ["\\{", "\\}"]].map(([open, close]) => {
  const inner = String.raw`(?!${URL_END})[^\s<>&${open}${close}\x60]|&amp;|&#39;`;
  return `${open}(?:${inner}|${open}(?:${inner})*${close})*${close}`;
}).join("|");
// One piece of a web address in `esc`-ed text, with no character of `except`. A closing bracket counts
// only in a pair, so the last one in "(see https://example.test)" is not part of the address.
const urlPiece = (except = "") => String.raw`&amp;|${URL_PAIR}|(?!${URL_STOP})[^\s<>&()[\]{}\x60${except}]`;
// What an address can hold but not end with. An opening bracket is here only when it starts no pair.
// One whose text runs into punctuation of another script, or holds a space and closes on the same line,
// ends the address instead. A `…` there does not, because `BARE_URL` has to reach it to see that the
// address was cut short.
const URL_MIDDLE = String.raw`${URL_APOSTROPHE}|(?!${URL_PAIR}|[([{][^\s<>()[\]{}\x60…]*(?:(?!…)${URL_END}|[^\S\n][^<>()[\]{}\n]*[)\]}]))[([{]`;
// The host of a web address, with its user name and port. It holds no apostrophe, comma or bracket,
// so "https://example.test's" is linked without the `'s`.
const URL_HOST = String.raw`[\p{L}\p{N}](?:(?:(?!${URL_GLUED})[\p{L}\p{M}\p{N}._~%:@-])*(?!${URL_GLUED})[\p{L}\p{M}\p{N}])?`;
// A placeholder such as `<id>` or `<owner/repo>` in `esc`-ed text: anything in angle brackets but a closing
// tag, a comment, an address or an HTML tag that often follows one. Right after `=`, as in `?code=<code>`,
// such a tag name is a placeholder too.
const URL_PLACEHOLDER = String.raw`&lt;(?![/!]|https?://|(?<!=&lt;)(?:br|hr|b|i|em|strong|sub|sup|code|p|td|li) ?/?&gt;)[^\s<>&][^<>&\n]*&gt;`;
// A link, code or any other tag, or an address with a placeholder in its host or port, such as
// "http://localhost:$PORT" or "https://preview-*.example.test", which all stay as they are. A `*` or a `[…]`
// right after the host is one only when the address goes on, since emphasis or a note can follow too. Or a
// bare web address and what shows that it is not whole: a `…` or a `URL_PLACEHOLDER`. Chinese and Japanese put
// no space before an address, so only a Latin letter or a digit before it makes it part of a word.
const BARE_URL = new RegExp(String.raw`<a\b[\s\S]*?</a>|<code>[\s\S]*?</code>|<[^>]*>`
  + String.raw`|https?://${URL_HOST}(?:[-._:@]*(?=[{$])|[-_:@]+(?=\[)|:\*|[-._:@]*(?:\*|\[[^\s<>()[\]{}]+\])(?=/|[.:-]?[\p{L}\p{N}]))`
  + String.raw`|(?<![\p{Script=Latin}\p{N}])(https?://${URL_HOST}(?:\.?(?=[/?#])(?:${urlPiece()}|${URL_MIDDLE})*(?:${urlPiece(URL_TRAILING)}))?)((?:[${URL_TRAILING}([{%@-]|&#39;)*(?:…|${URL_PLACEHOLDER}))?`, "gu");

/* Links every web address in `html` that is no link yet, one of a pull request or issue as a mention. `html` must be built from `esc`-ed text. */
const linkUrls = html => html.replace(BARE_URL, (part, url, cut) => !url || cut ? part
  : markLink(`<a href="${url}" target="_blank" rel="noopener">${url}</a>`));

// A markdown subset for what agents write: headings, paragraphs, bullets, inline
// code, fences, tables, bold, links, bare web addresses and `#123` mentions. GitHub renders its own text. Text is escaped first and
// every construct is built from escaped text, so a body cannot inject markup.
// `mdInline` is the part inside one line. Pass `links` false for text placed
// inside a button, which cannot hold one. Pass `boardRefs` of the whole body only
// when the text belongs to the board's repository.
function mdInline(t, links = true, refs) {
  const html = esc(t)
    .replace(/`([^`]+)`/g, "<code>$1</code>")
    .replace(/\*\*([^*]+)\*\*/g, "<strong>$1</strong>")
    .replace(MD_LOCAL_LINK, (link, text, quoted, bare) => {
      // The web-link pass below also reads this link, so a bracket in its path or label must not match there.
      const path = esc(localPath(unesc(quoted || bare))).replace(/[[\]]/g, c => c === "[" ? "&#91;" : "&#93;");
      return path ? `<a data-path="${path}" title="${path}">${text.replace(/\[/g, "&#91;")}</a>` : text;
    })
    // The target can hold pairs of brackets of its own. A `<` starts a tag written above, which
    // must not end up inside the `href`.
    .replace(/\[([^\]]+)\]\(((?:[^()\s<]|\([^()\s<]*\))+)\)/g, (link, text, href) => safeHref(href)
      ? `<a href="${href}" target="_blank" rel="noopener">${text}</a>` : text);
  return links ? linkUrls(markRefs(html, refs)) : html.replace(/<\/?a\b[^>]*>/g, "");
}

// Whether a click on a mention of this repo opened that pull request's or issue's view, at the
// review thread the link names. Any other number, or a click asking for a new tab, follows the
// link to GitHub.
function openMention(ev) {
  const a = ev.target.closest("a[data-mention]");
  if (!a || ev.button || ev.metaKey || ev.ctrlKey || ev.shiftKey || ev.altKey) return false;
  const number = a.dataset.mention;
  // A merged pull request can leave the board while its view is open.
  const known = a.dataset.ref && refState(a.dataset.ref);
  const pull = !!prByNumber(number) || PRVIEW === number
    || (readsPull(number) && ["open", "draft", "closed", "merged"].includes(known));
  if (!pull && !isIssue(number)) return false;
  ev.preventDefault();
  if (!pull) { openIssue(number); return true; }
  if (el("prview").hidden || PRVIEW !== number) openPRView(number);
  else enterView(prViewHash());
  if (/^#discussion_r\d+$/.test(a.hash)) openThreadLink(number, a.href);
  return true;
}

// Whether a click on a mention of another repo opened it in that repo's board. A click asking for a
// new tab follows the link to GitHub.
function otherRepoClick(ev) {
  const a = ev.target.closest("a[data-ref]");
  if (!a || ev.button || ev.metaKey || ev.ctrlKey || ev.shiftKey || ev.altKey) return false;
  if (!openInOtherRepo(a.href)) return false;
  ev.preventDefault();
  return true;
}

const LOOPBACK = /^(127\.0\.0\.1|localhost)$/;

/* Opens what a link to this board names, as a click on its card would, and returns whether the
   link was this board's. The desktop app hands every other link to the browser, which has no
   cookie for this board. */
function openBoardLink(href) {
  let url;
  try { url = new URL(href); } catch { return false; }
  if (url.protocol !== "http:" || !LOOPBACK.test(url.hostname) || url.pathname !== "/" || url.search) return false;
  const hash = url.hash.slice(1);
  const [, session] = /^work=(.+)$/.exec(hash) || [];
  const names = sessionNames();
  const card = session && ((STATE && STATE.todos) || []).find(t => t.session === session);
  // Session names are unique to a board, so they hold when the app takes a new port at its next start.
  if (card) { todoAction("opensession", card.id); return true; }
  if (session && (isAskSession(session) || [names.coordinator, trunkRedLead()].includes(session))) { openViewForHash(hash, false); return true; }
  if (!LOOPBACK.test(location.hostname) || url.port !== location.port) return false;
  // Attaching to a session that is not there would create an empty one under its name.
  if (session) { toast("That task is not on this board.", null, true); return true; }
  const [, issue] = /^issue=(\d+)$/.exec(hash) || [];
  // Opened directly, so the view the link is in stays under it.
  if (issue) { openIssue(issue); return true; }
  const [, pr, tab] = PR_HASH.exec(hash) || [];
  if (pr && PRVIEW === pr) { closeIssue(); showPRTab(tab || "session"); return true; }
  if (pr && !readsPull(pr) && !prByNumber(pr)) { toast(`Pull request #${pr} is not on this board.`, null, true); return true; }
  // A tab of the main panel lies under every view, so they all close and leave no way back.
  if (DECK_HASHES.includes(hash)) showBoard();
  openViewForHash(hash, false);
  return true;
}

// Whether a click on a link opened it in this board. A click asking for a new tab follows the
// link, except in the desktop app, which has no tabs.
function boardLinkClick(ev) {
  const a = ev.target.closest("a[href]");
  if (!a || ev.button) return false;
  const inApp = document.documentElement.classList.contains("shell");
  if (!inApp && (ev.metaKey || ev.ctrlKey || ev.shiftKey || ev.altKey)) return false;
  // As written, so a relative link such as `#usage` in a description is not taken for the board.
  if (!openBoardLink(a.getAttribute("href"))) return false;
  ev.preventDefault();
  return true;
}

// The cells of a table's line. As on GitHub, a `|` in code splits too unless it is escaped.
function mdCells(line) {
  const cells = line.trim().split(/(?<!\\)\|/).map(c => c.trim().replace(/\\\|/g, "|"));
  if (!cells[0]) cells.shift();
  if (cells.length && !cells[cells.length - 1]) cells.pop();
  return cells;
}

// The `align` attribute of each column when `head` and `rule` open a table, else null.
// The rule is tested cell by cell, since one pattern for all of it backtracks badly.
function mdTableColumns(head, rule = "") {
  if (!head.includes("|") || !rule.includes("|")) return null;
  const marks = mdCells(rule);
  if (!marks.length || marks.length !== mdCells(head).length || !marks.every(c => /^:?-+:?$/.test(c))) return null;
  return marks.map(c => c.endsWith(":") ? ` align="${c.startsWith(":") ? "center" : "right"}"`
    : c.startsWith(":") ? ` align="left"` : "");
}

// A line without a `|` ends the table, so a sentence right after one is no row.
const MD_TABLE_ROW = /^(?!\s*(?:```|[-*]\s|#{1,3}\s)).*\|/;

// GitHub bodies without rendered HTML still have a repository. Agent messages do not.
const prMarkdown = src => mdBlocks(src, boardRefs(src));

function mdBlocks(src, refs) {
  const lines = String(src || "").split("\n");
  const inline = t => mdInline(t, true, refs);
  const out = [];
  let list = false, fence = false, buf = [];
  const closeList = () => { if (list) { out.push("</ul>"); list = false; } };
  for (let i = 0; i < lines.length; i++) {
    const line = lines[i];
    if (/^\s*```/.test(line)) {
      if (fence) { out.push("<pre>" + esc(buf.join("\n")) + "</pre>"); buf = []; fence = false; }
      else { closeList(); fence = true; }
      continue;
    }
    if (fence) { buf.push(line); continue; }
    if (/^\s*[-*]\s+/.test(line)) {
      if (!list) { out.push("<ul>"); list = true; }
      out.push("<li>" + inline(line.replace(/^\s*[-*]\s+/, "")) + "</li>");
      continue;
    }
    closeList();
    const columns = mdTableColumns(line, lines[i + 1]);
    if (/^###\s/.test(line)) out.push("<h3>" + inline(line.slice(4)) + "</h3>");
    else if (/^##\s/.test(line)) out.push("<h2>" + inline(line.slice(3)) + "</h2>");
    else if (/^#\s/.test(line)) out.push("<h2>" + inline(line.slice(2)) + "</h2>");
    else if (columns) {
      const row = (text, tag) => "<tr>" + mdCells(text).slice(0, columns.length)
        .map((cell, c) => `<${tag}${columns[c]}>${inline(cell)}</${tag}>`).join("") + "</tr>";
      let body = "";
      for (i++; MD_TABLE_ROW.test(lines[i + 1] || ""); i++) body += row(lines[i + 1], "td");
      out.push(`<table><thead>${row(line, "th")}</thead><tbody>${body}</tbody></table>`);
    }
    else if (line.trim()) out.push("<p>" + inline(line) + "</p>");
  }
  closeList();
  // An unterminated fence still has to render, or a body ending mid-block
  // silently loses its tail.
  if (fence && buf.length) out.push("<pre>" + esc(buf.join("\n")) + "</pre>");
  return out.join("\n");
}

/* The PR view's tabs, in order. Each pull request opens on its session. */
const PR_TABS = [
  ["session", "Session", '<rect x="1.75" y="2.75" width="12.5" height="10.5" rx="1.75"/><path d="M4.5 6.25 6.75 8 4.5 9.75M8.5 10h3"/>'],
  ["conversation", "Conversation", '<path d="M1.75 3.25c0-.55.45-1 1-1h7.5c.55 0 1 .45 1 1v5c0 .55-.45 1-1 1H6L3.5 11.5V9.25h-.75c-.55 0-1-.45-1-1z"/><path d="M13.25 5.75c.55 0 1 .45 1 1v4.5c0 .55-.45 1-1 1h-.75v2l-2.25-2H7.5"/>'],
  ["commits", "Commits", '<circle cx="8" cy="8" r="2.6"/><path d="M1 8h4.4M10.6 8H15"/>'],
  ["checks", "Checks", '<path d="M2 4.25l1.5 1.5L6.25 3M2 10.75l1.5 1.5 2.75-2.75M8.75 4.5h5.5M8.75 11h5.5"/>'],
  ["files", "Files changed", '<path d="M3.25 1.75h6.5l3 3v9.5h-9.5z"/><path d="M8 5.5v4M6 7.5h4M6 11.75h4"/>'],
];
let PR_TAB = "session";
// The Commits tab's count, known once the branch's commits are read.
let PR_COMMIT_COUNT = null;

const pvIcon = path => `<svg class="pvicon" viewBox="0 0 16 16" aria-hidden="true">${path}</svg>`;

/* Shows `tab` and hides every other pane. The session's pane stays mounted while
   hidden, so its terminal or agent view keeps running. */
function showPRTab(tab) {
  if (!PR_TABS.some(t => t[0] === tab)) return;
  PR_TAB = tab;
  // Settings or an issue can be open over the view when a launch switches its tab. Their hash stays.
  if (frontView() === "prview") setViewHash(prViewHash());
  REVIEW_POP.open = false;
  document.querySelectorAll("#prviewbody [data-pv-pane]").forEach(pane => {
    pane.hidden = pane.dataset.pvPane !== tab;
  });
  if (tab === "session") {
    agentFitComposer();
    if (AGENT_VIEW && AGENT_VIEW.unshown) {
      AGENT_VIEW.unshown = false;
      agentShowLatest();
    }
  }
  renderPRView();
  // Drawn after the view asked for a newer read, so it can say one is under way.
  if (tab === "conversation") renderConversation(String(PRVIEW));
  if (tab === "files") {
    renderPRFiles(true);
    refreshPRFiles(viewPull(PRVIEW), true);
  }
  if (tab === "commits") drawCommits();
}

/* The tab row's selection and counts, redrawn on every poll. */
function renderPRTabs(pr) {
  const list = (pr && pr.check_list) || [];
  const conv = (PR_CONV.get(String(PRVIEW)) || {}).data;
  const counts = {
    conversation: conv ? String(convCount(conv)) : "",
    commits: PR_COMMIT_COUNT == null ? "" : String(PR_COMMIT_COUNT),
    checks: list.length ? checksPassed(list) : "",
    files: PR_FILES && PR_FILES.files && PR_FILES.number === String(PRVIEW) ? String(PR_FILES.files.length) : "",
  };
  document.querySelectorAll("#pv-tabs [data-pv-tab]").forEach(b => {
    b.setAttribute("aria-selected", String(b.dataset.pvTab === PR_TAB));
  });
  for (const [id, text] of Object.entries(counts)) {
    const c = el(`pv-count-${id}`);
    if (c) c.textContent = text;
  }
  const state = list.length ? checksState(list) : "", count = el("pv-count-checks");
  if (count) {
    count.className = `pvcount${state ? ` ck-${state}` : ""}`;
    count.title = checkSummary(list);
    issueWrite(el("pv-icon-checks"), state ? checkGlyph(state) : pvIcon(PR_TABS.find(t => t[0] === "checks")[2]));
  }
  if (el("pv-tab-session")) el("pv-tab-session").hidden = PR_TAB !== "session";
}

/* GitHub's five blocks beside a diffstat: green and red in proportion to the lines
   added and removed. */
function diffBlocks(pr) {
  const add = Number(pr && pr.additions) || 0, del = Number(pr && pr.deletions) || 0;
  if (!add && !del) return "";
  let a = Math.round(5 * add / (add + del));
  if (del && a === 5) a = 4;
  if (add && a === 0) a = 1;
  return `<span class="pvblocks" aria-hidden="true">${"<i class=\"a\"></i>".repeat(a)}${"<i class=\"d\"></i>".repeat(5 - a)}</span>`;
}

// Each pull request's conversation as last read: the head it was read at, when,
// and the answer or why it failed. Read again when the head moves, and every few
// seconds while a tab showing it is open. `opening` is the description,
// reviewers and linked issues alone, drawn until the first whole answer lands in `data`.
// `stale` marks a read whose held `data` is older than the open tab ever shows, so the
// timeline says a newer one is on its way.
const PR_CONV = new Map();
// The board asks GitHub for the whole conversation only once it changed, so this is cheap.
const PR_CONV_EVERY_MS = 5000;
// After a failed read.
const PR_CONV_RETRY_MS = 60000;
const PR_CONV_STALE_MS = 120000;
const convOld = held => Date.now() - held.at >= (held.error ? PR_CONV_RETRY_MS : PR_CONV_EVERY_MS);
// Longer than the server needs at worst, so its own error arrives first: three change checks of
// 3 seconds each, a read GitHub cuts off after 10 seconds, and 30 more for `gh` to try again.
const PR_CONV_TIMEOUT_MS = 50000;
// What the reader unfolded: review rounds by their review's id, and threads by their own.
const PR_CONV_OPEN = new Set();

const PV_GLYPH = {
  commit: '<circle cx="8" cy="8" r="2.6"/><path d="M1 8h4.4M10.6 8H15"/>',
  file: '<path d="M3.25 1.75h6.5l3 3v9.5h-9.5z"/><path d="M9.5 1.75V5h3.25"/>',
  changes: '<path d="M3.25 1.75h6.5l3 3v9.5h-9.5z"/><path d="M8 5.5v4M6 7.5h4M6 11.75h4"/>',
  comment: '<path d="M2.25 3.25c0-.55.45-1 1-1h9.5c.55 0 1 .45 1 1v6.5c0 .55-.45 1-1 1H7l-3 2.75V10.75h-.75c-.55 0-1-.45-1-1z"/>',
  smile: '<circle cx="8" cy="8" r="6.25"/><path d="M5.25 9.5a3.1 3.1 0 0 0 5.5 0M5.9 6.1v.05M10.1 6.1v.05"/>',
  eye: '<path d="M1.25 8S3.75 3.25 8 3.25 14.75 8 14.75 8 12.25 12.75 8 12.75 1.25 8 1.25 8z"/><circle cx="8" cy="8" r="2"/>',
  check: '<path d="M3 8.5l3 3 7-7"/>',
  issue: '<circle cx="8" cy="8" r="6.25"/><circle cx="8" cy="8" r="1.1" fill="currentColor"/>',
  push: '<path d="M8 14V3M4.5 6.5 8 3l3.5 3.5"/>',
  merged: '<circle cx="4.5" cy="3.5" r="1.75"/><circle cx="4.5" cy="12.5" r="1.75"/><circle cx="11.5" cy="8.5" r="1.75"/><path d="M4.5 5.25v5.5M4.5 5.5c0 2.25 2 3 5.25 3"/>',
  closed: '<circle cx="8" cy="8" r="6.25"/><path d="M5.75 5.75l4.5 4.5M10.25 5.75l-4.5 4.5"/>',
  draft: '<path d="M3 13l1-3.5L11 2.5l2.5 2.5L6.5 12z"/>',
  tag: '<path d="M2 2.5h5.2L14 9.3 9.3 14 2.5 7.2z"/><circle cx="5" cy="5.3" r=".9" fill="currentColor"/>',
  flag: '<path d="M3.5 14V2.5h8l-1.8 3 1.8 3h-8"/>',
  waiting: '<circle cx="8" cy="8" r="3" fill="currentColor"/>',
  question: '<circle cx="8" cy="8" r="6.25"/><path d="M6.3 6.4a1.75 1.75 0 1 1 2.6 1.5c-.6.35-.9.7-.9 1.2M8 11.3v.05"/>',
  plan: '<rect x="2.75" y="1.75" width="10.5" height="12.5" rx="1.5"/><path d="M5.5 5.25h5M5.5 8h5M5.5 10.75h3"/>',
  terminal: '<rect x="1.75" y="2.75" width="12.5" height="10.5" rx="1.5"/><path d="m4.75 6.25 2 1.75-2 1.75M8.5 10.25h2.75"/>',
  loop: '<path d="M13.25 6.5A5.5 5.5 0 0 0 3.3 5M2.75 9.5A5.5 5.5 0 0 0 12.7 11M3.25 2v3h3M12.75 14v-3h-3"/>',
  alert: '<path d="M8 2.25 14.25 13.25H1.75z"/><path d="M8 6.5v3M8 11.35v.05"/>',
};
const PV_REVIEW = {
  APPROVED: { word: "approved these changes", chip: ["ok", "Approved"], badge: ["ok", "check"] },
  CHANGES_REQUESTED: { word: "requested changes", chip: ["bad", "Changes requested"], badge: ["bad", "changes"] },
  COMMENTED: { word: "reviewed", chip: ["", "Commented"], badge: ["", "eye"] },
  DISMISSED: { word: "reviewed", chip: ["", "Dismissed"], badge: ["", "eye"] },
};
// Where a reviewer stands, as the side column's icon: tone, glyph and its title.
const PV_STANDING = {
  APPROVED: ["ok", "check", "Approved"],
  CHANGES_REQUESTED: ["bad", "changes", "Requested changes"],
  COMMENTED: ["faint", "comment", "Left comments"],
  DISMISSED: ["faint", "comment", "Review dismissed"],
  REQUESTED: ["warn", "waiting", "Awaiting review"],
};

// Avatar URLs by login, a bot's ending in `[bot]`, from every conversation read so far.
const PR_AVATARS = new Map();
// What an avatar holds: the initial, with the picture over it once that loads.
const pvFace = (who, bot) => {
  const url = safeHref(PR_AVATARS.get(`${who}${bot ? "[bot]" : ""}`));
  return esc(String(who || "?")[0].toUpperCase()) + (url ? `<img src="${esc(url)}" alt="">` : "");
};
const pvAvatar = (who, bot, cls = "") => `<span class="pvav${cls ? " " + cls : ""}${bot ? " bot" : ""}" title="${esc(who)}">${pvFace(who, bot)}</span>`;
// An `error` event does not bubble, so it is caught on the way down.
document.addEventListener("error", ev => {
  if (ev.target.matches && ev.target.matches(".pvav > img")) ev.target.remove();
}, true);
const pvBot = bot => (bot ? `<span class="pvbot">bot</span>` : "");
const pvAgo = at => (at == null ? "" : `<span class="pvage">${ageSpan(at, "", true)} ago</span>`);
const pvWho = e => `<b>${esc(e.author)}</b>${pvBot(e.bot)}`;
// `/pull/N/commits/` has no page for a merge commit or a replaced head. `/commit/` has one for each.
const pvSha = (sha, pr) => extLink(sha && pr && pr.url ? `${pr.url.replace(/\/pull\/\d+$/, "")}/commit/${sha}` : "", `class="pvsha mono"`, esc(String(sha || "").slice(0, 7)));

// Text as GitHub rendered it, made safe by the server. The sample data and text that is
// not on GitHub yet hold markdown instead.
const pvBody = c => `<div class="md gh"${c.id ? ` data-body="${esc(c.id)}"` : ""}>${c.html == null ? prMarkdown(c.body) : markLinks(c.html)}</div>`;
const pvSaid = c => !!(c.html == null ? c.body : c.html);

/* The comments the Conversation tab's pill counts: plain comments, review bodies
   and every comment in a thread. */
function convCount(conv) {
  let n = 0;
  for (const e of conv.timeline || []) {
    if (e.kind === "comment") n += 1;
    else if (e.kind === "review") n += pvSaid(e) ? 1 : 0;
    else if (e.kind === "thread") n += (e.comments || []).length;
  }
  return n;
}

function keepAvatars(answer) {
  for (const [who, url] of Object.entries((answer && answer.avatars) || {})) PR_AVATARS.set(who, url);
}

// How the checks of each commit stand, by hash. `/api/pr-commit-checks` brings them after the
// timeline, since GitHub needs many seconds for a long one.
const COMMIT_CHECKS = new Map();
// The last read of them for each pull request: when it ended and which commits it was for.
const COMMIT_CHECKS_READ = new Map();
const COMMIT_CHECKS_EVERY_MS = 60000;
// The sample data has the state on the commit itself.
const commitChecks = e => (COMMIT_CHECKS.has(e.sha) ? COMMIT_CHECKS.get(e.sha) : e.checks);

/* Reads how the checks of the open pull request's commits stand: at once for a commit not
   asked about yet, and every minute while a tab showing them is open. A failure stays silent
   and keeps the marks drawn. */
async function refreshCommitChecks(number) {
  if (FIXTURE || document.hidden || String(PRVIEW) !== number) return;
  const { data } = PR_CONV.get(number) || {};
  const shas = ((data && data.timeline) || []).filter(e => e.kind === "commit" && e.sha).map(e => e.sha);
  if (!shas.length) return;
  const last = COMMIT_CHECKS_READ.get(number);
  if (last && last.busy) return;
  const old = last && ["conversation", "commits"].includes(PR_TAB) && Date.now() - last.at >= COMMIT_CHECKS_EVERY_MS;
  if (last && !old && shas.every(sha => last.shas.has(sha))) return;
  const read = { shas: new Set(shas), busy: true, at: 0 };
  COMMIT_CHECKS_READ.set(number, read);
  let checks = {};
  try {
    const res = await fetchWithin(`${API}pr-commit-checks?number=${encodeURIComponent(number)}`, { cache: "no-store" }, PR_CONV_TIMEOUT_MS);
    if (res.ok) checks = (await res.json()).checks || {};
  } catch {
    // The next read tries again.
  }
  Object.assign(read, { busy: false, at: Date.now() });
  const changed = Object.keys(checks).filter(sha => COMMIT_CHECKS.get(sha) !== checks[sha]);
  for (const sha of changed) COMMIT_CHECKS.set(sha, checks[sha]);
  if (!changed.length) return;
  // Another pull request may be open by now, and it can list the same commits.
  // Only the marks, since a redraw of the timeline drops the focus and any selected text.
  for (const mark of el("pv-timeline")?.querySelectorAll("[data-commit-checks]") || []) {
    const sha = mark.dataset.commitChecks;
    if (changed.includes(sha)) mark.innerHTML = checks[sha] ? checkGlyph(checks[sha]) : "";
  }
  drawCommits();
}

/* Reads the description, reviewers and linked issues for `entry`, whose whole read can take
   many seconds. A board that read this pull request before answers with that whole read. A
   failure stays silent, since the whole read reports its own. */
async function readOpening(number, entry) {
  let opening;
  try {
    const res = await fetchWithin(`${API}pr-opening?number=${encodeURIComponent(number)}&held=1`,
      { cache: "no-store" }, PR_CONV_TIMEOUT_MS);
    if (!res.ok) return;
    opening = await res.json();
  } catch {
    return;
  }
  // With `again`, this answer may be older than a task ticked meanwhile. The next read replaces it.
  if (PR_CONV.get(number) !== entry || entry.data || entry.again) return;
  if (opening.timeline) Object.assign(entry, { data: opening, stale: true });
  else entry.opening = opening;
  keepAvatars(opening);
  if (String(PRVIEW) !== number) return;
  drawConversation(number);
  renderPRTabs(viewPull(number));
  refreshCommitChecks(number);
}

/* Reads the conversation when the head moved, when a write asks with `force`, or when a
   tab showing it is open and the last read is a few seconds old. Never on every render. */
async function refreshConversation(number, pr, force = false) {
  refreshCommitChecks(number);
  const head = (pr && pr.head_sha) || "";
  const held = PR_CONV.get(number);
  // Without its details a pull request has no head yet, which is no push.
  if (held && !held.head) held.head = head;
  const moved = !!held && !!head && held.head !== head;
  // A read under way may predate what asks for this one, so it reads again after.
  if (held && held.busy) {
    held.again = held.again || force || moved;
    return;
  }
  const old = held && ["conversation", "commits", "files"].includes(PR_TAB) && !document.hidden && convOld(held);
  if (held && !moved && !old && !force) return;
  const entry = { head, at: Date.now(), busy: true, data: held ? held.data : null, opening: held ? held.opening : null, error: null,
    stale: !!held && Date.now() - held.at >= PR_CONV_STALE_MS };
  PR_CONV.set(number, entry);
  if (!FIXTURE && !entry.data) readOpening(number, entry);
  let was = entry.data;
  try {
    if (FIXTURE) {
      entry.data = ((FIXTURE_STATE && FIXTURE_STATE.pr_conversation) || {})[number]
        || { author: (pr && pr.author) || "", bot: false, description: { body: "" }, reviewers: [], issues: [], timeline: [] };
    } else {
      const res = await fetchWithin(`${API}pr-conversation?number=${encodeURIComponent(number)}`,
        { cache: "no-store" }, PR_CONV_TIMEOUT_MS);
      const body = await res.json().catch(() => ({}));
      if (!res.ok) throw new Error(body.error || `status ${res.status}`);
      // Read again, since `readOpening` may have filled it in.
      was = entry.data;
      // Older than a task ticked meanwhile. The read asked for with `again` replaces it.
      if (!entry.again) entry.data = body;
    }
  } catch (err) {
    entry.error = `The reviews and timeline could not be read: ${String(err.message || err)}.`;
  }
  entry.busy = false;
  entry.at = Date.now();
  keepAvatars(entry.data);
  foldResolved(was, entry.data);
  if (String(PRVIEW) === number) {
    // A redraw drops the focus and any selected text, so one that changes nothing is skipped.
    const same = was && !(held && held.error) && !entry.error && convKey(was) === convKey(entry.data);
    if (same) renewSignatures(entry.data);
    else drawConversation(number);
    const wait = el("pv-tlwait");
    if (wait) wait.innerHTML = "";
    renderPRTabs(viewPull(number));
    renderPRFiles();
    drawCommits();
    refreshCommitChecks(number);
  }
  if (entry.again) refreshConversation(number, viewPull(number), true);
  showLinkedThread(number);
}

/* Reads the open pull request's conversation again once it is due. The view is redrawn only
   when the board's own state changes, and comments arrive without that. */
function refreshOpenConversation() {
  // A view of a session without a pull request has no conversation.
  if (!PRVIEW || String(PRVIEW).startsWith("work:") || FIXTURE || document.hidden) return;
  refreshPRDetail();
  refreshConversation(String(PRVIEW), viewPull(PRVIEW));
}

// How long the pointer rests on a pull request before it is read ahead, so one crossing the
// board reads nothing.
const PR_AHEAD_MS = 120;
const PR_AHEAD = { number: null, timer: null };

/* Reads the conversation of a pull request the pointer rests on, so opening it need not wait
   for GitHub. Each head is read once. */
document.addEventListener("mouseover", ev => {
  const row = ev.target.closest("[data-pr-open], [data-need-pr], [data-review-open], [data-pull-row]");
  const { prOpen, needPr, reviewOpen, pullRow } = row ? row.dataset : {};
  const number = prOpen || needPr || reviewOpen || pullRow || null;
  if (number === PR_AHEAD.number) return;
  clearTimeout(PR_AHEAD.timer);
  PR_AHEAD.number = number;
  PR_AHEAD.timer = number && setTimeout(readAhead, PR_AHEAD_MS, number);
});

async function readAhead(number) {
  const pr = prByNumber(number);
  if (!pr) return;
  await refreshConversation(number, pr);
  const entry = PR_CONV.get(number);
  // Dropped, so opening the pull request asks again rather than showing an old failure.
  if (entry && entry.error && !entry.data && String(PRVIEW) !== number) PR_CONV.delete(number);
}

// GitHub signs a private file's URL anew for each read. A signature expires after a few minutes.
const unsigned = text => text.replace(/([?&]|&amp;)jwt=[\w.-]+/g, "");
// A conversation as text to compare.
const convKey = conv => unsigned(JSON.stringify(conv));

/* Puts the signatures of `conv` into the links and images already drawn. An image that has
   loaded is left alone, since a new URL would load it again. */
function renewSignatures(conv) {
  const signed = JSON.stringify(conv).match(/https:[^"\\\s<>]+?jwt=[^"\\\s<>]+/g) || [];
  const fresh = new Map(signed.map(url => url.replace(/&amp;/g, "&")).map(url => [unsigned(url), url]));
  for (const attr of ["href", "src"]) {
    for (const node of document.querySelectorAll(`[data-body] [${attr}*="jwt="]`)) {
      const url = fresh.get(unsigned(node.getAttribute(attr)));
      if (url && !(node.complete && node.naturalWidth)) node.setAttribute(attr, url);
    }
  }
}

/* Every text in a conversation: the description, comments, reviews and thread comments. */
function convTexts(conv) {
  return [conv.description, ...(conv.timeline || []).flatMap(e => (e.kind === "thread" ? e.comments || [] : [e]))].filter(Boolean);
}

// The task being written in each text, by the text's id: which box, and its new state.
const PR_TASKS = new Map();

/* Writes `html` into `host`, keeping each fold as the reader left it. A task still being
   written stays ticked, with every box of its text held until GitHub answers. */
function writeTexts(host, html) {
  const folds = () => [...host.querySelectorAll("[data-body]")].flatMap(text =>
    [...text.querySelectorAll("details")].map((fold, i) => [`${text.dataset.body} ${i}`, fold]));
  const was = new Map(folds().map(([key, fold]) => [key, fold.open]));
  host.innerHTML = html;
  for (const [key, fold] of folds()) if (was.has(key)) fold.open = was.get(key);
  for (const text of host.querySelectorAll("[data-body]")) holdTasks(text);
}

function holdTasks(text) {
  const task = PR_TASKS.get(text.dataset.body);
  if (!task) return;
  for (const box of text.querySelectorAll("[data-ghtask]")) {
    box.disabled = true;
    if (Number(box.dataset.ghtask) === task.index) box.checked = task.checked;
  }
}

// Longer than the 60 seconds the server gives `gh` to read the text and write it.
const PR_TASK_TIMEOUT_MS = 70000;

/* Ticks or clears one task box on GitHub, by rewriting the text it is in. A failure says why
   and puts the box back. It then reads again, since a write that timed out may have landed. */
async function setTask(box, home = prTaskHome()) {
  const text = box.closest("[data-body]");
  const id = text.dataset.body;
  const held = () => convTexts(home.data() || {}).find(t => t.id === id);
  const drawn = held();
  if (FIXTURE || !drawn) return;
  const task = { index: Number(box.dataset.ghtask), checked: box.checked };
  PR_TASKS.set(id, task);
  // A thread's text can be drawn in both tabs.
  for (const t of [text, ...document.querySelectorAll("#prviewbody [data-body]")]) holdTasks(t);
  let failed = null;
  try {
    const res = await fetchWithin(home.route, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ ...home.name, id, digest: drawn.digest, ...task }),
    }, PR_TASK_TIMEOUT_MS);
    const body = await res.json().catch(() => ({}));
    if (!res.ok) throw new Error(body.error || `GitHub refused (${res.status})`);
    // Looked up again, since a read may have replaced the conversation meanwhile.
    const now = held();
    if (now) Object.assign(now, body.text);
  } catch (err) {
    failed = String(err.message || err);
  }
  PR_TASKS.delete(id);
  if (failed) toast(failed, null, true);
  home.done(failed);
}

/* Where a task box of the open pull request is read, written and drawn. */
function prTaskHome() {
  const number = String(PRVIEW);
  return {
    route: `${API}pr/task`,
    name: { pr: number },
    texts: `${API}pr/text`,
    data() {
      const { data, opening } = PR_CONV.get(number) || {};
      return data || opening;
    },
    draw: () => redrawReview(number),
    done(failed) {
      this.draw();
      const entry = PR_CONV.get(number);
      if (failed || (entry && entry.busy)) refreshConversation(number, viewPull(number), true);
    },
  };
}

/* A task box ticked in Conversation or Files changed, or in the text `home` says. */
function taskChange(ev, home) {
  const box = ev.target.closest("[data-ghtask]");
  if (box) setTask(box, home);
}

function pvCard(e, head, avatar = pvAvatar(e.author, e.bot)) {
  return `<div class="pvit">${avatar}<div class="pvcard">
    <div class="pvcard-h">${head}${pvMore(e)}</div><div class="pvcard-b">${pvText(e)}</div></div></div>`;
}

/* One line of the timeline: what `e.author` did and when. Their avatar stands before the name,
   or with `gutter` beside the line, where a card has its own. */
const pvEvent = (glyph, e, html, { tone = "", gutter = false } = {}) =>
  `<div class="pvev">${gutter ? pvAvatar(e.author, e.bot) : ""}<span class="pvbadge${tone ? " " + tone : ""}">${pvIcon(PV_GLYPH[glyph])}</span>`
  + `<div class="pvev-t">${gutter ? "" : pvAvatar(e.author, e.bot, "xs")}${pvWho(e)} ${html} ${pvAgo(e.at)}</div></div>`;

/* The diff lines a thread sits on, its own line last, as GitHub shows them above the comments.
   `anchor` marks that last line, and `numbers` shows the line numbers. */
function pvExcerpt(rows, { anchor = true, numbers = true } = {}) {
  if (!rows || !rows.length) return "";
  const mark = { add: "+", del: "-" };
  const n = x => (numbers ? `<td class="pvn">${x == null ? "" : esc(x)}</td>` : "");
  return `<table class="pvexcerpt"><colgroup>${numbers ? `<col class="n"><col class="n">` : ""}<col></colgroup><tbody>${rows.map((r, i) =>
    `<tr class="${esc(r.kind)}${anchor && i === rows.length - 1 ? " anchor" : ""}">${n(r.old)}${n(r.new)}`
    + `<td class="pvc"><span class="pvmk">${mark[r.kind] || " "}</span>${esc(r.text) || "<br>"}</td></tr>`).join("")
  }</tbody></table>`;
}

/* A review thread. Conversation shows its file and the lines it sits on above the
   comments. Files changed draws it under its line, so it shows neither. A `pending`
   one is a comment of the review in progress. */
function pvThread(t, inFiles = false) {
  const open = !t.resolved || PR_CONV_OPEN.has(t.id);
  const first = t.comments[0];
  const people = [...new Set(t.comments.map(c => c.author))].join(", ");
  const said = `${t.comments.length} ${t.comments.length === 1 ? "comment" : "comments"} from ${esc(people)}`;
  const fold = t.resolved ? `<button class="pvlink" data-pv-fold="${esc(t.id)}">${open ? "Hide" : "Show"} conversation</button>` : "";
  const name = t.outdated ? `<span class="mono" title="${esc(t.path)}">${esc(t.path)}</span>`
    : `<button class="pvlink mono" data-pvr="goto" data-id="${esc(t.id)}" data-path="${esc(t.path)}" title="Show it in Files changed">${esc(t.path)}</button>`;
  const head = inFiles
    ? (t.resolved ? `<div class="pvth-fold"><span class="t-ok">${pvIcon(PV_GLYPH.check)}</span><span>Resolved conversation · ${said}</span>`
      + `<span class="sp"></span>${fold}</div>` : "")
    : `<div class="pvth-path">${pvIcon(PV_GLYPH.file)}${name}`
      + `${t.outdated ? `<span class="chip warn">Outdated</span>` : ""}${t.resolved ? `<span class="chip">Resolved</span>` : ""}<span class="sp"></span>`
      + (t.resolved ? `<span class="pvth-who">${said}</span>${fold}` : "") + `</div>`;
  const chip = t.pending ? `<span class="chip warn">Pending</span>` : "";
  const list = open ? (inFiles ? "" : pvExcerpt(t.excerpt)) + `<div class="pvth-list">${t.comments.map(c => `<div class="pvcm">${pvAvatar(c.author, c.bot, "sm")}
    <div class="pvcm-b"><div class="pvcm-h">${pvWho(c)}${pvAgo(c.at)}${chip}${pvMore(c)}</div>${pvText(c)}</div></div>`).join("")}</div>`
    + reviewFoot(t) : "";
  const card = `<div class="pvthread${open ? "" : " folded"}" data-thread="${esc(t.id)}">${head}${list}</div>`;
  return inFiles ? card : `<div class="pvit">${pvAvatar(first.author, first.bot)}${card}</div>`;
}

function pvTimelineItem(e, pr) {
  if (e.kind === "commit") {
    const checks = commitChecks(e);
    return `<div class="pvev commit"><span class="pvbadge min">${pvIcon(PV_GLYPH.commit)}</span>${pvAvatar(e.author, false, "xs")}
      <span class="pvev-subj" title="${esc(e.subject)}">${esc(e.subject)}</span><span class="sp"></span>
      <span class="pvck" data-commit-checks="${esc(e.sha)}">${checks ? checkGlyph(checks) : ""}</span>${pvAgo(e.at)}${pvSha(e.sha, pr)}</div>`;
  }
  if (e.kind === "review") {
    const r = PV_REVIEW[e.state] || PV_REVIEW.COMMENTED;
    const line = pvEvent(r.badge[1], e, r.word, { tone: r.badge[0], gutter: true });
    return pvSaid(e) ? line + pvCard(e, `${pvWho(e)} left a review ${pvAgo(e.at)}<span class="sp"></span>`
      + `<span class="chip${r.chip[0] ? " " + r.chip[0] : ""}">${r.chip[1]}</span>`, "") : line;
  }
  if (e.kind === "thread") return e.comments && e.comments.length ? pvThread(e) : "";
  if (e.kind === "comment") return pvCard(e, `${pvWho(e)} commented ${pvAgo(e.at)}`);
  if (e.kind === "review_requested") return pvEvent("eye", e, `requested a review from <b>${esc(e.who)}</b>`);
  if (e.kind === "force_pushed") {
    return pvEvent("push", e, `force-pushed the branch from ${pvSha(e.before, pr)} to ${pvSha(e.after, pr)}`);
  }
  if (e.kind === "merged") return pvEvent("merged", e, `merged commit ${pvSha(e.commit, pr)}`, { tone: "merged" });
  if (e.kind === "closed") return pvEvent("closed", e, "closed this", { tone: "bad" });
  if (e.kind === "reopened") return pvEvent("issue", e, "reopened this", { tone: "ok" });
  if (e.kind === "ready") return pvEvent("eye", e, "marked this pull request as ready for review");
  if (e.kind === "draft") return pvEvent("draft", e, "marked this pull request as draft");
  return "";
}

/* What the side column says about the issues the pull request closes. */
function linkedIssuesHTML(opening, entry) {
  if (!opening && !(entry && entry.error)) return waitLine("Reading");
  const issues = opening && opening.issues;
  if (!issues) return `<div class="t-mut">The linked issues could not be read.</div>`;
  if (!issues.length) return `<div class="t-mut">No linked issues.</div>`;
  return issues.map(i => `<div class="pvsr">${i.number ? markRefs(extLink(i.url, `class="pvlink"`,
    `<span class="mono">#${esc(i.number)}</span> ${esc(i.title)}`)) : `<span class="t-mut">One issue could not be read.</span>`}</div>`).join("")
    + `<div class="t-faint">Closes when this merges.</div>`;
}

/* Writes the description, the timeline under it and the reviewers from the last read. Called when a read lands or a thread folds, so a poll keeps the scroll. */
function drawConversation(number) {
  const host = el("pv-timeline");
  if (!host || el("pv-conv").dataset.conv !== number) return;
  const pr = viewPull(number);
  const caret = heldCaret();
  const entry = PR_CONV.get(number);
  const conv = entry && entry.data;
  const opening = conv || (entry && entry.opening);
  const author = (opening && opening.author) || (pr && pr.author) || "";
  const created = opening && opening.created != null ? opening.created : pr && pr.created_ts;
  const av = el("pv-desc-av");
  av.innerHTML = pvFace(author, !!(opening && opening.bot));
  av.title = author;
  av.classList.toggle("bot", !!(opening && opening.bot));
  const description = opening && opening.description;
  el("pv-desc-h").innerHTML = (author
    ? `${pvWho({ author, bot: opening && opening.bot })} opened this pull request ${pvAgo(created)}<span class="sp"></span><span class="chip">Author</span>`
    : "<b>Description</b>") + pvMore(description);
  writeTexts(el("pv-desc-body"), description && (pvSaid(description) || TEXT_EDITING.has(description.id)) ? pvText(description)
    : !description && !conv && !(entry && entry.error) ? waitBlock("Reading the description")
    : `<div class="empty">${description ? "This pull request has no description."
      // The page is read from disk, so it can be newer than the board process behind it.
      : conv ? "The running board is older than this page and sent no description. Restart the board to read it."
      : "The description could not be read."}</div>${pvReactions(description)}`);
  const note = entry && entry.error ? `<div class="pvtlnote">${esc(entry.error)}</div>`
    : !conv ? `<div class="pvtlnote">${waitLine("Reading the reviews and timeline")}</div>` : "";
  writeTexts(host, note + (conv ? roundsHTML(number, conv, pr) : ""));
  el("pv-tlwait").innerHTML = conv && entry.busy && entry.stale ? `<div class="pvtlnote">${waitLine("Reading what is new")}</div>` : "";
  const reviewers = (opening && opening.reviewers) || [];
  el("pv-reviewers").innerHTML = reviewers.map(r => {
    const [tone, glyph, title] = PV_STANDING[r.state] || PV_STANDING.COMMENTED;
    return `<div class="pvsr">${pvAvatar(r.author, r.bot, "xs")}<span class="nm">${esc(r.author)}</span>${pvBot(r.bot)}`
      + `<span class="sp"></span><span class="t-${tone}" title="${title}">${pvIcon(PV_GLYPH[glyph])}</span></div>`;
  }).join("") || (opening || (entry && entry.error)
    ? `<div class="t-mut">${opening ? "No reviews yet." : "The reviewers could not be read."}</div>` : waitLine("Reading"));
  el("pv-issues").innerHTML = linkedIssuesHTML(opening, entry);
  drawThreadBar(conv);
  putCaret(caret);
}

/* The Conversation tab: the description as the first card, then the reviews,
   threads, comments and events under it, with reviewers, labels, linked issues
   and the stack beside it. The stack is drawn on every visit, since merging a
   parent re-points its child at the trunk. */
// Draws the labels and the stack, which come from the board's read of the pull requests.
function pullSideKey(pr) {
  const row = p => [p.number, p.branch, p.base, p.title, p.draft, p.fork, p.state];
  return JSON.stringify([pr && row(pr), pr?.labels, pr?.labels_known, viewPending(), viewFieldsMissing(), viewDetail(PRVIEW)?.error,
    STATE?.project?.trunk, STATE?.project?.trunk_patterns, pr && !finishedPull(pr) && stackPulls(pr).map(row)]);
}
function drawPullSide(number) {
  const pr = viewPull(number);
  el("pv-conv").dataset.pulls = pullSideKey(pr);
  const labels = (pr && pr.labels) || [];
  el("pv-labels").innerHTML = pr?.labels_known === false ? `<div class="t-mut">Labels unavailable.</div>`
    : labels.map(l => `<span class="chip">${esc(l)}</span>`).join("")
    || (viewPending() ? waitLine("Reading") : viewFieldsMissing() ? viewMissing() : `<div class="t-mut">None yet.</div>`);
  renderStack(number);
}

function renderConversation(number) {
  const host = el("pv-conv");
  if (!host) return;
  if (host.dataset.conv !== number) {
    host.dataset.conv = number;
    host.innerHTML = `${threadBar()}<div class="pvconv">
      <div class="pvconvmain"><div class="pvtl">
        <div class="pvit"><span class="pvav" id="pv-desc-av"></span><div class="pvcard desc">
          <div class="pvcard-h" id="pv-desc-h"></div>
          <div class="pvcard-b" id="pv-desc-body"></div>
        </div></div>
        <div id="pv-timeline"></div>
        <div id="pv-tlwait"></div>
      </div>${reviewCommentBox(number)}</div>
      <aside class="pvside">
        <section><h4>Reviewers</h4><div id="pv-reviewers"></div></section>
        <section><h4>Labels</h4><div class="pvchips" id="pv-labels"></div></section>
        <section><h4>Linked issues</h4><div id="pv-issues"></div></section>
        <section><h4>Stack</h4><div id="pv-stack"></div></section>
      </aside>
    </div>`;
    // `reviewClick` returns false for a click that is not its own, which would cancel the click here.
    host.onclick = ev => { reviewClick(ev); };
    host.oninput = reviewInput;
    host.onchange = ev => taskChange(ev);
    drawConversation(number);
  }
  drawPullSide(number);
}

/* The Checks tab's list grouped by workflow. Written only when the checks or the tab
   change, so a poll keeps the list's scroll. */
function renderPRChecks(list) {
  const pane = el("pv-checks-list");
  if (!pane) return;
  const key = checksKey(PRVIEW, true);
  const flows = [...new Set(list.map(c => c.workflow || "Checks"))];
  const shown = PR_TAB === "checks";
  const busy = busyRuns(list);
  const pending = !list.length && viewPending();
  const missing = viewPull(PRVIEW)?.checks_known === false ? `<div class="empty">Checks unavailable.</div>`
    : !list.length && viewFieldsMissing() ? viewMissing() : "";
  const sig = JSON.stringify([key, list, shown, pending, missing, [...busy], flows.map(w => CHECKS_ALL.has(`${key}:${w}`))]);
  if (pane.dataset.sig === sig) return;
  pane.dataset.sig = sig;
  if (!shown) return;
  if (!list.length) {
    pane.innerHTML = `<div class="pvnarrow">${pending ? waitBlock("Reading the checks from GitHub")
      : missing || `<div class="empty">No checks have reported on this pull request.</div>`}</div>`;
    return;
  }
  const glyph = checksState(list);
  const word = { failed: "Some checks were not successful", running: "Some checks haven't completed yet",
    passed: "All checks have passed" }[glyph];
  pane.innerHTML = `<div class="pvnarrow">
    <div class="pvbox pvcksum">${checkGlyph(glyph)}<div><b>${word}</b><div class="t-mut">${esc(checkSummary(list))}</div></div></div>
    ${flows.map(w => {
      const mine = list.filter(c => (c.workflow || "Checks") === w);
      const failed = mine.find(c => c.rerun);
      return `<div class="pvbox"><div class="pvboxh"><b>${esc(w)}</b><span class="sp"></span>
        <span class="t-mut">${mine.filter(checkDone).length} of ${mine.length} done</span>${failed ? rerunButton(failed.run, null, busy) : ""}</div>
        ${checksList(mine.map(c => ({ ...c, workflow: "" })), `${key}:${w}`, busy)}</div>`;
    }).join("")}
  </div>`;
}

/* The prompt backlog for this session, read when the drawer opens. It owns a
   textarea being typed into, so only its own actions redraw it. */
let BACKLOG_SUBJECT = null;
let BACKLOG_DATA = null;
let BACKLOG_SENT_OPEN = false;
let BACKLOG_EDITING = null;
/* Whether Run was pressed once against a busy session. The second press sends
   anyway. */
let BACKLOG_ARMED = false;

/* Which backlog the view belongs to. A task card is keyed by its id, not its
   session name, so the queue survives the session being parked and reopened. */
function backlogSubject() {
  if (!PRVIEW) return null;
  const work = String(PRVIEW).startsWith("work:") ? String(PRVIEW).slice(5) : null;
  if (!work) return `pr-${PRVIEW}`;
  const card = ((STATE && STATE.todos) || []).find(t => t.session === work);
  return card ? `work-${card.id}` : null;
}

/* How many prompts a subject has queued, from the snapshot. Absent means none or
   unreadable, which only opening the drawer tells apart. */
function backlogCount(subject) {
  return (((STATE && STATE.backlog_counts) || {})[subject]) || 0;
}

function wireBacklog() {
  const toggle = el("pv-backlog-toggle");
  const pane = el("pv-backlog");
  if (!toggle || !pane) return;
  // Each build is a different subject, so nothing is carried across one.
  BACKLOG_SUBJECT = null;
  BACKLOG_DATA = null;
  BACKLOG_EDITING = null;
  BACKLOG_SENT_OPEN = false;
  BACKLOG_ARMED = false;
  pane.hidden = true;
  labelBacklogToggle();
  toggle.onclick = async () => {
    if (!pane.hidden) {
      pane.hidden = true;
      labelBacklogToggle();
      return;
    }
    pane.hidden = false;
    labelBacklogToggle();
    await openBacklog();
  };
}

/* Updated on every poll too, since other tabs and runs change the count. The agent view
   shows the backlog in its own Up next stack, so the toggle and drawer give way to it. */
function labelBacklogToggle() {
  const toggle = el("pv-backlog-toggle");
  const pane = el("pv-backlog");
  if (!toggle || !pane) return;
  const inAgent = upnextShown();
  toggle.classList.toggle("inagent", inAgent);
  if (inAgent) pane.hidden = true;
  const subject = backlogSubject();
  const queued = BACKLOG_DATA && BACKLOG_SUBJECT === subject
    ? BACKLOG_DATA.items.length
    : backlogCount(subject);
  // A read that failed left no backlog, so it is tried again on each poll.
  if (inAgent && (upnextData() ? queued !== backlogCount(subject) : !UPNEXT_LOADING)) upnextLoad();
  const count = queued ? ` (${queued})` : "";
  toggle.textContent = pane.hidden ? `Show backlog${count}` : `Hide backlog${count}`;
  toggle.title = "Prompts queued for this session, in the order they will be sent.";
}

/* Reads the backlog of `subject` into `BACKLOG_DATA`. Returns why it could not, or "". */
async function loadBacklog(subject) {
  BACKLOG_SUBJECT = subject;
  if (FIXTURE) { BACKLOG_DATA = makeBacklogFixture(); return ""; }
  try {
    const res = await fetch(`${API}backlog?subject=${encodeURIComponent(subject)}`);
    if (!res.ok) throw new Error(`the backlog could not be read (${res.status})`);
    const data = await res.json();
    // A view opened on another session meanwhile owns the backlog now.
    if (BACKLOG_SUBJECT === subject) BACKLOG_DATA = data;
    return "";
  } catch (err) {
    return String(err.message || err);
  }
}

async function openBacklog() {
  const subject = backlogSubject();
  const pane = el("pv-backlog");
  if (!pane) return;
  if (!subject) {
    // A task session with no card: say so rather than show an empty drawer.
    pane.innerHTML = `<div class="empty">This session has no saved card, so there is
      nowhere to keep a backlog for it.</div>`;
    return;
  }
  // A prompt in a drawn pane can still wait for its file, and taking its field out would drop it.
  const drawn = () => !!pane.querySelector("#bl-new");
  if (!drawn()) pane.innerHTML = `<div class="empty">Reading the backlog…</div>`;
  const why = await loadBacklog(subject);
  if (why) {
    if (drawn()) toast(why, null, true);
    else pane.innerHTML = `<div class="empty">${esc(why)}</div>`;
    return;
  }
  renderBacklog();
}

/* Sends one backlog action to `subject`. `quiet` leaves the toast to the caller. Returns whether it worked. */
async function backlogPost(payload, quiet, subject = BACKLOG_SUBJECT) {
  if (!subject) return false;
  try {
    const res = await fetch(`${API}backlog`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ subject, ...payload }),
    });
    const body = await res.json().catch(() => ({}));
    if (!res.ok || !body.ok) {
      toast(body.error || `that did not work (${res.status})`, null, true);
      return false;
    }
    // Redrawn from the store's answer, so the order on screen always matches disk.
    if (body.items && subject === BACKLOG_SUBJECT) {
      BACKLOG_DATA = { items: body.items, sent: body.sent || [], ran: body.ran || [], held: !!body.held, sends_at: body.sends_at || null };
    }
    upnextRefresh();
    // Add and move confirm themselves: the row appears or moves.
    if (!quiet && payload.action !== "add" && payload.action !== "move") {
      toast(body.message, null, false);
    }
    // A run moves the toggle's count and the card's chip, so refetch the state.
    ETAG = null;
    poll();
    return true;
  } catch {
    toast("the board did not answer", null, true);
    return false;
  }
}

function renderBacklog() {
  const pane = el("pv-backlog");
  if (!pane || pane.hidden || !BACKLOG_DATA) return;
  const items = BACKLOG_DATA.items || [];
  const sent = BACKLOG_DATA.sent || [];

  const rows = items.map((item, at) => {
    if (BACKLOG_EDITING === item.id) {
      return `<div class="blrow editing">
        <prompt-field class="bledit" data-bl-box="${esc(item.id)}" data-keep="${esc(item.id)}" placeholder="Edit the prompt">${esc(item.prompt)}</prompt-field>
        <span class="acts">
          <button class="rbtn tiny go" data-bl="save" data-id="${esc(item.id)}">Save</button>
          <button class="rbtn tiny" data-bl="canceledit" data-id="${esc(item.id)}">Cancel</button>
        </span></div>`;
    }
    return `<div class="blrow">
      <span class="blpos mono">${at + 1}</span>
      <span class="blwhat">${chipPaths(esc(item.prompt))}</span>
      <span class="acts">
        <button class="rbtn tiny" data-bl="up" data-id="${esc(item.id)}"
          title="Move it earlier"${at === 0 ? " disabled" : ""}>&uarr;</button>
        <button class="rbtn tiny" data-bl="down" data-id="${esc(item.id)}"
          title="Move it later"${at === items.length - 1 ? " disabled" : ""}>&darr;</button>
        <button class="rbtn tiny" data-bl="edit" data-id="${esc(item.id)}">Edit</button>
        <button class="rbtn tiny" data-bl="remove" data-id="${esc(item.id)}">Remove</button>
      </span></div>`;
  }).join("");

  const sentRows = sent.map(item => `<div class="blrow sent">
      <span class="blwhat">${chipPaths(esc(item.prompt))}</span>
      <span class="acts">
        <span class="age">${item.sent_at ? ageSpan(item.sent_at) : ""}</span>
        <button class="rbtn tiny" data-bl="restore" data-id="${esc(item.id)}"
          title="Put it back at the top of the queue">Put back</button>
      </span></div>`).join("");

  keepFields(pane, () => { pane.innerHTML = `
    <div class="blhead">
      <b>Backlog</b>
      <span class="sp"></span>
      ${items.length ? `<button class="rbtn tiny ${BACKLOG_ARMED ? "armed" : "go"}" data-bl="run"
        title="${BACKLOG_ARMED
          ? "Send it anyway, into a session that is busy"
          : "Send the first prompt to this session"}"
        >${BACKLOG_ARMED ? "Send anyway?" : "Run top prompt"}</button>` : ""}
    </div>
    ${rows || `<div class="empty">Nothing queued.
      <br>Write what this session should be asked next, and it waits here until you send it.</div>`}
    <div class="bladd">
      <prompt-field id="bl-new" data-keep="new:${esc(BACKLOG_SUBJECT)}" placeholder="What should this session do next?"></prompt-field>
      <button class="rbtn go" data-bl="add">Add</button>
    </div>
    ${sent.length ? `<button class="rbtn tiny blsent" data-bl="sent"
      >${BACKLOG_SENT_OPEN ? "Hide" : "Show"} sent (${sent.length})</button>` : ""}
    ${BACKLOG_SENT_OPEN ? sentRows : ""}`; });

  const box = el("bl-new"), edit = pane.querySelector("[data-bl-box]");
  if (edit) edit.holdOn(pane.querySelector("[data-bl=save]"));
  if (box) {
    box.holdOn(pane.querySelector("[data-bl=add]"));
    box.onkeydown = ev => {
      if (shortcutIs("queue", ev)) {
        ev.preventDefault();
        if (!box.held) backlogAdd();
      }
    };
  }
  labelBacklogToggle();
}

async function backlogAdd() {
  const box = el("bl-new");
  if (box && box.holdFor(document.querySelector("[data-bl=add]"), backlogAdd)) return;
  const taken = (box && box.value) || "", prompt = taken.trim();
  if (!prompt) { toast("write the prompt first", null, true); return; }
  if (!await backlogPost({ action: "add", prompt })) return;
  // What the reader typed while the board answered stays. A file still on its way shows only
  // as a space in the value.
  if (box.value === taken) box.value = "";
  renderBacklog();
}

/* Runs one of the drawer's buttons. A save returns whether the board stored it. */
async function backlogAction(what, id) {
  if (what === "sent") { BACKLOG_SENT_OPEN = !BACKLOG_SENT_OPEN; renderBacklog(); return; }
  if (what === "edit") {
    const open = document.querySelector("[data-bl-box]");
    // Opening another row removes this field, and a save that waits for its file with it.
    if (open && open.held) {
      const next = async () => { if (await backlogAction("save", open.dataset.blBox)) await backlogAction("edit", id); };
      open.release();
      if (!awaitsFiles(open, next)) await next();
      return;
    }
    BACKLOG_EDITING = id;
    renderBacklog();
    return;
  }
  if (what === "canceledit") { BACKLOG_EDITING = null; renderBacklog(); return; }
  if (what === "add") { await backlogAdd(); return; }
  if (what === "save") {
    const box = document.querySelector(`[data-bl-box="${CSS.escape(id)}"]`);
    if (box && box.holdFor(document.querySelector("[data-bl=save]"), () => backlogAction(what, id))) return false;
    const prompt = ((box && box.value) || "").trim();
    if (!prompt) { toast("write the prompt first", null, true); return false; }
    if (!await backlogPost({ action: "edit", id, prompt })) return false;
    if (BACKLOG_EDITING === id) BACKLOG_EDITING = null;
    renderBacklog();
    return true;
  }
  if (what === "up" || what === "down") {
    if (await backlogPost({ action: "move", id, delta: what === "up" ? -1 : 1 })) renderBacklog();
    return;
  }
  if (what === "remove") {
    const item = ((BACKLOG_DATA && BACKLOG_DATA.items) || []).find(i => i.id === id);
    const text = item ? labelPaths(item.prompt) : "";
    const what_ = item ? `\n\n“${text.slice(0, 160)}${text.length > 160 ? "…" : ""}”` : "";
    if (!await askConfirm(`Remove this queued prompt?${what_}`, { ok: "Remove", danger: true })) return;
    if (await backlogPost({ action: "remove", id })) renderBacklog();
    return;
  }
  if (what === "restore") {
    if (await backlogPost({ action: "restore", id })) renderBacklog();
    return;
  }
  if (what === "run") {
    // The first press always goes to the server, which reads the live screen. The
    // page's own idle guess lags by a minute.
    const force = BACKLOG_ARMED;
    BACKLOG_ARMED = false;
    if (!await backlogPost({ action: "run", force })) BACKLOG_ARMED = true;
    renderBacklog();
  }
}

// Whether the list of the conversations a fresh Converge replaced is open.
let PAST_OPEN = false;

/* The replaced conversations of the open pull request that can come back, the last one replaced
   first. Only kinds with a reopen action, so a configured button's are not among them. */
function pastSessions() {
  const flow = WFLOW[String(PRVIEW)] || {};
  const replacedAt = flow.superseded_at || {};
  const reopens = kind => REOPENABLE.some(r => r.kind === kind && r.action.startsWith("reopen-"));
  return Object.entries(flow.superseded || {})
    .filter(([kind]) => reopens(kind))
    .flatMap(([kind, ids]) => (ids || []).map(cid => ({ kind, cid, at: replacedAt[cid] })));
}

function renderPastSessions() {
  const pane = el("pv-past");
  if (!pane) return;
  const rows = pastSessions();
  pane.hidden = !PAST_OPEN || !rows.length;
  if (pane.hidden) return;
  pane.innerHTML = `<div class="blhead"><b>Earlier conversations</b></div>
    ${rows.map(r => `<div class="blrow">
      <span class="blpos mono">${esc(r.kind)}</span>
      <span class="blwhat mono" style="font-size:11px">${esc(r.cid)}${r.at
        ? ` <span style="color:var(--mut)">· replaced ${esc(fmtShort(now() - r.at))} ago</span>` : ""}</span>
      <span class="acts">
        <button class="rbtn tiny" data-past="${esc(r.kind)}" data-cid="${esc(r.cid)}"
          title="Reopen this conversation where it stopped">Bring back</button>
      </span></div>`).join("")}
    <div class="blwhy">Most recently replaced first. Bringing one back restarts this
      pull request's ${esc(rows[0].kind)} session on it, and the conversation there now
      moves into this list. A busy session asks first.</div>`;
}

/* Shows or hides that list, which opens over the session. */
function togglePastSessions() {
  PAST_OPEN = !PAST_OPEN;
  if (PAST_OPEN && PR_TAB !== "session") showPRTab("session");
  else renderPRView();
}

/* The title, which the header cuts short, so its hint holds all of it. */
function setPRTitle(text) {
  const n = el("pv-title");
  n.textContent = text;
  n.title = text;
}

/* The words after the title, which the header cuts short, so its hint holds all of them. */
function setPRState(text) {
  const n = el("pv-state");
  n.textContent = text;
  n.title = text;
}

// The switch between the session's two views, and the terminal's prompt backlog beside it.
const SESSION_SWITCH = `<button class="pvq" id="pv-backlog-toggle"></button>
  <span class="pvviews" role="group" aria-label="Session view"><span id="pv-current"></span><button id="pv-switch" data-pv-switch hidden></button></span>`;

/* Draws a task's session, the coordinator or the trunk-red lead. `item` is the task's card. */
function renderWorkView(work, item, coord, lead) {
  el("pv-num").textContent = "";
  el("pv-gh").hidden = true;
  if (PRVIEW_BUILT !== PRVIEW) {
    // Linked pull requests open their own tabs, leaving this conversation intact.
    PR_TAB = "session";
    el("pv-tabs").hidden = true;
    el("pv-tabs").innerHTML = "";
    issueWrite(el("pv-acts"), "");
    el("pv-extra").innerHTML = coord ? `
      <button class="rbtn" id="pv-coord-term"
        title="The coordinator's own session, where it works and where you can talk to it directly"></button>
      <button class="rbtn" id="pv-fresh">Fresh chat</button>`
      : lead ? "" : `${SESSION_SWITCH}
      <button class="rbtn" id="pv-park" data-todo="park" title="${PARK_TASK_HINT}">Park</button>`;
    // The coordinator opens on its briefing each time, whatever the view showed before.
    COORD_TERM = false;
    el("prviewbody").innerHTML = `
    <div class="rmain">
      <div class="pvdrawers"><div class="prdesc" id="pv-backlog" hidden></div></div>
      ${coord ? coordViewHTML() : `<div class="rlogwrap term">
        <div id="pv-term" class="pvterm"></div>
      </div>`}
    </div>`;
    PRVIEW_BUILT = PRVIEW;
    wireBacklog();
  }
  labelViewSwitch();
  if (coord) {
    // /resume is the terminal's own command, so the agent view never offers it.
    el("pv-fresh").title = AGENT_SESSIONS[work] ? "Start an empty conversation here."
      : "Start an empty conversation here. /resume in it brings back the last one.";
    issueWrite(el("pv-pill"), "");
    setPRTitle("Coordinator");
    const sup = (STATE && STATE.coordinator && STATE.coordinator.supervisor) || {};
    const alone = Object.values(sup.left_alone || {}).reduce((sum, n) => sum + n, 0);
    setPRState(`Steers ${sup.in_scope == null ? "your" : sup.in_scope} pull request${sup.in_scope === 1 ? "" : "s"} towards merge${alone ? `, ${alone} left alone` : ""}.`);
    el("pv-state").title = coordScopeLine(sup);
    renderCoordView();
    return;
  }
  if (lead) {
    issueWrite(el("pv-pill"), "");
    setPRTitle(`${trunkRedName()}-red lead`);
    setPRState(`The board's own session. It fixes every open claim on ${trunkRedName()} and merges its own fix.`);
    return;
  }
  const title = item ? cardName(item) : work, status = item ? workState(item) : { tone: "idle", word: "Checking…" };
  setPRTitle(title);
  setPRState("");
  issueWrite(el("pv-pill"), `<span class="pvwork s-${status.tone}"${status.why ? ` title="${esc(status.why)}"` : ""}><i></i>${status.word}</span>`);
  labelBacklogToggle();
  const park = el("pv-park");
  // The trunk-red lead's view has none, and stays open when the panel loses its data.
  if (!park) return;
  park.hidden = !item || !item.running || !!item.session_unknown;
  if (item) park.dataset.id = item.id;
}

function renderPRView() {
  if (el("prview").hidden || !PRVIEW) return;
  const work = String(PRVIEW).startsWith("work:") ? String(PRVIEW).slice(5) : null;
  const lead = work && work === (panel("trunk_red").data || {}).lead_session;
  const coord = !!work && work === sessionNames().coordinator;
  const item = work && !lead && !coord && STATE?.todos?.find(t => t.session === work);
  renderRelated(work, item);
  if (isAskSession(work)) return;
  if (work) { renderWorkView(work, item, coord, lead); return; }
  refreshPRDetail();
  const pr = viewPull(PRVIEW);
  const detail = viewDetail(PRVIEW);
  el("pv-num").textContent = `#${PRVIEW}`;
  // A pull request the board has not read links by the configured repo, and
  // a board with no repo draws no link.
  const repo = ((STATE && STATE.project) || {}).repo;
  const gh = pr ? safeHref(pr.url) : repo ? safeHref(`https://github.com/${repo}/pull/${PRVIEW}`) : "";
  el("pv-gh").hidden = !gh;
  el("pv-gh").href = gh || "#";
  const unread = pr ? "" : viewPending() ? "asking GitHub for this pull request" : "this pull request is not in the board's current read";

  // Built once per pull request, then only the text is updated. Rebuilding would
  // destroy the terminal mounted inside.
  if (PRVIEW_BUILT !== PRVIEW) {
    PR_TAB = "session";
    PR_COMMIT_COUNT = null;
    PAST_OPEN = false;
    el("pv-extra").innerHTML = "";
    const tabs = el("pv-tabs");
    tabs.hidden = false;
    tabs.innerHTML = PR_TABS.map(([id, label, icon]) =>
      `<button class="pvtab" role="tab" data-pv-tab="${id}" aria-selected="${id === PR_TAB}"><span id="pv-icon-${id}">${pvIcon(icon)}</span>${label}`
      + `<span class="pvcount" id="pv-count-${id}"></span></button>`).join("")
      + `<span class="pvtabstat"><span id="pv-diff"></span>
        <span class="pvsession" id="pv-tab-session">${SESSION_SWITCH}
        <span class="pvagent" id="pv-agent" hidden>Agent view
          <button class="pvq" data-pv-agent="claude">Claude</button>
          <button class="pvq" data-pv-agent="codex">Codex</button></span></span></span>`;
    tabs.querySelectorAll("[data-pv-tab]").forEach(b => { b.onclick = () => showPRTab(b.dataset.pvTab); });
    el("prviewbody").innerHTML = `
      <div class="rmain">
        <div class="pvdrawers" data-pv-pane="session">
          <div class="prdesc" id="pv-backlog" hidden></div>
          <div class="prdesc" id="pv-past" hidden></div>
        </div>
        <div class="rlogwrap term" data-pv-pane="session">
          <!-- What the running app says it is costing. Hidden until a run on this pull
               request reports any, so a pull request nobody has run carries no empty chart. -->
          <div id="pv-vitals" class="vitals" hidden></div>
          <div id="pv-term" class="pvterm"></div>
        </div>
        <div class="pvpane" id="pv-conv" data-pv-pane="conversation" hidden></div>
        <div class="pvpane pvcommitspane" id="pv-commits" data-pv-pane="commits" hidden></div>
        <div class="pvpane" id="pv-checks-list" data-pv-pane="checks" hidden></div>
        <div class="pvpane pvfilespane" id="pv-files" data-pv-pane="files" hidden></div>
      </div>`;
    PRVIEW_BUILT = PRVIEW;
    resetCommits();
    resetFilesUI(String(PRVIEW));
    // Wired here because this runs once per pull request.
    wireFilesPane(el("pv-files"));
    wireCommitsPane(el("pv-commits"));
    wireBacklog();
  }
  issueWrite(el("pv-pill"), pr ? refChip(pullState(pr)) : "");
  setPRTitle(pr ? pr.title : "");
  setPRState(detail?.error || unread);
  if (el("pv-diff")) el("pv-diff").innerHTML = pr && !finishedPull(pr) ? diffStat(pr) + diffBlocks(pr) : "";
  // Only the labels and stack, since a full redraw would take the caret out of a comment being typed.
  const drawnAt = el("pv-conv").dataset.pulls;
  if (drawnAt && drawnAt !== pullSideKey(pr)) drawPullSide(String(PRVIEW));
  renderPRChecks(pr?.check_list || []);
  renderPRTabs(pr);
  // Redrawn on every poll, since samples keep arriving while the view is open.
  labelBacklogToggle();
  renderPastSessions();
  renderVitals();
  refreshCommits(pr);
  refreshConversation(String(PRVIEW), pr);
  refreshPRFiles(pr);
  renderPRFiles();
  if (el("pv-agent")) el("pv-agent").hidden = !FIXTURE;
  labelViewSwitch();
  // Last, so a render that happens while an action is in flight disables the buttons it draws.
  drawViewButtons();
}

// One session action at a time per pull request: a second press mid-launch would
// replace the session and its conversation. Guarded here to cover every route.
const PR_ACTION_BUSY = new Set();
const prActionRunning = pr => [...PR_ACTION_BUSY].some(k => k.startsWith(`${pr}:`));

/* Actions a refusal offered to let through, keyed "<pr>:<action>". The next
   press carries `force`, anything else clears it. */
const PR_ACTION_ARMED = new Set();

/* The kind of session the PR view has attached, or "". Read off the terminal,
   so it cannot disagree with the screen. */
function openSessionKind(pr) {
  const prefix = sessionNames().pr_prefix;
  const name = shownSession();
  const m = prefix && name.startsWith(prefix) && /^(\d+)(?:-([a-z]+))?$/.exec(name.slice(prefix.length));
  if (!m || m[1] !== String(pr)) return "";
  return m[2] || "main";
}

/* Starts `action` on the open pull request, attaches its session and returns whether it started.
   `front` false leaves the reader on the tab they are on. `picks` carries what a start may
   choose: the first message as `text`, `model`, `mode`, and `new` for a new conversation. */
async function prAction(action, cid, front = true, picks = {}) {
  const pr = PRVIEW;
  const key = `${pr}:${action}`;
  // Keyed by pull request, not globally: two views are never open at once, but
  // an in-flight action must not block a different pull request's.
  if (prActionRunning(pr)) {
    toast("that pull request is already starting something — give it a moment", null, true);
    return false;
  }
  PR_ACTION_BUSY.add(key);
  drawViewButtons();
  toast(`${action} on #${pr}…`);
  try {
    const res = await fetch(`${API}session`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      // `in_kind` lets a merge go into the session on screen rather than a third
      // Claude. Only `merge` reads it, and the server checks it against what is live.
      body: JSON.stringify({
        pr, action, attach: false, in_kind: openSessionKind(pr), cid: cid || "",
        // True only on the press after a refusal that allows an override.
        force: PR_ACTION_ARMED.has(key),
        ...picks,
      }),
    });
    const body = await res.json().catch(() => ({}));
    const ok = res.ok && body.ok;
    // Cleared on every outcome, so an override is never reused.
    PR_ACTION_ARMED.delete(key);
    if (!ok && body.retry) {
      PR_ACTION_ARMED.add(key);
      renderPRView();
    }
    // Named with the pull request: the reader may be looking elsewhere by now.
    toast(ok ? body.message || `${action} on #${pr}` : body.error || `${action} failed`, null, !ok);
    if (ok) noteSessionView(body.session, body);
    // Launching takes seconds and the reader may have opened another pull request,
    // so never mount this session under it.
    if (PRVIEW !== pr) return !!ok;
    if (ok) PRVIEW_LIVE_AT = performance.now();
    // Converge can replace its session, so the terminal follows it to the new one.
    // The reader may have changed tabs while it launched, so bring the session's tab
    // forward or the new session would wait for input unseen.
    if (ok && body.session) {
      if (front) showPRTab("session");
      mountTerminal(body.session, true);
    }
    // Refresh the session chip at once after an action.
    if (ok) {
      fetch(`${API}sessions?pr=${encodeURIComponent(pr)}`)
        .then(r => r.json())
        .then(b => {
          if (PRVIEW !== pr) return;
          PRVIEW_LIVE = (b.sessions || []).map(x => x.kind);
          renderPRView();
        })
        .catch(() => {});
    }
    return !!ok;
  } catch (err) {
    toast(`the board could not reach the session: ${err}`, null, true);
    return false;
  } finally {
    // Released in `finally`, so a failed request re-enables the buttons.
    PR_ACTION_BUSY.delete(key);
    drawViewButtons();
  }
}
