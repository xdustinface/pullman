#!/usr/bin/env bash
# Tests the board's app-run lanes (`[appruns.lanes.<id>]`) and the device
# readers behind them: what each lane offers and accepts, the runner's
# `devices --json` contract, and how adb, dns-sd and devicectl output is read.
# Every device tool is a stub.
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

WORK=$(mktemp -d)
mkdir -p "$WORK/repo/scripts" "$WORK/bin"
# Config paths resolve to the real path, which on macOS is under /private.
REPO=$(cd "$WORK/repo" && pwd -P)
OUT=""
expect() {
    if printf '%s\n' "$OUT" | contains -xF -- "$1"; then pass "$2"; else fail "$2 (wanted '$1' in: $(printf '%s' "$OUT" | tr '\n' '|'))"; fi
}

# Every stub logs its calls, so an unconfigured lane can be shown never to run one.
cat >"$WORK/bin/adb" <<'STUB'
#!/usr/bin/env bash
echo "adb $*" >>"$TOOL_LOG"
printf 'List of devices attached\n'
printf 'adb-0123456789ab-ajqUCh (2)._adb-tls-connect._tcp device product:test_device model:Test_Phone_A device:test_device transport_id:1\n'
printf '192.0.2.123:41707    device product:test_device model:Test_Phone_A device:test_device transport_id:3\n'
printf 'R5CT10XYZ              unauthorized usb:1-1 transport_id:4\n'
printf 'emulator-5554          device product:sdk model:sdk device:emu transport_id:5\n'
STUB
cat >"$WORK/bin/emulator" <<'STUB'
#!/usr/bin/env bash
echo "emulator $*" >>"$TOOL_LOG"
printf 'Pixel_9\nrocket-pool-1\nrocket-ci-2\n'
STUB
cat >"$WORK/bin/xcrun" <<'STUB'
#!/usr/bin/env bash
echo "xcrun $*" >>"$TOOL_LOG"
printf 'Name          Hostname                    Identifier   State         Model\n'
printf 'Test iPhone   Test-iPhone.coredevice.local  ABC          %s     iPhone 15 Pro\n' "${PHONE_STATE:-connected}"
STUB
chmod +x "$WORK/bin/adb" "$WORK/bin/emulator" "$WORK/bin/xcrun"
export TOOL_LOG="$WORK/tools.log"

# Runs <python> with `load(toml)` parsing a config for the throwaway checkout,
# and the stub tools first on PATH.
py() {
    PATH="$WORK/bin:$PATH" PYTHONPATH="$BOARD" python3 - "$WORK" "$FIXTURES" 2>&1 <<PY
import json, pathlib, sys
from pullman import config, features, state
import pullman.actions.common
import pullman.actions.runs
from pullman import actions
work = pathlib.Path(sys.argv[1])
fixtures = pathlib.Path(sys.argv[2])
state.adopt(work / "state")
repo = work / "repo"
def load(text):
    path = repo / ".pullman.toml"
    path.write_text(text)
    return config.load(str(path))
def ids(cfg):
    return {lane: [d["id"] for d in found] for lane, found in actions.runs.list_devices(cfg.appruns, repo)["devices"].items()}
def refused(cfg, payload):
    try:
        actions.runs.start_run(cfg.appruns, repo, payload)
        return "accepted"
    except actions.common.ActionError as exc:
        return str(exc)
$1
PY
}

section "the page reads its lanes from the board, never from a list of its own"

# The page names no lane itself: a lookup by a lane that does not exist silently
# returns nothing.
HTML="$PAGE_SRC"
if grep -nE 'DEVICES\.(ios|android|mac)|DEVICES\["(ios|android|mac)' "$HTML" >/dev/null ||
    grep -nE '"ios-device"|"ios-sim"|"android"|=== "mac"' "$PKG"/web/js/prview.js "$PKG"/web/js/runner.js >/dev/null; then
    fail "the page reaches into DEVICES, or picks a lane, by a name of its own"
else
    pass "device lists are reached by lane, and no lane is named in the page"
fi
if grep -qF 'function deviceLanes()' "$HTML" && grep -qF 'STATE.appRunLanes' "$HTML"; then
    pass "the lanes come from what the board answered"
else
    fail "deviceLanes or appRunLanes is gone, so the page names lanes itself"
fi

section "a full config's lanes come from it"

: >"$TOOL_LOG"
OUT=$(py '
full = config.load(str(fixtures / "full-board.toml"), cwd=repo)
print("lanes", list(full.appruns.lane_ids))
found = actions.runs.list_devices(full.appruns, repo)
for lane, devices in found["devices"].items():
    print(lane, [(d["id"], d["name"], d["state"], d["virtual"]) for d in devices])
print("errors", found["errors"])
print("platforms", [l.platform for l in full.appruns.lanes])
print("pair", features.of(full)["app_pair"])
for lane, device in (("mac", "desktop"), ("mac", "phone"), ("ios-device", "latest"), ("ios-sim", "ios15"), ("android", "avd-Pixel_9"), ("android", "bad/serial")):
    print("run", lane, device, refused(full, {"platform": lane, "ref": "dev", "device": device}))
print("run nolane", refused(full, {"platform": "desktop", "ref": "dev"}))
')
expect "lanes ['ios-device', 'mac', 'ios-sim', 'android']" "the four lanes come from config, in order"
expect "ios-device [('phone', 'iPhone (Test iPhone)', 'available', False)]" \
    "the iPhone lane offers the phone, and reads it available from devicectl by its configured name"
expect "mac [('desktop', 'This Mac · Desktop app', 'available', False)]" "the Mac lane offers this Mac's desktop app"
expect "ios-sim [('latest', 'iPhone · newest iOS · simulator', 'available', True), ('ipad', 'iPad · iOS 26 · simulator', 'available', True), ('se', 'iPhone SE · iOS 26 · simulator', 'available', True), ('ios18', 'iPhone Xs · iOS 18 · simulator', 'available', True), ('ios17', 'iPhone · iOS 17 · simulator', 'available', True), ('ios16', 'iPhone Xs · iOS 16 · simulator', 'available', True), ('ios15', 'iPhone 7 · iOS 15 · simulator', 'available', True)]" \
    "the simulator lane offers the seven pinned profiles"
expect "android [('avd-Pixel_9', 'Pixel_9 · emulator', 'available', True), ('0123456789ab', 'Test_Phone_A (0123456789ab)', 'available', False)]" \
    "the Android lane offers the operator's AVD and the wireless phone once, by its hardware serial, and hides the pool's AVDs"
expect "errors {}" "and no lane reports a fault"
expect "platforms ['ios', 'mac', 'ios', 'android']" "each lane tells the runner its own platform, two lanes sharing ios"
expect "pair True" "and the Android lane offers pairing"
expect "run mac desktop the runner script $FIXTURES/scripts/app-run.sh does not exist" \
    "the board's own gate lets a desktop run through to the runner"
expect "run mac phone the mac lane runs on desktop, not phone" "and refuses the iPhone app's targets on the Mac lane"
expect "run ios-device latest the ios-device lane runs on phone, not latest" \
    "the phone lane refuses a simulator, so its status never lands in the other lane's files"
expect "run ios-sim ios15 the runner script $FIXTURES/scripts/app-run.sh does not exist" "a pinned simulator is accepted on its own lane"
expect "run android avd-Pixel_9 the runner script $FIXTURES/scripts/app-run.sh does not exist" "a live lane takes any device of the right shape"
expect "run android bad/serial a device id is 1 to 64 letters, digits or . _ : -" "and refuses one that is not"
expect "run nolane platform must be one of ios-device, mac, ios-sim, android" "a lane the config does not name is refused"

OUT=$(PHONE_STATE=unavailable py '
full = config.load(str(fixtures / "full-board.toml"), cwd=repo)
print("away", actions.runs.list_devices(full.appruns, repo)["devices"]["ios-device"][0]["state"])
')
expect "away unavailable" "a phone devicectl lists as unavailable reads unavailable"

section "an unconfigured lane is never scanned"

: >"$TOOL_LOG"
OUT=$(py '
cfg = load("name = \"rocket\"\n[appruns]\n[appruns.lanes.web]\nlabel = \"Browser\"\ndevices = [{ id = \"chrome\" }]\n")
print("only", ids(cfg))
print("features", features.of(cfg)["appruns"], features.of(cfg)["app_run"], features.of(cfg)["app_pair"])
bare = load("name = \"rocket\"\n")
print("bare", bare.appruns, features.of(bare)["appruns"])
from pullman import snapshot
board = snapshot.Board(bare)
print("snapshot lanes", board.snapshot(blocking=True)["appRunLanes"])
board.close()
board = snapshot.Board(cfg)
print("snapshot lane", [(l["id"], l["label"], l["platform"], l["pair"]) for l in board.snapshot(blocking=True)["appRunLanes"]])
board.close()
')
expect "only {'web': ['chrome']}" "a board with one listed lane offers that lane and nothing else"
expect "features True False False" "an app-run section without a runner is read-only and offers no pairing"
expect "bare None False" "a board without [appruns] has no lanes at all"
expect "snapshot lanes []" "and its snapshot sends none"
expect "snapshot lane [('web', 'Browser', 'web', False)]" "a configured lane reaches the page with its label and platform"
if [ -s "$TOOL_LOG" ]; then
    fail "a lane that names no tool still ran one: $(tr '\n' ' ' <"$TOOL_LOG")"
else
    pass "no adb, emulator or devicectl is run for a lane that does not ask for one"
fi

section "the runner's devices --json contract"

cat >"$WORK/repo/scripts/run-app.sh" <<'STUB'
#!/usr/bin/env bash
if [ "${1:-}" = devices ]; then
    echo "runner $* lane=${PULLMAN_RUN_LANE:-} dir=${PULLMAN_RUN_DIR:-}" >>"$TOOL_LOG"
    case "${RUNNER_MODE:-ok}" in
    ok) cat <<'JSON'
[{"id": "R5CT", "name": "Pixel 8", "platform": "android", "state": "available"},
 {"id": "Pixel_9", "name": "Pixel 9 emulator", "platform": "android", "virtual": true, "state": "booting"},
 {"id": "chrome", "platform": "web"},
 {"id": "tab-1", "name": "Tablet", "platform": "android", "lane": "tablet", "state": "unavailable"},
 {"id": "stray", "platform": "android", "lane": "nowhere"}]
JSON
        ;;
    text) echo "this is not json" ;;
    object) echo '{"devices": []}' ;;
    badid) echo '[{"id": "a b"}]' ;;
    badtype) echo '[{"id": "x", "virtual": "yes"}]' ;;
    fail) echo "no device tool here" >&2; exit 3 ;;
    slow) sleep 5; echo '[]' ;;
    esac
    exit 0
fi
[ "${RUNNER_MODE:-ok}" != late ] || sleep 30
printf '%s\n' "$*" "lane=${PULLMAN_RUN_LANE:-}" "dir=${PULLMAN_RUN_DIR:-}" \
    "home=${PULLMAN_RUN_HOME:-}" "attached=${PULLMAN_RUN_LOG_ATTACHED:-}" >"$RUN_RECORD.tmp"
mv "$RUN_RECORD.tmp" "$RUN_RECORD"
STUB
cat >"$WORK/runner.toml" <<'TOML'
name = "rocket"
[appruns]
runner = "scripts/run-app.sh"
dir = "runs"
[appruns.lanes.phone]
platform = "android"
[appruns.lanes.tablet]
platform = "android"
[appruns.lanes.web]
label = "Browser"
TOML

: >"$TOOL_LOG"
OUT=$(py '
cfg = load((work / "runner.toml").read_text())
print("sources", [l.source for l in cfg.appruns.lanes])
found = actions.runs.list_devices(cfg.appruns, repo)
for lane, devices in found["devices"].items():
    print(lane, [(d["id"], d["name"], d["platform"], d["state"], d["virtual"]) for d in devices])
print("errors", found["errors"])
')
expect "sources ['runner', 'runner', 'runner']" "a lane with a runner and no listed devices asks the runner"
expect "phone [('R5CT', 'Pixel 8', 'android', 'available', False), ('Pixel_9', 'Pixel 9 emulator', 'android', 'unknown', True)]" \
    "a device naming no lane goes to the lanes of its platform, and a state outside the contract reads unknown"
expect "tablet [('R5CT', 'Pixel 8', 'android', 'available', False), ('Pixel_9', 'Pixel 9 emulator', 'android', 'unknown', True), ('tab-1', 'Tablet', 'android', 'unavailable', False)]" \
    "a device naming its lane goes there alone, beside the platform's shared ones"
expect "web [('chrome', 'chrome', 'web', 'unknown', False)]" "a device with no name is named by its id, with its state unknown"
expect "errors {}" "a valid answer is no fault"
[ "$(grep -c '^runner devices --json' "$TOOL_LOG")" = 1 ] &&
    pass "the runner is asked once for every lane reading from it" ||
    fail "the runner was asked $(grep -c '^runner' "$TOOL_LOG") times: $(tr '\n' ' ' <"$TOOL_LOG")"
grep -q "^runner devices --json lane= dir=$REPO/runs$" "$TOOL_LOG" &&
    pass "and is told the run directory, with no lane, since the question is for all of them" ||
    fail "the runner's devices call got the wrong env: $(tr '\n' ' ' <"$TOOL_LOG")"
if grep -qE '^(adb|emulator|xcrun) ' "$TOOL_LOG"; then
    fail "a runner-only board ran a built-in device tool: $(tr '\n' ' ' <"$TOOL_LOG")"
else
    pass "a board whose lanes read the runner never runs adb, emulator or devicectl"
fi

for mode in text object badid badtype fail slow; do
    OUT=$(RUNNER_MODE=$mode py '
actions.runs.RUNNER_DEVICES_TIMEOUT = 1.0
cfg = load((work / "runner.toml").read_text())
found = actions.runs.list_devices(cfg.appruns, repo)
print("devices", found["devices"])
print("same", len(set(found["errors"].values())), sorted(found["errors"]))
print("error", found["errors"].get("phone"))
')
    expect "devices {'phone': [], 'tablet': [], 'web': []}" "a $mode answer offers no device"
    expect "same 1 ['phone', 'tablet', 'web']" "and every lane reading the runner says why"
    case $mode in
    text) want="the runner's device list is not JSON" ;;
    object) want="the runner's device list is not a JSON array" ;;
    badid) want="device #1 has no usable id" ;;
    badtype) want="device #1 virtual is not true or false" ;;
    fail) want="the runner's devices --json exited 3: no device tool here" ;;
    slow) want="the runner took longer than 1s to list its devices" ;;
    esac
    if printf '%s\n' "$OUT" | grep -q "^error $want"; then pass "a $mode answer reads: $want"; else fail "a $mode answer reads: $OUT"; fi
done

section "a run tells the runner its lane, platform and where to write"

OUT=$(RUN_RECORD="$WORK/run-record" py '
import os, time
cfg = load((work / "runner.toml").read_text())
result = actions.runs.start_run(cfg.appruns, repo, {"platform": "tablet", "ref": "feat/x", "device": "tab-1"})
print("started", result.ok, result.message)
for _ in range(100):
    if (work / "run-record").exists():
        break
    time.sleep(0.05)
print("\n".join("rec " + line for line in (work / "run-record").read_text().splitlines()))
print("log", (repo / "runs" / "run-tablet.log").exists())
print("staged", pathlib.Path(result.command[0]).parent.name.startswith("pullman-run-"))
')
expect "started True started feat/x on tablet" "a run starts detached and names the lane it runs on"
expect "rec --platform android --ref feat/x --device tab-1" "the runner is told the lane's platform, the ref and the device"
expect "rec lane=tablet" "and the lane, since two lanes share android"
expect "rec dir=$REPO/runs" "and where the run directory is"
expect "rec home=$REPO/scripts" "and where it really lives, since it runs from a copy"
expect "rec attached=1" "and that its output is already the run's log"
expect "log True" "its output goes to the lane's own log"
expect "staged True" "from a copy staged under a neutral name"

OUT=$(RUN_RECORD="$WORK/late-record" py '
import os
cfg = load((work / "runner.toml").read_text())
def start(mode, lane):
    os.environ["RUNNER_MODE"] = mode
    actions.runs.start_run(cfg.appruns, repo, {"platform": lane, "ref": "feat/x"})
def running():
    return [b["pid"] for b in actions.common.running_builds()]
start("late", "phone")
start("late", "tablet")
phone, tablet = running()
print("recorded", (repo / "runs" / "run-tablet").exists())
start("ok", "tablet")
left = running()
print("ended", tablet not in left, phone in left)
actions.common.stop_group(phone)
')
expect "recorded False" "a runner can be slow to write its status file"
expect "ended True True" "and a second start on its lane still ends it, and leaves the other lanes alone"

section "[appruns] config"

OUT=$(py '
cfg = load("name = \"rocket\"\n[appruns]\n[appruns.lanes.web]\n")
import tempfile
print("default dir", cfg.appruns.dir.relative_to(pathlib.Path(tempfile.gettempdir())).as_posix().split("/", 1)[1])
lane = cfg.appruns.lanes[0]
print("defaults", lane.label, lane.platform, lane.source, lane.devices, lane.default, lane.pair)
for name, body in (
    ("old keys", "platforms = [\"ios\"]\n[appruns.labels]\nios = \"iPhone\"\n"),
    ("no lanes", ""),
    ("bad id", "[appruns.lanes.Web]\n"),
    ("pair", "[appruns.lanes.web]\npair = true\n"),
    ("hide", "runner = \"run.sh\"\n[appruns.lanes.web]\nhide_avd_prefixes = [\"x\"]\n"),
    ("no runner", "[appruns.lanes.web]\nsource = \"runner\"\n"),
    ("source", "[appruns.lanes.web]\nsource = \"bluetooth\"\n"),
    ("defaults", "[appruns.lanes.a]\ndefault = true\n[appruns.lanes.b]\ndefault = true\n"),
    ("device id", "[appruns.lanes.web]\ndevices = [{ id = \"a b\" }]\n"),
    ("device twice", "[appruns.lanes.web]\ndevices = [{ id = \"a\" }, { id = \"a\" }]\n"),
):
    try:
        load("name = \"rocket\"\n[appruns]\n" + body)
        print("accepted", name)
    except config.ConfigError as exc:
        print("refused", name, "|", str(exc))
')
expect "default dir rocket/app-runs" "with no dir, runs are recorded in the board's own private temp directory"
expect "defaults web web None () False False" "a lane defaults its label and platform to its id, and reads no device source"
expect "refused old keys | [appruns] platforms, labels moved into [appruns.lanes.<id>], one table per lane with its label, platform, devices and preferred device" \
    "the old platforms and labels keys are refused, naming where they moved"
expect "refused no lanes | [appruns] needs at least one lane, as [appruns.lanes.<id>]" "an app-run section names at least one lane"
expect "refused bad id | [appruns.lanes.Web]: a lane id is lowercase letters, digits and hyphens" "a lane id is safe in a file name"
expect "refused pair | [appruns.lanes.web] pair and hide_avd_prefixes need source = \"adb\"" "only an adb lane pairs phones"
expect "refused hide | [appruns.lanes.web] pair and hide_avd_prefixes need source = \"adb\"" "or hides AVDs"
expect "refused no runner | [appruns.lanes.web] reads its devices from the runner, but [appruns] has no runner" \
    "a lane cannot ask a runner that is not configured"
expect "refused source | [appruns.lanes.web] source must be one of runner, adb" "a source the board does not know is refused"
expect "refused defaults | [appruns] only one lane can be the default" "only one lane is the default"
expect "refused device id | [appruns.lanes.web] devices #1 (a b) id must be 1 to 64 letters, digits or . _ : -" \
    "a listed device's id must be one a runner can be handed"
expect "refused device twice | [appruns.lanes.web] devices names two devices the same" "a lane lists a device once"

# Pairing by QR code, end to end against stand-in `dns-sd`, `adb` and `qrencode`.
PAIR_DIR=$(mktemp -d)
cat >"$PAIR_DIR/dns-sd" <<'STUB'
#!/bin/bash
# -B prints its header, a stranger's service, then ours by the name in the env;
# -L resolves it to this machine. Each then idles, as the real one never exits.
case "$1" in
    -B) printf 'Browsing for _adb-tls-pairing._tcp\nDATE: ---\nTimestamp     A/R    Flags  if Domain               Service Type         Instance Name\n'
        printf '13:00:00.001  Add        3  14 local.               _adb-tls-pairing._tcp. someone-else\n'
        sleep "${PAIR_STUB_DELAY:-0.3}"
        # Waits for the name, which the test writes once `start` returns.
        for _ in $(seq 100); do [ -s "$PAIR_STUB_NAME" ] && break; sleep 0.05; done
        printf '13:00:01.002  Add        2  14 local.               _adb-tls-pairing._tcp. %s\n' "$(cat "$PAIR_STUB_NAME")" ;;
    -L) printf 'Lookup %s\n13:00:01.100  %s._adb-tls-pairing._tcp.local. can be reached at localhost.:37099 (interface 14)\n' "$2" "$2" ;;
esac
sleep 30
STUB
cat >"$PAIR_DIR/adb" <<'STUB'
#!/bin/bash
echo "$*" >>"$PAIR_STUB_LOG"
[ "$1" = pair ] && { [ -n "${PAIR_STUB_NO_ROUTE:-}" ] && { echo "error: failed to connect to $2: No route to host"; exit 1; }; echo "Successfully paired to $2 [guid=adb-x]"; }
exit 0
STUB
cat >"$PAIR_DIR/qrencode" <<'STUB'
#!/bin/bash
printf '<?xml version="1.0"?>\n<svg xmlns="http://www.w3.org/2000/svg"><rect/></svg>\n'
STUB
chmod +x "$PAIR_DIR"/*
pair_run() {
    PATH="$PAIR_DIR:$PATH" PAIR_STUB_NAME="$PAIR_DIR/name" PAIR_STUB_LOG="$PAIR_DIR/adb.log" \
        PYTHONPATH="$BOARD" python3 -c "
import time
import pullman.actions.runs
from pullman import adbpair, actions
actions.runs.adb_binary = lambda: '$PAIR_DIR/adb'
adbpair.WAIT_SECONDS = float('${PAIR_WAIT:-60}')
p = adbpair.start()
open('$PAIR_DIR/name', 'w').write(p.name)
print('svg', p.svg.startswith('<svg'), 'WIFI:T:ADB;S:' + p.name + ';P:' + p.password + ';;' == adbpair.qr_payload(p.name, p.password))
for _ in range(700):
    v = adbpair.status(p.id)
    if v['state'] not in ('waiting', 'pairing'):
        break
    time.sleep(0.1)
print('state', v['state'])
print('message', v['message'])
print('pw', p.password)
"
}
: >"$PAIR_DIR/name"
out=$(pair_run 2>&1)
grep -qx 'svg True True' <<<"$out" \
    && pass "the code is an SVG carrying the service name and password the phone needs" \
    || fail "the pairing code is not what the phone reads: $out"
grep -qx 'state paired' <<<"$out" \
    && pass "a phone that scans the code is found by its name, resolved and paired" \
    || fail "a scanned code did not pair: $out"
pw=$(sed -n 's/^pw //p' <<<"$out")
grep -qx "pair 127.0.0.1:37099 $pw" "$PAIR_DIR/adb.log" \
    && pass "and \`adb pair\` is given the resolved address and the code's password" \
    || fail "adb pair got the wrong arguments: $(cat "$PAIR_DIR/adb.log")"
out=$(PAIR_STUB_NO_ROUTE=1 pair_run 2>&1)
grep -q 'message The adb server cannot reach the phone' <<<"$out" \
    && pass "an adb server macOS keeps off the network is explained, not relayed" \
    || fail "No route to host was not explained: $out"
out=$(PAIR_STUB_DELAY=3 PAIR_WAIT=1 pair_run 2>&1)
grep -qx 'state expired' <<<"$out" \
    && pass "a code nobody scans expires rather than waiting forever" \
    || fail "an unscanned code did not expire: $out"
out=$(PYTHONPATH="$BOARD" python3 -c "
from pullman import adbpair
print(adbpair.instance_of('13:00:01.002  Rmv        0  14 local.  _adb-tls-pairing._tcp. gone'))
print(adbpair.reached_at('x can be reached at Android.local.:38723 (interface 14)'))")
[ "$out" = $'None\n(\'Android.local\', 38723)' ] \
    && pass "a service going away is not a phone arriving, and a resolved name loses its trailing dot" \
    || fail "dns-sd lines misread: $out"
rm -rf "$PAIR_DIR"

section "devicectl is read by the device's whole name"

OUT=$(py '
rows = [
    "Name                     Hostname                                 Identifier                             State         Model",
    "Someone Else             Someone.coredevice.local                 0E553D27-5011-5FA8-9DED-FCF8D18250C5   unavailable   iPhone 14 (iPhone14,7)",
    "Test iPhone              Test-iPhone.coredevice.local             182828B6-4FE0-59E7-BD2E-89C64C2A769C   connected     iPhone 15 Pro (iPhone16,1)",
]
listing = "\n".join(rows)
ok = actions.runs.devicectl_available
print("connected", ok(listing, "Test iPhone"))
print("paired", ok(listing.replace("connected  ", "available (paired)"), "Test iPhone"))
print("away", ok(listing.replace("connected    ", "unavailable  "), "Test iPhone"))
print("absent", ok("\n".join(rows[:2]), "Test iPhone"))
print("prefix", ok(listing, "Test"))
')
expect "connected True" "a phone devicectl lists as connected is available"
expect "paired True" "and so is one listed as available (paired)"
expect "away False" "one listed unavailable is not"
expect "absent False" "nor one devicectl does not list"
expect "prefix False" "and a name that only starts another device's names nothing"

rm -rf "$WORK"
finish
