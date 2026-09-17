#!/usr/bin/env bash
# The merge-workflow tracker: verdicts read from a review's screen, gate runs
# recorded by the board, both keyed to the head commit they judged.
set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
BOARD="$ROOT/scripts/board"
WORK=$(mktemp -d)
FAILED=0

cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT

pass() { printf '  ok  %s\n' "$1"; }
fail() { printf '  NOT OK  %s\n' "$1"; FAILED=$((FAILED + 1)); }

# Every snippet adopts a throwaway state directory first, through the real
# entry point rather than by poking the module global, so the tests exercise
# the same resolution the board does.
py() {
    PYTHONPATH="$BOARD" python3 -c "
import pathlib, state
state.adopt(pathlib.Path('$WORK/state'))
$1" 2>&1
}

echo "== reading a verdict off the review's screen =="
out=$(py "
import workflow
ready = '''PR #3089: some title
READY TO MERGE
**Verification:** not run by this review.'''
address = '''PR #3089: some title
ADDRESS FIRST: the tile cache is rebuilt on every frame
**Verification:** not run by this review.'''
midrun = '''I will answer READY TO MERGE or ADDRESS FIRST once I have read the diff.'''
decorated = '''⏺ READY TO MERGE
  **Verification:** not run by this review.'''
both = ready + chr(10) + 'ADDRESS FIRST: on a second look'
# The shape #3064's review actually printed. A prefix class of non-alphanumerics
# cannot cross the letters in 'Verdict', so this read as no verdict at all and
# the board sat on 'review session open, not running' over a finished review.
labelled = '''PR #3064: some title
  Verdict: READY TO MERGE
  Verification: not run by this review.'''
labelled_addr = '''PR #3064: some title
  Verdict: ADDRESS FIRST
  Verification: not run by this review.'''
# The label may vary in case; the verdict itself may not, or a sentence about
# the review would count as one.
prose = '''Reading the diff now.
so I would say this is ready to merge once the nit is fixed
Verification: not run by this review.'''
print(workflow.parse_verdict(ready))
print(workflow.parse_verdict(address))
print(workflow.parse_verdict(midrun))
print(workflow.parse_verdict(decorated))
print(workflow.parse_verdict(both))
print(workflow.parse_verdict(''))
print(workflow.parse_verdict(labelled))
print(workflow.parse_verdict(labelled_addr))
print(workflow.parse_verdict(prose))
")
[ "$(echo "$out" | sed -n 1p)" = "ready" ] && pass "READY TO MERGE reads as ready" || fail "ready: $out"
[ "$(echo "$out" | sed -n 2p)" = "address" ] && pass "ADDRESS FIRST reads as address" || fail "address: $out"
[ "$(echo "$out" | sed -n 3p)" = "None" ] \
	&& pass "the command talking about verdicts mid-run is not a verdict" || fail "midrun: $out"
[ "$(echo "$out" | sed -n 4p)" = "ready" ] && pass "the CLI's decoration on the line does not hide it" || fail "decorated: $out"
[ "$(echo "$out" | sed -n 5p)" = "address" ] && pass "the last verdict on the screen wins" || fail "both: $out"
[ "$(echo "$out" | sed -n 6p)" = "None" ] && pass "an empty screen is no verdict" || fail "empty: $out"
[ "$(echo "$out" | sed -n 7p)" = "ready" ] \
	&& pass "a labelled 'Verdict: READY TO MERGE' is read, which is what /check prints" \
	|| fail "labelled: $out"
[ "$(echo "$out" | sed -n 8p)" = "address" ] \
	&& pass "and the labelled address verdict too" || fail "labelled address: $out"
[ "$(echo "$out" | sed -n 9p)" = "None" ] \
	&& pass "prose about being ready to merge is still not a verdict" || fail "prose: $out"

echo "== verdicts are keyed to the commit they judged =="
out=$(py "
import workflow
workflow.record_review('42', 'ready', 'aaa111')
snap = workflow.snapshot([{'number': 42, 'head_sha': 'aaa111'}], {})
print(snap['42']['review'], snap['42'].get('review_stale'))
snap = workflow.snapshot([{'number': 42, 'head_sha': 'bbb222'}], {})
print(snap['42']['review'], snap['42'].get('review_stale'))
workflow.clear_review('42')
print(workflow.snapshot([{'number': 42, 'head_sha': 'bbb222'}], {}))
")
[ "$(echo "$out" | sed -n 1p)" = "ready None" ] && pass "a recorded verdict is reported for its own head" || fail "record: $out"
[ "$(echo "$out" | sed -n 2p)" = "ready True" ] \
	&& pass "the head moving marks the verdict stale rather than reusing it" || fail "stale: $out"
[ "$(echo "$out" | sed -n 3p)" = "{}" ] && pass "a fresh review clears the old verdict" || fail "clear: $out"

echo "== a live pane settles the verdict, and running is the honest default =="
out=$(py "
import workflow
snap = workflow.snapshot([{'number': 7, 'head_sha': 'ccc333'}], {'7': 'still thinking...'})
print(snap['7']['review'])
pane = 'ADDRESS FIRST: one thing' + chr(10) + '**Verification:** not run.'
snap = workflow.snapshot([{'number': 7, 'head_sha': 'ccc333'}], {'7': pane})
print(snap['7']['review'])
snap = workflow.snapshot([{'number': 7, 'head_sha': 'ccc333'}], {})
print(snap['7']['review'], '(persisted after the session is gone)')
")
[ "$(echo "$out" | sed -n 1p)" = "running" ] && pass "no verdict yet reads as running" || fail "running: $out"
[ "$(echo "$out" | sed -n 2p)" = "address" ] && pass "a verdict on the pane settles it" || fail "settle: $out"
[ "$(echo "$out" | sed -n 3p)" = "address (persisted after the session is gone)" ] \
	&& pass "and it survives the session being evicted" || fail "persist: $out"

echo "== the findings outlive the session that printed them =="
out=$(py "
import workflow
pane = 'ADDRESS FIRST: the cache rebuilds per frame' + chr(10) + '**Verification:** not run.'
workflow.snapshot([{'number': 71, 'head_sha': 'fff666'}], {'71': pane})
print(repr(workflow.review_text('71')[:13]))
workflow.clear_review('71')
print(repr(workflow.review_text('71')))
print(repr(workflow.review_text('../../etc/passwd')))
")
[ "$(echo "$out" | sed -n 1p)" = "'ADDRESS FIRST'" ] \
	&& pass "settling a verdict saves the review's own screen beside it" || fail "save: $out"
[ "$(echo "$out" | sed -n 2p)" = "''" ] \
	&& pass "a fresh review drops the old text with the old verdict" || fail "clear text: $out"
[ "$(echo "$out" | sed -n 3p)" = "''" ] \
	&& pass "a path where a number belongs reads as nothing, not as a file" || fail "traversal: $out"

echo "== gate runs =="
out=$(py "
import workflow, os
from pathlib import Path
exit_file = Path('$WORK/state/workflow/gate-9.exit')
workflow.record_gate('9', os.getpid(), 'ddd444', '$WORK/state/workflow/gate-9.log', str(exit_file))
snap = workflow.snapshot([{'number': 9, 'head_sha': 'ddd444'}], {})
print(snap['9']['gate'])
exit_file.write_text('0')
print(workflow.snapshot([{'number': 9, 'head_sha': 'ddd444'}], {})['9']['gate'])
exit_file.write_text('1')
print(workflow.snapshot([{'number': 9, 'head_sha': 'ddd444'}], {})['9']['gate'])
exit_file.write_text(workflow.GATE_BLOCKED_EXIT)
print(workflow.snapshot([{'number': 9, 'head_sha': 'ddd444'}], {})['9']['gate'])
workflow.record_gate('10', 999999, 'eee555', '$WORK/state/workflow/gate-10.log', '$WORK/state/workflow/gate-10.exit')
print(workflow.snapshot([{'number': 10, 'head_sha': 'eee555'}], {})['10']['gate'], '(killed run)')
")
[ "$(echo "$out" | sed -n 1p)" = "running" ] && pass "a live pid with no exit file is running" || fail "gate running: $out"
[ "$(echo "$out" | sed -n 2p)" = "passed" ] && pass "exit 0 is a pass" || fail "gate pass: $out"
[ "$(echo "$out" | sed -n 3p)" = "failed" ] && pass "a non-zero exit is a failure" || fail "gate fail: $out"
[ "$(echo "$out" | sed -n 4p)" = "blocked" ] \
	&& pass "the blocked exit is its own state, not a failure" || fail "gate blocked: $out"
[ "$(echo "$out" | sed -n 5p)" = "failed (killed run)" ] \
	&& pass "a dead pid with no exit file is a failure, not something to wait on" || fail "gate killed: $out"
# The board reads a code the shell writes, so the two spellings of it move together.
shell_blocked=$(sed -n 's/^GATE_BLOCKED_EXIT=\([0-9]*\).*/\1/p' "$ROOT/scripts/lib/gate-tree.sh" | head -n 1)
board_blocked=$(py "import workflow
print(workflow.GATE_BLOCKED_EXIT)")
[ -n "$shell_blocked" ] && [ "$shell_blocked" = "$board_blocked" ] \
	&& pass "the board's blocked exit code matches gate-tree.sh" \
	|| fail "blocked exit pin: gate-tree.sh $shell_blocked, board $board_blocked"

echo "== a detached child that has exited is not a running gate =="
# Runs and gates are started detached and nobody waited on them, so an exited
# one stayed in the process table, and a zombie still answers the liveness
# probe: a gate killed before it wrote its exit file read as running for ever.
out=$(py "
import os, subprocess, time
import actions, workflow
child = subprocess.Popen(['true'])
for _ in range(50):
    if os.waitpid(child.pid, os.WNOHANG) != (0, 0):
        break
    time.sleep(0.02)
else:
    raise SystemExit('the probe child never exited, so nothing was proved')
print('reaped' if not workflow._pid_alive(child.pid) else 'alive')
")
[ "$out" = "reaped" ] && pass "an exited child the board never waited on reads as gone" || fail "an exited child still reads as alive: $out"

out=$(py "
import os, subprocess, time
import actions
running = subprocess.Popen(['sleep', '30'])
done = subprocess.Popen(['true'])
try:
    # The running one first: registering a child reaps what is already held,
    # so the other order collects the exited one before the check can see it.
    actions._detach(running)
    actions._detach(done)
    time.sleep(0.2)
    gone = actions.reap_detached()
    if gone != [done.pid]:
        raise SystemExit('reaped the wrong set: ' + repr(gone))
    try:
        os.waitpid(done.pid, os.WNOHANG)
    except ChildProcessError:
        pass
    else:
        raise SystemExit('the exited child was still waitable, so it was not reaped')
    if running.poll() is not None or actions.reap_detached():
        raise SystemExit('the running child was disturbed')
    print('ok')
finally:
    running.kill()
    running.wait()
")
[ "$out" = "ok" ] && pass "reaping collects the exited children and leaves the running one alone" || fail "reap_detached: $out"

echo "== the gate starter refuses what it must =="
out=$(py "
import actions
from pathlib import Path
for payload, cwd in [({'pr': '9; rm -rf /'}, Path('$WORK')), ({'pr': '9'}, None)]:
    try:
        actions.start_gate(payload, cwd=cwd); print('ACCEPTED')
    except actions.ActionError as e: print('refused:', str(e)[:40])
")
[ "$(echo "$out" | grep -c '^refused')" = "2" ] \
	&& pass "a bad pr number and a missing worktree are both refused" || fail "refusals: $out"

echo "== eviction closes a window on a conversation, never loses it =="
out=$(py "
import actions, workflow, re
from pathlib import Path
Path.home = lambda: Path('$WORK/home')

# The command comes back with the directory to run it in, because a
# conversation filed under the main checkout can only be resumed from there.
first, _ = actions._claude_command('55', 'main', Path('/some/worktree'), fresh=False)
cid = first.split()[-1]
print('fresh-form', '--session-id' in first, len(cid) == 36)
again, _ = actions._claude_command('55', 'main', Path('/some/worktree'), fresh=False)
print('same-id-no-store', again.split()[-1] == cid, '--session-id' in again)

project = re.sub(r'[^A-Za-z0-9]', '-', '/some/worktree')
store = Path('$WORK/home/.claude/projects') / project
store.mkdir(parents=True)
(store / f'{cid}.jsonl').write_text('x')
resumed, where = actions._claude_command('55', 'main', Path('/some/worktree'), fresh=False)
print('resumes', '--resume ' + cid in resumed, where == Path('/some/worktree'))

replaced, _ = actions._claude_command('55', 'review', Path('/some/worktree'), fresh=True)
replaced2, _ = actions._claude_command('55', 'review', Path('/some/worktree'), fresh=True)
print('fresh-mints-new', replaced.split()[-1] != replaced2.split()[-1])
")
[ "$(echo "$out" | sed -n 1p)" = "fresh-form True True" ] \
	&& pass "a first open mints a conversation id and starts under it" || fail "mint: $out"
[ "$(echo "$out" | sed -n 2p)" = "same-id-no-store True True" ] \
	&& pass "the id is remembered, and starts fresh while no conversation is on disk" || fail "reuse: $out"
[ "$(echo "$out" | sed -n 3p)" = "resumes True True" ] \
	&& pass "once the conversation is on disk, reopening resumes it there — eviction lost nothing" || fail "resume: $out"
[ "$(echo "$out" | sed -n 4p)" = "fresh-mints-new True" ] \
	&& pass "a fresh review replaces the conversation rather than resuming the old one" || fail "fresh: $out"

echo "== the merge button's action =="
out=$(py "
import actions
from pathlib import Path

class Sess:
    def __init__(self, pr, kind): self.pr, self.kind = pr, kind

class FakeTmux:
    # This is what the merge reuse reads: which sessions this pull request
    # actually has, rather than whether one particular name exists.
    def __init__(self, kinds=(), other=()):
        self.sessions = [Sess('9', k) for k in kinds] + list(other)
    def available(self): return True
    def live(self): return self.sessions
    def exists(self, nm): return any(nm == self.name(s.pr, s.kind) for s in self.sessions)
    # Spelled the way sessions.session_name spells it: main carries no suffix.
    # A stand-in that names them its own way would let a check pass against a
    # session the board could never open.
    def name(self, pr, kind):
        return f'patchly-pr-{pr}' if kind == 'main' else f'patchly-pr-{pr}-{kind}'
    def restart(self, pr, cwd, cmd, kind):
        self.cwd, self.kind = str(cwd), kind
        return self.name(pr, kind)
    def ensure(self, pr, cwd, cmd, kind):
        self.cwd, self.kind = str(cwd), kind
        return (self.name(pr, kind), False)
    def send(self, name, text): self.sent = text
    # The board waits for the prompt before typing, so the stand-in has to
    # answer that too — already ready, since nothing here is really starting.
    def wait_until_ready(self, name, timeout): return True

def merge(tmux, **extra):
    payload = {'pr': '9', 'action': 'merge'}
    payload.update(extra)
    r = actions.session_action(Path('/main-checkout'), payload, cwd=Path('$WORK'), tmux=tmux)
    return r

t = FakeTmux()
r = merge(t)
print(t.sent)
print(t.cwd, t.kind)
print(r.command[0])

t = FakeTmux(kinds=['review'])
r = merge(t)
print('review-reuse', t.kind, t.cwd == '$WORK', t.sent, r.command[0])

# The one that stopped matching how the board is used. Review runs under
# /converge now, so this is the session actually on screen at merge time, and
# every merge used to open a third Claude beside it.
t = FakeTmux(kinds=['converge'])
r = merge(t)
print('converge-reuse', t.kind, r.command[0])

# With several open, the one the page has on screen wins over the order.
t = FakeTmux(kinds=['review', 'converge', 'main'])
print('screen-wins', merge(t, in_kind='main').command[0])

# A page whose idea of what is open is stale must not type /merge into a
# session that is not there: the claim is checked against what is live.
t = FakeTmux(kinds=['converge'])
print('stale-hint', merge(t, in_kind='review').command[0])

# A work session belongs to a todo id, not to this pull request.
t = FakeTmux(other=[Sess('abc123def456', 'work')])
print('work-ignored', merge(t).command[0])
")
[ "$(echo "$out" | sed -n 1p)" = "/merge 9" ] \
	&& pass "the confirmed click types /merge into a session, not a bare gh merge" || fail "merge cmd: $out"
[ "$(echo "$out" | sed -n 2p)" = "/main-checkout merge" ] \
	&& pass "and that session lives in the main checkout, never the worktree /merge will tear down" \
	|| fail "merge home: $out"
[ "$(echo "$out" | sed -n 3p)" = "patchly-pr-9-merge" ] \
	&& pass "with nothing open, it gets its own merge session" || fail "merge kind: $out"
[ "$(echo "$out" | sed -n 4p)" = "review-reuse review True /merge 9 patchly-pr-9-review" ] \
	&& pass "a live review session is reused — the merge runs where the review already is" \
	|| fail "merge reuse: $out"
[ "$(echo "$out" | sed -n 5p)" = "converge-reuse converge patchly-pr-9-converge" ] \
	&& pass "and so is a converge session, which is what the board actually has open now" \
	|| fail "converge reuse: $out"
[ "$(echo "$out" | sed -n 6p)" = "screen-wins patchly-pr-9" ] \
	&& pass "the session on screen wins over the preference order" || fail "screen: $out"
[ "$(echo "$out" | sed -n 7p)" = "stale-hint patchly-pr-9-converge" ] \
	&& pass "a stale idea of what is open falls back rather than typing into nothing" \
	|| fail "stale: $out"
[ "$(echo "$out" | sed -n 8p)" = "work-ignored patchly-pr-9-merge" ] \
	&& pass "a work session belongs to a todo, so it never hosts a merge" || fail "work: $out"

echo "== a run's device is validated before anything runs =="
out=$(py "
import actions
from pathlib import Path
cases = [
    # A bare 'ios' predates the second iOS lane and is resolved by where the
    # build lands, exactly as the runner resolves its own — so an old caller's
    # simulator run still reaches the simulator lane rather than being refused
    # for not being the phone.
    ({'platform': 'ios', 'pr': '9', 'device': 'ios18'}, 'no runner script is configured'),
    ({'platform': 'ios', 'pr': '9', 'device': 'phone'}, 'no runner script is configured'),
    # Named outright, which is what the board sends now.
    ({'platform': 'ios-sim', 'pr': '9', 'device': 'se'}, 'no runner script is configured'),
    ({'platform': 'ios-device', 'pr': '9', 'device': 'phone'}, 'no runner script is configured'),
    # A lane may only run its own devices. Crossing them would put one lane's
    # status in the other's file, which is the collision the split removes.
    ({'platform': 'ios-device', 'pr': '9', 'device': 'se'}, 'lane runs on'),
    ({'platform': 'ios-sim', 'pr': '9', 'device': 'phone'}, 'lane runs on'),
    ({'platform': 'ios', 'pr': '9', 'device': 'emulator-5554'}, 'lane runs on'),
    ({'platform': 'android', 'pr': '9', 'device': 'serial; rm -rf /'}, 'adb serial'),
    ({'platform': 'android', 'pr': '9', 'device': 'adb-RFCT40LLLGB-Ls5dpb._adb-tls-connect._tcp'}, 'no runner script is configured'),
]
for payload, want in cases:
    try:
        actions.start_run(None, Path('$WORK'), Path('$WORK'), payload); print('NO-ERROR')
    except actions.ActionError as e:
        print('ok' if want in str(e) else f'WRONG: {e}')
")
[ "$(echo "$out" | grep -c '^ok$')" = "9" ] \
	&& pass "good devices pass through, bad ones are refused before any process exists" \
	|| fail "device validation: $out"

echo "== a run's output lands in the log its lane is read from =="
# The runner is handed its log as stdout, so it does not tee into the file it
# owns. When that log was named for the platform rather than the lane, an iPhone
# run wrote everything into `run-ios.log` — shared by both iOS lanes and never
# truncated, 76MB of it — while `run-ios-device.log`, the one the board shows,
# stayed empty. The run read "failed" beside a log saying "Nothing here yet".
RUNS="$WORK/runs-lane-log"
mkdir -p "$RUNS"
cat >"$WORK/fake-runner.sh" <<'RUNNER'
#!/bin/bash
echo "runner-output-marker"
RUNNER
chmod +x "$WORK/fake-runner.sh"
out=$(py "
import actions, time
from pathlib import Path
runs = Path('$RUNS')
for lane, device in (('ios-device', 'phone'), ('ios-sim', 'se'), ('android', 'emulator-5554')):
    actions.start_run(Path('$WORK/fake-runner.sh'), Path('$WORK'), runs,
                      {'platform': lane, 'pr': '9', 'device': device})
    log = runs / f'run-{lane}.log'
    deadline = time.time() + 10
    while time.time() < deadline and 'runner-output-marker' not in (log.read_text() if log.exists() else ''):
        time.sleep(0.05)
    print(lane, 'ok' if 'runner-output-marker' in (log.read_text() if log.exists() else '') else 'EMPTY')
print('shared', 'ABSENT' if not (runs / 'run-ios.log').exists() else 'PRESENT')
")
[ "$(echo "$out" | grep -c ' ok$')" = "3" ] && echo "$out" | grep -q '^shared ABSENT$' \
	&& pass "each lane's output reaches its own log, and no two lanes share one" \
	|| fail "run log naming: $out"

echo "== a session list the board could not read is not an idle machine =="

# Observed on a board restart with 69 sessions alive: every card drew as having
# no session, which now reads as parked. The read had failed, and a failed read
# fell back to the cache — empty on a cold start — and was then stamped with a
# fresh timestamp, so the wrong answer was served for the whole cache window
# rather than retried on the next poll.
out=$(py "
import json, time, cache, snapshot, backends, sessions, conversations

class Boom:
    def live(self): raise sessions.SessionError('zmx did not answer')

class Good:
    def live(self):
        return [sessions.Session(name='patchly-pr-9-converge', pr='9', kind='converge', touched=1.0)]

b = snapshot.Board.__new__(snapshot.Board)
b._live_sessions = (0.0, [])
b._live_read_ok = False
b._live_reads_failed = 0
# A successful read hands the conversation follow to the cache's pool, so the
# stub needs one. Stubbed out rather than left to run: following means a \`ps\`
# over the whole machine, and this test is about what a failed session read
# does, not about what is running on the developer's laptop.
b.cache = cache.Cache(name='board-workflow-test')
conversations.follow = lambda live: {}

backends.current = lambda: Boom()
first = b._sessions_live()
stamped = b._live_sessions[0]
known_after_fail = b._live_read_ok

# The next poll must actually retry rather than serve the failure again.
backends.current = lambda: Good()
second = b._sessions_live()
print(json.dumps({
    'first': [s.name for s in first],
    'stamped': stamped,
    'known_after_fail': known_after_fail,
    'second': [s.name for s in second],
    'known_after_ok': b._live_read_ok,
}))
")
[ "$(echo "$out" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["first"]==[] and d["stamped"]==0.0 and d["known_after_fail"] is False)')" = "True" ] \
	&& pass "a failed read is not stamped into the cache, so the next poll retries at once" \
	|| fail "failed read: $out"
[ "$(echo "$out" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["second"]==["patchly-pr-9-converge"] and d["known_after_ok"] is True)')" = "True" ] \
	&& pass "and the next successful read reports the sessions that were there all along" \
	|| fail "recovery: $out"

# "Nobody has answered yet" and "its session has ended" are different claims,
# and only one of them invites the operator to park or restart something.
grep -q 'session_unknown' "$BOARD/snapshot.py" \
	&& pass "a card whose session state is unknown says so instead of claiming it is closed" \
	|| fail "an unread session list still renders every card as closed"

echo "== parking closes the session and keeps the card =="

# The opposite of Remove, and it sits next to it: both end the same processes,
# and only one takes the card away. What makes parking safe is that the board
# opened every conversation under an id it remembers, so the next open resumes
# rather than starting the work again from an empty context. That only holds if
# the record survives untouched — `started_at` in particular, which is what tells
# the next start not to type the prompt a second time.
out=$(py "
import json, pathlib, actions, todos

class Sess:
    def __init__(s, name, pr, kind): s.name, s.pr, s.kind = name, pr, kind

class Fake:
    def __init__(s, live): s.sessions, s.killed = live, []
    def available(s): return True
    def live(s): return s.sessions
    def kill(s, n):
        s.killed.append(n)
        s.sessions = [x for x in s.sessions if x.name != n]

item = todos.add('do the thing')
todos.mark_started(item['id'], 'patchly-work-abc123def456')
before = next(i for i in todos.load() if i['id'] == item['id'])

eng = Fake([Sess('patchly-work-abc123def456', 'abc123def456', 'work')])
actions.backends.current = lambda: eng
res, _ = actions.todo_action(pathlib.Path('/repo'), {'action': 'park', 'id': item['id']})
after = next((i for i in todos.load() if i['id'] == item['id']), None)
print(json.dumps({
    'message': res.message,
    'killed': eng.killed,
    'kept': after is not None,
    'started_at': bool(after and after.get('started_at') == before.get('started_at')),
    'session': bool(after and after.get('session') == before.get('session')),
    'prompt': bool(after and after.get('prompt') == 'do the thing'),
}))
# Nothing running is said rather than done.
eng2 = Fake([])
actions.backends.current = lambda: eng2
res2, _ = actions.todo_action(pathlib.Path('/repo'), {'action': 'park', 'id': item['id']})
print(json.dumps({'idle': res2.message, 'killed': eng2.killed}))
")
[ "$(echo "$out" | sed -n 1p | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["message"]=="parked" and d["killed"]==["patchly-work-abc123def456"] and d["kept"] and d["started_at"] and d["session"] and d["prompt"])')" = "True" ] \
	&& pass "parking a work card ends its session and keeps everything that resumes it" \
	|| fail "park: $out"
[ "$(echo "$out" | sed -n 2p | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["idle"]=="nothing to park" and d["killed"]==[])')" = "True" ] \
	&& pass "and a card with nothing running is told so rather than acted on" || fail "park idle: $out"

# A merged pull request's card is drawn from its sessions, so parking them would
# remove it. That is Remove's job, and it reaps where this resumes.
grep -q 'would remove it. Use Remove for that' "$BOARD/server.py" \
	&& pass "parking a merged pull request is refused, not silently turned into a removal" \
	|| fail "a merged pull request can be parked, which removes its card without saying so"

echo "== a dismissed pull request can be put back =="

# The card is drawn from live sessions, so ending them is the removal and there
# is no record to unhide. What survives is each session's conversation, so the
# kinds are what the dismissal has to remember.
out=$(py "
import json, workflow
workflow.remember_dismissed('4467', 'lend a second device', ['main', 'converge'])
workflow.remember_dismissed('3316', 'ops board improvements', [])
first = [e['pr'] for e in workflow.recently_dismissed()]
# Removing the same pull request twice is one entry, not two, and the newer
# record of what it held wins.
workflow.remember_dismissed('4467', 'lend a second device', ['main'])
again = [(e['pr'], e['kinds']) for e in workflow.recently_dismissed()]
workflow.forget_dismissed('4467')
left = [e['pr'] for e in workflow.recently_dismissed()]
print(json.dumps({'first': first, 'again': again, 'left': left}))
")
[ "$(echo "$out" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(sorted(d["first"])==["3316","4467"] and d["again"][0]==["4467",["main"]] and len(d["again"])==2 and d["left"]==["3316"])')" = "True" ] \
	&& pass "a dismissal is remembered with what it held, deduped, and dropped once put back" \
	|| fail "dismissed store: $out"

echo "== a pin reaches the page that drew the button =="

# The pin was written and never read back. The page has always consumed a `pins`
# key on the workflow answer, nothing ever sent one, so PINS stayed empty: the
# card could not draw itself pinned, the column could not order by it, and the
# toggle recomputed "want" from that empty set and so only ever re-pinned. From
# the outside, clicking the pin did nothing at all.
out=$(py "
import json, workflow
pulls = [{'number': 4467, 'head_sha': 'abc'}, {'number': 3316, 'head_sha': 'def'}]
def pins():
    snap = workflow.snapshot(pulls, {}, {}, set(), {}, {})
    return snap, sorted(p for p, e in snap.items() if e.get('pinned'))
before = pins()[1]
workflow.set_pinned('4467', True)
snap, after = pins()
workflow.set_pinned('4467', False)
cleared = pins()[1]
print(json.dumps({'before': before, 'after': after, 'cleared': cleared, 'entry': snap.get('4467')}))
")
[ "$(echo "$out" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["before"]==[] and d["after"]==["4467"] and d["cleared"]==[])')" = "True" ] \
	&& pass "a pin survives the round trip the page reads it back through" \
	|| fail "pin round trip: $out"

# A pull request with nothing else going on is otherwise absent from the
# snapshot, so the pin has to be enough on its own to keep its entry alive —
# absent there, it would be absent from the list built off it, which is the same
# silence again.
[ "$(echo "$out" | python3 -c 'import json,sys; print(json.load(sys.stdin)["entry"])')" = "{'pinned': True}" ] \
	&& pass "and a pinned pull request with nothing else going on still gets an entry" \
	|| fail "a quiet pinned pull request is dropped from the snapshot: $out"

# The half that was actually missing. The page reads `body.pins`; if the answer
# stops carrying it, every pin goes silent again with nothing failing anywhere.
grep -q '"pins": sorted(' "$BOARD/server.py" \
	&& pass "the workflow answer carries the pin list the page reads" \
	|| fail "the workflow answer no longer sends pins, so every pin is written and dropped"

grep -q 'body.pins' "$BOARD/web/index.html" \
	&& pass "and the page still reads it from there" \
	|| fail "the page no longer reads body.pins"

echo "== a second writer is refused, and the session on screen is named =="

# Every kind but `merge` opens in the branch's own worktree, so two kinds is two
# Claudes in one directory — each with a fixer that commits and a prologue that
# rebases and force-pushes. Measured once at three sessions writing or waiting in
# one tree inside nine hours.
out=$(py "
import actions
from pathlib import Path

class Sess:
    def __init__(self, pr, kind): self.pr, self.kind = pr, kind

class Fake:
    def __init__(self, kinds=(), other=(), screen='⏵⏵ on' + chr(10) + '> '):
        self.sessions = [Sess('9', k) for k in kinds] + list(other)
        self._screen = screen
        self.restarted = []
    def available(self): return True
    def live(self): return self.sessions
    def name(self, pr, kind):
        return f'patchly-pr-{pr}' if kind == 'main' else f'patchly-pr-{pr}-{kind}'
    def exists(self, nm): return any(nm == self.name(s.pr, s.kind) for s in self.sessions)
    def screen(self, nm): return self._screen
    def restart(self, pr, cwd, cmd, kind):
        self.restarted.append(kind)
        return self.name(pr, kind)
    def ensure(self, pr, cwd, cmd, kind): return (self.name(pr, kind), False)
    def send(self, name, text): pass
    def wait_until_ready(self, name, timeout): return True

def act(tmux, action, **extra):
    payload = {'pr': '9', 'action': action}
    payload.update(extra)
    try:
        r = actions.session_action(Path('/main'), payload, cwd=Path('$WORK'), tmux=tmux)
        return 'ok:' + r.command[0]
    except actions.ActionError as exc:
        return 'refused:' + str(exc) + ':retry=' + str(exc.retry)

print('converge-on-review', act(Fake(kinds=['review']), 'converge'))
print('review-on-converge', act(Fake(kinds=['converge']), 'review'))
print('open-on-converge', act(Fake(kinds=['converge']), 'open'))
# The same kind is the session itself, not a collision: opening it attaches.
print('same-kind', act(Fake(kinds=['converge']), 'converge'))
# A work session is keyed by a todo id and never by a pull request number.
print('work-ignored', act(Fake(other=[Sess('abc123def456', 'work')]), 'converge'))
print('nothing-live', act(Fake(), 'converge'))
")
echo "$out" | grep -q "^converge-on-review refused:#9's review session is already in that worktree" \
	&& pass "converge refuses to stand beside a live review, and names it" || fail "collide: $out"
echo "$out" | grep -q "^review-on-converge refused:#9's converge session is already" \
	&& pass "and review refuses the same way against a live converge" || fail "reverse: $out"
echo "$out" | grep -q "^open-on-converge refused:" \
	&& pass "opening a second kind is refused too — it is a writer, not a window" || fail "open: $out"
echo "$out" | grep -q "^converge-on-review .*retry=False" \
	&& pass "and the refusal offers no override, unlike replacing your own session" || fail "retry: $out"
echo "$out" | grep -q "^same-kind ok:patchly-pr-9-converge" \
	&& pass "a live session of the same kind is not a collision" || fail "same: $out"
echo "$out" | grep -q "^work-ignored ok:" \
	&& pass "a work session never holds a pull request's worktree" || fail "work: $out"
echo "$out" | grep -q "^nothing-live ok:" \
	&& pass "and an empty tree opens as it always did" || fail "empty: $out"

echo
echo "== replacing a busy session is refused, and can be insisted past =="

# A fresh review or converge is a replacement, and the replacing is the point —
# so an idle session is still replaced silently. What must not happen silently is
# a run working for forty minutes ended by a second press of the button that
# started it, with its conversation orphaned under an overwritten id.
out=$(py "
import actions
from pathlib import Path

class Sess:
    def __init__(self, pr, kind): self.pr, self.kind = pr, kind

class Fake:
    def __init__(self, kinds=(), screen=''):
        self.sessions = [Sess('9', k) for k in kinds]
        self._screen = screen
        self.restarted = []
    def available(self): return True
    def live(self): return self.sessions
    def name(self, pr, kind):
        return f'patchly-pr-{pr}' if kind == 'main' else f'patchly-pr-{pr}-{kind}'
    def exists(self, nm): return any(nm == self.name(s.pr, s.kind) for s in self.sessions)
    def screen(self, nm): return self._screen
    def restart(self, pr, cwd, cmd, kind):
        self.restarted.append(kind)
        return self.name(pr, kind)
    def ensure(self, pr, cwd, cmd, kind): return (self.name(pr, kind), False)
    def send(self, name, text): pass
    def wait_until_ready(self, name, timeout): return True

resting = '⏵⏵ accept edits on' + chr(10) + '> '
working = '⏵⏵ accept edits on' + chr(10) + '⏺ reading the diff'
menu = '⏵⏵ on' + chr(10) + 'Enter to select · Esc to cancel'

def act(tmux, **extra):
    payload = {'pr': '9', 'action': 'converge'}
    payload.update(extra)
    try:
        actions.session_action(Path('/main'), payload, cwd=Path('$WORK'), tmux=tmux)
        return 'ok:' + ','.join(tmux.restarted)
    except actions.ActionError as exc:
        return 'refused:' + str(exc) + ':retry=' + str(exc.retry)

print('busy', act(Fake(kinds=['converge'], screen=working)))
print('menu', act(Fake(kinds=['converge'], screen=menu)))
print('idle', act(Fake(kinds=['converge'], screen=resting)))
print('forced', act(Fake(kinds=['converge'], screen=working), force=True))
print('unreadable', act(Fake(kinds=['converge'], screen='')))
print('absent', act(Fake(screen=working)))
")
echo "$out" | grep -q "^busy refused:#9's converge session is busy: it is working.*retry=True" \
	&& pass "a working session is not replaced, and the refusal says it may be insisted past" \
	|| fail "busy: $out"
echo "$out" | grep -q "^menu refused:.*waiting on a choice" \
	&& pass "nor is one holding a question somebody still has to answer" || fail "menu: $out"
echo "$out" | grep -q "^idle ok:converge" \
	&& pass "an idle session is replaced silently, so re-review keeps its single press" \
	|| fail "idle: $out"
echo "$out" | grep -q "^forced ok:converge" \
	&& pass "and a second deliberate press replaces a working one" || fail "force: $out"
echo "$out" | grep -q "^unreadable refused:" \
	&& pass "a screen that cannot be read refuses rather than destroying" || fail "unreadable: $out"
echo "$out" | grep -q "^absent ok:converge" \
	&& pass "a session that does not exist is not a replacement, so the first press never refuses" \
	|| fail "absent: $out"

echo
echo "== a replaced conversation stays reachable =="

# A fresh run mints a new id and the board remembered only the newest, so what it
# replaced sat on disk with nothing pointing at it — present, complete and
# unreachable, which to the reader is the same as destroyed.
out=$(py "
import json, workflow
# A pull request no earlier snippet has touched: py() adopts one state
# directory for the whole file, so ids written by the blocks above survive.
for n in range(8):
    workflow.set_claude_id('77', 'converge', 'cid-%d' % n)
workflow.set_claude_id('77', 'review', 'r-0')
workflow.set_claude_id('77', 'review', 'r-1')
# Writing the same id again is not a replacement and must not record one.
workflow.set_claude_id('77', 'converge', 'cid-7')
print(json.dumps({
    'current': workflow.claude_id('77', 'converge'),
    'past': workflow.superseded_ids('77', 'converge'),
    'bounded': len(workflow.superseded_ids('77', 'converge')) == workflow.SUPERSEDED_MAX,
    'per_kind': workflow.superseded_ids('77', 'review'),
    'none': workflow.superseded_ids('77', 'main'),
}))
")
[ "$(echo "$out" | python3 -c 'import json,sys; print(json.load(sys.stdin)["current"])')" = "cid-7" ] \
	&& pass "the newest conversation is the one the session speaks under" || fail "current: $out"
[ "$(echo "$out" | python3 -c 'import json,sys; print(json.load(sys.stdin)["past"][0])')" = "cid-6" ] \
	&& pass "the one it replaced is kept, newest first, and re-writing an id records nothing" \
	|| fail "past: $out"
[ "$(echo "$out" | python3 -c 'import json,sys; print(json.load(sys.stdin)["bounded"])')" = "True" ] \
	&& pass "the list is bounded, because this is a way back and not an archive" || fail "bound: $out"
[ "$(echo "$out" | python3 -c 'import json,sys; print(json.load(sys.stdin)["per_kind"])')" = "['r-0']" ] \
	&& pass "each kind keeps its own, so a review never offers a converge's conversation" \
	|| fail "kind: $out"
[ "$(echo "$out" | python3 -c 'import json,sys; print(json.load(sys.stdin)["none"])')" = "[]" ] \
	&& pass "and a kind that has replaced nothing offers nothing" || fail "none: $out"

# The id reaches a shell command, so a caller naming one is checked against the
# list the board itself wrote rather than trusted.
out=$(py "
import actions, workflow
from pathlib import Path

class Sess:
    def __init__(self, pr, kind): self.pr, self.kind = pr, kind

class Fake:
    def available(self): return True
    def live(self): return []
    def exists(self, nm): return False
    def screen(self, nm): return ''
    def ensure(self, pr, cwd, cmd, kind): return ('patchly-pr-9-converge', False)
    def restart(self, pr, cwd, cmd, kind): return 'patchly-pr-9-converge'
    def send(self, name, text): pass
    def wait_until_ready(self, name, timeout): return True

workflow.set_claude_id('78', 'converge', 'first')
workflow.set_claude_id('78', 'converge', 'second')
for cid, label in (('; rm -rf /', 'injected'), ('never-existed', 'unknown')):
    try:
        actions.session_action(Path('/main'),
            {'pr': '78', 'action': 'reopen-converge', 'cid': cid},
            cwd=Path('$WORK'), tmux=Fake())
        print(label + ' ACCEPTED')
    except actions.ActionError as exc:
        print(label + ' refused:' + str(exc))
")
echo "$out" | grep -q "^injected refused:.*not one this session replaced" \
	&& pass "an id the board never wrote is refused before it reaches a command line" \
	|| fail "injected: $out"
echo "$out" | grep -q "^unknown refused:" \
	&& pass "and so is one that simply is not in the list" || fail "unknown: $out"

echo "== a dismissal remembers the branch its restore will need =="

# The kinds that need a worktree (`converge`, `rebase`) will not create one, and
# the worktree is only findable by branch. A dismissed pull request is merged or
# closed, so it has already left the open list the board resolves worktrees
# from — which is why the restore found nothing every time and refused, while
# the tree sat on disk the whole while.
out=$(py "
import json, workflow
workflow.remember_dismissed('4948', 'twelve Victorian goldfield bundles', ['converge'],
                            branch='feat/vic-goldfield-bundle-packs')
workflow.remember_dismissed('4467', 'older one', ['main'])
held = {str(e['pr']): e for e in workflow.recently_dismissed()}
print(json.dumps({
    'branch': held['4948'].get('branch'),
    'kinds': held['4948'].get('kinds'),
    'absent': held['4467'].get('branch'),
    'has_key': 'branch' in held['4467'],
}))
")
[ "$(echo "$out" | python3 -c 'import json,sys; print(json.load(sys.stdin)["branch"])')" = "feat/vic-goldfield-bundle-packs" ] \
	&& pass "the branch is recorded beside the kinds it exists for" \
	|| fail "branch not remembered: $out"
[ "$(echo "$out" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["absent"] is None and d["has_key"])')" = "True" ] \
	&& pass "and a dismissal with no branch to record stores the field as empty, not absent" \
	|| fail "branchless dismissal: $out"

# The resolver itself, driven over the three routes it has. The third is what
# heals an entry dismissed before the branch was being written down, which is
# every entry that existed when this was fixed.
out=$(PYTHONPATH="$BOARD" python3 -c "
import pathlib, sys, types
sys.argv = ['board']
import server

class Snap:
    def __init__(self, pulls, trees):
        self._s = {'pulls': pulls, 'worktrees': trees}
    def snapshot(self):
        return self._s

class Gh:
    def __init__(self, branch):
        self.branch = branch
        self.asked = 0
    def lookup(self, number):
        self.asked += 1
        return {'headRefName': self.branch} if self.branch else None

class Board(Snap):
    def __init__(self, pulls, trees, gh):
        super().__init__(pulls, trees)
        self.github = gh

resolve = server.BoardHandler._restore_worktree
trees = [{'branch': 'feat/vic-goldfield-bundle-packs', 'path': '/tmp/vic-packs'},
         {'branch': 'other', 'path': '/tmp/other'}]

# 1. the open list still wins, and costs no GitHub call
gh = Gh('feat/vic-goldfield-bundle-packs')
open_list = [{'number': 4948, 'worktree': '/tmp/from-open-list'}]
print('open', resolve(None, Board(open_list, trees, gh), '4948', {}), gh.asked)

# 2. the remembered branch, with no open entry
gh = Gh(None)
print('remembered', resolve(None, Board([], trees, gh), '4948',
                            {'branch': 'feat/vic-goldfield-bundle-packs'}), gh.asked)

# 3. no remembered branch: GitHub's own record heals it
gh = Gh('feat/vic-goldfield-bundle-packs')
print('healed', resolve(None, Board([], trees, gh), '4948', {}), gh.asked)

# nothing anywhere is None, never a guess at a neighbouring tree
gh = Gh('feat/branch-with-no-tree')
print('none', resolve(None, Board([], trees, gh), '4948', {}))
print('nogh', resolve(None, Board([], trees, None), '4948', {}))
" 2>&1)
echo "$out" | grep -q "^open /tmp/from-open-list 0" \
	&& pass "an open pull request still resolves from the open list, with no GitHub call" \
	|| fail "open list route: $out"
echo "$out" | grep -q "^remembered /tmp/vic-packs 0" \
	&& pass "a dismissed one resolves from the branch it recorded, still offline" \
	|| fail "remembered route: $out"
echo "$out" | grep -q "^healed /tmp/vic-packs 1" \
	&& pass "and one dismissed before branches were recorded is healed from GitHub" \
	|| fail "heal route: $out"
echo "$out" | grep -q "^none None" \
	&& pass "a branch with no worktree resolves to nothing rather than a neighbouring tree" \
	|| fail "miss route: $out"
echo "$out" | grep -q "^nogh None" \
	&& pass "and a board with no GitHub provider answers rather than raising" \
	|| fail "no-provider route: $out"

echo
if [ "$FAILED" -eq 0 ]; then echo "board-workflow: all checks passed"; else echo "board-workflow: $FAILED check(s) failed"; fi
exit "$((FAILED > 0))"
