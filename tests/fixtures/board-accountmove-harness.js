// Drives `accountMoveText()` (extracted from scripts/board/web/index.html).
//
// The invariant: a session the move settled as done (it exited, or ran no
// Claude) is no longer owed anything, so it never reads as still moving. The
// record puts such a session in neither `moved` nor `left`, and counting what
// remains as `total - moved - left` left the chip on "moving" and the footer
// short of every session for the whole move.
let fails = 0;
function check(name, cond, detail) {
  if (cond) { console.log("  ok  " + name); return; }
  fails++;
  console.log("  FAIL " + name + (detail ? " — " + detail : ""));
}

// Ten live at the switch: four ran no Claude, three moved, three still busy.
const busy = { "patchly-pr-8": "it is in the middle of a turn", "patchly-pr-9": "it is in the middle of a turn",
  "patchly-pr-10": "restarting now" };
let got = accountMoveText({ account: "two", total: 10, moved: 3, left: [], owed: 3, waiting: busy,
  finished_at: null });
check("only the sessions still owed a move count as remaining", got.remaining === 3, "got " + got.remaining);
check("and the ones settled as done count as done", got.line.includes(": 7 of 10 done"), got.line);

got = accountMoveText({ account: "two", total: 10, moved: 3, left: [{ name: "patchly-pr-7", reason: "no conversation" }],
  owed: 2, waiting: {}, finished_at: null });
check("a session left behind is neither remaining nor done", got.remaining === 2 && got.line.includes(": 7 of 10 done"),
  got.remaining + " " + got.line);

got = accountMoveText({ account: "two", total: 10, moved: 3, left: [], owed: 0, waiting: {}, finished_at: 1789000000 });
check("a finished move has nothing remaining", got.remaining === 0, "got " + got.remaining);

if (fails) process.exit(1);
