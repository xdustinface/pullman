#!/usr/bin/env bash
# Every feature is optional (features.py, config.py). A section's presence turns
# its feature on and `enabled = false` turns it off, the snapshot sends the map,
# and a board configured with only a name and a GitHub repo draws only that.
#
# Configs are parsed and snapshots built in-process against a throwaway
# checkout. Nothing here starts a server or a session.
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

WORK=$(mktemp -d)
mkdir -p "$WORK/repo"
git -C "$WORK/repo" init -q

expect() {
	if printf '%s\n' "$OUT" | contains -xF "$1"; then pass "$2"; else fail "$2 (wanted '$1' in: $(printf '%s' "$OUT" | tr '\n' '|'))"; fi
}

# Runs <python> with `load(toml)` parsing a config for the throwaway checkout.
py() {
	PYTHONPATH="$BOARD" python3 - "$WORK" "$FIXTURES" 2>&1 <<PY
import pathlib, sys
import config, features, sessions, state
work = pathlib.Path(sys.argv[1])
fixtures = pathlib.Path(sys.argv[2])
state.adopt(work / "state")
def load(text):
    path = work / "repo" / ".board.toml"
    path.write_text(text)
    return config.load(str(path))
def on(cfg):
    return sorted(k for k, v in features.of(cfg).items() if v is True)
$1
PY
}

section "the features map follows the config"

OUT=$(py '
minimal = load("name = \"rocket\"\n[github]\nrepo = \"acme/rocket\"\n")
print("minimal", on(minimal))
legacy = config.load(str(fixtures / "legacy-board.toml"), cwd=work / "repo")
print("legacy", on(legacy))
')
expect "minimal ['github']" "a config with only a name and [github] turns on the merge queue and nothing else"
expect "legacy ['accounts', 'app_run', 'appruns', 'coordinator', 'dev_red', 'github', 'lanes', 'leases', 'machine', 'processes', 'providers', 'worktrees']" \
	"a full config turns on every section it names"

OUT=$(py '
for section, body in (
    ("github", "repo = \"acme/rocket\""),
    ("worktrees", ""),
    ("processes", ""),
    ("appruns", "dir = \"runs\""),
    ("accounts", "command = \"acct.sh\""),
    ("dev_red", ""),
    ("coordinator", ""),
):
    present = on(load(f"name = \"rocket\"\n[{section}]\n{body}\n"))
    off = on(load(f"name = \"rocket\"\n[{section}]\nenabled = false\n{body}\n"))
    print(section, section in present, section in off)
pool = "[[pools]]\nkind = \"slots\"\nname = \"lanes\"\ndir = \"s\"\ntotal = 2\n"
print("pool", on(load("name = \"rocket\"\n" + pool)), on(load("name = \"rocket\"\n" + pool + "enabled = false\n")))
try:
    load("name = \"rocket\"\n[github]\nrepo = \"a/b\"\nenabled = \"no\"\n")
except config.ConfigError as exc:
    print("bad enabled", "enabled must be true or false" in str(exc))
')
for section in github worktrees processes appruns accounts dev_red coordinator; do
	expect "$section True False" "[$section] is on when present and off with enabled = false"
done
expect "pool ['lanes', 'machine'] []" "a pool entry follows the same rule, and the machine panel with it"
expect "bad enabled True" "an enabled flag that is not a boolean is refused rather than guessed at"

section "the snapshot carries it"

OUT=$(py '
import snapshot
board = snapshot.Board(load("name = \"rocket\"\n"))
snap = board.snapshot(blocking=True)
print("bare", sorted(k for k, v in snap["features"].items() if v))
print("same", snap["features"] == features.of(board.cfg))
board.close()
')
expect "bare []" "a board with only a name has every feature off"
expect "same True" "and the snapshot sends the map the config builds"

finish
