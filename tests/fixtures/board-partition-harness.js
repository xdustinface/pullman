// Drives `partitionPulls()` (extracted from scripts/board/web/index.html).
//
// The invariant: every open pull request lands in exactly one column, and a
// stacked one lands only in progress. Both halves were broken in the first
// attempt — stacked ones were excluded only where they were not already in the
// workflow, so #3300 and #3340 (both stacked, both mid-review) stayed in the
// ready column and the Hide control never reached them; and the stale column
// never excluded stacked at all, so one could be drawn twice.
let fails = 0;
function check(name, cond, detail) {
  if (cond) { console.log("  ok  " + name); return; }
  fails++;
  console.log("  FAIL " + name + (detail ? " — " + detail : ""));
}

const pulls = [
  { number: 1, bucket: "green",  base: "dev",           flow: false },
  { number: 2, bucket: "active", base: "dev",           flow: false },
  { number: 3, bucket: "stale",  base: "dev",           flow: false },
  { number: 4, bucket: "green",  base: "dev",           flow: true  },
  // The reported case: stacked *and* mid-review.
  { number: 3300, bucket: "green",  base: "feat/ios-centreline-render",     flow: true  },
  { number: 3340, bucket: "active", base: "feat/android-centreline-render", flow: true  },
  // Stacked and stale, which the stale column used to claim as well.
  { number: 3341, bucket: "stale",  base: "feat/parent", flow: false },
  // Stacked, plain.
  { number: 3342, bucket: "green",  base: "feat/parent", flow: false },
];
const inFlow = p => p.flow;
const stackedTest = p => p.base !== "dev";
const parts = partitionPulls(pulls, inFlow, stackedTest);

const nums = l => l.map(p => p.number);
const stacked = nums(parts.stacked);

check("every stacked pull request is in the stacked group, workflow or not",
  JSON.stringify(stacked) === JSON.stringify([3300, 3340, 3341, 3342]),
  "got " + JSON.stringify(stacked));

for (const [col, list] of [["flow", parts.flow], ["green", parts.green],
                           ["active", parts.active], ["stale", parts.stale]]) {
  const leaked = nums(list).filter(n => stacked.includes(n));
  check(`no stacked pull request leaks into ${col}`, leaked.length === 0,
    "leaked " + JSON.stringify(leaked));
}

// Nothing drawn twice, and nothing lost.
const all = [...stacked, ...nums(parts.flow), ...nums(parts.green),
             ...nums(parts.active), ...nums(parts.stale)].sort((a, b) => a - b);
check("each pull request appears exactly once across every column",
  new Set(all).size === all.length && all.length === pulls.length,
  "counted " + all.length + " of " + pulls.length + ", unique " + new Set(all).size);

// The unstacked ones still land where they always did.
check("an unstacked green is still green", JSON.stringify(nums(parts.green)) === "[1]");
check("an unstacked active is still active", JSON.stringify(nums(parts.active)) === "[2]");
check("an unstacked stale is still stale", JSON.stringify(nums(parts.stale)) === "[3]");
check("an unstacked workflow card is still in flow", JSON.stringify(nums(parts.flow)) === "[4]");

console.log(fails ? "\n" + fails + " failed" : "\nall partition checks passed");
process.exit(fails ? 1 : 0);
