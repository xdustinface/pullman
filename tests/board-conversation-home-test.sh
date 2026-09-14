#!/usr/bin/env bash
# Guard that a pull request's conversation is found where Claude actually filed
# it, and resumed from there.
#
# Claude files a conversation under the directory the session was *launched* in.
# A `/pr` run launches in the main checkout and works in the branch's worktree
# from there, so its conversation belongs to the checkout while the board asks
# about the worktree.
#
# Looking in one place is not a near miss. The id resolves to nothing, the
# command falls through to `--session-id`, and Claude opens an *empty*
# conversation under that same id in the other directory — which on screen is
# indistinguishable from a resume that found nothing. That is how a live 5.5 MB
# session was replaced by a 2 KB blank one while it was still running, twice in
# one evening.
#
# The directory matters as much as the lookup: `--resume` resolves against the
# current directory, so finding a conversation in the checkout and then starting
# the session in the worktree finds nothing all over again.
#
# Everything runs against the real module with throwaway directories. Run
# standalone:
#
#   bash scripts/tests/board-conversation-home-test.sh
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# Takes a board directory so it can be run against a known-broken copy. A
# guard nobody has watched fail is a guard that proves nothing.
BOARD="${1:-$ROOT/scripts/board}"
FAILURES=0

fail() { echo "FAIL: $*" >&2; FAILURES=$((FAILURES + 1)); }
pass() { echo "  ok  $*"; }

probe() {
    local what="$1" script="$2" out
    out=$(PYTHONPATH="$BOARD" python3 -c "$script" 2>&1)
    if [ "$out" = "ok" ]; then pass "$what"; else fail "$what (got: $out)"; fi
}

# The harness fakes only Claude's own store, because that is the thing under
# test: where a transcript sits and which directory finds it.
HARNESS='
import pathlib, re, tempfile, os
import state

tmp = pathlib.Path(tempfile.mkdtemp())
state.adopt(tmp / "state")
import actions, workflow

projects = tmp / "projects"
actions.Path = pathlib.Path

def file_conversation(directory, cid):
    """Put a transcript where Claude would put it for that launch directory."""
    slug = re.sub(r"[^A-Za-z0-9]", "-", str(directory))
    d = projects / slug
    d.mkdir(parents=True, exist_ok=True)
    (d / (cid + ".jsonl")).write_text("{}", "utf-8")

# Point the module at the throwaway store rather than the real one.
_real = actions._conversation_path
def _fake(cwd, cid):
    slug = re.sub(r"[^A-Za-z0-9]", "-", str(cwd))
    return projects / slug / (cid + ".jsonl")
actions._conversation_path = _fake

CID = "1dca4d65-daec-4348-bd9b-cd13f7587a3b"
WORKTREE = pathlib.Path("/tmp/probe-worktree")
HOME = pathlib.Path("/tmp/probe-checkout")
'

probe "a conversation filed under the main checkout is found from the worktree" "
$HARNESS
file_conversation(HOME, CID)
found = actions.conversation_home(CID, WORKTREE, HOME)
if found != HOME:
    raise SystemExit('found ' + repr(found) + ', wanted the checkout')
if actions.conversation_home(CID, WORKTREE, None) is not None:
    raise SystemExit('the worktree answered for a conversation it does not hold')
print('ok')
"

probe "the worktree still wins when it holds the conversation" "
$HARNESS
file_conversation(WORKTREE, CID)
if actions.conversation_home(CID, WORKTREE, HOME) != WORKTREE:
    raise SystemExit('the checkout answered over the worktree that holds it')
print('ok')
"

probe "a conversation nobody holds is not invented" "
$HARNESS
if actions.conversation_home(CID, WORKTREE, HOME) is not None:
    raise SystemExit('answered for a conversation that is on no disk')
print('ok')
"

# The load-bearing half: resume, and resume *there*. Starting the session in the
# worktree would send Claude looking in the wrong store all over again.
probe "the session is launched in the directory holding its conversation" "
$HARNESS
file_conversation(HOME, CID)
workflow.set_claude_id('4242', 'main', CID)
command, where = actions._claude_command('4242', 'main', WORKTREE, fresh=False, home=HOME)
if '--resume' not in command:
    raise SystemExit('did not resume: ' + command)
if where != HOME:
    raise SystemExit('would have run in ' + str(where) + ', where --resume finds nothing')
print('ok')
"

# And the failure that started all this: with nothing on disk anywhere, minting
# is correct — but it must mint, not claim to resume.
probe "a genuinely absent conversation mints a new id rather than faking a resume" "
$HARNESS
workflow.set_claude_id('4243', 'main', CID)
command, where = actions._claude_command('4243', 'main', WORKTREE, fresh=False, home=HOME)
if '--session-id' not in command:
    raise SystemExit('claimed to resume something absent: ' + command)
if where != WORKTREE:
    raise SystemExit('a fresh conversation belongs in the worktree, not ' + str(where))
print('ok')
"

probe "resumability and age both consult the checkout" "
$HARNESS
file_conversation(HOME, CID)
workflow.set_claude_id('4244', 'main', CID)
if actions.resumable_conversation('4244', 'main', WORKTREE, HOME) is not True:
    raise SystemExit('reported nothing to bring back over a real conversation')
if actions.resumable_conversation('4244', 'main', WORKTREE, None) is not False:
    raise SystemExit('the worktree-only answer changed, so the guard proves nothing')
if actions.conversation_age('4244', 'main', WORKTREE, HOME) is None:
    raise SystemExit('no age for a conversation that is right there')
print('ok')
"

echo
if [ "$FAILURES" -eq 0 ]; then
    echo "board-conversation-home-test: all checks passed"
    exit 0
fi
echo "board-conversation-home-test: $FAILURES check(s) failed" >&2
exit 1
