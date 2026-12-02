"use strict";

/* --- one pull request ----------------------------------------------------
   Everything that acts on a PR, in the place the PR already is. The four
   session buttons all follow one rule: they reach the PR's own Claude session,
   which is the same session every time the PR is opened. Review is the
   exception that proves it — it *replaces* its session, because a second review
   has to judge the current diff and cannot do that from a conversation holding
   the last one's findings. Fix then lands in that same review session on
   purpose: `/fix` acts on what `/check` found earlier in the conversation. */
let PRVIEW = null;
// Which pull request the view's markup was built for, so a poll updates the
// words without rebuilding the element the terminal lives in.
let PRVIEW_BUILT = null;
// The pull request whose reclaimed review has already been revived on open, so
// the poll that re-runs `showNoSession` cannot launch a second revival on top of
// the first. Keyed by number rather than by a flag, so leaving a pull request
// and coming back to it revives again.
let PRVIEW_REVIVED = null;
// The kinds of session this pull request has live, so the view can say so.
let PRVIEW_LIVE = [];
/* Where each pull request stands on the way to a merge: reviews running,
   verdicts, gate runs. Refreshed on its own because a verdict can land while
   the rest of the board's state is unchanged and answering 304. */
let WFLOW = {};
/* Todo id -> when its session started waiting on a person. Keyed by the card,
   not by a pull request: a work session's card is its todo, and the pull request
   its run may have opened is a different card carrying its own marker. */
let WORK_ATTENTION = {};
/* Todo id -> the pull request its `/pr` run opened, where the server could say
   so positively. A card named here folds into that pull request's card instead
   of standing on its own — but only where the card it would fold into is really
   on screen, which is what FOLD_HOSTS answers. Everything else the server could
   not resolve is simply absent from here, and an absent id keeps its own card. */
let WORK_FOLDED = {};
/* The pull requests whose cards the queue drew into a column somebody can see,
   as strings, rebuilt on every queue render.

   Being on the board is not the same as being on screen, and folding on the
   first would lose a running session behind a control the reader forgot they
   pressed: the stale column is drawn and then hidden with CSS, the stacked
   column and a typed search take cards out altogether. So the fold is spent
   against what was actually drawn, and the work card comes straight back the
   moment its host stops being visible. */
let FOLD_HOSTS = new Set();
/* Everything the last workflow answer carried, as one string. The comparison
   that decides whether to re-render reads this rather than the workflow alone,
   so a change in any other half of the answer is not silently discarded. */
let WFLOW_SIG = "";
/* Pull requests with a session still printing. A merged card's exit kills its
   sessions, so it is withheld while one is working. */
let WF_BUSY = new Set();
// Pull request numbers held at the top of their column, as strings.
let PINS = new Set();
/* Pins this page has just set, held until the board's own answer agrees. A
   workflow refresh already in flight when the pin was pressed carries the old
   set, and applying it as it stands flipped the card straight back. Each entry
   lapses after a while, so a pin the board never took cannot be held forever. */
const PIN_PENDING = new Map();
const PIN_PENDING_MS = 15000;
function withPendingPins(fromBoard) {
  const pins = new Set(fromBoard);
  const now = Date.now();
  for (const [pr, { want, at }] of PIN_PENDING) {
    if (pins.has(pr) === want || now - at > PIN_PENDING_MS) { PIN_PENDING.delete(pr); continue; }
    if (want) pins.add(pr);
    else pins.delete(pr);
  }
  return pins;
}
/* A merge arms on the first click and fires on the second, because it is the
   one click on this board that cannot be taken back. Held as state rather than
   on the button, so the poll re-rendering the card cannot swallow the arming
   between the two clicks. */
let MERGE_ARMED = null;
/* What a run can target, per lane, and which target each lane last used. A
   lane whose devices are read live only ever offers what is actually there.
   `DEVICE_ERRORS` says why a lane's list could not be read. */
let DEVICES = {};
let DEVICE_ERRORS = {};
let RUN_DEVICE = {};

/* The board's configured app-run lanes, in order, as the snapshot sends them. */
function appRunLanes() {
  return (STATE && STATE.appRunLanes) || [];
}
function appRunLane(id) {
  return appRunLanes().find(l => l.id === id) || {};
}

/* The lanes the board is running, in the order the server listed them.
   Read from its answer rather than named here: the last hardcoded pair emptied
   every picker the moment the iOS lane became two, because a lookup by a key
   that no longer existed returns nothing and nothing is not an error. */
function deviceLanes() {
  return Object.keys(DEVICES);
}

async function fetchDevices(quiet) {
  try {
    const res = await fetch("/api/devices");
    if (!res.ok) return;
    const body = await res.json();
    DEVICES = body.devices || {};
    DEVICE_ERRORS = body.errors || {};
    // Each lane lands on its own target until something is picked, so a lane
    // whose devices are read live is never left pointing at nothing.
    // A pick whose device has since gone is replaced too, or a run would be
    // sent to a phone that is no longer there.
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

/* The device each lane last ran on, kept in this browser. A convenience only:
   storage that cannot be read is simply no memory, and the lane falls back to
   its preferred device. */
const LAST_DEVICE_KEY = "board.lastdevice";
function lastDevices() {
  let held = {};
  try { held = JSON.parse(localStorage.getItem(LAST_DEVICE_KEY) || "{}") || {}; } catch (e) { return {}; }
  // Each entry carries its name as well as its id, so a phone that has dropped
  // off the list can still be named. An entry from before that is its id alone.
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

/* What the runner should say about the device a lane would run on, as markup,
   or "" when there is nothing to say. A lane that pairs phones can be fixed
   from here by pairing again; any other lane's device is only reported. */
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

/* The device a lane offers first: the one it last ran on when that is still
   attached, otherwise its preferred one, otherwise its first that is not an
   emulator or simulator, otherwise its first. */
function laneTarget(lane) {
  const devices = DEVICES[lane] || [];
  const last = lastDevices()[lane];
  const want = appRunLane(lane).preferred;
  return (last && findDevice(devices, last.id))
    || (want && devices.find(d => d.id.includes(want)))
    || devices.find(d => !d.virtual) || devices[0] || null;
}

/* Where a pull request most likely wants to run, from its labels. A lane whose
   `pr_labels` alone match takes it. Otherwise, with several lanes matching or
   none, it goes to the default lane, or the first one configured. */
function defaultRunTarget(labels) {
  const lanes = appRunLanes();
  if (!lanes.length) return "";
  const hits = lanes.filter(l => (l.pr_labels || []).some(x => (labels || []).includes(x)));
  const fallback = lanes.find(l => l.default) || lanes[0];
  const lane = hits.length === 1 ? hits[0] : fallback;
  const target = laneTarget(lane.id) || laneTarget(fallback.id);
  return target ? target.id : "";
}

function deviceOptions(lane, markSelected = true) {
  // `selected` may only appear once in a select. The grouped picker joins every
  // lane's options, so it must set its value itself rather than let two
  // options both claim to be the chosen one.
  return (DEVICES[lane] || []).map(d =>
    `<option value="${esc(d.id)}"${markSelected && RUN_DEVICE[lane] === d.id ? " selected" : ""}>${esc(d.name)}</option>`
  ).join("");
}

/* Which lane a target belongs to, asked of the lists themselves.
   A run started from the pull request view picks a device and needs the lane
   that owns it, and getting that wrong sends the run to the other lane's
   worktree and status — which is the collision the lanes exist to prevent. */
function deviceLane(id) {
  return deviceLanes().find(lane => (DEVICES[lane] || []).some(d => d.id === id))
    || deviceLanes()[0] || "";
}

/* The confirmed click hands the pull request to the /merge skill in its own
   session — merge, worktree teardown, branch deletion — and opens the PR view
   on that session, because /merge narrates and can ask questions, and both
   deserve to be watched rather than fired blind.

   A double click reaches here twice, from its second click and from the
   `dblclick` that follows it, and in the app's web view either one can be the
   one that is lost while the first click re-renders the button. So both call
   this, and the later of the two within a few seconds is dropped. */
let MERGE_FIRED = null;

function confirmMerge(pr) {
  pr = String(pr);
  MERGE_ARMED = null;
  if (MERGE_FIRED && MERGE_FIRED.pr === pr && Date.now() - MERGE_FIRED.at < 3000) return;
  MERGE_FIRED = { pr, at: Date.now() };
  if (el("prview").hidden || PRVIEW !== pr) openPRView(pr);
  prAction("merge");
}

document.addEventListener("dblclick", ev => {
  const mergeB = ev.target instanceof Element ? ev.target.closest("[data-merge]") : null;
  if (mergeB) confirmMerge(mergeB.dataset.merge);
});

function mergeArmed(pr) {
  return MERGE_ARMED && MERGE_ARMED.pr === String(pr) && Date.now() < MERGE_ARMED.until;
}

/* A request to the board that is given up on after `ms`, rejecting like a
   network failure. Nothing else bounds one: a fetch the web view never settles,
   as WebKit can leave one pending across a window it suspended in the
   background, never resolves and never throws, so whatever waits on it waits
   for the life of the page. The workflow poll waits on exactly that, behind a
   guard that refuses to start another while one is out, and the deck froze
   until a reload: cards stayed in the column they were in while their converge
   moved on. */
const POLL_TIMEOUT_MS = 20000;
async function fetchWithin(url, init, ms) {
  const ctl = new AbortController();
  const timer = setTimeout(() => ctl.abort(), ms);
  try {
    return await fetch(url, Object.assign({}, init, { signal: ctl.signal }));
  } finally {
    clearTimeout(timer);
  }
}

// The workflow poll is fired from `poll` without being waited for, so a slow
// answer would otherwise have the next one launched on top of it. Each costs
// the server a walk of every session it holds, so overlapping them is how a
// board that is merely behind becomes a board that never catches up.
let WFLOW_INFLIGHT = false;
// The earliest the next unasked-for refresh may go out, set from how long the
// last one took. On a quiet machine the answer is quick and this never delays
// anything past the ordinary poll; on a loaded one, where the same answer costs
// a walk of sixty sessions, the board stops asking for it faster than it can be
// produced. Without that the polls simply stack up and the board spends the
// machine it is trying to report on. A press of a button ignores it: somebody
// asked, and they are owed the result rather than the backoff.
let WFLOW_NEXT_AT = 0;
const WFLOW_MAX_GAP_MS = 30000;

async function refreshWorkflow(force) {
  if (WFLOW_INFLIGHT) return;
  if (!force && performance.now() < WFLOW_NEXT_AT) return;
  WFLOW_INFLIGHT = true;
  const startedAt = performance.now();
  let body = null;
  // Only the request is guarded. Drawing used to sit in here too, and this
  // `catch` exists for a request that failed — so a fault in a *render* was
  // swallowed by it, silently, and took every later line of the block with it:
  // the queue and the pull-request view stopped being drawn at all while the
  // board went on polling and looked healthy. Renders now run below, where an
  // error escapes to the page's own reporter and says so.
  try {
    const res = await fetchWithin("/api/workflow",
      { cache: "no-store" }, POLL_TIMEOUT_MS);
    if (res.ok) body = await res.json();
  } catch (err) { /* the queue keeps its last colouring */ }
  // Always, including a request that threw: a flag left set would stop the
  // workflow refreshing for the life of the page.
  finally {
    WFLOW_INFLIGHT = false;
    const took = performance.now() - startedAt;
    WFLOW_NEXT_AT = performance.now() + Math.min(WFLOW_MAX_GAP_MS, took);
  }
  if (!body) return;
  // Everything the answer carries, not just the workflow half: which pull
  // requests are busy changes on its own, and comparing the workflow alone
  // meant a card kept offering its exit for as long as nothing else moved.
  const fresh = JSON.stringify([body.workflow || {}, body.busy || [],
                                body.pins || [], body.work_attention || {},
                                body.work_folded || {}, body.account_move || null]);
  if (fresh === WFLOW_SIG) return;
  WFLOW_SIG = fresh;
  WFLOW = body.workflow || {};
  WORK_ATTENTION = body.work_attention || {};
  WORK_FOLDED = body.work_folded || {};
  WF_BUSY = new Set((body.busy || []).map(String));
  PINS = withPendingPins((body.pins || []).map(String));
  ACCOUNT_MOVE = body.account_move || null;
  // The deck first, and the header chip after it. Where a card sits and which
  // work card folds into it are what the reader is waiting on; the account chip
  // is decoration beside that, and must never be in front of it.
  renderMergeQueue();
  renderPRView();
  if (STATE) renderAccounts();
}

/* One place turns a workflow entry into what the queue shows for it. */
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

/* How long ago the run last said anything, as a suffix, or "" while that is not
   worth saying.

   `converge-stamp.sh` writes at phase boundaries and nowhere in between, so a
   phase is a claim about the moment it was recorded rather than about now — and
   the boundaries are far apart: implementation is one stamp covering the whole
   of it. Rendered without this, a phase stamped an hour ago reads exactly like
   one stamped five seconds ago, which is the card asserting a currency it does
   not have.

   Under the floor nothing is added. A fresh stamp saying "0s ago" is noise, and
   the number would tick on every poll for no reason. */
const WF_STAMP_FLOOR_SECONDS = 90;
function wfStampAge(run) {
  const at = run && run.at;
  if (!at) return "";
  const age = now() - at;
  return age < WF_STAMP_FLOOR_SECONDS ? "" : ` · ${fmtShort(age)} ago`;
}

/* The claims a `base-broken` stop still waits on, read as the trunk-red
   supervisor's `held_by` reads them. A claim fixed since the stop is dropped.
   A stop that named none waits on every open claim. Null while the trunk-red
   record is unreadable, since the page cannot tell open from fixed then. */
function heldTrunkRedClaims(named) {
  const p = panel("trunk_red");
  if (!p.present || !p.ok) return null;
  const open = ((p.data || {}).claims || []).map(c => String(c.id));
  return named.length ? named.filter(id => open.includes(id)) : open;
}

function wfDisplay(number) {
  const wf = WFLOW[String(number)];
  if (!wf) return null;
  const ticks = [];
  // A converge review covers only the areas its classifier found subject
  // matter for, so its tick is never bare: "review ✓ (3 of 6)" is the whole
  // point — READY across two areas and READY across six are different claims,
  // and hiding the difference is the same failure as a skipped gate reporting
  // green. A run with no classification recorded says so instead of implying
  // a deliberate full pass.
  if (wf.review === "ready" && !wf.review_stale) ticks.push(`review ✓${reviewScopeSuffix(wf)}`);
  if (wf.gate === "passed" && !wf.gate_stale) ticks.push("gate ✓");
  // Converge state, in the order that answers "what is happening to this
  // branch". Two independent sources: the session (read from zmx on every
  // poll, so never stale, but only says running/ended) and the artifact (the
  // detail, and the only thing that can say *why* a run stopped). A settled
  // READY/ADDRESS_FIRST verdict needs no case here — the server already folds
  // it into wf.review.
  const cv = wf.converge || null;
  const cs = wf.converge_session || null;
  // The `/pr` run's own session, resolved server-side from the number it
  // labelled itself with. A run keyed by a todo id could never reach a card
  // before this, so the pull request it had just opened showed no session at
  // all while the run was sitting right there working on it.
  const ws = wf.work_session || null;
  // Whether that session is still there in any form. `ended` is its Claude
  // having exited; anything else is a process alive, and a process alive is
  // the one thing that can contradict an artifact claiming the run died.
  const workAlive = ws === "running" || ws === "idle";
  const parked = cv && !cv.stale ? cv.stop : null;
  // Not the branch's to fix and nothing to answer: the board's trunk-red lead
  // fixes the trunk, and the board restarts this converge once its claims are
  // fixed. So it is never drawn as waiting on the reader, stale tree or not.
  if (cv && cv.stop === "base-broken" && !cv.running) {
    const named = cv.trunk_red_claims || [];
    const held = heldTrunkRedClaims(named);
    const trunk = trunkRedName();
    if (held && !held.length)
      return { tone: "idle", label: `${trunk} is fixed, converge restarts shortly`, ticks, rank: 3 };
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
  // A settled artifact outranks a live session. The session outliving its run
  // is ordinary — converge leaves it open so its findings can be read and
  // answered — and it goes on printing long after the verdict is in: measured
  // on #4422, the run finished READY and its session was still printing 105
  // minutes later, while the card said "converge running…" the whole time and
  // the pull request sat in review instead of Ready. Liveness may contradict an
  // artifact that claims a run *died*, which is what `workAlive` is for below;
  // it may not contradict one that says the run *finished*.
  if (cs && cv && !cv.stale && cv.stop && !cv.running && cv.verdict) {
    // READY is the whole point of the column: work done, next action a merge.
    // Any other settled verdict stays in the workflow, because findings nobody
    // has addressed are not a branch that is ready.
    const done = String(cv.verdict).toUpperCase() === "READY";
    return done
      ? { tone: "ok", label: "converge ✓ ready · session open", ticks, rank: 1 }
      : { tone: "warn", label: "converge: address the findings · session open",
          ticks, rank: 2 };
  }
  // A converge with no session of its own is one hosted in the pull request's
  // main session, which is where board-converge.sh sends the reader when that
  // session already holds the worktree. `cv.running` needs a live owner pid
  // and no stop, so it is liveness enough without a zmx session to confirm it.
  const hostedConverge = !cs && cv && cv.running && cv.stage === "converge";
  if (cs === "running" || hostedConverge) {
    // Detail from the artifact only while the artifact agrees the run is live;
    // a finished artifact beside a live session describes the previous run.
    const where = cv && cv.running && cv.cycle
      ? `cycle ${cv.cycle}/${cv.budget || "?"} · ${cv.phase || "running"}`
      : cv && cv.running ? (cv.phase || cv.stage || "running") : null;
    const age = cv && cv.running ? wfStampAge(cv) : "";
    return { tone: "warn", label: where ? `converge — ${where}…${age}` : "converge running…", ticks, rank: 3 };
  }
  // The `/pr` run itself, below converge because converge is the more specific
  // claim when both are live, and above everything settled because a session
  // printing right now outranks any artifact describing what it used to be
  // doing. The stage comes from the artifact and the liveness from the session,
  // which is the same split the converge line above makes and for the same
  // reason: only one of the two can be stale.
  if (ws === "running") {
    const stage = cv && cv.running ? (cv.phase || cv.stage) : null;
    const age = cv && cv.running ? wfStampAge(cv) : "";
    return { tone: "warn", label: stage ? `/pr run — ${esc(stage)}…${age}` : "a /pr run is working on this…", ticks, rank: 3 };
  }
  // Its session is open but nothing is printing: converge was stopped, or it
  // finished without writing an artifact. Either way it is not running, and
  // saying so is the whole point — claiming otherwise is what made the board
  // untrustworthy.
  // A live run none of whose transcripts has been written for an hour. Its
  // session sitting silent says nothing, since it waits at its prompt while the
  // workflow works; the server judges this from the agents' own writes. A
  // workflow agent whose reply stalled mid-stream leaves the session waiting
  // for ever with the artifact still naming its phase, and "not running" alone
  // read as a run that had ended cleanly.
  if (cs === "stalled") {
    const where = cv && (cv.phase || cv.stage) || "its run";
    return { tone: "warn", label: `converge at ${esc(where)} has stopped moving${wfStampAge(cv)}`, ticks, rank: 2 };
  }
  if (cs === "idle")
    return { tone: "idle", label: "converge session open, not running", ticks, rank: 4 };
  // Named from the artifact, never assumed to be converge: `.pr-runs` covers a
  // whole `/pr` run, and most of them are not converge at all. Blaming converge
  // for a run that died sends the reader looking through a session that was
  // never started.
  // Only while it is about the tree in front of you. "Worktree state unknown"
  // is a real warning about a real worktree, and once the tree has moved on it
  // is a warning about a tree that no longer exists — one that outranked, and
  // so hid, the review and gate state that had happened since.
  //
  // And only while nothing is alive to contradict it. "Died" is inferred from
  // an absent `stop` beside an `owner_pid` that no longer answers, which the
  // artifact cannot distinguish from a run whose pid it recorded before the
  // session it is really in — so a live `/pr` session beside a dead artifact
  // means the inference is simply wrong. That combination was observed on a run
  // whose work had in fact completed and pushed, reported to the reader as work
  // lost in an unknown worktree.
  if (cv && cv.dead && !cv.stale && !workAlive)
    return { tone: "bad", label: `${esc(cv.stage || "a run")} died mid-run — worktree state unknown`, ticks, rank: 2 };
  // A `/pr` session that is there but not printing. Below every settled verdict
  // and above nothing: it says a run is parked on this pull request, which is
  // the thing the card could not say at all before, but a parked run is not
  // news beside a review that has already reached a verdict.
  if (ws === "idle" && !ticks.length && !wf.review && !wf.gate)
    return { tone: "idle", label: "/pr session open, not running", ticks, rank: 4 };
  // Same rule as the line above, for the same reason, and it was missed here:
  // the artifact covers a whole `/pr` run and most of them never converge. A
  // finished `/pr` that only planned and published leaves `stage: "publish"`
  // and no verdict at all, so calling it a stale *converge result* named a run
  // that was never started and told the reader to re-run something that had
  // already done its job.
  //
  // A verdict is what staleness is about. Without one there is nothing to
  // distrust, so this falls through to the review and gate state below rather
  // than masking them — which is what made a PR reviewed with the Review button
  // report on a converge it never had.
  if (cv && cv.stale && cv.stop && cv.verdict)
    return { tone: "warn", label: `${esc(cv.stage || "a run")} judged an older tree — ${esc(cv.stale_reason || "re-run it")}`, ticks, rank: 4 };
  if (cs === "ended" && !cv)
    return { tone: "idle", label: "converge session ended — nothing recorded", ticks, rank: 4 };
  if (wf.review === "running") return { tone: "warn", label: "review running…", ticks, rank: 3 };
  if (wf.review === "idle")
    return { tone: "idle", label: "review session open, not running", ticks, rank: 4 };
  if (wf.gate === "running")
    return { tone: "warn", label: [...ticks, "gate running…"].join(" · "), ticks, rank: 3 };
  if (wf.review === "address" && !wf.review_stale)
    return { tone: "bad", label: "review: address findings first", ticks, rank: 2 };
  if (wf.gate === "failed" && !wf.gate_stale)
    return { tone: "bad", label: [...ticks, "gate failed — see its log"].join(" · "), ticks, rank: 2 };
  // Exit 70: the machine never freed a device, so nothing was compiled or
  // tested. Neither a tick nor a red — the branch was never judged, and the
  // move is to re-run the gate once the machine is free.
  if (wf.gate === "blocked" && !wf.gate_stale)
    return { tone: "warn", label: [...ticks, "gate never ran — machine busy, re-run it"].join(" · "), ticks, rank: 4 };
  // Exit 71: a newer revision arrived for the same work, so this one stood down
  // without compiling anything. Same shape as blocked, except the gate is owed
  // on the revision that overtook it rather than on this one.
  if (wf.gate === "superseded" && !wf.gate_stale)
    return { tone: "warn", label: [...ticks, "gate stood down — a newer revision overtook it"].join(" · "), ticks, rank: 4 };
  if (wf.review_stale)
    return { tone: "warn", label: "review is from an older commit — re-review?", ticks, rank: 4 };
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

/* How a folded work card says what its session is doing.

   Its own row rather than a word in the workflow strip, because the strip
   reports one ranked line and drops what it outranks: a `/pr` session that has
   ended, or one sitting beside a review verdict, has no line there at all. That
   is fine while the work card is standing next to it and fatal once the card
   has folded in, so the row carries the state itself. */
function foldedState(t) {
  return t.running
    ? { tone: "ok", word: "/pr running" }
    : { tone: "idle", word: "session ended — Open resumes it" };
}

/* The work cards this pull request's card is carrying, as compact rows.

   Drawn from the attribution alone. Whether the card is somewhere a reader can
   see it is the *work panel's* question, not this one: a card that is not on
   screen carries a row nobody reads, while the panel keeps the real one. */
function foldedRows(number) {
  const todos = ((STATE && STATE.todos) || []).filter(t => String(WORK_FOLDED[t.id] || "") === String(number));
  if (!todos.length) return "";
  // Only where the card's own foot is not already reporting the same wait. That
  // chip fires when every one of the pull request's sessions is waiting, which
  // for a pull request whose only session is this one is the identical number
  // twice on one card.
  const cardWaits = !!((WFLOW[String(number)] || {}).attention);
  return todos.map(t => {
    const stalled = cardWaits ? null : (WORK_ATTENTION[t.id] || null);
    const st = foldedState(t);
    // Two lines, because one cannot hold them at the width a column really
    // is: flexed onto a single row the name is what gives way, and a row
    // reading "session ended · 3h · Open" over a card carrying two runs names
    // neither of them.
    return `<div class="foldwork${stalled ? " waiting" : ""}">
      <div class="fwtop"><b>${esc(cardName(t))}</b>
        <button class="rbtn tiny" data-todo="opensession" data-id="${esc(t.id)}"
          title="Open the /pr run that opened this pull request">Open</button></div>
      <div class="fwmeta"><span class="t-${st.tone}">${esc(st.word)}</span>
        <span class="age">${t.started_at ? ageSpan(t.started_at) : ageSpan(t.created_at)}</span>
        ${stalled ? `<span class="chip accent" title="This run's session has been sitting at its prompt this long.">waiting ${ageSpan(stalled, "waitchip", true)}</span>` : ""}</div></div>`;
  }).join("");
}
// Which PR view the runner was opened from, so closing the runner returns
// there rather than dumping the reader on the main board.
let RUNNER_FROM_PR = null;
// The view-hash the runner was opened over, so Close lands back on it.
let RUNNER_RETURN = null;

// Every button but Claude types the command `[actions]` gives it, and is not
// drawn on a board whose config gives it none.
const PR_ACTIONS = [
  { id: "open", label: "Claude", hint: "Open this PR's session" },
  { id: "review", label: "Review", hint: "Fresh review session" },
  { id: "fix", label: "Fix", hint: "Fix the review's findings, in the review session" },
  { id: "converge", label: "Converge", hint: "Review-and-fix loop until the verdict is ready, in the branch's worktree" },
  { id: "rebase", label: "Rebase", hint: "Rebase onto the base branch" },
];

// What a PR button's tooltip says, naming the command it types.
function prActionHint(spec, pr) {
  const typed = spec.id === "open" ? "" : actionCommand(spec.id, pr);
  return typed ? `${spec.hint}. Types ${typed}` : spec.hint;
}

function prByNumber(number) {
  return ((STATE && STATE.pulls) || []).find(p => String(p.number) === String(number)) || null;
}

/* The open view rides in the URL hash, so a browser refresh lands back on the
   same screen instead of dumping the reader on the main board. `replaceState`
   rather than assigning `location.hash`, which would grow history and turn the
   back button into a tour of every card ever opened. */
function setViewHash(hash) {
  const url = new URL(location.href);
  url.hash = hash || "";
  history.replaceState(null, "", url);
}

/* Open whichever view a view-hash names. Split out of `restoreView` so the same
   mapping serves a reload and a return: closing the runner has to land back on
   the screen it was opened over, and that screen is already described exactly by
   the hash it set. Doing it by remembering an id instead needs a second variable
   per kind of view, and the one that existed got the kinds wrong — a work
   session's id is twelve hex characters, so returning to it through `pr=` names
   a pull request that does not exist. */
// The runner carries the tab it shows, so a reload lands on that device rather
// than on whichever lane happens to be first. A bare `runner` is still read, for
// a page that set it before the tab was recorded.
const RUNNER_HASH = /^runner(?:=([A-Za-z0-9_.-]+))?$/;

function openViewForHash(h) {
  const pr = h.match(/^pr=(\d+)$/);
  const work = h.match(/^work=([A-Za-z0-9_.-]+)$/);
  const runner = h.match(RUNNER_HASH);
  if (pr) openPRView(pr[1]);
  else if (work && work[1] === sessionNames().ask) openAsk(false);
  else if (work && work[1] === sessionNames().coordinator) openCoordinator(false);
  else if (work) openWorkSession(work[1]);
  else if (runner) { if (runner[1]) RUNNER_DEV = runner[1]; openRunner(); }
  else if (h === "todo") { composeReset(); el("compose").hidden = false; el("todo-prompt").focus(); }
  else setViewHash("");
}

function restoreView() {
  openViewForHash(location.hash.replace(/^#/, ""));
}

async function openPRView(number) {
  PRVIEW = String(number);
  setViewHash(`pr=${PRVIEW}`);
  el("prview").hidden = false;
  renderPRView();
  // Attach whatever this pull request already has, and start nothing. Opening a
  // view used to create a session, which meant browsing five pull requests left
  // five Claude processes running and no way to see that it had happened.
  //
  // Newest first, so coming back to a pull request lands on the review that was
  // just started rather than on the session that happens to be called "main".
  // A converge that is running comes before all of them: it is the thing in
  // flight, and a main session opened after it to watch it otherwise hid it.
  try {
    const res = await fetch(`/api/sessions?pr=${encodeURIComponent(number)}`);
    const body = await res.json();
    const running = !!(((prByNumber(number) || {}).pr_run || {}).running);
    const rank = s => (running && s.kind === "converge" ? 1 : 0);
    const live = (body.sessions || []).slice()
      .sort((a, b) => rank(b) - rank(a) || b.touched - a.touched);
    PRVIEW_LIVE = live.map(s => s.kind);
    renderPRView();
    if (live.length && PRVIEW === String(number)) mountTerminal(live[0].name, true);
    else if (!live.length) showNoSession();
  } catch (err) { /* the buttons still work */ }
}

/* What the app reported it was costing, drawn under the controls that ran it.

   The app logs one `vitals cpu=… mem=…` line every couple of seconds in a Debug
   build and the runner already relays its output, so this is a chart of
   something the board was being handed all along. Xcode's own gauges answer the
   same question and only while Xcode is attached; the point of reading it from
   the log is that it is still there afterwards.

   Drawn as an inline SVG polyline rather than through a charting library: two
   series of a few hundred points is thirty lines of path building, and a
   dependency here would be a vendored file to keep current for the sake of a
   sparkline. */
function sparkline(values, klass) {
  const points = values.filter(v => typeof v === "number" && isFinite(v));
  if (points.length < 2) return "";
  const hi = Math.max.apply(null, points);
  const lo = Math.min.apply(null, points);
  // A flat series would divide by zero and, worse, draw a line at the top of
  // the box as though it were a peak. Given a floor it sits along the bottom,
  // which is what "nothing is happening" should look like.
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
  // One decimal at every magnitude, which is what the app measured. Rounding
  // megabytes to whole numbers above 100 was the first version and it hides the
  // reading this exists for: a leak that adds a few hundred kilobytes a minute
  // shows as a flat number for ten minutes and then a step.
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
  // The run for this pull request, whichever lane it was started on. A run for
  // a different pull request says nothing about this one and is not drawn as
  // though it did.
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

/* The conversations that can be brought back, and the action that does it.

   `main` is the odd one out: its own button already resumes rather than
   replacing, so it needs no reopen action and routes to that instead of a
   second one doing the same thing. `review` and `converge` are the two whose
   buttons deliberately mint a fresh conversation, which is exactly why they
   need a way back — pressing Converge on a pull request whose session had been
   reclaimed left the old conversation on disk with nothing pointing at it. */
const REOPENABLE = [
  { kind: "main", label: "Bring back Claude", action: "open" },
  { kind: "review", label: "Bring back Review", action: "reopen-review" },
  { kind: "converge", label: "Bring back Converge", action: "reopen-converge" },
];

/* How recently a conversation must have been written for opening the pull
   request to bring it back on its own.

   Two failures either side of it. Reviving nothing is what left a reader
   looking at a pull request they were working on ten minutes ago being told no
   session is running, with the conversation sitting on disk. Reviving
   everything is what `openPRView` already refuses for *new* sessions — browsing
   five pull requests would leave a Claude running behind each of them — and an
   old conversation revived on sight is that same cost for work nobody is
   carrying on with today.

   Half a day, so yesterday evening's work is still yours when you sit down, and
   a pull request you last touched last month is not. */
const REVIVE_WITHIN_SECONDS = 12 * 60 * 60;

/* The one to bring back on sight: the most recently written conversation, if it
   is recent enough to count as work in progress. Most recent rather than a
   preferred kind, because what the reader was last doing is the thing they mean
   to carry on with, and the board cannot know better than the clock. */
function reviveOnOpen(ages) {
  return REOPENABLE
    .filter(r => ages[r.kind] != null && ages[r.kind] <= REVIVE_WITHIN_SECONDS)
    .sort((a, b) => ages[a.kind] - ages[b.kind])[0] || null;
}

// How long ago the freshest of them was written, which is the one the copy
// speaks about: it is the closest thing to "when you last worked on this".
function newestAge(ages) {
  const all = Object.keys(ages).map(k => ages[k]).filter(v => v != null);
  return all.length ? Math.min.apply(null, all) : null;
}

function reopenButtons(ages) {
  return REOPENABLE.filter(r => ages[r.kind] != null)
    .map(r => `<button class="rbtn tiny" data-reopen="${r.action}"
      title="Last written ${esc(fmtShort(ages[r.kind]))} ago">${esc(r.label)}</button>`)
    .join(" ");
}

/* Said in the terminal's own box, because that is where the reader is looking
   for the session. A pull request whose review finished and had its session
   reclaimed shows that review's saved output here — a verdict whose findings
   cannot be read any more is half an answer. */
async function showNoSession() {
  const pr = PRVIEW;
  closeTerminal();
  const host = el("pv-term");
  if (!host) return;
  let saved = null;
  try {
    const res = await fetch(`/api/review?pr=${encodeURIComponent(pr)}`);
    if (res.ok) saved = await res.json();
  } catch (err) { /* the plain message below still stands */ }
  // The reader may have moved on, or a button may have mounted a terminal
  // while this fetch was in flight — that content wins.
  if (PRVIEW !== pr || TERM_SESSION || !host.isConnected) return;
  const ages = saved && saved.resumable && typeof saved.resumable === "object" ? saved.resumable : {};
  const buttons = reopenButtons(ages);
  const savedOutput = saved && saved.text && (saved.review || {}).verdict
    ? `<pre class="savedreview">${esc(saved.text)}</pre>` : "";

  // Work in progress comes back on sight rather than behind a button: opening
  // the view is the intent to carry on with it, so a second thing to notice is
  // one too many. Every reopen action resumes and never restarts, and mounts
  // the terminal itself once the session is up.
  //
  // Once per landing, guarded on the pull request rather than on a flag, so
  // moving to another one and back revives again while the poll that re-runs
  // this does not stack a second launch on the first.
  const revive = reviveOnOpen(ages);
  if (revive && PRVIEW_REVIVED !== pr) {
    PRVIEW_REVIVED = pr;
    host.innerHTML = `<div class="savednote">Bringing this pull request's session back…</div>${savedOutput}`;
    const reviving = host.querySelector(".savedreview");
    if (reviving) reviving.scrollTop = reviving.scrollHeight;
    prAction(revive.action);
    return;
  }

  if (savedOutput) {
    // The conversation behind this output usually survives its session, so
    // offer it back rather than leaving Review — which deliberately replaces it
    // — as the only way forward. Only offered when the board has checked there
    // is really something to reopen; otherwise the note stands on its own.
    // Anything recent enough to be work in progress was already brought back
    // above, so whatever is left here was last touched a while ago. Said as an
    // age rather than as "reclaimed", which describes what the board did rather
    // than what the reader wants to know.
    const note = buttons
      ? `These sessions are not running. Their conversations are still here, last
         written ${esc(fmtShort(newestAge(ages)))} ago — bring one back to ask it
         anything, or Review and Converge each start a fresh one. ${buttons}`
      : `The finished review's output, kept after its session was reclaimed.
         Review starts a fresh one.`;
    host.innerHTML = `<div class="savednote">${note}</div>
      <pre class="savedreview">${esc(saved.text)}</pre>`;
    const pre = host.querySelector(".savedreview");
    if (pre) pre.scrollTop = pre.scrollHeight;
    wireReopen(host);
  } else if (buttons) {
    // Not "yet": a conversation is on disk and one press away. Saying nothing
    // has been started here is what sent the reader to Converge, which mints a
    // new conversation and leaves the old one with nothing pointing at it. Old
    // enough that it was not brought back on its own, so the age is the point.
    host.innerHTML = `<div class="savednote">No session is running for this pull request. Its last
      conversation was written ${esc(fmtShort(newestAge(ages)))} ago and is still here — bring it
      back to carry on, or Review and Converge each start a fresh one. ${buttons}</div>`;
    wireReopen(host);
  } else {
    host.innerHTML = '<div style="padding:14px 4px;color:var(--mut);font-size:13px">'
      + "No session is running for this pull request yet. "
      + "Claude opens one, Review starts a fresh review in its own.</div>";
  }
}

/* Wired here rather than delegated because these blocks are replaced wholesale
   every time the view lands on a pull request with no session. */
function wireReopen(host) {
  host.querySelectorAll("[data-reopen]").forEach(back => {
    back.addEventListener("click", () => prAction(back.dataset.reopen));
  });
}

function closePRView() {
  el("prview").hidden = true;
  // An override is answered in front of the reason it was shown for. Carried
  // out of the view, it would be a destructive action armed on a pull request
  // nobody is looking at any more, fired by the first press after coming back.
  [...PR_ACTION_ARMED].filter(k => k.startsWith(`${PRVIEW}:`))
    .forEach(k => PR_ACTION_ARMED.delete(k));
  PRVIEW = null;
  PRVIEW_BUILT = null;
  PRVIEW_REVIVED = null;
  setViewHash("");
  closeTerminal();
}

// A markdown subset, rather than a library.
//
// What lands here is a pull-request body: headings, paragraphs, bullets, inline
// code, fences, bold and links, and nothing else the board has ever seen. A
// renderer for that is thirty lines; a dependency for it is a vendored file to
// keep current and a second thing that can be wrong about `<script>`. Escaping
// happens first and every construct is built from escaped text, so a body is
// never a way into this page.
function prMarkdown(src) {
  const lines = String(src || "").split("\n");
  const inline = (t) => esc(t)
    .replace(/`([^`]+)`/g, "<code>$1</code>")
    .replace(/\*\*([^*]+)\*\*/g, "<strong>$1</strong>")
    .replace(/\[([^\]]+)\]\(([^)\s]+)\)/g, (link, text, href) => safeHref(href)
      ? `<a href="${href}" target="_blank" rel="noopener">${text}</a>` : text);
  const out = [];
  let list = false, fence = false, buf = [];
  const closeList = () => { if (list) { out.push("</ul>"); list = false; } };
  for (const line of lines) {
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
    if (/^###\s/.test(line)) out.push("<h3>" + inline(line.slice(4)) + "</h3>");
    else if (/^##\s/.test(line)) out.push("<h2>" + inline(line.slice(3)) + "</h2>");
    else if (/^#\s/.test(line)) out.push("<h2>" + inline(line.slice(2)) + "</h2>");
    else if (line.trim()) out.push("<p>" + inline(line) + "</p>");
  }
  closeList();
  // An unterminated fence still has to render, or a body ending mid-block
  // silently loses its tail.
  if (fence && buf.length) out.push("<pre>" + esc(buf.join("\n")) + "</pre>");
  return out.join("\n");
}

// Fetched once per pull request, per board run. The endpoint caches too; this
// is what stops re-opening the drawer costing a round trip.
const PR_DETAIL = new Map();
let PR_DESC_TAB = 0;

async function prDetail(number) {
  if (PR_DETAIL.has(number)) return PR_DETAIL.get(number);
  const res = await fetch(`/api/pr-detail?number=${encodeURIComponent(number)}`);
  if (!res.ok) throw new Error(`the description could not be read (${res.status})`);
  const detail = await res.json();
  PR_DETAIL.set(number, detail);
  return detail;
}

function renderPRDesc(number, detail) {
  const tabsEl = el("pv-desc-tabs"), paneEl = el("pv-desc-pane");
  if (!tabsEl || !paneEl) return;
  const headings = String(detail.body || "").split("\n")
    .filter(l => /^##\s/.test(l)).map(l => l.replace(/^##\s+/, ""));
  const tabs = [
    ["Description", () => detail.body
      ? `<div class="md">${prMarkdown(detail.body)}</div>`
      : `<div class="empty">This pull request has no description.</div>`],
    // Only offered when there is one. A body with no headings is short enough
    // that an outline of it would be a list of nothing.
    ...(headings.length ? [["Outline", () =>
      `<div class="prjump">${headings.map((h, i) =>
        `<button data-pv-jump="${i}">§ ${esc(h)}</button>`).join("")}</div>`]] : []),
    ["Links", () => {
      const rows = (detail.issues || []).map(i =>
        `<p>${extLink(i.url, `class="chip mono"`, `closes #${esc(i.number)}`)} ${esc(i.title || "")}</p>`);
      if (!rows.length) rows.push(`<p class="t-mut">No linked issues.</p>`);
      return `<div class="md">${rows.join("")}</div>`;
    }],
  ];
  if (PR_DESC_TAB >= tabs.length) PR_DESC_TAB = 0;
  tabsEl.innerHTML = tabs.map((t, i) =>
    `<button class="prtab" aria-selected="${i === PR_DESC_TAB}">${esc(t[0])}</button>`).join("");
  [...tabsEl.children].forEach((b, i) => {
    b.onclick = () => { PR_DESC_TAB = i; renderPRDesc(number, detail); };
  });
  paneEl.innerHTML = tabs[PR_DESC_TAB][1]();
  // The outline scrolls the pane rather than navigating: an anchor would move
  // the whole board, and this pane is the thing that scrolls.
  paneEl.querySelectorAll("[data-pv-jump]").forEach((b) => {
    b.onclick = () => {
      PR_DESC_TAB = 0;
      renderPRDesc(number, detail);
      const want = Number(b.dataset.pvJump);
      const head = el("pv-desc-pane").querySelectorAll("h2")[want];
      if (head) head.scrollIntoView({ block: "start" });
    };
  });
}

/* The prompt backlog: what to ask this session next, in order.

   A session already running is the one place the board had nothing to say about
   work that has been thought through but not yet asked for. The work cards
   answer that for work with no session; this answers it for work with one.

   Read when the drawer opens rather than carried on the snapshot, following the
   description drawer beside it: these are paragraphs, there is one list per
   session, and the two-second poll would be carrying every session's words to
   render none of them. Only the counts ride the snapshot, for the toggle.

   It owns a textarea somebody is typing into, so nothing on the poll may redraw
   it — it is rewritten only by its own actions, and `renderPRView`'s text-only
   tail never reaches inside it. */
let BACKLOG_SUBJECT = null;
let BACKLOG_DATA = null;
let BACKLOG_SENT_OPEN = false;
let BACKLOG_EDITING = null;
/* Whether Run has been pressed once against a session that is busy. The second
   press sends anyway — the same arm-then-confirm the merge button uses, because
   both are "I know, do it" over a refusal the board means. */
let BACKLOG_ARMED = false;

/* Which backlog the view in front of the reader belongs to.

   A work card is keyed by the card's id and not by its session name: the name
   is derived from the id, the card outlives any one session, and keying on the
   name would strand the queue the moment a session was parked and reopened. */
function backlogSubject() {
  if (!PRVIEW) return null;
  const work = String(PRVIEW).startsWith("work:") ? String(PRVIEW).slice(5) : null;
  if (!work) return `pr-${PRVIEW}`;
  const card = ((STATE && STATE.todos) || []).find(t => t.session === work);
  return card ? `work-${card.id}` : null;
}

/* How many prompts a subject has queued, from the snapshot rather than a read.
   Absent means none, which is also what a board that could not list them says —
   the drawer opening is what tells the difference, and it says so when it does. */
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

/* The toggle's own words. Written on every poll as well as on every press,
   because the count moves under the reader — a prompt fired from this drawer
   changes it, and so does the same board open in another tab. */
function labelBacklogToggle() {
  const toggle = el("pv-backlog-toggle");
  const pane = el("pv-backlog");
  if (!toggle || !pane) return;
  const subject = backlogSubject();
  const queued = BACKLOG_DATA && BACKLOG_SUBJECT === subject
    ? BACKLOG_DATA.items.length
    : backlogCount(subject);
  const count = queued ? ` (${queued})` : "";
  toggle.textContent = pane.hidden ? `Show backlog${count}` : `Hide backlog${count}`;
  toggle.title = "Prompts queued for this session, in the order they will be sent.";
}

async function openBacklog() {
  const subject = backlogSubject();
  const pane = el("pv-backlog");
  if (!pane) return;
  if (!subject) {
    // A work session with no card behind it any more. Saying so beats an empty
    // drawer, which reads as a queue that was lost rather than one that never
    // had anywhere to live.
    pane.innerHTML = `<div class="empty">This session has no saved card, so there is
      nowhere to keep a backlog for it.</div>`;
    return;
  }
  BACKLOG_SUBJECT = subject;
  pane.innerHTML = `<div class="empty">Reading the backlog…</div>`;
  try {
    const res = await fetch(`/api/backlog?subject=${encodeURIComponent(subject)}`);
    if (!res.ok) throw new Error(`the backlog could not be read (${res.status})`);
    BACKLOG_DATA = await res.json();
  } catch (err) {
    pane.innerHTML = `<div class="empty">${esc(String(err.message || err))}</div>`;
    return;
  }
  renderBacklog();
}

async function backlogPost(payload) {
  const subject = BACKLOG_SUBJECT;
  if (!subject) return false;
  try {
    const res = await fetch("/api/backlog", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ subject, ...payload }),
    });
    const body = await res.json().catch(() => ({}));
    if (!res.ok || !body.ok) {
      toast(body.error || `that did not work (${res.status})`, null, true);
      return false;
    }
    // Redrawn from what the store says rather than from what the page believed,
    // so the order on screen can never disagree with the order on disk.
    if (body.items) BACKLOG_DATA = { items: body.items, sent: body.sent || [] };
    // Adding and reordering are their own confirmation — the row appears, or it
    // moves. A toast on each arrow press is noise over a list being sorted.
    if (payload.action !== "add" && payload.action !== "move") {
      toast(body.message, null, false);
    }
    // The count on the toggle and the card's own waiting chip both move on a
    // run, and neither is this drawer's to redraw.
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
        <textarea class="bledit" data-bl-box="${esc(item.id)}">${esc(item.prompt)}</textarea>
        <span class="acts">
          <button class="rbtn tiny go" data-bl="save" data-id="${esc(item.id)}">Save</button>
          <button class="rbtn tiny" data-bl="canceledit" data-id="${esc(item.id)}">Cancel</button>
        </span></div>`;
    }
    return `<div class="blrow">
      <span class="blpos mono">${at + 1}</span>
      <span class="blwhat">${esc(item.prompt)}</span>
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
      <span class="blwhat">${esc(item.prompt)}</span>
      <span class="acts">
        <span class="age">${item.sent_at ? ageSpan(item.sent_at) : ""}</span>
        <button class="rbtn tiny" data-bl="restore" data-id="${esc(item.id)}"
          title="Put it back at the top of the queue">Put back</button>
      </span></div>`).join("");

  pane.innerHTML = `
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
      <textarea id="bl-new" placeholder="What should this session do next?"></textarea>
      <button class="rbtn go" data-bl="add">Add</button>
    </div>
    ${sent.length ? `<button class="rbtn tiny blsent" data-bl="sent"
      >${BACKLOG_SENT_OPEN ? "Hide" : "Show"} sent (${sent.length})</button>` : ""}
    ${BACKLOG_SENT_OPEN ? sentRows : ""}`;

  const box = el("bl-new");
  if (box) {
    box.onkeydown = ev => {
      if ((ev.metaKey || ev.ctrlKey) && ev.key === "Enter") {
        ev.preventDefault();
        backlogAdd();
      }
    };
  }
  labelBacklogToggle();
}

async function backlogAdd() {
  const box = el("bl-new");
  const prompt = ((box && box.value) || "").trim();
  if (!prompt) { toast("write the prompt first", null, true); return; }
  if (await backlogPost({ action: "add", prompt })) renderBacklog();
}

async function backlogAction(what, id) {
  if (what === "sent") { BACKLOG_SENT_OPEN = !BACKLOG_SENT_OPEN; renderBacklog(); return; }
  if (what === "edit") { BACKLOG_EDITING = id; renderBacklog(); return; }
  if (what === "canceledit") { BACKLOG_EDITING = null; renderBacklog(); return; }
  if (what === "add") { await backlogAdd(); return; }
  if (what === "save") {
    const box = document.querySelector(`[data-bl-box="${CSS.escape(id)}"]`);
    const prompt = ((box && box.value) || "").trim();
    if (!prompt) { toast("write the prompt first", null, true); return; }
    BACKLOG_EDITING = null;
    if (await backlogPost({ action: "edit", id, prompt })) renderBacklog();
    return;
  }
  if (what === "up" || what === "down") {
    if (await backlogPost({ action: "move", id, delta: what === "up" ? -1 : 1 })) renderBacklog();
    return;
  }
  if (what === "remove") {
    const item = ((BACKLOG_DATA && BACKLOG_DATA.items) || []).find(i => i.id === id);
    const what_ = item ? `\n\n“${item.prompt.slice(0, 160)}${item.prompt.length > 160 ? "…" : ""}”` : "";
    if (!confirm(`Remove this queued prompt?${what_}`)) return;
    if (await backlogPost({ action: "remove", id })) renderBacklog();
    return;
  }
  if (what === "restore") {
    if (await backlogPost({ action: "restore", id })) renderBacklog();
    return;
  }
  if (what === "run") {
    // The first press always goes to the server, and the server is the gate: it
    // reads the session's live screen, while everything the page knows about
    // idleness comes from the waiting clock, which only counts a session as
    // waiting after a minute of it. Arming off that would cost a second press
    // on a session that went quiet moments ago and would have taken the prompt
    // perfectly well. So the override arms on a real refusal, whose reason is
    // already in the toast, rather than on the page's own weaker guess.
    const force = BACKLOG_ARMED;
    BACKLOG_ARMED = false;
    if (!await backlogPost({ action: "run", force })) BACKLOG_ARMED = true;
    renderBacklog();
  }
}

/* The conversations a fresh Review or Converge has replaced.

   A fresh run mints a new id and the board remembers only the newest, so what
   it replaced stayed on disk with nothing pointing at it — present, complete
   and unreachable, which to the reader is the same as destroyed. The store
   keeps the last few ids per kind now, and this is the way back to one.

   Kept behind a toggle that hides itself when there is nothing to show, rather
   than a panel that is empty most of the time: a pull request only has these
   once something has actually been replaced. */
function renderPastSessions() {
  const toggle = el("pv-past-toggle");
  const pane = el("pv-past");
  if (!toggle || !pane) return;
  const flow = WFLOW[String(PRVIEW)] || {};
  const replacedAt = flow.superseded_at || {};
  const rows = Object.entries(flow.superseded || {}).flatMap(([kind, ids]) =>
    (ids || []).map(cid => ({ kind, cid, at: replacedAt[cid] })));
  toggle.hidden = !rows.length;
  if (!rows.length) { pane.hidden = true; return; }
  toggle.textContent = pane.hidden
    ? `Show earlier (${rows.length})`
    : `Hide earlier (${rows.length})`;
  toggle.title = "Conversations a fresh Review or Converge replaced";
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

function renderPRView() {
  if (el("prview").hidden || !PRVIEW) return;
  const work = String(PRVIEW).startsWith("work:") ? String(PRVIEW).slice(5) : null;
  const lead = work && work === (panel("trunk_red").data || {}).lead_session;
  const ask = !!work && work === sessionNames().ask;
  const coord = !!work && work === sessionNames().coordinator;
  const own = lead || ask || coord;
  if (work) {
    el("pv-num").textContent = lead ? `${trunkRedName()} red` : ask ? "ask" : coord ? "coordinator" : "new work";
    el("pv-gh").hidden = true;
    // Removing goes through the same handler the list row uses, so the prompt
    // is named in the confirmation and the removal still offers its undo. The
    // view closes first: leaving it open on a card that no longer exists is
    // how you end up pressing Bring back on nothing.
    //
    // What that handler takes is the saved prompt's id, and what this view is
    // keyed by is its zmx session name. Handing over the name removed nothing
    // and said "already gone" while doing it, so the card was still there
    // afterwards and the button read as broken. The card is resolved here.
    const rm = el("pv-remove");
    if (rm) {
      const card = ((STATE && STATE.todos) || []).find(t => t.session === work);
      // The lead has no card to remove, and the board brings it back while
      // dev is red, so a Remove here could only ever say it did nothing. The
      // ask session and the coordinator have no card either.
      rm.hidden = own;
      rm.onclick = () => {
        if (!card) { toast("this session has no saved prompt to remove", null, true); return; }
        // Left only once the removal is confirmed: a cancel keeps the reader
        // in the card they were looking at.
        todoAction("remove", card.id, closePRView);
      };
    }
    if (PRVIEW_BUILT !== PRVIEW) {
      el("prviewbody").innerHTML = `
      <div class="rmain">
        <div class="rhero">
          <div class="rk">${own ? "the board's own session, no pull request" : "/pr — no pull request yet"}</div>
          <h3 id="pv-title"></h3>
          <!-- The state line carries the backlog toggle beside it, so the id
               moves onto a span of its own: the container is now a row of
               things rather than the one sentence it used to be. -->
          <div class="rbr">
            <span id="pv-state"></span>
            <button class="rbtn tiny" id="pv-backlog-toggle" style="margin-left:10px"></button>
            <button class="rbtn tiny" id="pv-fresh" style="margin-left:10px" hidden
              title="Start an empty conversation here. /resume in it brings back the last one.">Fresh chat</button>
          </div>
          <div class="prdesc" id="pv-backlog" hidden></div>
        </div>
        <div class="rlogwrap term">
          <header><span class="t">Session</span><span class="sp"></span></header>
          <div id="pv-term" class="pvterm"></div>
        </div>
      </div>`;
      PRVIEW_BUILT = PRVIEW;
      wireBacklog();
    }
    const item = ((STATE && STATE.todos) || []).find(t => t.session === work);
    el("pv-fresh").hidden = !ask && !coord;
    if (coord) {
      el("pv-title").textContent = "Coordinator";
      el("pv-backlog-toggle").hidden = true;
      el("pv-state").textContent = "steers every open pull request towards merge, woken by the board when one changes. It lists what is ready and in which order, and never merges.";
      return;
    }
    if (ask) {
      el("pv-title").textContent = "Ask anything";
      el("pv-backlog-toggle").hidden = true;
      el("pv-state").textContent = "one conversation kept open for questions. It reads, and changes nothing unless you ask it to.";
      return;
    }
    if (lead) {
      el("pv-title").textContent = `${trunkRedName()}-red lead`;
      el("pv-backlog-toggle").hidden = true;
      el("pv-state").textContent = `fixes every open claim on ${trunkRedName()} and merges its own fix. It never asks.`;
      return;
    }
    el("pv-title").textContent = item ? (item.title || item.prompt.slice(0, 140)) : work;
    labelBacklogToggle();
    el("pv-state").textContent = item && item.session && item.running === false
      ? "its session has ended — what it printed is still above"
      : "interactive — approve the plan and answer its questions here";
    return;
  }
  const pr = prByNumber(PRVIEW);
  el("pv-num").textContent = `#${PRVIEW}`;
  // Remove is a saved prompt's action; a pull request is not the board's to
  // delete, so the button never appears on one.
  if (el("pv-remove")) el("pv-remove").hidden = true;
  // A pull request the board has not read links by the configured repo, and
  // a board with no repo draws no link.
  const repo = ((STATE && STATE.project) || {}).repo;
  const gh = pr ? safeHref(pr.url) : repo ? safeHref(`https://github.com/${repo}/pull/${PRVIEW}`) : "";
  el("pv-gh").hidden = !gh;
  el("pv-gh").href = gh || "#";
  const trunk = ((STATE && STATE.project) || {}).trunk || "trunk";
  const behind = pr && pr.behind_trunk != null ? `${pr.behind_trunk} behind ${trunk}` : "";
  const gone = pr && pr.state && pr.state !== "OPEN";
  const state = pr
    ? gone
      ? `${pr.state === "MERGED" ? "merged" : "closed"} — the session stays until the card is dismissed`
      : [verdictWord(pr), behind].filter(Boolean).join(" · ")
    : "this pull request is not in the board's current read";

  // Built once per pull request, then only the words are updated. Rebuilding the
  // markup on every poll destroyed the terminal mounted inside it, which is why
  // the session appeared for a moment and then vanished: the element xterm had
  // rendered into no longer existed two seconds later. Anything that changes
  // while the view is open is written as text into the nodes below.
  if (PRVIEW_BUILT !== PRVIEW) {
    el("prviewbody").innerHTML = `
      <div class="rmain">
        <div class="rhero">
          <div class="rk" id="pv-branch"></div>
          <h3 id="pv-title"></h3>
          <div class="rbr">
            <span id="pv-state"></span>
            <span id="pv-conflict"></span>
            <button class="rbtn tiny" id="pv-desc-toggle" style="margin-left:10px">Show description</button>
            <button class="rbtn tiny" id="pv-stack-toggle" style="margin-left:6px">Show stack</button>
            <button class="rbtn tiny" id="pv-backlog-toggle" style="margin-left:6px"></button>
            <button class="rbtn tiny" id="pv-past-toggle" style="margin-left:6px" hidden></button>
          </div>
          <div class="prheadbar">
            <div class="prheads" id="pv-heads"></div>
            <button class="rbtn tiny" id="pv-history-toggle" title="This branch's recent commits">History</button>
          </div>
          <div class="prdesc" id="pv-history" hidden></div>
          <div class="prdesc" id="pv-desc" hidden>
            <div class="prtabs" id="pv-desc-tabs"></div>
            <div class="prpane" id="pv-desc-pane"></div>
          </div>
          <div class="prdesc" id="pv-stack" hidden></div>
          <div class="prdesc" id="pv-backlog" hidden></div>
          <div class="prdesc" id="pv-past" hidden></div>
        </div>
        <div class="rlogwrap term">
          <header><span class="t">Session</span>
            <span class="chip mono" id="pv-live"></span>
            ${PR_ACTIONS.map(a => `
              <button class="rbtn tiny" id="pv-act-${a.id}" data-pv-act="${a.id}" title="${esc(prActionHint(a, pr))}">${a.label}</button>
            `).join("")}
            <span class="sp"></span>
            <select class="rbtn tiny" id="pv-device" title="Which device to run this PR on"></select>
            <button class="rbtn tiny" id="pv-devrun" data-pv-devrun>Run</button>
            <button class="rbtn tiny" id="pv-gate" data-pv-gate>Run gate</button>
            <button class="rbtn tiny" id="pv-merge" data-merge="${PRVIEW}">Merge…</button>
            <button class="rbtn tiny" id="pv-park" data-pr-park="${PRVIEW}"
              title="Close this pull request's sessions and free their memory. The card stays, and opening it resumes each conversation where it stopped.">Park</button>
            <button class="rbtn tiny" id="pv-dismiss" data-pr-dismiss="${PRVIEW}" hidden
              title="Remove this pull request from the board and end its sessions">Remove</button>
          </header>
          <!-- What the running app says it is costing, under the controls that
               started it. Hidden until a run on this pull request reports any,
               so a pull request nobody has run carries no empty chart. -->
          <div id="pv-vitals" class="vitals" hidden></div>
          <div id="pv-term" class="pvterm"></div>
        </div>
      </div>`;
    PRVIEW_BUILT = PRVIEW;
    // Wired inside the build, which happens once per pull request — the poll
    // below only rewrites text, so binding out here would re-bind every two
    // seconds. The drawer starts closed on a pull request the reader has just
    // opened, and its tab resets with it.
    PR_DESC_TAB = 0;
    // Rendered on every open rather than once, because the chain moves under
    // the reader: merging a parent re-points its child at the trunk, and a
    // panel still drawing the old shape is worse than no panel.
    const stackToggle = el("pv-stack-toggle");
    const stack = el("pv-stack");
    if (stackToggle && stack) {
      stackToggle.onclick = () => {
        stack.hidden = !stack.hidden;
        stackToggle.textContent = stack.hidden ? "Show stack" : "Hide stack";
        if (!stack.hidden) renderStack(PRVIEW);
      };
    }
    const descToggle = el("pv-desc-toggle");
    const desc = el("pv-desc");
    if (descToggle && desc) {
      const number = String(PRVIEW);
      descToggle.onclick = async () => {
        if (!desc.hidden) {
          desc.hidden = true;
          descToggle.textContent = "Show description";
          return;
        }
        desc.hidden = false;
        descToggle.textContent = "Hide description";
        // Read on the first open rather than with the snapshot: the snapshot
        // covers every open pull request every 45 seconds, and this is wanted
        // for one of them, occasionally.
        el("pv-desc-pane").innerHTML = `<div class="empty">Reading the description…</div>`;
        try {
          renderPRDesc(number, await prDetail(number));
        } catch (err) {
          el("pv-desc-pane").innerHTML =
            `<div class="empty">${esc(String(err.message || err))}</div>`;
        }
      };
    }
    const historyToggle = el("pv-history-toggle");
    const history = el("pv-history");
    if (historyToggle && history) {
      PR_HISTORY_HEAD = null;
      historyToggle.onclick = () => {
        history.hidden = !history.hidden;
        historyToggle.textContent = history.hidden ? "History" : "Hide history";
        PR_HISTORY_HEAD = null;
        if (!history.hidden) refreshHistory(prByNumber(PRVIEW));
      };
    }
    wireBacklog();
    const pastToggle = el("pv-past-toggle");
    const past = el("pv-past");
    if (pastToggle && past) {
      past.hidden = true;
      pastToggle.onclick = () => { past.hidden = !past.hidden; renderPastSessions(); };
    }
  }
  el("pv-branch").textContent = pr
    ? `${pr.branch || ""}${pr.base ? "  →  " + pr.base : ""}`
    : "";
  el("pv-title").textContent = pr ? pr.title : `#${PRVIEW}`;
  el("pv-state").textContent = state;
  // Written on every poll rather than at build time, because a branch starts
  // conflicting while its view is open — trunk moves underneath it — and the
  // reader is then looking at a header that says it merges cleanly.
  if (el("pv-conflict")) el("pv-conflict").innerHTML = gone ? "" : conflictChip(pr);
  // Redrawn on every poll, because the samples arrive while the view is open —
  // a chart built once at mount would be the first two seconds of the run for
  // as long as anybody looked at it.
  labelBacklogToggle();
  renderPastSessions();
  renderVitals();
  renderHeads(pr);
  refreshHistory(pr);
  // Withheld while a session is still printing, exactly as the card's own exit
  // is: Remove ends every session this pull request has, and a merge run keeps
  // working long after the merge — rebasing stacked children, closing resolved
  // issues. The two must agree, or the view offers what the deck refuses.
  const pvDismiss = el("pv-dismiss");
  if (pvDismiss) pvDismiss.hidden = !gone || WF_BUSY.has(String(PRVIEW));
  // A button the config gives no command is not drawn. Converge also needs
  // the branch's worktree and will not create one, so it is withheld rather
  // than offered and refused.
  for (const a of PR_ACTIONS) {
    const b = el(`pv-act-${a.id}`);
    if (b && a.id !== "open") b.hidden = !feature(a.id) || (a.id === "converge" && !(pr && pr.worktree));
  }
  if (el("pv-device")) el("pv-device").hidden = !feature("app_run");
  if (el("pv-devrun")) el("pv-devrun").hidden = !feature("app_run");
  if (el("pv-gate")) {
    el("pv-gate").hidden = !feature("gate");
    el("pv-gate").title = feature("gate") ? `Runs ${STATE.project.gate_run} in the branch's worktree` : "";
  }
  const pvSel = el("pv-device");
  if (pvSel) {
    const groups = new Map();
    for (const pl of deviceLanes()) {
      const name = runLabel(pl);
      groups.set(name, (groups.get(name) || "") + deviceOptions(pl, false));
    }
    const grouped = [...groups].map(([name, opts]) =>
      opts ? `<optgroup label="${esc(name)}">${opts}</optgroup>` : "").join("");
    if (pvSel.dataset.built !== grouped) {
      const keep = pvSel.value;
      pvSel.innerHTML = grouped;
      pvSel.dataset.built = grouped;
      if (keep) pvSel.value = keep;
    }
    // Each pull request opens on the target its labels point at. A pick of the
    // reader's own holds until another pull request is opened; until then the
    // default follows the labels, which can arrive after the view does.
    const offered = id => [...pvSel.options].some(o => o.value === id);
    if (pvSel.dataset.pr !== String(PRVIEW)) {
      pvSel.dataset.pr = String(PRVIEW);
      pvSel.dataset.picked = "";
    }
    if (!pvSel.dataset.picked || !offered(pvSel.value)) {
      const want = defaultRunTarget(pr && pr.labels);
      if (offered(want)) pvSel.value = want;
    }
  }
  const mergeB = el("pv-merge");
  if (mergeB) {
    mergeB.hidden = !feature("merge");
    mergeB.title = feature("merge") ? `Types ${actionCommand("merge", pr)}` : "";
    mergeB.textContent = mergeArmed(PRVIEW) ? `Really merge #${PRVIEW}?` : "Merge…";
    mergeB.classList.toggle("armed", !!mergeArmed(PRVIEW));
  }
  const live = el("pv-live");
  if (live) {
    const d = wfDisplay(PRVIEW);
    // "open", not "running": this list is which sessions exist, which says
    // nothing about whether anything is happening in them. Whether work is
    // actually in flight is the workflow label appended after it.
    const bits = [PRVIEW_LIVE.length ? `${PRVIEW_LIVE.join(" + ")} open` : "no session"];
    if (d) bits.push(d.label);
    const shown = openSessionKind(PRVIEW);
    const kinds = PRVIEW_LIVE.map(k =>
      `<span class="pvkind${k === shown ? " on" : ""}" data-view-kind="${esc(k)}">${esc(k)}</span>`);
    live.innerHTML = (kinds.length ? `${kinds.join(" + ")} open` : "no session")
      + (d ? ` · ${esc(d.label)}` : "");
    // The workflow label is a whole sentence and this chip shares its row with
    // every control, so it is the thing that gives way when the row is tight.
    // Carrying the full text as the title is what keeps a truncated warning
    // readable rather than merely present.
    live.title = bits.join(" · ");
    live.style.color = d ? `var(--${d.tone})` : PRVIEW_LIVE.length ? "var(--ok)" : "var(--faint)";
  }
  // Last, so a render that happens while an action is in flight re-disables the
  // buttons it just rebuilt.
  applyPrActionBusy();
}

// One session action at a time, per pull request.
//
// These take seconds — the board creates a zmx session, waits for Claude to
// draw its prompt, then types the command — and the buttons stayed live
// throughout, so a second press landed while the first was still working.
//
// For `review` that was destructive rather than merely wasteful. It mints a
// fresh conversation id and overwrites the stored one, so the second press
// forgot the first review's conversation, and it restarts the session, so it
// killed the Claude that was already running. Both presses also target the same
// session name, so the first press's delayed keystrokes could land in the second
// press's session. The visible symptom was a session appearing and being
// replaced; the invisible one was a conversation left on disk with nothing
// pointing at it.
//
// Guarded here rather than only on the buttons because the guard has to cover
// the action, not one route to it: the keyboard and the card both reach this.
const PR_ACTION_BUSY = new Set();

/* The actions a refusal has offered to let through, keyed "<pr>:<action>".

   Armed by the server rather than before the round trip, which is the whole
   difference from the merge button beside it: only the server can see that a
   session is mid-turn, so a confirm armed here in advance would be guessing.
   The next press carries `force`, and anything else clears it. */
const PR_ACTION_ARMED = new Set();

// Derived from the set rather than set as a flag, because the view re-renders
// while an action is in flight — a `disabled` written onto the old buttons is
// gone the moment they are replaced, which handed back exactly the double press
// this prevents. Every render ends by asking again.
function applyPrActionBusy() {
  const busy = [...PR_ACTION_BUSY].some(k => k.startsWith(`${PRVIEW}:`));
  document.querySelectorAll("[data-pv-act]").forEach(b => {
    b.disabled = busy;
    // Written here for the same reason the disabled flag is: the view rebuilds
    // while an action is in flight, so anything set on the old buttons is gone
    // the moment they are replaced.
    const armed = PR_ACTION_ARMED.has(`${PRVIEW}:${b.dataset.pvAct}`);
    const spec = PR_ACTIONS.find(a => a.id === b.dataset.pvAct);
    b.classList.toggle("armed", armed);
    if (spec) {
      b.textContent = armed ? `${spec.label} anyway?` : spec.label;
      b.title = armed
        ? "Press again to replace the session that is busy"
        : prActionHint(spec, prByNumber(PRVIEW));
    }
  });
}

/* The kind of session the PR view currently has attached, or "" for none.

   Read off the terminal rather than tracked separately: the attached session is
   the definition of "the open session", so anything else would be a second
   answer to the same question, free to disagree with what is on screen. */
function openSessionKind(pr) {
  const prefix = sessionNames().pr_prefix;
  const name = TERM_SESSION || "";
  const m = prefix && name.startsWith(prefix) && /^(\d+)(?:-([a-z]+))?$/.exec(name.slice(prefix.length));
  if (!m || m[1] !== String(pr)) return "";
  return m[2] || "main";
}

async function prAction(action, cid) {
  const pr = PRVIEW;
  const key = `${pr}:${action}`;
  // Keyed by pull request, not globally: two views are never open at once, but
  // an in-flight action must not block a different pull request's.
  if ([...PR_ACTION_BUSY].some(k => k.startsWith(`${pr}:`))) {
    toast("that pull request is already starting something — give it a moment", null, true);
    return;
  }
  PR_ACTION_BUSY.add(key);
  applyPrActionBusy();
  toast(`${action} on #${pr}…`);
  try {
    const res = await fetch("/api/session", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      // Fix and Rebase are typed into a session already on screen, so they do
      // not raise another window over the one being read.
      // Nothing is attached outside the page any more: the terminal is here.
      // The session on screen, so a merge is typed into the one being read
      // rather than opening a third Claude beside it. Sent for every action
      // because it costs nothing and only `merge` looks at it; the server
      // checks it against what is actually live rather than trusting it.
      body: JSON.stringify({
        pr, action, attach: false, in_kind: openSessionKind(pr), cid: cid || "",
        // Only ever true on the press after a refusal that said it could be
        // insisted past, so an override is always deliberate and always
        // answers a reason the reader has just been shown.
        force: PR_ACTION_ARMED.has(key),
      }),
    });
    const body = await res.json().catch(() => ({}));
    const ok = res.ok && body.ok;
    // Cleared on every outcome: a press that worked has spent the override, and
    // one refused for a different reason must not still be holding the old one.
    PR_ACTION_ARMED.delete(key);
    if (!ok && body.retry) {
      PR_ACTION_ARMED.add(key);
      renderPRView();
    }
    // Reported either way, and it names the pull request it was for: the action
    // did run, and the reader may well be looking at something else by now.
    toast(ok ? body.message || `${action} on #${pr}` : body.error || `${action} failed`, null, !ok);
    // Creating a session and launching Claude in it takes seconds, which is long
    // enough to open another pull request in the meantime. Mounting then put the
    // session that was asked for into whichever view happened to be open, so a
    // review of one pull request appeared, running and interactive, under
    // another one's title. The refresh below already checked this; the mount,
    // which is the half that actually misleads, did not.
    if (PRVIEW !== pr) return;
    // Review replaces its session, so the terminal has to follow it to the new
    // one rather than stay pointed at a session that no longer exists.
    if (ok && body.session) mountTerminal(body.session, true);
    // Keep the "what is running" chip honest right after an action changed it,
    // rather than leaving it stale until the next time the view is opened.
    if (ok) {
      fetch(`/api/sessions?pr=${encodeURIComponent(pr)}`)
        .then(r => r.json())
        .then(b => {
          if (PRVIEW !== pr) return;
          PRVIEW_LIVE = (b.sessions || []).map(x => x.kind);
          renderPRView();
        })
        .catch(() => {});
    }
  } catch (err) {
    toast(`the board could not reach the session: ${err}`, null, true);
  } finally {
    // Released in `finally` so a failed request re-arms the buttons rather than
    // leaving the view permanently inert.
    PR_ACTION_BUSY.delete(key);
    applyPrActionBusy();
  }
}
