#!/usr/bin/env bash
# What the board keeps private: the lock file that records its tokenised URL,
# the temp folder its transcripts and traces go in, and the session cookie that
# stands in for the token in the browser.
#
# Everything runs in a work directory: HOME, TMPDIR and the state root all point
# into it, and the one server started is bound to an ephemeral loopback port
# with a stand-in board and no sessions. Run standalone:
#
#   bash scripts/tests/board-security-test.sh
set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
BOARD="$ROOT/scripts/board"
WORK=$(mktemp -d)
FAILED=0

cleanup() { chmod -R u+rwx "$WORK" 2>/dev/null; rm -rf "$WORK"; }
trap cleanup EXIT

pass() { printf '  ok  %s\n' "$1"; }
fail() { printf '  NOT OK  %s\n' "$1"; FAILED=$((FAILED + 1)); }

mkdir -p "$WORK/home" "$WORK/tmp"
py() {
    HOME="$WORK/home" TMPDIR="${TMPDIR_OVERRIDE:-$WORK/tmp}" PATCHLY_BOARD_STATE_ROOT="$WORK/root" \
        PYTHONPATH="$BOARD" python3 -c "$1" 2>&1
}

echo "== the lock file holding the tokenised URL is readable by its owner only =="
out=$(py "
import os, pathlib, stat, state
fresh = pathlib.Path('$WORK/fresh')
state.adopt(fresh)
state.hold(fresh, url='http://127.0.0.1:1/?t=secret')
print('fresh', oct(stat.S_IMODE((fresh / state.LOCK_FILE).stat().st_mode)))
")
[ "$out" = "fresh 0o600" ] && pass "a new lock file is created 0600" || fail "new lock: $out"

out=$(py "
import os, pathlib, stat, state
old = pathlib.Path('$WORK/old')
old.mkdir()
(old / state.LOCK_FILE).write_text('{}')
os.chmod(old / state.LOCK_FILE, 0o644)
state.adopt(old)
state.hold(old, url='http://127.0.0.1:1/?t=secret')
state.note_url('http://127.0.0.1:2/?t=secret')
print('old', oct(stat.S_IMODE((old / state.LOCK_FILE).stat().st_mode)))
")
[ "$out" = "old 0o600" ] \
    && pass "and one an earlier run left 0644 is tightened before the URL is written" \
    || fail "old lock: $out"

echo "== the cache folder in the shared temp folder must be this user's alone =="
out=$(py "
import os, pathlib, stat, tempfile, cache
root = pathlib.Path(tempfile.gettempdir()) / f'ops-board-{os.getuid()}'
target = cache.cache_dir('trace')
print('fresh', target == root / 'trace', oct(stat.S_IMODE(root.stat().st_mode)))
os.chmod(root, 0o755)
cache.cache_dir('trace')
print('readable', oct(stat.S_IMODE(root.stat().st_mode)))
os.chmod(root, 0o777)
try:
    cache.cache_dir('trace'); print('writable ACCEPTED')
except PermissionError:
    print('writable refused')
os.chmod(root, 0o700)
")
[ "$(echo "$out" | sed -n 1p)" = "fresh True 0o700" ] \
    && pass "a missing folder is created 0700" || fail "fresh cache dir: $out"
[ "$(echo "$out" | sed -n 2p)" = "readable 0o700" ] \
    && pass "a folder of ours that others can only read is tightened" || fail "readable: $out"
[ "$(echo "$out" | sed -n 3p)" = "writable refused" ] \
    && pass "a folder others can write into is refused" || fail "writable: $out"

# Another user's folder cannot be made without root, so this process is told it
# runs as a different uid: the folder it finds is then owned by someone else.
out=$(py "
import os, pathlib, tempfile, cache
real = os.getuid()
(pathlib.Path(tempfile.gettempdir()) / f'ops-board-{real + 1}').mkdir(mode=0o700)
os.getuid = lambda: real + 1
try:
    cache.cache_dir('trace'); print('ACCEPTED')
except PermissionError:
    print('refused')
")
[ "$out" = "refused" ] && pass "a folder another user created first is refused" || fail "foreign: $out"

mkdir -p "$WORK/tmp-link"
out=$(TMPDIR_OVERRIDE="$WORK/tmp-link" py "
import os, pathlib, tempfile, cache
private = pathlib.Path('$WORK/elsewhere')
private.mkdir(mode=0o700)
(pathlib.Path(tempfile.gettempdir()) / f'ops-board-{os.getuid()}').symlink_to(private)
try:
    cache.cache_dir('trace'); print('ACCEPTED')
except PermissionError:
    print('refused')
")
[ "$out" = "refused" ] && pass "and so is a symlink standing in for the folder" || fail "symlink: $out"

echo "== each board's session cookie has its own name =="
out=$(py "
import server
for name in ('my-project', 'Two Words.v2', 'board_test'):
    print(server.session_cookie_name(name))
")
[ "$out" = "$(printf 'pullman_my_project\npullman_two_words_v2\npullman_board_test')" ] \
    && pass "the name is the board's, reduced to [a-z0-9_]" || fail "cookie names: $out"

# Two boards on loopback share one cookie jar, since cookies are scoped by host
# and not by port. The browser sends both cookies to each board.
out=$(py "
import threading, types, urllib.request, urllib.error, server

class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None

def start(name):
    board = types.SimpleNamespace(cfg=types.SimpleNamespace(name=name))
    httpd = server.BoardServer(('127.0.0.1', 0), board, 'token-' + name, False)
    threading.Thread(target=httpd.serve_forever, daemon=True).start()
    return httpd

def cookie_of(httpd, name):
    opener = urllib.request.build_opener(NoRedirect)
    try:
        opener.open(f'http://127.0.0.1:{httpd.server_address[1]}/?t=token-{name}')
    except urllib.error.HTTPError as exc:
        return exc.headers['Set-Cookie'].split(';')[0]

def status(httpd, cookie):
    req = urllib.request.Request(f'http://127.0.0.1:{httpd.server_address[1]}/api/healthz',
                                 headers={'Cookie': cookie})
    try:
        return urllib.request.urlopen(req).status
    except urllib.error.HTTPError as exc:
        return exc.code

alpha, beta = start('alpha'), start('beta')
try:
    a, b = cookie_of(alpha, 'alpha'), cookie_of(beta, 'beta')
    print('names', a.split('=')[0], b.split('=')[0])
    print('both', status(alpha, a + '; ' + b), status(beta, a + '; ' + b))
    print('other', status(alpha, b))
finally:
    alpha.shutdown(); beta.shutdown()
")
[ "$(echo "$out" | sed -n 1p)" = "names pullman_alpha pullman_beta" ] \
    && pass "each board sets a cookie named after itself" || fail "set-cookie: $out"
[ "$(echo "$out" | sed -n 2p)" = "both 200 200" ] \
    && pass "so two boards on one host keep each other signed in" || fail "shared jar: $out"
[ "$(echo "$out" | sed -n 3p)" = "other 401" ] \
    && pass "and one board's cookie does not open the other" || fail "cross cookie: $out"

echo
if [ "$FAILED" -eq 0 ]; then echo "board-security: all checks passed"; else echo "board-security: $FAILED failed"; fi
[ "$FAILED" -eq 0 ]
