#!/usr/bin/env bash
# The host (`pullman/host/`, the Rust program `pullman host` runs): its own unit tests, then
# the compiled host in front of a real board server with a stand-in board, found through the
# `board.lock` it holds under the sandbox's state root. Run standalone:
#
#   bash tests/board-host-test.sh
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

MANIFEST="$PKG/host/Cargo.toml"
# The toolchain and the crates cargo already fetched live in the real home. The build goes
# to the crate's own ignored target directory, so a run after the first compiles nothing.
# No compiler wrapper such as sccache: its daemon outlives the run and would keep the
# sandbox's temp directory, failing every later build on the machine once it is gone.
real_cargo() {
    RUSTUP_HOME="${RUSTUP_HOME:-$_PULLMAN_REAL_HOME/.rustup}" \
        CARGO_HOME="${CARGO_HOME:-$_PULLMAN_REAL_HOME/.cargo}" RUSTC_WRAPPER="" cargo "$@"
}

if ! use_real cargo "the host is neither tested nor built"; then
    finish
fi

section "the host's own tests"
if out=$(real_cargo test --locked --quiet --manifest-path "$MANIFEST" 2>&1); then
    pass "cargo test passes"
else
    fail "cargo test: $out"
fi

if ! out=$(real_cargo build --locked --quiet --manifest-path "$MANIFEST" 2>&1); then
    fail "the host does not compile: $out"
    finish
fi
HOST_BIN="$PKG/host/target/debug/pullman-host"

section "one host in front of the boards"
T=$(mktemp -d)
# A board that never ran here, but whose lock file says where it lives, is started by
# opening its page. Its stand-in Pullman notes how it was started.
mkdir -p "$T/stopped-repo" "$T/stopped-pullman" "$PULLMAN_STATE_ROOT/stopped"
cat >"$T/stopped-pullman/__main__.py" <<EOF
import os, sys
open("$T/started", "w").write(" ".join(sys.argv[1:]) + "\n" + os.getcwd() + "\n")
EOF
printf '{"pid": 1, "name": "stopped", "root": "%s", "home": "%s", "url": "http://127.0.0.1:1/?t=old"}' \
    "$T/stopped-repo" "$T/stopped-pullman" >"$PULLMAN_STATE_ROOT/stopped/board.lock"

out=$(HOST_BIN="$HOST_BIN" T="$T" PYTHONPATH="$BOARD" python3 - 2>&1 <<'PY'
import json, os, pathlib, subprocess, threading, time, types, urllib.error, urllib.request
from pullman import features, server, state

H = server.BoardHandler


def recorder(route):
    def answer(handler, arg):
        handler._json(200, {"route": route, "arg": arg, "origin": handler.headers.get("Origin")})
    return answer


def page(handler, arg):
    raw = b"<!doctype html><script src=js/core.js></script>"
    handler.send_response(200)
    handler.send_header("Content-Type", "text/html")
    handler.send_header("Set-Cookie", "pullman_rocket=x; Path=/")
    handler.send_header("Content-Length", str(len(raw)))
    handler.end_headers()
    handler.wfile.write(raw)


for table in ("GET_ROUTES", "POST_ROUTES"):
    setattr(H, table, {r: recorder(r) for r in getattr(H, table)})
H.GET_ROUTES["/"] = page

ALL_ON = {name: True for name in features.ROUTE_FEATURES.values()}
board = types.SimpleNamespace(cfg=types.SimpleNamespace(name="rocket"), features=ALL_ON)
httpd = server.BoardServer(("127.0.0.1", 0), board, "board-tok", False)
threading.Thread(target=httpd.serve_forever, daemon=True).start()
rocket = state.state_root() / "rocket"
state.hold(rocket, "rocket", pathlib.Path(os.environ["T"]), url=httpd.url)

host = subprocess.Popen(
    [os.environ["HOST_BIN"], "--port", "0", "--no-open"],
    stderr=subprocess.PIPE, text=True, env={**os.environ, "PULLMAN_PYTHON": "python3"},
)
line = host.stderr.readline()
url = line.split(" at ", 1)[1].strip()
base, token = url.split("/?t=")
print("serving", line.startswith("pullman-host: serving every board at http://127.0.0.1:"))


class Keep(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args):
        return None


opener = urllib.request.build_opener(Keep)


def call(method, path, body=None, headers=None, token=token):
    h = dict(headers or {})
    if body is not None:
        h.setdefault("Content-Type", "application/json")
    if token:
        h["X-Board-Token"] = token
    req = urllib.request.Request(base + path, data=body, method=method, headers=h)
    try:
        with opener.open(req) as res:
            return res.status, res.headers, res.read()
    except urllib.error.HTTPError as exc:
        return exc.code, exc.headers, exc.read()


def body(path, **kw):
    status, _, raw = call("GET" if "body" not in kw else "POST", path, **kw)
    try:
        return status, json.loads(raw)
    except ValueError:
        return status, raw[:40]


status, boards = body("/host/api/boards")
print("boards", status, [(b["name"], b["running"]) for b in boards["boards"]])
print("listed root", boards["boards"][0]["root"] == str(pathlib.Path(os.environ["T"]).resolve()), "token" not in json.dumps(boards))
print("get", *body("/b/rocket/api/state?x=1"))
print("post", *body("/b/rocket/api/refresh", body=b'{"a": 1}', headers={"Origin": base}))
print("post without origin", body("/b/rocket/api/refresh", body=b"{}")[1]["origin"])
status, headers, raw = call("GET", "/b/rocket/", headers={"Accept": "text/html"})
print("page", status, b"<script" in raw, headers.get("Set-Cookie"))
print("asset", call("GET", "/b/rocket/board.css")[0])
status, headers, _ = call("GET", "/b/rocket?pr=4")
print("slash", status, headers.get("Location"))
print("no token", call("GET", "/b/rocket/api/state", token="")[0], call("GET", "/host/api/boards", token="")[0])
status, _, raw = call("GET", "/", token="", headers={"Accept": "text/html"})
print("locked", status, b"needs its link once" in raw)
status, headers, _ = call("GET", f"/b/rocket/?t={token}&pr=4", token="")
cookie = headers.get("Set-Cookie", "").split(";")[0]
print("exchange", status, headers.get("Location"), cookie.startswith("pullman_host="))
print("cookie", call("GET", "/b/rocket/api/state", token="", headers={"Cookie": cookie})[0])
status, headers, _ = call("GET", "/b/rocket/api/state?t=wrong")
print("wrong query token", status, headers.get("Set-Cookie"))
print("bad host", call("GET", "/host/api/boards", headers={"Host": "evil.example"})[0])
print("bad origin", call("POST", "/b/rocket/api/refresh", b"{}", {"Origin": "http://evil.example"})[0])
status, headers, _ = call("GET", "/")
print("home", status, headers.get("Location"))
print("unknown", call("GET", "/b/nope/api/state")[0], call("GET", "/nope")[0])
print("stopped api", call("GET", "/b/stopped/api/state")[0])
print("start form", call("POST", "/host/api/start", b"name=stopped", {"Content-Type": "application/x-www-form-urlencoded"})[0])
status, headers, raw = call("GET", "/b/stopped/", headers={"Accept": "text/html"})
print("starting", status, headers.get("Refresh"), b"Starting the stopped board" in raw)
for _ in range(50):
    started = pathlib.Path(os.environ["T"], "started")
    if started.exists() and started.read_text().count("\n") == 2:
        break
    time.sleep(0.1)
print("started", started.read_text().splitlines() == ["--no-open", str(pathlib.Path(os.environ["T"], "stopped-repo").resolve())])
started.unlink()
print("again", *body("/host/api/start", body=b'{"name": "stopped"}'), pathlib.Path(os.environ["T"], "started").exists())
print("running start", *body("/host/api/start", body=b'{"name": "rocket"}'))

second = subprocess.run([os.environ["HOST_BIN"], "--no-open"], capture_output=True, text=True, timeout=10)
print("second", second.returncode, second.stderr.strip() == f"pullman-host: already serving every board at {url}")
lock = state.state_root() / ".host"
print("private", oct((lock / "host.json").stat().st_mode & 0o777), oct((lock / "host.lock").stat().st_mode & 0o777))
host.terminate()
print("stopped on SIGTERM", host.wait(timeout=10))
httpd.shutdown()
PY
)

expect() {
    if printf '%s\n' "$out" | contains -xF "$1"; then pass "$2"; else fail "$2 (wanted '$1'): $out"; fi
}

expect "serving True" "the host says where it serves, with its token"
expect "boards 200 [('rocket', True), ('stopped', False)]" "it lists every board that ran here, running or not"
expect "listed root True True" "with its checkout, and never a board's token"
expect "get 200 {'route': '/api/state', 'arg': {'x': ['1']}, 'origin': None}" "a board's route is reached under its path, with its query"
printf '%s\n' "$out" | grep -qE "^post 200 \{'route': '/api/refresh', 'arg': \{'a': 1\}, 'origin': 'http://127\.0\.0\.1:[0-9]+'\}$" &&
    pass "a POST reaches the board with the board's own Origin in place of the host's" ||
    fail "post through the host: $out"
expect "post without origin None" "and a request without an Origin gets none made up"
expect "page 200 True None" "the page comes through, and the board's own cookie does not"
expect "asset 200" "and so do its files"
expect "slash 308 /b/rocket/?pr=4" "a repo path without its slash gets one, keeping the query"
expect "no token 401 401" "nothing answers without the host's token"
expect "locked 401 True" "a browser without the cookie is told to open the printed link"
expect "exchange 302 /b/rocket/?pr=4 True" "the link's token is swapped for a cookie and dropped from the address"
expect "cookie 200" "and the cookie lets the browser in from then on"
expect "wrong query token 200 None" "a wrong token in the address is never swapped for the cookie"
expect "bad host 403" "a request naming another host is refused"
expect "bad origin 403" "a POST from another site's page is refused"
expect "home 302 /b/rocket/" "the host opens on the first running board"
expect "unknown 404 404" "a board or route it does not know is a 404"
expect "stopped api 503" "a stopped board's routes say it is not running"
expect "start form 415" "a board can only be started by a JSON POST, which a page elsewhere cannot send"
expect "starting 202 2 True" "opening a stopped board's page starts it, and the page reloads until it answers"
expect "started True" "the board starts from its checkout, on the Pullman code it last ran"
expect "again 202 {'ok': True, 'running': False} False" "a board still coming up is not started twice"
expect "running start 200 {'ok': True, 'running': True}" "starting a running board does nothing"
expect "second 0 True" "a second host points at the first rather than starting"
expect "private 0o600 0o600" "the host's token and lock are readable by their owner only"
expect "stopped on SIGTERM 0" "the host stops cleanly on SIGTERM"

finish
