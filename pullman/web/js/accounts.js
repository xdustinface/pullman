"use strict";

// ---------------------------------------------------------------------------
// Settings, Accounts: every account with its sign-in and its limits, a card per
// provider. The provider's own page does the signing in. The status bar's units
// and list in band.js only switch.
// ---------------------------------------------------------------------------
/* The providers' marks, on a 24 by 24 field. One without a mark shows its first letter. */
const PROVIDER_LOGOS = {
  claude: "M4.709 15.955l4.72-2.647.08-.23-.08-.128H9.2l-.79-.048-2.698-.073-2.339-.097-2.266-.122-.571-.121L0 11.784l.055-.352.48-.321.686.06 1.52.103 2.278.158 1.652.097 2.449.255h.389l.055-.157-.134-.098-.103-.097-2.358-1.596-2.552-1.688-1.336-.972-.724-.491-.364-.462-.158-1.008.656-.722.881.06.225.061.893.686 1.908 1.476 2.491 1.833.365.304.145-.103.019-.073-.164-.274-1.355-2.446-1.446-2.49-.644-1.032-.17-.619a2.97 2.97 0 01-.104-.729L6.283.134 6.696 0l.996.134.42.364.62 1.414 1.002 2.229 1.555 3.03.456.898.243.832.091.255h.158V9.01l.128-1.706.237-2.095.23-2.695.08-.76.376-.91.747-.492.584.28.48.685-.067.444-.286 1.851-.559 2.903-.364 1.942h.212l.243-.242.985-1.306 1.652-2.064.73-.82.85-.904.547-.431h1.033l.76 1.129-.34 1.166-1.064 1.347-.881 1.142-1.264 1.7-.79 1.36.073.11.188-.02 2.856-.606 1.543-.28 1.841-.315.833.388.091.395-.328.807-1.969.486-2.309.462-3.439.813-.042.03.049.061 1.549.146.662.036h1.622l3.02.225.79.522.474.638-.079.485-1.215.62-1.64-.389-3.829-.91-1.312-.329h-.182v.11l1.093 1.068 2.006 1.81 2.509 2.33.127.578-.322.455-.34-.049-2.205-1.657-.851-.747-1.926-1.62h-.128v.17l.444.649 2.345 3.521.122 1.08-.17.353-.608.213-.668-.122-1.374-1.925-1.415-2.167-1.143-1.943-.14.08-.674 7.254-.316.37-.729.28-.607-.461-.322-.747.322-1.476.389-1.924.315-1.53.286-1.9.17-.632-.012-.042-.14.018-1.434 1.967-2.18 2.945-1.726 1.845-.414.164-.717-.37.067-.662.401-.589 2.388-3.036 1.44-1.882.93-1.086-.006-.158h-.055L4.132 18.56l-1.13.146-.487-.456.061-.746.231-.243 1.908-1.312-.006.006z",
  codex: "M8.086.457a6.105 6.105 0 013.046-.415c1.333.153 2.521.72 3.564 1.7a.117.117 0 00.107.029c1.408-.346 2.762-.224 4.061.366l.063.03.154.076c1.357.703 2.33 1.77 2.918 3.198.278.679.418 1.388.421 2.126a5.655 5.655 0 01-.18 1.631.167.167 0 00.04.155 5.982 5.982 0 011.578 2.891c.385 1.901-.01 3.615-1.183 5.14l-.182.22a6.063 6.063 0 01-2.934 1.851.162.162 0 00-.108.102c-.255.736-.511 1.364-.987 1.992-1.199 1.582-2.962 2.462-4.948 2.451-1.583-.008-2.986-.587-4.21-1.736a.145.145 0 00-.14-.032c-.518.167-1.04.191-1.604.185a5.924 5.924 0 01-2.595-.622 6.058 6.058 0 01-2.146-1.781c-.203-.269-.404-.522-.551-.821a7.74 7.74 0 01-.495-1.283 6.11 6.11 0 01-.017-3.064.166.166 0 00.008-.074.115.115 0 00-.037-.064 5.958 5.958 0 01-1.38-2.202 5.196 5.196 0 01-.333-1.589 6.915 6.915 0 01.188-2.132c.45-1.484 1.309-2.648 2.577-3.493.282-.188.55-.334.802-.438.286-.12.573-.22.861-.304a.129.129 0 00.087-.087A6.016 6.016 0 015.635 2.31C6.315 1.464 7.132.846 8.086.457zm-.804 7.85a.848.848 0 00-1.473.842l1.694 2.965-1.688 2.848a.849.849 0 001.46.864l1.94-3.272a.849.849 0 00.007-.854l-1.94-3.393zm5.446 6.24a.849.849 0 000 1.695h4.848a.849.849 0 000-1.696h-4.848z",
};
const BIN_SVG = `<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.4" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M2.5 4.2h11M6.2 4V2.7h3.6V4M4 4.4l.6 8.9h6.8l.6-8.9M6.8 7v3.6M9.2 7v3.6"/></svg>`;
const TICK_SVG = `<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="m3 8.5 3.2 3.2L13 4.8"/></svg>`;

function providerLogo(id, label, cls = "") {
  const mark = PROVIDER_LOGOS[id]
    ? `<svg viewBox="0 0 24 24" fill="currentColor" fill-rule="evenodd"><path d="${PROVIDER_LOGOS[id]}"/></svg>`
    : esc(String(label || id).slice(0, 1));
  return `<span class="plogo ${esc(id)} ${cls}" aria-hidden="true">${mark}</span>`;
}

const accountDate = ts => `${new Date(ts * 1000).getDate()} ${ACCOUNT_MONTHS[new Date(ts * 1000).getMonth()]}`;

/* What an account's sign-in says, as `[tone, words]`. */
function accountSignedIn(v, t) {
  if (v.state === "signed_out") {
    return ["bad", v.expires && v.expires <= t ? `Its sign-in ended ${accountDate(v.expires)}` : "Signed out"];
  }
  if (v.state === "no_plan") return ["bad", "No paid plan, so no session can run on it"];
  if (v.state === "expiring") return ["warn", `Its sign-in ends ${accountDay(v.expires)}`];
  if (v.state === "unchecked") return ["", "Not checked yet"];
  if (v.state === "unknown") return ["warn", "It could not be checked"];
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

const acctButton = (act, v, label, cls = "", title = "") => `<button class="rbtn tiny ${cls}" data-acct="${act}"`
  + ` data-provider="${esc(v.provider)}" data-id="${esc(v.id)}"${title ? ` title="${esc(title)}"` : ""}>${label}</button>`;

/* One account. `keys` are the limits its provider's accounts have between them, so a limit
   sits in the same column on every row. */
function accountCard(v, keys, t, flow) {
  const [tone, words] = accountSignedIn(v, t);
  const usable = v.state !== "signed_out" && v.state !== "no_plan";
  const switching = ACCOUNT_SWITCH && !ACCOUNT_SWITCH.failed;
  const check = `<button class="linkbtn" data-acct="refresh">Check now</button>`;
  const lines = [`<span class="st"><span class="${tone}">${tone ? `<i class="dot ${tone}"></i>` : ""}${esc(words)}</span>`
    + `${v.own ? " · your terminal's login" : ""}${v.renews && usable ? ` · renews ${v.renews}` : ""}</span>`];
  if (v.credits) {
    lines.push(`<span class="st">${v.credits} unused limit reset${v.credits === 1 ? "" : "s"}`
      + `${v.creditsEnd ? `, ${v.credits === 1 ? "expires" : "the first expires"} ${accountDate(v.creditsEnd)}` : ""}</span>`);
  }
  if (v.stale) lines.push(`<span class="st warn">Its limits are ${ageSpan(v.updated, "", true)} old. ${check}</span>`);
  else if (usable && !v.limits.length && v.state !== "unchecked") {
    lines.push(`<span class="st warn" title="${esc(v.error)}">Its limits could not be read. ${check}</span>`);
  }
  let act;
  if (switching && ACCOUNT_SWITCH.to === v.id) act = `<span class="inuse">switching…</span>`;
  else if (v.state === "signed_out") act = acctButton("sign_in", v, "Sign in again", "go");
  else {
    act = (v.state === "expiring" ? acctButton("sign_in", v, "Renew", "", "Sign in again, so it does not end") : "")
      + (v.active ? `<span class="inuse">${TICK_SVG}In use</span>`
        : usable && !switching ? acctButton("use", v, "Use", "", "Start sessions on it, and move the running ones over") : "");
  }
  if (!v.own && !v.active) {
    act += `<button class="acctbin" data-acct="remove" data-id="${esc(v.id)}" title="Remove this account"`
      + ` aria-label="Remove ${esc(v.name)}">${BIN_SVG}</button>`;
  }
  const fold = SETTINGS_FOLD && SETTINGS_FOLD.kind === "account" && SETTINGS_FOLD.id === v.id ? removeFold(v, SETTINGS_FOLD.busy)
    : flow && flow.account === v.id ? signInFold(flow, v.vendor, v.name) : "";
  return `<div class="ax${v.active ? " on" : ""}" data-row="${esc(v.id)}"><div class="who">`
    + `<div class="l1"><b>${esc(v.name)}</b>${v.plan ? `<span class="plan">${esc(v.plan)}</span>` : ""}</div>${lines.join("")}</div>`
    + `<div class="lims">${v.limits.length ? keys.map(k => accountLimit(v.limits.find(l => l.key === k), v.stale, t)).join("") : ""}</div>`
    + `<div class="acts">${act}</div>${fold}</div>`;
}

function removeFold(v, busy) {
  return `<div class="sfold"><div class="head">Remove ${esc(v.name)}?</div>
    <div class="composenote">This signs the account out on this machine. Its conversations stay, and you can add it again later.</div>
    <div class="composeacts"><span class="sp"></span>
      <button class="rbtn" data-settings="cancel"${busy ? " disabled" : ""}>Cancel</button>
      <button class="rbtn stop" data-acct="gone" data-provider="${esc(v.provider)}" data-id="${esc(v.id)}"${busy ? " disabled" : ""}>${busy ? "Removing…" : "Remove account"}</button></div>
  </div>`;
}

/* Where the sign-in stands. `again` is the name of the account signed in to once more, empty
   while one is added. */
function signInFold(flow, vendor, again) {
  const name = esc(vendor);
  const fold = (head, note, acts) => `<div class="sfold signin"><div class="head">${head}</div>`
    + `<div class="composenote">${note}</div><div class="composeacts">${acts}</div></div>`;
  const button = (act, label, cls = "") => `<button class="rbtn ${cls}" data-acct="${act}" data-provider="${esc(flow.provider)}"`
    + ` data-id="${esc((act === "use" ? flow.signed : flow.account) || "")}">${label}</button>`;
  if (flow.step === "waiting") {
    const links = flow.url ? ` ${extLink(flow.url, `class="linkbtn"`, "Open the page again", "")}`
      + ` · <button class="linkbtn" data-copy="${esc(flow.url)}">Copy its link</button>` : "";
    const code = flow.takes_code ? `<input type="text" id="acct-code" autocomplete="off" spellcheck="false"
        placeholder="Got a code instead? Paste it here" aria-label="Sign-in code">${button("code", "Continue")}` : "";
    return fold(`<span class="acct-spin">${REFRESH_SVG}</span>Finish signing in to ${name} in your browser`,
      `${again ? `Sign in as <b>${esc(again)}</b>. ` : ""}${name}'s own page does the signing in. Pullman never sees your password or your login.${links}`,
      `${code}<span class="sp"></span>${button("cancel", "Cancel")}`);
  }
  const retry = `<span class="sp"></span>${button("cancel", "Close")}${button(flow.account ? "sign_in" : "add", "Try again", "go")}`;
  if (flow.step === "done") {
    return fold(`<i class="dot ok"></i>${esc(flow.email || vendor)} is ${again ? "signed in again" : "added"}`,
      again ? "Its limits are being checked." : "Sessions stay where they are until you switch to it.",
      `${again ? "" : button("use", "Use it now")}<span class="sp"></span>${button("cancel", "Done", "go")}`);
  }
  if (flow.step === "already_added") {
    return fold(`<i class="dot warn"></i>${esc(flow.error)}`,
      `Your browser was signed in to that account. Try again and sign out of it on ${name}'s page first, or copy the link into a private window.`, retry);
  }
  return fold(`<i class="dot bad"></i>${name} did not finish the sign-in`,
    `${esc(flow.error.charAt(0).toUpperCase() + flow.error.slice(1))}${/[.!?]$/.test(flow.error) ? "" : "."}`, retry);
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
  const t = now(), flow = STATE.account_sign_in;
  const providers = accountProviders(data, t);
  const label = data.checking ? "Checking every account's limits…" : "Check every account's limits now";
  return accountNotices(providers.flatMap(q => q.views)) + providers.map(q => {
    const keys = limitKeys(q.views);
    const read = q.views.filter(v => v.updated).map(v => v.updated);
    const count = `${q.views.length} account${q.views.length === 1 ? "" : "s"}`;
    return `<section class="acctcard"><div class="aph">${providerLogo(q.id, q.label, "tile")}`
      + `<div><h2>${esc(q.label)}</h2><p>${count}${read.length ? ` · checked ${ageSpan(Math.min(...read), "", true)} ago` : ""}</p></div>`
      + `<span class="sp"></span><button class="acct-refresh${data.checking ? " spin" : ""}" data-acct="refresh" title="${label}" aria-label="${label}">${REFRESH_SVG}</button>`
      + `<button class="rbtn" data-acct="add" data-provider="${esc(q.id)}" aria-label="Add ${esc(q.label)} account"`
      + ` title="Opens ${esc(q.label)}'s own sign-in in your browser">Add account</button></div>`
      + (flow && flow.provider === q.id && !flow.account ? signInFold(flow, q.label, "") : "")
      + (q.views.length ? q.views.map(v => accountCard(v, keys, t, flow)).join("")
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
  if (says || !result.ok) toast(result.message, null, !result.ok);
  await rereadAccounts();
  return result.ok;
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
  const { acct: what, provider, id } = act.dataset;
  if (what === "refresh") refreshAccounts();
  else if (what === "code") sendSignInCode();
  else if (what === "cancel") accountAct({ op: "cancel" });
  else if (what === "add") accountAct({ op: "add", provider });
  else if (what === "sign_in") accountAct({ op: "sign_in", provider, account: id });
  else if (what === "gone") removeAccount(provider, id);
  else if (what === "remove") { SETTINGS_FOLD = { kind: "account", id }; renderSettings(); }
  else if (what === "use") {
    const flow = STATE && STATE.account_sign_in;
    // The account just added is now in use, so its "Use it now" has nothing left to say.
    if (flow && flow.signed === id) await accountAct({ op: "cancel" });
    switchAccount(id);
  }
}

document.addEventListener("click", ev => {
  const act = ev.target instanceof Element ? ev.target.closest("[data-acct]") : null;
  if (act) accountClick(act);
});
document.addEventListener("keydown", ev => {
  if (ev.key === "Enter" && ev.target && ev.target.id === "acct-code") { ev.preventDefault(); sendSignInCode(); }
});
