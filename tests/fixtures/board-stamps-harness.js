// Drives the two functions the board's cheap poll is built on.
//
// A poll whose only news is how fresh each panel's reading is must repaint the
// freshness chips and nothing else. That works only if a chip says which panel
// it speaks for, and only if every panel can be found by that name — including
// the ones nested inside another panel, which is where the device pools and the
// extra lane pools live. Miss either and `refreshStamps` silently updates
// nothing, which looks exactly like a board that has stopped polling.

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

// The live board's clock is the snapshot's own `now` plus the time since it was
// fetched, so freezing the time it was fetched at makes `now()` the snapshot's.
Date.now = () => 0;
FETCHED_AT = 0;

const stampOf = html => (/data-stamp="([^"]*)"/.exec(html) || [])[1];
const sinceOf = html => (/data-since="([^"]*)"/.exec(html) || [])[1];

check("a chip names the panel it speaks for, whatever it has to say", () => {
  STATE = { now: 100, panels: {} };
  eq(stampOf(panelChip({ name: "lanes", present: true, ts: 95, ttl: 15 })), "lanes",
     "a panel with a reading");
  eq(stampOf(panelChip({ name: "lanes", present: true, ts: null })), "lanes",
     "a panel still loading");
  // A panel the config leaves out draws no chip at all, not a "not configured" one.
  eq(panelChip({ name: "lanes", present: false }), "", "a panel that is not configured");
});

check("a panel with no name is drawn rather than refused", () => {
  STATE = { now: 100, panels: {} };
  const html = panelChip({ present: true, ts: 95, ttl: 15 });
  eq(stampOf(html), undefined, "an unnamed panel claims no stamp");
  eq(html.includes("as of"), true, "and is still drawn");
});

check("the chip's age stays a node the age tick can keep current", () => {
  STATE = { now: 100, panels: {} };
  eq(sinceOf(panelChip({ name: "lanes", present: true, ts: 95, ttl: 15 })), "95",
     "the chip carries the reading it was drawn from");
});

check("a reading past its own TTL is marked, and a fresh one is not", () => {
  STATE = { now: 100, panels: {} };
  eq(panelChip({ name: "p", present: true, ts: 99, ttl: 15 }).includes("warn"), false, "fresh");
  eq(panelChip({ name: "p", present: true, ts: 10, ttl: 15 }).includes("warn"), true, "long past");
  eq(panelChip({ name: "p", present: true, ts: 99, ttl: 15, stale: true }).includes("warn"), true,
     "a refresh that failed says so however recent the reading");
});

check("the deck is redrawn on a change, and on the floor even without one", () => {
  eq(repaintNeeded("abc", null, 0), true, "a page that has never drawn draws");
  eq(repaintNeeded("abc", "abc", 0), false, "an unchanged version just after a draw skips");
  eq(repaintNeeded("abc", "xyz", 0), true, "a changed version draws");
  eq(repaintNeeded(undefined, "abc", 0), true, "a board sending no version draws every time");
  eq(repaintNeeded("abc", "abc", RENDER_FLOOR_MS), true,
     "and an unchanged version draws anyway once the floor has passed");
  eq(RENDER_FLOOR_MS <= 15000, true, "the floor is short enough to be a floor");
});

check("the ready column says why nothing can land, and only when nothing can", () => {
  STATE = { features: { gate_verdicts: true } };
  const gated = [{ number: 1 }];
  eq(cannotLandReason([], [], gated).includes("rebase"), true,
     "gated cards that all need a rebase say so, which the old test could never reach");
  eq(cannotLandReason([], [], []).includes("gate artifact"), true,
     "no gated card at all says there is no artifact");
  eq(cannotLandReason([], gated, gated), "", "one ready to merge means something can land");
  eq(cannotLandReason([{ number: 2 }], [], []), "", "and so does one whose work is done");
  STATE = { features: { check_verdicts: true } };
  eq(cannotLandReason([], [], gated).includes("passing checks"), true, "with checks, a passing card is named for them");
  eq(cannotLandReason([], [], []), "No open pull request has its checks passing.", "and none passing says so");
  STATE = { features: {} };
  eq(cannotLandReason([], [], gated).includes("up for review"), true, "with no verdict source, the review is what is owed");
  eq(/gate|check/.test(cannotLandReason([], [], [])), false, "and nothing speaks of a gate or a check");
});

check("every panel is found by name, the nested ones included", () => {
  STATE = {
    now: 100,
    panels: {
      lanes: { name: "lanes", present: true, ts: 1, data: { slots: [] } },
      // Two panels whose real contents are a list of further panels. These are
      // the ones a flat walk misses, and they are most of the board's chips.
      lanes_extra: {
        name: "lanes_extra", present: true, ts: 2,
        data: [{ name: "analyzer lanes", present: true, ts: 3 }],
      },
      pools: {
        name: "pools", present: true, ts: 4,
        data: [{ name: "pool:emulators", present: true, ts: 5 }],
      },
      // A panel whose data is an object, not a list: it must not be walked into.
      processes: { name: "processes", present: true, ts: 6, data: { name: "not a panel" } },
    },
  };
  const by = panelsByName();
  eq(Object.keys(by).sort().join(","),
     "analyzer lanes,lanes,lanes_extra,pool:emulators,pools,processes",
     "the names found");
  eq(by["pool:emulators"].ts, 5, "a nested panel keeps its own reading");
});

check("a page with no state at all answers rather than throwing", () => {
  STATE = null;
  eq(Object.keys(panelsByName()).length, 0, "nothing is known yet");
});

if (failures) {
  console.log(`\n${failures} check(s) failed`);
  process.exit(1);
}
