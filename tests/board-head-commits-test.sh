#!/usr/bin/env bash
# Tests the branch heads a pull request card reports (`describe_heads` in
# snapshot.py, and the rows the page draws from them). The local and remote
# heads are shown apart, so an unpushed commit is visible.
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

expect() { printf '%s\n' "$OUT" | contains -xF "$1" && pass "$2" || fail "$2: wanted '$1' in: $OUT"; }

if PYTHONPATH="$BOARD" python3 <<'PY'
import os
import subprocess
import sys

from pullman import model
from pullman import snapshot

root = os.environ["ROOT"]
real = subprocess.run(
    ["git", "-C", root, "rev-parse", "HEAD"],
    capture_output=True, text=True, check=True,
).stdout.strip()
missing = "0" * 40

failures = []

def pull(number, local, remote):
    return model.PullRequest(
        number=number, title="t", branch=f"b{number}", base="dev", url="u",
        local_head={"sha": local} if local else None,
        remote_head={"sha": remote} if remote else None,
    )

out = snapshot.describe_heads([pull(1, real, real)], root)[0]
if not out.local_head.get("subject"):
    failures.append("a known sha was left undescribed")
elif out.local_head.get("ts") is None:
    failures.append("a known sha was described with no date")
else:
    print("  ok  a known sha gets its subject and date")

# An unfetched sha must not cost the known ones their descriptions.
out = snapshot.describe_heads([pull(1, real, missing), pull(2, real, real)], root)
if not out[0].local_head.get("subject"):
    failures.append("one unfetched sha left the other pull requests undescribed")
elif not out[1].remote_head.get("subject"):
    failures.append("one unfetched sha left a later pull request undescribed")
else:
    print("  ok  an unfetched sha does not cost the others their descriptions")

if out[0].remote_head.get("sha") != missing:
    failures.append("an unfetched sha was dropped rather than left undescribed")
elif out[0].remote_head.get("subject"):
    failures.append("an unfetched sha was given a subject it cannot have")
else:
    print("  ok  an unfetched sha keeps its sha and gains nothing else")

if snapshot.describe_heads([pull(1, None, None)], root)[0].local_head is not None:
    failures.append("a pull with no heads gained one")
else:
    print("  ok  a pull request with no heads is left alone")

# A poll asks git only for what no earlier one described.
asked = []
read = snapshot._read_commits
snapshot._read_commits = lambda shas, where: asked.append(shas) or read(shas, where)
snapshot.describe_heads([pull(1, real, real)], root)
if asked:
    failures.append(f"a commit described before was read again: {asked}")
for _ in range(2):
    snapshot.describe_heads([pull(1, real, missing)], root)
if asked != [{missing}, {missing}]:
    failures.append(f"a commit not fetched yet was not the only one asked for each time: {asked}")
snapshot._read_commits = lambda shas, where: {sha: {"subject": sha, "ts": 1.0} for sha in shas}
for n in range(snapshot.DESCRIBED_LIMIT + 10):
    found = snapshot.describe_heads([pull(1, f"{n:040x}", None)], root)[0]
    if found.local_head.get("subject") != f"{n:040x}":
        failures.append(f"commit {n} lost its description")
        break
if len(snapshot._described) > snapshot.DESCRIBED_LIMIT:
    failures.append(f"{len(snapshot._described)} descriptions are kept, over the limit")
snapshot._read_commits = read
snapshot._described.clear()
if not failures:
    print("  ok  a commit is read from git once, and the descriptions kept are bounded")

out = snapshot.describe_heads([pull(1, real, real)], "/nonexistent-for-this-test")
if out[0].local_head.get("sha") != real:
    failures.append("an unreadable repository lost the shas as well as the subjects")
else:
    print("  ok  an unreadable repository degrades to shas alone")

for line in failures:
    print(f"FAIL: {line}", file=sys.stderr)
sys.exit(1 if failures else 0)
PY
then
    pass "every pull request carries its head commits"
else
    fail "a pull request is missing or misreports its head commits"
fi

if have node "the row of the head commits cannot be drawn"; then
    OUT=$(page_js - 2>&1 <<'JS'
const a = { sha: "a".repeat(40), subject: "one", ts: now() - 120 }, b = { sha: "b".repeat(40), subject: "two", ts: now() - 60 };
const row = pr => headsRow(pr).replace(/<[^>]+>/g, " ").replace(/\s+/g, " ").trim();
console.log("agree", row({ local_head: a, remote_head: a }));
console.log("ahead", row({ local_head: b, remote_head: a }), headsRow({ local_head: b, remote_head: a }).includes(headLine("Remote", a)));
console.log("unpushed", row({ local_head: b }));
console.log("remote", row({ remote_head: a }));
console.log("neither", headsRow({}) === "" && headsRow(null) === "");
console.log("panel", pullFacts({ number: 7, remote_head: a }).includes("data-pv-history"));
JS
)
    expect "agree Last commit aaaaaaa 2m ago" "the panel says when the newest commit was made once both sides agree"
    expect "ahead Last commit bbbbbbb differs from GitHub true" "a local head that differs from the remote is marked, with the remote's on hover"
    expect "unpushed Last commit bbbbbbb not pushed" "and one with no remote is not pushed"
    expect "remote Last commit aaaaaaa 2m ago" "a branch with no worktree here shows the remote's"
    expect "neither true" "with no head known there is no row"
    expect "panel true" "the row opens the history"
fi

finish
