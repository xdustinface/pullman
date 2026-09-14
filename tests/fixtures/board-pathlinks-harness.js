// Drives `pathLinks()` (extracted from scripts/board/web/index.html) against a
// stand-in for xterm's buffer.
//
// The argument xterm hands a link provider is an absolute, 1-based buffer line
// — its own `OscLinkProvider` resolves the identical value as
// `lines.get(e - 1)`. Adding `viewportY` on top counted the scroll offset
// twice, so a scrolled terminal looked up the wrong line and offered no link
// where the pointer actually was. It only looked correct at the very top of the
// buffer, which is where tmux happened to keep it.
let TERM;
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
function run(name, lines, viewportY, row, expect) {
  TERM = mkTerm(lines, viewportY);
  const got = pathLinks(row);
  const paths = (got || []).map((l) => l.text);
  const ok = JSON.stringify(paths) === JSON.stringify(expect);
  if (ok) { console.log("  ok  " + name); return; }
  fails++;
  console.log("  FAIL " + name);
  console.log("      expected: " + JSON.stringify(expect));
  console.log("      got:      " + JSON.stringify(paths));
}

const P = "/Users/kevin/GIT/patchly-vicmap-var/docs/lidar/vic-unstuck-plan.md";
// A buffer with the path on absolute line 501 (row 501, 1-based), scrolled so
// the viewport starts at 480 — the ordinary case in a long session.
const lines = [];
for (let i = 0; i < 600; i++) lines[i] = "filler line " + i;
lines[500] = "  " + P;

run("a path is found on a scrolled buffer", lines, 480, 501, [P]);
run("and still found when the buffer is at the top", lines, 0, 501, [P]);
run("a line with no path offers nothing", lines, 480, 502, []);
run("a row past the end of the buffer is not an error", lines, 480, 9999, []);

// The citation form this repo uses, so the suffix is stripped for `open`.
const cited = [];
cited[10] = "see /Users/kevin/GIT/patchly/scripts/board/server.py:107 for it";
run("a cited line number is stripped from the revealed path", cited, 5, 11,
  ["/Users/kevin/GIT/patchly/scripts/board/server.py"]);

console.log(fails ? "\n" + fails + " failed" : "\nall path-link checks passed");
process.exit(fails ? 1 : 0);
