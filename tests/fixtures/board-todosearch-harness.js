// Drives `todoScores()` (extracted from scripts/board/web/index.html) over the
// work cards the board actually holds.
//
// Work cards were not searched at all: a query narrowed every pull request
// column and left the work panel showing everything, so the one card being
// looked for sat in a list the search had just made harder to read.
let STATE = { todos: [] };
let fails = 0;

function run(name, query, todos, expect) {
  STATE = { todos };
  const got = todoScores(query);
  const ids = got === null ? null : [...got.keys()];
  const same = JSON.stringify(ids) === JSON.stringify(expect);
  if (same) { console.log("  ok  " + name); return; }
  fails++;
  console.log("  FAIL " + name);
  console.log("      expected: " + JSON.stringify(expect));
  console.log("      got:      " + JSON.stringify(ids));
}

const CARDS = [
  { id: "a1", title: "Fire history layer", prompt: "publish the NAFI scars pack" },
  { id: "b2", title: "", prompt: "fix the paywall trial copy on Android" },
  { id: "c3", title: "Board search", prompt: "make work cards searchable too" },
];

// An empty query is "show all", the same answer the pull request side gives.
run("an empty query narrows nothing", "", CARDS, null);
run("and neither does whitespace", "   ", CARDS, null);

// A card with a name is found by it.
run("a card is found by its name", "fire", CARDS, ["a1"]);

// A card without one is found by the prompt, which is all it has.
run("a card with no name is found by its prompt", "paywall", CARDS, ["b2"]);

// Every term has to hit the same card, so a second word narrows.
run("two words narrow rather than widen", "work cards", CARDS, ["c3"]);
run("and a term that hits nothing drops the card", "fire android", CARDS, []);

// The id is twelve hex characters nobody types, and matching it would surface
// cards for a query that has nothing to do with them.
run("the id is not searchable", "a1", CARDS, []);

// Ranked, not merely filtered: a name hit outranks a prompt hit, so the card
// called "Board search" leads for "search" over one that only mentions it.
(function () {
  STATE = { todos: [
    { id: "x", title: "", prompt: "something about search in passing" },
    { id: "y", title: "Search the board", prompt: "unrelated body" },
  ] };
  // Ordered the way the panel orders it. The map is a score lookup, not a
  // ranking — the caller sorts, exactly as `narrowed` does for the columns —
  // so ranking is checked through that sort rather than through map order.
  const scores = todoScores("search");
  const ids = [...scores.keys()].sort((a, b) => scores.get(b) - scores.get(a));
  if (ids[0] === "y") { console.log("  ok  a name hit ranks above a prompt hit"); }
  else { fails++; console.log("  FAIL a name hit ranks above a prompt hit");
         console.log("      got: " + JSON.stringify(ids)); }
})();

console.log(fails ? "\n" + fails + " failed" : "\nall work-card search checks passed");
process.exit(fails ? 1 : 0);
