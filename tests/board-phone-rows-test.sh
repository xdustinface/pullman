#!/usr/bin/env bash
# Tests that one phone is offered as one row (actions/runs.py
# `one_row_per_phone`). A phone reached by mDNS and by `adb connect` is listed
# twice by adb, and the address transport goes stale when the port changes.
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

if PYTHONPATH="$BOARD" python3 <<'PY'
import sys

from pullman.actions.runs import one_row_per_phone

PHONE = {"product": "test_product", "model": "Test_Phone_B", "device": "test_device"}
MDNS = "adb-TESTSERIAL01-Ls5dpb._adb-tls-connect._tcp"

failures = []

def check(name, attached, expected):
    got = [r["serial"] for r in one_row_per_phone(attached)]
    if got != expected:
        failures.append(f"{name}: expected {expected}, got {got}")
    else:
        print(f"  ok  {name}")

def row(serial, tags=None):
    return {"serial": serial, "tags": dict(tags if tags is not None else PHONE)}

# One handset, reached by mDNS and by address.
check(
    "one phone on two transports collapses to the mDNS one",
    [row(MDNS), row("192.168.1.145:42011")],
    [MDNS],
)

# Order is adb's, so the picker does not reshuffle between polls.
check(
    "the surviving row keeps adb's ordering",
    [row("192.168.1.145:42011"), row(MDNS), row("10.0.0.9:5555")],
    [MDNS],
)

# A phone reached only by address is still a phone.
check("a lone address transport is kept", [row("192.168.1.145:42011")], ["192.168.1.145:42011"])

check("a lone mDNS transport is kept", [row(MDNS)], [MDNS])

# Two handsets of the same model, each on its own mDNS transport.
OTHER_MDNS = "adb-R5CT10AAAAA-Xy9abc._adb-tls-connect._tcp"
check(
    "two phones of one model are both kept",
    [row(MDNS), row(OTHER_MDNS)],
    [MDNS, OTHER_MDNS],
)

# An address that matches two mDNS transports is not folded: hiding a real
# device is worse than showing one twice.
check(
    "an unattributable address is left alone",
    [row(MDNS), row(OTHER_MDNS), row("192.168.1.145:42011")],
    [MDNS, OTHER_MDNS, "192.168.1.145:42011"],
)

# Different hardware never merges, however it is reached.
PIXEL = {"product": "husky", "model": "Pixel_8_Pro", "device": "husky"}
check(
    "different phones on address transports are both kept",
    [row("192.168.1.145:42011"), row("192.168.1.7:5555", PIXEL)],
    ["192.168.1.145:42011", "192.168.1.7:5555"],
)

# Missing tags must not collapse everything into one bucket of empty strings.
check(
    "untagged transports are not merged with each other",
    [row("192.168.1.5:5555", {}), row("192.168.1.6:5555", {})],
    ["192.168.1.5:5555", "192.168.1.6:5555"],
)

check("nothing attached is nothing offered", [], [])

if failures:
    for line in failures:
        print(f"FAIL: {line}", file=sys.stderr)
    sys.exit(1)
PY
then
    pass "one phone is offered as one row"
else
    fail "a phone is offered as more than one row, or none"
fi

finish
