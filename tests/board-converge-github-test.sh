#!/usr/bin/env bash
# Pushes move review lines and can change the head while CI runs.
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

if CONVERGE_CI_POLL=0 python3 - "$ROOT/plugin/scripts" <<'PY'
import io, json, runpy, sys
from contextlib import redirect_stdout
from pathlib import Path
from subprocess import CompletedProcess
from unittest.mock import patch

scripts = Path(sys.argv[1])
comment = {"author": {"login": "bot"}, "body": "fix"}
thread = dict(id="t", line=3, path="a", isResolved=False, isOutdated=False,
              comments={"nodes": [comment], "pageInfo": {"hasNextPage": False}})
pull = dict(headRefOid="a", isDraft=False, reviewThreads={"nodes": [thread]},
            reviews={"nodes": []}, comments={"nodes": []})
data = {"viewer": {"login": "me"}, "repository": {"pullRequest": pull}}

def run(name, outputs, *extra):
    argv = [str(scripts / name), "--repo", "o/r", "--pr", "1", "--root", ".", *extra]
    replies = [CompletedProcess([], int(v is None), v or "", "") for v in outputs]
    with patch.object(sys, "argv", argv), patch("subprocess.run", side_effect=replies), redirect_stdout(io.StringIO()) as out:
        rc = runpy.run_path(argv[0])["main"]()
        return rc, out.getvalue()

def read(*extra):
    outputs = [json.dumps({"data": data}), '{"check_runs":[]}', local]
    rc, out = run("converge-bot-review", outputs, "--bot", "bot", "--check", "Bot", *extra)
    assert rc == 0
    return json.loads(out)

local = None
assert read()["state"] == "unpushed"
local = "a"
version = read()["items"][0]["version"]
# With no mock response left, any unexpected write fails the test.
def decline(*writes, expected=1, seen=version):
    outputs = [json.dumps({"data": data}), '{"check_runs":[]}', local, *writes]
    with patch.object(sys, "stdin", io.StringIO("The caller already checks.")):
        rc, out = run("converge-bot-review", outputs, "--bot", "bot", "--check", "Bot", "--decline", "t", seen)
    assert rc == expected
    return out

posted = '{"data":{"addPullRequestReviewThreadReply":{"comment":{"url":"u"}}}}'
resolved = '{"data":{"resolveReviewThread":{"thread":{"isResolved":true}}}}'
assert json.loads(decline(posted, resolved, expected=0)) == {"reply":"u", "resolved":"t"}
decline(None)
decline(posted, None)
thread["comments"]["nodes"].append({"author":{"login":"ann"},"body":"wait"})
decline()
decline(seen=read()["items"][0]["version"])
thread["comments"]["nodes"].pop()
local = "not-pushed"
decline()
local = pull["headRefOid"] = "b"
thread.update(line=7, isOutdated=True)
assert not read()["items"]
item = read("--for-reply")["items"][0]
assert item["version"] == version and item["outdated"]
settled = runpy.run_path(str(scripts / "converge-bot-review"))["settled"]
assert not settled({"state": "waiting", "items": [item]}, False, True)
assert settled({"state": "waiting", "items": [{**item, "source": "maintainer"}]}, False, True)
brief = read("--for-reply", "--brief")["items"]
assert brief == [{k: item[k] for k in ("key", "version", "source", "author", "kind", "outdated")}]
assert read("--for-reply", "--key", "thread:t")["items"] == [item]
assert not read("--for-reply", "--key", "thread:other")["items"]
comment["body"] = "edited"
assert read("--for-reply")["items"][0]["version"] != version
# A maintainer's outdated thread counts in every read until someone answers it.
comment.update(author={"login": "ann", "__typename": "User"}, authorAssociation="MEMBER")
assert read()["items"][0]["outdated"]
decline(seen=read()["items"][0]["version"])
thread["comments"]["nodes"].append({"author": {"login": "me"}, "body": "fixed"})
assert not read("--for-reply")["items"]

# A push outdates a bot's review body too, and dismissing it does not change what it says.
review = dict(databaseId=9, state="COMMENTED", body="note", submittedAt="1", commit={"oid": "b"},
              author={"login": "helper", "__typename": "Bot"})
pull["reviews"]["nodes"] = [review]
version = read("--also", "helper")["items"][0]["version"]
local = pull["headRefOid"] = "c"
review["state"] = "DISMISSED"
assert not read("--also", "helper")["items"]
item = read("--also", "helper", "--for-reply")["items"][0]
assert item["version"] == version and item["outdated"]

# Asking the bot for a review answers no maintainer, and any other comment does.
review.update(state="COMMENTED", author={"login": "ann", "__typename": "User"}, authorAssociation="MEMBER")
said = {"author": {"login": "me"}, "body": "/bot review\n", "createdAt": "2"}
pull["comments"]["nodes"].append(said)
assert read("--request", "/bot review")["items"]
said["body"] = "Kept on purpose."
assert not read("--request", "/bot review")["items"]

# The local head is b. Retry unreadable GitHub heads on either side of CI.
green = '[{"name":"build","bucket":"pass"}]'
assert run("converge-ci", [None, "b", "b", green, None, "b", "b"])[0] == 0
assert run("converge-ci", ["b", "b", green, "c", "b"])[0] == 4
assert run("converge-ci", ["b", "b", green, None, None, None, "b"])[0] == 2
PY
then pass "review replies follow the conversation and CI verifies the same head"
else fail "converge GitHub helpers"
fi
finish
