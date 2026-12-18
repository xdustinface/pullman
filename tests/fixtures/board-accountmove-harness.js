// Drives the page's `accountMoveText()`, `accountWatchText()`, `accountExtras()`, `accountUnit()`, `accountPanel()`
// and `placeAccounts()`, loaded by load-page.js.
//
// A session the move settled as done (it exited, or ran no Claude) never reads
// as still moving, though the record puts it in neither `moved` nor `left`.
let fails = 0;
function check(name, cond, detail) {
  if (cond) { console.log("  ok  " + name); return; }
  fails++;
  console.log("  FAIL " + name + (detail ? " — " + detail : ""));
}

// Ten live at the switch: four ran no Claude, three moved, three still busy.
const busy = { "rocket-pr-8": "it is in the middle of a turn", "rocket-pr-9": "it is in the middle of a turn",
  "rocket-pr-10": "restarting now" };
let got = accountMoveText({ account: "two", total: 10, moved: 3, left: [], owed: 3, waiting: busy,
  finished_at: null });
check("only the sessions still owed a move count as remaining", got.remaining === 3, "got " + got.remaining);
check("and the ones settled as done count as done", got.line.includes(": 7 of 10 done"), got.line);

got = accountMoveText({ account: "two", total: 10, moved: 3, left: [{ name: "rocket-pr-7", reason: "no conversation" }],
  owed: 2, waiting: {}, finished_at: null });
check("a session left behind is neither remaining nor done", got.remaining === 2 && got.line.includes(": 7 of 10 done"),
  got.remaining + " " + got.line);

got = accountMoveText({ account: "two", total: 10, moved: 3, left: [], owed: 0, waiting: {}, finished_at: 1789000000 });
check("a finished move has nothing remaining", got.remaining === 0, "got " + got.remaining);

got = accountMoveText({ account: "two", total: 2, moved: 2, left: [], owed: 0, waiting: {}, finished_at: 1789000000,
  unprompted: ["rocket-pr-3"] });
check("a revived session that did not take the prompt it was sent is named",
  got.line.includes("1 restarted but did not take the prompt it was sent, so it waits for one.")
    && got.tip.includes("rocket-pr-3: restarted, but the prompt it was sent did not land"), got.line + " | " + got.tip);

// What to do about usage limits, on the status bar and in the list.
const limit = (label, pct, model = null) => ({ id: label, label, used_percentage: pct, resets_at: null, model });
const view = (id, email, limits, extra = {}) => accountView(
  { id, email, state: "ok", usage: { updated_at: 1000, limits }, ...extra }, "claude", 1000);
const views = [view("claude", "one@example.com", [limit("Weekly", 40), limit("Weekly, Fable", 93, "Fable")]),
  view("claude-1", "two@example.com", [limit("Weekly", 10)])];
const offer = { provider: "claude", in_use: "claude", why: "it used 93% of its weekly Fable limit", model: "Fable", account: "claude-1" };
check("nothing to say draws nothing", accountWatchText(null, views) === null);
let watch = accountWatchText({ offers: [offer], cut_off: {} }, views);
check("an offer says which account, why, and what to use instead",
  watch.lines[0] === "one@example.com used 93% of its weekly Fable limit." && watch.offers[0].to.id === "claude-1"
    && watch.offers[0].to.name === "two@example.com", JSON.stringify(watch));
const weeklyReset = { ...offer, resets_at: new Date(2026, 9, 13, 9, 5).getTime() / 1000 };
check("and how much the other one has left, of the model that ran out too, and when its weekly limit resets",
  accountWatchText({ offers: [weeklyReset] },
    [views[0], view("claude-1", "two@example.com", [limit("Weekly", 10), limit("Weekly, Fable", 30, "Fable")],
      { state: "expiring", expires_at: new Date(2026, 9, 15, 12).getTime() / 1000 })]).offers[0].detail
    === "two@example.com has 70% of Fable left, its weekly limit resets Tue 09:05, and its sign-in ends Thu 12:00.");
check("a fuller shorter limit is what is left, apart from the weekly reset",
  accountWatchText({ offers: [weeklyReset] },
    [views[0], view("claude-1", "two@example.com", [limit("5 hours", 60), limit("Weekly", 10)])]).offers[0].detail
    === "two@example.com has 40% of Fable left, and its weekly limit resets Tue 09:05.");
check("with no reset known it says only what is left",
  accountWatchText({ offers: [offer] }, views).offers[0].detail === "two@example.com has 90% of Fable left.");
watch = accountWatchText({ offers: [{ ...offer, account: null }], cut_off: {} }, views);
check("with nobody to switch to it says so and offers nothing",
  !watch.offers[0].to && watch.lines[0].endsWith("No other account has room for Fable."), JSON.stringify(watch));
watch = accountWatchText({ offers: [], cut_off: { "rocket-pr-1": "moving: restarting now", "rocket-pr-2": "waiting to move" } }, views);
check("the cut-off sessions are counted, with each one's move state",
  watch.cut === 2 && watch.lines.includes("2 sessions were cut off by the usage limit.")
    && watch.tip === "rocket-pr-1: moving: restarting now\nrocket-pr-2: waiting to move", JSON.stringify(watch));
ACCOUNT_WATCH = { offers: [offer], cut_off: { "rocket-pr-1": "waiting to move" } };
const provider = (id, label, vs) => ({ id, label, views: vs.map(v => ({ ...v, provider: id, vendor: label })) });
const claude = provider("claude", "Claude", views);
const extras = accountExtras([claude]);
check("the bar counts the cut-off sessions beside the units",
  extras.html.includes(`<span class="met cut" title="rocket-pr-1: waiting to move">1 cut off</span>`), extras.html);
check("the offer is a button beside the units", /<button[^>]*acct-offer[^>]*data-to="claude-1".*Switch to two<\/button>/.test(extras.html), extras.html);
check("and marks the unit of the provider it is about", extras.alert.has("claude") && /class="pu [^"]*out/.test(accountUnit(claude, 1000, true)));
ACCOUNT_SWITCH = { to: "claude-1", failed: null };
check("and goes while a switch is under way", !accountExtras([claude]).html.includes("acct-offer"));
ACCOUNT_SWITCH = null;
const panelHTML = accountPanel([claude], 1000);
check("the list says why, and leads to the accounts in Settings",
  panelHTML.includes("one@example.com used 93%") && panelHTML.includes('data-act="manage"'), panelHTML);
const unread = accountPanel([provider("claude", "Claude", [view("claude", "one@example.com", [])])], 1000);
check("and keeps a limit column when no account has a limit, since `repeat(0)` is invalid CSS",
  unread.includes('style="--limits:1"'), unread);
const both = [...views.map(v => ({ ...v, vendor: "Claude" })),
  { ...view("codex", "one@example.com", [limit("Weekly", 95)]), vendor: "Codex" }, { ...view("codex-1", "three@example.com", []), vendor: "Codex" }];
const codexOffer = { provider: "codex", in_use: "codex", why: "it used 95% of its weekly limit", model: null, account: "codex-1" };
watch = accountWatchText({ offers: [offer, codexOffer], cut_off: {} }, both);
check("each provider gets its own offer, which says whose account it is about",
  watch.lines[0].startsWith("Claude, one@example.com used ") && watch.lines[1].startsWith("Codex, one@example.com used ")
    && watch.offers.map(o => o.to.id).join() === "claude-1,codex-1", JSON.stringify(watch));
ACCOUNT_WATCH = { offers: [offer, codexOffer], cut_off: {} };
const claudeList = accountPanel([claude], 1000);
check("a provider's list says only what is about its own accounts",
  claudeList.includes("one@example.com used 93%") && !claudeList.includes("95%") && !claudeList.includes("the account in use"),
  claudeList);

// A unit per provider, so neither hides the other.
const codexView = extra => ({ ...view("codex", "three@example.com", [limit("Weekly", 6)], extra), active: true });
const unit = (p, alert = false) => accountUnit(p, 1000, alert, false);
const out = html => /class="pu [^"]*\bout\b/.test(html);
ACCOUNT_WATCH = null;
const codex = provider("codex", "Codex", [codexView()]);
check("a unit names the account in use and leads with the limit nearest its end, a model's own among them",
  />one<.*>Fable<\/span><b>93%<\/b>/.test(unit(claude)), unit(claude));
check("with a segment per limit", (unit(claude).match(/<i class=/g) || []).length === 2, unit(claude));
check("and is calm while the account has room", !out(unit(codex)) && />three<.*>Week<\/span><b>6%<\/b>/.test(unit(codex)), unit(codex));
const shut = unit(provider("codex", "Codex", [codexView({ state: "signed_out" })]));
check("a spent or signed out account marks its own unit alone", shut.includes("signed out") && out(shut) && !out(unit(claude)), shut);
check("an account nothing was read for says so", unit(provider("codex", "Codex", [codexView({ usage: null })])).includes("no numbers yet"));
check("a unit spins while the accounts are read", accountUnit(codex, 1000, false, true).includes('class="spin"'));
const none = unit(provider("claude", "Claude", []));
check("a provider with no account says so, and marks its unit",
  out(none) && none.includes("no account") && none.includes("No Claude account is added yet") && !none.includes('class="who"'), none);
STATE = { panels: { accounts: { name: "accounts", present: true, ok: true, data: { checking: false, providers: [
  { id: "claude", label: "Claude", in_use: null, accounts: [] }] } } } };
check("and so does what shows while the pointer rests on it",
  accountHoverHTML("claude").includes("No Claude account is added yet") && accountHoverHTML("claude").includes('class="hf"'),
  accountHoverHTML("claude"));
ACCOUNT_SWITCH = { to: "claude-1", failed: null };
check("a switch shows on its own provider's unit",
  unit(claude).includes("switching…") && unit(claude).includes(">two<") && !unit(codex).includes("switching"));
ACCOUNT_SWITCH = null;

const pop = { style: {}, getBoundingClientRect: () => ({ width: 554 }) };
Object.assign(el("accounts"), { querySelector: () => pop, getBoundingClientRect: () => ({ left: 478 }) });
for (const [name, width, left] of [["the list opens at the accounts' left edge when it fits", 1440, "0px"],
  ["and moves left in a narrow window, to keep its last column in view", 1000, "-40px"],
  ["but never past the window's left edge", 560, "-470px"]]) {
  innerWidth = width;
  placeAccounts();
  check(name, pop.style.left === left, pop.style.left);
}

if (fails) process.exit(1);
