#!/usr/bin/env bash
# The `pullman` subcommands (commands.py): init, doctor, context, locate, open, stop, restart,
# request, app and host.
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

T="$PULLMAN_TEST_HOME/cli"
FAKES="$T/bin"
mkdir -p "$FAKES"
export PATH="$FAKES:$PATH"

# `gh` answers `repo view` from $T/gh-repo.json when it exists, `auth status`
# with success while $T/gh-logged-in exists, `pr view` from $T/gh-pr.json and
# `pr list` from $T/gh-below.json, else with no pull requests.
cat >"$FAKES/gh" <<EOF
#!/bin/sh
case "\$1 \$2" in
"repo view") [ -f "$T/gh-repo.json" ] && cat "$T/gh-repo.json" && exit 0; exit 1 ;;
"auth status") [ -f "$T/gh-logged-in" ] && exit 0; echo "not logged in" >&2; exit 1 ;;
"pr view") [ -z "\${GH_REPO:-}" ] || { echo "fake gh: read \$GH_REPO instead" >&2; exit 1; }; cat "$T/gh-pr.json" && exit 0; exit 1 ;;
"pr list") cat "$T/gh-below.json" 2>/dev/null || echo '[]'; exit 0 ;;
esac
echo "fake gh: refused \$*" >&2
exit 1
EOF
# `claude` answers `plugin list --json` from $T/claude-plugins.json when it exists,
# and prints nothing for anything else, as if it had no machine-readable answer.
cat >"$FAKES/claude" <<EOF
#!/bin/sh
[ "\$*" = "plugin list --json" ] && [ -f "$T/claude-plugins.json" ] && cat "$T/claude-plugins.json"
exit 0
EOF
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
gate_line() {
    printf 'name = "g"\n[github]\nrepo = "a/b"\n%b[actions]\nconverge = "%s"\n' "$1" "${2:-/pullman:converge}" >"$T/gate-board.toml"
    (cd "$REPO" && pullman doctor --config "$T/gate-board.toml" 2>&1) | grep converge_gate
}
[[ "$(gate_line '')" == off*"on the review alone"* ]] && [[ "$(gate_line '[gate]\nrun = "make test"\n')" == on*"make test"* ]] &&
    [[ "$(gate_line '[github.review_bot]\nlogin = "bot"\ncheck = "Bot"\n')" == on*"CI"* ]] &&
    pass "it says what a converge verifies, and when that is nothing" || fail "converge_gate: $(gate_line '')"
[ -z "$(gate_line '[gate]\nrun = "make test"\n' /c)" ] &&
    pass "and nothing about a converge command of the user's own" || fail "converge_gate: $(gate_line '' /c)"

mkdir -p "$HOME/.claude/projects"
out="$(cd "$REPO" && pullman doctor 2>&1)"
rc=$?
[ "$rc" = 0 ] && printf '%s\n' "$out" | contains -E '^off +conversations +.*not used for 30 days' &&
    pass "Claude's default cleanup is named, and breaks nothing" || fail "cleanup exited $rc: $out"
echo '{"cleanupPeriodDays": 3650}' >"$HOME/.claude/settings.json"
out="$(cd "$REPO" && pullman doctor 2>&1)"
printf '%s\n' "$out" | contains -E '^on +conversations ' && pass "and is on once the setting is there" ||
    fail "conversations: $out"
rm -r "$HOME/.claude/settings.json" "$HOME/.claude/projects"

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
switch_at = 90

[trunk_red]
script = "trunk-red.py"

[review]
command = ["tools/review"]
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
assert checks["to_review"]["state"] == "broken", checks["to_review"]
assert checks["to_review"]["detail"].endswith("tools/review does not exist"), checks["to_review"]
assert checks["accounts"] == {"name": "accounts", "state": "on",
    "detail": "unused keys under [accounts]: command, switch_at"}, checks["accounts"]
assert checks["trunk_red"]["state"] == "on", checks["trunk_red"]
assert checks["lanes"] == {"name": "lanes", "state": "off", "detail": "not configured"}
assert checks["claude"] == {"name": "claude", "state": "on", "detail": checks["claude"]["detail"]}
assert checks["claude"]["detail"].startswith("permission mode acceptEdits"), checks["claude"]
assert report["permission_mode"] == "acceptEdits", report["permission_mode"]
' && pass "--json reports the missing command as broken, the rest as on or off, and names keys that do nothing any more" ||
    fail "doctor --json: $out"
sed -i.bak 's/^switch_at = 90$/switch_at = 90\
enabled = false/' "$CFG"
out="$(cd "$REPO" && pullman doctor --json 2>&1)"
printf '%s' "$out" | python3 -c '
import json, sys
checks = {c["name"]: c for c in json.load(sys.stdin)["checks"]}
assert checks["accounts"] == {"name": "accounts", "state": "off",
    "detail": "unused keys under [accounts]: command, switch_at"}, checks["accounts"]
' && pass "also with the accounts turned off" || fail "doctor with accounts off"
mv "$CFG.bak" "$CFG"
cp "$CFG" "$CFG.bak"
printf '\n[github.self_review]\ncheck = "Hygiene"\ncomment = "/signed"\nwaiting_label = "owed"\n' >>"$CFG"
out="$(cd "$REPO" && pullman doctor 2>&1)"
printf '%s\n' "$out" | contains -E '^on +github .*\[github.self_review\] is an older setting.*waiting_label = "owed".*in_verdict = false.*buttons = \["selfreviewed"\].*"Hygiene".*id = "selfreviewed".*"/signed"' &&
    pass "and says what replaces a [github.self_review] table" || fail "self_review note: $out"
mv "$CFG.bak" "$CFG"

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

MACHINE="$HOME/.config/pullman/machine.toml"
out="$(cd "$REPO" && pullman doctor 2>&1)"
printf '%s\n' "$out" | contains -E "^off +machine +no $MACHINE, so under a host each repo still shows its own board's lanes and builds" &&
    pass "without machine.toml the doctor says the host reads no machine" || fail "machine off: $out"
printf '[desktop]\nonly = true\n' >"$MACHINE"
out="$(cd "$REPO" && pullman doctor 2>&1)"
printf '%s\n' "$out" | contains -E "^off +machine +it lists no pools or processes, so under a host each repo still shows its own board's lanes and builds" &&
    pass "and so does one that only keeps the page to the desktop app" || fail "machine desktop only: $out"
printf '[[pools]]\nname = "test"\ntotal = 3\n\n[[pools]]\nkind = "leases"\nname = "sims"\ndir = "sims"\n\n[processes]\n' >"$MACHINE"
out="$(cd "$REPO" && pullman doctor 2>&1)"
printf '%s\n' "$out" | contains -E '^on +machine +test \(slots\), sims \(leases\), builds outside the lanes, read by the host' &&
    pass "with it, the doctor lists the pools the host reads" || fail "machine on: $out"
printf '[[pools]]\nname = "test"\n' >"$MACHINE"
out="$(cd "$REPO" && pullman doctor 2>&1)"
rc=$?
[ "$rc" = 1 ] && printf '%s\n' "$out" | contains -E "^broken +machine +$MACHINE \[\[pools\]\] #1 \(test\): a slots pool needs total >= 1" &&
    pass "and names what is wrong with a file it cannot read" || fail "machine broken ($rc): $out"
cp "$CFG" "$CFG.bak"
cat >>"$CFG" <<'EOF'

[[pools]]
kind = "slots"
name = "build"
dir = "slots"
total = 6
reserve = 2

[processes]
gradle_markers = ["gradle", "roborazzi"]
extra_patterns = ["tippecanoe"]
EOF
cat >"$MACHINE" <<EOF
[[pools]]
name = "machine lanes"
dir = "$REPO/slots"
total = 4
reserve = 2

[processes]
extra_patterns = ["java detekt.jar"]
EOF
out="$(cd "$REPO" && pullman doctor 2>&1)"
gaps='[[pools]] build: total is 6 here and 4 there, '
gaps+='[processes] gradle_markers is ["gradle", "roborazzi"] here and ["gradle"] there, which lacks roborazzi, '
gaps+='[processes] extra_patterns is ["tippecanoe"] here and ["java detekt.jar"] there, which lacks tippecanoe'
printf '%s\n' "$out" | contains -F ". This board's config and $MACHINE differ: $gaps" &&
    pass "a pool or process rule machine.toml misses is named with both values" || fail "machine gaps: $out"
cat >"$MACHINE" <<EOF
[[pools]]
name = "machine lanes"
dir = "$REPO/slots"
total = 6
reserve = 2

[processes]
gradle_markers = ["roborazzi", "gradle", "android"]
extra_patterns = ["java detekt.jar", "tippecanoe"]
EOF
out="$(cd "$REPO" && pullman doctor 2>&1)"
printf '%s\n' "$out" | contains -E '^on +machine .*read by the host$' &&
    pass "and what only machine.toml has is no difference" || fail "machine superset: $out"
rm "$MACHINE"
mv "$CFG.bak" "$CFG"

section "doctor names the keys nothing reads"

out="$(cd "$REPO" && pullman doctor 2>&1)"
printf '%s\n' "$out" | contains -E '^on +config +every key is known$' &&
    pass "a config without typos has none" || fail "no unused keys: $out"
cp "$CFG" "$CFG.bak"
cat >>"$CFG" <<'EOF'

[[pools]]
kind = "slots"
name = "build"
dir = "slots"
total = 2
enabled = false

[[providers]]
name = "disk"
command = ["df"]
ttl = 9
enabled = false

[[processes.interactive_apps]]
name = "Xcode"
match = ["Xcode.app"]
enabled = false

[appruns.lanes.phone]
devices = [{ id = "a", name = "A", virtual = true, enabled = false }]
EOF
out="$(cd "$REPO" && pullman doctor 2>&1)"
printf '%s\n' "$out" | contains -E '^on +config +every key is known$' &&
    pass "nor has a list whose only entry is switched off" || fail "switched-off entries: $out"
cp "$CFG.bak" "$CFG"
cat >>"$CFG" <<'EOF'

[github.reviewbot]
login = "x"

[gthub]
repo = "a/b"

[[pools]]
kind = "slots"
name = "build"
dir = "slots"
total = 2
resrve = 1
wholly_unlike = 1

[[actions.buttons]]
id = "audit"
label = "Audit"
command = "/audit"

[appruns.lanes.phone]
devices = [{ id = "a", nmae = "A" }, { id = "pixel" }]

[theme.day]
bg = "#fff"

[coordinator]
enabled = false
evry_minutes = 1
EOF
cat >"$OVERLAY" <<'EOF'
prot = 1

[github]
verdit = "none"

[worktrees]
gate = "unit"

[[pools]]
name = "build"
totla = 3

[[actions.buttons]]
id = "audti"
enabled = false

[[actions.buttons]]
id = "audit"
enabled = false

[[actions.buttons]]
id = "mine"
label = "Mine"
command = "/mine"
enabled = false

[appruns.lanes.phone]
devices = [{ id = "pixle", enabled = false }, { id = "gone", enabled = false }]

[[processes.interactive_apps]]
name = "Xcode"
enabled = false
EOF
printf '[[pools]]\nname = "test"\ntotal = 1\nenabled = false\n[desktop]\nonyl = true\n[proceses]\n' >"$MACHINE"
out="$(cd "$REPO" && pullman doctor --json 2>&1)"
printf '%s' "$out" | python3 -c '
import json, sys
cfg, overlay, machine = sys.argv[1:]
check = {c["name"]: c for c in json.load(sys.stdin)["checks"]}["config"]
assert check["state"] == "on", check
assert check["detail"].split(". ") == [
    f"Unused keys in {cfg}: [github.reviewbot] (did you mean review_bot?), [gthub] (did you mean github?), "
    "[[pools]] resrve (did you mean reserve?), [[pools]] wholly_unlike, "
    "[[appruns.lanes.phone.devices]] nmae (did you mean name?)",
    f"Unused keys in {overlay}: prot (did you mean port?), [github] verdit (did you mean verdict?), "
    "[worktrees] gate, "
    "[[pools]] totla (did you mean total?), [[actions.buttons]] audti (did you mean audit?), "
    "[[appruns.lanes.phone.devices]] pixle (did you mean pixel?), [[appruns.lanes.phone.devices]] gone, "
    "[[processes.interactive_apps]] Xcode",
    f"Unused keys in {machine}: [[pools]] enabled, [desktop] onyl (did you mean only?), "
    "[proceses] (did you mean processes?)",
], check["detail"]
' "$CFG" "$OVERLAY" "$MACHINE" &&
    pass "each is named with its file, its section and the closest known name, as is an entry that switches off nothing" ||
    fail "unused keys: $out"
rm "$OVERLAY" "$MACHINE"
mv "$CFG.bak" "$CFG"

printf 'name = "machine\"\n' >"$T/machine-board.toml"
out="$(cd "$REPO" && pullman doctor --config "$T/machine-board.toml" 2>&1)"
printf '%s\n' "$out" | contains -F "no board may be called 'machine'" &&
    pass "no board may take the machine's name, since its personal file would be machine.toml" || fail "name: $out"

out="$(cd "$GHREPO" && PATH="$(path_without_zmx)" pullman doctor 2>&1)"
rc=$?
[ "$rc" = 0 ] && printf '%s\n' "$out" | contains -E '^off +terminal_view +zmx is not on PATH, which only the terminal view needs' &&
    pass "a missing zmx turns only the terminal view off" || fail "doctor without zmx exited $rc: $out"

out="$(cd "$T" && pullman doctor --json 2>&1)"
rc=$?
[ "$rc" = 1 ] && printf '%s' "$out" | contains '"error": "no board config found' &&
    pass "no config at all is exit 1, and says so" || fail "doctor without a config exited $rc: $out"

section "init and doctor know whether the Claude Code plugin is installed"

# Claude Code's own record of installed plugins, under the sealed HOME.
PLUGINS="$HOME/.claude/plugins/installed_plugins.json"
mkdir -p "$(dirname "$PLUGINS")"
# Writes the record with one entry for <id> in <scope>, for <project> when given.
record_plugin() {
    python3 - "$PLUGINS" "$@" <<'PY'
import json
import sys

path, pid, scope = sys.argv[1:4]
entry = {"scope": scope, "installPath": "/nowhere", "version": "0.1.0"}
if len(sys.argv) > 4:
    entry["projectPath"] = sys.argv[4]
json.dump({"version": 2, "plugins": {pid: [entry]}}, open(path, "w"))
PY
}
# Prints the doctor's plugin check, run in <dir>, as `<state> <detail>`.
plugin_check() {
    (cd "$1" && pullman doctor --json 2>/dev/null) | python3 -c '
import json, sys
check = next(c for c in json.load(sys.stdin)["checks"] if c["name"] == "plugin")
print(check["state"], check["detail"])'
}

PLUGIN_REPO="$T/plugin-repo"
make_repo "$PLUGIN_REPO" "git@github.com:acme/rocket.git" main
record_plugin "pullman@pullman" user
out="$(cd "$PLUGIN_REPO" && pullman init --yes 2>&1)"
grep -qx 'preset = "pullman"' "$PLUGIN_REPO/.pullman.toml" &&
    grep -qx 'prefix = "/pullman:pr "' "$PLUGIN_REPO/.pullman.toml" &&
    printf '%s' "$out" | contains -F 'plugin is installed, so [actions] uses preset = "pullman" and [work] uses prefix = "/pullman:pr "' &&
    pass "init sets the plugin's buttons and work prefix when it is installed, and says so" ||
    fail "init with the plugin: $out $(cat "$PLUGIN_REPO/.pullman.toml")"
out="$(plugin_check "$PLUGIN_REPO")"
[ "$out" = 'on installed, and [actions] preset = "pullman" types its skills' ] &&
    pass "doctor finds it on, typed by the preset" || fail "doctor: $out"

record_plugin "pullman@pullman" project "$T/another-repo"
out="$(plugin_check "$PLUGIN_REPO")"
want='broken not installed, but [actions] preset = "pullman" types its skills. Install it: `claude plugin marketplace add '"$ROOT"'` and `claude plugin install pullman@pullman`'
[ "$out" = "$want" ] &&
    pass "installed for another project only, it is broken here, and doctor says how to install it from this clone" ||
    fail "doctor with the plugin in another project: $out"
(cd "$PLUGIN_REPO" && pullman doctor >/dev/null 2>&1)
rc=$?
[ "$rc" = 1 ] && pass "which fails the doctor" || fail "doctor exited $rc"
out="$(cd "$PLUGIN_REPO" && pullman init --yes --force 2>&1)"
! grep -q '^\[actions\]\|^\[work\]' "$PLUGIN_REPO/.pullman.toml" &&
    printf '%s' "$out" | contains "plugin is not installed, so no PR buttons are set" &&
    pass "and init leaves the buttons and the work prefix out" || fail "init without the plugin: $out"
out="$(plugin_check "$PLUGIN_REPO")"
[ "$out" = "off not installed" ] && pass "without the preset, a missing plugin is only off" ||
    fail "doctor: $out"

record_plugin "pullman@pullman" local "$PLUGIN_REPO"
out="$(plugin_check "$PLUGIN_REPO")"
[ "$out" = "on installed" ] && pass "installed for this project, it is on" || fail "doctor: $out"
git -C "$PLUGIN_REPO" worktree add -q "$T/plugin-wt" -b side
out="$(plugin_check "$T/plugin-wt")"
[ "$out" = "on installed" ] && pass "also from a linked worktree, which is the same project" ||
    fail "doctor in a worktree: $out"

# The CLI answers first, and it knows a disabled plugin, which the record does not.
printf '[{"id": "pullman@pullman", "scope": "user", "enabled": false}]\n' >"$T/claude-plugins.json"
out="$(plugin_check "$PLUGIN_REPO")"
[ "$out" = "off not installed" ] &&
    pass "claude plugin list wins over the record, and a disabled plugin does not count" ||
    fail "doctor with a disabled plugin: $out"
printf '[{"id": "pullman@elsewhere", "scope": "user", "enabled": true}]\n' >"$T/claude-plugins.json"
out="$(plugin_check "$PLUGIN_REPO")"
[ "$out" = "on installed" ] && pass "and the plugin counts from any marketplace" || fail "doctor: $out"
rm "$T/claude-plugins.json"

rm "$PLUGINS"
out="$(plugin_check "$PLUGIN_REPO")"
case "$out" in
"unknown could not tell whether it is installed"*) pass "with neither answer it is unknown, not a guess" ;;
*) fail "doctor with no answer: $out" ;;
esac
(cd "$PLUGIN_REPO" && pullman doctor >/dev/null 2>&1)
rc=$?
[ "$rc" = 0 ] && pass "and unknown fails nothing" || fail "doctor exited $rc"
echo "{" >"$PLUGINS"
out="$(plugin_check "$PLUGIN_REPO")"
[ "${out%% *}" = unknown ] && pass "the same for a record that is not JSON" || fail "doctor: $out"
out="$(cd "$PLUGIN_REPO" && pullman init --yes --force 2>&1)"
! grep -q '^\[actions\]' "$PLUGIN_REPO/.pullman.toml" &&
    printf '%s' "$out" | contains "plugin may not be installed, so no PR buttons are set" &&
    pass "and init leaves the buttons out when it cannot tell" || fail "init: $out"
rm "$PLUGINS"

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
required_checks = ["lint"]
required_approvers = ["reviewer[bot]"]

[github.review_bot]
login = "manki-review"
check = "Manki"
ci_skip = ["PR Hygiene"]
request = "/manki review"

[gate]
run = "just gate"
labels = ["fast", "full"]

[trunk_red]
script = "scripts/trunk-red.py"

[converge]
territories = ["apps"]
model = "codex:gpt-5"
push = "ready"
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
required_checks: lint
required_approvers: reviewer[bot]
gate.run: just gate --all
gate.labels: fast, full
trunk_red.script: scripts/trunk-red.py
review_bot.repo: acme/rocket
review_bot.login: manki-review
review_bot.check: Manki
review_bot.also:
review_bot.ci_skip: PR Hygiene
review_bot.request: /manki review
converge.model: codex:gpt-5
converge.push: ready
converge.territories: apps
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
    "required_checks": ["lint"],
    "required_approvers": ["reviewer[bot]"],
    "gate": {"run": "just gate --all", "labels": ["fast", "full"]},
    "trunk_red": {"script": "scripts/trunk-red.py"},
    "review_bot": {"repo": "acme/rocket", "login": "manki-review", "check": "Manki", "also": [], "ci_skip": ["PR Hygiene"], "request": "/manki review"},
    "converge": {"model": "codex:gpt-5", "push": "ready", "territories": ["apps"]},
    "sources": [root + "/.pullman.toml", overlay],
}, got
' "$CTX_ROOT" "$CTX_OVERLAY" "$T/ctx-state" && pass "--json takes --config and --state-dir" ||
    fail "context --json: $out"
[ ! -e "$T/ctx-state" ] && pass "and creates no state directory" || fail "context created $T/ctx-state"
mkdir "$T/ctx-state"
printf '{"personal": {"job_main": "haiku", "job_converge": "codex:gpt-6"}}' >"$T/ctx-state/settings.json"
out="$(cd "$CTX" && pullman context --state-dir "$T/ctx-state" 2>&1)"
printf '%s\n' "$out" | contains -x "converge.model: codex:gpt-6" &&
    pass "a Converge model picked in Settings wins over the config" || fail "context with a pick: $out"
rm "$CTX_OVERLAY"

printf 'name = "bare"\n' >"$CTX/.pullman.toml"
out="$(cd "$CTX" && pullman context --json 2>&1)"
printf '%s' "$out" | python3 -c '
import json, sys
got = json.load(sys.stdin)
assert got["trunk"] is None and got["trunk_patterns"] == [], got
assert got["gate"] == {"run": None, "labels": []} and got["trunk_red"] == {"script": None}, got
assert got["review_bot"] is None, got
assert got["required_checks"] == got["required_approvers"] == [], got
assert got["converge"] == {"model": None, "push": "each-fix", "territories": []}, got
' && pass "an unconfigured section reads as null or empty, never a made-up default" ||
    fail "context --json bare: $out"
out="$(cd "$CTX" && pullman context 2>&1)"
printf '%s\n' "$out" | contains -x "gate.run:" && printf '%s\n' "$out" | contains -x "trunk:" &&
    pass "and as an empty value in the text" || fail "context bare: $out"
printf '{"model": "codex:gpt-6"}' >"$T/ctx-state/settings.json"
out="$(cd "$CTX" && pullman context --state-dir "$T/ctx-state" 2>&1)"
printf '%s\n' "$out" | contains -x "converge.model: codex:gpt-6" &&
    pass "Converge follows the default model in Settings when no job sets one" ||
    fail "context with a default model: $out"
printf '{"model": "codex:gpt-6", "personal": {"job_main": "haiku"}}' >"$T/ctx-state/settings.json"
out="$(cd "$CTX" && pullman context --state-dir "$T/ctx-state" 2>&1)"
printf '%s\n' "$out" | contains -x "converge.model: haiku" &&
    pass "a PR sessions pick wins over the default model when nothing else sets Converge's" ||
    fail "context with a PR sessions pick: $out"
printf 'name = "bare"\n[claude]\nmodel = "sonnet"\n' >"$CTX/.pullman.toml"
out="$(cd "$CTX" && pullman context 2>&1)"
printf '%s\n' "$out" | contains -x "converge.model: sonnet" &&
    pass "Converge follows [claude] model when nothing else sets one" ||
    fail "context with only a Claude model: $out"

printf 'name = "bare"\n[converge]\npush = "never"\n' >"$CTX/.pullman.toml"
out="$(cd "$CTX" && pullman context 2>&1)"
rc=$?
[ "$rc" = 2 ] && printf '%s' "$out" | contains -F '[converge] push must be "each-fix" or "ready"' &&
    pass "an unknown converge push is refused" || fail "context with push = never exited $rc: $out"

printf 'name = "bare"\n[converge]\nterritories = ["apps/"]\n' >"$CTX/.pullman.toml"
out="$(cd "$CTX" && pullman context 2>&1)"
rc=$?
[ "$rc" = 2 ] && printf '%s' "$out" | contains -F '[converge] territories must be top-level directory names, with no slash' &&
    pass "a converge territory with a slash is refused" || fail "context with territories = apps/ exited $rc: $out"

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
state.hold(pathlib.Path(sys.argv[1]), "rocket-app", pathlib.Path(sys.argv[2]), url=sys.argv[3] or None, repo="acme/rocket-app")
pathlib.Path(sys.argv[4]).touch()
time.sleep(300)
' "$LOCK_DIR" "$GHREPO" "$1" "$T/held" &
    HOLDER=$!
    disown "$HOLDER"
    on_exit "kill $HOLDER 2>/dev/null"
    # A waiting `stop` can end the holder before it writes $T/held.
    for _ in $(seq 100); do [ -e "$T/held" ] || ! kill -0 "$HOLDER" 2>/dev/null && break; sleep 0.1; done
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
assert lock["root"] and lock["started_at"] and lock["repo"] == "acme/rocket-app", lock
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

# A board that restarts holds no lock for a moment.
rm -f "$T/opened"
in_repo open >"$T/gap.out" &
asked=$!
sleep 1
start_holder "$URL"
wait "$asked" && [ "$(cat "$T/opened" 2>/dev/null)" = "$URL" ] && pass "open waits for a board that is mid-restart" ||
    fail "open in the restart gap: $(cat "$T/gap.out")"
in_repo stop >/dev/null
# A stop that waits for the URL takes the whole gap, so a long gap tells it from a slow machine.
began=$SECONDS
(cd "$GHREPO" && PYTHONPATH="$BOARD" exec python3 -c '
import sys
from pullman import commands
commands.RESTART_GAP_SECONDS = 60.0
sys.exit(commands.main(["stop"]))
') >"$T/gap.out" 2>&1 &
asked=$!
sleep 1
start_holder ""
wait "$asked" && contains "stopped the board named rocket-app (pid $HOLDER)" <"$T/gap.out" &&
    [ $((SECONDS - began)) -lt 30 ] && pass "and so does stop, without waiting for its URL" || fail "stop in the restart gap took $((SECONDS - began))s: $(cat "$T/gap.out")"

section "a bare pullman still serves, and stop ends it"

# It starts in a session of another board of this repo, whose config is gone.
mkdir -p "$T/outer-state"
printf '{"root": "%s", "config": "%s"}' "$(cd "$LOCAL" && pwd -P)" "$T/no-such-config.toml" >"$T/outer-state/board.lock"
(cd "$LOCAL" && PULLMAN_BOARD=outer PULLMAN_STATE_DIR="$T/outer-state" exec python3 "$BOARD" --no-open --port 0 >"$T/serve.log" 2>&1) &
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

section "restart execs the board in place, on a worktree's Pullman or its launch code"

lock_field() { (cd "$LOCAL" && pullman locate --json 2>/dev/null) | python3 -c "import json, sys; print(json.load(sys.stdin)[sys.argv[1]])" "$1"; }
# A worktree of the served repo holding a copy of this Pullman, one a broken copy and one a copy without `restart.py`.
git -C "$LOCAL" worktree add -q --detach "$T/run-good"
git -C "$LOCAL" worktree add -q --detach "$T/run-broken"
git -C "$LOCAL" worktree add -q --detach "$T/run-empty"
git -C "$LOCAL" worktree add -q --detach "$T/run-old"
for tree in "$T/run-good" "$T/run-broken" "$T/run-old" "$T/outside"; do
    mkdir -p "$tree" && cp "$BOARD/__main__.py" "$tree/" && cp -R "$PKG" "$tree/pullman"
done
printf 'raise SystemExit("broken on purpose")\n' >>"$T/run-broken/pullman/cli.py"
rm "$T/run-old/pullman/restart.py"
started="$(lock_field started_at)"
for case in "outside|is not a worktree of" "run-empty|holds no Pullman to run" \
    "run-old|holds a Pullman too old to restart in place" \
    "run-broken|its code fails to start (exit 1): broken on purpose"; do
    out="$(cd "$LOCAL" && pullman restart --from "$T/${case%%|*}" 2>&1)"
    [ $? = 1 ] && printf '%s' "$out" | contains "${case#*|}" && [ "$(lock_field started_at)" = "$started" ] &&
        pass "${case%%|*}: refused, and the board serves on untouched" || fail "restart ${case%%|*}: $out"
done
out="$(cd "$LOCAL" && pullman restart --from "$T/run-good" 2>&1)"
[ $? = 0 ] && [ "$(lock_field home)" = "$(cd "$T/run-good" && pwd -P)" ] && [ "$(lock_field pid)" = "$SERVER" ] &&
    [ "$(lock_field url)" = "$url" ] && [ "$(lock_field started_at)" != "$started" ] &&
    pass "the board runs the worktree's code, with the same pid and URL, whatever board's session it started in" || fail "restart --from: $out"
[ "$(lock_field launch_home)" = "$(cd "$BOARD" && pwd -P)" ] &&
    pass "and its lock still names the code it was launched with" || fail "launch_home: $(lock_field launch_home)"
LAUNCH_CODE="$(cd "$LOCAL" && pullman context --json | python3 -c 'import json, sys; print(json.load(sys.stdin)["state_dir"])')/launch-code"
[ "$(sed -n 1p "$LAUNCH_CODE")" = "$(cd "$BOARD" && pwd -P)" ] && [ -x "$(sed -n 2p "$LAUNCH_CODE")" ] &&
    pass "and so does the file its sessions find their pullman command by" || fail "launch-code: $(cat "$LAUNCH_CODE" 2>&1)"
contains "runs the Pullman in $(cd "$T/run-good" && pwd -P)" <<<"$out" && pass "and says what it runs" ||
    fail "restart did not say what it runs: $out"
out="$(cd "$LOCAL" && pullman restart 2>&1)"
[ $? = 0 ] && [ "$(lock_field home)" = "$(cd "$BOARD" && pwd -P)" ] && [ "$(lock_field pid)" = "$SERVER" ] &&
    pass "a bare restart goes back to the launch code" || fail "restart: $out"
grep -c "restarting on" "$T/serve.log" | grep -qx 2 && pass "and the log names each restart" ||
    fail "serve.log: $(cat "$T/serve.log")"
(cd "$LOCAL" && pullman restart --from "$T/run-good" >"$T/first.out" 2>&1) &
first=$!
out="$(cd "$LOCAL" && pullman restart 2>&1)"
second=$?
wait "$first"
[ $? = 0 ] && [ "$second" = 0 ] && grep -c "restarting on" "$T/serve.log" | grep -qx 4 &&
    pass "two restarts at once both land, one after the other" ||
    fail "concurrent restarts: $(cat "$T/first.out") / $out / $(cat "$T/serve.log")"
# The main checkout holds Pullman too, as in Pullman's own repo.
cp "$BOARD/__main__.py" "$LOCAL/" && cp -R "$PKG" "$LOCAL/pullman"
main="$(cd "$LOCAL" && pwd -P)"
out="$(cd "$LOCAL" && pullman restart --from "$LOCAL" 2>&1)"
[ $? = 0 ] && [ "$(lock_field home)" = "$main" ] && [ "$(lock_field launch_home)" = "$main" ] &&
    pass "a restart from the main checkout makes it the launch code" ||
    fail "restart --from the main checkout: $out, launch_home $(lock_field launch_home)"
out="$(cd "$LOCAL" && pullman restart --from "$T/run-good" 2>&1 && pullman restart 2>&1)"
[ $? = 0 ] && [ "$(lock_field home)" = "$main" ] && [ "$(lock_field launch_home)" = "$main" ] &&
    pass "and a bare restart from a worktree goes back there" || fail "restart to the main checkout: $out"

# The board runs the copy in the main checkout now.
token="${url#*t=}"
state_field() {
    curl -s -H "X-Board-Token: $token" "${url%%/\?*}/api/state" |
        python3 -c 'import json, sys; print(json.dumps(json.load(sys.stdin)[sys.argv[1]]))' "$1"
}
press_restart() {
    curl -s -H "X-Board-Token: $token" -H "Content-Type: application/json" -d '{"home": null}' "${url%%/\?*}/api/restart"
}
started="$(lock_field started_at)" was="$(state_field page_version)"
echo '/* new */' >>"$LOCAL/pullman/web/board.css"
[ "$(state_field update)" = null ] && [ "$(state_field page_version)" != "$was" ] &&
    pass "a change to the page alone reloads it and offers no restart" || fail "page edit: $(state_field update)"
was="$(state_field page_version)"
cp "$LOCAL/pullman/cli.py" "$T/cli.good"
printf 'raise SystemExit("half an update")\n' >>"$LOCAL/pullman/cli.py"
echo '/* newer */' >>"$LOCAL/pullman/web/board.css"
[ "$(state_field update)" = '{"home": null, "cuts": []}' ] && [ "$(state_field page_version)" = "$was" ] &&
    pass "updated code is offered to the page, which does not reload yet" || fail "updated code: $(state_field update)"
press_restart | contains "half an update" && [ "$(lock_field started_at)" = "$started" ] &&
    pass "a restart onto code that does not start is refused, and the board keeps running" ||
    fail "broken code: $(tail -5 "$T/serve.log")"
cp "$T/cli.good" "$LOCAL/pullman/cli.py"
echo '# new' >>"$LOCAL/pullman/server.py"
sleep 1
[ "$(lock_field started_at)" = "$started" ] && pass "nothing restarts until it is asked for" || fail "the board restarted by itself"
press_restart >/dev/null
for _ in $(seq 100); do
    at="$(lock_field started_at 2>/dev/null)" && [ -n "$at" ] && [ "$at" != "$started" ] && [ -n "$(lock_field url)" ] && break
    sleep 0.2
done
[ "$(lock_field pid)" = "$SERVER" ] && [ "$(lock_field url)" = "$url" ] && [ "$(lock_field home)" = "$main" ] &&
    [ "$(state_field update)" = null ] && [ "$(state_field page_version)" != "$was" ] &&
    pass "the page's restart keeps the URL, runs the new code and reloads the page" ||
    fail "restart from the page: $(state_field update), $(tail -5 "$T/serve.log")"
cd "$LOCAL" && pullman restart --from "$T/run-good" >/dev/null 2>&1
cd - >/dev/null || exit

out="$(PYTHONPATH="$BOARD" python3 - "$T/run-good" 2>&1 <<'PY'
import json, os, pathlib, subprocess, sys, time
from pullman import restart

clone = pathlib.Path(sys.argv[1]).resolve()
child = subprocess.Popen(["sleep", "0.1"])
os.environ[restart.ADOPT_ENV] = f"{child.pid} junk"
restart.adopt()
time.sleep(1)
try:
    os.kill(child.pid, 0)
    print("zombie", restart.ADOPT_ENV in os.environ)
except ProcessLookupError:
    print("reaped", restart.ADOPT_ENV in os.environ)

sys.argv = ["/x/pullman/__main__.py", "--port", "8800", "--config", "c.toml", "--once", "--state-dir=/s", "--port=1"]
sys.orig_argv = ["python3", "-X", "dev", "-m", "pullman", *sys.argv[1:]]
print(restart.launch_prefix()[1:], restart.board_args(9000), restart.config_args())
os.environ[restart.LAUNCH_ENV] = '["/bin/py", "/clone"]'
os.environ[restart.LAUNCH_HOME_ENV] = "/clone"
os.environ[restart.KEPT_TOKEN_ENV] = "kept"
outer = {"PULLMAN_SESSION": "outer-pr-7", "PULLMAN_BOARD": "outer", "PULLMAN_STATE_DIR": "/outer"}
os.environ.update(outer)
restart.adopt()
print(restart.launch_prefix(), restart.launcher(None) == restart.launch_prefix(), restart.launch_home(), restart.kept_token(),
      restart.LAUNCH_ENV in os.environ or restart.LAUNCH_HOME_ENV in os.environ or restart.KEPT_TOKEN_ENV in os.environ or any(k in os.environ for k in outer))
homes = []
for ran in (str(clone), f"{clone}/bin/pullman", "/nowhere/bin/pullman"):
    os.environ[restart.LAUNCH_ENV] = json.dumps(["/bin/py", ran])
    restart.adopt()
    homes.append(restart.launch_home())
print(homes == [clone, clone, restart.home()], homes)
PY
)"
line() { sed -n "$1p" <<<"$out"; }
[ "$(line 1)" = "reaped False" ] &&
    pass "an adopted child is reaped once it exits, and the list is not handed on" || fail "adopt: $out"
[ "$(line 2)" = "['-X', 'dev', '-m', 'pullman'] ['--config', 'c.toml', '--once', '--state-dir=/s', '--no-open', '--port', '9000'] ['--config', 'c.toml', '--state-dir=/s']" ] &&
    pass "the launch command keeps the interpreter's flags, the board's arguments its port, and the test run its config" ||
    fail "launch_prefix: $out"
[ "$(line 3)" = "['/bin/py', '/clone'] True /clone kept False" ] &&
    pass "a restarted board keeps its launch command, launch folder and token, and hands neither, nor the session, board and state directory it started in, to its children" ||
    fail "launch: $out"
[[ "$(line 4)" = "True "* ]] &&
    pass "a launch command handed on without its folder names the folder it runs, or else the running one" ||
    fail "launch folder from the command: $out"

out="$(cd "$LOCAL" && pullman stop 2>&1)"
[ $? = 0 ] && ! kill -0 "$SERVER" 2>/dev/null && pass "stop ends it" || fail "stop: $out"
# Or the board below would import this copy from its working directory.
rm -rf "$LOCAL/pullman" "$LOCAL/__main__.py"
began=$SECONDS
out="$(cd "$LOCAL" && pullman restart 2>&1)"
rc=$?
[ "$rc" = 4 ] && [ $((SECONDS - began)) -lt 15 ] && printf '%s' "$out" | contains "nothing to restart" &&
    pass "restart with no board running says so promptly" || fail "restart with no board: $rc $out"

# A board with a read in flight that outlasts the wait of `pullman stop`.
(cd "$LOCAL" && PYTHONPATH="$BOARD" exec python3 -c '
import sys, time
from concurrent.futures import ThreadPoolExecutor
from pullman import cli
ThreadPoolExecutor().submit(time.sleep, 60)
sys.exit(cli.main(["--no-open", "--port", "0"]))
' >"$T/busy.log" 2>&1) &
BUSY=$!
disown "$BUSY"
on_exit "kill -9 $BUSY 2>/dev/null"
for _ in $(seq 150); do
    (cd "$LOCAL" && pullman locate >/dev/null 2>&1) && break
    sleep 0.1
done
out="$(cd "$LOCAL" && pullman stop 2>&1)"
[ $? = 0 ] && contains "pullman: stopped" <"$T/busy.log" && pass "stop does not wait for a read in flight" ||
    fail "stop with a read in flight: $out / $(cat "$T/busy.log")"

# A board whose found config serves another repo, which has a personal file of its own name.
POINTED="$T/pointed-repo"
make_repo "$POINTED" "" ""
mkdir -p "$T/ops" "$HOME/.config/pullman"
printf 'repo_root = "../pointed-repo"\n[gate]\nrun = "just ops"\n' >"$T/ops/.pullman.toml"
printf '[claude]\nmodel = "haiku"\n' >"$HOME/.config/pullman/pointed-repo.toml"
(cd "$T/ops" && exec python3 "$BOARD" --no-open --port 0 >"$T/ops.log" 2>&1) &
OPS=$!
disown "$OPS"
on_exit "kill $OPS 2>/dev/null"
for _ in $(seq 150); do
    (cd "$T/ops" && pullman locate >/dev/null 2>&1) && break
    sleep 0.1
done
held="$(cd "$T/ops" && pullman locate --json 2>/dev/null | python3 -c 'import json, sys; print(json.load(sys.stdin)["config"])')"
[ "$held" = "$(cd "$T/ops" && pwd -P)/.pullman.toml" ] &&
    pass "the lock names a found config that a lookup from the served repo misses" ||
    fail "the lock's config is '$held': $(cat "$T/ops.log")"
out="$(cd "$POINTED" && PULLMAN_STATE_DIR="$PULLMAN_STATE_ROOT/pointed-repo" pullman context 2>&1)"
[ $? = 0 ] && printf '%s\n' "$out" | contains -x "gate.run: just ops" &&
    pass "and context in that repo reads the board's gate" || fail "context in the served repo: $out"
(cd "$T/ops" && pullman stop >/dev/null 2>&1)
# A found personal file is the whole config. The same file given with `--config` is not.
make_repo "$T/alone-repo" "" ""
ALONE="$HOME/.config/pullman/alone-repo.toml"
printf 'repo_root = "%s"\n[gate]\nrun = "just alone"\n' "$POINTED" >"$ALONE"
printf '[gate]\nrun = "just overlay"\n' >"$HOME/.config/pullman/pointed-repo.toml"
for gate in alone overlay; do
    named=()
    [ "$gate" = overlay ] && named=(--config "$ALONE")
    (cd "$T/alone-repo" && exec python3 "$BOARD" --no-open --port 0 ${named[@]+"${named[@]}"} >"$T/alone.log" 2>&1) &
    ALONE_PID=$!
    disown "$ALONE_PID"
    on_exit "kill $ALONE_PID 2>/dev/null"
    for _ in $(seq 150); do
        (cd "$T/alone-repo" && pullman locate >/dev/null 2>&1) && break
        sleep 0.1
    done
    out="$(cd "$POINTED" && PULLMAN_STATE_DIR="$PULLMAN_STATE_ROOT/pointed-repo" pullman context 2>&1)"
    [ $? = 0 ] && printf '%s\n' "$out" | contains -x "gate.run: just $gate" &&
        pass "context reads a personal file the way its board did (just $gate)" ||
        fail "context with a personal file, expected just $gate: $out / $(cat "$T/alone.log")"
    (cd "$T/alone-repo" && pullman stop >/dev/null 2>&1)
done
rm -f "$ALONE" "$HOME/.config/pullman/pointed-repo.toml"


section "request converge asks the running board, as the card's button does"

# A repo whose board is `req`, with a worktree on `feat`, the pull request's branch.
REQ="$T/req"
make_repo "$REQ" "" ""
printf 'name = "req"\n' >"$REQ/.pullman.toml"
mkdir -p "$REQ/src"
seq 1 40 >"$REQ/src/app.py"
git -C "$REQ" add -A && git -C "$REQ" commit -q -m base
git -C "$REQ" update-ref refs/remotes/origin/main HEAD
git -C "$REQ" branch -q -M main
WT="$T/req-wt"
git -C "$REQ" worktree add -q "$WT" -b feat
REQ_LOG="$T/req-posts"

# `gh pr view` answers for an open, ready pull request on feat into main.
pr_is() { printf '{"isDraft":%s,"baseRefName":"main","headRefName":"feat","state":"%s"}' "$1" "$2" >"$T/gh-pr.json"; }
pr_is false OPEN

# Resets feat to main, then <command> changes the worktree and it is committed.
branch_with() {
    git -C "$WT" checkout -q -B feat main
    (cd "$WT" && eval "$1")
    git -C "$WT" add -A && git -C "$WT" commit -q --allow-empty -m change
}
branch_with 'seq 1 60 >>src/app.py'

# Serves `/api/session` and holds the lock in <state dir> as a board does. Each post
# is logged to $REQ_LOG, and answered with $T/req-reply ("<status> <json>") when it exists.
# With URL_AFTER set, the lock gets its URL only after that many seconds. With SERVE_AFTER, the
# port refuses connections for that long.
cat >"$T/fake-board.py" <<'PY'
import http.server, json, os, pathlib, sys, threading, time
from pullman import state
state_dir, root, log, reply = (pathlib.Path(a) for a in sys.argv[1:5])
url_after = float(os.environ.get("URL_AFTER") or 0)
class Board(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        with log.open("a") as out:
            out.write(json.dumps({"port": self.server.server_port, "path": self.path,
                                  "token": self.headers.get("X-Board-Token"),
                                  "type": self.headers.get("Content-Type"),
                                  "body": json.loads(body)}) + "\n")
        status, text = reply.read_text().split(" ", 1) if reply.exists() else ("200", '{"ok": true}')
        data = text.encode()
        self.send_response(int(status))
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)
    def log_message(self, *_):
        pass
httpd = http.server.HTTPServer(("127.0.0.1", 0), Board, bind_and_activate=False)
httpd.server_bind()
port = httpd.server_port
url = f"http://127.0.0.1:{port}/?t=tok{port}"
state.hold(state_dir, "req", root, url=None if url_after else url, config=os.environ.get("HELD_CONFIG"))
if url_after:
    threading.Timer(url_after, state.note_url, [url]).start()
(state_dir / "port").write_text(str(port))
time.sleep(float(os.environ.get("SERVE_AFTER") or 0))
httpd.server_activate()
httpd.serve_forever()
PY
# Starts a fake board holding <state dir> for <root> (default $REQ), and sets BOARD_PORT and BOARD_PID.
fake_board() {
    rm -f "$1/port"
    PYTHONPATH="$BOARD" python3 "$T/fake-board.py" "$1" "${2:-$REQ}" "$REQ_LOG" "$T/req-reply" &
    local pid=$!
    BOARD_PID="$pid"
    disown "$pid"
    on_exit "kill $pid 2>/dev/null"
    for _ in $(seq 100); do [ -s "$1/port" ] && break; sleep 0.1; done
    BOARD_PORT="$(cat "$1/port")"
}
# Runs `pullman request converge --pr 7` from the worktree with <args>, setting out and rc.
req() {
    rm -f "$REQ_LOG"
    out="$(cd "$WT" && pullman request converge --pr 7 "$@" 2>&1)"
    rc=$?
}
# Whether the one post went to the board on <port>, with its token and the button's payload,
# sent from the session named <asker> (default none).
posted_to() {
    [ -f "$REQ_LOG" ] && python3 -c '
import json, sys
posts = [json.loads(line) for line in open(sys.argv[1])]
port = int(sys.argv[2])
assert posts == [{"port": port, "path": "/api/session", "token": f"tok{port}",
                  "type": "application/json",
                  "body": {"pr": "7", "action": "converge", "attach": False,
                           "from": sys.argv[3]}}], posts
' "$REQ_LOG" "$1" "${2:-}"
}

req
[ "$rc" = 4 ] && printf '%s' "$out" | contains "no board named req is running" && [ ! -f "$REQ_LOG" ] &&
    pass "no board: exit 4, saying so, and nothing is posted" || fail "no board exited $rc: $out"
req --dry-run
[ "$rc" = 4 ] && pass "and --dry-run still needs a board" || fail "--dry-run with no board exited $rc: $out"
out="$(cd "$T" && pullman request converge --pr 7 --root "$T" 2>&1)"
[ $? = 4 ] && printf '%s' "$out" | contains "no board config found" &&
    pass "a directory with no config finds no board" || fail "no config: $out"

# Outlasts the wait on the empty state directory, so only a second wait finds the board.
(cd "$WT" && PULLMAN_STATE_DIR="$T/no-such-dir" pullman request converge --pr 7 --dry-run >"$T/gap-env.out" 2>&1) &
asked_env=$!
sleep 5
(cd "$WT" && pullman request converge --pr 7 --dry-run >"$T/gap.out" 2>&1) &
asked=$!
sleep 1
fake_board "$PULLMAN_STATE_ROOT/req"
MAIN_PORT="$BOARD_PORT"
wait "$asked" && pass "a board that is back within seconds, as after a restart, is waited for" ||
    fail "a board in the restart gap: $(cat "$T/gap.out")"
wait "$asked_env" && pass "and also after a PULLMAN_STATE_DIR no board holds was waited on" ||
    fail "a config board in the restart gap: $(cat "$T/gap-env.out")"
req
[ "$rc" = 0 ] && posted_to "$MAIN_PORT" && printf '%s' "$out" | contains "converge started on #7" &&
    pass "from a linked worktree, the config's board gets the button's request with its token" ||
    fail "request exited $rc: $out, posts $(cat "$REQ_LOG" 2>&1)"
req --model antigravity:neon
[ "$rc" = 0 ] && grep -q 'antigravity:neon' "$REQ_LOG" &&
    pass "Converge sends an explicit model to the board" || fail "request with model: $out"
ZMX_SESSION=req-pr-7 req
[ "$rc" = 0 ] && posted_to "$MAIN_PORT" req-pr-7 &&
    pass "the post names the asking session, so the board can park it" || fail "from a session: $rc $out"
PULLMAN_SESSION=req-pr-7 ZMX_SESSION=req-board req
[ "$rc" = 0 ] && posted_to "$MAIN_PORT" req-pr-7 &&
    pass "an agent view session is named by PULLMAN_SESSION ahead of ZMX_SESSION" ||
    fail "from an agent view session: $rc $out"
out="$(cd "$T" && GH_REPO=acme/other pullman request converge --pr 7 --root "$WT" --dry-run 2>&1)"
[ $? = 0 ] && pass "a GH_REPO set by the caller does not redirect gh from the --root repo" ||
    fail "with GH_REPO set: $out"
out="$(cd "$T" && pullman request converge --pr '#7' --root "$WT" --dry-run 2>&1)"
[ $? = 0 ] && printf '%s' "$out" | contains "would start a converge on #7" &&
    pass "--root names the worktree, a leading # is allowed, and --dry-run says what it would do" ||
    fail "--root --dry-run: $out"

mkdir -p "$T/session-state"
fake_board "$T/session-state"
SESSION_PORT="$BOARD_PORT"
PULLMAN_STATE_DIR="$T/session-state" req
[ "$rc" = 0 ] && posted_to "$SESSION_PORT" && pass "PULLMAN_STATE_DIR names the board ahead of the config" ||
    fail "PULLMAN_STATE_DIR: $rc $out $(cat "$REQ_LOG" 2>&1)"
mkdir -p "$T/late-state"
URL_AFTER=2 fake_board "$T/late-state"
PULLMAN_STATE_DIR="$T/late-state" req
[ "$rc" = 0 ] && posted_to "$BOARD_PORT" && pass "a PULLMAN_STATE_DIR board whose URL comes late is waited for" ||
    fail "PULLMAN_STATE_DIR with a late URL: $rc $out"
mkdir -p "$T/refusing-state"
SERVE_AFTER=2 fake_board "$T/refusing-state"
PULLMAN_STATE_DIR="$T/refusing-state" req
[ "$rc" = 0 ] && posted_to "$BOARD_PORT" && pass "a board that refuses connections at first gets the request once" ||
    fail "a board that refuses at first: $rc $out $(cat "$REQ_LOG" 2>&1)"
PULLMAN_STATE_DIR="$T/no-such-dir" req
[ "$rc" = 0 ] && posted_to "$MAIN_PORT" && pass "a PULLMAN_STATE_DIR no board holds falls back to the config" ||
    fail "empty PULLMAN_STATE_DIR: $rc $out"
printf '{"personal": {"job_main": "haiku"}}' >"$T/session-state/settings.json"
ctx_in() { out="$(cd "$WT" && PULLMAN_STATE_DIR="$1" pullman context 2>&1)"; }
ctx_in "$T/session-state" && printf '%s\n' "$out" | contains -x "state_dir: $T/session-state" &&
    printf '%s\n' "$out" | contains -x "converge.model: haiku" &&
    pass "context reads the picks of the board PULLMAN_STATE_DIR names" || fail "context in a session: $out"
# The last one is a file, so its lock cannot be opened.
for dir in "$T/no-such-dir" "$T/gh-pr.json"; do
    ctx_in "$dir" && printf '%s\n' "$out" | contains -x "state_dir: $PULLMAN_STATE_ROOT/req" &&
        pass "context falls back to the config from $(basename "$dir")" || fail "context from $dir: $out"
done
[ ! -e "$T/no-such-dir" ] && pass "and creates no directory there" || fail "context created $T/no-such-dir"
PULLMAN_STATE_DIR="$T/session-state" req --state-dir "$PULLMAN_STATE_ROOT/req"
[ "$rc" = 0 ] && posted_to "$MAIN_PORT" && pass "an explicit --state-dir wins over PULLMAN_STATE_DIR" ||
    fail "--state-dir in a session: $rc $out"
mkdir -p "$T/other-state"
fake_board "$T/other-state" "$T"
PULLMAN_STATE_DIR="$T/other-state" req
[ "$rc" = 0 ] && posted_to "$MAIN_PORT" && pass "a PULLMAN_STATE_DIR board of another repo falls back to the config" ||
    fail "PULLMAN_STATE_DIR of another repo: $rc $out"
ctx_in "$T/other-state" && printf '%s\n' "$out" | contains -x "state_dir: $PULLMAN_STATE_ROOT/req" &&
    pass "and so does context" || fail "context from another repo's board: $out"

# A board started with `--config`, for a repo that holds no config a session could find.
NAMED="$T/named-repo"
make_repo "$NAMED" "" ""
mkdir -p "$T/named-state"
printf 'name = "req"\nrepo_root = "%s"\n[github]\nrepo = "acme/named"\n[gate]\nrun = "just named"\n[actions]\nconverge = "/pullman:converge"\n' "$NAMED" >"$T/named.toml"
HELD_CONFIG="$T/named.toml" fake_board "$T/named-state" "$NAMED"
in_named() { out="$(cd "$NAMED" && PULLMAN_STATE_DIR="$1" pullman "${@:2}" 2>&1)"; }
in_named "$T/named-state" context && printf '%s\n' "$out" | contains -x "gate.run: just named" &&
    pass "context reads the config the session's board was started with" || fail "context with a named config: $out"
in_named "$T/named-state" merge-check --repo acme/other --pr 7 --head "$(printf 'a%.0s' {1..40})"
printf '%s' "$out" | contains "does not match --repo" &&
    pass "and so does merge-check" || fail "merge-check with a named config: $out"
mkdir -p "$T/configless-state"
printf '{"root": "%s"}' "$(cd "$NAMED" && pwd -P)" >"$T/configless-state/board.lock"
for dir in no-such-dir configless-state; do
    in_named "$T/$dir" context
    [ $? = 2 ] && printf '%s' "$out" | contains "the config of the board that started this session cannot be found" &&
        pass "context says the board's config is missing with $dir" || fail "context with $dir: $out"
done
in_named "$T/other-state" context
[ $? = 2 ] && printf '%s' "$out" | contains "no board config found" &&
    pass "a session of another repo's board finds no config in a repo without one" ||
    fail "context without a config, from another repo's board: $out"
# With its git directory elsewhere, a repo's worktree cannot find the main checkout the lock names.
SPLIT="$T/split-repo"
git init -q --separate-git-dir "$T/split-git" "$SPLIT"
git -C "$SPLIT" commit -q --allow-empty -m init
git -C "$SPLIT" worktree add -q "$T/split-tree" -b split
sed "s|$NAMED|$SPLIT|" "$T/named.toml" >"$T/split.toml"
mkdir -p "$T/split-state"
in_split() {
    printf '{"root": "%s", "config": %s}' "$(cd "$SPLIT" && pwd -P)" "$1" >"$T/split-state/board.lock"
    out="$(cd "$T/split-tree" && PULLMAN_STATE_DIR="$T/split-state" pullman context 2>&1)"
}
in_split "\"$T/split.toml\"" && printf '%s\n' "$out" | contains -x "gate.run: just named" &&
    pass "a worktree of a repo with a separate git directory reads its board's config" ||
    fail "context with a separate git directory: $out"
in_split null
[ $? = 2 ] && printf '%s' "$out" | contains "the config of the board that started this session cannot be found" &&
    pass "and stops when that board's config cannot be found" ||
    fail "context with a separate git directory and no config: $out"
printf 'name = "req"\n[gate]\nrun = "just board"\n' >"$SPLIT/.pullman.toml"
printf 'name = "req"\n[gate]\nrun = "just branch"\n' >"$T/split-tree/.pullman.toml"
in_split null && printf '%s\n' "$out" | contains -x "gate.run: just board" &&
    pass "and reads the .pullman.toml of the board's checkout, not the worktree's own" ||
    fail "context with a separate git directory and two configs: $out"
for held in "\"$T/split.toml\"" null; do
    printf '{"root": "%s", "config": %s}' "$T/gone-tree" "$held" >"$T/split-state/board.lock"
    out="$(cd "$T/split-tree" && PULLMAN_STATE_DIR="$T/split-state" pullman context 2>&1)"
    [ $? = 2 ] && printf '%s' "$out" | contains "the checkout of the board that started this session is gone" &&
        pass "and stops when the board's checkout is gone, with config $(basename "$held" '"')" ||
        fail "context with the board's checkout gone and config $held: $out"
done
rm -f "$SPLIT/.pullman.toml" "$T/split-tree/.pullman.toml"
mkdir -p "$HOME/.config/pullman"
printf '[gate]\nrun = "just personal"\n' >"$HOME/.config/pullman/split-repo.toml"
in_split null && printf '%s\n' "$out" | contains -x "gate.run: just personal" &&
    pass "and finds the personal file named after the board's checkout" ||
    fail "context with a separate git directory and a personal config: $out"
rm -f "$HOME/.config/pullman/split-repo.toml"
for dir in "" "$T/other-state"; do
    out="$(cd "$T/split-tree" && PULLMAN_STATE_DIR="$dir" pullman context 2>&1)"
    [ $? = 2 ] && printf '%s' "$out" | contains "the main checkout of this worktree cannot be found" &&
        ! printf '%s' "$out" | contains "no board config found" &&
        pass "without a board of this repo, a worktree that cannot find its main checkout says so (${dir:-no session})" ||
        fail "context in a worktree with a separate git directory, state dir '$dir': $out"
done
# A bare clone's git directory can be named `.git` too, with no checkout beside it.
git clone -q --bare "$NAMED" "$T/bare-repo/.git"
git -C "$T/bare-repo/.git" worktree add -q "$T/bare-repo/main" -b tree
printf 'name = "req"\n[gate]\nrun = "just branch"\n' >"$T/bare-repo/main/.pullman.toml"
for dir in "" "$T/other-state"; do
    out="$(cd "$T/bare-repo/main" && PULLMAN_STATE_DIR="$dir" pullman context 2>&1)"
    [ $? = 2 ] && printf '%s' "$out" | contains "the main checkout of this worktree cannot be found" &&
        ! printf '%s' "$out" | contains "no board config found" &&
        pass "and so does a worktree of a bare clone in .git (${dir:-no session})" ||
        fail "context in a worktree of a bare clone in .git, state dir '$dir': $out"
done
# So can a separate git directory, which hides the main checkout even from itself.
mkdir -p "$T/apart-data"
git init -q --separate-git-dir "$T/apart-data/.git" "$T/apart-repo"
printf 'name = "req"\n[gate]\nrun = "just apart"\n' >"$T/apart-repo/.pullman.toml"
git -C "$T/apart-repo" add .pullman.toml
git -C "$T/apart-repo" commit -q -m init
git -C "$T/apart-repo" worktree add -q "$T/apart-tree" -b apart
for tree in apart-repo apart-tree; do
    out="$(cd "$T/$tree" && pullman context 2>&1)"
    [ $? = 2 ] && printf '%s' "$out" | contains "the main checkout of this worktree cannot be found" &&
        ! printf '%s' "$out" | contains "no board config found" &&
        pass "and so does $tree, with a separate git directory named .git" ||
        fail "context in $tree, with a separate git directory named .git: $out"
done
git -C "$NAMED" worktree add -q "$T/named-tree" -b named-tree
for repo in "$SPLIT" "$NAMED" "$T/named-tree"; do
    out="$(cd "$repo" && pullman context 2>&1)"
    [ $? = 2 ] && printf '%s' "$out" | contains "no board config found" &&
        pass "and $(basename "$repo") has no config" || fail "context in $repo: $out"
done
printf 'name = "req"\n[gate]\nrun = "just branch"\n' >"$T/split-tree/.pullman.toml"
out="$(cd "$T/split-tree" && pullman context 2>&1)" && printf '%s\n' "$out" | contains -x "gate.run: just branch" &&
    pass "and the worktree's own .pullman.toml still loads" || fail "context with the worktree's config: $out"
rm -f "$T/split-tree/.pullman.toml"
printf 'name = "req"\n[gate]\nrun = "just default"\n' >"$NAMED/.pullman.toml"
kill "$BOARD_PID"
for _ in $(seq 100); do kill -0 "$BOARD_PID" 2>/dev/null || break; sleep 0.1; done
in_named "$T/named-state" context && printf '%s\n' "$out" | contains -x "gate.run: just named" &&
    pass "a session that outlives its board keeps the board's config, not the repo's" ||
    fail "context after the board stopped: $out"
PULLMAN_CONFIG="$NAMED/.pullman.toml" in_named "$T/named-state" context &&
    printf '%s\n' "$out" | contains -x "gate.run: just named" &&
    pass "and PULLMAN_CONFIG does not replace it" || fail "context with PULLMAN_CONFIG set: $out"
in_named "$T/named-state" doctor
printf '%s\n' "$out" | contains -E '^on +converge_gate +just named$' &&
    pass "and doctor names that config's gate" || fail "doctor with a named config: $out"
in_named "$T/no-such-dir" context && printf '%s\n' "$out" | contains -x "gate.run: just default" &&
    pass "and a directory with no lock reads the repo's" || fail "context with a default config: $out"
mkdir -p "$T/found-state"
fake_board "$T/found-state" "$NAMED"
PULLMAN_CONFIG="$T/named.toml" in_named "$T/found-state" context &&
    printf '%s\n' "$out" | contains -x "gate.run: just default" &&
    pass "PULLMAN_CONFIG does not replace a config the board found from the repo" ||
    fail "context with PULLMAN_CONFIG set and a found config: $out"
PULLMAN_CONFIG="$T/named.toml" in_named "$T/configless-state" context &&
    printf '%s\n' "$out" | contains -x "gate.run: just named" &&
    pass "and still counts with the lock of an older board, which names no config" ||
    fail "context with PULLMAN_CONFIG set and an older lock: $out"
# A directory in the lock's place cannot be read, not even by root.
mkdir -p "$T/unreadable-state/board.lock" "$T/empty-state"
touch "$T/empty-state/board.lock"
for dir in unreadable-state empty-state; do
    for command in context "merge-check --repo acme/named --pr 7 --head $(printf 'a%.0s' {1..40})"; do
        # shellcheck disable=SC2086 # the arguments are split on purpose
        in_named "$T/$dir" $command
        [ $? = 2 ] && printf '%s' "$out" | contains "the board lock could not be read" &&
            pass "${command%% *} stops at the lock in $dir" || fail "$command with $dir: $out"
    done
    in_named "$T/$dir" doctor
    [ $? = 1 ] && printf '%s' "$out" | contains "the board lock could not be read" &&
        pass "doctor stops at the lock in $dir" || fail "doctor with $dir: $out"
done

for s in req-pr-7-converge other-pr-7-converge; do
    ZMX_SESSION="$s" req
    [ "$rc" = 1 ] && [ ! -f "$REQ_LOG" ] && printf '%s' "$out" | contains "would restart this session" &&
        pass "refuses inside $s, which the board would restart" || fail "inside $s: $rc $out"
done
PULLMAN_SESSION=req-pr-7-converge req
[ "$rc" = 1 ] && [ ! -f "$REQ_LOG" ] && pass "refuses inside #7's converge session in the agent view" ||
    fail "inside an agent view converge: $rc $out"
for s in req-pr-77-converge req-pr-7 req-pr-7-converge-x; do
    ZMX_SESSION="$s" req --dry-run
    [ "$rc" = 0 ] && pass "does not mistake $s for #7's converge session" || fail "from $s: $rc $out"
done

for bad in abc 7a ""; do
    req_bad="$(cd "$WT" && pullman request converge --pr "$bad" 2>&1)"
    [ $? = 1 ] && printf '%s' "$req_bad" | contains "must be a pull request number" &&
        pass "--pr '$bad' is refused" || fail "--pr '$bad': $req_bad"
done
out="$(cd "$WT" && pullman request review --pr 7 2>&1)"
[ $? = 2 ] && pass "only converge can be requested" || fail "request review: $out"

for st in MERGED CLOSED; do
    pr_is false "$st"
    req --force
    [ "$rc" = 3 ] && [ ! -f "$REQ_LOG" ] && printf '%s' "$out" | contains "#7 is $st, so there is nothing to converge" &&
        pass "a $st pull request is skipped, even with --force" || fail "$st: $rc $out"
done
pr_is true OPEN
req
[ "$rc" = 3 ] && printf '%s' "$out" | contains "#7 is a draft" && pass "a draft is skipped" || fail "draft: $rc $out"
req --force
[ "$rc" = 0 ] && posted_to "$MAIN_PORT" && pass "unless --force" || fail "draft --force: $rc $out"
pr_is false OPEN

out="$(cd "$T" && pullman request converge --pr 7 --root "$REQ" 2>&1)"
[ $? = 1 ] && printf '%s' "$out" | contains "is on main, not #7's branch feat" &&
    pass "a root on another branch is refused, since it would judge the wrong diff" || fail "wrong root: $out"
echo '{"isDraft":false,"baseRefName":"main","headRefName":"feat","isCrossRepository":true,"state":"OPEN"}' >"$T/gh-pr.json"
req --dry-run
[ "$rc" = 1 ] && printf '%s' "$out" | contains "is on feat, not #7's branch pr-7" &&
    pass "a fork's head named like our branch does not pass for it" || fail "fork on our branch: $rc $out"
git -C "$REQ" worktree add -q "$T/req-pr-7" -b pr-7 feat
out="$(cd "$T" && pullman request converge --pr 7 --root "$T/req-pr-7" --dry-run 2>&1)"
[ $? = 0 ] && printf '%s' "$out" | contains "would start a converge on #7" &&
    pass "a fork is converged in the board's pr-<n> worktree" || fail "fork worktree: $out"
pr_is false OPEN

echo '[{"number": 5, "isCrossRepository": true}, {"number": 6, "isCrossRepository": false}]' >"$T/gh-below.json"
req --force
[ "$rc" = 3 ] && [ ! -f "$REQ_LOG" ] && printf '%s' "$out" | contains "stacked on #6 (main)" &&
    pass "a pull request stacked on another open one is skipped, even with --force" || fail "stacked: $rc $out"
echo '[{"number": 5, "isCrossRepository": true}]' >"$T/gh-below.json"
req --dry-run
[ "$rc" = 0 ] && ! printf '%s' "$out" | contains "stacked" &&
    pass "a fork's pull request from a branch named like the base is not a stack" || fail "fork head: $rc $out"
rm "$T/gh-below.json"
req --base side --dry-run
[ "$rc" = 0 ] && printf '%s' "$out" | contains "origin/side is not here to compare against" &&
    pass "--base names the base, and a base not fetched assumes nothing is trivial" || fail "--base: $rc $out"

branch_with 'mkdir -p docs && seq 1 80 >docs/guide.md && seq 1 30 >README.md'
req
[ "$rc" = 3 ] && printf '%s' "$out" | contains "only touches documentation" &&
    pass "a docs-only diff is left to the reader, whatever its size" || fail "docs: $rc $out"
for change in 'seq 1 25 >requirements.txt' 'git mv src/app.py src/app.md && seq 1 25 >>src/app.md'; do
    branch_with "$change"
    req --dry-run
    [ "$rc" = 0 ] && printf '%s' "$out" | contains "changes 25 line(s) across 1 file(s)" &&
        pass "'$change' is not documentation" || fail "'$change': $rc $out"
done
branch_with 'git mv src/app.py src/main.py'
req
[ "$rc" = 3 ] && printf '%s' "$out" | contains "only moves files" &&
    pass "a rename-only diff is left to the reader" || fail "rename: $rc $out"
branch_with 'printf "a\nb\n" >>src/app.py && echo x >src/new.py'
req
[ "$rc" = 3 ] && printf '%s' "$out" | contains "is 3 line(s) across 2 file(s), within the 20/3 limit" &&
    pass "a small diff is left to the reader, saying the limit" || fail "small: $rc $out"
req --max-lines 2
[ "$rc" = 0 ] && posted_to "$MAIN_PORT" && pass "--max-lines lowers the limit" || fail "--max-lines: $rc $out"
req --max-files 1 --dry-run
[ "$rc" = 0 ] && printf '%s' "$out" | contains "changes 3 line(s) across 2 file(s)" &&
    pass "and --max-files" || fail "--max-files: $rc $out"
req --force --dry-run
[ "$rc" = 0 ] && ! printf '%s' "$out" | contains "line(s)" && pass "--force skips the size rules" ||
    fail "small --force: $rc $out"
branch_with 'printf "\000\001" >src/blob.bin'
req --dry-run
[ "$rc" = 0 ] && pass "a binary file is never small" || fail "binary: $rc $out"
branch_with 'true'
req --dry-run
[ "$rc" = 0 ] && printf '%s' "$out" | contains "the diff against origin/main is empty" &&
    pass "an empty diff is not assumed trivial" || fail "empty: $rc $out"

branch_with 'seq 1 60 >>src/app.py'
echo '409 {"error": "a stacked pull request is converged once it targets the trunk"}' >"$T/req-reply"
req
[ "$rc" = 1 ] && printf '%s' "$out" | contains "the board refused to start it: " &&
    printf '%s' "$out" | contains "once it targets the trunk" &&
    pass "a refusal from the board is exit 1, with its reason" || fail "refused: $rc $out"
echo '200 {"ok": false, "message": "zmx said no"}' >"$T/req-reply"
req
[ "$rc" = 1 ] && printf '%s' "$out" | contains "zmx said no" && pass "and so is an answer that is not ok" ||
    fail "not ok: $rc $out"
rm "$T/req-reply"

out="$(cd "$GHREPO" && pullman --help 2>&1)"
printf '%s' "$out" | contains -- "--no-open" && printf '%s' "$out" | contains "commands: setup, init, doctor" &&
    pass "--help is the board's, naming the commands" || fail "--help: $out"

section "app build and app open run the shell's build script for this repo"

# A build script, a toolchain and an opener that only record what they were asked.
# The toolchain answers until $T/no-tauri or $T/no-platform-tools exists, and
# cargo notes the directory it ran in.
APPBIN="$T/appbin"
mkdir -p "$APPBIN"
cat >"$APPBIN/cargo" <<EOF
#!/bin/sh
pwd -P >"$T/cargo-dir"
[ "\$*" = "tauri --version" ] && [ ! -e "$T/no-tauri" ] && echo "tauri-cli 2.0.0" && exit 0
exit 1
EOF
printf '#!/bin/sh\n[ ! -e "%s/no-platform-tools" ]\n' "$T" >"$APPBIN/xcode-select"
cp "$APPBIN/xcode-select" "$APPBIN/pkg-config"
printf '#!/bin/sh\necho "$*" >>"%s/launched"\n' "$T" >"$APPBIN/open"
cat >"$T/build-app.sh" <<EOF
#!/bin/sh
out="\${PULLMAN_APP_OUT:-$T/app-out}"
case "\$(uname -s)" in
Darwin) app="\$out/Pullman · rocket.app" ;;
*) app="\$out/pullman-rocket.deb" ;;
esac
case "\$*" in
*--host*)
    case "\$(uname -s)" in
    Darwin) app="\$out/Pullman.app" ;;
    *) app="\$out/pullman.deb" ;;
    esac
    ;;
esac
if [ "\$1" = --dry-run ]; then
    echo "app:       \$app"
    exit 0
fi
echo "\$* python=\$PULLMAN_PYTHON" >>"$T/builds"
[ -e "$T/build-fails" ] && echo "board-app: the compile failed" >&2 && exit 1
mkdir -p "\$out"
case "\$app" in
*.app) mkdir -p "\$app" ;;
*)
    touch "\$app"
    printf '#!/bin/sh\necho "\$0" >>"%s/launched"\n' "$T" >"\${app%.deb}.AppImage"
    chmod +x "\${app%.deb}.AppImage"
    ;;
esac
echo "board-app: built \$app"
EOF
chmod +x "$APPBIN"/* "$T/build-app.sh"
export PULLMAN_APP_BUILD_SCRIPT="$T/build-app.sh"

NO_CARGO="$(path_without cargo)"
out="$(cd "$REPO" && PATH="$NO_CARGO" pullman app build 2>&1)"
[ $? = 1 ] && printf '%s' "$out" | contains "Rust is not installed" &&
    pass "without cargo the build refuses, and says why" || fail "app build without cargo: $out"
out="$(cd "$REPO" && PATH="$NO_CARGO" pullman doctor 2>&1)"
printf '%s\n' "$out" | contains -E '^off +app +Rust is not installed' &&
    pass "and doctor reports the app as off" || fail "doctor without cargo: $out"
printf '%s\n' "$out" | contains -E '^off +host +Rust is not installed' &&
    pass "and the host as off too" || fail "doctor's host without cargo: $out"
out="$(cd "$REPO" && PATH="$NO_CARGO" pullman host --no-open 2>&1)"
[ $? = 1 ] && printf '%s' "$out" | contains -F "cannot build the host: Rust is not installed" &&
    pass "without cargo the host refuses, and says why" || fail "host without cargo: $out"
cat >"$T/host-stub" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" "\$PULLMAN_PYTHON" >"$T/host-ran"
EOF
chmod +x "$T/host-stub"
out="$(cd "$REPO" && PULLMAN_HOST_BINARY="$T/host-stub" pullman host --port 9001 --no-open 2>&1)"
[ "$(sed -n 1p "$T/host-ran" 2>/dev/null)" = "--port 9001 --no-open" ] &&
    [ -x "$(sed -n 2p "$T/host-ran")" ] &&
    pass "pullman host runs the host with its options, and the interpreter boards start on" ||
    fail "pullman host: $out / $(cat "$T/host-ran" 2>/dev/null)"
out="$(cd "$REPO" && PATH="$NO_CARGO" pullman lane status 2>&1)"
[ $? = 1 ] && printf '%s' "$out" | contains -F "cannot build the host: Rust is not installed" &&
    pass "without cargo pullman lane refuses, and says why" || fail "lane without cargo: $out"
cat >"$T/lane-stub" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" "\$\$" >"$T/lane-ran"
EOF
chmod +x "$T/lane-stub"
(cd "$REPO" && PULLMAN_LANE_BINARY="$T/lane-stub" exec python3 "$BOARD" lane run --pool test -- echo --pool x) &
lane_caller=$!
wait "$lane_caller"
[ "$(sed -n 1p "$T/lane-ran" 2>/dev/null)" = "run --pool test -- echo --pool x" ] &&
    [ "$(sed -n 2p "$T/lane-ran")" = "$lane_caller" ] &&
    pass "pullman lane hands every word to pullman-lane, in its own process" ||
    fail "pullman lane: $(cat "$T/lane-ran" 2>/dev/null)"

export PATH="$APPBIN:$PATH"
touch "$T/no-tauri"
out="$(cd "$REPO" && pullman app build 2>&1)"
[ $? = 1 ] && printf '%s' "$out" | contains "cargo install tauri-cli" &&
    pass "without the Tauri CLI it names the install command" || fail "app build without tauri: $out"
install="$(PYTHONPATH="$BOARD" python3 -c 'from pullman import desktop; print(desktop.TAURI_INSTALL)')"
grep -qF "Install it with: $install" "$PKG/shell/tauri/build.sh" &&
    pass "the same install command the build script gives" || fail "build.sh does not name: $install"
rm "$T/no-tauri"
touch "$T/no-platform-tools"
case "$(uname -s)" in Darwin) want="Xcode command line tools" ;; *) want="WebKitGTK 4.1" ;; esac
out="$(cd "$REPO" && pullman app build 2>&1)"
[ $? = 1 ] && printf '%s' "$out" | contains "$want" && pass "without the platform's tools it names them" ||
    fail "app build without $want: $out"
rm "$T/no-platform-tools"
[ ! -e "$T/builds" ] && pass "and no refused build ran the script" || fail "the script ran: $(cat "$T/builds")"

out="$(cd "$REPO" && pullman doctor 2>&1)"
printf '%s\n' "$out" | contains -E '^on +app +can be built' &&
    pass "with every tool doctor says it can be built" || fail "doctor: $out"
[ "$(cat "$T/cargo-dir")" = "$(cd "$(dirname "$PULLMAN_APP_BUILD_SCRIPT")" && pwd -P)" ] &&
    pass "and asks cargo from the build script's directory, not the project's" ||
    fail "cargo ran in $(cat "$T/cargo-dir")"

out="$(cd "$REPO" && pullman app open 2>&1)"
[ $? = 1 ] && printf '%s' "$out" | contains 'not built yet. Run `pullman app build`' &&
    pass "open before a build says to build first" || fail "app open before a build: $out"

case "$(uname -s)" in
Darwin) APP="$T/app-out/Pullman · rocket.app" LAUNCHED="$APP" ;;
*) APP="$T/app-out/pullman-rocket.deb" LAUNCHED="$T/app-out/pullman-rocket.AppImage" ;;
esac
out="$(cd "$REPO" && pullman app build 2>&1)"
rc=$?
[ "$rc" = 0 ] && printf '%s' "$out" | contains -F "pullman: the app is at $APP" &&
    pass "a build prints where the app landed" || fail "app build exited $rc: $out"
grep -qxF "$REPO python=$(python3 -c 'import sys; print(sys.executable)')" "$T/builds" &&
    pass "the script built this repo, on the interpreter pullman runs on" || fail "builds: $(cat "$T/builds")"

# Waits for the opener, which an AppImage runs on its own.
launched() {
    for _ in $(seq 50); do
        grep -qF "$1" "$T/launched" 2>/dev/null && return 0
        sleep 0.1
    done
    return 1
}
out="$(cd "$REPO" && pullman app open 2>&1)"
[ $? = 0 ] && launched "$LAUNCHED" && pass "open launches the built app" || fail "app open: $out"

OUT_DIR="$T/elsewhere"
rm -f "$T/launched"
out="$(cd "$REPO" && pullman app build --out "$OUT_DIR" --open 2>&1)"
[ $? = 0 ] && printf '%s' "$out" | contains -F "the app is at $OUT_DIR/" && launched "$OUT_DIR/" &&
    pass "--out builds into the directory it names, and --open launches it" ||
    fail "app build --out --open: $out"

case "$(uname -s)" in
Darwin) HOST_APP="$T/app-out/Pullman.app" HOST_LAUNCHED="$HOST_APP" ;;
*) HOST_APP="$T/app-out/pullman.deb" HOST_LAUNCHED="$T/app-out/pullman.AppImage" ;;
esac
out="$(cd "$REPO" && pullman app open --host 2>&1)"
[ $? = 1 ] && printf '%s' "$out" | contains 'not built yet. Run `pullman app build --host`' &&
    pass "open --host before its build names the build that makes it" || fail "app open --host: $out"
rm -f "$T/launched"
out="$(cd "$REPO" && pullman app build --host --open 2>&1)"
[ $? = 0 ] && printf '%s' "$out" | contains -F "the app is at $HOST_APP" &&
    grep -qx -- "--host python=.*" "$T/builds" && launched "$HOST_LAUNCHED" &&
    pass "build --host builds the one app for every repo, naming no repo, and --open launches it" ||
    fail "app build --host: $out / $(cat "$T/builds")"

touch "$T/build-fails"
out="$(cd "$REPO" && pullman app build 2>&1)"
[ $? = 1 ] && printf '%s' "$out" | contains "the compile failed" &&
    printf '%s' "$out" | contains "the build failed (exit 1)" &&
    pass "a failed build exits 1 with the script's own message" || fail "a failed build: $out"
rm "$T/build-fails"

out="$(cd "$REPO" && PULLMAN_APP_BUILD_SCRIPT="$T/missing.sh" pullman app build 2>&1)"
[ $? = 1 ] && printf '%s' "$out" | contains "missing.sh is missing" &&
    pass "a missing build script is named" || fail "app build without its script: $out"

finish
