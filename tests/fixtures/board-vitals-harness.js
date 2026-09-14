// Drives `sparkline()` and `vitalsRow()` (extracted from
// scripts/board/web/index.html) over the samples the app really emits.
//
// The hazard being covered is that every way this fails renders as an empty or
// wrong-shaped box rather than as an error: a flat series dividing by zero
// produces `NaN` in the path, which a browser draws as nothing at all, and a
// series where every point maps to the same y renders a straight line whatever
// the data did.
function esc(s) { return String(s); }
let fails = 0;

function check(name, ok, detail) {
  if (ok) { console.log("  ok  " + name); return; }
  fails++;
  console.log("  FAIL " + name + (detail ? " — " + detail : ""));
}

function pointsOf(svg) {
  const m = svg.match(/points="([^"]*)"/);
  if (!m) return [];
  return m[1].split(" ").filter(Boolean).map(p => p.split(",").map(Number));
}

// Real numbers, captured from a simulator launch: the app booting.
const launch = [66.3, 117.8, 223.9, 217.7, 218.9];

const climbing = sparkline(launch, "s-mem");
const pts = pointsOf(climbing);
check("a real memory climb draws one point per sample", pts.length === launch.length,
  "got " + pts.length);
check("no coordinate is NaN", pts.every(p => p.every(n => isFinite(n))),
  JSON.stringify(pts.slice(0, 3)));
check("the series spans the full width", pts[0][0] === 0 && pts[pts.length - 1][0] === 100,
  "x from " + pts[0][0] + " to " + pts[pts.length - 1][0]);
// y is inverted in SVG, so the largest value must sit at the smallest y.
const peakIndex = launch.indexOf(Math.max.apply(null, launch));
const lowIndex = launch.indexOf(Math.min.apply(null, launch));
check("the peak is drawn at the top and the trough at the bottom",
  pts[peakIndex][1] === 0 && pts[lowIndex][1] === 28,
  "peak y=" + pts[peakIndex][1] + " trough y=" + pts[lowIndex][1]);

// The case that silently draws nothing: an idle app whose memory does not move.
const flat = sparkline([150.2, 150.2, 150.2, 150.2], "s-mem");
const flatPts = pointsOf(flat);
check("a flat series still draws, without dividing by zero",
  flatPts.length === 4 && flatPts.every(p => p.every(n => isFinite(n))),
  JSON.stringify(flatPts));
check("and it sits along the bottom rather than reading as a peak",
  flatPts.every(p => p[1] === 28), JSON.stringify(flatPts));

// Too little to plot is drawn as nothing rather than as a misleading flat line.
check("a single sample draws no line at all", sparkline([12.5], "s-cpu") === "");
check("an empty series draws no line at all", sparkline([], "s-cpu") === "");

// A field the kernel refused arrives as undefined in the series, and must not
// become a point at 0 — which would draw a cliff to the floor.
const holes = sparkline([100.0, undefined, 102.0, undefined, 104.0], "s-mem");
check("a missing reading is skipped rather than plotted as zero",
  pointsOf(holes).length === 3, JSON.stringify(pointsOf(holes)));

// The row around it: current value, peak, and units a person reads.
const row = vitalsRow("Memory", launch, " MB", "s-mem");
check("the row reports the latest sample", row.indexOf(">218.9 MB<") >= 0, row);
check("the row reports the peak", row.indexOf("peak 223.9 MB") >= 0, row);
const cpuRow = vitalsRow("CPU", [0.1, 144.3], "%", "s-cpu");
check("cpu keeps one decimal and can exceed 100", cpuRow.indexOf(">144.3%<") >= 0, cpuRow);
check("a series with nothing in it renders no row", vitalsRow("CPU", [], "%", "s-cpu") === "");

if (fails) {
  console.log(fails + " vitals chart check(s) failed");
  process.exit(1);
}
