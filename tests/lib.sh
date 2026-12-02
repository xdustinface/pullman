# shellcheck shell=bash
# Sourced first by every test. It finds the code and seals the run off from the
# machine: a fresh HOME, state root, temp dir and session socket dir, and a fake
# `zmx` in place of the real one. Session names are fixed, so a test reaching the
# real zmx would act on the developer's live sessions. It aborts if any of that
# did not take.
#
# PULLMAN_TEST_STRICT=1 turns every skip into a failure.

# -- where things are --------------------------------------------------------

# The one place that knows the layout. ROOT is the repo, BOARD the code.
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
BOARD="$ROOT"
TESTS="$ROOT/tests"
FIXTURES="$TESTS/fixtures"
TEST_NAME="$(basename "$0" .sh)"
export ROOT BOARD TESTS FIXTURES

# -- results -----------------------------------------------------------------

FAILURES=0
SKIPS=0

pass() { printf '  ok  %s\n' "$*"; }
fail() {
    printf '  NOT OK  %s\n' "$*" >&2
    FAILURES=$((FAILURES + 1))
}
skip() {
    if [ "${PULLMAN_TEST_STRICT:-}" = 1 ]; then
        fail "skipped in strict mode: $*"
    else
        printf '  --  skipped: %s\n' "$*"
        SKIPS=$((SKIPS + 1))
    fi
}
section() {
    echo
    echo "== $* =="
}

# Whether <tool> is installed, skipping the caller's checks with <reason> if not.
have() {
    command -v "$1" >/dev/null 2>&1 && return 0
    skip "$1 is not installed, so $2"
    return 1
}

# `grep -q <args>` on stdin that reads all of it. `grep -q` stops at the first
# match, so a writer still printing dies of SIGPIPE, which pipefail reports as
# the pipeline failing.
contains() {
    grep -q "$@"
    local rc=$?
    cat >/dev/null
    return "$rc"
}

# Prints the summary and exits with the verdict. Every test ends with it.
finish() {
    echo
    if [ "$FAILURES" -gt 0 ]; then
        echo "$TEST_NAME: $FAILURES check(s) failed" >&2
        exit 1
    fi
    if [ "$SKIPS" -gt 0 ]; then
        echo "$TEST_NAME: all checks passed, $SKIPS skipped"
    else
        echo "$TEST_NAME: all checks passed"
    fi
    exit 0
}

# -- the page ----------------------------------------------------------------

# Runs JavaScript against the page's own scripts, loaded by
# `fixtures/load-page.js`: `page_js <harness.js>`, or `page_js -` for stdin.
page_js() {
    node "$FIXTURES/load-page.js" "$@"
}

# The page's whole source as one text, for checks that read the page rather than
# run it: markup, styles and every script, in that order. Set up further down,
# once the sandbox exists.
PAGE_SRC=""

# -- isolation ---------------------------------------------------------------

_pullman_abort() {
    echo "$TEST_NAME: refusing to run: $*" >&2
    exit 1
}

_PULLMAN_REAL_HOME="$(cd "${HOME:?}" && pwd -P)"

# Anything the caller's shell says about git, GitHub, sessions or a board, so a
# test sees only what it sets itself. A git hook hands over GIT_DIR, under which
# `git init` would re-initialise the outer repo instead of a fixture.
while IFS= read -r _pullman_var; do
    case "$_pullman_var" in
    PULLMAN_TEST_STRICT) ;;
    GIT_* | GH_* | GITHUB_TOKEN | ZMX_* | PATCHLY_* | OPS_BOARD_* | PULLMAN_* | XDG_*) unset "$_pullman_var" ;;
    # An Android SDK the machine names would win over the fake `adb` below.
    ANDROID_HOME | ANDROID_SDK_ROOT) unset "$_pullman_var" ;;
    esac
done < <(compgen -e)
unset _pullman_var PYTHONPATH TMUX

PULLMAN_TEST_HOME="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/pullman-test.XXXXXX")" && pwd -P)" ||
    _pullman_abort "could not make a sandbox directory"
# A unix socket path is capped near 104 bytes on macOS, which a session socket
# under a deep TMPDIR can pass, so zmx gets a short directory of its own.
ZMX_DIR="$(cd "$(mktemp -d /tmp/pullman-zmx.XXXXXX)" && pwd -P)" ||
    _pullman_abort "could not make a zmx socket directory"
export PULLMAN_TEST_HOME ZMX_DIR

export HOME="$PULLMAN_TEST_HOME/home"
export XDG_STATE_HOME="$PULLMAN_TEST_HOME/state"
export XDG_CONFIG_HOME="$PULLMAN_TEST_HOME/config"
export XDG_CACHE_HOME="$PULLMAN_TEST_HOME/cache"
export XDG_DATA_HOME="$PULLMAN_TEST_HOME/data"
export XDG_RUNTIME_DIR="$PULLMAN_TEST_HOME/run"
export TMPDIR="$PULLMAN_TEST_HOME/tmp"
export PATCHLY_BOARD_STATE_ROOT="$PULLMAN_TEST_HOME/board-state"
export PYTHONDONTWRITEBYTECODE=1
mkdir -p "$HOME" "$XDG_STATE_HOME" "$XDG_CONFIG_HOME" "$XDG_CACHE_HOME" "$XDG_DATA_HOME" \
    "$XDG_RUNTIME_DIR" "$TMPDIR" "$PATCHLY_BOARD_STATE_ROOT"
chmod 700 "$XDG_RUNTIME_DIR"

PAGE_SRC="$PULLMAN_TEST_HOME/page-source.txt"
cat "$BOARD/web/index.html" "$BOARD/web/board.css" "$BOARD"/web/js/*.js >"$PAGE_SRC" ||
    _pullman_abort "could not read the page's source"
export PAGE_SRC

# Fixture repos commit, and the developer's identity and hooks stay out of them.
export GIT_CONFIG_NOSYSTEM=1
cat >"$HOME/.gitconfig" <<'EOF'
[user]
	name = Pullman Test
	email = test@example.org
[init]
	defaultBranch = main
EOF

# The fake answers `list` with no sessions and refuses everything else, so a
# board started here sees an empty pool and can never create or kill a session.
mkdir -p "$PULLMAN_TEST_HOME/bin"
cat >"$PULLMAN_TEST_HOME/bin/zmx" <<'EOF'
#!/bin/sh
case "$1" in
list | ls) exit 0 ;;
esac
echo "fake zmx: tests never reach a real session (asked: $*)" >&2
exit 1
EOF

# The board also reads attached devices and drives the desktop. A real `adb`
# would start a daemon with the sandbox's keys, so these answer "nothing here"
# or refuse, and a test that needs one puts its own stub ahead of them.
cat >"$PULLMAN_TEST_HOME/bin/adb" <<'EOF'
#!/bin/sh
[ "$1" = devices ] && { echo "List of devices attached"; exit 0; }
echo "fake adb: refused $*" >&2
exit 1
EOF
cat >"$PULLMAN_TEST_HOME/bin/emulator" <<'EOF'
#!/bin/sh
[ "$1" = -list-avds ] && exit 0
echo "fake emulator: refused $*" >&2
exit 1
EOF
for _pullman_tool in xcrun osascript open pbcopy wl-copy xclip xdg-open; do
    printf '#!/bin/sh\necho "fake %s: tests never drive the desktop (asked: $*)" >&2\nexit 1\n' \
        "$_pullman_tool" >"$PULLMAN_TEST_HOME/bin/$_pullman_tool"
done
unset _pullman_tool
chmod +x "$PULLMAN_TEST_HOME"/bin/*

# The real zmx is taken off PATH, not just shadowed: a directory that holds it is
# replaced by a mirror of its other entries.
_PULLMAN_REAL_ZMX=""
_pullman_path="$PULLMAN_TEST_HOME/bin"
_pullman_seen=":"
IFS=: read -r -a _pullman_dirs <<<"$PATH"
for _pullman_dir in "${_pullman_dirs[@]}"; do
    case "$_pullman_seen" in *":$_pullman_dir:"*) continue ;; esac
    _pullman_seen="$_pullman_seen$_pullman_dir:"
    [ -n "$_pullman_dir" ] || continue
    if [ -x "$_pullman_dir/zmx" ]; then
        [ -n "$_PULLMAN_REAL_ZMX" ] || _PULLMAN_REAL_ZMX="$_pullman_dir/zmx"
        _pullman_mirror="$(mktemp -d "$PULLMAN_TEST_HOME/path.XXXXXX")"
        ln -s "$_pullman_dir"/* "$_pullman_mirror/"
        rm -f "$_pullman_mirror/zmx"
        _pullman_dir="$_pullman_mirror"
    fi
    _pullman_path="$_pullman_path:$_pullman_dir"
done
export PATH="$_pullman_path"
unset _pullman_path _pullman_seen _pullman_dirs _pullman_dir _pullman_mirror

# Whether <path> is <dir> or inside it.
_pullman_within() {
    case "$1/" in "$2"/*) return 0 ;; esac
    return 1
}

# Aborts unless everything a test could write to is inside the sandbox and
# nothing reaches the real zmx. Run at load, and again by a test before it
# starts a board.
assert_isolated() {
    _pullman_within "$PULLMAN_TEST_HOME" "$_PULLMAN_REAL_HOME" &&
        _pullman_abort "the sandbox $PULLMAN_TEST_HOME is inside the real home"
    local var
    for var in HOME XDG_STATE_HOME XDG_CONFIG_HOME XDG_CACHE_HOME XDG_DATA_HOME TMPDIR PATCHLY_BOARD_STATE_ROOT; do
        [ -n "${!var:-}" ] || _pullman_abort "$var is unset"
        _pullman_within "${!var}" "$PULLMAN_TEST_HOME" ||
            _pullman_abort "$var is ${!var}, outside the sandbox"
        _pullman_within "${!var}" "$_PULLMAN_REAL_HOME" &&
            _pullman_abort "$var is ${!var}, inside the real home"
    done
    _pullman_within "$ZMX_DIR" "$_PULLMAN_REAL_HOME" && _pullman_abort "ZMX_DIR is inside the real home"
    [ -z "${ZMX_SESSION:-}" ] || _pullman_abort "ZMX_SESSION is still set"
    case "$(command -v zmx)" in
    "$PULLMAN_TEST_HOME/bin/zmx") ;;
    "$PULLMAN_TEST_HOME/real-zmx/zmx") [ "${_PULLMAN_REAL_ZMX_ON:-}" = 1 ] ||
        _pullman_abort "the real zmx is on PATH without an isolated socket dir" ;;
    *) _pullman_abort "zmx resolves to $(command -v zmx), not the fake" ;;
    esac
    return 0
}
assert_isolated

# Puts the real zmx on PATH for a check that needs it, and returns non-zero
# (after a skip) when it cannot be isolated. It is used only when its own
# `version` reports the sandbox's socket and log dirs, so its sessions are
# invisible to, and cannot touch, the developer's.
use_real_zmx() {
    [ -n "$_PULLMAN_REAL_ZMX" ] || {
        skip "zmx is not installed, so $1"
        return 1
    }
    local about socket logs
    about="$("$_PULLMAN_REAL_ZMX" version 2>/dev/null)"
    socket="$(printf '%s\n' "$about" | sed -n 's/^socket_dir[[:space:]]*//p')"
    logs="$(printf '%s\n' "$about" | sed -n 's/^log_dir[[:space:]]*//p')"
    if [ "$socket" != "$ZMX_DIR" ] || ! _pullman_within "$logs" "$ZMX_DIR"; then
        skip "this zmx does not keep its sockets and logs in ZMX_DIR, so it cannot be isolated and $1"
        return 1
    fi
    mkdir -p "$PULLMAN_TEST_HOME/real-zmx"
    ln -sf "$_PULLMAN_REAL_ZMX" "$PULLMAN_TEST_HOME/real-zmx/zmx"
    export PATH="$PULLMAN_TEST_HOME/real-zmx:$PATH"
    _PULLMAN_REAL_ZMX_ON=1
    assert_isolated
}

# -- cleanup -----------------------------------------------------------------

_PULLMAN_EXIT_HOOKS=()

# Runs <command> when the test exits, before the sandbox is removed.
on_exit() { _PULLMAN_EXIT_HOOKS+=("$1"); }

_pullman_exit() {
    local rc=$? hook name
    for hook in ${_PULLMAN_EXIT_HOOKS[@]+"${_PULLMAN_EXIT_HOOKS[@]}"}; do
        eval "$hook" || true
    done
    # Only sessions in the sandbox's own socket dir, named explicitly here
    # rather than inherited, can be listed or ended.
    if [ "${_PULLMAN_REAL_ZMX_ON:-}" = 1 ] && [ -d "$ZMX_DIR" ]; then
        for name in $(ZMX_DIR="$ZMX_DIR" "$_PULLMAN_REAL_ZMX" list --short 2>/dev/null); do
            ZMX_DIR="$ZMX_DIR" "$_PULLMAN_REAL_ZMX" kill "$name" >/dev/null 2>&1 || true
        done
    fi
    chmod -R u+rwx "$PULLMAN_TEST_HOME" 2>/dev/null
    rm -rf "$PULLMAN_TEST_HOME" "$ZMX_DIR"
    exit "$rc"
}
trap _pullman_exit EXIT
