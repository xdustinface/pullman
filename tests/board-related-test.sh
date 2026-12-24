#!/usr/bin/env bash
# Related work, PRs and files in the side panel and its folded rail.
set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

PYTHONPATH="$BOARD" python3 - "$(mktemp -d)" <<'PY'
import contextlib, errno, http.client, io, json, os, sys, threading, types
from pathlib import Path
from unittest import mock
from urllib.parse import urlencode
from pullman import artifacts, conversations, features, server, sessions, state, todos, workflow
from pullman.actions import claude
from pullman.actions.common import ActionError

root = Path(sys.argv[1])
state.adopt(root)
sessions.adopt("rocket")
path = root / 'test.jsonl'
cid = '12345678-1234-1234-1234-123456789abc'
conversations._TRANSCRIPTS[cid] = path
workflow.set_claude_id('412', 'converge', cid)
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
other = claude._brief('converge', '412')
assert 'rocket-pr-412-converge' in other.read_text() and 'they mean #412.' in other.read_text()
pr_dir = folder.parent / 'rocket-pr-412-converge'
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

# What the viewer reads: uploads and the files listed for the view it names, and nothing else.
board = types.SimpleNamespace(cfg=types.SimpleNamespace(name='files'), forget_snapshot=lambda: None,
                              features={name: True for name in features.ROUTE_FEATURES.values()})
httpd = server.BoardServer(('127.0.0.1', 0), board, 'tok', False)
threading.Thread(target=httpd.serve_forever, daemon=True).start()
def connect():
    return http.client.HTTPConnection('127.0.0.1', httpd.server_address[1], timeout=10)
def get(path, span=None, method='GET', conn=None, **view):
    conn = conn or connect()
    conn.request(method, '/api/artifact?' + urlencode(dict(path=path, **view)),
                 headers={'X-Board-Token': 'tok', **({'Range': span} if span else {})})
    answer = conn.getresponse()
    return answer, answer.read()
def refused(path, **view):
    return get(path, **view)[0].status == 404
linked = root.resolve() / 'linked'
linked.mkdir()
pages = {'notes.md': b'# Notes \xff', 'page.html': b'<script>1</script>', 'clip.mp4': b'0123456789', 'doc.pdf': b'%PDF',
         'art.svg': b'<svg/>', 'empty.txt': b'', 'build.zip': b'PK\3\4\0'}
for name, data in pages.items():
    (linked / name).write_bytes(data)
(linked / 'link.txt').symlink_to(path)
os.mkfifo(linked / 'pipe.log')
(linked / 'folder.txt').mkdir()
(linked / 'unlisted.txt').write_text('secret')
(linked / 'run.py').write_text('print(1)')
names = [*pages, 'run.py', 'link.txt', 'pipe.log', 'folder.txt', 'missing.txt']
with path.open('a') as f:
    f.write(record('assistant', ' '.join(f'[f]({linked / name})' for name in names)))
kinds = {}
for name, data in pages.items():
    answer, body = get(linked / name, work='abcd')
    if name == 'build.zip':
        assert answer.status == 415
        continue
    assert (answer.status, body) == (200, data), name
    assert answer.headers['X-Content-Type-Options'] == 'nosniff'
    assert answer.headers['Cache-Control'] == 'no-store'
    kinds[name] = answer.headers['Content-Type'], answer.headers['Content-Security-Policy'].startswith('sandbox;')
assert kinds == {'notes.md': ('text/plain; charset=utf-8', True), 'page.html': ('text/html; charset=utf-8', True),
                 'clip.mp4': ('video/mp4', True), 'doc.pdf': ('application/pdf', False), 'art.svg': ('image/svg+xml', True),
                 'empty.txt': ('text/plain; charset=utf-8', True)}, kinds
for name in ('run.py', 'link.txt', 'pipe.log', 'folder.txt', 'missing.txt', 'unlisted.txt'):
    assert refused(linked / name, work='abcd'), name
assert refused(linked / 'notes.md') and refused(linked / 'notes.md', pr='999') and refused('/etc/hosts', work='abcd')
assert get(pr_dir / 'notes.md', pr='412')[0].status == 200 and refused(pr_dir / 'notes.md', pr='413')
# A source file is shown when it was uploaded, not when a reply links it.
answer, body = get(state.store_drop('run.py', [b'print(1)']))
assert (answer.status, body) == (200, b'print(1)')
assert answer.headers['Content-Type'] == 'text/plain; charset=utf-8'
assert answer.headers['Content-Security-Policy'].startswith('sandbox;')
# A file whose suffix says nothing is a text unless it starts with binary data.
for name, data, status in (('Makefile', b'all:\n', 200), ('notes.rst', b'Notes \xff', 200), ('data', b'\0\1', 415), ('odd.bin', b'a' * 100 + b'\0', 415)):
    (folder / name).write_bytes(data)
    for where, view in ((state.store_drop(name, [data]), {}), (folder / name, {'work': 'abcd'})):
        answer, body = get(where, **view)
        assert answer.status == status, where
        if status == 200:
            assert (body, answer.headers['Content-Type']) == (data, 'text/plain; charset=utf-8'), where
            assert answer.headers['Content-Security-Policy'].startswith('sandbox;')
answer, body = get(linked / 'clip.mp4', method='HEAD', work='abcd')
assert (answer.status, answer.headers['Content-Length'], body) == (200, '10', b'')
server.SEND_CHUNK = 3
conn = connect()
with contextlib.redirect_stderr(io.StringIO()) as printed:
    for span, status, said, sent in (('bytes=0-1', 206, 'bytes 0-1/10', b'01'), ('bytes=4-', 206, 'bytes 4-9/10', b'456789'),
                                     ('bytes=-3', 206, 'bytes 7-9/10', b'789'), ('bytes=10-', 416, 'bytes */10', b''),
                                     ('bytes=99999999999999999999-', 416, 'bytes */10', b'')):
        answer, body = get(linked / 'clip.mp4', span, conn=conn, work='abcd')
        assert (answer.status, answer.headers['Content-Range'], body) == (status, said, sent), span
    # On the same connection, so the requests before it are over and have printed what they would.
    assert get(linked / 'empty.txt', 'bytes=0-9', conn=conn, work='abcd')[0].status == 416
assert not printed.getvalue(), printed.getvalue()
# A disk that fails after the headers ends the reply, so the viewer does not wait for the rest.
class Failing(io.FileIO):
    def read(self, size=-1):
        raise OSError(errno.EIO, 'the disk is gone')
with contextlib.redirect_stderr(io.StringIO()) as printed, \
     mock.patch.object(server.session_outputs, 'open_file', Failing):
    try:
        get(linked / 'clip.mp4', work='abcd')
    except http.client.IncompleteRead:
        pass
    else:
        raise AssertionError('a failed read looked complete')
    # One that fails before the headers gets an error, also after other replies on the connection.
    assert conn.sock, 'the connection was not kept'
    answer, body = get(folder / 'Makefile', conn=conn, work='abcd')
    assert answer.status == 500 and b'the disk is gone' in body, (answer.status, body)
assert 'the disk is gone' in printed.getvalue(), printed.getvalue()
# A browser that leaves during a reply is no error, so nothing is printed and the connection closes.
with contextlib.redirect_stderr(io.StringIO()) as printed, \
     mock.patch.object(server.BoardHandler, 'flush_headers', side_effect=BrokenPipeError):
    conn = connect()
    conn.request('GET', '/api/healthz', headers={'X-Board-Token': 'tok'})
    try:
        conn.getresponse()
    except http.client.RemoteDisconnected:
        pass
    else:
        raise AssertionError('a dropped reply was answered')
assert not printed.getvalue(), printed.getvalue()
httpd.shutdown()
PY
pass "only shared files from the requested conversation appear, including new complete records and excluding rolled-back turns"
pass "the viewer reads uploads and listed files, whole or in ranges, any text by its content, and no linked source file, symlink, pipe, folder or unlisted path"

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
    metaKey: false, preventDefault() {}, stopPropagation() { stopped = true; }, stopImmediatePropagation() { stopped = true; }, ...extra };
  for (const fn of document.listeners.keydown) {
    if (stopped) break;
    fn(ev);
  }
  return stopped;
};
const preview = el("picview");
preview.close = () => { preview.open = false; };
preview.open = true;
assert(press("y"));
assert.equal(sent.length, 0);
assert(press("w", { metaKey: true }));
assert(!preview.open && !el("prview").hidden);
assert(!press("y"));
assert.deepEqual(sent.map(c => [c.command, c.request, c.decision].join()), ["approve,r1,accept"]);
JS
    pass "keys pressed over the file viewer never answer the session behind it"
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
    page_js - --search '?fixture=1' <<'JS'
const assert = require("node:assert/strict");
(async () => {
STATE = makeFixture(false);
const drop = name => `/board/drops/123-aaaaaaaa/${name}`;
const upload = drop("report.txt"), script = drop("run.py"), makefile = drop("Makefile"), blob = drop("data"), gone = drop("LICENSE"), attached = "/Users/me/plan.md";
noteAttached(attached);
const shared = ["/tmp/b.md", "/tmp/build.zip", "/tmp/clip.mp4"];
RELATED = { pulls: null, numbers: [], closed: new Set(), query: new URLSearchParams({ work: "abcd" }),
  cards: [{ id: "abcd", prompt: [upload, script, makefile, blob, gone, attached].map(p => `'${p}'`).join(" ") }],
  files: [...shared.map(path => ({ work: "abcd", path, role: "assistant" })), ...["/s/b.txt", "/s/a.html", "/r/c.txt"].map(path => ({ work: "abcd", folder: path.slice(0, 2), path, size: 5 }))] };
drawRelated();
const calls = [];
openPicture = (path, node, source) => calls.push(["open", path, source]);
revealPath = path => calls.push(["reveal", path]);
copySelection = text => calls.push(["copy", text]);
const click = (id, sel, dataset) => el(id).dispatchEvent({ type: "click", target: { closest: s => (s === sel ? { dataset, getBoundingClientRect: () => ({}) } : null) } });
const asked = [], answers = { [makefile]: 200, [blob]: 415, "/tmp/build.zip": 415 };
fetch = async (at, { method }) => {
  const path = new URL(at, "http://board").searchParams.get("path"), status = answers[path] || 404;
  asked.push([method, path]);
  return { ok: status === 200, status, headers: { get: () => "5" } };
};
const settled = () => new Promise(done => setTimeout(done));
const pick = async path => { click("pv-related", "button[data-file]", { file: path }); await settled(); return calls.pop(); };
const [act, path, source] = await pick("/tmp/b.md");
assert.deepEqual([act, path], ["open", "/tmp/b.md"]);
// Folders keep the order they arrived in, as in the panel, and only the files inside are sorted.
assert.deepEqual([...source.list], ["/s/a.html", "/s/b.txt", "/r/c.txt", "/tmp/b.md", "/tmp/clip.mp4", upload, script]);
assert.equal(source.url("/tmp/b.md"), `${API}artifact?path=%2Ftmp%2Fb.md&work=abcd`);
for (const own of [upload, script]) assert.equal((await pick(own))[0], "open");
assert.deepEqual(asked, []);
// The board is asked about a file whose suffix says nothing.
assert.deepEqual((await pick(makefile)).slice(0, 2), ["open", makefile]);
assert.deepEqual(asked, [["HEAD", makefile]]);
assert.deepEqual(await source.look(makefile), { size: 5 });
assert.deepEqual(await source.look(blob), { unshown: blob });
// The board does not serve a file attached from its own place, though it could show the kind.
assert.deepEqual(await source.look(attached), { unshown: attached });
// The viewer says that an upload is gone, which its folder cannot.
assert.equal((await pick(gone))[0], "open");
assert.deepEqual(await source.look(gone), { gone: FILE_GONE });
// It has no preview of these, so they are shown where they lie.
for (const other of ["/tmp/build.zip", blob, attached, "/s"]) assert.deepEqual(await pick(other), ["reveal", other]);
const view = RELATED;
click("pv-related", "button[data-file]", { file: makefile });
RELATED = { ...view };
await settled();
assert.equal(calls.length, 0);
STATE.capabilities = { desktop: { reveal: false } };
for (const other of ["/tmp/build.zip", attached]) assert.equal((await pick(other))[0], "open");
STATE.capabilities = {};
const menu = el("artifact-menu"), more = () => click("pv-related", "[data-artifact-menu]", { artifactMenu: "/tmp/b.md" });
assert.match(el("pv-related").innerHTML, /data-artifact-menu="\/tmp\/b.md"/);
for (const act of ["reveal", "copy"]) {
  more();
  assert(!menu.hidden && menu.innerHTML.includes(`data-artifact-act="${act}"`));
  click("artifact-menu", "[data-artifact-act]", { artifactAct: act });
  assert.deepEqual(calls.pop(), [act, "/tmp/b.md"]);
  assert(menu.hidden);
}
more();
more();
assert(menu.hidden);
// The popup on a row, for each kind of file.
(async () => {
  const asked = [];
  const answer = (status, text) => {
    fetch = async (url, { headers }) => { asked.push(headers.Range); return { ok: status < 400, status, text: async () => text }; };
  };
  answer(206, Array.from({ length: 40 }, (_, i) => `<${i}>`).join("\n") + "\n");
  const look = { ...source, list: ["/s/a.md", "/s/a.log", "/s/a.html", "/s/a.mp4", "/s/a.pdf"], look: async () => ({ size: 9000 }) };
  const peek = async path => peekHTML(path, await artifactPeek(path, look), false);
  const start = await peek("/s/a.md"), end = await peek("/s/a.log");
  assert.match(start, /<pre class="wrap">&lt;0&gt;\n&lt;1&gt;/);
  assert(end.includes("&lt;39&gt;") && end.includes("&lt;28&gt;") && !end.includes("&lt;27&gt;"));
  assert.deepEqual(asked, ["bytes=0-3999", "bytes=-4001"]);
  assert.match(await peek("/s/a.html"), /<iframe sandbox="" /);
  assert.match(await peek("/s/a.mp4"), /<video /);
  const broken = { tagName: "VIDEO", outerHTML: "" };
  el("filepeek").dispatchEvent({ type: "error", target: broken });
  assert.equal(broken.outerHTML, `<p>${VIDEO_UNSHOWN}</p>`);
  // The path is under every name. A file without a preview has nothing else.
  const pathLine = path => `<p class="peekpath mono">${path}</p>`;
  for (const path of [...look.list, "/s/unlisted.md"]) assert.equal((await peek(path)).split(pathLine(path)).length, 2);
  for (const path of ["/s/a.pdf", "/s/unlisted.md"]) assert((await peek(path)).endsWith(`</div>${pathLine(path)}`));
  assert(peekHTML("/s/a.png", { path: "/s/a.png", size: 5 }, false, { w: 60, h: 30 }).endsWith(pathLine("/s/a.png")));
  // The first line is dropped unless the read began at a line break or held the whole file.
  for (const [size, text] of [[9000, "cut\r\none\rtwo\r\n"], [9000, "\none\ntwo\n"], [4001, "one\ntwo\n"]]) {
    answer(206, text);
    assert.deepEqual((await artifactPeek("/s/a.log", { ...look, look: async () => ({ size }) })).tail, ["one", "two"]);
  }
  answer(416, "");
  assert((await peek("/s/a.md")).includes(FILE_EMPTY));
  look.look = async () => ({ gone: FILE_UNREAD });
  assert((await peek("/s/a.md")).includes(FILE_UNREAD));
  // One that is there but holds no text has only its path, though its name says it is a log.
  look.look = async () => ({ unshown: "/s/a.log" });
  const binary = await peek("/s/a.log");
  assert(binary.endsWith(`</div>${pathLine("/s/a.log")}`) && !binary.includes(FILE_UNREAD));
  // It sits left of the panel when it fits there, else above the row. One too tall for either side
  // goes where there is more room and is cut to it. A click on it opens the file.
  const popup = el("filepeek"), panel = RELATED, opened = [];
  let at;
  const rowOf = file => {
    const row = { dataset: { file }, isConnected: true, matches: () => false, click: () => opened.push(row.dataset.file),
      getBoundingClientRect: () => at, closest: sel => (sel.includes("#pv-related") ? row : null) };
    return row;
  };
  const row = rowOf("/s/a.md");
  let tall;
  Object.assign(popup, { offsetWidth: 440, hidden: true });
  Object.defineProperty(popup, "offsetHeight", { get: () => Math.min(tall, parseFloat(popup.style.maxHeight) || Infinity) });
  Object.assign(PEEK, { node: row, path: row.dataset.file });
  for (const [height, box, left, top, most] of [
    [600, { left: 300, top: 500, bottom: 520 }, "300px", "10px", "482px"],
    [600, { left: 300, top: 300, bottom: 320 }, "300px", "328px", "562px"],
    [200, { left: 1000, top: 300, bottom: 320 }, "552px", "300px", ""],
    [200, { left: 1000, top: 800, bottom: 820 }, "552px", "690px", ""],
    [200, { left: 300, top: 300, bottom: 320 }, "300px", "92px", "282px"]]) {
    [tall, at] = [height, box];
    await showPeek(row);
    assert.deepEqual([popup.hidden, popup.style.left, popup.style.top, popup.style.maxHeight], [false, left, top, most]);
  }
  popup.dispatchEvent({ type: "click", target: { closest: sel => (sel === "[data-chipact]" ? { dataset: { chipact: "open" } } : null) } });
  assert.deepEqual(opened, ["/s/a.md"]);
  PRVIEW = "415";
  hidePRView();
  assert(popup.hidden && PEEK.node === null);
  RELATED = panel;
  // A redraw that moves the row closes it, unless the pointer is in it.
  Object.assign(PEEK, { node: row, path: row.dataset.file });
  await showPeek(row);
  const placed = at;
  for (const [by, hovered, stays] of [[0, false, true], [40, true, true], [40, false, false]]) {
    at = { ...placed, top: placed.top + by, bottom: placed.bottom + by };
    popup.matches = () => hovered;
    drawRelated();
    assert.equal(!popup.hidden, stays);
  }
  // It opens once the pointer rests on the row, and closes on a click.
  const timers = [], shown = [];
  setTimeout = fn => timers.push(fn);
  clearTimeout = () => { timers.length = 0; };
  showPeek = node => { shown.push(node.dataset.file); popup.hidden = false; };
  const fire = (type, target = row) => document.listeners[type].forEach(fn => fn({ type, target }));
  fire("mouseover");
  const early = timers[0];
  fire("mousemove");
  assert(timers.length === 1 && timers[0] !== early);
  timers[0]();
  assert.deepEqual(shown, ["/s/a.md"]);
  timers.length = 0;
  fire("mousemove");
  assert.equal(timers.length, 0);
  click("pv-related", "none", {});
  assert.equal(PEEK.node, null);
  // A redraw closes it when the row is gone or has another file.
  for (const [stays, change] of [[true, () => {}], [false, () => { row.dataset.file = "/s/b.txt"; }],
    [false, () => { row.isConnected = false; }], [false, () => { RELATED = null; }]]) {
    fire("mouseover");
    change();
    drawRelated();
    assert.equal(PEEK.node === row, stays);
    RELATED = panel;
    Object.assign(row, { dataset: { file: "/s/a.md" }, isConnected: true });
  }
  // Nothing opens once the pointer has left the window.
  fire("mouseover");
  document.documentElement.dispatchEvent({ type: "mouseleave" });
  assert.equal(timers.length, 1);
  timers[0]();
  assert.equal(PEEK.node, null);
  assert.equal(shown.length, 1);
  // Another row crossed on the way to the popup leaves it open, and one the pointer rests on takes it over.
  const next = rowOf("/s/b.txt");
  fire("mouseover");
  timers[0]();
  fire("mouseover", next);
  assert(PEEK.node === row && !popup.hidden);
  fire("mouseover", popup);
  fire("mousemove", popup);
  assert(PEEK.node === row && !popup.hidden && !timers.length);
  fire("mouseover", next);
  fire("mousemove", next);
  timers[0]();
  assert(PEEK.node === next && shown.pop() === "/s/b.txt");
  console.log("peek checked");
})().catch(err => { console.error(err); process.exit(1); });
STATE.capabilities = { desktop: { reveal: false } };
more();
assert.doesNotMatch(menu.innerHTML, /reveal/);
})().catch(err => { console.error(err); process.exit(1); });
JS
    pass "a file opens in the viewer when the board can show it, and its menu shows it in its folder or copies its path, and it previews once the pointer rests on it"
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
