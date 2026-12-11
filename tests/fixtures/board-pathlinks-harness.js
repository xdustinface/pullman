// Drives the page's `pathLinks()` against a stand-in for xterm's buffer. xterm
// hands a link provider an absolute, 1-based buffer line, so no scroll offset
// is added to it.
function mkTerm(lines, viewportY) {
  return {
    buffer: { active: {
      viewportY,
      getLine: (y) => lines[y] === undefined ? undefined : ({
        translateToString: () => lines[y],
      }),
    } },
  };
}
let fails = 0;
function same(name, got, expect) {
  if (JSON.stringify(got) === JSON.stringify(expect)) { console.log("  ok  " + name); return; }
  fails++;
  console.log("  FAIL " + name);
  console.log("      expected: " + JSON.stringify(expect));
  console.log("      got:      " + JSON.stringify(got));
}
// `columns` is the first and last underlined column of each link, 1-based.
function run(name, lines, viewportY, row, expect, columns) {
  TERM = mkTerm(lines, viewportY);
  const got = pathLinks(row) || [];
  same(name, got.map((l) => l.text), expect);
  if (!columns) return;
  same(name + ", underlined where it is", got.map((l) => {
    const { start, end } = l.range;
    return [start.y, start.x, end.y, end.x];
  }), columns.map(([from, to]) => [row, from, row, to]));
}

const P = "/Users/dev/src/rocket-search-var/docs/api/search-unstuck-plan.md";
// The path on absolute line 501, with the viewport scrolled to start at 480.
const lines = [];
for (let i = 0; i < 600; i++) lines[i] = "filler line " + i;
lines[500] = "  " + P;

run("a path is found on a scrolled buffer", lines, 480, 501, [P], [[3, 2 + P.length]]);
run("and still found when the buffer is at the top", lines, 0, 501, [P]);
run("a line with no path offers nothing", lines, 480, 502, []);
run("a row past the end of the buffer is not an error", lines, 480, 9999, []);

// The citation form this repo uses, so the suffix is stripped for `open`.
const cited = [];
cited[10] = "see /Users/dev/src/rocket/scripts/deploy/server.py:107 for it";
run("a cited line number is stripped from the revealed path", cited, 5, 11,
  ["/Users/dev/src/rocket/scripts/deploy/server.py"], [[5, 54]]);

// A path under the home folder written as `~/…` is a link too.
const home = [];
home[0] = "the video is at ~/rocket/release-1-2-clean/rocket-1-2-demo-clean-shell-1080x1920.mp4, and I can open it";
run("a path under the home folder written with a tilde is offered", home, 0, 1,
  ["~/rocket/release-1-2-clean/rocket-1-2-demo-clean-shell-1080x1920.mp4"]);
home[1] = "saved to ~/notes.md.";
run("and one straight under it, since no slash command starts with a tilde", home, 0, 2, ["~/notes.md"],
  [[10, 19]]);
home[2] = "run /deploy and then /converge to review it";
run("slash commands are still not offered", home, 0, 3, []);
home[3] = "a tilde inside a word~/is/not/a/path";
run("a tilde glued to a word is not the start of a path", home, 0, 4, []);

// A board whose machine cannot show a path draws no link at all, rather than one
// that only answers with an error.
STATE = { capabilities: { desktop: { reveal: false } } };
run("no path is offered where the board cannot show one", lines, 480, 501, []);
STATE = null;

console.log(fails ? "\n" + fails + " failed" : "\nall path-link checks passed");
process.exit(fails ? 1 : 0);
