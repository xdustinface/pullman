#!/usr/bin/env bash
# Guard the app-vitals chart: the parse, the accumulation, and the page that
# draws it.
#
# The app logs `vitals cpu=… mem=…` every couple of seconds in a Debug build and
# the runner already relays its output, so this is a chart of something the
# board was handed all along. Two properties make it worth anything:
#
#   1. The series outlives the page's bounded log tail. The tail is 400 lines
#      and a launching app writes that in seconds, so a chart built from what
#      the page holds would lose its history almost immediately. Samples are
#      accumulated where the log is read incrementally, and each line is seen
#      exactly once there.
#   2. A reading the kernel refused is absent, never zero. A simulator reports
#      no memory headroom at all, and charting that as 0 would draw a cliff to
#      the floor and read as the app having lost its memory.
#
# Run standalone:
#
#   bash scripts/tests/board-vitals-test.sh
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
BOARD="$ROOT/scripts/board"
HTML="${1:-$ROOT/scripts/board/web/index.html}"
FAILURES=0

fail() { echo "FAIL: $*" >&2; FAILURES=$((FAILURES + 1)); }
pass() { echo "  ok  $*"; }

probe() {
    local what="$1" script="$2" out
    out=$(PYTHONPATH="$BOARD" python3 -c "$script" 2>&1)
    if [ "$out" = "ok" ]; then pass "$what"; else fail "$what (got: $out)"; fi
}

# The lines below are real output, not invented shapes: bare, as the simulator
# relays them with a timestamp and a category in front, and as iOS streams them
# from a phone under `OS_ACTIVITY_DT_MODE`. All have to parse, or the chart is
# empty on one platform.
probe "a real vitals line parses, bare and as the device relays it" '
from providers.appruns import parse_vitals

bare = parse_vitals("vitals cpu=75.5 mem=66.3 threads=27 thermal=nominal")
if bare != {"cpu": 75.5, "mem": 66.3, "threads": 27, "thermal": "nominal"}:
    raise SystemExit("bare: " + repr(bare))
relayed = parse_vitals(
    "2026-08-12T12:58:24.396Z [diagnostics.vitals] vitals cpu=144.3 mem=117.8 avail=1840 threads=32 thermal=fair"
)
if relayed != {"cpu": 144.3, "mem": 117.8, "avail": 1840.0, "threads": 32, "thermal": "fair"}:
    raise SystemExit("relayed: " + repr(relayed))
streamed = parse_vitals(
    "2026-10-29 00:55:15.410307+1000 Patchly[90879:30939453] [diagnostics.vitals] vitals cpu=61.7 mem=389.3 avail=2987 threads=88 mW=828 wakes=5 thermal=serious main=262"
)
if streamed != {"cpu": 61.7, "mem": 389.3, "avail": 2987.0, "threads": 88, "thermal": "serious"}:
    raise SystemExit("streamed: " + repr(streamed))
print("ok")
'

probe "an ordinary log line is not read as a sample" '
from providers.appruns import parse_vitals

for line in [
    "2026-08-12T12:58:25.201Z [layers.update] refresh done: 0 layer",
    "app-run: streaming the app own log",
    "",
    "vitals",
]:
    if parse_vitals(line) is not None:
        raise SystemExit("read a sample out of: " + repr(line))
print("ok")
'

probe "a reading the kernel refused is absent rather than zero" '
from providers.appruns import parse_vitals

# The simulator answers no memory headroom, so the app omits the field.
sample = parse_vitals("vitals cpu=0.1 threads=12 thermal=nominal")
if "mem" in sample or "avail" in sample:
    raise SystemExit("invented a memory reading: " + repr(sample))
if sample["cpu"] != 0.1:
    raise SystemExit("lost the fields that were there: " + repr(sample))
# And one unparseable field does not take the rest of the sample with it.
mixed = parse_vitals("vitals cpu=notanumber mem=12.0 threads=9")
if mixed != {"mem": 12.0, "threads": 9}:
    raise SystemExit("a bad field cost the good ones: " + repr(mixed))
print("ok")
'

# The property the whole design rests on.
probe "the series survives the log tail scrolling past it" '
import pathlib, tempfile
from providers import appruns

tmp = pathlib.Path(tempfile.mkdtemp())
log = tmp / "run-ios-device.log"

class Cfg:
    name = "app runs"
    dir = str(tmp)
    platforms = ("ios-device",)
    ttl = 1

p = appruns.AppRunProvider(Cfg())

# One sample, then far more ordinary lines than the tail can hold.
log.write_text("vitals cpu=1.0 mem=100.0 threads=10 thermal=nominal\n", "utf-8")
p._tail(log)
with log.open("a", encoding="utf-8") as fh:
    for i in range(appruns.MAX_LINES * 2):
        fh.write("2026-08-12T12:58:25.201Z [layers.update] line %d\n" % i)
lines, _ = p._tail(log)

held = p._vitals[str(log)]
if len(lines) > appruns.MAX_LINES:
    raise SystemExit("the tail is unbounded, so this proves nothing")
if any("vitals" in ln for ln in lines):
    raise SystemExit("the sample is still in the tail, so this proves nothing")
if len(held) != 1 or held[0]["mem"] != 100.0:
    raise SystemExit("the sample was lost with the tail: " + repr(held))
print("ok")
'

probe "the kept series is bounded, and a relaunch does not continue the last run" '
import pathlib, tempfile
from providers import appruns

tmp = pathlib.Path(tempfile.mkdtemp())
log = tmp / "run-ios-device.log"

class Cfg:
    name = "app runs"
    dir = str(tmp)
    platforms = ("ios-device",)
    ttl = 1

p = appruns.AppRunProvider(Cfg())
with log.open("w", encoding="utf-8") as fh:
    for i in range(appruns.MAX_VITALS * 2):
        fh.write("vitals cpu=%d.0 mem=50.0 threads=8 thermal=nominal\n" % (i % 90))
p._tail(log)
held = p._vitals[str(log)]
if len(held) != appruns.MAX_VITALS:
    raise SystemExit("kept %d samples, expected the cap" % len(held))

# A new run truncates the log in place. Its numbers are not a continuation of
# the last run’s, and charting them as one would draw a step where a relaunch
# was.
log.write_text("vitals cpu=2.0 mem=70.0 threads=9 thermal=nominal\n", "utf-8")
p._tail(log)
held = p._vitals[str(log)]
if len(held) != 1 or held[0]["mem"] != 70.0:
    raise SystemExit("the previous run bled into this one: " + repr(held[:3]))
print("ok")
'

probe "the samples reach the payload the page reads" '
import pathlib, tempfile
from providers import appruns

tmp = pathlib.Path(tempfile.mkdtemp())
(tmp / "run-ios-device.log").write_text(
    "vitals cpu=5.0 mem=120.0 threads=11 thermal=nominal\n", "utf-8"
)
# A status file too: without one the run is idle and never reaches its log,
# which is the shape the payload is actually read in.
(tmp / "run-ios-device").write_text(
    "\n".join(["1", "1786500000", "3725", "abc1234", "fix/x", "phone", str(tmp), "Debug", "running", ""]) + "\n",
    "utf-8",
)

class Cfg:
    name = "app runs"
    dir = str(tmp)
    platforms = ("ios-device",)
    ttl = 1

data = appruns.AppRunProvider(Cfg()).read()
run = data["runs"][0]
if "vitals" not in run:
    raise SystemExit("the payload carries no vitals key at all")
if not run["vitals"] or run["vitals"][0]["mem"] != 120.0:
    raise SystemExit("payload vitals: " + repr(run["vitals"]))
print("ok")
'

# The page half. Static, in the house style, but each of these is a way the
# chart silently renders nothing.
[[ -f $HTML ]] || { fail "$HTML is missing"; exit 1; }

grep -qF 'function renderVitals()' "$HTML" ||
    fail "nothing on the page draws the vitals"

grep -qF 'renderVitals();' "$HTML" ||
    fail "renderVitals is never called, so the chart is built and never updated"

grep -qF 'id="pv-vitals"' "$HTML" ||
    fail "the pull-request view has no element for the chart"

# Drawn for this pull request's run, not whichever run happens to be first.
awk '/function renderVitals\(/,/^}/' "$HTML" | grep -qF 'String(r.pr || "") === String(PRVIEW)' ||
    fail "renderVitals draws whatever run is around, including another pull request's"

# A flat series must not divide by zero, which is silently NaN in a path and
# renders as an empty chart rather than as an error.
awk '/function sparkline\(/,/^}/' "$HTML" | grep -qF 'hi - lo > 0.0001' ||
    fail "a flat series divides by zero and draws nothing"

# And the drawing itself, driven in node the way the workflow strip is: every
# way this fails renders as an empty or wrong-shaped box rather than an error.
if ! command -v node >/dev/null 2>&1; then
    echo "  --  skipped: node is not installed, so the chart cannot be driven"
else
    VJS=$(mktemp -t board-vitals-XXXXXX.js)
    if python3 - "$ROOT" "$VJS" <<'EXTRACT'
import pathlib, sys
root, out = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
page = (root / "scripts/board/web/index.html").read_text()
chunks = []
for name in ("function sparkline(values, klass) {", "function vitalsRow(label, values, unit, klass) {"):
    start = page.index(name)
    chunks.append(page[start : page.index("\n}\n", start) + 3])
harness = (root / "scripts/tests/fixtures/board-vitals-harness.js").read_text()
out.write_text("\n".join(chunks) + "\n" + harness)
EXTRACT
    then
        if OUT=$(node "$VJS" 2>&1); then
            echo "$OUT" | grep '^  ok' | sed 's/^  ok/  ok /'
        else
            fail "chart: $(echo "$OUT" | grep -A1 FAIL | head -6 | tr '\n' ' ')"
        fi
    else
        fail "could not extract the chart functions from the page — renamed?"
    fi
    rm -f "$VJS"
fi

# The read is bounded however far behind the log the board is. A board starting
# against a log a day-long run had grown to 3 GB read all of it into lines,
# which peaked at 60 GB of memory. The marker still has to be found in what was
# skipped, or the whole tail would be classed as build output.
probe "a cold start against a huge log reads a bounded tail and still finds the marker" '
import pathlib, tempfile, tracemalloc
from providers import appruns

tmp = pathlib.Path(tempfile.mkdtemp())
log = tmp / "run-ios-sim.log"

class Cfg:
    name = "app runs"
    dir = str(tmp)
    platforms = ("ios-sim",)
    ttl = 1

line = "2026-10-05 01:58:42.562 Df Patchly[86883:2c6fed46] [gold.patchly.app:diagnostics] line %d\n"
with log.open("w", encoding="utf-8") as fh:
    fh.write("app-run: building\n")
    fh.write(appruns.APP_LOG_MARKER + " the app own log\n")
    fh.write("vitals cpu=1.0 mem=100.0 threads=10 thermal=nominal\n")
    for i in range(appruns.MAX_READ_BYTES * 6 // len(line)):
        fh.write(line % i)
    fh.write("vitals cpu=2.0 mem=200.0 threads=10 thermal=nominal\n")
    fh.write("last line\n")

tracemalloc.start()
p = appruns.AppRunProvider(Cfg())
lines, app_from = p._tail(log)
peak = tracemalloc.get_traced_memory()[1]
tracemalloc.stop()
if peak > appruns.MAX_READ_BYTES * 8:
    raise SystemExit("read %.0f MB for a %d MB log" % (peak / 1e6, log.stat().st_size >> 20))
if lines[-1] != "last line" or len(lines) != appruns.MAX_LINES:
    raise SystemExit("the tail is not the end of the log: " + repr(lines[-2:]))
if app_from != 0:
    raise SystemExit("the marker skipped over was lost, app_from=%r" % app_from)
held = p._vitals[str(log)]
if held != [{"cpu": 2.0, "mem": 200.0, "threads": 10, "thermal": "nominal"}]:
    raise SystemExit("the vitals in the read window were not kept: " + repr(held))

# A later poll that is only a little behind reads just what was appended.
with log.open("a", encoding="utf-8") as fh:
    fh.write("after\n")
lines, app_from = p._tail(log)
if lines[-1] != "after" or app_from != 0:
    raise SystemExit("the incremental read broke after a skip: " + repr((lines[-1], app_from)))
print("ok")
'

if [ "$FAILURES" -eq 0 ]; then
    echo "board-vitals-test: all checks passed"
    exit 0
fi
echo "board-vitals-test: $FAILURES check(s) failed" >&2
exit 1
