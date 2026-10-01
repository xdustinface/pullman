#!/usr/bin/env bash
# The per-session prompt backlog: the queue a running session is asked from, the
# gate that decides when a prompt may be typed into it, and the store underneath.
#
# Two things here are worth more than the rest. The subject key becomes a
# filename, so a name outside its grammar has to be refused rather than
# sanitised into a neighbouring one. And the idle gate has to separate "busy"
# from "waiting on a choice": a prompt typed at a menu does not queue behind it,
# it answers it, which spends the prompt and settles a question nobody read.
#
# Run standalone:
#
#   bash scripts/tests/board-backlog-test.sh
set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
BOARD="$ROOT/scripts/board"
WORK=$(mktemp -d)
FAILED=0

cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT

pass() { printf '  ok  %s\n' "$1"; }
fail() { printf '  NOT OK  %s\n' "$1"; FAILED=$((FAILED + 1)); }

# Adopted through the real entry point rather than by poking the module global,
# so the tests exercise the same resolution the board does. Each snippet takes
# its own directory so nothing leaks between them.
py() {
    PYTHONPATH="$BOARD" python3 -c "
import pathlib, state
state.adopt(pathlib.Path('$WORK/$2'))
$1" 2>&1
}

echo "== a subject key becomes a filename, so its grammar is a gate =="
out=$(py "
import backlog
for name in ('pr-4789', 'work-a1b2c3d4', '../../etc/passwd', 'pr-', 'work-', '',
             'work-ZZZZ', 'pr-12x', 'pr-4789/../x', 'PR-1'):
    try:
        print('took', backlog.clean_subject(name))
    except backlog.BacklogError:
        print('refused', repr(name))
print('built', backlog.subject_for(pr=4789), backlog.subject_for(card='a1b2c3d4'))
" subjects)
[ "$(echo "$out" | sed -n 1p)" = "took pr-4789" ] \
    && pass "a pull request number is a subject" || fail "pr: $out"
[ "$(echo "$out" | sed -n 2p)" = "took work-a1b2c3d4" ] \
    && pass "and so is a work card's id" || fail "work: $out"
[ "$(echo "$out" | grep -c '^refused')" = "8" ] \
    && pass "every other shape is refused, traversal and near-misses alike" || fail "refuse: $out"
[ "$(echo "$out" | sed -n '/^built/p')" = "built pr-4789 work-a1b2c3d4" ] \
    && pass "one place builds them, so the callers cannot drift" || fail "built: $out"

echo
echo "== the queue is an order, and the newest prompt is the last to run =="
out=$(py "
import backlog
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
import backlog
s = 'work-abc123'
backlog.add(s, 'one')
backlog.add(s, 'two')
top = backlog.pop_top(s)
print('popped', top['prompt'])
print('left', [i['prompt'] for i in backlog.load(s)['items']])
print('sent', [i['prompt'] for i in backlog.load(s)['sent']])
print('stamped', isinstance(backlog.load(s)['sent'][0]['sent_at'], float))
backlog.restore_sent(s, top['id'])
print('restored', [i['prompt'] for i in backlog.load(s)['items']])
print('sent-now', [i['prompt'] for i in backlog.load(s)['sent']])
backlog.pop_top(s); backlog.pop_top(s)
print('empty', backlog.pop_top(s))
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
[ "$(echo "$out" | sed -n 7p)" = "empty None" ] \
    && pass "an empty queue fires nothing rather than raising" || fail "empty: $out"

echo
echo "== the store is bounded, and a stored record survives its own round trip =="
out=$(py "
import backlog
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
for _ in range(backlog.MAX_SENT + 6):
    backlog.pop_top(s)
print('sent-cap', len(backlog.load(s)['sent']) == backlog.MAX_SENT)
# The round trip a later write performs. todos.load has silently dropped a
# field twice by rebuilding records field by field; this store rebuilds the
# same way, so the same guard belongs here.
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
echo "== a backlog is read back as empty rather than as something it is not =="
out=$(py "
import backlog, pathlib
s = 'pr-9'
backlog.add(s, 'real')
p = backlog.directory() / (s + '.json')
p.write_text('{ this is not json')
print('garbage', backlog.load(s))
p.write_text('[]')
print('wrong-shape', backlog.load(s))
p.write_text('{\"items\": [{\"id\": \"a\"}, {\"prompt\": \"b\"}, {\"id\": \"c\", \"prompt\": \"ok\"}]}')
print('partial', [i['prompt'] for i in backlog.load(s)['items']])
print('gone', backlog.load('pr-404'))
" reads)
[ "$(echo "$out" | sed -n 1p)" = "garbage {'items': [], 'sent': []}" ] \
    && pass "a file that will not parse costs one backlog, not the board" || fail "garbage: $out"
[ "$(echo "$out" | sed -n 2p)" = "wrong-shape {'items': [], 'sent': []}" ] \
    && pass "and neither does one holding the wrong shape" || fail "shape: $out"
[ "$(echo "$out" | sed -n 3p)" = "partial ['ok']" ] \
    && pass "a row missing its id or its words is dropped, not half-rebuilt" || fail "partial: $out"
[ "$(echo "$out" | sed -n 4p)" = "gone {'items': [], 'sent': []}" ] \
    && pass "a subject with no file yet reads as an empty queue" || fail "gone: $out"

echo
echo "== counts and the sweep =="
out=$(py "
import backlog, todos
backlog.add('pr-5', 'a'); backlog.add('pr-5', 'b'); backlog.add('work-deadbeef', 'c')
backlog.add('work-cafe', 'd')
(backlog.directory() / 'not-a-subject.json').write_text('{}')
print('counts', sorted(backlog.counts().items()))
# Keyed on 'can this card come back', the same question the session pool asks —
# so a card still in the trash keeps its queue for as long as its undo lives.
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
import attention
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
shell = 'kevin@mac ~ %'
transcript = '''⏺ Did the thing earlier
⏵⏵ accept edits on
> '''
for label, screen in (('working', working), ('menu', menu), ('resting', resting),
                      ('shell', shell), ('transcript', transcript), ('blank', '')):
    print(label, attention.ready_for_a_prompt(screen))
print('waiting-says-menu-is-ready', attention.waiting_for_a_human(menu))
" 2>&1)
[ "$(echo "$out" | sed -n 1p)" = "working (False, 'it is working')" ] \
    && pass "a session with a task running is refused, and told so" || fail "working: $out"
echo "$out" | sed -n 2p | grep -q "False, 'it is waiting on a choice" \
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

echo
echo "== running a prompt through the session engine =="
out=$(py "
import actions, backends, backlog, sessions

class Fake(backends.PoolPolicy):
    def __init__(self, screen, live=True, fail=False, lands=True):
        self._screen = screen
        self._live = live
        self._fail = fail
        self._lands = lands
        self.sent = []
    def available(self): return True
    def live(self):
        return [sessions.Session(name='patchly-work-abc123', pr='abc123',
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
        r = actions.backlog_action({'action': 'run', 'subject': s, 'force': force})
        return 'ok:' + r.message + ':' + ','.join(r.command)
    except actions.ActionError as exc:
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
print('names', actions.backlog_session('work-abc123'), actions.backlog_session('pr-77'))
" running)
echo "$out" | grep -q "^busy refused:the session is busy: it is working" \
    && pass "Run is refused while the session is working" || fail "busy: $out"
[ "$(echo "$out" | sed -n '/^busy-kept/p')" = "busy-kept ['first\\nline two']" ] \
    && pass "and the prompt stays on the queue when it is, newline and all" || fail "kept: $out"
echo "$out" | grep -q "^forced ok:" \
    && pass "the override sends into a busy session deliberately" || fail "force: $out"
# As written, newline and all. It goes as one paste, so a newline no longer
# submits half of it, and flattening it only threw the operator's layout away.
echo "$out" | grep -qF "forced ok:sent to the session:patchly-work-abc123 [('patchly-work-abc123', 'first\\nline two')]" \
    && pass "and the prompt goes as written, newline and all" || fail "as written: $out"
echo "$out" | grep -q "^lost refused:the prompt did not reach the session, so it stays queued" \
    && pass "a prompt that does not land is said so" || fail "lost: $out"
[ "$(echo "$out" | sed -n '/^kept-after-lost/p')" = "kept-after-lost ['second']" ] \
    && pass "and stays at the top of the queue rather than being dropped" || fail "kept-after-lost: $out"
echo "$out" | grep -q "^closed refused:that session is not open" \
    && pass "a session that is not open is said so, never started underneath" || fail "closed: $out"
[ "$(echo "$out" | grep -c '^kept-after-failure')" = "1" ] \
    && pass "a send that raised leaves the prompt where the operator can see it" \
    || fail "failure: $out"
echo "$out" | grep -q "sent ok:sent to the session:patchly-work-abc123.*'second'" \
    && pass "a ready session is sent the prompt it was holding" || fail "sent: $out"
echo "$out" | grep -q "^names patchly-work-abc123 patchly-pr-77" \
    && pass "a work card fires into its own session and a pull into its main one" \
    || fail "names: $out"

echo
if [ "$FAILED" -eq 0 ]; then
    echo "board-backlog-test: all checks passed"
else
    echo "board-backlog-test: $FAILED check(s) failed" >&2
fi
exit $((FAILED > 0))
