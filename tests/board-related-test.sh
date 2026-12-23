#!/usr/bin/env bash
# Related work, PRs and files in the side panel and its folded rail.
set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

PYTHONPATH="$BOARD" python3 - "$(mktemp -d)" <<'PY'
import json, sys
from pathlib import Path
from pullman import artifacts, conversations, server, sessions, state, todos, workflow
from pullman.actions import claude
from pullman.actions.common import ActionError

root = Path(sys.argv[1])
state.adopt(root)
sessions.adopt("rocket")
path = root / 'test.jsonl'
cid = '12345678-1234-1234-1234-123456789abc'
conversations._TRANSCRIPTS[cid] = path
workflow.set_claude_id('412', 'review', cid)
drop = '/board/drops/123-aaaaaaaa/photo.png'
def record(role, text):
    return json.dumps(dict(type=role, message=dict(content=text))) + '\n'
path.write_text(record('user', drop) + record('assistant', '[Report](/tmp/a%20b.html)') +
                record('assistant', 'Changed /tmp/foo.py') +
                json.dumps(dict(type='tool_result', content='[ignored](/tmp/test.png)')) + '\n')
assert artifacts.read(cid) == [('/tmp/a b.html', 'assistant'), (drop, 'user')]
with path.open('a') as f:
    f.write(record('assistant', '[Build](/tmp/build.zip)').rstrip())
assert len(artifacts.read(cid)) == 2
with path.open('a') as f:
    f.write('\n')
assert artifacts.read(cid)[0] == ('/tmp/build.zip', 'assistant')
class Handler:
    def _json(self, status, body):
        assert status == 200
        self.body = body
h = Handler()
server.BoardHandler._artifacts(h, {'pr':['412']})
assert h.body['files'][0]['pr'] == '412'
assert h.body['files'][0]['path'] == '/tmp/build.zip'
server.BoardHandler._artifacts(h, {'pr':['999']})
assert not h.body['files']
todos.save([dict(id='abcd', prompt='hello', session='rocket-work-abcd')])
workflow.set_claude_id('abcd', 'work', cid)
workflow.set_claude_id('missing', 'work', cid)
server.BoardHandler._artifacts(h, {'work':['abcd', 'missing']})
assert [f['work'] for f in h.body['files']] == ['abcd'] * 3
try:
    server.BoardHandler._artifacts(h, {'pr':['../other']})
except ActionError:
    pass
else:
    raise AssertionError('invalid PR number')
# A folder belongs to a board session, including before a transcript is available.
folder = root.resolve() / 'artifacts' / 'rocket-work-abcd'
brief = claude._brief('work', 'abcd')
assert str(folder) in brief.read_text() and folder.is_dir()
(folder / 'Android').mkdir()
build = folder / 'Android' / 'build.aab'
build.write_bytes(b'build')
(folder / 'private').symlink_to(root, target_is_directory=True)
(folder / 'other.zip').symlink_to(path)
(folder / '.hidden').touch()
(folder / 'two\nlines.txt').touch()
shot = folder / 'Screenshot 9.41.00\u202fAM.png'
shot.touch()
nested = folder / 'Team\u3000\U0001f469\u200d\U0001f4bb' / 'report.pdf'
nested.parent.mkdir()
nested.touch()
(folder / 'Mac.app').mkdir()
(folder / 'Mac.app' / 'Contents').touch()
claude._brief('work', 'abcd')
other = claude._brief('review', '412')
assert 'rocket-pr-412-review' in other.read_text() and 'they mean #412.' in other.read_text()
pr_dir = folder.parent / 'rocket-pr-412-review'
(pr_dir / 'notes.md').touch()
server.BoardHandler._artifacts(h, {'work':['abcd', 'missing']})
saved = {f['path']: f for f in h.body['files'] if 'folder' in f}
assert set(saved) == {str(build), str(folder / 'Mac.app'), str(shot), str(nested)}, saved
assert saved[str(build)]['size'] == 5
server.BoardHandler._artifacts(h, {'pr':['412']})
assert [f['path'] for f in h.body['files'] if 'folder' in f] == [str(pr_dir / 'notes.md')]
# A merge or custom button session's folder is listed too, for its own pull request only.
expected = [str(pr_dir / 'notes.md')]
for number, kind in (('412', 'merge'), ('412', 'release'), ('413', 'release')):
    claude._brief(kind, number)
    installer = folder.parent / f'rocket-pr-{number}-{kind}' / 'app.deb'
    installer.touch()
    if number == '412':
        expected.append(str(installer))
# A task id can look like a pull request number.
claude._brief('work', '4120')
(folder.parent / 'rocket-work-4120' / 'task.md').touch()
server.BoardHandler._artifacts(h, {'pr':['412', '4120']})
assert [f['path'] for f in h.body['files'] if 'folder' in f] == expected
(pr_dir.parent / 'rocket-pr-999').symlink_to(folder, target_is_directory=True)
server.BoardHandler._artifacts(h, {'pr':['999']})
assert not h.body['files']
with path.open('a') as f:
    f.write(record('assistant', '[Mac](/tmp/build.dmg) [iOS](/tmp/app.ipa) [Android](/tmp/build.aab)'))
assert [p for p, _ in artifacts.read(cid)[:3]] == ['/tmp/build.aab', '/tmp/app.ipa', '/tmp/build.dmg']
shot, team = '/tmp/Shot 9.41\u202fAM.png', '/tmp/\U0001f469\u200d\U0001f4bb.pdf'
with path.open('a') as f:
    f.write(record('assistant', f'[Shot]({shot}) [Team]({team}) [Bad](/tmp/two%0Alines.txt)'))
assert [p for p, _ in artifacts.read(cid)[:3]] == [team, shot, '/tmp/build.aab']
codex = 'codex:' + cid
rollout = root / 'rollout.jsonl'
conversations._TRANSCRIPTS[codex] = rollout
def message(role, text):
    return dict(type='response_item', payload=dict(type='message',role=role,content=[dict(text=text)]))
rollout.write_text(''.join(json.dumps(obj)+'\n' for obj in [
    message('user', drop), message('assistant', '[chart](/tmp/chart.png)'),
    message('user', 'next'), message('assistant', '[stale](/tmp/stale.md)'),
    dict(type='event_msg',payload=dict(type='thread_rolled_back',num_turns=1))]))
assert artifacts.read(codex) == [('/tmp/chart.png','assistant'), (drop,'user')]
PY
pass "only shared files from the requested conversation appear, including new complete records and excluding rolled-back turns"

if have node "the related panel cannot be drawn"; then
    page_js - --search '?fixture=1' <<'JS'
const assert = require("node:assert/strict");
STATE = makeFixture(false);
takeWorkflow(STATE.workflow_api);
const card = STATE.todos.find(t => t.id === "3c4d5e6f7081");
PRVIEW = "work:" + card.session;
el("prview").hidden = false;
renderPRView();
const side = () => el("pv-related").innerHTML;
assert.match(side(), /data-mention="415"/);
assert.match(side(), /data-mention="371"/);
assert.match(side(), /Merged/);
assert.doesNotMatch(el("pv-meta").innerHTML, /no pull request/);
const togglePulls = () => el("pv-related").dispatchEvent({ type: "click", target: {
  closest: sel => sel === "[data-rel]" ? { dataset: { rel: "pulls" } } : null,
} });
const prs = WORK_CARDS[card.id].prs;
while (prs.length < 5) prs.push({ number: 500 + prs.length, state: "merged" });
renderPRView();
assert.doesNotMatch(side(), /Show all/);
while (prs.length < 26) prs.push({ number: 500 + prs.length, state: "merged" });
renderPRView();
assert.match(side(), /Pull requests \(26\)/);
assert.match(side(), /Show all 26/);
assert.match(side(), /#504/);
assert.doesNotMatch(side(), /#505/);
togglePulls();
prs.push({ number: 526, state: "merged" });
renderPRView();
assert.match(side(), /#526/);
assert.match(side(), /Show less/);
const terminal = el("prviewbody").innerHTML;
el("pv-fold").click();
assert.equal(el("pv-fold").getAttribute("aria-expanded"), "false");
assert.match(side(), /#415/);
assert.equal(el("prviewbody").innerHTML, terminal);
assert.match(side(), /#526/);
togglePulls();
assert.match(side(), /Show all 27/);
assert.doesNotMatch(side(), /#505/);
togglePulls();
PRVIEW = "415";
el("pv-device").options = [];
renderPRView();
PRVIEW = "work:" + card.session;
renderPRView();
assert.match(side(), /Show all 27/);
WORK_CARDS[card.id].prs = [];
WORK_FOLDED = {};
renderPRView();
assert(el("pv-related").hidden);
card.prompt = "/board/drops/123-aaaaaaaa/report.txt";
renderPRView();
assert(!el("pv-related").hidden);
assert.match(side(), /report.txt/);
PRVIEW = "415";
card.title = "<unsafe> session";
WORK_FOLDED[card.id] = ["415"];
el("pv-device").options = [];
renderPRView();
assert.match(side(), /data-todo="opensession"/);
assert.match(side(), /&lt;unsafe&gt;/);
assert.doesNotMatch(side(), /<unsafe>/);
showPRTab("checks");
assert.match(side(), /report.txt/);
el("pv-fold").click();
assert.match(side(), /aria-label="Tasks \(1\)"/);
PRVIEW = "work:" + sessionNames().ask;
renderPRView();
assert(el("pv-related").hidden && el("pv-fold").hidden);
JS
    pass "both views link back, refresh without remounting, fold, keep artifacts across tabs and skip board sessions"
    page_js - --search '?fixture=1' <<'JS'
const assert = require("node:assert/strict");
const sent = [];
agentCommand = c => sent.push(c);
loadBacklog = async () => "";
STATE = makeFixture(false);
for (const [, id] of FRONT_VIEWS) el(id).hidden = id !== "prview";
PRVIEW = "431";
const event = (seq, type, fields) => ({ seq, at: seq, session: "rocket-pr-431", type, ...fields });
mountAgentView(el("pv-term"), { session: "rocket-pr-431", agent: "claude", events: [
  event(1, "state", { state: "working" }),
  event(2, "turn.start", { turn: "t1" }),
  event(3, "approval.request", { request: "r1", turn: "t1", item: "c1", kind: "command", title: "git push", choices: ["accept", "decline"] }),
] });
const press = (key, extra = {}) => {
  let stopped = false;
  const ev = { key, code: `Key${key.toUpperCase()}`, target: document.body, ctrlKey: false, altKey: false, shiftKey: false,
    metaKey: false, preventDefault() {}, stopImmediatePropagation() { stopped = true; }, ...extra };
  for (const fn of document.listeners.keydown) {
    if (stopped) break;
    fn(ev);
  }
  return stopped;
};
const preview = el("pv-preview");
preview.close = () => { preview.open = false; };
preview.open = true;
assert(press("y"));
assert.equal(sent.length, 0);
assert(press("w", { metaKey: true }));
assert(!preview.open && !el("prview").hidden);
assert(!press("y"));
assert.deepEqual(sent.map(c => [c.command, c.request, c.decision].join()), ["approve,r1,accept"]);
JS
    pass "keys pressed over the artifact preview never answer the session behind it"
    page_js - --search '?fixture=1' <<'JS'
const assert = require("node:assert/strict");
STATE = makeFixture(false);
takeWorkflow(STATE.workflow_api);
const card = STATE.todos.find(t => t.id === "3c4d5e6f7081");
PRVIEW = "work:" + card.session;
renderRelated(true, card);
const folder = "/board/artifacts/" + card.session;
const path = folder + "/Android/app & test.aab";
RELATED.files = [
  { work: card.id, path, role: "assistant" },
  { work: card.id, folder, path, size: 1200 },
  { work: card.id, folder, path: folder + "/<mac>.dmg", size: 8000 },
];
drawRelated();
const side = () => el("pv-related").innerHTML;
const toggle = value => el("pv-related").dispatchEvent({ type: "click", target: {
  closest: sel => sel === "[data-folder]" ? { dataset: { folder: value } } : null,
} });
assert.match(side(), /Session files/);
assert.match(side(), /&lt;mac&gt;.dmg/);
assert.match(side(), /1 KB/);
assert.equal(side().split('data-file="' + folder + '/Android/app &amp; test.aab"').length, 2);
assert.doesNotMatch(side(), /Agent reply/);
toggle(folder + "/Android");
renderRelated(true, card);
assert.doesNotMatch(side(), /app &amp; test/);
assert.match(side(), /&lt;mac&gt;.dmg/);
toggle(folder);
assert.doesNotMatch(side(), /&lt;mac&gt;.dmg/);
toggle(folder);
assert.match(side(), /&lt;mac&gt;.dmg/);
card.title = "Release builds";
PRVIEW = "415";
renderRelated(false);
assert.deepEqual(RELATED.cards.map(t => t.id), [card.id]);
RELATED.files = [
  { work: card.id, folder, path, size: 1200 },
  { work: card.id, path: "/tmp/notes.md", role: "assistant" },
];
drawRelated();
assert.match(side(), /<span class="nm">Release builds<\/span>/);
assert.match(side(), /Release builds · Agent reply/);
assert.doesNotMatch(side(), /Session files/);
JS
    pass "saved files have collapsible folders, escaped names and sizes without duplicate links"
    page_js - <<'JS'
const assert = require("node:assert/strict");
(async () => {
  let finishFetch;
  fetchWithin = () => new Promise(resolve => { finishFetch = resolve; });
  const left = RELATED = { query: "pr=412", next: 0, files: [] };
  const pending = refreshArtifacts();
  RELATED = { query: "pr=415", next: 0, files: [] };
  finishFetch({ ok: true, json: async () => ({ files: [{ pr: "412", path: "/tmp/other.md" }] }) });
  await pending;
  assert.equal(left.files.length, 0);
  assert.equal(RELATED.files.length, 0);
})();
JS
    pass "switching views drops an earlier artifact response"
fi
finish
