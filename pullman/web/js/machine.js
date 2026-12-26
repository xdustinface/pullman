"use strict";

// ---------------------------------------------------------------------------
// Machine: lanes, the queue, pool leases.
// ---------------------------------------------------------------------------
function prChip(branch, prs) {
  const pr = branch ? prs[branch] : null;
  if (!pr) return "";
  return extLink(pr.url, `class="chip prchip" title="${esc(pr.title)}"`, `#${esc(pr.number)}`);
}

// Keeps both ends, because the informative half of a label is often its tail.
function midEllipsis(text, budget) {
  const s = String(text || "");
  if (s.length <= budget) return s;
  const head = Math.ceil((budget - 1) / 2);
  const tail = Math.floor((budget - 1) / 2);
  return s.slice(0, head) + "…" + s.slice(s.length - tail);
}

// Shortens a label past two wrapped lines, measured rather than guessed from a
// character count, since where words break decides what fits.
function fitLabels(root) {
  root.querySelectorAll(".lbl[data-full]").forEach(node => {
    const full = node.getAttribute("data-full");
    if (node.scrollHeight <= node.clientHeight) return;
    let fits = 8, tooLong = full.length;
    while (fits < tooLong) {
      const mid = Math.ceil((fits + tooLong) / 2);
      node.textContent = midEllipsis(full, mid);
      if (node.scrollHeight <= node.clientHeight) fits = mid; else tooLong = mid - 1;
    }
    node.textContent = midEllipsis(full, fits);
  });
}

// Absent fields are named, since a blank line reads as a build from nowhere.
function originRow(record) {
  const bits = [];
  if (record.worktree) bits.push(esc(shortPath(record.worktree)));
  if (record.branch) bits.push(esc(record.branch));
  return `<div class="br">${bits.length
    ? bits.join(" · ")
    : `<span class="t-faint">no worktree or branch recorded</span>`}</div>`;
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
    note = `of ${fmtShort(budget)}`;
  } else if (!known) {
    note = `typically ${fmtShort(recorded.low)} to ${fmtShort(recorded.high)}`;
  } else if (age != null && age > known.median) {
    note = `${fmtShort(age - known.median)} over typical`;
  } else {
    note = `typically ~${fmtShort(known.median)}`;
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

// The readout the wedge verdict is drawn from, so an idle tree explains itself.
function laneBurn(activity) {
  if (!activity) return null;
  const cores = activity.cpu_percent / 100;
  if (cores < 0.1) return "tree idle";
  return `burning ~${cores < 1 ? cores.toFixed(1) : Math.round(cores)} core${
    cores >= 1.5 ? "s" : ""}`;
}

function laneRow(lane, data, wedge, typical, activity, prs, compact, human) {
  if (lane.occupied && lane.pid == null) {
    return `<div class="lane ${compact ? "compact " : ""}dead"><div class="n">${lane.n}</div>
      <div class="mid"><b><span class="lbl t-warn">held, holder unreadable</span></b>
        <div class="sub">${esc(lane.malformed || "the lane file could not be parsed")}</div></div>
      <div class="r"><span class="chip warn">taken</span></div></div>`;
  }
  if (!lane.occupied) {
    // A build started by hand bypasses the cap, so its lane is still free.
    if (human) return humanLaneRow(lane, human, compact);
    if (compact) {
      return `<div class="lane compact free"><div class="n">${lane.n}</div>
        <div class="mid"><b><span class="lbl t-mut">${lane.reserved ? "reserved" : "free"}</span>
          <span class="sub">${lane.reserved ? "interactive builds only" : ""}</span></b></div>
        <div class="r"><span class="chip">idle</span></div></div>`;
    }
    return `<div class="lane free"><div class="n">${lane.n}</div>
      <div class="mid"><b><span class="lbl t-mut">${lane.reserved ? "reserved" : "free"}</span></b>
        <div class="sub">${lane.reserved ? "interactive builds only" : "no holder"}</div></div>
      <div class="r"><span class="chip">idle</span></div></div>`;
  }
  // A lane the board holds to cap the machine carries no build, so no runtime or bar.
  if (lane.held) {
    return `<div class="lane ${compact ? "compact " : ""}held"><div class="n">${lane.n}</div>
      <div class="mid"><b><span class="lbl t-mut">${esc(lane.label || "held by the board")}</span></b>
        <div class="sub">kept out of use so fewer builds run at once</div></div>
      <div class="r"><span class="chip">held</span></div></div>`;
  }
  const dead = lane.alive === false;
  const progress = laneProgress(lane, data, typical);
  const burn = laneBurn(activity);
  // Wedged: held by a live process doing nothing, unlike a slow build.
  const badge = dead
    ? ' <span class="chip warn">gone</span>'
    : wedge
      ? ' <span class="chip bad">wedged</span>'
      : "";
  const sub = wedge
    ? `pid ${lane.pid} · tree idle at ${wedge.cpu_percent.toFixed(1)}% cpu · kill ${
        wedge.idle_name || "it"} pid ${wedge.idle_pid == null ? lane.pid : wedge.idle_pid}`
    : [`pid ${lane.pid}`, burn].filter(Boolean).join(" · ");
  const note = dead ? "reclaimed on next build" : wedge ? "not running" : progress.note;
  const title = [lane.label, wedge ? wedge.idle_command : progress.title].filter(Boolean).join(" — ");
  return `<div class="lane ${compact ? "compact " : ""}${wedge ? "wedged" : dead ? "dead" : "busy"}" title="${
      esc(title)}"><div class="n">${lane.n}</div>
    <div class="mid"><b><span class="lbl" data-full="${esc(lane.label || "unlabelled")}">${esc(lane.label || "unlabelled")}</span>${
      prChip(lane.branch, prs || {})}${badge}</b>
      <div class="sub">${esc(sub)}</div>
      ${compact ? "" : originRow(lane)}</div>
    <div class="r"><div class="age ${wedge ? "t-bad" : dead ? "t-warn" : ""}">${ageSpan(lane.since)}</div>
      <div class="barwrap"><div class="bar"><i class="${
        wedge ? "bad" : dead ? "warn" : progress.over ? "warn" : ""}" style="width:${
        dead || wedge ? 100 : progress.pct.toFixed(0)}%"></i></div></div>
      <div class="bud ${progress.over && !dead && !wedge ? "t-warn" : ""}">${esc(note)}</div></div></div>`;
}

// The user's own build, in accent rather than a status colour: it is never a problem.
function humanLaneRow(lane, build, compact) {
  const cores = build.cpu / 100;
  const burning = cores < 0.1
    ? "starting up"
    : `burning ~${cores < 1 ? cores.toFixed(1) : Math.round(cores)} core${cores >= 1.5 ? "s" : ""}`;
  // Several process trees are summed here, and the pid names only one.
  const groups = (build.pids || []).length;
  const meta = [`pid ${build.pid}`, burning,
    build.processes > 1 ? `${build.processes} processes` : null,
    groups > 1 ? `${groups} process groups` : null].filter(Boolean).join(" · ");
  return `<div class="lane ${compact ? "compact " : ""}human" title="${esc(build.command || "")}">
    <div class="n">${lane.n}</div>
    <div class="mid"><b><span class="lbl">${esc(build.label)}</span>
      <span class="chip accent">outside admission</span></b>
      <div class="sub">${esc(meta)}</div>
      <div class="br">started ${build.kind === "terminal" ? "from your terminal" : "from the app"
        }, so the cap never saw it. The lane itself is still free.</div>
    </div>
    <div class="r"><span class="chip accent">${
      build.kind === "terminal" ? "yours · terminal" : "yours"}</span></div></div>`;
}

function queueRows(data, control) {
  const prs = (STATE && STATE.branch_prs) || {};
  const waiters = data.waiters || [];
  if (!waiters.length) {
    return `<div class="qrow"><span class="p">–</span><div><b class="t-mut">Nobody is waiting</b>
      <div class="sub">every build that asked for a lane got one</div></div><span></span><span></span></div>`;
  }
  const rows = waiters.map(w => waiterRow(w, waiterControls(w, control, control.pool), prs)).join("");
  return rows + queueNote(waiters, control);
}

function waiterRow(w, controls, prs) {
  const meta = [`pid ${w.pid}`, w.priority].filter(Boolean).join(" · ")
    + (w.alive ? "" : " · process gone")
    + (w.alive && w.deadline != null ? ` · gives up in ${fmtShort(Math.max(0, w.deadline - now()))}` : "")
    + (w.malformed ? " · " + w.malformed : "");
  return `<div class="qrow ${w.alive ? "" : "gone"}" title="${esc(w.label || "")}">
    <span class="p">${w.rank == null ? "·" : w.rank}</span>
    <div class="mid"><b><span class="lbl" data-full="${esc(w.label || "unlabelled")}">${esc(w.label || "unlabelled")}</span>${
      prChip(w.branch || branchAt(w.worktree), prs)}</b>
      <div class="sub">${esc(meta)}</div>
      ${originRow(w)}
      ${w.cap_note ? `<div class="br t-faint">${esc(w.cap_note)}</div>` : ""}</div>
    <span class="w">${ageSpan(w.arrival)}</span>
    <span class="mini">${controls}</span></div>`;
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

function queueNote(waiters, control) {
  if (!control.reprioritize) {
    return `<div class="note">Queue order cannot be changed from here. ${esc(control.reason || "")}</div>`;
  }
  const old = waiters.filter(w => w.alive && w.format_version < 2).length;
  if (old) {
    return `<div class="note">${old} waiter(s) run an older copy of the control script. `
      + `Those rank themselves from a priority they read at startup, so a rewrite would not reach them, and the board will not offer one.</div>`;
  }
  return "";
}

function leaseRows(pools) {
  return pools.map(p => {
    if (!p.present) return "";
    const data = p.data || {};
    if (!data.exists) {
      return `<div class="note"><b>${esc(p.title)}</b> has never been used on this machine `
        + `(${esc(data.dir || "")} does not exist), so nothing is leased.</div>`;
    }
    const leases = data.leases || [];
    if (!leases.length) return `<div class="lease"><span class="dot hollow"></span>
      <div><b>${esc(p.title)}</b> <span class="m">nothing leased</span></div><span class="a t-faint">—</span></div>`;
    return leases.map(l => {
      const dead = l.alive === false;
      const unknown = l.owner == null;
      const extra = Object.entries(l.extra || {}).map(([k, v]) => `${k} ${shortPath(v)}`).join(" · ");
      const who = unknown ? esc(l.malformed || "owner unknown") : `pid ${l.owner}${dead ? " gone" : ""}`;
      return `<div class="lease ${dead ? "dead" : ""}"><span class="dot ${
        unknown ? "hollow" : dead ? "bad" : "ok"}"></span>
        <div><b>${esc(data.key)} ${esc(shortKey(l.key))}</b> <span class="m">${esc(p.title)} · ${who}${
          extra ? " · " + esc(extra) : ""}</span></div>
        <span class="a ${dead ? "t-bad" : ""}">${l.since != null ? ageSpan(l.since) : "—"}</span></div>`;
    }).join("");
  }).join("");
}

// Who waits for one of the pool's devices. Builds queued here hold no lane, so the
// lane queue above reads empty while they wait.
function leaseQueue(p) {
  const waiters = ((p.data || {}).waiters || []);
  if (!waiters.length) return "";
  const prs = (STATE && STATE.branch_prs) || {};
  return `<div class="grouph">Waiting for ${esc(p.title)}</div>`
    + waiters.map(w => waiterRow(w, "", prs)).join("");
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

// Builds the lane cap never saw, which can load the machine while the lanes look calm.
function darkMatter() {
  const p = machinePanel("processes");
  if (!p.present) return "";
  const d = p.data || {};
  let html = `<div class="grouph">Outside the lanes ${panelChip(p)}</div>` + panelNotes(p);
  if (p.error && d.heavy_count == null) return html;
  if (p.ts == null) {
    // No zero before the first read: "nothing" and "not looked yet" differ.
    return html + `<div class="note">Reading the process table. `
      + `<code>ps</code> takes a few seconds on a machine that is already loaded, `
      + `which is exactly when this matters.</div>`;
  }
  if (!d.lanes_known) {
    return html + `<div class="note"><b>Cannot tell slotted from unslotted.</b> `
      + `The build lanes are not being read, so there is nothing to compare `
      + `${d.heavy_count || 0} matched process(es) against.</div>`;
  }
  // The headline counts only what is running. Daemons and leftovers get their own line.
  const running = d.active_count || 0;
  const parked = d.daemon_count || 0;
  const left = d.remnant_count || 0;
  const total = d.unslotted_count || 0;
  const hot = d.level === "alarm";
  const load = (d.load || [])[0];
  // In cores, the load average's unit.
  const cores = d.active_cpu != null && d.cores ? d.active_cpu / 100 : null;
  const meta = [
    cores != null && running
      ? `${cores < 1 ? "under 1" : "about " + Math.round(cores)} of ${d.cores} cores`
      : null,
    d.active_rss_mb ? fmtMb(d.active_rss_mb) : null,
  ].filter(Boolean).join(" · ");
  const health = [
    load != null ? `machine load ${Math.round(load)}` : null,
    d.pressure ? `memory ${d.pressure}` : null,
  ].filter(Boolean).join(" · ");
  const serving = d.serving_count || 0;
  const aside = [
    serving ? `${serving} daemon${serving === 1 ? "" : "s"} working for a slotted build` : null,
    parked ? `${parked} build daemon${parked === 1 ? "" : "s"} parked` : null,
    left ? `${left} idle leftover${left === 1 ? "" : "s"} worth reaping` : null,
  ].filter(Boolean).join(" · ");
  html += `<div class="dmhead ${hot ? "hot" : ""}">
      <span class="n">${running}</span>
      <span class="lab">${running === 1 ? "build running outside the cap" : "builds running outside the cap"}</span>
      <span class="sp"></span>
      <span class="agg">${esc(meta)}${health ? (meta ? "<br>" : "") + esc(health) : ""}</span>
      ${aside ? `<div class="aside">${esc(aside)}</div>` : ""}
      ${d.level_reason ? `<div class="why">${esc(d.level_reason)}</div>` : ""}</div>`;
  if (!total) {
    html += `<div class="empty">Every build running on this machine holds a lane`
      + `${d.slotted_count ? ` (${d.slotted_count} of them)` : ""}.</div>`;
    return html;
  }
  html += (d.unslotted || []).map(h => `
    <div class="dm ${hot && h.activity === "active" ? "" : "calm"}" title="${esc(h.command)}">
      <div class="who"><div class="hd"><b>${esc(h.name)}</b><span class="cls ${
          esc(h.activity)}">${esc(classWord(h))}</span></div>
        <div class="m">pid ${h.pid} · ${esc(h.worktree || "no worktree in its command")}${
          h.processes > 1 ? ` · ${h.processes} processes` : ""}</div></div>
      <span class="c">${h.cpu.toFixed(0)}%</span>
      <span class="r">${fmtMb(h.rss_mb)}</span></div>`).join("");
  if (total > (d.unslotted || []).length) {
    html += `<div class="empty">+${total - (d.unslotted || []).length} more</div>`;
  }
  if (d.slotted_count) {
    html += `<div class="note">${d.slotted_count} other build${
      d.slotted_count === 1 ? " holds" : "s hold"} a lane, so the cap knows about ${
      d.slotted_count === 1 ? "it" : "those"}.</div>`;
  }
  return html;
}

function classWord(h) {
  if (h.activity === "serving") return "daemon, building for a slotted gradle";
  if (h.activity === "daemon") return "daemon, parked";
  if (h.activity === "remnant") {
    return h.age_seconds ? `idle leftover, ${fmtShort(h.age_seconds)} old` : "idle leftover";
  }
  return "building";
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

// Every slots pool after the primary, compact. An empty pool still draws.
function extraLanes(laneActs, prs) {
  const extra = machinePanel("lanes_extra");
  if (!extra.present) return "";
  return (extra.data || []).map(pool => {
    const d = pool.data || {};
    if (!pool.present) return "";
    const acts = laneActs[pool.title] || {};
    const typicals = d.typical || {};
    let out = `<div class="grouph">${esc(pool.title)} ${panelChip(pool)}</div>` + panelNotes(pool);
    if (!d.exists) {
      out += `<div class="note">Nothing has used this pool on this machine yet `
        + `(${esc(d.dir || "its directory")} does not exist), so every lane is free by `
        + `definition rather than by observation.</div>`;
    }
    out += (d.slots || []).map(s => {
      const act = acts[String(s.n)];
      return laneRow(s, d, act && act.wedged ? act : null, typicals[s.label], act, prs, true);
    }).join("");
    if ((d.waiters || []).length) {
      out += `<div class="qhead">Waiting for ${esc(pool.title)}</div>`
        + queueRows(d, control(d));
    }
    return out;
  }).join("");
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

function leaseSection(pools) {
  if (!pools.present) return "";
  const list = pools.data || [];
  // Queues follow every pool's leases, so no lease row lands under a "Waiting for" heading.
  return `<div class="grouph">Pool leases ${panelChip(pools)}</div>` + leaseRows(list)
    + list.filter(p => p.present).map(leaseQueue).join("");
}

function renderMachine() {
  layoutDeck();
  if (!machineShown()) return;
  const { busy, open, read } = renderMachineSummary();
  const lanes = machinePanel("lanes");
  const pools = machinePanel("pools");
  el("machine-chip").innerHTML = read ? `${busy}/${open} lanes` : "";
  dim("panel-machine", lanes);

  if (!lanes.present || !lanes.data) {
    el("machine").innerHTML = panelNotes(lanes) + darkMatter() + providerPanels() + leaseSection(pools);
    return;
  }
  const data = lanes.data || {};
  let html = panelNotes(lanes);
  if (!data.exists) {
    html += `<div class="note"><b>No build has run on this machine yet.</b> `
      + `${esc(data.dir || "the lane directory")} does not exist, so every lane is free by definition rather than by observation.</div>`;
  }
  html += `<div class="grouph">Build lanes ${panelChip(lanes)}</div>`;
  const laneActs = (machinePanel("processes").data || {}).lane_activity || {};
  const typicals = (machinePanel("history").data || {}).typical || {};
  const prs = (STATE && STATE.branch_prs) || {};
  const acts = laneActs[lanes.title] || {};
  const human = ((machinePanel("processes").data || {}).interactive || []).slice();
  html += (data.slots || []).map(s => {
    const act = acts[String(s.n)];
    // The snapshot's order, so this agrees with the outside-the-lanes panel.
    const mine = (s.reserved && !s.occupied) ? human.shift() : null;
    return laneRow(s, data, act && act.wedged ? act : null, typicals[s.label], act, prs,
      !s.occupied && !mine, mine);
  }).join("");
  if (data.reserve) {
    html += `<div class="note">${data.reserve} of ${data.total} lanes is held back for interactive builds. `
      + `Agents fill from the lowest lane, so the top one is what they never reach.</div>`;
  }
  // The queue sits right under the lanes. An alarming outside-the-lanes panel
  // comes next, above the other pools.
  const dm = darkMatter();
  const loud = (machinePanel("processes").data || {}).level === "alarm";
  html += `<div class="grouph">Waiting for a lane</div>` + queueRows(data, control(data));
  if (loud) html += dm;
  html += extraLanes(laneActs, prs);
  if (!loud) html += dm;
  html += providerPanels();
  html += leaseSection(pools);
  el("machine").innerHTML = html;
  fitLabels(el("machine"));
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
