"use strict";

// ---------------------------------------------------------------------------
// Render + poll
// ---------------------------------------------------------------------------
/* --- app runner ---------------------------------------------------------
   Device-first: one tab per device, and the selected device gets the whole
   screen. The log is the reason this is a cover view rather than a panel, so
   it is what the layout spends its height on.

   Progress is deliberately phase-based, not a percentage: the run scripts
   report which step they are in, and inventing a percentage from that would be
   a number the board made up. */
const RUN_PHASES = ["starting", "building", "installing", "running"];
// How near the bottom still counts as being at it. A few pixels of slack,
// because a wrapped last line rarely lands exactly on the boundary.
const LOG_STICK_SLACK = 24;
let RUNNER_DEV = null;
let PAL_ACTIVE = 0;

function appRuns() {
  const panel = STATE && STATE.panels && STATE.panels.appruns;
  if (!panel || !panel.data || !Array.isArray(panel.data.runs)) return [];
  return panel.data.runs;
}

function runLabel(platform) {
  const labels = (STATE && STATE.appRunLabels) || {};
  return labels[platform] || platform;
}

function runPct(run) {
  if (run.phase === "running") return 100;
  const i = RUN_PHASES.indexOf(run.phase);
  return i < 0 ? 0 : Math.round(((i + 1) / (RUN_PHASES.length + 1)) * 100);
}

/* The build tools emit one enormous line per compiled file — full absolute
   paths, every source in the module — and a raw dump of that buries the handful
   of lines a reader is looking for. Each line is classed instead: what the run
   itself said, what failed, what warned, and the rest, which is dimmed rather
   than hidden so nothing is lost. */
function logClass(line) {
  if (/^app-run:/.test(line)) return "lg-run";
  if (/\b(error|failed|FAILURE|fatal|Traceback|\*\* BUILD FAILED)/i.test(line)) return "lg-bad";
  if (/\bwarning\b/i.test(line)) return "lg-warn";
  if (/(BUILD SUCCEEDED|Launched application|App installed|BUILD SUCCESSFUL)/.test(line)) return "lg-ok";
  // An app log line carries the process name and a pid, which is what tells it
  // apart from the build output around it.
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

/* The number alone does not say what is on the device. The PR list the board
   already holds carries the title and branch, so they are joined here rather
   than recorded a second time in the run status, which would go stale the
   moment a PR is retitled. A closed PR has left that list, so the join can
   come up empty — the row then stands on what the run itself recorded. */
function pullByNumber(number) {
  if (!number) return null;
  const pulls = (STATE && STATE.pulls) || [];
  return pulls.find(p => String(p.number) === String(number)) || null;
}

function runTitle(run) {
  const hit = pullByNumber(run.pr);
  return hit ? hit.title : null;
}

/* Runs recorded before the branch fixup existed hold a `pr-<N>` placeholder
   where the branch belongs; treat it as absent and let the PR join fill it. */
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

/* The pairing on screen: its id, and the timer polling it. Cleared on close, so
   a poll still in flight for a closed dialog draws nothing. */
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
    // The phone connects itself over mDNS a moment after pairing, so the list
    // is read now and again once that has had time to happen.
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
    const res = await fetch("/api/adb-pair", {
      method: "POST",
      headers: { "Content-Type": "application/json", "X-Board-Token": TOKEN },
      body: JSON.stringify({ action: "start" }),
    });
    const body = await res.json().catch(() => ({}));
    if (!res.ok || !body.id) {
      pairStatus(body.error || `the board refused this (${res.status})`, "bad");
      el("pair-again").hidden = false;
      return;
    }
    // Drawn by `qrencode` on the server from a payload the server made, so this
    // is the board's own markup rather than anything a person typed.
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
      const res = await fetch(`/api/adb-pair?id=${encodeURIComponent(id)}`,
        { headers: { "X-Board-Token": TOKEN }, cache: "no-store" });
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

// Leaving the dialog stops the wait on the server too, so a code nobody can see
// any more is not left open for the full two minutes.
function closePairing(keepOpen) {
  if (PAIRING) {
    clearTimeout(PAIRING.timer);
    const id = PAIRING.id;
    PAIRING = null;
    fetch("/api/adb-pair", {
      method: "POST",
      headers: { "Content-Type": "application/json", "X-Board-Token": TOKEN },
      body: JSON.stringify({ action: "cancel", id }),
    }).catch(() => {});
  }
  if (!keepOpen) el("pairdim").hidden = true;
}

function openRunner() {
  const runs = appRuns();
  if (!runs.length) return;
  if (!RUNNER_DEV || !runs.some(r => r.platform === RUNNER_DEV)) RUNNER_DEV = runs[0].platform;
  // Where Close goes back to, captured before anything below replaces the hash.
  // Only a real other view counts: opening the runner from the runner (a reload
  // on its own hash) must not record itself as somewhere to return to.
  const from = location.hash.replace(/^#/, "");
  RUNNER_RETURN = from && !RUNNER_HASH.test(from) ? from : null;
  // Stand the session view down first. Both are full-cover siblings and this one
  // is later in the document, so it paints over the runner: opening the runner
  // from a session put it *behind* the screen the button was on, and it only
  // appeared once that screen was closed. Through `closePRView` rather than by
  // hiding it, so its terminal stream is closed too — otherwise a pty stays
  // attached to a session nobody is looking at until the idle sweep notices.
  // Returning re-opens it exactly as a reload on that hash would.
  if (!el("prview").hidden) closePRView();
  el("runner").hidden = false;
  setViewHash(`runner=${RUNNER_DEV}`);
  renderRunner(true);
  fetchDevices(true);
}
function closeRunner() {
  el("runner").hidden = true;
  // Back to whatever it was opened over — a pull request, a work session, or the
  // board. `RUNNER_FROM_PR` is the older, narrower version of this and still
  // covers the run-started-from-a-pull-request path, where the runner is never
  // opened at all and the pull request's own window stays up.
  if (RUNNER_RETURN) { const h = RUNNER_RETURN; RUNNER_RETURN = null; openViewForHash(h); }
  else if (RUNNER_FROM_PR) { const pr = RUNNER_FROM_PR; RUNNER_FROM_PR = null; openPRView(pr); }
  else setViewHash(!el("prview").hidden && PRVIEW ? `pr=${PRVIEW}` : "");
}

/* A redraw replaces the runner's markup, which destroys any selection inside it
   — so a poll landing mid-drag pulls the text out from under the reader, which
   is what makes selecting anything here feel broken. Two guards: nothing is
   redrawn while a selection is held inside the runner, and nothing is redrawn
   when the content has not changed, which is most polls. */
function selectionInsideRunner() {
  const sel = window.getSelection();
  if (!sel || sel.isCollapsed || !sel.rangeCount) return false;
  const node = sel.getRangeAt(0).commonAncestorContainer;
  const host = node.nodeType === 1 ? node : node.parentNode;
  return !!(host && host.closest && host.closest("#runner"));
}

let RUNNER_SIG = "";
// Which half of the log to show. A build buries the app's own output under
// thousands of compiler lines, and once a build is on the phone the app is the
// half worth reading — so that is the default, falling back to the build when
// the app has not started talking yet.
let LOG_VIEW = "app";
let LOG_FILTER = "";
let LOG_VIEW_PINNED = false;
let LOG_VIEW_RUN = null;

/* A reader watching a run wants the build while it builds and the app once it is
   up, and switching by hand at exactly the right moment is the sort of chore the
   board exists to remove. So the view follows the phase on its own — until the
   reader picks a view, which pins it. A different run un-pins, so the next build
   is followed again rather than being stuck on whatever was last chosen. */
const BUILDING_PHASES = ["starting", "building", "installing"];

function followRunPhase(run) {
  const id = `${run.platform}:${run.since || ""}`;
  if (id !== LOG_VIEW_RUN) {
    LOG_VIEW_RUN = id;
    LOG_VIEW_PINNED = false;
  }
  if (LOG_VIEW_PINNED) return;
  // Any terminal phase leaves the view alone: the run is over, so there is no
  // longer a "current" half to follow and the reader keeps whatever they have.
  if (run.phase === "running") LOG_VIEW = "app";
  else if (BUILDING_PHASES.includes(run.phase)) LOG_VIEW = "build";
}

/* The run marks where the build ended and the app began. Splitting on that is
   what makes "show me the app log" possible at all: the two are one stream. */

/* bash prefixes its own diagnostics with the script's path and a line number.
   Those are the runner failing, never the app talking, so they are filed under
   Build with the rest of the runner's output instead of sitting in the App log
   where they read as something the app did. Nothing is dropped — the App view
   is simply not where a shell parse error belongs. */
const RUNNER_DIAGNOSTIC = /^\S*app-run\.sh: line \d+:/;

// `from` is where the board says the app's own output starts, and `null` means
// the runner has not got there yet. It is not searched for here any more: the
// line that marks it is printed once, near the top, and the page is handed only
// the last few hundred lines — so an app that had written more than that pushed
// it out, the search found nothing, the whole tail was classed as build, and the
// App view reported that the app had written nothing while its output scrolled
// past in the other view. The board tracks the boundary as it reads the log, so
// it still knows once the line itself is long gone.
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

/* `devicectl` narrates its own teardown as an error: a normally-quitting app
   drops the console XPC connection, and the block it prints for that classes as
   a failure, so a clean shutdown reads as a crash. `app-run.sh` drops the block
   as it writes, but a log written before it did still holds one, and a finished
   run's file never changes again — so the same block is dropped on the way to
   the screen too. Kept in step with the awk filter in `app-run.sh`. */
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
  // Split first, then denoise each half. The boundary is an index into the log
  // as the board read it, and dropping lines ahead of time would shift it.
  const raw = splitLog(run.log || [], run.app_from);
  const parts = { build: dropTeardownNoise(raw.build), app: dropTeardownNoise(raw.app) };
  // Falling back to the build log when the app half is empty made both buttons
  // render the same thing, which reads as neither of them working. An empty app
  // half is a real answer and says so instead.
  const wanted = LOG_VIEW === "build" ? parts.build : parts.app;
  if (!LOG_FILTER) return wanted;
  const needle = LOG_FILTER.toLowerCase();
  return wanted.filter(l => l.toLowerCase().includes(needle));
}

/* An empty app log means something different on each platform, so one shared
   sentence is wrong on whichever tab it was not written for. */
function emptyAppLogNote(platform) {
  if (platform.startsWith("ios")) {
    return "The app has not written anything yet.\n\nOn a simulator both the app's stdout and its Logger (os_log) output arrive here. On the iPhone only stdout arrives, because the console the phone relays carries nothing else — so a phone run stays sparse even when the app is running normally, and a quiet log says nothing about whether it is working.\n\nTo read the app's own logging, pick a simulator in the device menu and run it again.";
  }
  if (platform === "android") {
    return "The app has not written anything yet.\n\nThe whole logcat for the app's process arrives here, so this fills up as soon as the app logs anything.";
  }
  if (platform === "mac") {
    return "The desktop app has not written anything yet.\n\nIts unified log (os_log) arrives here. Its stdout does not, because macOS keeps that for an app started with `open`, so a quiet log says nothing about whether it is working.";
  }
  return "The app has not written anything yet.";
}

/* Lanes whose one target is the machine itself, so a picker would offer a
   single choice that is never a choice. */
const PICKERLESS_LANES = new Set(["mac"]);

/* A lane's label, and the short tag that tells it apart when another lane
   shares the label. The two Mac lanes are both "Mac", which is right in the
   grouped picker, where each option names what it runs; on a tab the label
   stands alone, so it carries its device's tag. */
function laneTabLabel(lane) {
  const label = runLabel(lane);
  const shared = deviceLanes().some(other => other !== lane && runLabel(other) === label);
  const tag = ((DEVICES[lane] || [])[0] || {}).tag || "";
  return { label, tag: shared ? tag : "" };
}

function renderRunner(force) {
  if (el("runner").hidden) return;
  if (!force && selectionInsideRunner()) return;
  const runs = appRuns();
  const run = runs.find(r => r.platform === RUNNER_DEV) || runs[0];
  if (!run) return;

  // Before the signature below, which reads LOG_VIEW: a phase-driven switch has
  // to be part of the identity or the redraw it needs is skipped as unchanged.
  followRunPhase(run);

  el("rtabs").innerHTML = runs.map(r => `
    <button class="rtab" aria-selected="${r.platform === run.platform}"
            data-runner-dev="${esc(r.platform)}">
      <span class="dot ${runTone(r)}"></span>${esc(laneTabLabel(r.platform).label)}${laneTabLabel(r.platform).tag ? ` <span class="rtag">${esc(laneTabLabel(r.platform).tag)}</span>` : ""}
      ${r.pr ? `<span class="mono" style="opacity:.7">#${esc(r.pr)}</span>` : ""}
    </button>`).join("");

  // Read the outgoing log's position before the rebuild: `renderRunner` replaces
  // the element, so there is nothing to ask afterwards.
  //
  // The position is kept as a distance from the *bottom*, never as a scrollTop.
  // The log is a bounded tail, so a poll both appends lines and drops them off
  // the front: an offset measured from the top then points at different text
  // every time the buffer is full, which is the jumping. Measured from the
  // bottom, appended lines move nothing the reader is looking at.
  const prev = el("rlog");
  const stick = !prev || prev.scrollHeight - prev.scrollTop - prev.clientHeight <= LOG_STICK_SLACK;
  const keepFromBottom = prev ? prev.scrollHeight - prev.scrollTop : 0;

  // Cheap identity for everything the panel draws. Unchanged means nothing to
  // redraw, which keeps the DOM — and anything the reader is doing to it — alive.
  const sig = JSON.stringify([run.platform, run.pr, run.sha, run.branch, run.phase, run.step, run.live,
    run.since, run.notes, run.history.length, run.log.length, run.log[run.log.length - 1] || "",
    LOG_VIEW, LOG_FILTER]);
  // Ahead of the signature: the device list changes on its own, and neither the
  // picker nor the warning touches the log a reader may be selecting in. Options
  // are rebuilt only when the set changed, so a poll never yanks an open
  // dropdown out from under the person choosing.
  const devSel = el("rundevice");
  devSel.hidden = PICKERLESS_LANES.has(run.platform);
  const wanted = deviceOptions(run.platform);
  if (devSel.dataset.for !== run.platform || devSel.innerHTML !== wanted) {
    devSel.innerHTML = wanted;
    devSel.dataset.for = run.platform;
  }
  renderDeviceWarning(run.platform);
  if (!force && sig === RUNNER_SIG) return;
  RUNNER_SIG = sig;

  el("runnerstop").hidden = !run.live;
  el("runnerpair").hidden = run.platform !== "android";
  // The slot remembers which pull request it last held, so a finished or
  // failed run offers to start that one again — the palette is only needed to
  // run something different.
  const startB = el("runnerstart");
  startB.hidden = run.live || !run.pr;
  if (!startB.hidden) {
    startB.textContent = `Run #${run.pr} again`;
    startB.title = `Build #${run.pr} again and put it on ${runLabel(run.platform)}`;
  }
  // Named from the board's own trunk rather than a literal, and hidden outright
  // when it has no name to use: a button that cannot say what it would build is
  // worse than no button.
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
           trunkRef() ? ` or <b>Run ${esc(trunkRef())}</b>` : ""}, or run
         <span class="mono">/ios-run</span> / <span class="mono">/android-run</span> and it will appear here.</div>`}
    </div>`;

  const log = el("rlog");
  if (log) {
    // Following the tail is only wanted while the reader is already at it.
    // Scrolling up is a deliberate act — yanking them back to the bottom on the
    // next poll makes the log unreadable while anything is still writing to it.
    if (stick) log.scrollTop = log.scrollHeight;
    else log.scrollTop = Math.max(0, log.scrollHeight - keepFromBottom);
  }
  tickAges();
}

// Real listeners rather than inline attributes, for the same IIFE reason as the
// click delegation above. Registered once at load, not per render, so a redraw
// of the results never stacks a second one.
el("pq").addEventListener("input", () => { PAL_ACTIVE = 0; renderPalette(); });

// The filter box is rebuilt with the panel, so the handler is delegated rather
// than bound to an element that will not be the same one next poll.
document.addEventListener("input", ev => {
  // The queue's search box is static markup, so unlike the runner's filter it
  // survives the re-render and keeps its own focus — narrowing is enough.
  if (ev.target && ev.target.id === "mqq") { renderMergeQueue(); return; }
  if (ev.target && ev.target.id === "rundevice") {
    const lane = ev.target.dataset.for || RUNNER_DEV;
    RUN_DEVICE[lane] = ev.target.value;
    rememberDevice(lane, ev.target.value);
    return;
  }
  if (ev.target && ev.target.id === "pv-device") {
    ev.target.dataset.picked = "1";
    return;
  }
  if (ev.target && ev.target.id === "boardmodel") {
    setBoardModel(ev.target.value);
    return;
  }
  if (ev.target && ev.target.id === "boardlanes") {
    setBoardLanes(ev.target.value);
    return;
  }
  const pick = ev.target && ev.target.closest && ev.target.closest("[data-lane-pick]");
  if (pick && LANE_PENDING) {
    const lane = Number(pick.dataset.lanePick);
    if (pick.checked) LANE_PENDING.lanes.add(lane); else LANE_PENDING.lanes.delete(lane);
    const n = LANE_PENDING.lanes.size;
    el("lane-apply").textContent = n ? `Stop ${n} and apply` : "Apply, stopping nothing";
    return;
  }
  if (ev.target && ev.target.id === "logfilter") {
    LOG_FILTER = ev.target.value;
    renderRunner(true);
    // The rebuild replaces the box, so focus and caret have to be put back or
    // typing a second character goes nowhere.
    const box = el("logfilter");
    if (box) { box.focus(); box.setSelectionRange(box.value.length, box.value.length); }
  }
});
document.addEventListener("keydown", ev => {
  // Escape in the queue's search box clears it, the way search boxes do.
  if (ev.key === "Escape" && ev.target && ev.target.id === "mqq" && ev.target.value) {
    ev.target.value = "";
    renderMergeQueue();
    return;
  }
  // Select-all inside the log means the log, not the entire page around it.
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
  if ((ev.metaKey || ev.ctrlKey) && ev.key.toLowerCase() === "k" && !el("runner").hidden) {
    ev.preventDefault();
    openPalette();
    return;
  }
  // Ask, from anywhere the runner's palette does not already own the key.
  if ((ev.metaKey || ev.ctrlKey) && ev.key.toLowerCase() === "k" && !ev.shiftKey && !ev.altKey) {
    ev.preventDefault();
    openAsk(false);
    return;
  }
  // Compose, from anywhere. Unlike ⌘K in the runner this is not gated on a view, because the
  // thing it writes is not about whatever is on screen — the whole point is
  // catching a thought while looking at something else. The native shell binds
  // no ⌘N, so nothing upstream swallows it, but the default is still refused:
  // in a browser it would open a window over the board.
  if ((ev.metaKey || ev.ctrlKey) && ev.key.toLowerCase() === "n" && !ev.shiftKey && !ev.altKey) {
    ev.preventDefault();
    if (el("compose").hidden) todoAction("open");
    return;
  }
  // ⌘Z takes back a removal, for as long as its grace lasts. Only on the deck:
  // inside a session the keystroke belongs to whatever is running there, and
  // undoing a card from on top of a terminal would be acting on something the
  // reader cannot even see. Left alone entirely while typing, so it still means
  // undo in a text box. Claimed even with nothing to take back, and ⇧⌘Z with it,
  // or the app's Undo menu reaches into a text box the reader has already left.
  if (ev.metaKey && !ev.ctrlKey && !ev.altKey
      && ev.key.toLowerCase() === "z"
      && el("prview").hidden && el("runner").hidden && el("compose").hidden
      && !isTyping(ev.target)) {
    ev.preventDefault();
    if (!ev.shiftKey && PENDING_DISMISS.size) undoLastDismiss();
    return;
  }
  // ⌘W closes what is open, the way it closes a window everywhere else on a
  // Mac. Innermost first, so it always means the thing in front.
  //
  // Meta only, unlike the shortcuts above which take either modifier: Ctrl-W is
  // delete-word-backwards in every readline prompt, so claiming it here would
  // break editing inside the very terminals this board exists to drive.
  //
  // The board itself is not in the chain and needs no guard to stay out of it:
  // once the deck is what is showing there is nothing left to close, so the key
  // does nothing. The native shell binds no ⌘W either — it has no Close item at
  // all — so nothing upstream swallows this or shuts the window behind it.
  if (ev.metaKey && !ev.ctrlKey && !ev.altKey && ev.key.toLowerCase() === "w") {
    ev.preventDefault();
    if (!el("compose").hidden) todoAction("close");
    else if (!el("trashdim").hidden) todoAction("trashclose");
    else if (!el("palette").hidden) closePalette();
    else if (!el("runner").hidden) closeRunner();
    else if (!el("prview").hidden) closePRView();
    return;
  }
  if (ev.key === "Escape") {
    // Innermost first: the compose card sits over everything, so it is what
    // Escape means while it is up.
    if (!el("compose").hidden) todoAction("close");
    else if (!el("trashdim").hidden) todoAction("trashclose");
    else if (!el("palette").hidden) closePalette();
    else if (!el("runner").hidden) closeRunner();
    else if (ACCOUNT_OPEN) closeAccounts();
    return;
  }
  // ⌘Enter submits from inside the box, which is where the cursor already is —
  // reaching for the mouse to start work you have just finished describing is
  // the one gesture this overlay exists to remove.
  if (!el("compose").hidden && (ev.metaKey || ev.ctrlKey) && ev.key === "Enter") {
    ev.preventDefault();
    todoAction(ev.shiftKey ? "add" : "addstart");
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

/* Stops the build and the attached log together: the runner owns a process
   group, so the whole thing goes. Offered only while something is actually
   running, because a Stop that does nothing is worse than no Stop. */
