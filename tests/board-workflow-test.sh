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
print(workflow.parse_verdict(ready))
print(workflow.parse_verdict(address))
print(workflow.parse_verdict(midrun))
print(workflow.parse_verdict(decorated))
print(workflow.parse_verdict(both))
print(workflow.parse_verdict(''))
")
[ "$(echo "$out" | sed -n 1p)" = "ready" ] && pass "READY TO MERGE reads as ready" || fail "ready: $out"
[ "$(echo "$out" | sed -n 2p)" = "address" ] && pass "ADDRESS FIRST reads as address" || fail "address: $out"
[ "$(echo "$out" | sed -n 3p)" = "None" ] \
	&& pass "the command talking about verdicts mid-run is not a verdict" || fail "midrun: $out"
[ "$(echo "$out" | sed -n 4p)" = "ready" ] && pass "the CLI's decoration on the line does not hide it" || fail "decorated: $out"
[ "$(echo "$out" | sed -n 5p)" = "address" ] && pass "the last verdict on the screen wins" || fail "both: $out"
[ "$(echo "$out" | sed -n 6p)" = "None" ] && pass "an empty screen is no verdict" || fail "empty: $out"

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

first = actions._claude_command('55', 'main', Path('/some/worktree'), fresh=False)
cid = first.split()[-1]
print('fresh-form', '--session-id' in first, len(cid) == 36)
again = actions._claude_command('55', 'main', Path('/some/worktree'), fresh=False)
print('same-id-no-store', again.split()[-1] == cid, '--session-id' in again)

project = re.sub(r'[^A-Za-z0-9]', '-', '/some/worktree')
store = Path('$WORK/home/.claude/projects') / project
store.mkdir(parents=True)
(store / f'{cid}.jsonl').write_text('x')
resumed = actions._claude_command('55', 'main', Path('/some/worktree'), fresh=False)
print('resumes', '--resume ' + cid in resumed)

replaced = actions._claude_command('55', 'review', Path('/some/worktree'), fresh=True)
replaced2 = actions._claude_command('55', 'review', Path('/some/worktree'), fresh=True)
print('fresh-mints-new', replaced.split()[-1] != replaced2.split()[-1])
")
[ "$(echo "$out" | sed -n 1p)" = "fresh-form True True" ] \
	&& pass "a first open mints a conversation id and starts under it" || fail "mint: $out"
[ "$(echo "$out" | sed -n 2p)" = "same-id-no-store True True" ] \
	&& pass "the id is remembered, and starts fresh while no conversation is on disk" || fail "reuse: $out"
[ "$(echo "$out" | sed -n 3p)" = "resumes True" ] \
	&& pass "once the conversation is on disk, reopening resumes it — eviction lost nothing" || fail "resume: $out"
[ "$(echo "$out" | sed -n 4p)" = "fresh-mints-new True" ] \
	&& pass "a fresh review replaces the conversation rather than resuming the old one" || fail "fresh: $out"

echo "== the merge button's action =="
out=$(py "
import actions
from pathlib import Path

class FakeTmux:
    def __init__(self, has_review): self.has_review = has_review
    def available(self): return True
    def exists(self, name): return self.has_review and name.endswith('-review')
    def restart(self, pr, cwd, cmd, kind):
        self.cwd, self.kind = str(cwd), kind
        return f'patchly-pr-{pr}-{kind}'
    def ensure(self, pr, cwd, cmd, kind):
        self.cwd, self.kind = str(cwd), kind
        return (f'patchly-pr-{pr}-{kind}', False)
    def send(self, name, text): self.sent = text
    # The board waits for the prompt before typing, so the stand-in has to
    # answer that too — already ready, since nothing here is really starting.
    def wait_until_ready(self, name, timeout): return True

t = FakeTmux(has_review=False)
r = actions.session_action(Path('/main-checkout'), {'pr': '9', 'action': 'merge'},
                           cwd=Path('$WORK'), tmux=t)
print(t.sent)
print(t.cwd, t.kind)
print(r.command[0])

t = FakeTmux(has_review=True)
r = actions.session_action(Path('/main-checkout'), {'pr': '9', 'action': 'merge'},
                           cwd=Path('$WORK'), tmux=t)
print('review-reuse', t.kind, t.cwd == '$WORK', t.sent, r.command[0])
")
[ "$(echo "$out" | sed -n 1p)" = "/merge 9" ] \
	&& pass "the confirmed click types /merge into a session, not a bare gh merge" || fail "merge cmd: $out"
[ "$(echo "$out" | sed -n 2p)" = "/main-checkout merge" ] \
	&& pass "and that session lives in the main checkout, never the worktree /merge will tear down" \
	|| fail "merge home: $out"
[ "$(echo "$out" | sed -n 3p)" = "patchly-pr-9-merge" ] \
	&& pass "with no review open, it gets its own merge session" || fail "merge kind: $out"
[ "$(echo "$out" | sed -n 4p)" = "review-reuse review True /merge 9 patchly-pr-9-review" ] \
	&& pass "a live review session is reused — the merge runs where the review already is" \
	|| fail "review reuse: $out"

echo "== a run's device is validated before anything runs =="
out=$(py "
import actions
from pathlib import Path
cases = [
    ({'platform': 'ios', 'pr': '9', 'device': 'ios18'}, 'no runner script is configured'),
    ({'platform': 'ios', 'pr': '9', 'device': 'emulator-5554'}, 'must be one of'),
    ({'platform': 'android', 'pr': '9', 'device': 'serial; rm -rf /'}, 'adb serial'),
    ({'platform': 'android', 'pr': '9', 'device': 'adb-RFCT40LLLGB-Ls5dpb._adb-tls-connect._tcp'}, 'no runner script is configured'),
]
for payload, want in cases:
    try:
        actions.start_run(None, Path('$WORK'), Path('$WORK'), payload); print('NO-ERROR')
    except actions.ActionError as e:
        print('ok' if want in str(e) else f'WRONG: {e}')
")
[ "$(echo "$out" | grep -c '^ok$')" = "4" ] \
	&& pass "good devices pass through, bad ones are refused before any process exists" \
	|| fail "device validation: $out"

echo
if [ "$FAILED" -eq 0 ]; then echo "board-workflow: all checks passed"; else echo "board-workflow: $FAILED check(s) failed"; fi
exit "$((FAILED > 0))"
