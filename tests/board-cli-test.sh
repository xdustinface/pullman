#!/usr/bin/env bash
# The `pullman` subcommands (commands.py): init, doctor, context, locate, open and stop.
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

T="$PULLMAN_TEST_HOME/cli"
FAKES="$T/bin"
mkdir -p "$FAKES"
export PATH="$FAKES:$PATH"

# `gh` answers `repo view` from $T/gh-repo.json when it exists, and `auth status`
# with success while $T/gh-logged-in exists.
cat >"$FAKES/gh" <<EOF
#!/bin/sh
case "\$1 \$2" in
"repo view") [ -f "$T/gh-repo.json" ] && cat "$T/gh-repo.json" && exit 0; exit 1 ;;
"auth status") [ -f "$T/gh-logged-in" ] && exit 0; echo "not logged in" >&2; exit 1 ;;
esac
echo "fake gh: refused \$*" >&2
exit 1
EOF
printf '#!/bin/sh\nexit 0\n' >"$FAKES/claude"
# Records the URL instead of opening a browser.
printf '#!/bin/sh\necho "$1" >>"%s/opened"\n' "$T" >"$FAKES/browser"
chmod +x "$FAKES"/*
export BROWSER="$FAKES/browser"

pullman() { python3 "$BOARD" "$@"; }

# Makes a repo at <dir> whose origin is <url> and whose remote default branch is <trunk>.
make_repo() {
    mkdir -p "$1"
    git -C "$1" init -q
    git -C "$1" commit -q --allow-empty -m init
    [ -n "$2" ] && git -C "$1" remote add origin "$2"
    [ -n "$3" ] && git -C "$1" symbolic-ref refs/remotes/origin/HEAD "refs/remotes/origin/$3"
    return 0
}

section "init infers the repo from the git remote when gh cannot"

REPO="$T/rocket"
make_repo "$REPO" "git@github.com:acme/rocket.git" develop
out="$(cd "$REPO" && pullman init --yes 2>&1)"
rc=$?
[ "$rc" = 0 ] && pass "it succeeds" || fail "init exited $rc: $out"
CFG="$REPO/.pullman.toml"
grep -qx 'name = "rocket"' "$CFG" && pass "the name is the repo's" || fail "name: $(cat "$CFG")"
grep -qx 'repo = "acme/rocket"' "$CFG" && pass "the repo comes from the remote" || fail "repo: $(cat "$CFG")"
grep -qx 'trunk = "develop"' "$CFG" && pass "the trunk is the remote's default branch" ||
    fail "trunk: $(cat "$CFG")"
grep -qx 'permission_mode = "default"' "$CFG" && pass "--yes keeps prompts on" ||
    fail "mode: $(cat "$CFG")"
[ "$(grep -cv '^#\|^$' "$CFG")" -le 6 ] && pass "it stays short" || fail "too long: $(cat "$CFG")"

section "init refuses to overwrite a config without --force"

echo "# mine" >>"$CFG"
before="$(cat "$CFG")"
out="$(cd "$REPO" && pullman init --yes 2>&1)"
rc=$?
[ "$rc" = 1 ] && pass "it exits 1" || fail "init exited $rc: $out"
[ "$(cat "$CFG")" = "$before" ] && pass "and leaves the file alone" || fail "the file changed"
printf '%s' "$out" | contains -- "--force" && pass "and names --force" || fail "message: $out"
(cd "$REPO" && pullman init --yes --force --permission-mode acceptEdits >/dev/null 2>&1)
grep -q '# mine' "$CFG" && fail "--force kept the old file" || pass "--force overwrites it"
grep -qx 'permission_mode = "acceptEdits"' "$CFG" && pass "with the mode --permission-mode names" ||
    fail "mode: $(cat "$CFG")"

section "init prefers gh, and makes the repo's name a board name"

GHREPO="$T/gh-repo"
make_repo "$GHREPO" "" ""
echo '{"nameWithOwner":"acme/Rocket_App","defaultBranchRef":{"name":"trunk"}}' >"$T/gh-repo.json"
(cd "$GHREPO" && pullman init --yes >/dev/null 2>&1)
grep -qx 'name = "rocket-app"' "$GHREPO/.pullman.toml" && pass "the name is a slug of gh's" ||
    fail "name: $(cat "$GHREPO/.pullman.toml")"
grep -qx 'repo = "acme/Rocket_App"' "$GHREPO/.pullman.toml" && grep -qx 'trunk = "trunk"' "$GHREPO/.pullman.toml" &&
    pass "the repo and trunk are gh's" || fail "gh: $(cat "$GHREPO/.pullman.toml")"
rm -f "$T/gh-repo.json"

section "init without a GitHub remote leaves [github] commented out"

LOCAL="$T/local-only"
make_repo "$LOCAL" "" ""
out="$(cd "$LOCAL" && pullman init --yes 2>&1)"
grep -q '^\[github\]' "$LOCAL/.pullman.toml" && fail "an active [github]: $(cat "$LOCAL/.pullman.toml")" ||
    pass "no active [github]"
grep -qx '# \[github\]' "$LOCAL/.pullman.toml" && pass "but one to uncomment" ||
    fail "no commented [github]: $(cat "$LOCAL/.pullman.toml")"
printf '%s' "$out" | contains "found no GitHub repo" && pass "and says so" || fail "message: $out"

out="$(cd "$T" && pullman init --yes 2>&1)"
rc=$?
[ "$rc" = 2 ] && [ ! -e "$T/.pullman.toml" ] && pass "outside a checkout it refuses" ||
    fail "init outside a checkout exited $rc: $out"

section "init --personal writes the personal file the board reads"

PERSONAL_REPO="$T/payload"
make_repo "$PERSONAL_REPO" "https://github.com/acme/payload.git" ""
(cd "$PERSONAL_REPO" && pullman init --yes --personal >/dev/null 2>&1)
PERSONAL="$HOME/.config/pullman/payload.toml"
[ -f "$PERSONAL" ] && pass "it writes ~/.config/pullman/<repo>.toml" || fail "no $PERSONAL"
[ ! -e "$PERSONAL_REPO/.pullman.toml" ] && pass "and nothing in the repo" || fail "it wrote into the repo"
grep -qx 'trunk = "main"' "$PERSONAL" && pass "the trunk defaults to main" || fail "trunk: $(cat "$PERSONAL")"
out="$(cd "$PERSONAL_REPO" && pullman doctor --json 2>&1)"
printf '%s' "$out" | python3 -c '
import json, sys
report = json.load(sys.stdin)
assert report["config"] == sys.argv[1], report["config"]
assert report["name"] == "payload", report["name"]
' "$PERSONAL" && pass "and doctor reads it from the repo" || fail "doctor: $out"
out="$(cd "$PERSONAL_REPO" && pullman doctor --json --state-dir "$T/elsewhere" 2>&1)"
printf '%s' "$out" | python3 -c '
import json, sys
assert json.load(sys.stdin)["state_dir"] == sys.argv[1]
' "$T/elsewhere" && pass "and reports the state directory --state-dir names" || fail "doctor --state-dir: $out"
out="$(cd "$PERSONAL_REPO" && pullman init --yes --personal 2>&1)"
[ $? = 1 ] && pass "a second --personal refuses too" || fail "second --personal: $out"
out="$(cd "$PERSONAL_REPO" && pullman init --yes 2>&1)"
rc=$?
[ "$rc" = 1 ] && [ ! -e "$PERSONAL_REPO/.pullman.toml" ] && printf '%s' "$out" | contains "$PERSONAL" &&
    pass "init refuses to put a repo file in front of the personal one, naming it" ||
    fail "init over a personal config exited $rc: $out"

section "init asks for the permission mode on a terminal"

TTY_REPO="$T/tty"
make_repo "$TTY_REPO" "git@github.com:acme/tty.git" ""
# `input` reads the terminal, so the answers go through a pseudo-terminal.
if python3 - "$BOARD" "$TTY_REPO" <<'PY'; then
import os, pty, subprocess, sys, time
board, repo = sys.argv[1], sys.argv[2]
leader, follower = pty.openpty()
proc = subprocess.Popen(
    [sys.executable, board, "init"], cwd=repo, stdin=follower, stdout=follower, stderr=follower
)
os.close(follower)
seen = b""
def wait_for(text):
    global seen
    deadline = time.time() + 20
    while text not in seen and time.time() < deadline:
        seen += os.read(leader, 4096)
    assert text in seen, seen
wait_for(b"Permission mode [default]: ")
os.write(leader, b"9\n")
wait_for(b"Pick a number")
os.write(leader, b"2\n")
proc.wait(timeout=20)
assert proc.returncode == 0, seen
PY
    pass "it re-asks after a wrong answer"
else
    fail "the prompt did not run as expected"
fi
grep -qx 'permission_mode = "acceptEdits"' "$TTY_REPO/.pullman.toml" && pass "and writes the chosen mode" ||
    fail "mode: $(cat "$TTY_REPO/.pullman.toml" 2>&1)"

section "doctor says what is on, off and broken"

touch "$T/gh-logged-in"
out="$(cd "$REPO" && pullman doctor 2>&1)"
rc=$?
[ "$rc" = 0 ] && pass "exit 0 when nothing is broken" || fail "doctor exited $rc: $out"
printf '%s' "$out" | contains "$CFG" && pass "it names the file it read" || fail "no config path: $out"
printf '%s\n' "$out" | contains -E '^on +github +acme/rocket on develop' && pass "github is on" ||
    fail "github: $out"
printf '%s\n' "$out" | contains -E '^off +lanes +not configured' && pass "lanes are off" || fail "lanes: $out"

rm "$T/gh-logged-in"
out="$(cd "$REPO" && pullman doctor 2>&1)"
rc=$?
[ "$rc" = 1 ] && pass "exit 1 when gh is not logged in" || fail "doctor exited $rc: $out"
printf '%s\n' "$out" | contains -E '^broken +github +gh is not logged in' && pass "and github is broken" ||
    fail "github: $out"
touch "$T/gh-logged-in"

cat >>"$CFG" <<'EOF'

[accounts]
command = "tools/accounts"

[trunk_red]
script = "trunk-red.py"
EOF
touch "$REPO/trunk-red.py"
out="$(cd "$REPO" && pullman doctor --json 2>&1)"
rc=$?
[ "$rc" = 1 ] && pass "exit 1 when a configured script is missing" || fail "doctor exited $rc: $out"
printf '%s' "$out" | python3 -c '
import json, sys
report = json.load(sys.stdin)
checks = {c["name"]: c for c in report["checks"]}
assert report["ok"] is False
assert checks["accounts"]["state"] == "broken", checks["accounts"]
assert checks["accounts"]["detail"].endswith("tools/accounts does not exist"), checks["accounts"]
assert checks["trunk_red"]["state"] == "on", checks["trunk_red"]
assert checks["lanes"] == {"name": "lanes", "state": "off", "detail": "not configured"}
assert checks["claude"] == {"name": "claude", "state": "on", "detail": checks["claude"]["detail"]}
assert checks["claude"]["detail"].startswith("permission mode acceptEdits"), checks["claude"]
assert report["permission_mode"] == "acceptEdits", report["permission_mode"]
' && pass "--json reports the missing account tool as broken, the rest as on or off" ||
    fail "doctor --json: $out"

OVERLAY="$HOME/.config/pullman/rocket.toml"
printf '[claude]\npermission_mode = "plan"\n' >"$OVERLAY"
out="$(cd "$REPO" && pullman doctor 2>&1)"
printf '%s\n' "$out" | contains -x "config     $CFG" && printf '%s\n' "$out" | contains -x "overlay    $OVERLAY" &&
    pass "the personal file merged over the project's is listed after it" || fail "doctor: $out"
out="$(cd "$REPO" && pullman doctor --json 2>&1)"
printf '%s' "$out" | python3 -c '
import json, sys
report = json.load(sys.stdin)
assert report["config"] == sys.argv[1], report["config"]
assert report["sources"] == sys.argv[1:], report["sources"]
assert report["permission_mode"] == "plan", report["permission_mode"]
' "$CFG" "$OVERLAY" && pass "--json lists both in merge order" || fail "doctor --json: $out"
rm "$OVERLAY"

# Everything on PATH except the sandbox's own tools, among them the fake zmx.
NO_ZMX="$FAKES:$(printf '%s' "$PATH" | tr ':' '\n' | grep -vx "$PULLMAN_TEST_HOME/bin" | grep -vx "$FAKES" | paste -sd: -)"
out="$(cd "$GHREPO" && PATH="$NO_ZMX" pullman doctor 2>&1)"
rc=$?
[ "$rc" = 1 ] && printf '%s\n' "$out" | contains -E '^broken +sessions +zmx is not on PATH' &&
    pass "a missing zmx breaks sessions" || fail "doctor without zmx exited $rc: $out"

out="$(cd "$T" && pullman doctor --json 2>&1)"
rc=$?
[ "$rc" = 1 ] && printf '%s' "$out" | contains '"error": "no board config found' &&
    pass "no config at all is exit 1, and says so" || fail "doctor without a config exited $rc: $out"

section "context prints what the config says, with no board running"

CTX="$T/context"
make_repo "$CTX" "" ""
git -C "$CTX" worktree add -q "$T/context-wt" -b side
cat >"$CTX/.pullman.toml" <<'EOF'
name = "probe"

[github]
repo = "acme/rocket"
trunk = "develop"
trunk_patterns = ["v*-dev", "release/*"]

[gate]
run = "just gate"
labels = ["fast", "full"]

[trunk_red]
script = "scripts/trunk-red.py"
EOF
CTX_OVERLAY="$HOME/.config/pullman/probe.toml"
printf '[gate]\nrun = "just gate --all"\n' >"$CTX_OVERLAY"
CTX_ROOT="$(cd "$CTX" && pwd -P)"
out="$(cd "$T/context-wt" && pullman context 2>&1)"
rc=$?
[ "$rc" = 0 ] && pass "exit 0" || fail "context exited $rc: $out"
want="name: probe
state_dir: $PULLMAN_STATE_ROOT/probe
root: $CTX_ROOT
trunk: develop
trunk_patterns: v*-dev, release/*
gate.run: just gate --all
gate.labels: fast, full
trunk_red.script: scripts/trunk-red.py
sources: $CTX_ROOT/.pullman.toml, $CTX_OVERLAY"
[ "$out" = "$want" ] && pass "from a linked worktree, key: value lines naming the main checkout" ||
    fail "context: $(printf '%s' "$out" | tr '\n' '|') wanted $(printf '%s' "$want" | tr '\n' '|')"

out="$(cd "$T" && pullman context --json --config "$CTX/.pullman.toml" --state-dir "$T/ctx-state" 2>&1)"
printf '%s' "$out" | python3 -c '
import json, sys
got = json.load(sys.stdin)
root, overlay, state_dir = sys.argv[1:]
assert got == {
    "name": "probe",
    "state_dir": state_dir,
    "root": root,
    "trunk": "develop",
    "trunk_patterns": ["v*-dev", "release/*"],
    "gate": {"run": "just gate --all", "labels": ["fast", "full"]},
    "trunk_red": {"script": "scripts/trunk-red.py"},
    "sources": [root + "/.pullman.toml", overlay],
}, got
' "$CTX_ROOT" "$CTX_OVERLAY" "$T/ctx-state" && pass "--json takes --config and --state-dir" ||
    fail "context --json: $out"
rm "$CTX_OVERLAY"

printf 'name = "bare"\n' >"$CTX/.pullman.toml"
out="$(cd "$CTX" && pullman context --json 2>&1)"
printf '%s' "$out" | python3 -c '
import json, sys
got = json.load(sys.stdin)
assert got["trunk"] is None and got["trunk_patterns"] == [], got
assert got["gate"] == {"run": None, "labels": []} and got["trunk_red"] == {"script": None}, got
' && pass "an unconfigured section reads as null or empty, never a made-up default" ||
    fail "context --json bare: $out"
out="$(cd "$CTX" && pullman context 2>&1)"
printf '%s\n' "$out" | contains -x "gate.run:" && printf '%s\n' "$out" | contains -x "trunk:" &&
    pass "and as an empty value in the text" || fail "context bare: $out"

printf 'name = "Not A Name"\n' >"$CTX/.pullman.toml"
out="$(cd "$CTX" && pullman context 2>&1)"
rc=$?
[ "$rc" = 2 ] && printf '%s' "$out" | contains "$CTX_ROOT/.pullman.toml: name" &&
    pass "a bad config is exit 2, naming the file" || fail "context with a bad config exited $rc: $out"
out="$(cd "$CTX" && pullman context --bogus 2>&1)"
[ $? = 2 ] && pass "bad usage is exit 2" || fail "context --bogus: $out"

section "locate, open and stop find the board by its lock"

# The board for $GHREPO is named rocket-app, so its lock is under the sandbox's state root.
LOCK_DIR="$PULLMAN_STATE_ROOT/rocket-app"
mkdir -p "$LOCK_DIR"

in_repo() { (cd "$GHREPO" && pullman "$@" 2>&1); }

out="$(in_repo locate)"
[ $? = 1 ] && printf '%s' "$out" | contains "no board named rocket-app is running" &&
    pass "no lock: locate exits 1 and says so" || fail "locate without a lock: $out"

# A lock a dead board left, and one naming a live process that never took the lock.
sleep 300 &
INNOCENT=$!
disown "$INNOCENT"
on_exit "kill $INNOCENT 2>/dev/null"
for pid in 999999 "$INNOCENT"; do
    printf '{"pid": %s, "url": "http://127.0.0.1:1/?token=x"}' "$pid" >"$LOCK_DIR/board.lock"
    out="$(in_repo locate)"
    [ $? = 1 ] && pass "an unheld lock naming pid $pid is no board" || fail "locate: $out"
    out="$(in_repo stop)"
    [ $? = 1 ] && pass "and stop refuses it" || fail "stop: $out"
done
kill -0 "$INNOCENT" 2>/dev/null && pass "the live process it named was not signalled" ||
    fail "stop killed a process that held no lock"

# Holds the lock as a serving board does, with <url> or none yet.
start_holder() {
    rm -f "$T/held"
    PYTHONPATH="$BOARD" python3 -c '
import pathlib, sys, time
from pullman import state
state.hold(pathlib.Path(sys.argv[1]), "rocket-app", pathlib.Path(sys.argv[2]), url=sys.argv[3] or None)
pathlib.Path(sys.argv[4]).touch()
time.sleep(300)
' "$LOCK_DIR" "$GHREPO" "$1" "$T/held" &
    HOLDER=$!
    disown "$HOLDER"
    on_exit "kill $HOLDER 2>/dev/null"
    for _ in $(seq 100); do [ -e "$T/held" ] && break; sleep 0.1; done
}

URL="http://127.0.0.1:4321/?token=abcdefghijklmnop"
start_holder "$URL"
out="$(in_repo locate)"
[ $? = 0 ] && [ "$out" = "$URL" ] && pass "a held lock: locate prints the URL" || fail "locate: $out"
out="$(in_repo locate --json)"
printf '%s' "$out" | python3 -c '
import json, sys
lock = json.load(sys.stdin)
assert lock["pid"] == int(sys.argv[1]), lock
assert lock["url"] == sys.argv[2] and lock["name"] == "rocket-app", lock
assert lock["root"] and lock["started_at"], lock
' "$HOLDER" "$URL" && pass "--json prints the lock's fields" || fail "locate --json: $out"
out="$(cd "$T" && pullman locate --config "$GHREPO/.pullman.toml" --state-dir "$T/elsewhere" 2>&1)"
[ $? = 1 ] && pass "--state-dir looks where it is told" || fail "locate --state-dir: $out"

out="$(in_repo open)"
[ $? = 0 ] && [ "$(cat "$T/opened" 2>/dev/null)" = "$URL" ] && pass "open hands the URL to the browser" ||
    fail "open: $out, opened $(cat "$T/opened" 2>&1)"

out="$(in_repo stop)"
rc=$?
[ "$rc" = 0 ] && printf '%s' "$out" | contains "stopped the board named rocket-app (pid $HOLDER)" &&
    pass "stop ends the holder and reports it" || fail "stop exited $rc: $out"
kill -0 "$HOLDER" 2>/dev/null && fail "the holder is still alive" || pass "the holder is gone"
out="$(in_repo locate)"
[ $? = 1 ] && pass "and locate no longer finds it" || fail "locate after stop: $out"

start_holder ""
out="$(in_repo locate)"
[ $? = 1 ] && printf '%s' "$out" | contains "is starting, no URL yet" &&
    pass "a board without a URL yet is reported as starting" || fail "locate while starting: $out"
out="$(in_repo stop)"
[ $? = 0 ] && pass "and can still be stopped" || fail "stop while starting: $out"

section "a bare pullman still serves, and stop ends it"

(cd "$LOCAL" && exec python3 "$BOARD" --no-open --port 0 >"$T/serve.log" 2>&1) &
SERVER=$!
disown "$SERVER"
on_exit "kill $SERVER 2>/dev/null"
for _ in $(seq 150); do
    url="$(cd "$LOCAL" && pullman locate 2>/dev/null)" && break
    sleep 0.1
done
case "${url:-}" in
http://127.0.0.1:*) pass "locate finds the served board's URL" ;;
*) fail "locate never found the board: $(cat "$T/serve.log")" ;;
esac
out="$(cd "$LOCAL" && pullman stop 2>&1)"
[ $? = 0 ] && ! kill -0 "$SERVER" 2>/dev/null && pass "stop ends it" || fail "stop: $out"


out="$(cd "$GHREPO" && pullman --help 2>&1)"
printf '%s' "$out" | contains -- "--no-open" && printf '%s' "$out" | contains "commands: init, doctor" &&
    pass "--help is the board's, naming the commands" || fail "--help: $out"

finish
