// Drives the page's `selectionAsText()` against a stand-in for xterm's buffer.
// A copy gives back the lines that were written, not the rows they were drawn on.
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

run("a shared indent is removed",
  [{ t: "  Settled: resume appends." }, { t: "  Zero files fork." }],
  { start: { x: 0, y: 0 }, end: { x: 20, y: 1 } },
  "Settled: resume appends.\nZero files fork.");

run("nesting inside the block is kept",
  [{ t: "  Heading" }, { t: "      indented code" }, { t: "  after" }],
  { start: { x: 0, y: 0 }, end: { x: 20, y: 2 } },
  "Heading\n    indented code\nafter");

run("a wrapped line is rejoined",
  [{ t: "  the largest spanning 362.8 " }, { t: "hours in one file", w: true }],
  { start: { x: 0, y: 0 }, end: { x: 17, y: 1 } },
  "the largest spanning 362.8 hours in one file");

run("a real newline is not joined",
  [{ t: "  first line" }, { t: "  second line" }],
  { start: { x: 0, y: 0 }, end: { x: 13, y: 1 } },
  "first line\nsecond line");

// A blank line is a paragraph break, and has no indent to count.
run("a blank line keeps the paragraph break",
  [{ t: "  one" }, { t: "" }, { t: "  two" }],
  { start: { x: 0, y: 0 }, end: { x: 5, y: 2 } },
  "one\n\ntwo");

run("trailing grid padding is dropped",
  [{ t: "  text        " }],
  { start: { x: 0, y: 0 }, end: { x: 14, y: 0 } },
  "text");

run("a three-row wrap becomes one line",
  [{ t: "  aaa " }, { t: "bbb ", w: true }, { t: "ccc", w: true }],
  { start: { x: 0, y: 0 }, end: { x: 3, y: 2 } },
  "aaa bbb ccc");

// On the alternate screen Claude wraps its own text, so no row is flagged as a
// continuation and wraps are inferred from the pane width.
const whole = (rows) => ({ start: { x: 0, y: 0 }, end: { x: rows[rows.length - 1].t.length, y: rows.length - 1 } });
const alt = (cols) => ({ type: "alternate", cols });

// A word that ends exactly at the edge, the next one moved down.
let rows = [{ t: "⏺ It's working. The run is 33" }, { t: "  minutes in and healthy." }];
run("a paragraph the renderer wrapped is rejoined", rows, whole(rows),
  "It's working. The run is 33 minutes in and healthy.", alt(rows[0].t.length));

// Room left at the edge, but not enough for the word that moved down.
rows = [{ t: "⏺ All six are rebuilt. It then" }, { t: "  re-signs the manifests." }];
run("a row that stopped short of a word that would not fit is still a wrap", rows, whole(rows),
  "All six are rebuilt. It then re-signs the manifests.", alt(rows[0].t.length + 3));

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

rows = [{ t: "⏺ First message." }, { t: "" }, { t: "✻ Brewed for 13s" }, { t: "" }, { t: "⏺ Second message." }];
run("a copy across messages loses the gutter glyphs, not the text", rows, whole(rows),
  "First message.\n\nBrewed for 13s\n\nSecond message.", alt(40));

// The normal screen keeps its own rule: only `isWrapped` joins rows there.
rows = [{ t: "⏺ It's working. The run is 33" }, { t: "  minutes in and healthy." }];
run("the normal screen is not reflowed by width", rows, whole(rows),
  "It's working. The run is 33\nminutes in and healthy.", { type: "normal", cols: rows[0].t.length });

console.log(fails ? "\n" + fails + " failed" : "\nall selection checks passed");
process.exit(fails ? 1 : 0);
