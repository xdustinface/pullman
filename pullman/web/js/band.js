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

  applyThemeTokens(project);
  // Copy buttons are drawn everywhere, so a machine that cannot copy hides them all at once.
  document.documentElement.classList.toggle("no-copy", !desktopCan("clipboard"));

  renderAccounts();
  renderTrunkRed();
  renderCleanup();
  renderCoordinator();

  renderModels();
  renderWorkPrefix();
  renderSettings();
  // Drawn here, not in the work panel, so it never depends on which pass ran.
  renderTrash();

  el("link").className = "link" + (CONNECTION.tone ? " " + CONNECTION.tone : "");
  // The viewport sizes go in the title, so a layout that does not fit can be told
  // apart from a small window or zoom. CSS lays out against the layout viewport,
  // and pinch magnification shrinks only the visual one.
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
  // Shown, so an old tab rendering through old markup can be spotted.
  const build = (STATE && STATE.page_version) ? " · b" + String(STATE.page_version).slice(-4) : "";
  el("link").innerHTML = `<span class="dot ${CONNECTION.ok ? "ok" : "bad"}"></span>${esc(CONNECTION.message)}${esc(build)}`
    + (fits ? "" : magnified
      ? ` <span class="mono" style="color:var(--warn)">· magnified: showing ${window.innerWidth}x${window.innerHeight} of ${d.clientWidth}x${d.clientHeight} — ⌘0, then pinch out</span>`
      : ` <span class="mono" style="color:var(--warn)">· ${d.scrollWidth}x${d.scrollHeight} in ${d.clientWidth}x${d.clientHeight}</span>`);
}

// ---------------------------------------------------------------------------
// A red trunk
// ---------------------------------------------------------------------------
/* One band line while the trunk is red, silent while it is green. An unreadable
   record says so rather than reading as green. */
const TRUNK_RED_LEAD = {
  working: "lead working", resting: "lead resting", asking: "lead is asking, open it",
  moving: "lead moving accounts", ended: "lead died", absent: "no lead",
};
function trunkRedLine(p, pulls, now) {
  if (!p.present) return null;
  const trunk = trunkRedName(p);
  if (!p.data) return { tone: "absent", text: `${trunk}-red record not readable`, title: p.error || "" };
  const data = p.data || {};
  const claims = data.claims || [];
  const waiting = pulls.filter(pr => ((pr.pr_run || {}).stop === "base-broken"));
  if (!claims.length && !waiting.length) return null;
  const sup = data.supervisor || {};
  const bits = [];
  if (claims.length) {
    const suspected = claims.filter(c => c.status === "suspected").length;
    bits.push(`${trunk} red · ${claims.length} claim${claims.length === 1 ? "" : "s"}`
      + (suspected ? ` (${suspected} suspected)` : ""));
  } else {
    bits.push(`${trunk} fixed`);
  }
  if (data.lead_enabled && claims.length) {
    let lead = TRUNK_RED_LEAD[sup.lead] || "lead starting";
    if ((sup.lead === "ended" || sup.lead === "absent") && sup.next_spawn_at > now)
      lead = `lead restarts in ${fmtShort(sup.next_spawn_at - now)}`;
    bits.push(lead);
  }
  const fixes = [...new Set(claims.map(c => c.fix_pr).filter(Boolean))];
  if (fixes.length) bits.push("fix " + fixes.map(n => `#${n}`).join(" "));
  if (waiting.length) bits.push(`${waiting.length} converge${waiting.length === 1 ? "" : "s"} waiting`);
  const ids = claims.map(c => `${c.id} (${c.status}${c.owner_alive === false ? ", owner gone" : ""})`);
  const title = (ids.length ? "Open claims: " + ids.join(", ") + ". " : "")
    + (sup.error ? `Last lead start failed: ${sup.error}. ` : "")
    + (data.lead_enabled ? "Click to open the lead session." : "");
  return { tone: claims.length ? "" : "waiting", text: bits.join(" · "), title };
}
/* The coordinator's last report, its liveness and any machine problem. */
const COORD_STATE = {
  asking: "has a menu open", ended: "stopped", absent: "not running", moving: "moving accounts",
};
const LEFT_ALONE = { draft: "in draft", "no worktree": "without a worktree", dormant: "dormant",
  "taken back": "taken back", stacked: "stacked on another branch" };
function coordLine(c, now) {
  if (!c) return null;
  const sup = c.supervisor || {};
  const report = c.report || {};
  const needs = report.needs_you || [];
  const ready = report.merge_ready || [];
  const machine = (sup.machine || {}).problems || [];
  const held = sup.held || [];
  const bits = ["Coordinator", ...machine.map(p => p.text)];
  if (ready.length) bits.push(`${ready.length} ready`);
  if (held.length) bits.push(`${held.length} cannot merge`);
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
  for (const why of new Set(held.map(h => h.why))) {
    const which = held.filter(h => h.why === why).map(h => `#${h.pr}`).join(", ");
    lines.push(`Reviewed but cannot merge: ${which}. ${why[0].toUpperCase()}${why.slice(1)}.`);
  }
  const alone = Object.entries(sup.left_alone || {}).map(([why, n]) => `${n} ${LEFT_ALONE[why] || why}`);
  if (sup.in_scope != null)
    lines.push(`${sup.in_scope} in scope.` + (alone.length ? ` Left alone: ${alone.join(", ")}.` : ""));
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

/* Shown while Claude Code deletes unused conversations by its default. */
function renderCleanup() {
  const days = STATE && STATE.conversation_cleanup_days;
  const node = el("cleanupbtn");
  node.hidden = !days;
  if (days) node.textContent = `Conversations deleted after ${days} days`;
}

async function explainCleanup() {
  const days = STATE && STATE.conversation_cleanup_days;
  const line = '"cleanupPeriodDays": 3650,';
  if (await askConfirm(`Claude Code deletes every conversation not used for ${days} days, `
    + "so an older card cannot be resumed.\n\n"
    + "To keep them, add this line to ~/.claude/settings.json:\n\n"
    + `${line}\n\n`
    + "This notice goes away once the setting is there, whatever number you choose.",
  { ok: "Copy the line", cancel: "Close" })) copySelection(line);
}

function renderTrunkRed() {
  const node = el("trunkred");
  if (!node) return;
  const line = trunkRedLine(panel("trunk_red"), (STATE && STATE.pulls) || [], now());
  node.hidden = !line;
  if (!line) return;
  node.className = `runnerbtn trunkred ${line.tone}`;
  node.textContent = line.text;
  node.title = line.title;
}

function renderWorkPrefix() {
  const prefix = ((STATE && STATE.project) || {}).work_prefix || "";
  const label = el("todo-pr-label");
  label.hidden = !feature("work_prefix");
  el("todo-pr-prefix").textContent = prefix.trim();
  label.title = `Ticked: the prompt is typed after ${prefix.trim()}. `
    + "Unticked: it is typed into a plain Claude session as it is.";
}

// ---------------------------------------------------------------------------
// Agent accounts
// ---------------------------------------------------------------------------
// A switch reaches only an agent started after it, so the board restarts each
// running session once it is at rest, and the chip says how far that got.
const ACCOUNT_STALE = 35 * 60;
// A limit this full is worth a place on the chip beside the weekly one.
const ACCOUNT_CHIP_FROM = 70;
const ACCOUNT_DAYS = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"];
const ACCOUNT_MONTHS = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];
const ACCOUNT_SHORT = { "5 hours": "5h", Weekly: "wk" };
const REFRESH_SVG = `<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M13.5 8a5.5 5.5 0 1 1-1.7-3.97"/><path d="M13.6 2.6v3.3h-3.3"/></svg>`;
let ACCOUNT_SWITCH = null;
let ACCOUNT_LANDED = null;
let ACCOUNT_HTML = null;
let ACCOUNT_FAIL_TIMER = null;
let ACCOUNT_OPEN = false;
let ACCOUNT_MOVE = null;
let ACCOUNT_WATCH = null;

function accountWindow(w, t) {
  const pct = Math.max(0, Math.min(100, Math.round(Number(w.used_percentage) || 0)));
  // A window whose reset time has passed is empty now, whatever it last said.
  if (w.resets_at && w.resets_at <= t) return { pct: 0, was: pct, reset: true, at: null };
  return { pct, at: w.resets_at || null };
}

/* The next day a monthly subscription that began at `started`, in epoch seconds, bills
   again. A month too short for the start day bills on its last day. */
function accountRenewal(started, t) {
  if (!started) return null;
  const start = new Date(started * 1000);
  const now = new Date(t * 1000);
  for (let ahead = 0; ahead < 2; ahead++) {
    const year = now.getFullYear(), month = now.getMonth() + ahead;
    const last = new Date(year, month + 1, 0).getDate();
    const at = new Date(year, month, Math.min(start.getDate(), last), start.getHours(), start.getMinutes());
    if (at > now) return at;
  }
  return null;
}

const accountName = a => a.email || (a.is_default ? "Your terminal's login" : a.id);

function accountView(a, inUse, t) {
  const v = { id: a.id, name: accountName(a), plan: a.plan || "", own: !!a.is_default,
    active: a.id === inUse, state: a.state, error: a.error || "", limits: [], room: -1 };
  const renews = a.state === "no_plan" ? null : accountRenewal(a.subscribed_at, t);
  v.renews = renews ? `${renews.getDate()} ${ACCOUNT_MONTHS[renews.getMonth()]}` : "";
  v.ends = a.state === "expiring" ? a.expires_at : null;
  // Old numbers say nothing about an account no session can run on.
  if (a.state === "signed_out" || a.state === "no_plan" || !a.usage) return v;
  v.updated = a.usage.updated_at;
  v.stale = t - v.updated > ACCOUNT_STALE;
  v.credits = a.usage.reset_credits || 0;
  v.limits = a.usage.limits.map(l => ({
    key: l.model || ACCOUNT_SHORT[l.label] || l.label, label: l.label, model: l.model, ...accountWindow(l, t),
  }));
  // A model's own limit stops only that model, so it never holds the whole account.
  const general = v.limits.filter(l => !l.model);
  const full = general.filter(l => l.pct >= 100);
  v.blocked = full.length > 0;
  v.until = full.reduce((at, l) => Math.max(at, l.at || 0), 0) || null;
  if (general.length) v.room = 100 - Math.max(...general.map(l => l.pct));
  return v;
}

const accountTone = p => (p >= 90 ? "bad" : p >= 70 ? "warn" : "");
const accountDay = ts => `${ACCOUNT_DAYS[new Date(ts * 1000).getDay()]} ${fmtClock(ts)}`;
// Rendered empty and filled by the ticker, so the markup stays stable across polls.
const untilSpan = ts => `<span class="until-live" data-until="${ts}"></span>`;

// Within a day a countdown, further out the weekday and time it resets.
function resetText(w, t) {
  if (w.reset) return `<span class="done" title="was ${w.was}% when last checked">reset</span>`;
  if (!w.at) return "";
  return w.at - t < 86400
    ? `<span class="rw">resets in </span>${untilSpan(w.at)}`
    : `<span class="rw">resets </span>${accountDay(w.at)}`;
}

function accountMeter(l, stale, t) {
  return `<span class="m" title="${esc(l.label)} limit"><em>${esc(l.key)}</em>`
    + `<span class="bar${stale ? " stale" : ""}"><i class="${accountTone(l.pct)}" style="width:${l.pct}%"></i></span>`
    + `<span class="pct ${accountTone(l.pct)}">${l.pct}%</span><span class="rs">${resetText(l, t)}</span></span>`;
}

function accountTitle(v, failed) {
  let title = [v.name, v.plan].filter(Boolean).join(", ");
  if (v.own) title += ". The login your own terminal uses";
  if (v.renews) title += `. Renews ${v.renews}, counted monthly from when the subscription began`;
  if (v.blocked) title += `. Out of usage${v.until ? ` until ${accountDay(v.until)}` : ""}: its sessions stall until then`;
  if (v.stale) title += ". These numbers are over 35 minutes old";
  if (v.error) title += `. The last check failed: ${v.error}`;
  if (failed) title += `. Switch failed: ${ACCOUNT_SWITCH.failed}`;
  return title;
}

// What a row says when it has no limits to draw, or beside them.
function accountWhy(v) {
  const login = `<code>pullman accounts login ${esc(v.id)}</code>`;
  if (v.state === "signed_out") return `Signed out. Run ${login} in a terminal.`;
  if (v.state === "no_plan") return "It has no paid plan, so no session can run on it.";
  if (v.ends) return `Its sign-in ends ${accountDay(v.ends)}. Run ${login} in a terminal to renew it.`;
  if (v.limits.length) return "";
  if (v.state === "unchecked") return "Not checked yet.";
  return `Its limits could not be read. <button data-act="refresh">Check again</button>`;
}

function accountRow(v, t, busy) {
  const mine = ACCOUNT_SWITCH && ACCOUNT_SWITCH.to === v.id;
  const pending = !!(mine && !ACCOUNT_SWITCH.failed);
  const failed = !!(mine && ACCOUNT_SWITCH.failed);
  const usable = v.state !== "signed_out" && v.state !== "no_plan";
  const cls = ["arow", v.state === "signed_out" ? "dead" : !usable || !v.limits.length ? "never" : "",
    v.active ? "active" : "", pending ? "pending" : "", failed ? "failed" : "",
    ACCOUNT_LANDED === v.id ? "landed" : ""].filter(Boolean).join(" ");
  let tag = "";
  if (pending) tag = `<span class="tag busy">switching…</span>`;
  else if (failed) tag = `<span class="tag fail">failed</span>`;
  else if (v.state === "signed_out") tag = `<span class="tag out">signed out</span>`;
  else if (v.blocked) tag = `<span class="tag out">out</span>`;
  else if (v.active) tag = `<span class="tag use">in use</span>`;
  else if (v.suggested) tag = `<span class="tag next">best next</span>`;
  const can = usable && !v.active && !busy;
  const go = can ? `<span class="go">${v.blocked ? "use anyway" : "use this"}</span>` : "";
  const plan = v.state === "no_plan" ? `<span class="plan ended">no paid plan</span>`
    : v.plan ? `<span class="plan">${esc(v.plan)}${v.renews ? ` · renews ${v.renews}` : ""}</span>` : "";
  const credits = v.credits
    ? `<span class="why">${v.credits} unused limit reset${v.credits === 1 ? "" : "s"}.</span>` : "";
  const why = accountWhy(v);
  const radio = ` role="radio" aria-checked="${v.active}" tabindex="${usable ? 0 : -1}"`
    + (busy && !v.active ? ` aria-disabled="true"` : "");
  return `<div class="${cls}"${radio} data-k="${esc(v.id)}"${can ? ` data-to="${esc(v.id)}"` : ""}`
    + ` title="${esc(accountTitle(v, failed))}"><span class="nm">${esc(v.name)}${plan}</span>${tag}${go}`
    + v.limits.map(l => accountMeter(l, v.stale, t)).join("")
    + (why ? `<span class="why">${why}</span>` : "") + credits + `</div>`;
}

// One provider's accounts, with when the oldest of their numbers was read.
function accountSection(p, t, busy, refresh) {
  const read = p.views.filter(v => v.updated).map(v => v.updated);
  const age = read.length
    ? `<span class="checked${p.views.some(v => v.stale) ? " stale" : ""}">${ageSpan(Math.min(...read), "", true)} ago</span>`
    : "";
  return `<div class="acct-head${refresh ? "" : " sub"}"><span>${esc(p.label)}</span>${age}${refresh}</div>`
    + `<div class="acct-rows${busy ? " locked" : ""}" role="radiogroup"`
    + ` aria-label="${esc(p.label)} account for every session">`
    + p.views.map(v => accountRow(v, t, busy)).join("") + "</div>";
}

const chipMeter = (key, w) => `<span class="met"><em>${esc(key)}</em>`
  + `<span class="bar"><i class="${accountTone(w.pct)}" style="width:${w.pct}%"></i></span>`
  + `<span class="pct ${accountTone(w.pct)}">${w.pct}%</span></span>`;

/* What the move of running sessions has done, in words. A session still busy or
   with no saved conversation is named, since it stays on the old account. */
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
    // A session older than the current login has lost its keychain and network.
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
  const unprompted = move.unprompted || [];
  if (unprompted.length) {
    line += ` ${unprompted.length} restarted after a usage limit but did not take the prompt to carry on,`
      + ` so ${unprompted.length === 1 ? "it waits" : "they wait"} for one.`;
  }
  const tip = [
    ...waiting.map(([name, why]) => `${name}: ${why}`),
    ...left.map(l => `${l.name}: not moved, ${l.reason}`),
    ...unprompted.map(name => `${name}: restarted, but the prompt to carry on did not land`),
  ].join("\n");
  return { line, tip, remaining };
}

/* What to do about the account in use and the sessions a limit cut off: why it should be
   switched away from, the accounts to offer, and each cut-off session with its move state. */
function accountWatchText(watch, views) {
  if (!watch) return null;
  const viewOf = id => views.find(v => v.id === id) || { name: "the account in use" };
  const offers = watch.offers || [];
  const lines = [];
  for (const offer of offers) {
    const from = viewOf(offer.in_use);
    // One email can belong to both a Claude and a Codex account.
    lines.push(`${from.vendor ? `${from.vendor}, ` : ""}${from.name}: ${offer.why}.`
      + (offer.account ? "" : ` No other account has room${offer.model ? ` for ${offer.model}` : ""}.`));
  }
  const cut = Object.entries(watch.cut_off || {});
  if (cut.length) {
    lines.push(`${cut.length} ${cut.length === 1 ? "session was" : "sessions were"} cut off by the usage limit.`);
  }
  const tip = cut.map(([name, state]) => `${name}: ${state}`).join("\n");
  const to = offers.filter(o => o.account).map(o => ({ id: o.account, name: viewOf(o.account).name }));
  return { lines, tip, cut: cut.length, to };
}

function accountChip(vs, checking, everyone = vs) {
  const pending = ACCOUNT_SWITCH && !ACCOUNT_SWITCH.failed ? ACCOUNT_SWITCH.to : null;
  const v = vs.find(x => (pending ? x.id === pending : x.active)) || vs[0];
  const watch = pending ? null : accountWatchText(ACCOUNT_WATCH, everyone);
  const dead = v.state === "signed_out" || v.state === "no_plan";
  const cls = ["acct-chip", ACCOUNT_OPEN ? "open" : "", pending ? "busy" : "",
    ACCOUNT_SWITCH && ACCOUNT_SWITCH.failed ? "failed" : "",
    (!pending && (v.blocked || dead)) || watch ? "out" : "", !pending && v.stale ? "stale" : ""].filter(Boolean).join(" ");
  let met = "";
  let title;
  if (pending) {
    met = `<span class="met">switching…</span>`;
    title = `Moving every session onto ${v.name}`;
  } else {
    const shown = v.limits.filter(l => l.key === "wk" || l.pct >= ACCOUNT_CHIP_FROM);
    if (v.state === "signed_out") met = `<span class="met">signed out</span>`;
    else if (v.state === "no_plan") met = `<span class="met">no paid plan</span>`;
    else if (shown.length) met = shown.map(l => chipMeter(l.key, l)).join("");
    else met = `<span class="met">no numbers yet</span>`;
    title = `Sessions run on ${accountTitle(v, false)}`;
    if (v.limits.length) title += `\n${v.limits.map(l => `${l.label}: ${l.pct}% used`).join("\n")}`;
  }
  const move = accountMoveText(ACCOUNT_MOVE);
  if (move && move.remaining && !pending) {
    met += `<span class="met">${ACCOUNT_MOVE.reason === "login" ? "restarting" : "moving"} ${move.remaining}</span>`;
    title += `\n${move.line}`;
  }
  if (watch && watch.cut) met += `<span class="met cut">${watch.cut} cut off</span>`;
  if (watch) title += `\n${[...watch.lines, watch.tip].filter(Boolean).join("\n")}`;
  const tail = checking ? `<span class="spin" aria-hidden="true">${REFRESH_SVG}</span>`
    : `<span class="caret" aria-hidden="true">▾</span>`;
  return `<button class="${cls}" id="acct-chip" data-k="chip" aria-expanded="${ACCOUNT_OPEN}" title="${esc(title)}">`
    + `<span class="who">${esc(v.name.split("@")[0])}</span>${met}${tail}</button>`;
}

function accountPanel(providers, t, checking) {
  const busy = !!(ACCOUNT_SWITCH && !ACCOUNT_SWITCH.failed);
  const label = checking ? "Checking every account's limits…" : "Check every account's limits now";
  const refresh = `<button class="acct-refresh${checking ? " spin" : ""}" data-act="refresh" data-k="refresh"`
    + ` title="${label}" aria-label="${label}">${REFRESH_SVG}</button>`;
  const views = providers.flatMap(p => p.views);
  const watch = accountWatchText(ACCOUNT_WATCH, views);
  const move = accountMoveText(ACCOUNT_MOVE);
  let foot = "";
  if (watch) {
    foot += `<div class="acct-foot alert" title="${esc(watch.tip)}">${watch.lines.map(esc).join("<br>")}`
      + (busy ? "" : watch.to.map(a =>
        `<button class="rbtn tiny go" data-to="${esc(a.id)}" data-k="offer:${esc(a.id)}">Switch to ${esc(a.name)}</button>`).join(""))
      + `</div>`;
  }
  foot += move
    ? `<div class="acct-foot" title="${esc(move.tip)}">${esc(move.line)}</div>`
    : `<div class="acct-foot">Picking one starts new sessions on it at once. Running sessions move over one by one, each once it has finished what it is doing. To add one, run <code>pullman accounts add claude</code> or <code>add codex</code> in a terminal.</div>`;
  return `<div class="acct-pop">`
    + providers.map((p, i) => accountSection(p, t, busy, i ? "" : refresh)).join("") + foot + `</div>`;
}

function renderAccounts() {
  const p = panel("accounts");
  const data = p.present && p.ok && p.data;
  const box = el("accounts");
  if (!data || !Array.isArray(data.providers) || !data.providers.length) {
    box.hidden = true;
    ACCOUNT_OPEN = false;
    ACCOUNT_HTML = null;
    return;
  }
  const t = now();
  const providers = data.providers.map(q => ({
    id: q.id, label: q.label, views: q.accounts.map(a => ({ ...accountView(a, q.in_use, t), vendor: q.label })),
  }));
  // The idle account with the most room is named, so a switch needs no comparing.
  for (const q of providers) {
    const best = q.views.filter(v => !v.active && !v.blocked && v.room > 0).sort((x, y) => y.room - x.room)[0];
    if (best) best.suggested = true;
  }
  // A switch under way shows on the chip, whichever provider it is for.
  const main = providers.find(q => ACCOUNT_SWITCH && q.views.some(v => v.id === ACCOUNT_SWITCH.to)) || providers[0];
  let html = accountChip(main.views, data.checking, providers.flatMap(q => q.views));
  if (ACCOUNT_OPEN) html += accountPanel(providers, t, data.checking);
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

// Focus returns to the chip, so a keyboard dismiss does not lose the caret.
function closeAccounts() {
  const focused = document.activeElement && el("accounts").contains(document.activeElement);
  toggleAccounts(false);
  const chip = el("accounts").querySelector("#acct-chip");
  if (focused && chip) chip.focus({ preventScroll: true });
}

async function accountPost(body) {
  const res = await fetch("/api/account", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify(body),
  });
  const reply = await res.json().catch(() => ({}));
  return { ok: res.ok && reply.ok, message: reply.message || reply.error || `the board refused this (${res.status})` };
}

async function switchAccount(to) {
  const p = panel("accounts");
  const own = p.present && p.data && p.data.providers.find(q => q.accounts.some(a => a.id === to));
  if (!own || (ACCOUNT_SWITCH && !ACCOUNT_SWITCH.failed) || own.in_use === to) return;
  const from = own.in_use;
  const viewOf = id => accountView(own.accounts.find(a => a.id === id) || { id }, from, now());
  const target = viewOf(to), before = viewOf(from);
  clearTimeout(ACCOUNT_FAIL_TIMER);
  ACCOUNT_SWITCH = { to, failed: null };
  renderAccounts();
  let result;
  try {
    result = await accountPost({ op: "use", provider: own.id, account: to });
  } catch (err) {
    result = { ok: false, message: `the board could not reach the server: ${err}` };
  }
  if (result.ok) {
    ACCOUNT_SWITCH = null;
    ACCOUNT_LANDED = to;
    ACCOUNT_OPEN = false;
    setTimeout(() => { ACCOUNT_LANDED = null; ACCOUNT_HTML = null; if (STATE) renderAccounts(); }, 1000);
    // Set locally, so polls before the next snapshot do not flash the old account.
    own.in_use = to;
    // They were made about the account just left.
    if (ACCOUNT_WATCH) {
      ACCOUNT_WATCH = { ...ACCOUNT_WATCH, offers: (ACCOUNT_WATCH.offers || []).filter(o => o.provider !== own.id) };
    }
    const out = target.blocked
      ? ` ${target.name} is out of usage${target.until ? ` until ${accountDay(target.until)}` : ""}, so sessions stall until then.`
      : "";
    toast(result.message + out, () => switchAccount(from), !!out, `Back to ${before.name}`);
  } else {
    ACCOUNT_SWITCH = { to, failed: result.message };
    ACCOUNT_FAIL_TIMER = setTimeout(() => { ACCOUNT_SWITCH = null; if (STATE) renderAccounts(); }, 15000);
    toast(`Switch to ${target.name} failed: ${result.message}. Sessions stay on ${before.name}.`,
      () => switchAccount(to), true, "Retry");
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
// Capture phase: a redraw detaches the clicked node, which would then read as a
// click outside the panel.
document.addEventListener("click", e => {
  if (ACCOUNT_OPEN && !e.target.closest(".accts")) closeAccounts();
}, true);

// Translated by the visual viewport's offset, so the fixed banner stays in view
// wherever the reader has panned.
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
  window.visualViewport.addEventListener("resize", placeMagWarning);
  window.visualViewport.addEventListener("scroll", placeMagWarning);
}
window.addEventListener("resize", placeMagWarning);
