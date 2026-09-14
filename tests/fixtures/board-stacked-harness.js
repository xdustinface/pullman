// Drives `isStacked()` (extracted from scripts/board/web/index.html).
//
// A stacked pull request targets another branch rather than the trunk. Merging
// one lands it in its parent rather than in the trunk, so it must never reach
// the ready column however green it is. `base` is what GitHub says it targets,
// so this needs no local branch and no guessing.
let STATE;
let fails = 0;
function run(name, trunk, base, expect) {
  STATE = { project: { trunk } };
  const got = isStacked({ base });
  if (got === expect) { console.log("  ok  " + name); return; }
  fails++;
  console.log("  FAIL " + name + " — trunk=" + JSON.stringify(trunk)
    + " base=" + JSON.stringify(base) + " expected " + expect + ", got " + got);
}

run("a pull request into the trunk is not stacked", "dev", "dev", false);
run("one into another branch is stacked", "dev", "feat/parent", true);
run("one into a release branch is stacked too", "dev", "release/1.0", true);

// Nothing is called stacked on the strength of a comparison that never
// happened: an unknown trunk or an unknown base must both read as not stacked,
// or a board with no GitHub config would demote every pull request it has.
run("an unknown trunk never demotes anything", null, "feat/parent", false);
run("an empty trunk never demotes anything", "", "feat/parent", false);
run("an unknown base never demotes anything", "dev", null, false);
run("an empty base never demotes anything", "dev", "", false);

console.log(fails ? "\n" + fails + " failed" : "\nall stacked checks passed");
process.exit(fails ? 1 : 0);
