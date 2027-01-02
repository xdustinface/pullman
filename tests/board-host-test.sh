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
# opening its page. It last ran a pull request's code, but was launched from its stand-in
# Pullman, which notes how it was started.
mkdir -p "$T/stopped-repo" "$T/stopped-pullman" "$PULLMAN_STATE_ROOT/stopped"
cat >"$T/stopped-pullman/__main__.py" <<EOF
import os, sys
open("$T/started", "w").write(" ".join(sys.argv[1:]) + "\n" + os.getcwd() + "\n")
EOF
printf '{"pid": 1, "name": "stopped", "root": "%s", "home": "%s", "launch_home": "%s", "repo": "acme/stopped", "url": "http://127.0.0.1:1/?t=old", "started_at": 2}' \
    "$T/stopped-repo" "$T/a-pull-request" "$T/stopped-pullman" >"$PULLMAN_STATE_ROOT/stopped/board.lock"
# A board that started before it, and never said where it lives.
mkdir -p "$PULLMAN_STATE_ROOT/older"
printf '{"pid": 1, "name": "older", "started_at": 1}' >"$PULLMAN_STATE_ROOT/older/board.lock"
# A stopped board hidden from the bar, which the host never starts.
mkdir -p "$T/asleep-pullman" "$PULLMAN_STATE_ROOT/asleep" "$PULLMAN_STATE_ROOT/.host"
printf 'open("%s/asleep-started", "w")\n' "$T" >"$T/asleep-pullman/__main__.py"
printf '{"pid": 1, "name": "asleep", "root": "%s", "home": "%s"}' "$T/stopped-repo" "$T/asleep-pullman" \
    >"$PULLMAN_STATE_ROOT/asleep/board.lock"
printf '{"hidden": ["asleep"]}' >"$PULLMAN_STATE_ROOT/.host/hidden.json"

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
board = types.SimpleNamespace(cfg=types.SimpleNamespace(name="rocket"), features=ALL_ON, forget_snapshot=lambda: None)
rocket = state.state_root() / "rocket"
state.adopt(rocket)
httpd = server.BoardServer(("127.0.0.1", 0), board, "board-tok", False)
threading.Thread(target=httpd.serve_forever, daemon=True).start()
state.hold(rocket, "rocket", pathlib.Path(os.environ["T"]), url=httpd.url)

host = subprocess.Popen(
    [os.environ["HOST_BIN"], "--port", "0", "--no-open"],
    stderr=subprocess.PIPE, text=True, env={**os.environ, "PULLMAN_PYTHON": "python3"},
)
line = host.stderr.readline()
url = line.split(" at ", 1)[1].strip()
base, token = url.split("/?t=")
print("serving", line.startswith("pullman-host: serving every board at http://127.0.0.1:"))
# The host starts the shown boards in name order, creating each one's log before it spawns it.
started = pathlib.Path(os.environ["T"], "started")
for _ in range(100):
    if started.exists() and started.read_text().count("\n") == 2:
        break
    time.sleep(0.1)
print("launched", started.read_text().splitlines() == ["--no-open", str(pathlib.Path(os.environ["T"], "stopped-repo").resolve())])
print("hidden not started", (state.state_root() / ".host" / "asleep.log").exists(), (state.state_root() / ".host" / "rocket.log").exists())
started.unlink()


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
print("listed root", next(b for b in boards["boards"] if b["name"] == "rocket")["root"] == str(pathlib.Path(os.environ["T"]).resolve()), "token" not in json.dumps(boards))
print("listed repo", [next(b for b in boards["boards"] if b["name"] == n)["repo"] for n in ("stopped", "older")])
print("get", *body("/b/rocket/api/state?x=1"))
print("post", *body("/b/rocket/api/refresh", body=b'{"a": 1}', headers={"Origin": base}))
print("post without origin", body("/b/rocket/api/refresh", body=b"{}")[1]["origin"])
status, headers, raw = call("GET", "/b/rocket/", headers={"Accept": "text/html"})
print("page", status, b"<script" in raw, headers.get("Set-Cookie"))
print("asset", call("GET", "/b/rocket/board.css")[0])
status, headers, _ = call("GET", "/b/rocket?pr=4")
print("slash", status, headers.get("Location"))
print("no token", call("GET", "/b/rocket/api/state", token="")[0], call("GET", "/host/api/boards", token="")[0])
status, headers, raw = call("GET", "/", token="", headers={"Accept": "text/html"})
print("locked", status, b"needs its link once" in raw)
print("look", b'<link rel=stylesheet href=/host/board.css><script src=/host/theme.js></script><main class=hostpage>' in raw,
      b"<style" not in raw, "script-src 'self'" in headers.get("Content-Security-Policy", ""))
assets = [call("GET", p, token="") for p in ("/host/board.css", "/host/theme.js")]
print("assets", [(a[0], a[1].get("Content-Type")) for a in assets], b".hostpage" in assets[0][2], b"data-theme" in assets[1][2])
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
print("starting", status, headers.get("Refresh"), b"id=boot" in raw, b"src=/host/launch.js" in raw,
      "connect-src 'self'" in headers.get("Content-Security-Policy", ""), call("GET", "/host/launch.js")[0])
html = {"Accept": "text/html"}
views = [call("GET", f"/b/stopped/?{query}", headers=html) for query in ("needs=all", "window=pinned")]
print("starting views", [(status, b"data-starting" in raw) for status, _, raw in views],
      call("GET", "/b/stopped/api/state?x=1", headers=html)[0])
print("again", *body("/host/api/start", body=b'{"name": "stopped"}'), pathlib.Path(os.environ["T"], "started").exists())
print("running start", *body("/host/api/start", body=b'{"name": "rocket"}'))

hide = lambda name, hidden, **kw: call("POST", "/host/api/hidden", json.dumps({"name": name, "hidden": hidden}).encode(), **kw)[0]
print("hide refused", hide("rocket", True, headers={"Origin": "http://evil.example"}),
      call("POST", "/host/api/hidden", b"name=rocket&hidden=true", {"Content-Type": "application/x-www-form-urlencoded"})[0],
      hide("nope", True))
print("hide", hide("rocket", True, headers={"Origin": base}))
print("hidden list", [(b["name"], b["hidden"]) for b in body("/host/api/boards")[1]["boards"]])
print("hidden file", json.loads((state.state_root() / ".host" / "hidden.json").read_text()))
status, headers, raw = call("GET", "/", headers={"Accept": "text/html"})
print("hidden home", status, headers.get("Location"))
status, _, raw = call("GET", headers["Location"], headers={"Accept": "text/html"})
print("cold home", status, b"data-starting" in raw)
for name in ("older", "stopped"):
    hide(name, True, headers={"Origin": base})
status, headers, raw = call("GET", "/", headers={"Accept": "text/html"})
print("all hidden", status, b"Every repo is off the bar" in raw, b'href="/b/rocket/"' in raw, b"class=hostpage" in raw)
for name in ("older", "stopped"):
    hide(name, False, headers={"Origin": base})
print("hidden page", call("GET", "/b/rocket/api/state")[0])
print("show", hide("rocket", False, headers={"Origin": base}), call("GET", "/")[1].get("Location"))

peek = lambda peek, **kw: call("POST", "/host/api/peek", json.dumps({"peek": peek}).encode(), **kw)[0]
peeked = lambda: body("/host/api/boards")[1]["peek"]
print("peek refused", peek({"name": "rocket"}, headers={"Origin": "http://evil.example"}),
      call("POST", "/host/api/peek", b"peek=rocket", {"Content-Type": "application/x-www-form-urlencoded"})[0],
      peek({"name": "nope"}), peeked())
print("peek", peek({"name": "asleep", "from": "rocket"}, headers={"Origin": base}), peeked())
print("peek replaced", peek({"name": "older"}, headers={"Origin": base}), peeked())
hide("stopped", False, headers={"Origin": base})
print("peek kept", peeked())
hide("older", False, headers={"Origin": base})
print("peek pinned", peeked())
peek({"name": "asleep"}, headers={"Origin": base})
print("peek closed", peek(None, headers={"Origin": base}), peeked(),
      json.loads((state.state_root() / ".host" / "hidden.json").read_text()))

order = lambda names, **kw: call("POST", "/host/api/order", json.dumps({"order": names}).encode(), **kw)[0]
names = lambda: [b["name"] for b in body("/host/api/boards")[1]["boards"]]
print("order refused", order(["rocket"], headers={"Origin": "http://evil.example"}),
      call("POST", "/host/api/order", b"order=rocket", {"Content-Type": "application/x-www-form-urlencoded"})[0])
print("order", order(["stopped", "rocket"], headers={"Origin": base}), names())
print("order file", json.loads((state.state_root() / ".host" / "order.json").read_text()))

# With `[desktop] only`, the pages open only where the app's key became a cookie.
machine = pathlib.Path(os.environ["HOME"], ".config", "pullman", "machine.toml")
machine.parent.mkdir(parents=True, exist_ok=True)
machine.write_text("[desktop]\nonly = true\n")
status, headers, raw = call("GET", "/b/rocket/", headers=html)
print("desktop only", status, b"set to open only in the desktop app" in raw, b"class=hostpage" in raw,
      b"~/.config/pullman/machine.toml" in raw)
print("desktop only home", call("GET", "/", headers=html)[0])
print("desktop only api", call("GET", "/b/rocket/api/state")[0], call("GET", "/host/api/boards")[0])
print("desktop only machine", body("/host/api/machine"))
status, headers, _ = call("GET", f"/b/rocket/?t={token}&app=guess", token="")
print("no app key", headers.get_all("Set-Cookie") == [headers.get("Set-Cookie")])
(state.state_root() / ".app-key").write_text("the-key\n")
status, headers, _ = call("GET", f"/b/rocket/?window=pinned&t={token}&app=the-key", token="")
cookies = [c.split(";")[0] for c in headers.get_all("Set-Cookie")]
print("app swap", status, headers.get("Location"), [c.split("=")[0] for c in cookies], "pullman-app=the-key" in cookies)
print("app page", *call("GET", "/b/rocket/", token="", headers={**html, "Cookie": "; ".join(cookies)})[::2])
print("wrong app cookie", call("GET", "/b/rocket/", headers={**html, "Cookie": "pullman-app=nope"})[0])
machine.unlink()
print("desktop only off", call("GET", "/b/rocket/", headers=html)[0])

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
expect "launched True" "the host starts every stopped board the bar shows when it starts, from its checkout, on the Pullman code it last ran"
expect "hidden not started False False" "but never a hidden one, nor one already running"
expect "boards 200 [('asleep', False), ('older', False), ('rocket', True), ('stopped', False)]" "it lists every board that ran here, running or not"
expect "listed root True True" "with its checkout, and never a board's token"
expect "listed repo ['acme/stopped', None]" "and a stopped board's repo on GitHub, where its lock names one"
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
expect "look True True True" "the host's own pages use the page's stylesheet and theme, with no inline style or script"
expect "assets [(200, 'text/css; charset=utf-8'), (200, 'text/javascript; charset=utf-8')] True True" \
    "which the host serves itself, without its token, so they load while no board runs"
expect "exchange 302 /b/rocket/?pr=4 True" "the link's token is swapped for a cookie and dropped from the address"
expect "cookie 200" "and the cookie lets the browser in from then on"
expect "wrong query token 200 None" "a wrong token in the address is never swapped for the cookie"
expect "bad host 403" "a request naming another host is refused"
expect "bad origin 403" "a POST from another site's page is refused"
expect "home 302 /b/rocket/?launch=1" "the host opens on the first running board"
expect "unknown 404 404" "a board or route it does not know is a 404"
expect "stopped api 503" "a stopped board's routes say it is not running"
expect "start form 415" "a board can only be started by a JSON POST, which a page elsewhere cannot send"
expect "starting 202 None True True True 200" "a stopped board uses the launch script to wait without a timed page refresh"
expect "starting views [(202, True), (202, True)] 503" "its page starts it whatever view the address names, and its routes never do"
expect "again 202 {'ok': True, 'running': False} False" "a board still coming up is not started twice"
expect "running start 200 {'ok': True, 'running': True}" "starting a running board does nothing"
expect "hide refused 403 415 404" "a repo is hidden only by a JSON POST from the host's page, and only one that ran here"
expect "hide 200" "the page can hide a repo from the bar"
expect "hidden list [('asleep', True), ('older', False), ('rocket', True), ('stopped', False)]" "the host's list still names it, marked hidden"
expect "hidden file {'hidden': ['asleep', 'rocket']}" "the hidden names are kept in a file of the host's own"
expect "hidden home 302 /b/stopped/?launch=1" "with no running repo on the bar, the host opens on the one that started last"
expect "cold home 202 True" "following the home redirect reaches the splash when no board runs"
expect "all hidden 200 True True True" "with every repo hidden it links them all"
expect "hidden page 200" "a hidden repo still answers at its own address"
expect "show 200 /b/rocket/?launch=1" "showing it again puts it back"
expect "peek refused 403 415 404 None" "a repo is opened for now only by a JSON POST from the host's page, and only one that ran here"
expect "peek 200 {'name': 'asleep', 'from': 'rocket'}" "a hidden repo can have a tab for now, with the repo it was opened from"
expect "peek replaced 200 {'name': 'older', 'from': None}" "and the next one takes its place"
expect "peek kept {'name': 'older', 'from': None}" "putting another repo on the bar leaves it alone"
expect "peek pinned None" "and putting it on the bar itself ends it"
expect "peek closed 200 None {'hidden': ['asleep']}" "closing its tab leaves the repo hidden"
expect "order refused 403 415" "the bar's order is set only by a JSON POST from the host's page"
expect "order 200 ['stopped', 'rocket', 'asleep', 'older']" "the repos come in the order kept for the bar, any other after them by name"
expect "order file {'order': ['stopped', 'rocket']}" "which the host keeps in a file of its own"
expect "desktop only 403 True True True" "with [desktop] only, a browser gets a host page saying the page opens only in the app"
expect "desktop only home 403" "and so does the host's home"
expect "desktop only api 200 200" "while a board's API and the host's own still answer the token"
expect "desktop only machine (200, {'machine': None})" "a machine.toml with no pools or processes reads no machine"
expect "no app key True" "before any app made its key, none is swapped for the app's cookie"
expect "app swap 302 /b/rocket/?window=pinned ['pullman_host', 'pullman-app'] True" \
    "the app's key in a window's first URL is swapped for a cookie of its own and dropped from the address"
expect "app page 200 b'<!doctype html><script src=js/core.js></script>'" "and that cookie gets the page"
expect "wrong app cookie 403" "a cookie with another key does not"
expect "desktop only off 200" "without the setting, the page opens in a browser again"
expect "second 0 True" "a second host points at the first rather than starting"
expect "private 0o600 0o600" "the host's token and lock are readable by their owner only"
expect "stopped on SIGTERM 0" "the host stops cleanly on SIGTERM"

section "the machine, read once by the host"
# One pool directory and one process table, read by a board and by the host. The two must
# draw the same panels. The holders are live processes, and every time is far from a mark.
M="$T/machine"
mkdir -p "$M/build" "$M/analyzer" "$M/sims" "$M/bin" "$M/repo"
sleep 600 & HOLDER=$!
sleep 600 & ANALYZER=$!
NOW=$(date +%s)
printf '%s\n%s\napp build\n/w/worktrees/feat-a\nfeat-a\n' "$HOLDER" "$((NOW - 10000))" >"$M/build/slot-1"
printf '2000000000\n%s\ngone build\n' "$((NOW - 50))" >"$M/build/slot-2"
printf '%s\n%s\npush suite\n1\n/w/worktrees/feat-b\nfeat-b\n3\nv=2\n' "$$" "$((NOW - 30))" >"$M/build/wait-$$"
printf '2000000001\n%s\nlate\n0\n' "$((NOW - 20))" >"$M/build/wait-2000000001"
printf '%s\n' "2026-12-01T10:00:00 release pid=1 slot=1 hold=100s label=app build branch=x" \
    "2026-12-01T11:00:00 release pid=2 slot=1 hold=140s label=app build branch=y" >"$M/build/history.log"
printf '%s\n%s\nlint\n' "$ANALYZER" "$((NOW - 5000))" >"$M/analyzer/slot-1"
printf '%s\n%s\niPhone 15\n' "$HOLDER" "$((NOW - 60))" >"$M/sims/lease-sim-1"
cat >"$M/bin/ps" <<EOF
#!/bin/sh
cat <<'TABLE'
  PID  PPID  %CPU ELAPSED      TIME    RSS COMMAND
    1     0   0.0 10-00:00:00 1:00.00  1000 /sbin/launchd
  100     1   0.0 01:00:00  0:01.00  2000 /usr/bin/login -fpl dev
  101   100   0.0 01:00:00  0:01.00  2000 -zsh
$HOLDER   101   0.0 03:00:00  0:01.00  1000 bash lane
  110 $HOLDER 250.0 10:00  5:00.00  4096 cargo build --manifest-path /w/worktrees/feat-a/Cargo.toml
  111   110 120.0 09:00  20:00.00 8192 rustc --crate-name x
  120     1   0.0 02:00:00  0:00.10  1024 cargo test
  130   101 300.0 05:00  1:00.00  4096 cargo build --release
  300     1   1.0 01:00:00  1:00.00  3000 java -cp x GradleDaemon
  400     1   0.0 01:00:00  0:00.10  1000 /Applications/Xcode.app/Contents/MacOS/Xcode
  401   400  80.0 05:00  1:00.00  4096 XCBBuildService
$ANALYZER     1   0.3 02:00:00  0:00.50  1000 bash analyzer
TABLE
EOF
chmod +x "$M/bin/ps"
POOLS="
[[pools]]
@KIND@
name = \"build\"
dir = \"$M/build\"
total = 4
reserve = 1

[[pools]]
@KIND@
name = \"analyzer\"
dir = \"$M/analyzer\"
total = 2
long_hold_seconds = 180

[[pools]]
kind = \"leases\"
name = \"sims\"
dir = \"$M/sims\"
fields = [\"pid\", \"epoch\", \"model\"]

[processes]
cache_seconds = 600
alert_unslotted = 1

[[processes.interactive_apps]]
name = \"Xcode\"
match = [\"Xcode.app/Contents/MacOS/Xcode\"]
services = [\"XCBBuildService\"]
"
# A board's pool names its kind, where machine.toml lets a lane pool leave it out.
printf 'name = "parity"\nrepo_root = "%s"\n%s' "$M/repo" "${POOLS//@KIND@/kind = \"slots\"}" >"$M/board.toml"
POOLS="${POOLS//@KIND@/}"
MACHINE_TOML="$HOME/.config/pullman/machine.toml"
mkdir -p "$(dirname "$MACHINE_TOML")"

out=$(HOST_BIN="$HOST_BIN" PARITY_DIR="$M" MACHINE_TOML="$MACHINE_TOML" POOLS="$POOLS" PATH="$M/bin:$PATH" \
    PYTHONPATH="$BOARD" python3 - 2>&1 <<'PY'
import json, os, pathlib, subprocess, time, urllib.request

M = pathlib.Path(os.environ["PARITY_DIR"])
config = pathlib.Path(os.environ["MACHINE_TOML"])
board = subprocess.run(
    ["python3", "-m", "pullman", "--config", str(M / "board.toml"), "--dump-state"],
    capture_output=True, text=True, timeout=120,
)
if board.returncode:
    print("board failed", board.stderr)
board = json.loads(board.stdout)["panels"]

host = subprocess.Popen([os.environ["HOST_BIN"], "--port", "0", "--no-open"], stderr=subprocess.PIPE, text=True)
base, token = host.stderr.readline().split(" at ", 1)[1].strip().split("/?t=")


def machine():
    req = urllib.request.Request(base + "/host/api/machine", headers={"X-Board-Token": token})
    with urllib.request.urlopen(req) as res:
        return json.loads(res.read())["machine"]


print("absent", machine())
config.write_text("[[pools]]\nname = 3\n")
broken = machine()["panels"]
print("broken", broken["lanes"]["present"], broken["lanes"]["ok"], str(config) in (broken["lanes"]["error"] or ""))
config.write_text(os.environ["POOLS"])
for _ in range(100):
    hosted = machine()["panels"]
    if hosted["processes"]["ts"] is not None:
        break
    time.sleep(0.1)

# The board's queue controls are its own, and the load, the busy share and the pressure
# change between readings.
DROPPED = {"ts", "stale", "control"}
LOAD = {"load", "load_per_core", "cpu_busy", "pressure", "level", "level_reason", "condition"}
# What only the host reads.
HOST_ONLY = {"memory", "vitals", "cpu_split", "started", "next", "picks"}


def plain(value, key=None):
    if isinstance(value, dict):
        drop = DROPPED | HOST_ONLY | (LOAD if key == "processes" else set())
        return {k: plain(v, k) for k, v in value.items() if k not in drop}
    if isinstance(value, list):
        return [plain(v) for v in value]
    return value


for name in ("lanes", "history", "lanes_extra", "pools", "processes"):
    ours, theirs = plain(board[name], name), plain(hosted[name], name)
    if name == "processes":
        ours["data"] = plain(ours["data"], "processes")
        theirs["data"] = plain(theirs["data"], "processes")
    print("same", name, ours == theirs)
    if ours != theirs:
        print(json.dumps(ours, sort_keys=True))
        print(json.dumps(theirs, sort_keys=True))
data = hosted["processes"]["data"]
print("read", len(hosted["lanes"]["data"]["slots"]), [w["rank"] for w in hosted["lanes"]["data"]["waiters"]],
      sorted(data["lane_activity"]), data["lane_activity"]["analyzer"]["1"]["wedged"],
      [b["kind"] for b in data["interactive"]], data["active_count"])
host.terminate()
host.wait(timeout=10)
PY
)
{ kill "$HOLDER" "$ANALYZER" && wait "$HOLDER" "$ANALYZER"; } 2>/dev/null
expect "absent None" "without machine.toml the host reads nothing, and each page keeps its board's reading"
expect "broken True False True" "a machine.toml that cannot be read is named in the lanes panel"
for name in lanes history lanes_extra pools processes; do
    expect "same $name True" "the host draws the $name panel exactly as a board does"
done
expect "read 4 [1, None] ['analyzer', 'build'] True ['terminal'] 0" \
    "with the lanes, the queue, each pool's lane activity, and a person's build in the free reserved lane"

section "the host keeps each machine pool's lane count, for every repo"
C=$(mktemp -d)
mkdir -p "$C/cap" "$C/q" "$C/s"
printf '[[pools]]\nname = "cap"\ndir = "%s"\ntotal = 4\n\n[[pools]]\nname = "q"\ndir = "%s"\ntotal = 1\n
[[pools]]\nname = "s"\ndir = "%s"\ntotal = 1\n\n[processes]\ncache_seconds = 3\npatterns = ["%s/loner.sh", "%s/app.sh"]\n' \
    "$C/cap" "$C/q" "$C/s" "$C" "$C" >"$MACHINE_TOML"
printf 'sleep 600 &\nwait\n' | tee "$C/loner.sh" >"$C/app.sh"
# A board's cap already in force, and a run waiting in the one-lane pool.
sleep 600 &
BOARD_PID=$!
sleep 600 &
WAITER=$!
printf '%s\n%s\nboard: lane cap 3\n%s\n-\n0\n' "$BOARD_PID" "$(date +%s)" "$C/cap" >"$C/cap/slot-4"
printf '%s\n1000\nsuite\n0\n/w\nb\n1\nv=2\n1000\n' "$WAITER" >"$C/q/wait-$WAITER"
out=$(HOST_BIN="$HOST_BIN" C="$C" WAITER="$WAITER" PYTHONPATH="$BOARD" python3 - 2>&1 <<'PY'
import json, os, pathlib, subprocess, time, urllib.error, urllib.request

C = pathlib.Path(os.environ["C"])
lanes_json = pathlib.Path(os.environ["PULLMAN_STATE_ROOT"], ".host", "lanes.json")


def start():
    host = subprocess.Popen([os.environ["HOST_BIN"], "--port", "0", "--no-open"],
                            stderr=subprocess.PIPE, text=True, env={**os.environ, "PULLMAN_PYTHON": "python3"})
    base, token = host.stderr.readline().split(" at ", 1)[1].strip().split("/?t=")
    return host, base, token


def call(base, token, path, payload=None, kind="application/json", origin=None):
    headers = {"X-Board-Token": token}
    data = None
    if payload is not None:
        data = json.dumps(payload).encode()
        headers["Content-Type"] = kind
        headers["Origin"] = origin or base
    req = urllib.request.Request(base + path, data=data, headers=headers, method="POST" if data else "GET")
    try:
        with urllib.request.urlopen(req) as res:
            return res.status, json.loads(res.read())
    except urllib.error.HTTPError as exc:
        return exc.code, json.loads(exc.read() or b"{}")


def holder(n, pool="cap"):
    try:
        return (C / pool / f"slot-{n}").read_text().split("\n")[0]
    except OSError:
        return None


def until(check, what):
    for _ in range(600):
        if check():
            return True
        time.sleep(0.05)
    print("timed out:", what)
    return False


host, base, token = start()
pid = str(host.pid)
until(lambda: holder(4) == pid, "the host takes over the board's hold")
cap = call(base, token, "/host/api/machine")[1]["machine"]["lanes"]
print("adopted", cap["cap"]["lanes"], cap["cap"]["others"], holder(4) == pid, json.loads(lanes_json.read_text()))
print("listed", sorted(cap), cap["q"]["max"], cap["q"]["min"])

status, answer = call(base, token, "/host/api/lanes", {"pool": "cap", "lanes": 2})
print("set", status, answer["message"], answer["held"], holder(3) == pid, json.loads(lanes_json.read_text()))
print("origin", call(base, token, "/host/api/lanes", {"pool": "cap", "lanes": 3}, origin="http://evil.example")[0])
print("kind", call(base, token, "/host/api/lanes", {"pool": "cap", "lanes": 3}, kind="text/plain")[0])
print("unknown", call(base, token, "/host/api/lanes", {"pool": "nope", "lanes": 3})[0])
print("bounds", call(base, token, "/host/api/lanes", {"pool": "cap", "lanes": 9})[0],
      call(base, token, "/host/api/lanes", {"pool": "q", "lanes": 2})[0])
print("token", call(base, "wrong", "/host/api/lanes", {"pool": "cap", "lanes": 3})[0])

waiter = os.environ["WAITER"]
moved = call(base, token, "/host/api/reprioritize", {"pool": "q", "pid": int(waiter), "arrival": 1000, "priority": "high"})
print("moved", moved[0], moved[1].get("message"), (C / "q" / f"wait-{waiter}").read_text().split("\n")[3])
stale = call(base, token, "/host/api/reprioritize", {"pool": "q", "pid": int(waiter), "arrival": 999, "priority": "normal"})
print("cas", stale[0], "not the waiter this call named" in stale[1].get("error", ""))

# Builds this test starts: one in a lane, and one the lanes never saw.
lane_bin = str(pathlib.Path(os.environ["HOST_BIN"]).with_name("pullman-lane"))
build = subprocess.Popen([lane_bin, "run", "--pool", "s", "--label", "app build", "--", "sh", str(C / "app.sh")],
                         stderr=subprocess.PIPE, text=True)
loner = subprocess.Popen(["sh", str(C / "loner.sh")])


def machine():
    return call(base, token, "/host/api/machine")[1]["machine"]["panels"]


def held():
    return next((p["data"]["slots"][0] for p in machine()["lanes_extra"]["data"] if p["title"] == "s"), {})


def outside():
    return [h for h in machine()["processes"]["data"]["unslotted"] if h["pid"] == loner.pid and h["processes"] == 2]


until(lambda: held().get("pid") == build.pid, "the build takes its lane")
until(lambda: machine()["processes"]["data"]["lane_activity"].get("s", {}).get("1", {}).get("processes", 0) >= 3, "the build starts")
slot = held()
ask = {"pool": "s", "lane": 1, "pid": slot["pid"], "since": slot["since"]}
print("stop cas", call(base, token, "/host/api/stop", {**ask, "since": slot["since"] - 1})[0], build.poll())
print("stop shape", call(base, token, "/host/api/stop", {"pid": slot["pid"]})[0],
      call(base, token, "/host/api/stop", {**ask, "pool": "nope"})[0],
      call(base, token, "/host/api/stop", ask, origin="http://evil.example")[0])
status, answer = call(base, token, "/host/api/stop", ask)
data = machine()["processes"]["data"]
print("lane after", [h for h in data["unslotted"] if "app.sh" in h["command"]], data["cpu_busy"] is not None)
print("stopped", status, answer.get("message"), build.wait(timeout=30), holder(1, "s"), sorted(p.name for p in (C / "s").glob(".preempt-*")))

until(outside, "the build without a lane is listed")
seen = outside()[0]
ask = {k: seen[k] for k in ("pid", "started", "command")}
# A live process that is no build, such as this test, cannot be stopped.
print("outside refused", call(base, token, "/host/api/stop", {**ask, "pid": os.getpid()})[0],
      call(base, token, "/host/api/stop", {**ask, "started": seen["started"] - 9})[0], loner.poll())
status, answer = call(base, token, "/host/api/stop", ask)
print("outside stopped", status, answer.get("message") == f"stopped sh (pid {loner.pid})", loner.wait(timeout=30))
data = machine()["processes"]["data"]
print("busy", data["cpu_busy"] is not None)
print("vitals", sorted(data["memory"]), data["memory"]["used_mb"] <= data["memory"]["total_mb"],
      sorted(data["vitals"][0]), sorted(data["cpu_split"]))

picks, tree = C / "q" / ".next", "/w/a b"
pick = lambda *trees, pool="q": call(base, token, "/host/api/next", {"pool": pool, "worktrees": list(trees)})
before = pick(tree)
picks.touch()
done = pick(tree, "/w/c")
print("picked", before[0], done[0], [line.split("\t")[0] for line in picks.read_text().splitlines()],
      call(base, token, "/host/api/machine")[1]["machine"]["panels"]["lanes_extra"]["data"][0]["data"]["next"], pick()[0], picks.read_text() == "")
print("bad picks", pick("w/a")[0], pick(tree, tree)[0], pick("/w/a\tb")[0], pick(tree, pool="nope")[0])

# As `pm --restart` does: the host is stopped, its holds are left naming a dead pid, and a new one starts.
host.terminate()
host.wait(timeout=10)
print("left", holder(3) == pid, holder(4) == pid)
host, base, token = start()
pid = str(host.pid)
until(lambda: holder(3) == pid and holder(4) == pid, "the next host takes the dead host's holds")
print("restarted", holder(3) == pid, holder(4) == pid, call(base, token, "/host/api/machine")[1]["machine"]["lanes"]["cap"]["lanes"])

status, answer = call(base, token, "/host/api/lanes", {"pool": "cap", "lanes": 4})
print("raised", status, holder(3), holder(4), json.loads(lanes_json.read_text()))
host.terminate()
host.wait(timeout=10)
PY
)
{ kill "$BOARD_PID" "$WAITER" && wait "$BOARD_PID" "$WAITER"; } 2>/dev/null
expect "adopted 3 [] True {'pools': {'cap': 3}}" \
    "a host that starts takes over the cap a board left in force, and stores it as the machine's count"
expect "listed ['cap', 'q', 's'] 1 2" "every lane pool is listed, a one-lane pool with nothing to hold back"
expect "set 200 cap: 2 of 4 lanes, 2 for agents [3, 4] True {'pools': {'cap': 2}}" \
    "setting a count stores it and holds the lanes in the host's name"
expect "origin 403" "a POST from another origin is refused"
expect "kind 415" "and one that is not JSON"
expect "unknown 404" "a pool machine.toml does not declare is not found"
expect "bounds 400 400" "a count the pool cannot take is refused"
expect "token 401" "and nothing is set without the host's token"
expect "moved 200 pid $WAITER reprioritized from normal to high 1" \
    "a waiter of any machine pool is reordered through the host"
expect "cas 409 True" "but only the waiter that joined at the time the page showed"
expect "stop cas 409 None" "a build that took the lane since the page drew it is not stopped"
expect "stop shape 400 404 403" "a stop needs the whole build, a known pool and the host's own page"
expect "stopped 200 stopped app build in lane 1 75 None []" \
    "a build in a lane is stopped, its run exits 75, and its lane is free"
expect "lane after [] True" "the reading right after that lists no ended build without a lane, and has the CPU share"
expect "outside refused 409 409 None" "a process outside the list, or one that reuses a pid, is not stopped"
expect "outside stopped 200 True -15" "a build running without a lane is stopped with everything under it"
expect "busy True" "and the reading right after the stop still has the CPU share"
expect "vitals ['swap_mb', 'total_mb', 'used_mb'] True ['cpu', 'swap_mb', 'ts'] ['agents', 'builds', 'other', 'outside']" \
    "the processes panel carries the memory, the CPU and swap line, and who uses the CPU"
expect "picked 409 200 ['/w/a b', '/w/c'] ['/w/a b', '/w/c'] 200 True" \
    "what builds next is set as one list and read back, once the pool's lane script has made its file"
expect "bad picks 400 400 400 404" "and a path that is not absolute, named twice or not one line is refused"
expect "left True True" "a stopped host leaves its holds behind"
expect "restarted True True 2" "and the next host takes them back with the stored count, so nothing blocks its start"
expect "raised 200 None None {'pools': {}}" "raising to the total gives every lane back and stores nothing"
rm -f "$MACHINE_TOML"
rm -rf "$C"

section "the accounts, checked once by the host"
# The same stand-ins as the accounts test. A board's check and the host's must leave the same
# file, and draw the same panel.
# shellcheck source=tests/fixtures/agent-fakes.sh
. "$(dirname "$0")/fixtures/agent-fakes.sh"
ACCOUNTS="$HOME/.local/share/pullman"
mkdir -p "$ACCOUNTS/accounts/claude/claude-aaaaaa" "$ACCOUNTS/accounts/claude/claude-cccccc" \
    "$ACCOUNTS/accounts/codex/codex-bbbbbb"
printf 'work@example.org' >"$ACCOUNTS/accounts/claude/claude-aaaaaa/.login"
printf 'home@example.org' >"$ACCOUNTS/accounts/claude/claude-cccccc/.login"
cp "$HOME/.claude/.usage.json" "$ACCOUNTS/accounts/claude/claude-aaaaaa/"
cp "$HOME/.claude/.usage.json" "$ACCOUNTS/accounts/claude/claude-cccccc/"
printf 'other@example.org' >"$ACCOUNTS/accounts/codex/codex-bbbbbb/.login"
cp "$HOME/.codex/.usage.json" "$ACCOUNTS/accounts/codex/codex-bbbbbb/"
printf '{"accounts": [{"provider": "claude", "id": "claude-aaaaaa", "added_at": 1}, {"provider": "codex", "id": "codex-bbbbbb", "added_at": 2}, {"provider": "claude", "id": "claude-cccccc", "added_at": 3}], "in_use": {"claude": {"id": "claude-aaaaaa", "at": 3}}}' \
    >"$ACCOUNTS/accounts.json"

out=$(HOST_BIN="$HOST_BIN" PYTHONPATH="$BOARD" python3 - 2>&1 <<'PY'
import fcntl, http.server, json, os, pathlib, stat, subprocess, threading, time, types, urllib.error, urllib.request
from pullman import features, server, state
from pullman.accounts import PROVIDERS, checks, store
from pullman.actions.common import ActionResult
from pullman.providers.accounts import AccountsProvider

checks.run_round(force=True)
board = json.loads((store.root() / "checks.json").read_text())
(store.root() / "checks.json").unlink()


def call(path, payload=None, kind="application/json", origin=None, raw=None):
    headers = {"X-Board-Token": token}
    data = raw if raw is not None else (json.dumps(payload).encode() if payload is not None else None)
    if data is not None:
        headers["Content-Type"] = kind
        headers["Origin"] = origin or base
    req = urllib.request.Request(base + path, data=data, headers=headers, method="POST" if data else "GET")
    try:
        with urllib.request.urlopen(req) as res:
            return res.status, json.loads(res.read())
    except urllib.error.HTTPError as exc:
        return exc.code, json.loads(exc.read() or b"{}")


def until(check, what):
    for _ in range(600):
        if check():
            return True
        time.sleep(0.05)
    print("timed out:", what)
    return False


def checking():
    return call("/host/api/accounts")[1]["accounts"]["data"]["checking"]


def same(entry):
    entry = dict(entry, checked_at=None)
    if entry["usage"]:
        entry["usage"] = dict(entry["usage"], updated_at=None)
    return entry


host = subprocess.Popen([os.environ["HOST_BIN"], "--port", "0", "--no-open"],
                        stderr=subprocess.PIPE, text=True, env={**os.environ, "PULLMAN_PYTHON": "python3"})
base, token = host.stderr.readline().split(" at ", 1)[1].strip().split("/?t=")
status, first = call("/host/api/accounts")
panel = first["accounts"]
print("read", status, panel["name"], panel["ok"], panel["data"]["checking"],
      [(p["id"], p["in_use"], [a["state"] for a in p["accounts"]]) for p in panel["data"]["providers"]])
until(lambda: not checking(), "the host's round")
hosted = json.loads((store.root() / "checks.json").read_text())
print("same checks", sorted(hosted) == sorted(board), all(same(hosted[k]) == same(board[k]) for k in board))
print("states", sorted((k, v["state"], v["email"]) for k, v in hosted.items()))
print("private", oct(stat.S_IMODE((store.root() / "checks.json").stat().st_mode)), oct(stat.S_IMODE(store.root().stat().st_mode)))
mine = AccountsProvider()
drawn = mine.read()
print("board idle", mine.checker.running(), drawn["checking"])
print("same panel", call("/host/api/accounts")[1]["accounts"]["data"]["providers"] == drawn["providers"])
print("no identity", "identity" not in json.dumps(call("/host/api/accounts")[1]))
print("refresh", *call("/host/api/accounts", {"op": "refresh"}))
until(lambda: not checking(), "the forced round")
print("refused", call("/host/api/accounts", {"op": "refresh"}, origin="http://evil.example")[0],
      call("/host/api/accounts", raw=b"op=refresh", kind="application/x-www-form-urlencoded")[0],
      call("/host/api/accounts", {"op": "paint"})[0])

# A switch asks every running board: one that moves its sessions, one with accounts off, and
# one older than the request. The boards that are not running are not asked.
asked = []


def moved(kind, previous, drivers):
    asked.append((kind, previous))
    return ActionResult(True, 0, "m", []), 2


server.take_host_switch = moved
held = []


def hold(name, url):
    lock = state.state_root() / name / "board.lock"
    lock.parent.mkdir(parents=True, exist_ok=True)
    lock.write_text(json.dumps({"pid": os.getpid(), "name": name, "url": url, "started_at": 1}))
    fd = os.open(lock, os.O_RDWR)
    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    held.append(fd)


def serve(name, accounts):
    on = {route: True for route in features.ROUTE_FEATURES.values()}
    board = types.SimpleNamespace(cfg=types.SimpleNamespace(name=name), features=on, accounts=accounts, forget_snapshot=lambda: None)
    state.adopt(state.default_dir(name))
    httpd = server.BoardServer(("127.0.0.1", 0), board, f"{name}-tok", False)
    threading.Thread(target=httpd.serve_forever, daemon=True).start()
    hold(name, httpd.url)


class Old(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = b'{"error": "not found"}'
        self.send_response(404)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


serve("acme", object())
serve("zeta", None)
old = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Old)
threading.Thread(target=old.serve_forever, daemon=True).start()
hold("old", f"http://127.0.0.1:{old.server_address[1]}/?t=x")


def picked(kind):
    return json.loads((store.root() / "accounts.json").read_text())["in_use"].get(kind, {}).get("id")


use = {"op": "use", "provider": "claude"}
print("switch", *call("/host/api/accounts", {**use, "account": "claude-cccccc"}))
print("asked", asked, picked("claude"))
print("again", *call("/host/api/accounts", {**use, "account": "claude-cccccc"}), asked == [("claude", "work@example.org")])
print("first", *call("/host/api/accounts", {"op": "use", "provider": "codex", "account": "codex-bbbbbb"}))
# Switching back prepares the added account's folder as a board's `prepare` would.
claude_home = pathlib.Path.home()
(claude_home / ".claude.json").write_text(json.dumps(
    {"theme": "dark", "hasCompletedOnboarding": True, "mcpServers": {"a": {"command": "x"}}}))
(claude_home / ".claude" / "settings.json").write_text("{}")
folder = store.root() / "accounts" / "claude" / "claude-aaaaaa"
print("back", call("/host/api/accounts", {**use, "account": "claude-aaaaaa"})[1]["message"], picked("claude"))
twin = store.root() / "accounts" / "claude" / "claude-twin"
twin.mkdir()
PROVIDERS["claude"].prepare(twin)


def made(home):
    links = {e.name: os.readlink(e) for e in home.iterdir() if e.is_symlink()}
    return links, (home / ".claude.json").read_text()


print("prepared", made(folder) == made(twin), sorted(made(folder)[0])[:3], os.readlink(folder / "settings.json"))
(store.root() / "accounts" / "claude" / "claude-cccccc" / ".login").unlink()
print("no switch", call("/host/api/accounts", {**use, "account": "claude-cccccc"}),
      call("/host/api/accounts", {**use, "account": "claude-gone"}),
      call("/host/api/accounts", {**use, "account": "claude"}),
      call("/host/api/accounts", {"op": "use", "provider": "codex", "account": "codex"}),
      call("/host/api/accounts", {**use, "account": "claude-cccccc"}, origin="http://evil.example")[0],
      picked("claude"), picked("codex"))
host.terminate()
print("stopped", host.wait(timeout=10))
PY
)
expect "read 200 accounts True True [('claude', 'claude-aaaaaa', ['unchecked', 'unchecked']), ('codex', 'codex-bbbbbb', ['unchecked'])]" \
    "the host serves every account in the board's panel shape, and a page's read starts the checks that are due"
expect "same checks True True" "the host's check leaves the same file a board's check does"
expect "states [('claude-aaaaaa', 'ok', 'work@example.org'), ('claude-cccccc', 'ok', 'home@example.org'), ('codex-bbbbbb', 'ok', 'other@example.org')]" \
    "every account of both agents is checked, and never the terminal's own login"
expect "private 0o600 0o700" "the checks stay readable by their owner only"
expect "board idle False False" "a board under the host starts no check of its own"
expect "same panel True" "and draws the same accounts the host serves"
expect "no identity True" "an account's identity never leaves the host"
expect "refresh 200 {'ok': True, 'message': \"checking every account's limits\"}" "Check now asks the host"
expect "refused 403 415 400" "the host takes only a JSON POST from its own page, and only the actions it does"
expect "switch 200 {'ok': True, 'message': 'switched to home@example.org. New sessions start on it now, and the 2 running sessions in acme move over one by one as each finishes what it is doing. old did not answer, so it takes the switch on at its next poll. zeta refused: accounts are off in the board config'}" \
    "a switch in the host asks every running board to move its sessions, and names the ones that did not"
expect "asked [('claude', 'work@example.org')] claude-cccccc" "the board is told which account was left, and every board reads the new pick"
expect "again 200 {'ok': True, 'message': 'home@example.org is already in use'} True" "switching to the account in use asks no board"
expect "first 200 {'ok': True, 'message': 'other@example.org is already in use'}" "the first account added is in use until another is picked"
expect "back switched to work@example.org. New sessions start on it now, and the 2 running sessions in acme move over one by one as each finishes what it is doing. old did not answer, so it takes the switch on at its next poll. zeta refused: accounts are off in the board config claude-aaaaaa" \
    "switching to an added account works the same"
expect "prepared True ['file-history', 'plans', 'projects'] $HOME/.claude/settings.json" \
    "and links and fills its folder exactly as a board's switch does"
expect "no switch (409, {'error': 'home@example.org is signed out. Run \`pullman accounts login claude-cccccc\` first'}) (409, {'error': 'that account is not in the list any more'}) (409, {'error': 'that account is not in the list any more'}) (409, {'error': 'that account is not in the list any more'}) 403 claude-aaaaaa None" \
    "an account no session could run on, a removed one, the terminal's own login of either agent, or another page's ask switches nothing"
expect "stopped 0" "the host stops cleanly"

section "signing in through the host"
# The host runs the page's sign-ins as a board does, against the same stand-ins. Codex's page is
# opened by the host, and this notes it. Claude opens its own.
cat >"$HOME/bin/browser" <<'PY'
#!/usr/bin/env python3
import json, os, pathlib, sys

with (pathlib.Path.home() / "opened").open("a") as log:
    log.write(json.dumps([sys.argv[1:], os.getpgrp() == os.getpid()]) + "\n")
PY
chmod +x "$HOME/bin/browser"
out=$(HOST_BIN="$HOST_BIN" PYTHONPATH="$BOARD" python3 - 2>&1 <<'PY'
import json, os, pathlib, shutil, stat, subprocess, time, urllib.error, urllib.request
from pullman import state
from pullman.accounts import checks, store

home = pathlib.Path.home()
heard = []


class Host:
    def __init__(self, sign_in_as, browser=str(home / "bin/browser")):
        env = {**os.environ, "PULLMAN_PYTHON": "python3", "FAKE": "browser",
               "SIGN_IN_AS": sign_in_as, "BROWSER": browser}
        self.proc = subprocess.Popen([os.environ["HOST_BIN"], "--port", "0", "--no-open"],
                                     stderr=subprocess.PIPE, text=True, env=env)
        first = self.proc.stderr.readline()
        heard.append(first)
        self.base, self.token = first.split(" at ", 1)[1].strip().split("/?t=")

    def call(self, payload=None, origin=None):
        headers = {"X-Board-Token": self.token}
        data = None if payload is None else json.dumps(payload).encode()
        if data is not None:
            headers["Content-Type"] = "application/json"
            headers["Origin"] = origin or self.base
        req = urllib.request.Request(self.base + "/host/api/accounts", data=data, headers=headers,
                                     method="POST" if data else "GET")
        try:
            with urllib.request.urlopen(req) as res:
                return res.status, json.loads(res.read())
        except urllib.error.HTTPError as exc:
            return exc.code, json.loads(exc.read() or b"{}")

    def said(self, **payload):
        status, body = self.call(payload)
        return f"{status} {body.get('message') or body.get('error')}"

    def shown(self):
        return self.call()[1]["sign_in"]

    def step(self, name):
        return until(lambda: (s := self.shown()) and s["step"] == name and s, name)

    def stop(self):
        self.proc.terminate()
        code = self.proc.wait(timeout=60)
        heard.append(self.proc.stderr.read())
        return code


def until(check, what):
    # Generous, for a machine under heavy load.
    for _ in range(3000):
        if found := check():
            return found
        time.sleep(0.05)
    raise SystemExit("never: " + what)


def homes(provider):
    return sorted(p.name for p in (store.root() / "accounts" / provider).glob("*"))


def listed():
    return [a["id"] for a in json.loads((store.root() / "accounts.json").read_text())["accounts"]]


# Claude: its page takes a pasted code, and the account is added with its first check.
host = Host("page@example.org")
had = homes("claude")
print("add", host.said(op="add", provider="claude"))
at = until(lambda: (s := host.shown()) and s["takes_code"] and s, "a page that takes a code")
print("waiting", at["step"], at["url"], at["account"])
print("bad code", host.said(op="code", code="two\nlines"), host.call({"op": "code", "code": "right"}, origin="http://evil.example")[0])
print("code", host.said(op="code", code=" right "))
done = host.step("done")
print("done", done["email"], done["signed"] in listed())
row = until(lambda: checks.read().get(done["signed"]), "its first check")
print("checked", row["state"], row["email"])
print("late code", host.said(op="code", code="right"))
print("closed", host.said(op="cancel"), host.shown())
folder = store.root() / "accounts/claude" / done["signed"]
print("folder", len(homes("claude")) == len(had) + 1, oct(stat.S_IMODE(folder.stat().st_mode)), (folder / "projects").is_symlink())
print("in use", host.said(op="remove", provider="claude", account="claude-aaaaaa"))
print("removed", host.said(op="remove", provider="claude", account=done["signed"]), homes("claude") == had, done["signed"] in listed())
print("stopped", host.stop())

# A refused code and a login already listed leave no account and no folder. Neither does a
# sign-in still waiting when the host stops.
host = Host("work@example.org")
before = homes("claude"), listed()
host.said(op="add", provider="claude")
until(lambda: (s := host.shown()) and s["takes_code"], "a code")
host.said(op="code", code="wrong")
print("refused", host.step("failed")["error"])
host.said(op="add", provider="claude")
until(lambda: (s := host.shown()) and s["takes_code"], "a code")
host.said(op="code", code="repeat-fake-code#fake-state")
print("repeated", host.step("failed")["error"], "fake-" in json.dumps(host.call()[1]))
host.said(op="add", provider="claude")
until(lambda: (s := host.shown()) and s["takes_code"], "a code")
host.said(op="code", code="right")
print("already", host.step("already_added")["error"], (homes("claude"), listed()) == before)
host.said(op="add", provider="claude")
until(lambda: len(homes("claude")) > len(before[0]), "a folder")
asked = time.monotonic()
code = host.stop()
# The host waits 5 s at most, which a loaded machine can use up.
print("stopped mid sign-in", code, (homes("claude"), listed()) == before or time.monotonic() - asked >= 5)
for late in set(homes("claude")) - set(before[0]):
    shutil.rmtree(store.root() / "accounts/claude" / late)

# Codex: the host opens ChatGPT's page, and an account signs in again in place.
host = Host("page@example.org")
opened = home / "opened"


def launches(count):
    # The page can appear before its opener runs. Wait for complete records only.
    text = None

    def records():
        nonlocal text
        text = opened.read_text() if opened.exists() else None
        if text and text.endswith("\n") and text.count("\n") >= count:
            return [json.loads(line) for line in text.splitlines()]

    try:
        return until(records, f"browser launch {count}")
    except (SystemExit, OSError, ValueError):
        print(f"browser launch {count} failed, last record file contents {text!r}")
        host.stop()
        raise


def finish(error):
    # Renamed into place, since the stand-in would take a file not written yet for a success.
    (home / "finishing").write_text(error)
    (home / "finishing").rename(home / "finish")


host.said(op="add", provider="codex")
at = until(lambda: (s := host.shown()) and s["url"] and s, "the page")
print("codex page", at["url"], at["takes_code"], launches(1))
print("no code", host.said(op="code", code="right"))
finish("")
added = host.step("done")["signed"]
print("stopped before template", host.stop())
# Look up the stand-in on PATH so a space in the sandbox path stays out of the template.
host = Host("page@example.org", browser=":browser --new %s")
host.said(op="sign_in", provider="codex", account=added)
until(lambda: (s := host.shown()) and s["account"] == added and s["url"], "the page again")
print("browser launches", launches(2))
finish("access denied")
print("again", host.step("failed")["error"])
print("gone", host.said(op="remove", provider="codex", account=added),
      host.said(op="remove", provider="codex", account=added),
      host.said(op="remove", provider="codex", account="codex"),
      host.said(op="add", provider="gemini"),
      host.said(op="paint"))


# A sign-in again that works keeps the account's id, and notes who it is signed in as now.
def entries():
    held = json.loads((store.root() / "accounts.json").read_text())
    return {a["id"]: a for a in held["accounts"]}, held["in_use"]


renewed = "claude-cccccc"
(store.root() / "accounts/claude" / renewed / ".status.json").write_text('{"planTier": "pro"}')
old, picks = entries()
host.said(op="sign_in", provider="claude", account=renewed)
at = until(lambda: (s := host.shown()) and s["takes_code"] and s, "a code")
host.said(op="code", code="right")
done = host.step("done")
new, kept = entries()
print("renewing", at["account"], done["account"] == done["signed"] == renewed, done["email"])
print("renewed", [(e[renewed]["email"], e[renewed]["plan"]) for e in (old, new)])
print("the rest", sorted(new) == sorted(old), {**new, renewed: 0} == {**old, renewed: 0},
      new[renewed]["added_at"] == old[renewed]["added_at"], kept == picks, kept["claude"]["id"])
row = until(lambda: (r := checks.read().get(renewed)) and r["email"] == done["email"] and r, "its new check")
print("rechecked", row["state"], row["plan"])
print("stopped", host.stop())

# Accounts that pay by API usage: Claude signs in to its Console, and Codex takes a key.
host = Host("console@example.org")
before = homes("claude"), homes("codex"), listed()
print("console", host.said(op="add", provider="claude", api=True))
at = until(lambda: (s := host.shown()) and s["takes_code"] and s, "a code")
host.said(op="code", code="right")
paying = [host.step("done")]
print("console kind", at["api"], at["takes_key"])
print("key", host.said(op="add", provider="codex", api=True))
at = until(lambda: (s := host.shown()) and s["takes_key"] and s, "a key")
print("key page", at["api"], at["url"], host.said(op="code", code="sk-proj-***host1"))
host.said(op="code", code="sk-proj-fake0000000000host1")
paying.append(host.step("done"))
rows = [until(lambda: checks.read().get(p["signed"]), "its first check") for p in paying]
print("paying", [(r["state"], r["email"], r["plan"], r["usage"]["limits"], r["error"]) for r in rows])
print("plans", {p["id"]: p["api_plan"] for p in host.call()[1]["accounts"]["data"]["providers"]})
held = [store.root() / "accounts/codex" / paying[1]["signed"] / name for name in (".key", ".daemon")]
held[1].write_text(held[0].read_text())
for key, step in (("sk-refused-fake0000000host", "failed"), ("sk-proj-fake0000000000host2", "done"),
                  ("sk-proj-fake0000000000host3", "failed")):
    if key.endswith("host3"):
        held[0].with_name(".deaf").touch()
    host.said(op="sign_in", provider="codex", account=paying[1]["signed"])
    until(lambda: (s := host.shown()) and s["takes_key"], "a key again")
    slow = held[0].with_name(".slow")
    if step == "done":
        slow.touch()
    host.said(op="code", code=key)
    if step == "done":
        at = host.shown()
        print("storing", at["step"], at["takes_code"], at["takes_key"], host.said(op="cancel"), host.said(op="code", code=key),
              host.said(op="add", provider="codex", api=True),
              host.said(op="sign_in", provider="codex", account=paying[1]["signed"]))
        slow.unlink()
    at = host.step(step)
    print("new key", at["error"] or at["email"], [f.read_text()[-5:] for f in held])
# The first one's key, pasted into another account.
host.said(op="add", provider="codex", api=True)
until(lambda: (s := host.shown()) and s["takes_key"], "a key")
host.said(op="code", code="sk-proj-fake0000000000host4")
paying.insert(0, host.step("done"))
held = [store.root() / "accounts/codex" / paying[0]["signed"] / name for name in (".key", ".daemon")]
held[1].write_text(held[0].read_text())
host.said(op="sign_in", provider="codex", account=paying[0]["signed"])
until(lambda: (s := host.shown()) and s["takes_key"], "a key again")
host.said(op="code", code="sk-proj-fake0000000000host2")
print("taken key", host.step("already_added")["error"], [f.read_text()[-5:] for f in held])
for paid in paying:
    host.said(op="remove", provider=paid["provider"], account=paid["signed"])
print("paying gone", (homes("claude"), homes("codex"), listed()) == before)
print("stopped", host.stop())

# The account in use goes when it is the last one, and takes its pick with it. The first one
# added after it is in use at once, and may be the login the terminal has.
host = Host("own@example.org")


def claude():
    return next(p for p in host.call()[1]["accounts"]["data"]["providers"] if p["id"] == "claude")


def pick():
    return json.loads((store.root() / "accounts.json").read_text())["in_use"].get("claude")


print("another", host.said(op="remove", provider="claude", account="claude-cccccc"), pick()["id"])
print("last", host.said(op="remove", provider="claude", account="claude-aaaaaa"), pick(), claude()["in_use"], claude()["accounts"])
print("terminal", host.said(op="remove", provider="claude", account="claude"), host.said(op="sign_in", provider="claude", account="claude"))
host.said(op="add", provider="claude")
until(lambda: (s := host.shown()) and s["takes_code"], "a code")
host.said(op="code", code="right")
first = host.step("done")
print("first", first["email"], claude()["in_use"] == first["signed"], [a["id"] for a in claude()["accounts"]] == [first["signed"]], pick())
print("own login kept", (home / ".claude/.login").read_text())
print("stopped", host.stop())
everything = "".join(heard) + "".join(
    f.read_text(errors="replace") for f in [*(state.state_root() / ".host").glob("*"), *store.root().glob("*.json")] if f.is_file())
print("code kept nowhere", not any(c in everything for c in ("right", "repeat-fake-code", "sk-proj-fake")))
PY
)
expect "add 200 finish signing in to Claude in your browser" "adding a Claude account through the host starts its sign-in"
expect "waiting waiting https://claude.example/code None" "and the page reads Claude's own page from the host"
expect "bad code 400 that is not a sign-in code 403" "a code that is no code, or one from another page, is refused"
expect "code 200 passed the code on" "a pasted code goes to the sign-in"
expect "done page@example.org True" "and the account is added"
expect "checked ok page@example.org" "with its first check"
expect "late code 409 no sign-in is waiting for a code" "a code nobody waits for is refused"
expect "closed 200 closed the sign-in None" "closing the sign-in clears it"
expect "folder True 0o700 True" "the new account's folder is private and shares the conversations"
expect "in use 409 work@example.org is in use. Switch to another account first" "the account in use is not removed while another could take over"
expect "removed 200 removed page@example.org True False" "removing signs out and deletes the folder"
expect "refused That code was not accepted." "a refused code says why"
expect "repeated [sign-in code] ([sign-in code]) was not accepted. False" "a code Claude repeats in its error is masked"
expect "already work@example.org is already added True" "a login already listed adds nothing and leaves no folder"
expect "stopped mid sign-in 0 True" "a host that stops during a sign-in leaves no folder behind"
expect "codex page https://chatgpt.example/sign-in False [[['https://chatgpt.example/sign-in'], True]]" \
    "the host opens Codex's page in a separate process group and shows the URL"
expect "stopped before template 0" "the host stops before changing BROWSER"
expect "browser launches [[['https://chatgpt.example/sign-in'], True], [['--new', 'https://chatgpt.example/sign-in'], True]]" \
    "the template passes the flag and URL separately and the second opener leads its own process group"
expect "no code 409 no sign-in is waiting for a code" "a page that takes no code takes none"
expect "again access denied" "an account signs in again in place, and a refusal says why"
expect "gone 200 removed page@example.org 409 that account is not in the list any more 409 that account is not in the list any more 409 that agent is not installed 400 unknown account action" \
    "removing works once, never on the terminal's own login, and an unknown agent or action is refused"
expect "renewing claude-cccccc True page@example.org" "signing in again works through the host, on the same account"
expect "renewed [('home@example.org', 'Max 20x'), ('page@example.org', 'Pro')]" "its email and plan are the new login's"
expect "the rest True True True True claude-aaaaaa" "with no second entry, and every other account and the one in use as before"
expect "rechecked ok Pro" "and it is checked at once"
expect "console 200 finish signing in to Claude in your browser" "adding a Claude account that pays by usage starts its Console sign-in"
expect "console kind True False" "and the page reads which kind it is"
expect "key 200 paste an API key to sign in to Codex" "adding a Codex account that pays by usage asks for an API key"
expect "key page True https://platform.openai.com/api-keys 400 that key is shortened. The whole key is shown only once, when you make it" \
    "names the page that makes one, and refuses a shortened key"
expect "paying [('ok', 'console@example.org', 'API billing', [], ''), ('ok', 'sk-proj-***host1', 'API key', [], '')]" \
    "both are checked, without a limit to show"
expect "plans {'claude': 'API billing', 'codex': 'API key'}" "the page reads what such an account shows as its plan"
expect "new key Codex refused: [API key] is not allowed ['host1', 'host1']" "a key Codex refuses is not repeated, and the old one stays"
expect "storing waiting False False 409 the key is already being stored 409 no sign-in is waiting for a code 409 the key is already being stored 409 the key is already being stored" \
    "a key on its way in can be neither cancelled nor pasted twice, and no other sign-in replaces it"
expect "new key sk-proj-***host2 ['host2', 'host2']" "a new key also reaches the daemon that runs the account's sessions"
expect "new key Codex could not be asked: something else than a WebSocket answered ['host2', 'host2']" \
    "a daemon that does not answer as one keeps its key, and none is stored past it"
expect "taken key sk-proj-***host2 is already added ['host4', 'host4']" \
    "a key another account has is refused before it replaces the one held"
expect "paying gone True" "and all are removed again"
expect "another 200 removed page@example.org claude-aaaaaa" "removing another account keeps the one in use"
expect "last 200 removed work@example.org None None []" "the last Claude account can be removed while in use, which leaves none in use"
expect "terminal 409 that account is not in the list any more 409 that account is not in the list any more" \
    "the terminal's own Claude login is never signed in to or removed"
expect "first own@example.org True True None" "the first Claude account added is in use until another is picked, and may be the terminal's login"
expect "own login kept own@example.org" "which the terminal keeps"
expect "stopped 0" "the host stops cleanly after sign-ins"
expect "code kept nowhere True" "a pasted code or key is never logged by the host or written to its files"

section "the settings every repo shares, put in one file by the host"
out=$(HOST_BIN="$HOST_BIN" PULLMAN_STATE_ROOT="$(mktemp -d)" PYTHONPATH="$BOARD" python3 - 2>&1 <<'PY'
import contextlib, json, os, pathlib, subprocess, tempfile, threading, types, urllib.error, urllib.request
from pullman import features, server, settings, state

root = state.state_root()
own = {
    "acme": '{"mode": "night", "model":  "opus", "palette": "heather"}',
    "gizmo": '{"model": "haiku", "session_view": "agent", "prompts": "off"}',
}
for n, (name, text) in enumerate(own.items()):
    (root / name).mkdir(parents=True)
    (root / name / "settings.json").write_text(text)
    os.utime(root / name / "settings.json", (1000 + n, 1000 + n))
# Both have run here, and only acme runs now.
(root / "gizmo" / "board.lock").write_text('{"name": "gizmo"}')
state.adopt(root / "acme")
board = types.SimpleNamespace(
    cfg=types.SimpleNamespace(name="acme"), features={name: True for name in features.ROUTE_FEATURES.values()},
    lane_pool=lambda: None, forget_snapshot=lambda: None)
httpd = server.BoardServer(("127.0.0.1", 0), board, "board-tok", False)
threading.Thread(target=httpd.serve_forever, daemon=True).start()
state.hold(root / "acme", "acme", pathlib.Path(tempfile.mkdtemp()), url=httpd.url)
shared = root / ".host" / "settings.json"
print("before", settings.mode(), settings.model(), settings.shared())


@contextlib.contextmanager
def hosting():
    host = subprocess.Popen([os.environ["HOST_BIN"], "--port", "0", "--no-open"],
                            stderr=subprocess.PIPE, text=True, env={**os.environ, "PULLMAN_PYTHON": "python3"})
    base, token = host.stderr.readline().split(" at ", 1)[1].strip().split("/?t=")

    def call(path, payload=None):
        data = None if payload is None else json.dumps(payload).encode()
        req = urllib.request.Request(base + path, data=data, headers={
            "X-Board-Token": token, "Content-Type": "application/json", "Origin": base})
        try:
            with urllib.request.urlopen(req) as res:
                return res.status, res.read().decode()
        except urllib.error.HTTPError as exc:
            return exc.code, exc.read().decode()
    try:
        yield call
    finally:
        host.terminate()
        host.wait(timeout=60)


with hosting() as call:
    look = call("/host/theme.js")[1].splitlines()[0]
    print("made", json.loads(shared.read_text()))
    print("taken", settings.mode(), settings.model(), settings.session_view(), settings.palette(), settings.prompts())
    print("look", look)
    print("saved", call("/b/acme/api/settings", {"mode": "night"})[0], call("/host/theme.js")[1].splitlines()[0])
print("host gone", settings.mode(), settings.set_model("sonnet"), json.loads(shared.read_text())["model"])
kept = shared.read_bytes()
with hosting() as call:
    call("/host/api/boards")
    print("second start", shared.read_bytes() == kept)
    shared.write_text("{")
    status, body = call("/b/acme/api/settings", {"mode": "day"})
    print("damaged", status, str(shared) in json.loads(body)["error"], shared.read_text())
    print("plain look", "BOARD_THEME = {" in call("/host/theme.js")[1])
print("own files", all((root / name / "settings.json").read_bytes() == text.encode() for name, text in own.items()))
PY
)
expect "before night opus ()" "before any host ran, a board goes by its own file"
expect "made {'model': 'haiku', 'session_view': 'agent', 'moved': {'mode': {'from': None, 'others': {'acme': 'night'}}, 'model': {'from': 'gizmo', 'others': {'acme': 'opus'}}, 'session_view': {'from': 'gizmo', 'others': {}}}}" \
    "the host takes each shared setting from the board saved last, and the mode only when all agree"
expect "taken system haiku agent heather None" "a running board goes by them at once, and keeps its own theme and prompts"
expect "look window.BOARD_THEME = {\"mode\": \"system\"};" "the host's own pages take the shared mode"
expect "saved 200 window.BOARD_THEME = {\"mode\": \"night\"};" "a save through a board reaches them too"
expect "host gone night sonnet sonnet" "once the host stopped, the boards still share the file"
expect "second start True" "a second host start leaves the shared file alone"
expect "damaged 409 True {" "a save that meets a damaged file is refused with its name, and leaves it"
expect "plain look False" "and the host's pages then go by the browser"
expect "own files True" "no board's own file changed by a byte"

finish
