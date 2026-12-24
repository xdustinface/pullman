#!/usr/bin/env bash
# The Claude Code plugin in plugin/ and the marketplace that lists it: valid
# manifests, a version in step with pyproject.toml, well-formed skills, no
# personal paths, and a converge loop that names only files the plugin ships.
set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# Prints one line per problem found in the clone at <root>, nothing when it is sound.
problems() {
    python3 - "$1" <<'PY'
import json
import re
import sys
import tomllib
from pathlib import Path

root = Path(sys.argv[1])
found = []
PERSONAL = ("/Users/", "~/GIT", "~/.claude/scripts")


def load(path):
    try:
        data = json.loads(path.read_text())
    except FileNotFoundError:
        found.append(f"{path.relative_to(root)} is missing")
        return None
    except json.JSONDecodeError as exc:
        found.append(f"{path.relative_to(root)} is not valid JSON: {exc}")
        return None
    if not isinstance(data, dict):
        found.append(f"{path.relative_to(root)} is not a JSON object")
        return None
    return data


def text(value):
    return isinstance(value, str) and value.strip() != ""


version = tomllib.loads((root / "pyproject.toml").read_text())["project"]["version"]
market = load(root / ".claude-plugin" / "marketplace.json") or {}
if market and not text(market.get("name")):
    found.append("marketplace.json has no name")
if market and not text((market.get("owner") or {}).get("name")):
    found.append("marketplace.json has no owner.name")
entries = market.get("plugins")
if market and not (isinstance(entries, list) and entries):
    found.append("marketplace.json lists no plugins")
    entries = []
for entry in entries or []:
    name, source = entry.get("name"), entry.get("source")
    if not text(name) or not text(source):
        found.append(f"marketplace.json has a plugin without a name or source: {entry}")
        continue
    if not source.startswith("./") or ".." in source:
        found.append(f"marketplace.json plugin {name}: source {source} is not a ./ path inside the repo")
        continue
    manifest = load(root / source / ".claude-plugin" / "plugin.json")
    if manifest is None:
        continue
    if manifest.get("name") != name:
        found.append(f"plugin.json name {manifest.get('name')!r} is not {name!r} as listed")
    if manifest.get("version") != version:
        found.append(f"plugin.json version {manifest.get('version')!r} is not {version!r} as in pyproject.toml")
    if manifest.get("license") != "Apache-2.0":
        found.append(f"plugin.json license {manifest.get('license')!r} is not 'Apache-2.0'")

plugin = root / "plugin"
skills = sorted(path for path in (plugin / "skills").glob("*") if path.is_dir())
if not skills:
    found.append("plugin/skills holds no skill")
for skill in skills:
    where = f"plugin/skills/{skill.name}/SKILL.md"
    try:
        body = (skill / "SKILL.md").read_text()
    except FileNotFoundError:
        found.append(f"{where} is missing")
        continue
    head = re.match(r"---\n(.*?)\n---\n", body, re.S)
    if not head:
        found.append(f"{where} has no frontmatter between --- lines")
        continue
    fields = {}
    for line in head.group(1).splitlines():
        pair = re.fullmatch(r"([a-z][a-z0-9-]*):\s*(.*)", line)
        if not pair:
            found.append(f"{where} frontmatter line is not `key: value`: {line!r}")
            continue
        fields[pair.group(1)] = pair.group(2).strip().strip("\"'")
    if fields.get("name") != skill.name:
        found.append(f"{where} name {fields.get('name')!r} is not its directory {skill.name!r}")
    if not fields.get("description"):
        found.append(f"{where} has no description")

for path in sorted(p for p in plugin.rglob("*") if p.is_file()):
    content = path.read_text(errors="replace")
    for personal in PERSONAL:
        if personal in content:
            found.append(f"{path.relative_to(root)} holds the personal path {personal}")

for path in sorted([*(plugin / "scripts").glob("*"), *(plugin / "bin").glob("*")]):
    if not path.stat().st_mode & 0o111:
        found.append(f"{path.relative_to(root)} is not executable")

converge = plugin / "skills" / "converge"
loop = converge / "loop.js"
if loop.is_file():
    source = loop.read_text()
    for name in sorted(set(re.findall(r"\b([a-z-]+\.md)\b", source))):
        if not ((converge / name).is_file() or (converge / "rubrics" / name).is_file()):
            found.append(f"plugin/skills/converge/loop.js names {name}, which the skill does not ship")
    scripts = sorted(set(re.findall(r"\bBIN \+ '/([a-z-]+)'", source)))
    if not scripts:
        found.append("plugin/skills/converge/loop.js runs no script this check can read")
    for name in scripts:
        if not (plugin / "scripts" / name).is_file():
            found.append(f"plugin/skills/converge/loop.js runs scripts/{name}, which the plugin does not ship")

print("\n".join(found))
PY
}

section "the plugin in this clone"

OUT=$(problems "$ROOT")
[ -z "$OUT" ] && pass "the manifests, the skills and their paths are sound" ||
    fail "the plugin has problems: $OUT"

section "the check skill's verdict lines are ones the board reads"

# Every verdict line the skill tells a review to print, each under its own
# verification line, must parse to the verdict its words name.
VERDICTS=$(cd "$PULLMAN_TEST_HOME" && PYTHONPATH="$BOARD" python3 - "$ROOT/plugin/skills/check/SKILL.md" <<'PY'
import sys
from pathlib import Path

from pullman import workflow

for line in Path(sys.argv[1]).read_text().splitlines():
    if line.startswith("**Verdict:**"):
        screen = f"{line}\n**Verification:** not run by this review.\n"
        print(f"{workflow.parse_verdict(screen)} {line}")
PY
)
printf '%s\n' "$VERDICTS" | contains -x -F "ready **Verdict:** READY TO MERGE" &&
    pass "the READY TO MERGE line reads as ready" || fail "READY TO MERGE line: $VERDICTS"
printf '%s\n' "$VERDICTS" | contains -x -F "address **Verdict:** ADDRESS FIRST: <one-line reason>" &&
    pass "the ADDRESS FIRST line reads as address" || fail "ADDRESS FIRST line: $VERDICTS"
[ "$(printf '%s\n' "$VERDICTS" | grep -c .)" = 2 ] &&
    pass "and the skill documents no other verdict line" || fail "verdict lines: $VERDICTS"

section "the pullman preset and the init prefix name skills the plugin ships"

# Prints each `/pullman:<name>` the preset or the work prefix types with no
# plugin/skills/<name>/SKILL.md behind it.
MISSING=$(cd "$PULLMAN_TEST_HOME" && PYTHONPATH="$BOARD" python3 - "$ROOT/plugin/skills" <<'PY'
import re
import sys
from pathlib import Path

from pullman import commands, config

skills = Path(sys.argv[1])
typed = [*config.ACTION_PRESETS[config.PLUGIN_PRESET].values(), commands.PLUGIN_WORK_PREFIX]
for command in typed:
    for name in re.findall(rf"/{commands.PLUGIN}:([a-z0-9-]+)", command):
        if not (skills / name / "SKILL.md").is_file():
            print(f"/{commands.PLUGIN}:{name}")
PY
)
[ -z "$MISSING" ] && pass "every /pullman: command has a skill in plugin/skills" ||
    fail "the preset or the work prefix names skills the plugin lacks: $MISSING"

section "and the checks catch a broken plugin"

# A copy with one defect of each kind, so a check that never fires cannot pass.
BAD="$PULLMAN_TEST_HOME/broken"
mkdir -p "$BAD"
cp -R "$ROOT/.claude-plugin" "$ROOT/plugin" "$ROOT/pyproject.toml" "$BAD/"
python3 - "$BAD" <<'PY'
import json
import sys
from pathlib import Path

bad = Path(sys.argv[1])
market = bad / ".claude-plugin" / "marketplace.json"
data = json.loads(market.read_text())
del data["owner"]
market.write_text(json.dumps(data))
manifest = bad / "plugin" / ".claude-plugin" / "plugin.json"
data = json.loads(manifest.read_text())
data["version"] = "0.0.0-not-pyproject"
manifest.write_text(json.dumps(data))
skills = bad / "plugin" / "skills"
(skills / "nameless").mkdir()
(skills / "nameless" / "SKILL.md").write_text("---\nname: other\n---\n\nBody.\n")
(skills / "bare").mkdir()
(skills / "bare" / "SKILL.md").write_text("No frontmatter.\n")
(skills / "paths").mkdir()
(skills / "paths" / "SKILL.md").write_text(
    "---\nname: paths\ndescription: x\n---\n\nRun /Users/someone/x, ~/GIT/y and ~/.claude/scripts/z.\n"
)
(bad / "plugin" / "scripts" / "converge-wait").chmod(0o644)
(bad / "plugin" / "skills" / "converge" / "rubrics" / "spec.md").unlink()
loop = bad / "plugin" / "skills" / "converge" / "loop.js"
loop.write_text(loop.read_text() + "\nconst MISSING = sh(BIN + '/converge-missing')\n")
PY
OUT=$(problems "$BAD")
for want in \
    "marketplace.json has no owner.name" \
    "plugin.json version '0.0.0-not-pyproject' is not" \
    "plugin/skills/nameless/SKILL.md name 'other' is not its directory 'nameless'" \
    "plugin/skills/nameless/SKILL.md has no description" \
    "plugin/skills/bare/SKILL.md has no frontmatter" \
    "plugin/skills/paths/SKILL.md holds the personal path /Users/" \
    "plugin/skills/paths/SKILL.md holds the personal path ~/GIT" \
    "plugin/skills/paths/SKILL.md holds the personal path ~/.claude/scripts" \
    "plugin/scripts/converge-wait is not executable" \
    "plugin/skills/converge/loop.js names spec.md, which the skill does not ship" \
    "plugin/skills/converge/loop.js runs scripts/converge-missing, which the plugin does not ship"; do
    printf '%s\n' "$OUT" | contains -F -- "$want" && pass "finds: $want" || fail "missed: $want in: $OUT"
done

echo "const BIN = PLUGIN + '/scripts'" >"$BAD/plugin/skills/converge/loop.js"
problems "$BAD" | contains -F "plugin/skills/converge/loop.js runs no script this check can read" &&
    pass "and a loop whose scripts it cannot read" || fail "a loop with no readable script went unnoticed"

echo "{" >"$BAD/.claude-plugin/marketplace.json"
problems "$BAD" | contains -F ".claude-plugin/marketplace.json is not valid JSON" &&
    pass "and a manifest that is not JSON" || fail "a broken marketplace.json went unnoticed"

section "the pullman command the plugin brings"

# Each Pullman it can find prints its own name.
P="$PULLMAN_TEST_HOME/finds"
mkdir -p "$P/clone/plugin/bin" "$P/clone/bin" "$P/alone/bin" "$P/path" "$P/reads" "$P/python" "$P/board/pullman" "$P/cwd/bin" "$P/state" "$P/stale"
cp "$ROOT/plugin/bin/pullman" "$P/clone/plugin/bin/"
cp "$ROOT/plugin/bin/pullman" "$P/alone/bin/"
printf '#!/usr/bin/env python3\nimport json, sys\nprint("clone", *sys.argv[1:])\n' >"$P/clone/bin/pullman"
printf '#!/bin/bash\necho "path $*"\n' >"$P/path/pullman"
printf '#!/bin/bash\nread -r line\necho "read $line"\n' >"$P/reads/pullman"
printf '#!/usr/bin/env python3\nimport json, sys\nprint("python", *sys.argv[1:])\n' >"$P/python/pullman"
chmod +x "$P/clone/bin/pullman" "$P/path/pullman" "$P/reads/pullman" "$P/python/pullman"
for planted in pullman dirname python3; do
    printf '#!/bin/bash\necho "ran a %s from the current directory"\n' "$planted" | tee "$P/cwd/$planted" >"$P/cwd/bin/$planted"
    chmod +x "$P/cwd/$planted" "$P/cwd/bin/$planted"
done
touch "$P/board/pullman/__init__.py" "$P/board/pullman/__main__.py"
printf 'import json, sys\ndef main():\n    print("board", *sys.argv[1:])\n' >"$P/board/pullman/cli.py"
# Each case that starts Python has a `PYTHONPATH` that leads to this file.
echo 'raise SystemExit("ran code from the current directory")' >"$P/cwd/json.py"
PY="$(python3 -c 'import sys; print(sys.executable)')"
printf '%s\n' "$P/board" "$PY" >"$P/state/launch-code"
printf '%s\n' "$P/gone" "$PY" >"$P/stale/launch-code"
found() { (cd "$P/cwd" && env PATH="$1:/usr/bin:/bin" "${@:3}" "$2" context "a b" 2>&1); }
[ "$(found "$P/clone/plugin/bin:$P/path" "$P/clone/plugin/bin/pullman" PULLMAN_STATE_DIR="$P/state" PYTHONPATH=.)" = "board context a b" ] &&
    pass "a board's session runs that board's Pullman, and nothing from the current directory" ||
    fail "board first: $(found "$P/path" "$P/clone/plugin/bin/pullman" PULLMAN_STATE_DIR="$P/state" PYTHONPATH=.)"
[ "$(found "$P/clone/plugin/bin:$P/path" "$P/clone/plugin/bin/pullman" PULLMAN_STATE_DIR="$P/stale")" = "path context a b" ] &&
    pass "a board whose code is gone falls back to the one on PATH, never to itself" || fail "PATH second"
OUT=$(echo "a key" | found "$P/alone/bin:$P/reads:$P/path" "$P/alone/bin/pullman")
[ "$OUT" = "read a key" ] && pass "and the one on PATH reads what the caller pipes in" || fail "PATH stdin: $OUT"
[ "$(found "$P/clone/plugin/bin" "$P/clone/plugin/bin/pullman" PYTHONPATH=.)" = "clone context a b" ] &&
    pass "and then to the clone the plugin sits in, with nothing from the current directory" || fail "clone third"
for relative in "" . bin; do
    [ "$(found "$relative:$P/path" "$P/clone/plugin/bin/pullman")" = "path context a b" ] &&
        [ "$(found "$relative" "$P/clone/plugin/bin/pullman")" = "clone context a b" ] &&
        pass "a PATH entry of '$relative' runs nothing from the current directory" ||
        fail "PATH entry '$relative': $(found "$relative:$P/path" "$P/clone/plugin/bin/pullman")"
done
for relative in . :/nonexistent; do
    OUT=$(found "$P/alone/bin:$P/python" "$P/alone/bin/pullman" PYTHONPATH="$relative")
    [ "$OUT" = "python context a b" ] &&
        pass "the one on PATH imports nothing from the current directory with a PYTHONPATH of '$relative'" ||
        fail "PYTHONPATH '$relative': $OUT"
done
# What a command of the caller's sees: each list, or that it has none, and any copy left behind.
cat >"$P/sees" <<'EOF'
#!/bin/bash
for name in PATH PYTHONPATH ${!PULLMAN_CALLER_@}; do
    case "$(declare -p "$name" 2>/dev/null)" in
    "declare -x"*) echo "$name=${!name}" ;;
    *) echo "$name unset" ;;
    esac
done
EOF
mkdir "$P/shows" "$P/real"
cp "$P/sees" "$P/shows/pullman"
chmod +x "$P/sees" "$P/shows/pullman"
printf '%s\n' "$BOARD" "$PY" >"$P/real/launch-code"
in_lane() {
    (cd "$P/cwd" && env "$@" PULLMAN_STATE_DIR="$P/real" PULLMAN_LANE_BINARY="$P/sees" "$P/clone/plugin/bin/pullman" lane run --pool test -- true 2>&1)
}
OUT=$(in_lane PATH="bin:/usr/bin:/bin" PYTHONPATH=src)
[ "$OUT" = $'PATH=bin:/usr/bin:/bin\nPYTHONPATH=src' ] &&
    pass "a command run in a lane gets the caller's own PATH and PYTHONPATH" || fail "lane environment: $OUT"
OUT=$(in_lane PATH= PYTHONPATH=)
[ "$OUT" = $'PATH=\nPYTHONPATH=' ] && pass "and empty ones stay empty" || fail "empty in a lane: $OUT"
OUT=$(in_lane -u PATH -u PYTHONPATH)
[ "$OUT" = $'PATH unset\nPYTHONPATH unset' ] && pass "and unset ones stay unset" || fail "unset in a lane: $OUT"
shows() { (cd "$P/cwd" && env PATH="bin:$P/shows:/usr/bin:/bin" PYTHONPATH=src "$P/alone/bin/pullman" "$1" 2>&1); }
for name in lane $(PYTHONPATH="$BOARD" python3 -c 'from pullman.accounts import PROVIDERS; print(*PROVIDERS)'); do
    shows "$name" | contains -xF "PULLMAN_CALLER_PYTHONPATH==src" &&
        pass "pullman $name is told what the caller had" || fail "$name: $(shows "$name")"
done
[ "$(shows open)" = "PATH=$P/shows:/usr/bin:/bin"$'\nPYTHONPATH unset' ] &&
    pass "and a command that can start a board is not" || fail "open: $(shows open)"
for copy in one two; do
    mkdir -p "$P/$copy/bin" "$P/$copy/.claude-plugin"
    cp "$ROOT/plugin/bin/pullman" "$P/$copy/bin/"
    cp "$ROOT/plugin/.claude-plugin/plugin.json" "$P/$copy/.claude-plugin/"
done
[ "$(perl -e 'alarm shift; exec @ARGV' 30 env PATH="$P/one/bin:$P/two/bin:$P/path:/usr/bin:/bin" "$P/one/bin/pullman" context "a b" 2>&1)" = "path context a b" ] &&
    pass "two copies of the plugin on PATH do not run each other" || fail "two plugin copies"
OUT=$(found "$P/alone/bin" "$P/alone/bin/pullman") && RC=0 || RC=$?
[ "$RC" = 127 ] && printf '%s' "$OUT" | contains -F "pipx install" &&
    pass "with no Pullman at all it exits 127 and says how to install one" || fail "none: exit $RC, $OUT"

for skill in pr converge; do
    contains -F "plugin/bin/pullman" <"$ROOT/.agents/skills/$skill/SKILL.md" &&
        pass "Codex's $skill skill names it, since Codex puts no plugin command on PATH" ||
        fail "Codex's $skill skill does not name plugin/bin/pullman"
done

section "the converge helper scripts"

SCRIPTS="$ROOT/plugin/scripts"
H="$PULLMAN_TEST_HOME/helpers"
git init -q --bare "$H/origin.git"
git clone -q "$H/origin.git" "$H/wt" 2>/dev/null
printf 'one\n' >"$H/wt/a.txt"
git -C "$H/wt" add a.txt
git -C "$H/wt" commit -qm one
git -C "$H/wt" push -q origin HEAD:main
git -C "$H/wt" checkout -q -b feat
printf 'feature\n' >"$H/wt/a.txt"
git -C "$H/wt" commit -qam feature
check_base() {
    OUT=$(bash "$SCRIPTS/converge-base-check" --root "$H/wt" --base origin/main 2>&1) && RC=0 || RC=$?
}
check_base
[ "$RC" = 0 ] && pass "a branch that merges cleanly exits 0" || fail "clean merge: exit $RC, $OUT"

git clone -q "$H/origin.git" "$H/other" 2>/dev/null
printf 'trunk\n' >"$H/other/a.txt"
git -C "$H/other" commit -qam trunk
git -C "$H/other" push -q origin HEAD:main
check_base
[ "$RC" = 1 ] && printf '%s\n' "$OUT" | contains -Fx "conflict: a.txt" &&
    pass "a base that moved into a conflict exits 1 after fetching it, and names the file" ||
    fail "conflict: exit $RC, $OUT"
OUT=$(bash "$SCRIPTS/converge-base-check" --root "$H/wt" --base origin/missing 2>&1) && RC=0 || RC=$?
[ "$RC" = 2 ] && pass "a base that does not resolve exits 2, never a conflict" || fail "missing base: $OUT"

printf 'built\n__CONVERGE_RC=3\n' >"$H/done.output"
[ "$(bash "$SCRIPTS/converge-wait" "$H/done.output")" = "__CONVERGE_RC=3" ] &&
    pass "the wait prints a finished command's exit code" || fail "wait on a finished command"
printf 'built\n[exited with code 0]\n' >"$H/decoupled.output"
[ "$(bash "$SCRIPTS/converge-wait" "$H/decoupled.output")" = "__CONVERGE_STREAM_DECOUPLED" ] &&
    pass "and says so when the command exited without its sentinel" || fail "wait on a decoupled command"
printf 'building\n' >"$H/running.output"
[ "$(CONVERGE_WAIT_SECS=1 CONVERGE_WAIT_POLL=1 bash "$SCRIPTS/converge-wait" "$H/running.output")" = "__CONVERGE_STILL_RUNNING" ] &&
    pass "and returns still running once its window passes" || fail "wait on a running command"

section "the converge loop, driven with stubbed agents"

if have node "the converge loop cannot be run"; then
    OUT=$(node "$TESTS/converge-loop-test.mjs" 2>&1) && pass "every loop case passes" ||
        fail "the converge loop: $(printf '%s\n' "$OUT" | grep -B3 -A2 'FAIL' | head -40)"
fi

finish
