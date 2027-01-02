#!/usr/bin/env bash
# Guard the status of pull request and issue mentions: one read answers many, a missing
# reference hides only itself, an outage is never cached, and the page draws what it gets.
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

expect() {
    if printf '%s\n' "$out" | contains -xF "$1"; then
        pass "$2"
    else
        fail "$2 (wanted '$1'): $out"
    fi
}

echo "== what is asked of GitHub =="

# A real `gh` on PATH, since the exit status of a partly failed read is the point.
BIN="$(mktemp -d)"
cat > "$BIN/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$GH_SAW"
echo asked >> "$GH_SAW.count"
cat "$GH_SAYS"
exit 1
SH
chmod +x "$BIN/gh"

out=$(PATH="$BIN:$PATH" GH_SAW="$BIN/saw" GH_SAYS="$BIN/says" PYTHONPATH="$BOARD" python3 - <<'PYSRC'
import json
import os
from pathlib import Path
from pullman.providers import github as gh

SAW, SAYS = Path(os.environ["GH_SAW"]), Path(os.environ["GH_SAYS"])
COUNT = Path(f"{SAW}.count")

class Cfg:
    repo = "acme/rocket"
    author = None

def says(data, errors=()):
    SAYS.write_text(json.dumps({"data": data, "errors": list(errors)}))

def pr(state, draft=False):
    return {"issueOrPullRequest": {"__typename": "PullRequest", "state": state, "isDraft": draft}}

def issue(state, reason=None):
    return {"issueOrPullRequest": {"__typename": "Issue", "state": state, "stateReason": reason}}

def asks():
    return len(COUNT.read_text().splitlines()) if COUNT.exists() else 0

for name, node, want in [
    ("open", pr("OPEN"), "open"), ("draft", pr("OPEN", True), "draft"),
    ("merged", pr("MERGED", True), "merged"), ("closed", pr("CLOSED", True), "closed"),
    ("issue", issue("OPEN", "REOPENED"), "issue_open"), ("done", issue("CLOSED", "COMPLETED"), "issue_completed"),
    ("no reason", issue("CLOSED"), "issue_completed"), ("not planned", issue("CLOSED", "NOT_PLANNED"), "issue_skipped"),
    ("duplicate", issue("CLOSED", "DUPLICATE"), "issue_skipped"),
]:
    got = gh.ref_state(node["issueOrPullRequest"])
    print("state", name, "right" if got == want else got)

g = gh.GitHubPRProvider(Cfg())
before = asks()
says({"q0": pr("MERGED"), "q1": {"issueOrPullRequest": None}, "q2": None, "q3": None},
     [{"type": "NOT_FOUND", "path": ["q1", "issueOrPullRequest"]}, {"type": "NOT_FOUND", "path": ["q2"]},
      {"type": "SOMETHING", "path": ["q3"]}])
wanted = ["Acme/a#1", "acme/b#2", "acme/c#3", "acme/d#4", "acme/a#1"]
print("partial", g.refs(wanted))
sent = SAW.read_text()
print("one read", asks() - before, "o0=acme" in sent, "r3=d" in sent, "number: 4)" in sent, "acme/" in sent)

before = asks()
says({"q0": pr("OPEN")})
print("again", g.refs(["ACME/d#4", "acme/a#1", "acme/b#2"]), asks() - before)
g._refs = {key: (at - gh.REFS_TTL_SECONDS, state) for key, (at, state) in g._refs.items()}
says({"q0": issue("OPEN"), "q1": pr("CLOSED")})
print("aged", g.refs(["acme/a#1", "acme/b#2", "acme/d#4"]), asks() - before)

for name, raw in [("limit", {"data": None, "errors": [{"type": "RATE_LIMITED"}]}),
                  ("login", {"message": "Bad credentials", "status": "401"}), ("list", [])]:
    g = gh.GitHubPRProvider(Cfg())
    SAYS.write_text(json.dumps(raw))
    print(name, g.refs(["acme/a#1"]), g._refs)
SAYS.write_text("")
print("silent", g.refs(["acme/a#1"]), g._refs)

def pull(number, **more):
    return {"issueOrPullRequest": {"__typename": "PullRequest", "number": number, "title": "t", "state": "MERGED",
            "isDraft": False, "createdAt": "1970-01-01T00:01:40Z", "headRefName": "feat/a", **more}}
says({"q0": pull(1), "q1": issue("OPEN"), "q2": None, "q3": None},
     [{"type": "NOT_FOUND", "path": ["q2"]}, {"type": "SOMETHING", "path": ["q3"]}])
before = asks()
print("pulls", g.pulls(["1", "2", "3", "4"]), asks() - before)
before = asks()
g.pulls([str(n) for n in range(1, gh.PULLS_BATCH + 2)])
print("batches", asks() - before, g.pulls([]), asks() - before)

done = {**issue("CLOSED")["issueOrPullRequest"], "title": "i", "createdAt": "1970-01-01T00:01:40Z"}
says({"q0": pull(1, body="Closes #2", mergedAt="1970-01-01T00:03:20Z"), "q1": {"issueOrPullRequest": done}, "q2": None, "q3": None},
     [{"type": "NOT_FOUND", "path": ["q2"]}, {"type": "SOMETHING", "path": ["q3"]}])
print("outcomes", {n: list(o.values()) or {} for n, o in g.outcomes(["1", "2", "3", "4"]).items()})

def check(name, conclusion, took=60, **more):
    return {"__typename": "CheckRun", "name": name, "status": "COMPLETED", "conclusion": conclusion,
            "startedAt": "2026-01-01T00:00:00Z", "completedAt": f"2026-01-01T00:{took // 60:02}:{took % 60:02}Z",
            "checkSuite": {"workflowRun": {"workflow": {"name": "ci"}}}, **more}

class CardCfg(Cfg):
    check_noise_seconds = 5.0
    required_checks = ("gate",)

CARD = {"__typename": "PullRequest", "state": "OPEN", "isDraft": False, "title": "feat: <b>",
        "bodyHTML": "<h2>Summary</h2><p>Says <code>a</code>.</p>", "createdAt": "2026-01-01T00:00:00Z",
        "closedAt": None, "mergedAt": None, "additions": 3, "deletions": 1,
        "headRefName": "feat/a", "baseRefName": "main", "isCrossRepository": False, "headRepositoryOwner": {"login": "Acme"},
        "author": {"__typename": "User", "login": "ann", "avatarUrl": "https://avatars.githubusercontent.com/u/1"},
        "repository": {"nameWithOwner": "Acme/Web"}, "labels": {"nodes": [{"name": "api"}]},
        "commits": {"nodes": [{"commit": {"statusCheckRollup": {"contexts": {"nodes": [
            check("unit", "SUCCESS"), check("lint", "FAILURE"), check("never started", "FAILURE", 2),
            {"__typename": "StatusContext", "context": "deploy", "state": "PENDING"}]}}}}]}}

def card(ref="acme/web#1", errors=(), **change):
    says({"q0": {"issueOrPullRequest": {**CARD, **change}}}, errors)
    return gh.GitHubPRProvider(CardCfg()).ref_card(ref)[ref]

got = card()
print("card", {k: got[k] for k in ("state", "repo", "title", "opening", "event", "at", "labels", "head", "base", "additions", "deletions")})
print("card asks", all(name in SAW.read_text() for name in ("headRefName", "baseRefName", "isCrossRepository", "headRepositoryOwner")))
print("card fork", card(isCrossRepository=True, headRepositoryOwner={"login": "ann"})["head"],
      "/", card(isCrossRepository=True, headRepositoryOwner=None)["head"])
print("card author", got["author"], got["bot"], got["avatars"])
bot = card(author={"__typename": "Bot", "login": "renovate", "avatarUrl": "https://evil.test/a.png"})
print("card bot", bot["author"], bot["bot"], bot["avatars"])
print("card checks", [(c["name"], c["workflow"], c["state"]) for c in got["check_list"]])
print("card own", [c["state"] for c in card("Acme/Rocket#1")["check_list"] if c["name"] == "gate"])
DAY = "2026-01-02T00:00:00Z"
print("card dates", [card(state="MERGED", mergedAt=DAY, closedAt=DAY)["event"], card(state="CLOSED", closedAt=DAY)["event"]],
      card(state="MERGED", mergedAt=DAY)["at"] - got["at"])
bare = card(bodyHTML=None, labels=None, commits={"nodes": [{"commit": {"statusCheckRollup": None}}]},
            errors=[{"type": "FORBIDDEN", "path": ["q0", "issueOrPullRequest", "commits"]}])
print("card bare", bare["opening"] == "", bare["labels"], bare["check_list"])
says({"q0": {"issueOrPullRequest": {"__typename": "Issue", "state": "CLOSED", "stateReason": "NOT_PLANNED", "title": "t",
      "createdAt": DAY, "closedAt": DAY, "comments": {"totalCount": 2}, "author": None}}})
got = gh.GitHubPRProvider(CardCfg()).ref_card("acme/web#2")["acme/web#2"]
print("card issue", got["state"], got["repo"], got["event"], got["comments"], "additions" in got, "head" in got, got["author"], got["avatars"])
says({"q0": None}, [{"type": "NOT_FOUND", "path": ["q0"]}])
print("card hidden", gh.GitHubPRProvider(CardCfg()).ref_card("acme/web#3"))
SAYS.write_text("")
print("card silent", gh.GitHubPRProvider(CardCfg()).ref_card("acme/web#3"))

g._refs = {f"a/b#{n}": (0.0, "open") for n in range(1, gh.REFS_HELD_MAX + 2)}
says({"q0": pr("OPEN")})
g.refs(["acme/a#1"])
print("bounded", len(g._refs))
PYSRC
)
for name in open draft merged closed issue "done" "no reason" "not planned" duplicate; do
    expect "state $name right" "GitHub's answer for '$name' becomes the status the page draws"
done
expect "partial {'Acme/a#1': 'merged', 'acme/b#2': None, 'acme/c#3': None, 'acme/a#1': 'merged'}" \
    "a missing number or repo hides only itself, and an unexplained one is left out"
expect "pulls {'1': {'number': 1, 'title': 't', 'state': 'MERGED', 'draft': False, 'created_ts': 100.0, 'branch': 'feat/a'}, '2': {}, '3': {}} 1" \
    "the pull requests a task card opened are read in one query, an issue and a missing one as empty, an unanswered one left out"
expect "outcomes {'1': ['merged', 't', 100.0, 200.0, 'Closes #2'], '2': ['issue_completed', 'i', 100.0, None, ''], '3': {}}" \
	"how a pull request and an issue stand, with one that is missing empty and one not answered left out"
expect "batches 2 {} 2" "a long list is split into queries of a hundred, and none asks nothing"
expect "one read 1 True True True False" "every reference goes into one query, its names as variables"
expect "again {'ACME/d#4': 'open', 'acme/a#1': 'merged', 'acme/b#2': None} 1" \
    "a held answer is not asked for again, whatever the case of its name"
expect "aged {'acme/a#1': 'merged', 'acme/b#2': 'issue_open', 'acme/d#4': 'closed'} 2" \
    "an old one is, except a merge"
for name in limit login list silent; do
    expect "$name {} {}" "no usable answer ($name) caches nothing"
done
expect "bounded 1" "the cache is emptied once it is full"
expect "card {'state': 'open', 'repo': 'Acme/Web', 'title': 'feat: <b>', 'opening': 'Says <code>a</code>.', 'event': 'opened', 'at': 1767225600.0, 'labels': ['api'], 'head': 'feat/a', 'base': 'main', 'additions': 3, 'deletions': 1}" \
    "a popup gets the title, the opening, the age, the size, the labels and the branches"
expect "card asks True" "GitHub is asked for the branches"
expect "card fork ann:feat/a / unknown fork:feat/a" "a fork's branch names its owner, or says the fork is gone"
expect "card author ann False {'ann': 'https://avatars.githubusercontent.com/u/1'}" "and who opened it, with their picture"
expect "card bot renovate True {}" "a bot is marked, and a picture off GitHub's hosts is dropped"
expect "card checks [('unit', 'ci', 'passed'), ('lint', 'ci', 'failed'), ('deploy', None, 'pending')]" \
    "and the checks, without one that failed too fast to be real"
expect "card own ['pending']" "a required check is missing only from the board's own repo"
expect "card dates ['merged', 'closed'] 86400.0" "the age is of the merge or the close once there is one"
expect "card bare True [] []" "a part GitHub withholds is left empty, and the rest still shows"
expect "card issue issue_skipped acme/web closed 2 False False ghost {}" "an issue has comments, no size and no branches, and a deleted author is ghost"
expect "card hidden {'acme/web#3': None}" "a hidden reference has no popup"
expect "card silent {}" "which is told apart from no answer"
rm -rf "$BIN"

echo
echo "== the route =="

out=$(PYTHONPATH="$BOARD" python3 - <<'PYSRC'
import types
from pullman import features, server

class Gh:
    def __init__(self, states):
        self.states, self.asked = states, []
    def refs(self, wanted):
        self.asked.append(wanted)
        return self.states
    ref_card = refs

def ask(gh, *refs, route=server.BoardHandler._refs):
    got = []
    h = types.SimpleNamespace(server=types.SimpleNamespace(board=types.SimpleNamespace(github=gh)))
    h._json = lambda status, body: got.append((int(status), body))
    h._error = lambda status, msg: got.append((int(status), msg))
    route(h, {"ref": list(refs)} if refs else {})
    return got[0]

gh = Gh({"a/b#1": None})
print("ok", *ask(gh, "a/b#1"), gh.asked)
print("none", ask(Gh({}))[0])
print("down", ask(Gh({}), "a/b#1")[0])
bad = ["a/b#1\n", "a/b#0", "a/b#01", "a/b", "#1", "a/b/c#1", "@f/b#1", "-a/b#1", "a/b c#1", 'a/b"#1', "a/b#١"]
print("bad", {ask(gh, "a/b#1", ref)[0] for ref in bad}, len(gh.asked))
print("many", ask(gh, *["a/b#1"] * 51)[0], len(gh.asked))
card = server.BoardHandler._ref_card
print("card", *ask(Gh({"a/b#1": {"title": "t"}}), "a/b#1", route=card), ask(gh, "a/b#1", route=card))
print("card down", ask(Gh({}), "a/b#1", route=card)[0], ask(None, "a/b#1", route=card)[0])
before = len(gh.asked)
print("card bad", {ask(gh, *refs, route=card)[0] for refs in [(), ("a/b#1", "a/b#2"), *((ref,) for ref in bad)]}, len(gh.asked) - before)
print("card feature", features.ROUTE_FEATURES["/api/ref"])
PYSRC
)
expect "ok 200 {'ok': True, 'states': {'a/b#1': None}} [['a/b#1']]" "a hidden reference is an answer"
expect "none 200" "asking for nothing is not an error"
expect "down 502" "GitHub not answering is an error"
expect "bad {400} 1" "a name that is not exactly owner/repo#number is refused before GitHub is asked"
expect "many 400 1" "so are more than one batch"
expect "card 200 {'ok': True, 'card': {'title': 't'}} (200, {'ok': True, 'card': None})" "the popup's route answers one reference, null when hidden"
expect "card down 502 502" "and says when GitHub did not answer"
expect "card bad {400} 0" "it takes exactly one well-formed name"
expect "card feature github" "and belongs to the github feature"

echo
echo "== the page =="

if ! command -v node >/dev/null 2>&1; then
    skip "node is not installed, so the page cannot be driven"
elif OUT=$(page_js "$FIXTURES/board-mentions-harness.js" 2>&1); then
    echo "$OUT" | grep '^  ok' | sed 's/^  ok/  ok /'
else
    fail "page: $(echo "$OUT" | grep -v '^  ok' | head -12 | tr '\n' ' ')"
fi

echo
echo "== a link to another repo =="

read -r -d '' OTHER_REPO_JS <<'JS'
setInterval = () => 0;
const GH = "https://github" + ".com";
STATE = { project: { repo: "mintkite/rocket" }, features: { github: true }, pulls: [{ number: 7 }] };
HOST_BOARDS = makeFixture(false).host_boards.concat({ name: "rocket-copy", repo: "mintkite/rocket", running: true });
let went = [];
const switchRepo = openRepo;
openRepo = (name, hash) => went.push(`${name} ${hash}`);
openPRView = number => went.push(`here pr=${number}`);
window.open = open = url => went.push(`browser ${url}`);
const click = document.listeners.click.find(fn => String(fn).includes("openMention"));
// Follows the link the page draws for `text`. "GitHub" is a click left to the browser.
function follow(text, state, keys = {}, agent = null) {
  went = [];
  REFS.clear();
  const html = agent ? agentAnswerRow({ id: "a", text }, AGENT_SPECS[agent], true) : mdInline(text);
  const attr = name => (new RegExp(` ${name}="([^"]*)"`).exec(html) || [])[1];
  if (state !== undefined) REFS.set(attr("data-ref"), { state, at: 0 });
  const a = { href: attr("href"), hash: "", dataset: { ref: attr("data-ref"), mention: attr("data-mention") }, getAttribute: attr };
  let kept = false;
  click({ button: 0, ...keys, preventDefault() { kept = true; }, stopPropagation() {},
    target: { closest: sel => (sel === "a[href]" || (sel === "a[data-ref]" && a.dataset.ref)
      || (sel === "a[data-mention]" && a.dataset.mention) ? a : null) } });
  return kept ? went.join() : `GitHub${went.join()}`;
}
const print = (url, ev) => { went = []; REFS.clear(); openTranscriptLink(url, ev); return went.join(); };
const url = path => `${GH}/oatandrye/shop/${path}`;
const task = "http://127.0.0.1:8702/#work=shop-work-abc123";
const link = href => `[Open the new task](${href})`;
if (HOSTED) {
  console.log("pr", follow("oatandrye/shop#3", "open"), follow("oatandrye/shop#3", "merged"));
  console.log("issue", follow("oatandrye/shop#3", "issue_open"), follow(url("pull/3"), "issue_completed"));
  console.log("url", follow(url("pull/3")), follow(url("pull/3/")), follow(`[the fix](${url("pull/3")})`));
  console.log("names", follow("Lumen-Labs/Rocket#4", "draft"));
  console.log("stopped", follow("tinker/sandbox#5", "open"));
  console.log("unknown", follow("oatandrye/shop#3"), follow("oatandrye/shop#3", null));
  console.log("no board", follow("mintkite/old-site#3", "open"), follow("mintkite/nowhere#3", "open"));
  console.log("part", ["#issuecomment-1", "#discussion_r1", "/files"].map(part => follow(url(`pull/3${part}`), "open")).join(" "));
  console.log("keys", [{ metaKey: true }, { ctrlKey: true }, { shiftKey: true }, { altKey: true }, { button: 1 }]
    .map(keys => follow("oatandrye/shop#3", "open", keys)).join(" "));
  console.log("own", follow("mintkite/rocket#7"), follow(`${GH}/mintkite/rocket/pull/70`), print(`${GH}/mintkite/rocket/pull/70`));
  console.log("printed", print(url("pull/3")), print(url("issues/3")));
  console.log("printed keys", [{}, { metaKey: true }, { ctrlKey: true }, { shiftKey: true }, { altKey: true },
    { button: 1 }, { button: 2 }]
    .map(keys => print(url("pull/3"), keys)).join(" "));
  console.log("printed out", print(url("pull/3/files")), print(`${GH}/mintkite/old-site/pull/3`), print("javascript:alert(1)") || "-");
  // Exercise the desktop switch too. A click that falls through launches the browser.
  (async () => {
    const settle = () => new Promise(resolve => setTimeout(resolve, 0));
    openRepo = switchRepo;
    window.__TAURI__ = { core: { invoke: async (command, args) => went.push(`${command} ${args.name} ${args.hash}`) } };
    let refused = false, lost = false;
    fetch = async (path, { method, body }) => {
      if (method === "POST") {
        went.push(`${path} ${body}`);
        if (lost && !JSON.parse(body).again) return { ok: false, json: async () => ({ error: "Start over?", retry: true }) };
        return { ok: !refused, json: async () => refused ? { error: "The session is restarting." } : { ok: true } };
      }
      const [, name, part] = /^\/b\/([^/]+)\/api\/(.+)$/.exec(path);
      const state = { todos: [{ id: "running", session: `${name}-work-abc123`, running: true },
        { id: "ended", session: `${name}-work-ended`, running: false },
        { id: "rejoining", session: `${name}-work-rejoining`, session_unknown: true }] };
      return { ok: true, headers: { get: () => null }, json: async () => part === "state" ? state : {} };
    };
    for (const agent of Object.keys(AGENT_SPECS)) {
      const before = follow(link(task), undefined, {}, agent);
      await settle();
      console.log(agent, before || "handled", went.join(" | "));
    }
    print(task.replace("127.0.0.1", "localhost"));
    await settle();
    console.log("transcript", went.join(" | "));
    print(task, { metaKey: true });
    await settle();
    console.log("transcript key", went.join(" | "));
    const app = window.__TAURI__;
    delete window.__TAURI__;
    console.log("transcript new tab", print(task, { metaKey: true }), print(task, { button: 1 }));
    HOST_BOARDS.find(b => b.name === "old-site").running = true;
    console.log("external", follow(link(task), undefined, { metaKey: true }), follow(link(task.replace("shop-", "unknown-"))),
      follow(link(task.replace("shop-", "old-site-"))), follow(link(task.replace("127.0.0.1", "example.test"))));
    window.__TAURI__ = app;
    const newer = task.replace("shop-work-abc123", "rocket-lumen-work-abc123");
    toast = msg => went.push(msg);
    const before = follow(link(newer));
    await settle();
    console.log("new task", before || "handled", went.join(" | "));
    follow(link(newer.replace("abc123", "gone")));
    await settle();
    console.log("gone", went.join());
    for (const what of ["rejoining", "ended", "refused"]) {
      refused = what === "refused";
      follow(link(newer.replace("abc123", refused ? "ended" : what)));
      await settle();
      console.log(what, went.join(" | "));
    }
    [refused, lost] = [false, true];
    const answers = { accepted: () => el("ask-ok").click(), declined: () => el("ask-cancel").click(),
      outdated: () => { cancelRepoSwitch(); el("ask-ok").click(); } };
    for (const [how, answer] of Object.entries(answers)) {
      follow(link(newer.replace("abc123", "ended")));
      await settle();
      const asks = !el("askdim").hidden && el("ask-text").textContent;
      answer();
      await settle();
      console.log("lost", how, asks, went.slice(1).join(" | ") || "-");
    }
    lost = false;
    follow(link(newer.replace("abc123", "ended")));
    cancelRepoSwitch();
    await settle();
    const dropped = went.length;
    follow(link(newer));
    cancelRepoSwitch();
    await settle();
    console.log("cancelled", dropped, went.length);
    follow(link(newer.replace("abc123", "ended")));
    location.hash = "#settings";
    await settle();
    console.log("moved", went.length);
    location.hash = "";
    document.hidden = window.__pullmanPrepareRepo = true;
    let ticket = 0;
    window.__TAURI__.core.invoke = async (command, { name, cancel, selection }) => {
      went.push(`${command} ${name || `cancel ${cancel}`} ${selection || "-"}`);
      return command === "select_repo" && name ? ++ticket : null;
    };
    follow(link(newer));
    await settle();
    console.log("minimized", went.join(" | "));
    follow(link(newer.replace("abc123", "gone")));
    await settle();
    console.log("minimized gone", went.join(" | "));
    document.hidden = false;
    document.listeners.visibilitychange.at(-1)();
    console.log("restored", went.at(-1));
    renderSettings = drawSysbar = () => {};
    const board = fetch;
    for (const [how, leave] of [["settings", () => openSettings()], ["popped", () => popOut("rocket-lumen")]]) {
      let answer;
      const answered = new Promise(resolve => { answer = resolve; });
      fetch = async (...args) => { await answered; return board(...args); };
      follow(link(newer.replace("abc123", "ended")));
      await new Promise(resolve => setTimeout(resolve, 200));
      const covered = !el("switching").hidden;
      leave();
      const uncovered = el("switching").hidden;
      answer();
      await settle();
      console.log("waiting", how, covered, uncovered, went.join(" | "));
      location.hash = "";
    }
    fetch = board;
    document.hidden = true;
    delete window.__TAURI__;
    openRepo = (name, hash) => went.push(`${name} ${hash}`);
    follow(link(newer));
    await settle();
    console.log("hidden", went.at(-1));
    document.hidden = false;
    fetch = async () => ({ ok: false });
    follow(link(newer.replace("abc123", "down")));
    await settle();
    console.log("down", went.join());
  })();
} else {
  console.log("standalone", follow(link(task)));
  console.log("alone", follow("oatandrye/shop#3", "open"), print(url("pull/3")));
}
JS
if ! command -v node >/dev/null 2>&1; then
    skip "node is not installed, so the page cannot be driven"
else
    out=$(printf '%s' "$OTHER_REPO_JS" | page_js - --search 'b/rocket/' 2>&1)
    OPENS='/b/shop/api/todo {"action":"start","id":"running"} | show_repo shop work=shop-work-abc123'
    for agent in codex claude antigravity; do
        expect "$agent handled $OPENS" "a task link from $agent opens in the other board, which starts it if its terminal has ended"
    done
    expect "transcript $OPENS" "a terminal link reaches the same task by localhost"
    expect "transcript key $OPENS" "a modified click on one still switches in the desktop app, which has no tabs"
    expect "transcript new tab browser http://127.0.0.1:8702/#work=shop-work-abc123 browser http://127.0.0.1:8702/#work=shop-work-abc123" "but goes to a new tab in a browser"
    expect "external GitHub GitHub GitHub GitHub" "a browser shortcut, unknown or hidden board and external host keep their links"
    expect 'new task handled /b/rocket-lumen/api/todo {"action":"start","id":"running"} | show_repo rocket-lumen work=rocket-lumen-work-abc123' "a task created before the next poll opens on its exact board"
    expect "rejoining show_repo rocket-lumen work=rocket-lumen-work-rejoining" "a task whose session is still rejoining opens without a start"
    expect "gone That task is not on this board." "a missing card never attaches an empty session"
    expect 'ended /b/rocket-lumen/api/todo {"action":"start","id":"ended"} | show_repo rocket-lumen work=rocket-lumen-work-ended' "an ended task resumes on its board before that opens"
    expect 'refused /b/rocket-lumen/api/todo {"action":"start","id":"ended"} | The session is restarting.' "a refused resume says why and stays here"
    expect 'lost accepted Start over? /b/rocket-lumen/api/todo {"action":"start","id":"ended","again":true} | show_repo rocket-lumen work=rocket-lumen-work-ended' "a task whose conversation is gone starts over after a question"
    expect "lost declined Start over? -" "a declined question starts nothing and stays here"
    expect "lost outdated Start over? -" "nor does an answer after the click was cancelled"
    expect "cancelled 0 0" "another choice cancels a pending task lookup, and an ended task is not started"
    expect "moved 0" "nor is one when another view opened during the lookup"
    expect 'minimized select_repo rocket-lumen - | /b/rocket-lumen/api/todo {"action":"start","id":"running"} | show_repo rocket-lumen 1' "a minimized desktop window finishes the switch with the number reserved at the click"
    expect "minimized gone select_repo rocket-lumen - | select_repo cancel rocket-lumen 2" "a failed lookup there gives its number back and shows no message yet"
    expect "restored That task is not on this board." "which appears once the window is visible again"
    expect "waiting settings true true select_repo rocket-lumen - | select_repo cancel rocket-lumen 3" "opening Settings during a slow lookup uncovers it at once, gives the number back and starts nothing"
    expect "waiting popped true true select_repo rocket-lumen - | pop_out rocket-lumen -" "so does popping out that repo, whose window then opens once"
    expect "hidden rocket-lumen work=rocket-lumen-work-abc123" "a hidden browser tab finishes the switch too"
    expect "down Could not check the tasks on rocket-lumen." "a failed read reports the problem in Pullman"
    WEB="https://github.com/oatandrye/shop"
    expect "pr shop pr=3 shop pr=3" "a pull request opens in its repo's board"
    expect "issue shop issue=3 shop issue=3" "so does an issue, whatever its address says"
    expect "url shop pr=3 shop pr=3 shop pr=3" "a pull request's address is enough without a status"
    expect "names rocket-lumen pr=4" "the board is found by its repo on GitHub, not by its name"
    expect "stopped sandbox pr=5" "a stopped board is opened too"
    expect "unknown GitHub GitHub" "a mention not known to be either goes to GitHub"
    expect "no board GitHub GitHub" "so does one of a repo hidden from the bar or without a board"
    expect "part GitHub GitHub GitHub" "and a link to a comment or a page under it"
    expect "keys GitHub GitHub GitHub GitHub GitHub" "and a click asking for a new tab"
    expect "own here pr=7 GitHub browser https://github.com/mintkite/rocket/pull/70" "this repo's own links never open its other board"
    expect "printed shop pr=3 shop issue=3" "a link in a terminal opens there as its address says"
    expect "printed keys shop pr=3 browser $WEB/pull/3 browser $WEB/pull/3 browser $WEB/pull/3 browser $WEB/pull/3 browser $WEB/pull/3 browser $WEB/pull/3" "a modifier key or another button on one goes to the browser"
    expect "printed out browser $WEB/pull/3/files browser https://github.com/mintkite/old-site/pull/3 -" "any other goes to the browser"
    out=$(printf '%s' "$OTHER_REPO_JS" | page_js - 2>&1)
    expect "standalone GitHub" "a standalone board leaves another board's task link alone"
    expect "alone GitHub browser $WEB/pull/3" "a board without the host leaves them all to GitHub"
fi

finish
