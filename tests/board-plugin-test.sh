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

for path in sorted((plugin / "scripts").glob("*")):
    if not path.stat().st_mode & 0o111:
        found.append(f"plugin/scripts/{path.name} is not executable")

converge = plugin / "skills" / "converge"
loop = converge / "loop.js"
if loop.is_file():
    source = loop.read_text()
    for name in sorted(set(re.findall(r"\b([a-z-]+\.md)\b", source))):
        if not ((converge / name).is_file() or (converge / "rubrics" / name).is_file()):
            found.append(f"plugin/skills/converge/loop.js names {name}, which the skill does not ship")
    for name in sorted(set(re.findall(r"\$\{BIN\}/([a-z-]+)", source))):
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
loop.write_text(loop.read_text() + "\nconst MISSING = `${BIN}/converge-missing`\n")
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

echo "{" >"$BAD/.claude-plugin/marketplace.json"
problems "$BAD" | contains -F ".claude-plugin/marketplace.json is not valid JSON" &&
    pass "and a manifest that is not JSON" || fail "a broken marketplace.json went unnoticed"

section "the converge loop, driven with stubbed agents"

if have node "the converge loop cannot be run"; then
    OUT=$(node "$TESTS/converge-loop-test.mjs" 2>&1) && pass "every loop case passes" ||
        fail "the converge loop: $(printf '%s\n' "$OUT" | grep -B3 -A2 'FAIL' | head -40)"
fi

finish
