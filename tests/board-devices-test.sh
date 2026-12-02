#!/usr/bin/env bash
# Tests the ops board's device picker (actions/runs.py `list_devices`) and the
# device readers behind it: what each lane offers, what the board's own gate
# accepts, and how adb, dns-sd and devicectl output is read.
#
# Every device tool is a stub, so nothing on the machine is asked. Run standalone:
#
#   bash tests/board-devices-test.sh
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# What the picker offers, asked of the real function.
offered() {
    PYTHONPATH="$BOARD" python3 -c "
import actions.runs
for entry in actions.runs.list_devices()['$1']:
    print(entry['id'])
" 2>/dev/null | sort -u
}

echo "== the page reads its lanes from the board, never from a list of its own =="

# The failure this catches is silent and total: a lookup keyed by a lane that no
# longer exists returns nothing, and nothing is not an error — so naming the
# lanes in the page emptied every device picker the moment the iOS lane became
# two, with no console line and no broken layout to notice.
HTML="$PAGE_SRC"
if grep -nF 'DEVICES.ios' "$HTML" >/dev/null || grep -nF 'DEVICES.android' "$HTML" >/dev/null; then
    fail "the page reaches into DEVICES by a lane name of its own"
else
    pass "device lists are reached by lane, not by a hardcoded key"
fi
if grep -qF 'function deviceLanes()' "$HTML"; then
    pass "the lanes come from what the board answered"
else
    fail "deviceLanes is gone, so the page has gone back to naming lanes itself"
fi

echo "== the board's own gate accepts every iOS target its picker offers =="

# The picker is keyed by lane, and the two iOS lanes together are what the gate
# must cover.
ios_offered=$({ offered ios-device; offered ios-sim; } | sort -u)

gated=$(PYTHONPATH="$BOARD" python3 -c "
import actions.runs
print('\n'.join(sorted(set(actions.runs.LANE_DEVICES['ios-device'] + actions.runs.LANE_DEVICES['ios-sim']))))
" 2>/dev/null)

if [ -z "$ios_offered" ] || [ -z "$gated" ]; then
    fail "could not read both the offers and the gate, so nothing was compared"
else
    ungated=$(comm -23 <(echo "$ios_offered") <(echo "$gated"))
    [ -z "$ungated" ] &&
        pass "every offered iOS target survives the board's own validation" ||
        fail "the picker offers targets the board itself refuses: $(echo "$ungated" | tr '\n' ' ')"
fi

echo "== the Android targets are the operator's own devices =="

android_offered=$(offered android)

# The Android emulators offered are the operator's own AVDs, never the pool's.
# A pool device is headless, sits on a private adb server so it is in nobody's
# device list, and is reclaimed when an agent wants the slot — so offering one
# as something to look at is the specific mistake this guards.
pooled=$(echo "$android_offered" | grep -E '^avd-(patchly-pool|patchly-ci)' || true)
[ -z "$pooled" ] &&
    pass "no pool device is offered as something to look at" ||
    fail "the picker offers pool devices: $(echo "$pooled" | tr '\n' ' ')"

# Every offered id has to be a shape a runner can resolve: an AVD, or an adb
# serial for a physical phone. Anything else is an entry that fails on click.
bad=$(echo "$android_offered" | grep -vE '^avd-.+' | grep -vE '^[A-Za-z0-9._:-]+$' || true)
[ -z "$bad" ] &&
    pass "every Android target is a shape the runner can resolve" ||
    fail "unresolvable Android targets: $(echo "$bad" | tr '\n' ' ')"

echo "== a phone whose wireless name gained a ' (2)' is still offered =="

# Toggling wireless debugging can leave the phone's old mDNS record behind, and
# adb then names it `adb-<serial>-<suffix> (2)._adb-tls-connect._tcp`. Both the
# picker split that at the space and dropped the phone, so it
# vanished from the board until the stale record expired.
ADB_STUB_DIR=$(mktemp -d)
cat >"$ADB_STUB_DIR/adb" <<'STUB'
#!/usr/bin/env bash
if [ "${2:-}" = "-l" ]; then
    printf 'List of devices attached\n'
    printf 'adb-0123456789ab-ajqUCh (2)._adb-tls-connect._tcp device product:test_device model:Test_Phone_A device:test_device transport_id:1\n'
    printf '192.168.1.123:41707    device product:test_device model:Test_Phone_A device:test_device transport_id:3\n'
    printf 'R5CT10XYZ              unauthorized usb:1-1 transport_id:4\n'
else
    printf 'List of devices attached\n'
    printf 'adb-0123456789ab-ajqUCh (2)._adb-tls-connect._tcp\tdevice\n'
    printf '192.168.1.123:41707\tdevice\n'
    printf 'R5CT10XYZ\tunauthorized\n'
fi
STUB
printf '#!/usr/bin/env bash\n' >"$ADB_STUB_DIR/emulator"
chmod +x "$ADB_STUB_DIR/adb" "$ADB_STUB_DIR/emulator"

out=$(PATH="$ADB_STUB_DIR:$PATH" PYTHONPATH="$BOARD" python3 -c "
import actions.runs
print([(d['id'], d['label']) for d in actions.runs.list_devices()['android']])
" 2>&1)
[ "$out" = "[('0123456789ab', 'Test_Phone_A (0123456789ab)')]" ] &&
    pass "the phone is offered once, by its hardware serial, and an unauthorized one is not" ||
    fail "the picker misread a wireless name with a space: $out"

echo
echo "== the desktop app has a Mac lane of its own, beside the iPhone app's =="

# The desktop app is a different build from the iPhone app running on this Mac,
# so it is a fourth lane. Its one target is this Mac.
mac_offered=$(offered mac)
if [ "$mac_offered" = "desktop" ]; then
    pass "the Mac lane offers this Mac's desktop app"
else
    fail "the Mac lane offers [$mac_offered]"
fi

out=$(PYTHONPATH="$BOARD" python3 -c "
import actions.common, actions.runs
from pathlib import Path
lanes = actions.runs.list_devices()
ids = [d['id'] for lane in lanes.values() for d in lane]
print('unique', len(ids) == len(set(ids)))
print('platform', actions.runs.LANE_PLATFORM['mac'])
for device in ('desktop', 'mac', 'phone'):
    try:
        actions.runs.start_run(None, Path('.'), Path('.'), {'platform': 'mac', 'ref': 'dev', 'device': device})
    except actions.common.ActionError as exc:
        print(device, 'no runner' if 'no runner' in str(exc) else str(exc))
" 2>&1)
grep -qxF "unique True" <<<"$out" &&
    pass "no target id is offered by two lanes, so a pick always finds its own lane" ||
    fail "a target id is offered by more than one lane: $out"
grep -qxF "platform mac" <<<"$out" &&
    pass "the Mac lane runs the runner's mac platform" ||
    fail "the Mac lane is not wired to the mac platform: $out"
grep -qxF "desktop no runner" <<<"$out" &&
    pass "the board's own gate lets a desktop run through" ||
    fail "the board refuses a desktop run on the Mac lane: $out"
grep -qxF "mac the mac lane runs on desktop, not mac" <<<"$out" &&
    grep -qxF "phone the mac lane runs on desktop, not phone" <<<"$out" &&
    pass "and refuses the iPhone app's targets on it" ||
    fail "the Mac lane accepts a target that is not the desktop app: $out"

echo
# Pairing by QR code: the board draws a code, waits for the phone that scans it
# to advertise itself, resolves it and runs `adb pair`. Driven end to end against
# stand-in `dns-sd`, `adb` and `qrencode`, so no phone and no network are needed.
PAIR_DIR=$(mktemp -d)
cat >"$PAIR_DIR/dns-sd" <<'STUB'
#!/bin/bash
# -B prints its header, a stranger's service, then ours by the name in the env;
# -L resolves it to this machine. Each then idles, as the real one never exits.
case "$1" in
    -B) printf 'Browsing for _adb-tls-pairing._tcp\nDATE: ---\nTimestamp     A/R    Flags  if Domain               Service Type         Instance Name\n'
        printf '13:00:00.001  Add        3  14 local.               _adb-tls-pairing._tcp. someone-else\n'
        sleep "${PAIR_STUB_DELAY:-0.3}"
        # The test writes the name once `start` returns, which under load lands
        # after the delay above, and a blank name never pairs.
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
import time, adbpair, actions.runs
actions.runs.adb_binary = lambda: '$PAIR_DIR/adb'
adbpair.WAIT_SECONDS = float('${PAIR_WAIT:-5}')
p = adbpair.start()
open('$PAIR_DIR/name', 'w').write(p.name)
print('svg', p.svg.startswith('<svg'), 'WIFI:T:ADB;S:' + p.name + ';P:' + p.password + ';;' == adbpair.qr_payload(p.name, p.password))
for _ in range(100):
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
import adbpair
print(adbpair.instance_of('13:00:01.002  Rmv        0  14 local.  _adb-tls-pairing._tcp. gone'))
print(adbpair.reached_at('x can be reached at Android.local.:38723 (interface 14)'))")
[ "$out" = $'None\n(\'Android.local\', 38723)' ] \
    && pass "a service going away is not a phone arriving, and a resolved name loses its trailing dot" \
    || fail "dns-sd lines misread: $out"
rm -rf "$PAIR_DIR"

# The iPhone is the one iOS target that can be away, so the board reads
# `devicectl` before a phone run.
out=$(PYTHONPATH="$BOARD" python3 - <<'PY'
import actions.runs
rows = [
    "Name                     Hostname                                 Identifier                             State         Model",
    "Someone Else             Someone.coredevice.local                 0E553D27-5011-5FA8-9DED-FCF8D18250C5   unavailable   iPhone 14 (iPhone14,7)",
    "None                     None.coredevice.local                    182828B6-4FE0-59E7-BD2E-89C64C2A769C   connected     iPhone 15 Pro (iPhone16,1)",
]
listing = "\n".join(rows)
print("connected", actions.runs.iphone_available(listing))
print("paired", actions.runs.iphone_available(listing.replace("connected  ", "available (paired)")))
print("away", actions.runs.iphone_available(listing.replace("connected    ", "unavailable  ")))
print("absent", actions.runs.iphone_available("\n".join(rows[:2])))
PY
)
[ "$out" = $'connected True\npaired True\naway False\nabsent False' ] \
    && pass "the iPhone reads available when devicectl lists it usable, and not when it is away or missing" \
    || fail "the iPhone's availability is misread: $out"

finish
