// Drives the page's `isStacked()`, loaded by load-page.js.
//
// A stacked pull request targets another branch than the trunk, read from
// its GitHub `base`, and never reaches the ready column.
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

// An unknown trunk or base reads as not stacked.
run("an unknown trunk never demotes anything", null, "feat/parent", false);
run("an empty trunk never demotes anything", "", "feat/parent", false);
run("an unknown base never demotes anything", "dev", null, false);
run("an empty base never demotes anything", "dev", "", false);

console.log(fails ? "\n" + fails + " failed" : "\nall stacked checks passed");
process.exit(fails ? 1 : 0);
