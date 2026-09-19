#!/usr/bin/env bash
# The board's build-lane cap: how many lanes the machine offers, set from the
# page and applied by holding the surplus lanes in the shared pool directory.
#
# The cap is enforced by holding lanes rather than by a setting, because every
# worktree runs its own checkout of `build-slot.sh` and most are on branches cut
# before any given change. What they share is the pool directory. So what is
# tested here is the arithmetic of which lanes to hold, that a held lane is
# never taken from somebody else, and that lowering the number stops the newest
# builds rather than the longest-running ones.
set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
BOARD="$ROOT/scripts/board"
WORK=$(mktemp -d)
FAILED=0
trap 'rm -rf "$WORK"' EXIT

pass() { printf '  ok  %s\n' "$1"; }
fail() { printf '  NOT OK  %s\n' "$1"; FAILED=$((FAILED + 1)); }
py() { PYTHONPATH="$BOARD" python3 -c "$1" 2>&1; }
expect() { echo "$out" | grep -qxF -- "$1" && pass "$2" || fail "$2: $out"; }

echo "== the reserve policy is not repeated by guesswork =="
# `lanes.py` mirrors RESERVED_LANES from the pool script. They are two files and
# one policy, so a change to the script without a change here would have the
# board hold the wrong lanes and quietly eat the interactive reserve.
script_reserve=$(grep -E '^ *RESERVED_LANES=[0-9]+' "$ROOT/scripts/build-slot.sh" | head -1 | tr -cd '0-9')
board_reserve=$(py "import lanes; print(lanes.RESERVED_LANES)")
[ "$script_reserve" = "$board_reserve" ] \
	&& pass "build-slot.sh reserves $script_reserve lanes and the board agrees" \
	|| fail "reserve drift: build-slot.sh says $script_reserve, lanes.py says $board_reserve"

echo "== what each count leaves an agent =="
out=$(py "
import lanes
print('caps', [lanes.agent_cap(n) for n in (6, 5, 4, 3, 2)])
")
expect "caps [4, 3, 2, 1, 1]" "an agent gets the total less the reserve, and never fewer than one"

echo "== which lanes to hold, and which build to stop first =="
out=$(py "
import lanes, os, time
from pathlib import Path
d = Path('$WORK/pool'); d.mkdir(parents=True, exist_ok=True)
def slot(n, pid, since, label, wt='/w'):
    (d / f'slot-{n}').write_text(chr(10).join([str(pid), str(since), label, wt, 'b', '4']) + chr(10))
me = os.getpid()
# Lanes 1-4 are the agent range at a pool total of 6. Three builds are running,
# started at different times; lane 3's is the newest.
slot(1, me, 1000, 'ios-test')
slot(2, me, 1200, 'gradle')
slot(3, me, 1900, 'cargo')
p = lanes.plan(d, 3, 6)
print('wanted', p['wanted'])
print('hold', p['hold'])
print('evict', [(h['lane'], h['label']) for h in p['evict']])
# Raising it again gives back only lanes the board itself is holding.
lanes.hold(d, 4, 3)
print('held4', (lanes.holder(d, 4) or {}).get('ours'))
print('release', lanes.plan(d, 6, 6)['release'])
print('refuse-taken', lanes.hold(d, 2, 3), lanes.release(d, 2))
")
expect "wanted 1" "a total of 3 leaves agents one lane"
expect "hold [4]" "a free lane above the cap is simply taken"
expect "evict [(3, 'cargo'), (2, 'gradle')]" "the newest build in the way is stopped first"
expect "held4 True" "a lane the board holds is recognisable as its own"
expect "release [4]" "raising the number gives back only what the board took"
expect "refuse-taken False False" "a lane somebody else holds is never taken or released"

echo "== a dead holder's lane is reclaimed, not killed =="
out=$(py "
import lanes
from pathlib import Path
d = Path('$WORK/pool2'); d.mkdir(parents=True, exist_ok=True)
# A pid that cannot be running: the pool treats such a lane as abandoned.
(d / 'slot-4').write_text(chr(10).join(['999999', '10', 'ghost', '/w', 'b', '4']) + chr(10))
p = lanes.plan(d, 3, 6)
print('hold', p['hold'], 'evict', len(p['evict']))
")
expect "hold [2, 3, 4] evict 0" \
	"a lane whose owner is gone is taken with the free ones, never treated as a build to stop"

echo "== a restart re-applies the cap without stopping anything =="
out=$(py "
import lanes, os
from pathlib import Path
d = Path('$WORK/pool3'); d.mkdir(parents=True, exist_ok=True)
(d / 'slot-2').write_text(chr(10).join([str(os.getpid()), '10', 'a build', '/w', 'b', '4']) + chr(10))
killed = []
r = lanes.apply(d, 3, 6, sleep=lambda s: None, stop_builds=False)
print('held', r['held'], 'killed', len(r['killed']))
print('survivor', (lanes.holder(d, 2) or {}).get('label'))
")
expect "held [3, 4] killed 0" "a board coming back up takes the free lanes only"
expect "survivor a build" "and leaves a build that predates it alone"

echo "== stopping a build takes its children with it =="
# The half that actually ends a build. Children first and by the pool's own
# rule: TERM the subtree, pause, then KILL only what is still there and still
# the same command, so a pid recycled onto a stranger in between is never hit.
out=$(py "
import lanes, subprocess, time
top = subprocess.Popen(['bash', '-c', 'bash -c \'sleep 61457\' & sleep 61458'])
time.sleep(1.5)
rows = lanes._process_table()
# A duration nothing else on this machine would be sleeping for, so the count
# is this tree's processes and not a neighbour's.
before = [r['pid'] for r in rows if r['command'].startswith('sleep 6145')]
signalled = lanes.evict(lanes._process_table(), top.pid)
time.sleep(0.5)
after = [r['pid'] for r in lanes._process_table() if r['pid'] in before]
print('had', len(before) > 0, 'signalled', signalled > 0, 'survivors', len(after))
top.wait(timeout=5)
")
expect "had True signalled True survivors 0" \
	"a build and everything it backgrounded are gone, not just the process holding the lane"

echo "== the count is bounded at both ends =="
out=$(py "
import pathlib, state, settings
state.adopt(pathlib.Path('$WORK/state'))
print('clean', [settings.clean_lanes(v, 6) for v in ('3', 6, 1, 7, 0, '', 'x', 2)])
print('default', settings.lane_total(6))
settings.set_lane_total(3, 6); print('stored', settings.lane_total(6))
settings.set_lane_total(6, 6); print('cleared', settings.load().get('lanes'), settings.lane_total(6))
")
expect "clean [3, 6, None, None, None, None, None, 2]" "only a count the pool can offer is accepted"
expect "default 6" "an unset preference is the pool's own total"
expect "stored 3" "a stored count is what the board applies"
expect "cleared None 6" "choosing the pool's own total stores nothing, so a resize still moves it"

echo
if [ "$FAILED" -eq 0 ]; then echo "board-lane-cap: all checks passed"; else echo "board-lane-cap: $FAILED check(s) failed"; fi
exit "$((FAILED > 0))"
