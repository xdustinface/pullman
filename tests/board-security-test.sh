#!/usr/bin/env bash
# What the board keeps private: the lock file that records its tokenised URL,
# the temp folder its transcripts and traces go in, the session cookie that
# stands in for the token in the browser, and the page when it opens only in the
# desktop app.
#
# Everything runs in a work directory: HOME, TMPDIR and the state root all point
# into it, and the one server started is bound to an ephemeral loopback port
# with a stand-in board and no sessions. Run standalone:
#
#   bash tests/board-security-test.sh
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

WORK=$(mktemp -d)

mkdir -p "$WORK/home" "$WORK/tmp"
py() {
    HOME="$WORK/home" TMPDIR="${TMPDIR_OVERRIDE:-$WORK/tmp}" PULLMAN_STATE_ROOT="$WORK/root" \
        PYTHONPATH="$BOARD" python3 -c "$1" 2>&1
}

echo "== the lock file holding the tokenised URL is readable by its owner only =="
out=$(py "
import os, pathlib, stat
from pullman import state
fresh = pathlib.Path('$WORK/fresh')
state.adopt(fresh)
state.hold(fresh, 'rocket', pathlib.Path('.'), url='http://127.0.0.1:1/?t=secret')
print('fresh', oct(stat.S_IMODE((fresh / state.LOCK_FILE).stat().st_mode)))
")
[ "$out" = "fresh 0o600" ] && pass "a new lock file is created 0600" || fail "new lock: $out"

out=$(py "
import os, pathlib, stat
from pullman import state
old = pathlib.Path('$WORK/old')
old.mkdir()
(old / state.LOCK_FILE).write_text('{}')
os.chmod(old / state.LOCK_FILE, 0o644)
state.adopt(old)
state.hold(old, 'rocket', pathlib.Path('.'), url='http://127.0.0.1:1/?t=secret')
state.note_url('http://127.0.0.1:2/?t=secret')
print('old', oct(stat.S_IMODE((old / state.LOCK_FILE).stat().st_mode)))
")
[ "$out" = "old 0o600" ] \
    && pass "and one an earlier run left 0644 is tightened before the URL is written" \
    || fail "old lock: $out"

echo "== the cache folder in the shared temp folder must be this user's alone =="
out=$(py "
import os, pathlib, stat, tempfile
from pullman import cache
root = pathlib.Path(tempfile.gettempdir()) / f'pullman-{os.getuid()}'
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
import os, pathlib, tempfile
from pullman import cache
real = os.getuid()
(pathlib.Path(tempfile.gettempdir()) / f'pullman-{real + 1}').mkdir(mode=0o700)
os.getuid = lambda: real + 1
try:
    cache.cache_dir('trace'); print('ACCEPTED')
except PermissionError:
    print('refused')
")
[ "$out" = "refused" ] && pass "a folder another user created first is refused" || fail "foreign: $out"

mkdir -p "$WORK/tmp-link"
out=$(TMPDIR_OVERRIDE="$WORK/tmp-link" py "
import os, pathlib, tempfile
from pullman import cache
private = pathlib.Path('$WORK/elsewhere')
private.mkdir(mode=0o700)
(pathlib.Path(tempfile.gettempdir()) / f'pullman-{os.getuid()}').symlink_to(private)
try:
    cache.cache_dir('trace'); print('ACCEPTED')
except PermissionError:
    print('refused')
")
[ "$out" = "refused" ] && pass "and so is a symlink standing in for the folder" || fail "symlink: $out"

echo "== each board's session cookie has its own name =="
out=$(py "
from pullman import server
for name in ('my-project', 'Two Words.v2', 'board_test'):
    print(server.session_cookie_name(name))
")
[ "$out" = "$(printf 'pullman_my_project\npullman_two_words_v2\npullman_board_test')" ] \
    && pass "the name is the board's, reduced to [a-z0-9_]" || fail "cookie names: $out"

# Two boards on loopback share one cookie jar, since cookies are scoped by host
# and not by port. The browser sends both cookies to each board.
out=$(py "
import threading, types, urllib.request, urllib.error
from pullman import server, state

class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None

def start(name):
    board = types.SimpleNamespace(cfg=types.SimpleNamespace(name=name), features={}, forget_snapshot=lambda: None)
    state.adopt(state.default_dir(name))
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

echo "== with [desktop] only, the page opens in the desktop app alone =="
# The app opens its first URL with the key it keeps under the state root, and the board swaps
# that key for a cookie of its own. Every other caller still reaches the API with the token.
mkdir -p "$WORK/home/.config/pullman" "$WORK/root"
out=$(py "
import pathlib, threading, types, urllib.request, urllib.error
from pullman import server, state

machine = pathlib.Path('$WORK/home/.config/pullman/machine.toml')
key = pathlib.Path('$WORK/root/.app-key')

class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None

board = types.SimpleNamespace(cfg=types.SimpleNamespace(name='rocket'), features={}, forget_snapshot=lambda: None)
state.adopt(state.default_dir('rocket'))
httpd = server.BoardServer(('127.0.0.1', 0), board, 'token-rocket', False)
threading.Thread(target=httpd.serve_forever, daemon=True).start()
base = f'http://127.0.0.1:{httpd.server_address[1]}'
opener = urllib.request.build_opener(NoRedirect)

def get(path, cookie='', token=False):
    headers = {'Accept': 'text/html', 'Cookie': cookie}
    if token:
        headers['X-Board-Token'] = 'token-rocket'
    try:
        res = opener.open(urllib.request.Request(base + path, headers=headers))
    except urllib.error.HTTPError as exc:
        res = exc
    cookies = [c.split(';')[0] for c in res.headers.get_all('Set-Cookie') or []]
    return res.status if hasattr(res, 'status') else res.code, res.headers.get('Location'), cookies, res.read()

try:
    session = get('/?t=token-rocket')[2][0]
    print('off', get('/', session)[0])
    machine.write_text('[desktop]\nonly = true\n')
    status, _, cookies, raw = get('/', session)
    print('browser', status, cookies, b'set to open only in the desktop app' in raw,
          b'class=hostpage' in raw, b'~/.config/pullman/machine.toml' in raw, b'<style' not in raw)
    print('api', get('/api/healthz', session)[0])
    print('host', get('/', token=True)[0])
    print('no key yet', get('/?t=token-rocket&app=guess')[2] == [session])
    key.write_text('the-key\n')
    status, location, cookies, _ = get('/?t=token-rocket&app=the-key&pr=4')
    print('swap', status, location, cookies == [session, 'pullman-app=the-key'])
    print('app', get('/', session + '; pullman-app=the-key')[0])
    print('wrong key', get('/?t=token-rocket&app=nope')[2] == [session], get('/', session + '; pullman-app=nope')[0],
          get('/?t=token-rocket&app=%C3%A9')[0])
    machine.write_text('[desktop]\nonly = true\n[')
    print('broken file', get('/', session)[0])
    machine.unlink()
finally:
    httpd.shutdown()
")
expect_line() {
    printf '%s\n' "$out" | contains -xF "$1" && pass "$2" || fail "$2 (wanted '$1'): $out"
}
expect_line "off 200" "without the setting, a browser with the cookie gets the page"
expect_line "browser 403 [] True True True True" \
    "with it, a browser gets a host page saying so and naming the file, in the board's look"
expect_line "api 200" "while the API still answers the browser's cookie, as it answers a tool's token"
expect_line "host 200" "and the host in front of the board, which sends the token in its header, still gets the page"
expect_line "no key yet True" "before any app made its key, no key in the address is swapped for the app's cookie"
expect_line "swap 302 /?pr=4 True" "the app's key is swapped for a cookie of its own and dropped from the address"
expect_line "app 200" "and that cookie gets the page"
expect_line "wrong key True 403 302" "a wrong key is neither swapped nor let in, and one that is not ASCII is no error"
expect_line "broken file 200" "a machine.toml that is not TOML leaves the setting off"

finish
