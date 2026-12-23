"use strict";

// ---------------------------------------------------------------------------
// Settings, Accounts: every account with its sign-in and its limits, a card per
// provider. The provider's own page does the signing in. The status bar's units
// and list in band.js only switch.
// ---------------------------------------------------------------------------
const BIN_SVG = `<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.4" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M2.5 4.2h11M6.2 4V2.7h3.6V4M4 4.4l.6 8.9h6.8l.6-8.9M6.8 7v3.6M9.2 7v3.6"/></svg>`;
const TICK_SVG = `<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="m3 8.5 3.2 3.2L13 4.8"/></svg>`;

function providerLogo(id, label, cls = "") {
  const mark = PROVIDER_LOGOS[id]
    ? `<svg viewBox="0 0 24 24" fill="currentColor" fill-rule="evenodd"><path d="${PROVIDER_LOGOS[id]}"/></svg>`
    : esc(String(label || id).slice(0, 1));
  return `<span class="plogo ${esc(id)} ${cls}" aria-hidden="true">${mark}</span>`;
}

// Why the key just sent was refused, shown under its field until another one is typed.
let KEY_REFUSED = "";

const accountDate = ts => `${new Date(ts * 1000).getDate()} ${ACCOUNT_MONTHS[new Date(ts * 1000).getMonth()]}`;

/* What an account's sign-in says, as `[tone, words]`. */
function accountSignedIn(v, t) {
  if (v.state === "signed_out" && v.provider === "antigravity") return ["bad", "Google signed out or switched accounts"];
  if (v.state === "signed_out") {
    return ["bad", v.expires && v.expires <= t ? `Its sign-in ended ${accountDate(v.expires)}` : "Signed out"];
  }
  if (v.state === "no_plan") return ["bad", "No paid plan, so no session can run on it"];
  if (v.state === "expiring") return ["warn", `Its sign-in ends ${accountDay(v.expires)}`];
  if (v.state === "unchecked") return ["", "Not checked yet"];
  if (v.state === "unknown") return ["warn", "It could not be checked"];
  if (v.api) return ["", "Pays by API usage"];
  return ["", v.expires ? `Signed in until ${accountDate(v.expires)}` : "Signed in"];
}

/* One meter: its name and how full it is over a bar, then `foot`. */
function limitMeter(name, pct, title, stale = false, foot = "") {
  const tone = accountTone(pct);
  return `<div class="lim" title="${esc(title)}"><div class="t"><span>${esc(name)}</span><b class="${tone}">${pct}%</b></div>`
    + `<span class="bar${stale ? " stale" : ""}"><i class="${tone}" style="width:${pct}%"></i></span>${foot}</div>`;
}

function accountLimit(l, stale, t) {
  if (!l) return `<div class="lim"></div>`;
  return limitMeter(l.key, l.pct, `${l.label} limit`, stale, `<span class="r">${resetText(l, t)}</span>`);
}

/* Said in place of the limits of an account that pays by API usage. */
function noLimits(v) {
  const { biller, usage } = apiWay(v.provider);
  return `<div class="nolims">No limits to show<br>${extLink(usage, `class="linkbtn"`, `See usage at ${biller}`, "")}</div>`;
}

const acctButton = (act, v, label, cls = "", title = "") => `<button class="rbtn tiny ${cls}" data-acct="${act}"`
  + ` data-provider="${esc(v.provider)}" data-id="${esc(v.id)}"${title ? ` title="${esc(title)}"` : ""}>${label}</button>`;

/* One account. `keys` are the limits its provider's accounts have between them, so a limit
   sits in the same column on every row. */
function accountCard(v, keys, t, flow) {
  const [tone, words] = accountSignedIn(v, t);
  const usable = v.state !== "signed_out" && v.state !== "no_plan";
  const switching = ACCOUNT_SWITCH && !ACCOUNT_SWITCH.failed;
  const check = `<button class="linkbtn" data-acct="refresh">Check now</button>`;
  const aside = !v.api ? v.renews && usable && `renews ${v.renews}` : v.state === "unknown" ? check
    : v.state === "ok" && `<button class="linkbtn" data-acct="sign_in" data-provider="${esc(v.provider)}" data-id="${esc(v.id)}">${apiWay(v.provider).again || "Sign in again"}</button>`;
  const lines = [`<span class="st"${v.api && v.error ? ` title="${esc(v.error)}"` : ""}><span class="${tone}">${tone ? `<i class="dot ${tone}"></i>` : ""}${esc(words)}</span>`
    + `${aside ? ` · ${aside}` : ""}</span>`];
  if (v.state === "signed_out" && v.provider === "antigravity" && v.error) {
    lines.push(`<span class="st">${esc(v.error)}</span>`);
  }
  if (v.credits) {
    lines.push(`<span class="st">${v.credits} unused limit reset${v.credits === 1 ? "" : "s"}`
      + `${v.creditsEnd ? `, ${v.credits === 1 ? "expires" : "the first expires"} ${accountDate(v.creditsEnd)}` : ""}</span>`);
  }
  if (v.stale) lines.push(`<span class="st warn">Its limits are ${ageSpan(v.updated, "", true)} old. ${check}</span>`);
  else if (usable && !v.api && !v.limits.length && v.state !== "unchecked") {
    lines.push(`<span class="st warn" title="${esc(v.error)}">Its limits could not be read. ${check}</span>`);
  }
  let act;
  if (switching && ACCOUNT_SWITCH.to === v.id) act = `<span class="inuse">switching…</span>`;
  // A sign-in from here does nothing while Google holds another account, so only a check can help.
  else if (v.state === "signed_out" && v.provider === "antigravity" && (v.error || "").startsWith("Google switched accounts")) {
    act = acctButton("refresh", v, "Check again", "", `Once you have signed in to ${v.name} in Antigravity`);
  } else if (v.state === "signed_out") act = acctButton("sign_in", v, v.api && apiWay(v.provider).act || "Sign in again", "go");
  else {
    act = (v.state === "expiring" ? acctButton("sign_in", v, "Renew", "", "Sign in again, so it does not end") : "")
      + (v.active ? `<span class="inuse">${TICK_SVG}In use</span>`
        : usable && !switching ? acctButton("use", v, "Use", "", "Start sessions on it, and move the running ones over") : "");
  }
  if (!v.active || v.provider === "antigravity") {
    act += `<button class="acctbin" data-acct="remove" data-id="${esc(v.id)}" title="Remove this account"`
      + ` aria-label="Remove ${esc(v.name)}">${BIN_SVG}</button>`;
  }
  const fold = SETTINGS_FOLD && SETTINGS_FOLD.kind === "account" && SETTINGS_FOLD.id === v.id ? removeFold(v, SETTINGS_FOLD.busy)
    : flow && flow.account === v.id ? signInFold(flow, v.vendor, v.name) : "";
  return `<div class="ax${v.active ? " on" : ""}" data-row="${esc(v.id)}"><div class="who">`
    + `<div class="l1"><b>${esc(v.name)}</b>${v.plan ? `<span class="plan">${esc(v.plan)}</span>` : ""}</div>${lines.join("")}</div>`
    + `<div class="lims">${v.limits.length ? keys.map(k => accountLimit(v.limits.find(l => l.key === k), v.stale, t)).join("") : v.api ? noLimits(v) : ""}</div>`
    + `<div class="acts">${act}</div>${fold}</div>`;
}

function removeFold(v, busy) {
  return `<div class="sfold"><div class="head">Remove ${esc(v.name)}?</div>
    <div class="composenote">${v.provider === "antigravity" ? "This disconnects Pullman. You stay signed in to Antigravity and keep your conversations."
      : "This signs the account out on this machine. Its conversations stay, and you can add it again later."}</div>
    <div class="composeacts"><span class="sp"></span>
      <button class="rbtn" data-settings="cancel"${busy ? " disabled" : ""}>Cancel</button>
      <button class="rbtn stop" data-acct="gone" data-provider="${esc(v.provider)}" data-id="${esc(v.id)}"${busy ? " disabled" : ""}>${busy ? "Removing…" : "Remove account"}</button></div>
  </div>`;
}

/* The question how to pay for the sessions of the provider `q`, asked before an account is added. */
function waysFold(q) {
  return `<div class="sfold ways"><div class="head">How do you pay for ${esc(q.label)}?<span class="sp"></span>`
    + `<button class="linkbtn" data-settings="cancel">Cancel</button></div>`
    + wayRows(q.ways, w => `<button class="rbtn" data-acct="add" data-provider="${esc(q.id)}" data-api="${w.api ? 1 : ""}">${w.act}</button>`) + `</div>`;
}

/* Where the sign-in stands. `again` is the name of the account signed in to once more, empty
   while one is added. `first` says that its provider has no other account, so it is in use already. */
function signInFold(flow, vendor, again, first = false) {
  const name = esc(vendor), way = flow.api ? apiWay(flow.provider) : {}, step = keyStep(flow);
  // Who has the page that does the signing in.
  const whose = way.biller || name;
  const fold = (head, note, acts, after = "") => `<div class="sfold signin"><div class="head">${head}</div>`
    + `${note ? `<div class="composenote">${note}</div>` : ""}${acts ? `<div class="composeacts">${acts}</div>` : ""}${after}</div>`;
  const button = (act, label, cls = "") => `<button class="rbtn ${cls}" data-acct="${act}" data-provider="${esc(flow.provider)}"`
    + ` data-id="${esc((act === "use" ? flow.signed : flow.account) || "")}" data-api="${flow.api ? 1 : ""}">${label}</button>`;
  const cancel = `<span class="sp"></span>${button("cancel", "Cancel")}`;
  if (step === "paste") {
    return fold(again ? `Replace the key of ${esc(again)}` : `Paste an ${way.key}`,
      `${keyNote(name)} ${extLink(flow.url, `class="linkbtn"`, way.make, "")}`,
      `<input type="password" id="acct-code" data-for="${esc(signInName(flow))}" autocomplete="off" spellcheck="false" placeholder="Paste the whole key" aria-label="${way.key}"`
        + `${KEY_REFUSED ? ` aria-invalid="true" aria-describedby="acct-refused"` : ""}>${button("code", again ? way.again : "Add account", "go")}${cancel}`,
      KEY_REFUSED && `<p class="refused" id="acct-refused" role="alert">${esc(sentence(KEY_REFUSED))}</p>`);
  }
  // Nothing takes a key back once it is on its way, so there is no Cancel.
  if (step === "store") return fold(`<span class="acct-spin">${REFRESH_SVG}</span>${name} is storing the key`, "", "");
  if (flow.step === "waiting") {
    const links = flow.url ? ` ${extLink(flow.url, `class="linkbtn"`, "Open the page again", "")}`
      + ` · <button class="linkbtn" data-copy="${esc(flow.url)}">Copy its link</button>` : "";
    const code = flow.takes_code ? `<input type="text" id="acct-code" data-for="${esc(signInName(flow))}" autocomplete="off" spellcheck="false"
        placeholder="Got a code instead? Paste it here" aria-label="Sign-in code">${button("code", "Continue")}` : "";
    // An account without an email goes by its id, which means nothing to the provider.
    return fold(`<span class="acct-spin">${REFRESH_SVG}</span>Finish signing in to ${way.place || name} in your browser`,
      `${again && again !== flow.account ? `Sign in as <b>${esc(again)}</b>. ` : ""}${whose}'s own page does the signing in. Pullman never sees your password or your login.${links}`,
      `${code}${cancel}`);
  }
  const retry = `<span class="sp"></span>${button("cancel", "Close")}${button(flow.account ? "sign_in" : "add", "Try again", "go")}`;
  if (flow.step === "done" && flow.provider === "antigravity") {
    return fold(`Linked ${esc(flow.email || vendor)}`, "Choose Gemini 4 Neon on a new task card.",
      `<span class="sp"></span>${button("cancel", "Done", "go")}`);
  }
  if (flow.step === "done") {
    return fold(`<i class="dot ok"></i>${esc(flow.email || vendor)} ${!again ? "is added" : way.key ? "has a new key" : "is signed in again"}`,
      again ? (flow.api ? "New sessions use it. One that is running may have to be started again." : "Its limits are being checked.")
        : first ? "New sessions start on it." : "Sessions stay where they are until you switch to it.",
      `${again || first ? "" : button("use", "Use it now")}<span class="sp"></span>${button("cancel", "Done", "go")}`);
  }
  if (flow.step === "already_added") {
    return fold(`<i class="dot warn"></i>${esc(flow.error)}`, way.key ? (again ? "Paste another key." : "Paste another key to add a second account.")
      : `Your browser was signed in to that account. Try again and sign out of it on ${whose}'s page first, or copy the link into a private window.`, retry);
  }
  return fold(`<i class="dot bad"></i>${name} did not ${way.key ? "take the key" : "finish the sign-in"}`, esc(sentence(flow.error)), retry);
}

/* The accounts to offer instead of the ones in use, and how far a move of sessions got. */
function accountNotices(views) {
  const watch = accountWatchText(ACCOUNT_WATCH, views);
  const move = accountMoveText(ACCOUNT_MOVE);
  const busy = ACCOUNT_SWITCH && !ACCOUNT_SWITCH.failed;
  let html = "";
  if (move) {
    html += `<div class="acctmove" title="${esc(move.tip)}">${move.remaining ? `<span class="acct-spin">${REFRESH_SVG}</span>` : `<i class="dot ok"></i>`}`
      + `<div><span>${esc(move.line)}</span>`
      + (move.remaining ? `<span class="bar"><i style="width:${Math.round((1 - move.remaining / ACCOUNT_MOVE.total) * 100)}%"></i></span>` : "")
      + `</div></div>`;
  }
  for (const o of watch ? watch.offers : []) {
    html += `<div class="acctoffer">${providerLogo(o.provider, o.vendor)}<div><b>${esc(o.title)}</b><p>${esc(o.detail)}</p></div>`
      + (o.to && !busy ? `<button class="rbtn go" data-acct="use" data-id="${esc(o.to.id)}">Switch to ${esc(o.to.name)}</button>` : "") + `</div>`;
  }
  if (watch && watch.cut) html += `<p class="acctcut" title="${esc(watch.tip)}">${esc(watch.lines[watch.lines.length - 1])}</p>`;
  return html;
}

function accountsPane() {
  const p = accountsPanel();
  const data = p.present && p.data;
  if (!data || !Array.isArray(data.providers)) {
    return `<p class="blurb">${p.error ? `The accounts could not be read: ${esc(p.error)}` : "Reading the accounts…"}</p>`;
  }
  if (!data.providers.length) return `<p class="blurb">No agent Pullman has accounts for is installed on this machine.</p>`;
  const t = now(), flow = signInFlow();
  const providers = accountProviders(data, t);
  const label = data.checking ? "Checking every account's limits…" : "Check every account's limits now";
  return accountNotices(providers.flatMap(q => q.views)) + providers.map(q => {
    const google = q.id === "antigravity";
    const keys = limitKeys(q.views);
    const read = q.views.filter(v => v.updated).map(v => v.updated);
    const count = `${q.views.length} account${q.views.length === 1 ? "" : "s"}`;
    const asks = Boolean(SETTINGS_FOLD) && SETTINGS_FOLD.kind === "ways" && SETTINGS_FOLD.id === q.id;
    return `<section class="acctcard"><div class="aph">${providerLogo(q.id, q.label, "tile")}`
      + `<div><h2>${esc(q.label)}</h2><p>${count}${read.length ? ` · checked ${ageSpan(Math.min(...read), "", true)} ago` : ""}</p></div>`
      + `<span class="sp"></span><button class="acct-refresh${data.checking ? " spin" : ""}" data-acct="refresh" title="${label}" aria-label="${label}">${REFRESH_SVG}</button>`
      + (google && q.views.length ? "" : `<button class="rbtn" data-acct="${q.ways.length ? "ways" : "add"}" data-provider="${esc(q.id)}" aria-label="Add ${esc(q.label)} account"`
      + `${q.ways.length ? ` aria-expanded="${asks}"` : ` title="Opens ${esc(q.label)}'s own sign-in in your browser"`}>Add account</button>`) + "</div>"
      + (asks ? waysFold(q) : flow && flow.provider === q.id && !flow.account
        ? signInFold(flow, q.label, "", q.views.every(v => v.id === flow.signed)) : "")
      + (q.views.length ? q.views.map(v => accountCard(v, keys, t, flow)).join("")
        : google ? '<div class="ax"><div class="who"><span class="st">Add account links the Google login shared by Antigravity on this machine. Choose your personal subscription when signing in. One Google account can be linked at a time.</span></div></div>'
        : `<div class="ax"><div class="who"><span class="st">No ${esc(q.label)} account yet. Add one to start`
          + ` ${esc(q.label)} sessions. Pullman never uses the login your terminal has.</span></div></div>`)
      + `</section>`;
  }).join("");
}

/* Posts an account action and shows what came of it. Returns whether it worked. */
async function accountAct(body, says) {
  let result;
  try {
    result = await accountPost(body);
  } catch (err) {
    result = { ok: false, message: `the board could not reach the server: ${err}` };
  }
  const flow = signInFlow();
  KEY_REFUSED = body.op === "code" && !result.ok && flow && flow.takes_key ? result.message : "";
  if (KEY_REFUSED) renderSettings();
  else if (says || !result.ok) toast(result.message, null, !result.ok);
  await rereadAccounts();
  return result.ok;
}

/* Starts a sign-in, and puts the caret in the field when it asks for a key. */
async function startSignIn(body) {
  SETTINGS_FOLD = null;
  await accountAct(body);
  const field = el("acct-code");
  if (field && field.type === "password") field.focus();
}

function sendSignInCode() {
  const code = el("acct-code").value.trim();
  if (code) accountAct({ op: "code", code });
}

async function removeAccount(provider, id) {
  SETTINGS_FOLD = { kind: "account", id, busy: true };
  renderSettings();
  await accountAct({ op: "remove", provider, account: id }, true);
  // Another fold may have been opened while the account was signed out.
  if (SETTINGS_FOLD && SETTINGS_FOLD.kind === "account" && SETTINGS_FOLD.id === id) SETTINGS_FOLD = null;
  renderSettings();
}

async function accountClick(act) {
  const { acct: what, provider, id, api } = act.dataset;
  if (what === "refresh") refreshAccounts();
  else if (what === "code") sendSignInCode();
  else if (what === "cancel") accountAct({ op: "cancel" });
  else if (what === "ways") {
    const open = SETTINGS_FOLD && SETTINGS_FOLD.kind === "ways" && SETTINGS_FOLD.id === provider;
    SETTINGS_FOLD = open ? null : { kind: "ways", id: provider };
    renderSettings();
  } else if (what === "add") startSignIn({ op: "add", provider, api: api === "1" });
  else if (what === "sign_in") startSignIn({ op: "sign_in", provider, account: id });
  else if (what === "gone") removeAccount(provider, id);
  else if (what === "remove") { SETTINGS_FOLD = { kind: "account", id }; renderSettings(); }
  else if (what === "use") {
    const flow = signInFlow();
    // The account just added is now in use, so its "Use it now" has nothing left to say.
    if (flow && flow.signed === id) await accountAct({ op: "cancel" });
    switchAccount(id);
  }
}

document.addEventListener("click", ev => {
  const act = ev.target instanceof Element ? ev.target.closest("[data-acct]") : null;
  if (act) accountClick(act);
});
document.addEventListener("input", ev => {
  if (KEY_REFUSED && ev.target && ev.target.id === "acct-code") { KEY_REFUSED = ""; renderSettings(); }
});
document.addEventListener("keydown", ev => {
  if (ev.key === "Enter" && ev.target && ev.target.id === "acct-code") { ev.preventDefault(); sendSignInCode(); }
});
