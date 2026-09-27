// Drives `selectionAsText()` (extracted from scripts/board/web/index.html) against
// a stand-in for xterm's buffer: rows of text, each optionally flagged as the
// continuation of the row above. The point is that the grid is not the text —
// a copy has to give back the line that was written, not the row it was drawn on.
function mkTerm(rows, sel, screen) {
  return {
    cols: (screen && screen.cols) || 80,
    hasSelection: () => true,
    getSelection: () => rows.map((r) => r.t).join("\n"),
    getSelectionPosition: () => sel,
    buffer: { active: { type: (screen && screen.type) || "normal", getLine: (y) => rows[y] && ({
      length: rows[y].t.length,
      isWrapped: !!rows[y].w,
      translateToString: (trim, a, b) => {
        const cut = rows[y].t.slice(a, b);
        return trim ? cut.replace(/\s+$/, "") : cut;
      },
    }) } },
  };
}
let fails = 0;
function run(name, rows, sel, expect, screen) {
  TERM = mkTerm(rows, sel, screen);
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

// Claude's full-screen renderer draws on the alternate screen and wraps its own
// text, so no row is ever flagged as a continuation: a paragraph arrives as
// rows broken at the pane width behind the message's gutter. These are the
// shapes a replay of a real board session showed.
const whole = (rows) => ({ start: { x: 0, y: 0 }, end: { x: rows[rows.length - 1].t.length, y: rows.length - 1 } });
const alt = (cols) => ({ type: "alternate", cols });

// A word that ends exactly at the edge, the next one moved down.
let rows = [{ t: "⏺ It's working. The run is 33" }, { t: "  minutes in and healthy." }];
run("a paragraph the renderer wrapped is rejoined", rows, whole(rows),
  "It's working. The run is 33 minutes in and healthy.", alt(rows[0].t.length));

// Room left at the edge, but not enough for the word that moved down.
rows = [{ t: "⏺ All six are rebuilt. It then" }, { t: "  re-signs the catalogue." }];
run("a row that stopped short of a word that would not fit is still a wrap", rows, whole(rows),
  "All six are rebuilt. It then re-signs the catalogue.", alt(rows[0].t.length + 3));

// A line that ended with room to spare ended on purpose.
rows = [{ t: "⏺ Done." }, { t: "  Next sentence here." }];
run("a line that ended with room to spare stays its own line", rows, whole(rows),
  "Done.\nNext sentence here.", alt(40));

// A bullet's continuation sits at its text, a new bullet at the marker.
rows = [{ t: "  - a bullet that wraps onto" }, { t: "    a second row" }, { t: "  - the next bullet" }];
run("a bullet rejoins its own continuation and nothing else", rows, whole(rows),
  "- a bullet that wraps onto a second row\n- the next bullet", alt(rows[0].t.length));

// Claude's rule and status bar sit on either side of a full-width row.
rows = [{ t: "─".repeat(30) }, { t: "  Model: Opus 5.5 | converge" }];
run("the input rule is never joined to the status bar under it", rows, whole(rows),
  "─".repeat(30) + "\n  Model: Opus 5.5 | converge", alt(30));

// A copy across messages takes Claude's status lines with it, and their glyph
// is gutter too, or it would hold every message line's indent at zero.
rows = [{ t: "⏺ First message." }, { t: "" }, { t: "✻ Brewed for 13s" }, { t: "" }, { t: "⏺ Second message." }];
run("a copy across messages loses the gutter glyphs, not the text", rows, whole(rows),
  "First message.\n\nBrewed for 13s\n\nSecond message.", alt(40));

// The normal screen keeps its own rule: only `isWrapped` joins rows there.
rows = [{ t: "⏺ It's working. The run is 33" }, { t: "  minutes in and healthy." }];
run("the normal screen is not reflowed by width", rows, whole(rows),
  "It's working. The run is 33\nminutes in and healthy.", { type: "normal", cols: rows[0].t.length });

console.log(fails ? "\n" + fails + " failed" : "\nall selection checks passed");
process.exit(fails ? 1 : 0);
