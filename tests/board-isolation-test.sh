#!/usr/bin/env bash
# The sandbox every test runs in: lib.sh must leave nothing pointing at the real
# home, the real state root or the real zmx, as seen from the shell and from the
# board's own modules.
#
#   bash tests/board-isolation-test.sh

set -uo pipefail
REAL_HOME="$HOME"
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

section "the shell"
for var in HOME XDG_STATE_HOME XDG_CONFIG_HOME TMPDIR PATCHLY_BOARD_STATE_ROOT; do
    case "${!var}/" in
    "$PULLMAN_TEST_HOME"/*) pass "$var is inside the sandbox" ;;
    *) fail "$var is ${!var}, outside the sandbox" ;;
    esac
done
case "$PULLMAN_TEST_HOME/" in
"$REAL_HOME"/*) fail "the sandbox is inside the real home" ;;
*) pass "the sandbox is outside the real home" ;;
esac
[ "$(command -v zmx)" = "$PULLMAN_TEST_HOME/bin/zmx" ] &&
    pass "zmx is the fake" || fail "zmx resolves to $(command -v zmx)"
# A directory holding the real binary is mirrored without it, so even a lookup
# that skips the first PATH entry finds no other zmx.
[ "$(type -ap zmx | wc -l | tr -d ' ')" = 1 ] &&
    pass "no other zmx is anywhere on PATH" || fail "more than one zmx on PATH: $(type -ap zmx | tr '\n' ' ')"
[ -z "${ZMX_SESSION:-}" ] && pass "ZMX_SESSION is unset" || fail "ZMX_SESSION is $ZMX_SESSION"
[ "$(zmx list)" = "" ] && pass "the fake lists no sessions" || fail "the fake listed sessions"
zmx kill anything 2>/dev/null && fail "the fake carried out a kill" || pass "the fake refuses anything but list"

section "the board's own view"
out=$(PYTHONPATH="$BOARD" python3 -c "
import os, pathlib, shutil
from pullman import backends, state
home = os.environ['PULLMAN_TEST_HOME']
print('root', str(state.state_root()).startswith(home))
print('home', str(pathlib.Path.home()).startswith(home))
print('zmx', shutil.which(backends.ZmxBackend().binary) == home + '/bin/zmx')
print('live', backends.ZmxBackend().live())
" 2>&1)
[ "$(echo "$out" | sed -n 1p)" = "root True" ] && pass "the state root is in the sandbox" || fail "state root: $out"
[ "$(echo "$out" | sed -n 2p)" = "home True" ] && pass "Path.home() is the sandbox home" || fail "home: $out"
[ "$(echo "$out" | sed -n 3p)" = "zmx True" ] && pass "the zmx backend runs the fake" || fail "zmx backend: $out"
[ "$(echo "$out" | sed -n 4p)" = "live []" ] && pass "and sees no sessions through it" || fail "live: $out"

section "the guard"
# Sourced again in a child with HOME put back, which must refuse to run.
out=$(env -u PULLMAN_TEST_STRICT bash -c "
    source '$TESTS/lib.sh'
    HOME='$REAL_HOME'
    assert_isolated
    echo survived
" 2>&1)
case "$out" in
*"refusing to run: HOME is"*) pass "a HOME pointing back at the real one aborts" ;;
*) fail "the guard let a real HOME through: $out" ;;
esac
out=$(bash -c "
    source '$TESTS/lib.sh'
    PATH='/usr/bin:/bin:$(dirname "$(command -v zmx)")'
    mkdir -p \"\$PULLMAN_TEST_HOME/other\"
    printf '#!/bin/sh\n' >\"\$PULLMAN_TEST_HOME/other/zmx\"; chmod +x \"\$PULLMAN_TEST_HOME/other/zmx\"
    PATH=\"\$PULLMAN_TEST_HOME/other:\$PATH\"
    assert_isolated
    echo survived
" 2>&1)
case "$out" in
*"refusing to run: zmx resolves to"*) pass "a zmx other than the fake aborts" ;;
*) fail "the guard let another zmx through: $out" ;;
esac
out=$(PULLMAN_TEST_STRICT=1 bash -c "
    source '$TESTS/lib.sh'
    skip 'a tool is missing'
    finish
" 2>&1)
case "$out" in
*"NOT OK  skipped in strict mode: a tool is missing"*) pass "strict mode turns a skip into a failure" ;;
*) fail "strict mode let a skip pass: $out" ;;
esac

finish
