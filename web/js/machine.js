"use strict";

// ---------------------------------------------------------------------------
// Machine: lanes, the queue, pool leases.
// ---------------------------------------------------------------------------
// A lane's honest progress. Percent-complete is not observable from outside a
// build, but how long this label's recent holds took is, so the bar runs against
// that and says so. A label with too little history, or with history too spread
// to point at one number, keeps the budget bar and claims no typical duration.
// A build's origin: which worktree and branch it came from, and the open pull
// request that branch belongs to. Without it a queued row is a pid and a label,
// which does not tell anyone whose work is waiting.
function prChip(branch, prs) {
  const pr = branch ? prs[branch] : null;
  if (!pr) return "";
  return extLink(pr.url, `class="chip prchip" title="${esc(pr.title)}"`, `#${esc(pr.number)}`);
}

// A last resort, past the point two wrapped lines can hold. The informative
// half of a label is often its tail ("… lintDebug"), which a plain end-ellipsis
// throws away, so keep both ends and drop the middle. The whole thing is in the
// row's title either way.
function midEllipsis(text, budget) {
  const s = String(text || "");
  if (s.length <= budget) return s;
  const head = Math.ceil((budget - 1) / 2);
  const tail = Math.floor((budget - 1) / 2);
  return s.slice(0, head) + "…" + s.slice(s.length - tail);
}

// Two wrapped lines are a label's budget, and only a label that overflows them
// loses anything. How much it has to lose is measured, not guessed from a
// character count: the same 45 characters fit or do not depending on where the
// words happen to break, and a guess either shortens labels that fit or leaves
// the CSS clamp to cut the tail this exists to save. The rows that need this at
// all are the few long ones, so the reflow it costs is bounded.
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

// Where a build came from, on its own line under the row's meta: the worktree
// it was started in and the branch it is building. Absent fields are named as
// absent, because a blank line reads as "this build came from nowhere".
function originRow(record) {
  const bits = [];
  if (record.worktree) bits.push(esc(shortPath(record.worktree)));
  if (record.branch) bits.push(esc(record.branch));
  return `<div class="br">${bits.length
    ? bits.join(" · ")
    : `<span class="t-faint">no worktree or branch recorded</span>`}</div>`;
}

function laneProgress(lane, data, typical) {
  const budget = data.long_hold_seconds || 1800;
  const age = lane.since == null ? null : now() - lane.since;
  const recorded = typical && typical.median > 0 ? typical : null;
  // `broad` is the provider saying this label's own samples are too far apart
  // for their middle to be a point estimate (see TYPICAL_MAX_SPREAD in
  // providers/slots.py). The threshold lives there rather than here because it
  // is a judgement about the data, not about wording. What the row then says
  // about it is this function's business. Nothing is measured against that
  // middle: the bar falls back to the pool's budget exactly as it does with no
  // history at all, and the row never goes warn on a delta the samples cannot
  // support. The range is still worth stating, so it is stated in its place.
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

// What the lane's process tree is burning right now, in the same unit the
// outside-the-lanes panel uses. This is the readout the wedge verdict is drawn
// from, so a lane reading "tree idle" explains itself before it goes red.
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
    // A build the user started in an IDE never asks the cap for permission, so
    // the lane it is "in" is still free. It is shown here because this is where
    // someone looks for their own build, and the row says both things at once.
    if (human) return humanLaneRow(lane, human, compact);
    // One line: a free lane has nothing to report, so it takes one row rather
    // than a card's worth of column — six idle cards were most of the panel.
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
  // A lane the board holds to cap this machine carries no build, so it says
  // what it is and stops there. It used to draw as an ordinary holder: a
  // runtime counting the hours since the setting was made, a full budget bar
  // and, once past the pool's mark, a red `wedged` badge telling the reader to
  // kill the board.
  if (lane.held) {
    return `<div class="lane ${compact ? "compact " : ""}held"><div class="n">${lane.n}</div>
      <div class="mid"><b><span class="lbl t-mut">${esc(lane.label || "held by the board")}</span></b>
        <div class="sub">kept out of use so fewer builds run at once</div></div>
      <div class="r"><span class="chip">held</span></div></div>`;
  }
  const dead = lane.alive === false;
  const progress = laneProgress(lane, data, typical);
  const burn = laneBurn(activity);
  // A wedged lane is held by a process that is alive and doing nothing, which
  // is a different failure from a slow build and is drawn as one.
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

// The human's own build, drawn in the reserved lane it is not holding. Accent,
// never a status colour: this is the user working, and it is never a problem.
function humanLaneRow(lane, build, compact) {
  const cores = build.cpu / 100;
  const burning = cores < 0.1
    ? "starting up"
    : `burning ~${cores < 1 ? cores.toFixed(1) : Math.round(cores)} core${cores >= 1.5 ? "s" : ""}`;
  // One IDE build can own several process trees, and they are summed into this
  // one row. Saying how many keeps the pid honest: it names one of them.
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
  control = control || (STATE.capabilities && STATE.capabilities.reprioritize) || {};
  const prs = (STATE && STATE.branch_prs) || {};
  const waiters = data.waiters || [];
  if (!waiters.length) {
    return `<div class="qrow"><span class="p">–</span><div><b class="t-mut">Nobody is waiting</b>
      <div class="sub">every build that asked for a lane got one</div></div><span></span><span></span></div>`;
  }
  const rows = waiters.map(w => {
    const controls = waiterControls(w, control, data.name);
    const meta = [`pid ${w.pid}`, w.priority].filter(Boolean).join(" · ")
      + (w.alive ? "" : " · process gone")
      + (w.malformed ? " · " + w.malformed : "");
    return `<div class="qrow ${w.alive ? "" : "gone"}" title="${esc(w.label || "")}">
      <span class="p">${w.rank == null ? "·" : w.rank}</span>
      <div class="mid"><b><span class="lbl" data-full="${esc(w.label || "unlabelled")}">${esc(w.label || "unlabelled")}</span>${
        prChip(w.branch, prs)}</b>
        <div class="sub">${esc(meta)}</div>
        ${originRow(w)}
        ${w.cap_note ? `<div class="br t-faint">${esc(w.cap_note)}</div>` : ""}</div>
      <span class="w">${ageSpan(w.arrival)}</span>
      <span class="mini">${controls}</span></div>`;
  }).join("");
  return rows + queueNote(waiters, control);
}

function waiterControls(w, control, pool) {
  if (!control.reprioritize) return "";
  if (!w.alive || w.arrival == null) return "";
  if (w.format_version < 2) return `<span class="chip">older script</span>`;
  // Only the waiter itself sets dev-red, and either button would demote it.
  if (w.priority === "dev-red") return "";
  const to = w.priority === "high" ? "normal" : "high";
  const label = w.priority === "high" ? "Lower" : "Bump";
  return `<button class="btn sm" data-prio="${w.pid}" data-arrival="${w.arrival}" data-to="${to}" `
    + `data-from="${esc(w.priority)}" data-pool="${esc(pool || "")}">${label}</button>`;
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

// The panel the live incident asked for: compiles the lane cap never saw.
// Three lanes can read calm while nine uncapped builds drive the load average
// into the hundreds, and that state has to be visible somewhere.
function darkMatter() {
  const p = panel("processes");
  if (!p.present) return "";
  const d = p.data || {};
  let html = `<div class="grouph">Outside the lanes ${panelChip(p)}</div>` + panelNotes(p);
  if (p.ts == null) {
    // Never render the zero before the first read lands: "nothing is running
    // outside the cap" and "nobody has looked yet" are different answers.
    return html + `<div class="note">Reading the process table. `
      + `<code>ps</code> takes a few seconds on a machine that is already loaded, `
      + `which is exactly when this matters.</div>`;
  }
  if (p.error && d.heavy_count == null) return html;
  if (!d.lanes_known) {
    return html + `<div class="note"><b>Cannot tell slotted from unslotted.</b> `
      + `The build lanes are not being read, so there is nothing to compare `
      + `${d.heavy_count || 0} matched process(es) against.</div>`;
  }
  // The headline counts only what is measurably running. A parked daemon and an
  // idle leftover are both real and neither is a build in progress, so each gets
  // its own line rather than inflating one number that then means nothing.
  const running = d.active_count || 0;
  const parked = d.daemon_count || 0;
  const left = d.remnant_count || 0;
  const total = d.unslotted_count || 0;
  // Three states, because there are three different things to say: nothing
  // outside the cap, work outside it on a machine that is coping, and work
  // outside it while the machine is in trouble. Only the last one shouts.
  const hot = d.level === "alarm";
  const load = (d.load || [])[0];
  // The running set's CPU is shown in cores, the same unit as the load average
  // beside it, so the two can be compared without the reader doing arithmetic.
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
    // A daemon doing an admitted build's work is neither idle nor uncapped, so
    // it is said separately from both.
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

// What a row is doing, in the words the panel's own headline uses. A leftover
// says how long it has been sitting there, because that is the evidence for
// calling it one.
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

// A queue's own control capability. A control script can know how to reorder
// the default pool and have no way to name another, and the page must offer
// only what the endpoint will actually accept.
function control(poolName) {
  const queues = ((STATE.capabilities || {}).queues) || [];
  const found = queues.find(q => q.name === poolName);
  return found ? found.control : ((STATE.capabilities || {}).reprioritize || {});
}

// Every slots pool after the primary, drawn beneath it: same rows, same wedge
// and over-typical treatments, smaller. A pool with nothing in it still draws,
// because "no lint is running" is an answer and a missing strip is not.
function extraLanes(laneActs, prs) {
  const extra = panel("lanes_extra");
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
    // Its queue only when someone is in it: an empty queue for a pool whose
    // holds are seconds is noise, not news.
    if ((d.waiters || []).length) {
      out += `<div class="qhead">Waiting for ${esc(pool.title)}</div>`
        + queueRows(d, control(pool.title));
    }
    return out;
  }).join("");
}

/* Lays the deck out around the panels this board has. A board with no machine
   to watch or no merge queue gives their width to what is left, rather than
   drawing an empty column. */
function layoutDeck() {
  const machine = feature("machine"), queue = feature("github");
  el("panel-machine").hidden = !machine;
  el("panel-mq").hidden = !queue;
  el("deckmain").classList.toggle("no-machine", !machine);
  el("deckmain").classList.toggle("no-mq", !queue);
}

// The device pools, under their heading, or nothing on a board that has none.
function leaseSection(pools) {
  if (!pools.present) return "";
  return `<div class="grouph">Pool leases ${panelChip(pools)}</div>` + leaseRows(pools.data || []);
}

function renderMachine() {
  layoutDeck();
  if (!feature("machine")) return;
  const lanes = panel("lanes");
  const pools = panel("pools");
  el("machine-chip").innerHTML = lanes.present && lanes.data
    ? `${(lanes.data.slots || []).filter(s => s.occupied && s.alive !== false).length}/${
        (lanes.data.slots || []).length} lanes`
    : "";
  dim("panel-machine", lanes);

  if (!lanes.present) {
    el("machine").innerHTML = darkMatter() + devLane() + leaseSection(pools);
    return;
  }
  const data = lanes.data || {};
  let html = panelNotes(lanes);
  if (!data.exists) {
    html += `<div class="note"><b>No build has run on this machine yet.</b> `
      + `${esc(data.dir || "the lane directory")} does not exist, so every lane is free by definition rather than by observation.</div>`;
  }
  html += `<div class="grouph">Build lanes ${panelChip(lanes)}</div>`;
  const laneActs = (panel("processes").data || {}).lane_activity || {};
  const typicals = (panel("history").data || {}).typical || {};
  const prs = (STATE && STATE.branch_prs) || {};
  const acts = laneActs[lanes.title] || {};
  const human = ((panel("processes").data || {}).interactive || []).slice();
  html += (data.slots || []).map(s => {
    const act = acts[String(s.n)];
    // Same order the snapshot used when it decided which of these to take out
    // of the outside-the-lanes panel, so the two can never disagree.
    const mine = (s.reserved && !s.occupied) ? human.shift() : null;
    // A free lane draws slim and a working one draws the full card, so the
    // panel is dense when the machine is idle and grows exactly where there is
    // something to read.
    return laneRow(s, data, act && act.wedged ? act : null, typicals[s.label], act, prs,
      !s.occupied && !mine, mine);
  }).join("");
  if (data.reserve) {
    html += `<div class="note">${data.reserve} of ${data.total} lanes is held back for interactive builds. `
      + `Agents fill from the lowest lane, so the top one is what they never reach.</div>`;
  }
  // The queue always sits immediately under the lanes, because the two are one
  // question — what is running, and what is waiting to. Splitting them pushed the
  // queue off the bottom of the panel exactly when the machine was busy enough
  // for it to matter, which is when someone is looking for it.
  //
  // Loudness still buys the outside-the-lanes panel its position, just one place
  // later: directly under the queue rather than above it, so it is still the
  // first thing after the lane story rather than sitting below every pool.
  const dm = darkMatter();
  const loud = (panel("processes").data || {}).level === "alarm";
  html += `<div class="grouph">Waiting for a lane</div>` + queueRows(data, control(data.name));
  if (loud) html += dm;
  // Every further pool, in the same idiom at a smaller size. Its holds are
  // seconds rather than half an hour, so the rows are compact, but a wedge or a
  // hold past its own pool's typical reads exactly as it does above.
  html += extraLanes(laneActs, prs);
  if (!loud) html += dm;
  html += devLane();
  html += leaseSection(pools);
  el("machine").innerHTML = html;
  fitLabels(el("machine"));
}

// The daily dev lane (scripts/dev-lane.sh): what it last decided about
// origin/dev, and the dev-red claims every gate reads. Nothing when the board
// is not configured for it.
const LANE_TONE = { green: "ok", flake: "ok", red: "bad", blocked: "warn" };
function devLane() {
  const p = panel("exec:dev-lane");
  if (!p.present) return "";
  let html = `<div class="grouph">Dev lane ${panelChip(p)}</div>` + panelNotes(p);
  const d = (p.data && p.data.payload) || null;
  if (!d) return html;
  const run = d.running;
  html += run
    ? `<div class="note">Running ${esc(run.doing || "")} at <code>${esc((run.sha || "").slice(0, 10))}</code>`
      + `${run.since ? ` for ${fmtAge(now() - run.since)}` : ""}.</div>`
    : `<div class="note">Idle until the next 05:00 pass.</div>`;
  for (const [half, info] of Object.entries(d.halves || {})) {
    const last = info.last;
    const word = last ? last.verdict : "never run";
    const where = last ? ` at <code>${esc(last.sha.slice(0, 10))}</code>, ${fmtAge(now() - last.ts)} ago` : "";
    const detail = last && last.detail ? ` · ${esc(last.detail)}` : "";
    html += `<div class="note"><b>${esc(half)}</b> <span class="chip ${LANE_TONE[word] || ""}">${esc(word)}</span>${where}${detail}</div>`;
  }
  const claims = (d.claims || []).filter(c => c.status !== "fixed");
  html += claims.length
    ? claims.map(c => `<div class="note"><span class="chip ${c.status === "confirmed" ? "bad" : "warn"}">dev-red ${esc(c.status)}</span> `
      + `<code>${esc(c.id)}</code> (${esc(c.half)})${c.note ? ` · ${esc(c.note)}` : ""}</div>`).join("")
    : `<div class="note">No dev-red claim is open.</div>`;
  return html;
}
