// Drives `selectionAsText()` (extracted from scripts/board/web/index.html) against
// a stand-in for xterm's buffer: rows of text, each optionally flagged as the
// continuation of the row above. The point is that the grid is not the text —
// a copy has to give back the line that was written, not the row it was drawn on.
function mkTerm(rows, sel) {
  return {
    hasSelection: () => true,
    getSelection: () => rows.map((r) => r.t).join("\n"),
    getSelectionPosition: () => sel,
    buffer: { active: { getLine: (y) => rows[y] && ({
      length: rows[y].t.length,
      isWrapped: !!rows[y].w,
      translateToString: (_trim, a, b) => rows[y].t.slice(a, b),
    }) } },
  };
}
let fails = 0;
function run(name, rows, sel, expect) {
  TERM = mkTerm(rows, sel);
  const got = selectionAsText();
  if (got === expect) { console.log("  ok  " + name); return; }
  fails++;
  console.log("  FAIL " + name);
  console.log("      expected: " + JSON.stringify(expect));
  console.log("      got:      " + JSON.stringify(got));
}

// The reported fault: an email draft copied out of the board arrived with the
// output's left gutter on every line.
run("a shared indent is removed",
  [{ t: "  Settled: resume appends." }, { t: "  Zero files fork." }],
  { start: { x: 0, y: 0 }, end: { x: 20, y: 1 } },
  "Settled: resume appends.\nZero files fork.");

// Only the shared prefix goes, so structure inside the selection survives.
run("nesting inside the block is kept",
  [{ t: "  Heading" }, { t: "      indented code" }, { t: "  after" }],
  { start: { x: 0, y: 0 }, end: { x: 20, y: 2 } },
  "Heading\n    indented code\nafter");

// A row the terminal split is a continuation, not a new line.
run("a wrapped line is rejoined",
  [{ t: "  the largest spanning 362.8 " }, { t: "hours in one file", w: true }],
  { start: { x: 0, y: 0 }, end: { x: 17, y: 1 } },
  "the largest spanning 362.8 hours in one file");

// A break the program wrote itself is real and must survive.
run("a real newline is not joined",
  [{ t: "  first line" }, { t: "  second line" }],
  { start: { x: 0, y: 0 }, end: { x: 13, y: 1 } },
  "first line\nsecond line");

// A blank line is a paragraph break, and has no indent to count.
run("a blank line keeps the paragraph break",
  [{ t: "  one" }, { t: "" }, { t: "  two" }],
  { start: { x: 0, y: 0 }, end: { x: 5, y: 2 } },
  "one\n\ntwo");

// The grid pads every row to its width; that padding is not content.
run("trailing grid padding is dropped",
  [{ t: "  text        " }],
  { start: { x: 0, y: 0 }, end: { x: 14, y: 0 } },
  "text");

// The ordinary case for a paragraph: one line drawn across three rows.
run("a three-row wrap becomes one line",
  [{ t: "  aaa " }, { t: "bbb ", w: true }, { t: "ccc", w: true }],
  { start: { x: 0, y: 0 }, end: { x: 3, y: 2 } },
  "aaa bbb ccc");

console.log(fails ? "\n" + fails + " failed" : "\nall selection checks passed");
process.exit(fails ? 1 : 0);
