#!/usr/bin/env bash
# The merge-workflow tracker: review verdicts and gate runs, each keyed to the head it judged.
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

WORK=$(mktemp -d)
# The homes checks below point Claude at, each with an account to start it on.
for home in bringback-home h2 h3 h4 h5 home replay/home; do add_test_account "$WORK/$home"; done

# Every snippet adopts a throwaway state directory and the `rocket` board name.
py() {
    PYTHONPATH="$BOARD" python3 -c "
import pathlib
from pullman import config, sessions, state
state.adopt(pathlib.Path('$WORK/state'))
sessions.adopt('rocket')
TOOLBOX = config.ActionsConfig(config.ACTION_PRESETS['claude-toolbox'])
$1" 2>&1
}

echo "== reading a verdict off the review's screen =="
out=$(py "
from pullman import workflow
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
# Punctuation before the label still reads as a verdict.
labelled = '''PR #364: some title
  Verdict: READY TO MERGE
  Verification: not run by this review.'''
labelled_addr = '''PR #364: some title
  Verdict: ADDRESS FIRST
  Verification: not run by this review.'''
# Bold around the label alone, around the word alone, or around the whole line.
bold_label = '''PR #364: some title
**Verdict:** READY TO MERGE
**Verification:** not run by this review.'''
bold_word = '''**Verdict**: ADDRESS FIRST
**Verification:** not run by this review.'''
bold_line = '''**Verdict: READY TO MERGE**
**Verification:** not run by this review.'''
bold_prose = '''**Verdict:** ready to merge once the nit is fixed
**Verification:** not run by this review.'''
# The label's case may vary but the verdict's may not, so prose never reads as one.
prose ='''Reading the diff now.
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
print(workflow.parse_verdict(bold_label))
print(workflow.parse_verdict(bold_word))
print(workflow.parse_verdict(bold_line))
print(workflow.parse_verdict(bold_prose))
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
[ "$(echo "$out" | sed -n 10p)" = "ready" ] \
	&& pass "a verdict with only its label in bold is read" || fail "bold label: $out"
[ "$(echo "$out" | sed -n 11p)" = "address" ] \
	&& pass "and one with only the word Verdict in bold" || fail "bold word: $out"
[ "$(echo "$out" | sed -n 12p)" = "ready" ] \
	&& pass "and one bold from end to end" || fail "bold line: $out"
[ "$(echo "$out" | sed -n 13p)" = "None" ] \
	&& pass "but prose after a bold label is still not a verdict" || fail "bold prose: $out"

echo "== verdicts are keyed to the commit they judged =="
out=$(py "
from pullman import workflow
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
from pullman import workflow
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
from pullman import workflow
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

echo "== what waits on the reader =="
out=$(py "
from pullman import workflow
run = {'stop': 'needs-input', 'running': False, 'questions': ['Widen the gate?']}
snap = workflow.snapshot([{'number': 11, 'head_sha': 'a1', 'pr_run': run}, {'number': 12, 'head_sha': 'b2'}], {}, choosing={'12': {'session': 'main', 'at': 5.0}})
print(snap['11']['converge']['questions'], snap['11'].get('choosing'), snap['12'].get('choosing'))
")
[ "$out" = "['Widen the gate?'] None {'session': 'main', 'at': 5.0}" ] \
	&& pass "a converge's question reaches the page, and only a pull request with a session at a choice is marked with what that session asks" \
	|| fail "waits: $out"

echo "== gate runs =="
out=$(py "
import os
from pullman import workflow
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
# The board's blocked exit code matches the one the gate helper stand-in writes.
shell_blocked=$(sed -n 's/^GATE_BLOCKED_EXIT=\([0-9]*\).*/\1/p' "$FIXTURES/gate-tree.sh" | head -n 1)
board_blocked=$(py "print(config.load('$FIXTURES/full-board.toml', cwd=pathlib.Path('$WORK')).gate.blocked_exit)")
[ -n "$shell_blocked" ] && [ "$shell_blocked" = "$board_blocked" ] \
	&& pass "the full config's blocked exit code matches gate-tree.sh" \
	|| fail "blocked exit pin: gate-tree.sh $shell_blocked, board $board_blocked"

echo "== a detached child that has exited is not a running gate =="
# An exited detached child is reaped, since a zombie still answers the liveness probe.
out=$(py "
import os, subprocess, time
from pullman import workflow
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
import pullman.actions.common
from pullman import actions
running = subprocess.Popen(['sleep', '30'])
done = subprocess.Popen(['true'])
try:
    # The running one first: registering a child reaps what already exited.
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
import pullman.actions.common
import pullman.actions.gate
from pullman import actions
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

# Shell syntax in a worktree path stays a name. An empty HOME keeps any real profile out.
out=$(py "
import os, time
import pullman.actions.gate
from pullman import actions, workflow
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
import re
import pullman.actions.claude
from pullman import actions, workflow
from pathlib import Path
Path.home = lambda: Path('$WORK/home')

# The command carries its directory, since a conversation resumes only where it was filed.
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
import pullman.actions.pr_sessions
from pullman import actions
from pathlib import Path

class Sess:
    def __init__(self, pr, kind):
        self.pr, self.kind = pr, kind
        self.name = f'rocket-pr-{pr}' if kind == 'main' else f'rocket-pr-{pr}-{kind}'

class FakeEngine:
    def __init__(self, kinds=(), other=()):
        self.sessions = [Sess('9', k) for k in kinds] + list(other)
    def available(self): return True
    def live(self): return self.sessions
    def exists(self, nm): return any(nm == self.name(s.pr, s.kind) for s in self.sessions)
    def exited(self, nm): return False
    # Named as sessions.session_name names them, so checks match sessions the board can open.
    def name(self, pr, kind):
        return f'rocket-pr-{pr}' if kind == 'main' else f'rocket-pr-{pr}-{kind}'
    def restart(self, pr, cwd, cmd, kind):
        self.cwd, self.kind = str(cwd), kind
        return self.name(pr, kind)
    def ensure(self, pr, cwd, cmd, kind):
        self.cwd, self.kind = str(cwd), kind
        return (self.name(pr, kind), False)
    def send(self, name, text): self.sent = text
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

# A merge reuses the open converge session rather than opening another.
t = FakeEngine(kinds=['converge'])
r = merge(t)
print('converge-reuse', t.kind, r.command[0])

# With several open, the one the page has on screen wins over the order.
t = FakeEngine(kinds=['review', 'converge', 'main'])
print('screen-wins', merge(t, in_kind='main').command[0])

# A stale page's claim is checked against the live sessions.
t = FakeEngine(kinds=['converge'])
print('stale-hint', merge(t, in_kind='review').command[0])

# A task session belongs to a todo id, not to this pull request.
t = FakeEngine(other=[Sess('abc123def456', 'work')])
print('work-ignored', merge(t).command[0])
")
[ "$(echo "$out" | sed -n 1p)" = "/merge 9" ] \
	&& pass "Merge types /merge into a session, not a bare gh merge" || fail "merge cmd: $out"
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
	&& pass "a task session belongs to a todo, so it never hosts a merge" || fail "work: $out"

echo "== a run's device is validated before anything runs =="
out=$(py "
import pullman.actions.common
import pullman.actions.runs
from pullman import actions
from pathlib import Path
from pullman.config import AppRunConfig, AppRunDevice, AppRunLane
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
    # A lane runs only its own devices, so its status never lands in another lane's file.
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
# The run's log is named for its lane, so the log the board shows is the one written.
RUNS="$WORK/runs-lane-log"
mkdir -p "$RUNS"
cat >"$WORK/fake-runner.sh" <<'RUNNER'
#!/bin/bash
echo "runner-output-marker"
RUNNER
chmod +x "$WORK/fake-runner.sh"
out=$(py "
import time
import pullman.actions.runs
from pullman import actions, backends
from pathlib import Path
from pullman.config import AppRunConfig, AppRunDevice, AppRunLane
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

# A failed session read is retried on the next poll, never cached as an empty answer.
out=$(py "
import json, time
from pullman import cache, snapshot, backends, sessions, conversations

class Boom:
    def live(self): raise sessions.SessionError('zmx did not answer')

class Good:
    def live(self):
        return [sessions.Session(name='rocket-pr-9-converge', pr='9', kind='converge', touched=1.0)]

b = snapshot.Board.__new__(snapshot.Board)
b._live_sessions = (0.0, [])
b._live_read_ok = False
b._sessions_epoch = 0
# Following conversations reads every process on the machine, so it is stubbed.
b.cache = cache.Cache(name='board-workflow-test')
conversations.follow = lambda live: {}

backends.current = lambda: Boom()
first = b._sessions_live()
stamped = b._live_sessions[0]
known_after_fail = b._live_read_ok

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

# Unknown and ended are different claims, and only ended invites a park or restart.
grep -q 'session_unknown' "$PKG/snapshot.py" \
	&& pass "a card whose session state is unknown says so instead of claiming it is closed" \
	|| fail "an unread session list still renders every card as closed"

echo "== a removal is not undone by a read already under way =="

# A read that started before a dismiss never stores its answer after the dismiss.
out=$(py "
import json, threading, time
from pullman import cache, snapshot, backends, sessions, conversations

stale = [sessions.Session(name='rocket-pr-9-converge', pr='9', kind='converge', touched=1.0)]

b = snapshot.Board.__new__(snapshot.Board)
b._live_sessions = (0.0, [])
b._live_read_ok = False
b._sessions_epoch = 0
b._memo = None
b._memo_lock = threading.Lock()
b._build_lock = threading.Lock()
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

# Parking ends the sessions but keeps the card's record, `started_at` included, so
# the next open resumes rather than typing the prompt again.
out=$(py "
import json, pathlib
import pullman.actions.work
from pullman import actions, todos, backends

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
# An account move would start the session again after it was ended.
from pullman import account_moves
account_moves.is_moving = lambda name: name == 'rocket-work-abc123def456'
eng3 = Fake([Sess('rocket-work-abc123def456', 'abc123def456', 'work')])
backends.current = lambda: eng3
refused = []
for payload in ({'action': 'park'}, {'action': 'remove', 'end': True}):
    try:
        actions.work.todo_action(pathlib.Path('/repo'), {**payload, 'id': item['id']})
    except actions.common.ActionError as exc:
        refused.append(exc.status)
print(json.dumps({'refused': refused, 'killed': eng3.killed, 'kept': any(i['id'] == item['id'] for i in todos.load())}))
")
[ "$(echo "$out" | sed -n 1p | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["message"]=="parked" and d["killed"]==["rocket-work-abc123def456"] and d["kept"] and d["started_at"] and d["session"] and d["prompt"])')" = "True" ] \
	&& pass "parking a task card ends its session and keeps everything that resumes it" \
	|| fail "park: $out"
[ "$(echo "$out" | sed -n 2p | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["idle"]=="nothing to park" and d["killed"]==[])')" = "True" ] \
	&& pass "and a card with nothing running is told so rather than acted on" || fail "park idle: $out"
[ "$(echo "$out" | sed -n 3p)" = '{"refused": [409, 409], "killed": [], "kept": true}' ] \
	&& pass "parking or deleting a session that is moving to another account is refused" || fail "park moving: $out"

# A kept merged card stays without its sessions. Any other merged or closed card is drawn
# from them, so parking would remove it.
out=$(py "
import sys, types
sys.argv = ['board']
from pullman import server, workflow
from pullman.actions.common import ActionError
state.adopt(pathlib.Path('$WORK/park-state'))
server.backends.current = lambda: None
server.park_sessions = lambda engine, keep, drivers: ['pr-main']
listed = types.SimpleNamespace(value=[{'number': 700}, {'number': 701}])
class Board:
    pull = server.Board.pull
    kept_merged = server.Board.kept_merged
    listed_merged = server.Board.listed_merged
    cache = types.SimpleNamespace(peek=lambda key: listed if key == 'merged' else None)
    def snapshot(self):
        states = {700: 'MERGED', 701: 'MERGED', 702: 'MERGED', 703: 'CLOSED'}
        return {'pulls': [{'number': n, 'state': s} for n, s in states.items()]}
    def forget_sessions(self): pass
workflow.set_merged_removed('701', True)
handler = types.SimpleNamespace(
    server=types.SimpleNamespace(board=Board(), drivers=None), _json=lambda status, body: None
)
for n in ('700', '701', '702', '703'):
    try:
        server.BoardHandler._park(handler, {'pr': n})
        print(n, 'parked')
    except ActionError as exc:
        print(n, 'refused', 'Use Remove for that' in str(exc))
")
echo "$out" | contains -xF -- "700 parked" \
	&& pass "a merged card kept on the board can be parked" || fail "park kept merged: $out"
echo "$out" | contains -xF -- "701 refused True" \
	&& pass "parking a removed merged card that has sessions again is refused" \
	|| fail "park removed merged: $out"
echo "$out" | contains -xF -- "702 refused True" \
	&& pass "parking a merged card held only by its sessions is refused, not turned into a removal" \
	|| fail "park session-held merged: $out"
echo "$out" | contains -xF -- "703 refused True" \
	&& pass "parking a closed pull request is refused, not silently turned into a removal" \
	|| fail "park closed: $out"

echo "== a dismissed pull request can be put back =="

# Remove ends the sessions, so the dismissal remembers their kinds.
out=$(py "
import json
from pullman import workflow
workflow.remember_dismissed('467', 'add a second region', ['main', 'converge'])
workflow.remember_dismissed('316', 'dashboard polish', [])
first = [e['pr'] for e in workflow.recently_dismissed()]
# Removing twice is one entry, and the newer record wins.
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

# A pin is written and read back into the workflow answer.
out=$(py "
import json
from pullman import workflow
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

# A pin alone keeps a pull request's entry in the snapshot.
[ "$(echo "$out" | python3 -c 'import json,sys; print(json.load(sys.stdin)["entry"])')" = "{'pinned': True}" ] \
	&& pass "and a pinned pull request with nothing else going on still gets an entry" \
	|| fail "a quiet pinned pull request is dropped from the snapshot: $out"

# The page reads `body.pins`, so the answer must carry it.
grep -q '"pins": sorted(' "$PKG/workflow_poll.py" \
	&& pass "the workflow answer carries the pin list the page reads" \
	|| fail "the workflow answer no longer sends pins, so every pin is written and dropped"

grep -q 'body.pins' "$PAGE_SRC" \
	&& pass "and the page still reads it from there" \
	|| fail "the page no longer reads body.pins"

echo "== a second writer is refused or parked, and the session on screen is named =="

# Every kind but `merge` opens in the branch's worktree, so a second kind is a second writer.
# A converge parks the sessions in its way instead, since it is the branch's next step.
out=$(py "
import pullman.actions.common
import pullman.actions.pr_sessions
from pullman import actions, todos
from pathlib import Path

class Sess:
    def __init__(self, pr, kind):
        self.pr, self.kind = pr, kind
        self.name = f'rocket-pr-{pr}' if kind == 'main' else f'rocket-pr-{pr}-{kind}'

class Fake:
    def __init__(self, kinds=(), other=(), screen='⏵⏵ on' + chr(10) + '> ', dirs=None):
        self.sessions = [Sess('9', k) for k in kinds] + list(other)
        self._screen = screen
        self.restarted = []
        self.killed = []
        self.dirs = dirs or {}
        self.ensured_in = None
    def available(self): return True
    def kill(self, nm): self.killed.append(nm)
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

def act(engine, action, cwd=Path('$WORK'), acts=TOOLBOX, **extra):
    payload = {'pr': '9', 'action': action}
    payload.update(extra)
    try:
        r = actions.pr_sessions.session_action(Path('/main'), payload, cwd=cwd, engine=engine, actions=acts)
        return 'ok:' + r.command[0]
    except actions.common.ActionError as exc:
        return 'refused:' + str(exc) + ':retry=' + str(exc.retry)

from pullman import account_moves
at_rest = [{'pid': 1, 'ppid': 0, 'command': 'zsh'}, {'pid': 2, 'ppid': 1, 'command': 'claude'}]
account_moves.process_table = lambda: at_rest
working = '⏵⏵ on' + chr(10) + '⏺ reading the diff'
def parked(engine, action='converge', **extra):
    return act(engine, action, **extra) + ':killed=' + ','.join(engine.killed) + ':restarted=' + ','.join(engine.restarted)

print('converge-on-review', parked(Fake(kinds=['review'])))
print('converge-on-both', parked(Fake(kinds=['main', 'review'])))
print('converge-on-busy', parked(Fake(kinds=['main'], screen=working)))
print('converge-on-all-busy', parked(Fake(kinds=['main', 'review', 'converge'], screen=working)))
print('converge-forced', parked(Fake(kinds=['main'], screen=working), force=True))
# The holder asking for the converge itself consents to being parked, however busy it is.
print('converge-from-holder', parked(Fake(kinds=['main'], screen=working), **{'from': 'rocket-pr-9'}))
print('converge-from-other', parked(Fake(kinds=['main'], screen=working), **{'from': 'rocket-pr-8'}))
# Nothing is parked for a converge that is refused afterwards.
print('converge-own-busy', parked(Fake(kinds=['main', 'converge'], screen=working), **{'from': 'rocket-pr-9'}))
print('review-on-converge', act(Fake(kinds=['converge']), 'review'))
print('review-on-main', act(Fake(kinds=['main']), 'review'))
print('open-on-converge', act(Fake(kinds=['converge']), 'open'))
# The same kind is the session itself, not a collision: opening it attaches.
print('same-kind', act(Fake(kinds=['converge']), 'converge'))
# A task session is keyed by a todo id and never by a pull request number.
print('work-ignored', act(Fake(other=[Sess('abc123def456', 'work')]), 'converge'))
print('nothing-live', act(Fake(), 'converge'))
# A main session elsewhere holds nothing in this tree, but an unreadable directory counts.
print('main-elsewhere', parked(Fake(kinds=['main'], dirs={'rocket-pr-9': '/elsewhere'})))
print('main-unknown', act(Fake(kinds=['main'], dirs={'rocket-pr-9': ''}), 'review'))
# A stacked pull request is not converged, but reopening a saved converge stays allowed.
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
# With no worktree, a session opens in the main checkout, never the board's own tree.
todos.main_checkout = lambda root: Path('/checkout')
fake = Fake()
act(fake, 'open', cwd=None)
print('no-worktree-opens-in', fake.ensured_in)
# A configured button's session shares the main checkout with the pull request's other sessions.
audit = config.ActionsConfig({'audit': '/pr-audit {pr}'}, (config.ActionButton('audit', 'PR Audit'),))
print('button-beside-main', act(Fake(kinds=['main'], dirs={'rocket-pr-9': '/checkout'}), 'audit', cwd=None, acts=audit))
print('main-beside-button', act(Fake(kinds=['audit'], dirs={'rocket-pr-9-audit': '/checkout'}), 'open', cwd=None, acts=audit))
")
echo "$out" | contains -x "converge-on-review ok:rocket-pr-9-converge:killed=rocket-pr-9-review:restarted=converge" \
	&& pass "converge parks an idle review in its worktree and starts" || fail "park: $out"
echo "$out" | contains -x "converge-on-both ok:rocket-pr-9-converge:killed=rocket-pr-9,rocket-pr-9-review:restarted=converge" \
	&& pass "and parks every session there, not only the first" || fail "park both: $out"
echo "$out" | contains "^converge-on-all-busy refused:#9's main session is busy: it is working. #9's review session is busy: it is working. #9's converge session is busy: it is working. Press again to end them and start the converge, .*retry=True:killed=:" \
	&& pass "the refusal names every busy session a second press would end" || fail "all busy: $out"
echo "$out" | contains "^converge-on-busy refused:#9's main session is busy: it is working. Press again to park it and start the converge.*retry=True:killed=:restarted=$" \
	&& pass "a busy holder is left alone, and the refusal offers a second press" || fail "busy holder: $out"
echo "$out" | contains -x "converge-forced ok:rocket-pr-9-converge:killed=rocket-pr-9:restarted=converge" \
	&& pass "which parks it" || fail "forced holder: $out"
echo "$out" | contains -x "converge-from-holder ok:rocket-pr-9-converge:killed=rocket-pr-9:restarted=converge" \
	&& pass "a converge asked for from the holder itself parks it at once" || fail "from holder: $out"
echo "$out" | contains "^converge-from-other refused:#9's main session is busy" \
	&& pass "but another session asking is no consent for this one" || fail "from other: $out"
echo "$out" | contains "^converge-own-busy refused:#9's converge session is busy.*:killed=:restarted=$" \
	&& pass "a converge refused for its own busy session parks nothing" || fail "own busy: $out"
echo "$out" | contains "^review-on-converge refused:#9's converge session is already" \
	&& pass "review still refuses to stand beside a live converge, and names it" || fail "reverse: $out"
echo "$out" | contains "^review-on-main refused:#9's main session is already.*retry=False" \
	&& pass "and beside a live main session, with no override" || fail "review on main: $out"
echo "$out" | contains "^open-on-converge refused:" \
	&& pass "opening a second kind is refused too — it is a writer, not a window" || fail "open: $out"
echo "$out" | contains "^same-kind ok:rocket-pr-9-converge" \
	&& pass "a live session of the same kind is not a collision" || fail "same: $out"
echo "$out" | contains "^work-ignored ok:" \
	&& pass "a task session never holds a pull request's worktree" || fail "work: $out"
echo "$out" | contains "^nothing-live ok:" \
	&& pass "and an empty tree opens as it always did" || fail "empty: $out"
echo "$out" | contains -x "main-elsewhere ok:rocket-pr-9-converge:killed=:restarted=converge" \
	&& pass "a session standing in another directory does not hold this worktree, so it is not parked" || fail "elsewhere: $out"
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
echo "$out" | contains "^button-beside-main ok:rocket-pr-9-audit" \
	&& pass "a configured button opens beside the pull request's session in the main checkout" || fail "button: $out"
echo "$out" | contains "^main-beside-button ok:rocket-pr-9$" \
	&& pass "and a live button session does not hold the main checkout against it" || fail "beside button: $out"

echo
echo "== replacing a busy session is refused, and can be insisted past =="

# Replacing an idle session is silent, but a second press never silently ends a working run.
out=$(py "
import time
import pullman.actions.common
import pullman.actions.pr_sessions
from pullman import actions
from pathlib import Path

class Sess:
    def __init__(self, pr, kind):
        self.pr, self.kind = pr, kind
        self.name = f'rocket-pr-{pr}' if kind == 'main' else f'rocket-pr-{pr}-{kind}'

class Fake:
    def __init__(self, kinds=(), screen='', root=1):
        self.sessions = [Sess('9', k) for k in kinds]
        self._screen = screen
        self.root = root
        self.restarted = []
    def available(self): return True
    def live(self): return self.sessions
    def name(self, pr, kind):
        return f'rocket-pr-{pr}' if kind == 'main' else f'rocket-pr-{pr}-{kind}'
    def exists(self, nm): return any(nm == self.name(s.pr, s.kind) for s in self.sessions)
    def launched(self, nm): return (None, self.root)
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

from pullman import account_moves
at_rest = [{'pid': 1, 'ppid': 0, 'command': 'zsh'}, {'pid': 2, 'ppid': 1, 'command': 'claude'}]
table = at_rest
account_moves.process_table = lambda: table
print('busy', act(Fake(kinds=['converge'], screen=working)))
print('menu', act(Fake(kinds=['converge'], screen=menu)))
print('idle', act(Fake(kinds=['converge'], screen=resting)))
print('forced', act(Fake(kinds=['converge'], screen=working), force=True))
print('unreadable', act(Fake(kinds=['converge'], screen='')))
print('absent', act(Fake(screen=working)))
print('no pid', act(Fake(kinds=['converge'], screen=resting, root=None)))
table = None
print('no table', act(Fake(kinds=['converge'], screen=resting)))
table = [*at_rest, {'pid': 3, 'ppid': 2, 'command': '/bin/zsh -c npm run build'}]
print('building', act(Fake(kinds=['converge'], screen=resting)))
print('building forced', act(Fake(kinds=['converge'], screen=resting), force=True))
table = at_rest
actions.pr_sessions.conversations.subagents_written = lambda cid, *window: time.time()
print('subagent', act(Fake(kinds=['converge'], screen=resting)))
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
echo "$out" | contains "^building refused:#9's converge session is busy: it still runs something in the background.*retry=True" \
	&& pass "a terminal at its prompt with a command still running is not replaced on the first press" \
	|| fail "building: $out"
echo "$out" | contains "^no pid refused:.*in the background" && echo "$out" | contains "^no table refused:.*in the background" \
	&& pass "nor is one whose processes cannot be read" || fail "unread processes: $out"
echo "$out" | contains "^subagent refused:.*in the background.*retry=True" \
	&& pass "nor is one whose subagent wrote its transcript lately" || fail "terminal subagent: $out"
echo "$out" | contains "^building forced ok:converge" \
	&& pass "and a second press ends the command with it" || fail "building forced: $out"

echo
echo "== a replaced conversation stays reachable =="

# Every replaced conversation id is remembered, not only the newest.
out=$(py "
import json
from pullman import workflow
# A pull request no earlier snippet touched, since py() shares one state directory.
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

# A caller's id reaches a shell command, so it is checked against the board's own list.
out=$(py "
import pullman.actions.common
import pullman.actions.pr_sessions
from pullman import actions, workflow
from pathlib import Path

class Sess:
    def __init__(self, pr, kind):
        self.pr, self.kind = pr, kind
        self.name = f'rocket-pr-{pr}' if kind == 'main' else f'rocket-pr-{pr}-{kind}'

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

# Bringing an older conversation back opens that one, not the session already running.
out=$(HOME="$WORK/bringback-home" py "
import time
import pullman.actions.claude
import pullman.actions.common
import pullman.actions.pr_sessions
from pullman import actions, workflow
from pathlib import Path

from pullman import account_moves
account_moves.process_table = lambda: [{'pid': 1, 'ppid': 0, 'command': 'zsh'}, {'pid': 2, 'ppid': 1, 'command': 'claude'}]

class Fake:
    def __init__(self, view): self.view, self.calls = view, []
    def available(self): return True
    def live(self): return []
    def exists(self, nm): return True
    def launched(self, nm): return (None, 1)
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

echo "== a converge question no session asks is asked again on the reader's click =="

# The row's click is the only caller, so a second click or window must never type it twice.
out=$(py "
import pullman.actions.common
from pathlib import Path
from pullman import account_mover, workflow
from pullman.actions import pr_sessions
from pullman.agent_driver import EventLog, log_path

RESTING = '────\\n❯\\n────\\n  ⏵⏵ bypass permissions on'
MENU = 'Which one?\\n❯ 1. Keep it\\nEnter to select · Esc to cancel'

class Engine:
    def __init__(self, screen=None): self.view = screen
    def exists(self, nm): return self.view is not None
    def exited(self, nm): return False
    def screen(self, nm): return self.view

class Driver:
    def __init__(self, state): self.now = state
    def state(self): return self.now

class Drivers:
    def __init__(self, state=None): self.driver = Driver(state) if state else None
    def running(self, nm): return self.driver

sent, nested = [], []
def opened(root, payload, cwd=None, engine=None, pulls=None, actions=None, drivers=None, prompt=None, restore=None):
    sent.append((payload['action'], payload['force'], {account_mover.REASK_PROMPT: 'ask again', account_mover.ANSWERED_PROMPT: 'answered'}[prompt]))
    if nested == ['armed']:
        nested[0] = ask(Engine(), Drivers('idle'))
    return pullman.actions.common.ActionResult(ok=True, exit_code=0, message='opened', command=['rocket-pr-80-converge', prompt])
real = pr_sessions.session_action
pr_sessions.session_action = opened

stopped = {'number': 80, 'pr_run': {'stop': 'needs-input', 'at': 150.0}}
def ask(engine, drivers, pull=stopped, **extra):
    try:
        return pr_sessions.ask_converge_again(Path('/main'), {'pr': '80', **extra}, account_mover.REASK_PROMPT, account_mover.ANSWERED_PROMPT,
            cwd=Path('$WORK'), engine=engine, pulls=[pull], drivers=drivers).message
    except pullman.actions.common.ActionError as exc:
        return 'refused ' + str(exc.status) + ' ' + str(exc)

for label, run in (('answered', {'stop': 'ready', 'at': 150.0}), ('running', {'stop': 'needs-input', 'running': True}),
                   ('stale', {'stop': 'needs-input', 'stale': True})):
    print(label, ask(Engine(), Drivers('idle'), {'number': 80, 'pr_run': run}))
print('asking', ask(Engine(), Drivers('waiting_input')), '|', ask(Engine(MENU), Drivers()))
print('busy', ask(Engine(), Drivers('working'), force=True), '|', ask(Engine('⏺ Reading'), Drivers(), force=True))
print('nothing yet', sent, workflow.reasked('80'))
print('idle', ask(Engine(), Drivers('idle')), workflow.reasked('80'))
print('ended', ask(Engine(), Drivers()), '|', ask(Engine(RESTING), Drivers(), force=True))
nested.append('armed')
ask(Engine(), Drivers('idle'))
print('twice', nested[0])
print('sent', sent)
name = pr_sessions.sessions.session_name('80', 'converge')
log = EventLog(log_path(name))
log.append(name, 'approval.request', {'request': 'q', 'kind': 'question'})
log.append(name, 'approval.resolved', {'request': 'q', 'decision': 'accept'})
print('given', ask(Engine(), Drivers('idle')), sent[-1])

# The prompt reaches the session as a typed command would.
class Terminal:
    def __init__(self): self.typed = []
    def available(self): return True
    def live(self): return []
    def exists(self, nm): return False
    def ensure(self, pr, cwd, cmd, kind): return ('rocket-pr-81', False)
    def send(self, name, text): self.typed.append(text)
pr_sessions.session_action = real
term = Terminal()
real(Path('/main'), {'pr': '81', 'action': 'open'}, cwd=Path('$WORK'), engine=term, prompt='ask again')
print('typed', term.typed)
")
echo "$out" | contains -x "answered refused 409 #80's converge run no longer waits on a question" \
	&& pass "a run that no longer waits on a question is not asked again" || fail "answered: $out"
echo "$out" | contains -x "running refused 409 #80's converge run no longer waits on a question" \
	&& echo "$out" | contains -x "stale refused 409 #80's converge run no longer waits on a question" \
	&& pass "nor is one running again or one whose tree moved on" || fail "running or stale: $out"
echo "$out" | contains -x "asking #80's converge already asks | #80's converge already asks" \
	&& pass "a session already asking, in the agent view or at a terminal's menu, is sent nothing" \
	|| fail "asking: $out"
echo "$out" | contains -x "busy refused 409 #80's converge cannot be asked now: it is working | refused 409 #80's converge cannot be asked now: it is working" \
	&& pass "and a busy one is refused however hard it is pressed, so the prompt never lands in its turn" || fail "busy: $out"
echo "$out" | contains -x "nothing yet \[\] None" \
	&& pass "none of those opened the session or recorded the stop" || fail "nothing yet: $out"
echo "$out" | contains -x "idle #80's converge asks its question again 150.0" \
	&& pass "a session at rest is asked again, and the stop is recorded so the poll does not ask too" \
	|| fail "idle: $out"
echo "$out" | contains -x "ended #80's converge asks its question again | #80's converge asks its question again" \
	&& pass "an ended session and one resting at its terminal prompt are asked too" || fail "ended: $out"
echo "$out" | contains -x "twice refused 409 #80's converge is being asked again already" \
	&& pass "a second click while the first is sent is refused" || fail "twice: $out"
echo "$out" | contains -x "sent \[('reopen-converge', False, 'ask again'), ('reopen-converge', False, 'ask again'), ('reopen-converge', True, 'ask again'), ('reopen-converge', False, 'ask again')\]" \
	&& pass "each ask brings the converge conversation back with the prompt to ask again, forced only when the press was" || fail "sent: $out"
echo "$out" | contains -x "given #80's converge carries on with your answer ('reopen-converge', False, 'answered')" \
	&& pass "a click on a question the log shows answered has the session carry on with the answer" || fail "given: $out"
echo "$out" | contains -x "typed \['ask again'\]" \
	&& pass "the prompt is typed into the session as a command would be" || fail "typed: $out"

echo "== a dismissal remembers the branch its restore will need =="

# A dismissed pull request's worktree is found by its remembered branch.
out=$(py "
import json
from pullman import workflow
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

# The resolver's routes. The third heals an entry with no remembered branch.
out=$(PYTHONPATH="$BOARD" python3 -c "
import pathlib, sys, types
sys.argv = ['board']
from pullman import server

class Snap:
    pull = server.Board.pull
    def __init__(self, pulls, trees):
        self._s = {'pulls': pulls, 'worktrees': trees}
    def snapshot(self):
        return self._s

class Gh:
    def __init__(self, branch, fork=False):
        self.branch, self.fork = branch, fork
        self.asked = 0
    def lookup(self, number):
        self.asked += 1
        return {'headRefName': self.branch, 'isCrossRepository': self.fork} if self.branch else None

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

# a fork's branch name never picks a local tree of the same name
forked = [{'number': 948, 'branch': 'other', 'fork': True}]
print('fork', resolve(None, Board(forked, trees, Gh(None)), '948'))
print('fork-gh', resolve(None, Board([], trees, Gh('other', fork=True)), '948'))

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
fresh.cfg = types.SimpleNamespace(repo_root=pathlib.Path('/tmp'), actions=None, coordinator=None)
fresh.forget_sessions = lambda: None
asked_again = []
fresh.cache = types.SimpleNamespace(expire=asked_again.append)
handler = types.SimpleNamespace(server=types.SimpleNamespace(board=fresh, drivers=server.drivers.Drivers()))
handler._pull_worktree = lambda *a: server.BoardHandler._pull_worktree(handler, *a)
handler._json = lambda status, body: None
handler._reply = lambda *a: server.BoardHandler._reply(handler, *a)
server.BoardHandler._session(handler, {'pr': '#431', 'action': 'converge'})
print('session', seen, asked_again)

# Open in checks a pull request out only when it has no worktree, then opens it
made, opened, expired = [], [], []
class Adder:
    def path_of(self, branch):
        return None
    def add_for_pull(self, number, branch, fork, under):
        made.append((number, branch, fork, under.name))
        return '/tmp'
server.open_in_editor = lambda payload: (opened.append(payload['path'])
    or types.SimpleNamespace(ok=True, message='opened', command=[]))
review = Board([{'number': 1610, 'branch': 'fix/theirs', 'fork': True}], [], Gh(None))
review.worktrees, review.cfg = Adder(), fresh.cfg
review.cache = types.SimpleNamespace(expire=expired.append)
handler.server.board = review
handler._add_pull_worktree = lambda *a: server.BoardHandler._add_pull_worktree(handler, *a)
server.BoardHandler._open_editor(handler, {'pr': '1610'})
print('opened', made, opened, expired)
made.clear(); opened.clear()
review._s['pulls'] = [{'number': 1610, 'worktree': '/tmp'}]
server.BoardHandler._open_editor(handler, {'pr': '1610'})
print('reused', made, opened)
handler.server.board = Board([], [], Gh(None))
handler.server.board.cfg = fresh.cfg
try:
    server.BoardHandler._open_editor(handler, {'pr': '1611'})
except server.ActionError as exc:
    print('nobranch', exc)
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
echo "$out" | contains "^fork None" && echo "$out" | contains "^fork-gh None" \
	&& pass "a fork's pull request never resolves to a local tree that shares its branch name" \
	|| fail "fork route: $out"
echo "$out" | contains "^fresh /tmp/share-take-in 1" \
	&& pass "a pull opened after the snapshot resolves its worktree from GitHub's branch and git's own list" \
	|| fail "fresh pull route: $out"
echo "$out" | contains "^listed /tmp/share-take-in 0" \
	&& pass "a listed pull whose worktree is newer than the snapshot is found without asking GitHub" \
	|| fail "listed pull route: $out"
echo "$out" | contains "^broken None" \
	&& pass "a failed git read answers nothing rather than raising" \
	|| fail "git failure route: $out"
echo "$out" | contains -xF "opened [(1610, 'fix/theirs', True, 'worktrees')] ['/tmp'] ['worktrees']" \
	&& pass "Open in on a pull request with no worktree checks it out, refreshes the worktree list and opens it" \
	|| fail "open-in checkout: $out"
echo "$out" | contains -xF "reused [] ['/tmp']" \
	&& pass "and on one with a worktree opens that worktree without checking anything out" \
	|| fail "open-in reuse: $out"
echo "$out" | contains -xF "nobranch #1611 has no branch the board can check out" \
	&& pass "a pull request with no known branch is refused with a reason" \
	|| fail "open-in no branch: $out"
echo "$out" | contains -xF "session [PosixPath('/tmp/share-take-in')] ['github']" \
	&& pass "and converge on a pull opened a moment ago gets its worktree, and reads the open list again" \
	|| fail "session route: $out"

# path_of reads git's own list. GIT_* variables are dropped so a hook's environment
# never points git at the real repository.
out=$(PYTHONPATH="$BOARD" python3 -c "
import os, pathlib, shutil, subprocess
from pullman.providers.worktrees import WorktreeProvider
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
# A rebase stopped on a conflict leaves the worktree detached, yet it still holds its branch.
c = ['-c', 'user.name=t', '-c', 'user.email=t@t']
wt = lambda *a: subprocess.run(['git', '-C', str(fresh), *c, *a], env=env, capture_output=True)
(fresh / 'f').write_text('ours'); wt('add', 'f'); wt('commit', '-qm', 'ours')
(root / 'f').write_text('theirs'); git('add', 'f'); git(*c, 'commit', '-qm', 'theirs')
if wt('rebase', 'main').returncode == 0:
    raise SystemExit('the rebase was meant to stop on a conflict')
tree = next(t for t in p.read()['worktrees'] if t['path'] == str(fresh.resolve()))
print(p.path_of('fix/fresh') == str(fresh.resolve()), tree.get('detached'), tree.get('branch'))
" 2>&1)
[ "$out" = "True None
True True fix/fresh" ] \
	&& pass "path_of finds a branch's worktree in git's own list, mid-rebase too, and nothing for a branch without one" \
	|| fail "path_of: $out"

# add_for_pull checks a pull request's head out from a real origin.
out=$(PYTHONPATH="$BOARD" python3 -c "
import os, pathlib, shutil, subprocess
from pullman.providers.worktrees import WorktreeProvider
env = {k: v for k, v in os.environ.items() if not k.startswith('GIT_')}
for k in [k for k in os.environ if k.startswith('GIT_')]:
    del os.environ[k]
base = pathlib.Path('$WORK/wt-pull'); shutil.rmtree(base, ignore_errors=True)
origin, root, under = base / 'origin', base / 'clone', base / 'clone' / '.claude' / 'worktrees'
def git(where, *a):
    return subprocess.run(['git', '-C', str(where), '-c', 'user.name=t', '-c', 'user.email=t@t', *a],
                          env=env, check=True, capture_output=True, text=True).stdout.strip()
origin.mkdir(parents=True)
git(origin, 'init', '-q', '-b', 'main')
git(origin, 'commit', '-q', '--allow-empty', '-m', 'init')
git(origin, 'checkout', '-q', '-b', 'fix/theirs')
git(origin, 'commit', '-q', '--allow-empty', '-m', 'theirs')
theirs = git(origin, 'rev-parse', 'HEAD')
git(origin, 'checkout', '-q', '-b', 'forked', 'main')
git(origin, 'commit', '-q', '--allow-empty', '-m', 'from a fork')
forked = git(origin, 'rev-parse', 'HEAD')
git(origin, 'update-ref', 'refs/pull/7/head', forked)
git(origin, 'checkout', '-q', 'main')
subprocess.run(['git', 'clone', '-q', str(origin), str(root)], env=env, check=True)
p = WorktreeProvider(root, None, 'main')

made = pathlib.Path(p.add_for_pull(5, 'fix/theirs', False, under))
print('same', made == (under / 'fix-theirs').resolve(), git(made, 'rev-parse', 'HEAD') == theirs,
      git(made, 'rev-parse', '--abbrev-ref', '@{u}'))
print('again', p.add_for_pull(5, 'fix/theirs', False, under) == str(made))

made = pathlib.Path(p.add_for_pull(7, 'main', True, under))
print('fork', made.name, git(made, 'rev-parse', '--abbrev-ref', 'HEAD'),
      git(made, 'rev-parse', 'HEAD') == forked, git(root, 'rev-parse', '--abbrev-ref', 'HEAD'))

# a local branch with its own commit is never reset, and nothing is added
git(origin, 'checkout', '-q', '-b', 'fix/ours', 'main')
git(origin, 'commit', '-q', '--allow-empty', '-m', 'remote')
git(root, 'fetch', '-q', 'origin')
git(root, 'branch', 'fix/ours', 'main')
git(root, 'checkout', '-q', 'fix/ours'); git(root, 'commit', '-q', '--allow-empty', '-m', 'local')
mine = git(root, 'rev-parse', 'HEAD'); git(root, 'checkout', '-q', 'main')
try:
    p.add_for_pull(9, 'fix/ours', False, under); print('diverged added')
except RuntimeError as exc:
    print('diverged', 'left alone' in str(exc), git(root, 'rev-parse', 'fix/ours') == mine,
          (under / 'fix-ours').exists())

# a stray folder in the way is refused, never written into
(under / 'fix-stray').mkdir()
git(origin, 'branch', 'fix/stray', 'main')
try:
    p.add_for_pull(11, 'fix/stray', False, under); print('stray added')
except RuntimeError as exc:
    print('stray', 'already exists' in str(exc), list((under / 'fix-stray').iterdir()))
" 2>&1)
expect_line() { echo "$out" | contains -xF -- "$1" && pass "$2" || fail "$2: $out"; }
expect_line "same True True origin/fix/theirs" \
	"a same-repository pull request is checked out on its own branch, tracking origin"
expect_line "again True" "and asked again, the existing worktree is returned rather than a second one"
expect_line "fork pr-7 pr-7 True main" \
	"a fork's head lands on pr-<number>, never on the local branch sharing its name"
expect_line "diverged True True False" \
	"a local branch with commits the pull request lacks is left alone, and no worktree is made"
expect_line "stray True []" "a folder already in the worktree's place is refused, never written into"

echo "== a merged pull request is put back even though its worktree is gone =="
# Restore checks out the merge commit in the folder holding the conversation.
expect() { echo "$out" | contains -xF -- "$1" && pass "$2" || fail "$2: $out"; }
mkdir -p "$WORK/h5"
out=$(HOME="$WORK/h5" PYTHONPATH="$BOARD" python3 -c "
import json, pathlib, subprocess, sys, types
sys.argv = ['board']
import pullman.actions.claude
import pullman.actions.common
import pullman.actions.pr_sessions
import pullman.sessions
from pullman import actions, server, state, workflow
state.adopt(pathlib.Path('$WORK/h5/state'))
pullman.sessions.adopt('rocket')
root = pathlib.Path('$WORK/h5').resolve()
def git(where, *args):
    return subprocess.check_output(['git', '-C', str(where), *args], text=True).strip()
git(root, 'init', '-q')
git(root, '-c', 'user.name=t', '-c', 'user.email=t@t', 'commit', '--allow-empty', '-qm', 'merged')
merged = git(root, 'rev-parse', 'HEAD')
gone = root / '.claude/worktrees/colocated-occurrence-rows'
cid = 'merged-converge-cid'
transcript = actions.claude._conversation_path(gone, cid)
transcript.parent.mkdir(parents=True, exist_ok=True)
transcript.write_text(json.dumps({'type': 'user', 'cwd': str(gone)}) + chr(10))
workflow.set_claude_id('542', 'converge', cid)
workflow.remember_dismissed('542', 'a merged fix', ['converge'], 'fix/duplicate-rows')

# The existing-only lookup still answers only for a folder on disk.
print('existing', actions.claude.conversation_cwd(cid), actions.claude.conversation_cwd(cid, existing_only=False) == gone)

opened = []
def resumed_in(payload, cwd, restore):
    # Asks for the folder as the real one does when no agent runs the session.
    if payload.get('new'):
        return cwd
    return restore(actions.pr_sessions.SESSION_ACTIONS[payload['action']]['kind'], cid=None) or cwd
def fake_session_action(root, payload, cwd=None, restore=None, **_):
    cwd = resumed_in(payload, cwd, restore)
    # converge refuses exactly as the real one does without a worktree
    if not (cwd and cwd.is_dir()):
        raise actions.common.ActionError('converge needs the branch' + chr(39) + 's worktree and this pull request has none')
    opened.append((payload['action'], cwd))
real_session_action = server.session_action
server.session_action = fake_session_action

class Board:
    github = types.SimpleNamespace(lookup=lambda n: None,
        view=lambda n: {'state': 'MERGED', 'mergeCommit': {'oid': merged}})
    cfg = types.SimpleNamespace(repo_root=root)
    cache = types.SimpleNamespace(expire=lambda key: None)
    pull = server.Board.pull
    def snapshot(self): return {'pulls': [], 'worktrees': []}
    def forget_sessions(self): pass
    def listed_merged(self, n): return False
replies = []
handler = types.SimpleNamespace(server=types.SimpleNamespace(board=Board(), drivers=server.drivers.Drivers()))
handler._RESTORE_ACTIONS = server.BoardHandler._RESTORE_ACTIONS
handler._pull_worktree = lambda *a: server.BoardHandler._pull_worktree(handler, *a)
handler._json = lambda status, body: replies.append(body)
try:
    server.BoardHandler._restore_pr(handler, {'pr': '542'})
    print('restored', opened == [('reopen-converge', gone)], git(gone, 'rev-parse', 'HEAD') == merged, (gone / '.git').is_file())
    print('told', 'reopened converge' in replies[0]['message'], workflow.recently_dismissed() == [])
except actions.common.ActionError as exc:
    print('refused', exc)

# An unmerged pull request resumes at its head commit, over an empty leftover folder too.
git(root, '-c', 'user.name=t', '-c', 'user.email=t@t', 'commit', '--allow-empty', '-qm', 'closed')
head = git(root, 'rev-parse', 'HEAD')
merged_github = Board.github
for number, state in (('544', 'OPEN'), ('543', 'CLOSED')):
    Board.github = types.SimpleNamespace(lookup=lambda n: None, view=lambda n, state=state: {'state': state, 'headRefOid': head})
    folders = {kind: root / '.claude/worktrees' / (state.lower() + '-' + kind) for kind in ('main', 'converge')}
    folders['converge'].mkdir(parents=True)
    for kind, folder in folders.items():
        path = actions.claude._conversation_path(folder, state.lower() + '-' + kind)
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps({'type': 'user', 'cwd': str(folder)}) + chr(10))
        workflow.set_claude_id(number, kind, state.lower() + '-' + kind)
    workflow.remember_dismissed(number, 'a fix', ['main', 'converge'], 'fix/' + number)
    opened.clear()
    server.BoardHandler._restore_pr(handler, {'pr': number})
    print(state.lower(), opened == [('open', folders['main']), ('reopen-converge', folders['converge'])],
        [git(f, 'rev-parse', 'HEAD') == head for f in folders.values()],
        [actions.claude.saved_conversation(number, k, f).conversation for k, f in folders.items()])

# Commits made there keep the folder the pull request's own.
git(folders['converge'], '-c', 'user.name=t', '-c', 'user.email=t@t', 'commit', '--allow-empty', '-qm', 'more')
print('continued', actions.merged_worktrees.for_reply(handler.server.board, '543', 'converge', starting=True) == folders['converge'])
Board.github = merged_github

# Removing a merged card with no sessions hides it, and putting it back only shows it again.
class Engine:
    running = ()
    def live(self): return []
    def kill(self, name): opened.append(('killed', name))
    def exists(self, name): return name in self.running
    def exited(self, name): return False
server.backends.current = lambda: Engine()
Board.listed_merged = lambda self, n: n == '600'
opened.clear()
server.BoardHandler._dismiss(handler, {'pr': '600', 'title': 'merged without sessions'})
print('hidden', workflow.merged_cards()[1] == ['600'], [e['pr'] for e in workflow.recently_dismissed()])
server.BoardHandler._restore_pr(handler, {'pr': '600'})
print('shown', opened, workflow.merged_cards()[1], workflow.recently_dismissed(), replies[-1]['message'])

# Removing a merged card whose sessions the sweeper already ended keeps them in the trash.
swept = types.SimpleNamespace(name='pr-601-converge', kind='converge', pr='601')
server.dismiss_sessions(Engine(), '601', 'swept fix', 'fix/swept', held=[swept])
server.BoardHandler._dismiss(handler, {'pr': '601', 'title': 'swept fix'})
print('swept', [(e['kinds'], e['branch']) for e in workflow.recently_dismissed() if e['pr'] == '601'])
opened.clear()
def fake_reopen(root, payload, cwd=None, restore=None, **_):
    resumed_in(payload, cwd, restore)
    opened.append(payload['action'])
server.session_action = fake_reopen
server.BoardHandler._restore_pr(handler, {'pr': '601'})
print('reopened', opened)

# A merged pull request outside the merged list draws no card, so it reopens a session.
Board.github = types.SimpleNamespace(lookup=lambda n: {'state': 'MERGED'}, view=lambda n: {'state': 'MERGED'})
workflow.remember_dismissed('602', 'old merge', [], '')
opened.clear()
server.BoardHandler._restore_pr(handler, {'pr': '602'})
print('unlisted', opened, [e['pr'] for e in workflow.recently_dismissed() if e['pr'] == '602'])

# A merged card whose folder outside the worktree directory is gone still comes back.
sibling = pathlib.Path('$WORK/h5/sibling')
cid3 = 'sibling-cid'
t3 = actions.claude._conversation_path(sibling, cid3); t3.parent.mkdir(parents=True, exist_ok=True)
t3.write_text(json.dumps({'type': 'user', 'cwd': str(sibling)}) + chr(10))
workflow.set_claude_id('600', 'converge', cid3)
workflow.remember_dismissed('600', 'ran beside the repo', ['converge'], '')
workflow.set_merged_removed('600', True)
opened.clear()
server.BoardHandler._restore_pr(handler, {'pr': '600'})
print('sibling', opened, workflow.merged_cards()[1], [e['pr'] for e in workflow.recently_dismissed() if e['pr'] == '600'],
    'Start a new session from its card' in replies[-1]['message'], sibling.exists())

# Outside the merged list only a session draws the card, so a new main session opens.
workflow.set_claude_id('603', 'converge', cid3)
workflow.remember_dismissed('603', 'old merge beside the repo', ['converge'], '')
opened.clear()
def fake_start(root, payload, cwd=None, restore=None, **_):
    resumed_in(payload, cwd, restore)
    opened.append((payload['action'], payload.get('new')))
server.session_action = fake_start
def removed(number='603'): return [e['pr'] for e in workflow.recently_dismissed() if e['pr'] == number]
# Without an answer from GitHub a retry may still help, so the entry stays.
answering = Board.github
Board.github = types.SimpleNamespace(lookup=lambda n: None, view=lambda n: None)
try:
    server.BoardHandler._restore_pr(handler, {'pr': '603'})
except actions.common.ActionError as exc:
    print('unverified', opened, removed(), exc.status)
Board.github = answering
server.BoardHandler._restore_pr(handler, {'pr': '603'})
print('unlisted sibling', opened, removed(), 'converge (Cannot reopen' in replies[-1]['message'], sibling.exists())

# Claude deletes old transcripts, so a saved conversation can be gone for good.
def reopening(root, payload, **options):
    if payload['action'] == 'open':
        return fake_start(root, payload, **options)
    return real_session_action(root, payload, **options)
server.session_action = reopening
for kind in ('converge', 'review'):
    workflow.set_claude_id('604', kind, 'deleted-' + kind)
workflow.remember_dismissed('604', 'old merge without transcripts', ['converge', 'review'], '')
opened.clear()
server.BoardHandler._restore_pr(handler, {'pr': '604'})
print('unlisted deleted', opened, removed('604'), replies[-1]['message'].count('there is no saved conversation to bring back'))

# An unmerged pull request's folder outside the worktree directory is not recreated either.
for number, state in (('605', 'CLOSED'), ('606', 'OPEN')):
    Board.github = types.SimpleNamespace(lookup=lambda n: None, view=lambda n, state=state: {'state': state, 'headRefOid': head})
    for kinds in (['main'], ['converge'], ['main', 'converge']):
        for kind in kinds:
            workflow.set_claude_id(number, kind, cid3)
        workflow.remember_dismissed(number, 'ran beside the repo', kinds, '')
        opened.clear()
        server.BoardHandler._restore_pr(handler, {'pr': number})
        told = replies[-1]['message']
        print(state.lower(), 'sibling', kinds, opened, removed(number), 'main (new conversation)' in told,
            all(kind + ' (Cannot reopen' in told for kind in kinds), sibling.exists())
    print(state.lower(), 'start', actions.merged_worktrees.for_reply(handler.server.board, number, 'converge', starting=True))

# A main session started since the removal keeps running.
Engine.running = (pullman.sessions.session_name('605', 'main'),)
workflow.remember_dismissed('605', 'opened again', ['converge'], '')
opened.clear()
server.BoardHandler._restore_pr(handler, {'pr': '605'})
print('already running', opened, removed('605'), 'main (already running)' in replies[-1]['message'])
Engine.running = ()

# A fork's latest head may be unreviewed, so it is never checked out for an agent.
for number, state in (('609', 'OPEN'), ('610', 'CLOSED')):
    Board.github = types.SimpleNamespace(lookup=lambda n: None,
        view=lambda n, state=state: {'state': state, 'headRefOid': head, 'isCrossRepository': True})
    folder = root / '.claude/worktrees' / ('fork-' + number)
    path = actions.claude._conversation_path(folder, 'fork-' + number)
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps({'type': 'user', 'cwd': str(folder)}) + chr(10))
    workflow.set_claude_id(number, 'main', 'fork-' + number)
    workflow.remember_dismissed(number, 'from a fork', ['main'], '')
    opened.clear()
    server.BoardHandler._restore_pr(handler, {'pr': number})
    print('fork', state.lower(), opened, removed(number), 'comes from a fork' in replies[-1]['message'], folder.exists())

# A folder still on disk is resumed in when it lies outside the worktree directory. One inside
# that holds something else is left alone. Only the launch itself is replaced here.
actions.pr_sessions.opens_in_driver = lambda *a, **k: True
actions.pr_sessions.picked_launch = lambda pr, spec, where, *a: where
actions.pr_sessions._open_in_driver = lambda name, where, *a: opened.append((name, where))
sibling.mkdir()
taken = root / '.claude/worktrees/taken'
taken.mkdir(); (taken / 'note.txt').write_text('mine')
t4 = actions.claude._conversation_path(taken, 'taken-cid'); t4.parent.mkdir(parents=True, exist_ok=True)
t4.write_text(json.dumps({'type': 'user', 'cwd': str(taken)}) + chr(10))
for number, cid4 in (('607', cid3), ('608', 'taken-cid')):
    workflow.set_claude_id(number, 'converge', cid4)
    workflow.remember_dismissed(number, 'folder still there', ['converge'], '')
    opened.clear()
    server.BoardHandler._restore_pr(handler, {'pr': number})
    if number == '607':
        print('outside', opened == [('rocket-pr-607-converge', sibling)], removed(number))
    else:
        print('taken', opened, removed(number), 'converge needs the branch' in replies[-1]['message'], (taken / 'note.txt').read_text())

# The same goes for an unlisted merged pull request, also when another worktree took the folder.
reused = root / '.claude/worktrees/reused'
git(root, 'worktree', 'add', '--quiet', '-b', 'other-work', str(reused), merged)
t5 = actions.claude._conversation_path(reused, 'reused-cid'); t5.parent.mkdir(parents=True, exist_ok=True)
t5.write_text(json.dumps({'type': 'user', 'cwd': str(reused)}) + chr(10))
Board.github = types.SimpleNamespace(lookup=lambda n: None, commits=lambda n: [head],
    view=lambda n: {'state': 'MERGED', 'headRefOid': head, 'mergeCommit': {'oid': head}})
for number, cid5, why in (('611', 'taken-cid', 'no longer a worktree'), ('612', 'reused-cid', 'Another worktree')):
    workflow.set_claude_id(number, 'main', cid5)
    workflow.remember_dismissed(number, 'folder reused', ['main'], '')
    opened.clear()
    server.BoardHandler._restore_pr(handler, {'pr': number})
    print('merged', number, opened, removed(number), why in replies[-1]['message'])
print('untouched', (taken / 'note.txt').read_text(), git(reused, 'branch', '--show-current'))
Board.github = answering

# A folder that is already there is used as it is, never emptied.
kept = pathlib.Path('$WORK/h5/kept'); kept.mkdir(); (kept / 'note.txt').write_text('mine')
cid2 = 'kept-cid'
t2 = actions.claude._conversation_path(kept, cid2); t2.parent.mkdir(parents=True, exist_ok=True)
t2.write_text(json.dumps({'type': 'user', 'cwd': str(kept)}) + chr(10))
workflow.set_claude_id('77', 'converge', cid2)
got = actions.merged_worktrees.for_reply(handler.server.board, '77', 'converge')
print('kept', got is None, (kept / 'note.txt').read_text())
print('nothing', actions.merged_worktrees.for_reply(handler.server.board, '78', 'converge'))
" 2>&1)
expect "existing None True" "a lookup of a gone folder still answers nothing unless asked to name it"
expect "restored True True True" "a merged pull request comes back with its merge commit in the original worktree"
expect "told True True" "the board reports the reopened conversation, and the card leaves the removed list"
expect "open True [True, True] ['open-main', 'open-converge']" "a pull request reopened before Restore resumes its conversations at its head commit too"
expect "closed True [True, True] ['closed-main', 'closed-converge']" "a closed pull request whose worktree is gone resumes its conversations at its head commit"
expect "continued True" "a rebuilt worktree with new commits still belongs to its closed pull request"
expect "hidden True ['600']" "removing a merged card hides it and files it in the trash"
expect "shown [] [] [] #600 is back" "putting back a merged card with no sessions shows it again and opens nothing"
expect "swept [(['converge'], 'fix/swept')]" "removing a merged card after its sessions were swept keeps them in the trash"
expect "reopened ['reopen-converge']" "and putting it back reopens the swept sessions"
expect "unlisted ['open'] []" "a merged pull request the merged list does not hold reopens its main session, so its card is drawn"
expect "sibling [] [] [] True False" "a merged card whose sessions cannot reopen still comes back, and says why"
expect "unverified [] ['603'] 409" "a folder outside the worktree directory keeps the removed entry while GitHub does not answer"
expect "unlisted sibling [('open', True)] [] True False" "and an unlisted merged pull request gets a new main session, so its card is drawn"
expect "unlisted deleted [('open', True)] [] 2" "and one whose saved conversations were deleted gets a new main session too"
for state in closed open; do
	for kinds in "['main']" "['converge']" "['main', 'converge']"; do
		expect "$state sibling $kinds [('open', True)] [] True True False" "a $state pull request that ran outside the worktree directory comes back in a new conversation, and Restore says so ($kinds)"
	done
	expect "$state start None" "and opening a session of that $state pull request is planned normally"
done
expect "already running [] [] True" "a main session started since the removal is kept, not replaced"
for state in open closed; do
	expect "fork $state [('open', True)] [] True False" "the $state pull request of a fork gets a new main session, and its head is not checked out"
done
expect "outside True []" "a conversation whose folder outside the worktree directory still exists resumes there"
expect "taken [('open', True)] [] True mine" "and one whose worktree folder holds something else gets a new main session"
expect "merged 611 [('open', True)] [] True" "an unlisted merged pull request whose folder is no longer a worktree gets a new main session"
expect "merged 612 [('open', True)] [] True" "and so does one whose folder now holds another worktree"
expect "untouched mine other-work" "and whatever took the folder is left alone"
expect "kept True mine" "a folder already on disk is used as it is, never emptied"
expect "nothing None" "a pull request with no remembered conversation gets no folder"

echo "== an account switch moves running sessions over, and only ones at rest =="
# An account switch restarts each session only at rest: never with a turn running, a
# background job, a typed prompt, an open menu, or no conversation on disk.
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
  ❯ 1. yes
    2. no
Enter to select · Esc to cancel'
DRAFT='────
❯ fix the tile cache
────
  ⏵⏵ bypass permissions on'
# What Claude shows once the limit stops a turn: its caret marks an option, not typed text.
LIMIT_MENU='⏺ Teammate @law-usa-2 failed: You'"'"'ve hit your Fable limit · resets Dec 10 at 3am
▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔
  What do you want to do?

  ❯ 1. Stop and wait for limit to reset
    2. Wait here, then continue automatically at Dec 10 at 3am
    3. Switch to usage credits

  Enter to confirm · Esc to cancel'
out=$(REST="$REST" WORKING="$WORKING" MENU="$MENU" DRAFT="$DRAFT" LIMIT_MENU="$LIMIT_MENU" py "
import os
from pullman import account_moves as m
at = dict(ended=False, running=True, conversation=True, tree=True, reader=False, turn_open=False,
          busy_below=False, screen=os.environ['REST'], at_rest=True)
def v(**over):
    return m.decide(**{**at, **over})[0]
print('rest', v())
print('ended', v(ended=True))
print('noclaude', v(running=False))
print('noconv', v(conversation=False))
print('notree', v(tree=False))
print('reader', v(reader=True))
print('below', v(busy_below=True))
print('midturn', v(turn_open=True))
print('unread', v(turn_open=None))
print('working', v(screen=os.environ['WORKING']))
print('menu', v(screen=os.environ['MENU']))
hints = 'enter to confirm · esc to cancel'
draft = os.environ['DRAFT']
print('quoted', v(cut_off=True, screen=draft.replace('fix the tile cache', hints)),
      v(cut_off=True, screen=hints + chr(10) + draft),
      v(cut_off=True, screen='esc to cancel' + chr(10) + draft.replace('fix the tile cache', 'enter to select')))
menu = os.environ['MENU'].lower()
print('trailing', v(screen=menu + chr(10) + os.environ['REST']),
      v(screen=menu + chr(10) + '  Model: Opus 5.5' + chr(10) + '  ⏵⏵ bypass permissions on'),
      v(cut_off=True, screen=os.environ['LIMIT_MENU'] + chr(10) + draft))
custom = os.environ['REST'].replace('⏵⏵', '⚠ Usage limit reached' + chr(10) + '  custom status' + chr(10) + '  ⏵⏵')
print('custom', v(screen=menu + chr(10) + custom),
      v(cut_off=True, screen=os.environ['LIMIT_MENU'] + chr(10) + custom.replace('❯', '❯ draft')))
print('old', v(screen=hints + chr(10) + os.environ['REST']))
print('draft', v(screen=os.environ['DRAFT']))
print('fresh', v(at_rest=False))
# The reason for a session that can never move must not read like a wait.
print('order', v(conversation=False, busy_below=True, reader=True))
# Cut off by a usage limit: the settle time and a reader no longer hold it.
print('cut', v(cut_off=True, screen=os.environ['WORKING'], at_rest=False), v(cut_off=True, screen=os.environ['MENU']),
      v(cut_off=True, reader=True))
for label, menu in [('cutmenu', os.environ['LIMIT_MENU']), ('lowercase', os.environ['LIMIT_MENU'].lower())]:
    print(label, v(cut_off=True, screen=menu), v(screen=menu))
wrapped = os.environ['LIMIT_MENU'].lower().replace(' at dec', chr(10) + '       at dec')
variant = wrapped.replace('for limit to reset', 'for the weekly limit to reset (default)')
print('wrapped', v(cut_off=True, screen=wrapped), v(screen=wrapped), v(cut_off=True, screen=variant))
picker = os.environ['MENU'].lower()
extra = picker.replace('esc to cancel', 'tab to edit · ↑/↓ to navigate · esc to cancel')
print('keys', v(screen=extra, cut_off=True), v(screen=extra.replace('· esc', '·' + chr(10) + 'esc'), cut_off=True),
      v(screen=wrapped.replace('· esc', '·' + chr(10) + 'esc'), cut_off=True))
print('picker', v(cut_off=True, screen=picker),
      v(cut_off=True, screen=os.environ['LIMIT_MENU'] + chr(10) + picker.replace('select', 'confirm')))
codex = '› 1. Yes' + chr(10) + '  Press enter to confirm or esc to cancel'
print('codexmenu', v(screen=codex, agent='codex'), v(cut_off=True, screen=codex, agent='codex'))
print('cutkeeps', v(cut_off=True, screen=os.environ['DRAFT']),
      v(cut_off=True, busy_below=True), v(cut_off=True, turn_open=True))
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
expect "quoted wait wait wait" "hints in a draft, earlier output or unrelated rows cannot hide an unsent prompt"
expect "trailing wait wait wait" "a menu can sit above the status and empty box, but a draft below it still holds a move"
expect "custom wait wait" "custom status lines under the input box preserve both choices and drafts"
expect "old move" "an earlier menu footer above an idle prompt no longer holds the session"
expect "draft wait" "one with a typed but unsent prompt waits"
expect "fresh wait" "one that has only just finished waits until it has been at rest a while"
expect "order leave" "a session that can never move says so, rather than promising a wait"
expect "cut move wait move" \
	"a session cut off by a usage limit can move while working or open in the board, but waits on an ordinary menu"
expect "cutmenu move wait" "the limit's own menu holds a cut-off session no longer, but still holds any other"
expect "lowercase move wait" "lowercase key hints also mark the selected limit option as a choice, not a draft"
expect "wrapped move wait move" "a wrapped option or a changed reset label still identifies the limit menu"
expect "keys wait wait move" "extra key hints and a wrapped footer preserve the kind of choice"
expect "picker wait wait" "a lowercase picker still needs an answer, even with an earlier limit menu on screen"
expect "codexmenu wait move" "a cut-off Codex session keeps its existing menu exception"
expect "cutkeeps wait wait wait" "but still waits for a typed prompt, work running under it, or an open turn"

WATCHER='/bin/sh -c exec 3<&0; "$@" & watcher=$!; wait $watcher sh /opt/homebrew/bin/git -c core.fsmonitor= fsmonitor--daemon run'
out=$(LIMIT_MENU="$LIMIT_MENU" WATCHER="$WATCHER" py "
import os
from pullman import account_moves as m, attention
print('empty', m.typed_but_not_sent('────' + chr(10) + '❯ ' + chr(10) + '────'))
print('typed', m.typed_but_not_sent('❯ run the gate'))
print('scrolled', m.typed_but_not_sent('───── ↑ 1 more ──' + chr(10) + '  the rest' + chr(10) + '────'))
print('bare caret', m.typed_but_not_sent(chr(10).join(['────', '❯ Run this:', '  ❯', '────'])))
print('codex bare caret', m.typed_but_not_sent(chr(10).join(['› Run this:', '', '  ›']), m.agents.CODEX))
print('menu', m.typed_but_not_sent(os.environ['LIMIT_MENU']))
quoted = ['  ❯ 1. Yes', '    2. No', '  Enter to select · Esc to cancel', '────', '  ⏵⏵ on']
for label, top in (('whole', ['a reply', '────', '❯ What is this:']), ('scrolled', ['a reply', '─── ↑ 1 more ──'])):
    screen = chr(10).join([*top, *quoted])
    print('quoted menu', label, m.typed_but_not_sent(screen), attention.choosing(screen, skip_limit=True))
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
    {'pid': 35, 'ppid': 31, 'command': '/Applications/Acme.app/Contents/MacOS/acme-desktop --mcp'},
    {'pid': 36, 'ppid': 31, 'command': 'npm exec @playwright/mcp@latest'},
    {'pid': 37, 'ppid': 31, 'command': os.environ['WATCHER']},
    {'pid': 38, 'ppid': 31, 'command': '/bin/bash /opt/tools/mcp-server.sh --stdio'},
    {'pid': 39, 'ppid': 31, 'command': '/bin/bash -c run-db | tee log'},
    {'pid': 390, 'ppid': 31, 'command': 'sh -c serve-docs'},
    {'pid': 40, 'ppid': 0, 'command': 'bash -lc claude'},
    {'pid': 41, 'ppid': 40, 'command': 'claude --resume jkl'},
    {'pid': 42, 'ppid': 41, 'command': '/bin/zsh -c source ~/.claude/shell-snapshots/snapshot-zsh-1.sh && eval git fsmonitor--daemon run && pwd -P'},
    {'pid': 43, 'ppid': 41, 'command': 'npm exec @playwright/mcp@latest'},
    {'pid': 44, 'ppid': 41, 'command': os.environ['WATCHER']},
]
import json
from pathlib import Path
project = Path('$WORK/mcp-project')
project.mkdir()
(project / '.mcp.json').write_text(json.dumps({'mcpServers': {'docs': {'command': 'sh', 'args': ['-c', 'serve-docs']}}}))
state = Path.home() / '.claude.json'
print('unlisted server', m.agent_under(rows, 30)[1])
state.write_text(json.dumps({'mcpServers': {'db': {'command': 'bash', 'args': ['-c', 'run-db | tee log']}, 'web': {'type': 'http'}},
                             'projects': {'/gone': None}}))
print('unlisted account server', m.agent_under(rows, 30)[1])
from pullman.accounts import store
account = store.new_home('claude')
store.save(account)
(account.home / '.claude.json').write_text(json.dumps({'projects': {str(project): {}}}))
c, busy = m.agent_under(rows, 1); print('quiet', c['pid'], busy)
c, busy = m.agent_under(rows, 10); print('busy', c['pid'], busy)
c, busy = m.agent_under(rows, 20); print('none', c, busy)
c, busy = m.agent_under(rows, 30); print('helpers', c['pid'], busy)
c, busy = m.agent_under(rows, 40); print('shell', c['pid'], busy)
(project / '.mcp.json').write_text('[' * 200000)
print('unreadable servers', m.agent_under(rows, 30)[1])
state.unlink()
store.drop(account); store.delete_home(account)
print('model', *(m.flag_of(c, '--model') for c in (rows[1]['command'], 'claude --model=sonnet', 'claude')), m.flag_of('claude --effort max', '--effort'))
")
expect "empty False" "an empty input box is not a draft"
expect "typed True" "and text left in it is"
expect "scrolled True" "as is text that scrolled the caret out of the box"
expect "bare caret True" "as is a draft whose last row is only a caret"
expect "codex bare caret True" "even after a blank line in a Codex box"
expect "quoted menu whole True False" "as is a draft that quotes a menu, which is not a choice"
expect "quoted menu scrolled True False" "even when that draft scrolled the box"
expect "menu False" "a menu's highlighted option is not a draft, since a menu has no input box"
expect "quiet 2 False" "a Claude with nothing under it is at rest"
expect "busy 11 True" "a Claude with a build running under it is not, and is found by its path too"
expect "none None False" "a shell with no Claude in it is recognised as such"
expect "helpers 31 False" "a language server, an MCP server, even one a shell runs, caffeinate or Claude's own git watcher under a Claude is not work, or the session would never move"
expect "unlisted account server True" "and so does one only an added account's session would know"
expect "unreadable servers True" "a server list that cannot be read names no server"
expect "unlisted server True" "while one started with a shell command that Claude's config does not name counts as work"
expect "shell 41 True" "a background shell beside an MCP server and the git watcher is work, even one that names the watcher"
expect "model opus sonnet None max" "the model and effort a running Claude was launched with are carried over"

out=$(py "
import time
from pullman import account_moves as m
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
import pullman.actions.accounts
import pullman.actions.claude
from pullman import actions, sessions, workflow
from pathlib import Path
tree = Path('$WORK/tree'); tree.mkdir(exist_ok=True)
s = sessions.Session(name='rocket-pr-77', pr='77', kind='main', touched=0.0)
print('nocid', actions.accounts.move_command(s, tree, tree, 'opus'))
workflow.set_claude_id('77', 'main', 'cid-77')
print('nofile', actions.accounts.move_command(s, tree, tree, 'opus'))
path = actions.claude._conversation_path(tree, 'cid-77'); path.parent.mkdir(parents=True); path.write_text('{}')
cmd, where = actions.accounts.move_command(s, tree, tree, 'opus')
print('resume', '--resume cid-77' in cmd, '--session-id' in cmd, '--model opus' in cmd, where == tree)
print('badmodel', 'rm -rf' in actions.accounts.move_command(s, tree, tree, 'opus; rm -rf /')[0])
")
expect "nocid None" "a session with no remembered conversation cannot be moved"
expect "nofile None" "nor one whose conversation is not on disk, rather than being emptied"
expect "resume True False True True" "a movable one resumes its own conversation, on its own model, where it lives"
expect "badmodel False" "a model read off a command line never reaches the shell unchecked"

# Every live session is owed a move, and switching to the account in use moves nothing.
out=$(py "
import types
from dataclasses import replace
from pullman import accounts, backends, sessions, account_moves as m
from pullman.accounts import store
from pullman.actions.accounts import account_action
from pullman.actions.common import ActionError
from pullman.drivers import Drivers
work = replace(store.new_home('claude'), email='work@example.org')
store.save(work)
states = {}
accounts.check = lambda a, limits: accounts.Report(a, states.get(a.id, accounts.OK), error='no answer')
class Engine:
    def live(self):
        return [sessions.Session(name=n, pr='1', kind='main', touched=0.0) for n in ('rocket-pr-1', 'rocket-work-abcd')]
backends.current = lambda: Engine()
board = Drivers()
board.add('rocket-pr-2', types.SimpleNamespace(state=lambda: 'idle', agent='claude'))
def switch(account, provider='claude'):
    try:
        return account_action(None, {'op': 'use', 'provider': provider, 'account': account}, drivers=board).message
    except ActionError as exc:
        return 'refused: ' + str(exc)
states[work.id] = accounts.SIGNED_OUT
print('out', switch(work.id).startswith('refused: work@example.org is signed out'), m.last_switch())
del states[work.id]
said = switch(work.id)
print('switch', accounts.in_use('claude').account.id == work.id, m.pending()['account'], m.pending()['sessions'], '3 running sessions' in said)
record = m.last_switch()
print('record', record['account'], '|', record['previous'], record['at'] >= accounts.in_use('claude').switched_at)
print('same', 'already' in switch(work.id), m.last_switch() == record)
print('gone', switch('claude-ffffff'))
provider = types.SimpleNamespace(refresh=lambda: True)
print('refresh', account_action(provider, {'op': 'refresh'}).message)
store.drop(work)
m._path().unlink(); m._switch_path().unlink()
")
expect "out True None" "an account that is signed out is refused, and nothing is recorded"
expect "switch True work@example.org ['rocket-pr-1', 'rocket-pr-2', 'rocket-work-abcd'] True" \
	"a switch owes every running session a move, in a terminal or a driver, and says how many"
expect "record work@example.org | test@example.org True" \
	"the board's record is never older than the shared one, so it does not take on its own switch"
expect "same True True" "switching to the account already in use changes nothing"
expect "gone refused: that account is not in the list any more" "an account removed meanwhile is refused"
expect "refresh checking every account's limits" "a refresh starts a check"

# A switch the host made reaches each board as an ask to move its own sessions.
out=$(py "
import types
from dataclasses import replace
from pullman import backends, sessions, account_moves as m
from pullman.accounts import store
from pullman.actions.accounts import take_host_switch
from pullman.actions.common import ActionError
from pullman.drivers import Drivers
work = replace(store.new_home('claude'), email='work@example.org')
store.save(work)
class Engine:
    def live(self):
        return [sessions.Session(name='rocket-pr-1', pr='1', kind='main', touched=0.0)]
backends.current = lambda: Engine()
board = Drivers()
board.add('rocket-pr-2', types.SimpleNamespace(state=lambda: 'idle', agent='claude'))
def ask(provider='claude', previous='old@example.org'):
    try:
        result, moving = take_host_switch(provider, previous, board)
        return f'{moving} {result.message}'
    except ActionError as exc:
        return 'refused: ' + str(exc)
print('none', ask())
store.use(work)
print('asked', ask())
print('moves', m.pending()['account'], m.pending()['sessions'], m.last_switch()['previous'])
print('again', ask(previous='someone else'), m.last_switch()['previous'])
print('codex', ask('codex'))
print('unknown', ask('nope'))
store.drop(work)
m._path().unlink(); m._switch_path().unlink()
")
expect "none refused: no switch was made" "a board asked before any switch was made moves nothing"
expect "asked 2 switched to work@example.org. New sessions start on it now, and the 2 running sessions move over one by one as each finishes what it is doing" \
	"the host's ask owes every running session of the board a move, and says how many"
expect "moves work@example.org ['rocket-pr-1', 'rocket-pr-2'] old@example.org" "named after the account switched to and the one left"
expect "again 2 already moving to work@example.org old@example.org" \
	"asked again, or after the board took the switch on itself, it keeps the move it has"
expect "codex refused: no switch was made" "an agent nobody switched is left alone"
expect "unknown refused: unknown agent" "and an agent the board does not know is refused"

# While a session restarts, nothing may be typed into it or open a second one.
out=$(py "
import pullman.actions.common
import pullman.actions.pr_sessions
import pullman.actions.work
from pullman import actions, backends, backlog, sessions, account_moves as m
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

# The pass restarts one session at a time, off the request thread, naming why it skips others.
out=$(REST="$REST" WORKING="$WORKING" py "
import os, threading, time, types
import json
from pullman import account_mover, account_watch, sessions, account_moves as m
from pullman.drivers import Drivers
from pathlib import Path

moved = []
gate = threading.Event()
def fake_move(engine, sess, repo_root, launched_in, claude_command):
    gate.wait(5)
    moved.append((sess.name, claude_command))
account_mover.move_session = fake_move
account_mover.move_conversation = lambda sess, where, root: ('cid', where)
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
rows.append({'pid': pid['rocket-pr-3'] + 2, 'ppid': pid['rocket-pr-3'] + 1, 'command': 'zsh -c cargo build'})
m.process_table = lambda: rows

class Engine:
    def launched(self, name): return (Path('$WORK'), pid[name])
class Terms:
    def get(self, name): return None
    def close(self, name): pass
class Board:
    cfg = types.SimpleNamespace(repo_root=Path('$WORK'))
    accounts = None
    def forget_sessions(self): pass
handler = types.SimpleNamespace(server=types.SimpleNamespace(
    terminals=Terms(), board=Board(), move_waiting={}, account_watch=account_watch.Watch(), drivers=Drivers()))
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
while time.time() < deadline and not (len(moved) > 1 and not m.is_moving(moved[1][0])):
    time.sleep(0.02)
print('next', [n for n, _ in moved], sorted(m.pending()['sessions']))
# An unreadable process table or session root is no evidence the Claude has gone.
m.process_table = lambda: None
blind = advance(handler.server, Engine(), live, facts, waiting)
print('blind', sorted(m.pending()['sessions']), blind['waiting'].get('rocket-pr-3'))
m.process_table = lambda: rows
# A subagent runs inside the agent, so only its transcript shows it.
m.process_table = lambda: [r for r in rows if 'cargo' not in r['command']]
account_mover.subagents_wrote = lambda name: name == 'rocket-pr-3'
delegating = advance(handler.server, Engine(), live, facts, waiting)
print('delegating', sorted(m.pending()['sessions']), delegating['waiting'].get('rocket-pr-3'))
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
expect "delegating ['rocket-pr-3'] it is still running something in the background" \
	"a session at its prompt whose subagent still writes is held too"
expect "blind ['rocket-pr-3'] what is running in it could not be read" \
	"a process table that could not be read settles nothing and says why"
expect "rootless ['rocket-pr-3'] what is running in it could not be read" \
	"and neither does a session whose root could not be read"

echo "== a move never cuts a turn off =="
# A session mid-turn can show no child process and nothing on screen, so the
# transcript decides whether a turn is open, asked again just before the kill.
out=$(py "
import json, os, pathlib
from pullman import account_moves as m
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
# Esc and a local command start no turn, and a real prompt after either does.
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
# Claude holds its queue while it waits for a usage limit to reset, so notifications
# queued behind the limit error start no turn, and the session is at rest.
limit = {'type': 'assistant', 'isApiErrorMessage': True, 'timestamp': '2026-12-04T14:21:14.000Z',
         'message': {'model': '<synthetic>', 'stop_reason': 'stop_sequence',
                     'content': [{'type': 'text', 'text': 'You' + chr(39) + 've hit your weekly limit · resets 6am'}]}}
waits = {'type': 'system', 'subtype': 'informational', 'content': 'Usage limit reached · set to continue automatically at 6am'}
enqueue = {'type': 'queue-operation', 'operation': 'enqueue'}
print('held', m.turn_open(t('l1', go, limit, waits, {'type': 'pr-link'}, enqueue, enqueue)))
other = dict(limit, message=dict(limit['message'], content=[{'type': 'text', 'text': 'API Error: Connection lost mid-response.'}]))
print('othererror', m.turn_open(t('l2', go, other, enqueue)))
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
expect "held False" "notifications queued behind a usage limit start no turn, so the session is at rest"
expect "othererror True" "but ones queued behind any other error still count as a turn starting"
expect "subagent False" "a subagent's entries say nothing about the main turn"
expect "missing None None" "an absent or empty transcript is not read as at rest"
expect "large False" "a transcript larger than the tail is judged from its end"
expect "rest True" "a conversation untouched since the verdict is still at rest"
expect "woke False False" "any growth since the verdict refuses the kill, and so does a transcript that is gone"

# A session mid-turn is held and named, and one that wakes before the kill keeps running.
out=$(REST="$REST" py "
import json, os, threading, time, types, pathlib
from pullman import account_mover, account_watch, sessions, account_moves as m
from pullman.drivers import Drivers
from pathlib import Path

d = pathlib.Path('$WORK/midturn'); d.mkdir(exist_ok=True)
line = lambda e: json.dumps(e) + chr(10)
end = {'type': 'assistant', 'message': {'stop_reason': 'end_turn'}}
result = {'type': 'user', 'message': {'content': [{'type': 'tool_result'}]}}
(d / 'rocket-pr-1.jsonl').write_text(line(result))
(d / 'rocket-pr-2.jsonl').write_text(line(end))
account_mover.conversation_file = lambda sess, where, root: d / (sess.name + '.jsonl')
account_mover.move_conversation = lambda sess, where, root: ('cid', where)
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
    accounts = None
    def forget_sessions(self): pass
handler = types.SimpleNamespace(server=types.SimpleNamespace(terminals=Terms(), board=Board(), move_waiting={},
                                                             account_watch=account_watch.Watch(), drivers=Drivers()))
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

echo "== a merged pull request's sessions end once they are all at rest =="
# A merged card is drawn from its live sessions, and a converge session sits at
# its prompt for good once its pull request merges. Each card's sessions end once
# all of them have been at rest for a while, through the Remove button's dismissal.
out=$(REST="$REST" py "
import json, os, threading, time, types, pathlib
from pullman import merged_cards, sessions, workflow, account_moves as m

d = pathlib.Path('$WORK/merged'); d.mkdir(exist_ok=True)
line = lambda e: json.dumps(e) + chr(10)
end = {'type': 'assistant', 'message': {'stop_reason': 'end_turn'}}
result = {'type': 'user', 'message': {'content': [{'type': 'tool_result'}]}}
def transcript_of(sess, where, root):
    path = d / (sess.name + '.jsonl')
    if not path.exists():
        path.write_text(line(end))
    return path
merged_cards.conversation_file = transcript_of
merged_cards.move_conversation = lambda sess, where, root: ('cid', where)
(d / 'rocket-pr-907-converge.jsonl').write_text(line(result))

# 901 at rest. 902 one of two sessions runs a build. 903 open in the board.
# 904 open. 905 at rest only briefly. 906 pinned. 907 mid-turn. 908 record unreadable.
# 909 a driver session at rest. 910 a driver session mid-turn.
names = ['rocket-pr-901-converge', 'rocket-pr-902-converge', 'rocket-pr-902-merge',
         'rocket-pr-903-review', 'rocket-pr-904-converge', 'rocket-pr-905-converge',
         'rocket-pr-906-converge', 'rocket-pr-907-converge', 'rocket-pr-908-converge']
pid = {n: 100 * (i + 1) for i, n in enumerate(names)}
rows = []
for n in names:
    rows += [{'pid': pid[n], 'ppid': 1, 'command': 'bash'},
             {'pid': pid[n] + 1, 'ppid': pid[n], 'command': 'claude --resume x'}]
rows.append({'pid': pid['rocket-pr-902-merge'] + 2, 'ppid': pid['rocket-pr-902-merge'] + 1, 'command': 'zsh -c cargo build'})
m.process_table = lambda: rows

class Engine:
    def __init__(self): self.alive = list(names)
    def live(self):
        return [sessions.Session(name=n, pr=n.split('-')[2], kind=n.split('-')[3], touched=0.0) for n in self.alive]
    def launched(self, name): return (d, pid[name])
    def exists(self, name): return name in self.alive
    def kill(self, name): self.alive.remove(name)
class Drivers:
    def __init__(self):
        self.alive, self.rejoining, self.busy = ['rocket-pr-909-converge', 'rocket-pr-910-review'], [], []
    def running(self, name):
        agent = 'codex' if name == 'rocket-pr-913-converge' else 'claude'
        return types.SimpleNamespace(agent=agent, state=lambda: 'idle', runs_subagents=lambda: False,
                                     runs_commands=lambda: name in self.busy) if name in self.alive else None
    def runs_background(self, name): return name in self.busy
    def outdated(self, name): return False
    def unjoined(self): return self.rejoining
    def live(self):
        return [sessions.Session(name=n, pr=n.split('-')[2], kind=n.split('-')[3], touched=0.0) for n in self.alive]
    def end(self, name):
        if name not in self.alive:
            return False
        self.alive.remove(name)
        return True
class Terms:
    def get(self, name):
        return types.SimpleNamespace(has_readers=True) if name == 'rocket-pr-903-review' else None
class Board:
    cfg = types.SimpleNamespace(repo_root=d)
    def forget_sessions(self): pass
    def kept_merged(self, pr): return pr == '905'
removed = []
merged_cards.merged_worktrees.remove_clean = lambda board, pr: removed.append(pr) or []
def cleaned():
    for thread in threading.enumerate():
        if thread.name == 'board-merged-cleanup': thread.join(30)
    return removed
drivers = Drivers()
server = types.SimpleNamespace(terminals=Terms(), board=Board(), merged_checked_at=0.0, drivers=drivers)
engine = Engine()
by_pr = {str(pr): {'number': pr, 'state': 'OPEN' if pr == 904 else 'MERGED', 'title': f'pull {pr}', 'branch': f'fix/{pr}'}
         for pr in range(901, 914)}
by_pr['909']['fork'] = True
workflow.set_pinned('906', True)
workflow._record_path('908').write_text('{')
facts = {n: (False, 0.0, os.environ['REST']) for n in names}
now = time.time()
long_ago = now - merged_cards.MERGED_REST_SECONDS - 1
waiting = {n: long_ago for n in names}
waiting['rocket-pr-905-converge'] = now - 120
driver_facts = {'rocket-pr-909-converge': ('idle', merged_cards.MERGED_REST_SECONDS + 1),
                'rocket-pr-910-review': ('working', 0.0)}
check = lambda: merged_cards.end_finished(
    server, engine, engine.live() + drivers.live(), facts, waiting, by_pr, driver_facts)

print('ended', check())
print('alive', sorted(engine.alive), drivers.alive)
print('cleaned', cleaned())
trash = workflow._dismissed()
print('trash', [(e['pr'], e['title'], e['kinds'], e['branch']) for e in trash[:2]])
waiting['rocket-pr-905-converge'] = long_ago
print('throttled', check())
server.merged_checked_at = 0.0
m.process_table = lambda: None
print('blind', check())
server.merged_checked_at = 0.0
m.process_table = lambda: rows
kept = workflow._dismissed_path().read_text()
workflow._dismissed_path().write_text('{')
print('no trash', check(), 'rocket-pr-905-converge' in engine.alive)
workflow._dismissed_path().write_text(kept)
server.merged_checked_at = 0.0
merged_cards.subagents_wrote = lambda name: name == 'rocket-pr-905-converge'
print('merged delegating', check())
merged_cards.subagents_wrote = lambda name: False
server.merged_checked_at = 0.0
print('later', check(), cleaned())
# 911 rests in one session while the board has yet to rejoin the other.
drivers.alive.append('rocket-pr-911-converge')
drivers.rejoining = [sessions.Session(name='rocket-pr-911-review', pr='911', kind='review', touched=0.0)]
for n in ('rocket-pr-911-converge', 'rocket-pr-911-review'):
    driver_facts[n] = ('idle', merged_cards.MERGED_REST_SECONDS + 1)
filed = lambda: [e['kinds'] for e in workflow._dismissed() if e['pr'] == '911']
server.merged_checked_at = 0.0
print('rejoining', check(), 'rocket-pr-911-converge' in drivers.alive, filed())
drivers.alive.append('rocket-pr-911-review')
drivers.rejoining = []
server.merged_checked_at = 0.0
print('rejoined', check(), filed())
print('cleaned later', cleaned())
# 912 rests in a Claude session and 913 in a Codex one, each with a command left running.
drivers.busy = ['rocket-pr-912-converge', 'rocket-pr-913-converge']
drivers.alive += drivers.busy
for n in drivers.busy:
    driver_facts[n] = ('idle', merged_cards.MERGED_REST_SECONDS + 1)
server.merged_checked_at = 0.0
print('left running', check())
drivers.busy = []
server.merged_checked_at = 0.0
print('nothing left', check())
drivers.alive.append('rocket-pr-911-converge')
drivers.end = lambda name: True
server.merged_checked_at = 0.0
print('survived', check(), cleaned().count('911'))
")
expect "ended ['rocket-pr-901-converge', 'rocket-pr-909-converge']" "a merged pull request whose sessions are all at rest has them ended, in either view"
expect "alive ['rocket-pr-902-converge', 'rocket-pr-902-merge', 'rocket-pr-903-review', 'rocket-pr-904-converge', 'rocket-pr-905-converge', 'rocket-pr-906-converge', 'rocket-pr-907-converge', 'rocket-pr-908-converge'] ['rocket-pr-910-review']" \
	"one still running something, one open in the board, an open one, one only briefly at rest, a pinned one, one mid-turn, one whose record is unreadable and a driver mid-turn all keep their sessions"
expect "trash [('909', 'pull 909', ['converge'], 'pr-909'), ('901', 'pull 901', ['converge'], 'fix/901')]" \
	"the ended card goes to the trash, so it can be put back, and a fork's names its own local branch"
expect "cleaned ['901', '909']" "a card that goes with its sessions has its rebuilt worktrees cleaned up"
expect "throttled []" "the check does not run again within its interval"
expect "blind []" "a process table that could not be read ends nothing"
expect "no trash [] True" "a trash that could not be read ends nothing"
expect "merged delegating []" "a session at its prompt whose subagent still writes keeps its card"
expect "later ['rocket-pr-905-converge'] ['901', '909']" "a card at rest long enough is ended on a later check, and a merged card that stays keeps its worktrees"
expect "rejoining [] True []" "a session the board has yet to rejoin keeps the whole card, and nothing is filed"
expect "rejoined ['rocket-pr-911-converge', 'rocket-pr-911-review'] [['converge', 'review']]" \
	"once it has rejoined, both sessions end and both can be put back"
expect "cleaned later ['901', '909', '911']" "and its worktrees are cleaned up then"
expect "left running []" "an agent view session that still runs a command in the background keeps its card, on Claude and on Codex"
expect "nothing left ['rocket-pr-912-converge', 'rocket-pr-913-converge']" "and is ended on a later check once the command is gone"
expect "survived ['rocket-pr-911-converge'] 1" "a session that outlives its end keeps the worktrees"

echo "== a session cut off by a usage limit is moved at once and told to carry on =="
# The transcript names a usage limit only in an API error entry Claude files for itself.
out=$(py "
import json, os, pathlib, time
from datetime import datetime, timezone
from pullman import account_moves as m
d = pathlib.Path('$WORK/limits'); d.mkdir(exist_ok=True)
iso = lambda t: datetime.fromtimestamp(t, timezone.utc).isoformat().replace('+00:00', 'Z')
def error(text, at=1000.0, **extra):
    return {'type': 'assistant', 'isApiErrorMessage': True, 'timestamp': iso(at), **extra,
            'message': {'model': '<synthetic>', 'stop_reason': 'stop_sequence', 'content': [{'type': 'text', 'text': text}]}}
def t(name, *entries):
    p = d / name
    p.write_text(''.join(json.dumps(e) + chr(10) for e in entries))
    return p
end = {'type': 'assistant', 'message': {'stop_reason': 'end_turn'}}
go = {'type': 'user', 'message': {'content': 'go'}}
local = {'type': 'user', 'message': {'content': '<command-name>/usage</command-name>'}}
weekly = 'You' + chr(39) + 've hit your weekly limit · resets 6am (Australia/Brisbane)'
print('weekly', m.limit_hit(t('a', end, go, error(weekly))))
for text in ('You' + chr(8217) + 've hit your session limit · resets 8:30am',
             'You' + chr(39) + 've hit your 5-hour limit · resets 8:10pm',
             'You' + chr(39) + 've reached your Fable limit. Run /usage-credits to continue or switch models'):
    print('wording', m.limit_hit(t('b', go, error(text))) is not None)
for text in ('Not logged in · Please run /login', 'Login reached its time limit · Please run /login',
             'API Error: Can' + chr(39) + 't reach the API server'):
    print('other', m.limit_hit(t('c', go, error(text))))
print('plain', m.limit_hit(t('d', go, dict(error(weekly), isApiErrorMessage=False))))
print('answered', m.limit_hit(t('e', go, error(weekly), go, end)))
print('reprompted', m.limit_hit(t('f', go, error(weekly), go)))
print('local', m.limit_hit(t('g', go, error(weekly), local, {'type': 'system'})) is not None)
print('subagent', m.limit_hit(t('h', go, end, error(weekly, isSidechain=True))))
print('untimed', m.limit_hit(t('i', go, {k: v for k, v in error(weekly).items() if k != 'timestamp'})))
print('missing', m.limit_hit(d / 'nope'))
p = t('j', go, error(weekly))
m.limit_hit(p)
time.sleep(0.01)
with p.open('a') as fh: fh.write(json.dumps(go) + chr(10))
print('changed', m.limit_hit(p))
")
expect "weekly (1000.0, \"You've hit your weekly limit · resets 6am (Australia/Brisbane)\")" \
	"a weekly limit error that ends the conversation is found, with when it was filed"
expect "wording True" "the session, 5-hour and per-model wordings count too, with either apostrophe"
[ "$(echo "$out" | grep -c '^wording True$')" = 3 ] && pass "all three of them" || fail "all three of them: $out"
[ "$(echo "$out" | grep -c '^other None$')" = 3 ] && pass "a login or network error is not a usage limit" ||
	fail "a login or network error is not a usage limit: $out"
expect "plain None" "nor is a reply that merely mentions a limit"
expect "answered None" "a limit error followed by an answer no longer cuts the session off"
expect "reprompted None" "nor does one followed by a prompt not yet answered"
expect "local True" "a local command after the error leaves it cut off"
expect "subagent None" "a subagent's limit error says nothing about the main conversation"
expect "untimed None" "an error with no time cannot be told apart from one before a restart, so it is not counted"
expect "missing None" "a missing transcript is not cut off"
expect "changed None" "a transcript is read again once it changes"

# One revival per session per switch, so a pool with no room left cannot loop.
out=$(py "
from pullman import account_moves as m
m._path().unlink(missing_ok=True); m._switch_path().unlink(missing_ok=True)
print('noswitch', m.owe_revival(['a']))
m.record_switch('work', 'home', now=1000.0)
print('first', m.owe_revival(['a', 'b'], now=1001.0))
rec = m.pending()
print('record', rec['reason'], rec['account'], rec['sessions'], rec['cut_off'], rec['total'])
print('again', m.owe_revival(['a', 'b']))
m.begin('other', ['x', 'b'])
m.record_switch('other', 'work')
print('joins', m.owe_revival(['b', 'c']))
rec = m.pending()
print('joined', rec['sessions'], rec['cut_off'], rec['total'])
s = m.last_switch()
print('switch', s['account'], s['previous'], s['revived'])
m.record_switch('home', 'other')
print('next', m.last_switch()['revived'])
")
expect "noswitch []" "with no switch on record, nothing is owed a revival"
expect "first ['a', 'b']" "a session cut off on the previous account is owed a move"
expect "record account work ['a', 'b'] ['a', 'b'] 2" "and starts a move of its own, marked as cut off"
expect "again []" "but only once per switch"
expect "joins ['b', 'c']" "a later switch owes it again, and joins the move that switch started"
expect "joined ['b', 'c', 'x'] ['b', 'c'] 3" "counting only the session it did not already owe"
expect "switch other work ['b', 'c']" "a switch is recorded with the account it left"
expect "next []" "and the next one starts with no revivals"

# A cut-off session is moved first, with no settle time, and told to carry on. One on
# the account in use is not moved: that account ran out, so the board switches first.
LIMITED='⏺ Agent "Reproduce duplicate computer pairing" failed: Agent terminated early due to an API error: You'"'"'ve hit your weekly limit … (error type rate_limit, HTTP 429 …)

────────────────────────────────
❯
────────────────────────────────
  ⚠ Usage limit reached · limit resets 6am
    Continuing automatically at 6am · Esc to cancel · /usage-credits to continue now
  Model: Opus 5.5 | Ctx Used: 22.0% | Weekly: 100.0% | ⎇ dev
  ⏵⏵ bypass permissions on (shift+tab to cycle) · ← 6 agents'
out=$(REST="$REST" LIMITED="$LIMITED" DRAFT="$DRAFT" LIMIT_MENU="$LIMIT_MENU" py "
import json, os, threading, time, types, pathlib
from datetime import datetime, timezone
from pullman import account_mover, account_watch, backends, sessions, account_moves as m
from pullman.drivers import Drivers
from pathlib import Path

d = pathlib.Path('$WORK/cutoff'); d.mkdir(exist_ok=True)
iso = lambda t: datetime.fromtimestamp(t, timezone.utc).isoformat().replace('+00:00', 'Z')
line = lambda e: json.dumps(e) + chr(10)
weekly = 'You' + chr(39) + 've hit your weekly limit · resets 6am'
def cut(at):
    return line({'type': 'user', 'message': {'content': 'go'}}) + line(
        {'type': 'assistant', 'isApiErrorMessage': True, 'timestamp': iso(at),
         'message': {'model': '<synthetic>', 'stop_reason': 'stop_sequence', 'content': [{'type': 'text', 'text': weekly}]}})
switch_at = 5000.0
# old: started before the switch and cut off after. new: started after the switch and cut off.
# cleared: its error predates the Claude running now. busy: owed by the switch, still working.
started = {'rocket-pr-1': 4000.0, 'rocket-pr-2': 6000.0, 'rocket-pr-3': 6000.0, 'rocket-pr-4': 4000.0}
(d / 'rocket-pr-1.jsonl').write_text(cut(5500.0))
(d / 'rocket-pr-2.jsonl').write_text(cut(6100.0))
(d / 'rocket-pr-3.jsonl').write_text(cut(5900.0))
(d / 'rocket-pr-4.jsonl').write_text(line({'type': 'assistant', 'message': {'stop_reason': 'end_turn'}}))
account_mover.conversation_file = lambda sess, where, root: d / (sess.name + '.jsonl')
account_mover.move_conversation = lambda sess, where, root: ('cid', where)
names = sorted(started)
live = [sessions.Session(name=n, pr=n.rsplit('-', 1)[1], kind='main', touched=0.0) for n in names]
pid = {n: 100 * (i + 1) for i, n in enumerate(names)}
m.process_table = lambda: [r for n in names for r in (
    {'pid': pid[n], 'ppid': 1, 'command': 'bash', 'started': started[n]},
    {'pid': pid[n] + 1, 'ppid': pid[n], 'command': 'claude --model opus --resume x', 'started': started[n]})]

typed = []
class Engine:
    def launched(self, name): return (d, pid[name])
    def wait_until_ready(self, name, timeout): typed.append(('ready', name)); return True
    def send_prompt(self, name, text): typed.append(('prompt', name, text)); return True
moved = []
gate = threading.Event()
def fake_move(engine, sess, *a):
    gate.wait(5)
    moved.append(sess.name)
    started[sess.name] = time.time()
account_mover.move_session = fake_move
backends.current = lambda: Engine()
class Terms:
    def get(self, name): return None
    def close(self, name): pass
class Board:
    cfg = types.SimpleNamespace(repo_root=d)
    accounts = None
    def forget_sessions(self): pass
server = types.SimpleNamespace(terminals=Terms(), board=Board(), move_waiting={},
                               account_watch=account_watch.Watch(), drivers=Drivers(), login_checked_at=time.time())
limit_hits = []
Board.accounts = types.SimpleNamespace(refresh=lambda: limit_hits.append(True))
Board.cache = types.SimpleNamespace(peek=lambda key: None)

m._path().unlink(missing_ok=True)
m.record_switch('work', 'home', now=switch_at)
m.begin('work', ['rocket-pr-4'], now=switch_at)
facts = {n: (False, 0.0, os.environ['REST']) for n in names}
# Nobody has been at rest for the settle time, so only a cut-off session can move.
got = account_mover.advance_account_move(server, Engine(), live, facts, {n: None for n in names})
print('found', sorted(server.account_watch.cut_off.items()))
print('switch', limit_hits)
print('owed', sorted(m.pending()['sessions']), m.pending()['cut_off'])
print('first', got['waiting'].get('rocket-pr-1'), got['waiting'].get('rocket-pr-4'))
gate.set()
deadline = time.time() + 5
while time.time() < deadline and m.is_moving('rocket-pr-1'): time.sleep(0.02)
print('moved', moved, m.pending()['moved'])
print('typed', [t[:2] for t in typed], typed[-1][2] == account_mover.CARRY_ON_PROMPT)

# The restarted session has not answered yet, so its transcript still ends on the
# error, but that error is older than the Claude running now.
server.account_watch.limits_checked_at = 0.0
account_mover.advance_account_move(server, Engine(), live, facts, {n: None for n in names})
print('after', sorted(server.account_watch.cut_off), limit_hits)
print('report', sorted(account_watch.report(server)['cut_off'].items()))

# Cut off again before the board switches again: not moved a second time.
started['rocket-pr-1'] = 4000.0
server.account_watch.limits_checked_at = 0.0
again = account_mover.advance_account_move(server, Engine(), live, facts, {n: None for n in names})
print('once', moved, 'rocket-pr-1' in m.pending()['sessions'])
print('left', account_watch.report(server)['cut_off']['rocket-pr-1'])

# The real shape: notifications queued behind the limit, the automatic-continue countdown,
# a cut-short agent failure above the box and the agents marker on the status row.
m.record_switch('screen', 'work', now=switch_at + 3)
started['rocket-pr-1'] = 4000.0
(d / 'rocket-pr-1.jsonl').write_text(cut(5500.0) + line({'type': 'queue-operation', 'operation': 'enqueue'}) * 2)
moved.clear(); typed.clear()
server.account_watch.limits_checked_at = 0.0
shown = dict(facts, **{'rocket-pr-1': (False, 0.0, os.environ['LIMITED'])})
got = account_mover.advance_account_move(server, Engine(), live, shown, {n: None for n in names})
deadline = time.time() + 5
while time.time() < deadline and m.is_moving('rocket-pr-1'): time.sleep(0.02)
print('realscreen', got['waiting'].get('rocket-pr-1'), moved, [t[:2] for t in typed][-1:])

# Stopped on Claude's own limit menu, which reads as a choice: the turn was cut off, not asking.
m.record_switch('menu', 'work', now=switch_at + 3.5)
started['rocket-pr-1'] = 4000.0
moved.clear(); typed.clear()
server.account_watch.limits_checked_at = 0.0
shown = dict(facts, **{'rocket-pr-1': (False, 0.0, os.environ['LIMIT_MENU'])})
got = account_mover.advance_account_move(server, Engine(), live, shown, {n: None for n in names})
deadline = time.time() + 5
while time.time() < deadline and m.is_moving('rocket-pr-1'): time.sleep(0.02)
print('limitmenu', moved, [t[2] == account_mover.CARRY_ON_PROMPT for t in typed if t[0] == 'prompt'])

# Cut off and open in the board: stalled until it moves, so it moves while read.
m.record_switch('open', 'work', now=switch_at + 4)
started['rocket-pr-1'] = 4000.0
moved.clear(); typed.clear()
Terms.get = lambda self, name: types.SimpleNamespace(has_readers=True) if name == 'rocket-pr-1' else None
server.account_watch.limits_checked_at = 0.0
got = account_mover.advance_account_move(server, Engine(), live, facts, {n: None for n in names})
deadline = time.time() + 5
while time.time() < deadline and m.is_moving('rocket-pr-1'): time.sleep(0.02)
print('reader', got['waiting'].get('rocket-pr-1'), moved, [t[:2] for t in typed][-1:])

# Owed as cut off but answered before its move, as when someone types into it: an ordinary move.
m.record_switch('again', 'work', now=switch_at + 5)
started['rocket-pr-1'] = 4000.0
drafted = dict(facts, **{'rocket-pr-1': (False, 0.0, os.environ['DRAFT'])})
server.account_watch.limits_checked_at = 0.0
held = account_mover.advance_account_move(server, Engine(), live, drafted, {n: None for n in names})
print('draft', held['waiting'].get('rocket-pr-1'), 'rocket-pr-1' in m.pending()['cut_off'])
Terms.get = lambda self, name: None
with (d / 'rocket-pr-1.jsonl').open('a') as fh:
    fh.write(line({'type': 'user', 'message': {'content': 'go'}}) + line({'type': 'assistant', 'message': {'stop_reason': 'end_turn'}}))
server.account_watch.limits_checked_at = 0.0
resumed = account_mover.advance_account_move(server, Engine(), live, facts, {n: None for n in names})
print('resumed', resumed['waiting'].get('rocket-pr-1'), moved)

# A prompt that does not land is reported, not lost.
(d / 'rocket-pr-1.jsonl').write_text(cut(5500.0))
started['rocket-pr-1'] = 4000.0
m.record_switch('other', 'work', now=switch_at + 10)
typed.clear()
Engine.send_prompt = lambda self, name, text: False
server.account_watch.limits_checked_at = 0.0
got = account_mover.advance_account_move(server, Engine(), live, facts, {n: None for n in names})
deadline = time.time() + 5
while time.time() < deadline and m.is_moving('rocket-pr-1'): time.sleep(0.02)
got = account_mover.advance_account_move(server, Engine(), live, facts, {n: None for n in names})
print('unprompted', got['unprompted'])
")
expect "found [('rocket-pr-1', 'previous'), ('rocket-pr-2', 'active')]" \
	"a session cut off on the account switched away from, and one cut off on the account in use, are told apart"
expect "switch [True]" "a limit hit on the account in use has its limits read again, since the offer is made from them"
expect "owed ['rocket-pr-1', 'rocket-pr-4'] ['rocket-pr-1']" \
	"only the one on the previous account is owed a move, never the one whose account is still in use"
expect "first restarting now it has only just finished" \
	"the cut-off session moves at once, with no settle time, while an ordinary one still waits for it"
expect "moved ['rocket-pr-1'] ['rocket-pr-1']" "the cut-off session is restarted"
expect "typed [('ready', 'rocket-pr-1'), ('prompt', 'rocket-pr-1')] True" \
	"and once it is ready it is told to carry on with what was interrupted"
expect "report [('rocket-pr-2', 'it ran out on the account in use: switch to another one to move it')]" \
	"the page names the session still cut off and what it waits for"
expect "after ['rocket-pr-2'] [True]" \
	"a restarted session whose transcript still ends on the old error is not cut off, and the one still cut off asks for no second check"
expect "once ['rocket-pr-1'] False" "a session cut off again after its revival is not moved twice for one switch"
expect "left already restarted once since the last switch, so it is left alone" "and the page says so"
expect "realscreen restarting now ['rocket-pr-1'] [('prompt', 'rocket-pr-1')]" \
	"a session waiting to continue after a usage limit, with notifications queued and its agents dead, is moved and told to carry on"
expect "limitmenu ['rocket-pr-1'] [True]" \
	"one stalled on the limit menu is told to carry on, not to ask a question again"
expect "reader restarting now ['rocket-pr-1'] [('prompt', 'rocket-pr-1')]" \
	"a cut-off session open in the board is moved anyway and told to carry on, since it is stalled until it moves"
expect "draft a prompt is typed into it but not sent True" "while a prompt typed into a cut-off session still holds it"
expect "resumed it has only just finished ['rocket-pr-1']" \
	"and once it has answered since, it waits to settle like any other session and gets no prompt to carry on"
expect "unprompted ['rocket-pr-1']" "a restart whose prompt to carry on did not land is reported"

echo "== a limit menu opened from outdated usage is closed =="
# Claude opened the menu at 5000 with no limit error in the transcript.
out=$(REST="$REST" MENU="$MENU" LIMIT_MENU="$LIMIT_MENU" py "
import os, time, types
from pullman import account_mover, account_watch, attention, sessions, account_moves as m
from pullman.drivers import Drivers
name = 'rocket-pr-1'
sess = sessions.Session(name=name, pr='1', kind='main', touched=0.0)
reads = []
def process_table():
    reads.append(1)
    return [{'pid': 100, 'ppid': 1, 'command': 'bash', 'started': 5000.0},
            {'pid': 101, 'ppid': 100, 'command': 'claude --resume x', 'started': 5000.0}]
m.process_table = process_table
limit = os.environ['LIMIT_MENU'].lower()
def run(screen=limit, now_shows=None, used=0.0, checked=5100.0, cut=None, since=5050.0, polls=1, spaced=True, busy=0, accounts=True, table=True):
    keys, checks = [], []
    reads.clear()
    def refresh():
        checks.append(1)
        return len(checks) > busy
    class Engine:
        def launched(self, name): return ('/tree', 100 if table else 999)
        def screen(self, name): return now_shows or screen
        def write(self, name, text): keys.append(text)
    row = {'id': 'a', 'state': 'ok', 'usage': {'updated_at': checked, 'limits': [
        {'id': 'seven_day', 'label': 'Weekly', 'used_percentage': used, 'resets_at': time.time() + 3600, 'model': None}]}}
    entry = types.SimpleNamespace(ok=True, value={'providers': [
        {'id': 'claude', 'in_use': 'a', 'switched_at': 4000.0, 'accounts': [row]}]})
    board = types.SimpleNamespace(cache=types.SimpleNamespace(peek=lambda key: entry),
        accounts=types.SimpleNamespace(refresh=refresh) if accounts else None)
    watch = attention.Watch()
    watch.observe(name, limit, 5000.0)
    server = types.SimpleNamespace(board=board, drivers=Drivers(), attention=watch,
        account_watch=account_watch.Watch(cut_off={name: cut} if cut else {}))
    for _ in range(polls):
        if spaced:
            server.account_watch.menus_checked_at = 0.0
        closed = account_mover.close_stale_limit_menus(server, Engine(), [sess], {name: (False, 0.0, screen)}, {name: since})
        assert closed == [name] * len(keys), (closed, keys)
    return keys, len(checks), watch.waiting_since(name, 9000.0) is None
print('room', run())
print('full', run(used=100.0), len(reads))
print('old', run(checked=4900.0, polls=3), len(reads))
print('busy', run(checked=4900.0, polls=3, busy=1))
print('quick polls', run(checked=4900.0, polls=3, spaced=False), len(reads))
print('before menu', run(checked=5020.0))
print('cut', run(cut=account_watch.CUT_ACTIVE), run(cut=account_watch.CUT_PREVIOUS))
print('other', run(screen=os.environ['MENU']), run(screen=os.environ['REST']))
print('gone', run(now_shows=os.environ['REST']))
print('settling', run(since=None))
print('unknown', run(table=False))
print('accounts off', run(accounts=False), len(reads))
")
expect "room (['\\x1b'], 0, True)" "a menu on an account with room is closed, and the session's wait starts over so it is not pressed twice"
expect "full ([], 0, False) 0" "one on an account that is out stays, without reading the process table"
expect "old ([], 1, False) 3" "a check older than the session closes nothing, and asks for one new check however often it is polled"
expect "busy ([], 2, False)" "and asks again on a later poll when another check was already running"
expect "quick polls ([], 1, False) 1" "polls in quick succession read the process table once"
expect "before menu ([], 1, False)" "nor does one older than the wait"
expect "cut ([], 0, False) ([], 0, False)" "a session the limit did cut off is left to its move"
expect "other ([], 0, False) ([], 0, False)" "any other menu and a plain prompt get no key"
expect "gone ([], 0, False)" "nor does a menu somebody closed since the poll read it"
expect "settling ([], 0, False)" "or one that has only just opened"
expect "unknown ([], 0, False)" "or one whose start cannot be read"
expect "accounts off ([], 0, False) 0" "and with accounts turned off the process table is not read"

echo "== driver sessions move with the terminal ones =="
# A driver session's limit is read from its event log: the error of its latest turn, or a
# window its usage events show used up.
out=$(py "
import time
from pullman import agent_driver, account_moves as m
weekly = 'You' + chr(39) + 've hit your weekly limit · resets 6am'
def logged(name, *events):
    path = agent_driver.log_path(name)
    path.unlink(missing_ok=True)
    log = agent_driver.EventLog(path)
    for kind, fields in events:
        log.append(name, kind, fields)
    return m.limit_hit(path, log=True)
start = ('turn.start', {'turn': 't1'})
def end(status, error=None):
    return ('turn.end', {'turn': 't1', 'status': status, **({'error': error} if error else {})})
def used(percent, resets):
    return ('usage', {'limits': {'plan': 'pro', 'seven_day': {'used_percentage': percent, 'resets_at': resets}}})
hit = logged('rocket-lim-1', start, end('failed', weekly))
print('claude', hit[1] == weekly, abs(hit[0] - time.time()) < 5)
print('other', logged('rocket-lim-2', start, end('failed', 'API Error: Connection lost')))
print('usedup', logged('rocket-lim-3', start, used(100.0, time.time() + 3600), end('failed', 'Codex stopped'))[1])
print('reset', logged('rocket-lim-4', start, used(100.0, time.time() - 60), end('failed', 'Codex stopped')))
print('done', logged('rocket-lim-5', start, used(100.0, None), end('completed')))
print('later', logged('rocket-lim-6', start, end('failed', weekly), ('turn.start', {'turn': 't2'})))
print('restarted', logged('rocket-lim-7', start, end('failed', weekly), ('state', {'state': 'exited'}), ('state', {'state': 'idle'})) is not None)
")
expect "claude True True" "a driver turn that ended on Claude's limit error counts as cut off, from when it ended"
expect "other None" "a turn that failed on any other error does not"
expect "usedup Codex stopped" "a failed turn whose usage shows a window used up counts, whatever the error says"
expect "reset None" "but not once that window has reset"
expect "done None" "a turn that finished is never cut off"
expect "later None" "a turn started after the limit clears it"
expect "restarted True" "a restart alone does not, since the process start time tells that apart"

# A driver session at rest is ended and resumed through a new driver, a busy one waits, a Codex
# one moves in a switch of its own, and a terminal session moves in the same switch.
out=$(REST="$REST" py "
import json, os, threading, time, types, pathlib
from pullman import account_mover, account_watch, agent_driver, backends, sessions, workflow, account_moves as m
from pullman.actions import pr_sessions
from pullman.drivers import Drivers

d = pathlib.Path('$WORK/driven'); d.mkdir(exist_ok=True)
line = lambda e: json.dumps(e) + chr(10)
end = {'type': 'assistant', 'message': {'stop_reason': 'end_turn'}}
weekly = 'You' + chr(39) + 've hit your weekly limit · resets 6am'
account_mover.conversation_file = lambda sess, where, root: d / (sess.name + '.jsonl')
account_mover.move_conversation = lambda sess, where, root: ('cid', where)
for n in ('rocket-pr-1', 'rocket-pr-2', 'rocket-pr-3', 'rocket-pr-4', 'rocket-pr-5', 'rocket-pr-6'):
    (d / (n + '.jsonl')).write_text(line(end))
def limited(name, error, limits=None):
    log = agent_driver.EventLog(agent_driver.log_path(name))
    log.append(name, 'turn.start', {'turn': 't1'})
    if limits:
        log.append(name, 'usage', {'limits': limits})
    log.append(name, 'turn.end', {'turn': 't1', 'status': 'failed', 'error': error})

class Stub:
    def __init__(self, name, agent='claude', state='idle'):
        self.session, self.agent, self.now, self.listener, self.sent = name, agent, state, None, []
    def state(self): return self.now
    def send(self, text): self.sent.append(text)
    def steer(self, text): self.sent.append(text)
    def runs_commands(self): return False
    def runs_subagents(self): return False
# 1 terminal. 2 driver cut off. 3 driver working. 4 Codex driver cut off. 5 driver with a
# background build under its host. 6 driver on a pinned card.
board = Drivers()
stubs = {n: Stub(n) for n in ('rocket-pr-2', 'rocket-pr-3', 'rocket-pr-5', 'rocket-pr-6')}
stubs['rocket-pr-4'] = Stub('rocket-pr-4', agent='codex')
stubs['rocket-pr-3'].now = 'working'
for n, stub in stubs.items():
    board.add(n, stub)
limited('rocket-pr-2', weekly)
limited('rocket-pr-4', 'Codex stopped', {'seven_day': {'used_percentage': 100.0, 'resets_at': time.time() + 3600}})
workflow.set_pinned('6', True)
names = ['rocket-pr-1', 'rocket-pr-2', 'rocket-pr-3', 'rocket-pr-4', 'rocket-pr-5', 'rocket-pr-6']
live = [sessions.Session(name=n, pr=n.rsplit('-', 1)[1], kind='main', touched=0.0) for n in names]
pid = {n: 100 * (i + 1) for i, n in enumerate(names)}
board.root = lambda name: None if name == 'rocket-pr-4' else pid[name]
board.launched = lambda name: d
# The daemon runs the Codex one, so its account is the folder it was opened on.
board.account = lambda name: ('/accounts/codex-1', 4000.0) if name == 'rocket-pr-4' else (None, None)
rows = [r for n in names if n != 'rocket-pr-4' for r in (
    {'pid': pid[n], 'ppid': 1, 'command': 'python3 -m pullman.agenthost', 'started': 4000.0},
    {'pid': pid[n] + 1, 'ppid': pid[n], 'command': 'claude -p --resume x', 'started': 4000.0})]
rows.append({'pid': pid['rocket-pr-5'] + 2, 'ppid': pid['rocket-pr-5'] + 1, 'command': 'zsh -c cargo build'})
m.process_table = lambda: rows

reopened, moved = [], []
def fake_resume(repo_root, pr, kind, engine, drivers):
    return types.SimpleNamespace(pr=pr, kind=kind, conversation='cid-' + pr)
def fake_reopen(launch, view, engine, drivers):
    reopened.append((sessions.session_name(launch.pr, launch.kind), launch.conversation, view))
account_mover.resume_launch = fake_resume
account_mover.reopen = fake_reopen
account_mover.move_session = lambda engine, sess, *a: moved.append(sess.name)
class Engine:
    def launched(self, name): return (d, pid[name])
backends.current = lambda: Engine()
class Terms:
    def get(self, name): return None
    def close(self, name): pass
class Board:
    cfg = types.SimpleNamespace(repo_root=d)
    accounts = None
    def forget_sessions(self): pass
server = types.SimpleNamespace(terminals=Terms(), board=Board(), move_waiting={}, drivers=board,
                               account_watch=account_watch.Watch(), login_checked_at=time.time())
m._path().unlink(missing_ok=True)
m.record_switch('work', 'home', now=5000.0)
m.begin('work', [n for n in names if n != 'rocket-pr-4'], now=5000.0)
m.record_switch('codex-own', 'codex-1', now=5000.0, agent='codex')
m.begin('codex-own', ['rocket-pr-4'], now=5000.0, agent='codex')
print('both', m.pending()['account'], m.pending()['total'])
facts = {'rocket-pr-1': (False, 0.0, os.environ['REST'])}
waiting = {n: 1.0 for n in names}

def poll():
    got = account_mover.advance_account_move(server, Engine(), live, facts, waiting)
    deadline = time.time() + 5
    while time.time() < deadline and any(m.is_moving(n) for n in names): time.sleep(0.02)
    return got
first = poll()
print('cut', sorted(server.account_watch.cut_off.items()))
print('first', sorted(first['waiting'].items()))
print('reopened', reopened, stubs['rocket-pr-2'].sent == [account_mover.CARRY_ON_PROMPT])
poll()
print('codex', reopened[-1][0], stubs['rocket-pr-4'].sent == [account_mover.CARRY_ON_PROMPT])
poll(); poll()
print('then', moved, [r[0] for r in reopened], sorted(m.pending()['sessions']), sorted(m.pending()['moved']), stubs['rocket-pr-6'].sent)
stubs['rocket-pr-3'].now = 'idle'
log = agent_driver.EventLog(agent_driver.log_path('rocket-pr-3'))
def held(kind, fields):
    log.append('rocket-pr-3', kind, fields)
    return poll()['waiting'].get('rocket-pr-3')
print('workflow', held('workflow', {'run': 'wf_1', 'status': 'running'}))
log.append('rocket-pr-3', 'workflow', {'run': 'wf_1', 'status': 'completed'})
print('subagent', held('tasks', {'tasks': [{'item': 'a', 'kind': 'agent', 'title': 'Review'}]}), [r[0] for r in reopened].count('rocket-pr-3'))
log.append('rocket-pr-3', 'tasks', {'tasks': []})
# A host on older code may not log its subagent, whose transcript still shows it.
account_mover.subagents_wrote = pr_sessions.subagents_wrote = lambda name: name == 'rocket-pr-3'
board.outdated = lambda name: name == 'rocket-pr-3'
print('older host', poll()['waiting'].get('rocket-pr-3'))
# The subagent starts after the verdict but before the restart.
account_mover.move_in_background(server, live[2], d, 'claude', d / 'rocket-pr-3.jsonl', 0, d, driven=True)
deadline = time.time() + 5
while time.time() < deadline and m.is_moving('rocket-pr-3'): time.sleep(0.02)
print('older raced', [r[0] for r in reopened].count('rocket-pr-3'))
board.outdated = lambda name: False
poll()
print('idle', [r[0] for r in reopened][-1], stubs['rocket-pr-3'].sent)
# A driver waiting on an approval since before the login ended keeps it, and the stuck one
# behind it moves though its turn is open.
before = len(reopened)
stubs['rocket-pr-3'].sent, stubs['rocket-pr-6'].sent = [], []
m.owe_restart(['rocket-pr-3', 'rocket-pr-6'], login_at=6000.0)
stale = time.time() - m.LOGIN_STUCK_SECONDS - 60
for n in ('rocket-pr-3', 'rocket-pr-6'):
    os.utime(d / (n + '.jsonl'), (stale, stale))
stubs['rocket-pr-3'].now, stubs['rocket-pr-6'].now = 'waiting_approval', 'working'
poll()
asked = poll()
print('stuck', [r[0] for r in reopened[before:]], sorted(m.pending()['sessions']), asked['waiting']['rocket-pr-3'])
# The approval arrives after the verdict but before the restart.
account_mover.move_in_background(server, live[2], d, 'claude', d / 'rocket-pr-3.jsonl', 0, d, stuck=True, driven=True)
deadline = time.time() + 5
while time.time() < deadline and m.is_moving('rocket-pr-3'): time.sleep(0.02)
print('raced', len(reopened) - before, stubs['rocket-pr-3'].sent)
# The approved command runs on without writing to the transcript.
stubs['rocket-pr-3'].now = 'working'
print('approved', poll()['waiting']['rocket-pr-3'], len(reopened) - before)
stubs['rocket-pr-3'].now = 'idle'
poll()
print('answered', [r[0] for r in reopened[before:]], stubs['rocket-pr-3'].sent)
# The board restarts and has yet to rejoin 7, whose name a leftover shell may hold too.
seven = 'rocket-pr-7'
names.append(seven)
pid[seven], waiting[seven] = 700, 1.0
(d / (seven + '.jsonl')).write_text(line(end))
rows.append({'pid': 700, 'ppid': 1, 'command': 'zsh', 'started': 4000.0})
saved = agent_driver.agents_dir() / (seven + '.json')
saved.parent.mkdir(parents=True, exist_ok=True)
saved.write_text('{}')
board.expect_saved()
m.owe_restart([seven], login_at=7000.0)
def kept():
    return poll()['waiting'].get(seven), seven in m.pending()['sessions']
entry = sessions.Session(name=seven, pr='7', kind='main', touched=0.0)
unseen = kept()
live.append(entry); facts[seven] = (False, 0.0, '% ')
print('rejoining', unseen, kept())
# Rejoined after the poll read its sessions.
board.add(seven, Stub(seven))
shown = kept()
live.remove(entry); del facts[seven]
print('late', shown, kept(), seven in [r[0] for r in reopened])
saved.unlink()
board.expect_saved()
live.append(entry)
rows.append({'pid': 701, 'ppid': 700, 'command': 'claude -p --resume x', 'started': 4000.0})
poll()
print('rejoined', reopened[-1][0], seven in m.pending()['moved'])
")
expect "both work and codex-own 6" "a Codex switch joins a Claude one still under way"
expect "cut [('rocket-pr-2', 'previous'), ('rocket-pr-4', 'previous')]" \
	"a driver session's limit is read from its log, and either agent's is on the account left"
expect "first [('rocket-pr-1', 'waiting for another session to finish moving'), ('rocket-pr-2', 'restarting now'), ('rocket-pr-3', 'it is working'), ('rocket-pr-4', 'waiting for another session to finish moving'), ('rocket-pr-5', 'it is still running something in the background'), ('rocket-pr-6', 'waiting for another session to finish moving')]" \
	"the cut-off driver session moves first, a working one waits, and so does one with a build running under its host"
expect "reopened [('rocket-pr-2', 'cid-2', 'agent')] True" \
	"it resumes its own conversation through a driver, and is told to carry on"
expect "codex rocket-pr-4 True" "the cut-off Codex one goes next, and is told to carry on"
expect "then ['rocket-pr-1'] ['rocket-pr-2', 'rocket-pr-4', 'rocket-pr-6'] ['rocket-pr-3', 'rocket-pr-5'] ['rocket-pr-1', 'rocket-pr-2', 'rocket-pr-4', 'rocket-pr-6'] []" \
	"the terminal session and the pinned driver one move in the same switch, one per poll, with no prompt"
expect "workflow it is still running something in the background" "one at its prompt waits for the workflow it started"
expect "subagent it is still running something in the background 0" "and for a background subagent"
expect "older host it is still running something in the background" "one on an older host waits for a subagent only its transcript shows"
expect "older raced 0" "also when that subagent starts just before the restart"
expect "idle rocket-pr-3 []" "and the working one moves once its turn and what it started end, whatever a current host's transcripts say"
expect "stuck ['rocket-pr-6'] ['rocket-pr-3', 'rocket-pr-5'] it waits for an approval" \
	"a driver session waiting on an approval keeps it however long it waits, and does not hold up the one behind it"
expect "raced 1 []" "nor is it restarted when the approval came up just before the restart"
expect "approved it is working 1" "a command approved after a long wait is not cut off as stuck"
expect "answered ['rocket-pr-6', 'rocket-pr-3'] []" "and the session restarts once it is at rest"
expect "rejoining ('restarting now', True) ('restarting now', True)" \
	"a session the board has yet to rejoin stays owed its move, also when a leftover shell holds its name"
expect "late ('restarting now', True) ('restarting now', True) False" \
	"and so does one rejoined after the poll read its sessions"
expect "rejoined rocket-pr-7 True" "it moves on the next poll that sees its driver"

echo "== another account is offered, never switched to =="
out=$(py "
import time, types
from pullman import account_moves as m, account_watch as w, cache
m._path().unlink(missing_ok=True); m._switch_path().unlink(missing_ok=True)
def acct(name, used, state='ok'):
    limits = [{'id': 'seven_day', 'label': 'Weekly', 'used_percentage': used, 'resets_at': None, 'model': None}]
    return {'id': name, 'state': state, 'usage': {'limits': limits, 'updated_at': 1000.0}}
def report(accounts, cut_off={}, enabled=True, provider='claude', switched_at=None):
    c = cache.Cache('offer-test')
    c.get('accounts', 60, lambda: {'providers': [{'id': provider, 'in_use': accounts[0]['id'], 'switched_at': switched_at, 'accounts': accounts}]}, blocking=True)
    board = types.SimpleNamespace(accounts=object() if enabled else None, cache=c)
    watch = w.Watch(cut_off=dict.fromkeys(cut_off, w.CUT_ACTIVE), agents=dict.fromkeys(cut_off, provider), hit_at=cut_off)
    return w.report(types.SimpleNamespace(board=board, account_watch=watch, move_waiting={}))
print('quiet', report([acct('claude', 20), acct('claude-1', 5)]))
print('near', report([acct('claude', 92), acct('claude-1', 5)])['offers'])
got = report([acct('claude', 20), acct('claude-1', 5)], cut_off={'rocket-pr-1': 1001.0})
print('cut', got['offers'][0]['why'], '|', got['offers'][0]['account'], '|', sorted(got['cut_off']))
got = report([acct('claude', 20), acct('claude-1', 5)], cut_off={'rocket-pr-1': 999.0})
print('reset', got['offers'], '|', sorted(got['cut_off']))
print('switched', report([acct('claude-1', 20), acct('claude', 5)], cut_off={'rocket-pr-1': 1001.0}, switched_at=1002.0)['offers'])
print('off', report([acct('claude', 92), acct('claude-1', 5)], enabled=False))
print('codex', report([acct('codex', 92), acct('codex-1', 5)], provider='codex')['offers'][0]['account'])
watch = w.Watch(cut_off={'rocket-pr-1': w.CUT_ACTIVE}, agents={'rocket-pr-1': 'codex'}, hit_at={'rocket-pr-1': 1001.0})
c = cache.Cache('two-test')
c.get('accounts', 60, lambda: {'providers': [
    {'id': p, 'in_use': p, 'switched_at': None, 'accounts': [acct(p, 20), acct(p + '-1', 5)]} for p in ('claude', 'codex')]}, blocking=True)
got = w.report(types.SimpleNamespace(board=types.SimpleNamespace(accounts=object(), cache=c), account_watch=watch, move_waiting={}))
print('own', [o['account'] for o in got['offers']])
print('untouched', m.last_switch(), m.pending())
")
expect "quiet None" "with room left there is nothing to say"
expect "near [{'provider': 'claude', 'in_use': 'claude', 'why': 'it used 92% of its weekly limit', 'model': None, 'account': 'claude-1', 'resets_at': None}]" \
	"near a limit the page is told why, and which account has room"
expect "cut a session ran into its usage limit | claude-1 | ['rocket-pr-1']" "and once a limit cut a session off"
expect "reset [] | ['rocket-pr-1']" "but not once a later check shows room again, though the session is still named"
expect "switched []" "nor for a limit hit before the switch, which was on the account left"
expect "off None" "a board with accounts off offers nothing"
expect "codex codex-1" "Codex accounts are offered the same way"
expect "own ['codex-1']" "a Codex session cut off asks for another Codex account, never a Claude one"
expect "untouched None None" "and the board itself never switches"

echo "== a switch made outside the board moves its sessions too =="
# Every board and terminal shares the account in use. A switch newer than the board's own record
# is taken on, and the sessions that started before it are owed a move.
out=$(py "
import json, types
from dataclasses import replace
from pullman import account_mover, sessions, workflow, account_moves as m
from pullman.accounts import store
from pullman.drivers import Drivers
m._path().unlink(missing_ok=True); m._switch_path().unlink(missing_ok=True)
listing = store.root() / 'accounts.json'
held = listing.read_text()
at = 5000.0
rows = [{'pid': 10, 'ppid': 1, 'command': 'bash', 'started': 4000.0},
        {'pid': 20, 'ppid': 1, 'command': 'bash', 'started': 6000.0}]
m.process_table = lambda: rows
class Engine:
    def launched(self, name): return (None, {'rocket-pr-1': 10, 'rocket-pr-2': 20, 'rocket-pr-909': 10}[name])
live = [sessions.Session(name=n, pr=n[-1], kind='main', touched=0.0) for n in ('rocket-pr-1', 'rocket-pr-2')]
server = types.SimpleNamespace(drivers=Drivers())
work = replace(store.new_home('claude'), email='work@example.org')
store.save(work)
def switched(account, at):
    store._write(store.added(), {'claude': {'id': account, 'at': at}} if at else {})
    account_mover.adopt_outside_switch(server, Engine(), live, None, 'claude')
switched('claude', None)
print('none', m.last_switch())
switched(work.id, at)
own, rec = m.last_switch(), m.pending()
print('taken', own['account'], own['at'], own['outside'], rec['account'], rec['sessions'])
m.settle(moved=['rocket-pr-1'])
switched(work.id, at)
print('once', m.pending()['sessions'], m.pending()['moved'])
m.record_switch('home', 'work', now=at + 100)
switched(work.id, at + 50)
print('older', m.last_switch()['account'])
switched('$PULLMAN_TEST_ACCOUNT', at + 200)
print('own', m.last_switch()['account'], '|', m.last_switch()['previous'])
live.append(sessions.Session(name='rocket-pr-909', pr='909', kind='main', touched=0.0))
workflow.directory().mkdir(parents=True, exist_ok=True)
workflow._record_path('909').write_text('{')
switched(work.id, at + 250)
print('unread', m.pending()['sessions'])
workflow._record_path('909').unlink(); live.pop()
m.process_table = lambda: None
m.record_switch('home', 'work', now=at + 300)
switched(work.id, at + 400)
print('blind', m.last_switch()['at'])
listing.write_text('{')
account_mover.adopt_outside_switch(server, Engine(), live, rows, 'claude')
print('torn', m.last_switch()['at'])
listing.write_text(held); store.delete_home(work)
")
expect "none None" "with no switch ever made nothing is owed"
expect "taken work@example.org 5000.0 True work@example.org ['rocket-pr-1']" \
	"a newer switch is taken on, and only the sessions started before it are owed a move"
expect "once [] ['rocket-pr-1']" "and taken on once, not again on every poll"
expect "older home" "a switch older than the board's own record is not taken on, so its own switch is never doubled"
expect "own test@example.org | home" "a switch back to the first account is named by it, and the account left is kept"
expect "unread ['rocket-pr-1', 'rocket-pr-909']" "a session whose record cannot be read is owed the move too"
expect "blind 5300.0" "a process table that could not be read takes nothing on yet, so the next poll tries again"
expect "torn 5300.0" "and an unreadable account list changes nothing"

echo "== a relaunch keeps the model the conversation is on =="
# A relaunch takes the model from the conversation, so a `/model` switch survives.
mkdir -p "$WORK/h4"
out=$(HOME="$WORK/h4" py "
import json, pathlib
import pullman.actions.accounts
import pullman.actions.claude
from pullman import actions, account_moves as m, efforts, sessions, settings, state, workflow
state.adopt(pathlib.Path('$WORK/h4/state'))
efforts.remember_claude([], {'claude-opus-5': ['low', 'high'], 'claude-fable-5-1': ['low', 'high']})
tree = pathlib.Path('$WORK/h4/tree'); tree.mkdir(parents=True, exist_ok=True)
line = lambda e: json.dumps(e) + chr(10)
answer = lambda model, **more: {'type': 'assistant', 'message': {'model': model, 'stop_reason': 'end_turn'}, **more}
synthetic = {'type': 'assistant', 'message': {'model': '<synthetic>', 'stop_reason': 'stop_sequence'}}
sub = dict(answer('claude-haiku-4-5-20251001'), isSidechain=True)

cid = 'model-kept-cid'
path = actions.claude._conversation_path(tree, cid); path.parent.mkdir(parents=True, exist_ok=True)
path.write_text(line(answer('claude-fable-5-1')) + line(answer('claude-opus-5', effort='high')) + line(synthetic) + line(sub))
print('read', m.conversation_model(path), m.conversation_model(tree / 'none.jsonl'))

# Exact ids pass the allow-list, and nothing that could leave the shell word does.
print('ids', settings.clean_model('claude-opus-5-5'), settings.clean_model('claude-haiku-4-5-20251001'),
      settings.clean_model('claude-opus-5; rm -rf /'), settings.clean_model('claude-opus-5 --x'),
      settings.clean_model('gpt-4'))

# Bringing a session back: the card asks for sonnet, the conversation is on opus 5.
workflow.set_claude_id('91', 'converge', cid)
cmd, _ = actions.claude._claude_command('91', 'converge', tree, False, tree, model='sonnet')
print('resume', '--model claude-opus-5 --effort high ' in cmd, 'sonnet' in cmd)
# A conversation with no answer yet takes the card's model.
workflow.set_claude_id('92', 'converge', 'model-new-cid')
bare = actions.claude._conversation_path(tree, 'model-new-cid'); bare.write_text(line({'type': 'user', 'message': {'content': 'go'}}))
cmd, _ = actions.claude._claude_command('92', 'converge', tree, False, tree, model='sonnet')
print('unanswered', '--model sonnet ' in cmd)

# A move: launched with --model opus, since switched with /model to fable 5.1.
path.write_text(line(answer('claude-opus-5-5')) + line(answer('claude-fable-5-1', effort='low')))
class Engine:
    def relaunch(self, name, where, command): self.command = command
e = Engine()
sess = sessions.Session(name='rocket-pr-91-converge', pr='91', kind='converge', touched=0.0)
actions.accounts.move_session(e, sess, tree, tree, 'claude --permission-mode bypassPermissions --model opus --effort high --resume ' + cid)
print('move', '--model claude-fable-5-1 --effort low ' in e.command, '--model opus ' in e.command)
")
expect "read ('claude-opus-5', 'high') (None, None)" "the model is the last real answer's, never Claude's own stand-in or a subagent's"
expect "ids claude-opus-5-5 claude-haiku-4-5-20251001 None None None" "an exact model id passes the allow-list, and nothing that could leave the shell word does"
expect "resume True False" "bringing a session back keeps its conversation's model and effort over the card's"
expect "unanswered True" "a conversation that has not answered yet takes the card's model as before"
expect "move True False" "a move keeps a model and effort switched since, not those on the old command line"

echo "== a conversation Claude already holds is never launched as a new one =="
# A relaunch resumes, since Claude refuses a `--session-id` it already holds.
mkdir -p "$WORK/h2"
out=$(HOME="$WORK/h2" py "
import json
import pullman.actions.claude
from pullman import actions, workflow
from pathlib import Path
real = Path('$WORK/h2/tree'); real.mkdir(parents=True, exist_ok=True)
elsewhere = Path('$WORK/h2/elsewhere'); elsewhere.mkdir(parents=True, exist_ok=True)
cid = 'dead-beef-cafe'
# A transcript filed under the directory it ran in, as Claude writes one.
path = actions.claude._conversation_path(real, cid); path.parent.mkdir(parents=True, exist_ok=True)
path.write_text(json.dumps({'type': 'summary', 'sessionId': cid}) + chr(10)
                + json.dumps({'type': 'user', 'cwd': str(real)}) + chr(10))
print('anywhere', actions.claude.conversation_exists(cid), actions.claude.conversation_exists('no-such-id'))
print('fallback', actions.claude.conversation_home(cid, elsewhere, elsewhere) == real)
workflow.set_claude_id('88', 'converge', cid)
cmd, where = actions.claude._claude_command('88', 'converge', elsewhere, False, elsewhere)
print('asked-elsewhere', '--resume ' + cid in cmd, where == real)
# When that directory is gone, a fresh id rather than one Claude would refuse.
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
# `zmx run` into an existing session sends the command to whatever runs there, so
# it must never replay a launch line into a live or dead session.
out=$(py "
from pullman import backends, sessions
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
# A session whose worktree was removed is not restarted, though its conversation is on disk.
mkdir -p "$WORK/h3"
out=$(HOME="$WORK/h3" py "
import json
import pullman.actions.accounts
import pullman.actions.claude
import pullman.actions.common
from pullman import actions, sessions, workflow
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
# Sessions that outlived the macOS login they started in are restarted through the
# account move, which waits for rest and keeps the conversation and model.
out=$(py "
import time, types
from pullman import account_mover, platforms, sessions, account_moves as m
from pullman.drivers import Drivers
from pathlib import Path

# In two parts, since a board running older code takes any command line naming it for a login.
app = '/System/Library/CoreServices/loginwindow.app/Contents/' + 'MacOS/loginwindow'
lines = [
    '  101     1   501 Sun Oct  4 14:25:15 2026     ' + app + ' console',
    '  102     1     0 Sun Oct  4 15:00:00 2026     ' + app,
    '  202     1   501 Sat Oct  3 18:33:44 2026     zmx run rocket-pr-1 -d bash -lc claude',
    '  203   202   501 Sat Oct  3 18:33:45 2026     claude --model opus --resume one',
    '  404     1   501 Sun Oct  4 15:12:00 2026     zmx run rocket-pr-2 -d bash -lc claude',
    '  505     1   501 Sun Oct  4 16:00:00 2026     python3 -c print(' + app + ')',
    '  not a row',
]
m.subprocess.run = lambda *a, **k: types.SimpleNamespace(stdout=chr(10).join(lines))
m.os.getuid = lambda: 501
rows = m.process_table()
print('rows', len(rows), rows[2]['pid'], rows[2]['ppid'], rows[2]['uid'], rows[2]['command'])
login = platforms.login_started(rows)
print('login', time.strftime('%d %H:%M:%S', time.localtime(login)))
roots = {'rocket-pr-1': 202, 'rocket-pr-2': 404, 'rocket-pr-3': 999, 'rocket-pr-4': None}
print('outlived', m.started_before(rows, roots, login))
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
handler = types.SimpleNamespace(server=types.SimpleNamespace(login_checked_at=0.0, drivers=Drivers()))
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
expect "rows 6 202 1 501 zmx run rocket-pr-1 -d bash -lc claude" "the process table carries each process's owner and start, and skips a line it cannot read"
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
# A cut-off session never comes to rest, so once stuck it is restarted mid-turn.
out=$(REST="$REST" py "
import json, os, time
from pullman import account_moves as m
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
m.begin('codex-work', ['other'], agent='codex')
print('kept', m.stuck(m.pending(), 'cut-off', t), m.pending()['login_owed'], m.pending()['login_at'])
print('missing', m.stuck(rec, 'cut-off', None))
agent = d / 'cut-off' / 'subagents' / 'workflows' / 'wf_1' / 'agent-a.jsonl'
agent.parent.mkdir(parents=True, exist_ok=True); agent.write_text(open_turn)
print('delegated', m.stuck(rec, 'cut-off', t))
os.utime(agent, (old, old))
print('silent', m.stuck(rec, 'cut-off', t))
at = dict(ended=False, running=True, conversation=True, tree=True, reader=False, turn_open=True,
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
expect "kept True ['cut-off'] 1000.0" "a Codex switch meanwhile keeps the restart owed for the login"
expect "missing False" "nor one whose conversation cannot be found"
expect "delegated False" "nor one whose workflow still writes while it sits silent itself"
expect "silent True" "but one whose workflow went silent as well is"
expect "decide move wait" "a stuck session is restarted mid-turn and over what hangs under it, where a working one waits"
expect "reader wait" "but never while it is open in the board"
expect "notree leave" "and never when its folder is gone"
expect "rest True False" "the last check before the kill accepts its open turn"
expect "woke False" "but not a conversation that has grown since it was judged"

echo "== a session at a question is not restarted for an ended login =="
# The restart would close the question unanswered. Session 13 sits on the limit's own menu, with
# the limit on the account still in use. Sessions 14 and 15 were cut off on the account left, and
# the prompt sent to 14 does not land.
out=$(LIMIT_MENU="$LIMIT_MENU" py "
import json, os, time, types
from pathlib import Path
from pullman import account_mover, account_watch, backends, sessions, workflow, account_moves as m
from pullman.drivers import Drivers
d = Path('$WORK/asking'); d.mkdir(exist_ok=True)
names = ['rocket-pr-10', 'rocket-pr-11', 'rocket-pr-12', 'rocket-pr-13', 'rocket-pr-14', 'rocket-pr-15']
closed_turn = json.dumps({'type': 'assistant', 'message': {'stop_reason': 'end_turn'}}) + chr(10)
for n in names:
    t = d / (n + '.jsonl'); t.write_text(closed_turn if n == 'rocket-pr-12' else '{}' + chr(10))
    old = time.time() - m.LOGIN_STUCK_SECONDS - 60
    os.utime(t, (old, old))
account_mover.conversation_file = lambda sess, where, root: d / (sess.name + '.jsonl')
account_mover.move_conversation = lambda sess, where, root: ('cid', where)
moved, typed = [], []
account_mover.move_session = lambda engine, sess, *a: moved.append(sess.name)
pid = {'rocket-pr-10': 100, 'rocket-pr-11': 200, 'rocket-pr-12': 300, 'rocket-pr-13': 400, 'rocket-pr-14': 500, 'rocket-pr-15': 600}
m.process_table = lambda: [r for n in names for r in (
    {'pid': pid[n], 'ppid': 1, 'command': 'bash', 'started': 4000.0},
    {'pid': pid[n] + 1, 'ppid': pid[n], 'command': 'claude --resume x', 'started': 4000.0})]
class Engine:
    def launched(self, name): return (d, pid[name])
    def wait_until_ready(self, name, timeout): return True
    def send_prompt(self, name, text): typed.append((name, text)); return name != 'rocket-pr-14'
backends.current = lambda: Engine()
class Terms:
    def get(self, name): return None
    def close(self, name): pass
board = types.SimpleNamespace(cfg=types.SimpleNamespace(repo_root=d), forget_sessions=lambda: None)
watch = account_watch.Watch(limits_checked_at=time.time(), cut_off={
    'rocket-pr-10': account_watch.CUT_PREVIOUS, 'rocket-pr-13': account_watch.CUT_ACTIVE,
    'rocket-pr-14': account_watch.CUT_PREVIOUS, 'rocket-pr-15': account_watch.CUT_PREVIOUS})
server = types.SimpleNamespace(terminals=Terms(), board=board, move_waiting={}, drivers=Drivers(),
                               account_watch=watch, login_checked_at=time.time())
live = [sessions.Session(name=n, pr=n.rsplit('-', 1)[1], kind='converge', touched=0.0) for n in names]
by_pr = {pr: {'pr_run': {'stop': 'needs-input', 'at': 100.0}} for pr in ('10', '11', '12', '14', '15')}
menu = '  ❯ 1. Yes' + chr(10) + '    2. No' + chr(10) + 'Enter to select · Esc to cancel'
working = '✻ Thinking… (esc to interrupt)'
facts = {'rocket-pr-10': (False, 0.0, menu), 'rocket-pr-11': (False, 0.0, working),
         'rocket-pr-12': (False, 0.0, '❯ '), 'rocket-pr-13': (False, 0.0, os.environ['LIMIT_MENU']),
         'rocket-pr-14': (False, 0.0, os.environ['LIMIT_MENU']),
         'rocket-pr-15': (False, 0.0, os.environ['LIMIT_MENU'])}
m._path().unlink(missing_ok=True)
m.owe_restart(names, login_at=5000.0)
m.record_switch('work', 'home')
m.owe_revival(['rocket-pr-14', 'rocket-pr-15'])
for _ in names:
    account_mover.advance_account_move(server, Engine(), live, facts, {n: None for n in names}, by_pr)
    deadline = time.time() + 5
    while time.time() < deadline and any(m.is_moving(n) for n in names): time.sleep(0.02)
print('moved', moved, 'held', m.pending()['sessions'])
print('typed', typed == [(n, account_mover.CARRY_ON_PROMPT) for n in ('rocket-pr-14', 'rocket-pr-15')])
print('reasked', *(workflow.reasked(pr) for pr in ('10', '11', '12', '15')))
print('lost', workflow.reasked('14'), m.pending()['unprompted'])
# A Codex session waits mid-turn on its subagent, whose transcript lies among all the others.
from pullman import agents, conversations
waits = sessions.session_name('916', 'main')
parent, sub = '0b9e6a52-9001-7001-8a00-000000000916', '0b9e6a52-9004-7004-8a00-000000000916'
workflow.set_claude_id('916', 'main', agents.CODEX_PREFIX + parent)
(d / (waits + '.jsonl')).write_text(json.dumps({'type': 'event_msg', 'payload': {'type': 'task_started'}}) + chr(10))
os.utime(d / (waits + '.jsonl'), (old, old))
rollout = agents._sessions_dir() / '2026/12/01' / ('rollout-2026-12-01T00-00-00-' + sub + '.jsonl')
rollout.parent.mkdir(parents=True, exist_ok=True)
rollout.write_text(json.dumps({'type': 'session_meta', 'payload': {'id': sub, 'session_id': parent}}) + chr(10))
pid[waits] = 700
m.process_table = lambda: [{'pid': 700, 'ppid': 1, 'command': 'bash', 'started': 4000.0},
                           {'pid': 701, 'ppid': 700, 'command': 'codex resume x', 'started': 4000.0}]
m._path().unlink()
m.owe_restart([waits], login_at=6000.0)
def codex_moves(wrote):
    os.utime(rollout, (wrote, wrote))
    live = [sessions.Session(name=waits, pr='916', kind='main', touched=0.0)]
    account_mover.advance_account_move(server, Engine(), live, {waits: (False, 0.0, working)}, {waits: None})
    deadline = time.time() + 5
    while time.time() < deadline and m.is_moving(waits): time.sleep(0.02)
    return waits in moved
print('codex', codex_moves(time.time() - conversations.WORK_QUIET_SECONDS - 60), codex_moves(old))
rollout.unlink()
")
expect "moved ['rocket-pr-14', 'rocket-pr-15', 'rocket-pr-11', 'rocket-pr-12', 'rocket-pr-13'] held ['rocket-pr-10']" \
	"every stuck terminal session is restarted but the one at a question, and a limit's own menu is not one"
expect "typed True" "only the ones cut off on the account left are told to carry on"
expect "reasked None None 100.0 100.0" "the one told to carry on and the one whose turn had closed are recorded, so the poll presses only the one cut off mid-turn"
expect "lost None ['rocket-pr-14']" "a stop whose prompt did not land is not recorded, so the poll asks again"
expect "codex False True" "a terminal Codex session is stuck only once its subagents went as silent as it did"

echo "== a converge stopped on a question a restart closed asks it again, once =="
out=$(py "
import threading, time, types
from pullman import account_mover, account_moves, sessions, workflow, workflow_poll
from pullman.drivers import Drivers
typed, guarded, failures = [], [], []
def unseen(): return False
def broken(): raise sessions.SessionError('zmx is gone')
class Engine:
    def wait_until_ready(self, name, timeout): return True
    def send_prompt(self, name, text):
        guarded.append(account_moves.is_moving(name) and threading.current_thread() is not threading.main_thread())
        typed.append(name); return failures.pop(0)() if failures else True
def run(pr, **over):
    return {'pr_run': {'stop': 'needs-input', 'running': False, 'stale': False, 'at': 100.0, **over}}
by_pr = {'1': run('1'), '2': run('2'), '3': run('3', running=True), '4': run('4', stale=True),
         '5': run('5', stop='needs-approval'), '6': run('6'), '7': run('7'), '8': run('8'), '9': run('9'),
         '10': run('10')}
# Earlier sections record re-asks for some of these pull requests at the same stamp.
for pr in by_pr: workflow.set_reasked(pr, None)
kinds = {'8': 'main'}
live = [sessions.Session(name='rocket-pr-' + n, pr=n, kind=kinds.get(n, 'converge'), touched=0.0) for n in by_pr]
facts = {s.name: (False, 0.0, '❯ yes, go ahead' if s.pr == '10' else '❯ ') for s in live}
ended = {s.name: s.pr == '7' for s in live}
waiting = {s.name: None if s.pr == '6' else 50.0 for s in live}
choosing = {'rocket-pr-2'}
started = {s.name: 50.0 if s.pr == '9' else 150.0 for s in live}
account_moves.process_table = lambda: []
workflow_poll.running_agent = lambda sess, drivers: 'claude'
workflow_poll.agent_started = lambda server, engine, name, driver, agent, rows: (started[name], False)
server = types.SimpleNamespace(drivers=Drivers())
def poll():
    typed.clear()
    workflow_poll.reask_lost_questions(server, Engine(), live, facts, by_pr, ended, waiting, choosing, [])
    deadline = time.time() + 5
    while time.time() < deadline and any(account_moves.is_moving(s.name) for s in live): time.sleep(0.02)
    return list(typed)
print('first', poll())
print('guarded', guarded)
facts['rocket-pr-10'] = (False, 0.0, '❯ ')
print('cleared', poll())
print('again', poll())
by_pr['1']['pr_run']['at'] = 120.0
print('next', poll())
by_pr['1']['pr_run']['at'] = 130.0
failures += [unseen, broken]
print('retried', [poll() for _ in range(4)])
by_pr['1']['pr_run']['at'] = 140.0
def asked_meanwhile(server, engine, name, *rest):
    workflow.set_reasked('1', 140.0)
    return started[name], False
read_started, workflow_poll.agent_started = workflow_poll.agent_started, asked_meanwhile
print('raced', poll(), account_moves.is_moving('rocket-pr-1'))
workflow_poll.agent_started = read_started
by_pr['1']['pr_run']['at'] = 200.0
print('unrestarted', poll())
# The log of a driver session tells an answered question from one a restart closed.
from pullman.agent_driver import EventLog, log_path
def restarted(pr, *asks, at=100.0):
    name = 'rocket-pr-' + pr
    log = EventLog(log_path(name))
    for request, decision, *kind in asks:
        log.append(name, 'approval.request', {'request': request, 'kind': (kind or ['question'])[0]})
        log.append(name, 'approval.resolved', {'request': request, 'decision': decision})
    sess = sessions.Session(name=name, pr=pr, kind='converge', touched=0.0)
    server.drivers.running = lambda session: object()
    typed.clear()
    sends = workflow_poll.error_retry.send_claimed
    words = {account_mover.REASK_PROMPT: 'ask again', account_mover.ANSWERED_PROMPT: 'carry on'}
    workflow_poll.error_retry.send_claimed = lambda server, engine, name, driven, text, *rest, **more: (typed.append(words[text]), account_moves.release(name))
    started[name] = at + 50
    workflow_poll.reask_lost_questions(server, Engine(), [sess], {}, {pr: run(pr, at=at)}, {name: False}, {name: 50.0}, set(), [sess])
    workflow_poll.error_retry.send_claimed = sends
    return typed[:], workflow.reasked(pr) == at
for pr in ('21', '22', '23', '24', '25'): workflow.set_reasked(pr, None)
print('answered', restarted('21', ('a', None), ('b', 'accept')))
print('closed', restarted('22', ('a', 'accept'), ('b', None)))
print('dismissed', restarted('23', ('a', 'decline')))
print('earlier', restarted('24', ('a', 'accept'), at=time.time() + 60))
print('approval', restarted('25', ('a', 'accept'), ('b', None, 'command')))
")
expect "answered (['carry on'], True)" "a question the log shows answered is not asked again after a restart, and the session carries on with the answer"
expect "closed (['ask again'], True)" "a question closed after an earlier one was answered is asked again"
expect "dismissed (['ask again'], True)" "a declined question is asked again, as before"
expect "earlier (['ask again'], True)" "an answer from before the stop does not count for the question the run stopped on"
expect "approval (['carry on'], True)" "a session whose approval a restart closed after its question was answered is prompted too"
expect "first ['rocket-pr-1']" "only an idle converge session restarted since its stop on a question, showing none, is asked again"
expect "guarded [True]" "the prompt is sent off the request thread, with the session claimed"
expect "cleared ['rocket-pr-10']" "a session with a draft in its input box is asked once the draft is gone"
expect "again []" "each stop is asked again only once"
expect "next ['rocket-pr-1']" "a later stop on a question is asked again"
expect "retried [['rocket-pr-1'], ['rocket-pr-1'], ['rocket-pr-1'], []]" "a prompt that did not land or could not be sent is tried again until one lands"
expect "raced [] False" "a stop another poll asked again meanwhile is not asked twice, and the session is released"
expect "unrestarted []" "a stop the session's agent outlived was dismissed or answered, so it is not pressed"

echo "== a launch line replayed in the leftover shell resumes, never refuses =="
# A replayed launch line resumes, since Claude refuses a `--session-id` it already holds.
mkdir -p "$WORK/replay/bin" "$WORK/replay/home"
cat >"$WORK/replay/bin/claude" <<'STUB'
#!/bin/bash
echo "claude $*"
STUB
chmod +x "$WORK/replay/bin/claude"
out=$(HOME="$WORK/replay/home" py "
import re, subprocess, os
import pullman.actions.claude
from pullman import actions
from pathlib import Path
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
