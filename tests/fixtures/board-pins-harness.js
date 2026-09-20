// Drives `isPinned()` / `pinnedPRs()` / `pinnedCards()` (extracted from
// scripts/board/web/index.html).
//
// The invariant: a pin lifts a card to the top of its whole column, not to the
// top of whichever group it happens to sit in. The ready column is assembled
// from four groups in a fixed order (merged, ready to land, gated, being
// judged), and pinning each group on its own meant an unpinned card in an
// earlier group still drew above a pinned one in a later group: #4936, ready
// to land and unpinned, sat above pinned #5398, which was still being judged.
let fails = 0;
function check(name, cond, detail) {
  if (cond) { console.log("  ok  " + name); return; }
  fails++;
  console.log("  FAIL " + name + (detail ? " — " + detail : ""));
}

const merged = [{ number: 100 }];
const flowReady = [{ number: 4936 }, { number: 4001 }];
const green = [{ number: 5000 }];
const judging = [{ number: 5398 }, { number: 5401 }];
const mergedCards = merged.map(p => [p, ""]);
const rest = [
  ...flowReady.map(p => [p, ""]),
  ...green.map(p => [p, "regate"]),
  ...judging.map(p => [p, ""]),
];
const column = () => readyColumn(mergedCards, rest).map(([p]) => p.number);

PINS = new Set(["5398"]);
let order = column();
check("a pinned card in the last group leads everything that is still open",
  order[1] === 5398, "got " + order.join(","));
check("but never rises over a merged row, which keeps the top of the column",
  order[0] === 100, "got " + order.join(","));
check("and everything else keeps the order the groups give it",
  order.slice(2).join(",") === "4936,4001,5000,5401", "got " + order.join(","));

PINS = new Set(["5398", "4001"]);
order = column();
check("several pins lead in group order, not in the order they were pinned",
  order.slice(1, 3).join(",") === "4001,5398", "got " + order.join(","));

PINS = new Set(["5398"]);
check("a card keeps the styling its group gave it",
  readyColumn(mergedCards, rest).find(([p]) => p.number === 5000)[1] === "regate");

PINS = new Set();
check("no pins leaves the column exactly as the groups built it",
  column().join(",") === "100,4936,4001,5000,5398,5401", "got " + column().join(","));

PINS = new Set(["100"]);
check("a pin inside the merged rows still sorts them among themselves",
  column()[0] === 100, "got " + column().join(","));

// The row form still works the same way, for the columns built from one list.
PINS = new Set(["5401"]);
check("a single-group column still pins the same way",
  pinnedPRs(judging).map(p => p.number).join(",") === "5401,5398");

if (fails) { console.log("FAIL " + fails); process.exit(1); }
