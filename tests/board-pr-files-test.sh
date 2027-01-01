#!/usr/bin/env bash
# Guard the PR view's Files changed tab: GitHub's files are read with their patches
# and Viewed state, cached per head and base, and a Viewed tick goes back when GitHub refuses it.
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

expect() {
    if printf '%s\n' "$OUT" | contains -xF -- "$1"; then pass "$2"; else fail "$2 (wanted '$1' in: $(printf '%s' "$OUT" | tr '\n' '|'))"; fi
}

section "what is asked of GitHub"

out=$(PYTHONPATH="$BOARD" python3 - <<'PYSRC'
import json, re, threading
from pullman.providers import ReadBusy, github as gh

calls = []
FAIL = False
GONE = False
HEAD = "abc"
BASE = "old"
PUSHED = None
RETARGET = False
UPDATED = "t"
UNDONE = PAGED = 0
def fake(argv, timeout=None, stdin=None, exact=False, limit=None):
    global HEAD, BASE, UPDATED, UNDONE, PAGED
    calls.append(argv)
    if FAIL:
        raise RuntimeError("gh is down")
    if "--paginate" in argv:
        HEAD = PUSHED or HEAD
        if RETARGET:
            BASE += "x"
        if UNDONE:
            UNDONE -= 1
            UPDATED += "+"
        return "\n".join(json.dumps(r, ensure_ascii=False) for r in [
            {"filename": "src/a.rs", "previous_filename": None, "status": "modified",
             "additions": 2, "deletions": 1, "patch": "@@ -1 +1,2 @@\n-a\n+b\u0085\n+c", "sha": "b7"},
            {"filename": "logo.png", "previous_filename": "old.png", "status": "renamed",
             "additions": 0, "deletions": 0},
        ]) + "\n"
    if ".merge_base_commit.sha" in argv:
        return "fork\n"
    if stdin:
        return json.dumps({"data": {"repository": {"f0": None, "f1": None}}})
    query = next(a for a in argv if a.startswith("query="))
    if "mutation" in query:
        return json.dumps({"data": {}})
    # GitHub refuses a query that leaves out a variable it declares as required.
    for name in re.findall(r"\$(\w+): \w+!", query):
        if not any(a.startswith(f"{name}=") for a in argv):
            raise RuntimeError(f"Variable ${name} was provided invalid value")
    if GONE:
        return json.dumps({"data": {"repository": {"pullRequest": None}}})
    after = any(a.startswith("after=") for a in argv)
    if after and PAGED:
        PAGED -= 1
        BASE += "y"
    node = {"path": "logo.png", "viewerViewedState": "UNVIEWED"} if after else {"path": "src/a.rs", "viewerViewedState": "VIEWED"}
    return json.dumps({"data": {"repository": {"pullRequest": {"id": "PR_1", "headRefOid": HEAD, "baseRefOid": BASE, "updatedAt": UPDATED,
        "files": {"pageInfo": {"hasNextPage": not after, "endCursor": "CUR"}, "nodes": [node]}}}}})
gh.run = fake

class Cfg:
    repo = "o/r"
    author = None

g = gh.GitHubPRProvider(Cfg())
got = g.files("7", "abc")
print("files", [(f["path"], f["status"], f["additions"], f["deletions"], f["viewed"], f["previous"]) for f in got["files"]])
print("patch", "\u0085" in got["files"][0]["patch"], got["files"][1]["patch"])
print("head", got["head"], got["id"])
print("blobs", [f["blob"] for f in got["files"]], any(", sha}" in a for c in calls for a in c))
asks = [c for c in calls if "graphql" in c and "--input" not in c and "revisionOnly=true" not in c]
print("paged", len(asks), "after=CUR" in asks[-1], "number=7" in asks[-1])
asked = len(calls)
g.files("7", "abc")
print("cached", len(calls) == asked)
g.files("7", "def")
print("moved", len(calls) > asked)

g.set_viewed("7", "logo.png", True)
m = calls[-1]
print("mark", "markFileAsViewed" in next(a for a in m if a.startswith("query=")), "id=PR_1" in m, "path=logo.png" in m)
print("cache", [f["viewed"] for f in g._files.get("7")["files"]])
g.set_viewed("7", "src/a.rs", False)
print("unmark", "unmarkFileAsViewed" in next(a for a in calls[-1] if a.startswith("query=")), [f["viewed"] for f in g._files.get("7")["files"]])

asked = len(calls)
got = g.files("7", "abc", fresh=True)
print("fresh", [f["viewed"] for f in got["files"]], not any("--paginate" in c for c in calls[asked:]), got is g._files.get("7"))
BASE = "main"
paginated = lambda: sum("--paginate" in c for c in calls)
asked = paginated()
g.files("7", "abc", fresh=True)
moved = paginated() - asked
g.files("7", "abc", fresh=True)
print("retargeted", moved, paginated() - asked)
FAIL = True
print("stale", g.files("7", "abc", fresh=True) is g._files.get("7"))
g = gh.GitHubPRProvider(Cfg())
print("failed", g.files("7", "abc"), len(g._files))
FAIL = False
PUSHED = "new"
asked = paginated()
print("pushed", g.files("7", "abc")["head"], g.files("7", "new")["head"], paginated() - asked)
RETARGET = True
asked = paginated()
print("raced", g.files("8", "new"), g._files.get("8") is not None, paginated() - asked)
RETARGET = False
PUSHED = None
UNDONE, asked = 1, paginated()
print("undone", g.files("9", "new") is not None, paginated() - asked)
PAGED, asked = 1, paginated()
got = g.files("9", "new", fresh=True)
PAGED = 1
cold = g.files("10", "new")
print("paging", got["base"] != cold["base"] == BASE, paginated() - asked)
PAGED = 9
print("restless", g.files("9", "new", fresh=True))
PAGED = 0
# Four reads run at once, readers of one revision share theirs, and the rest are refused.
real, gate, started = gh.run, threading.Event(), threading.Semaphore(0)
def stuck(argv, **kw):
    if "--paginate" in argv:
        started.release()
        gate.wait(5)
    return real(argv, **kw)
gh.run = stuck
g, answers = gh.GitHubPRProvider(Cfg()), []
threads = [threading.Thread(target=lambda n=n: answers.append(g.files(n, "new"))) for n in ("1", "2", "3", "4", "4")]
asked = paginated()
[t.start() for t in threads]
[started.acquire(timeout=5) for _ in range(4)]
try:
    g.files("5", "new")
except ReadBusy as exc:
    print("full", exc)
gate.set()
[t.join() for t in threads]
print("shared", len(answers), all(answers), paginated() - asked, g.files("5", "new") is not None)
gh.run = real
gh.FILES_HELD_CHARS = 70
g = gh.GitHubPRProvider(Cfg())
for n in ("1", "2", "3"):
    g.files(n, HEAD)
print("evicted", [g._files.get(n) is not None for n in ("1", "2", "3")])
g = gh.GitHubPRProvider(Cfg())
g.set_viewed("7", "src/a.rs", True)
print("unread", "id=PR_1" in calls[-1], "path=src/a.rs" in calls[-1], len(g._files))
GONE = True
try:
    g.set_viewed("8", "src/a.rs", True)
except RuntimeError as exc:
    print("gone", exc)
PYSRC
)
echo "$out" | contains "^files \[('src/a.rs', 'modified', 2, 1, True, None), ('logo.png', 'renamed', 0, 0, False, 'old.png')\]" \
    && pass "each file carries its status, counts, rename and GitHub's Viewed state" || fail "files: $out"
echo "$out" | contains "^patch True None" \
    && pass "a patch keeps a raw U+0085, and a file GitHub cannot diff has no patch" || fail "patch: $out"
echo "$out" | contains "^blobs \['b7', None\] True" \
    && pass "each file names its version at the head, to expand its diff from" || fail "blobs: $out"
echo "$out" | contains "^head abc PR_1" && echo "$out" | contains "^paged 2 True True" \
    && pass "the Viewed state is read a page at a time with the cursor" || fail "paged: $out"
echo "$out" | contains "^cached True" && echo "$out" | contains "^moved True" \
    && pass "the files are read again once the head moves" || fail "cache: $out"
echo "$out" | contains "^mark True True True" && echo "$out" | contains "^cache \[True, True\]" \
    && pass "a tick marks the file viewed on GitHub and in the cache" || fail "mark: $out"
echo "$out" | contains "^unmark True \[False, True\]" \
    && pass "an untick unmarks it" || fail "unmark: $out"
echo "$out" | contains "^fresh \[True, False\] True True" \
    && pass "a fresh read takes GitHub's Viewed state again and keeps the patches" || fail "fresh: $out"
echo "$out" | contains "^retargeted 1 1" \
    && pass "a fresh read takes the patches again once the base moves, and only once" || fail "retargeted: $out"
echo "$out" | contains "^stale True" \
    && pass "a fresh read GitHub does not answer keeps the cached ticks" || fail "stale: $out"
echo "$out" | contains "^failed None 0" \
    && pass "a failed read answers None and caches nothing" || fail "failed: $out"
echo "$out" | contains "^pushed new new 2" \
    && pass "a push during the read retries and caches only the stable head" || fail "pushed: $out"
echo "$out" | contains "^raced None False 3" \
    && pass "a moving base stops the retry and caches nothing" || fail "raced: $out"
echo "$out" | contains "^undone True 2" \
    && pass "a push or retarget undone during the read is noticed and the files read again" || fail "undone: $out"
echo "$out" | contains "^paging True 2" && echo "$out" | contains "^restless None" \
    && pass "a change between two Viewed pages starts the read again, and never passes the old diff off as fresh" || fail "paging: $out"
echo "$out" | contains "^full Too many file lists" && echo "$out" | contains "^shared 5 True 4 True" \
    && pass "file reads are limited, and readers of one revision share theirs" || fail "bounded: $out"
echo "$out" | contains "^evicted \[False, .*True\]" \
    && pass "the files used longest ago make room" || fail "evicted: $out"
echo "$out" | contains "^unread True True 0" \
    && pass "a Viewed tick after a board restart reads the pull request's id first" || fail "unread: $out"
echo "$out" | contains "^gone gh returned no pull request #8" \
    && pass "a tick on a pull request GitHub does not return is refused" || fail "gone: $out"

section "a patch GitHub's file list leaves out"

# `gh` answers with a raw diff made by git, so its headers and quoting are the real ones.
D="$PULLMAN_TEST_HOME/large-diff"
git init -q -b main "$D"
mkdir "$D/src"
printf 'one\ntwo\n' >"$D/src/big file.rs"
printf 'one\ntwo\nthree\nfour\n' >"$D/old.rs"
printf 'gone\n' >"$D/gone.rs"
printf 'a\n' >"$D/café.rs"
printf 'a\n' >"$D/latin.c"
printf 'a\n' >"$D/short.rs"
printf 'a\n' >"$D/huge.json"
git -C "$D" add -A
git -C "$D" commit -qm base
printf 'one\n-- 2\n++ 3\n' >"$D/src/big file.rs"
git -C "$D" mv old.rs new.rs
printf 'five\n' >>"$D/new.rs"
git -C "$D" rm -q gone.rs
printf 'b\n' >"$D/café.rs"
printf 'caf\351\rx\r\n' >"$D/latin.c"
printf 'b\n' >"$D/short.rs"
python3 -c 'print("x" * 1_000_001)' >"$D/huge.json"
printf '\0\1' >"$D/logo.png"
git -C "$D" add -A
git -C "$D" commit -qm head
out=$(PYTHONPATH="$BOARD" DIFF_REPO="$D" python3 - <<'PYSRC'
import json, os, types
from pullman.providers import github as gh, run

ROWS = [("src/big file.rs", 2, 1), ("new.rs", 1, 0), ("gone.rs", 0, 1), ("café.rs", 1, 1), ("latin.c", 1, 1),
        ("short.rs", 9, 1), ("huge.json", 1, 1), ("logo.png", 0, 0)]
GIVEN = {"filename": "given.rs", "status": "modified", "additions": 1, "deletions": 0, "patch": "@@ -0,0 +1 @@\n+x"}
asks = []
down = True
large = True
def fake(argv, timeout=None, exact=False, stdin=None, limit=None):
    if ".merge_base_commit.sha" in argv:
        return "b1"
    if stdin:
        return json.dumps({"data": {"repository": {f: None for f in json.loads(stdin)["variables"] if f[0] == "f"}}})
    if "--paginate" in argv:
        asks.append("files")
        rows = [{"filename": p, "status": "modified", "additions": a, "deletions": d} for p, a, d in ROWS] if large else []
        return "\n".join(json.dumps(r) for r in [GIVEN, *rows])
    if "graphql" in argv:
        return json.dumps({"data": {"repository": {"pullRequest": {"id": "PR_1", "headRefOid": "h1", "baseRefOid": "b1", "updatedAt": "t",
            "files": {"pageInfo": {"hasNextPage": False, "endCursor": None}, "nodes": []}}}}})
    asks.append(argv[-1])
    if down:
        raise RuntimeError("gh is down")
    return run(["git", "-C", os.environ["DIFF_REPO"], "diff", "-M", "HEAD~", "HEAD"], timeout=timeout, exact=exact)
gh.run = fake

g = gh.GitHubPRProvider(types.SimpleNamespace(repo="o/r"))
patches = lambda got: {f["path"]: f["patch"] for f in got["files"]}
got = patches(g.files("7", "h1"))
print("down", len(got), [p for p, patch in got.items() if patch])
down = False
g.files("7", "h1")
print("held", asks)
got = patches(g.files("7", "h1", fresh=True))
print("again", asks[2:])
g.files("7", "h1", fresh=True)
print("once", len(asks))
for path, patch in got.items():
    print("patch", path, json.dumps(patch, ensure_ascii=False))
large = False
asks.clear()
gh.GitHubPRProvider(types.SimpleNamespace(repo="o/r")).files("7", "h1")
print("small", asks)
PYSRC
)
OUT=$out
expect "down 9 ['given.rs']" "a failed second read still lists every file"
expect "held ['files', 'repos/o/r/compare/b1...h1']" "the cached files are not read again for it on a poll"
expect "again ['repos/o/r/compare/b1...h1']" "opening the tab again tries the missing patches alone"
expect "once 3" "and no more once GitHub has answered"
expect "small ['files']" "a pull request with every patch makes no second read"
expect 'patch given.rs "@@ -0,0 +1 @@\n+x"' "a patch GitHub gave is kept"
expect 'patch src/big file.rs "@@ -1,2 +1,3 @@\n one\n-two\n+-- 2\n+++ 3"' "a large file gets its patch, its name with a space and lines that look like headers too"
expect 'patch new.rs "@@ -2,3 +2,4 @@ one\n two\n three\n four\n+five"' "a renamed file shows its edit alone"
expect 'patch gone.rs "@@ -1 +0,0 @@\n-gone"' "a deleted file is found by its old path"
expect 'patch café.rs "@@ -1 +1 @@\n-a\n+b"' "a path git quotes is matched"
expect 'patch latin.c "@@ -1 +1 @@\n-a\n+caf�\rx\r"' "bytes that are not UTF-8 are replaced and carriage returns kept"
expect "patch short.rs null" "a patch that does not match GitHub's line counts is not shown"
expect "patch huge.json null" "a patch too long for the page stays on GitHub"
expect "patch logo.png null" "a binary file has none"

section "the versions of a picture"

# The branch and main both change logo.png after the branch leaves, so the two bases differ.
P="$PULLMAN_TEST_HOME/pictures"
OLD='it'"'"'s "old" é.png'
git init -q -b main "$P"
printf 'logo 1' >"$P/logo.png"
printf 'shot\377\r\n\0 1' >"$P/$OLD"
printf 'gone' >"$P/gone.gif"
printf '<svg/>' >"$P/icon.svg"
printf 'same' >"$P/same.png"
POINTER='version https://git-lfs.github.com/spec/v1\noid sha256:%064d\nsize 130\n'
printf "$POINTER" 1 >"$P/pointer.png"
printf 'photo%02000d' 0 >"$P/photo.png"
printf '<svg>flag</svg>' >"$P/flag.svg"
git -C "$P" add -A
git -C "$P" commit -qm fork
git -C "$P" switch -qc branch
printf 'logo 22' >"$P/logo.png"
git -C "$P" mv "$OLD" new.png
printf 'shot\377\r\n\0 22' >"$P/new.png"
git -C "$P" rm -q gone.gif
printf '<svg></svg>' >"$P/icon.svg"
printf '0123456789' >"$P/clip.mp4"
printf '%%PDF' >"$P/doc.pdf"
printf '<script>' >"$P/page.html"
printf 'caf\351\r\nend' >"$P/a.rs"
git -C "$P" mv pointer.png lfs.png
git -C "$P" mv flag.svg banner.svg
printf "$POINTER" 2 >"$P/photo.png"
git -C "$P" add -A
git -C "$P" commit -qm branch
git -C "$P" switch -q main
printf 'logo of main' >"$P/logo.png"
git -C "$P" commit -qam main
OUT=$(PYTHONPATH="$BOARD" REPO="$P" OLD="$OLD" python3 - <<'PYSRC' 2>&1
import http.client, json, os, threading, types
from urllib.parse import urlencode
from pullman import features, server, state
from pullman.providers import blobs, github as gh, run

git = lambda *args: run(["git", "-C", os.environ["REPO"], *args]).strip()
BASE, HEAD = git("rev-parse", "main"), git("rev-parse", "branch")
ROWS = [("logo.png", "modified", None), ("new.png", "renamed", os.environ["OLD"]), ("gone.gif", "removed", None),
        ("clip.mp4", "added", None), ("doc.pdf", "added", None), ("page.html", "added", None), ("icon.svg", "modified", None),
        ("lfs.png", "renamed", "pointer.png"), ("photo.png", "modified", None), ("banner.svg", "renamed", "flag.svg"),
        ("a.rs", "modified", None)]
lookups, downloads, lists = [], [], []
down = textless = False
listing = threading.Event()
listing.set()
def fake(argv, timeout=None, stdin=None, exact=False, limit=None):
    if ".merge_base_commit.sha" in argv:
        if down:
            raise RuntimeError("gh is down")
        return git("merge-base", *argv[-1].rpartition("/")[2].split("...")) + "\n"
    if stdin:
        asked = {k: v for k, v in json.loads(stdin)["variables"].items() if k[0] == "f"}
        lookups.append(len(asked))
        if " text " in json.loads(stdin)["query"]:
            if textless:
                raise RuntimeError("gh is down")
            texts = {k: run(["git", "-C", os.environ["REPO"], "cat-file", "blob", v], exact=True) for k, v in asked.items()}
            return json.dumps({"data": {"repository": {k: {"text": None if "\0" in text else text} for k, text in texts.items()}}})
        return json.dumps({"data": {"repository": {
            k: {"oid": git("rev-parse", v), "byteSize": int(git("cat-file", "-s", v))} for k, v in asked.items()}}})
    if "--paginate" in argv:
        lists.append(1)
        listing.wait(5)
        return "\n".join(json.dumps({"filename": p, "status": s, "previous_filename": was, "additions": int(p[-1] in "gs" and p[0] in "ia"),
            "deletions": 0, "patch": "@@ -0,0 +1 @@\n+x" if p in ("icon.svg", "a.rs") else None,
            "sha": git("rev-parse", f"branch:{p}") if s != "removed" else None}) for p, s, was in ROWS)
    return json.dumps({"data": {"repository": {"pullRequest": {"id": "PR_1", "headRefOid": HEAD, "baseRefOid": BASE, "updatedAt": "t",
        "files": {"pageInfo": {"hasNextPage": False, "endCursor": None}, "nodes": []}}}}})
def fake_bytes(argv, timeout=None, limit=None):
    downloads.append(argv[-1])
    if down:
        raise RuntimeError("gh is down")
    return gh_bytes(["git", "-C", os.environ["REPO"], "cat-file", "blob", argv[-1].rpartition("/")[2]], limit=limit)
gh_bytes, gh.run, gh.run_bytes, gh.VERSIONS_PAGE = gh.run_bytes, fake, fake_bytes, 4

provider = lambda: gh.GitHubPRProvider(types.SimpleNamespace(repo="o/r"))
g = provider()
down = True
got = g.files("7", HEAD)
print("unread", len(got["files"]), got["filled"], any("after" in f for f in got["files"]))
down, textless = False, True
got = g.files("7", HEAD, fresh=True)
print("textless", got["filled"], any("after" in f for f in got["files"]))
textless = False
lookups.clear()
files = {f["path"]: f for f in g.files("7", HEAD, fresh=True)["files"]}
size = lambda v: v and v["size"]
for path, f in files.items():
    print("versions", path, *((size(f["before"]), size(f["after"])) if "after" in f else ("none",)))
print("before rename", files["new.png"]["before"]["path"] == os.environ["OLD"], "pages", lookups)
g.files("7", HEAD, fresh=True)
print("kept", len(lookups))

ALL_ON = {name: True for name in features.ROUTE_FEATURES.values()}
board = types.SimpleNamespace(cfg=types.SimpleNamespace(name="files"), features=ALL_ON, github=g, forget_snapshot=lambda: None)
state.adopt(state.default_dir("files"))
httpd = server.BoardServer(("127.0.0.1", 0), board, "tok", False)
threading.Thread(target=httpd.serve_forever, daemon=True).start()
def get(path, blob, number="7", span=None):
    conn = http.client.HTTPConnection("127.0.0.1", httpd.server_address[1], timeout=10)
    conn.request("GET", "/api/pr-file?" + urlencode({"number": number, "path": path, "blob": blob}),
                 headers={"X-Board-Token": "tok", **({"Range": span} if span else {})})
    answer = conn.getresponse()
    return answer, answer.read()
for path, side in (("new.png", "before"), ("icon.svg", "after"), ("clip.mp4", "after"), ("doc.pdf", "after")):
    v = files[path][side]
    answer, body = get(v["path"], v["blob"])
    print("sent", path, answer.status, answer.headers["Content-Type"], len(body) == v["size"], "sandbox" in answer.headers["Content-Security-Policy"],
          answer.headers["X-Content-Type-Options"], "immutable" in answer.headers["Cache-Control"], answer.headers["Cross-Origin-Resource-Policy"])
print("exact", get(os.environ["OLD"], files["new.png"]["before"]["blob"])[1] == b"shot\xff\r\n\0 1")
answer, body = get("a.rs", files["a.rs"]["blob"])
print("text", answer.status, answer.headers["Content-Type"], answer.headers["X-Content-Type-Options"], body == b"caf\xe9\r\nend", "sandbox" in answer.headers["Content-Security-Policy"])
print("page", get("page.html", files["page.html"]["after"]["blob"])[0].headers["Content-Type"])
held, gh.BLOB_MAX_BYTES, g._blobs = g._blobs, 5, blobs.BlobCache(100)
print("unsized", get("a.rs", files["a.rs"]["blob"])[0].status)
gh.BLOB_MAX_BYTES, g._blobs = 100, held
print("pointer", get("lfs.png", git("rev-parse", "branch:lfs.png"))[0].status)
asked = len(downloads)
clip, logo = files["clip.mp4"]["after"]["blob"], files["logo.png"]["after"]["blob"]
for span in ("bytes=0-1", "bytes=4-", "bytes=-3", "bytes=8-99", "bytes=10-", "bytes=0-1,4-5", "bytes=5-2", "bytes=-", "lines=1-2", "bytes=0-999999999999999999999999999999"):
    answer, body = get("clip.mp4", clip, span=span)
    print("range", span, answer.status, answer.headers["Content-Range"], body.decode() if answer.status < 400 else "")
print("other path", get("logo.png", clip)[0].status,
      "unlisted", get("logo.png", git("rev-parse", "main:logo.png"))[0].status, "asked", len(downloads) - asked)
gh.BLOB_MAX_BYTES = 6
print("large", get("logo.png", logo)[0].status, len(downloads) - asked)
gh.BLOB_MAX_BYTES = 100
down = True
answer, body = get("logo.png", logo)
print("down", answer.status, answer.headers["Cache-Control"], json.loads(body)["error"])
down = False
print("up", get("logo.png", logo)[0].status)
# A page drawn before a push, then one drawn before the board restarted.
ROWS[:] = ROWS[1:]
HEAD = git("rev-parse", "main")
ROWS[:] = [("logo.png", "modified", None)]
g.files("7", HEAD)
print("pushed", get("logo.png", logo)[0].status)
HEAD = git("rev-parse", "branch")
board.github = provider()
lists.clear()
print("restarted", get("logo.png", logo)[0].status, get("logo.png", "0" * 40)[0].status, len(lists))
board.github = provider()
down = True
failed = get("logo.png", logo)[0].status
down = False
print("restarted while down", failed, get("logo.png", logo)[0].status)
# Four requests for #7, with its file list held open until three of them wait for the first.
class Joined(blobs.Future):
    def result(self, timeout=None):
        joined.release()
        return super().result(timeout)
blobs.Future = Joined
def together(meanwhile=lambda: None):
    global joined
    joined = threading.Semaphore(0)
    lists.clear()
    listing.clear()
    statuses = []
    threads = [threading.Thread(target=lambda: statuses.append(get("logo.png", logo)[0].status)) for _ in range(4)]
    [t.start() for t in threads]
    waiting = [joined.acquire(timeout=5) for _ in range(3)]
    seen = meanwhile(), len(statuses)
    listing.set()
    [t.join() for t in threads]
    return all(waiting), statuses, len(lists), seen
board.github = provider()
get("logo.png", logo, number="8")
print("together", *together(lambda: get("logo.png", logo, number="8")[0].status))
board.github = provider()
down = True
print("together while down", *together())
down = False
httpd.shutdown()

held, gate, reads = blobs.BlobCache(5), threading.Event(), []
def slow():
    reads.append(1)
    gate.wait(5)
    return b"abc"
out = []
threads = [threading.Thread(target=lambda: out.append(held.get("a", slow))) for _ in range(4)]
[t.start() for t in threads]
gate.set()
[t.join() for t in threads]
held.get("b", lambda: b"def")
again = held.get("a", lambda: b"new")
print("cache", len(reads), out == [b"abc"] * 4, again)
PYSRC
)
expect "unread 11 False False" "a failed lookup of the versions still lists every file, and is tried again"
expect "textless False False" "so does one that fails at the search for Git LFS pointers"
expect "versions logo.png 6 7" "the old version of a picture is the one the branch left, not main's later one"
expect "versions new.png 10 11" "a renamed one is found by its old name, quotes and all"
expect "versions gone.gif 4 None" "a deleted file has only its old version"
expect "versions clip.mp4 None 10" "and a new one only its new"
expect "versions icon.svg 6 11" "an SVG has both beside its text diff"
expect "versions lfs.png None None" "a renamed picture in Git LFS has none, since GitHub holds only its pointer"
expect "versions photo.png None None" "nor has one moved into Git LFS"
expect "versions banner.svg 15 15" "a small SVG that is only renamed keeps its versions"
expect "pointer 404" "a Git LFS pointer is not served as a picture"
expect "versions a.rs none" "a text file is not looked up"
expect "before rename True pages [4, 4, 4, 4, 4, 4, 4, 3]" "the versions are asked for a page at a time, then the text of the small ones"
expect "kept 8" "and not again once they are known"
for sent in "new.png 200 image/png True True" "icon.svg 200 image/svg+xml True True" "clip.mp4 200 video/mp4 True True" "doc.pdf 200 application/pdf True False"; do
    expect "sent $sent nosniff True same-origin" "${sent%% *} is served whole as its own type, and only a PDF without a sandbox"
done
expect "exact True" "a file's bytes are sent as they are"
expect "range bytes=0-1 206 bytes 0-1/10 01" "a video player gets the range it asks for"
expect "range bytes=4- 206 bytes 4-9/10 456789" "an open range runs to the end"
expect "range bytes=-3 206 bytes 7-9/10 789" "one from the end too"
expect "range bytes=8-99 206 bytes 8-9/10 89" "and one past the end is cut there"
expect "range bytes=10- 416 bytes */10 " "a range outside the file is refused"
for whole in "bytes=0-1,4-5" "bytes=5-2" "bytes=-" "lines=1-2" "bytes=0-999999999999999999999999999999"; do expect "range $whole 200 None 0123456789" "$whole gets the whole file"; done
expect "text 200 text/plain; charset=utf-8 nosniff True True" "a file with a diff is sent whole as plain text, to expand the diff from"
expect "page text/plain; charset=utf-8" "and a web page as its source"
expect "unsized 502" "a file GitHub gave no size for is cut off at the limit"
expect "other path 404 unlisted 404 asked 0" "another file's contents and a version the pull request does not list are refused without asking GitHub"
expect "large 404 0" "so is a file over the limit"
expect "down 502 no-store GitHub did not send the file: gh is down" "a download GitHub refuses is an error the browser does not keep"
expect "up 200" "and the next one works"
expect "pushed 200" "a page drawn before a push still gets its pictures"
expect "restarted 200 404 1" "one drawn before the board restarted does too, after one read of the files"
expect "restarted while down 502 200" "and a failed lookup of the versions is an error the next request recovers from"
expect "together True [200, 200, 200, 200] 1 (200, 0)" "requests at once share that read, and a pull request already listed is served while it runs"
expect "together while down True [502, 502, 502, 502] 1 (None, 0)" "and they fail together after one attempt"
expect "cache 1 True b'new'" "requests at once share a download, and the oldest contents make room"

section "the tab"

# A read left pending would hold `PR_FILES.loading` and block every later one.
grep -q 'await fetchWithin(`${API}pr-files?' "$PAGE_SRC" &&
    ! grep -q 'await fetch(`${API}pr-files?' "$PAGE_SRC" \
    && pass "the files read gives up after a bound, so a later one goes out" \
    || fail "the files read can wait forever on a request the web view never settles"

if have node "the page cannot be drawn"; then
	OUT=$(page_js - 2>&1 <<'JS'
const rows = parsePatch("@@ -3,3 +3,3 @@ fn main() {\n ctx\n-old\n+new\n\\ No newline at end of file\n");
console.log("rows", rows.map(r => `${r.type}:${r.old ?? "-"}/${r.new ?? "-"}`).join(" "), rows[0].context);
console.log("pairs", splitPairs(parsePatch("@@ -1,3 +1,2 @@\n-a\n-b\n+c\n d")).map(p => [p.l, p.r].map(r => (r ? (r.type === "hunk" ? "hunk" : r.text) : "_")).join("|")).join(" "));
// A file of 100 lines, one of them replaced by two and a later one removed.
const olds = Array.from({ length: 100 }, (_, i) => `l${i + 1}`), news = olds.flatMap((l, i) => (i === 44 ? ["x", "y"] : i === 89 ? [] : [l]));
const gapPatch = "@@ -42,7 +42,8 @@ fn a() {\n l42\n l43\n l44\n-l45\n+x\n+y\n l46\n l47\n l48\n@@ -87,7 +88,6 @@ fn b() {\n l87\n l88\n l89\n-l90\n l91\n l92\n l93";
const gapFile = (patch = gapPatch, url = "u") => diffFile({ path: "a.rs", blob: "b", patch }, url);
const ways = f => [...diffTable(f, false).matchAll(/data-expand="(\w+)" data-path="a\.rs" data-at="(\d+)"/g)].map(m => [m[1], +m[2]]);
const heads = f => f.rows.filter(r => r.type === "hunk").map(r => r.text).join(" ");
const sound = f => f.rows.every((r, i) => r.type === "hunk" || ((r.new == null || news[r.new - 1] === r.text) && (r.old == null || olds[r.old - 1] === r.text)
  && (!i || f.rows[i - 1].type === "hunk" || r.new == null || f.rows[i - 1].new == null || r.new === f.rows[i - 1].new + 1)));
const open = (f, way, nth = 0) => {
  const at = ways(f).filter(w => w[0] === way)[nth][1];
  f.text.lines = news;
  revealLines(f, at, way === "up");
  return `${ways(f).map(w => w[0]).join()} ${heads(f)} ${sound(f)}`;
};
const gap = gapFile();
console.log("ways", ways(gap).map(w => w.join("@")).join(" "), "|", ways(gapFile(gapPatch, "")).length);
console.log("split ways", diffTable(gap, true).match(/data-expand="\w+"/g).join() === diffTable(gap, false).match(/data-expand="\w+"/g).join());
console.log("first up", open(gap, "up"));
console.log("top open", open(gap, "up"), "|", open(gap, "up"));
console.log("middle up", open(gap, "up"));
console.log("middle all", open(gap, "all"));
console.log("tail", open(gap, "down"), gap.rows.length, gap.rows.filter(r => r.extra).length);
const halfway = gapFile();
console.log("middle down", open(halfway, "down"));
console.log("gaps", [0, 1, 20, 21, 40].map(n => {
  const f = gapFile(`@@ -1,3 +1,3 @@\n-a\n+b\n c\n d\n@@ -${4 + n},3 +${4 + n},3 @@\n e\n-f\n+g\n h`);
  return `${n}:${ways(f).map(w => w[0]).join("+")}`;
}).join(" "));
const tailOf = (body, lines) => {
  const f = gapFile(`@@ -1,4 +1,4 @@\n${body}`);
  if (lines) f.text.lines = lines;
  return ways(f).map(w => w[0]).join() || "none";
};
console.log("ends", tailOf("-a\n+b\n c\n d"), tailOf("-a\n+b\n c\n d\n e"), tailOf("-a\n+b\n c\n d\n e\n\\ No newline at end of file"), tailOf("-a\n+b\n c\n d\n e", ["b", "c", "d", "e"]));
console.log("whole", ways(gapFile("@@ -0,0 +1,2 @@\n+a\n+b")).length, ways(gapFile("@@ -1,2 +0,0 @@\n-a\n-b")).length);
console.log("separator", parsePatch("@@ -9 +9 @@ a\u2028b\r\n-x\n+y").map(r => r.type).join(), textLines("a\r\nb\u2028c\n\n").map(encodeURI).join("|"), textLines("").length);
const near = gapFile(`@@ -42,390 +42,390 @@\n${" l\n".repeat(390)}-a\n+b`);
const nearBig = bigDiff(near);
revealLines(Object.assign(near, { text: { lines: news } }), 0, true);
console.log("near big", nearBig, near.rows.length > FILES_BIG, bigDiff(near));
console.log("demo", Object.values(makeFixture(false).pr_files).flatMap(p => p.files).concat(Object.values(makeFixture(false).pr_commit).flat()).filter(f => f.text).map(raw => {
  const f = diffFile(raw, ""), fits = () => f.rows.every(r => r.new == null || f.text.lines[r.new - 1] === r.text);
  const fit = fits();
  for (let i; (i = f.rows.findIndex((r, n) => r.type === "hunk" && hiddenLines(f, n).count > 0)) >= 0;) revealLines(f, i, true);
  return fit && fits();
}).join());
console.log("hl", highlightLine('let x = "<b>"; // done', "a.rs"));
console.log("hash", highlightLine("x = 1  # note", "a.py"));
console.log("deref", highlightLine("    *entry = Entry::new(now);", "a.rs"));
console.log("star", [" * Returns the entry.", " */", " *"].map(t => highlightLine(t, "a.c")).join(" | "));
console.log("life", highlightLine("fn f<'a>(x: &'a str) -> char { '\\'' }", "a.rs"));
console.log("quotes", ['\\"foo"', '"a \\"b\\" c" d', "<p>don't stop</p>"].map(t => highlightLine(t, "a.js")).join(" | "));
console.log("crlf", JSON.stringify(["a.js", "a.py"].map((path, i) => highlightLine(`${["//", "#"][i]} note\r`, path))));
// Each removed and added line with its marked stretches in brackets, as GitHub marked them.
const markedRows = (patch, budget = { left: WORD_DIFF_BUDGET }) => {
  const parsed = parsePatch(`@@ -1 +1 @@\n${patch}`);
  markWords(parsed, budget);
  return parsed.slice(1);
};
const words = (patch, budget) => markedRows(patch, budget)
  .map(r => (r.marks || []).reduceRight((t, [s, e]) => `${t.slice(0, s)}[${t.slice(s, e)}]${t.slice(e)}`, r.text)).join(" / ");
console.log("words", words("-asgiref >= 3.12.1\n+asgiref >= 3.14"));
console.log("short", words("-BOOST_CHECK(govman.GetOrphanVoteObjectHashes().empty());\n+BOOST_CHECK_EQUAL(StoredOrphanCount(govman), 0U);"));
console.log("kept", words('-i2c_bus = of_get_child_by_name(dev->of_node, "i2c");\n+fwnode = device_get_named_child_node(dev, "i2c");'));
console.log("split", words("-sessions on macOS and Windows offer\n+sessions on macOS, Windows, and Linux offer"));
console.log("spaces", words("-map_doc,       \t/* tp_doc */\n+map_new__doc__,\t/* tp_doc */"));
console.log("blocks", words("-a x\n-b x\n+a y\n+b y\n c\n-d x\n+d y\n+e y"));
const long = markedRows(`-x ${"a b ".repeat(300)}.\n+x ${"b a ".repeat(300)}.`);
console.log("long", long.map(r => JSON.stringify(r.marks)).join(" "));
const ordinary = "-one keep two\n+six keep ten", unlike = `-${"!".repeat(400)}\n+${"?".repeat(400)}\n c\n`.repeat(4);
const shared = { left: WORD_DIFF_BUDGET };
console.log("budget", words(ordinary, shared), "|", words(unlike + ordinary).split(" / ").slice(-2).join(" / "));
console.log("shared", words(unlike, shared).split(" / ")[9] === `[${"!".repeat(400)}]`, words(ordinary, shared));
console.log("marked", highlightLine('let x = "<b>"; // done', "a.rs", [[9, 12], [15, 20]]));
console.log("mdmarked", highlightLine("# use `a b` here", "a.md", [[8, 13]]));
const quotes = `${'\\"'.repeat(HL_MAX_CHARS)} let \`a\``, escaped = quotes.replaceAll('"', "&quot;");
console.log("longline", ["a.rs", "a.md"].map(path => highlightLine(quotes, path) === escaped
  && highlightLine(quotes, path, [[0, 2]]) === `<span class="pvword">\\&quot;</span>${escaped.slice(7)}`).join(" "));
console.log("order", ["b.txt", "src/z.rs", "a/b/c.rs", "a/a.rs"].map(p => ({ path: p })).sort(fileTreeOrder).map(f => f.path).join(" "));
console.log("cased", ["foo/a", "Foo/b", "foo/c"].map(p => ({ path: p })).sort(fileTreeOrder).map(f => f.path).join(" "));
PR_FILES = { number: "0" };
const treeRows = (...paths) => [...fileTreeHTML(paths.map(path => ({ path, additions: 1, deletions: 0 })).sort(fileTreeOrder))
  .matchAll(/--d:(\d+)"[^]*?class="nm">([^]*?)<\/(?:div|button)>/g)].map(m => `${m[1]}:${m[2].replace(/<span class="pvtstat"[^]*/, "").replace(/<[^>]*>/g, "")}`).join(" ");
console.log("tree", treeRows("android/app/src/A.kt", "android/app/src/ui/B.kt", ".github/workflows/ci.yml", "docs/a/x.md", "docs/b/y.md", "top.txt"));
FILES_UI.filter = "b.kt";
console.log("filtered", treeRows("android/app/src/A.kt", "android/app/src/ui/B.kt"));
FILES_UI.filter = "";
const closedTree = ["android/app/src/A.kt", "android/app/src/ui/B.kt", "docs/a/x.md", "docs/b/y.md", "top.txt"];
FILES_UI.closed = new Set(["android/app/src", "docs/a"]);
console.log("shut", treeRows(...closedTree));
console.log("expanded", [...fileTreeHTML(closedTree.slice(0, 3).map(path => ({ path })))
  .matchAll(/data-path=\x22([^\x22]*)[^>]*aria-expanded=\x22(\w+)/g)].map(m => `${m[1]}=${m[2]}`).join(" "));
FILES_UI.filter = "x.md";
console.log("closedfiltered", treeRows(...closedTree));
FILES_UI.filter = "";
resetFilesUI("1");
console.log("reopened", FILES_UI.closed.size);
PR_FILES = { number: "1" };
FILES_UI.mode = "unified";
const version = (path, blob, size) => ({ path, blob, size });
const shown = (path, before, after, more) => {
  const f = { path, status: !before ? "added" : !after ? "removed" : "modified", additions: 0, deletions: 0, patch: null, rows: null,
    before: before === null ? null : version(path, "b1", before), after: after === null ? null : version(path, "b2", after), ...more };
  const html = fileCard(f);
  return { f, html, sides: [...html.matchAll(/data-media=\x22(\w+) /g)].map(m => m[1]).join(), tools: [...html.matchAll(/data-to=\x22(\w+)\x22/g)].map(m => m[1]).join(),
    head: /<\/span>\s*<span class=\x22pvfword[^>]*>([^<]*)<\/span><span class=\x22pvfsize\x22>([^<]*)/.exec(html)?.slice(1).join(" "), text: html.replace(/<header[^]*<\/header>/, "").replace(/<[^>]*>/g, "").replace(/\s+/g, " ").trim() };
};
const tell = (name, c) => console.log(name, [c.head, c.sides, c.tools, c.text].join(" | "));
tell("changed", shown("a.png", 200000, 158000));
console.log("address", /src=\x22([^\x22]*)\x22/.exec(shown("a/\x22<b>&é.png", 0, 5).html)[1]);
PREVIEW_SIZES.set("b1", { w: 100, h: 50 }).set("b2", { w: 2000, h: 1120 });
const sized = shown("a.png", 200000, 158000);
console.log("sized", sized.head, /style=\x22([^\x22]*)\x22[^>]*><img src=\x22[^\x22]*blob=b2\x22/.exec(sized.html)[1], sized.html.includes("waiting"));
PREVIEW_SIZES.clear();
tell("added", shown("a.png", null, 5));
tell("deleted", shown("a.png", 5, null));
tell("mode", shown("a.png", 5, 5, { after: version("a.png", "b1", 5) }));
tell("moved", shown("b.png", 5, 5, { status: "renamed", before: version("a.png", "b1", 5), after: version("b.png", "b1", 5) }));
tell("font", shown("a.woff2", 108204, 111268));
tell("empty", shown("a.png", null, 0));
tell("huge", shown("a.mp4", null, 52000000));
tell("long", shown("a.json", 5, 7, { additions: 9 }));
tell("unknown", shown("a.png", null, null, { status: "modified" }));
const svgPatch = "@@ -1 +1 @@\n-<svg/>\n+<svg></svg>", svg = { patch: svgPatch, rows: parsePatch(svgPatch), additions: 1, deletions: 1 };
tell("svg", shown("a.svg", 6, 11, svg));
FILES_UI.code.add("a.svg");
const code = shown("a.svg", 6, 11, svg);
console.log("code", code.sides, code.tools, code.html.includes("pvdiff"), code.html.includes('class="add">+1'));
tell("lfs", shown("b.png", null, null, { status: "renamed" }));
FILES_UI.fold.add("f.png");
console.log("folded picture", shown("f.png", 5, 7).sides === "", shown("f.png", 5, 7).tools === "");
FILES_UI.fold.clear();
FILES_UI.mode = "split";
tell("pair", shown("a.png", 5, 7));
FILES_UI.mode = "unified";
console.log("in tree", fileTreeHTML([shown("a.png", 5, 7).f]).includes(">changed</span>"), fileTreeHTML([shown("a.svg", 6, 11, svg).f]).includes('class="add">+1'));
{
  const side = name => Object.assign(document.createElement("div"), { dataset: { side: name }, querySelector: () => null });
  const layers = [side("before"), side("after")], buttons = ["before", "after"].map(to => Object.assign(document.createElement("button"), { dataset: { to } }));
  flipPreview({ querySelectorAll: sel => (sel === ".pvlayer" ? layers : buttons) }, "a.png", "before");
  console.log("flipped", layers.map(n => n.className === "on").join(), buttons.map(b => b.getAttribute("aria-pressed")).join(),
    /class=\x22pvlayer on\x22 data-side=\x22before\x22/.test(shown("a.png", 5, 7).html));
  // A picture that loads in a card above what the reader looks at grows that card.
  const diffs = { offsetTop: 100, scrollTop: 900 }, cardNode = { offsetTop: 300, dataset: { file: "a.png" }, querySelector: () => ({}) };
  const media = Object.assign(document.createElement("div"), { dataset: { blob: "b9" }, closest: sel => (sel === ".pvdiffs" ? diffs : sel === ".pvfile" ? cardNode : media) });
  media.classList.add("waiting");
  Object.defineProperty(cardNode, "offsetHeight", { get: () => (media.classList.contains("waiting") ? 240 : 560) });
  const load = () => previewLoaded({ target: { closest: () => media, naturalWidth: 800, naturalHeight: 600 } });
  load();
  const grown = diffs.scrollTop;
  load();
  console.log("loaded", grown, diffs.scrollTop, JSON.stringify(PREVIEW_SIZES.get("b9")), media.style.cssText);
}
resetFilesUI("2");
console.log("reset", FILES_UI.side.size, FILES_UI.code.size);
resetFilesUI("1");
PR_FILES = { number: "1" };
const card = (path, text) => fileCard({ path, status: "modified", additions: 1, deletions: 0, patch: text, rows: parsePatch(text) })
  .replace(/<header[^]*<\/header>/, "").replace(/<[^>]*>/g, "").trim();
console.log("big", card("a.rs", `@@ -0,0 +1,401 @@\n${"+x\n".repeat(401)}`), "|", card("a.json", `@@ -0,0 +1 @@\n+${"x".repeat(100001)}`), "|",
  card("b.rs", "@@ -0,0 +1 @@\n+x").includes("A large diff"));
console.log("tips", [...fileTreeHTML([{ path: 'a/<b>/"c"/x.md' }, { path: "a/d/y.md" }]).matchAll(/class="pvtr dir open"[^>]*? title="([^"]*)"/g)].map(m => m[1]).join(" "));

STATE = makeFixture(false);
for (const [, id] of FRONT_VIEWS) el(id).hidden = id !== "prview";
const toasts = [];
toast = (text, undo, bad) => toasts.push([text, !!bad]);
let viewedReply = { ok: false, status: 502, body: { error: "GitHub did not mark docs/a.md viewed: gh is down" } };
const replies = [];
const posts = [];
const urls = [];
let imgViewed = false;
let filesDown = false;
let filesBase;
let held = null;
const patch = "@@ -1,2 +1,2 @@\n-a\n+b\n c";
const bigPatch = `@@ -0,0 +1,401 @@\n${"+x\n".repeat(401)}`;
fetch = async (url, opts) => {
  urls.push(url);
  if (url.startsWith("/api/pr-files") && filesDown) return { ok: false, status: 502, json: async () => ({ error: "gh is down" }) };
  if (url.startsWith("/api/pr-files")) return { ok: true, status: 200, json: async () => ({ ok: true, head: "h1", base: filesBase, files: [
    { path: "src/x.rs", status: "added", additions: 401, deletions: 0, viewed: false, patch: bigPatch },
    { path: "docs/a.md", status: "modified", additions: 1, deletions: 1, viewed: true, patch },
    { path: "img.png", status: "added", additions: 0, deletions: 0, viewed: imgViewed, patch: null },
  ] }) };
  if (url === "/api/pr/viewed") {
    posts.push(JSON.parse(opts.body));
    await held;
    const reply = replies.shift() || viewedReply;
    return { ok: reply.ok, status: reply.status, json: async () => reply.body };
  }
  return { ok: false, status: 404, json: async () => ({}) };
};
(async () => {
  PRVIEW = "412";
  const pr = prByNumber("412");
  pr.head_sha = "h1";
  // Opening the view reads the files, so the count shows before the tab does.
  renderPRView();
  await new Promise(done => setTimeout(done, 10));
  console.log("read", PR_FILES.files.map(f => f.path).join(" "), [...FILES_UI.fold].join(" "), el("pv-count-files").textContent);
  // A file ticked on github.com since: opening the tab reads the ticks again.
  imgViewed = true;
  showPRTab("files");
  const html = el("pv-files").innerHTML;
  console.log("drawn", html.includes("1 of 3 files viewed"), html.includes("binary or too large"), html.includes("A large diff of 402 lines. <button"), (html.match(/class="pvfile folded"/g) || []).length);
  await new Promise(done => setTimeout(done, 10));
  console.log("fresh", urls.includes("/api/pr-files?number=412&fresh=1"), PR_FILES.files.find(f => f.path === "img.png").viewed, FILES_UI.fold.has("img.png"));
  await setFileViewed("docs/a.md", false);
  console.log("refused", JSON.stringify(posts[0]), PR_FILES.files.find(f => f.path === "docs/a.md").viewed, FILES_UI.fold.has("docs/a.md"), JSON.stringify(toasts));
  viewedReply = { ok: true, status: 200, body: { ok: true } };
  await setFileViewed("src/x.rs", true);
  console.log("ticked", PR_FILES.files.find(f => f.path === "src/x.rs").viewed, FILES_UI.fold.has("src/x.rs"));
  // GitHub answers the read with the ticks from before this one, then refuses this one.
  let release;
  held = new Promise(done => { release = done; });
  viewedReply = { ok: false, status: 502, body: { error: "gh is down" } };
  showPRTab("files");
  const late = setFileViewed("img.png", false);
  await new Promise(done => setTimeout(done, 10));
  const imgTick = () => PR_FILES.files.find(f => f.path === "img.png").viewed;
  console.log("raced", !!PR_FILES.loading, imgTick());
  release();
  await late;
  console.log("undone", imgTick(), FILES_UI.fold.has("img.png"));
  // The other order: the read starts while the tick is still being posted.
  held = new Promise(done => { release = done; });
  viewedReply = { ok: true, status: 200, body: { ok: true } };
  const early = setFileViewed("img.png", false);
  showPRTab("files");
  await new Promise(done => setTimeout(done, 10));
  console.log("posting", !!PR_FILES.loading, imgTick());
  release();
  await early;
  showPRTab("files");
  await new Promise(done => setTimeout(done, 10));
  console.log("settled", imgTick());
  // GitHub clears the tick, as it does when a push changes the file.
  imgViewed = false;
  showPRTab("files");
  await new Promise(done => setTimeout(done, 10));
  console.log("cleared", imgTick(), FILES_UI.fold.has("img.png"));
  // A read that fails after a good one, with a viewed file unfolded by hand.
  FILES_UI.fold.delete("docs/a.md");
  filesDown = true;
  await refreshPRFiles(pr, true);
  const shows = text => el("pv-files").innerHTML.includes(text);
  // Whether the diff is marked out of date with every review control off, or not marked with all on.
  const outdated = () => {
    const off = [!shows('data-pvr="compose"'), /data-pvr="pop"[^>]* disabled/.test(el("pv-files").innerHTML), !/data-pvf="viewed"(?![^>]* disabled)/.test(el("pv-files").innerHTML)];
    return new Set([shows("This diff is out of date."), ...off]).size === 1 ? !off.includes(false) : `mixed ${off}`;
  };
  console.log("down", shows("1 of 3 files viewed"), shows("gh is down"), PR_FILES.head, outdated());
  filesDown = false;
  FETCHED_AT -= 61;
  await refreshPRFiles(pr);
  console.log("back", shows("gh is down"), FILES_UI.fold.has("docs/a.md"));
  // A push while the tab shows: the old diff stays, marked, also when the read fails and is retried.
  filesDown = true;
  const pushed = refreshPRFiles({ ...pr, head_sha: "h2" });
  const kept = () => [shows("src/x.rs"), shows('class="ghwait"'), shows("Reading the new one"), shows("gh is down"), outdated()].join();
  const during = kept();
  await pushed;
  console.log("moved", during, kept(), PR_FILES.head);
  FETCHED_AT -= 61;
  const retry = refreshPRFiles({ ...pr, head_sha: "h2" });
  renderPRFiles(true);
  console.log("retried", kept());
  await retry;
  filesDown = false;
  // The push is undone right after the new diff failed to load.
  await refreshPRFiles(pr);
  console.log("undone after a failure", kept());
  // GitHub still answers the head from before the push.
  FETCHED_AT -= 61;
  await refreshPRFiles({ ...pr, head_sha: "h2" });
  console.log("behind", kept());
  // The push is undone, so the board names the head shown again.
  await refreshPRFiles(pr);
  console.log("undone push", shows("src/x.rs"), outdated());
  const retarget = refreshPRFiles({ ...pr, head_sha: "h1", base_sha: "b2" });
  await retarget;
  await refreshPRFiles(pr, true);
  console.log("again", shows("src/x.rs"), outdated());
  // The base moves and GitHub still answers the diff for the one before.
  filesBase = "b1";
  await refreshPRFiles({ ...pr, base_sha: "b1" }, true);
  const baseRead = outdated();
  await refreshPRFiles({ ...pr, base_sha: "b2" });
  const baseBehind = outdated();
  FETCHED_AT -= 61;
  filesBase = "b2";
  await refreshPRFiles({ ...pr, base_sha: "b2" });
  console.log("base behind", baseRead, baseBehind, outdated());
  filesBase = undefined;
  // The files are asked for before the details are, then the details name the head.
  PR_FILES = null;
  urls.length = 0;
  const early2 = refreshPRFiles(null);
  await Promise.all([early2, refreshPRFiles(pr)]);
  console.log("one read", urls.filter(u => u.startsWith("/api/pr-files")).length);
  // Ticked and unticked again before GitHub answered the first.
  const taken = { ok: true, status: 200, body: { ok: true } };
  const down = { ok: false, status: 502, body: { error: "gh is down" } };
  const tickTwice = async (...answers) => {
    replies.push(...answers);
    held = new Promise(done => { release = done; });
    const from = posts.length;
    const both = [setFileViewed("img.png", true), setFileViewed("img.png", false)];
    await new Promise(done => setTimeout(done, 10));
    const sent = posts.length - from;
    release();
    await Promise.all(both);
    return [sent, posts.length - from, imgTick()].join();
  };
  console.log("twice", await tickTwice(down, down), await tickTwice(down, taken), await tickTwice(taken, down));
  const before = PR_FILES;
  await refreshPRFiles(pr);
  console.log("kept", PR_FILES === before);
  // The large `a.txt` holds enough unlike pairs to spend the word budget of a draw before `b.txt`.
  const twoFiles = () => [["a.txt", unlike.repeat(35)], ["b.txt", ordinary]].map(([path, lines]) => {
    const text = `@@ -1 +1 @@\n${lines}`;
    return { path, status: "modified", additions: 1, deletions: 1, patch: text, rows: parsePatch(text) };
  });
  const drawWords = (draw, show) => {
    const drawn = files => {
      const found = [...draw(files).matchAll(/class="pvword">([^<]*)/g)].map(m => m[1]);
      return `${found.length} ${found.slice(-4).filter(w => /[a-z]/.test(w)).join()}`;
    };
    const files = twoFiles(), hidden = drawn(files);
    show();
    return [hidden, drawn(files), drawn(twoFiles())].join(" | ");
  };
  console.log("files budget", drawWords(files => {
    PR_FILES = { ...before, files };
    renderPRFiles(true);
    return el("pv-files").innerHTML;
  }, () => FILES_UI.shown.add("a.txt")));
  PR_FILES = before;
  renderPRFiles(true);
  const commitsBefore = PR_COMMITS;
  PR_COMMITS = { commits: [], limit: 100 };
  console.log("commit budget", drawWords(files => {
    COMMIT_FILES.set("c1", { files });
    return commitDiffs({ sha: "c1", files: files.length }, null, new Map());
  }, () => COMMITS_UI.shown.add(commitKey("c1", "a.txt"))));
  PR_COMMITS = commitsBefore;
  // A commit made in the worktree while the tab shows: a poll says it is not in the diff.
  const pane = el("pv-files");
  const parts = { ".pvdiffs": document.createElement("div"), ".pvftop": document.createElement("div") };
  pane.querySelector = sel => parts[sel] || null;
  const notice = () => parts[".pvftop"].innerHTML.includes("differs from GitHub, so this diff may not match it");
  pr.local_head = pr.remote_head = { sha: "h1" };
  renderPRView();
  const quiet = !notice();
  const drawnDiffs = pane.innerHTML;
  pr.local_head = { sha: "h1local" };
  renderPRView();
  console.log("unpushed", quiet, notice(), pane.innerHTML === drawnDiffs);
  // A full redraw replaces both scrolling boxes, so their scroll has to be carried over.
  let boxes;
  const rebuild = () => {
    boxes = { ".pvdiffs": document.createElement("div"), ".pvtreelist": document.createElement("div") };
    // A folded card is 40px high and an open one 2000px, in a column that starts at 500px.
    let at = 500;
    const cards = PR_FILES.files.map(f => {
      const offsetHeight = FILES_UI.fold.has(f.path) ? 40 : 2000;
      at += offsetHeight;
      return { dataset: { file: f.path }, offsetTop: at - offsetHeight, offsetHeight };
    });
    Object.assign(boxes[".pvdiffs"], { offsetTop: 500, querySelectorAll: () => cards });
  };
  rebuild();
  pane.querySelector = sel => boxes[sel] || null;
  Object.defineProperty(pane, "innerHTML", { configurable: true, get: () => "", set: rebuild });
  boxes[".pvdiffs"].scrollTop = 30;
  boxes[".pvtreelist"].scrollTop = 70;
  renderPRFiles(true);
  console.log("scroll", boxes[".pvdiffs"].scrollTop, boxes[".pvtreelist"].scrollTop);
  // A folder click redraws the tree alone, so the diffs keep their scroll.
  const clickDir = path => pane.dispatchEvent({ type: "click", target: { closest: () => ({ dataset: { pvf: "dir", path } }) } });
  const diffsBox = boxes[".pvdiffs"];
  clickDir("docs");
  const shut = boxes[".pvtreelist"].innerHTML;
  clickDir("docs");
  // Under a filter every folder is open, so a click must not close one for later.
  FILES_UI.filter = "a";
  redrawTree(pane);
  clickDir("docs");
  const filtered = FILES_UI.closed.size === 0 && /data-path="docs"[^>]*disabled/.test(boxes[".pvtreelist"].innerHTML);
  FILES_UI.filter = "";
  redrawTree(pane);
  console.log("dirclick", !shut.includes("a.md"), boxes[".pvtreelist"].innerHTML.includes("a.md"), boxes[".pvdiffs"] === diffsBox, diffsBox.scrollTop, filtered);
  // src/x.rs starts at 40px, below the folded docs/a.md.
  const toggleFold = path => pane.dispatchEvent({ type: "click", target: { closest: () => ({ dataset: { pvf: "fold", path } }) } });
  const foldedFrom = async (scrollTop, fold) => {
    FILES_UI.fold = new Set(["docs/a.md", "img.png"]);
    renderPRFiles(true);
    boxes[".pvdiffs"].scrollTop = scrollTop;
    await fold();
    return boxes[".pvdiffs"].scrollTop;
  };
  console.log("folded", await foldedFrom(1900, () => toggleFold("src/x.rs")), await foldedFrom(1900, () => setFileViewed("src/x.rs", true)),
    await foldedFrom(10, () => toggleFold("src/x.rs")), await foldedFrom(2050, () => toggleFold("src/x.rs")));
  Object.defineProperty(pane, "innerHTML", { configurable: true, writable: true, value: "" });
  delete pane.querySelector;
  // A read that ends after the view closed still settles, so reopening it is not stuck.
  pr.head_sha = "h2";
  const reading = refreshPRFiles(pr);
  PRVIEW = null;
  await reading;
  console.log("closed", !!PR_FILES.loading, PR_FILES.files.length);
  // That read asked for h2 and GitHub answered h1, so a poll asks again only after a minute.
  const asks = urls.length;
  await refreshPRFiles(pr);
  const waited = urls.length === asks;
  FETCHED_AT -= 61;
  await refreshPRFiles(pr);
  const retried = urls.length === asks + 1;
  pr.head_sha = "h3";
  await refreshPRFiles(pr);
  console.log("ahead", waited, retried, urls.length === asks + 2);
  // Going back to a pull request shows its files at once, folded as when they were first read.
  const visit = async number => {
    PRVIEW = number;
    renderPRView();
    showPRTab("files");
    // A large diff has no `+` buttons to check until it is shown.
    FILES_UI.shown.add("src/x.rs");
    renderPRFiles(true);
    const now = [shows("src/x.rs"), shows('class="ghwait"'), outdated(), el("pv-count-files").textContent];
    await new Promise(done => setTimeout(done, 10));
    return now;
  };
  pr.head_sha = "h1";
  await visit("412");
  held = new Promise(done => { release = done; });
  viewedReply = down;
  const leaving = setFileViewed("src/x.rs", true);
  console.log("first visit", (await visit("409")).slice(0, 2).join());
  // GitHub refuses a tick after the reader left.
  release();
  await leaving;
  console.log("back again", (await visit("412")).join(), FILES_UI.fold.has("docs/a.md"), FILES_UI.fold.has("src/x.rs"));
  await visit("409");
  pr.head_sha = "h5";
  console.log("back after a push", (await visit("412")).join());
  pr.head_sha = "h1";
  for (let n = 0; n < 9; n++) holdFiles({ number: `x${n}`, files: [] });
  console.log("holds", FILES_HELD.size, FILES_HELD.has("412"), FILES_HELD.has("x8"));
  // A pull request the board has not read never shows the files of the one viewed before.
  PRVIEW = "999999";
  renderPRFiles(true);
  console.log("unknown", pane.innerHTML.includes("not in the board's current read"), pane.innerHTML.includes("docs/a.md"));
  STATE.panels.github.error = null;
  STATE.panels.github.data.loading = true;
  renderPRFiles(true);
  console.log("pending", /class="ghwait"/.test(pane.innerHTML), pane.innerHTML.includes("current read"));
  STATE.panels.github.error = "gh: not logged in";
  renderPRFiles(true);
  console.log("failed", /class="ghwait"/.test(pane.innerHTML), pane.innerHTML.includes("current read"));
  // Expanding a diff: its text is read once, at the first press.
  const whole = Array.from({ length: 53 }, (_, i) => `n${i + 1}`);
  const gapRows = "@@ -30,6 +30,7 @@ fn a() {\n n30\n n31\n n32\n+n33\n n34\n n35\n n36";
  let version = { blob: "b1", patch: gapRows }, textDown = true;
  const reads = [];
  fetch = async url => {
    if (url.startsWith("/api/pr-files")) return { ok: true, status: 200, json: async () => ({ ok: true, head: "h9", files: [
      { path: "src/gap.rs", status: "modified", additions: 1, deletions: 0, viewed: false, ...version }] }) };
    if (!url.startsWith("/api/pr-file?")) return { ok: false, status: 404, json: async () => ({}) };
    reads.push(url);
    const fails = textDown;
    await held;
    return fails ? { ok: false, status: 502, json: async () => ({ error: "GitHub did not send the file" }) }
      : { ok: true, status: 200, text: async () => `${whole.join("\n")}\n` };
  };
  STATE.panels.github.error = null;
  PRVIEW = "412";
  pr.head_sha = "h9";
  held = null;
  FILES_UI.mode = "unified";
  const settle = () => new Promise(done => setTimeout(done, 10));
  const press = (way, nth = 0) => {
    const at = [...pane.innerHTML.matchAll(/data-expand="(\w+)"[^>]*data-at="(\d+)"/g)].filter(m => m[1] === way)[nth][2];
    const button = { dataset: { expand: way, path: "src/gap.rs", at } };
    pane.dispatchEvent({ type: "click", target: { closest: sel => (sel.includes("data-expand") ? button : null) } });
  };
  const look = () => [(pane.innerHTML.match(/class="pvline"/g) || []).length, [...pane.innerHTML.matchAll(/data-expand="(\w+)"[^>]*>/g)].map(m => m[1] + (m[0].includes(" disabled") ? "-" : "")).join()].join(":");
  // The stand-in page keeps this pane for every pull request, each of which wired it once more.
  pane.listeners.click.splice(1);
  showPRTab("files");
  await settle();
  toasts.length = 0;
  press("up");
  await settle();
  console.log("text refused", look(), JSON.stringify(toasts));
  textDown = false;
  held = new Promise(done => { release = done; });
  press("up");
  const busy = look();
  press("up");
  press("down");
  release();
  await settle();
  console.log("text read", busy, look(), reads.length, reads[0]);
  console.log("no comment", (pane.innerHTML.match(/data-pvr="compose"/g) || []).length);
  await refreshPRFiles(pr, true);
  console.log("kept open", look());
  press("down");
  press("up");
  await settle();
  console.log("all open", look(), reads.length);
  version = { blob: "b2", patch: gapRows.replace("+n33", "+new") };
  await refreshPRFiles(pr, true);
  console.log("new version", look());
  // The reader opens another pull request while the text is read.
  textDown = true;
  held = new Promise(done => { release = done; });
  toasts.length = 0;
  press("up");
  PRVIEW = "409";
  resetFilesUI("409");
  release();
  await settle();
  console.log("left", toasts.length);
})();
JS
)
	expect "rows hunk:-/- ctx:3/3 del:4/- add:-/4 fn main() {" "a patch parses to rows with both line numbers, the no-newline marker dropped"
	expect "ways up@0 down@10 up@10 down@18 | 0" "hidden lines open up before the first hunk, both ways between two and down after the last, where their text can be read"
	expect "split ways true" "the split view offers the same"
	expect "first up up,down,up,down @@ -22,27 +22,28 @@ fn a() { @@ -87,7 +88,6 @@ fn b() { true" "one press opens 20 lines and the header counts them"
	expect "top open up,down,up,down @@ -2,47 +2,48 @@ fn a() { @@ -87,7 +88,6 @@ fn b() { true | down,up,down @@ -87,7 +88,6 @@ fn b() { true" "the header goes once nothing is hidden above it"
	expect "middle up all,down @@ -67,27 +68,26 @@ fn b() { true" "up between two hunks opens the lines next to the lower one, and 20 or fewer left get one button"
	expect "middle all down  true" "which opens the rest and joins the hunks"
	expect "tail   true 102 86" "down opens the rest of the file, each line once"
	expect "middle down up,all,down @@ -42,27 +42,28 @@ fn a() { @@ -87,7 +88,6 @@ fn b() { true" "down between two hunks opens the lines next to the upper one"
	expect "gaps 0: 1:all 20:all 21:down+up 40:down+up" "a gap of 20 lines or fewer has one button, and none has none"
	expect "ends none down none none" "no button follows the last hunk once its file is known to end there"
	expect "whole 0 0" "a new or deleted file has nothing to open"
	expect 'separator hunk,del,add a%0D|b%E2%80%A8c| 0' "only a newline ends a line, in a header too"
	expect "near big false true false" "opened lines never make a diff count as large"
	expect "demo true,true,true" "the demo's files hold the lines around their patches"
	expect 'text refused 7:up,down [["GitHub did not send the file",true]]' "a text that cannot be read says why, and the buttons stay"
	expect "text read 7:up-,down- 27:up,down 2 /api/pr-file?number=412&path=src%2Fgap.rs&blob=b1" "the next press reads it again, and presses meanwhile do nothing"
	expect "no comment 7" "an opened line takes no comment"
	expect "kept open 27:up,down" "a refresh keeps the opened lines"
	expect "all open 53: 2" "the text is read once for all of a file's hidden lines"
	expect "new version 7:up,down" "a new version of the file starts closed"
	expect "left 0" "a text that fails after the reader left says nothing"
	expect "pairs hunk|hunk a|c b|_ d|d" "the split view pairs removed lines with added ones"
	expect 'hl <span class="hl-kw">let</span> x = <span class="hl-str">&quot;&lt;b&gt;&quot;</span>; <span class="hl-com">// done</span>' \
		"a line is escaped, with its keywords, strings and comments coloured"
	expect 'hash x = <span class="hl-num">1</span>  <span class="hl-com"># note</span>' "a Python file's comments start with #"
	expect 'deref     *entry = <span class="hl-ty">Entry</span>::<span class="hl-kw">new</span>(now);' "a line opening with a dereference is code, not a comment"
	expect 'star <span class="hl-com"> * Returns the entry.</span> | <span class="hl-com"> */</span> | <span class="hl-com"> *</span>' \
		"the inner and closing lines of a block comment are comments"
	expect 'life <span class="hl-kw">fn</span> f&lt;&#39;a&gt;(x: &amp;&#39;a str) -&gt; char { <span class="hl-str">&#39;\&#39;&#39;</span> }' \
		"a Rust lifetime is code, and a char literal is still a string"
	expect 'quotes \&quot;foo&quot; | <span class="hl-str">&quot;a \&quot;b\&quot; c&quot;</span> d | &lt;p&gt;don&#39;t stop&lt;/p&gt;' \
		"an escaped quote outside a string and a lone apostrophe open none, and one inside a string does not end it"
	expect 'crlf ["<span class=\"hl-com\">// note\r</span>","<span class=\"hl-com\"># note\r</span>"]' "a comment ending in a carriage return is coloured"
	expect "words asgiref >= 3.[12.1] / asgiref >= 3.[14]" "changed words are marked whole, never single characters of them"
	expect "short [BOOST_CHECK(govman.GetOrphanVoteObjectHashes().empty()]); / [BOOST_CHECK_EQUAL(StoredOrphanCount(govman), 0U]);" \
		"an unchanged stretch of two characters or less between changes is marked too"
	expect 'kept [i2c_bus] = [of_get_child_by_name](dev[->of_node], "i2c"); / [fwnode] = [device_get_named_child_node](dev, "i2c");' \
		"a longer unchanged stretch between changes stays unmarked"
	expect "split sessions on macOS[ ]and [Windows] offer / sessions on macOS[, Windows, ]and [Linux] offer" \
		"the marks follow GitHub's choice between equally short diffs"
	expect "spaces [map_doc,       ]	/* tp_doc */ / [map_new__doc__,]	/* tp_doc */" "each space is a token of its own"
	expect "blocks a [x] / b [x] / a [y] / b [y] / c / d x / d y / e y" \
		"lines pair in order where a change removes as many lines as it adds, and nowhere else"
	expect "long [[2,1201]] [[2,1201]]" "a pair too long to diff is marked between its common start and end"
	expect "budget [one] keep [two] / [six] keep [ten] | [one keep two] / [six keep ten]" "after many unlike pairs a pair has its whole middle marked"
	expect "shared true [one keep two] / [six keep ten]" "patches marked together share that limit"
	expect 'marked <span class="hl-kw">let</span> x = <span class="hl-str">&quot;<span class="pvword">&lt;b&gt;</span>&quot;</span>; <span class="hl-com"><span class="pvword">// do</span>ne</span>' \
		"marked stretches sit escaped inside the syntax colours"
	expect 'mdmarked <span class="hl-kw"># use <span class="hl-str">`a<span class="pvword"> b`</span></span><span class="pvword"> h</span>ere</span>' \
		"a markdown line takes the marks too, split where they cross a colour"
	expect "longline true true" "a very long line is escaped and marked but not coloured"
	expect "order a/b/c.rs a/a.rs src/z.rs b.txt" "files list in GitHub's tree order, folders first"
	expect "cased foo/a foo/c Foo/b" "folders that differ only in case keep their files together"
	expect "tree 0:.github/workflows 1:ci.yml 0:android/app/src 1:ui 2:B.kt 1:A.kt 0:docs 1:a 2:x.md 1:b 2:y.md 0:top.txt" "folders that hold only one other folder share a row"
	expect "filtered 0:android/app/src/ui 1:B.kt" "folder rows join again for the files a filter leaves"
	expect "shut 0:android/app/src 0:docs 1:a 1:b 2:y.md 0:top.txt" "a closed folder hides what it holds, a joined row closes as one"
	expect "expanded android/app/src=false docs/a=false" "a folder row says whether it is open"
	expect "closedfiltered 0:docs/a 1:x.md" "a filter opens the closed folders, so no match is hidden"
	expect "reopened 0" "another pull request opens with every folder open"
	expect "big A large diff of 402 lines. Show it | A large diff. Show it | false" "a diff with many lines or very long ones waits for a click"
	expect 'changed Changed 200 KB → 158 KB | before,after | before,after | ' "a changed picture shows both versions one on the other, with a switch and the sizes"
	expect "address /api/pr-file?number=1&amp;path=a%2F%22%3Cb%3E%26%C3%A9.png&amp;blob=b2" "a file's name is escaped in its address"
	expect "sized Changed 100 × 50 → 2000 × 1120 · 200 KB → 158 KB width:min(100%, 1000px);aspect-ratio:2000/1120 false" "once loaded, a redraw keeps its room and says its size in pixels"
	expect "added New 5 B | after |  | " "a new picture shows alone"
	expect "deleted Deleted 5 B | before |  | " "so does a deleted one"
	expect "mode Mode changed 5 B | after |  | " "one whose contents did not change shows once"
	expect "moved Renamed 5 B | after |  | " "a renamed one too"
	expect "font Changed 108 KB → 111 KB |  |  | This file is binary, so it has no diff to show. Open it on GitHub ↗" "any other binary file gives its sizes and the link"
	expect "empty New 0 B |  |  | This file is empty. Open it on GitHub ↗" "an empty one says so"
	expect "huge New 52 MB |  |  | 52 MB is too large to show here. Open it on GitHub ↗" "one over the limit is not asked for"
	expect "long Changed 5 B → 7 B |  |  | This diff is too large to show here. Open it on GitHub ↗" "a text diff GitHub left out says why"
	expect "unknown  |  |  | GitHub shows no diff for this file. It is binary or too large. Open it on GitHub ↗" "a file whose versions are unknown keeps the plain note"
	expect "svg Changed 6 B → 11 B | before,after | look,code,before,after | " "an SVG opens as a picture"
	expect "code  look,code true true" "and switches to its code and line counts"
	expect "lfs  |  |  | Renamed without changes. Open it on GitHub ↗" "a renamed picture in Git LFS says only that"
	expect "folded picture true true" "a folded card loads no picture"
	expect "pair Changed 5 B → 7 B | before,after |  | Before After" "the split view puts them next to each other"
	expect "in tree true true" "the tree says changed, and keeps an SVG's line counts"
	expect "flipped true,false true,false true" "the switch shows the other version without a redraw, and a redraw keeps it"
	expect 'loaded 1220 1220 {"w":800,"h":600} width:min(100%, 747px);aspect-ratio:800/600' "a picture that loads above the reader leaves their place alone"
	expect "reset 0 0" "another pull request starts with every new version"
	expect "tips a a/&lt;b&gt;/&quot;c&quot; a/d" "a folder row's tooltip is its full path, escaped"
	expect "read docs/a.md src/x.rs img.png docs/a.md 3" "a viewed file opens folded, one with a large diff does not, and the tab counts the files"
	expect "drawn true true true 1" "the tab shows the viewed count, folds the viewed file, offers the large diff and says when GitHub has no diff"
	expect "fresh true true true" "opening the tab reads the ticks again, so one made on github.com shows and folds"
	expect 'refused {"pr":"412","path":"docs/a.md","viewed":false} true true [["GitHub did not mark docs/a.md viewed: gh is down",true]]' \
		"an untick GitHub refuses goes back, and says why"
	expect "ticked true true" "a tick GitHub takes folds the file"
	expect "raced false false" "a tick made during a read survives the older answer"
	expect "undone true true" "a refused tick goes back on the files a read replaced meanwhile"
	expect "posting false false" "a tick still being posted survives a read that starts meanwhile"
	expect "settled true" "a read that starts after the tick settled shows GitHub's state"
	expect "cleared false false" "a file whose tick GitHub cleared opens again"
	expect "down true true h1 false" "a read that fails keeps the diff already on screen and says why"
	expect "moved true,false,true,false,true true,false,false,true,true h1" "a push keeps the old diff without its review controls, also when the new files cannot be read"
	expect "retried true,false,true,false,true" "and while they are read once more"
	expect "behind true,false,false,false,true" "and when GitHub still answers the old head"
	expect "undone push true false" "a push that is undone gives the controls back"
	expect "undone after a failure true,false,false,false,false" "a push undone after a failed read gives the controls back at once"
expect "one read 1" "details that arrive during the first read do not start another"
expect "first visit false,true" "a pull request opened for the first time waits for its files"
expect "back again true,false,false,3 true false" "going back to one shows its files at once, folded as at first, without a tick GitHub refused"
expect "back after a push true,false,true,3" "and marks them out of date after a push"
expect "holds 5 false true" "only the files of the last few are held"
expect "again true false" "the controls are back once the new files are read"
	expect "base behind false true false" "a moved base keeps the diff marked until GitHub answers the new one"
expect "back false false" "the next good read drops the error and keeps a viewed file the reader unfolded open"
	expect "twice 1,2,false 1,2,false 1,2,true" "two quick ticks of a file are posted one by one, and a refusal goes back to what GitHub last accepted"
	expect "kept true" "the files are not read again while the head stays"
	expect "files budget 4 one,two,six,ten | 284 one,two,six,ten | 282 one keep two,six keep ten" \
		"a large diff spends no word budget until it is shown, and files drawn together share one"
	expect "commit budget 4 one,two,six,ten | 284 one,two,six,ten | 282 one keep two,six keep ten" "and so do a commit's files"
	expect "unpushed true true true" "a poll adds the unpushed commit's notice without redrawing the diffs"
	expect "scroll 30 70" "a full redraw keeps the scroll of the diffs and of the tree"
	expect "dirclick true true true 30 true" "a folder click closes and opens it, leaves the diffs and their scroll alone, and does nothing under a filter"
	expect "folded 40 40 10 2050" "folding a file while scrolled inside it goes to its header, and any other fold keeps the scroll"
	expect "closed false 3" "a read that ends after the view closed still settles"
	expect "ahead true true true" "files GitHub answered for another head are read again after a minute, or at once when the board's head moves"
	expect "unknown true false" "a pull request outside the board's read says so instead of showing another one's files"
	expect "pending true false" "before the board has read its pull requests, one it lacks is still awaited"
	expect "failed false true" "but no longer once that read has failed"
fi

section "the file tree's layout"

# An auto-sized column grows to the longest file name and scrolls the line counts out of sight.
if grep -E '^\.pvtreelist \{' "$PAGE_SRC" | contains -F 'grid-template-columns: minmax(0, 1fr);'; then
    pass "a long file name is cut short instead of widening the tree"
else
    fail "the file tree's column grows with its longest file name"
fi

section "the diff's own classes"

# An unscoped rule for one of these, written for another tab, restyles the diff too.
STRAY=$(grep -nE '(^|,) *\.(pvline|pvhunk|pvtrow|pvn|pvc|lhalf|add|del|ctx|split|unified)([.:][^ ,{]*)?( *[,{]|$)' "$PKG/web/board.css")
if [ -z "$STRAY" ]; then
    pass "no unscoped rule restyles the diff's rows or cells"
else
    fail "unscoped rules on the diff's classes: $(echo "$STRAY" | head -4 | cut -c1-60 | tr '\n' ' ')"
fi

# The desktop app and Safari only know the prefixed property.
BARE=$(grep -n 'user-select:' "$PKG/web/board.css" | grep -vE -- '-webkit-user-select: ([a-z]+); user-select: \1;')
if [ -z "$BARE" ]; then
    pass "what may not be selected is not in the desktop app either"
else
    fail "user-select without its -webkit- form: $(echo "$BARE" | head -4 | cut -c1-60 | tr '\n' ' ')"
fi

if grep -E '^\.pvmk \{.*pointer-events: none;' "$PAGE_SRC" | contains -F 'user-select: none;'; then
    pass "a line's + or - cannot be selected or start a drag"
else
    fail "the + and - beside code can be selected or catch a drag"
fi

if have node "the copied text cannot be built"; then
    OUT=$(page_js - 2>&1 <<'JS'
// A line as `selectedLine` gives it, selected in full unless told otherwise.
const line = (text, from = 0, to = text.length) => ({ text, from, to });
const tell = (name, ...lines) => console.log(name, JSON.stringify(diffText(lines)));
tell("lines", line("one"), line(""), line("  three"));
tell("code like a mark", line("+i;"), line("-x"), line(" y"));
tell("mid-line", line("one", 1), line("two", 0, 2));
tell("part", line("one two", 4));
tell("ends before code", line("one"), line("two", 0, 0));
tell("ends at a blank line", line("one"), line(""));
tell("only a blank line", line(""));
tell("starts at a blank line", line(""), line("two"));
tell("ends before a line between", line("one"), line("two", 0, 0), line("three", 0, 0), line("four"));
tell("starts after a line", line("one", 3), line("two"), line("three"));
const part = (from, to) => ({ startContainer: from, startOffset: 0, endContainer: to, endOffset: 1,
  cloneRange() { return { ...this }; }, setEnd(node, offset) { this.endContainer = node; this.endOffset = offset; } });
const [a, b, c, d] = ["a", "b", "c", "d"].map(name => ({ name, nodeType: 1 }));
const split = (anchorNode, anchorOffset) => {
  const parts = [part(a, b), part(c, d)];
  const { range, start } = selectedRange({ rangeCount: 2, getRangeAt: i => parts[i], anchorNode, anchorOffset });
  return `${range.startContainer.name}-${range.endContainer.name} from ${start.name}`;
};
console.log("split selection", split(c, 0), "and", split(b, 1));
const quote = { nodeType: 1, closest: s => (s === ".pvexcerpt" ? {} : null) }, note = { nodeType: 1, closest: () => null };
const thread = { nodeType: 1, closest: () => null, querySelectorAll: s => (s === ".pvexcerpt td.pvc" ? [quote] : []) };
const reached = (from, to, anchorNode, anchorOffset) => {
  const range = Object.assign(part(from, to), { commonAncestorContainer: thread, intersectsNode: () => true });
  return selectedCode({ rangeCount: 1, getRangeAt: () => range, anchorNode, anchorOffset }).length;
};
console.log("quoted lines into a comment", reached(quote, note, quote, 0), "and back", reached(quote, note, note, 1));
const touched = [a, b, c].map(({ name }) => ({ name, nodeType: 1, closest: s => (s === ".pvdiff" ? {} : null) }));
const table = { nodeType: 1, closest: () => null, querySelectorAll: () => touched };
const apart = [touched[0], touched[2]].map(cell => Object.assign(part(cell, cell),
  { commonAncestorContainer: table, intersectsNode: c => c === cell }));
console.log("lines apart", selectedCode({ rangeCount: 2, getRangeAt: i => apart[i], anchorNode: touched[2], anchorOffset: 0 }).map(c => c.name).join());
const fire = (type, ev = {}) => document.listeners[type].forEach(f => f(ev));
const sideAfter = (...events) => {
  fire("pointerdown", { button: 0, target: quote });
  for (const [type, ev] of events) fire(type, ev);
  return document.documentElement.dataset.diffSide || "all";
};
const all = ["selectstart"], selectsAfter = (...events) => sideAfter(...events, all);
const right = target => ["pointerdown", { button: 2, target }];
const up = ["pointerup"], stop = ["pointercancel"], shift = ["pointerdown", { button: 0, shiftKey: true }];
console.log("selection started by a press", selectsAfter(), "a shift press", selectsAfter(up, shift),
  "after a click", selectsAfter(up), "a cancelled press", selectsAfter(stop));
// Browsers fire no `selectstart` for a right click on text that cannot be selected.
console.log("right click outside code", sideAfter(up, right(note)), "on the clicked code", sideAfter(up, right(quote)),
  "on code after Select All", sideAfter(up, all, right(quote)));
const extras = [[".pvplus", "+"], [".pvmk", "+"]];
document.createRange = () => ({ setStart() {}, setEnd() {}, cloneContents() {
  const left = new Set(extras);
  return { querySelectorAll: s => extras.filter(([name]) => s.split(", ").includes(name)).map(e => ({ remove: () => left.delete(e) })),
    get textContent() { return [...left].map(([, text]) => text).join("") + "+one\n"; } };
} });
console.log("crlf", JSON.stringify(selectedLine({ childNodes: [], contains: () => false }, [{ intersectsNode: () => true }])));
const rows = parsePatch("@@ -1,2 +1,3 @@\n one\n-two\n+TWO\n+");
const cells = html => [...html.matchAll(/<td class=\x22pvc[^>]*>(?:<button[^]*?<\/button>)?(<span class=\x22pvmk\x22>[^]*?)<\/td>/g)].map(m => m[1].replace(/<[^>]*>/g, ""));
console.log("cells", JSON.stringify(cells(diffTable({ path: "a.txt", rows }, false, new Map()))));
const excerpt = pvExcerpt([{ kind: "ctx", text: "one" }, { kind: "add", text: "TWO" }, { kind: "add", text: "" }]);
console.log("excerpt", JSON.stringify(cells(excerpt)), "blank line held open", excerpt.includes("</span><br></td>"));
JS
)
    WANT='lines "one\n\n  three"
code like a mark "+i;\n-x\n y"
mid-line "ne\ntw"
part "two"
ends before code "one"
ends at a blank line "one"
only a blank line ""
starts at a blank line "\ntwo"
ends before a line between "one\nfour"
starts after a line "\ntwo\nthree"
split selection a-d from a and a-d from d
quoted lines into a comment 1 and back 0
lines apart a,c
selection started by a press quote a shift press quote after a click all a cancelled press all
right click outside code all on the clicked code quote on code after Select All all
crlf {"text":"+one","from":0,"to":4}
cells [" one","-two","+TWO","+"]
excerpt [" one","+TWO","+"] blank line held open true'
    if [ "$OUT" = "$WANT" ]; then
        pass "copied diff lines are their code alone"
    else
        fail "copied diff lines: $(diff <(echo "$WANT") <(echo "$OUT") | tr '\n' ' ')"
    fi
fi

# Its rule hides the version behind the one shown, so another element with the class vanishes.
LAYER=$(sed -nE 's/.*<div class="([a-z]+)\$\{one .*/\1/p' "$PKG/web/js/previews.js")
USERS=$(grep -lwE -- "${LAYER:-none}" "$PKG"/web/index.html "$PKG"/web/js/*.js | xargs -n1 basename | tr '\n' ' ')
if [ -n "$LAYER" ] && [ "$USERS" = "previews.js " ]; then
    pass "only the previews use the class that stacks a file's versions"
else
    fail "the class '$LAYER' that hides a file's other version is also used in: $USERS"
fi

finish
