// Drives the accounts in the header's list (`accountRow()`) and in Settings (`accountsPane()`),
// loaded by load-page.js.
//
// An account shows every limit and its next billing day, and what to do once its sign-in or its
// plan has ended.
let fails = 0;
function check(name, got, want) {
  if (got === want) { console.log("  ok  " + name); return; }
  fails++;
  console.log("  FAIL " + name + " — got " + JSON.stringify(got) + ", want " + JSON.stringify(want));
}
const at = (y, m, d, h = 12) => new Date(y, m - 1, d, h).getTime() / 1000;
const day = d => (d ? `${d.getFullYear()}-${d.getMonth() + 1}-${d.getDate()}` : null);

check("later this month when the day is still ahead", day(accountRenewal(at(2026, 5, 20, 9), at(2026, 10, 14))), "2026-10-20");
check("next month once this month's day has passed", day(accountRenewal(at(2026, 9, 8, 9), at(2026, 10, 14))), "2026-11-8");
check("a start on the 31st bills on the last day of a short month",
  day(accountRenewal(at(2026, 1, 31, 9), at(2026, 2, 3))), "2026-2-28");
check("across the year end", day(accountRenewal(at(2025, 11, 7, 9), at(2026, 12, 20))), "2027-1-7");
check("no start date, no renewal", accountRenewal(null, at(2026, 10, 14)), null);

const t = at(2026, 10, 14);
const limit = (label, pct, resets = null, model = null) => ({ id: label, label, used_percentage: pct, resets_at: resets, model });
const account = (extra, ...limits) => ({ id: "claude-1", email: "one@example.com", plan: "Max 20x",
  state: "ok", expires_at: null, subscribed_at: at(2026, 5, 20, 9), error: "",
  usage: { updated_at: t, limits, reset_credits: 0 }, ...extra });
const view = (extra, ...limits) => accountView(account(extra, ...limits), "claude", t);
const row = v => accountRow({ ...v, provider: "claude", vendor: "Claude" }, limitKeys([v]), t, false);
const text = html => html.replace(/<[^>]*>/g, " ").replace(/\s+/g, " ").trim();
const card = v => accountCard({ ...v, provider: "claude", vendor: "Claude" }, v.limits.map(l => l.key), t, null);
const has = (html, ...parts) => parts.every(p => html.includes(p));

const full = view({}, limit("5 hours", 5, t + 600), limit("Weekly", 63, t + 86400 * 2), limit("Weekly, Fable", 91, null, "Fable"));
check("a paid plan shows its renewal day", has(card(full), "renews 20 Oct"), true);
check("the list has every limit, and when the fullest one resets", text(row(full)), "one@example.com 5% 63% 91% Fri 12:00");
check("within a day that counts down", has(row(view({}, limit("Weekly", 63, t + 3600))), `in <span class="until-live" data-until="${t + 3600}">`), true);
check("past a week it is a date", text(row(view({}, limit("30 days", 63, t + 86400 * 20)))), "one@example.com 63% 3 Nov");
check("a model's own limit never sets the reset shown",
  text(row(view({}, limit("Weekly", 10, t + 86400 * 2), limit("5 hours, Fable", 95, t + 86400 * 3, "Fable")))), "one@example.com 10% 95% Fri 12:00");
check("the hover names every limit and its reset", has(row(full), "Weekly: 63% used, resets Fri 12:00", "Weekly, Fable: 91% used"), true);
check("Settings says when a limit resets too", text(card(full)).includes("Weekly 63% resets Fri 12:00"), true);
check("Settings draws a meter for each", (card(full).match(/class="lim"/g) || []).length, 3);
check("a model's own used up limit never holds the account",
  view({}, limit("Weekly", 10), limit("Weekly, Fable", 100, null, "Fable")).blocked, false);
const out = view({}, limit("5 hours", 100, t + 3600), limit("Weekly", 100, t + 7200));
check("a used up limit holds it until the last one resets", out.blocked && out.until, t + 7200);
check("but it can still be picked", has(row(out), "Out of usage until Wed 14:00", `data-until="${t + 7200}"`, 'data-to="claude-1"') && has(card(out), 'data-acct="use"'), true);
const reset = view({}, limit("Weekly", 100, t - 60));
check("a limit whose reset has passed reads empty", reset.blocked || reset.limits[0].pct, 0);
check("and says it has reset", text(row(reset)) + "|" + text(card(reset)).includes("Weekly 0% reset"), "one@example.com 0% reset|true");
const old = view({ usage: { updated_at: t - 7200, limits: [limit("Weekly", 1)] } });
check("old numbers are marked, with a way to check again", old.stale && has(card(old), "Its limits are", 'data-acct="refresh"'), true);

const gone = view({ state: "signed_out", expires_at: at(2026, 10, 9) }, limit("Weekly", 10));
check("a signed out account shows no old numbers", gone.limits.length, 0);
check("says when its sign-in ended and offers it again, and cannot be used",
  has(card(gone), "Its sign-in ended 9 Oct", 'data-acct="sign_in"') && !card(gone).includes('data-acct="use"') && !row(gone).includes("data-to"), true);
const ended = view({ state: "no_plan", plan: "" });
check("an ended plan shows no renewal", ended.renews, "");
check("says so, and cannot be picked", has(row(ended), "No paid plan") && !row(ended).includes("data-to") && !card(ended).includes('data-acct="use"'), true);
const ending = view({ state: "expiring", expires_at: t + 86400 }, limit("Weekly", 10));
check("a sign-in that ends soon can be renewed, and the account used",
  has(card(ending), "Its sign-in ends Thu 12:00", "Renew", 'data-acct="use"') && has(row(ending), "Its sign-in ends Thu 12:00", "data-to"), true);
const unread = view({ usage: null, error: "Claude did not answer" });
check("with nothing read it offers a check and names what failed",
  has(card(unread), "could not be read", 'data-acct="refresh"', "Claude did not answer") && has(row(unread), "The last check failed: Claude did not answer"), true);
check("an account not checked yet says that", has(row(view({ usage: null, state: "unchecked" })), "Not checked yet"), true);
check("an account is named by its id before its first check",
  accountView({ id: "codex-1", email: "", state: "unchecked" }, "codex-1", t).name, "codex-1");
check("the account in use says so when its sign-in ends soon", has(row({ ...ending, active: true }), "Its sign-in ends Thu 12:00"), true);
check("the account in use is marked, and offers neither a switch to itself nor its removal",
  has(row({ ...full, active: true }), 'aria-checked="true"') && !row({ ...full, active: true }).includes("data-to")
    && !/data-acct="(use|remove)"/.test(card({ ...full, active: true })), true);
check("unused limit resets are counted, with the day the first ends",
  has(card(view({ usage: { updated_at: t, limits: [], reset_credits: 2, credits_expire_at: at(2026, 12, 27) } })), "2 unused limit resets, the first expires 27 Dec"), true);

// One that pays by API usage has no limits, which is no failed check.
const pays = { email: "sk-proj-***wxyz1", plan: "API key", subscribed_at: null };
check("one that pays by API usage says so in the list", text(row({ ...view(pays), api: true })), "sk-proj-***wxyz1 Pays by API usage, so it has no limits");
const bar = (plan, ...limits) => {
  STATE = { ...STATE, panels: { accounts: { present: true, ok: true, data: { checking: false, providers: [
    { id: "codex", label: "Codex", api_plan: "API key", in_use: "codex-1", accounts: [account({ ...pays, id: "codex-1", plan }, ...limits)] }] } } } };
  renderAccounts();
  return text(el("accounts").innerHTML);
};
check("the status bar says it too, and names a key by its end", bar("API key"), "…wxyz1 pays by use");
check("with the reason under the pointer", text(accountHoverHTML("codex")).includes("sk-proj-***wxyz1 API key Pays by API usage, so it has no limits"), true);
check("a plan with no limits read still says that", bar("Pro") + "|" + text(accountHoverHTML("codex")).includes("Its limits could not be read"), "…wxyz1 no numbers yet|true");

check("a name never reaches the page as markup", (row(view({ email: "<b>@x.y" })) + card(view({ email: "<u>@x.y" }))).includes("<u>"), false);

// The whole screen, with a sign-in at each step.
const screen = (signIn, ...accounts) => {
  STATE = { ...STATE, account_sign_in: signIn, panels: { accounts: { present: true, ok: true, data: { checking: false, providers: [
    { id: "claude", label: "Claude", in_use: "claude-0", accounts: [account({ id: "claude-0" }, limit("Weekly", 10)), ...accounts] },
    { id: "gemini", label: "Gemini", in_use: "gemini-1", accounts: [account({ id: "gemini-1" })] },
  ] } } } };
  return accountsPane();
};
const signIn = extra => ({ provider: "claude", account: null, step: "waiting", url: "", takes_code: false, error: "", email: "", signed: null, ...extra });
check("every provider gets a card with its own Add button",
  (screen(null).match(/data-acct="add"/g) || []).length === 2 && has(screen(null), 'aria-label="Add Claude account"', "1 account · checked"), true);
check("one without a logo shows its first letter", has(screen(null), 'class="plogo gemini tile" aria-hidden="true">G<'), true);
let html = screen(signIn());
check("a sign-in says to finish it in the browser", has(html, "Finish signing in to Claude in your browser", 'data-acct="cancel"') && !html.includes("acct-code"), true);
html = screen(signIn({ url: "https://claude.ai/oauth?a=1&b=2", takes_code: true }));
check("its page can be opened again or copied, and takes a code", has(html, 'href="https://claude.ai/oauth?a=1&amp;b=2"', "data-copy=", 'id="acct-code"'), true);
check("a page that is no web address is never linked", screen(signIn({ url: "javascript:alert(1)" })).includes("href="), false);
check("an account signed in again is named on its own row",
  has(screen(signIn({ account: "claude-1" }), account({ state: "signed_out" })).split('data-row="claude-1"')[1], "Sign in as <b>one@example.com</b>"), true);
html = screen(signIn({ step: "done", email: "new@example.com", signed: "claude-2" }));
check("an added account can be used at once", has(html, "new@example.com is added", 'data-acct="use" data-provider="claude" data-id="claude-2"'), true);
html = screen(signIn({ account: "claude-1", step: "done", email: "one@example.com", signed: "claude-1" }), account({}));
check("one signed in again gets its limits checked", has(html, "one@example.com is signed in again", "Its limits are being checked."), true);
check("an account added before says how to pick another", has(screen(signIn({ step: "already_added", error: "a@b.c is already added" })), "a@b.c is already added", "private window", "Try again"), true);
check("a failed one says why and can be tried again", has(screen(signIn({ step: "failed", error: "that code expired" })), "Claude did not finish the sign-in", "That code expired.", 'data-acct="add"'), true);
SETTINGS_FOLD = { kind: "account", id: "claude-1" };
check("removing asks first", has(screen(null, account({})), "Remove one@example.com?", 'data-acct="gone"'), true);
SETTINGS_FOLD = null;
ACCOUNT_WATCH = { offers: [{ provider: "claude", in_use: "claude-0", why: "it used 93% of its weekly limit", model: null, account: "claude-1" }], cut_off: { a: "waiting to move" } };
ACCOUNT_MOVE = { account: "two", total: 4, moved: 1, left: [], owed: 3, waiting: {}, finished_at: null };
html = screen(null, account({ email: "two@example.com" }, limit("Weekly", 20)));
check("an offer, the cut-off sessions and the move under way lead the screen",
  has(html.split("acctcard")[0], "one@example.com used 93% of its weekly limit", "two@example.com has 80% left.", 'data-acct="use" data-id="claude-1"',
    "1 session was cut off", "1 of 4 done", "width:25%"), true);
STATE.panels.accounts.data.providers[0] = { id: "claude", label: "Claude", in_use: null, accounts: [] };
check("a provider with no account says so, and still offers to add one",
  has(accountsPane(), "No Claude account yet", "0 accounts", 'aria-label="Add Claude account"'), true);
STATE.panels.accounts = { present: true, ok: false, error: "the list is broken", data: null };
check("accounts that cannot be read say why", has(accountsPane(), "The accounts could not be read: the list is broken"), true);

// Providers with two kinds of account, on a plan and paying by API usage. Returns each one's card.
ACCOUNT_WATCH = ACCOUNT_MOVE = null;
FETCHED_AT = Date.now() / 1000;
const kinds = (signIn, claude = [], codex = []) => {
  STATE = { ...STATE, now: t, account_sign_in: signIn, panels: { accounts: { present: true, ok: true, data: { checking: false, providers: [
    { id: "claude", label: "Claude", api_plan: "API billing", in_use: "claude-0", accounts: claude },
    { id: "codex", label: "Codex", api_plan: "API key", in_use: "codex-0", accounts: codex },
    { id: "gemini", label: "Gemini", api_plan: "By use", in_use: null, accounts: [] },
  ] } } } };
  return accountsPane().split('<section class="acctcard">').slice(1);
};
const onKey = extra => signIn({ provider: "codex", api: true, url: "https://platform.openai.com/api-keys", takes_code: true, takes_key: true, ...extra });
const stored = { url: "https://platform.openai.com/api-keys", takes_code: false, takes_key: false };
const onConsole = extra => signIn({ api: true, url: "https://platform.claude.com/oauth", takes_code: true, ...extra });
const byKey = extra => account({ ...pays, id: "codex-0", ...extra });
const byConsole = extra => account({ ...pays, id: "claude-0", email: "", plan: "API billing", ...extra });

check("a provider with two kinds asks before it adds one, and one without words for them does not",
  has(kinds(null)[0], 'data-acct="ways"') && has(kinds(null)[2], 'data-acct="add"') && !kinds(null)[2].includes('data-acct="ways"'), true);
SETTINGS_FOLD = { kind: "ways", id: "codex" };
const asking = kinds(signIn({ provider: "codex", url: "https://auth.openai.com/oauth" }));
check("the question has a button for each kind, in place of a sign-in that waits", has(asking[1], "How do you pay for Codex?",
  'data-acct="add" data-provider="codex" data-api="">Sign in<', 'data-acct="add" data-provider="codex" data-api="1">Paste a key<') && !asking[1].includes("Finish signing in"), true);
check("and only on its own provider", asking[0].includes("How do you pay"), false);
SETTINGS_FOLD = null;

html = kinds(onKey())[1];
check("a key goes into a hidden field, with the page that makes one", has(html, "Paste an OpenAI API key", 'type="password" id="acct-code"',
  'href="https://platform.openai.com/api-keys"', ">Add account</button>") && !html.includes("Finish signing in"), true);
check("the field is there before the page is known", has(kinds(onKey({ url: "", takes_code: false, takes_key: false }))[1], 'type="password" id="acct-code"'), true);
KEY_REFUSED = "that key has a <b>space</b> in it";
check("a refused key says why under its field", has(kinds(onKey())[1], 'aria-invalid="true"', 'role="alert">That key has a &lt;b&gt;space&lt;/b&gt; in it.</p>'), true);
KEY_REFUSED = "";
html = kinds(onKey(stored))[1];
check("a key on its way in shows no field, and no Cancel that could not stop it",
  has(html, "Codex is storing the key") && !html.includes("acct-code") && !html.includes('data-acct="cancel"'), true);
html = kinds(onKey({ ...stored, step: "already_added", error: "sk-proj-***wxyz1 is already added" }))[1];
check("a key added before asks for another one, not for another browser", has(html, "Paste another key to add a second account.") && !html.includes("private window"), true);
html = kinds(onKey({ ...stored, account: "codex-0", step: "already_added", error: "sk-proj-***wxyz2 is already added" }), [], [byKey()])[1];
check("and speaks of no second account when it was to replace one", has(html, "Paste another key.") && !html.includes("second account"), true);
check("a key the provider refuses says so", has(kinds(onKey({ ...stored, step: "failed", error: "Codex refused it" }))[1], "Codex did not take the key", "Codex refused it."), true);
const added = onKey({ ...stored, step: "done", email: "sk-proj-***wxyz1", signed: "codex-0" });
html = kinds(added, [], [byKey()])[1];
check("a provider's first account is in use already", has(html, "is added", "New sessions start on it.") && !html.includes('data-acct="use"'), true);
check("a second one is not", has(kinds(added, [], [byKey(), byKey({ id: "codex-1" })])[1], "until you switch to it", ">Use it now<"), true);
html = kinds(onKey({ account: "codex-0" }), [], [byKey()])[1];
check("a new key goes to the account it replaces", has(html, "Replace the key of sk-proj-***wxyz1", '>Replace key</button><span class="sp">'), true);
check("and running sessions may need a new start", has(kinds({ ...added, account: "codex-0" }, [], [byKey()])[1], "has a new key", "may have to be started again"), true);

html = kinds(onConsole({ account: "claude-0" }), [byConsole()])[0];
check("Claude signs in at its Console, where a code is no secret", has(html, "Finish signing in to the Claude Console in your browser", "Anthropic's own page", 'type="text" id="acct-code"'), true);
check("an account without an email is not named by its id", html.includes("Sign in as"), false);

const rows = (claude, codex) => kinds(null, [byConsole(claude)], [byKey(codex)]).slice(0, 2);
let [atClaude, atCodex] = rows();
check("a row says that it pays by use, where to see it, and offers a new sign-in",
  has(atClaude, "Pays by API usage", "No limits to show", 'href="https://platform.claude.com/usage"', ">Sign in again</button>")
    && has(atCodex, "Pays by API usage", "No limits to show", 'href="https://platform.openai.com/analytics/usage"', ">Replace key</button>"), true);
[atClaude, atCodex] = rows({ usage: null }, { usage: { updated_at: t - 7200, limits: [] } });
check("and never that limits are missing or old", /could not be read|Its limits are/.test(atClaude + atCodex), false);
const unmetered = { ...view({ ...pays, usage: { updated_at: t - 7200, limits: [] } }), api: true };
check("nor does the status bar", /stale|These numbers are/.test(row(unmetered) + accountHoverHTML("codex")), false);
[atClaude] = rows({ state: "unknown", error: "Claude did not answer" });
check("one that could not be checked says why and offers another check", has(atClaude, 'title="Claude did not answer"', "It could not be checked", 'data-acct="refresh">Check now<'), true);
[atClaude, atCodex] = rows({ state: "signed_out" }, { state: "signed_out" });
check("one signed out asks for what it needs", has(atClaude, 'data-acct="sign_in"', ">Sign in</button>") && has(atCodex, 'data-acct="sign_in"', ">Paste a key</button>"), true);

// The clicks, on Settings as it is drawn.
(async () => {
  STATE = { ...makeFixture(false), ...STATE };
  for (const id of ["panel-machine", "issuedlg", "compose", "catdim", "reviewdim", "addrepo", "trashdim", "palette", "runner", "issueview", "prview", "settings"]) el(id).hidden = true;
  // Each drawing makes a new field, as in a browser.
  let drawn = "";
  Object.defineProperty(el("settings-pane"), "innerHTML", { get: () => drawn, set(html) {
    drawn = html;
    document.byId.delete("acct-code");
    const [, type, of] = html.match(/type="(\w+)" id="acct-code" data-for="([^"]*)"/) || [];
    Object.assign(el("acct-code"), { type, dataset: { for: of } });
  } });
  const posted = [], toasts = [];
  let reply = { ok: true, message: "done" };
  fetch = async (_, { body }) => { posted.push(JSON.parse(body)); return { ok: reply.ok, json: async () => reply }; };
  poll = async () => {};
  toast = text => toasts.push(text);
  const click = async (acct, more = {}) => {
    accountClick({ dataset: { acct, ...more } });
    await new Promise(settled => setTimeout(settled));
  };
  const flow = to => { STATE.account_sign_in = to; renderSettings(); };

  flow(null);
  openSettings("accounts");
  await click("ways", { provider: "codex" });
  check("Add account opens the question", drawn.includes("How do you pay for Codex?"), true);
  await click("ways", { provider: "codex" });
  check("and closes it again", drawn.includes("How do you pay"), false);
  await click("ways", { provider: "codex" });
  check("as Escape does, with Settings left open", settingsEscape() && !drawn.includes("How do you pay") && !el("settings").hidden, true);
  await click("add", { provider: "codex", api: "1" });
  await click("add", { provider: "claude", api: "" });
  check("each button starts its own kind", JSON.stringify(posted.splice(0)),
    '[{"op":"add","provider":"codex","api":true},{"op":"add","provider":"claude","api":false}]');

  flow(onKey());
  el("acct-code").value = " sk-proj-...wxyz1 ";
  reply = { ok: false, message: "that key is shortened" };
  await click("code");
  check("a refused key is explained in place and kept", JSON.stringify([posted.splice(0), drawn.includes("That key is shortened."), toasts, el("acct-code").value]),
    '[[{"op":"code","code":"sk-proj-...wxyz1"}],true,[]," sk-proj-...wxyz1 "]');
  const typing = document.listeners.input.find(fn => String(fn).includes("KEY_REFUSED"));
  typing({ target: el("acct-code") });
  check("until something else is typed", drawn.includes("That key is shortened."), false);
  check("which keeps what is typed for the same sign-in", el("acct-code").value, " sk-proj-...wxyz1 ");
  flow(onKey({ account: "codex-0" }));
  check("a key never moves into the sign-in of another account", el("acct-code").type + el("acct-code").value, "password");
  el("acct-code").value = "sk-proj-fake";
  flow(onConsole());
  check("a key never moves into a field that shows it", el("acct-code").type + el("acct-code").value, "text");
  el("acct-code").value = "wrong";
  await click("code");
  check("a refused code is said in the corner", toasts.join(), "that key is shortened");
  process.exit(fails ? 1 : 0);
})();
