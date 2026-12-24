"use strict";

/* --- the header's buttons and the side panel of an opened view -----------
   The header holds a pull request's next step. The panel holds how its converge went and one row
   per fact, each with the button that changes it. */

const VIEW_ICONS = Object.fromEntries(Object.entries({
  down: '<path d="M4.5 6.5 8 10l3.5-3.5"/>',
  warn: '<path d="M8 2.3 14 13H2z"/><path d="M8 6.6v3M8 11.3v.1"/>',
  ok: '<circle cx="8" cy="8" r="6"/><path d="M5.4 8.2l1.8 1.8 3.4-3.7"/>',
  run: '<circle cx="8" cy="8" r="5.6" stroke-opacity=".28" stroke-width="2"/><path class="ckspin" d="M8 2.4A5.6 5.6 0 0 1 13.6 8" stroke-width="2"/>',
  loop: '<path d="M13 8a5 5 0 1 1-1.6-3.7M13.2 2.2v2.9h-2.9"/>',
  play: '<path d="M5 3.4v9.2L12.4 8z"/>',
  stop: '<rect x="4" y="4" width="8" height="8" rx="1.2"/>',
  pause: '<path d="M6 3.5v9M10 3.5v9"/>',
  code: '<path d="M5.4 4.4 1.8 8l3.6 3.6M10.6 4.4 14.2 8l-3.6 3.6"/>',
  gate: '<path d="M8 1.8 13.2 4v3.7c0 3-2.1 5.4-5.2 6.5-3.1-1.1-5.2-3.5-5.2-6.5V4z"/><path d="M5.8 8l1.6 1.6 2.9-3.1"/>',
}).map(([name, path]) => [name, pvIcon(path)]));

/* A button with its other choices behind an arrow, or a plain one without a `menu`. `attrs` is
   what a click on the button is read by. */
function splitButton(attrs, label, menu, { cls = "", icon = "", title = "", off = false } = {}) {
  return `<span class="pvsplit${cls ? " " + cls : ""}"><button ${attrs}${title ? ` title="${esc(title)}"` : ""}${off ? " disabled" : ""}>`
    + `${icon}<span>${esc(label)}</span></button>${menu ? `<button data-view-menu="${menu}" aria-haspopup="menu"`
    + ` aria-label="More choices for ${esc(label)}">${VIEW_ICONS.down}</button>` : ""}</span>`;
}

/* --- the actions of a pull request --------------------------------------- */

const MERGE_ACTION = { id: "merge", label: "Merge", hint: "" };

/* How the button of action `id` reads now. One the board refused, but lets through on a second
   press, asks for that press. */
function actionWords(id, pr) {
  const spec = prActions().find(a => a.id === id) || MERGE_ACTION, armed = PR_ACTION_ARMED.has(`${PRVIEW}:${id}`);
  return { label: armed ? `${spec.label} anyway?` : spec.label, armed, off: prActionRunning(PRVIEW),
    title: armed ? "Press again to go ahead anyway" : prActionHint(spec, pr) };
}

// What a click on an action's button is read by.
const actionAttrs = id => (id === "merge" ? "data-pv-merge" : `data-pv-act="${id}"`);
const actionId = id => `id="pv-${id === "merge" ? id : `act-${id}`}"`;

function actionButton(id, pr, cls = "rbtn") {
  const { label, armed, off, title } = actionWords(id, pr);
  return `<button class="${cls}${armed ? " armed" : ""}" ${actionId(id)} ${actionAttrs(id)} title="${esc(title)}"${off ? " disabled" : ""}>${esc(label)}</button>`;
}

const conflicts = pr => pr.mergeable === "CONFLICTING";

/* Whether the pull request in view is one the board lists and is still open, which every action
   on it needs. */
const canAct = pr => !!pr && !!prByNumber(PRVIEW) && !finishedPull(pr);

/* What the header's main button does, then what its arrow holds: Rebase first on a conflict. */
function nextActions(pr) {
  if (!canAct(pr)) return [];
  const acts = ["merge", "rebase"].filter(feature);
  return conflicts(pr) ? acts.reverse() : acts;
}

/* Whether nothing is left to do but merge. A converge that died can leave work behind in the
   worktree, which GitHub's approval of the pull request does not show. */
const readyToMerge = pr => canAct(pr) && !conflicts(pr) && prStanding(pr).tone === "ok" && (convergeState(pr) || {}).tone !== "bad";

/* What stands out about merging the pull request, or "". */
function mergeWord(pr) {
  if (!canAct(pr)) return "";
  const base = pr.base || "its base";
  if (conflicts(pr)) {
    return `<span class="pvblock t-bad" title="This branch conflicts with ${esc(base)} and cannot be merged until that is resolved.`
      + ` Rebase it, or merge ${esc(base)} in.">${VIEW_ICONS.warn}Conflicts with ${pr.base && isTrunk(pr.base) ? esc(base) : "its base"}</span>`;
  }
  return readyToMerge(pr) ? `<span class="pvblock t-ok">${VIEW_ICONS.ok}Ready to merge</span>` : "";
}

/* --- running a pull request ---------------------------------------------- */

// The device the reader picked for a pull request. Opening another one forgets it.
let RUN_PICK = { pr: "", id: "" };

const offeredDevices = () => deviceLanes().flatMap(lane => DEVICES[lane] || []);
const offeredDevice = id => offeredDevices().find(d => d.id === id);

/* The device the reader picked for the open pull request while it is offered, or undefined. */
const pickedDevice = () => (RUN_PICK.pr === String(PRVIEW) ? offeredDevice(RUN_PICK.id) : undefined);

/* The device a pull request's labels point to, else the first one offered, or null. */
function defaultDevice(pr) {
  return offeredDevice(defaultRunTarget(pr && pr.labels)) || offeredDevices()[0] || null;
}

/* Where a run of the open pull request goes: the reader's pick, else where it runs already, else
   where its labels point. */
function runTarget(pr) {
  const picked = pickedDevice(), run = picked ? null : prViewRun();
  return picked || (run && (offeredDevice(runDevice(run)) || laneTarget(run.platform))) || defaultDevice(pr);
}

/* The live run of the open pull request the button stops, or null. After a pick only a run on that
   lane counts. Without one any lane does, the default lane first. */
function prViewRun() {
  if (!PRVIEW) return null;
  const live = appRuns().filter(r => r.live && String(r.pr) === String(PRVIEW));
  const picked = pickedDevice(), target = picked || defaultDevice(viewPull(PRVIEW));
  const lane = target && deviceLane(target.id);
  return live.find(r => r.platform === lane) || (!picked && live[0]) || null;
}

function runSplit(pr) {
  if (!prByNumber(PRVIEW) || !feature("app_run")) return "";
  const target = runTarget(pr), run = prViewRun();
  const title = run ? `${run.step || run.phase}. Stops the run on ${runLabel(run.platform)}` : target ? `Runs it on ${target.name}` : "";
  const several = offeredDevices().length > 1;
  return splitButton(`id="pv-devrun" data-pv-devrun`, run ? "Stop" : "Run", several ? "run" : "",
    { cls: run ? "stop" : "", icon: run ? VIEW_ICONS.stop : VIEW_ICONS.play, title });
}

/* Runs the open pull request on `target`, a device. */
function runOn(target) {
  const lane = deviceLane(target.id);
  RUN_DEVICE[lane] = target.id;
  RUNNER_DEV = lane;
  // `choosePR` starts the run, and the view stays open.
  choosePR(PRVIEW);
}

/* Runs the open pull request on the device the button names, or stops its run there. */
function pressRun() {
  const running = prViewRun(), target = runTarget(viewPull(PRVIEW));
  if (running) { stopRun(running.platform); return; }
  if (!target) { toast("no device is available to run on", null, true); return; }
  runOn(target);
}

/* The id of the device a live run is on, or undefined when it is unknown. A start this page asked
   for replaces the run, so until its own run shows, the answer is the device of that start. A runner
   may record something other than an offered id. Then only a run this page started is known. */
function runDevice(run) {
  const { platform, pr, device } = run, since = run.since || null, last = RUN_STARTED_ON[platform];
  const coming = (RUN_STARTS[platform] || {}).next || (last && last.before === since ? last : null);
  if (coming) return String(coming.pr) === String(pr) ? coming.device : undefined;
  if ((DEVICES[platform] || []).some(d => d.id === device)) return device;
  return last && last.since === since ? last.device : undefined;
}

/* Picks where the open pull request runs, and runs it there unless it already does. */
function pickRun(id) {
  RUN_PICK = { pr: String(PRVIEW), id };
  const run = prViewRun(), target = runTarget(viewPull(PRVIEW));
  if (target && !(run && runDevice(run) === target.id)) runOn(target);
  drawViewButtons();
}

/* --- the menu behind a split button -------------------------------------- */

let VIEW_MENU = "";

function closeViewMenu() {
  if (!VIEW_MENU) return false;
  VIEW_MENU = "";
  el("view-menu").hidden = true;
  return true;
}

function runMenuHTML() {
  const groups = new Map(), picked = (runTarget(viewPull(PRVIEW)) || {}).id;
  for (const lane of deviceLanes()) {
    const name = runLabel(lane), rows = (DEVICES[lane] || []).map(d =>
      `<button role="menuitemradio" aria-checked="${d.id === picked}" data-run-on="${esc(d.id)}">`
      + `<span class="tick">${d.id === picked ? "✓" : ""}</span><span>${esc(d.name)}</span></button>`).join("");
    groups.set(name, (groups.get(name) || "") + rows);
  }
  return [...groups].filter(([, rows]) => rows).map(([name, rows]) => `<div class="ipop-h">${esc(name)}</div>${rows}`).join("");
}

function viewMenuHTML(menu) {
  if (menu === "run") return runMenuHTML();
  if (menu === "issue") return issueMenuActs();
  const pr = viewPull(PRVIEW);
  return nextActions(pr).slice(1).map(id => {
    const { label, off, title } = actionWords(id, pr);
    return `<button role="menuitem" ${actionAttrs(id)} title="${esc(title)}"${off ? " disabled" : ""}>${esc(label)}</button>`;
  }).join("");
}

function openViewMenu(button) {
  const menu = button.dataset.viewMenu, again = VIEW_MENU === menu;
  closeViewMenu();
  if (again) return;
  VIEW_MENU = menu;
  const pop = el("view-menu");
  pop.innerHTML = viewMenuHTML(menu);
  pop.hidden = false;
  placeMenu(pop, button, true);
}

/* --- how the converge went ------------------------------------------------ */

// What the card calls a converge that waits on the reader, by the kind of its need.
const CONVERGE_WAITS = { approval: "Converge used up its cycles", contested: "Converge contested", error: "Converge stopped on an error" };
// What a converge that stopped over the review bot says, by its stop: the queue card's `label`, and the
// panel's `word` and `why`. `bot-held` clears by waiting. `bot-silent` can be a review that still runs or need
// action, such as fixes that were not pushed.
const BOT_WAITS = {
  "bot-held": {
    label: "converge waits for the review bot: run it again once the bot has answered",
    word: "Converge waits for the review bot",
    why: "The bot holds its approval, and nothing it raised is left to fix. Run it again once the bot has answered.",
  },
  "bot-silent": {
    label: "converge found no bot review to act on: check its session for the reason, then run it again",
    word: "Converge found no bot review",
    why: "Its session says why, such as fixes that were not pushed. Clear that, then run it again.",
  },
};
const RUN_AGAIN = "Run it again to review what changed.";

/* The converge run that goes on in the shown agent session, or null. */
function liveRun() {
  const v = AGENT_VIEW, run = v && !v.rest && openSessionKind(PRVIEW) ? flowPinned(v.m) : null;
  return run && run.status === "running" ? run : null;
}

/* Where converge stands on a pull request, or null where it does not run: a `tone`, a `word`, `why`
   in HTML, when it got there as `at` or a `note` instead. `due` is whether it is owed a run. One
   owed to a stacked pull request waits for the one below it. */
function convergeState(pr) {
  const wf = (pr && WFLOW[String(pr.number)]) || {}, cv = wf.converge || {}, session = wf.converge_session, live = liveRun();
  // Without a worktree of the branch it cannot run here.
  if (!canAct(pr) || !feature("converge") || !(pr.worktree || wf.converge || live)) return null;
  const below = stackedOn(pr);
  const says = (tone, word, why = "", at = null, rest = {}) => (below && rest.due
    ? says("idle", `Converge waits for #${below.number}`, "It runs once this targets the trunk, after that one merges.")
    : { tone, word, why, at, ...rest });
  const need = prNeed(pr), shown = wfDisplay(pr.number), failed = convergeFailure(cv), err = wf.api_error;
  if (need && need.session === "converge") {
    return says(NEED_GROUPS[NEED_KINDS[need.kind].group][2], CONVERGE_WAITS[need.kind] || "Converge asks you", needDetail(need), need.since);
  }
  if (err && err.session === "converge") return says("warn", "Converge stopped on an API error", esc(capitalised(apiRetryWhen(err))), err.at);
  if (live) return says("run", "Converge is working", esc(flowHead(live, AGENT_VIEW.m)[0]), null, { note: flowCount(live) });
  if (shown && shown.word === "stalled") return says("warn", "Converge has stopped moving", "Its session waits at its prompt.", cv.at);
  // A session working after its question closed is acting on the answer. A run the user stopped has
  // no verdict, and its session can go on and edit files.
  const settled = cv.stop && cv.stop !== "needs-input" && !cv.running
    && (cv.stop === "stopped" ? !cv.moved : cv.verdict && !cv.stale);
  if ((cv.running && cv.stage === "converge") || (session === "running" && !settled)) {
    const { cycle, doing } = runProgress(cv.running ? cv : null, pr.number);
    return says("run", "Converge is working", esc(capitalised(doing)), null, { note: cycle });
  }
  if (cv.stop === "base-broken") return says("idle", "Converge waits", shown ? esc(capitalised(shown.label)) : "", cv.at);
  if (failed) {
    const [word, why] = labelParts(failed);
    return says("warn", word, why && `${why}.`, cv.at);
  }
  // A restart of the task session leaves the record of the converge it ran without a live owner.
  if (cv.dead && cv.stage === "converge" && wf.work_session === "running") {
    return says("run", "A task is working on this", "Its session goes on after a run that was cut off.");
  }
  // The commits past a dead run can be its own, so it still reads as died.
  if (cv.dead && cv.stage === "converge") return says("bad", "Converge died mid-run", "Look at the worktree before you run it again.", cv.at, { due: cv.moved });
  // Before the verdict, which can be left from an earlier cycle.
  const bot = !cv.stale && BOT_WAITS[cv.stop];
  if (bot) return says("warn", bot.word, bot.why, cv.at, { due: true });
  if (settled) {
    const ready = String(cv.verdict).toUpperCase() === "READY";
    if (ready && cv.stop === "gate-blocked") {
      return says("warn", `Converge could not run ${cv.gate_kind === "ci" ? "CI" : "the gate"}`, "Its review has nothing left to fix.", cv.at);
    }
    return ready
      ? says("ok", "Converge finished", "It reviewed the branch and has nothing left to fix.", cv.at)
      : says("warn", "Converge left findings", "Address them, or run it again.", cv.at);
  }
  // The stamp that closes any run sets the stage `publish`, so a cycle or a verdict shows that Converge ran.
  const ran = cv.stage === "converge" || cv.cycle != null || !!cv.verdict;
  if (cv.stale && cv.stop && ran) {
    return says("idle", cv.moved ? "Changed since Converge" : "Converge may be out of date",
      cv.moved || !cv.stale_reason ? RUN_AGAIN : esc(capitalised(cv.stale_reason)), cv.at, { due: true });
  }
  if (ran && cv.stop && !cv.stale && cv.stop !== "ready") {
    return says("warn", "Converge stopped", `It ended with ${esc(cv.stop)}. Check its session.`, cv.at);
  }
  return says("idle", "Not converged yet", "It reviews the branch and fixes what it finds, until it is ready.", null, { due: true });
}

const CONVERGE_ICONS = { run: VIEW_ICONS.run, ok: VIEW_ICONS.ok, warn: VIEW_ICONS.warn, bad: VIEW_ICONS.warn, idle: VIEW_ICONS.loop };

/* The converge run the shown session can stop, or null. A session in a terminal has no such command. */
function stoppableRun() {
  const run = liveRun();
  return run && agentHostTakes(AGENT_VIEW, "stop_workflow") ? run : null;
}

// Whether Converge can start on a pull request whose converge stands at `state`.
const canConverge = (pr, state) => !!pr.worktree && state.tone !== "run" && !stackedOn(pr);

function convergeCard(pr, state) {
  const run = stoppableRun(), again = canConverge(pr, state);
  const act = run ? flowButtons(run, AGENT_VIEW)
    : again ? actionButton("converge", pr, `rbtn${state.due && !conflicts(pr) && !readyToMerge(pr) ? " go" : ""}`) : "";
  const age = state.note ? esc(state.note) : state.at ? `${ageSpan(state.at, "", true)} ago` : "";
  return `<div class="pvstand s-${state.tone}"><b>${CONVERGE_ICONS[state.tone]}<span>${esc(state.word)}</span>${age ? `<small>${age}</small>` : ""}</b>`
    + `${state.why ? `<p>${state.why}</p>` : ""}${act ? `<div class="acts">${act}</div>` : ""}</div>`;
}

/* --- the facts ------------------------------------------------------------ */

const factRow = (name, value, act = "", title = "") =>
  `<dt>${name}</dt><dd><span class="v"${title ? ` title="${esc(title)}"` : ""}>${value}</span>${act}</dd>`;
const quietButton = (attrs, label, title = "") => `<button class="pvq" ${attrs}${title ? ` title="${esc(title)}"` : ""}>${label}</button>`;

/* The button that opens the view's branch in the editor, or "". `path` is its worktree. */
function editorButton(path, tile = false) {
  const editor = boardEditor();
  if (!editor) return "";
  const title = `Open in ${editor.label}. ${path ? `Opens ${path} to read its code` : "Checks the branch out into a new worktree first"}`;
  return tile ? toolTile("data-pv-editor", VIEW_ICONS.code, editor.label, title)
    : `<button class="pvic" id="pv-editor" data-pv-editor title="${esc(title)}" aria-label="Open in ${esc(editor.label)}">${VIEW_ICONS.code}</button>`;
}

const branchValue = (name, note = "") => `<span class="mono">${esc(name)}</span>${note ? `<small>${note}</small>` : ""}`;

function pullBranchRow(pr) {
  const trunk = ((STATE && STATE.project) || {}).trunk || "trunk";
  const note = [isStacked(pr) && `into ${esc(pr.base)}`, !finishedPull(pr) && pr.behind_trunk && `${pr.behind_trunk} behind ${esc(trunk)}`].filter(Boolean).join(", ");
  return pr.branch ? factRow("Branch", branchValue(pr.branch, note), prByNumber(PRVIEW) ? editorButton(pr.worktree) : "",
    `${pr.branch}${pr.base ? ` → ${pr.base}` : ""}`) : "";
}

const STAGE_WORDS = { open: "Ready for review", draft: "Draft", merged: "Merged", closed: "Closed" };

function stageRow(pr) {
  const state = pullState(pr), listed = prByNumber(PRVIEW);
  const leaves = state === "merged" ? "The card stays until you remove it." : state === "closed"
    ? "The card leaves once its sessions are idle for 10 minutes." : "";
  const act = !listed ? "" : !finishedPull(pr) ? stageButton(listed, "pvq")
    : exitWithheld(PRVIEW) ? "" : quietButton(`id="pv-dismiss" data-pr-dismiss="${esc(PRVIEW)}"`, "Remove", "Remove this pull request from the board and end its sessions");
  return STAGE_WORDS[state] ? factRow("Stage", STAGE_WORDS[state], act, listed ? leaves : "") : "";
}

const GATE_WORDS = { running: "Running", passed: "Passed", failed: "Failed", stopped: "Stopped by a pause", blocked: "Could not run", superseded: "Replaced by a newer run" };

function gateRow(pr) {
  if (!canAct(pr) || !feature("gate")) return "";
  const { gate, gate_stale: stale } = WFLOW[String(pr.number)] || {}, step = feature("gate_verdicts") && pr.verdict && gateStep(pr);
  const word = step ? capitalised(step.word) : GATE_WORDS[gate] ? `${GATE_WORDS[gate]}${stale ? ", on an older commit" : ""}` : "Not run yet";
  return factRow("Gate", esc(word), quietButton(`id="pv-gate" data-pv-gate`, "Run", `Runs ${STATE.project.gate_run} in the branch's worktree`), step ? step.detail : "");
}

function handRow(pr) {
  if (!canHand(pr)) return "";
  const { label, hint } = handWords(pr);
  return factRow("Coordinator", coordinatedPRs().has(String(pr.number)) ? "Has it" : "Leaves it alone",
    quietButton(`id="pv-hand" data-pr-hand="${pr.number}"`, label, hint));
}

/* The sessions the pull request has open: what the one does, or a switch between several. */
function sessionRow(pr) {
  if (!PRVIEW_LIVE.length) return factRow("Session", "None open", quietButton(`${actionId("open")} ${actionAttrs("open")}`, "Start", actionWords("open", pr).title));
  // The card's `working`, `choosing` and `attention` also tell of a task session, which Park leaves open.
  const own = (WFLOW[String(PRVIEW)] || {}).own_sessions || {}, shown = openSessionKind(PRVIEW);
  const word = PRVIEW_LIVE.length > 1 ? `<span class="pvkinds">${PRVIEW_LIVE.map(kind =>
      `<button data-view-kind="${esc(kind)}" aria-pressed="${kind === shown}">${esc(kind)}</button>`).join("")}</span>`
    : own.asks ? "Waits for you" : own.working ? "Working" : own.attention ? `Idle for ${ageSpan(own.attention, "", true)}` : "Open";
  return factRow("Session", word, quietButton(`id="pv-park" data-pr-park="${esc(PRVIEW)}"`, "Park", PARK_HINT));
}

const PARK_HINT = "Close its sessions and free their memory. Opening the pull request again resumes each conversation where it stopped.";

function pastRow() {
  const n = pastSessions().length;
  return n ? factRow("Earlier", `${n} conversation${n === 1 ? "" : "s"}`,
    quietButton(`id="pv-past-toggle" data-pv-past`, PAST_OPEN ? "Hide" : "Show", "Conversations a fresh Converge replaced")) : "";
}

// The configured buttons that fit the pull request now.
const ownButtons = pr => prActions().filter(a => a.custom && prByNumber(PRVIEW) && buttonFits(a, pr));

function pullFacts(pr) {
  const state = convergeState(pr), own = ownButtons(pr);
  return (state ? convergeCard(pr, state) : "") + (own.length ? `<div class="pvown">${own.map(a => actionButton(a.id, pr)).join("")}</div>` : "")
    + `<dl class="pvfacts">${pr ? pullBranchRow(pr) + headsRow(pr) + stageRow(pr) + gateRow(pr) + handRow(pr) : ""}${sessionRow(pr)}${pastRow()}</dl>`;
}

/* What the agent of the opened task does right now, or "" when it does nothing or runs in a terminal. */
function taskNow(t) {
  const v = AGENT_VIEW;
  return v && !v.rest && v.session === t.session && AGENT_BUSY.has(v.m.state) ? agentCap(agentNowDoing(v.m)) : "";
}

// The worktree of the branch a task works on, or "".
function taskWorktree(t) {
  const branch = (WORK_CARDS[t.id] || {}).branch;
  return (branch && ((STATE && STATE.worktrees) || []).find(w => w.branch === branch) || {}).path || "";
}

function taskFacts(t) {
  const branch = (WORK_CARDS[t.id] || {}).branch, path = taskWorktree(t), doing = taskNow(t);
  return `<dl class="pvfacts">${doing ? factRow("Now", esc(doing), "", doing) : ""}`
    + `${branch ? factRow("Branch", branchValue(branch), path ? editorButton(path) : "", branch) : ""}`
    + factRow("Task", t.started_at ? `Started ${ageSpan(t.started_at, "", true)} ago` : "Not started",
      quietButton(`id="pv-remove" data-task-remove="${esc(t.id)}"`, "Remove", "Remove this task")) + "</dl>";
}

/* --- the folded panel ----------------------------------------------------- */

const toolTile = (attrs, icon, label, title) =>
  `<button class="pvtool" ${attrs} title="${esc(title)}">${icon}<span>${esc(label)}</span></button>`;

function pullTiles(pr) {
  const state = convergeState(pr), run = stoppableRun(), act = (id, icon) => {
    const { label, title } = actionWords(id, pr);
    return toolTile(actionAttrs(id), icon, label, title);
  };
  const stop = run && AGENT_VIEW.stopping === run.item
    ? toolTile(`data-agact="flowstop" data-sure="1" data-item="${esc(run.item)}"`, VIEW_ICONS.stop, "Stop it", "The step in progress is lost")
    : run ? toolTile(`data-agact="flowstop" data-item="${esc(run.item)}"`, VIEW_ICONS.stop, "Stop", "Stop this converge") : "";
  return (state ? `<button class="pvtile s-${state.tone}" data-view-fold title="${esc(state.word)}. Shows the panel">${CONVERGE_ICONS[state.tone]}<span>${esc(state.word)}</span></button>` : "")
    + `<div class="pvtools">${stop || (state && canConverge(pr, state) ? act("converge", VIEW_ICONS.loop) : "")}`
    + `${canAct(pr) && feature("gate") ? toolTile("data-pv-gate", VIEW_ICONS.gate, "Gate", `Runs ${STATE.project.gate_run} in the branch's worktree`) : ""}`
    + `${ownButtons(pr).map(a => act(a.id, VIEW_ICONS.play)).join("")}${pr && prByNumber(PRVIEW) ? editorButton(pr.worktree, true) : ""}`
    + `${PRVIEW_LIVE.length ? toolTile(`data-pr-park="${esc(PRVIEW)}"`, VIEW_ICONS.pause, "Park", PARK_HINT) : ""}</div>`;
}

const taskTiles = t => (taskWorktree(t) ? `<div class="pvtools">${editorButton(taskWorktree(t), true)}</div>` : "");

/* --- drawing -------------------------------------------------------------- */

/* The panel's part above the links and files. */
function drawFacts() {
  if (!RELATED) return;
  const card = RELATED.pulls && RELATED.cards[0], pr = card ? null : viewPull(PRVIEW);
  issueWrite(el("pv-facts"), card ? (RELATED_FOLDED ? taskTiles : taskFacts)(card) : (RELATED_FOLDED ? pullTiles : pullFacts)(pr), patchHTML);
}

/* The buttons of the opened pull request that say or change where it stands. */
function drawViewButtons() {
  if (!PRVIEW || String(PRVIEW).startsWith("work:")) return;
  const pr = viewPull(PRVIEW), [main, ...rest] = nextActions(pr);
  const working = canAct(pr) && (convergeState(pr) || {}).tone === "run";
  const { label, armed, off, title } = main ? actionWords(main, pr) : {};
  const next = main ? splitButton(`${actionId(main)} ${actionAttrs(main)}`, label, rest.length ? "next" : "",
    { cls: armed ? "stop" : !working && (conflicts(pr) || readyToMerge(pr)) ? "go" : "", title, off }) : "";
  issueWrite(el("pv-acts"), mergeWord(pr) + runSplit(pr) + next, patchHTML);
  drawFacts();
}
