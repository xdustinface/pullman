#!/usr/bin/env bash
# Tests the branch heads a pull request card reports (`describe_heads` in
# scripts/board/snapshot.py, and the rows the page draws from them).
#
# The point of the pair is to make an unpushed commit visible. A branch whose
# worktree is ahead of the remote is invisible everywhere else on this board, and
# it is the state in which a review reads one commit while the gate ran on
# another — so the two sides are reported separately rather than reduced to a
# flag.
#
# The case worth a test is the one that fails silently: a remote head this
# machine has never fetched is an unknown object, and `git log` refuses a whole
# list containing one. Without `--ignore-missing` a single unfetched branch would
# leave every other pull request on the board undescribed, which reads as the
# feature simply not working rather than as an error.
#
# Run standalone:
#
#   bash scripts/tests/board-head-commits-test.sh
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
HTML="$ROOT/scripts/board/web/index.html"
FAILURES=0

fail() { echo "FAIL: $*" >&2; FAILURES=$((FAILURES + 1)); }

ROOT="$ROOT" PYTHONPATH="$ROOT/scripts/board" python3 <<'PY'
import os
import subprocess
import sys

import model
import snapshot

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


# A sha the repository has is described.
out = snapshot.describe_heads([pull(1, real, real)], root)[0]
if not out.local_head.get("subject"):
    failures.append("a known sha was left undescribed")
elif out.local_head.get("ts") is None:
    failures.append("a known sha was described with no date")
else:
    print("  ok  a known sha gets its subject and date")

# The load-bearing case: an unknown sha must not cost the known ones their
# descriptions. Before `--ignore-missing`, git refused the whole list.
out = snapshot.describe_heads([pull(1, real, missing), pull(2, real, real)], root)
if not out[0].local_head.get("subject"):
    failures.append("one unfetched sha left the other pull requests undescribed")
elif not out[1].remote_head.get("subject"):
    failures.append("one unfetched sha left a later pull request undescribed")
else:
    print("  ok  an unfetched sha does not cost the others their descriptions")

# And it survives with its sha, which is what still answers "do the sides agree".
if out[0].remote_head.get("sha") != missing:
    failures.append("an unfetched sha was dropped rather than left undescribed")
elif out[0].remote_head.get("subject"):
    failures.append("an unfetched sha was given a subject it cannot have")
else:
    print("  ok  an unfetched sha keeps its sha and gains nothing else")

# Nothing to describe is not an error, and costs no git call.
if snapshot.describe_heads([pull(1, None, None)], root)[0].local_head is not None:
    failures.append("a pull with no heads gained one")
else:
    print("  ok  a pull request with no heads is left alone")

# A bad root must not take the board down with it.
out = snapshot.describe_heads([pull(1, real, real)], "/nonexistent-for-this-test")
if out[0].local_head.get("sha") != real:
    failures.append("an unreadable repository lost the shas as well as the subjects")
else:
    print("  ok  an unreadable repository degrades to shas alone")

for line in failures:
    print(f"FAIL: {line}", file=sys.stderr)
sys.exit(1 if failures else 0)
PY
[ $? -eq 0 ] || FAILURES=$((FAILURES + 1))

# The page draws them, and draws one row rather than two when the sides agree.
grep -qF 'function renderHeads(pr)' "$HTML" || fail "renderHeads is gone"
grep -qF 'renderHeads(pr);' "$HTML" || fail "the pull request view never calls renderHeads"
awk '/function renderHeads\(pr\)/,/^\}/' "$HTML" | grep -qF 'local.sha === remote.sha' ||
    fail "the page no longer collapses the two rows when the sides agree"
awk '/function renderHeads\(pr\)/,/^\}/' "$HTML" | grep -qF '"ahead"' ||
    fail "a local head ahead of the remote is no longer marked"

if [ "$FAILURES" -eq 0 ]; then
    echo "board-head-commits-test: all checks passed"
    exit 0
fi
echo "board-head-commits-test: $FAILURES check(s) failed" >&2
exit 1
