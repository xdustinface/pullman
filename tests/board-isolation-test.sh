#!/usr/bin/env bash
# The sandbox every test runs in: lib.sh must leave nothing pointing at the real
# home, the real state root or the real zmx, codex or claude, as seen from the
# shell and from the board's own modules.
#
#   bash tests/board-isolation-test.sh

set -uo pipefail
REAL_HOME="$HOME"
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

section "the shell"
for var in HOME XDG_STATE_HOME XDG_CONFIG_HOME TMPDIR PULLMAN_STATE_ROOT; do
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
for tool in codex claude; do
    [ -z "$(type -ap "$tool")" ] && pass "no $tool is anywhere on PATH" ||
        fail "$tool is on PATH: $(type -ap "$tool" | tr '\n' ' ')"
    "$tool" --version >/dev/null 2>&1
    [ $? = 127 ] && pass "a stray call to $tool finds nothing to run" || fail "a call to $tool ran something"
done
# /etc/profile hands a login shell the machine's PATH, and the sandbox's profile seals it again.
out=$(bash -lc 'for tool in zmx codex claude adb open osascript; do command -v "$tool"; done' 2>&1)
[ "$out" = "$PULLMAN_TEST_HOME/bin/zmx
$PULLMAN_TEST_HOME/bin/adb
$PULLMAN_TEST_HOME/bin/open
$PULLMAN_TEST_HOME/bin/osascript" ] && pass "a login shell finds only the fakes" || fail "a login shell found: $out"
if [ "$(uname)" = Darwin ]; then
    keychain="$HOME/Library/Keychains/login.keychain-db"
    case "$(security default-keychain 2>&1)" in
    *"\"$keychain\""*) pass "the default keychain is the sandbox's own" ;;
    *) fail "default keychain: $(security default-keychain 2>&1)" ;;
    esac
    case "$(security show-keychain-info "$keychain" 2>&1)" in
    *no-timeout*) pass "and it never locks" ;;
    *) fail "keychain settings: $(security show-keychain-info "$keychain" 2>&1)" ;;
    esac
fi

(
    BOARD="$TMPDIR/source"
    PKG="$BOARD/pullman"
    mkdir -p "$PKG/host/target/debug" "$PKG/__pycache__"
    touch "$BOARD/__main__.py" "$PKG/cli.py" "$PKG/host/Cargo.toml"
    copy_board "$TMPDIR/copy" &&
        [ -f "$TMPDIR/copy/__main__.py" ] && [ -f "$TMPDIR/copy/pullman/cli.py" ] &&
        [ -f "$TMPDIR/copy/pullman/host/Cargo.toml" ] &&
        [ ! -e "$TMPDIR/copy/pullman/host/target" ] && [ ! -e "$TMPDIR/copy/pullman/__pycache__" ]
) && pass "a board copy has the sources without build output" || fail "board copy"

section "the board's own view"
out=$(PYTHONPATH="$BOARD" python3 -c "
import os, pathlib, shutil
from pullman import agents, backends, state
home = os.environ['PULLMAN_TEST_HOME']
print('root', str(state.state_root()).startswith(home))
print('home', str(pathlib.Path.home()).startswith(home))
print('zmx', shutil.which(backends.ZmxBackend().binary) == home + '/bin/zmx')
print('live', backends.ZmxBackend().live())
print('agents', agents.installed())
" 2>&1)
[ "$(echo "$out" | sed -n 1p)" = "root True" ] && pass "the state root is in the sandbox" || fail "state root: $out"
[ "$(echo "$out" | sed -n 2p)" = "home True" ] && pass "Path.home() is the sandbox home" || fail "home: $out"
[ "$(echo "$out" | sed -n 3p)" = "zmx True" ] && pass "the zmx backend runs the fake" || fail "zmx backend: $out"
[ "$(echo "$out" | sed -n 4p)" = "live []" ] && pass "and sees no sessions through it" || fail "live: $out"
[ "$(echo "$out" | sed -n 5p)" = "agents ('claude',)" ] && pass "the board finds no agent installed" || fail "agents: $out"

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
# A test's own fake codex or claude in its sandbox is fine, and one outside it aborts.
for tool in codex claude; do
    outside="$PULLMAN_TEST_HOME/outside-$tool"
    mkdir -p "$outside"
    printf '#!/bin/sh\n' >"$outside/$tool"
    chmod +x "$outside/$tool"
    out=$(bash -c "
        source '$TESTS/lib.sh'
        mkdir -p \"\$PULLMAN_TEST_HOME/fakes\"
        printf '#!/bin/sh\n' >\"\$PULLMAN_TEST_HOME/fakes/$tool\"; chmod +x \"\$PULLMAN_TEST_HOME/fakes/$tool\"
        PATH=\"\$PULLMAN_TEST_HOME/fakes:\$PATH\" assert_isolated && echo fake allowed
        PATH='$outside':\"\$PATH\"
        assert_isolated
        echo survived
    " 2>&1)
    case "$out" in
    "fake allowed"*"refusing to run: $tool resolves to $outside/$tool, outside the sandbox"*)
        pass "a test's own fake $tool passes and one outside the sandbox aborts" ;;
    *) fail "the guard got $tool wrong: $out" ;;
    esac
done
# The real binary, linked into the sandbox, still aborts unless the test opted in.
out=$(bash -c "
    source '$TESTS/lib.sh'
    _PULLMAN_REAL_codex='$PULLMAN_TEST_HOME/outside-codex/codex'
    mkdir -p \"\$PULLMAN_TEST_HOME/sneak\"
    ln -s \"\$_PULLMAN_REAL_codex\" \"\$PULLMAN_TEST_HOME/sneak/codex\"
    PATH=\"\$PULLMAN_TEST_HOME/sneak:\$PATH\"
    assert_isolated
    echo survived
" 2>&1)
case "$out" in
*"refusing to run: codex resolves to the real $PULLMAN_TEST_HOME/outside-codex/codex without use_real"*)
    pass "the real codex linked into the sandbox aborts" ;;
*) fail "the guard let the real codex through: $out" ;;
esac
out=$(bash -c "
    source '$TESTS/lib.sh'
    _PULLMAN_REAL_codex='$PULLMAN_TEST_HOME/outside-codex/codex'
    use_real codex 'it is needed' && [ \"\$(command -v codex)\" -ef '$PULLMAN_TEST_HOME/outside-codex/codex' ] && echo opted in
" 2>&1)
[ "$out" = "opted in" ] && pass "use_real puts the real codex on PATH" || fail "use_real codex: $out"
out=$(env -u PULLMAN_TEST_STRICT bash -c "
    source '$TESTS/lib.sh'
    use_real claude 'it is needed' || echo declined
" 2>&1)
case "$out" in
*"skipped: claude is not installed, so it is needed"*declined) pass "use_real skips a tool the machine lacks" ;;
*) fail "use_real claude without one: $out" ;;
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
