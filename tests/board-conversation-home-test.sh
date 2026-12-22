#!/usr/bin/env bash
# Guard that a pull request's conversation is found where Claude filed it, and
# resumed from there. Claude files it under the directory the session was
# launched in, which for a `/pr` run is the main checkout, not the worktree.
# `--resume` resolves against the current directory, so the session must also
# start there, or Claude opens an empty conversation under the same id.
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# Takes a board directory so it can be run against a known-broken copy.
BOARD="${1:-$BOARD}"

probe() {
    local what="$1" script="$2" out
    out=$(PYTHONPATH="$BOARD" python3 -c "$script" 2>&1)
    if [ "$out" = "ok" ]; then pass "$what"; else fail "$what (got: $out)"; fi
}

# The harness fakes only Claude's own conversation store.
HARNESS='
import pathlib, re, tempfile, os
from pullman import sessions, state
sessions.adopt("rocket")

tmp = pathlib.Path(tempfile.mkdtemp())
state.adopt(tmp / "state")
import pullman.actions.claude
from pullman import actions, workflow

# A launch line names a transcript relative to the home folder.
projects = pathlib.Path(tempfile.mkdtemp(dir=pathlib.Path.home()))
actions.claude.Path = pathlib.Path

def file_conversation(directory, cid):
    """Put a transcript where Claude would put it for that launch directory."""
    slug = re.sub(r"[^A-Za-z0-9]", "-", str(directory))
    d = projects / slug
    d.mkdir(parents=True, exist_ok=True)
    (d / (cid + ".jsonl")).write_text("{}", "utf-8")

_real = actions.claude._conversation_path
def _fake(cwd, cid):
    slug = re.sub(r"[^A-Za-z0-9]", "-", str(cwd))
    return projects / slug / (cid + ".jsonl")
actions.claude._conversation_path = _fake

CID = "1dca4d65-daec-4348-bd9b-cd13f7587a3b"
WORKTREE = pathlib.Path("/tmp/probe-worktree")
HOME = pathlib.Path("/tmp/probe-checkout")
'

probe "a conversation filed under the main checkout is found from the worktree" "
$HARNESS
file_conversation(HOME, CID)
found = actions.claude.conversation_home(CID, WORKTREE, HOME)
if found != HOME:
    raise SystemExit('found ' + repr(found) + ', wanted the checkout')
if actions.claude.conversation_home(CID, WORKTREE, None) is not None:
    raise SystemExit('the worktree answered for a conversation it does not hold')
print('ok')
"

probe "the worktree still wins when it holds the conversation" "
$HARNESS
file_conversation(WORKTREE, CID)
if actions.claude.conversation_home(CID, WORKTREE, HOME) != WORKTREE:
    raise SystemExit('the checkout answered over the worktree that holds it')
print('ok')
"

probe "a conversation nobody holds is not invented" "
$HARNESS
if actions.claude.conversation_home(CID, WORKTREE, HOME) is not None:
    raise SystemExit('answered for a conversation that is on no disk')
print('ok')
"

probe "the session is launched in the directory holding its conversation" "
$HARNESS
file_conversation(HOME, CID)
workflow.set_claude_id('4242', 'main', CID)
command, where = actions.claude._claude_command('4242', 'main', WORKTREE, fresh=False, home=HOME)
if '--resume' not in command:
    raise SystemExit('did not resume: ' + command)
if where != HOME:
    raise SystemExit('would have run in ' + str(where) + ', where --resume finds nothing')
print('ok')
"

probe "a genuinely absent conversation mints a new id rather than faking a resume" "
$HARNESS
workflow.set_claude_id('4243', 'main', CID)
command, where = actions.claude._claude_command('4243', 'main', WORKTREE, fresh=False, home=HOME)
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
if actions.claude.resumable_conversation('4244', 'main', WORKTREE, HOME) is not True:
    raise SystemExit('reported nothing to bring back over a real conversation')
if actions.claude.resumable_conversation('4244', 'main', WORKTREE, None) is not False:
    raise SystemExit('the worktree-only answer changed, so the guard proves nothing')
if actions.claude.conversation_age('4244', 'main', WORKTREE, HOME) is None:
    raise SystemExit('no age for a conversation that is right there')
print('ok')
"

finish
