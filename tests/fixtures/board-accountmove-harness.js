// Drives the page's `accountMoveText()`, `accountWatchText()` and `accountChip()`, loaded by load-page.js.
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

// What the board did about usage limits, in the chip and the panel.
check("nothing to say draws nothing", accountWatchText(null) === null);
const at = new Date(2026, 11, 5, 0, 13).getTime() / 1000;
let watch = accountWatchText({ auto: { at, account: "two", previous: "one", why: "one reached 91% of its weekly limit" },
  warning: null, cut_off: {} });
check("an automatic switch says when, to which account and why",
  watch.lines[0] === "Switched by itself to two at Sat 00:13, because one reached 91% of its weekly limit."
    && !watch.alert, JSON.stringify(watch));
watch = accountWatchText({ auto: null, warning: "One reached 95% of its weekly limit, and no other account has room.",
  cut_off: { "rocket-pr-1": "moving: restarting now", "rocket-pr-2": "it ran out on the account in use: switch to another one to move it" } });
check("a warning and the cut-off sessions are shown, with each one's move state",
  watch.alert && watch.cut === 2 && watch.lines.includes("2 sessions were cut off by the usage limit.")
    && watch.lines.includes("One reached 95% of its weekly limit, and no other account has room.")
    && watch.tip === "rocket-pr-1: moving: restarting now\nrocket-pr-2: it ran out on the account in use: switch to another one to move it",
  JSON.stringify(watch));
ACCOUNT_WATCH = { auto: null, warning: null, cut_off: { "rocket-pr-1": "waiting to move" } };
const chip = accountChip([{ name: "one", active: true, kind: "ok", w: { pct: 40, at: null }, stale: false }], false);
check("the chip counts the cut-off sessions and marks itself",
  chip.includes(`<span class="met cut">1 cut off</span>`) && chip.includes(" out ")
    && chip.includes("rocket-pr-1: waiting to move"), chip);

if (fails) process.exit(1);
