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
    if printf '%s\n' "$OUT" | grep -qxF -- "$1"; then pass "$2"; else fail "$2: wanted '$1' in: $OUT"; fi
}

echo "== what a card hands over =="
OUT=$(PYTHONPATH="$BOARD" python3 - 2>&1 <<'PY'
import json, os, pathlib, types, uuid
from pullman import agents, backlog, conversations, server, session_outputs, sessions, state, todos, work_stage, workflow
from pullman.actions import work
from pullman.actions.common import ActionError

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


note = lambda card: work.handover(card, "patchly")["note"]

fresh = todos.add("never started")["id"]
print("unstarted", work.handover(fresh, "patchly"))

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
print("google branch", "conversation" in said, "`feat/g`" in said,
      "has that branch and it is not the trunk here, continue on it" in said)

answers = []
asked = types.SimpleNamespace(
    server=types.SimpleNamespace(board=types.SimpleNamespace(cfg=types.SimpleNamespace(
        name="patchly", github=types.SimpleNamespace(trunk="develop", trunk_patterns=("release/*",))))),
    _json=lambda status, body: answers.append(body["note"]))
for branch in ("develop", "release/2", "feat/g"):
    server.BoardHandler._handover(asked, {"id": [started("trunk task", google, branch)]})
asked.server.board.cfg.github = None
server.BoardHandler._handover(asked, {"id": [started("trunk task", google, "main")]})
print("trunk", ["branch" in a for a in answers])

subject = f"work-{card}"
backlog.add(subject, "then the docs")
backlog.add(subject, "then the site")
backlog.set_held(subject, True)
given = work.handover(card, "patchly")
print("queue", given["queue"], given["held"])
try:
    work.handover("nope", "patchly")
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
print("made", [i["prompt"] for i in data["items"]], data["held"], session, todos.load()[0]["auto_title"], titles)
edited = todos.edit(made, "add more repos", False, None)
print("edited", edited["title"], edited["auto_title"])
replies = []
handler = types.SimpleNamespace(
    server=types.SimpleNamespace(drivers=None, board=types.SimpleNamespace(
        cfg=types.SimpleNamespace(repo_root=repo, work=types.SimpleNamespace(prefix=None)),
        forget_sessions=lambda: None)),
    _reply=lambda result, extra: replies.append(extra))
for extra in ({"queue": ["one", "two"]}, {}):
    server.BoardHandler._todo(handler, {"action": "add", "prompt": "p", "title": "P", **extra})
print("reply", [r["queued"] for r in replies])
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
todos.remove(card)
print("removed again", todos.recently_removed()[0]["moved_to"])
PY
)
expect "unstarted {'note': '', 'queue': [], 'held': False}" "a card never started hands over nothing but itself"
expect "claude True True True True" "a Claude card names its conversation, its branch and its saved files"
expect "deleted True False True" "a transcript deleted since it was last looked up is not named"
expect "codex True False False" "a Codex card names its rollout, and leaves out what it has not got"
expect "google bare ''" "a Gemini card has no conversation to read, so it says nothing"
expect "google branch False True True" "but still names its branch, to continue on unless it is the other repo's trunk"
expect "trunk [False, False, True, False]" "a card on the trunk or a trunk pattern names no branch to continue on"
expect "queue ['then the docs', 'then the site'] True" "the queued prompts come along in order, held as they were"
expect "unknown no saved prompt with that id" "a card that is gone is refused"
expect "made ['then the docs', 'then the site'] True None Add repos []" "the new card takes the queue and the title, and is not named again"
expect "edited Mine None" "a name typed for it stays when its prompt is edited"
expect "reply [2, 0]" "the reply says how many queued prompts it saved"
expect "shape refused 0" "a queue that is no list makes no card"
expect "blank refused 0" "nor does a blank prompt in it"
expect "long refused 0" "nor one too long"
expect "many refused 0" "nor more than a session holds"
expect "ended True" "removing the moved card ends its session"
expect "removed True pullman" "and the removed list says where it went"
expect "restored False ['then the docs', 'then the site']" "putting it back forgets that and keeps its queue"
expect "removed again None" "so a plain removal later does not claim a move"

echo
echo "== the page =="
PAGE_JS='
setInterval = () => 0;
FIXTURE_STATE = makeFixture(false);
STATE = FIXTURE_STATE;
STATE.worktrees = [{ branch: "feat/here" }, { branch: "release/2" }];
STATE.project.trunk_patterns = ["release/*"];
STATE.todos = [
  { id: "new", prompt: "do it", title: "", auto_title: "Do it", plain: false },
  { id: "run", prompt: "build it", title: "Mine", auto_title: "Build", plain: false, session: "rocket-work-run", running: true },
  { id: "own", prompt: "/review the cart", plain: true, session: "rocket-work-own" },
  { id: "rel", prompt: "ship it", plain: false, session: "rocket-work-rel" },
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
  rel: { branch: "release/2", prs: [], facts: {} },
  bare: { branch: "", prs: [], facts: { agent: "antigravity" } },
  lost: { branch: "", prs: [], facts: { gone: true } },
  prd: { branch: "x", prs: [{ number: 1, state: "open" }], facts: {} },
};
const sent = [];
sent.sheet = [];
// `fails` is keyed by action, or by action and board such as "remove@/".
let fails = {}, answers = {}, along = {};
fetch = async (url, opts) => {
  const body = opts.body ? JSON.parse(opts.body) : null, what = body ? body.action : "handover";
  const where = `${what}@${url.replace(/api.*/, "")}`, fail = fails[where] || fails[what];
  if (!/todo/.test(url)) return { ok: true, json: async () => ({}) };
  sent.push(where);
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
  const readAll = readRepo;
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
  el("todo-category").value = "c1";
  REPO_READS.delete(first);
  STATE.project.work_prefix = "";
  renderModels();
  console.log("restarting", COMPOSE_REPO === first, el("compose").hidden, /value="c1" selected/.test(el("todo-category").innerHTML),
    JSON.stringify(composePrompt("do it")));
  STATE.project.work_prefix = prefix;
  REPO_READS.set(first, read);
  await todoAction("close");
  console.log("closed", TODO_MOVING, TODO_EDITING, note());
  await todoAction("move", "run");
  console.log("running", note());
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
  await todoAction("move", "rel");
  console.log("release", note());
  await todoAction("move", "own");
  await todoAction("repo", "cursors");
  console.log("picked", COMPOSE_REPO, el("todo-cmd-name").textContent);
  STATE.project.work_prefix = "";
  for (const id of ["cmd", "new", "path"]) {
    await todoAction("move", id);
    console.log("unprefixed", el("todo-cmd-name").textContent, el("todo-prompt").value);
  }
  along = { note: "" };
  for (const id of ["raw", "dot", "bare"]) {
    await todoAction("move", id);
    console.log("unlisted", el("todo-cmd").hidden, el("todo-prompt").value);
    await go(id, "add");
    console.log("unlisted add", sent.last.add.prompt, sent.last.add.plain);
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
  await go("run", "addstart", { remove: "busy" });
  console.log("copied", sent.join(" "), said());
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
  await go("run", "addstart", { "remove@/": "restarting" });
  console.log("stayed", sent.join(" "), sent.last.remove.id, said(), el("todo-prompt").value);
  console.log("sheet stayed", sheet());
  await todoAction("close");
  await go("run", "addstart", { remove: "restarting" });
  console.log("both", sent.join(" "), said());
  console.log("sheet both", sheet());
  await go("run", "addstart", { remove: "gone" });
  console.log("sheet unanswered", sheet());
  await go("run", "addstart", { start: "no backend" });
  console.log("unstarted", sent.join(" "), said());
  console.log("sheet unstarted", sheet());
  await todoAction("move", "run");
  el("todo-prompt").value = "build the other thing";
  await todoAction("add");
  console.log("rewritten", sent.last.add.prompt.split("\n")[0], JSON.stringify([sent.last.add.title, sent.last.add.name]));

  const both = "- #12 One\n- #7 Two\nnot #123, `gh issue view 123` or a/b#12\n`gh issue view <number> --comments`, `Closes #<number>`";
  STATE.todos.push({ id: "one", prompt: issuePrompt([12], () => "Fix the cart"), issues: [12], plain: false },
    { id: "two", prompt: both, issues: [12, 7], plain: false }, { id: "none", prompt: both, issues: [], plain: false });
  for (const id of ["one", "two", "none"]) {
    await todoAction("move", id);
    console.log("issues", id, JSON.stringify(el("todo-prompt").value).replace(/`/g, "~"));
  }
  along = { queue: ["then comment on #12, not #123, and run gh issue close 12"] };
  await go("one", "add");
  console.log("issues sent", sent.last.add.prompt.includes("Closes mintkite/rocket#12"), JSON.stringify(sent.last.add.queue).replace(/`/g, "~"));
  along = { queue: ["gh issue view 12 -R a/b"] };
  await go("one", "add");
  console.log("issues elsewhere", JSON.stringify(sent.last.add.queue));
  STATE.todos.push({ id: "check", prompt: "- #12 One", plain: true },
    { id: "again", prompt: "- #12 One, then #15\n\nIssue and pull request numbers from `a/b` in this message, unless I say otherwise: #12.", plain: true },
    { id: "renamed", prompt: "#2 and #15\n\nIssue and pull request numbers from `a/shop-2` in this message, unless I say otherwise: #15.", plain: true },
    { id: "command", prompt: "/converge 42", plain: true });
  STATE.skills.claude.push({ name: "converge" });
  await todoAction("move", "command");
  console.log("bare number command", el("todo-cmd-name").textContent, el("todo-prompt").value);
  const notes = text => [...text.matchAll(/^Issue and pull request numbers from `(.+?)` .*: (.+)\.$/gm)].map(m => `${m[1]} ${m[2]}`).join(" + ") || "-";
  for (const [id, typed, queued] of [["check", "", "next"], ["new", "", "then do #15"], ["new", "", "gh pr view 15"],
    ["new", "", "address the review on PR 15"], ["new", "", "fix issue 15"], ["new", "", "gh pr merge --squash 15"],
    ["new", "", "pullman request converge --pr 15"], ["new", "", "gh pr merge --squash 15 --repo a/b"],
    ["new", "", "a/b#15, gh issue view 15 --repo a/b"], ["one", "", "gh issue close 12"],
    ["new", " like #15", "next"], ["check", " like #15", "next"], ["again", "", "then do #15"], ["new", "", "do #15, #7 and PR 15"],
    ["new", "", "/converge 15"], ["new", "", "$converge 15"], ["new", "", "gh pr merge --match-head-commit abc 15"],
    ["new", "", "--pr=15"], ["new", "", "fix issues 12 and 15"], ["new", "", "#12/#13"], ["new", "", "gh issue close 12 13"],
    ["new", "", "**#15** or **16**"], ["new", "", "_#15_"], ["new", "", "#14-#15"], ["new", "", "#14-15"], ["new", "", "#12/13"],
    ["new", "", "Closes:#15"], ["new", "", "|#15|#16|"], ["new", "", "PR-15"], ["new", "", "a/b#14-15"],
    ["new", "", "gh issue view 15 -R a/b"], ["new", "", "gh pr edit 15 -r org/team"],
    ...["review PRs 12/13", "address PRs 14-16", "PRs 12–13", "GH-15", "PR15 and issue_16", "PR#15, Closes#16", "15: do it", "(15). [16]", "pull/15", "fix/15-cart"].map(p => ["new", "", p]),
    ...["shop#15", "https://github.com/a/b/pull/15 or a/b/issues/16", "at 1e0f5d22 on python3 by 15%"].map(p => ["new", "", p]),
    ["renamed", "", "then #2 and #15"],
    ["new", "", "bump v1.2.3 to 1.3 by 2026-12-24 at 12:30"], ["command", "", "next"]]) {
    along = { note: "", queue: [queued] };
    await todoAction("move", id);
    el("todo-prompt").value += typed;
    await todoAction("add");
    console.log(`bare number ${id}${typed}, ${queued}:`, notes(sent.last.add.prompt), "|", notes(sent.last.add.queue[0]));
  }
  const began = Date.now();
  for (const run of ["a", "1", "a-", "a/"]) bareNumberNote(run.repeat(16000));
  console.log("bare number speed", Date.now() - began < 3000);
  along = {};
  await go("check", "add");
  console.log("bare number note", JSON.stringify(sent.last.add.prompt).replace(/`/g, "~"));

  sent.length = 0;
  await todoAction("move", "run");
  await Promise.all([todoAction("addstart"), todoAction("addstart")]);
  console.log("twice", sent.join(" "));

  STATE.trash = [{ id: "run", prompt: "p", session: "s", moved_to: "shop", removed_at: 1 }, { id: "new", prompt: "q", moved_to: "shop", removed_at: 1 }];
  renderTrash();
  console.log("trash", (el("trash-list").innerHTML.match(/moved to [\w-]+/g) || []).join());
  let asked = [];
  askConfirm = async text => { asked.push(text); return false; };
  sent.length = 0;
  await todoAction("unremove", "run");
  console.log("asked", asked.length, sent.join(" ") || "-");
  await todoAction("unremove", "new");
  console.log("unasked", asked.length, sent.join(" "));
})();
'
OUT=$(printf '%s' "$PAGE_JS" | page_js - --search '?fixture=1&hosted=1' 2>&1)
expect "no target false" "with no other repo running, a card has nowhere to move"
expect "offered true true false" "a card can move, started or not, until it has a pull request"
expect "sheet [shop] cursors rocket-lumen /create do it false -" "the sheet opens on another repo with its command and categories, and warns of nothing for an unstarted card"
expect 'restarting true false true {"prompt":"do it","plain":false}' "a repo that restarts stays picked with its category and its prefix, and the sheet stays open"
expect "closed null null -" "closing the sheet leaves nothing of the move behind"
expect "running This ends the running session. The new session is told to read the earlier conversation and carry on from there. Its branch and files stay where they are." \
    "a running card says its session ends and what the next one knows"
expect "running queue This ends the running session. The new session is told to read the earlier conversation and carry on from there. Its branch and files stay where they are. 2 queued prompts move along." \
    "it also counts the queued prompts that come along"
expect "saved queue 1 queued prompt moves along." "so does a card that was saved with a queue and never started"
expect "card queue 1 queued prompt,1 queued prompt -,- -,-" "a card that has not started shows its count as a row and in full"
expect "own /review the cart The new session is told to read the earlier conversation and carry on from there. The code on feat/here stays in mintkite/rocket, so shop would need it built again." \
    "a branch of this repo is said to stay, and the card keeps a command of its own"
expect "release The new session is told to read the earlier conversation and carry on from there. Its branch and files stay where they are." \
    "a branch that matches a trunk pattern is not one to build again"
expect "picked cursors /review" "a card keeps its command when another repo is picked"
expect "unprefixed /review the cart" "a card of a repo without a work prefix keeps its command too"
expect "unprefixed /create do it" "and one without a command takes the other repo's"
expect "unprefixed /create /etc/hosts is wrong" "a path at its start is no command"
expect "unlisted true /deploy the cart" "a command the board never listed gets no prefix in front"
expect "unlisted add /deploy the cart true" "and the new card runs it as written"
expect "unlisted true /speckit.specify the cart" "nor does one with a dot in its name"
expect "unlisted add /speckit.specify the cart true" "which runs as written too"
expect "unlisted true just look" "nor does a plain card without a command"
expect "unlisted add just look true" "which stays plain"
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
expect "sheet stayed open:Moving… open:Moving… open:Moving… open:Moving… open" "it stays open for another try when the old card can't be removed"
expect "sheet both open:Moving… open:Moving… open:Moving… open:Moving… shut" "but closes when the new card can't be taken back either"
expect "sheet unanswered open:Moving… open:Moving… open:Moving… shut" "or this board does not answer"
expect "sheet unstarted open:Moving… open:Moving… open:Moving… open:Moving… shut" "or the start is refused"
expect 'add {"prompt":"build it\n\nNOTE","plain":false,"model":null,"effort":null,"category":null,"action":"add","title":"Build","name":"Mine","queue":["next"],"held":true}' \
    "the new card gets the prompt with the note, both titles and the queue"
expect 'remove {"action":"remove","id":"run","end":true,"moved_to":"shop"} start n1' "the old card ends its session and says where it went"
expect "refused handover@/ add@/b/shop/ Not moved, shop: that board is paused false build it false" "a board that refuses leaves the old card alone and the sheet open"
expect "silent handover@/ add@/b/shop/ shop did not answer, so the task stays here. Look there before you move it again false" "so does one that does not answer"
expect "dropped handover@/ add@/b/shop/ remove@/b/shop/ n1 Not moved: shop has to be restarted before it can take the card false build it" \
    "a board that drops the queue gives the new card back, and the old one stays"
expect "copied handover@/ add@/b/shop/ remove@/b/shop/ Not moved: shop has to be restarted before it can take the card. A copy of the card is still in shop" \
    "and a copy it keeps is named"
expect "unnamed handover@/ add@/b/shop/ remove@/b/shop/ Mine n1 Not moved: shop has to be restarted before it can take the card" \
    "a board that drops only the typed name gives the new card back too"
expect "unreadable handover@/ Not moved: unreadable" "nothing is made when the old card can't hand over"
expect "stayed handover@/ add@/b/shop/ remove@/ remove@/b/shop/ n1 Not moved: restarting build it" "a card that can't be removed takes the new one back"
expect "both handover@/ add@/b/shop/ remove@/ remove@/b/shop/ Not moved: restarting. A copy of the card is still in shop" "and a new card that stays is named and not started"
expect "unstarted handover@/ add@/b/shop/ remove@/ start@/b/shop/ Moved to shop, but not started: no backend" "a start that is refused says the card did move"
expect 'rewritten build the other thing [null,"Mine"]' "a prompt rewritten in the sheet drops the automatic title and keeps the typed name"
expect 'issues one "Work on issue mintkite/rocket#12: Fix the cart\n\nRead it with its comments first (~gh issue view 12 --repo mintkite/rocket --comments~). The pull request that resolves it says ~Closes mintkite/rocket#12~."' \
    "a card made from an issue names it in full in the sheet"
expect 'issues two "- mintkite/rocket#12 One\n- mintkite/rocket#7 Two\nnot #123, ~gh issue view 123~ or a/b#12\n~gh issue view <number> --repo mintkite/rocket --comments~, ~Closes mintkite/rocket#<number>~"' \
    "so does one made from several, and other numbers stay as they are"
expect 'issues none "- #12 One\n- #7 Two\nnot #123, ~gh issue view 123~ or a/b#12\n~gh issue view <number> --comments~, ~Closes #<number>~"' \
    "a card made from no issue keeps its text"
expect 'issues sent true ["then comment on mintkite/rocket#12, not #123, and run gh issue close 12 --repo mintkite/rocket\n\nIssue and pull request numbers from ~mintkite/rocket~ in this message, unless I say otherwise: #123."]' \
    "and the new card gets the full name, in its queued prompts and any command on the issue too"
expect 'issues elsewhere ["gh issue view 12 -R a/b"]' "but a command that names another repo stays as it is"
expect "bare number check, next: mintkite/rocket #12 | -" "a card with a bare number is told which repo it belongs to, also one that never started"
expect "bare number new, then do #15: - | mintkite/rocket #15" "a queued prompt with one is told so itself, not in the card's prompt"
expect "bare number new, gh pr view 15: - | mintkite/rocket #15" "also with one in a command"
expect "bare number new, address the review on PR 15: - | mintkite/rocket #15" "or without the hash"
expect "bare number new, fix issue 15: - | mintkite/rocket #15" "for an issue too"
expect "bare number new, gh pr merge --squash 15: - | mintkite/rocket #15" "or after a flag of the command"
expect "bare number new, pullman request converge --pr 15: - | mintkite/rocket #15" "or as the value of one"
expect "bare number new, gh pr merge --squash 15 --repo a/b: - | -" "but not in a command that names the repo"
expect "bare number new, a/b#15, gh issue view 15 --repo a/b: - | -" "numbers that name their repo need no such note"
expect "bare number one, gh issue close 12: - | -" "nor do the card's own issues once named in full"
expect "bare number new like #15, next: - | -" "nor does a number typed only in the sheet"
expect "bare number check like #15, next: mintkite/rocket #12 | -" "and the note for one the card had before does not name it"
expect "bare number again, then do #15: a/b #12 + mintkite/rocket #15 | mintkite/rocket #15" "a card moved again keeps its note, and a number added since is noted for the repo it leaves now"
expect "bare number new, do #15, #7 and PR 15: - | mintkite/rocket #15, #7" "several numbers are named once each"
expect "bare number new, /converge 15: - | mintkite/rocket #15" "a number passed to a skill is named"
expect "bare number new, \$converge 15: - | mintkite/rocket #15" "also in the way Codex calls one"
expect "bare number new, gh pr merge --match-head-commit abc 15: - | mintkite/rocket #15" "so is one after the value of a flag"
expect "bare number new, --pr=15: - | mintkite/rocket #15" "or joined to its flag"
expect "bare number new, fix issues 12 and 15: - | mintkite/rocket #12, #15" "every number of a list is named"
expect "bare number new, #12/#13: - | mintkite/rocket #12, #13" "also with a slash between them"
expect "bare number new, gh issue close 12 13: - | mintkite/rocket #12, #13" "or in one command"
expect "bare number new, **#15** or **16**: - | mintkite/rocket #15, #16" "or in bold"
expect "bare number new, _#15_: - | mintkite/rocket #15" "or in italics"
expect "bare number new, #14-#15: - | mintkite/rocket #14, #15" "both ends of a range are named"
expect "bare number new, #14-15: - | mintkite/rocket #14, #15" "also when only the first has a hash"
expect "bare number new, #12/13: - | mintkite/rocket #12, #13" "or with a slash between them"
expect "bare number new, Closes:#15: - | mintkite/rocket #15" "so is a number after a colon"
expect "bare number new, |#15|#16|: - | mintkite/rocket #15, #16" "or in a table"
expect "bare number new, PR-15: - | mintkite/rocket #15" "or joined to its word by a dash"
expect "bare number new, a/b#14-15: - | -" "but not a range that names its repo"
expect "bare number new, gh issue view 15 -R a/b: - | -" "nor one in a command that names its repo in short"
expect "bare number new, gh pr edit 15 -r org/team: - | mintkite/rocket #15" "while the flag for a reviewer names no repo"
expect "bare number new, review PRs 12/13: - | mintkite/rocket #12, #13" "a list without a hash is named in full"
expect "bare number new, address PRs 14-16: - | mintkite/rocket #14, #16" "and both ends of a range"
expect "bare number new, PRs 12–13: - | mintkite/rocket #12, #13" "also with a long dash"
expect "bare number new, GH-15: - | mintkite/rocket #15" "so is the short form GitHub links"
expect "bare number new, PR15 and issue_16: - | mintkite/rocket #15, #16" "a number joined to its word"
expect "bare number new, PR#15, Closes#16: - | mintkite/rocket #15, #16" "or to it by a hash"
expect "bare number new, 15: do it: - | mintkite/rocket #15" "one before a colon"
expect "bare number new, (15). [16]: - | mintkite/rocket #15, #16" "in brackets"
expect "bare number new, pull/15: - | mintkite/rocket #15" "at the end of a path"
expect "bare number new, fix/15-cart: - | mintkite/rocket #15" "or in the name of a branch"
expect "bare number new, shop#15: - | -" "but not one that names its repo without the owner"
expect "bare number new, https://github.com/a/b/pull/15 or a/b/issues/16: - | -" "nor one in a link to its repo"
expect "bare number new, at 1e0f5d22 on python3 by 15%: - | -" "nor a part of a commit, a word or a percentage"
expect "bare number renamed, then #2 and #15: a/shop-2 #15 + mintkite/rocket #2 | mintkite/rocket #2, #15" "a number in the name of an earlier repo is not taken for one its note lists"
expect "bare number new, bump v1.2.3 to 1.3 by 2026-12-24 at 12:30: - | -" "but no part of a version, a date or a time"
expect "bare number command /converge 42" "a card that runs a skill on a number opens with the skill split off"
expect "bare number command, next: mintkite/rocket #42 | -" "and its number is still named"
expect "bare number speed true" "a long run of one kind of character does not hold the page up"
expect 'bare number note "- #12 One\n\nNOTE\n\nIssue and pull request numbers from ~mintkite/rocket~ in this message, unless I say otherwise: #12."' \
    "the note goes after the one on the old session"
expect "twice handover@/ add@/b/shop/ remove@/ start@/b/shop/" "a second press while a move runs does nothing"
expect "trash moved to shop,moved to shop" "Recently deleted says where a card went"
expect "asked 1 -" "putting back one that had a session asks first"
expect "unasked 1 restore@/" "and one that never started does not"
OUT=$(printf '%s' "${PAGE_JS}" | page_js - --search '?fixture=1' 2>&1)
expect "alone false" "a board on its own offers no move"

finish
