"use strict";

// ---------------------------------------------------------------------------
// Render and poll
/* --- app runner ---------------------------------------------------------
   Progress is phase-based rather than a percentage, because the run scripts
   report only which step they are in. */
const RUN_PHASES = ["starting", "building", "installing", "running"];
// A wrapped last line rarely lands exactly on the bottom, so this much counts as at it.
const LOG_STICK_SLACK = 24;
let RUNNER_DEV = null;
let PAL_ACTIVE = 0;

function appRuns() {
  const panel = STATE && STATE.panels && STATE.panels.appruns;
  if (!panel || !panel.data || !Array.isArray(panel.data.runs)) return [];
  return panel.data.runs;
}

function runLabel(lane) {
  return appRunLane(lane).label || lane;
}

function runPct(run) {
  if (run.phase === "running") return 100;
  const i = RUN_PHASES.indexOf(run.phase);
  return i < 0 ? 0 : Math.round(((i + 1) / (RUN_PHASES.length + 1)) * 100);
}

/* Each line is classed rather than dumped raw, so the few that matter stand out
   among the build's long lines. The rest is dimmed, never hidden. */
function logClass(line) {
  if (/^app-run:/.test(line)) return "lg-run";
  if (/\b(error|failed|FAILURE|fatal|Traceback|\*\* BUILD FAILED)/i.test(line)) return "lg-bad";
  if (/\bwarning\b/i.test(line)) return "lg-warn";
  if (/(BUILD SUCCEEDED|Launched application|App installed|BUILD SUCCESSFUL)/.test(line)) return "lg-ok";
  // A process name and a pid mark an app line among the build output.
  if (/\w+\[\d+:\d+\]/.test(line)) return "lg-app";
  if (/^\s|^(cd |\/usr\/bin\/|\/Applications\/Xcode)/.test(line)) return "lg-dim";
  return "";
}

function renderLogLines(lines) {
  return lines.map(l => {
    const cls = logClass(l);
    return `<span class="${cls}">${esc(l)}</span>`;
  }).join("\n");
}

function runTone(run) {
  if (run.phase === "failed" || run.phase === "abandoned") return "bad";
  if (run.phase === "running") return "ok";
  if (run.phase === "closed") return "idle";
  return "run";
}

/* The PR's title and branch are joined from the board's list rather than stored
   with the run, so a retitle shows. A closed PR has left the list. */
function pullByNumber(number) {
  if (!number) return null;
  const pulls = (STATE && STATE.pulls) || [];
  return pulls.find(p => String(p.number) === String(number)) || null;
}

function runTitle(run) {
  const hit = pullByNumber(run.pr);
  return hit ? hit.title : null;
}

/* A `pr-<N>` branch is a placeholder, filled from the PR instead. */
function runBranch(entry) {
  const stale = !entry.branch || entry.branch === "pr-" + entry.pr;
  if (!stale) return entry.branch;
  const hit = pullByNumber(entry.pr);
  return hit ? hit.branch : null;
}

function runnerAction(kind) {
  if (kind === "open") openRunner();
  else if (kind === "close") closeRunner();
  else if (kind === "palette") openPalette();
  else if (kind === "stop") stopRun();
  else if (kind === "trunk") {
    const ref = trunkRef();
    if (ref) startRun({ ref }, ref);
  } else if (kind === "start") {
    const run = appRuns().find(r => r.platform === RUNNER_DEV) || appRuns()[0];
    if (run && run.pr) choosePR(run.pr);
  } else if (kind === "pair" || kind === "pairagain") startPairing();
  else if (kind === "pairclose") closePairing();
}

/* Cleared on close, so a poll in flight for a closed dialog draws nothing. */
let PAIRING = null;
const PAIR_POLL_MS = 1000;
const PAIR_WAITING = new Set(["waiting", "pairing"]);

function pairStatus(text, tone) {
  const node = el("pair-status");
  node.textContent = text;
  node.className = `composenote${tone ? " " + tone : ""}`;
}

function showPairing(p) {
  const words = {
    waiting: "Waiting for the phone to scan the code.",
    pairing: "Found the phone. Pairing…",
  };
  const tone = p.state === "paired" ? "ok" : PAIR_WAITING.has(p.state) ? "" : "bad";
  pairStatus(words[p.state] || p.message || p.state, tone);
  el("pair-again").hidden = PAIR_WAITING.has(p.state);
  if (p.state === "paired") {
    // The phone connects over mDNS shortly after pairing, so read the list again then.
    fetchDevices();
    setTimeout(fetchDevices, 4000);
  }
}

async function startPairing() {
  closePairing(true);
  el("pairdim").hidden = false;
  el("pair-qr").innerHTML = "";
  el("pair-again").hidden = true;
  pairStatus("Drawing a code…");
  try {
    const res = await fetch(`${API}adb-pair`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ action: "start" }),
    });
    const body = await res.json().catch(() => ({}));
    if (!res.ok || !body.id) {
      pairStatus(body.error || `the board refused this (${res.status})`, "bad");
      el("pair-again").hidden = false;
      return;
    }
    // The server's own markup, drawn from a payload it made.
    el("pair-qr").innerHTML = body.svg;
    PAIRING = { id: body.id, timer: null };
    showPairing(body);
    pollPairing(body.id);
  } catch (err) {
    pairStatus(`the board could not start pairing: ${err}`, "bad");
    el("pair-again").hidden = false;
  }
}

function pollPairing(id) {
  if (!PAIRING || PAIRING.id !== id) return;
  PAIRING.timer = setTimeout(async () => {
    try {
      const res = await fetch(`${API}adb-pair?id=${encodeURIComponent(id)}`,
        { cache: "no-store" });
      const body = await res.json().catch(() => ({}));
      if (!PAIRING || PAIRING.id !== id) return;
      if (!res.ok) { pairStatus(body.error || `the board answered ${res.status}`, "bad"); return; }
      showPairing(body);
      if (PAIR_WAITING.has(body.state)) pollPairing(id);
    } catch (err) {
      if (PAIRING && PAIRING.id === id) pollPairing(id);
    }
  }, PAIR_POLL_MS);
}

// Leaving the dialog ends the wait on the server too.
function closePairing(keepOpen) {
  if (PAIRING) {
    clearTimeout(PAIRING.timer);
    const id = PAIRING.id;
    PAIRING = null;
    fetch(`${API}adb-pair`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ action: "cancel", id }),
    }).catch(() => {});
  }
  if (!keepOpen) el("pairdim").hidden = true;
}

function openRunner() {
  const runs = appRuns();
  if (!runs.length) return;
  if (!RUNNER_DEV || !runs.some(r => r.platform === RUNNER_DEV)) RUNNER_DEV = runs[0].platform;
  enterView(`runner=${RUNNER_DEV}`);
  el("runner").hidden = false;
  renderRunner(true);
  if (!FIXTURE) fetchDevices(true);
}
function closeRunner() {
  el("runner").hidden = true;
  leaveView("runner");
}

/* A redraw destroys any selection in the runner, so nothing is redrawn while one
   is held there, or when nothing changed. */
function selectionInsideRunner() {
  const sel = window.getSelection();
  if (!sel || sel.isCollapsed || !sel.rangeCount) return false;
  const node = sel.getRangeAt(0).commonAncestorContainer;
  const host = node.nodeType === 1 ? node : node.parentNode;
  return !!(host && host.closest && host.closest("#runner"));
}

let RUNNER_SIG = "";
// Which half of the log to show. The app half is the default once the build is on the device.
let LOG_VIEW = "app";
let LOG_FILTER = "";
let LOG_VIEW_PINNED = false;
let LOG_VIEW_RUN = null;

/* The view follows the run's phase until the reader picks one, which pins it. A
   new run unpins it. */
const BUILDING_PHASES = ["starting", "building", "installing"];

function followRunPhase(run) {
  const id = `${run.platform}:${run.since || ""}`;
  if (id !== LOG_VIEW_RUN) {
    LOG_VIEW_RUN = id;
    LOG_VIEW_PINNED = false;
  }
  if (LOG_VIEW_PINNED) return;
  // A finished run leaves the view as the reader has it.
  if (run.phase === "running") LOG_VIEW = "app";
  else if (BUILDING_PHASES.includes(run.phase)) LOG_VIEW = "build";
}

/* The shell's own diagnostics are the runner failing, not the app, so they are
   filed under Build. */
const RUNNER_DIAGNOSTIC = /^\S+\.sh: line \d+:/;

// `from` is where the board says the app's output starts, or `null` before then.
// The board tracks it as it reads the log, because the marking line soon falls out
// of the tail the page is sent.
function splitLog(lines, from) {
  if (from == null) return { build: lines, app: [] };
  const build = lines.slice(0, from);
  const app = [];
  for (const l of lines.slice(from)) {
    if (RUNNER_DIAGNOSTIC.test(l)) build.push(l);
    else app.push(l);
  }
  return { build, app };
}

/* Some device tools print a normal app exit as an error block, which would read as
   a crash. A finished run's log still holds it, so it is dropped here too. */
const TEARDOWN_HEAD = /com\.apple\.dt\.CoreDeviceError error 3/;
const TEARDOWN_TAIL = /com\.apple\.Mercury\.error error 1001|The connection was invalidated|XPCConnectionDescription = |^\s*-+\s*$|^\s*$/;

function dropTeardownNoise(lines) {
  let skip = false;
  return lines.filter(l => {
    if (TEARDOWN_HEAD.test(l)) { skip = true; return false; }
    if (skip && TEARDOWN_TAIL.test(l)) return false;
    skip = false;
    return true;
  });
}

function visibleLog(run) {
  // Split first, then denoise: `from` indexes the log as the board read it.
  const raw = splitLog(run.log || [], run.app_from);
  const parts = { build: dropTeardownNoise(raw.build), app: dropTeardownNoise(raw.app) };
  // An empty app half stays empty rather than repeating the build log.
  const wanted = LOG_VIEW === "build" ? parts.build : parts.app;
  if (!LOG_FILTER) return wanted;
  const needle = LOG_FILTER.toLowerCase();
  return wanted.filter(l => l.toLowerCase().includes(needle));
}

function emptyAppLogNote(lane) {
  return appRunLane(lane).empty_log_note || "The app has not written anything yet.";
}

/* A lane's label, with its id as a tag when another lane shares the label. Only
   the tabs need it: the grouped picker names what each option runs. */
function laneTabLabel(lane) {
  const label = runLabel(lane);
  const shared = appRunLanes().some(other => other.id !== lane && runLabel(other.id) === label);
  return { label, tag: shared ? lane : "" };
}

function renderRunner(force) {
  if (el("runner").hidden) return;
  if (!force && selectionInsideRunner()) return;
  const runs = appRuns();
  const run = runs.find(r => r.platform === RUNNER_DEV) || runs[0];
  if (!run) return;

  // Ahead of the signature, which reads `LOG_VIEW`, or a phase switch is skipped as unchanged.
  followRunPhase(run);

  el("rtabs").innerHTML = runs.map(r => `
    <button class="rtab" aria-selected="${r.platform === run.platform}"
            data-runner-dev="${esc(r.platform)}">
      <span class="dot ${runTone(r)}"></span>${esc(laneTabLabel(r.platform).label)}${laneTabLabel(r.platform).tag ? ` <span class="rtag">${esc(laneTabLabel(r.platform).tag)}</span>` : ""}
      ${r.pr ? `<span class="mono">#${esc(r.pr)}</span>` : ""}
    </button>`).join("");

  // Read the old log's position before the rebuild replaces it. Kept as a distance
  // from the bottom, because the bounded tail drops lines off the front.
  const prev = el("rlog");
  const stick = !prev || prev.scrollHeight - prev.scrollTop - prev.clientHeight <= LOG_STICK_SLACK;
  const keepFromBottom = prev ? prev.scrollHeight - prev.scrollTop : 0;

  // Unchanged means no redraw, which keeps the DOM and the reader's selection alive.
  const sig = JSON.stringify([run.platform, run.pr, run.sha, run.branch, run.phase, run.step, run.live,
    run.since, run.notes, run.history.length, run.log.length, run.log[run.log.length - 1] || "",
    LOG_VIEW, LOG_FILTER]);
  // Ahead of the signature: the device list changes on its own. Options are rebuilt
  // only when the set changed, so a poll never shuts an open dropdown.
  const devSel = el("rundevice");
  devSel.hidden = (DEVICES[run.platform] || []).length <= 1;
  const wanted = deviceOptions(run.platform);
  if (devSel.dataset.for !== run.platform || devSel.innerHTML !== wanted) {
    devSel.innerHTML = wanted;
    devSel.dataset.for = run.platform;
  }
  renderDeviceWarning(run.platform);
  if (!force && sig === RUNNER_SIG) return;
  RUNNER_SIG = sig;

  el("runnerstop").hidden = !run.live;
  el("runnerpair").hidden = !appRunLane(run.platform).pair;
  // A finished or failed run offers to start the same pull request again.
  const startB = el("runnerstart");
  startB.hidden = run.live || !run.pr;
  if (!startB.hidden) {
    startB.textContent = `Run #${run.pr} again`;
    startB.title = `Build #${run.pr} again and put it on ${runLabel(run.platform)}`;
  }
  // Hidden when the board has no trunk to name.
  const trunkB = el("runnertrunk");
  const trunk = trunkRef();
  trunkB.hidden = run.live || !trunk;
  if (!trunkB.hidden) {
    trunkB.textContent = `Run ${trunk}`;
    trunkB.title = `Build ${trunk} and put it on ${runLabel(run.platform)}`;
  }
  const shown = visibleLog(run);
  const branch = runBranch(run);
  const ref = branch ? `${branch}${run.sha ? "@" + run.sha : ""}` : "nothing recorded";
  const live = run.live ? "age-live" : "";
  el("runnerbody").innerHTML = `
    <div class="rmain">
      <div class="rhero">
        <div class="rk">${run.pr ? "PR #" + esc(run.pr) : "no PR recorded"} · on ${esc(runLabel(run.platform))}${run.device ? " (" + esc(run.device) + ")" : ""}</div>
        ${runTitle(run) ? `<div class="rtitle">${esc(runTitle(run))}</div>` : ""}
        <h3>${esc(run.step || "Nothing running")}</h3>
        <div class="rbr">${esc(ref)}${run.config ? " · " + esc(run.config) : ""}</div>
        <div class="rphase">
          <span class="dot ${runTone(run)}"></span>
          <b>${esc(run.phase)}</b>
          ${run.notes.length ? `<span style="color:var(--bad)">${esc(run.notes.join(" · "))}</span>` : ""}
          <span class="sp"></span>
          ${run.since ? `<span class="mono ${live}" data-since="${run.since}" data-short="1"></span>` : ""}
        </div>
        <div class="rbar"><i style="width:${runPct(run)}%"></i></div>
      </div>
      <div class="rlogwrap">
        <header><span class="t">${esc(runLabel(run.platform))} log</span>
          <button class="rbtn tiny" data-log-view="app" aria-selected="${LOG_VIEW === "app"}">App</button>
          <button class="rbtn tiny" data-log-view="build" aria-selected="${LOG_VIEW === "build"}">Build</button>
          <input class="logfilter" id="logfilter" placeholder="Filter…" value="${esc(LOG_FILTER)}">
          <span class="sp"></span>
          <span class="mono" style="font-size:11px;color:var(--faint)">${shown.length} of ${run.log.length}</span>
          ${run.log_path ? `<button class="rbtn tiny" data-copy="${esc(run.log_path)}" title="Copy the path of the full log file">Copy path</button>` : ""}</header>
        ${run.live ? "" : `<div class="logdone">This run has finished${run.since ? ` — its log stopped <span class="age-live" data-since="${run.since}" data-short="1"></span> ago` : ""}. Nothing more will appear here until the next run.</div>`}
        <pre class="rlog" id="rlog" tabindex="0">${shown.length ? renderLogLines(shown)
          : LOG_FILTER ? "Nothing matches that filter."
          : LOG_VIEW === "app" ? emptyAppLogNote(run.platform)
          : "Nothing here yet."}</pre>
      </div>
    </div>
    <div class="rside">
      <header>Recent on ${esc(runLabel(run.platform))}</header>
      ${run.history.length ? run.history.map(h => {
        const title = h.pr ? (pullByNumber(h.pr) || {}).title : null;
        const hbranch = runBranch(h);
        return `
        <div class="rhist">
          <span class="dot ${h.ok ? "ok" : "bad"}" style="margin-top:4px"></span>
          <div style="flex:1;min-width:0">
            <div style="overflow:hidden;text-overflow:ellipsis;white-space:nowrap"><span class="mono" style="color:var(--accent)">${h.pr ? "#" + esc(h.pr) : esc(h.sha || "—")}</span>${title ? " " + esc(title) : ""}</div>
            <div class="mono" style="color:var(--mut);margin-top:2px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap">${esc(hbranch || "")}${hbranch && h.sha ? "@" : ""}${h.sha && h.pr ? esc(h.sha) : ""}</div>
          </div>
          ${h.at ? `<span class="mono age-live" style="color:var(--faint);font-size:11px" data-since="${h.at}" data-short="1"></span>` : ""}
          ${h.pr ? `<button class="rbtn tiny" data-runner-pr="${esc(h.pr)}" title="Run #${esc(h.pr)} on ${esc(runLabel(run.platform))} again">Run</button>` : ""}
        </div>`;
      }).join("")
      : `<div class="rempty">Nothing has been run on this device yet. Use <b>Run a PR</b>${
           trunkRef() ? ` or <b>Run ${esc(trunkRef())}</b>` : ""}, or start the runner yourself and it will appear here.</div>`}
    </div>`;

  const log = el("rlog");
  if (log) {
    // Follow the tail only while the reader is already at it.
    if (stick) log.scrollTop = log.scrollHeight;
    else log.scrollTop = Math.max(0, log.scrollHeight - keepFromBottom);
  }
  tickAges();
}

// Real listeners, because the Content-Security-Policy refuses inline ones.
el("pq").addEventListener("input", () => { PAL_ACTIVE = 0; renderPalette(); });

// Delegated, because the filter box is rebuilt with the panel.
document.addEventListener("input", ev => {
  if (ev.target && ev.target.id === "mqq") { renderMergeQueue(); return; }
  if (ev.target && ev.target.id === "rq") { renderReviewTab(); return; }
  if (ev.target && ev.target.id === "prq") { PULL_SHOW.q = ev.target.value; refilterPulls(true); return; }
  if (ev.target && ev.target.id === "iq") { renderIssues(); return; }
  if (ev.target && ev.target.id === "wq") { renderWork(); return; }
  if (ev.target && ev.target.id === "trash-q") { renderTrash(); return; }
  if (ev.target && ev.target.id === "rundevice") {
    const lane = ev.target.dataset.for || RUNNER_DEV;
    RUN_DEVICE[lane] = ev.target.value;
    rememberDevice(lane, ev.target.value);
    return;
  }
  if (ev.target && ev.target.id === "logfilter") {
    LOG_FILTER = ev.target.value;
    renderRunner(true);
    // The rebuild replaces the box, so focus and caret are put back.
    const box = el("logfilter");
    if (box) { box.focus(); box.setSelectionRange(box.value.length, box.value.length); }
  }
});
// The views that cover the board, innermost first, each with the element that shows it.
// The machine drawer opens from the status bar, over the full-window views but under the palette.
const FRONT_VIEWS = [["issueask", "issuedlg"], ["compose", "compose"], ["category", "catdim"], ["trash", "trashdim"], ["review", "reviewdim"],
  ["palette", "palette"], ["machine", "panel-machine"], ["settings", "settings"], ["runner", "runner"], ["issue", "issueview"], ["prview", "prview"]];

/* The name of the view in front, or null when only the board shows. */
function frontView() {
  if (QUICK_ASK) return "ask-popup";
  const open = FRONT_VIEWS.find(([, id]) => !el(id).hidden);
  return open ? open[0] : null;
}

/* Puts the caret in the open card's session, unless a field already has it or a dialog is open. */
function focusSession() {
  if (frontView() !== "prview" || PR_TAB !== "session" || !el("askdim").hidden || !el("pairdim").hidden) return;
  const active = document.activeElement;
  if (isTyping(active) || (active && active.tagName === "SELECT")) return;
  // Focusing a text box drops the page's selection, which the reader may be about to copy.
  if (String(window.getSelection() || "")) return;
  if (ASK_TAB) { ASK_TAB.field.focus(); return; }
  if (agentViewLive()) { focusComposer(); return; }
  // `focusTerminal` refuses while a button holds the focus.
  if (TERM && active) active.blur();
  focusTerminal();
}

/* Closes the view in front, never the board. Escape also shuts the accounts list and the
   side questions, and with nothing else to close it stops a busy agent's turn. */
function closeInnermostView(escape) {
  const front = frontView();
  // The list opens from the status bar, in front of the full-window views but under the rest.
  if (escape && ACCOUNT_OPEN && (!front || ["settings", "runner", "issue", "prview"].includes(front))) {
    closeAccounts();
    return;
  }
  const close = {
    "ask-popup": closeQuickAsk, issueask: closeIssueAsk, compose: () => todoAction("close"), trash: () => todoAction("trashclose"),
    category: closeCategory, review: closeReview, palette: closePalette, settings: closeSettings,
    runner: closeRunner, issue: closeIssue, prview: escape ? null : closePRView, machine: () => showMachine(false),
  }[front];
  if (close) close();
  else if (escape && front === "prview" && asideClose()) return;
  else if (escape && agentViewLive()) agentAct("interrupt");
}

// The row stays in sight over every view but Settings, and a sheet covers it. Option also
// types characters in a text field.
function boardTabKey(ev) {
  if (ev.defaultPrevented || ev.isComposing || ev.keyCode === 229 || isTyping(ev.target)
      || ev.target?.tagName === "SELECT" || !el("pairdim").hidden || el("deck").hidden) return false;
  const front = frontView();
  if (front && !["runner", "issue", "prview"].includes(front)) return false;
  if (ev.key === "Alt" && !ev.ctrlKey && !ev.metaKey && !ev.shiftKey) {
    showBoardKeys(true);
    return false;
  }
  if (!ev.altKey && !ev.metaKey && !ev.ctrlKey && !/^F\d+$/.test(ev.key)) return false;
  const hit = boardTabShortcuts().find(({ id }) => id && shortcutIs(id, ev));
  if (!hit || !boardKeyAvailable(hit.id)) return false;
  ev.preventDefault();
  if (!ev.repeat) hit.tab.click();
  return true;
}

document.addEventListener("keyup", ev => {
  if (ev.key === "Alt") showBoardKeys(false);
});
window.addEventListener("blur", () => showBoardKeys(false));

document.addEventListener("keydown", ev => {
  if (ev.key === "Escape" && (closeViewMenu() || closeArtifactMenu() || closeRelatedFiles() || leaveUpdate() || closeRepoMenu())) return;
  if (ev.key === "Escape" && ev.target && (ev.target.id === "mqq" || ev.target.id === "rq") && ev.target.value) {
    ev.target.value = "";
    renderMergeQueue();
    return;
  }
  // Escape that ends an IME composition only drops its text. Safari marks it by the key code alone.
  if (ev.key === "Escape" && !ev.isComposing && ev.keyCode !== 229 && ev.target && ev.target.id === "trash-q" && ev.target.value) {
    ev.preventDefault();
    ev.target.value = "";
    renderTrash();
    return;
  }
  if (workKey(ev) || textKey(ev) || issueKey(ev) || pullsKey(ev) || threadKey(ev) || commitsKey(ev)) {
    ev.preventDefault();
    return;
  }
  if ((ev.metaKey || ev.ctrlKey) && ev.key.toLowerCase() === "a" && !el("runner").hidden) {
    const log = el("rlog");
    const within = log && (log === document.activeElement || log.contains(ev.target) ||
      (window.getSelection().anchorNode && log.contains(window.getSelection().anchorNode)));
    if (within) {
      ev.preventDefault();
      const range = document.createRange();
      range.selectNodeContents(log);
      const sel = window.getSelection();
      sel.removeAllRanges();
      sel.addRange(range);
      return;
    }
  }
  // Before the board's own keys, because a sheet's keys may share them.
  if (!el("compose").hidden && (shortcutIs("start", ev) || shortcutIs("save", ev))) {
    ev.preventDefault();
    todoAction(shortcutIs("save", ev) ? "add" : "addstart");
    return;
  }
  if (shortcutIs("runpr", ev) && !el("runner").hidden) {
    ev.preventDefault();
    openPalette();
    return;
  }
  if (shortcutIs("ask", ev)) {
    ev.preventDefault();
    openQuickAsk();
    return;
  }
  if (shortcutIs("aside", ev) && frontView() === "prview" && asideToggle()) {
    ev.preventDefault();
    return;
  }
  // Compose works from any view: a thought is often caught while looking at
  // something else. The default is refused, since a browser would open a window.
  if (shortcutIs("new", ev)) {
    ev.preventDefault();
    if (el("compose").hidden) openCompose();
    return;
  }
  if (shortcutIs("settings", ev)) {
    ev.preventDefault();
    openSettings();
    return;
  }
  if (boardTabKey(ev)) return;
  // Undo takes back a removal, only on the deck and never while typing. Claimed even
  // with nothing to undo, or the app's Undo menu reaches a text box already left.
  if (shortcutIs("undo", ev, true)
      && el("prview").hidden && el("issueview").hidden && el("runner").hidden && el("compose").hidden && el("settings").hidden
      && !isTyping(ev.target)) {
    ev.preventDefault();
    if (shortcutIs("undo", ev) && PENDING_DISMISS.size) undoLastDismiss();
    return;
  }
  // Close shuts the innermost open view. On ⌘ alone by default: Ctrl-W deletes a
  // word in a readline prompt, inside the very terminals the board drives.
  if (shortcutIs("close", ev)) {
    ev.preventDefault();
    closeInnermostView();
    return;
  }
  // An Escape that cancels an IME composition belongs to the text field. Safari marks it
  // only by its key code, 229.
  if (ev.key === "Escape" && !ev.isComposing && ev.keyCode !== 229) {
    if (refCardEscape()) return;
    if (tabCardEscape()) return;
    if (settingsEscape()) return;
    if (reviewEscape()) return;
    if (agentLeaveField(ev.target)) return;
    closeInnermostView(true);
    return;
  }
  if (el("palette").hidden) return;
  const rows = palettePRs();
  if (ev.key === "ArrowDown" || ev.key === "ArrowUp") {
    ev.preventDefault();
    PAL_ACTIVE = Math.max(0, Math.min(rows.length - 1, PAL_ACTIVE + (ev.key === "ArrowDown" ? 1 : -1)));
    renderPalette();
  } else if (ev.key === "Enter" && rows[PAL_ACTIVE]) {
    choosePR(rows[PAL_ACTIVE].number);
  }
});
