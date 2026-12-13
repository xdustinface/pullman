// Drives the page's `todoScores()` over the work cards the board holds.
STATE = { todos: [] };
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

// The id is never matched, since nobody types it.
run("the id is not searchable", "a1", CARDS, []);

// A name hit outranks a prompt hit.
(function () {
  STATE = { todos: [
    { id: "x", title: "", prompt: "something about search in passing" },
    { id: "y", title: "Search the board", prompt: "unrelated body" },
  ] };
  // The map is a score lookup, so ranking is checked through the panel's sort.
  const scores = todoScores("search");
  const ids = [...scores.keys()].sort((a, b) => scores.get(b) - scores.get(a));
  if (ids[0] === "y") { console.log("  ok  a name hit ranks above a prompt hit"); }
  else { fails++; console.log("  FAIL a name hit ranks above a prompt hit");
         console.log("      got: " + JSON.stringify(ids)); }
})();

run("a card is found by its automatic title", "nord",
  [{ id: "n1", title: null, auto_title: "Nord theme contrast", prompt: "why is it like this" }], ["n1"]);

// What a card is called: the typed name, the automatic title, then the prompt's own words.
const DROP = "/srv/state/rocket/drops/17-ab/pasted-1.png";
for (const [name, card, expect] of [
  ["a typed name wins", { title: "Mine", auto_title: "Haiku's", prompt: "p" }, "Mine"],
  ["the automatic title comes next, in full", { title: null, auto_title: "x".repeat(80), prompt: "p" }, "x".repeat(80)],
  ["a pasted file's path is left out", { prompt: `${DROP}  why is this empty?` }, "why is this empty?"],
  ["wherever it stands", { prompt: `this ${DROP} and ${DROP}\nlook odd` }, "this and look odd"],
  ["a prompt that is only a pasted file keeps its name", { prompt: DROP }, "pasted-1.png"],
  ["any other path keeps its file name", { prompt: "fix ~/code/app/main.py and/or /pr" }, "fix main.py and/or /pr"],
  ["a link is left alone", { prompt: "see https://example.org/a/b" }, "see https://example.org/a/b"],
  ["a long prompt is cut", { prompt: "y".repeat(95) }, "y".repeat(90) + "…"],
]) {
  const got = cardName(card);
  if (got !== expect) fails++;
  console.log((got === expect ? "  ok  " : "  FAIL ") + name + (got === expect ? "" : `\n      got: ${got}`));
}

console.log(fails ? "\n" + fails + " failed" : "\nall work-card search checks passed");
process.exit(fails ? 1 : 0);
