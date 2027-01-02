#!/usr/bin/env bash
# The board's build-lane cap, applied by holding the surplus lanes in the shared
# pool directory. A held lane is never taken from somebody else, and lowering
# the cap stops the newest builds first.
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

WORK=$(mktemp -d)

py() { PYTHONPATH="$BOARD" python3 -c "$1" 2>&1; }
expect() { echo "$out" | contains -xF -- "$1" && pass "$2" || fail "$2: $out"; }

echo "== what each count leaves an agent =="
out=$(py "
from pullman import lanes
print('caps', [lanes.agent_cap(n, 2) for n in (6, 5, 4, 3, 2)])
print('reserve 1', [lanes.agent_cap(n, 1) for n in (4, 2)])
print('reserve 0', [lanes.agent_cap(n, 0) for n in (4, 1)])
")
expect "caps [4, 3, 2, 1, 1]" "an agent gets the total less the reserve, and never fewer than one"
expect "reserve 1 [3, 1]" "the reserve is the pool's own, not a constant"
expect "reserve 0 [4, 1]" "and a pool reserving nothing gives agents every lane"

echo "== which lanes to hold, and which build to stop first =="
out=$(py "
import os, time
from pullman import lanes
from pathlib import Path
d = Path('$WORK/pool'); d.mkdir(parents=True, exist_ok=True)
def slot(n, pid, since, label, wt='/w'):
    (d / f'slot-{n}').write_text(chr(10).join([str(pid), str(since), label, wt, 'b', '4']) + chr(10))
me = os.getpid()
# Lanes 1-4 are the agent range at a pool total of 6, and lane 3 holds the newest build.
slot(1, me, 1000, 'ios-test')
slot(2, me, 1200, 'gradle')
slot(3, me, 1900, 'cargo')
p = lanes.plan(d, 3, 6, 2)
print('wanted', p['wanted'])
print('hold', p['hold'])
print('evict', [(h['lane'], h['label']) for h in p['evict']])
lanes.hold(d, 4, 3)
print('held4', (lanes.holder(d, 4) or {}).get('ours'))
print('release', lanes.plan(d, 6, 6, 2)['release'])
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
from pullman import lanes
from pathlib import Path
d = Path('$WORK/pool2'); d.mkdir(parents=True, exist_ok=True)
(d / 'slot-4').write_text(chr(10).join(['999999', '10', 'ghost', '/w', 'b', '4']) + chr(10))
p = lanes.plan(d, 3, 6, 2)
print('hold', p['hold'], 'evict', len(p['evict']))
")
expect "hold [2, 3, 4] evict 0" \
	"a lane whose owner is gone is taken with the free ones, never treated as a build to stop"

echo "== a hold left by an earlier board is taken again, not trusted =="
# A restart drops the hold with its process, though the slot file keeps the label.
out=$(py "
import os
from pullman import lanes
from pathlib import Path
d = Path('$WORK/pool-restart'); d.mkdir(parents=True, exist_ok=True)
(d / 'slot-4').write_text(chr(10).join(['999999', '10', lanes.HOLD_LABEL + ' 3', str(d), '-', '0']) + chr(10))
print('hold', lanes.plan(d, 3, 6, 2)['hold'])
r = lanes.apply(d, 3, 6, 2, sleep=lambda s: None)
print('held', r['held'], 'mine', (lanes.holder(d, 4) or {}).get('pid') == os.getpid())
")
expect "hold [2, 3, 4]" "a stale board hold is planned as a lane to take"
expect "held [2, 3, 4] mine True" "and is rewritten under the live board's pid"

echo "== nothing is stopped unless it is named, and the rest are taken as they end =="
out=$(py "
import os
from pullman import lanes
from pathlib import Path
d = Path('$WORK/pool3'); d.mkdir(parents=True, exist_ok=True)
(d / 'slot-2').write_text(chr(10).join([str(os.getpid()), '10', 'a build', '/w', 'b', '4']) + chr(10))
r = lanes.apply(d, 3, 6, 2, sleep=lambda s: None)
print('held', r['held'], 'killed', len(r['killed']), 'waiting', r['waiting'])
print('survivor', (lanes.holder(d, 2) or {}).get('label'))
(d / 'slot-2').unlink()
r = lanes.apply(d, 3, 6, 2, sleep=lambda s: None)
print('after', r['held'], 'waiting', r['waiting'])
")
expect "held [3, 4] killed 0 waiting [2]" \
	"a pass that names no lane takes the free ones and stops nothing"
expect "survivor a build" "so a build nobody chose to end keeps its lane"
expect "after [2, 3, 4] waiting []" "and that lane is taken once the build in it finishes"

echo "== a build the table could not be read for is never reported stopped =="
out=$(py "
import os
from pullman import lanes
from pathlib import Path
d = Path('$WORK/pool-unread'); d.mkdir(parents=True, exist_ok=True)
(d / 'slot-2').write_text(chr(10).join([str(os.getpid()), '10', 'a build', '/w/tree', 'b', '4']) + chr(10))
lanes._process_table = lambda: None
r = lanes.apply(d, 3, 6, 2, sleep=lambda s: None, stop_lanes=[2])
print('killed', len(r['killed']), 'unstopped', [h['lane'] for h in r['unstopped']])
print('survivor', (lanes.holder(d, 2) or {}).get('label'))
")
expect "killed 0 unstopped [2]" "a stop that signalled nothing is reported as not stopped"
expect "survivor a build" "and the build keeps its lane"

echo "== stopping a build takes its children with it =="
# TERM the subtree, then KILL only what still runs the same command, so a
# recycled pid is never hit. The last child starts only once the table was read.
mkfifo "$WORK/go"
out=$(py "
import os, pathlib, subprocess, time
from pullman import lanes
run = 'bash -c \'sleep 61457\' & read _ <go; sleep 61458 & echo \$! >late; wait'
top = subprocess.Popen(['bash', '-c', run], cwd='$WORK', start_new_session=True)
time.sleep(1.5)

def table():
    # A loaded machine can make ps fail or time out, which reads as None.
    for _ in range(5):
        rows = lanes._process_table()
        if rows is not None:
            return rows
        time.sleep(1)
    raise SystemExit('the process table could not be read')

rows = table()

def ours(pid):
    # Another run of this test, live or orphaned, sleeps the same way.
    try:
        return os.getpgid(pid) == top.pid
    except ProcessLookupError:
        return False

before = [r['pid'] for r in rows if r['command'].startswith('sleep 6145') and ours(r['pid'])]
pathlib.Path('$WORK/go').write_text(chr(10))
late = pathlib.Path('$WORK/late')
while not (late.exists() and late.read_text()):
    time.sleep(0.05)
before.append(int(late.read_text()))
signalled = lanes.evict(rows, top.pid)
time.sleep(0.5)
after = [r['pid'] for r in table() if r['pid'] in before]
print('had', len(before) > 1, 'signalled', signalled > 0, 'survivors', len(after))
top.wait(timeout=5)
")
expect "had True signalled True survivors 0" \
	"a build and everything it backgrounded are gone, not just the process holding the lane"

echo "== a build the count stops is reported as stopped, not failed =="
# The build ends only on KILL. Its lane script outlives TERM, then takes the marker it was left
# and gives the lane back, unless it is told to keep it.
cat >"$WORK/lane-script.sh" <<'EOF'
trap : TERM
bash -c 'trap "" TERM; touch "$1/up"; while :; do sleep 1; done' _ "$1" &
wait
wait $!
while [ "$2" = keeps ]; do sleep 1; done
mv "$1/.preempt-$$" "$1/told"
rm "$1/slot-2"
EOF
out=$(py "
import os, pathlib, subprocess, time
from pullman import lanes
for does in ('gives', 'keeps'):
    d = pathlib.Path('$WORK/pool-' + does); d.mkdir(parents=True, exist_ok=True)
    # Detached, so it is no zombie of this process once it ends.
    run = f'bash $WORK/lane-script.sh {d} {does} >/dev/null 2>&1 & echo \$!'
    pid = int(subprocess.run(['sh', '-c', run], capture_output=True, text=True, check=True).stdout)
    while not (d / 'up').exists():
        time.sleep(0.05)
    (d / 'slot-2').write_text(chr(10).join([str(pid), '10', 'a build', '/w', 'b', '4']) + chr(10))
    r = lanes.apply(d, 3, 6, 2, stop_lanes=[2])
    told = (d / 'told').read_text().split(chr(10)) if (d / 'told').exists() else ['']
    print(does, len(r['killed']), r['held'], told[0] == str(os.getpid()), told[1:3], list(d.glob('.p*')))
")
expect "gives 1 [2, 3, 4] True ['the board', 'stopped'] []" "its lane script is told and ends by itself, and its lane is held"
expect "keeps 1 [2, 3, 4] False [] []" "a lane script that keeps its lane is ended too, and no marker stays behind"

echo "== only a build that is in the way can be named for stopping =="
# Lane numbers from the page are checked against the plan, so a request can
# never stop an arbitrary build.
out=$(py "
import pathlib, types
import pullman.actions.common
import pullman.actions.preferences
from pullman import state, actions, lanes
state.adopt(pathlib.Path('$WORK/state2'))
d = pathlib.Path('$WORK/pool4'); d.mkdir(parents=True, exist_ok=True)
import os
def slot(n, label):
    (d / f'slot-{n}').write_text(chr(10).join([str(os.getpid()), '10', label, '/w/tree', 'b', '4']) + chr(10))
slot(1, 'below the cap'); slot(3, 'in the way')
pool = types.SimpleNamespace(total=6, reserve=2, dir=str(d))
# Only lane 3 is in the way. The stub pid is this process, so nothing is killed.
plan = lanes.plan(d, 3, 6, 2)
print('inway', sorted(h['lane'] for h in plan['evict']))
r = actions.preferences._lanes_action({'lanes': 3, 'stop': [1, 9]}, pool)
print('refused', 'nothing to stop' in r.message, 'survives', (lanes.holder(d, 1) or {}).get('label'))
try:
    actions.preferences._lanes_action({'lanes': 99}, pool); print('bounds NO-ERROR')
except actions.common.ActionError as e:
    print('bounds', 'between 2 and 6' in str(e))
")
expect "inway [3]" "only the lane carrying a build above the new cap is in the way"
expect "refused True survives below the cap" \
	"a lane that is not in the way is refused by name, and the build in it is untouched"
expect "bounds True" "a count outside what the pool can offer is refused before anything moves"

echo "== the count is bounded at both ends =="
out=$(py "
import pathlib
from pullman import state, settings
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

echo "== a pool the host keeps is left to the host =="
# The host holds its lock while it runs. A stand-in holds it the same way, and says so in a file.
mkdir -p "$HOME/.config/pullman" "$PULLMAN_STATE_ROOT/.host" "$WORK/hostpool"
printf '[[pools]]\nname = "build"\ndir = "%s"\ntotal = 4\n' "$WORK/hostpool" >"$HOME/.config/pullman/machine.toml"
keeps() {
    py "
import pathlib
from pullman import hosting
from pullman.actions.common import ActionError
from pullman.actions.preferences import _lanes_action
from pullman.config import PoolConfig
print('keeps', hosting.keeps_lanes(pathlib.Path('$WORK/hostpool')), hosting.keeps_lanes(pathlib.Path('$WORK/pool')))
try:
    _lanes_action({'lanes': 3}, PoolConfig(name='build', kind='slots', dir=pathlib.Path('$WORK/hostpool'), total=4))
    print('refused', None)
except ActionError as exc:
    print('refused', exc.status)
"
}
out=$(keeps)
expect "keeps False False" "without a host a board keeps every pool's count itself"
mkfifo "$WORK/host-fifo"
python3 -c "
import fcntl, os, sys
f = open('$PULLMAN_STATE_ROOT/.host/host.lock', 'a+')
fcntl.flock(f, fcntl.LOCK_EX)
open('$WORK/host-up', 'w').close()
sys.stdin.read()
" <"$WORK/host-fifo" &
HOST_PID=$!
exec 9>"$WORK/host-fifo"
for _ in $(seq 600); do [ -e "$WORK/host-up" ] && break; sleep 0.05; done
out=$(keeps)
expect "keeps True False" "while a host runs, a pool machine.toml declares is the host's, and any other stays the board's"
expect "refused 409" "and the board's own lanes dialog refuses it, pointing at the host"
exec 9>&-
wait "$HOST_PID"
out=$(keeps)
expect "keeps False False" "once the host stops, the board keeps the count again"
rm -f "$HOME/.config/pullman/machine.toml"

echo "== the dialog offers exactly the builds the server would take =="
if ! command -v node >/dev/null 2>&1; then
    skip "node is not installed, so the page's JS cannot be driven"
else
    if OUT=$(page_js "$FIXTURES/board-lanes-harness.js" 2>&1); then
        echo "$OUT" | grep '^  ok' | sed 's/^  ok/  ok /'
        pass "the dialog lists the builds in the way, and nothing else"
    else
        fail "lane dialog: $(echo "$OUT" | grep -A2 FAIL | head -6 | tr '\n' ' ')"
    fi
fi

echo "== a lane the board holds is not judged as a build =="
# A hold carries the board's own pid, so its process tree says nothing about a build.
out=$(py "
import time, types, pathlib
from pullman import lanes, snapshot
from pullman.config import PoolConfig
from pullman.model import LaneActivity, Panel
from pullman.providers.slots import SlotPoolProvider

d = pathlib.Path('$WORK/judged'); d.mkdir(parents=True)
lanes.hold(d, 3, 4)
# Aged past the pool's long-hold mark.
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

rows = [{'pid': by_n[3].pid, 'ppid': 1, 'command': 'board', 'exe': 'board', 'cpu': 0.0, 'time': 0.0},
        {'pid': 1, 'ppid': 1, 'command': 'xcodebuild', 'exe': 'xcodebuild', 'cpu': 0.0, 'time': 0.0}]
seen = snapshot.Board._lane_activity(fake, rows, panel, time.time())
print('activity', sorted(seen), [a.wedged for a in seen.values()])
")
expect "flag True False" "a lane carrying the board's hold label is marked held, an ordinary build is not"
expect "activity ['1'] [True]" "so only the build's tree is measured, and the hold can never read as wedged"

finish
