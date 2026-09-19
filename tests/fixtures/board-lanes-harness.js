// Which builds the board offers to stop when the lane count is lowered.
//
// The list has to match the lanes the server would actually take, or the dialog
// offers to end a build that is not in the way, or hides one that is. It is
// read from the lanes panel the board already sends, so panel and dialog cannot
// disagree about what is running where.

let failures = 0;
function check(name, fn) {
  try {
    fn();
    console.log("  ok  " + name);
  } catch (err) {
    failures++;
    console.log("FAIL: " + name + "\n      " + err.message);
  }
}
function eq(actual, expected, what) {
  if (actual !== expected) throw new Error(`${what}: expected ${expected}, got ${actual}`);
}

let STATE = null;
const panel = name => (STATE && STATE.panels && STATE.panels[name]) || { present: false };

// Six lanes, agents may fill four. Lanes 1-3 carry builds, lane 4 is free.
function board(lanes = 6) {
  return {
    settings: { lanes, lanes_max: 6, lanes_min: 2, lanes_agents: Math.max(1, lanes - 2) },
    panels: {
      lanes: {
        name: "lanes", present: true,
        data: {
          slots: [
            { n: 1, occupied: true, alive: true, since: 100, label: "ios-test", worktree: "/a/one", branch: "x" },
            { n: 2, occupied: true, alive: true, since: 300, label: "gradle", worktree: "/a/two", branch: "y" },
            { n: 3, occupied: true, alive: true, since: 200, label: "cargo", worktree: "/a/three", branch: "z" },
            { n: 4, occupied: false, alive: null, since: null, label: null, worktree: null },
            { n: 5, occupied: false, alive: null, since: null, label: null, worktree: null },
            { n: 6, occupied: false, alive: null, since: null, label: null, worktree: null },
          ],
        },
      },
    },
  };
}

check("only the builds above the new agent range are offered", () => {
  STATE = board();
  eq(lanesInTheWay(3).map(s => s.n).join(","), "2,3", "dropping to 3 leaves agents lane 1");
  eq(lanesInTheWay(5).map(s => s.n).join(","), "", "dropping to 5 takes only the free lane 4");
  eq(lanesInTheWay(2).map(s => s.n).join(","), "2,3", "the clamp keeps agents one lane, so lane 1 is never offered");
});

check("a lane the board already holds is not a build", () => {
  STATE = board();
  STATE.panels.lanes.data.slots[2].label = "board: lane cap 3";
  eq(lanesInTheWay(3).map(s => s.n).join(","), "2", "its own hold is not offered for stopping");
});

check("a lane whose holder is gone is not offered either", () => {
  STATE = board();
  STATE.panels.lanes.data.slots[1].alive = false;
  eq(lanesInTheWay(3).map(s => s.n).join(","), "3", "the pool reclaims that one without a kill");
});

check("a board with no lanes panel offers nothing rather than throwing", () => {
  STATE = { settings: { lanes: 6, lanes_max: 6, lanes_agents: 4 }, panels: {} };
  eq(lanesInTheWay(3).length, 0, "nothing known, nothing offered");
});

check("the dialog's own Apply never re-opens the dialog", () => {
  // The fault this exists for: Apply called back into the same function, which
  // asked again and reopened the dialog, so the button did nothing visible.
  eq(laneChangeNeedsAsking(3, 6, false, 2), true, "lowering past running builds asks");
  eq(laneChangeNeedsAsking(3, 6, true, 2), false, "and never asks twice once answered");
  eq(laneChangeNeedsAsking(3, 6, false, 0), false, "with nothing in the way there is nothing to ask");
  eq(laneChangeNeedsAsking(6, 3, false, 2), false, "raising the count asks nothing");
  eq(laneChangeNeedsAsking(3, 3, false, 2), false, "and neither does picking what is already set");
});

if (failures) {
  console.log(`\n${failures} check(s) failed`);
  process.exit(1);
}
