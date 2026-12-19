#!/usr/bin/env bash
# Live merge requirements, against a fake gh with multiple pages of reviews.
set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

export CASES="$PULLMAN_TEST_HOME/merge"
mkdir -p "$CASES/bin"
export PATH="$CASES/bin:$PATH"
cat > "$CASES/bin/gh" <<'GH'
#!/bin/sh
[ -z "${GH_REPO:-}" ] || exit 1
case "$*" in
  "pr view 42 --repo acme/rocket --json "*) cat "$CASES/pr" ;;
  "api --paginate --slurp repos/acme/rocket/pulls/42/reviews?per_page=100") cat "$CASES/reviews" ;;
  *) exit 1 ;;
esac
GH
chmod +x "$CASES/bin/gh"
PYTHONPATH="$BOARD" python3 - <<'PY'
import json, os, subprocess, sys
from pathlib import Path
from types import SimpleNamespace
from pullman import config, merge_check, server

root = Path(os.environ["CASES"])
repo = "acme/rocket"
sha = "a" * 40
cfg = root / "board.toml"
cfg.write_text('name = "demo"\n[github]\nrepo = "acme/rocket"\nrequired_checks = ["build", "tests"]\nrequired_approvers = ["reviewer[bot]"]\n')
settings = config.load(str(cfg))
bot = {"user": {"login": "reviewer[bot]"}, "state": "APPROVED", "commit_id": sha}
ok = {"name": "build", "status": "COMPLETED", "conclusion": "SUCCESS"}
tests = {"context": "tests", "state": "SUCCESS"}
pr = dict(number=42, state="OPEN", isDraft=False, headRefOid=sha, mergeable="MERGEABLE",
          mergeStateStatus="CLEAN", reviewDecision="APPROVED", statusCheckRollup=[ok, tests])

def write(data, reviews):
    (root/"pr").write_text(json.dumps(data))
    (root/"reviews").write_text(json.dumps(reviews))

def cli(target=repo):
    return subprocess.run([sys.executable, os.environ["BOARD"], "merge-check", "--config", str(cfg),
        "--pr", "42", "--repo", target, "--head", sha, "--json"], capture_output=True, text=True,
        env={**os.environ, "GH_REPO": "wrong/project"})

write(pr, [[], [bot]])
result = cli()
assert result.returncode == 0 and json.loads(result.stdout)["ready"], result
assert cli("wrong/project").returncode == 2
def blocked():
    return merge_check.blockers(settings.github, "42", sha)

for changed in [dict(headRefOid="b"*40), dict(state="CLOSED"), dict(isDraft=True),
                dict(mergeable="UNKNOWN"), dict(mergeStateStatus="BLOCKED"),
                dict(reviewDecision="CHANGES_REQUESTED"), dict(statusCheckRollup=[]),
                dict(statusCheckRollup=[ok]), dict(statusCheckRollup=None)]:
    write({**pr, **changed}, [[bot]])
    assert blocked(), changed
for state in ["FAILURE", "SKIPPED", "NEUTRAL", "CANCELLED", "PENDING", None]:
    write(dict(pr, statusCheckRollup=[dict(ok, conclusion=state), tests]), [[bot]])
    assert blocked(), state
for last in ["DISMISSED", "COMMENTED", "CHANGES_REQUESTED"]:
    write(pr, [[bot], [dict(bot, state=last)]])
    assert blocked(), last
for other in [dict(bot, commit_id="b"*40), dict(bot, user={"login": "reviewer"})]:
    write(pr, [[other]])
    assert blocked(), other
assert cli().returncode == 1
(root/"reviews").write_text("bad json")
assert blocked()
write(pr, [[]])
# The board must stop before starting a session or cancelling a pending message.
board = SimpleNamespace(cfg=settings, github=True, snapshot=lambda: {"pulls": [{"number":42, "head_sha":sha}]})
handler = SimpleNamespace(server=SimpleNamespace(board=board), _pull_worktree=lambda *a: None)
try:
    server.BoardHandler._session(handler, {"action":"merge", "pr":42})
except server.ActionError as exc:
    assert "reviewer[bot]" in str(exc), exc
else:
    raise AssertionError("unapproved merge was sent")
print("merge check passed")
PY
