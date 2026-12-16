// Drives the page's `accountMoveText()`, `accountWatchText()`, `accountChip()`, `accountPanel()`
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
check("a revived session that did not take the prompt to carry on is named",
  got.line.includes("1 restarted after a usage limit but did not take the prompt to carry on, so it waits for one.")
    && got.tip.includes("rocket-pr-3: restarted, but the prompt to carry on did not land"), got.line + " | " + got.tip);

// What to do about usage limits, in the chip and the panel.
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
const chip = accountChip([claude], false, 1000);
check("the chip counts the cut-off sessions and marks itself",
  chip.includes(`<span class="met cut">1 cut off</span>`) && /class="acct-chip[^"]* out/.test(chip)
    && chip.includes("rocket-pr-1: waiting to move"), chip);
check("and shows a model's own limit once it runs low", /40%<.*Fable 93%</.test(chip), chip);
check("the offer is a button beside the chip", /<button[^>]*acct-offer[^>]*data-to="claude-1".*Switch to two<\/button>/.test(chip), chip);
ACCOUNT_SWITCH = { to: "claude-1", failed: null };
check("and goes while a switch is under way", !accountChip([claude], false, 1000).includes("acct-offer"));
ACCOUNT_SWITCH = null;
const panelHTML = accountPanel([claude], 1000);
check("the list says why, and leads to the accounts in Settings",
  panelHTML.includes("one@example.com used 93%") && panelHTML.includes('data-act="manage"'), panelHTML);
const unread = accountPanel([provider("claude", "Claude", [view("claude", "one@example.com", [])])], 1000);
check("and keeps a limit column when no account has a limit, since `repeat(0)` is invalid CSS",
  unread.includes('style="--limits:1"'), unread);
const both = [...views.map(v => ({ ...v, vendor: "Claude" })),
  { ...view("codex", "one@example.com", [limit("Weekly", 95)]), vendor: "Codex" }, { ...view("codex-1", "three@example.com", []), vendor: "Codex" }];
watch = accountWatchText({ offers: [offer, { provider: "codex", in_use: "codex", why: "it used 95% of its weekly limit", model: null, account: "codex-1" }], cut_off: {} }, both);
check("each provider gets its own offer, which says whose account it is about",
  watch.lines[0].startsWith("Claude, one@example.com used ") && watch.lines[1].startsWith("Codex, one@example.com used ")
    && watch.offers.map(o => o.to.id).join() === "claude-1,codex-1", JSON.stringify(watch));

// The chip has a line per provider, so neither hides the other.
const codexView = extra => ({ ...view("codex", "three@example.com", [limit("Weekly", 6)], extra), active: true });
const line = (p, alert = false) => accountLine(p, 1000, alert);
ACCOUNT_WATCH = null;
const codex = provider("codex", "Codex", [codexView()]);
const pair = accountChip([claude, codex], false, 1000);
check("the chip names the account in use of every provider", (pair.match(/class="ln/g) || []).length === 2
  && />one<.*>40%<.*>three<.*>6%</.test(pair) && pair.includes("Codex sessions run on three@example.com"), pair);
check("and is calm while both have room", !/class="acct-chip[^"]* out/.test(pair), pair);
check("a spent or signed out account marks its own line alone",
  line(provider("codex", "Codex", [{ ...codexView({ state: "signed_out" }) }])).html.includes("signed out") && line(codex, true).out && !line(claude).out);
const shut = accountChip([claude, provider("codex", "Codex", [codexView({ state: "signed_out" })])], false, 1000);
check("and the chip with it", /class="acct-chip[^"]* out/.test(shut) && shut.match(/class="ln out"/g).length === 1, shut);
check("an account nothing was read for says so", line(provider("codex", "Codex", [codexView({ usage: null })])).html.includes("no numbers yet"));
ACCOUNT_SWITCH = { to: "claude-1", failed: null };
check("a switch shows on its own provider's line",
  line(claude).html.includes("switching…") && line(claude).html.includes(">two<") && !line(codex).html.includes("switching"));
ACCOUNT_SWITCH = null;

const pop = { style: {}, getBoundingClientRect: () => ({ width: 554 }) };
Object.assign(el("accounts"), { querySelector: () => pop, getBoundingClientRect: () => ({ left: 478 }) });
for (const [name, width, left] of [["the list opens under the chip when it fits", 1440, "0px"],
  ["and moves left in a narrow window, to keep its last column in view", 1000, "-40px"],
  ["but never past the window's left edge", 560, "-470px"]]) {
  innerWidth = width;
  placeAccounts();
  check(name, pop.style.left === left, pop.style.left);
}

if (fails) process.exit(1);
