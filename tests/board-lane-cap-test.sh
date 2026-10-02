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
# The pool script leaves the board's holds out of its compile-job share by this
# label, so a drift would quietly divide every build's jobs by the holds again.
script_label=$(sed -nE 's/^LANE_CAP_HOLD_LABEL="(.*)"$/\1/p' "$ROOT/scripts/build-slot.sh" | head -1)
board_label=$(py "import lanes; print(lanes.HOLD_LABEL)")
[ -n "$script_label" ] && [ "$script_label" = "$board_label" ] \
	&& pass "build-slot.sh and the board name a held lane alike ('$board_label')" \
	|| fail "hold label drift: build-slot.sh says '$script_label', lanes.py says '$board_label'"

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

echo "== a hold left by an earlier board is taken again, not trusted =="
# A restart drops the hold with the process that wrote it. Its slot file still
# carries the board's label, so reading it as already held would leave a lane
# a dead pid owns, which the next agent build reaps and claims.
out=$(py "
import lanes, os
from pathlib import Path
d = Path('$WORK/pool-restart'); d.mkdir(parents=True, exist_ok=True)
(d / 'slot-4').write_text(chr(10).join(['999999', '10', lanes.HOLD_LABEL + ' 3', str(d), '-', '0']) + chr(10))
print('hold', lanes.plan(d, 3, 6)['hold'])
r = lanes.apply(d, 3, 6, sleep=lambda s: None)
print('held', r['held'], 'mine', (lanes.holder(d, 4) or {}).get('pid') == os.getpid())
")
expect "hold [2, 3, 4]" "a stale board hold is planned as a lane to take"
expect "held [2, 3, 4] mine True" "and is rewritten under the live board's pid"

echo "== nothing is stopped unless it is named, and the rest are taken as they end =="
out=$(py "
import lanes, os
from pathlib import Path
d = Path('$WORK/pool3'); d.mkdir(parents=True, exist_ok=True)
(d / 'slot-2').write_text(chr(10).join([str(os.getpid()), '10', 'a build', '/w', 'b', '4']) + chr(10))
# A restart, and the poll: neither names a lane, so neither ends anything.
r = lanes.apply(d, 3, 6, sleep=lambda s: None)
print('held', r['held'], 'killed', len(r['killed']), 'waiting', r['waiting'])
print('survivor', (lanes.holder(d, 2) or {}).get('label'))
# The build finishes on its own and releases its lane; the next pass takes it.
(d / 'slot-2').unlink()
r = lanes.apply(d, 3, 6, sleep=lambda s: None)
print('after', r['held'], 'waiting', r['waiting'])
")
expect "held [3, 4] killed 0 waiting [2]" \
	"a pass that names no lane takes the free ones and stops nothing"
expect "survivor a build" "so a build nobody chose to end keeps its lane"
expect "after [2, 3, 4] waiting []" "and that lane is taken once the build in it finishes"

echo "== a build the table could not be read for is never reported stopped =="
# A `ps` that times out on a loaded machine leaves nothing signalled, and the
# build keeps running, so the dialog must not say it was stopped.
out=$(py "
import lanes, os
from pathlib import Path
d = Path('$WORK/pool-unread'); d.mkdir(parents=True, exist_ok=True)
(d / 'slot-2').write_text(chr(10).join([str(os.getpid()), '10', 'a build', '/w/tree', 'b', '4']) + chr(10))
lanes._process_table = lambda: None
r = lanes.apply(d, 3, 6, sleep=lambda s: None, stop_lanes=[2])
print('killed', len(r['killed']), 'unstopped', [h['lane'] for h in r['unstopped']])
print('survivor', (lanes.holder(d, 2) or {}).get('label'))
")
expect "killed 0 unstopped [2]" "a stop that signalled nothing is reported as not stopped"
expect "survivor a build" "and the build keeps its lane"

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

echo "== only a build that is in the way can be named for stopping =="
# The page sends lane numbers. They are checked against what the plan would
# actually take, so a number that names something else — a lane below the cap,
# a lane nothing is running in, a typo — can never become a way to have the
# board kill an arbitrary build on request.
out=$(py "
import pathlib, types, state, actions, lanes
state.adopt(pathlib.Path('$WORK/state2'))
d = pathlib.Path('$WORK/pool4'); d.mkdir(parents=True, exist_ok=True)
import os
def slot(n, label):
    (d / f'slot-{n}').write_text(chr(10).join([str(os.getpid()), '10', label, '/w/tree', 'b', '4']) + chr(10))
slot(1, 'below the cap'); slot(3, 'in the way')
pool = types.SimpleNamespace(total=6, dir=str(d))
# Lane 1 is inside the new agent range and lane 9 does not exist, so neither is
# stoppable; only lane 3 is. Nothing is killed here because the stub pid is this
# test process — what is checked is which lanes the action is willing to name.
plan = lanes.plan(d, 3, 6)
print('inway', sorted(h['lane'] for h in plan['evict']))
r = actions._lanes_action({'lanes': 3, 'stop': [1, 9]}, pool)
print('refused', 'nothing to stop' in r.message, 'survives', (lanes.holder(d, 1) or {}).get('label'))
try:
    actions._lanes_action({'lanes': 99}, pool); print('bounds NO-ERROR')
except actions.ActionError as e:
    print('bounds', 'between 2 and 6' in str(e))
")
expect "inway [3]" "only the lane carrying a build above the new cap is in the way"
expect "refused True survives below the cap" \
	"a lane that is not in the way is refused by name, and the build in it is untouched"
expect "bounds True" "a count outside what the pool can offer is refused before anything moves"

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

echo "== the dialog offers exactly the builds the server would take =="
if ! command -v node >/dev/null 2>&1; then
    echo "  --  skipped: node is not installed, so the page's JS cannot be driven"
else
    LN_JS=$(mktemp -t board-lanes-XXXXXX.js)
    if python3 - "$ROOT" "$LN_JS" <<'EXTRACT'
import pathlib, sys
root, out = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
page = (root / "scripts/board/web/index.html").read_text()
fn = ""
for name in ("function lanesInTheWay(", "function laneChangeNeedsAsking("):
    start = page.index(name)
    fn += page[start:page.index("\n}\n", start) + 3] + "\n"
harness = (root / "scripts/tests/fixtures/board-lanes-harness.js").read_text()
out.write_text(fn + "\n" + harness)
EXTRACT
    then
        if OUT=$(node "$LN_JS" 2>&1); then
            echo "$OUT" | grep '^  ok' | sed 's/^  ok/  ok /'
            pass "the dialog lists the builds in the way, and nothing else"
        else
            fail "lane dialog: $(echo "$OUT" | grep -A2 FAIL | head -6 | tr '\n' ' ')"
        fi
    else
        fail "could not extract lanesInTheWay() from the page — has it been renamed?"
    fi
    rm -f "$LN_JS"
fi

echo "== a lane the board holds is not judged as a build =="
# The hold carries the board's own pid, which is busy doing something else, so
# every verdict drawn from a holder's process tree was drawn from a stranger:
# the card counted the hours since the setting was made, filled its budget bar,
# and past the pool's mark went red with `wedged` and told the reader to kill
# the board.
out=$(py "
import time, types, pathlib
import lanes, snapshot
from config import PoolConfig
from model import LaneActivity, Panel
from providers.slots import SlotPoolProvider

d = pathlib.Path('$WORK/judged'); d.mkdir(parents=True)
lanes.hold(d, 3, 4)
# Aged past the pool's mark, which is the state the card was drawn in: a hold
# stands for as long as the setting does, so every one of them reaches it.
held = (d / 'slot-3').read_text().split(chr(10))
held[1] = str(time.time() - 54000)
(d / 'slot-3').write_text(chr(10).join(held))
(d / 'slot-1').write_text('\n'.join([str(1), str(time.time() - 7200), 'ios-test all latest', '/w', 'b']))
cfg = PoolConfig(name='slots', kind='slots', dir=d, total=6, reserve=1)
slots = SlotPoolProvider(cfg).read()['slots']
by_n = {s.n: s for s in slots}
print('flag', getattr(by_n[3], 'held', 'missing'), getattr(by_n[1], 'held', 'missing'))

panel = Panel(name='lanes', title='compile lane', present=True, data={'slots': slots, 'waiters': []})
fake = types.SimpleNamespace(cfg=types.SimpleNamespace(processes=types.SimpleNamespace(
    wedge_cpu_percent=1.0, gradle_markers=('gradle',))), slots=True,
    _pool_cfg=lambda title: cfg)
fake._long_hold_item = lambda *a, **k: snapshot.Board._long_hold_item(fake, *a, **k)
items = snapshot.Board._pool_items(fake, panel, {}, primary=True, now=time.time())
print('items', [i.key for i in items])

rows = [{'pid': by_n[3].pid, 'ppid': 1, 'command': 'board', 'cpu': 0.0, 'time': 0.0},
        {'pid': 1, 'ppid': 1, 'command': 'xcodebuild', 'cpu': 0.0, 'time': 0.0}]
seen = snapshot.Board._lane_activity(fake, rows, panel, time.time())
print('activity', sorted(seen), [a.wedged for a in seen.values()])
")
expect "flag True False" "a lane carrying the board's hold label is marked held, an ordinary build is not"
expect "items ['lane-1-long']" "so the long-held card is raised for the build alone, never for the hold"
expect "activity ['1'] [True]" "and only the build's tree is measured, so the hold can never read as wedged"

echo
if [ "$FAILED" -eq 0 ]; then echo "board-lane-cap: all checks passed"; else echo "board-lane-cap: $FAILED check(s) failed"; fi
exit "$((FAILED > 0))"
