#!/usr/bin/env bash
# Guards the header and side panel of an opened view: one filled button per state, the converge
# card, Stop for every agent, asking on the side, the folded strip, the sessions and a task's rows.
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

have node "the header and the panel cannot be drawn" || finish

OUT=$(page_js "$FIXTURES/board-view-panel-harness.js" --search '?fixture=1' 2>&1)
while IFS= read -r line; do
    case "$line" in
    "ok "*) pass "${line#ok }" ;;
    "FAIL "*) fail "${line#FAIL }" ;;
    *) [ -n "$line" ] && echo "  $line" ;;
    esac
done <<<"$OUT"
printf '%s\n' "$OUT" | contains -xF "ok the checks ran to their end" || fail "the checks stopped early"

finish
