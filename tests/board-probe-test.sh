#!/usr/bin/env bash
# Guard the probe that asks GitHub, free of rate limit, whether the open list
# changed: a "not modified" answer is free and is not news, a changed list or check
# run is, and a list the board still lacks a pull request from is read again.
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

section "the provider asks with the last ETag and reads news from the answer"

out=$(PYTHONPATH="$BOARD" python3 - <<'PYSRC'
import json
from pullman.providers import github as gh

ANSWERS = {}
asked = []

# Like `gh api -i`: the status line on stdout whatever it exits with, which the probe ignores.
def fake(argv, timeout=None, check=True):
    assert check is False, "the probe must read a 304 from stdout, since gh exits 1 on it"
    path = argv[-1]
    etag = next((a.split(": ", 1)[1] for a in argv if a.startswith("If-None-Match")), None)
    asked.append((path, etag))
    if path not in ANSWERS:
        return "HTTP/2.0 404 Not Found\r\n\r\n{}"
    if ANSWERS[path] is None:
        return ""
    tag, body = ANSWERS[path]
    if etag == tag:
        return "HTTP/2.0 304 Not Modified\nEtag: %s\r\n\r\n" % tag
    return "HTTP/2.0 200 OK\nX-Other: 1\r\nETag: %s\r\n\r\n%s" % (tag, json.dumps(body))

gh.run = fake

class Cfg:
    repo = "o/r"
    author = "@me"
    limit = 100

OPEN = "repos/o/r/pulls?state=open&per_page=100"

def checks(sha):
    return "repos/o/r/commits/%s/check-runs?per_page=100" % sha

def rest(n, login="me"):
    return {"number": n, "user": {"login": login}, "head": {"sha": "s%d" % n}}

def pull(n, rollup=None):
    done = [{"name": "test", "status": "COMPLETED", "conclusion": "SUCCESS"}]
    return {"number": n, "headRefOid": "s%d" % n,
            "statusCheckRollup": done if rollup is None else rollup}

g = gh.GitHubPRProvider(Cfg())
g.viewer = "me"
board = [pull(1)]
ANSWERS[OPEN] = ('W/"a"', [rest(1), rest(2, "someone")])
print("first", g.probe(board), asked[-1][1])
print("unchanged", g.probe(board), asked[-1][1])
ANSWERS[OPEN] = ('W/"b"', [rest(1), rest(2, "someone")])
print("same-body", g.probe(board))
ANSWERS[OPEN] = ('W/"c"', [rest(1), rest(2, "dependabot[bot]")])
print("changed", g.probe(board))

# A pull request GitHub lists but the board does not, as when search lags.
ANSWERS[OPEN] = ('W/"d"', [rest(1), rest(3)])
g.probe(board)
runs = [g.probe(board) for _ in range(gh.PROBE_RETRIES + 2)]
print("lagging", runs[: gh.PROBE_RETRIES - 1].count(True) == gh.PROBE_RETRIES - 1, runs[-1])
print("caught-up", g.probe([pull(1), pull(3)]))
g.cfg.author = "ME"
print("author-case", g.probe([pull(1), pull(3)]))
g.cfg.author = "@me"

g.viewer = None
print("no-viewer", g.probe(board))
g.viewer = "me"
ANSWERS[OPEN] = ('W/"e"', [rest(n) for n in range(1, 101)])
g.probe(board)
print("full-page", g.probe(board))

# Check runs are asked for only where a check can still change.
ANSWERS[OPEN] = ('W/"f"', [rest(1), rest(2)])
running = [{"name": "test", "status": "IN_PROGRESS"}]
board = [pull(1), pull(2, running)]
ANSWERS[checks("s2")] = ('W/"r"', {"check_runs": [{"status": "in_progress"}]})
g.probe(board)
asked.clear()
print("watched", g.probe(board), sorted(p for p, _ in asked))
ANSWERS[checks("s2")] = ('W/"r2"', {"check_runs": [{"status": "completed"}]})
print("ci-done", g.probe(board))
ANSWERS[checks("s2")] = ('W/"r3"', {"check_runs": [{"status": "completed"}]})
print("still-running-on-board", g.probe(board))
print("settled", g.probe([pull(1), pull(2)]), checks("s2") in g._etags)

ANSWERS[OPEN] = ('W/"g"', [rest(4)])
ANSWERS[checks("s4")] = ('W/"n"', {"check_runs": []})
g.probe([pull(4, [])])
print("no-ci", [g.probe([pull(4, [])]) for _ in range(2)])
ANSWERS[checks("s4")] = ('W/"n2"', {"check_runs": [{"status": "queued"}]})
print("registered", g.probe([pull(4, [])]))

# The check-run list never holds a commit status, so a pending one contradicts nothing.
ANSWERS[OPEN] = ('W/"s"', [rest(7)])
ANSWERS[checks("s7")] = ('W/"p"', {"check_runs": [{"status": "completed"}]})
status = [{"__typename": "CheckRun", "name": "test", "status": "COMPLETED", "conclusion": "SUCCESS"},
          {"__typename": "StatusContext", "context": "deploy", "state": "PENDING"}]
g.probe([pull(7, status)])
print("pending-status", [g.probe([pull(7, status)]) for _ in range(2)])

# A job run again gets a new id, and the board is out of date until it shows that one.
def job(n):
    return [{"name": "test", "workflowName": "CI", "status": "COMPLETED", "conclusion": "FAILURE",
             "detailsUrl": "https://github.com/o/r/actions/runs/5/job/%d" % n}]

def answers(*_, **__):
    return ""

ANSWERS[OPEN] = ('W/"j"', [rest(8)])
g.probe([pull(8, job(51))])
print("failed", g.probe([pull(8, job(51))]))
gh.run = answers
g.rerun(51)
gh.run = fake
print("rerun", [g.probe([pull(8, job(51))]) for _ in range(2)])
print("rerun-shown", g.probe([pull(8, job(52))]), g._rerun_jobs)
gh.run = answers
g.rerun(52)
gh.run = fake
for _ in range(gh.PROBE_RETRIES):
    g.probe([pull(8, job(52))])
print("rerun-never-shown", g.probe([pull(8, job(52))]))
gh.run = answers
g.rerun(52)
gh.run = fake
print("rerun-again", g.probe([pull(8, job(52))]))

many = [pull(n, []) for n in range(10, 30)]
for p in many:
    ANSWERS[checks(p["headRefOid"])] = ('W/"x"', {"check_runs": []})
asked.clear()
g.probe(many)
print("capped", len([p for p, _ in asked if "check-runs" in p]) == gh.PROBE_CHECKS_MAX,
      checks("s29") in [p for p, _ in asked], checks("s10") in [p for p, _ in asked])

for answer in ("missing", None):
    if answer is None:
        ANSWERS[OPEN] = None
    else:
        del ANSWERS[OPEN]
    try:
        g.probe(board)
        print("raised", answer, False)
    except RuntimeError:
        print("raised", answer, True)

# A check-run read that fails after the open list changed leaves that change for the next probe.
ANSWERS[OPEN] = ('W/"h"', [rest(5)])
g.probe([pull(5)])
ANSWERS[OPEN] = ('W/"i"', [rest(5), rest(6, "someone")])
board = [pull(5, running)]
try:
    g.probe(board)
    print("failed-late", False)
except RuntimeError:
    print("failed-late", True)
ANSWERS[checks("s5")] = ('W/"c5"', {"check_runs": [{"status": "in_progress"}]})
print("kept-news", g.probe(board))
PYSRC
)
expect() {
    if printf '%s\n' "$out" | grep -qxF "$1"; then pass "$2"; else fail "$2 (wanted '$1')"; fi
}
expect "first False None" "a first read is not news, and is sent without an ETag"
expect 'unchanged False W/"a"' "a later read sends the last ETag, and 'not modified' is not news"
expect "same-body False" "a new ETag over the same body is not news"
expect "changed True" "a changed open list is news"
expect "lagging True False" "a pull request the board lacks is news until the retries run out"
expect "caught-up False" "and stops being news once the board lists it"
expect "author-case False" "a configured author matches its login whatever the case"
expect "no-viewer False" "the lists are not compared while the viewer behind @me is unknown"
expect "full-page False" "nor when GitHub's page is full, since the list may be cut short"
expect "watched False ['repos/o/r/commits/s2/check-runs?per_page=100', 'repos/o/r/pulls?state=open&per_page=100']" \
    "only a pull request with a check still running has its check runs asked for"
expect "ci-done True" "a changed check-run list is news"
expect "still-running-on-board True" "so is every run finished while the board still shows one running"
expect "settled False False" "a settled pull request is no longer asked for, and its ETag is dropped"
expect "no-ci [False, False]" "a commit with no checks anywhere is not news"
expect "registered True" "a check run GitHub lists while the board shows none is news"
expect "pending-status [False, False]" "a pending commit status beside finished check runs is not news"
expect "failed False" "a failed check nobody ran again is not news"
expect "rerun [True, True]" "a job run again is news while the board still shows the failed one"
expect "rerun-shown False set()" "and stops being news once the board shows its replacement"
expect "rerun-never-shown False" "or once the retries run out"
expect "rerun-again True" "and running it again starts the retries over"
expect "capped True True False" "only the newest pull requests have their check runs asked for"
expect "raised missing True" "an error status raises rather than reading as no news"
expect "raised None True" "so does no answer at all, as when gh is signed out"
expect "failed-late True" "a check-run read that fails raises"
expect "kept-news True" "and the open-list change the same probe saw is still news on the next one"

section "the board reads the open list again when it predates the news"

out=$(PYTHONPATH="$BOARD" python3 - <<'PYSRC'
import time
from types import SimpleNamespace
from pullman.cache import Cache
from pullman.snapshot import Board

class Github:
    news = False
    def probe(self, pulls):
        return self.news

cache = Cache(name="probe-test")
before = time.time()
entry = cache.get("github", 999, lambda: {"pulls": []})
print("started", entry.started is not None and before <= entry.started <= entry.ts)
def broken():
    raise RuntimeError("gh is down")
cache.expire("github")
failed = cache.get("github", 999, broken)
print("kept-start", failed.started == entry.started)
cache.get("github", 0, lambda: {"pulls": []})

board = SimpleNamespace(cache=cache, github=Github(), _github_news=0.0)
probe = lambda: Board._probe_github(board)
print("quiet", probe(), cache.peek("github").ts is not None)
board.github.news = True
print("news", probe(), cache.peek("github").ts is None)
board.github.news = False
print("in-flight", probe(), cache.peek("github").ts is None)
cache.get("github", 0, lambda: {"pulls": []})
print("read-after", probe(), cache.peek("github").ts is not None)

# A read that began before the news was seen is read again once it lands.
board._github_news = time.time() + 60
print("read-before", probe(), cache.peek("github").ts is None)
cache.close()
PYSRC
)
expect "started True" "the cache records when the read behind a value began"
expect "kept-start True" "a failed read keeps the start of the value it serves"
expect "quiet False True" "no news leaves the open list alone"
expect "news True True" "news expires the open list"
expect "in-flight False True" "an expired list is not expired again"
expect "read-after False True" "a list read after the news is kept"
expect "read-before False True" "a list read before the news is read again"

section "probe_seconds is a number of seconds, and 0 turns it off"

git init -q "$WORK/repo"
for value in "" "probe_seconds = 0" "probe_seconds = 2.5" "probe_seconds = -1" 'probe_seconds = "5"'; do
    printf 'name = "probe"\nrepo_root = "%s"\n[github]\nrepo = "o/r"\n%s\n' "$WORK/repo" "$value" >"$WORK/probe.toml"
    PYTHONPATH="$BOARD" python3 -c '
import sys
from pullman import config
try:
    print(config.load(sys.argv[1]).github.probe_seconds)
except config.ConfigError as exc:
    print("refused", "probe_seconds" in str(exc))
' "$WORK/probe.toml"
done >"$WORK/probe.out" 2>&1
expected=$'5.0\n0.0\n2.5\nrefused True\nrefused True'
if [ "$(cat "$WORK/probe.out")" = "$expected" ]; then
    pass "it defaults to 5, takes 0 and fractions, and refuses a negative or a string"
else
    fail "probe_seconds read as: $(tr '\n' ' ' <"$WORK/probe.out")"
fi

finish
