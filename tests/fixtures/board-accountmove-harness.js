// Drives the page's `accountMoveText()`, `accountWatchText()`, `accountChip()` and `accountPanel()`,
// loaded by load-page.js.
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
  watch.lines[0] === "one@example.com: it used 93% of its weekly Fable limit." && watch.to[0].id === "claude-1"
    && watch.to[0].name === "two@example.com", JSON.stringify(watch));
watch = accountWatchText({ offers: [{ ...offer, account: null }], cut_off: {} }, views);
check("with nobody to switch to it says so and offers nothing",
  !watch.to.length && watch.lines[0].endsWith("No other account has room for Fable."), JSON.stringify(watch));
watch = accountWatchText({ offers: [], cut_off: { "rocket-pr-1": "moving: restarting now", "rocket-pr-2": "waiting to move" } }, views);
check("the cut-off sessions are counted, with each one's move state",
  watch.cut === 2 && watch.lines.includes("2 sessions were cut off by the usage limit.")
    && watch.tip === "rocket-pr-1: moving: restarting now\nrocket-pr-2: waiting to move", JSON.stringify(watch));
ACCOUNT_WATCH = { offers: [offer], cut_off: { "rocket-pr-1": "waiting to move" } };
const chip = accountChip(views, false);
check("the chip counts the cut-off sessions and marks itself",
  chip.includes(`<span class="met cut">1 cut off</span>`) && /class="acct-chip[^"]* out/.test(chip)
    && chip.includes("rocket-pr-1: waiting to move"), chip);
check("and shows a model's own limit once it runs low", chip.includes("<em>wk</em>") && chip.includes("<em>Fable</em>"), chip);
const panelHTML = accountPanel([{ id: "claude", label: "Claude", views }], 1000, false);
check("the panel carries the offer as a button", /<button[^>]*data-to="claude-1"[^>]*>Switch to two@example.com/.test(panelHTML), panelHTML);
const both = [...views.map(v => ({ ...v, vendor: "Claude" })),
  { ...view("codex", "one@example.com", [limit("Weekly", 95)]), vendor: "Codex" }, { ...view("codex-1", "three@example.com", []), vendor: "Codex" }];
watch = accountWatchText({ offers: [offer, { provider: "codex", in_use: "codex", why: "it used 95% of its weekly limit", model: null, account: "codex-1" }], cut_off: {} }, both);
check("each provider gets its own offer, which says whose account it is about",
  watch.lines[0].startsWith("Claude, one@example.com: ") && watch.lines[1].startsWith("Codex, one@example.com: ")
    && watch.to.map(a => a.id).join() === "claude-1,codex-1", JSON.stringify(watch));

if (fails) process.exit(1);
