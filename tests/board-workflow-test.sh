#!/usr/bin/env bash
# The merge-workflow tracker: verdicts read from a review's screen, gate runs
# recorded by the board, both keyed to the head commit they judged.
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

WORK=$(mktemp -d)

# Every snippet adopts a throwaway state directory first, and the fixture board
# name `rocket`, through the real entry points rather than by poking the module
# globals, so the tests exercise the same resolution the board does.
py() {
    PYTHONPATH="$BOARD" python3 -c "
import pathlib, config, sessions, state
state.adopt(pathlib.Path('$WORK/state'))
sessions.adopt('rocket')
TOOLBOX = config.ActionsConfig(config.ACTION_PRESETS['claude-toolbox'])
$1" 2>&1
}

echo "== reading a verdict off the review's screen =="
out=$(py "
import workflow
ready = '''PR #389: some title
READY TO MERGE
**Verification:** not run by this review.'''
address = '''PR #389: some title
ADDRESS FIRST: the cache is rebuilt on every request
**Verification:** not run by this review.'''
midrun = '''I will answer READY TO MERGE or ADDRESS FIRST once I have read the diff.'''
decorated = '''⏺ READY TO MERGE
  **Verification:** not run by this review.'''
both = ready + chr(10) + 'ADDRESS FIRST: on a second look'
# The shape one review actually printed. A prefix class of non-alphanumerics
# cannot cross the letters in 'Verdict', so this read as no verdict at all and
# the board sat on 'review session open, not running' over a finished review.
labelled = '''PR #364: some title
  Verdict: READY TO MERGE
  Verification: not run by this review.'''
labelled_addr = '''PR #364: some title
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
workflow.record_gate('9', os.getpid(), 'ddd444', '$WORK/state/workflow/gate-9.log', str(exit_file), 70, 71)
snap = workflow.snapshot([{'number': 9, 'head_sha': 'ddd444'}], {})
print(snap['9']['gate'])
exit_file.write_text('0')
print(workflow.snapshot([{'number': 9, 'head_sha': 'ddd444'}], {})['9']['gate'])
exit_file.write_text('1')
print(workflow.snapshot([{'number': 9, 'head_sha': 'ddd444'}], {})['9']['gate'])
exit_file.write_text('70')
print(workflow.snapshot([{'number': 9, 'head_sha': 'ddd444'}], {})['9']['gate'])
exit_file.write_text('71')
print(workflow.snapshot([{'number': 9, 'head_sha': 'ddd444'}], {})['9']['gate'])
workflow.record_gate('9', os.getpid(), 'ddd444', '$WORK/state/workflow/gate-9.log', str(exit_file))
print(workflow.snapshot([{'number': 9, 'head_sha': 'ddd444'}], {})['9']['gate'], '(no codes)')
workflow.record_gate('10', 999999, 'eee555', '$WORK/state/workflow/gate-10.log', '$WORK/state/workflow/gate-10.exit')
print(workflow.snapshot([{'number': 10, 'head_sha': 'eee555'}], {})['10']['gate'], '(killed run)')
")
[ "$(echo "$out" | sed -n 1p)" = "running" ] && pass "a live pid with no exit file is running" || fail "gate running: $out"
[ "$(echo "$out" | sed -n 2p)" = "passed" ] && pass "exit 0 is a pass" || fail "gate pass: $out"
[ "$(echo "$out" | sed -n 3p)" = "failed" ] && pass "a non-zero exit is a failure" || fail "gate fail: $out"
[ "$(echo "$out" | sed -n 4p)" = "blocked" ] \
	&& pass "the blocked exit is its own state, not a failure" || fail "gate blocked: $out"
[ "$(echo "$out" | sed -n 5p)" = "superseded" ] \
	&& pass "and so is the superseded exit" || fail "gate superseded: $out"
[ "$(echo "$out" | sed -n 6p)" = "failed (no codes)" ] \
	&& pass "a run started without those codes reads any non-zero exit as a failure" || fail "gate plain: $out"
[ "$(echo "$out" | sed -n 7p)" = "failed (killed run)" ] \
	&& pass "a dead pid with no exit file is a failure, not something to wait on" || fail "gate killed: $out"
# The board reads a code a project's gate helper writes, so it keeps to the
# value the stand-in for that helper uses.
shell_blocked=$(sed -n 's/^GATE_BLOCKED_EXIT=\([0-9]*\).*/\1/p' "$FIXTURES/gate-tree.sh" | head -n 1)
board_blocked=$(py "print(config.load('$FIXTURES/owner-board.toml', cwd=pathlib.Path('$WORK')).gate.blocked_exit)")
[ -n "$shell_blocked" ] && [ "$shell_blocked" = "$board_blocked" ] \
	&& pass "the owner's blocked exit code matches gate-tree.sh" \
	|| fail "blocked exit pin: gate-tree.sh $shell_blocked, board $board_blocked"

echo "== a detached child that has exited is not a running gate =="
# Runs and gates are started detached and nobody waited on them, so an exited
# one stayed in the process table, and a zombie still answers the liveness
# probe: a gate killed before it wrote its exit file read as running for ever.
out=$(py "
import os, subprocess, time
import workflow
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
import actions.common
running = subprocess.Popen(['sleep', '30'])
done = subprocess.Popen(['true'])
try:
    # The running one first: registering a child reaps what is already held,
    # so the other order collects the exited one before the check can see it.
    actions.common._detach(running)
    actions.common._detach(done)
    time.sleep(0.2)
    gone = actions.common.reap_detached()
    if gone != [done.pid]:
        raise SystemExit('reaped the wrong set: ' + repr(gone))
    try:
        os.waitpid(done.pid, os.WNOHANG)
    except ChildProcessError:
        pass
    else:
        raise SystemExit('the exited child was still waitable, so it was not reaped')
    if running.poll() is not None or actions.common.reap_detached():
        raise SystemExit('the running child was disturbed')
    print('ok')
finally:
    running.kill()
    running.wait()
")
[ "$out" = "ok" ] && pass "reaping collects the exited children and leaves the running one alone" || fail "reap_detached: $out"

echo "== the gate starter refuses what it must =="
out=$(py "
import actions.common, actions.gate
from pathlib import Path
gate = config.GateConfig(run='true')
for payload, cwd, g in [({'pr': '9; rm -rf /'}, Path('$WORK'), gate), ({'pr': '9'}, None, gate),
                        ({'pr': '9'}, Path('$WORK'), config.GateConfig()), ({'pr': '9'}, Path('$WORK'), None)]:
    try:
        actions.gate.start_gate(payload, cwd=cwd, gate=g); print('ACCEPTED')
    except actions.common.ActionError as e: print('refused:', e.status, str(e)[:40])
")
[ "$(echo "$out" | grep -c '^refused')" = "4" ] \
	&& pass "a bad pr number, a missing worktree and a gate with no run command are all refused" || fail "refusals: $out"

# A worktree path is text from disk, so shell syntax in it must stay a name.
# HOME points at an empty directory so the login shell reads no real profile.
out=$(py "
import os, time, actions.gate, workflow
from pathlib import Path
os.environ['HOME'] = '$WORK/gate-home'
os.chdir('$WORK')
name = 'wt' + chr(34) + '; touch QUOTED; ' + chr(34) + chr(36) + '(touch SUBST)'
tree = Path('$WORK') / name
tree.mkdir()
actions.gate.start_gate({'pr': '77'}, cwd=tree, gate=config.GateConfig(run='true'))
exit_file = workflow.directory() / 'gate-77.exit'
deadline = time.time() + 20
while not exit_file.exists() and time.time() < deadline:
    time.sleep(0.05)
print('finished', exit_file.exists())
print('ran-in', 'No such file or directory' not in (workflow.directory() / 'gate-77.log').read_text())
print('injected', sorted(p.name for p in Path('$WORK').iterdir() if p.name in ('QUOTED', 'SUBST')))
")
[ "$out" = "$(printf 'finished True\nran-in True\ninjected []')" ] \
	&& pass "a quote or command substitution in the worktree path is never run" \
	|| fail "gate path injection: $out"

echo "== eviction closes a window on a conversation, never loses it =="
out=$(py "
import actions.claude, workflow, re
from pathlib import Path
Path.home = lambda: Path('$WORK/home')

# The command comes back with the directory to run it in, because a
# conversation filed under the main checkout can only be resumed from there.
first, _ = actions.claude._claude_command('55', 'main', Path('/some/worktree'), fresh=False)
cid = re.search(r'--session-id ([0-9a-f-]+)', first).group(1)
print('fresh-form', '--session-id' in first, len(cid) == 36)
again, _ = actions.claude._claude_command('55', 'main', Path('/some/worktree'), fresh=False)
print('same-id-no-store', re.search(r'--session-id ([0-9a-f-]+)', again).group(1) == cid, '--session-id' in again)

project = re.sub(r'[^A-Za-z0-9]', '-', '/some/worktree')
store = Path('$WORK/home/.claude/projects') / project
store.mkdir(parents=True)
(store / f'{cid}.jsonl').write_text('x')
resumed, where = actions.claude._claude_command('55', 'main', Path('/some/worktree'), fresh=False)
print('resumes', '--resume ' + cid in resumed, where == Path('/some/worktree'))

replaced, _ = actions.claude._claude_command('55', 'review', Path('/some/worktree'), fresh=True)
replaced2, _ = actions.claude._claude_command('55', 'review', Path('/some/worktree'), fresh=True)
minted = lambda c: re.search(r'--session-id ([0-9a-f-]+)', c).group(1)
print('fresh-mints-new', minted(replaced) != minted(replaced2))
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
import actions.pr_sessions
from pathlib import Path

class Sess:
    def __init__(self, pr, kind): self.pr, self.kind = pr, kind

class FakeEngine:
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
        return f'rocket-pr-{pr}' if kind == 'main' else f'rocket-pr-{pr}-{kind}'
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

def merge(engine, **extra):
    payload = {'pr': '9', 'action': 'merge'}
    payload.update(extra)
    r = actions.pr_sessions.session_action(Path('/main-checkout'), payload, cwd=Path('$WORK'), engine=engine, actions=TOOLBOX)
    return r

t = FakeEngine()
r = merge(t)
print(t.sent)
print(t.cwd, t.kind)
print(r.command[0])

t = FakeEngine(kinds=['review'])
r = merge(t)
print('review-reuse', t.kind, t.cwd == '$WORK', t.sent, r.command[0])

# The one that stopped matching how the board is used. Review runs under
# /converge now, so this is the session actually on screen at merge time, and
# every merge used to open a third Claude beside it.
t = FakeEngine(kinds=['converge'])
r = merge(t)
print('converge-reuse', t.kind, r.command[0])

# With several open, the one the page has on screen wins over the order.
t = FakeEngine(kinds=['review', 'converge', 'main'])
print('screen-wins', merge(t, in_kind='main').command[0])

# A page whose idea of what is open is stale must not type /merge into a
# session that is not there: the claim is checked against what is live.
t = FakeEngine(kinds=['converge'])
print('stale-hint', merge(t, in_kind='review').command[0])

# A work session belongs to a todo id, not to this pull request.
t = FakeEngine(other=[Sess('abc123def456', 'work')])
print('work-ignored', merge(t).command[0])
")
[ "$(echo "$out" | sed -n 1p)" = "/merge 9" ] \
	&& pass "the confirmed click types /merge into a session, not a bare gh merge" || fail "merge cmd: $out"
[ "$(echo "$out" | sed -n 2p)" = "/main-checkout merge" ] \
	&& pass "and that session lives in the main checkout, never the worktree /merge will tear down" \
	|| fail "merge home: $out"
[ "$(echo "$out" | sed -n 3p)" = "rocket-pr-9-merge" ] \
	&& pass "with nothing open, it gets its own merge session" || fail "merge kind: $out"
[ "$(echo "$out" | sed -n 4p)" = "review-reuse review True /merge 9 rocket-pr-9-review" ] \
	&& pass "a live review session is reused — the merge runs where the review already is" \
	|| fail "merge reuse: $out"
[ "$(echo "$out" | sed -n 5p)" = "converge-reuse converge rocket-pr-9-converge" ] \
	&& pass "and so is a converge session, which is what the board actually has open now" \
	|| fail "converge reuse: $out"
[ "$(echo "$out" | sed -n 6p)" = "screen-wins rocket-pr-9" ] \
	&& pass "the session on screen wins over the preference order" || fail "screen: $out"
[ "$(echo "$out" | sed -n 7p)" = "stale-hint rocket-pr-9-converge" ] \
	&& pass "a stale idea of what is open falls back rather than typing into nothing" \
	|| fail "stale: $out"
[ "$(echo "$out" | sed -n 8p)" = "work-ignored rocket-pr-9-merge" ] \
	&& pass "a work session belongs to a todo, so it never hosts a merge" || fail "work: $out"

echo "== a run's device is validated before anything runs =="
out=$(py "
import actions.common, actions.runs
from pathlib import Path
from config import AppRunConfig, AppRunDevice, AppRunLane
LANES = (
    AppRunLane('ios-device', 'iPhone', 'ios', devices=(AppRunDevice('phone', 'iPhone'),)),
    AppRunLane('ios-sim', 'Simulator', 'ios', devices=(AppRunDevice('se', 'iPhone SE', True),)),
    AppRunLane('android', 'Android', 'android', source='adb'),
)
cfg = AppRunConfig(lanes=LANES, dir=Path('$WORK'))
cases = [
    # A run names its lane, and a bare platform is not one.
    ({'platform': 'ios', 'pr': '9', 'device': 'phone'}, 'platform must be one of'),
    ({'platform': 'ios-sim', 'pr': '9', 'device': 'se'}, 'no runner script is configured'),
    ({'platform': 'ios-device', 'pr': '9', 'device': 'phone'}, 'no runner script is configured'),
    # A lane may only run its own devices. Crossing them would put one lane's
    # status in the other's file, which is the collision the split removes.
    ({'platform': 'ios-device', 'pr': '9', 'device': 'se'}, 'lane runs on'),
    ({'platform': 'ios-sim', 'pr': '9', 'device': 'phone'}, 'lane runs on'),
    ({'platform': 'ios-device', 'pr': '9', 'device': 'emulator-5554'}, 'lane runs on'),
    ({'platform': 'android', 'pr': '9', 'device': 'serial; rm -rf /'}, 'a device id is'),
    ({'platform': 'android', 'pr': '9', 'device': 'adb-TESTSERIAL01-Ls5dpb._adb-tls-connect._tcp'}, 'no runner script is configured'),
]
for payload, want in cases:
    try:
        actions.runs.start_run(cfg, Path('$WORK'), payload); print('NO-ERROR')
    except actions.common.ActionError as e:
        print('ok' if want in str(e) else f'WRONG: {e}')
")
[ "$(echo "$out" | grep -c '^ok$')" = "8" ] \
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
import actions.runs, time, backends
from pathlib import Path
from config import AppRunConfig, AppRunDevice, AppRunLane
LANES = (
    AppRunLane('ios-device', 'iPhone', 'ios', devices=(AppRunDevice('phone', 'iPhone'),)),
    AppRunLane('ios-sim', 'Simulator', 'ios', devices=(AppRunDevice('se', 'iPhone SE', True),)),
    AppRunLane('android', 'Android', 'android', source='adb'),
)
runs = Path('$RUNS')
cfg = AppRunConfig(lanes=LANES, dir=runs, runner=Path('$WORK/fake-runner.sh'))
for lane, device in (('ios-device', 'phone'), ('ios-sim', 'se'), ('android', 'emulator-5554')):
    actions.runs.start_run(cfg, Path('$WORK'), {'platform': lane, 'pr': '9', 'device': device})
    log = runs / f'run-{lane}.log'
    deadline = time.time() + 10
    while time.time() < deadline and 'runner-output-marker' not in (log.read_text() if log.exists() else ''):
        time.sleep(0.05)
    print(lane, 'ok' if 'runner-output-marker' in (log.read_text() if log.exists() else '') else 'EMPTY')
print('shared', 'ABSENT' if not (runs / 'run-ios.log').exists() else 'PRESENT')
")
[ "$(echo "$out" | grep -c ' ok$')" = "3" ] && echo "$out" | contains '^shared ABSENT$' \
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
        return [sessions.Session(name='rocket-pr-9-converge', pr='9', kind='converge', touched=1.0)]

b = snapshot.Board.__new__(snapshot.Board)
b._live_sessions = (0.0, [])
b._live_read_ok = False
b._sessions_epoch = 0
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
[ "$(echo "$out" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["second"]==["rocket-pr-9-converge"] and d["known_after_ok"] is True)')" = "True" ] \
	&& pass "and the next successful read reports the sessions that were there all along" \
	|| fail "recovery: $out"

# "Nobody has answered yet" and "its session has ended" are different claims,
# and only one of them invites the operator to park or restart something.
grep -q 'session_unknown' "$BOARD/snapshot.py" \
	&& pass "a card whose session state is unknown says so instead of claiming it is closed" \
	|| fail "an unread session list still renders every card as closed"

echo "== a removal is not undone by a read already under way =="

# A dismiss kills the sessions and drops the cache, while the 2s poll runs on
# another request thread. A session read or a snapshot build that started before
# the kill stored its answer after the drop, so the removed card came back for a
# whole cache window and then went again.
out=$(py "
import json, threading, time, cache, snapshot, backends, sessions, conversations

stale = [sessions.Session(name='rocket-pr-9-converge', pr='9', kind='converge', touched=1.0)]

b = snapshot.Board.__new__(snapshot.Board)
b._live_sessions = (0.0, [])
b._live_read_ok = False
b._sessions_epoch = 0
b._memo = None
b._memo_lock = threading.Lock()
b.cache = cache.Cache(name='board-workflow-test')
conversations.follow = lambda live: {}

class Racing:
    def live(self):
        b.forget_sessions()
        return stale

backends.current = lambda: Racing()
read = b._sessions_live()

def build(blocking=False):
    b.forget_sessions()
    return {'pulls': [{'number': 9}]}
b._build = build
built = b.snapshot()
print(json.dumps({
    'answered': [s.name for s in read],
    'cached': b._live_sessions[0],
    'built': built['pulls'],
    'memo': b._memo,
}))
")
[ "$(echo "$out" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["answered"]==["rocket-pr-9-converge"] and d["cached"]==0.0)')" = "True" ] \
	&& pass "a session read that began before the forget answers its caller but is not cached" \
	|| fail "racing read: $out"
[ "$(echo "$out" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["built"]==[{"number": 9}] and d["memo"] is None)')" = "True" ] \
	&& pass "a snapshot built across the forget is not memoised for the next poll" \
	|| fail "racing build: $out"

echo "== parking closes the session and keeps the card =="

# The opposite of Remove, and it sits next to it: both end the same processes,
# and only one takes the card away. What makes parking safe is that the board
# opened every conversation under an id it remembers, so the next open resumes
# rather than starting the work again from an empty context. That only holds if
# the record survives untouched — `started_at` in particular, which is what tells
# the next start not to type the prompt a second time.
out=$(py "
import json, pathlib, actions.work, todos, backends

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
todos.mark_started(item['id'], 'rocket-work-abc123def456')
before = next(i for i in todos.load() if i['id'] == item['id'])

eng = Fake([Sess('rocket-work-abc123def456', 'abc123def456', 'work')])
backends.current = lambda: eng
res, _ = actions.work.todo_action(pathlib.Path('/repo'), {'action': 'park', 'id': item['id']})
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
backends.current = lambda: eng2
res2, _ = actions.work.todo_action(pathlib.Path('/repo'), {'action': 'park', 'id': item['id']})
print(json.dumps({'idle': res2.message, 'killed': eng2.killed}))
")
[ "$(echo "$out" | sed -n 1p | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["message"]=="parked" and d["killed"]==["rocket-work-abc123def456"] and d["kept"] and d["started_at"] and d["session"] and d["prompt"])')" = "True" ] \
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
workflow.remember_dismissed('467', 'add a second region', ['main', 'converge'])
workflow.remember_dismissed('316', 'dashboard polish', [])
first = [e['pr'] for e in workflow.recently_dismissed()]
# Removing the same pull request twice is one entry, not two, and the newer
# record of what it held wins.
workflow.remember_dismissed('467', 'add a second region', ['main'])
again = [(e['pr'], e['kinds']) for e in workflow.recently_dismissed()]
workflow.forget_dismissed('467')
left = [e['pr'] for e in workflow.recently_dismissed()]
print(json.dumps({'first': first, 'again': again, 'left': left}))
")
[ "$(echo "$out" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(sorted(d["first"])==["316","467"] and d["again"][0]==["467",["main"]] and len(d["again"])==2 and d["left"]==["316"])')" = "True" ] \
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
grep -q '"pins": sorted(' "$BOARD/workflow_poll.py" \
	&& pass "the workflow answer carries the pin list the page reads" \
	|| fail "the workflow answer no longer sends pins, so every pin is written and dropped"

grep -q 'body.pins' "$PAGE_SRC" \
	&& pass "and the page still reads it from there" \
	|| fail "the page no longer reads body.pins"

echo "== a second writer is refused, and the session on screen is named =="

# Every kind but `merge` opens in the branch's own worktree, so two kinds is two
# Claudes in one directory — each with a fixer that commits and a prologue that
# rebases and force-pushes. Measured once at three sessions writing or waiting in
# one tree inside nine hours.
out=$(py "
import actions.common, actions.pr_sessions, todos
from pathlib import Path

class Sess:
    def __init__(self, pr, kind): self.pr, self.kind = pr, kind

class Fake:
    def __init__(self, kinds=(), other=(), screen='⏵⏵ on' + chr(10) + '> ', dirs=None):
        self.sessions = [Sess('9', k) for k in kinds] + list(other)
        self._screen = screen
        self.restarted = []
        self.dirs = dirs or {}
        self.ensured_in = None
    def available(self): return True
    def live(self): return self.sessions
    def launched(self, nm):
        where = self.dirs.get(nm, '$WORK')
        return (Path(where) if where else None, 1)
    def name(self, pr, kind):
        return f'rocket-pr-{pr}' if kind == 'main' else f'rocket-pr-{pr}-{kind}'
    def exists(self, nm): return any(nm == self.name(s.pr, s.kind) for s in self.sessions)
    def screen(self, nm): return self._screen
    def restart(self, pr, cwd, cmd, kind):
        self.restarted.append(kind)
        return self.name(pr, kind)
    def ensure(self, pr, cwd, cmd, kind):
        self.ensured_in = cwd
        return (self.name(pr, kind), False)
    def send(self, name, text): pass
    def wait_until_ready(self, name, timeout): return True

def act(engine, action, cwd=Path('$WORK'), **extra):
    payload = {'pr': '9', 'action': action}
    payload.update(extra)
    try:
        r = actions.pr_sessions.session_action(Path('/main'), payload, cwd=cwd, engine=engine, actions=TOOLBOX)
        return 'ok:' + r.command[0]
    except actions.common.ActionError as exc:
        return 'refused:' + str(exc) + ':retry=' + str(exc.retry)

print('converge-on-review', act(Fake(kinds=['review']), 'converge'))
print('review-on-converge', act(Fake(kinds=['converge']), 'review'))
print('open-on-converge', act(Fake(kinds=['converge']), 'open'))
# The same kind is the session itself, not a collision: opening it attaches.
print('same-kind', act(Fake(kinds=['converge']), 'converge'))
# A work session is keyed by a todo id and never by a pull request number.
print('work-ignored', act(Fake(other=[Sess('abc123def456', 'work')]), 'converge'))
print('nothing-live', act(Fake(), 'converge'))
# A main session opened before the branch had a worktree stands somewhere else,
# and holds nothing in this tree. One whose directory cannot be read still counts.
print('main-elsewhere', act(Fake(kinds=['main'], dirs={'rocket-pr-9': '/elsewhere'}), 'converge'))
print('main-unknown', act(Fake(kinds=['main'], dirs={'rocket-pr-9': ''}), 'converge'))
# A pull request whose base is another open pull request's branch is not
# converged until it targets the trunk. Reopening a saved converge stays the
# operator's call, and a pull request on the trunk is untouched.
stack = [
    {'number': 9, 'branch': 'feat/top', 'base': 'feat/below'},
    {'number': 8, 'branch': 'feat/below', 'base': 'dev'},
]
def act_in(pulls, action):
    try:
        r = actions.pr_sessions.session_action(Path('/main'), {'pr': '9', 'action': action}, cwd=Path('$WORK'), engine=Fake(), pulls=pulls, actions=TOOLBOX)
        return 'ok:' + r.command[0]
    except actions.common.ActionError as exc:
        return 'refused:' + str(exc)
print('stacked-converge', act_in(stack, 'converge'))
print('stacked-review', act_in(stack, 'review'))
print('retargeted', act_in([{'number': 9, 'branch': 'feat/top', 'base': 'dev'}, stack[1]], 'converge'))
print('below-merged', act_in([stack[0], dict(stack[1], state='MERGED')], 'converge'))
# With no worktree, a session opens in the main checkout, never in whatever tree
# the board itself was started from.
todos.main_checkout = lambda root: Path('/checkout')
fake = Fake()
act(fake, 'open', cwd=None)
print('no-worktree-opens-in', fake.ensured_in)
")
echo "$out" | contains "^converge-on-review refused:#9's review session is already in that worktree" \
	&& pass "converge refuses to stand beside a live review, and names it" || fail "collide: $out"
echo "$out" | contains "^review-on-converge refused:#9's converge session is already" \
	&& pass "and review refuses the same way against a live converge" || fail "reverse: $out"
echo "$out" | contains "^open-on-converge refused:" \
	&& pass "opening a second kind is refused too — it is a writer, not a window" || fail "open: $out"
echo "$out" | contains "^converge-on-review .*retry=False" \
	&& pass "and the refusal offers no override, unlike replacing your own session" || fail "retry: $out"
echo "$out" | contains "^same-kind ok:rocket-pr-9-converge" \
	&& pass "a live session of the same kind is not a collision" || fail "same: $out"
echo "$out" | contains "^work-ignored ok:" \
	&& pass "a work session never holds a pull request's worktree" || fail "work: $out"
echo "$out" | contains "^nothing-live ok:" \
	&& pass "and an empty tree opens as it always did" || fail "empty: $out"
echo "$out" | contains "^main-elsewhere ok:rocket-pr-9-converge" \
	&& pass "a session standing in another directory does not hold this worktree" || fail "elsewhere: $out"
echo "$out" | contains "^main-unknown refused:#9's main session is already" \
	&& pass "and one whose directory cannot be read is still counted" || fail "unknown: $out"
echo "$out" | contains "^stacked-converge refused:#9 is stacked on #8 (feat/below)" \
	&& pass "a stacked pull request is not converged, and the refusal names the one below" || fail "stacked: $out"
echo "$out" | contains "^stacked-review ok:" \
	&& pass "a review of a stacked pull request still opens" || fail "stacked review: $out"
echo "$out" | contains "^retargeted ok:rocket-pr-9-converge" \
	&& pass "once it targets the trunk it converges as usual" || fail "retargeted: $out"
echo "$out" | contains "^below-merged ok:rocket-pr-9-converge" \
	&& pass "and a base whose pull request is no longer open is not a stack" || fail "merged below: $out"
echo "$out" | contains -x "no-worktree-opens-in /checkout" \
	&& pass "a pull request with no worktree opens its session in the main checkout, not the board's own tree" \
	|| fail "fallback: $out"

echo
echo "== replacing a busy session is refused, and can be insisted past =="

# A fresh review or converge is a replacement, and the replacing is the point —
# so an idle session is still replaced silently. What must not happen silently is
# a run working for forty minutes ended by a second press of the button that
# started it, with its conversation orphaned under an overwritten id.
out=$(py "
import actions.common, actions.pr_sessions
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
        return f'rocket-pr-{pr}' if kind == 'main' else f'rocket-pr-{pr}-{kind}'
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

def act(engine, **extra):
    payload = {'pr': '9', 'action': 'converge'}
    payload.update(extra)
    try:
        actions.pr_sessions.session_action(Path('/main'), payload, cwd=Path('$WORK'), engine=engine, actions=TOOLBOX)
        return 'ok:' + ','.join(engine.restarted)
    except actions.common.ActionError as exc:
        return 'refused:' + str(exc) + ':retry=' + str(exc.retry)

print('busy', act(Fake(kinds=['converge'], screen=working)))
print('menu', act(Fake(kinds=['converge'], screen=menu)))
print('idle', act(Fake(kinds=['converge'], screen=resting)))
print('forced', act(Fake(kinds=['converge'], screen=working), force=True))
print('unreadable', act(Fake(kinds=['converge'], screen='')))
print('absent', act(Fake(screen=working)))
")
echo "$out" | contains "^busy refused:#9's converge session is busy: it is working.*retry=True" \
	&& pass "a working session is not replaced, and the refusal says it may be insisted past" \
	|| fail "busy: $out"
echo "$out" | contains "^menu refused:.*waiting on a choice" \
	&& pass "nor is one holding a question somebody still has to answer" || fail "menu: $out"
echo "$out" | contains "^idle ok:converge" \
	&& pass "an idle session is replaced silently, so re-review keeps its single press" \
	|| fail "idle: $out"
echo "$out" | contains "^forced ok:converge" \
	&& pass "and a second deliberate press replaces a working one" || fail "force: $out"
echo "$out" | contains "^unreadable refused:" \
	&& pass "a screen that cannot be read refuses rather than destroying" || fail "unreadable: $out"
echo "$out" | contains "^absent ok:converge" \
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
import actions.common, actions.pr_sessions, workflow
from pathlib import Path

class Sess:
    def __init__(self, pr, kind): self.pr, self.kind = pr, kind

class Fake:
    def available(self): return True
    def live(self): return []
    def exists(self, nm): return False
    def screen(self, nm): return ''
    def ensure(self, pr, cwd, cmd, kind): return ('rocket-pr-9-converge', False)
    def restart(self, pr, cwd, cmd, kind): return 'rocket-pr-9-converge'
    def send(self, name, text): pass
    def wait_until_ready(self, name, timeout): return True

workflow.set_claude_id('78', 'converge', 'first')
workflow.set_claude_id('78', 'converge', 'second')
for cid, label in (('; rm -rf /', 'injected'), ('never-existed', 'unknown')):
    try:
        actions.pr_sessions.session_action(Path('/main'),
            {'pr': '78', 'action': 'reopen-converge', 'cid': cid},
            cwd=Path('$WORK'), engine=Fake())
        print(label + ' ACCEPTED')
    except actions.common.ActionError as exc:
        print(label + ' refused:' + str(exc))
")
echo "$out" | contains "^injected refused:.*not one this session replaced" \
	&& pass "an id the board never wrote is refused before it reaches a command line" \
	|| fail "injected: $out"
echo "$out" | contains "^unknown refused:" \
	&& pass "and so is one that simply is not in the list" || fail "unknown: $out"

# Bringing one back has to land on it. Ensuring the session attached to the one
# already running, which is nearly always there, so the button reopened the
# current conversation every time.
out=$(HOME="$WORK/bringback-home" py "
import actions.claude, actions.common, actions.pr_sessions, time, workflow
from pathlib import Path

class Fake:
    def __init__(self, view): self.view, self.calls = view, []
    def available(self): return True
    def live(self): return []
    def exists(self, nm): return True
    def screen(self, nm): return self.view
    def ensure(self, pr, cwd, cmd, kind): self.calls.append(('ensure', cmd)); return ('rocket-pr-79-converge', False)
    def restart(self, pr, cwd, cmd, kind): self.calls.append(('restart', cmd)); return 'rocket-pr-79-converge'
    def send(self, name, text): pass
    def wait_until_ready(self, name, timeout): return True

tree = Path('$WORK')
for cid in ('older', 'newer'):
    workflow.set_claude_id('79', 'converge', cid)
    path = actions.claude._conversation_path(tree, cid)
    path.parent.mkdir(parents=True, exist_ok=True); path.write_text('{}\\n')
before = time.time()
workflow.set_claude_id('79', 'converge', 'current')
RESTING = '────\\n❯\\n────\\n  ⏵⏵ bypass permissions on'
busy = Fake('⏺ working')
try:
    actions.pr_sessions.session_action(Path('/main'), {'pr': '79', 'action': 'reopen-converge', 'cid': 'older'},
                           cwd=tree, engine=busy)
    print('busy ACCEPTED')
except actions.common.ActionError as exc:
    print('busy refused', exc.retry, busy.calls, workflow.claude_id('79', 'converge'))
idle = Fake(RESTING)
actions.pr_sessions.session_action(Path('/main'), {'pr': '79', 'action': 'reopen-converge', 'cid': 'older'},
                       cwd=tree, engine=idle)
kind, cmd = idle.calls[-1]
print('restarted', kind, '--resume older' in cmd)
print('current', workflow.claude_id('79', 'converge'), workflow.superseded_ids('79', 'converge'))
at = workflow._load('79').get('superseded_at') or {}
print('when', sorted(at) == ['current', 'newer'], at['current'] >= before)
")
echo "$out" | contains -x "busy refused True \[\] current" \
	&& pass "bringing one back over a busy session asks first, and changes nothing" \
	|| fail "busy bring-back: $out"
echo "$out" | contains -x "restarted restart True" \
	&& pass "bringing one back restarts the session on that conversation, never attaches to the current one" \
	|| fail "bring-back restart: $out"
echo "$out" | contains -x "current older \['current', 'newer'\]" \
	&& pass "and it becomes the current one, with the one it displaced first in the list" \
	|| fail "bring-back swap: $out"
echo "$out" | contains -x "when True True" \
	&& pass "each listed conversation carries when it was replaced, and only listed ones do" \
	|| fail "replaced-at: $out"

echo "== a dismissal remembers the branch its restore will need =="

# The kinds that need a worktree (`converge`, `rebase`) will not create one, and
# the worktree is only findable by branch. A dismissed pull request is merged or
# closed, so it has already left the open list the board resolves worktrees
# from — which is why the restore found nothing every time and refused, while
# the tree sat on disk the whole while.
out=$(py "
import json, workflow
workflow.remember_dismissed('948', 'twelve regional data bundles', ['converge'],
                            branch='feat/regional-bundle-packs')
workflow.remember_dismissed('4467', 'older one', ['main'])
held = {str(e['pr']): e for e in workflow.recently_dismissed()}
print(json.dumps({
    'branch': held['948'].get('branch'),
    'kinds': held['948'].get('kinds'),
    'absent': held['4467'].get('branch'),
    'has_key': 'branch' in held['4467'],
}))
")
[ "$(echo "$out" | python3 -c 'import json,sys; print(json.load(sys.stdin)["branch"])')" = "feat/regional-bundle-packs" ] \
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
    pull = server.Board.pull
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

resolve = server.BoardHandler._pull_worktree
trees = [{'branch': 'feat/regional-bundle-packs', 'path': '/tmp/regional-packs'},
         {'branch': 'other', 'path': '/tmp/other'}]

# 1. the open list still wins, and costs no GitHub call
gh = Gh('feat/regional-bundle-packs')
open_list = [{'number': 948, 'worktree': '/tmp/from-open-list'}]
print('open', resolve(None, Board(open_list, trees, gh), '948'), gh.asked)

# 2. the remembered branch, with no open entry
gh = Gh(None)
print('remembered', resolve(None, Board([], trees, gh), '948',
                            'feat/regional-bundle-packs'), gh.asked)

# 3. no remembered branch: GitHub's own record heals it
gh = Gh('feat/regional-bundle-packs')
print('healed', resolve(None, Board([], trees, gh), '948'), gh.asked)

# nothing anywhere is None, never a guess at a neighbouring tree
gh = Gh('feat/branch-with-no-tree')
print('none', resolve(None, Board([], trees, gh), '948'))
print('nogh', resolve(None, Board([], trees, None), '948'))

# 4. a pull opened after the snapshot: in neither cached list, so its branch
# comes from GitHub and its worktree from git itself
class Git:
    def __init__(self, trees, fail=False):
        self.trees, self.fail, self.asked = trees, fail, 0
    def path_of(self, branch):
        self.asked += 1
        if self.fail:
            raise RuntimeError('git could not be read')
        return self.trees.get(branch)
fresh = Board([], trees, Gh('fix/retry-backoff'))
fresh.worktrees = Git({'fix/retry-backoff': '/tmp/share-take-in'})
print('fresh', resolve(None, fresh, '431'), fresh.worktrees.asked)
listed = Board([{'number': 431, 'branch': 'fix/retry-backoff'}], [], Gh(None))
listed.worktrees = Git({'fix/retry-backoff': '/tmp/share-take-in'})
print('listed', resolve(None, listed, '431'), listed.github.asked)
broken = Board([], trees, Gh('fix/retry-backoff'))
broken.worktrees = Git({}, fail=True)
print('broken', resolve(None, broken, '431'))

# and opening its session hands that worktree to the action, not None
seen = []
server.session_action = lambda root, payload, cwd=None, pulls=None, **_: (
    seen.append(cwd) or types.SimpleNamespace(ok=True, message='', command=['pr-431-converge']))
fresh.cfg = types.SimpleNamespace(repo_root=pathlib.Path('/tmp'), actions=None)
fresh.forget_sessions = lambda: None
handler = types.SimpleNamespace(server=types.SimpleNamespace(board=fresh))
handler._pull_worktree = lambda *a: server.BoardHandler._pull_worktree(handler, *a)
handler._json = lambda status, body: None
handler._reply = lambda *a: server.BoardHandler._reply(handler, *a)
server.BoardHandler._session(handler, {'pr': '#431', 'action': 'converge'})
print('session', seen)
" 2>&1)
echo "$out" | contains "^open /tmp/from-open-list 0" \
	&& pass "an open pull request still resolves from the open list, with no GitHub call" \
	|| fail "open list route: $out"
echo "$out" | contains "^remembered /tmp/regional-packs 0" \
	&& pass "a dismissed one resolves from the branch it recorded, still offline" \
	|| fail "remembered route: $out"
echo "$out" | contains "^healed /tmp/regional-packs 1" \
	&& pass "and one dismissed before branches were recorded is healed from GitHub" \
	|| fail "heal route: $out"
echo "$out" | contains "^none None" \
	&& pass "a branch with no worktree resolves to nothing rather than a neighbouring tree" \
	|| fail "miss route: $out"
echo "$out" | contains "^nogh None" \
	&& pass "and a board with no GitHub provider answers rather than raising" \
	|| fail "no-provider route: $out"
echo "$out" | contains "^fresh /tmp/share-take-in 1" \
	&& pass "a pull opened after the snapshot resolves its worktree from GitHub's branch and git's own list" \
	|| fail "fresh pull route: $out"
echo "$out" | contains "^listed /tmp/share-take-in 0" \
	&& pass "a listed pull whose worktree is newer than the snapshot is found without asking GitHub" \
	|| fail "listed pull route: $out"
echo "$out" | contains "^broken None" \
	&& pass "a failed git read answers nothing rather than raising" \
	|| fail "git failure route: $out"
echo "$out" | contains "^session \[PosixPath('/tmp/share-take-in')\]" \
	&& pass "and converge on a pull opened a moment ago gets its worktree" \
	|| fail "session route: $out"

# path_of reads git's own list, so a worktree made after the snapshot is found.
# The fixture's git runs with every GIT_* variable dropped, since a hook running
# this test sets them and git would otherwise act on the real repository.
out=$(PYTHONPATH="$BOARD" python3 -c "
import os, pathlib, shutil, subprocess
from providers.worktrees import WorktreeProvider
env = {k: v for k, v in os.environ.items() if not k.startswith('GIT_')}
root = pathlib.Path('$WORK/wt-real'); fresh = pathlib.Path('$WORK/wt-real-fresh')
shutil.rmtree(root, ignore_errors=True); shutil.rmtree(fresh, ignore_errors=True); root.mkdir(parents=True)
git = lambda *a: subprocess.run(['git', '-C', str(root), *a], env=env, check=True, capture_output=True)
git('init', '-q', '-b', 'main')
git('-c', 'user.name=t', '-c', 'user.email=t@t', 'commit', '-q', '--allow-empty', '-m', 'init')
git('worktree', 'add', '-q', '-b', 'fix/fresh', str(fresh))
for k in [k for k in os.environ if k.startswith('GIT_')]:
    del os.environ[k]
p = WorktreeProvider(root, None, 'main')
print(p.path_of('fix/fresh') == str(fresh.resolve()), p.path_of('fix/none'))
" 2>&1)
[ "$out" = "True None" ] \
	&& pass "path_of finds a branch's worktree in git's own list, and nothing for a branch without one" \
	|| fail "path_of: $out"

echo "== a merged pull request is put back even though its worktree is gone =="
# A PR merged, the merge tore its worktree down, and "put back" then refused:
# its card is drawn only from its converge session, converge needs the branch's
# worktree, and Claude resumes a conversation only from the folder it ran in.
# The folder is recreated empty, so the conversation comes back whole without
# the code it was about.
expect() { echo "$out" | contains -xF -- "$1" && pass "$2" || fail "$2: $out"; }
mkdir -p "$WORK/h5"
out=$(HOME="$WORK/h5" PYTHONPATH="$BOARD" python3 -c "
import json, pathlib, sys, types
sys.argv = ['board']
import actions.claude, actions.common, server, state, workflow
state.adopt(pathlib.Path('$WORK/h5/state'))
gone = pathlib.Path('$WORK/h5/wt/colocated-occurrence-rows')
cid = 'merged-converge-cid'
transcript = actions.claude._conversation_path(gone, cid)
transcript.parent.mkdir(parents=True, exist_ok=True)
transcript.write_text(json.dumps({'type': 'user', 'cwd': str(gone)}) + chr(10))
workflow.set_claude_id('542', 'converge', cid)
workflow.remember_dismissed('542', 'a merged fix', ['converge'], 'fix/duplicate-rows')

# The lookup that only ever answered for a folder still on disk is unchanged.
print('existing', actions.claude.conversation_cwd(cid), actions.claude.conversation_cwd(cid, existing_only=False) == gone)

opened = []
def fake_session_action(root, payload, cwd=None):
    # converge refuses exactly as the real one does without a worktree
    if not (cwd and cwd.is_dir()):
        raise actions.common.ActionError('converge needs the branch' + chr(39) + 's worktree and this pull request has none')
    opened.append((payload['action'], cwd))
server.session_action = fake_session_action

class Board:
    github = None
    cfg = types.SimpleNamespace(repo_root=pathlib.Path('$WORK/h5'))
    pull = server.Board.pull
    def snapshot(self): return {'pulls': [], 'worktrees': []}
    def forget_sessions(self): pass
replies = []
handler = types.SimpleNamespace(server=types.SimpleNamespace(board=Board()))
handler._RESTORE_ACTIONS = server.BoardHandler._RESTORE_ACTIONS
handler._pull_worktree = lambda *a: server.BoardHandler._pull_worktree(handler, *a)
handler._recreate_conversation_folder = server.BoardHandler._recreate_conversation_folder
handler._json = lambda status, body: replies.append(body)
try:
    server.BoardHandler._restore_pr(handler, {'pr': '542'})
    print('restored', opened == [('reopen-converge', gone)], gone.is_dir(), list(gone.iterdir()) == [])
    print('told', 'without the branch' in replies[0]['message'], workflow.recently_dismissed() == [])
except actions.common.ActionError as exc:
    print('refused', exc)

# A folder that is already there is used as it is, never emptied.
kept = pathlib.Path('$WORK/h5/kept'); kept.mkdir(); (kept / 'note.txt').write_text('mine')
cid2 = 'kept-cid'
t2 = actions.claude._conversation_path(kept, cid2); t2.parent.mkdir(parents=True, exist_ok=True)
t2.write_text(json.dumps({'type': 'user', 'cwd': str(kept)}) + chr(10))
workflow.set_claude_id('77', 'converge', cid2)
got = server.BoardHandler._recreate_conversation_folder('77', {'kinds': ['converge']})
print('kept', got == kept, (kept / 'note.txt').read_text())
print('nothing', server.BoardHandler._recreate_conversation_folder('78', {'kinds': ['converge']}))
" 2>&1)
expect "existing None True" "a lookup of a gone folder still answers nothing unless asked to name it"
expect "restored True True True" "a merged pull request whose worktree is gone comes back, its conversation in a recreated empty folder"
expect "told True True" "the board says the code is not there, and the card leaves the removed list"
expect "kept True mine" "a folder already on disk is used as it is, never emptied"
expect "nothing None" "a pull request with no remembered conversation gets no folder"

echo "== an account switch moves running sessions over, and only ones at rest =="
# A switch swaps the login a new Claude reads. A running Claude keeps the token
# it holds for hours, so the board restarts each session on its own conversation
# once it is at rest. What must never happen is a restart that throws away work:
# a turn still running, something backgrounded under the Claude, a typed prompt,
# a menu awaiting a choice, or a conversation that does not exist on disk.
REST='────
❯
────
  ⏵⏵ bypass permissions on'
WORKING='────
❯
────
  ⏵⏵ bypass permissions on
⏺ Running cargo build'
MENU='Pick one
  1. yes
Enter to select · Esc to cancel
────
❯
────
  ⏵⏵ bypass permissions on'
DRAFT='────
❯ fix the tile cache
────
  ⏵⏵ bypass permissions on'
out=$(REST="$REST" WORKING="$WORKING" MENU="$MENU" DRAFT="$DRAFT" py "
import os, account_moves as m
at = dict(ended=False, running_claude=True, conversation=True, tree=True, reader=False, turn_open=False,
          busy_below=False, screen=os.environ['REST'], at_rest=True)
def v(**over):
    return m.decide(**{**at, **over})[0]
print('rest', v())
print('ended', v(ended=True))
print('noclaude', v(running_claude=False))
print('noconv', v(conversation=False))
print('notree', v(tree=False))
print('reader', v(reader=True))
print('below', v(busy_below=True))
print('midturn', v(turn_open=True))
print('unread', v(turn_open=None))
print('working', v(screen=os.environ['WORKING']))
print('menu', v(screen=os.environ['MENU']))
print('draft', v(screen=os.environ['DRAFT']))
print('fresh', v(at_rest=False))
# The reason for a session that can never move must not read like a wait.
print('order', v(conversation=False, busy_below=True, reader=True))
")
expect() { echo "$out" | contains -xF -- "$1" && pass "$2" || fail "$2: $out"; }
expect "rest move" "a session at an empty prompt with nothing running under it is moved"
expect "ended done" "one whose Claude has exited needs nothing, it starts on the new login when opened"
expect "noclaude done" "and so does one with no Claude running in it at all"
expect "noconv leave" "one with no saved conversation is never restarted, since that would empty it"
expect "notree leave" "nor one whose folder is gone, since the restart would kill it and start nothing"
expect "reader wait" "one open in the board waits until nobody is reading it"
expect "below wait" "one with anything still running under its Claude waits, whatever the screen says"
expect "midturn wait" "one whose conversation is in the middle of a turn waits, whatever the screen and process table say"
expect "unread wait" "and one whose conversation cannot be read waits too, since not knowing is not at rest"
expect "working wait" "one mid-turn waits"
expect "menu wait" "one sitting on a menu waits, since its question would be lost"
expect "draft wait" "one with a typed but unsent prompt waits"
expect "fresh wait" "one that has only just finished waits until it has been at rest a while"
expect "order leave" "a session that can never move says so, rather than promising a wait"

out=$(py "
import account_moves as m
print('empty', m.typed_but_not_sent('────' + chr(10) + '❯ ' + chr(10) + '────'))
print('typed', m.typed_but_not_sent('❯ run the gate'))
rows = [
    {'pid': 1, 'ppid': 0, 'command': 'bash -lc claude'},
    {'pid': 2, 'ppid': 1, 'command': 'claude --permission-mode bypassPermissions --model opus --resume abc'},
    {'pid': 10, 'ppid': 0, 'command': 'bash -lc claude'},
    {'pid': 11, 'ppid': 10, 'command': '/opt/bin/claude --resume def'},
    {'pid': 12, 'ppid': 11, 'command': 'bash -c make check'},
    {'pid': 20, 'ppid': 0, 'command': 'bash'},
    {'pid': 30, 'ppid': 0, 'command': 'bash -lc claude'},
    {'pid': 31, 'ppid': 30, 'command': 'claude --resume ghi'},
    {'pid': 32, 'ppid': 31, 'command': '/Users/x/.rustup/toolchains/stable/bin/rust-analyzer'},
    {'pid': 33, 'ppid': 32, 'command': 'rust-analyzer-proc-macro-srv'},
    {'pid': 34, 'ppid': 31, 'command': 'caffeinate -i -t 300'},
]
c, busy = m.claude_under(rows, 1); print('quiet', c['pid'], busy)
c, busy = m.claude_under(rows, 10); print('busy', c['pid'], busy)
c, busy = m.claude_under(rows, 20); print('none', c, busy)
c, busy = m.claude_under(rows, 30); print('helpers', c['pid'], busy)
print('model', m.model_of(rows[1]['command']), m.model_of('claude --model=sonnet'), m.model_of('claude'))
")
expect "empty False" "an empty input box is not a draft"
expect "typed True" "and text left in it is"
expect "quiet 2 False" "a Claude with nothing under it is at rest"
expect "busy 11 True" "a Claude with a build running under it is not, and is found by its path too"
expect "none None False" "a shell with no Claude in it is recognised as such"
expect "helpers 31 False" "a language server or caffeinate under a Claude is not work, or the session would never move"
expect "model opus sonnet None" "the model a running Claude was launched with is carried over"

out=$(py "
import time, account_moves as m
m.begin('work', ['a', 'b', 'c', 'd'])
m.settle(moved=['a'], done=['b'], left={'c': 'no conversation'})
r = m.pending()
print('open', r['sessions'], r['moved'], [l['name'] for l in r['left']], r['finished_at'] is None)
m.settle(moved=['d'])
r = m.pending()
print('finished', r['sessions'], sorted(r['moved']), r['finished_at'] is not None)
rec = m._read(); rec['finished_at'] = time.time() - m.SHOWN_AFTER_FINISH_SECONDS - 1; m._write(rec)
print('expired', m.pending())
m.begin('home', ['a', 'd'])
print('replaced', m.pending()['account'], m.pending()['sessions'], m.pending()['moved'])
")
expect "open ['d'] ['a'] ['c'] True" "a move settles each session as moved, needing nothing, or left, and stays open"
expect "finished [] ['a', 'd'] True" "it finishes when the last one settles"
expect "expired None" "and stops being reported a while after"
expect "replaced home ['a', 'd'] []" "a second switch replaces the move, since every live session is owed one again"

# Never `--session-id`: an absent conversation must refuse, not become an empty one.
mkdir -p "$WORK/home"
out=$(HOME="$WORK/home" py "
import actions.accounts, actions.claude, sessions, workflow
from pathlib import Path
tree = Path('$WORK/tree'); tree.mkdir(exist_ok=True)
s = sessions.Session(name='rocket-pr-77', pr='77', kind='main', touched=0.0)
print('nocid', actions.accounts.move_command(s, tree, tree, 'opus'))
workflow.set_claude_id('77', 'main', 'cid-77')
print('nofile', actions.accounts.move_command(s, tree, tree, 'opus'))
path = actions.claude._conversation_path(tree, 'cid-77'); path.parent.mkdir(parents=True); path.write_text('{}')
cmd, where = actions.accounts.move_command(s, tree, tree, 'opus')
print('resume', '--resume cid-77' in cmd, '--session-id' in cmd, '--model opus' in cmd, where == tree)
print('badmodel', ';' in actions.accounts.move_command(s, tree, tree, 'opus; rm -rf /')[0])
")
expect "nocid None" "a session with no remembered conversation cannot be moved"
expect "nofile None" "nor one whose conversation is not on disk, rather than being emptied"
expect "resume True False True True" "a movable one resumes its own conversation, on its own model, where it lives"
expect "badmodel False" "a model read off a command line never reaches the shell unchecked"

# The switch itself: every live session is owed a move, and a switch to the
# account already in use moves nothing.
out=$(py "
import actions.accounts, backends, sessions, account_moves as m
class Provider:
    def __init__(self): self.used = []
    def read(self):
        return {'accounts': [{'name': 'home', 'logged_in': True, 'active': True},
                             {'name': 'work', 'logged_in': True, 'active': False}]}
    def use(self, name): self.used.append(name); return 'switched'
class Engine:
    def live(self):
        return [sessions.Session(name=n, pr='1', kind='main', touched=0.0) for n in ('rocket-pr-1', 'rocket-work-abcd')]
backends.current = lambda: Engine()
p = Provider()
r = actions.accounts.account_action(p, {'op': 'use', 'name': 'work'})
print('switch', p.used, m.pending()['account'], m.pending()['sessions'], '2 running sessions' in r.message)
p.used.clear()
r = actions.accounts.account_action(p, {'op': 'use', 'name': 'home'})
print('same', p.used, 'already' in r.message, m.pending()['account'])
")
expect "switch ['work'] work ['rocket-pr-1', 'rocket-work-abcd'] True" \
	"a switch owes every running session a move and says how many"
expect "same [] True work" "switching to the account already in use changes nothing"

# While a session restarts, nothing may be typed into it or open a second one.
out=$(py "
import actions.common, actions.pr_sessions, actions.work, backends, backlog, sessions, account_moves as m
from pathlib import Path
class Engine:
    def available(self): return True
    def live(self): return [sessions.Session(name='rocket-pr-5', pr='5', kind='main', touched=0.0)]
    def exists(self, name): return True
    def exited(self, name): return False
    def screen(self, name): return ''
    def ensure(self, *a, **k): raise AssertionError('reached the session while it was restarting')
    def send(self, *a, **k): raise AssertionError('typed into a restarting session')
backends.current = lambda: Engine()
m.claim('rocket-pr-5')
try:
    actions.pr_sessions.session_action(Path('$WORK'), {'pr': '5', 'action': 'open'})
    print('session NO-ERROR')
except actions.common.ActionError as e:
    print('session', 'restarting' in str(e))
subject = 'pr-5'
backlog.add(subject, 'queued prompt')
try:
    actions.work._backlog_run(subject, True)
    print('backlog NO-ERROR')
except actions.common.ActionError as e:
    print('backlog', 'restarting' in str(e), len(backlog.load(subject)['items']))
m.release('rocket-pr-5')
")
expect "session True" "opening a session while it restarts is refused, so a second one cannot appear"
expect "backlog True 1" "and a queued prompt is not sent into it even when forced, and stays queued"

# The pass on the workflow poll: one restart at a time, off the request thread,
# with every session it leaves alone named and the reason given.
out=$(REST="$REST" WORKING="$WORKING" py "
import os, threading, time, types
import json, account_mover, sessions, account_moves as m
from pathlib import Path

moved = []
gate = threading.Event()
def fake_move(engine, sess, repo_root, launched_in, claude_command):
    gate.wait(5)
    moved.append((sess.name, claude_command))
account_mover.move_session = fake_move
account_mover.move_command = lambda sess, where, root, model: ('cmd', where)
closed_turn = json.dumps({'type': 'assistant', 'message': {'stop_reason': 'end_turn'}}) + chr(10)
def transcript_of(sess, where, root):
    path = Path('$WORK') / ('transcript-' + sess.name + '.jsonl')
    if not path.exists():
        path.write_text(closed_turn)
    return path
account_mover.conversation_file = transcript_of

names = ['rocket-pr-1', 'rocket-pr-2', 'rocket-pr-3', 'rocket-pr-4']
live = [sessions.Session(name=n, pr=n.rsplit('-', 1)[1], kind='main', touched=0.0) for n in names[:3]]
pid = {n: 100 * (i + 1) for i, n in enumerate(names)}
rows = []
for n in names[:3]:
    rows += [{'pid': pid[n], 'ppid': 1, 'command': 'bash'},
             {'pid': pid[n] + 1, 'ppid': pid[n], 'command': 'claude --model opus --resume x'}]
rows.append({'pid': pid['rocket-pr-3'] + 2, 'ppid': pid['rocket-pr-3'] + 1, 'command': 'cargo build'})
m.process_table = lambda: rows

class Engine:
    def launched(self, name): return (Path('$WORK'), pid[name])
class Terms:
    def get(self, name): return None
    def close(self, name): pass
class Board:
    cfg = types.SimpleNamespace(repo_root=Path('$WORK'))
    def forget_sessions(self): pass
handler = types.SimpleNamespace(server=types.SimpleNamespace(
    terminals=Terms(), board=Board(), move_waiting={}))
facts = {
    'rocket-pr-1': (False, 0.0, os.environ['REST']),
    'rocket-pr-2': (False, 0.0, os.environ['REST']),
    'rocket-pr-3': (False, 0.0, os.environ['REST']),
}
waiting = {n: 1.0 for n in facts}
m.begin('work', names)
advance = account_mover.advance_account_move
account_mover.owe_login_restarts = lambda *a: None

first = advance(handler.server, Engine(), live, facts, waiting)
print('first', sorted(first['waiting'].items()))
print('gone', 'rocket-pr-4' not in m.pending()['sessions'])
second = advance(handler.server, Engine(), live, facts, waiting)
print('overlap', len([v for v in second['waiting'].values() if v == 'restarting now']))
gate.set()
deadline = time.time() + 5
while time.time() < deadline and not (moved and not m.is_moving(moved[0][0])):
    time.sleep(0.02)
print('moved', moved, m.pending()['moved'])
third = advance(handler.server, Engine(), live, facts, waiting)
gate.set()
deadline = time.time() + 5
while time.time() < deadline and len(moved) < 2:
    time.sleep(0.02)
time.sleep(0.1)
print('next', [n for n, _ in moved], sorted(m.pending()['sessions']))
# A process table that could not be read, or a session whose root could not
# be, is no evidence that its Claude has gone, so nothing is settled.
m.process_table = lambda: None
blind = advance(handler.server, Engine(), live, facts, waiting)
print('blind', sorted(m.pending()['sessions']), blind['waiting'].get('rocket-pr-3'))
m.process_table = lambda: rows
class Rootless:
    def launched(self, name): return (Path('$WORK'), None)
rootless = advance(handler.server, Rootless(), live, facts, waiting)
print('rootless', sorted(m.pending()['sessions']), rootless['waiting'].get('rocket-pr-3'))
")
expect "first [('rocket-pr-1', 'restarting now'), ('rocket-pr-2', 'waiting for another session to finish moving'), ('rocket-pr-3', 'it is still running something in the background')]" \
	"the first session at rest restarts, the next waits its turn, and a busy one says why"
expect "gone True" "a session that is no longer running is settled rather than waited on"
expect "overlap 1" "a poll while a restart is in flight starts no second one"
expect "moved [('rocket-pr-1', 'claude --model opus --resume x')] ['rocket-pr-1']" \
	"the restart runs off the request thread and is recorded once it lands"
expect "next ['rocket-pr-1', 'rocket-pr-2'] ['rocket-pr-3']" \
	"the next poll moves the next one, and the busy session is still owed its move"
expect "blind ['rocket-pr-3'] what is running in it could not be read" \
	"a process table that could not be read settles nothing and says why"
expect "rootless ['rocket-pr-3'] what is running in it could not be read" \
	"and neither does a session whose root could not be read"

echo "== a move never cuts a turn off =="
# The moves that interrupted sessions all killed one in the middle of a turn:
# a tool result filed, the next model call in flight, no child process running
# and nothing on screen the pass read as work. One converge was killed
# 1.7s after its `gh pr merge` result landed. The transcript is what knows a
# turn is open, so the verdict asks it, and the thread that kills asks again.
out=$(py "
import json, os, pathlib, account_moves as m
d = pathlib.Path('$WORK/turns'); d.mkdir(exist_ok=True)
def t(name, *entries):
    p = d / name
    p.write_text(''.join(json.dumps(e) + chr(10) for e in entries))
    return p
end = {'type': 'assistant', 'message': {'stop_reason': 'end_turn'}}
tool = {'type': 'assistant', 'message': {'stop_reason': 'tool_use'}}
result = {'type': 'user', 'message': {'content': [{'type': 'tool_result'}]}}
noise = [{'type': 'attachment'}, {'type': 'system'}, {'type': 'ai-title'}]
print('answered', m.turn_open(t('a', result, end, *noise)))
print('result', m.turn_open(t('b', end, tool, result, *noise)))
print('calling', m.turn_open(t('c', end, tool)))
print('synthetic', m.turn_open(t('d', result, {'type': 'assistant', 'message': {'stop_reason': 'stop_sequence', 'model': '<synthetic>'}})))
print('prompt', m.turn_open(t('e', end, {'type': 'user', 'message': {'content': 'go'}})))
# Esc files a marker after the open turn it ends; a local command files entries
# the model never answers. Neither starts a turn, and a real prompt after either does.
denied = {'type': 'user', 'message': {'content': [{'type': 'tool_result', 'is_error': True}]}}
esc = {'type': 'user', 'message': {'content': [{'type': 'text', 'text': '[Request interrupted by user for tool use]'}]}}
local = [{'type': 'user', 'isMeta': True, 'message': {'content': '<local-command-caveat>Caveat</local-command-caveat>'}},
         {'type': 'user', 'message': {'content': '<command-name>/model</command-name>'}},
         {'type': 'user', 'message': {'content': '<local-command-stdout>Set model</local-command-stdout>'}}]
go = {'type': 'user', 'message': {'content': 'go'}}
print('interrupted', m.turn_open(t('e1', end, tool, denied, esc, *noise)))
print('local', m.turn_open(t('e2', end, *local, *noise)))
print('reprompted', m.turn_open(t('e3', end, tool, denied, esc, go)), m.turn_open(t('e4', end, *local, go)))
# A background task's notification is queued before it becomes a turn.
print('queued', m.turn_open(t('f', end, {'type': 'queue-operation', 'operation': 'enqueue'})))
print('dropped', m.turn_open(t('g', end, {'type': 'queue-operation', 'operation': 'enqueue'},
                                {'type': 'queue-operation', 'operation': 'remove'})))
print('subagent', m.turn_open(t('h', end, dict(result, isSidechain=True))))
print('missing', m.turn_open(d / 'nope'), m.turn_open(t('i')))
# A transcript far larger than the tail is read from its end.
big = t('j', *([result] * 3), end)
with big.open('r+') as fh:
    body = fh.read(); fh.seek(0)
    fh.write(json.dumps({'type': 'system', 'pad': 'x' * (m.TRANSCRIPT_TAIL_BYTES + 10)}) + chr(10) + body)
print('large', m.turn_open(big))
# The recheck refuses any growth since the verdict, even a closed turn.
p = t('k', end); size = p.stat().st_size
print('rest', m.still_at_rest(p, size))
with p.open('a') as fh: fh.write(json.dumps(result) + chr(10))
print('woke', m.still_at_rest(p, size), m.still_at_rest(d / 'nope', 0))
")
expect "answered False" "a conversation whose last entry answered is at rest, whatever Claude filed after it"
expect "result True" "one with a tool result filed and the model not yet answered is mid-turn: the killed-converge case"
expect "calling True" "one whose model has asked for a tool is mid-turn"
expect "synthetic False" "the entry Claude writes to close a dangling turn closes it"
expect "prompt True" "a prompt the model has not answered yet is a turn in progress"
expect "interrupted False" "a turn the operator interrupted with Esc is closed, though the entry before the marker is not"
expect "local False" "a local command such as \`/model\` after an answer leaves the conversation at rest"
expect "reprompted True True" "and a real prompt after either is a turn in progress"
expect "queued True" "a notification queued to start a turn counts as that turn"
expect "dropped False" "and one taken off the queue again does not"
expect "subagent False" "a subagent's entries say nothing about the main turn"
expect "missing None None" "an absent or empty transcript is not read as at rest"
expect "large False" "a transcript larger than the tail is judged from its end"
expect "rest True" "a conversation untouched since the verdict is still at rest"
expect "woke False False" "any growth since the verdict refuses the kill, and so does a transcript that is gone"

# End to end through the pass: a session mid-turn is held and named, and one
# that wakes between the verdict and the kill is left running.
out=$(REST="$REST" py "
import json, os, threading, time, types, pathlib
import account_mover, sessions, account_moves as m
from pathlib import Path

d = pathlib.Path('$WORK/midturn'); d.mkdir(exist_ok=True)
line = lambda e: json.dumps(e) + chr(10)
end = {'type': 'assistant', 'message': {'stop_reason': 'end_turn'}}
result = {'type': 'user', 'message': {'content': [{'type': 'tool_result'}]}}
(d / 'rocket-pr-1.jsonl').write_text(line(result))
(d / 'rocket-pr-2.jsonl').write_text(line(end))
account_mover.conversation_file = lambda sess, where, root: d / (sess.name + '.jsonl')
account_mover.move_command = lambda sess, where, root, model: ('cmd', where)
killed = []
account_mover.move_session = lambda engine, sess, *a: killed.append(sess.name)

names = ['rocket-pr-1', 'rocket-pr-2']
live = [sessions.Session(name=n, pr=n.rsplit('-', 1)[1], kind='main', touched=0.0) for n in names]
pid = {n: 100 * (i + 1) for i, n in enumerate(names)}
m.process_table = lambda: [r for n in names for r in (
    {'pid': pid[n], 'ppid': 1, 'command': 'bash'},
    {'pid': pid[n] + 1, 'ppid': pid[n], 'command': 'claude --model opus --resume x'})]
opened = threading.Event(); woken = threading.Event()
class Terms:
    def get(self, name):
        # The kill thread's last look: hold it here while the session wakes.
        opened.set(); woken.wait(5)
        return None
    def close(self, name): pass
class Engine:
    def launched(self, name): return (d, pid[name])
class Board:
    cfg = types.SimpleNamespace(repo_root=d)
    def forget_sessions(self): pass
handler = types.SimpleNamespace(server=types.SimpleNamespace(terminals=Terms(), board=Board(), move_waiting={}))
account_mover.owe_login_restarts = lambda *a: None
facts = {n: (False, 0.0, os.environ['REST']) for n in names}
m.begin('work', names)
got = account_mover.advance_account_move(handler.server, Engine(), live, facts, {n: 1.0 for n in names})
print('held', got['waiting'].get('rocket-pr-1'))
print('judged', got['waiting'].get('rocket-pr-2'))
opened.wait(5)
# The notification lands: a turn starts between the verdict and the kill.
with (d / 'rocket-pr-2.jsonl').open('a') as fh: fh.write(line({'type': 'queue-operation', 'operation': 'enqueue'}))
woken.set()
deadline = time.time() + 5
while time.time() < deadline and m.is_moving('rocket-pr-2'): time.sleep(0.02)
print('killed', killed, sorted(m.pending()['sessions']))
")
expect "held it is in the middle of a turn" "a session mid-turn is held, and the board says why"
expect "judged restarting now" "one at rest is judged movable"
expect "killed [] ['rocket-pr-1', 'rocket-pr-2']" "and one that wakes before the kill is left running and still owed its move"

echo "== a relaunch keeps the model the conversation is on =="
# Both relaunch paths chose the model from somewhere other than the
# conversation: a move copied the `--model` off the old command line, which is
# the model at launch and misses any `/model` switch since, and bringing a
# session back used the card or the board default of the day. A session could
# come back on a different model with nothing on screen saying so.
mkdir -p "$WORK/h4"
out=$(HOME="$WORK/h4" py "
import json, pathlib, actions.accounts, actions.claude, account_moves as m, sessions, settings, state, workflow
state.adopt(pathlib.Path('$WORK/h4/state'))
tree = pathlib.Path('$WORK/h4/tree'); tree.mkdir(parents=True, exist_ok=True)
line = lambda e: json.dumps(e) + chr(10)
answer = lambda model: {'type': 'assistant', 'message': {'model': model, 'stop_reason': 'end_turn'}}
synthetic = {'type': 'assistant', 'message': {'model': '<synthetic>', 'stop_reason': 'stop_sequence'}}
sub = dict(answer('claude-haiku-4-5-20251001'), isSidechain=True)

cid = 'model-kept-cid'
path = actions.claude._conversation_path(tree, cid); path.parent.mkdir(parents=True, exist_ok=True)
path.write_text(line(answer('claude-fable-5-1')) + line(answer('claude-opus-5')) + line(synthetic) + line(sub))
print('read', m.conversation_model(path), m.conversation_model(tree / 'none.jsonl'))

# Exact ids pass the allow-list; nothing that could leave the shell word does.
print('ids', settings.clean_model('claude-opus-5-5'), settings.clean_model('claude-haiku-4-5-20251001'),
      settings.clean_model('claude-opus-5; rm -rf /'), settings.clean_model('claude-opus-5 --x'),
      settings.clean_model('gpt-4'))

# Bringing a session back: the card asks for sonnet, the conversation is on opus 5.
workflow.set_claude_id('91', 'converge', cid)
cmd, _ = actions.claude._claude_command('91', 'converge', tree, False, tree, model='sonnet')
print('resume', '--model claude-opus-5 ' in cmd, 'sonnet' in cmd)
# A conversation with no answer yet takes the card's model as before.
workflow.set_claude_id('92', 'converge', 'model-new-cid')
bare = actions.claude._conversation_path(tree, 'model-new-cid'); bare.write_text(line({'type': 'user', 'message': {'content': 'go'}}))
cmd, _ = actions.claude._claude_command('92', 'converge', tree, False, tree, model='sonnet')
print('unanswered', '--model sonnet ' in cmd)

# A move: launched with --model opus, since switched with /model to fable 5.1.
path.write_text(line(answer('claude-opus-5-5')) + line(answer('claude-fable-5-1')))
class Engine:
    def relaunch(self, name, where, command): self.command = command
e = Engine()
sess = sessions.Session(name='rocket-pr-91-converge', pr='91', kind='converge', touched=0.0)
actions.accounts.move_session(e, sess, tree, tree, 'claude --permission-mode bypassPermissions --model opus --resume ' + cid)
print('move', '--model claude-fable-5-1 ' in e.command, '--model opus ' in e.command)
")
expect "read claude-opus-5 None" "the model is the last real answer's, never Claude's own stand-in or a subagent's"
expect "ids claude-opus-5-5 claude-haiku-4-5-20251001 None None None" "an exact model id passes the allow-list, and nothing that could leave the shell word does"
expect "resume True False" "bringing a session back keeps its conversation's model over the card's"
expect "unanswered True" "a conversation that has not answered yet takes the card's model as before"
expect "move True False" "a move keeps a model switched with /model, not the one on the old command line"

echo "== a conversation Claude already holds is never launched as a new one =="
# The lockout this exists for: a converge session was relaunched with the
# `--session-id <id>` it was first created with, Claude refused the id as
# already in use, and the pane was left at a bash prompt with an 18 MB
# conversation on disk and no way into it from the card.
mkdir -p "$WORK/h2"
out=$(HOME="$WORK/h2" py "
import json, actions.claude, workflow
from pathlib import Path
real = Path('$WORK/h2/tree'); real.mkdir(parents=True, exist_ok=True)
elsewhere = Path('$WORK/h2/elsewhere'); elsewhere.mkdir(parents=True, exist_ok=True)
cid = 'dead-beef-cafe'
# A transcript filed under the directory it ran in, recording that directory,
# exactly as Claude writes one.
path = actions.claude._conversation_path(real, cid); path.parent.mkdir(parents=True, exist_ok=True)
path.write_text(json.dumps({'type': 'summary', 'sessionId': cid}) + chr(10)
                + json.dumps({'type': 'user', 'cwd': str(real)}) + chr(10))
print('anywhere', actions.claude.conversation_exists(cid), actions.claude.conversation_exists('no-such-id'))
print('fallback', actions.claude.conversation_home(cid, elsewhere, elsewhere) == real)
workflow.set_claude_id('88', 'converge', cid)
cmd, where = actions.claude._claude_command('88', 'converge', elsewhere, False, elsewhere)
print('asked-elsewhere', '--resume ' + cid in cmd, where == real)
# And when the directory it names is gone, a fresh id rather than the one
# Claude would refuse.
import shutil; shutil.rmtree(real); actions.claude._conversation_path(elsewhere, cid).parent.mkdir(parents=True, exist_ok=True)
actions.claude._conversation_path(elsewhere, cid).write_text(json.dumps({'type': 'user'}) + chr(10))
cmd, _ = actions.claude._claude_command('88', 'converge', Path('$WORK/h2/gone'), False, Path('$WORK/h2/gone'))
print('unresumable', '--session-id' in cmd, cid not in cmd, workflow.claude_id('88', 'converge') != cid)
")
expect "anywhere True False" "the board can tell whether Claude already holds a conversation under an id"
expect "fallback True" "a conversation is found by asking it where it ran, not only where the board looked"
expect "asked-elsewhere True True" "so a session asked about from the wrong directory still resumes its own conversation"
expect "unresumable True True True" "and an id that cannot be resumed is replaced, never handed back for Claude to refuse"

echo "== a session that still exists is never typed into =="
# `zmx run` into an existing session does not create one, it sends the command
# to whatever is running there — a prompt nobody wrote into a live Claude, or
# the original launch line replayed into the shell of one that just died.
out=$(py "
import backends, sessions
from pathlib import Path
class Stubborn(backends.ZmxBackend):
    killed = 0
    def exists(self, name): return True
    def kill(self, name): Stubborn.killed += 1
    def _run(self, *a, **k):
        raise AssertionError('sent ' + ' '.join(a) + ' to a session that still exists')
    def touch(self, name, now=None): pass
e = Stubborn()
for what, call in (('create', lambda: e.create('s', Path('.'), 'claude')),
                   ('relaunch', lambda: e.relaunch('s', Path('.'), 'claude'))):
    try:
        call(); print(what, 'NO-ERROR')
    except sessions.SessionError as exc:
        print(what, 'refused')
print('killed', Stubborn.killed)
class Gone(backends.ZmxBackend):
    killed = 0
    def exists(self, name): return False
    def kill(self, name): Gone.killed += 1
    def _run(self, *a, cwd=None, **k): raise FileNotFoundError(cwd)
try:
    Gone().relaunch('s', Path('$WORK/no-such-tree'), 'claude'); print('gone NO-ERROR')
except (sessions.SessionError, FileNotFoundError) as exc:
    print('gone', 'refused' if isinstance(exc, sessions.SessionError) else 'failed')
print('gone-killed', Gone.killed)
class Lingering(backends.ZmxBackend):
    polls = None
    sent = []
    def exists(self, name):
        if Lingering.polls is None: return True
        Lingering.polls -= 1
        return Lingering.polls >= 0
    def kill(self, name): Lingering.polls = 3
    def _run(self, *a, **k): Lingering.sent.append(a[0])
    def touch(self, name, now=None): pass
try:
    print('lingering', Lingering().restart('91', Path('.'), 'claude', 'review'), Lingering.sent)
except sessions.SessionError:
    print('lingering refused')
")
expect "create refused" "starting a session whose name is still taken is refused rather than sent"
expect "relaunch refused" "and so is a relaunch whose kill did not take"
expect "killed 1" "the relaunch still tried the kill first, so an ordinary one is unaffected"
expect "gone refused" "a relaunch into a folder that is gone is refused"
expect "gone-killed 0" "before the kill, so the running session survives it"
expect "lingering rocket-pr-91-review ['run']" "a fresh restart waits for a killed name the daemon is still releasing"

echo "== a session whose folder is gone is never killed by a move =="
# A worktree removed under a live session: its conversation is still on disk,
# so it looks movable, and the restart killed it before failing to start one.
mkdir -p "$WORK/h3"
out=$(HOME="$WORK/h3" py "
import json, actions.accounts, actions.claude, actions.common, sessions, workflow
from pathlib import Path
gone = Path('$WORK/h3/gone-tree')
s = sessions.Session(name='rocket-pr-91-converge', pr='91', kind='converge', touched=0.0)
workflow.set_claude_id('91', 'converge', 'cid-91')
path = actions.claude._conversation_path(gone, 'cid-91'); path.parent.mkdir(parents=True)
path.write_text(json.dumps({'type': 'user', 'cwd': str(gone)}) + chr(10))
class Engine:
    calls = []
    def relaunch(self, *a): Engine.calls.append(a)
try:
    actions.accounts.move_session(Engine(), s, gone, gone, 'claude --model opus')
    print('move NO-ERROR')
except actions.common.ActionError:
    print('move refused')
print('relaunched', len(Engine.calls))
")
expect "move refused" "moving a session whose folder is gone is refused"
expect "relaunched 0" "and nothing is asked of the engine, so the session keeps running"

echo "== a session that outlived the Mac login is restarted like an account move =="
# Killing WindowServer ended the macOS login while 55 sessions kept running.
# Each kept the ended login's bootstrap namespace, so it could no longer resolve
# github.com, read the keychain or trust a certificate, while a session started
# afterwards was fine. The board restarts those through the account move, which
# already waits until a session is at rest and keeps its conversation and model.
out=$(py "
import time, types, account_mover, platforms, sessions, account_moves as m
from pathlib import Path

lines = [
    '  101     1   501 Sun Oct  4 14:25:15 2026     /System/Library/CoreServices/loginwindow.app/Contents/MacOS/loginwindow console',
    '  102     1     0 Sun Oct  4 15:00:00 2026     /System/Library/CoreServices/loginwindow.app/Contents/MacOS/loginwindow',
    '  202     1   501 Sat Oct  3 18:33:44 2026     zmx run rocket-pr-1 -d bash -lc claude',
    '  203   202   501 Sat Oct  3 18:33:45 2026     claude --model opus --resume one',
    '  404     1   501 Sun Oct  4 15:12:00 2026     zmx run rocket-pr-2 -d bash -lc claude',
    '  not a row',
]
m.subprocess.run = lambda *a, **k: types.SimpleNamespace(stdout=chr(10).join(lines))
m.os.getuid = lambda: 501
rows = m.process_table()
print('rows', len(rows), rows[2]['pid'], rows[2]['ppid'], rows[2]['uid'], rows[2]['command'])
login = platforms.login_started(rows)
print('login', time.strftime('%d %H:%M:%S', time.localtime(login)))
roots = {'rocket-pr-1': 202, 'rocket-pr-2': 404, 'rocket-pr-3': 999, 'rocket-pr-4': None}
print('outlived', m.outlived_login(rows, roots, login))
print('nologin', platforms.login_started([r for r in rows if r['pid'] != 101 and r['pid'] != 102]))

# The sections above leave a move behind in the shared state.
m._path().unlink(missing_ok=True)
added = m.owe_restart(['a', 'b'], login)
rec = m.pending()
print('fresh', added, rec['reason'], rec['account'], rec['total'], rec['sessions'])
print('again', m.owe_restart(['a', 'b'], login))
m.settle(moved=['a'], left={'b': 'it has no saved conversation to resume'})
print('finished', m.pending()['finished_at'] is not None)
print('settled', m.owe_restart(['b'], login))
print('newcomer', m.owe_restart(['b', 'c'], login), m.pending()['sessions'])
m.settle(done=['c'])
print('carried', m.owe_restart(['b', 'c'], login))
print('nextlogin', m.owe_restart(['b'], login + 3600))

m.begin('work', ['x', 'y'])
print('joins', m.owe_restart(['y', 'z'], login))
rec = m.pending()
print('joined', rec['reason'], rec['account'], rec['total'], rec['sessions'])

class Engine:
    def launched(self, name): return (Path('$WORK'), roots[name])
handler = types.SimpleNamespace(server=types.SimpleNamespace(login_checked_at=0.0))
m.settle(moved=['x', 'y', 'z'])
live = [sessions.Session(name=n, pr=n.rsplit('-', 1)[1], kind='main', touched=0.0) for n in roots]
m.process_table = lambda: rows
owe = account_mover.owe_login_restarts
got = owe(handler.server, Engine(), live)
rec = m.pending()
print('poll', got is rows, rec['reason'], rec['sessions'])
roots['rocket-pr-2'] = 203
print('throttled', owe(handler.server, Engine(), live), m.pending()['sessions'])
handler.server.login_checked_at = 0.0
owe(handler.server, Engine(), live)
print('rechecked', m.pending()['sessions'])
m.process_table = lambda: None
handler.server.login_checked_at = 0.0
print('blind', owe(handler.server, Engine(), live), m.pending()['sessions'])
")
expect "rows 5 202 1 501 zmx run rocket-pr-1 -d bash -lc claude" "the process table carries each process's owner and start, and skips a line it cannot read"
expect "login 04 14:25:15" "the login is the operator's own login window, not another user's newer one"
expect "outlived ['rocket-pr-1']" "only a session whose process started before the login is owed a restart, never one whose start is unknown"
expect "nologin None" "with no login window to read, nothing is judged stale"
expect "fresh ['a', 'b'] login None 2 ['a', 'b']" "sessions left from an earlier login start a restart of their own"
expect "again []" "asking again adds nothing while they are owed"
expect "finished True" "the restart finishes once every session is settled"
expect "settled []" "a session that could not be restarted is not retried on every pass"
expect "newcomer ['c'] ['c']" "a session newly found stale after the restart finished is owed one"
expect "carried []" "and what the earlier record settled is still remembered after it is replaced"
expect "nextlogin ['b']" "a later login owes the restart again"
expect "joins ['z']" "a restart owed during an account move joins it rather than replacing it"
expect "joined account work 3 ['x', 'y', 'z']" "and the account move keeps its own wording and counts the new session"
expect "poll True login ['rocket-pr-1']" "the workflow poll owes the restart to the session that outlived the login, and hands the table on"
expect "throttled None ['rocket-pr-1']" "and checks again only every so often, not on every poll"
expect "rechecked ['rocket-pr-1', 'rocket-pr-2']" "a later check finds a session that has since been seen to predate the login"
expect "blind None ['rocket-pr-1', 'rocket-pr-2']" "a process table that could not be read owes nothing"

echo "== a session the login cut off is restarted once stuck, even mid-turn =="
# Without the network a cut-off session's turn never finishes and what runs
# under it hangs on a lookup, so waiting for it to come to rest waited for ever:
# 16 sessions sat mid-turn for up to sixteen hours after the login ended.
out=$(REST="$REST" py "
import json, os, time, account_moves as m
from pathlib import Path
d = Path('$WORK/stuck'); d.mkdir(exist_ok=True)
open_turn = json.dumps({'type': 'assistant', 'message': {'stop_reason': 'tool_use'}}) + chr(10)
t = d / 'cut-off.jsonl'; t.write_text(open_turn)
old = time.time() - m.LOGIN_STUCK_SECONDS - 60
os.utime(t, (old, old))
m._path().unlink(missing_ok=True)
m.owe_restart(['cut-off'], 1000.0)
rec = m.pending()
print('owed', rec['login_owed'])
print('stuck', m.stuck(rec, 'cut-off', t))
print('fresh', m.stuck(rec, 'cut-off', t, now=time.time() - m.LOGIN_STUCK_SECONDS))
print('account', m.stuck({'sessions': ['cut-off']}, 'cut-off', t))
print('missing', m.stuck(rec, 'cut-off', None))
at = dict(ended=False, running_claude=True, conversation=True, tree=True, reader=False, turn_open=True,
          busy_below=True, screen='working', at_rest=False)
print('decide', m.decide(**at, stuck=True)[0], m.decide(**at)[0])
print('reader', m.decide(**{**at, 'reader': True}, stuck=True)[0])
print('notree', m.decide(**{**at, 'tree': False}, stuck=True)[0])
size = t.stat().st_size
print('rest', m.still_at_rest(t, size, True), m.still_at_rest(t, size))
t.write_text(open_turn * 2)
print('woke', m.still_at_rest(t, size, True))
")
expect "owed ['cut-off']" "a restart owed for an ended login names the sessions it was owed for"
expect "stuck True" "one whose conversation has not moved for long enough is stuck"
expect "fresh False" "one that wrote to it recently is not"
expect "account False" "nor is one owed only an account move, which works normally and waits its turn"
expect "missing False" "nor one whose conversation cannot be found"
expect "decide move wait" "a stuck session is restarted mid-turn and over what hangs under it, where a working one waits"
expect "reader wait" "but never while it is open in the board"
expect "notree leave" "and never when its folder is gone"
expect "rest True False" "the last check before the kill accepts its open turn"
expect "woke False" "but not a conversation that has grown since it was judged"

echo "== a launch line replayed in the leftover shell resumes, never refuses =="
# A session whose Claude crashed left a shell whose history held the launch
# line, and Up and Enter there ran `--session-id` on an id Claude already held:
# "Session ID ... is already in use", and the reader locked out of the run.
mkdir -p "$WORK/replay/bin" "$WORK/replay/home"
cat >"$WORK/replay/bin/claude" <<'STUB'
#!/bin/bash
echo "claude $*"
STUB
chmod +x "$WORK/replay/bin/claude"
out=$(HOME="$WORK/replay/home" py "
import actions.claude, re, subprocess, os
from pathlib import Path
actions.claude.CLAUDE_ENV_GUARD = ''
tree = Path('$WORK/replay/tree'); tree.mkdir(exist_ok=True)
line, where = actions.claude._claude_command('66', 'converge', tree, fresh=False)
cid = re.search(r'--session-id ([0-9a-f-]+)', line).group(1)
env = dict(os.environ, PATH='$WORK/replay/bin:' + os.environ['PATH'])
run = lambda: subprocess.run(['bash', '-c', line], capture_output=True, text=True, env=env, cwd=where).stdout.strip()
print('first', run().endswith('--session-id ' + cid))
transcript = actions.claude._conversation_path(tree, cid); transcript.parent.mkdir(parents=True); transcript.write_text('{}')
print('replayed', run().endswith('--resume ' + cid))
")
expect "first True" "the first run of a launch line starts the conversation it names"
expect "replayed True" "and the same line run again once it exists resumes it rather than being refused"

finish
