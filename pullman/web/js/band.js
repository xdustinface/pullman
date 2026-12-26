"use strict";

// ---------------------------------------------------------------------------
// Band
// ---------------------------------------------------------------------------
function renderBand() {
  const project = STATE.project || {};
  el("proj").textContent = project.name || "board";
  const bits = [];
  if (!HOSTED && project.repo) bits.push(project.repo);
  if (project.trunk) bits.push(project.trunk);
  if (!HOSTED) bits.push(fmtClock(now()));
  el("ident-meta").textContent = bits.join(" · ");

  applyThemeTokens(project);
  // Copy buttons are drawn everywhere, so a machine that cannot copy hides them all at once.
  document.documentElement.classList.toggle("no-copy", !desktopCan("clipboard"));

  renderAccounts();
  renderTrunkRed();
  renderCleanup();
  renderUpdate();
  renderCoordinator();

  renderModels();
  renderSettings();
  // Drawn here, not in the Tasks tab, so it never depends on which pass ran.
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
  const cached = CONNECTION.ok && STATE.pause && STATE.pause.phase !== "running";
  const dot = cached ? "warn" : CONNECTION.ok ? "ok" : "bad";
  el("link").innerHTML = `<span class="dot ${dot}"></span>${cached ? "cached" : esc(CONNECTION.message)}${esc(build)}`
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
  "taken back": "taken back", stacked: "stacked on another branch", fork: "from a fork" };
/* How many pull requests the coordinator watches and which it leaves alone, as plain text. */
function coordScopeLine(sup) {
  if (sup.in_scope == null) return "";
  const alone = Object.entries(sup.left_alone || {}).map(([why, n]) => `${n} ${LEFT_ALONE[why] || why}`);
  return `${sup.in_scope} in scope.` + (alone.length ? ` Left alone: ${alone.join(", ")}.` : "");
}
function coordLine(c, now) {
  if (!c) return null;
  const sup = c.supervisor || {};
  const report = c.report || {};
  const needs = coordWaiting(c);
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
  const scope = coordScopeLine(sup);
  if (scope) lines.push(scope);
  if (sup.error) lines.push(`Last start failed: ${sup.error}`);
  if (sup.passed_at) lines.push(`Last pass ${fmtShort(now - sup.passed_at)} ago.`);
  lines.push("Click to open the coordinator.");
  const tone = needs.length || machine.length || ["asking", "ended", "absent"].includes(sup.state)
    ? "needs" : "";
  return { tone, text: bits.join(" · "), title: lines.join("\n") };
}
function renderCoordinator() {
  const node = el("coordbtn");
  const line = coordLine(STATE && STATE.coordinator, now());
  node.hidden = !line;
  if (!line) return;
  const count = coordWaiting(STATE.coordinator).length;
  el("coord-count").textContent = count || (line.tone ? "!" : "");
  node.title = line.text + "\n" + line.title;
  node.setAttribute("aria-label", line.text);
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

// When the restart was asked for, or 0. The button offers it again if the board has not
// come back on the new code by then.
let UPDATE_ASKED = 0;
const UPDATE_WAIT_MS = 60000;

/* Offers a restart while the code on disk is newer than the board. */
function renderUpdate() {
  const update = STATE && STATE.update;
  if (!update) UPDATE_ASKED = 0;
  const waiting = !!UPDATE_ASKED && Date.now() - UPDATE_ASKED < UPDATE_WAIT_MS;
  el("updatebtn").hidden = !update;
  el("updatebtn").disabled = waiting;
  el("updatebtn").textContent = waiting ? "Restarting…" : "Update ready";
  if (!update || waiting) { closeUpdate(); return; }
  const cuts = update.cuts;
  el("update-cuts").hidden = !cuts.length;
  el("update-cut-list").innerHTML = cuts.map(cut => `<li>${esc(cut)}</li>`).join("");
  el("update-keeps").textContent = `${cuts.length ? "Everything else keeps" : "Running sessions keep"} running. `
    + "Idle Claude sessions in the agent view then restart onto the new version, one by one.";
  // The header can shift under an open panel.
  if (!el("update-panel").hidden) placeUpdate();
}

const placeUpdate = () => placeMenu(el("update-panel"), el("updatebtn"), true);

function openUpdate() {
  el("update-panel").hidden = false;
  el("updatebtn").setAttribute("aria-expanded", "true");
  placeUpdate();
  el("update-restart").focus();
}

/* Returns whether it was open. */
function closeUpdate() {
  if (el("update-panel").hidden) return false;
  el("update-panel").hidden = true;
  el("updatebtn").setAttribute("aria-expanded", "false");
  return true;
}

/* Closes it for the keyboard, whose place in the header is the button. Returns whether it was open. */
function leaveUpdate() {
  const open = closeUpdate();
  if (open) el("updatebtn").focus();
  return open;
}

async function restartForUpdate() {
  const { home } = STATE.update;
  UPDATE_ASKED = Date.now();
  renderUpdate();
  try {
    const res = await fetch(`${API}restart`, {
      method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ home }),
    });
    const body = await res.json().catch(() => ({}));
    if (!res.ok || !body.ok) throw new Error(body.error || `the board answered ${res.status}`);
  } catch (err) {
    UPDATE_ASKED = 0;
    renderUpdate();
    toast(`The board did not restart: ${err.message || err}`, null, true);
  }
}

el("updatebtn").addEventListener("click", () => { if (!closeUpdate()) openUpdate(); });
el("update-later").addEventListener("click", leaveUpdate);
el("update-restart").addEventListener("click", restartForUpdate);
document.addEventListener("click", ev => { if (!ev.target.closest("#updatebtn, #update-panel")) closeUpdate(); });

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


// ---------------------------------------------------------------------------
// Agent accounts
// ---------------------------------------------------------------------------
// A switch reaches only an agent started after it, so the board restarts each
// running session once it is at rest, and the status bar says how far that got.
const ACCOUNT_STALE = 35 * 60;
// How old a check may be, in seconds, before opening the accounts list asks for a new one.
const ACCOUNT_RECHECK = 60;
const ACCOUNT_DAYS = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"];
const ACCOUNT_MONTHS = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];
const REFRESH_SVG = `<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M13.5 8a5.5 5.5 0 1 1-1.7-3.97"/><path d="M13.6 2.6v3.3h-3.3"/></svg>`;
let ACCOUNT_SWITCH = null;
let ACCOUNT_LANDED = null;
let ACCOUNT_HTML = null;
let ACCOUNT_FAIL_TIMER = null;
let ACCOUNT_OPEN = false;
// The provider whose accounts the status bar's list shows.
let ACCOUNT_FOR = null;
let ACCOUNT_MOVE = null;
let ACCOUNT_WATCH = null;

// The accounts panel: the host's reading under a host, which checks them for every repo,
// else this board's.
const accountsPanel = () => HOST_ACCOUNTS || panel("accounts");
// The sign-in the page started, from whoever runs it: the host under a host, else this board.
const signInFlow = () => (HOSTED ? HOST_SIGN_IN : STATE && STATE.account_sign_in);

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

const accountName = a => a.email || a.id;

function accountView(a, inUse, t) {
  const v = { id: a.id, name: accountName(a), plan: a.plan || "", expires: a.expires_at,
    active: a.id === inUse, state: a.state, error: a.error || "", limits: [] };
  const renews = a.state === "no_plan" ? null : accountRenewal(a.subscribed_at, t);
  v.renews = renews ? `${renews.getDate()} ${ACCOUNT_MONTHS[renews.getMonth()]}` : "";
  // Old numbers say nothing about an account no session can run on.
  if (a.state === "signed_out" || a.state === "no_plan" || !a.usage) return v;
  v.updated = a.usage.updated_at;
  // An account that pays by API usage has no numbers to grow old.
  v.stale = a.usage.limits.length > 0 && t - v.updated > ACCOUNT_STALE;
  v.credits = a.usage.reset_credits || 0;
  v.creditsEnd = a.usage.credits_expire_at || null;
  v.limits = a.usage.limits.map(l => ({
    id: l.id, key: l.model || l.label, label: l.label, model: l.model, ...accountWindow(l, t),
  }));
  // A model's own limit stops only that model, so it never holds the whole account.
  const general = v.limits.filter(l => !l.model);
  const full = general.filter(l => l.pct >= 100);
  v.blocked = full.length > 0;
  v.until = full.reduce((at, l) => Math.max(at, l.at || 0), 0) || null;
  return v;
}

const accountTone = p => (p >= 90 ? "bad" : p >= 70 ? "warn" : "");
const accountDay = ts => `${ACCOUNT_DAYS[new Date(ts * 1000).getDay()]} ${fmtClock(ts)}`;
// Rendered empty and filled by the ticker, so the markup stays stable across polls.
const untilSpan = ts => `<span class="until-live" data-until="${ts}"></span>`;

const resetDay = (at, t) => (at - t < 7 * 86400 ? accountDay(at) : accountDate(at));

/* When a limit resets: a countdown within a day, its weekday and time within a week, else its date. */
function resetWhen(w, t) {
  if (w.reset) return `<span class="done" title="was ${w.was}% when last checked">reset</span>`;
  if (!w.at) return "";
  return w.at - t < 86400 ? `<span class="soon">in ${untilSpan(w.at)}</span>` : resetDay(w.at, t);
}
const resetText = (w, t) => (w.at ? "resets " : "") + resetWhen(w, t);

/* The limit that stops an account first: the fullest, and of two as full the one that resets
   last. A model's own limit counts only when there is no other, or when `models` says it does. */
function tightest(v, models = false) {
  const general = models ? [] : v.limits.filter(l => !l.model);
  return (general.length ? general : v.limits).reduce((a, b) =>
    (!a || b.pct > a.pct || (b.pct === a.pct && (b.at || 0) > (a.at || 0)) ? b : a), null);
}

/* Every limit the accounts have between them, in the order of the account with the most. */
function limitKeys(views) {
  const fullest = [...views].sort((a, b) => b.limits.length - a.limits.length);
  return [...new Set(fullest.flatMap(v => v.limits.map(l => l.key)))];
}

function accountTitle(v, t, failed) {
  let title = [v.name, v.plan].filter(Boolean).join(", ");
  if (v.renews) title += `. Renews ${v.renews}, counted monthly from when the subscription began`;
  if (v.blocked) title += `. Out of usage${v.until ? ` until ${accountDay(v.until)}` : ""}: its sessions stall until then`;
  if (v.stale) title += ". These numbers are over 35 minutes old";
  if (v.error) title += `. The last check failed: ${v.error}`;
  if (failed) title += `. Switch failed: ${ACCOUNT_SWITCH.failed}`;
  for (const l of v.limits) title += `\n${l.label}: ${l.pct}% used${l.at ? `, resets ${resetDay(l.at, t)}` : ""}`;
  return title;
}

// What the status bar's list says under an account's name, as `[tone, words]`.
function accountNote(v, t) {
  if (v.state !== "ok") return accountSignedIn(v, t);
  return ["", v.limits.length ? "" : v.api ? "Pays by API usage, so it has no limits" : "Its limits could not be read"];
}

/* One account in the status bar's list, which only switches. `keys` are the limits with a column. */
function accountRow(v, keys, t, busy) {
  const mine = ACCOUNT_SWITCH && ACCOUNT_SWITCH.to === v.id;
  const pending = !!(mine && !ACCOUNT_SWITCH.failed);
  const failed = !!(mine && ACCOUNT_SWITCH.failed);
  const usable = v.state !== "signed_out" && v.state !== "no_plan";
  const cls = ["arow", usable ? "" : "never", v.stale ? "stale" : "", v.active ? "active" : "", pending ? "pending" : "",
    failed ? "failed" : "", ACCOUNT_LANDED === v.id ? "landed" : ""].filter(Boolean).join(" ");
  const [tone, note] = pending ? ["", "Switching…"] : failed ? ["bad", "The switch failed"] : accountNote(v, t);
  const can = usable && !v.active && !busy;
  const radio = ` role="radio" aria-checked="${v.active}" tabindex="${usable ? 0 : -1}"`
    + (busy && !v.active ? ` aria-disabled="true"` : "");
  const cells = keys.map(k => {
    const l = tightest({ limits: v.limits.filter(x => x.key === k) });
    return `<span class="c ${l ? accountTone(l.pct) : ""}">${l ? `${l.pct}%` : ""}</span>`;
  }).join("");
  const first = tightest(v);
  return `<div class="${cls}"${radio} data-k="${esc(v.id)}"${can ? ` data-to="${esc(v.id)}"` : ""}`
    + ` title="${esc(accountTitle(v, t, failed))}">${providerLogo(v.provider, v.vendor)}<span class="nm">${esc(v.name)}</span>`
    + `${cells}<span class="c when">${first ? resetWhen(first, t) : ""}</span>`
    + `${note ? `<span class="why ${tone}">${esc(note)}</span>` : ""}</div>`;
}

/* Every provider's accounts as one table, each provider's a group to pick one from. */
function accountTable(providers, keys, t, busy) {
  return `<div class="acct-cols" aria-hidden="true"><span></span><span></span>`
    + `${keys.map(k => `<span title="${esc(k)}">${esc(k)}</span>`).join("")}<span>${keys.length ? "Resets" : ""}</span></div>`
    + providers.map(p => `<div class="acct-rows${busy ? " locked" : ""}" role="radiogroup"`
      + ` aria-label="${esc(p.label)} account for every session">`
      + p.views.map(v => accountRow(v, keys, t, busy)).join("") + "</div>").join("");
}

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
    const one = unprompted.length === 1;
    line += ` ${unprompted.length} restarted but did not take the prompt ${one ? "it was" : "they were"} sent,`
      + ` so ${one ? "it waits" : "they wait"} for one.`;
  }
  const tip = [
    ...waiting.map(([name, why]) => `${name}: ${why}`),
    ...left.map(l => `${l.name}: not moved, ${l.reason}`),
    ...unprompted.map(name => `${name}: restarted, but the prompt it was sent did not land`),
  ].join("\n");
  return { line, tip, remaining };
}

/* What to do about the accounts in use and the sessions a limit cut off: an offer per provider
   that needs one, with why and which account, and each cut-off session with its move state. */
function accountWatchText(watch, views) {
  if (!watch) return null;
  const viewOf = id => views.find(v => v.id === id) || { name: "the account in use" };
  const offers = (watch.offers || []).map(o => {
    const from = viewOf(o.in_use), to = o.account ? viewOf(o.account) : null;
    // A model's own limit counts beside the ones on everything.
    const most = to && to.limits ? Math.max(...to.limits.filter(l => !l.model || l.model === o.model).map(l => l.pct), 0) : null;
    // The fullest limit can be a shorter one, so the weekly reset is its own clause.
    const also = to ? [o.resets_at && `its weekly limit resets ${accountDay(o.resets_at)}`,
      to.state === "expiring" && `its sign-in ends ${accountDay(to.expires)}`].filter(Boolean) : [];
    return {
      provider: o.provider, vendor: from.vendor,
      title: o.why.startsWith("it ") ? `${from.name} ${o.why.slice(3)}` : `${from.name}: ${o.why}`,
      detail: !to ? `No other account has room${o.model ? ` for ${o.model}` : ""}.`
        : most === null ? "" : `${to.name} has ${100 - most}%${o.model ? ` of ${o.model}` : ""} left`
          + also.map((c, i) => `${i === also.length - 1 ? ", and" : ","} ${c}`).join("") + ".",
      to: to && { id: o.account, name: to.name },
    };
  });
  // One email can belong to both a Claude and a Codex account.
  const lines = offers.map(o => `${o.vendor ? `${o.vendor}, ` : ""}${o.title}.${o.to ? "" : ` ${o.detail}`}`);
  const cut = Object.entries(watch.cut_off || {});
  if (cut.length) {
    lines.push(`${cut.length} ${cut.length === 1 ? "session was" : "sessions were"} cut off by the usage limit.`);
  }
  const tip = cut.map(([name, state]) => `${name}: ${state}`).join("\n");
  return { offers, lines, tip, cut: cut.length };
}

/* What the bar says beside the units: sessions still moving, sessions cut off, and a Switch
   button for each account the board suggests. `alert` holds the providers it has something to say about. */
function accountExtras(providers) {
  const pending = ACCOUNT_SWITCH && !ACCOUNT_SWITCH.failed;
  const watch = pending ? null : accountWatchText(ACCOUNT_WATCH, providers.flatMap(p => p.views));
  let met = "";
  const move = accountMoveText(ACCOUNT_MOVE);
  if (move && move.remaining && !pending) {
    met += `<span class="met" title="${esc(move.line)}">${ACCOUNT_MOVE.reason === "login" ? "restarting" : "moving"} ${move.remaining}</span>`;
  }
  if (watch && watch.cut) met += `<span class="met cut" title="${esc(watch.tip)}">${watch.cut} cut off</span>`;
  const offers = (watch ? watch.offers : []).filter(o => o.to).map(o =>
    `<button class="rbtn go acct-offer" data-to="${esc(o.to.id)}" data-k="offer:${esc(o.to.id)}"`
    + ` title="${esc(`${o.title}. ${o.detail} Running sessions move over too.`)}">`
    + `${providerLogo(o.provider, o.vendor)}Switch to ${esc(o.to.name.split("@")[0])}</button>`).join("");
  return { html: met + offers, alert: new Set(watch ? watch.offers.map(o => o.provider) : []) };
}

// The status bar's short names for the windows every plan has. A model's own limit keeps its name.
const LIMIT_SHORT = { "5 hours": "5h", Weekly: "Week" };
const limitShort = key => LIMIT_SHORT[key] || key;

/* The account a provider's sessions run on, or the one they are moving to. */
function unitAccount(p) {
  const pending = ACCOUNT_SWITCH && !ACCOUNT_SWITCH.failed && p.views.find(x => x.id === ACCOUNT_SWITCH.to);
  return { v: pending || p.views.find(x => x.active) || p.views[0], pending: !!pending };
}

// An API key is told from another by its end, which a narrow unit would cut off.
const accountShort = v => v.name.split("@")[0].replace(/^.*\*{3}/, "…");

/* What a provider with no account says, since no session of it can start. */
const noAccountText = p => `No ${p.label} account is added yet, so no ${p.label} session can start`;

/* One provider on the status bar, always the same width: its mark, the account, the limit
   nearest its end by name and number, and under them a segment per limit. `alert` marks it when
   the board has something to say about the account, and `checking` while the accounts are read.
   A provider with no account says so in place of an account. */
function accountUnit(p, t, alert, checking) {
  const { v, pending } = unitAccount(p);
  const lead = v && tightest(v, true);
  const dead = !v || v.state === "signed_out" || v.state === "no_plan";
  const say = pending ? "switching…" : !v ? "no account" : v.state === "signed_out" ? "signed out"
    : v.state === "no_plan" ? "no paid plan" : lead ? "" : v.api ? "pays by use" : "no numbers yet";
  const tone = dead ? "bad" : lead ? accountTone(lead.pct) : "";
  const out = !pending && (dead || v.blocked || alert);
  const cls = ["pu", tone, out ? "out" : "", pending ? "busy" : "", !pending && v && v.stale ? "stale" : "",
    ACCOUNT_OPEN && ACCOUNT_FOR === p.id ? "open" : ""]
    .filter(Boolean).join(" ");
  const segs = v ? v.limits.map(l => `<i class="${accountTone(l.pct)}"><b style="width:${l.pct}%"></b></i>`).join("") : "";
  const label = v ? `${p.label}, ${v.name}: ${say || `${lead.label} ${lead.pct}% used`}. Click for every ${p.label} account`
    : `${noAccountText(p)}. Click for Add and manage accounts`;
  return `<button class="${cls}" data-unit="${esc(p.id)}" data-k="unit:${esc(p.id)}" aria-expanded="${ACCOUNT_OPEN && ACCOUNT_FOR === p.id}"`
    + ` aria-label="${esc(label)}">${providerLogo(p.id, p.label)}<span class="pu-b"><span class="pu-t">`
    + (v ? `<span class="who">${esc(accountShort(v))}</span>` : "")
    + (checking ? `<span class="spin" aria-hidden="true">${REFRESH_SVG}</span>` : "")
    + (say ? `<span class="say">${say}</span>`
      : `<span class="lead"><span class="k">${esc(limitShort(lead.key))}</span><b>${lead.pct}%</b></span>`)
    + `</span><span class="pu-s${segs ? "" : " none"}">${segs}</span></span></button>`;
}

/* What a provider's unit shows while the pointer rests on it: every limit with its reset. */
function accountHoverHTML(id) {
  const data = accountsPanel().data;
  const t = now();
  const p = data && accountProviders(data, t).find(q => q.id === id);
  if (!p) return "";
  const { v } = unitAccount(p);
  if (!v) {
    return `<div class="hh">${providerLogo(p.id, p.label)}<b>${esc(p.label)}</b></div><p class="hn bad">${esc(noAccountText(p))}.</p>`
      + `<p class="hf">Click for Add and manage accounts</p>`;
  }
  const lead = tightest(v, true);
  const [tone, note] = accountNote(v, t);
  const rows = v.limits.map(l => `<div class="hl${l === lead ? " lead" : ""}"><span class="k">${esc(l.label)}</span>`
    + `<span class="bar"><i class="${accountTone(l.pct)}" style="width:${l.pct}%"></i></span>`
    + `<b class="${accountTone(l.pct)}">${l.pct}%</b><span class="r">${resetText(l, t)}</span></div>`).join("");
  return `<div class="hh">${providerLogo(p.id, p.label)}<b>${esc(p.label)}</b><span class="who">${esc(v.name)}</span>`
    + `${v.plan ? `<span class="plan">${esc(v.plan)}</span>` : ""}</div>`
    + (rows ? `<div class="hls">${rows}</div>` : "")
    + (note ? `<p class="hn ${tone}">${esc(note)}</p>` : "")
    + (v.stale ? `<p class="hn warn">These numbers are ${ageSpan(v.updated, "", true)} old.</p>` : "")
    + `<p class="hf">Click for every ${esc(p.label)} account</p>`;
}

function accountPanel(providers, t) {
  const busy = !!(ACCOUNT_SWITCH && !ACCOUNT_SWITCH.failed);
  // Another provider's offer would name an account this list does not hold.
  const ids = new Set(providers.map(p => p.id));
  const mine = ACCOUNT_WATCH && { ...ACCOUNT_WATCH, offers: (ACCOUNT_WATCH.offers || []).filter(o => ids.has(o.provider)) };
  const watch = accountWatchText(mine, providers.flatMap(p => p.views));
  const move = accountMoveText(ACCOUNT_MOVE);
  const keys = limitKeys(providers.flatMap(p => p.views));
  // CSS `repeat()` rejects a count of 0, which would drop the table's whole grid.
  return `<div class="acct-pop" style="--limits:${Math.max(keys.length, 1)}">` + accountTable(providers, keys, t, busy)
    + (watch && watch.lines.length ? `<div class="acct-foot alert" title="${esc(watch.tip)}">${watch.lines.map(esc).join("<br>")}</div>` : "")
    + (move ? `<div class="acct-foot" title="${esc(move.tip)}">${esc(move.line)}</div>` : "")
    + `<div class="acct-foot"><button class="linkbtn" data-act="manage" data-k="manage">Add and manage accounts</button></div></div>`;
}

/* Every provider with its accounts, as both the status bar and Settings draw them. */
function accountProviders(data, t) {
  return data.providers.map(q => ({
    id: q.id, label: q.label, ways: payWays(q),
    views: q.accounts.map(a => ({ ...accountView(a, q.in_use, t), provider: q.id, vendor: q.label,
      // Whether it pays by API usage, so it has no limits.
      api: !!q.api_plan && a.plan === q.api_plan })),
  }));
}

function renderAccounts() {
  agentRenderUsage();
  const p = accountsPanel();
  const data = p.present && p.ok && p.data;
  const box = el("accounts");
  if (!data || !Array.isArray(data.providers) || !data.providers.length) {
    box.hidden = true;
    ACCOUNT_OPEN = false;
    ACCOUNT_HTML = null;
    return;
  }
  const t = now();
  const providers = accountProviders(data, t);
  const extras = accountExtras(providers);
  let html = providers.map(p => accountUnit(p, t, extras.alert.has(p.id), data.checking)).join("") + extras.html;
  const shown = providers.filter(p => p.id === ACCOUNT_FOR);
  if (ACCOUNT_OPEN && shown.length) html += accountPanel(shown, t);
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
  placeAccounts();
  renderStatusbar();
}

// Moves the open list left as far as it takes to stay inside the window. The list is
// positioned inside the status bar's accounts box, so `left` counts from that box.
function placeAccounts() {
  const box = el("accounts"), pop = box.querySelector(".acct-pop");
  if (!pop) return;
  const at = box.getBoundingClientRect().left, width = pop.getBoundingClientRect().width;
  // On the status bar the list opens over the unit clicked, its right edge on the unit's.
  const unit = ACCOUNT_FOR && box.querySelector(`[data-unit="${CSS.escape(ACCOUNT_FOR)}"]`);
  const want = unit ? unit.getBoundingClientRect().right - width : at;
  pop.style.left = `${Math.max(8, Math.min(want, innerWidth - width - 8)) - at}px`;
}
window.addEventListener("resize", placeAccounts);

function toggleAccounts(open) {
  const next = open === undefined ? !ACCOUNT_OPEN : open;
  if (next === ACCOUNT_OPEN) return;
  ACCOUNT_OPEN = next;
  if (!STATE) return;
  renderAccounts();
  if (ACCOUNT_OPEN && accountsCheckDue()) refreshAccounts(true);
}

// Whether an account's last check is too old for a list just opened, and none is running.
function accountsCheckDue() {
  const { data } = accountsPanel();
  if (!data || data.checking) return false;
  const t = now();
  return data.providers.some(p => p.accounts.some(a => t - (a.checked_at || 0) > ACCOUNT_RECHECK));
}

// Focus returns to the provider's unit, so a keyboard dismiss does not lose the caret.
function closeAccounts() {
  const focused = document.activeElement && el("accounts").contains(document.activeElement);
  toggleAccounts(false);
  const unit = focused && ACCOUNT_FOR && el("accounts").querySelector(`[data-unit="${CSS.escape(ACCOUNT_FOR)}"]`);
  if (unit) unit.focus({ preventScroll: true });
}

async function accountPost(body) {
  // Under a host the host keeps the accounts for every board, so every account action goes there.
  const url = HOSTED ? `${HOSTED.root}host/api/accounts` : `${API}account`;
  const res = await fetch(url, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify(body),
  });
  const reply = await res.json().catch(() => ({}));
  return { ok: res.ok && reply.ok, message: reply.message || reply.error || `the board refused this (${res.status})` };
}

async function switchAccount(to) {
  const p = accountsPanel();
  const own = p.present && p.data && p.data.providers.find(q => q.accounts.some(a => a.id === to));
  if (!own || (ACCOUNT_SWITCH && !ACCOUNT_SWITCH.failed) || own.in_use === to) return;
  const from = own.in_use;
  const viewOf = id => accountView(own.accounts.find(a => a.id === id) || { id }, from, now());
  const target = viewOf(to), before = viewOf(from);
  clearTimeout(ACCOUNT_FAIL_TIMER);
  ACCOUNT_SWITCH = { to, failed: null };
  renderAccounts();
  renderSettings();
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
    own.switched_at = now();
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
  rereadAccounts();
}

/* Reads what an account action changed: the board's snapshot, and under a host its accounts. */
function rereadAccounts() {
  ETAG = null;
  return Promise.all([HOSTED && readAccounts(), poll()]);
}

/* Checks every account's limits now. `quiet` shows no toast, for a check nobody asked for. */
async function refreshAccounts(quiet = false) {
  let result;
  try {
    result = await accountPost({ op: "refresh" });
  } catch (err) {
    result = { ok: false, message: `the board could not reach the server: ${err}` };
  }
  if (!quiet) toast(result.message, null, !result.ok);
  rereadAccounts();
}

el("accounts").addEventListener("click", e => {
  const unit = e.target.closest("[data-unit]");
  if (unit) {
    // The bar is its own stacking context, so the list would open under the drawer's scrim.
    showMachine(false);
    const same = ACCOUNT_FOR === unit.dataset.unit;
    ACCOUNT_FOR = unit.dataset.unit;
    if (same || !ACCOUNT_OPEN) toggleAccounts();
    else renderAccounts();
    return;
  }
  const act = e.target.closest("[data-act]");
  if (act) {
    e.stopPropagation();
    if (act.dataset.act === "manage") { closeAccounts(); openSettings("accounts"); }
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
