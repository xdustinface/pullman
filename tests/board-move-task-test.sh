#!/usr/bin/env bash
# "Move to repo" on a task card: what the old card hands over, how the new one takes it, and the
# page that makes the new card before it removes the old one.
# Run standalone:
#
#   bash tests/board-move-task-test.sh
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

expect() {
    if grep -qxF -- "$1" <<<"$OUT"; then pass "$2"; else fail "$2: wanted '$1' in: $OUT"; fi
}

echo "== what a card hands over =="
OUT=$(PYTHONPATH="$BOARD" python3 - 2>&1 <<'PY'
import http.client, json, os, pathlib, threading, types, uuid
from pullman import agents, backlog, conversations, server, session_outputs, sessions, state, todos, work_stage, workflow
from pullman.actions import work
from pullman.actions.common import ActionError
from pullman.config import GitHubConfig

home = pathlib.Path(os.environ["HOME"])
root = home / "state"
state.adopt(root)
sessions.adopt("patchly")


def started(prompt, cid=None, branch=None, saved=False):
    card = todos.add(prompt)
    name = sessions.session_name(card["id"], "work")
    todos.mark_started(card["id"], name)
    if cid:
        workflow.set_claude_id(card["id"], "work", cid)
    if branch:
        stamp = work_stage.stamp_path(workflow.directory(), card["id"])
        stamp.parent.mkdir(parents=True, exist_ok=True)
        stamp.write_text(json.dumps({"phase": "implementing", "branch": branch}))
    if saved:
        (session_outputs.folder(name) / "plan.md").write_text("plan")
    return card["id"]


cfg = lambda github=None: types.SimpleNamespace(name="patchly", github=github)
note = lambda card, github=None: work.handover(card, cfg(github))["note"]

fresh = todos.add("never started")["id"]
print("unstarted", work.handover(fresh, cfg()))

claude = str(uuid.uuid4())
project = conversations.PROJECTS_DIR / "-src-patchly"
project.mkdir(parents=True)
(project / f"{claude}.jsonl").write_text("{}\n")
card = started("add repos", claude, "feat/add-repos", saved=True)
said = note(card)
print("claude", str(project / f"{claude}.jsonl") in said, "`feat/add-repos`" in said,
      str((root / "artifacts").resolve()) in said, said.startswith("This task was moved here from the patchly board"))

lost = str(uuid.uuid4())
(project / f"{lost}.jsonl").write_text("{}\n")
old = started("lost task", lost, "feat/lost")
before = "conversation" in note(old)
(project / f"{lost}.jsonl").unlink()
said = note(old)
print("deleted", before, "conversation" in said, "`feat/lost`" in said)

thread = str(uuid.uuid4())
day = agents._sessions_dir() / "2026" / "12" / "24"
day.mkdir(parents=True)
rollout = day / f"rollout-2026-12-24T01-00-00-{thread}.jsonl"
rollout.write_text("{}\n")
said = note(started("codex task", agents.CODEX_PREFIX + thread))
print("codex", str(rollout) in said, "branch" in said, "files it saved" in said)

google = agents.ANTIGRAVITY_PREFIX + str(uuid.uuid4())
print("google bare", repr(note(started("google task", google))))
said = note(started("google task", google, "feat/g"))
print("google branch", "conversation" in said, "`feat/g`" in said)

github = GitHubConfig(repo="a/b", trunk="develop", trunk_patterns=("release/*",))
print("trunk", ["branch" in note(started("trunk task", google, b), g)
                for b, g in (("develop", github), ("release/2", github), ("feat/g", github), ("main", None))])

subject = f"work-{card}"
backlog.add(subject, "then the docs")
backlog.add(subject, "then the site")
backlog.set_held(subject, True)
given = work.handover(card, cfg())
print("queue", given["queue"], given["held"])
try:
    work.handover("nope", cfg())
except ActionError as exc:
    print("unknown", exc)

print("== the new card")
repo = pathlib.Path(".")
titles = []
work.titles.request = lambda item: titles.append(item["id"])
work.categories.request = lambda item: None
res, session = work.todo_action(repo, {"action": "add", "prompt": "add repos", "title": "Add repos", "name": "Mine",
                                       "queue": given["queue"], "held": given["held"]})
made = res.command[0]
data = backlog.load(f"work-{made}")
print("made", [i["prompt"] for i in data["items"]], data["held"], session, todos.load()[0]["auto_title"], todos.load()[0]["title"], titles)
replies = []
handler = types.SimpleNamespace(
    server=types.SimpleNamespace(drivers=None, board=types.SimpleNamespace(
        cfg=types.SimpleNamespace(repo_root=repo, work=types.SimpleNamespace(prefix=None)),
        forget_sessions=lambda: None)),
    _reply=lambda result, extra: replies.append(extra))
for extra in ({"queue": ["one", "two"]}, {}):
    server.BoardHandler._todo(handler, {"action": "add", "prompt": "p", "title": "P", **extra})
print("reply", [r["queued"] for r in replies])

httpd = server.BoardServer(("127.0.0.1", 0), types.SimpleNamespace(
    cfg=types.SimpleNamespace(name="patchly", repo_root=repo, work=types.SimpleNamespace(prefix=None)),
    features={}, forget_sessions=lambda: None, forget_snapshot=lambda: None), "tok", False)
threading.Thread(target=httpd.serve_forever, daemon=True).start()


def post(route, body=b"", length=None):
    conn = http.client.HTTPConnection(*httpd.server_address, timeout=30)
    conn.request("POST", route, body, {"Content-Type": "application/json", server.TOKEN_HEADER: "tok",
                                       "Content-Length": str(length or len(body))})
    res = conn.getresponse()
    said = res.status, json.loads(res.read())
    conn.close()
    return said


longest = chr(0x10348) * todos.MAX_PROMPT
full = [longest] * backlog.MAX_ITEMS
body = json.dumps({"action": "add", "prompt": longest, "title": "Big", "queue": full}, ensure_ascii=False).encode()
status, said = post("/api/todo", body)
print("big", status, next(i for i in todos.load() if i["id"] == said.get("added"))["prompt"] == longest,
      [i["prompt"] for i in backlog.load(f"work-{said['added']}")["items"]] == full)
print("too big", post("/api/todo", length=server.MAX_CARD_BYTES + 1))
print("other route", post("/api/backlog", length=server.MAX_BODY_BYTES + 1))
httpd.shutdown()
httpd.server_close()

before = len(todos.load())
for why, queue in (("shape", "x"), ("blank", ["ok", " "]), ("long", ["x" * (todos.MAX_PROMPT + 1)]),
                   ("many", ["x"] * (backlog.MAX_ITEMS + 1))):
    try:
        work.todo_action(repo, {"action": "add", "prompt": "p", "queue": queue})
        print(why, "taken")
    except ActionError:
        print(why, "refused", len(todos.load()) - before)

print("== the old card")
work.park_sessions = lambda engine, match, drivers: print("ended", match(type("S", (), {"name": sessions.session_name(card, "work")}))) or []
work.todo_action(repo, {"action": "remove", "id": card, "end": True, "moved_to": "pullman"})
gone = todos.recently_removed()[0]
print("removed", gone["id"] == card, gone["moved_to"])
back = todos.restore(card)
print("restored", "moved_to" in back, [i["prompt"] for i in backlog.load(subject)["items"]])
PY
)
expect "unstarted {'note': '', 'queue': [], 'held': False}" "a card never started hands over nothing but itself"
expect "claude True True True True" "a Claude card names its conversation, its branch and its saved files"
expect "deleted True False True" "a transcript deleted since it was last looked up is not named"
expect "codex True False False" "a Codex card names its rollout, and leaves out what it has not got"
expect "google bare ''" "a Gemini card has no conversation to read, so it says nothing"
expect "google branch False True" "but still names its branch"
expect "trunk [False, False, True, False]" "a card on the trunk or a trunk pattern names no branch to continue on"
expect "queue ['then the docs', 'then the site'] True" "the queued prompts come along in order, held as they were"
expect "unknown no saved prompt with that id" "a card that is gone is refused"
expect "made ['then the docs', 'then the site'] True None Add repos Mine []" "the new card takes the queue and both titles, and is not named again"
expect "reply [2, 0]" "the reply says how many queued prompts it saved"
expect "big 200 True True" "the longest prompt with a full queue of them arrives in one request"
expect "too big (400, {'error': 'the request body is too large'})" "a card beyond that is refused"
expect "other route (400, {'error': 'the request body is too large'})" "and every other route keeps the small limit"
expect "shape refused 0" "a queue that is no list makes no card"
expect "blank refused 0" "nor does a blank prompt in it"
expect "long refused 0" "nor one too long"
expect "many refused 0" "nor more than a session holds"
expect "ended True" "removing the moved card ends its session"
expect "removed True pullman" "and the removed list says where it went"
expect "restored False ['then the docs', 'then the site']" "putting it back forgets that and keeps its queue"

echo
echo "== the page =="
PAGE_JS='
setInterval = () => 0;
FIXTURE_STATE = makeFixture(false);
STATE = FIXTURE_STATE;
STATE.worktrees = [{ branch: "feat/here" }];
STATE.todos = [
  { id: "new", prompt: "do it", title: "", auto_title: "Do it", plain: false },
  { id: "run", prompt: "build it", title: "Mine", auto_title: "Build", plain: false, session: "rocket-work-run", running: true },
  { id: "own", prompt: "/review the cart", plain: true, session: "rocket-work-own" },
  { id: "cmd", prompt: "/review the cart", plain: false },
  { id: "raw", prompt: "/deploy the cart", plain: false },
  { id: "dot", prompt: "/speckit.specify the cart", plain: false },
  { id: "path", prompt: "/etc/hosts is wrong", plain: false },
  { id: "bare", prompt: "just look", plain: true, session: "rocket-work-bare" },
  { id: "lost", prompt: "look again", plain: true, session: "rocket-work-lost" },
  { id: "pick", prompt: "tidy up", plain: false, model: "codex:gpt-6", effort: "high" },
  { id: "prd", prompt: "has a pr", plain: false, session: "rocket-work-prd" },
];
STATE.skills = { claude: [{ name: "review" }] };
WORK_CARDS = {
  run: { branch: "feat/there", prs: [], facts: {} },
  own: { branch: "feat/here", prs: [], facts: {} },
  bare: { branch: "", prs: [], facts: { agent: "antigravity" } },
  lost: { branch: "", prs: [], facts: { gone: true } },
  prd: { branch: "x", prs: [{ number: 1, state: "open" }], facts: {} },
};
const sent = [];
sent.sheet = [];
let fails = {}, answers = {}, along = {};
fetch = async (url, opts) => {
  const body = opts.body ? JSON.parse(opts.body) : null, what = body ? body.action : "handover";
  const fail = fails[what];
  if (!/todo/.test(url)) return { ok: true, json: async () => ({}) };
  sent.push(`${what}@${url.replace(/api.*/, "")}`);
  sent.sheet.push(`${el("compose").hidden ? "shut" : "open"}:${el("todo-start").textContent}`);
  if (body) sent.last = { ...sent.last, [what]: body };
  if (fail === "gone") throw new Error("gone");
  if (fail) return { ok: false, status: 409, json: async () => ({ error: fail }) };
  const said = { handover: { note: "NOTE", queue: ["next"], held: true, ...along }, add: { ok: true, added: "n1", queued: 1, ...answers },
    remove: { ok: true, removed: body && body.id }, start: { ok: true, session: "shop-work-n1" } }[what];
  return { ok: true, status: 200, json: async () => said };
};
poll = async () => {};
readBoards = async () => {};
const tabs = () => el("compose-repos").hidden ? "hidden"
  : [...el("compose-repos").innerHTML.matchAll(/data-id="([^"]+)" aria-selected="(\w+)"/g)].map(m => m[2] === "true" ? `[${m[1]}]` : m[1]).join(" ");
const offered = id => { WORK_MENU = id; return /Move to repo…/.test(workMenuHTML()); };
const said = () => el("toast-text").textContent;
const note = () => el("compose-note").hidden ? "-" : el("compose-note").textContent;
const sheet = () => `${sent.sheet.join(" ")} ${el("compose").hidden ? "shut" : "open"}`;
const go = async (id, kind, failing = {}) => {
  sent.length = 0; sent.last = {}; sent.sheet = []; fails = failing;
  await todoAction("move", id);
  await todoAction(kind);
  fails = {};
};
(async () => {
  startSysbar();
  if (!HOSTED) { console.log("alone", offered("new")); return; }
  REPO_READS.clear();
  console.log("no target", offered("new"));
  for (const b of FIXTURE_STATE.host_boards) if (b.running && b.name !== HOSTED.name) {
    HOST_BOARDS = FIXTURE_STATE.host_boards;
    REPO_READS.set(b.name, { tags: {}, workflow: {}, state: { project: { work_prefix: "/create" }, settings: { categories: [{ id: "c1", name: "Checkout" }] }, todos: [], pulls: [] } });
  }
  console.log("offered", offered("new"), offered("run"), offered("prd"));
  await todoAction("move", "new");
  console.log("sheet", tabs(), el("todo-cmd-name").textContent, el("todo-prompt").value, el("todo-category-chip").hidden, note());
  const first = COMPOSE_REPO, read = REPO_READS.get(first), prefix = STATE.project.work_prefix;
  REPO_READS.delete(first);
  renderModels();
  console.log("restarting", COMPOSE_REPO === first, el("compose").hidden);
  REPO_READS.set(first, read);
  await todoAction("close");
  console.log("closed", TODO_MOVING, TODO_EDITING, note());
  STATE.backlog_counts = { "work-run": 2, "work-new": 1 };
  await todoAction("move", "run");
  console.log("running queue", note());
  await todoAction("move", "new");
  console.log("saved queue", note());
  const drawn = id => { const t = STATE.todos.find(c => c.id === id); return [workRow(t), workCard(t)].map(h => (h.match(/\d+ queued prompts?/) || ["-"])[0]).join(); };
  console.log("card queue", drawn("new"), drawn("run"), drawn("cmd"));
  STATE.backlog_counts = {};
  await todoAction("move", "own");
  console.log("own", el("todo-cmd-name").textContent, el("todo-prompt").value, note());
  await todoAction("repo", "cursors");
  console.log("picked", COMPOSE_REPO, el("todo-cmd-name").textContent);
  STATE.project.work_prefix = "";
  along = { note: "" };
  for (const id of ["cmd", "new", "path", "raw", "dot", "bare"]) {
    await go(id, "add");
    console.log("unprefixed", sent.last.add.prompt, sent.last.add.plain);
  }
  along = {};
  STATE.project.work_prefix = prefix;
  const picks = () => `${COMPOSE_REPO} ${el("todo-model").value} ${el("todo-effort").value} ${/value="codex:gpt-6"[^>]*disabled/.test(el("todo-model").innerHTML)}`;
  REPO_READS.get("shop").state.settings.models = [{ id: "codex:gpt-6", label: "GPT-6" }];
  await todoAction("move", "pick");
  console.log("picks", picks());
  await todoAction("repo", "cursors");
  console.log("picks", picks());
  await todoAction("move", "new");
  console.log("no picks", JSON.stringify([el("todo-model").value, el("todo-effort").value]));
  await todoAction("close");
  await go("pick", "add");
  console.log("picks add", sent.last.add.model, sent.last.add.effort);
  await todoAction("move", "bare");
  console.log("bare", el("todo-cmd").hidden, note());
  await todoAction("move", "lost");
  console.log("lost", note());
  await todoAction("close");

  await go("new", "add");
  console.log("saved", sent.join(" "), said(), el("compose").hidden);
  await go("run", "addstart");
  console.log("started", sent.join(" "), said());
  console.log("sheet started", sheet());
  console.log("add", JSON.stringify(sent.last.add));
  console.log("remove", JSON.stringify(sent.last.remove), "start", sent.last.start.id);
  await go("run", "addstart", { add: "that board is paused" });
  console.log("refused", sent.join(" "), said(), el("compose").hidden, el("todo-prompt").value, el("todo-start").disabled);
  await todoAction("close");
  await go("run", "addstart", { add: "gone" });
  console.log("silent", sent.join(" "), said(), el("compose").hidden);
  await todoAction("close");
  answers = { queued: undefined };
  await go("run", "addstart");
  console.log("dropped", sent.join(" "), sent.last.remove.id, said(), el("compose").hidden, el("todo-prompt").value);
  await todoAction("close");
  along = { queue: [], held: false };
  await go("run", "addstart");
  console.log("unnamed", sent.join(" "), sent.last.add.name, sent.last.remove.id, said());
  await todoAction("close");
  along = {};
  answers = {};
  await go("run", "addstart", { handover: "unreadable" });
  console.log("unreadable", sent.join(" "), said());
  await todoAction("close");
  await go("run", "addstart", { remove: "restarting" });
  console.log("stayed", sent.join(" "), said(), el("compose").hidden);
  await go("run", "addstart", { start: "no backend" });
  console.log("unstarted", sent.join(" "), said(), el("compose").hidden);
  await todoAction("move", "run");
  el("todo-prompt").value = "build the other thing";
  await todoAction("add");
  console.log("rewritten", sent.last.add.prompt.split("\n")[0], JSON.stringify([sent.last.add.title, sent.last.add.name]));

  STATE.todos.push({ id: "check", prompt: "- #12 One", plain: true });
  const last = text => JSON.stringify(text.split("\n\n").slice(1).join(" / ")).replace(/`/g, "~");
  for (const [name, id, typed, queued] of [["plain", "new", "", "next"], ["both", "check", "", "fix PR-#15"],
    ["typed", "check", " like #15 in ~/drops/2026-12/a.png", "next"]]) {
    along = { note: "", queue: [queued] };
    await todoAction("move", id);
    el("todo-prompt").value += typed;
    await todoAction("add");
    console.log(`number ${name}:`, last(sent.last.add.prompt), last(sent.last.add.queue[0]));
  }
  STATE.todos.push({ id: "again", prompt: sent.last.add.prompt, plain: true });
  STATE.project.repo = "mintkite/shop";
  await go("again", "add");
  console.log("number again", sent.last.add.prompt.match(/without a repo/g).length);
  along = {};

  sent.length = 0;
  await todoAction("move", "run");
  await Promise.all([todoAction("addstart"), todoAction("addstart")]);
  console.log("twice", sent.join(" "));

  STATE.trash = [{ id: "run", prompt: "p", session: "s", moved_to: "shop", removed_at: 1 }, { id: "new", prompt: "q", moved_to: "shop", removed_at: 1 }];
  renderTrash();
  console.log("trash", (el("trash-list").innerHTML.match(/moved to [\w-]+/g) || []).join());
  STATE.trash = [{ id: "t1", title: "Fix the Login page", prompt: "the button jumps", issues: [41], removed_at: 3 },
    { pr: "604", title: "feat: add a login hint", kinds: [], removed_at: 2 }, { id: "t2", prompt: "draw the cart", moved_to: "shop", removed_at: 1 }];
  const typed = value => {
    const box = el("trash-q");
    box.value = value;
    document.listeners.input.forEach(fn => fn({ type: "input", target: box }));
  };
  const rows = () => `${(el("trash-list").innerHTML.match(/data-(?:id|pr-restore)="\w+"/g) || []).map(r => r.split("\"")[1]).join()}`
    + ` ${el("trash-count").textContent}`;
  for (const q of ["LOGIN", "login jumps", "#41", "604", "#604", "shop", " "]) { typed(q); console.log(`search [${q}]`, rows()); }
  typed("nowhere");
  console.log("search none", rows(), el("trash-list").innerHTML.includes("Nothing deleted matches that."), el("trashbtn").hidden);
  typed("cart");
  renderTrash();
  console.log("search redrawn", rows());
  let focused = 0;
  el("trash-q").focus = () => { focused++; };
  await todoAction("trash");
  console.log("search reopened", JSON.stringify(el("trash-q").value), rows(), focused);

  STATE.trash = [{ id: "run", prompt: "p", session: "s", moved_to: "shop", removed_at: 1 }, { id: "new", prompt: "q", moved_to: "shop", removed_at: 1 }];
  let asked = [];
  askConfirm = async text => { asked.push(text); return false; };
  sent.length = 0;
  await todoAction("unremove", "run");
  console.log("asked", asked.length, sent.join(" ") || "-");
  await todoAction("unremove", "new");
  console.log("unasked", asked.length, sent.join(" "));
  clearTimeout(toastTimer);
})();
'
OUT=$(printf '%s' "$PAGE_JS" | page_js - --search '?fixture=1&hosted=1' 2>&1)
expect "no target false" "with no other repo running, a card has nowhere to move"
expect "offered true true false" "a card can move, started or not, until it has a pull request"
expect "sheet [shop] cursors rocket-lumen /create do it false -" "the sheet opens on another repo with its command and categories, and warns of nothing for an unstarted card"
expect "restarting true false" "a repo that restarts stays picked, and the sheet stays open"
expect "closed null null -" "closing the sheet leaves nothing of the move behind"
expect "running queue This ends the running session. The new session is told to read the earlier conversation and carry on from there. Its branch and files stay where they are. 2 queued prompts move along." \
    "a running card says that its session ends, what the next one knows and how many queued prompts come along"
expect "saved queue 1 queued prompt moves along." "so does a card that was saved with a queue and never started"
expect "card queue 1 queued prompt,1 queued prompt -,- -,-" "a card that has not started shows its count as a row and in full"
expect "own /review the cart The new session is told to read the earlier conversation and carry on from there. The code on feat/here stays in mintkite/rocket, so shop would need it built again." \
    "a branch of this repo is said to stay, and the card keeps a command of its own"
expect "picked cursors /review" "a card keeps its command when another repo is picked"
expect "unprefixed /review the cart true" "a card of a repo without a work prefix keeps its command, so no prefix goes before it"
expect "unprefixed do it false" "one without a command takes the other repo's"
expect "unprefixed /etc/hosts is wrong false" "a path at its start is no command"
expect "unprefixed /deploy the cart true" "a command the board never listed is one"
expect "unprefixed /speckit.specify the cart true" "also with a dot in its name"
expect "unprefixed just look true" "and a plain card stays plain"
expect "picks shop codex:gpt-6 high false" "a card keeps the model and effort picked for it"
expect "picks cursors codex:gpt-6 high true" "also in a repo that does not list the model, which says it is not available"
expect 'no picks ["",""]' "a card without picks follows the defaults of the other repo"
expect "picks add codex:gpt-6 high" "and the new card gets the picks"
expect "bare true The new session starts without the earlier conversation, since a Gemini one can't be read. Its branch and files stay where they are." \
    "a Gemini card says its conversation does not come along, and one without a command gets none"
expect "lost The new session starts without the earlier conversation, since its file was not found. Its branch and files stay where they are." \
    "so does a card whose conversation was deleted"
expect "saved handover@/ add@/b/shop/ remove@/ Moved to shop true" "Save makes the card there, then removes the one here"
expect "started handover@/ add@/b/shop/ remove@/ start@/b/shop/ Moved to shop and started" "Start waits until the old session has ended"
expect "sheet started open:Moving… open:Moving… open:Moving… open:Moving… shut" "the sheet stays up and says so until the new session was started"
expect 'add {"prompt":"build it\n\nNOTE","plain":false,"model":null,"effort":null,"category":null,"action":"add","title":"Build","name":"Mine","queue":["next"],"held":true}' \
    "the new card gets the prompt with the note, both titles and the queue"
expect 'remove {"action":"remove","id":"run","end":true,"moved_to":"shop"} start n1' "the old card ends its session and says where it went"
expect "refused handover@/ add@/b/shop/ Not moved, shop: that board is paused false build it false" "a board that refuses leaves the old card alone and the sheet open"
expect "silent handover@/ add@/b/shop/ shop did not answer, so the task stays here. Look there before you move it again false" "so does one that does not answer"
expect "dropped handover@/ add@/b/shop/ remove@/b/shop/ n1 Not moved: shop has to be restarted before it can take the card false build it" \
    "a board that drops the queue gives the new card back, and the old one stays"
expect "unnamed handover@/ add@/b/shop/ remove@/b/shop/ Mine n1 Not moved: shop has to be restarted before it can take the card" \
    "a board that drops only the typed name gives the new card back too"
expect "unreadable handover@/ Not moved: unreadable" "nothing is made when the old card can't hand over"
expect "stayed handover@/ add@/b/shop/ remove@/ The task is in shop now, but its card here stayed: restarting true" "a card that can't be removed is not worked on twice"
expect "unstarted handover@/ add@/b/shop/ remove@/ start@/b/shop/ Moved to shop, but not started: no backend true" "a start that is refused says the card did move"
expect 'rewritten build the other thing [null,"Mine"]' "a prompt rewritten in the sheet drops the automatic title and keeps the typed name"
expect 'number plain: "" ""' "a prompt without a number gets no note"
expect 'number both: "An issue or pull request number without a repo in this message means one of ~mintkite/rocket~, unless I say otherwise." "An issue or pull request number without a repo in this message means one of ~mintkite/rocket~, unless I say otherwise."' "one with a number says which repo it belongs to, and so does a queued prompt"
expect 'number typed: "Apart from #15, an issue or pull request number without a repo in this message means one of ~mintkite/rocket~, unless I say otherwise." ""' "a number typed in the sheet can mean the other repo, but none in a file's path"
expect "number again 1" "a card moved again keeps the note of its first repo"
expect "twice handover@/ add@/b/shop/ remove@/ start@/b/shop/" "a second press while a move runs does nothing"
expect "trash moved to shop,moved to shop" "Recently deleted says where a card went"
expect "search [LOGIN] t1,604 2 of 3" "a search finds removed tasks and pull requests by name, in any case"
expect "search [login jumps] t1 1 of 3" "every word has to match, in the name or the prompt"
expect "search [#41] t1 1 of 3" "an issue number finds its task"
expect "search [604] 604 1 of 3" "a pull request is found by its number"
expect "search [#604] 604 1 of 3" "also with the # before it"
expect "search [shop] t2 1 of 3" "a moved task is found by the repo it went to"
expect "search [ ] t1,604,t2 3" "blanks alone hide nothing"
expect "search none  0 of 3 true false" "a search without a match says so, and the Deleted button stays"
expect "search redrawn t2 1 of 3" "a redraw keeps the search"
expect 'search reopened "" t1,604,t2 3 1' "opening the list again starts an empty search with the cursor in it"
expect "asked 1 -" "putting back one that had a session asks first"
expect "unasked 1 restore@/" "and one that never started does not"
OUT=$(printf '%s' "${PAGE_JS}" | page_js - --search '?fixture=1' 2>&1)
expect "alone false" "a board on its own offers no move"

finish
