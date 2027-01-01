#!/usr/bin/env bash
# The per-session prompt backlog: the queue, the gate that decides when a prompt
# may be typed in, and the store. A subject key becomes a filename, and a prompt
# typed at a menu would answer it, so the gate tells "busy" from "at a menu".
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

WORK=$(mktemp -d)

# Each snippet adopts its own state directory and runs as the fixture board `rocket`.
py() {
    PYTHONPATH="$BOARD" python3 -c "
import pathlib
from pullman import sessions, state
state.adopt(pathlib.Path('$WORK/$2'))
sessions.adopt('rocket')
$1" 2>&1
}

echo "== a subject key becomes a filename, so its grammar is a gate =="
out=$(py "
from pullman import backlog
for name in ('pr-4789', 'work-a1b2c3d4', '../../etc/passwd', 'pr-', 'work-', '',
             'work-ZZZZ', 'pr-12x', 'pr-4789/../x', 'PR-1'):
    try:
        print('took', backlog.clean_subject(name))
    except backlog.BacklogError:
        print('refused', repr(name))
" subjects)
[ "$(echo "$out" | sed -n 1p)" = "took pr-4789" ] \
    && pass "a pull request number is a subject" || fail "pr: $out"
[ "$(echo "$out" | sed -n 2p)" = "took work-a1b2c3d4" ] \
    && pass "and so is a task card's id" || fail "work: $out"
[ "$(echo "$out" | grep -c '^refused')" = "8" ] \
    && pass "every other shape is refused, traversal and near-misses alike" || fail "refuse: $out"

echo
echo "== the queue is an order, and the newest prompt is the last to run =="
out=$(py "
from pullman import backlog
s = 'pr-1'
first = backlog.add(s, '  run the gate  ')
second = backlog.add(s, 'push it')
third = backlog.add(s, 'open the pr')
print('order', [i['prompt'] for i in backlog.load(s)['items']])
backlog.move(s, third['id'], -1)
print('up', [i['prompt'] for i in backlog.load(s)['items']])
backlog.move(s, first['id'], -9)
print('clamped-top', [i['prompt'] for i in backlog.load(s)['items']])
backlog.move(s, second['id'], 9)
print('clamped-end', [i['prompt'] for i in backlog.load(s)['items']])
print('missing', backlog.move(s, 'nope', 1), backlog.edit(s, 'nope', 'x'), backlog.remove(s, 'nope'))
" order)
[ "$(echo "$out" | sed -n 1p)" = "order ['run the gate', 'push it', 'open the pr']" ] \
    && pass "add appends and trims, so the list reads in firing order" || fail "order: $out"
[ "$(echo "$out" | sed -n 2p)" = "up ['run the gate', 'open the pr', 'push it']" ] \
    && pass "a prompt moves one place at a time" || fail "up: $out"
[ "$(echo "$out" | sed -n 3p)" = "clamped-top ['run the gate', 'open the pr', 'push it']" ] \
    && pass "and clamps at the top rather than wrapping to the bottom" || fail "top: $out"
[ "$(echo "$out" | sed -n 4p)" = "clamped-end ['run the gate', 'open the pr', 'push it']" ] \
    && pass "and clamps at the end for the same reason" || fail "end: $out"
[ "$(echo "$out" | sed -n 5p)" = "missing None None None" ] \
    && pass "an id that names nothing is answered, never guessed at" || fail "missing: $out"

echo
echo "== firing a prompt takes it off the queue and keeps it recoverable =="
out=$(py "
from pullman import backlog
s = 'work-abc123'
backlog.add(s, 'one')
backlog.add(s, 'two')
top = backlog.mark_sent(s, backlog.load(s)['items'][0]['id'], {'message': 'u1'})
assert backlog.load(s)['sent'][0]['message'] == 'u1'
print('popped', top['prompt'])
print('left', [i['prompt'] for i in backlog.load(s)['items']])
print('sent', [i['prompt'] for i in backlog.load(s)['sent']])
print('stamped', isinstance(backlog.load(s)['sent'][0]['sent_at'], float))
backlog.restore_sent(s, top['id'])
import json
assert 'message' not in json.loads(backlog._path(s).read_text())['items'][0]
print('restored', [i['prompt'] for i in backlog.load(s)['items']])
print('sent-now', [i['prompt'] for i in backlog.load(s)['sent']])
items = backlog.load(s)['items']
backlog.mark_sent(s, items[1]['id'], {'turn': 'z' * 257, 'message': [1]})
assert not {'message', 'turn'}.intersection(backlog.load(s)['sent'][0])
print('by-id', [i['prompt'] for i in backlog.load(s)['items']])
backlog.mark_sent(s, items[0]['id'])
print('gone', backlog.mark_sent(s, items[0]['id']), len(backlog.load(s)['sent']))
" popping)
[ "$(echo "$out" | sed -n 1p)" = "popped one" ] \
    && pass "the top of the queue is what fires" || fail "pop: $out"
[ "$(echo "$out" | sed -n 2p)" = "left ['two']" ] \
    && pass "and it leaves the queue" || fail "left: $out"
[ "$(echo "$out" | sed -n 3p)" = "sent ['one']" ] \
    && pass "landing in the sent list rather than being destroyed" || fail "sent: $out"
[ "$(echo "$out" | sed -n 4p)" = "stamped True" ] \
    && pass "stamped with when it was fired" || fail "stamp: $out"
[ "$(echo "$out" | sed -n 5p)" = "restored ['one', 'two']" ] \
    && pass "putting one back makes it next, which is what a misfire wants" || fail "restore: $out"
[ "$(echo "$out" | sed -n 6p)" = "sent-now []" ] \
    && pass "and it leaves the sent list, so the row cannot be pressed twice" || fail "sentnow: $out"
[ "$(echo "$out" | sed -n 7p)" = "by-id ['one']" ] \
    && pass "the prompt that was sent is the one retired, wherever it sits" || fail "by id: $out"
[ "$(echo "$out" | sed -n 8p)" = "gone None 2" ] \
    && pass "a prompt no longer queued is retired once, never twice" || fail "gone: $out"

echo
echo "== a prompt keeps when the user last touched it, which the board's own send does not change =="
out=$(py "
import types
import pullman.actions.work as work
from pullman import backlog
driver = types.SimpleNamespace(state=lambda: 'idle', send=lambda text: {'turn': text})
drivers = types.SimpleNamespace(running=lambda name: driver, rejoining=lambda name: False, touch=lambda name: None)
s = 'pr-8'
for text in ('auto', 'edited', 'hand'):
    backlog.add(s, text)
items = backlog.load(s)['items']
work.backlog_action({'action': 'edit', 'subject': s, 'id': items[1]['id'], 'prompt': 'reworded'}, drivers)
work._backlog_run(s, False, drivers)
work._backlog_run(s, False, drivers)
work.backlog_action({'action': 'run', 'subject': s}, drivers)
hand, edited, auto = backlog.load(s)['sent']
assert 'touched_at' not in auto, auto
assert edited['created_at'] < edited['touched_at'] < edited['sent_at'], edited
assert hand['touched_at'] == hand['sent_at'], hand
work.backlog_action({'action': 'restore', 'subject': s, 'id': auto['id']}, drivers)
back = backlog.load(s)['items'][0]
assert back['prompt'] == 'auto' and back['touched_at'] > auto['sent_at'], back
ran = [(r['turn'], r['at']) for r in backlog.load(s)['ran']]
assert ran == [('hand', hand['sent_at']), ('reworded', edited['touched_at']), ('auto', auto['created_at'])], ran
for n in range(backlog.MAX_SENT):
    backlog.mark_sent(s, backlog.add(s, str(n))['id'])
assert [(r['turn'], r['at']) for r in backlog.load(s)['ran']] == ran, 'the cap of the sent list dropped one'
print('touched')
" touched)
[ "$out" = "touched" ] \
    && pass "an edit, Put back and Send now count, a send by the board does not, and each send keeps its time" || fail "touched: $out"

echo
echo "== the store is bounded, and a stored record survives its own round trip =="
out=$(py "
from pullman import backlog
s = 'pr-2'
for n in range(backlog.MAX_ITEMS):
    backlog.add(s, 'prompt %d' % n)
try:
    backlog.add(s, 'one too many')
    print('cap ACCEPTED')
except backlog.BacklogError:
    print('cap refused')
try:
    backlog.add(s, '   ')
    print('blank ACCEPTED')
except backlog.BacklogError:
    print('blank refused')
for row in backlog.load(s)['items'][: backlog.MAX_SENT + 6]:
    backlog.mark_sent(s, row['id'])
print('sent-cap', len(backlog.load(s)['sent']) == backlog.MAX_SENT)
# The store rebuilds records field by field, so every field must survive a save.
s2 = 'pr-3'
made = backlog.add(s2, 'keep every field')
data = backlog.load(s2)
backlog._save(s2, data)
back = backlog.load(s2)['items'][0]
print('round-trip', back['id'] == made['id'], back['prompt'], isinstance(back['created_at'], float))
print('long', len(backlog.add('pr-4', 'x' * 99999)['prompt']) == backlog.todos.MAX_PROMPT)
" bounds)
[ "$(echo "$out" | sed -n 1p)" = "cap refused" ] \
    && pass "a queue past its cap refuses rather than growing" || fail "cap: $out"
[ "$(echo "$out" | sed -n 2p)" = "blank refused" ] \
    && pass "an empty prompt is refused, so a blank row can never be queued" || fail "blank: $out"
[ "$(echo "$out" | sed -n 3p)" = "sent-cap True" ] \
    && pass "the sent list stays bounded however many are fired" || fail "sentcap: $out"
[ "$(echo "$out" | sed -n 4p)" = "round-trip True keep every field True" ] \
    && pass "every field survives the save a later write performs" || fail "round: $out"
[ "$(echo "$out" | sed -n 5p)" = "long True" ] \
    && pass "an oversized prompt is trimmed to the store's own bound" || fail "long: $out"

echo
echo "== a backlog that cannot be read is refused rather than read as empty =="
out=$(py "
import pathlib
from pullman import backlog
from pullman.providers import UnreadableState
s = 'pr-9'
backlog.add(s, 'real')
p = backlog.directory() / (s + '.json')
for label, text in (('garbage', '{ this is not json'), ('wrong-shape', '[]')):
    p.write_text(text)
    try:
        print(label, backlog.load(s))
    except UnreadableState:
        print(label, 'refused')
p.write_text('{\"items\": [{\"id\": \"a\"}, {\"prompt\": \"b\"}, {\"id\": \"c\", \"prompt\": \"ok\"}]}')
print('partial', [i['prompt'] for i in backlog.load(s)['items']])
print('gone', backlog.load('pr-404'))
" reads)
[ "$(echo "$out" | sed -n 1p)" = "garbage refused" ] \
    && pass "a file that will not parse is refused, never read as an empty queue" || fail "garbage: $out"
[ "$(echo "$out" | sed -n 2p)" = "wrong-shape refused" ] \
    && pass "and so is one holding the wrong shape" || fail "shape: $out"
[ "$(echo "$out" | sed -n 3p)" = "partial ['ok']" ] \
    && pass "a row missing its id or its words is dropped, not half-rebuilt" || fail "partial: $out"
[ "$(echo "$out" | sed -n 4p)" = "gone {'items': [], 'sent': [], 'ran': [], 'held': False}" ] \
    && pass "a subject with no file yet reads as an empty queue" || fail "gone: $out"

echo
echo "== counts and the sweep =="
out=$(py "
from pullman import backlog, todos
backlog.add('pr-5', 'a'); backlog.add('pr-5', 'b'); backlog.add('work-deadbeef', 'c')
backlog.add('work-cafe', 'd')
(backlog.directory() / 'not-a-subject.json').write_text('{}')
print('counts', sorted(backlog.counts().items()))
# A card still restorable from the trash keeps its queue.
print('dropped', backlog.prune({'deadbeef'}))
print('after', sorted(backlog.counts().items()))
" counts)
[ "$(echo "$out" | sed -n 1p)" = "counts [('pr-5', 2), ('work-cafe', 1), ('work-deadbeef', 1)]" ] \
    && pass "counts name every subject holding prompts, and nothing else" || fail "counts: $out"
[ "$(echo "$out" | sed -n 2p)" = "dropped ['work-cafe']" ] \
    && pass "the sweep drops the backlog of a card that cannot come back" || fail "prune: $out"
[ "$(echo "$out" | sed -n 3p)" = "after [('pr-5', 2), ('work-deadbeef', 1)]" ] \
    && pass "and leaves the reachable card and every pull request alone" || fail "after: $out"

echo
echo "== the gate that decides a prompt may be typed in =="
out=$(PYTHONPATH="$BOARD" python3 -c "
from pullman import attention
working = '''⏵⏵ accept edits on
⏺ Reading the diff
  ◯ checking the tests'''
menu = '''⏵⏵ accept edits on
Would you like to proceed with this plan?
❯ 1. Yes
  2. No
Enter to select · Esc to cancel'''
resting = '''⏵⏵ accept edits on
> '''
shell = 'dev@mac ~ %'
transcript = '''⏺ Did the thing earlier
⏵⏵ accept edits on
> '''
for label, screen in (('working', working), ('menu', menu), ('resting', resting),
                      ('shell', shell), ('transcript', transcript), ('blank', '')):
    print(label, attention.ready_for_a_prompt(screen))
print('waiting-says-menu-is-ready', attention.waiting_for_a_human(menu))
limit_menu = '''  What do you want to do?

  ❯ 1. Stop and wait for limit to reset
    2. Wait here, then continue automatically at Dec 10 at 3am
    3. Switch to usage credits

  Enter to confirm · Esc to cancel'''
print('limit-menu', attention.ready_for_a_prompt(limit_menu), attention.choosing(limit_menu))
print('choosing', attention.choosing(menu), attention.choosing(resting), attention.choosing(working))
" 2>&1)
[ "$(echo "$out" | sed -n 1p)" = "working (False, 'it is working')" ] \
    && pass "a session with a task running is refused, and told so" || fail "working: $out"
echo "$out" | sed -n 2p | contains "False, 'it is waiting on a choice" \
    && pass "a session at a menu is refused for its own reason" || fail "menu: $out"
[ "$(echo "$out" | sed -n 3p)" = "resting (True, '')" ] \
    && pass "a session sitting at its prompt is ready" || fail "resting: $out"
[ "$(echo "$out" | sed -n 4p)" = "shell (False, 'it is working')" ] \
    && pass "a pane that is not a Claude at rest is never ready" || fail "shell: $out"
[ "$(echo "$out" | sed -n 5p)" = "transcript (True, '')" ] \
    && pass "a finished turn left on screen does not read as work in flight" || fail "old: $out"
[ "$(echo "$out" | sed -n 6p)" = "blank (False, 'it is working')" ] \
    && pass "and neither does a blank screen" || fail "blank: $out"
[ "$(echo "$out" | sed -n 7p)" = "waiting-says-menu-is-ready True" ] \
    && pass "which is the whole point: the looser gate calls that menu ready" \
    || fail "premise: $out"
echo "$out" | sed -n 8p | contains -F "limit-menu (False, 'it is waiting on a choice" \
    && echo "$out" | sed -n 8p | contains -F ") True" \
    && pass "the usage-limit menu, which says confirm rather than select, is a menu too" \
    || fail "limit menu: $out"
[ "$(echo "$out" | sed -n 9p)" = "choosing True False False" ] \
    && pass "only a menu reads as choosing, never a prompt at rest or a running turn" \
    || fail "choosing: $out"

echo
echo "== running a prompt through the session engine =="
out=$(py "
import pullman.actions.common
import pullman.actions.work
from pullman import actions, backends, backlog, sessions

class Fake(backends.PoolPolicy):
    def __init__(self, screen, live=True, fail=False, lands=True):
        self._screen = screen
        self._live = live
        self._fail = fail
        self._lands = lands
        self.sent = []
    def available(self): return True
    def live(self):
        return [sessions.Session(name='rocket-work-abc123', pr='abc123',
                                 kind='work', touched=0.0)] if self._live else []
    def screen(self, name): return self._screen
    def send_prompt(self, name, text, prefix=''):
        if self._fail:
            raise RuntimeError('the pane would not take it')
        if not self._lands:
            return False
        self.sent.append((name, prefix + text))
        return True

resting = '⏵⏵ accept edits on' + chr(10) + '> '
working = '⏵⏵ accept edits on' + chr(10) + '⏺ busy'
s = 'work-abc123'
backlog.add(s, 'first' + chr(10) + 'line two')
backlog.add(s, 'second')

def run(engine, force=False):
    backends.current = lambda: engine
    try:
        r = actions.work.backlog_action({'action': 'run', 'subject': s, 'force': force})
        return 'ok:' + r.message + ':' + ','.join(r.command)
    except actions.common.ActionError as exc:
        return 'refused:' + str(exc)

busy = Fake(working)
print('busy', run(busy))
print('busy-kept', [i['prompt'] for i in backlog.load(s)['items']][:1])
forced = Fake(working)
print('forced', run(forced, force=True), forced.sent)
closed = Fake(resting, live=False)
print('closed', run(closed))
broken = Fake(resting, fail=True)
try:
    run(broken)
except RuntimeError as exc:
    print('raised', exc)
print('kept-after-failure', [i['prompt'] for i in backlog.load(s)['items']])
lost = Fake(resting, lands=False)
print('lost', run(lost))
print('kept-after-lost', [i['prompt'] for i in backlog.load(s)['items']][:1])
good = Fake(resting)
print('sent', run(good), good.sent)
print('queue', [i['prompt'] for i in backlog.load(s)['items']])
print('names', actions.work.backlog_session('work-abc123'), actions.work.backlog_session('pr-77'))
from pullman import agents, workflow
workflow.set_claude_id('abc123', 'work', agents.CODEX_PREFIX + '0' * 8 + '-0000-0000-0000-' + '0' * 12)
backlog.add(s, 'third')
codex_menu = '› 1. Yes, proceed (y)' + chr(10) + '  Press enter to confirm or esc to cancel'
codex_rest = '› Ask Codex to do anything' + chr(10) + '  ? for shortcuts'
print('codex-menu', run(Fake(codex_menu)))
print('codex-claude-screen', run(Fake(resting)))
print('codex-rest', run(Fake(codex_rest)))
" running)
echo "$out" | contains "^busy refused:the session is busy: it is working" \
    && pass "Run is refused while the session is working" || fail "busy: $out"
[ "$(echo "$out" | sed -n '/^busy-kept/p')" = "busy-kept ['first\\nline two']" ] \
    && pass "and the prompt stays on the queue when it is, newline and all" || fail "kept: $out"
echo "$out" | contains "^forced ok:" \
    && pass "the override sends into a busy session deliberately" || fail "force: $out"
# It goes as one paste, so a newline does not submit half of it.
echo "$out" | contains -F "forced ok:sent to the session:rocket-work-abc123 [('rocket-work-abc123', 'first\\nline two')]" \
    && pass "and the prompt goes as written, newline and all" || fail "as written: $out"
echo "$out" | contains "^codex-menu refused:the session is busy: it is waiting on a choice" \
    && pass "a Codex session at an approval is refused as waiting on a choice" || fail "codex menu: $out"
echo "$out" | contains "^codex-claude-screen refused:the session is busy: it is working" \
    && echo "$out" | contains "^codex-rest ok:sent to the session" \
    && pass "and its screen is read the way Codex draws it" || fail "codex rest: $out"
echo "$out" | contains "^lost refused:the prompt did not reach the session, so it stays queued" \
    && pass "a prompt that does not land is said so" || fail "lost: $out"
[ "$(echo "$out" | sed -n '/^kept-after-lost/p')" = "kept-after-lost ['second']" ] \
    && pass "and stays at the top of the queue rather than being dropped" || fail "kept-after-lost: $out"
echo "$out" | contains "^closed refused:that session is not open" \
    && pass "a session that is not open is said so, never started underneath" || fail "closed: $out"
[ "$(echo "$out" | grep -c '^kept-after-failure')" = "1" ] \
    && pass "a send that raised leaves the prompt where the operator can see it" \
    || fail "failure: $out"
echo "$out" | contains "sent ok:sent to the session:rocket-work-abc123.*'second'" \
    && pass "a ready session is sent the prompt it was holding" || fail "sent: $out"
echo "$out" | contains "^names rocket-work-abc123 rocket-pr-77" \
    && pass "a task card fires into its own session and a pull into its main one" \
    || fail "names: $out"

echo
echo "== a prompt the agent took is sent once, even while the disk is full =="
out=$(py "
import json, time, types
from unittest.mock import patch
import pullman.actions.work as work
from pullman import backlog
heard = []
driver = types.SimpleNamespace(state=lambda: 'idle', send=lambda text: heard.append(text) or {'turn': 't' + str(len(heard))})
drivers = types.SimpleNamespace(running=lambda name: driver, rejoining=lambda name: False, touch=lambda name: None)
s = 'pr-9'
backlog.SAVE_RETRY = 0.05
for text in ('one', 'two', 'three'):
    backlog.add(s, text)
with patch.object(backlog, 'write_json', side_effect=OSError('No space left on device')) as tries:
    assert work._backlog_run(s, False, drivers).ok and work._backlog_run(s, False, drivers).ok
    kept = backlog.load(s)
    assert heard == ['one', 'two'], heard
    assert [i['prompt'] for i in kept['items']] == ['three'] and backlog.counts() == {s: 1}, kept
    assert [(i['prompt'], i['turn']) for i in kept['sent']] == [('two', 't2'), ('one', 't1')], kept
    end = time.time() + 10
    while tries.call_count < 4 and time.time() < end:
        time.sleep(0.02)
while backlog._unsaved and time.time() < end:
    time.sleep(0.02)
stored = json.loads(backlog._path(s).read_text())
assert not backlog._unsaved and stored == kept, stored
backlog.restore_sent(s, kept['sent'][0]['id'])
assert [i['prompt'] for i in backlog.load(s)['items']] == ['two', 'three']
print('once')
" full-disk)
[ "$out" = "once" ] \
    && pass "it stays in the sent list with its turn, and the file catches up by itself" || fail "full disk: $out"

echo
echo "== a driven session takes its top prompt by itself after a completed turn =="
out=$(py "
import time
import types
import pullman.actions.work as work
from pullman import backlog, server
from pullman.actions.common import ActionResult

class Driver:
    def __init__(self): self.now, self.sent = 'idle', []
    def state(self): return self.now
    def send(self, text): self.sent.append(text)
    def steer(self, text): self.sent.append('steer:' + text)

class Drivers:
    def __init__(self): self.driver = Driver()
    def running(self, name): return self.driver if name == 'rocket-pr-9' else None
    def rejoining(self, name): return False
    def touch(self, name): pass

drivers = Drivers()
told = []
auto = work.BacklogAutosend(drivers, told.append, delay=0.2)
s = 'pr-9'
first = backlog.add(s, 'first')
backlog.add(s, 'second')
backlog.add(s, 'second-and-a-half', at=1)
print('at', [i['prompt'] for i in backlog.load(s)['items']])
gone = backlog.remove(s, first['id'])
backlog.add(s, gone['prompt'], at=0)
print('undone', [i['prompt'] for i in backlog.load(s)['items']])
print('subjects', work.backlog_subject('rocket-pr-9'), work.backlog_subject('rocket-work-abc123'),
      work.backlog_subject('rocket-pr-9-review'), work.backlog_subject('elsewhere'))

def settle(): time.sleep(0.4)
def queue(): return [i['prompt'] for i in backlog.load(s)['items']]

for status in ('interrupted', 'failed'):
    auto.heard('rocket-pr-9', {'type': 'turn.end', 'status': status})
    print(status, auto.due(s))
auto.heard('rocket-pr-9', {'type': 'turn.end', 'status': 'completed', 'backfill': True})
print('backfill', auto.due(s))
auto.heard('rocket-pr-9-review', {'type': 'turn.end', 'status': 'completed'})
print('other-kind', auto.due('pr-9'))

auto.heard('rocket-pr-9', {'type': 'turn.end', 'status': 'completed'})
due = auto.due(s)
print('counts-down', due is not None and 0 < due - time.time() <= 0.2)
settle()
print('sent', drivers.driver.sent, queue(), told, auto.due(s))

# A turn that starts right after the busy check must not take the prompt as a steer.
from pullman.agent_driver import AgentError
class Racing(Driver):
    def state(self):
        now, self.now = self.now, 'working'
        return now
    def send(self, text): raise AgentError('a turn runs')
rested, drivers.driver = drivers.driver, Racing()
left = queue()
try:
    work.backlog_action({'action': 'run', 'subject': s}, drivers)
except work.ActionError as exc:
    print('raced', exc.status, drivers.driver.sent, queue() == left)
drivers.driver = rested

auto.heard('rocket-pr-9', {'type': 'turn.end', 'status': 'completed'})
auto.heard('rocket-pr-9', {'type': 'turn.start'})
settle()
print('new-turn-stops-it', drivers.driver.sent[1:], auto.due(s))

auto.heard('rocket-pr-9', {'type': 'turn.end', 'status': 'completed'})
work.backlog_action({'action': 'skip', 'subject': s}, drivers, auto)
settle()
print('not-now', drivers.driver.sent[1:], auto.due(s))

drivers.driver.now = 'waiting_input'
auto.heard('rocket-pr-9', {'type': 'turn.end', 'status': 'completed'})
settle()
print('asked-by-then', drivers.driver.sent[1:], queue()[:1])
drivers.driver.now = 'idle'

r = work.backlog_action({'action': 'hold', 'subject': s, 'held': True}, drivers, auto)
print('hold', r.message, backlog.load(s)['held'])
auto.heard('rocket-pr-9', {'type': 'turn.end', 'status': 'completed'})
print('held-waits', auto.due(s))
backlog.add(s, 'kept held')
print('held-kept', backlog.load(s)['held'])

auto.heard('rocket-pr-9', {'type': 'turn.end', 'status': 'completed'})
# Long enough that a slow machine still moves the prompt before the wait ends.
auto.delay = 2
work.backlog_action({'action': 'hold', 'subject': s, 'held': False}, drivers, auto)
auto.delay = 0.2
print('released-at-rest', auto.due(s) is not None)
backlog.move(s, backlog.load(s)['items'][1]['id'], -1)
for _ in range(200):
    if drivers.driver.sent[1:]:
        break
    time.sleep(0.05)
settle()
print('sends-the-top-it-finds', drivers.driver.sent[1:])

auto.heard('rocket-pr-9', {'type': 'turn.end', 'status': 'completed'})
work.backlog_action({'action': 'run', 'subject': s}, drivers, auto)
print('send-now', auto.due(s))
settle()
print('send-now-alone', drivers.driver.sent[2:])

board = types.SimpleNamespace(snapshot=lambda: {}, github=None, forget_sessions=lambda: None,
    cfg=types.SimpleNamespace(repo_root=None, actions=None, coordinator=None, github=None))
handler = types.SimpleNamespace(_pull_worktree=lambda *_: None, _reply=lambda *_: None,
    server=types.SimpleNamespace(board=board, autosend=auto,
        drivers=types.SimpleNamespace(running=lambda name: drivers.driver, describe=lambda name: {'view': 'agent'})))
waits = []
def pressed(root, payload, **_):
    waits.append((payload['action'], auto.due(s) is not None))
    return ActionResult(True, 0, '', ['rocket-pr-9'])
server.session_action = pressed
for action in ('open', 'rebase', 'merge'):
    auto.heard('rocket-pr-9', {'type': 'turn.end', 'status': 'completed'})
    server.BoardHandler._session(handler, {'pr': '9', 'action': action})
auto.cancel(s)
print('buttons', waits)

for i in backlog.load(s)['items']:
    backlog.remove(s, i['id'])
auto.heard('rocket-pr-9', {'type': 'turn.end', 'status': 'completed'})
print('empty', auto.due(s))

joined = drivers.running
backlog.add(s, 'after the restart')
drivers.running, drivers.rejoining = lambda name: None, lambda name: True
auto.arm(s)
settle()
drivers.running, drivers.rejoining = joined, lambda name: False
settle()
print('rejoined', drivers.driver.sent[-1:], queue())
backlog.add(s, 'never sent')
drivers.running = lambda name: None
auto.arm(s)
settle()
print('gone', auto.due(s), queue())
" autosend)
[ "$(echo "$out" | sed -n '/^at /p')" = "at ['first', 'second-and-a-half', 'second']" ] \
    && pass "a prompt can be added at a place in the queue" || fail "at: $out"
[ "$(echo "$out" | sed -n '/^undone/p')" = "undone ['first', 'second-and-a-half', 'second']" ] \
    && pass "so a removal is undone back where it was" || fail "undone: $out"
[ "$(echo "$out" | sed -n '/^subjects/p')" = "subjects pr-9 work-abc123 None None" ] \
    && pass "only a pull request's main session and a task session send a backlog" || fail "subjects: $out"
echo "$out" | contains "^interrupted None" && echo "$out" | contains "^failed None" \
    && pass "an interrupted or failed turn leaves the queue alone" || fail "stopped: $out"
echo "$out" | contains "^backfill None" && echo "$out" | contains "^other-kind None" \
    && pass "and so does a turn read back from history, or another kind of session" || fail "backfill: $out"
echo "$out" | contains "^raced 409 \[\] True" \
    && pass "a turn that starts beside the send keeps the prompt queued rather than steering" || fail "raced: $out"
echo "$out" | contains "^counts-down True" \
    && pass "a completed turn starts the wait the page counts down" || fail "counts: $out"
[ "$(echo "$out" | sed -n '/^sent /p')" = "sent ['first'] ['second-and-a-half', 'second'] ['rocket-pr-9'] None" ] \
    && pass "then the top prompt goes and leaves the queue" || fail "sent: $out"
echo "$out" | contains "^new-turn-stops-it \[\] None" \
    && pass "a turn started meanwhile stops the wait" || fail "new turn: $out"
echo "$out" | contains "^not-now \[\] None" \
    && pass "and so does Not now" || fail "not now: $out"
[ "$(echo "$out" | sed -n '/^asked-by-then/p')" = "asked-by-then [] ['second-and-a-half']" ] \
    && pass "a session that asks something by then keeps the prompt queued" || fail "asked: $out"
echo "$out" | contains "^hold held True" && echo "$out" | contains "^held-waits None" \
    && pass "a held queue never starts the wait" || fail "hold: $out"
echo "$out" | contains "^held-kept True" \
    && pass "and the hold is stored with the queue, so other changes keep it" || fail "held kept: $out"
echo "$out" | contains "^released-at-rest True" \
    && pass "letting go of the hold at rest starts the wait at once" || fail "released: $out"
[ "$(echo "$out" | sed -n '/^sends-the-top-it-finds/p')" = "sends-the-top-it-finds ['second']" ] \
    && pass "and what goes is the top prompt when the wait ends, after a reorder" || fail "top: $out"
echo "$out" | contains "^send-now None" \
    && pass "Send now during the wait stops it" || fail "send now: $out"
[ "$(echo "$out" | sed -n '/^send-now-alone/p')" = "send-now-alone ['second-and-a-half']" ] \
    && pass "so only the prompt sent by hand goes" || fail "send now alone: $out"
[ "$(echo "$out" | sed -n '/^buttons/p')" = "buttons [('open', True), ('rebase', False), ('merge', False)]" ] \
    && pass "Rebase and Merge stop the wait before they type, and opening the session keeps it" || fail "buttons: $out"
echo "$out" | contains "^empty None" \
    && pass "an empty queue has nothing to wait for" || fail "empty: $out"
[ "$(echo "$out" | sed -n '/^rejoined/p')" = "rejoined ['after the restart'] []" ] \
    && pass "a session still reconnecting gets its prompt once it is back" || fail "rejoined: $out"
[ "$(echo "$out" | sed -n '/^gone/p')" = "gone None ['never sent']" ] \
    && pass "and one that is gone does not wait again" || fail "gone: $out"

echo
echo "== a send by hand while the wait is sending is refused, and only the sent prompt is retired =="
out=$(py "
import threading
import pullman.actions.work as work
from pullman import backlog
from pullman.actions.common import ActionError

class Driver:
    def __init__(self): self.sent, self.entered, self.release = [], threading.Event(), threading.Event()
    def state(self): return 'idle'
    def send(self, text):
        self.entered.set()
        self.release.wait(5)
        self.sent.append(text)
    def steer(self, text): self.sent.append('steer:' + text)

class Drivers:
    def __init__(self): self.driver = Driver()
    def running(self, name): return self.driver if name == 'rocket-pr-9' else None
    def rejoining(self, name): return False
    def touch(self, name): pass

drivers = Drivers()
done = threading.Event()
auto = work.BacklogAutosend(drivers, lambda name: done.set(), delay=0)
s = 'pr-9'
backlog.add(s, 'A')
backlog.add(s, 'B')

def fire_and_hold():
    done.clear(); drivers.driver.entered.clear(); drivers.driver.release.clear()
    auto.heard('rocket-pr-9', {'type': 'turn.end', 'status': 'completed'})
    return drivers.driver.entered.wait(5)

print('sending', fire_and_hold())
top = backlog.load(s)['items'][0]['id']
for change in (lambda: backlog.edit(s, top, 'changed'), lambda: backlog.remove(s, top)):
    try:
        change()
        raise AssertionError('reserved prompt changed')
    except backlog.BacklogError:
        pass
try:
    work.backlog_action({'action': 'run', 'subject': s}, drivers, auto)
    print('by-hand ACCEPTED')
except ActionError as exc:
    print('by-hand', exc.status)
drivers.driver.release.set()
done.wait(5)
print('once', drivers.driver.sent, [i['prompt'] for i in backlog.load(s)['items']],
      [i['prompt'] for i in backlog.load(s)['sent']])

backlog.add(s, 'C')
print('sending-again', fire_and_hold())
backlog.move(s, backlog.load(s)['items'][1]['id'], -1)
drivers.driver.release.set()
done.wait(5)
print('reordered', drivers.driver.sent, [i['prompt'] for i in backlog.load(s)['items']],
      [i['prompt'] for i in backlog.load(s)['sent']])
" overlap)
echo "$out" | contains "^sending True" && echo "$out" | contains "^by-hand 409" \
    && pass "Send now while the wait is sending is refused, so the prompt does not go twice" \
    || fail "overlap: $out"
[ "$(echo "$out" | sed -n '/^once/p')" = "once ['A'] ['B'] ['A']" ] \
    && pass "and the prompt behind it stays queued rather than recorded as sent" || fail "once: $out"
[ "$(echo "$out" | sed -n '/^reordered/p')" = "reordered ['A', 'B'] ['C'] ['B', 'A']" ] \
    && pass "a reorder during the send retires the prompt that went, not the new top" \
    || fail "reordered: $out"

finish
