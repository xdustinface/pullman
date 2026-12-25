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
case "$*" in
  "pr view 42 --repo acme/rocket --json "*) [ -z "${GH_REPO:-}" ] && cat "$CASES/pr" ;;
  "pr list --repo acme/rocket "*) printf '[%s]' "$(cat "$CASES/pr")" ;;
  "api "*"repos/acme/rocket/pulls/42/commits?per_page=100")
    echo first
    case "$*" in *--paginate*) echo last ;; esac ;;
  "api graphql --input -")
    read -r request || :
    case "$request" in
      *acme*rocket*) ;;
      *) exit 1 ;;
    esac
    case "$request" in
      *next*) cat "$CASES/next" ;;
      *) cat "$CASES/reviews" ;;
    esac ;;
  *) exit 1 ;;
esac
GH
chmod +x "$CASES/bin/gh"
PYTHONPATH="$BOARD" python3 - <<'PY'
import json, os, subprocess, sys
from pathlib import Path
from dataclasses import replace
from types import SimpleNamespace
from pullman import config, merge_check, server, snapshot
from pullman.providers import github

root = Path(os.environ["CASES"])
repo = "acme/rocket"
sha = "a" * 40
cfg = root / "board.toml"
cfg.write_text('name = "demo"\n[github]\nrepo = "acme/rocket"\nrequired_checks = ["build", "tests"]\nrequired_approvers = ["reviewer[bot]"]\n')
settings = config.load(str(cfg))
bot = {"author": {"login": "reviewer", "__typename": "Bot"}, "state": "APPROVED", "commit": {"oid": sha}}
ok = {"name": "build", "status": "COMPLETED", "conclusion": "SUCCESS"}
tests = {"context": "tests", "state": "SUCCESS"}
pr = dict(number=42, state="OPEN", isDraft=False, headRefOid=sha, mergeable="MERGEABLE",
          mergeStateStatus="CLEAN", reviewDecision="APPROVED", statusCheckRollup=[ok, tests])

def write(data, reviews):
    (root/"pr").write_text(json.dumps(data))
    for i, nodes in enumerate(reviews):
        info = dict(hasNextPage=i+1 < len(reviews), endCursor="next")
        page = dict(nodes=nodes, pageInfo=info)
        (root/("next" if i else "reviews")).write_text(json.dumps(dict(data=dict(repository=dict(p42=dict(reviews=page))))))

def cli(target=repo, number="42", head=sha):
    return subprocess.run([sys.executable, os.environ["BOARD"], "merge-check", "--config", str(cfg),
        "--pr", number, "--repo", target, "--head", head, "--json"], capture_output=True, text=True,
        env={**os.environ, "GH_REPO": "wrong/project"})

write(pr, [[], [bot]])
result = cli()
assert result.returncode == 0 and json.loads(result.stdout)["ready"], result
assert cli("wrong/project").returncode == 2
assert cli(number="#42").returncode == cli(head="abc").returncode == 2

provider = github.GitHubPRProvider(settings.github)
provider.viewer = "owner"
provider.can_write = True
def hold():
    card = github.to_pull_request(provider.read()["pulls"][0], settings.github)
    return snapshot.ready_hold(replace(card, bucket="green"), settings)

assert hold() is None
def review_card():
    return github.to_pull_request(provider.view("42"), settings.github)
assert review_card().missing_approvers == ()
assert provider.commits("42") == ["first", "last"], "only the first page of commits was read"
try:
    provider.commits("43")
except RuntimeError:
    pass
else:
    raise SystemExit("commits GitHub did not answer read as none")
def blocked():
    return merge_check.blockers(settings.github, "42", sha)

for status in ["UNSTABLE", "HAS_HOOKS"]:
    optional = dict(ok, name="optional", conclusion="FAILURE")
    write(dict(pr, mergeStateStatus=status, statusCheckRollup=[ok, tests, optional]), [[bot]])
    assert not blocked()
    assert merge_check.blockers(replace(settings.github, required_checks=()), "42", sha)
    assert hold() is None
    write(dict(pr, mergeStateStatus=status, statusCheckRollup=[ok]), [[bot]])
    assert blocked()
for changed in [dict(headRefOid="b"*40), dict(state="CLOSED"), dict(isDraft=True),
                dict(mergeable="UNKNOWN"), dict(mergeStateStatus="BLOCKED"), dict(mergeStateStatus="BEHIND"),
                dict(reviewDecision="CHANGES_REQUESTED"), dict(statusCheckRollup=[]),
                dict(statusCheckRollup=[ok]), dict(statusCheckRollup=None)]:
    write({**pr, **changed}, [[bot]])
    assert blocked(), changed
for state in ["FAILURE", "SKIPPED", "NEUTRAL", "CANCELLED", "PENDING", None]:
    write(dict(pr, statusCheckRollup=[dict(ok, conclusion=state), tests]), [[bot]])
    assert blocked(), state
    assert hold()
    if state in ("SKIPPED", "NEUTRAL"):
        card = review_card()
        assert card.checks == "passed" and card.check_list[0]["state"] == ("skipped" if state == "SKIPPED" else "passed")
        assert "build: " + state in hold()
fast = dict(ok, conclusion="FAILURE", startedAt="2026-01-01T00:00:00Z", completedAt="2026-01-01T00:00:01Z")
write(dict(pr, statusCheckRollup=[fast, tests]), [[bot]])
assert "build: FAILURE" in hold() and blocked()
# Configuring only reviewers keeps all jobs in scope, even short failures.
only = replace(settings.github, required_checks=())
for change, ready in [
    ({}, True), (dict(mergeStateStatus="HAS_HOOKS"), True), (dict(mergeStateStatus="UNSTABLE"), False),
    (dict(mergeStateStatus="BLOCKED"), False),
    (dict(statusCheckRollup=[dict(ok, conclusion="SKIPPED"), tests]), True),
    (dict(statusCheckRollup=[dict(ok, conclusion="NEUTRAL"), tests]), False),
    (dict(statusCheckRollup=[fast, tests]), False),
]:
    data = {**pr, **change}
    write(data, [[bot]])
    card = github.to_pull_request(dict(data, approvedHeads={"reviewer[bot]":sha}), only)
    assert (not merge_check.blockers(only, "42", sha)) == ready, change
    assert snapshot.is_ready(replace(card, bucket="green"), replace(settings, github=only)) == ready, change
    assert bool(card.merge_blockers) != ready, change

# GitHub records each reply that the app posts after approving as a review.
reply = dict(bot, state="COMMENTED")
write(pr, [[bot], [reply] * 4])
assert not blocked() and hold() is None
write(pr, [[reply]])
assert blocked() and hold()
for last in ["DISMISSED", "CHANGES_REQUESTED"]:
    write(pr, [[bot], [dict(bot, state=last), reply]])
    assert blocked(), last
    assert "reviewer[bot]" in hold()
for other in [dict(bot, commit={"oid": "b"*40}), dict(bot, author={"login": "reviewer", "__typename":"User"})]:
    write(pr, [[other]])
    assert blocked(), other
    assert review_card().missing_approvers == ("reviewer[bot]",)
    assert "reviewer[bot]" in hold()
assert cli().returncode == 1
(root/"reviews").write_text("bad json")
assert "invalid GitHub response" in blocked()[0]
assert "could not read GitHub approvals" in hold()
assert review_card().approvals_error and not review_card().missing_approvers
(root/"reviews").unlink()
assert "gh api graphql" in blocked()[0]
assert "gh api graphql" in hold()
assert github.summarise_checks([dict(ok, status="REQUESTED", conclusion=None), tests], 5, settings.github.required_checks)[0] == "running"
# The review bot approves through its check on the head commit, whatever its reviews say.
followed = replace(settings.github, required_approvers=(), review_bot=config.ReviewBotConfig("Reviewer", "build"))
follower = github.GitHubPRProvider(followed)
def bot_card():
    return github.to_pull_request(follower.view("42"), followed)
for rollup, nodes, approved in [
    ([ok], [], True), ([dict(ok, conclusion="NEUTRAL")], [bot], False),
    ([dict(ok, status="IN_PROGRESS", conclusion=None)], [bot], False), ([tests], [bot], False),
    ([dict(ok, startedAt="2026-01-01T00:00:00Z"),
      dict(ok, conclusion="NEUTRAL", startedAt="2026-01-01T01:00:00Z")], [bot], False),
]:
    write(dict(pr, statusCheckRollup=rollup), [nodes])
    assert bot_card().bot_approved == approved, rollup
# Its own check proves no build, and neither does one the CI gate skips.
followed = replace(followed, required_checks=(), review_bot=config.ReviewBotConfig("Reviewer", "build", ci_skip=("human",)))
human = {"context": "human", "state": "SUCCESS"}
skipped = dict(ok, name="lint", conclusion="SKIPPED")
for rollup, required, passed in [
    ([ok], (), False), ([ok, human], (), False), ([ok, tests], (), True), ([tests], ("build", "tests"), True),
    ([ok, dict(tests, state="PENDING")], (), False), ([ok, dict(tests, state="FAILURE")], (), False),
    ([ok], ("build",), False), ([ok, human], ("tests",), False),
    ([ok, skipped], (), True), ([ok, skipped], ("tests",), False), ([ok, skipped, dict(tests, state="FAILURE")], (), False),
    ([ok, skipped, dict(ok, name="slow", status="IN_PROGRESS", conclusion=None)], (), False),
]:
    write(dict(pr, statusCheckRollup=rollup), [[]])
    card = github.to_pull_request(follower.view("42"), replace(followed, required_checks=required))
    assert card.ci_passed == passed, (rollup, required)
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
