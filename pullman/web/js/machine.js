"use strict";

// ---------------------------------------------------------------------------
// Machine: its CPU and memory, the lanes, who waits for one, and the devices in use.
// ---------------------------------------------------------------------------
/* A build's name in plain words, from its label or its command line: what it builds, then
   whether it builds, tests or checks. A label no rule knows is shown as it is written. */
function buildName(text) {
  const written = String(text || "").trim();
  if (!written) return "Build";
  if (/target\/(debug|release)\/deps\//.test(written)) return "Rust tests";
  // Without the folders, whose names say nothing about the build.
  const s = written.replace(/\S*\//g, "");
  const has = re => re.test(s);
  if (has(/\b(pytest|unittest)\b/)) return "Python tests";
  if (has(/clippy/)) return "Rust lint";
  if (has(/llvm-cov/)) return "Rust coverage";
  if (has(/gradle/i)) {
    const kind = has(/android|assemble|debug|release/i) ? "Android" : "Gradle";
    if (has(/\b(lint|detekt|ktlint)/i)) return `${kind} lint`;
    return `${kind} ${has(/test/i) && !has(/\b(compile|assemble|install|bundle)/i) ? "tests" : "build"}`;
  }
  if (has(/\b(cargo|rust|rustc)\b/)) {
    return has(/coverage/) ? "Rust coverage" : has(/\b(tests?|nextest|bench(es)?)\b/) ? "Rust tests" : "Rust build";
  }
  if (has(/\bios\b/i)) return has(/\btests?\b/i) ? "iOS tests" : "iOS build";
  if (has(/xcodebuild/)) return has(/\btest/) ? "Xcode tests" : "Xcode build";
  if (has(/swiftc|swift-frontend|\bswift build/)) return "Swift build";
  if (has(/kotlinc|KotlinCompile/)) return "Kotlin build";
  if (has(/\b(vitest|jest)\b/)) return "Web tests";
  if (has(/\beslint\b/)) return "Web lint";
  if (has(/\b(vite|webpack|esbuild)\b/)) return "Web build";
  // Only the first letter, since the rest can hold names written in their own case.
  return written.charAt(0).toUpperCase() + written.slice(1);
}

// Whether `path` is a checkout of this page's repo. A host's pools hold every repo's builds.
function inThisRepo(path) {
  if (!path || !HOST_MACHINE || !STATE) return true;
  const root = (STATE.project || {}).root;
  return (STATE.worktrees || []).some(t => t.path === path) || (!!root && `${path}/`.startsWith(`${root}/`));
}

/* Whose work a lane, a ticket or a process is: its pull request's title and number, else the
   branch, else the worktree, with the repo when it is another one. `key` is the same for all
   the work of one branch. */
function workOf(record) {
  const tree = record.worktree || "";
  const here = inThisRepo(tree);
  const branch = record.branch || branchAt(tree);
  const pr = here && branch ? ((STATE && STATE.branch_prs) || {})[branch] : null;
  const name = here ? branch || shortPath(tree) : laneOrigin(tree);
  return { key: here && branch ? `branch:${branch}` : tree ? `tree:${tree}` : `pid:${record.pid}`, pr: pr || null,
    title: pr ? pr.title : name, known: !!name };
}

/* Work's title, cut short where it must be, and its pull request number, which never is. */
function workTitle(work, fallback = "No branch recorded") {
  const title = work.title || fallback;
  return `<span class="mwork"><span class="tx" title="${esc(title)}">${esc(title)}</span>${work.pr
    ? extLink(work.pr.url, `class="num"`, `#${esc(work.pr.number)}`) : ""}</span>`;
}

// The bar runs against this label's typical hold, or the pool's budget when its
// history is too short or too spread to name one.
function laneProgress(lane, data, typical) {
  const budget = data.long_hold_seconds || 1800;
  const age = lane.since == null ? null : now() - lane.since;
  const recorded = typical && typical.median > 0 ? typical : null;
  // `broad` samples are too spread for a middle, so only their range is stated.
  const known = recorded && !recorded.broad ? recorded : null;
  const against = known ? known.median : budget;
  const pct = age == null ? 0 : Math.min(100, (age / against) * 100);
  let note;
  if (!recorded) {
    note = "";
  } else if (!known) {
    note = `usually ${fmtShort(recorded.low)} to ${fmtShort(recorded.high)}`;
  } else if (age != null && age > known.median) {
    note = `${fmtShort(age - known.median)} longer than usual`;
  } else {
    note = `usually about ${fmtShort(known.median)}`;
  }
  const holds = recorded
    ? `the last ${recorded.count} hold${recorded.count === 1 ? "" : "s"} of this label`
    : "";
  let title;
  if (!recorded) {
    title = `no recorded history for this label, so the bar runs against the pool's `
      + `${fmtShort(budget)} mark`;
  } else if (!known) {
    title = `${holds} ran ${fmtShort(recorded.low)} to ${fmtShort(recorded.high)}, too far apart `
      + `for a middle to mean anything, so the bar runs against the pool's ${fmtShort(budget)} mark `
      + `instead. A spread like that usually means one label covers more than one kind of build.`;
  } else {
    title = `typical of ${holds}, ${fmtShort(recorded.low)} to ${fmtShort(recorded.high)}. The lane `
      + `log does not record whether a build passed, so failed holds are in there too.`;
  }
  return { pct, note, title, over: known != null && age != null && age > known.median };
}

// ---------------------------------------------------------------------------
// Stopping a build. Only a host can, and each Stop asks once, in its own row.
// ---------------------------------------------------------------------------
// The stop being asked about, and the ones sent, by the key `stopControl` gives them.
let MACH_ASK = null;
const MACH_STOPPING = new Set();
// What each Stop drawn now would send, one request per process tree.
let MACH_STOPS = new Map();
// A host ends a build within 8 seconds, and a loaded machine needs some more.
const STOP_TIMEOUT_MS = 30000;

/* The Stop of a row: a button, then the question with both answers. Returns the controls and,
   while it asks, the question. Empty under a host that cannot stop a build. */
function stopControl(key, requests, name, verb = "Stop", question = "Stop it? Whoever started it is told and can run it again.") {
  if (!HOST_MACHINE || !HOST_MACHINE.stop) return { html: "", ask: "" };
  MACH_STOPS.set(key, requests);
  const button = (act, label, kind, title) => `<button class="btn sm ${kind}" data-mstop="${act}" data-key="${esc(key)}"`
    + ` aria-label="${esc(title)}">${label}</button>`;
  if (MACH_STOPPING.has(key)) return { html: `<button class="btn sm" disabled>Stopping…</button>`, ask: "" };
  if (MACH_ASK !== key) return { html: button("ask", verb, "", `${verb} ${name}`), ask: "" };
  return { html: button("go", verb, "primary", `Yes, ${verb.toLowerCase()} ${name}`) + button("keep", "Keep", "", `Keep ${name}`),
    ask: question };
}

function stopOne(request) {
  return FIXTURE ? fixtureStop(request) : askHost("stop", request, STOP_TIMEOUT_MS);
}

// Posts a change of the machine to the host and returns whether it was made, and its message.
async function askHost(what, request, timeout) {
  try {
    const res = await fetchWithin(`${HOSTED.root}host/api/${what}`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(request),
    }, timeout);
    const body = await res.json().catch(() => ({}));
    return res.ok && body.ok ? { ok: true, message: body.message }
      : { ok: false, message: body.error || `the host refused this (${res.status})` };
  } catch (err) {
    return { ok: false, message: `the host did not answer: ${err}` };
  }
}

/* Answers a click on a Stop: asks, keeps the build, or stops it. */
async function machineStop(act, key) {
  MACH_ASK = act === "ask" ? key : null;
  const requests = act === "go" ? MACH_STOPS.get(key) : null;
  if (requests) MACH_STOPPING.add(key);
  renderMachine();
  // Keep is the safe answer, so Return on the button just pressed never stops a build.
  const next = [...el("machine").querySelectorAll("[data-mstop]")]
    .find(b => b.dataset.key === key && b.dataset.mstop === (act === "ask" ? "keep" : "ask"));
  if (next) next.focus();
  if (!requests) return;
  const answers = await Promise.all(requests.map(stopOne));
  MACH_STOPPING.delete(key);
  const failed = answers.find(a => !a.ok);
  const message = failed ? failed.message : answers.length > 1 ? `stopped ${answers.length} leftovers` : answers[0].message;
  toast(message.charAt(0).toUpperCase() + message.slice(1), null, !!failed);
  renderMachine();
  if (!FIXTURE) readMachine();
}

// ---------------------------------------------------------------------------
// The builds in the lanes.
// ---------------------------------------------------------------------------
/* Every lane pool: the primary, then the others, each with its name, its readings and how its
   queue is reordered. */
function lanePanels() {
  const main = machinePanel("lanes"), extra = machinePanel("lanes_extra");
  const acts = (machinePanel("processes").data || {}).lane_activity || {};
  const typical = (machinePanel("history").data || {}).typical || {};
  const pools = main.present && main.data ? [{ p: main, name: null, data: main.data, typical }] : [];
  for (const p of (extra.present && extra.data) || []) {
    if (p.present && p.data) pools.push({ p, name: p.title, data: p.data, typical: p.data.typical || {} });
  }
  return pools.map(x => ({ ...x, acts: acts[x.p.title] || {}, control: control(x.data) }));
}

/* A card of `Building now`. `tone` is bad or warn for a lane in trouble, `note` says what is
   usual or what is wrong, and `pct` fills the bar. */
function buildCard({ work, build, title, age, note, tone = "", over = false, pct = null, stop = { html: "", ask: "" }, kind = "" }) {
  return `<div class="mcard ${tone} ${kind} ${stop.html ? "" : "bare"}" title="${esc(title || "")}"><div class="mid">
      <div class="l1">${workTitle(work, build)}${stop.ask ? "" : `<span class="age ${over ? "t-warn" : ""}">${age}</span>`}</div>
      <div class="l2">${stop.ask ? `<span class="ask">${esc(stop.ask)}</span>`
        : `<span class="what">${esc(work.known ? build : "")}</span><span class="usual ${over ? "t-warn" : ""}">${esc(note || "")}</span>`}</div></div>
    ${stop.html ? `<div class="acts">${stop.html}</div>` : ""}
    ${pct == null ? "" : `<div class="bar"><i class="${tone || (over ? "warn" : "")}" style="width:${pct.toFixed(0)}%"></i></div>`}</div>`;
}

/* One taken lane: a build, or a lane in trouble, which says what is wrong with it. */
function laneCard(lane, pool) {
  const where = pool.name ? ` · ${pool.name}` : "";
  const work = workOf(lane);
  const build = buildName(lane.label) + where;
  if (lane.pid == null) {
    return buildCard({ work: { title: `Lane ${lane.n} is taken${where}`, known: true }, build: "Its holder is unreadable", age: "", tone: "warn",
      note: lane.malformed || "the lane file could not be parsed" });
  }
  const age = ageSpan(lane.since);
  const title = [lane.label, `lane ${lane.n}, pid ${lane.pid}`].filter(Boolean).join(", ");
  if (lane.alive === false) {
    return buildCard({ work, build, title, age, tone: "warn", pct: 100, note: "Ended without giving its lane back. The next build takes it." });
  }
  const act = pool.acts[String(lane.n)];
  const stop = stopControl(`lane:${pool.p.title}:${lane.n}:${lane.pid}:${lane.since}`,
    [{ pool: pool.control.pool, lane: lane.n, pid: lane.pid, since: lane.since }], work.title ? `${build} of ${work.title}` : build);
  // Only a pool the host keeps can be stopped through it.
  const mine = pool.control.host ? stop : { html: "", ask: "" };
  if (act && act.wedged) {
    const idle = act.idle_pid == null ? lane.pid : act.idle_pid;
    return buildCard({ work, build, age, tone: "bad", pct: 100, stop: mine, title: [title, act.idle_command].filter(Boolean).join(", "),
      note: `Stuck: nothing in it is working. It waits on ${act.idle_name || "a process"}, pid ${idle}.` });
  }
  const progress = laneProgress(lane, pool.data, pool.typical[lane.label]);
  return buildCard({ work, build, age, note: progress.note, over: progress.over, pct: progress.pct, stop: mine,
    title: `${title}. ${progress.title}` });
}

// The user's own build, in accent rather than a status colour: it is never a problem.
function ownCard(build) {
  return buildCard({ work: { title: build.label, known: true }, kind: "own", title: build.command, age: coresText(build.cpu),
    build: build.kind === "terminal" ? "Yours, started from your terminal" : "Yours, started from the app", note: "takes no lane" });
}

function buildingNow(pools) {
  const own = ((machinePanel("processes").data || {}).interactive || []).slice();
  const cards = pools.flatMap(pool => (pool.data.slots || []).map(lane => {
    if (lane.occupied) return lane.held ? "" : laneCard(lane, pool);
    // The snapshot pairs each free reserved lane with a build of yours, in this order.
    return !pool.name && lane.reserved && own.length ? ownCard(own.shift()) : "";
  })).filter(Boolean);
  return `<div class="mhead"><b>Building now</b></div>`
    + (cards.join("") || `<div class="mquiet">No build is running in a lane.</div>`);
}

/* How many builds agents may run at once, with the lanes setting's own steps. */
function lanesLine(pools) {
  const primary = pools.find(p => !p.name);
  if (!primary) return "";
  const found = lanePools().find(p => p.host ? p.dir === primary.data.dir : true);
  const own = primary.data.reserve || 0;
  const kept = own ? ` ${own === 1 ? "One more lane is" : `${own} more lanes are`} kept for your own.` : "";
  const many = n => `${n === 1 ? "build" : "builds"} at once.${kept}`;
  if (!found || found.kept) {
    const n = Math.max(1, (primary.data.total || 0) - own - (primary.data.slots || []).filter(s => s.held).length);
    return `<div class="mlanes"><span>Agents may run <b>${n}</b> ${many(n)}</span></div>`;
  }
  const v = laneValue(found), n = laneAgents(v, found), lock = settingSaving(found.key);
  // Not `disabled`, which would drop the keyboard focus while a pick is saved.
  const step = (by, label, off) => `<button data-mlanes="${by}" data-pool="${esc(found.key)}" aria-label="${label}"${
    lock || off ? ` aria-disabled="true"` : ""}>${by < 0 ? "−" : "+"}</button>`;
  const others = found.others.length ? ` Pid ${found.others.join(", ")} also holds lanes here, so restart that board.` : "";
  return `<div class="mlanes"><span>Agents may run</span><span class="mstep">${step(-1, "Fewer builds at once", v <= found.min)}<b>${n}</b>${
    step(1, "More builds at once", v >= found.max)}</span><span>${many(n)}${esc(others)}</span></div>`;
}

// ---------------------------------------------------------------------------
// The branches waiting.
// ---------------------------------------------------------------------------
// How many branches show before the rest fold, and whether they are unfolded.
const MACH_ROWS = 9;
let MACH_ALL = false;

/* The branches waiting for a lane or a device, in the order their queues report them: the
   primary pool's first. Each has its `work`, its waiting `builds`, when the first joined and
   the `trees` they wait in. */
function waitingBranches(pools) {
  const rows = new Map(), ordered = nextPool(pools);
  const add = (waiter, build, controls) => {
    const work = workOf(waiter);
    const row = rows.get(work.key) || { work, builds: [], since: null, trees: [] };
    row.builds.push({ waiter, build, controls, main: !!ordered && (ordered.data.waiters || []).includes(waiter) });
    if (waiter.worktree && !row.trees.includes(waiter.worktree)) row.trees.push(waiter.worktree);
    if (waiter.arrival != null) row.since = Math.min(row.since ?? Infinity, waiter.arrival);
    rows.set(work.key, row);
  };
  for (const pool of pools) {
    for (const w of pool.data.waiters || []) {
      add(w, buildName(w.label) + (pool.name ? ` · ${pool.name}` : ""), ordered ? "" : waiterControls(w, pool.control, pool.control.pool));
    }
  }
  const devices = machinePanel("pools");
  for (const p of (devices.present && devices.data) || []) {
    for (const w of (p.data || {}).waiters || []) add(w, `waiting for ${p.title}`, "");
  }
  return [...rows.values()];
}

/* What a waiting build needs said beside its name, the rare states only. `high` says what
   high priority gets it. */
function waiterNotes(w, high) {
  return [
    w.priority === "trunk-red" ? "repairs the trunk, goes first" : w.priority === "high" ? high : "",
    w.alive ? "" : "its process is gone",
    w.alive && w.deadline != null ? `gives up in ${fmtShort(Math.max(0, w.deadline - now()))}` : "",
    w.malformed || "", w.cap_note || "",
  ].filter(Boolean).join(", ");
}

// A branch's title, how long it waits and its builds.
function branchLines(row, high = "goes first") {
  const builds = row.builds.map(({ waiter, build, controls }) => {
    const notes = waiterNotes(waiter, high);
    return `<div class="wb ${waiter.alive ? "" : "gone"}" title="${esc([waiter.label, `pid ${waiter.pid}`].filter(Boolean).join(", "))}">
      <i class="ring"></i><span class="what">${esc(build)}</span>${notes ? `<span class="t-faint">${esc(notes)}</span>` : ""}
      ${controls ? `<span class="mini">${controls}</span>` : ""}</div>`;
  }).join("");
  return `<div class="l1">${workTitle(row.work)}<span class="age">${row.since == null ? "" : ageSpan(row.since)}</span></div>${builds}`;
}

// The rows of a list of branches, the ones past the first few folded.
function queueRows(rows, draw) {
  const folded = rows.length - MACH_ROWS;
  return `<div class="mbox">${(MACH_ALL ? rows : rows.slice(0, MACH_ROWS)).map(draw).join("")}</div>`
    + (folded > 0 ? `<button class="btn mmore" data-mmore="1">${MACH_ALL ? "Show fewer" : `Show ${folded} more`}</button>` : "");
}

function waitingList(pools) {
  const rows = waitingBranches(pools), ordered = nextPool(pools);
  if (ordered && (rows.length || ordered.next.length)) return nextLists(pools, ordered, rows);
  return `<div class="mhead"><b>Waiting to build</b>${rows.length ? `<span>in this order</span>` : ""}</div>`
    + (rows.length ? queueRows(rows, row => `<div class="mrow">${branchLines(row)}</div>`) : `<div class="mquiet">Nobody is waiting.</div>`)
    + pools.filter(p => (p.data.waiters || []).length).map(p => queueNote(p.data.waiters, p.control, p.name)).join("");
}

// The branch checked out at a worktree path, for a ticket that names only the path.
function branchAt(path) {
  if (!path) return null;
  const tree = ((STATE && STATE.worktrees) || []).find(t => t.path === path);
  return tree ? tree.branch : null;
}

function waiterControls(w, control, pool) {
  if (!control.reprioritize) return "";
  if (!w.alive || w.arrival == null) return "";
  if (w.format_version < 2) return `<span class="chip">older script</span>`;
  // Only the waiter itself sets trunk-red, and either button would demote it.
  if (w.priority === "trunk-red") return "";
  const to = w.priority === "high" ? "normal" : "high";
  const label = w.priority === "high" ? "Lower" : "Bump";
  return `<button class="btn sm" data-prio="${w.pid}" data-arrival="${w.arrival}" data-to="${to}" `
    + `data-from="${esc(w.priority)}" data-pool="${esc(pool || "")}"${control.host ? ` data-host="1"` : ""}>${label}</button>`;
}

function queueNote(waiters, control, name) {
  if (!control.reprioritize) {
    return `<div class="note">The order${name ? ` of ${esc(name)}` : ""} cannot be changed from here. ${esc(control.reason || "")}</div>`;
  }
  const old = waiters.filter(w => w.alive && w.format_version < 2).length;
  if (old) {
    return `<div class="note">${old === 1 ? "One build here runs" : `${old} builds here run`} an older copy of the control script, which reads `
      + `its place once at the start. ${old === 1 ? "It" : "They"} cannot be moved from here.</div>`;
  }
  return "";
}

// ---------------------------------------------------------------------------
// What builds next: the branches picked by hand, in their order, then the rest on their own.
// ---------------------------------------------------------------------------
// The picks asked for and not yet read back from the host, which the lists show meanwhile.
let NEXT_WANTED = null;
// The last request, so the next one waits for it and the newest order is the one that stays.
let NEXT_SENT = Promise.resolve();
// The worktree of the branch being dragged.
let NEXT_DRAG = null;
const NEXT_TIMEOUT_MS = 15000;

/* The pool whose queue can be put in order, with its picks as `next`, or null. Only a host
   writes the picks, and it reports a list only for a pool whose lane script ranks by them. */
function nextPool(pools = lanePanels()) {
  const pool = pools.find(p => !p.name && p.control.host && Array.isArray(p.data.next));
  return pool ? { ...pool, next: NEXT_WANTED || pool.data.next } : null;
}

/* The worktree a waiting branch is picked by, or null, and then `why` says what stands in the
   way. A build that repairs the trunk goes before every pick already. */
function pickable(row) {
  const builds = row.builds.filter(b => b.main && b.waiter.alive && b.waiter.arrival != null).map(b => b.waiter);
  if (!builds.length || builds.some(w => w.priority === "trunk-red")) return { tree: null };
  const ranks = builds.find(w => w.picks && w.worktree);
  return ranks ? { tree: ranks.worktree } : { tree: null, why: builds.some(w => !w.picks) ? "older script" : "" };
}

const nextName = work => (work.pr ? `#${work.pr.number}` : work.title || "the branch");

function nextLists(pools, ordered, rows) {
  const picked = ordered.next.map(tree => ({ tree, row: rows.find(r => r.trees.includes(tree)) }));
  const rest = rows.filter(r => !picked.some(p => p.row === r));
  const held = tree => pools.some(p => (p.data.slots || []).some(s => s.occupied && s.worktree === tree));
  const pick = ({ tree, row }, i) => {
    const work = row ? row.work : workOf({ worktree: tree }), name = esc(nextName(work));
    const older = row && pickable(row).why;
    const lines = row ? branchLines(row, "") : `<div class="l1">${workTitle(work)}</div>
      <div class="wb"><span class="what">${held(tree) ? "building now" : "nothing waiting right now"}</span></div>`;
    return `<div class="mrow work pick" draggable="true" data-tree="${esc(tree)}">
      <span class="grip" role="button" tabindex="0" data-grip="${esc(tree)}" title="Drag to reorder, or press the up and down arrows"
        aria-label="Move ${name}, number ${i + 1} of ${picked.length}. Press the up or down arrow.">⋮⋮</span>
      <span class="pos">${i + 1}</span><div class="mid">${lines}</div>
      <div class="acts">${older ? `<span class="chip">${older}</span>` : ""}<button class="btn sm" data-next="drop" data-of="${esc(tree)}"
        title="Back to automatic" aria-label="Put ${name} back to automatic">✕</button></div></div>`;
  };
  const other = row => {
    const { tree, why } = pickable(row);
    const act = tree ? `<button class="btn sm" data-next="add" data-of="${esc(tree)}" aria-label="Build ${esc(nextName(row.work))} next">Next</button>`
      : why ? `<span class="chip">${why}</span>` : "";
    return `<div class="mrow work ${act ? "" : "bare"}"${tree ? ` draggable="true" data-tree="${esc(tree)}"` : ""}><div class="mid">${branchLines(row, "ahead of the rest")}</div>${
      act ? `<div class="acts">${act}</div>` : ""}</div>`;
  };
  const old = (ordered.data.waiters || []).filter(w => w.alive && w.arrival != null && !w.picks).length;
  return `<div class="mhead"><b>Next, picked by you</b>${picked.length > 1 ? "<span>in this order</span>" : ""}</div>
    <div class="mbox" data-zone="picked">${picked.map(pick).join("") || `<div class="mhint">Nothing picked. Drag a branch here or press Next.</div>`}</div>
    <div data-zone="rest"><div class="mhead"><b>Then automatically</b>${rest.length > 1 ? "<span>longest waiting first</span>" : ""}</div>`
    + (rest.length ? queueRows(rest, other) : `<div class="mquiet">Nobody else is waiting.</div>`)
    + (old ? `<div class="note">${old === 1 ? "One build here runs" : `${old} builds here run`} an older copy of the lane script, which does not read your order. ${
      old === 1 ? "It keeps its" : "They keep their"} place until the branch has the newer one.</div>` : "") + "</div>";
}

/* Puts the branch at `tree` at place `to` of the picks, from 0, or back to automatic with null. */
function pickNext(tree, to) {
  const ordered = nextPool();
  if (!ordered) return;
  const rest = ordered.next.filter(t => t !== tree);
  // Past the end means after the last pick.
  if (to != null) to = Math.min(to, rest.length);
  const picks = to == null ? rest : [...rest.slice(0, to), tree, ...rest.slice(to)];
  if (picks.join("\n") === ordered.next.join("\n")) return;
  const row = waitingBranches(lanePanels()).find(r => r.trees.includes(tree));
  const name = nextName(row ? row.work : workOf({ worktree: tree }));
  const said = to == null ? `${name} is back to automatic` : to ? `${name} is number ${to + 1} to build next` : `${name} builds next`;
  setNext(picks, said.charAt(0).toUpperCase() + said.slice(1));
}

async function setNext(picks, said) {
  const ordered = nextPool();
  if (!ordered) return;
  const before = ordered.next;
  NEXT_WANTED = picks;
  renderMachine();
  const send = () => (FIXTURE ? fixtureNext(picks) : askHost("next", { pool: ordered.control.pool, worktrees: picks }, NEXT_TIMEOUT_MS));
  const sent = NEXT_SENT = NEXT_SENT.then(send);
  const done = await sent;
  if (sent !== NEXT_SENT) return;
  if (!FIXTURE) await readMachine();
  if (sent !== NEXT_SENT) return;
  NEXT_WANTED = null;
  renderMachine();
  if (done.ok) toast(said, () => setNext(before, "Put back as it was"));
  else toast(done.message.charAt(0).toUpperCase() + done.message.slice(1), null, true);
}

/* Where the dragged branch would land under the pointer: the place among the picks as `to`, or
   null for back to automatic, and the `node` to mark with `mark`. Null where a drop does nothing. */
function nextDrop(ev) {
  const zone = NEXT_DRAG && ev.target.closest && ev.target.closest("[data-zone]");
  const ordered = zone && nextPool();
  if (!ordered) return null;
  const rest = ordered.next.filter(t => t !== NEXT_DRAG);
  if (zone.dataset.zone === "rest") return rest.length < ordered.next.length ? { to: null, node: zone, mark: "into" } : null;
  const row = ev.target.closest("[data-tree]");
  if (!row) return { to: rest.length, node: zone, mark: "into" };
  if (row.dataset.tree === NEXT_DRAG) return null;
  const box = row.getBoundingClientRect(), below = ev.clientY > box.top + box.height / 2;
  return { to: rest.indexOf(row.dataset.tree) + (below ? 1 : 0), node: row, mark: below ? "below" : "above" };
}

function markNextDrop(drop) {
  for (const node of document.querySelectorAll("#machine :is(.into, .above, .below)")) node.classList.remove("into", "above", "below");
  if (drop) drop.node.classList.add(drop.mark);
}

function endNextDrag() {
  if (!NEXT_DRAG) return;
  NEXT_DRAG = null;
  renderMachine();
}

document.addEventListener("dragstart", ev => {
  // A link inside the row drags as a link.
  if (!ev.target.matches || !ev.target.matches(".mrow[draggable]")) return;
  NEXT_DRAG = ev.target.dataset.tree;
  ev.target.classList.add("dragged");
  ev.dataTransfer.effectAllowed = "move";
  ev.dataTransfer.setData("application/x-pullman-branch", NEXT_DRAG);
});
document.addEventListener("dragover", ev => {
  if (!NEXT_DRAG) return;
  const drop = nextDrop(ev);
  markNextDrop(drop);
  if (drop) ev.preventDefault();
});
document.addEventListener("drop", ev => {
  const drop = nextDrop(ev), tree = NEXT_DRAG;
  if (!drop) return;
  ev.preventDefault();
  endNextDrag();
  pickNext(tree, drop.to);
});
document.addEventListener("dragend", endNextDrag);
// A drag whose end never arrived would hold the panel still.
document.addEventListener("pointerdown", endNextDrag);
document.addEventListener("keydown", ev => {
  const by = { ArrowUp: -1, ArrowDown: 1 }[ev.key];
  const grip = by && ev.target.closest && ev.target.closest("[data-grip]");
  if (!grip) return;
  ev.preventDefault();
  const ordered = nextPool(), to = ordered ? ordered.next.indexOf(grip.dataset.grip) + by : -1;
  if (to >= 0 && to < ordered.next.length) pickNext(grip.dataset.grip, to);
});

/* The devices held: who holds each and for how long, with a holder that is gone or unreadable
   named. Device pools nothing is held in go on the `Free:` line instead. */
function devicesInUse() {
  const pools = machinePanel("pools");
  if (!pools.present) return "";
  const list = (pools.data || []).filter(p => p.present);
  const rows = list.flatMap(p => ((p.data || {}).leases || []).map(l => {
    const dead = l.alive === false, unknown = l.owner == null;
    const work = workOf({ worktree: (l.extra || {}).worktree, pid: l.owner });
    const name = (l.extra || {}).model || `${p.title} ${shortKey(l.key)}`;
    const extra = Object.entries(l.extra || {}).filter(([k]) => k !== "worktree" && k !== "model").map(([k, v]) => `${k} ${shortPath(v)}`);
    const trouble = unknown ? l.malformed || "its holder is unreadable" : dead ? `pid ${l.owner} is gone and never gave it back` : "";
    return `<div class="mrow" title="${esc([`${(p.data || {}).key || "key"} ${l.key}`, l.owner != null ? `pid ${l.owner}` : "", ...extra].filter(Boolean).join(", "))}">
      <div class="l1"><b class="tx">${esc(name)}</b><span class="age ${dead ? "t-bad" : ""}">${l.since != null ? ageSpan(l.since) : "—"}</span></div>
      <div class="l2">${trouble ? `<span class="${dead ? "t-bad" : "t-warn"}">${esc(trouble)}</span>` : ""}${
        work.known ? workTitle(work) : trouble ? "" : `<span>pid ${l.owner}</span>`}</div></div>`;
  }));
  // The name follows the pools, since a repo's devices can be browsers as well.
  const sims = list.length && list.every(p => /sim|emu/i.test(p.title));
  return panelNotes(pools) + list.map(panelNotes).join("")
    + (rows.length ? `<div class="mhead"><b>${sims ? "Simulators" : "Devices"} in use</b></div><div class="mbox">${rows.join("")}</div>` : "");
}

/* Everything idle, on one line: lanes nobody uses, device pools with nothing held, and the
   build helpers that wait between builds. */
function freeLine(pools) {
  const d = machinePanel("processes").data || {};
  const own = (d.interactive || []).length;
  const free = pools.flatMap(pool => {
    const slots = (pool.data.slots || []).filter(s => !s.occupied);
    const open = slots.filter(s => !s.reserved).length;
    const kept = slots.length - open - (pool.name ? 0 : own);
    const lanes = n => `${n} ${pool.name ? `of ${pool.name}` : n === 1 ? "lane" : "lanes"}`;
    return [open ? lanes(open) : "", kept > 0 ? `${lanes(kept)} kept for your own builds` : ""];
  });
  const devices = machinePanel("pools");
  for (const p of (devices.present && devices.data) || []) {
    const data = p.data || {};
    if (p.present && data.exists && !(data.leases || []).length) free.push(p.title);
    if (p.present && data.exists === false) free.push(`${p.title} (never used here)`);
  }
  if (d.daemon_count) {
    free.push(`${d.daemon_count} idle build helper${d.daemon_count === 1 ? "" : "s"}${d.daemon_rss_mb ? ` holding ${fmtMb(d.daemon_rss_mb)}` : ""}`);
  }
  const items = free.filter(Boolean);
  return items.length ? `<div class="mfree"><i class="ring"></i><span>Free: ${esc(items.join(", "))}</span></div>` : "";
}

// The panels of the machine's lanes, devices and builds: the host's reading when it has one.
function machinePanel(name) {
  if (!HOST_MACHINE) return panel(name);
  return HOST_MACHINE.panels[name] || { present: false, reason: "not reported" };
}

/* The query a snapshot is asked for with: the board's panels this page draws from the host
   instead, whose readings then no longer make an unchanged snapshot new. */
function stateQuery() {
  const names = HOST_MACHINE ? Object.keys(HOST_MACHINE.panels) : [];
  if (HOST_ACCOUNTS) names.push("accounts");
  // While the host keeps no lane count, the lanes dialog still reads the board's own lanes.
  const kept = HOST_MACHINE && Object.keys(HOST_MACHINE.lanes || {}).length;
  const ignored = names.filter(name => name !== "lanes" || kept);
  return ignored.length ? `?ignore=${ignored.join(",")}` : "";
}

// Whether the machine unit and drawer show: the host reads a machine, or this board does.
function machineShown() {
  return Boolean(HOST_MACHINE) || feature("machine");
}

function coresText(percent) {
  const cores = (percent || 0) / 100;
  return cores < 0.05 ? "idle" : `${cores.toFixed(1)} ${cores.toFixed(1) === "1.0" ? "core" : "cores"}`;
}

/* The work of a process, which names its worktree only by directory. Another repo can have a
   worktree of the same name, which the path in the command tells apart. */
function workOfProcess(h) {
  const elsewhere = path => h.command.includes(`/worktrees/${h.worktree}`) && !h.command.includes(path);
  const tree = h.worktree ? ((STATE && STATE.worktrees) || []).find(t => shortPath(t.path) === h.worktree && !elsewhere(t.path)) : null;
  return tree ? workOf({ worktree: tree.path, branch: tree.branch, pid: h.pid }) : { pr: null, title: h.worktree, known: !!h.worktree };
}

const stopRequest = h => ({ pid: h.pid, started: h.started, command: h.command });

// Builds the lane cap never saw, which can load the machine while the lanes look calm.
function withoutALane() {
  const p = machinePanel("processes");
  if (!p.present) return "";
  const d = p.data || {};
  const hot = d.level === "alarm";
  const head = `<div class="mhead"><b>Running without a lane</b><span>${d.active_count ? "these slow the builds above" : ""}</span></div>` + panelNotes(p);
  if (p.error && d.heavy_count == null) return head;
  // No zero before the first read: "nothing" and "not looked yet" differ.
  if (p.ts == null) return head + `<div class="mquiet">Reading what runs on this machine. This takes a few seconds under load.</div>`;
  if (!d.lanes_known) {
    return head + `<div class="note">The build lanes are not being read, so the ${d.heavy_count || 0} builds found cannot be told apart `
      + `from those that hold one.</div>`;
  }
  const why = d.level_reason && d.condition !== "calm" ? `<div class="note ${hot ? "bad" : "warn"}">${esc(d.level_reason)}</div>` : "";
  const list = d.unslotted || [];
  const row = (title, sub, cores, rss, stop, tip) => `<div class="mrow work ${stop.html ? "" : "bare"}" title="${esc(tip)}"><div class="mid">
      <div class="l1"><b class="tx">${esc(title)}</b>${stop.ask ? "" : `<span class="age">${esc(cores)}</span>`}</div>
      <div class="l2">${stop.ask ? `<span class="ask">${esc(stop.ask)}</span>` : `${sub}<span class="usual">${esc(rss)}</span>`}</div></div>
    ${stop.html ? `<div class="acts">${stop.html}</div>` : ""}</div>`;
  const rows = list.filter(h => h.activity === "active").map(h => {
    const work = workOfProcess(h), name = buildName(h.command.length > h.name.length ? h.command : h.name);
    const plain = name.length > 40 ? h.name : name;
    const stop = h.started == null ? { html: "", ask: "" } : stopControl(`pid:${h.pid}:${h.started}`, [stopRequest(h)], plain,
      "Stop", "Stop it? Whoever started it sees it fail.");
    return row(plain, work.known ? workTitle(work) : `<span class="what">no branch in its command</span>`, coresText(h.cpu), fmtMb(h.rss_mb), stop,
      `${h.command}, pid ${h.pid}${h.processes > 1 ? `, ${h.processes} processes` : ""}`);
  });
  const left = list.filter(h => h.activity === "remnant");
  if (left.length) {
    const gone = left.filter(h => h.started != null);
    const names = [...new Set(left.map(h => buildName(h.command)))].join(", ");
    const oldest = Math.max(0, ...left.map(h => h.age_seconds || 0));
    const stop = gone.length ? stopControl(`left:${gone.map(h => `${h.pid}:${h.started}`).join()}`, gone.map(stopRequest), "the leftovers",
      "Clean up", `End ${gone.length === 1 ? "it" : `all ${gone.length}`}? Nothing is waiting for ${gone.length === 1 ? "it" : "them"}.`) : { html: "", ask: "" };
    rows.push(row(left.length === 1 ? `Leftover: ${names}` : `${left.length} leftovers: ${names}`, `<span class="what">did nothing for ${fmtShort(oldest)}</span>`,
      "idle", fmtMb(left.reduce((sum, h) => sum + h.rss_mb, 0)), stop, left.map(h => `pid ${h.pid}: ${h.command}`).join("\n")));
  }
  const drawn = list.filter(h => h.activity === "active").length + left.length;
  const more = (d.active_count || 0) + (d.remnant_count || 0) - drawn;
  const serving = d.serving_count || 0;
  return head + why
    + (rows.length ? `<div class="mbox">${rows.join("")}</div>` : `<div class="mquiet">Every build on this machine holds a lane.</div>`)
    + (more > 0 ? `<div class="mquiet">${more} more without a lane.</div>` : "")
    + (serving ? `<div class="mquiet">${serving} build helper${serving === 1 ? " works" : "s work"} for a build that holds a lane.</div>` : "");
}

function fmtMb(mb) {
  if (mb == null) return "—";
  return mb >= 1024 ? `${(mb / 1024).toFixed(1)} GB` : `${Math.round(mb)} MB`;
}

/* A queue's own control capability, since a script may reorder only its default pool, with
   the name this board knows the pool by. Under a host the pool is found by its directory,
   since the machine's file may name it differently. A pool the host keeps is reordered
   through the host, from every repo's page, and otherwise only this board's pools have controls. */
function control(pool) {
  const caps = STATE.capabilities || {};
  const queues = caps.queues || [];
  if (HOST_MACHINE) {
    const kept = Object.entries(HOST_MACHINE.lanes || {}).find(([, p]) => p.dir === pool.dir);
    if (kept) return { reprioritize: true, reason: null, pool: kept[0], host: true };
    const found = queues.find(q => q.dir && q.dir === pool.dir);
    return found ? { ...found.control, pool: found.name }
      : { reprioritize: false, reason: "This repo's board does not run this pool." };
  }
  const found = queues.find(q => q.name === pool.name);
  return { ...(found ? found.control : caps.reprioritize || {}), pool: pool.name };
}

/* Shows the panel of the tab picked. Without a merge queue, Tasks is all there is. */
function layoutDeck() {
  const machine = machineShown(), queue = feature("github");
  el("machinesum").hidden = !machine;
  if (!machine) showMachine(false);
  if (!feature("to_review")) REVIEW_ON = false;
  el("panel-mq").hidden = !queue || REVIEW_ON || PULLS_ON || ISSUES_ON || WORK_ON;
  el("panel-review").hidden = !queue || !REVIEW_ON;
  el("panel-pulls").hidden = !queue || !PULLS_ON;
  el("panel-issues").hidden = !queue || !ISSUES_ON;
  el("panel-work").hidden = !workShown();
  selectBoardTab(shownHash());
  document.querySelectorAll('[data-deck="queue"], [data-deck="pulls"], [data-deck="issues"]').forEach(b => { b.hidden = !queue; });
  document.querySelectorAll('[data-deck="review"]').forEach(b => { b.hidden = !queue || !feature("to_review"); });
}

// Opens or folds the machine drawer.
function showMachine(open) {
  el("panel-machine").hidden = el("machine-scrim").hidden = !open;
  el("machinesum").setAttribute("aria-expanded", String(open));
}

// The summary's words for the machine outside the lanes short of an alarm, by its `condition`.
const OUTSIDE_WORDS = { calm: "calm outside", strained: "strain outside the lanes", unread: "outside not read" };

/* The machine's state: a cell per main lane, the counts, and its trouble and facts in words,
   the worst first. `tone` is bad when a lane in any pool is wedged, the lanes cannot be read or the
   machine outside the lanes is in alarm. The counts leave out a lane the board holds, since no
   build runs in it and none can take it. */
function machineSummary() {
  const lanes = machinePanel("lanes"), procs = machinePanel("processes");
  const data = (lanes.present && lanes.data) || {};
  const laneActs = (procs.data || {}).lane_activity || {};
  const acts = laneActs[lanes.title] || {};
  const cells = (data.slots || []).map(s => ({ n: s.n, state:
    !s.occupied ? (s.reserved ? "reserved" : "free")
      : s.alive === false ? "gone"
      : (acts[String(s.n)] || {}).wedged ? "wedged"
      : s.held ? "held" : "busy" }));
  const open = cells.filter(c => c.state !== "reserved" && c.state !== "held");
  const busy = open.filter(c => c.state === "busy" || c.state === "wedged").length;
  const waiting = (data.waiters || []).length;
  const outside = procs.present && procs.ts != null ? (procs.data || {}).level : null;
  const condition = (procs.data || {}).condition;
  const wedged = Object.entries(laneActs).flatMap(([pool, byLane]) => Object.entries(byLane)
    .filter(([, a]) => a.wedged).map(([n]) => (pool === lanes.title ? `lane ${n}` : `${pool} ${n}`) + " wedged"));
  const unread = lanes.present && !lanes.data && lanes.error ? ["lanes not read"] : [];
  const bad = [...unread, ...wedged, ...(outside === "alarm" ? ["heavy load outside the lanes"] : [])];
  const facts = [
    open.length ? `${busy} of ${open.length} lane${open.length === 1 ? "" : "s"} busy` : null,
    lanes.present && lanes.data ? (waiting ? `${waiting} waiting` : "nobody waiting") : null,
    outside && outside !== "alarm" ? OUTSIDE_WORDS[condition] || null : null,
  ].filter(Boolean);
  const words = [...bad, ...facts];
  return { cells, open: open.length, busy, waiting, lanes: lanes.present, read: !!(lanes.present && lanes.data), bad,
    words: words.length ? words : ["not read yet"], tone: bad.length ? "bad" : "ok" };
}

// ---------------------------------------------------------------------------
// The machine as the status bar's unit: what decides whether to start more work now.
// ---------------------------------------------------------------------------
// How far back the CPU line reaches, in seconds.
const MACH_SPAN = 120;
// The machine's CPU as `[ts, percent]`, one sample per reading of the process table.
let MACH_CPU = [];

/* The percent of core time spent busy since the reading before, or null without one. The load
   is not that: it counts the threads that want a core, and passes the core count on a machine
   whose cores still have time to spare. */
function cpuPercent(d) {
  return d.cpu_busy == null ? null : Math.round(d.cpu_busy);
}

function sampleCpu(procs) {
  if (!procs.present || procs.ts == null) return;
  const pct = cpuPercent(procs.data || {});
  const last = MACH_CPU[MACH_CPU.length - 1];
  if (pct == null || (last && last[0] >= procs.ts)) return;
  MACH_CPU.push([procs.ts, pct]);
  MACH_CPU = MACH_CPU.filter(([ts]) => ts > now() - MACH_SPAN);
}

const cpuTone = pct => (pct >= 95 ? "bad" : pct >= 85 ? "warn" : "");

/* The last two minutes of CPU as a small line, its scale topped at every core busy. */
function cpuSpark() {
  const W = 48, H = 16, t = now();
  if (MACH_CPU.length < 2) return "";
  const x = ts => Math.max(0, W - (t - ts) / MACH_SPAN * W).toFixed(1);
  const y = pct => (H - 1 - pct / 100 * (H - 2)).toFixed(1);
  const pts = MACH_CPU.map(([ts, pct]) => `${x(ts)},${y(pct)}`);
  const first = x(MACH_CPU[0][0]);
  return `<svg class="spark" viewBox="0 0 ${W} ${H}" width="${W}" height="${H}" aria-hidden="true">`
    + `<path class="area" d="M${first},${H} L${pts.join(" L")} L${W},${H} Z"/>`
    + `<polyline points="${pts.join(" ")}"/></svg>`;
}

/* Draws the machine's unit on the status bar and returns its summary: the lanes in numbers,
   then the CPU over two minutes, then memory only when it is not normal. Trouble leads in red:
   a wedged lane, or heavy load outside the cap. */
function renderMachineSummary() {
  const s = machineSummary();
  const procs = machinePanel("processes");
  sampleCpu(procs);
  const d = (procs.present && procs.data) || {};
  // A second wedged lane only adds a count, so the bar keeps room for the rest.
  const wedged = s.bad.filter(w => w.endsWith(" wedged"));
  const trouble = [...s.bad.filter(w => !w.endsWith(" wedged")),
    ...(wedged.length ? [`${wedged[0]}${wedged.length > 1 ? ` +${wedged.length - 1}` : ""}`] : [])];
  const cpu = cpuPercent(d);
  const load = (d.load || [])[0];
  const mem = d.pressure && d.pressure !== "normal" ? d.pressure : "";
  const sep = `<span class="sep" aria-hidden="true"></span>`;
  const btn = el("machinesum");
  btn.className = `machinesum${s.tone === "bad" ? " bad" : ""}`;
  btn.title = [...s.words,
    cpu != null ? `CPU ${cpu}% busy, the line showing the last two minutes` : "",
    load != null && d.cores ? `load ${Math.round(load)} on ${d.cores} cores` : "",
    d.pressure ? `memory pressure ${d.pressure}` : "",
  ].filter(Boolean).map(w => w.charAt(0).toUpperCase() + w.slice(1)).join(". ")
    + ". Click for the lanes, the builds waiting and what runs outside them.";
  btn.innerHTML = [
    trouble.length ? `<span class="alert">${esc(trouble.join(" · "))}</span>` : "",
    (s.cells.length ? `<span class="meter">${s.cells.map(c => `<i class="${c.state}"></i>`).join("")}</span>` : "")
      + (s.open ? `<span class="lanes"><b>${s.busy} of ${s.open}</b> busy</span>`
        : !trouble.length && s.lanes && !s.read ? `<span class="lanes">not read yet</span>` : "")
      + (s.read ? `<span class="wait${s.waiting ? "" : " none"}">${s.waiting ? `${s.waiting} waiting` : "nobody waiting"}</span>` : ""),
    cpu != null ? `<span class="cpu ${cpuTone(cpu)}">${cpuSpark()}<span class="k">CPU</span><b>${cpu}%</b></span>` : "",
    mem ? `<span class="mem ${mem === "critical" ? "bad" : "warn"}">memory ${esc(mem)}</span>` : "",
  ].filter(Boolean).join(sep);
  sbFit();
  return s;
}

// ---------------------------------------------------------------------------
// The machine itself: its CPU and memory, and who uses the CPU.
// ---------------------------------------------------------------------------
// Readings further apart than this, in seconds, had a sleeping machine between them, as in vitals.rs.
const MACH_GAP = 60;

/* A line over time, scaled to `max`. A gap in the readings breaks it. */
function timeLine(points, max, label) {
  const W = 200, H = 44;
  const read = points.filter(([, v]) => v != null);
  if (read.length < 2) return "";
  const from = read[0][0], span = read[read.length - 1][0] - from;
  if (!(span > 0)) return "";
  const x = ts => ((ts - from) / span * W).toFixed(1);
  const runs = [];
  let last = null;
  for (const [ts, v] of points) {
    if (v != null) {
      if (last == null || ts - last > MACH_GAP) runs.push([]);
      runs[runs.length - 1].push([x(ts), (H - 2 - Math.min(1, v / max) * (H - 4)).toFixed(1)]);
    }
    last = v == null ? null : ts;
  }
  const line = pts => `<path d="M${pts[0][0]},${H} L${pts.join(" L")} L${pts[pts.length - 1][0]},${H} Z"/><polyline points="${pts.join(" ")}"/>`;
  return `<svg viewBox="0 0 ${W} ${H}" preserveAspectRatio="none" role="img" aria-label="${esc(label)}">`
    + `${runs.filter(pts => pts.length > 1).map(line).join("")}</svg>`;
}

function tile({ name, value, sub, tone, points, max, line = name }) {
  const read = points.filter(([, v]) => v != null);
  const span = read.length > 1 ? fmtShort(read[read.length - 1][0] - read[0][0]) : "";
  return `<div class="mtile ${tone}"><div class="l1"><b>${name}</b><strong>${esc(value)}</strong></div>
    <div class="l2"><span>${esc(sub)}</span><span>${span}</span></div>${timeLine(points, max, `${line} over the last ${span}`)}</div>`;
}

const PRESSURE_TONES = { warning: "warn", critical: "bad" };

/* CPU and memory with their last ten minutes. Without the host's own line the CPU falls back to
   the two minutes this page saw, and memory that nobody read is left out. */
function machineTiles() {
  const p = machinePanel("processes");
  const d = (p.present && p.data) || {};
  const line = d.vitals || [];
  const cpu = cpuPercent(d), load = (d.load || [])[0];
  const seen = line.some(s => s.cpu != null) ? line.map(s => [s.ts, s.cpu]) : MACH_CPU;
  const tiles = [];
  if (cpu != null) {
    const busy = d.cores ? Math.round(cpu / 100 * d.cores) : null;
    tiles.push(tile({ name: "CPU", value: `${cpu}%`, tone: cpuTone(cpu), points: seen, max: 100,
      sub: busy == null ? "busy" : busy >= d.cores ? `all ${d.cores} cores busy` : `${busy} of ${d.cores} cores busy` }));
  } else if (load != null && d.cores) {
    tiles.push(tile({ name: "CPU", value: `load ${Math.round(load)}`, tone: "", points: [], max: 100, sub: `on ${d.cores} cores` }));
  }
  const mem = d.memory || {};
  if (mem.total_mb && mem.used_mb != null) {
    const gb = mb => Math.round(mb / 1024), swap = mem.swap_mb;
    const points = line.map(s => [s.ts, s.swap_mb]);
    tiles.push(tile({ name: "Memory", value: `${gb(mem.used_mb)} of ${gb(mem.total_mb)} GB`, tone: PRESSURE_TONES[d.pressure] || "",
      sub: swap == null ? "" : swap < 100 ? "nothing swapped to disk" : `${fmtMb(swap)} swapped to disk`,
      line: "Memory swapped to disk", points, max: Math.max(mem.total_mb / 4, ...points.map(([, v]) => (v || 0) * 1.1)) }));
  } else if (PRESSURE_TONES[d.pressure] && tiles.length) {
    return `<div class="mtiles">${tiles.join("")}</div><div class="note ${PRESSURE_TONES[d.pressure]}">Memory pressure is ${esc(d.pressure)}.</div>`;
  }
  return tiles.length ? `<div class="mtiles">${tiles.join("")}</div>` : "";
}

const CPU_PARTS = [["builds", "Builds"], ["outside", "Without a lane"], ["agents", "Agents"], ["other", "Everything else"]];

/* Who uses the CPU now, each as a share of what is used. Only a host splits it. */
function cpuShares() {
  const p = machinePanel("processes");
  const split = (p.present && (p.data || {}).cpu_split) || null;
  const total = split ? CPU_PARTS.reduce((sum, [key]) => sum + (split[key] || 0), 0) : 0;
  if (total < 10) return "";
  const share = key => (split[key] || 0) / total * 100;
  return `<div class="mhead"><b>What is using the CPU</b></div><div class="msplit" aria-hidden="true">${
    CPU_PARTS.map(([key]) => `<i class="${key}" style="width:${share(key).toFixed(1)}%"></i>`).join("")}</div>
    <div class="mlegend">${CPU_PARTS.map(([key, name]) => `<span title="${esc(coresText(split[key]))}"><i class="${key}"></i>${name} <b>${
      Math.round(share(key))}%</b></span>`).join("")}</div>`;
}

/* The drawer, top to bottom: the machine, the builds in the lanes, the branches waiting, what
   runs without a lane, the devices, and what is free. */
function renderMachine() {
  layoutDeck();
  if (!machineShown()) return;
  renderMachineSummary();
  const lanes = machinePanel("lanes");
  const pools = lanePanels();
  dim("panel-machine", lanes);
  // A redraw would take the row being dragged from under the pointer.
  if (NEXT_DRAG) return;
  const box = el("machine");
  const active = document.activeElement, prio = active?.dataset?.prio;
  // A moved build's button names its new priority, so it is found by its ticket alone.
  const held = !box.contains || !box.contains(active) ? ""
    : prio ? `[data-prio="${prio}"][data-arrival="${active.dataset.arrival}"]` : controlSelector(active);
  // A branch that moved to the other list lost the button pressed, so its first control is found instead.
  const tree = held && CSS.escape(active.dataset.grip || active.dataset.of || "");
  MACH_STOPS = new Map();
  const waiting = waitingBranches(pools).length;
  el("machine-chip").textContent = waiting ? `${waiting} branch${waiting === 1 ? "" : "es"} waiting to build`
    : lanes.present && lanes.data ? "nobody is waiting to build" : "";
  // A first reading, or one that failed, is said before anything drawn from it.
  const unused = pools.filter(p => !p.data.exists).map(p =>
    `<div class="note">No build has used ${p.name ? esc(p.name) : "the lanes"} on this machine yet (${
      esc(p.data.dir || "the directory")} does not exist).</div>`).join("");
  box.innerHTML = machineTiles() + cpuShares() + panelNotes(lanes) + pools.filter(p => p.name).map(p => panelNotes(p.p)).join("")
    + (pools.length ? buildingNow(pools) + lanesLine(pools) + unused : "")
    + (pools.length || waiting ? waitingList(pools) : "")
    + withoutALane() + providerPanels() + devicesInUse() + freeLine(pools);
  // A drawn-again button keeps the keyboard where it was.
  const again = held && (box.querySelector(held) || (tree && box.querySelector(`[data-grip="${tree}"], [data-of="${tree}"]`)));
  if (again) again.focus({ preventScroll: true });
}

// Every `[[providers]]` panel, in config order. Shape: providers/exec_provider.py.
function providerPanels() {
  const panels = (STATE && STATE.panels) || {};
  return Object.keys(panels).filter(k => k.startsWith("exec:")).map(k => providerPanel(panels[k])).join("");
}

function providerPanel(p) {
  if (!p || !p.present) return "";
  const v = (p.data && p.data.view) || null;
  const chip = (text, tone) => text ? `<span class="chip ${esc(tone || "")}">${esc(text)}</span>` : "";
  const head = [esc((v && v.title) || p.title), v ? chip(v.status, v.tone) : "", panelChip(p)];
  let html = `<div class="grouph">${head.filter(Boolean).join(" ")}</div>` + panelNotes(p);
  if (!v) return html;
  if (v.summary) html += `<div class="note">${esc(v.summary)}</div>`;
  for (const row of v.rows || []) {
    const bits = [row.label ? `<b>${esc(row.label)}</b>` : "", chip(row.value, row.tone),
      row.detail ? esc(row.detail) : ""].filter(Boolean).join(" ");
    html += `<div class="note">${bits}${row.at != null ? ` · ${fmtAge(now() - row.at)} ago` : ""}</div>`;
  }
  if (v.link) html += `<div class="note">${extLink(v.link.url, "", esc(v.link.label))}</div>`;
  return html;
}
