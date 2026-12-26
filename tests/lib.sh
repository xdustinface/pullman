# shellcheck shell=bash
# Sourced first by every test. It finds the code and seals the run off from the
# machine (HOME, state root, temp dir, zmx socket dir, a fake `zmx`, no real
# `codex` or `claude`, a refusing toolchain), and aborts if that did not take. PULLMAN_TEST_STRICT=1
# turns every skip into a failure.

# -- where things are --------------------------------------------------------

# The one place that knows the layout. BOARD is what goes on PYTHONPATH and what
# `python3 "$BOARD"` runs. PKG is the `pullman` package, where the page and shell live.
# SCRIPTS holds the repo's own scripts, which ship outside the package.
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
BOARD="$ROOT"
PKG="$ROOT/pullman"
SCRIPTS="$ROOT/scripts"
TESTS="$ROOT/tests"
FIXTURES="$TESTS/fixtures"
TEST_NAME="$(basename "$0" .sh)"
export ROOT BOARD PKG SCRIPTS TESTS FIXTURES

# A runnable copy for restart tests. Cargo may be changing target/ in another
# worker, and each copy should import its own source after the test edits it.
copy_board() {
    python3 - "$1" <<'PY'
import os, shutil, sys
from pathlib import Path

dest = Path(sys.argv[1])
dest.mkdir(parents=True, exist_ok=True)
shutil.copy2(Path(os.environ["BOARD"]) / "__main__.py", dest)
shutil.copytree(os.environ["PKG"], dest / "pullman", symlinks=True,
                ignore=shutil.ignore_patterns("__pycache__", "target"))
PY
}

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

# `grep -q` that drains stdin, so a writer still printing never dies of SIGPIPE.
contains() {
    grep -q "$@"
    local rc=$?
    cat >/dev/null
    return "$rc"
}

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

# `page_js <harness.js>`, or `page_js -` for stdin, runs it against the page's scripts.
page_js() {
    node "$FIXTURES/load-page.js" "$@"
}

# The page's markup, styles and scripts as one text, set once the sandbox exists.
PAGE_SRC=""

# -- isolation ---------------------------------------------------------------

_pullman_abort() {
    echo "$TEST_NAME: refusing to run: $*" >&2
    exit 1
}

_PULLMAN_REAL_HOME="$(cd "${HOME:?}" && pwd -P)"

# A test sees only the environment it sets itself. A GIT_DIR inherited from a
# hook would make `git init` re-initialise the outer repo.
while IFS= read -r _pullman_var; do
    case "$_pullman_var" in
    PULLMAN_TEST_STRICT) ;;
    GIT_* | GH_* | GITHUB_TOKEN | CODEX_HOME | CLAUDE_CONFIG_DIR | ANTHROPIC_* | ZMX_* | PULLMAN_* | XDG_*) unset "$_pullman_var" ;;
    # An Android SDK the machine names would win over the fake `adb` below.
    ANDROID_HOME | ANDROID_SDK_ROOT) unset "$_pullman_var" ;;
    esac
done < <(compgen -e)
unset _pullman_var PYTHONPATH TMUX

PULLMAN_TEST_HOME="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/pullman-test.XXXXXX")" && pwd -P)" ||
    _pullman_abort "could not make a sandbox directory"
# A short socket directory, since macOS caps a unix socket path near 104 bytes.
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
export PULLMAN_STATE_ROOT="$PULLMAN_TEST_HOME/board-state"
export PYTHONDONTWRITEBYTECODE=1
# A page opened by the code under test goes nowhere.
export BROWSER=true
mkdir -p "$HOME" "$XDG_STATE_HOME" "$XDG_CONFIG_HOME" "$XDG_CACHE_HOME" "$XDG_DATA_HOME" \
    "$XDG_RUNTIME_DIR" "$TMPDIR" "$PULLMAN_STATE_ROOT"
chmod 700 "$XDG_RUNTIME_DIR"

# macOS finds the login keychain through HOME. Without one here, a browser started in the
# sandbox makes macOS show a "Keychain Not Found" dialog on the developer's screen.
if [ "$(uname)" = Darwin ]; then
    _pullman_keychain="$HOME/Library/Keychains/login.keychain-db"
    mkdir -p "${_pullman_keychain%/*}"
    # With no options, `set-keychain-settings` turns off the lock timeout, which would prompt too.
    security create-keychain -p "" "$_pullman_keychain" &&
        security set-keychain-settings "$_pullman_keychain" ||
        _pullman_abort "could not make the sandbox's login keychain"
    unset _pullman_keychain
fi

# Pullman starts an agent only on an account added to it, so every test home has one of each. A
# test of the first account added deletes them.
PULLMAN_TEST_ACCOUNT=claude-000000
PULLMAN_TEST_CODEX_ACCOUNT=codex-000000
export PULLMAN_TEST_ACCOUNT PULLMAN_TEST_CODEX_ACCOUNT

# `add_test_account <home>` adds `$PULLMAN_TEST_ACCOUNT` and `$PULLMAN_TEST_CODEX_ACCOUNT` to a home
# a check runs in.
add_test_account() {
    local root="$1/.local/share/pullman"
    mkdir -p "$root/accounts/claude/$PULLMAN_TEST_ACCOUNT" "$root/accounts/codex/$PULLMAN_TEST_CODEX_ACCOUNT"
    chmod 700 "$root" "$root/accounts" "$root/accounts/claude" "$root/accounts/codex" \
        "$root/accounts/claude/$PULLMAN_TEST_ACCOUNT" "$root/accounts/codex/$PULLMAN_TEST_CODEX_ACCOUNT"
    printf '{"accounts": [%s, %s], "in_use": {}}\n' \
        "{\"provider\": \"claude\", \"id\": \"$PULLMAN_TEST_ACCOUNT\", \"email\": \"test@example.org\", \"identity\": \"\", \"plan\": \"Max 20x\", \"added_at\": 0}" \
        "{\"provider\": \"codex\", \"id\": \"$PULLMAN_TEST_CODEX_ACCOUNT\", \"email\": \"test@example.org\", \"identity\": \"\", \"plan\": \"Pro\", \"added_at\": 0}" \
        >"$root/accounts.json"
}
add_test_account "$HOME"

PAGE_SRC="$PULLMAN_TEST_HOME/page-source.txt"
cat "$PKG/web/index.html" "$PKG/web/board.css" "$PKG"/web/js/*.js >"$PAGE_SRC" ||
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

# The fake lists no sessions and refuses everything else.
mkdir -p "$PULLMAN_TEST_HOME/bin"
cat >"$PULLMAN_TEST_HOME/bin/zmx" <<'EOF'
#!/bin/sh
case "$1" in
list | ls) exit 0 ;;
esac
echo "fake zmx: tests never reach a real session (asked: $*)" >&2
exit 1
EOF

# Device, desktop and build tools answer "nothing here" or refuse. A test that needs
# one puts its own stub ahead of these.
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
for _pullman_tool in xcrun osascript open pbcopy wl-copy xclip xdg-open cargo xcode-select pkg-config; do
    printf '#!/bin/sh\necho "fake %s: tests never drive the desktop or a toolchain (asked: $*)" >&2\nexit 1\n' \
        "$_pullman_tool" >"$PULLMAN_TEST_HOME/bin/$_pullman_tool"
done
unset _pullman_tool
chmod +x "$PULLMAN_TEST_HOME"/bin/*

# The real zmx, codex, claude, agy and cargo are taken off PATH, not just shadowed: a
# directory that holds one is replaced by a mirror of its other entries. A test
# must never reach a real session, an agent's login or its quota, or compile
# anything it did not ask for.
_PULLMAN_MIRRORS=""
_pullman_path="$PULLMAN_TEST_HOME/bin"
_pullman_seen=":"
IFS=: read -r -a _pullman_dirs <<<"$PATH"
for _pullman_dir in "${_pullman_dirs[@]}"; do
    case "$_pullman_seen" in *":$_pullman_dir:"*) continue ;; esac
    _pullman_seen="$_pullman_seen$_pullman_dir:"
    [ -n "$_pullman_dir" ] || continue
    _pullman_mirror=""
    for _pullman_tool in zmx codex claude agy cargo; do
        [ -x "$_pullman_dir/$_pullman_tool" ] || continue
        _pullman_var="_PULLMAN_REAL_$_pullman_tool"
        [ -n "${!_pullman_var:-}" ] || printf -v "$_pullman_var" %s "$_pullman_dir/$_pullman_tool"
        if [ -z "$_pullman_mirror" ]; then
            _pullman_mirror="$(mktemp -d "$PULLMAN_TEST_HOME/path.XXXXXX")"
            ln -s "$_pullman_dir"/* "$_pullman_mirror/"
            _PULLMAN_MIRRORS="$_PULLMAN_MIRRORS$_pullman_dir=$_pullman_mirror
"
        fi
        rm -f "$_pullman_mirror/$_pullman_tool"
    done
    _pullman_path="$_pullman_path:${_pullman_mirror:-$_pullman_dir}"
done
export PATH="$_pullman_path" _PULLMAN_MIRRORS
unset _pullman_path _pullman_seen _pullman_dirs _pullman_dir _pullman_mirror _pullman_tool _pullman_var

# A login shell (`bash -lc`, which sessions and gates run in) gets the machine's
# PATH back from /etc/profile. This profile swaps each mirrored directory back
# to its mirror and puts the sandbox's own directories first again. A mirror
# keeps its directory's place, since it still holds that directory's other tools.
cat >"$HOME/.bash_profile" <<'EOF'
_pullman_first=""
_pullman_rest=""
IFS=: read -r -a _pullman_dirs <<<"$PATH"
for _pullman_dir in "${_pullman_dirs[@]}"; do
    _pullman_own=""
    case "$_pullman_dir/" in "$PULLMAN_TEST_HOME"/*) _pullman_own=1 ;; esac
    while IFS= read -r _pullman_mirror; do
        case "$_pullman_mirror" in
        "$_pullman_dir="*) _pullman_dir="${_pullman_mirror#*=}" ;;
        *"=$_pullman_dir") _pullman_own="" ;;
        esac
    done <<<"$_PULLMAN_MIRRORS"
    case ":$_pullman_first:$_pullman_rest:" in *":$_pullman_dir:"*) continue ;; esac
    if [ -n "$_pullman_own" ]; then
        _pullman_first="$_pullman_first:$_pullman_dir"
    else
        _pullman_rest="$_pullman_rest:$_pullman_dir"
    fi
done
PATH="${_pullman_first#:}$_pullman_rest"
unset _pullman_first _pullman_rest _pullman_dirs _pullman_dir _pullman_mirror _pullman_own
EOF

# Returns the real <tool> the machine has, or nothing.
_pullman_real() {
    local var="_PULLMAN_REAL_$1"
    printf '%s' "${!var:-}"
}

# Whether <path> is <dir> or inside it.
_pullman_within() {
    case "$1/" in "$2"/*) return 0 ;; esac
    return 1
}

# Aborts unless everything a test could write to is inside the sandbox and
# nothing reaches the real zmx, codex or claude.
assert_isolated() {
    _pullman_within "$PULLMAN_TEST_HOME" "$_PULLMAN_REAL_HOME" &&
        _pullman_abort "the sandbox $PULLMAN_TEST_HOME is inside the real home"
    local var
    for var in HOME XDG_STATE_HOME XDG_CONFIG_HOME XDG_CACHE_HOME XDG_DATA_HOME TMPDIR PULLMAN_STATE_ROOT; do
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
    "$PULLMAN_TEST_HOME/real/zmx") _pullman_using_real zmx ||
        _pullman_abort "the real zmx is on PATH without an isolated socket dir" ;;
    *) _pullman_abort "zmx resolves to $(command -v zmx), not the fake" ;;
    esac
    # A test may put its own fake codex or claude on PATH, never the real one.
    local tool found real
    for tool in codex claude agy; do
        found="$(command -v "$tool")" || continue
        _pullman_within "$found" "$PULLMAN_TEST_HOME" ||
            _pullman_abort "$tool resolves to $found, outside the sandbox"
        real="$(_pullman_real "$tool")"
        if [ -n "$real" ] && [ "$found" -ef "$real" ] && ! _pullman_using_real "$tool"; then
            _pullman_abort "$tool resolves to the real $real without use_real"
        fi
    done
    return 0
}

# Whether the test opted into the real <tool> with use_real.
_pullman_using_real() {
    local var="_PULLMAN_REAL_ON_$1"
    [ "${!var:-}" = 1 ]
}
assert_isolated

# Puts the real <tool> (zmx, codex, claude or cargo) on PATH ahead of the fakes, or
# skips with <reason> and returns non-zero when the machine does not have it.
# The real zmx is also skipped unless its own `version` reports the sandbox's
# socket and log dirs.
use_real() {
    local tool="$1" real about socket logs
    real="$(_pullman_real "$tool")"
    [ -n "$real" ] || {
        skip "$tool is not installed, so $2"
        return 1
    }
    if [ "$tool" = zmx ]; then
        about="$("$real" version 2>/dev/null)"
        socket="$(printf '%s\n' "$about" | sed -n 's/^socket_dir[[:space:]]*//p')"
        logs="$(printf '%s\n' "$about" | sed -n 's/^log_dir[[:space:]]*//p')"
        if [ "$socket" != "$ZMX_DIR" ] || ! _pullman_within "$logs" "$ZMX_DIR"; then
            skip "this zmx does not keep its sockets and logs in ZMX_DIR, so it cannot be isolated and $2"
            return 1
        fi
    fi
    mkdir -p "$PULLMAN_TEST_HOME/real"
    ln -sf "$real" "$PULLMAN_TEST_HOME/real/$tool"
    case ":$PATH:" in
    *":$PULLMAN_TEST_HOME/real:"*) ;;
    *) export PATH="$PULLMAN_TEST_HOME/real:$PATH" ;;
    esac
    printf -v "_PULLMAN_REAL_ON_$tool" 1
    assert_isolated
}

# Prints PATH with no <tool> at all, for a machine without it. Each directory
# that holds <tool> becomes a mirror of its other entries, so its sibling tools stay.
path_without() {
    local dir mirror out=""
    local -a dirs
    IFS=: read -r -a dirs <<<"$PATH"
    for dir in "${dirs[@]}"; do
        if [ -n "$dir" ] && [ -x "$dir/$1" ]; then
            mirror="$(mktemp -d "$PULLMAN_TEST_HOME/no-$1.XXXXXX")"
            ln -s "$dir"/* "$mirror/"
            rm -f "$mirror/$1"
            dir="$mirror"
        fi
        out="$out:$dir"
    done
    printf '%s' "${out#:}"
}

path_without_zmx() { path_without zmx; }

# -- cleanup -----------------------------------------------------------------

_PULLMAN_EXIT_HOOKS=()

# Runs <command> when the test exits, before the sandbox is removed.
on_exit() { _PULLMAN_EXIT_HOOKS+=("$1"); }

_pullman_exit() {
    local rc=$? hook name zmx
    for hook in ${_PULLMAN_EXIT_HOOKS[@]+"${_PULLMAN_EXIT_HOOKS[@]}"}; do
        eval "$hook" || true
    done
    if _pullman_using_real zmx && [ -d "$ZMX_DIR" ]; then
        zmx="$(_pullman_real zmx)"
        for name in $(ZMX_DIR="$ZMX_DIR" "$zmx" list --short 2>/dev/null); do
            ZMX_DIR="$ZMX_DIR" "$zmx" kill "$name" >/dev/null 2>&1 || true
        done
    fi
    chmod -R u+rwx "$PULLMAN_TEST_HOME" 2>/dev/null
    rm -rf "$PULLMAN_TEST_HOME" "$ZMX_DIR"
    exit "$rc"
}
trap _pullman_exit EXIT
