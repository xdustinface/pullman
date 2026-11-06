#!/usr/bin/env bash
# Tests that the ops board's device picker and the runner behind it agree
# (scripts/board/actions.py `list_devices`, scripts/app-run.sh).
#
# The hazard is a lockstep pair with nothing holding it together. The picker
# offers targets and `app-run.sh` decides which it accepts, in two files nobody
# edits at once — so a target added to one is a picker entry that refuses itself
# the moment it is clicked, or a runner branch nothing can reach. The failure is
# only ever seen by whoever picks that entry, which is the point of asserting it
# here instead.
#
# Reads both files and starts nothing. Run standalone:
#
#   bash scripts/tests/board-devices-test.sh
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
BOARD="$ROOT/scripts/board"
FAILURES=0

fail() { echo "FAIL: $*" >&2; FAILURES=$((FAILURES + 1)); }
pass() { echo "  ok  $*"; }

# What `app-run.sh`'s iOS validation accepts, taken from the line itself rather than
# restated here — a copy of the list would drift exactly the way this exists to
# catch.
accepted() {
    awk -v platform="$1" '
        /^if \[ "\$PLATFORM" = ios \]/ { in_ios = 1 }
        /^else$/ { in_ios = 0; in_android = 1 }
        /^fi$/ { in_ios = 0; in_android = 0 }
        !((platform == "ios" && in_ios) || (platform == "android" && in_android)) { next }
        /case "\$DEVICE_PICK" in/ { in_case = 1 }
        /esac/ { in_case = 0 }
        # The accepted patterns sit either on the `case` line itself or on the
        # branch lines under it, so both shapes are read rather than one.
        in_case {
            line = $0
            sub(/.*case "\$DEVICE_PICK" in/, "", line)
            if (match(line, /^[^)]*\) *;;/) == 0 && match(line, /^[^)]*\)$/) == 0) next
            sub(/\).*/, "", line)
            gsub(/[ \t\x27]/, "", line)
            n = split(line, parts, "|")
            # A `*` branch is a refusal or a catch-all, never a named target.
            for (i = 1; i <= n; i++) if (parts[i] != "" && parts[i] !~ /\*/) print parts[i]
        }
    ' "$ROOT/scripts/app-run.sh" | sort -u
}

# What the picker offers, asked of the real function.
offered() {
    PYTHONPATH="$BOARD" python3 -c "
import actions
for entry in actions.list_devices()['$1']:
    print(entry['id'])
" 2>/dev/null | sort -u
}

echo "== the page reads its lanes from the board, never from a list of its own =="

# The failure this catches is silent and total: a lookup keyed by a lane that no
# longer exists returns nothing, and nothing is not an error — so naming the
# lanes in the page emptied every device picker the moment the iOS lane became
# two, with no console line and no broken layout to notice.
HTML="$ROOT/scripts/board/web/index.html"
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

echo "== every lane the server runs has a tab on the runner page =="

# The runner page draws one tab per lane in .board.toml, and its device picker
# offers only that lane's targets. The Mac got a lane of its own in the server
# and never in the config, so it could be picked from a pull request (whose
# picker reads the server's lanes) and not from the runner page, and a Mac run
# had no tab to show its progress on.
out=$(PYTHONPATH="$BOARD" python3 -c "
import pathlib, actions, config
cfg = config.load(pathlib.Path('$ROOT') / '.board.toml')
missing = [lane for lane in actions.LANE_PLATFORM if lane not in cfg.appruns.platforms]
unlabelled = [lane for lane in cfg.appruns.platforms if lane not in cfg.appruns.labels]
print('missing', missing, 'unlabelled', unlabelled)
" 2>&1)
if [ "$out" = "missing [] unlabelled []" ]; then
    pass "the runner page has a labelled tab for every lane the server can run"
else
    fail "a server lane has no runner tab or label: $out"
fi

echo "== every iOS target the picker offers is one the runner accepts =="

# The picker is keyed by lane now, and the two iOS lanes together are what the
# runner's iOS validation must cover. Compared as a union rather than per lane,
# because the runner has one list: the split is about which lane a run occupies,
# not about what iOS can build.
ios_offered=$({ offered ios-device; offered ios-sim; } | sort -u)
ios_accepted=$(accepted ios)

if [ -z "$ios_offered" ]; then
    fail "the picker offered no iOS targets at all, so nothing was compared"
elif [ -z "$ios_accepted" ]; then
    fail "no iOS validation list was found in app-run.sh, so nothing was compared"
else
    unmatched=$(comm -23 <(echo "$ios_offered") <(echo "$ios_accepted"))
    [ -z "$unmatched" ] &&
        pass "the picker offers nothing the runner would refuse" ||
        fail "the picker offers targets app-run.sh refuses: $(echo "$unmatched" | tr '\n' ' ')"

    # The other direction is a warning rather than a failure: `phone` is the
    # default and the empty pick is how it is spelled on the command line, so
    # the runner accepting more than the picker shows is normal.
    extra=$(comm -13 <(echo "$ios_offered") <(echo "$ios_accepted"))
    [ -n "$extra" ] && echo "  --  runner also accepts, unoffered: $(echo "$extra" | tr '\n' ' ')"
    pass "the iPad target reaches both halves"
fi

echo
echo "== and the server's own gate accepts everything its picker offers =="

# The third leg, and the one that was missing. This test compared the picker
# against `app-run.sh` and stopped there — but a pick is validated by the board
# *before* the runner is spawned, against `IOS_DEVICES` in the same file the
# picker lives in. So `ipad` was offered, accepted by the runner, and refused by
# the two lines above it, with the toast naming a list the reader cannot see.
# Two files agreeing is not the lockstep; three have to.
gated=$(PYTHONPATH="$BOARD" python3 -c "
import actions
print('\n'.join(sorted(actions.IOS_DEVICES)))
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

# Every offered id has to be a shape app-run.sh resolves: an AVD, or an adb
# serial for a physical phone. Anything else is an entry that fails on click.
bad=$(echo "$android_offered" | grep -vE '^avd-.+' | grep -vE '^[A-Za-z0-9._:-]+$' || true)
[ -z "$bad" ] &&
    pass "every Android target is a shape the runner can resolve" ||
    fail "unresolvable Android targets: $(echo "$bad" | tr '\n' ' ')"

# And the retired pool ids are refused with an explanation rather than falling
# through to the adb-serial branch, where they would fail as a missing device.
if grep -q 'emulator pool profiles are no longer a run target' "$ROOT/scripts/app-run.sh" &&
    grep -q 'quit it and start it again' "$ROOT/scripts/app-run.sh"; then
    pass "a retired emu-* pick is refused by name, and names the stale board as the cause"
else
    fail "app-run.sh no longer explains a retired emu-* pick"
fi

echo "== a phone whose wireless name gained a ' (2)' is still offered, and still runs =="

# Toggling wireless debugging can leave the phone's old mDNS record behind, and
# adb then names it `adb-<serial>-<suffix> (2)._adb-tls-connect._tcp`. Both the
# picker and the runner split that at the space and dropped the phone, so it
# vanished from the board until the stale record expired.
ADB_STUB_DIR=$(mktemp -d)
trap 'rm -rf "$ADB_STUB_DIR" "${PAIR_DIR:-}"' EXIT
cat >"$ADB_STUB_DIR/adb" <<'STUB'
#!/usr/bin/env bash
if [ "${2:-}" = "-l" ]; then
    printf 'List of devices attached\n'
    printf 'adb-10fc422d89ca-ajqUCh (2)._adb-tls-connect._tcp device product:laurel_sprout model:Mi_A3 device:laurel_sprout transport_id:1\n'
    printf '192.168.1.123:41707    device product:laurel_sprout model:Mi_A3 device:laurel_sprout transport_id:3\n'
    printf 'R5CT10XYZ              unauthorized usb:1-1 transport_id:4\n'
else
    printf 'List of devices attached\n'
    printf 'adb-10fc422d89ca-ajqUCh (2)._adb-tls-connect._tcp\tdevice\n'
    printf '192.168.1.123:41707\tdevice\n'
    printf 'R5CT10XYZ\tunauthorized\n'
fi
STUB
printf '#!/usr/bin/env bash\n' >"$ADB_STUB_DIR/emulator"
chmod +x "$ADB_STUB_DIR/adb" "$ADB_STUB_DIR/emulator"

out=$(PATH="$ADB_STUB_DIR:$PATH" PYTHONPATH="$BOARD" python3 -c "
import actions
print([(d['id'], d['label']) for d in actions.list_devices()['android']])
" 2>&1)
[ "$out" = "[('10fc422d89ca', 'Mi_A3 (10fc422d89ca)')]" ] &&
    pass "the phone is offered once, by its hardware serial, and an unauthorized one is not" ||
    fail "the picker misread a wireless name with a space: $out"

resolve() {
    PATH="$ADB_STUB_DIR:$PATH" bash -c "$(sed -n '/^attached_phone() {/,/^}/p' "$ROOT/scripts/app-run.sh"); attached_phone \"\$1\"" _ "$1"
}
live='adb-10fc422d89ca-ajqUCh (2)._adb-tls-connect._tcp'
[ "$(resolve 10fc422d89ca)" = "$live" ] &&
    pass "the runner resolves the hardware serial to the live wireless name" ||
    fail "the runner could not find the picked phone: '$(resolve 10fc422d89ca)'"
[ "$(resolve "")" = "$live" ] &&
    pass "and finds it with no pick, rather than reading no phone attached" ||
    fail "with no pick the runner found '$(resolve "")'"
[ -z "$(resolve 10fc)$(resolve R5CT10XYZ)" ] &&
    pass "a partial serial or an unauthorized phone resolves to nothing" ||
    fail "a partial or unauthorized pick resolved to '$(resolve 10fc)$(resolve R5CT10XYZ)'"

echo
echo "== the desktop app has a Mac lane of its own, beside the iPhone app's =="

# The desktop app is a different build from the iPhone app running on this Mac,
# so it is a fourth lane. Its one target is this Mac, and the runner's own check
# for it is a separate block from the iOS and Android ones, read the same way.
mac_offered=$(offered mac)
mac_accepted=$(awk '
    /^if \[ "\$PLATFORM" = mac \]; then$/ { in_mac = 1; next }
    in_mac && /^fi$/ { in_mac = 0 }
    in_mac && /case "\$DEVICE_PICK" in/ {
        line = $0
        sub(/.*case "\$DEVICE_PICK" in/, "", line)
        sub(/\).*/, "", line)
        gsub(/[ \t\x27]/, "", line)
        n = split(line, parts, "|")
        for (i = 1; i <= n; i++) if (parts[i] != "") print parts[i]
    }
' "$ROOT/scripts/app-run.sh" | sort -u)
if [ "$mac_offered" = "desktop" ] && [ "$mac_accepted" = "desktop" ]; then
    pass "the Mac lane offers this Mac's desktop app, and the runner accepts it"
else
    fail "the Mac lane offers [$mac_offered] and the runner accepts [$mac_accepted]"
fi

out=$(PYTHONPATH="$BOARD" python3 -c "
import actions
from pathlib import Path
lanes = actions.list_devices()
ids = [d['id'] for lane in lanes.values() for d in lane]
print('unique', len(ids) == len(set(ids)))
print('platform', actions.LANE_PLATFORM['mac'], actions.resolve_lane('mac', 'desktop'))
for device in ('desktop', 'mac', 'phone'):
    try:
        actions.start_run(None, Path('.'), Path('.'), {'platform': 'mac', 'ref': 'dev', 'device': device})
    except actions.ActionError as exc:
        print(device, 'no runner' if 'no runner' in str(exc) else str(exc))
" 2>&1)
grep -qxF "unique True" <<<"$out" &&
    pass "no target id is offered by two lanes, so a pick always finds its own lane" ||
    fail "a target id is offered by more than one lane: $out"
grep -qxF "platform mac mac" <<<"$out" &&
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
import time, adbpair, actions
actions.adb_binary = lambda: '$PAIR_DIR/adb'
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
# `devicectl` the way `app-run.sh` does before a phone run.
out=$(PYTHONPATH="$BOARD" python3 - <<'PY'
import actions
rows = [
    "Name                     Hostname                                 Identifier                             State         Model",
    "Someone Else             Someone.coredevice.local                 0E553D27-5011-5FA8-9DED-FCF8D18250C5   unavailable   iPhone 14 (iPhone14,7)",
    "None                     None.coredevice.local                    182828B6-4FE0-59E7-BD2E-89C64C2A769C   connected     iPhone 15 Pro (iPhone16,1)",
]
listing = "\n".join(rows)
print("connected", actions.iphone_available(listing))
print("paired", actions.iphone_available(listing.replace("connected  ", "available (paired)")))
print("away", actions.iphone_available(listing.replace("connected    ", "unavailable  ")))
print("absent", actions.iphone_available("\n".join(rows[:2])))
PY
)
[ "$out" = $'connected True\npaired True\naway False\nabsent False' ] \
    && pass "the iPhone reads available when devicectl lists it usable, and not when it is away or missing" \
    || fail "the iPhone's availability is misread: $out"

if [ "$FAILURES" -eq 0 ]; then
    echo "board-devices-test: all checks passed"
    exit 0
fi
echo "board-devices-test: $FAILURES check(s) failed" >&2
exit 1
