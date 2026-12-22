#!/usr/bin/env bash
# Exercise the actual loop with isolated, scripted conversations. No provider or GitHub access.
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

if ! command -v node >/dev/null 2>&1; then
    skip "node is not installed, so the converge loop cannot run"
elif PYTHONPATH="$BOARD" python3 "$FIXTURES/converge.py"; then
    pass "Codex and Antigravity run the shared converge loop"
else
    fail "driver converge"
fi
finish
