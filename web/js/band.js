"use strict";

// ---------------------------------------------------------------------------
// Band
// ---------------------------------------------------------------------------
function renderBand() {
  const project = STATE.project || {};
  el("proj").textContent = project.name || "board";
  const bits = [];
  if (project.repo) bits.push(project.repo);
  if (project.trunk) bits.push(project.trunk);
  bits.push(fmtClock(now()));
  el("ident-meta").textContent = bits.join(" · ");

  const accent = project.accent || {};
  const theme = document.documentElement.getAttribute("data-theme");
  const colour = theme === "night" ? accent.night : accent.day;
  if (colour) document.documentElement.style.setProperty("--accent", colour);

  renderAccounts();
  renderDevRed();
  renderCoordinator();

  renderModels();
  renderLanes();
  // Chrome like the model pickers, and drawn from the same place for the same
  // reason: the work panel is rebuilt from the merge queue's own pass, and a
  // control that only exists sometimes must not depend on which pass ran.
  renderTrash();

  el("link").className = "link" + (CONNECTION.tone ? " " + CONNECTION.tone : "");
  // The viewport rides in the title text because a layout that does not fit is
  // otherwise unreportable: it looks identical whether the window is small, the
  // page is zoomed, or the board has a bug, and only these numbers tell them
  // apart. `fits` compares the document against the window, so a board that has
  // outgrown its window says so rather than leaving it to be noticed.
  // Two viewports, and telling them apart is the whole diagnosis. CSS lays out
  // against the layout viewport (`clientWidth`); the window shows the visual
  // one (`innerWidth`), which pinch magnification shrinks without reflowing
  // anything. When the visual viewport is the smaller, the board is laid out
  // correctly at a width the screen is simply not showing all of — a browser
  // state, not a layout fault, and indistinguishable from one until it is
  // named. The net `outerWidth / innerWidth` ratio hides it precisely because
  // page zoom out and magnification in cancel in that quotient.
  const d = document.documentElement;
  const magnified = d.clientWidth > window.innerWidth + 1 || d.clientHeight > window.innerHeight + 1;
  const outgrown = d.scrollWidth > d.clientWidth + 1 || d.scrollHeight > d.clientHeight + 1;
  const fits = !magnified && !outgrown;
  const ratio = Math.round((window.outerWidth / window.innerWidth) * 100);
  el("link").title = `layout viewport ${d.clientWidth}x${d.clientHeight}`
    + ` · visible ${window.innerWidth}x${window.innerHeight}`
    + ` · page ${d.scrollWidth}x${d.scrollHeight}`
    + ` · ${fits ? "fits" : magnified ? "MAGNIFIED — press ⌘0, then pinch out to reset" : "DOES NOT FIT"}`
    + (ratio > 105 || ratio < 95 ? ` · net zoom ~${ratio}%` : "");
  // The build stamp is shown, not hidden in a tooltip: an old tab renders new
  // data through old markup, so "is the page in front of me the current one"
  // is otherwise unanswerable from the screen.
  const build = (STATE && STATE.page_version) ? " · b" + String(STATE.page_version).slice(-4) : "";
  el("link").innerHTML = `<span class="dot ${CONNECTION.ok ? "ok" : "bad"}"></span>${esc(CONNECTION.message)}${esc(build)}`
    + (fits ? "" : magnified
      ? ` <span class="mono" style="color:var(--warn)">· magnified: showing ${window.innerWidth}x${window.innerHeight} of ${d.clientWidth}x${d.clientHeight} — ⌘0, then pinch out</span>`
      : ` <span class="mono" style="color:var(--warn)">· ${d.scrollWidth}x${d.scrollHeight} in ${d.clientWidth}x${d.clientHeight}</span>`);
}

// ---------------------------------------------------------------------------
// A red dev
// ---------------------------------------------------------------------------
/* One line in the band while `dev` is red: how many claims are open, whether the
   lead session fixing them is alive, their fix PRs, and how many converges are
   parked waiting on them. Silent while `dev` is green, since a chip that is
   always there is one the reader stops seeing. Absent says so, rather than
   reading as green, except on a board whose config never asked for it. */
const DEVRED_LEAD = {
  working: "lead working", resting: "lead resting", asking: "lead is asking, open it",
  moving: "lead moving accounts", ended: "lead died", absent: "no lead",
};
function devRedLine(p, pulls, now) {
  if (!p.present) {
    if (/\[dev_red\]/.test(p.reason || "")) return null;
    return { tone: "absent", text: "dev-red record not readable", title: p.reason || "" };
  }
  const data = p.data || {};
  const claims = data.claims || [];
  const waiting = pulls.filter(pr => ((pr.pr_run || {}).stop === "base-broken"));
  if (!claims.length && !waiting.length) return null;
  const sup = data.supervisor || {};
  const bits = [];
  if (claims.length) {
    const suspected = claims.filter(c => c.status === "suspected").length;
    bits.push(`dev red · ${claims.length} claim${claims.length === 1 ? "" : "s"}`
      + (suspected ? ` (${suspected} suspected)` : ""));
  } else {
    bits.push("dev fixed");
  }
  if (data.lead_enabled && claims.length) {
    let lead = DEVRED_LEAD[sup.lead] || "lead starting";
    if ((sup.lead === "ended" || sup.lead === "absent") && sup.next_spawn_at > now)
      lead = `lead restarts in ${fmtShort(sup.next_spawn_at - now)}`;
    bits.push(lead);
  }
  const fixes = [...new Set(claims.map(c => c.fix_pr).filter(Boolean))];
  if (fixes.length) bits.push("fix " + fixes.map(n => `#${n}`).join(" "));
  if (waiting.length) bits.push(`${waiting.length} converge${waiting.length === 1 ? "" : "s"} waiting`);
  const ids = claims.map(c => `${c.id} (${c.status}${c.owner_alive ? "" : ", owner gone"})`);
  const title = (ids.length ? "Open claims: " + ids.join(", ") + ". " : "")
    + (sup.error ? `Last lead start failed: ${sup.error}. ` : "")
    + (data.lead_enabled ? "Click to open the lead session." : "");
  return { tone: claims.length ? "" : "waiting", text: bits.join(" · "), title };
}
/* The coordinator in the band: what it last reported as ready to merge and as
   waiting on the operator, whether it is alive, and what the board's own hourly
   read found wrong with the machine. Hidden on a board whose config has not
   enabled it. */
const COORD_SESSION = "patchly-coordinator";
const COORD_STATE = {
  asking: "has a menu open", ended: "stopped", absent: "not running", moving: "moving accounts",
};
function coordLine(c, now) {
  if (!c) return null;
  const sup = c.supervisor || {};
  const report = c.report || {};
  const needs = report.needs_you || [];
  const ready = report.merge_ready || [];
  const machine = (sup.machine || {}).problems || [];
  const bits = ["Coordinator", ...machine.map(p => p.text)];
  if (ready.length) bits.push(`${ready.length} ready`);
  if (needs.length) bits.push(`${needs.length} need${needs.length === 1 ? "s" : ""} you`);
  let state = COORD_STATE[sup.state];
  if ((sup.state === "ended" || sup.state === "absent") && sup.next_spawn_at > now)
    state = `restarts in ${fmtShort(sup.next_spawn_at - now)}`;
  if (state) bits.push(state);
  const order = report.merge_order || [];
  const lines = machine.map(p => `Machine: ${p.text}.`);
  if (report.summary) lines.push(report.summary);
  if (order.length) lines.push("Merge order: " + order.map(n => `#${n}`).join(" → "));
  for (const n of needs) lines.push((n.pr ? `#${n.pr}: ` : "") + n.question);
  if (sup.error) lines.push(`Last start failed: ${sup.error}`);
  if (sup.passed_at) lines.push(`Last pass ${fmtShort(now - sup.passed_at)} ago.`);
  lines.push("Click to open the coordinator.");
  const tone = needs.length || machine.length || sup.state === "asking" || sup.state === "ended"
    ? "needs" : "";
  return { tone, text: bits.join(" · "), title: lines.join("\n") };
}
function renderCoordinator() {
  const node = el("coordbtn");
  const line = coordLine(STATE && STATE.coordinator, now());
  node.hidden = !line;
  if (!line) return;
  node.className = `runnerbtn coord ${line.tone}`;
  node.textContent = line.text;
  node.title = line.title;
}

function renderDevRed() {
  const node = el("devred");
  if (!node) return;
  const line = devRedLine(panel("dev_red"), (STATE && STATE.pulls) || [], now());
  node.hidden = !line;
  if (!line) return;
  node.className = `runnerbtn devred ${line.tone}`;
  node.textContent = line.text;
  node.title = line.title;
}

// ---------------------------------------------------------------------------
// Claude accounts
// ---------------------------------------------------------------------------
// A chip in the band names the account every session is on, and opens a panel
// listing the rest. Picking one asks the server to switch, which swaps the
// login a newly started Claude reads. A running Claude keeps its login for hours,
// so the board restarts each running session on its own conversation once it is
// at rest, and the chip and panel say how far that has got.
const ACCOUNT_STALE = 35 * 60;
const ACCOUNT_DAYS = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"];
const ACCOUNT_MONTHS = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];
// The plan types a subscription leaves behind. Anything else on a profile that
// was read means the subscription has run out. An empty type is a profile never
// read, which says nothing either way.
const ACCOUNT_PAID_TYPES = ["claude_max", "claude_pro", "claude_team", "claude_enterprise"];
const REFRESH_SVG = `<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M13.5 8a5.5 5.5 0 1 1-1.7-3.97"/><path d="M13.6 2.6v3.3h-3.3"/></svg>`;
let ACCOUNT_SWITCH = null;
let ACCOUNT_LANDED = null;
let ACCOUNT_HTML = null;
let ACCOUNT_FAIL_TIMER = null;
let ACCOUNT_OPEN = false;
// The board's move of running sessions onto the account last switched to, as
// the workflow poll reported it. Null when no move is in progress or recent.
let ACCOUNT_MOVE = null;

function accountWindow(w, t) {
  const pct = Math.max(0, Math.min(100, Math.round(Number(w.used_percentage) || 0)));
  // A window whose reset time has passed is empty now, whatever it last said.
  if (w.resets_at && w.resets_at <= t) return { pct: 0, was: pct, reset: true, at: null };
  return { pct, at: w.resets_at || null };
}

/* The next day a monthly subscription that began at `started` bills again.

   Only the start is known: nothing on this machine says whether a plan is billed
   monthly or yearly, or has been cancelled, so this is the day a monthly plan
   renews on. A month too short for the start day bills on its last day, as
   Stripe does. */
function accountRenewal(started, t) {
  const start = new Date(started || "");
  if (isNaN(start.getTime())) return null;
  const now = new Date(t * 1000);
  for (let ahead = 0; ahead < 2; ahead++) {
    const year = now.getFullYear(), month = now.getMonth() + ahead;
    const last = new Date(year, month + 1, 0).getDate();
    const at = new Date(year, month, Math.min(start.getDate(), last), start.getHours(), start.getMinutes());
    if (at > now) return at;
  }
  return null;
}

function accountView(a, t) {
  const v = { name: a.name, plan: a.plan || "", email: a.email || "", active: !!a.active };
  const type = a.plan_type || "";
  v.lapsed = !!a.logged_in && type !== "" && !ACCOUNT_PAID_TYPES.includes(type);
  const renews = v.lapsed ? null : accountRenewal(a.subscribed_at, t);
  v.renews = renews ? `${renews.getDate()} ${ACCOUNT_MONTHS[renews.getMonth()]}` : "";
  if (!a.logged_in) return Object.assign(v, { kind: "nologin", room: -1 });
  // Its saved login is on disk but stopped answering at the last check. Its
  // numbers are from before then, so they are not shown as if it could work.
  if (a.probe_failed_at) return Object.assign(v, { kind: "dead", room: -1 });
  const l = a.limits;
  if (!l || !l.seven_day) return Object.assign(v, { kind: "never", room: -1 });
  const w = accountWindow(l.seven_day, t);
  const blocked = w.pct >= 100;
  return Object.assign(v, {
    kind: "ok", updated: l.updated_at, stale: t - l.updated_at > ACCOUNT_STALE, w, blocked,
    until: blocked ? w.at : null, room: blocked ? 0 : 100 - w.pct,
  });
}

const accountTone = p => (p >= 90 ? "bad" : p >= 70 ? "warn" : "");
const accountDay = ts => `${ACCOUNT_DAYS[new Date(ts * 1000).getDay()]} ${fmtClock(ts)}`;
// A countdown the age ticker keeps current. Rendered empty and filled in after
// insertion, so the markup is the same from one poll to the next and a redraw
// does not steal focus from a row every two seconds.
const untilSpan = ts => `<span class="until-live" data-until="${ts}"></span>`;

// Within a day a countdown, further out the weekday and time it resets.
function resetText(w, t) {
  if (w.reset) return `<span class="done" title="was ${w.was}% when last checked">reset</span>`;
  if (!w.at) return "";
  return w.at - t < 86400
    ? `<span class="rw">resets in </span>${untilSpan(w.at)}`
    : `<span class="rw">resets </span>${accountDay(w.at)}`;
}

function accountMeter(key, w, v, t) {
  return `<span class="m"><em>${key}</em>`
    + `<span class="bar${v.stale ? " stale" : ""}"><i class="${accountTone(w.pct)}" style="width:${w.pct}%"></i></span>`
    + `<span class="pct ${accountTone(w.pct)}">${w.pct}%</span><span class="rs">${resetText(w, t)}</span></span>`;
}

function accountTitle(v, failed) {
  let title = [v.email, v.plan].filter(Boolean).join(", ");
  if (v.renews) title += `. Renews ${v.renews}, counted monthly from when the subscription began`;
  if (v.lapsed) title += ". Its plan is no longer a paid one, so the subscription has ended";
  if (v.blocked) title += `. Out of weekly usage until ${accountDay(v.until)}: switching is allowed, but sessions stall until then`;
  if (v.stale) title += ". These numbers are over 35 minutes old";
  if (v.kind === "dead") title += ". The last check could not get a reply through its saved login";
  if (failed) title += `. Switch failed: ${ACCOUNT_SWITCH.failed}`;
  return title;
}

function accountRow(v, t, busy) {
  const pending = !!(ACCOUNT_SWITCH && ACCOUNT_SWITCH.to === v.name && !ACCOUNT_SWITCH.failed);
  const failed = !!(ACCOUNT_SWITCH && ACCOUNT_SWITCH.to === v.name && ACCOUNT_SWITCH.failed);
  const cls = ["arow", v.kind === "ok" ? "" : v.kind, v.active ? "active" : "",
    pending ? "pending" : "", failed ? "failed" : "",
    ACCOUNT_LANDED === v.name ? "landed" : ""].join(" ");
  let tag = "";
  if (pending) tag = `<span class="tag busy">switching…</span>`;
  else if (failed) tag = `<span class="tag fail">failed</span>`;
  else if (v.active) tag = `<span class="tag use">in use</span>`;
  else if (v.blocked) tag = `<span class="tag out">out</span>`;
  else if (v.kind === "dead") tag = `<span class="tag out">needs login</span>`;
  else if (v.suggested) tag = `<span class="tag next">best next</span>`;
  const can = v.kind !== "nologin" && !v.active && !busy;
  const go = can ? `<span class="go">${v.blocked ? "use anyway" : "use this"}</span>` : "";
  const plan = v.lapsed ? `<span class="plan ended">no paid plan</span>`
    : v.plan ? `<span class="plan">${esc(v.plan)}${v.renews ? ` · renews ${v.renews}` : ""}</span>` : "";
  const head = `<span class="nm">${esc(v.name)}${plan}</span>${tag}${go}`;
  let body;
  if (v.kind === "nologin") {
    body = `<span class="why">Not logged in. Run <code>claude-account ${esc(v.name)}</code> in a terminal.</span>`;
  } else if (v.kind === "never") {
    body = `<span class="why">Logged in, no numbers yet. <button data-act="refresh">Check now</button></span>`;
  } else if (v.kind === "dead") {
    body = v.active
      ? `<span class="why">Its login stopped working. Run <code>/login</code> in any session, then <button data-act="refresh">Check now</button></span>`
      : `<span class="why">Its saved login stopped working. Run <code>claude-account ${esc(v.name)}</code> in a terminal and <code>/login</code>, then <button data-act="refresh">Check now</button></span>`;
  } else {
    body = accountMeter("wk", v.w, v, t);
  }
  return `<div class="${cls}" role="radio" aria-checked="${v.active}" tabindex="${v.kind === "nologin" ? -1 : 0}"`
    + ` data-k="${esc(v.name)}"${can ? ` data-to="${esc(v.name)}"` : ""}${busy && !v.active ? ` aria-disabled="true"` : ""}`
    + ` title="${esc(accountTitle(v, failed))}">${head}${body}</div>`;
}

// Every idle account that cannot be picked until it is logged in again, as one
// row, so the accounts that can take sessions stay at a glance.
function accountLoginRow(out) {
  if (!out.length) return "";
  const cmds = out.map(v => `<code>claude-account ${esc(v.name)}</code>`);
  const run = cmds.length > 1 ? `${cmds.slice(0, -1).join(", ")} or ${cmds.at(-1)}` : cmds[0];
  const title = out.map(v => [v.name, v.plan].filter(Boolean).join(", ")).join("\n");
  return `<div class="arow nologin" data-k="nologin" title="${esc(title)}">`
    + `<span class="nm">Not logged in</span>`
    + `<span class="why">Run ${run} in a terminal and <code>/login</code>, then <button data-act="refresh">Check now</button></span></div>`;
}

const chipMeter = (key, w) => `<span class="met"><em>${key}</em>`
  + `<span class="bar"><i class="${accountTone(w.pct)}" style="width:${w.pct}%"></i></span>`
  + `<span class="pct ${accountTone(w.pct)}">${w.pct}%</span></span>`;

// The chip: who every session is on, and how close that account's week is to
// the limit that would stall them.
/* What the move of running sessions has done, in words.

   A switch only reaches a Claude started after it, so the board restarts each
   running session on its own conversation once it has finished what it was
   doing. That can take a while for a busy session, and a session with no saved
   conversation is never restarted at all, so both are said rather than left to
   be discovered as a bill on the old account. */
function accountMoveText(move) {
  if (!move || !move.total) return null;
  const waiting = Object.entries(move.waiting || {});
  const left = move.left || [];
  const remaining = move.finished_at ? 0 : (move.owed ?? 0);
  const settled = Math.max(0, move.total - remaining - left.length);
  const noun = n => (n === 1 ? "session" : "sessions");
  const stays = left.length === 1 ? "stays" : "stay";
  let line;
  if (move.reason === "login") {
    // A session started before the Mac's current login has lost its network
    // lookups and keychain, so it cannot reach GitHub until restarted.
    line = move.finished_at
      ? `Restarted ${move.moved} ${noun(move.moved)} started before this Mac login, so they can reach GitHub again.`
      : `Restarting sessions started before this Mac login, which cannot reach GitHub: ${settled} of ${move.total} done`
        + (waiting.length ? `, ${waiting.length} still finishing their work.` : ".");
    if (left.length) {
      line += ` ${left.length} could not be restarted and ${stays} cut off until restarted by hand.`;
    }
  } else {
    line = move.finished_at
      ? `Moved ${move.moved} running ${noun(move.moved)} onto ${move.account}.`
      : `Moving running sessions onto ${move.account}: ${settled} of ${move.total} done`
        + (waiting.length ? `, ${waiting.length} still finishing their work.` : ".");
    if (left.length) {
      line += ` ${left.length} could not be moved and ${stays} on the previous account until restarted.`;
    }
  }
  const tip = [
    ...waiting.map(([name, why]) => `${name}: ${why}`),
    ...left.map(l => `${l.name}: not moved, ${l.reason}`),
  ].join("\n");
  return { line, tip, remaining };
}

function accountChip(vs, refreshing) {
  const pending = ACCOUNT_SWITCH && !ACCOUNT_SWITCH.failed ? ACCOUNT_SWITCH.to : null;
  const failed = ACCOUNT_SWITCH && ACCOUNT_SWITCH.failed ? ACCOUNT_SWITCH.to : null;
  const live = vs.find(v => v.active);
  const v = pending ? vs.find(x => x.name === pending) : live;
  const cls = ["acct-chip", ACCOUNT_OPEN ? "open" : "", pending ? "busy" : "", failed ? "failed" : "",
    !pending && v && (v.blocked || v.kind === "dead") ? "out" : "", !pending && v && v.stale ? "stale" : ""].join(" ");
  let met = "";
  let title;
  if (pending) {
    met = `<span class="met">switching…</span>`;
    title = `Moving every session onto ${pending}`;
  } else if (!v) {
    met = `<span class="met">none in use</span>`;
    title = "No account is in use. Pick one for every session to run on.";
  } else if (v.kind === "ok") {
    met = chipMeter("wk", v.w);
    const rest = accountTitle(v, false);
    title = `Every session runs on ${v.name}. Weekly ${v.w.pct}% used`
      + (v.w.at ? `, resetting ${accountDay(v.w.at)}` : "") + (rest ? `. ${rest}` : "");
  } else if (v.kind === "dead") {
    met = `<span class="met">needs login</span>`;
    title = `Every session runs on ${v.name}, and its login stopped working. Run /login in any session.`;
  } else {
    met = `<span class="met">${v.kind === "nologin" ? "not logged in" : "no numbers yet"}</span>`;
    title = `Every session runs on ${v.name}. ${v.kind === "nologin"
      ? `It is not logged in — run claude-account ${v.name} in a terminal.` : "Its limits have not been checked yet."}`;
  }
  const move = accountMoveText(ACCOUNT_MOVE);
  if (move && move.remaining && !pending) {
    met += `<span class="met">${ACCOUNT_MOVE.reason === "login" ? "restarting" : "moving"} ${move.remaining}</span>`;
    title += `. ${move.line}`;
  }
  const tail = refreshing ? `<span class="spin" aria-hidden="true">${REFRESH_SVG}</span>`
    : `<span class="caret" aria-hidden="true">▾</span>`;
  return `<button class="${cls}" id="acct-chip" data-k="chip" aria-expanded="${ACCOUNT_OPEN}" title="${esc(title)}">`
    + `<span class="who">${esc(v ? v.name.split("@")[0] : "Claude")}</span>${met}${tail}</button>`;
}

// Draws the chip, and the panel behind it while it is open. A board with no
// [accounts] tool draws nothing and the band is exactly what it was.
function renderAccounts() {
  const p = panel("accounts");
  const data = p.present && p.ok && p.data;
  const box = el("accounts");
  if (!data || !Array.isArray(data.accounts) || !data.accounts.length) {
    box.hidden = true;
    ACCOUNT_OPEN = false;
    ACCOUNT_HTML = null;
    return;
  }
  const t = now();
  const vs = data.accounts.map(a => accountView(a, t));
  // The suggestion is the idle account with the most weekly room.
  const best = vs.filter(v => !v.active && v.kind === "ok" && !v.blocked).sort((x, y) => y.room - x.room)[0];
  if (best) best.suggested = true;
  const busy = !!(ACCOUNT_SWITCH && !ACCOUNT_SWITCH.failed);
  const checked = vs.filter(v => v.kind === "ok").map(v => v.updated);
  const label = data.refreshing ? "Checking every account's limits…" : "Check every account's limits now";
  let html = accountChip(vs, data.refreshing);
  if (ACCOUNT_OPEN) {
    const out = vs.filter(v => !v.active && (v.kind === "nologin" || v.kind === "dead"));
    const age = checked.length
      ? `<span class="checked${vs.some(v => v.stale) ? " stale" : ""}">${ageSpan(Math.min(...checked), "", true)} ago</span>`
      : "";
    html += `<div class="acct-pop"><div class="acct-head"><span>Claude accounts</span>${age}`
      + `<button class="acct-refresh${data.refreshing ? " spin" : ""}" data-act="refresh" data-k="refresh"`
      + ` title="${label}" aria-label="${label}">${REFRESH_SVG}</button></div>`
      + `<div class="acct-rows${busy ? " locked" : ""}" role="radiogroup" aria-label="Claude account for every session">`
      + vs.filter(v => !out.includes(v)).map(v => accountRow(v, t, busy)).join("")
      + accountLoginRow(out) + `</div>`
      + (() => {
        const move = accountMoveText(ACCOUNT_MOVE);
        return move
          ? `<div class="acct-foot" title="${esc(move.tip)}">${esc(move.line)}</div></div>`
          : `<div class="acct-foot">Picking one starts new sessions on it at once. Running sessions move over one by one, each once it has finished what it is doing.</div></div>`;
      })();
  }
  box.hidden = false;
  if (html !== ACCOUNT_HTML) {
    const focused = document.activeElement && box.contains(document.activeElement) ? document.activeElement.dataset.k : null;
    box.innerHTML = html;
    ACCOUNT_HTML = html;
    if (focused) {
      const back = box.querySelector(`[data-k="${CSS.escape(focused)}"]`);
      if (back) back.focus({ preventScroll: true });
    }
    tickAges();
  }
}

function toggleAccounts(open) {
  const next = open === undefined ? !ACCOUNT_OPEN : open;
  if (next === ACCOUNT_OPEN) return;
  ACCOUNT_OPEN = next;
  if (STATE) renderAccounts();
}

// Closing puts the focus back on the chip that opened it, so dismissing the
// panel from the keyboard does not drop the caret at the top of the page.
function closeAccounts() {
  const focused = document.activeElement && el("accounts").contains(document.activeElement);
  toggleAccounts(false);
  const chip = el("accounts").querySelector("#acct-chip");
  if (focused && chip) chip.focus({ preventScroll: true });
}

async function accountPost(body) {
  const res = await fetch("/api/account", {
    method: "POST",
    headers: { "Content-Type": "application/json", "X-Board-Token": TOKEN },
    body: JSON.stringify(body),
  });
  const reply = await res.json().catch(() => ({}));
  return { ok: res.ok && reply.ok, message: reply.message || reply.error || `the board refused this (${res.status})` };
}

async function switchAccount(to) {
  const p = panel("accounts");
  const data = p.present && p.data;
  if (!data || (ACCOUNT_SWITCH && !ACCOUNT_SWITCH.failed) || data.active === to) return;
  const from = data.active;
  const target = (data.accounts || []).find(a => a.name === to);
  const view = target ? accountView(target, now()) : null;
  clearTimeout(ACCOUNT_FAIL_TIMER);
  ACCOUNT_SWITCH = { to, failed: null };
  renderAccounts();
  let result;
  try {
    result = await accountPost({ op: "use", name: to });
  } catch (err) {
    result = { ok: false, message: `the board could not reach the server: ${err}` };
  }
  if (result.ok) {
    ACCOUNT_SWITCH = null;
    ACCOUNT_LANDED = to;
    // The panel was a menu and the pick is made: close it, and let the chip
    // carry the account that was chosen.
    ACCOUNT_OPEN = false;
    setTimeout(() => { ACCOUNT_LANDED = null; ACCOUNT_HTML = null; if (STATE) renderAccounts(); }, 1000);
    // Carried locally too, so the polls before the next snapshot do not flash
    // the previous account back as the one in use.
    data.active = to;
    for (const a of data.accounts) a.active = a.name === to;
    const out = view && view.blocked
      ? ` ${to} is out of weekly usage until ${accountDay(view.until)}, so sessions stall until then.`
      : "";
    toast(result.message + out, from ? () => switchAccount(from) : null, !!out, from ? `Back to ${from}` : null);
  } else {
    ACCOUNT_SWITCH = { to, failed: result.message };
    ACCOUNT_FAIL_TIMER = setTimeout(() => { ACCOUNT_SWITCH = null; if (STATE) renderAccounts(); }, 15000);
    toast(`Switch to ${to} failed: ${result.message}. Sessions stay on ${from}.`, () => switchAccount(to), true, "Retry");
  }
  renderAccounts();
  ETAG = null;
  poll();
}

async function refreshAccounts() {
  let result;
  try {
    result = await accountPost({ op: "refresh" });
  } catch (err) {
    result = { ok: false, message: `the board could not reach the server: ${err}` };
  }
  toast(result.message, null, !result.ok);
  ETAG = null;
  poll();
}

el("accounts").addEventListener("click", e => {
  if (e.target.closest("#acct-chip")) {
    toggleAccounts();
    return;
  }
  const act = e.target.closest("[data-act]");
  if (act) {
    e.stopPropagation();
    if (act.dataset.act === "refresh") refreshAccounts();
    return;
  }
  const row = e.target.closest("[data-to]");
  if (row) switchAccount(row.dataset.to);
});
el("accounts").addEventListener("keydown", e => {
  const row = e.target.closest(".arow");
  if (!row) return;
  if ((e.key === "Enter" || e.key === " ") && row.dataset.to) {
    e.preventDefault();
    switchAccount(row.dataset.to);
  }
  if (e.key === "ArrowDown" || e.key === "ArrowUp") {
    const all = Array.from(el("accounts").querySelectorAll(".arow[tabindex='0']"));
    const i = all.indexOf(row);
    const next = all[(i + (e.key === "ArrowDown" ? 1 : all.length - 1)) % all.length];
    if (next) { e.preventDefault(); next.focus(); }
  }
});
// A panel over the board is dismissed by looking away from it, the way the
// board's other overlays are. Read in the capture phase, before the handlers
// above redraw the box: a redraw detaches the node that was clicked, and a
// detached node reports no ancestor, so by the bubble phase the click that
// opened the panel reads as one outside it and closes it again.
document.addEventListener("click", e => {
  if (ACCOUNT_OPEN && !e.target.closest(".accts")) closeAccounts();
}, true);

// ---------------------------------------------------------------------------
// Fit report: what this layout is actually doing, in this browser.
// ---------------------------------------------------------------------------
// A headless render of this same markup reported "fits" while the window on the
// desk did not, and there is no way to tell those apart from the outside. So the
// page measures itself where it is really running and posts the numbers back.
// The breakpoints it reports are the point: the board folds rather than
// overflows, so a wrong layout is silent unless the fold is named.
const FIT_QUERIES = ["(max-width: 1320px)", "(max-width: 1240px)", "(max-width: 1040px)"];

function fitReport() {
  const d = document.documentElement;
  const regions = [];
  for (const sel of [".deck", ".band", ".main", ".panel", ".buckets", ".bucket .list", ".runner"]) {
    document.querySelectorAll(sel).forEach((n, i) => {
      const r = n.getBoundingClientRect();
      // Both axes of both questions: a region can spill its own box (content
      // wider than the scroller) or spill the window (its box past the edge),
      // and only the second is what "does not fit the screen" means.
      if (n.scrollWidth <= n.clientWidth && n.scrollHeight <= n.clientHeight
        && r.right <= window.innerWidth + 1 && r.bottom <= window.innerHeight + 1) return;
      regions.push({
        sel: sel + (i ? `[${i}]` : ""),
        scroll: [n.scrollWidth, n.scrollHeight], client: [n.clientWidth, n.clientHeight],
        rect: [Math.round(r.left), Math.round(r.top), Math.round(r.right), Math.round(r.bottom)],
      });
    });
  }
  return {
    view: el("runner") && !el("runner").hidden ? "runner" : "board",
    inner: [window.innerWidth, window.innerHeight],
    outer: [window.outerWidth, window.outerHeight],
    screen: [screen.width, screen.height],
    doc: [d.scrollWidth, d.scrollHeight], client: [d.clientWidth, d.clientHeight],
    dpr: window.devicePixelRatio,
    zoom: Math.round((window.outerWidth / window.innerWidth) * 100),
    breakpoints: FIT_QUERIES.filter(q => matchMedia(q).matches),
    ua: navigator.userAgent,
    regions,
  };
}

// The banner is `position: fixed`, so the browser lays it out against the
// layout viewport; `visualViewport.offset*` is the gap between that origin and
// the one the screen is actually showing, so translating by it parks the
// banner in the corner the reader is looking at, wherever they have panned to.
function placeMagWarning() {
  const node = el("magwarn");
  if (!node) return;
  const d = document.documentElement;
  const vv = window.visualViewport;
  const on = d.clientWidth > window.innerWidth + 1 || d.clientHeight > window.innerHeight + 1;
  node.classList.toggle("on", on);
  if (!on) return;
  node.innerHTML = `<span>This page is <b>magnified</b>: showing `
    + `<span class="mono">${window.innerWidth}×${window.innerHeight}</span> of `
    + `<span class="mono">${d.clientWidth}×${d.clientHeight}</span>, so the right-hand column `
    + `and the bottom are off screen. Press <kbd>⌘0</kbd> or pinch outward to reset. `
    + `The board's layout is not at fault.</span>`;
  node.style.transform = `translate(${(vv ? vv.offsetLeft : 0) + 10}px, ${(vv ? vv.offsetTop : 0) + 10}px)`;
}

if (window.visualViewport) {
  window.visualViewport.addEventListener("resize", () => { placeMagWarning(); reportFit(); });
  window.visualViewport.addEventListener("scroll", placeMagWarning);
}
window.addEventListener("resize", placeMagWarning);

let FIT_TIMER = null;
let FIT_REPORTED = false;
function reportFit() {
  clearTimeout(FIT_TIMER);
  // Debounced past a resize drag and past the layout settling after a render,
  // so what is posted is the state the window came to rest in.
  FIT_TIMER = setTimeout(() => {
    fetch("/api/viewport", {
      method: "POST",
      headers: { "Content-Type": "application/json", "X-Board-Token": TOKEN },
      body: JSON.stringify(fitReport()),
    }).catch(() => {});
  }, 400);
}

window.addEventListener("resize", reportFit);
