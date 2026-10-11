#!/usr/bin/env bash
# Following a session's conversation across a `/clear`, which starts a new one
# under a new id and leaves the board's remembered id naming the old.
set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
BOARD="$ROOT/scripts/board"
WORK=$(mktemp -d)
FAILED=0

cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT

pass() { printf '  ok  %s\n' "$1"; }
fail() { printf '  NOT OK  %s\n' "$1"; FAILED=$((FAILED + 1)); }

# Every snippet adopts a throwaway state directory through the real entry
# point, and points the module at a pid-file directory it wrote itself, so
# nothing here depends on what happens to be running on the machine.
#
# The pid files start empty each time. They are keyed by pid, and a pid left
# behind by an earlier snippet answers for a process that snippet never meant
# to still exist — which is a stale reading in the test rather than in the
# thing under test.
py() {
    rm -rf "$WORK/pids" "$WORK/projects"
    PYTHONPATH="$BOARD" python3 -c "
import json, pathlib, state
state.adopt(pathlib.Path('$WORK/state'))
import conversations, workflow
from sessions import Session

SESSIONS = pathlib.Path('$WORK/pids')
SESSIONS.mkdir(parents=True, exist_ok=True)
conversations.SESSIONS_DIR = SESSIONS
PROJECTS = pathlib.Path('$WORK/projects')
conversations.PROJECTS_DIR = PROJECTS

def transcript(cid):
    folder = PROJECTS / '-Users-someone-repo'
    folder.mkdir(parents=True, exist_ok=True)
    (folder / f'{cid}.jsonl').write_text('{}\n', 'utf-8')

def pidfile(pid, cid):
    (SESSIONS / f'{pid}.json').write_text(json.dumps({'pid': pid, 'sessionId': cid}), 'utf-8')

def live(pr, kind='work'):
    return [Session(name=f'patchly-{kind}-{pr}', pr=pr, kind=kind, touched=1.0)]

def scanning(mapping):
    conversations._scan = lambda: mapping

OLD = 'e558838a-d93e-4e5d-bce2-842fd7d9357c'
NEW = '71cb2d74-1e68-428a-a819-03c535f86859'
$1" 2>&1
}

echo "== a cleared conversation is followed to the one the process is now in =="
out=$(py "
workflow.set_claude_id('abc123', 'work', OLD)
pidfile(4242, NEW)
transcript(NEW)
scanning({OLD: [4242]})
print(conversations.follow(live('abc123')))
print(workflow.claude_id('abc123', 'work'))")
case "$out" in
    *"patchly-work-abc123': '71cb2d74-1e68-428a-a819-03c535f86859'"*) pass "the move is reported" ;;
    *) fail "the move is reported: $out" ;;
esac
case "$out" in
    *71cb2d74-1e68-428a-a819-03c535f86859*) pass "the new id is recorded" ;;
    *) fail "the new id is recorded: $out" ;;
esac

echo "== a Claude that refused to start is not followed =="
# A launch whose id is already in use is refused, but the refused Claude has
# already written a pid file naming a fresh id. Following it left #6212's
# converge pointing at a conversation that never existed.
out=$(py "
workflow.set_claude_id('abc123', 'work', OLD)
transcript(OLD)
pidfile(4242, NEW)
scanning({OLD: [4242]})
print(conversations.follow(live('abc123')))
print(workflow.claude_id('abc123', 'work'))")
case "$out" in
    "{}"*e558838a-d93e-4e5d-bce2-842fd7d9357c*) pass "the remembered conversation is kept while the new id has no transcript" ;;
    *) fail "the remembered conversation is kept while the new id has no transcript: $out" ;;
esac

echo "== an uncleared session is left alone =="
# The pid file agreeing with the launch is the common case by far, and it must
# not be written back: a store rewritten on every poll is a store whose
# timestamps say nothing about when anything actually changed.
out=$(py "
workflow.set_claude_id('abc123', 'work', OLD)
pidfile(4242, OLD)
scanning({OLD: [4242]})
print(conversations.follow(live('abc123')))
print(workflow.claude_id('abc123', 'work'))")
case "$out" in
    "{}"*) pass "nothing is reported as moved" ;;
    *) fail "nothing is reported as moved: $out" ;;
esac
case "$out" in
    *e558838a-d93e-4e5d-bce2-842fd7d9357c*) pass "the id is unchanged" ;;
    *) fail "the id is unchanged: $out" ;;
esac

echo "== the wrapper carrying the same id is skipped for the process that answers =="
# The board launches Claude through a shell, and a backend's own runner keeps
# the whole command line in its arguments, so several pids carry one id. Only
# Claude writes a pid file, and picking the first pid rather than the first
# answer would follow nothing at all.
out=$(py "
workflow.set_claude_id('abc123', 'work', OLD)
pidfile(4243, NEW)
transcript(NEW)
scanning({OLD: [4242, 4243]})
conversations.follow(live('abc123'))
print(workflow.claude_id('abc123', 'work'))")
case "$out" in
    71cb2d74-1e68-428a-a819-03c535f86859*) pass "the answering process decides" ;;
    *) fail "the answering process decides: $out" ;;
esac

echo "== nothing readable keeps the remembered id =="
# Each of these is the state this module exists to improve on, so falling back
# to the remembered id leaves the board no worse than it was. A guess here
# would resume something nobody was working in.
out=$(py "
workflow.set_claude_id('abc123', 'work', OLD)
scanning({})
conversations.follow(live('abc123'))
print('no process:', workflow.claude_id('abc123', 'work'))

scanning({OLD: [9999]})
conversations.follow(live('abc123'))
print('no pid file:', workflow.claude_id('abc123', 'work'))

(pathlib.Path('$WORK/pids') / '4244.json').write_text('not json', 'utf-8')
scanning({OLD: [4244]})
conversations.follow(live('abc123'))
print('unparseable:', workflow.claude_id('abc123', 'work'))

(pathlib.Path('$WORK/pids') / '4245.json').write_text(json.dumps({'sessionId': 'nonsense'}), 'utf-8')
scanning({OLD: [4245]})
conversations.follow(live('abc123'))
print('not an id:', workflow.claude_id('abc123', 'work'))")
for case in "no process" "no pid file" "unparseable" "not an id"; do
    if printf '%s\n' "$out" | grep -q "^$case: e558838a-d93e-4e5d-bce2-842fd7d9357c$"; then
        pass "$case keeps the remembered id"
    else
        fail "$case keeps the remembered id: $out"
    fi
done

echo "== a session the board never recorded an id for is not invented one =="
# A pull request id of its own, because the store outlives a snippet and an id
# recorded by an earlier case would answer this one.
out=$(py "
pidfile(4242, NEW)
transcript(NEW)
scanning({OLD: [4242]})
print(conversations.follow(live('def456')))
print('id:', workflow.claude_id('def456', 'work'))")
case "$out" in
    *"id: None"*) pass "no id is written" ;;
    *) fail "no id is written: $out" ;;
esac

echo "== the parse copes with both launch spellings =="
# The parse is the half that cannot be stubbed: it reads real `ps` output, and
# the lines it must cope with are the board's two ways of starting Claude —
# `--session-id` for a new conversation, `--resume` for one being brought back.
out=$(py "
resumed = 'claude --permission-mode bypassPermissions --resume ' + NEW
wrapped = 'zmx run patchly-work-abc -d bash -lc claude --session-id ' + OLD
print(conversations.CONVERSATION_RE.findall(resumed))
print(conversations.CONVERSATION_RE.findall(wrapped))
print('claude:', conversations._is_claude(resumed))
print('wrapper:', conversations._is_claude(wrapped))
print('absolute:', conversations._is_claude('/opt/homebrew/bin/claude --resume ' + NEW))")
case "$out" in
    "['71cb2d74-1e68-428a-a819-03c535f86859']"*) pass "a resume line yields its id" ;;
    *) fail "a resume line yields its id: $out" ;;
esac
case "$out" in
    *"['e558838a-d93e-4e5d-bce2-842fd7d9357c']"*) pass "a wrapped session-id line yields its id" ;;
    *) fail "a wrapped session-id line yields its id: $out" ;;
esac
if printf '%s\n' "$out" | grep -qx "claude: True" &&
    printf '%s\n' "$out" | grep -qx "wrapper: False"; then
    pass "the wrapper is told apart from Claude itself"
else
    fail "the wrapper is told apart from Claude itself: $out"
fi
# An absolute path is how the same launch reads once a shell has resolved it.
if printf '%s\n' "$out" | grep -qx "absolute: True"; then
    pass "an absolute path still reads as Claude"
else
    fail "an absolute path still reads as Claude: $out"
fi

echo "== a wrapper that inherited a dead Claude's pid does not answer first =="
# Claude removes its pid file on exit, but the board's eviction kills it
# outright, so a file can outlive its process and a reused pid would answer
# with a stranger's conversation. Claude's own process is asked first, so the
# stale file is never reached.
out=$(py "
STRANGER = 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee'
workflow.set_claude_id('abc123', 'work', OLD)
pidfile(4242, STRANGER)   # a wrapper sitting on a dead Claude's pid
pidfile(4243, NEW)        # Claude itself
transcript(NEW)
conversations._scan = lambda: {OLD: [4243, 4242]}
conversations.follow(live('abc123'))
print(workflow.claude_id('abc123', 'work'))")
case "$out" in
    71cb2d74-1e68-428a-a819-03c535f86859*) pass "the stranger's conversation is not adopted" ;;
    *) fail "the stranger's conversation is not adopted: $out" ;;
esac

echo "== the transcript renders what the pty could never hold =="
# The root cause of every "history is cut off" report, measured before this was
# written: a full-screen program streams a long message by repainting its tail
# region in place, so only what scrolls off the top enters any pty's scrollback
# and the middle of the message never does. The session's own scrollback held
# two section headers of a five-section message and none of their bodies, while
# `claude --resume` in iTerm showed all of it — because resume reprints from the
# conversation file this reads.
out=$(py "
import conversations as c
proj = pathlib.Path('$WORK/projects'); (proj / 'some-dir').mkdir(parents=True, exist_ok=True)
c.PROJECTS_DIR = proj
cid = '11111111-2222-3333-4444-555555555555'
lines = [
    {'type': 'user', 'message': {'content': 'the question asked'}},
    {'type': 'assistant', 'message': {'content': [
        {'type': 'tool_use', 'name': 'Bash', 'input': {}},
        {'type': 'text', 'text': 'section one\nsection two\nsection three'},
    ]}},
    {'type': 'file-history-snapshot', 'anything': 'else'},
    {'type': 'user', 'message': {'content': [{'type': 'tool_result', 'content': 'noise'}]}},
    {'type': 'user', 'message': {'content': '<task-notification>'+chr(10)+'<task-id>abc</task-id>'+chr(10)+'<summary>Background command finished</summary>'+chr(10)+'</task-notification>'}},
    {'type': 'user', 'message': {'content': '<command-message>pr</command-message>'+chr(10)+'<command-name>/pr</command-name>'+chr(10)+'<command-args>fix the thing</command-args>'}},
    {'type': 'user', 'message': {'content': '<bash-input>ls -la</bash-input>'}},
    {'type': 'user', 'message': {'content': '<bash-stdout>total 12</bash-stdout>'}},
    {'type': 'assistant', 'message': {'content': [{'type': 'text', 'text': 'the follow-up'}]}},
]
(proj / 'some-dir' / f'{cid}.jsonl').write_text('\n'.join(json.dumps(x) for x in lines), 'utf-8')
t = c.transcript_text(cid)
order = [t.find(s) for s in ('the question asked', 'section one', 'section two', 'section three', 'the follow-up')]
print('ordered:', all(a >= 0 for a in order) and order == sorted(order))
print('machinery_hidden:', 'tool_use' not in t and 'noise' not in t)
print('notification_hidden:', 'task-notification' not in t and 'Background command' not in t)
print('command_unwrapped:', '/pr fix the thing' in t and 'command-args' not in t)
print('bash_typed_kept:', '! ls -la' in t and 'total 12' not in t)
print('terminal_newlines:', chr(13)+chr(10) in t and chr(10) not in t.replace(chr(13)+chr(10), ''))
print('divider:', 'saved conversation above' in t)
print('missing_is_empty:', c.transcript_text('99999999-2222-3333-4444-555555555555') == '')
print('garbage_is_empty:', c.transcript_text('../../etc/passwd') == '')")
for want in "ordered: True" "machinery_hidden: True" "notification_hidden: True" "command_unwrapped: True" "bash_typed_kept: True" "terminal_newlines: True" "divider: True" "missing_is_empty: True" "garbage_is_empty: True"; do
    if printf '%s\n' "$out" | grep -qx "$want"; then
        pass "$want"
    else
        fail "$want (got: $out)"
    fi
done

# The record holds the whole conversation and attaching repaints the end of that
# same conversation, so without a seam the reader is handed the last screenful
# twice — once as saved text, once as live output — and scrolls through the same
# paragraphs back to back. The two sides carry the same words differently: the
# record is markdown source, the screen is what the program rendered from it.
out=$(PYTHONPATH="$BOARD" python3 -c "
import conversations as c

record = chr(10).join([
    'the earlier question that scrolled away long before this screen',
    '',
    'Here is **the plan**, in the order the steps have to happen:',
    '1. \`#3288\` is the only remaining blocker and everything waits on it',
    '2. Ship builds to both stores and wait for adoption before flipping',
])
# What the session shows: the tail of that answer, then its input box.
screen = chr(10).join([
    'Here is the plan, in the order the steps have to happen:',
    '1. #3288 is the only remaining blocker and everything waits on it',
    '2. Ship builds to both stores and wait for adoption before flipping',
    '',
    '> ',
    '  ? for shortcuts',
])
trimmed = c._drop_live_screen(record, screen)
print('repaint_dropped:', 'the plan' not in trimmed)
print('earlier_kept:', 'earlier question' in trimmed)
print('no_screen_keeps_all:', c._drop_live_screen(record, '') == record)
print('no_overlap_keeps_all:', c._drop_live_screen(record, 'nothing'+chr(10)+'alike') == record)
one = '2. Ship builds to both stores and wait for adoption before flipping'
print('one_line_is_not_a_seam:', c._drop_live_screen(record, one+chr(10)+'unrelated tool output entirely') == record)
print('short_lines_never_anchor:', c._drop_live_screen('ok'+chr(10)+'ok', 'ok'+chr(10)+'ok') == 'ok'+chr(10)+'ok')")
for want in "repaint_dropped: True" "earlier_kept: True" "no_screen_keeps_all: True" "no_overlap_keeps_all: True" "one_line_is_not_a_seam: True" "short_lines_never_anchor: True"; do
    if printf '%s\n' "$out" | grep -qx "$want"; then
        pass "$want"
    else
        fail "$want (got: $out)"
    fi
done

# The two sides wrap the same paragraph differently: the record holds it as one
# line, the screen as several rows broken at the terminal's width with the
# continuation indented. Row equality never matched those, so the trim gave up
# on exactly the answers long enough to be worth trimming and the reader
# scrolled the same paragraphs twice. Links redress further: source markup on
# one side, drawn text inside hyperlink escapes on the other.
out=$(PYTHONPATH="$BOARD" python3 -c "
import conversations as c

para = ('Question answered, no branch or PR created: hint pacing is fully '
        'shared in core, and the behaviour you saw is explained by fresh '
        'install state plus relaunch-heavy testing of the same build.')
linked = 'One more thing worth knowing: PR [#3939](https://example.test/3939) adds a dev-gated pacing toggle for the catalogue.'
record = chr(10).join(['the earlier question that scrolled away long before', '', linked, '', para])
# The screen wraps at its own width and draws the link as its label alone,
# wrapped in OSC 8 hyperlink escapes.
osc = chr(27)+']8;;https://example.test/3939'+chr(27)+chr(92)
osc_off = chr(27)+']8;;'+chr(27)+chr(92)
screen = chr(10).join([
    'One more thing worth knowing: PR '+osc+'#3939'+osc_off+' adds a dev-gated pacing',
    '  toggle for the catalogue.',
    '',
    para[:80],
    '  ' + para[80:],
    '',
    '> ',
])
trimmed = c._drop_live_screen(record, screen)
print('wrapped_paragraph_dropped:', para[:40] not in trimmed)
print('linked_line_dropped:', 'worth knowing' not in trimmed)
print('earlier_kept:', 'earlier question' in trimmed)
# A heading keeps its hashes in the record and loses them when drawn, so left
# undressed it scored just under the word threshold and broke the walk on
# exactly the lines section breaks sit on. Same for list markers.
headed = chr(10).join([
    'the earlier question that scrolled away long before',
    '',
    '## Also unfinished, deliberately or otherwise heading',
    '- ' + para,
])
drawn = chr(10).join(['Also unfinished, deliberately or otherwise heading', '- ' + para[:70], '  ' + para[70:], '> '])
cut = c._drop_live_screen(headed, drawn)
print('heading_dropped:', 'Also unfinished' not in cut and 'earlier question' in cut)
# The screen often begins partway through a paragraph, so that paragraph is
# half on screen: no whole-line test settles it, and it used to stay whole
# above the divider and repeat below it. It is split at the word the screen
# picks up from instead.
long = ('The milestone is at **14 work items** and every line of launch engineering is now merged, '
        'including the entire server-side money chain code: [#3876](https://x/3876) landed the Play '
        'entitlement resolver, so **#3288 code is done** and what remains on it is configuration only. '
        'The trunk is healthy and other sessions keep landing polish.')
partial = chr(10).join(['the earlier question that scrolled away long before', '', '## Where it stands', '', long])
mid = chr(10).join([
    'resolver, so #3288 code is done and what remains on it is configuration only. The trunk',
    '  is healthy and other sessions keep landing polish.',
    '',
    'The consequence: the critical path has left the codebase and now runs elsewhere entirely.',
    '> ',
])
cut = c._drop_live_screen(partial, mid)
print('split_at_repaint:', cut.rstrip().endswith('landed the Play entitlement') and 'Where it stands' in cut)
bold = 'the earlier question that scrolled away long before' + chr(10) + chr(10) + 'Some **bold words carry across the cut and continue on the screen below** here.'
midbold = chr(10).join(['across the cut and continue on the screen below here.', 'and a second row of unrelated tool output words here', '> '])
print('split_closes_bold:', c._drop_live_screen(bold, midbold).rstrip().endswith('**bold words carry**'))
raw =(chr(27)+'[2J'+chr(27)+'[H' + screen.replace(chr(10), chr(13)+chr(10)+chr(27)+'[K')).encode()
replay = c.screen_from_replay(raw)
print('replay_reads_as_text:', 'worth knowing' in replay and chr(27) not in replay)
print('replay_trims_too:', para[:40] not in c._drop_live_screen(record, replay))")
for want in "wrapped_paragraph_dropped: True" "linked_line_dropped: True" "earlier_kept: True" "heading_dropped: True" "split_at_repaint: True" "split_closes_bold: True" "replay_reads_as_text: True" "replay_trims_too: True"; do
    if printf '%s\n' "$out" | grep -qx "$want"; then
        pass "$want"
    else
        fail "$want (got: $out)"
    fi
done

# The record is markdown source and the live session below the divider is that
# same markdown already drawn, so served raw the two halves of one view disagreed
# on everything: `**bold**` complete with asterisks above and bold below, `##` as
# literal hashes, a link as its whole target. It was also handed over unwrapped,
# so the terminal broke it mid-word at its own right edge while Claude wrapped at
# spaces.
out=$(PYTHONPATH="$BOARD" python3 -c "
import conversations as c

src = chr(10).join([
    '## Verified',
    '',
    '**Bold text here.** Uses \`BundlePack\` and links to [#3801](https://example.test/3801).',
    '- **Item one** wraps onto a second line when it is longer than the width allows.',
    '',
    '\`\`\`',
    'literal **stars** stay',
    '\`\`\`',
])
out = c.render_markdown(src, 60)
lines = out.split(chr(10))
print('heading_drawn:', 'Verified' in out and not any(l.startswith('#') for l in lines))
print('bold_drawn:', chr(27)+'[1m' in out)
print('link_label_only:', '#3801' in out and 'example.test' not in out)
print('code_span_coloured:', 'BundlePack' in out and chr(96) not in out.replace(chr(96)*3, ''))
print('wrapped_to_width:', max(c._visible_width(l) for l in lines) <= 60)
print('hanging_indent:', any(l.startswith('  ') and l.strip() for l in lines))
print('fence_left_alone:', '**stars**' in out)")
for want in "heading_drawn: True" "bold_drawn: True" "link_label_only: True" "code_span_coloured: True" "wrapped_to_width: True" "hanging_indent: True" "fence_left_alone: True"; do
    if printf '%s\n' "$out" | grep -qx "$want"; then
        pass "$want"
    else
        fail "$want (got: $out)"
    fi
done

# A pipe table served as raw source sat under a live view drawing real aligned
# tables from the same words. Drawn as a grid when it fits, dimmed source when
# it cannot, and its rows still trim against the drawn table on screen.
out=$(PYTHONPATH="$BOARD" python3 -c "
import conversations as c

src = chr(10).join([
    '| Same hint again | at most once per session |',
    '|---|---|',
    '| Arming | most hints arm on their 1st trigger |',
])
out = c.render_markdown(src, 80)
lines = out.split(chr(10))
print('grid_drawn:', chr(0x2502) in out and '|' not in out)
print('header_ruled:', chr(0x253c) in out)
print('cells_aligned:', len({c._visible_width(l) for l in lines}) == 1)
narrow = c.render_markdown(src, 30)
print('too_wide_left_as_source:', '| Same hint again' in narrow)
drawn_screen = out
record = chr(10).join(['the earlier question that scrolled away long before', '', src, ''])
trimmed = c._drop_live_screen(record, drawn_screen + chr(10) + 'and a closing line under the table that also matches nothing')
print('table_rows_trim_against_drawn:', 'Same hint again' not in trimmed and 'earlier question' in trimmed)")
for want in "grid_drawn: True" "header_ruled: True" "cells_aligned: True" "too_wide_left_as_source: True" "table_rows_trim_against_drawn: True"; do
    if printf '%s\n' "$out" | grep -qx "$want"; then
        pass "$want"
    else
        fail "$want (got: $out)"
    fi
done

echo "== a quiet converge is judged by its agents' writes, not its session =="
# A converge hands its run to a background workflow and its session waits at
# the prompt, so a quiet session is a run at work, gate included. The one that
# is stuck is the run whose agents have written nothing: a workflow agent whose
# reply stalled mid-stream left its session waiting for fifteen hours.
out=$(py "
import os, time, server
transcript(OLD)
folder = PROJECTS / '-Users-someone-repo'
agent = folder / OLD / 'subagents' / 'workflows' / 'wf_1' / 'agent-a.jsonl'
agent.parent.mkdir(parents=True)
agent.write_text('{}\n', 'utf-8')
now = time.time()
hour = server.CONVERGE_STALL_SECONDS
os.utime(folder / f'{OLD}.jsonl', (now - 5 * hour, now - 5 * hour))
os.utime(agent, (now - 60, now - 60))
print('agent_counts:', abs(conversations.last_written(OLD) - (now - 60)) < 1)
print('working:', server.BoardHandler._quiet_run_state(OLD, now))
os.utime(agent, (now - 2 * hour, now - 2 * hour))
print('stalled:', server.BoardHandler._quiet_run_state(OLD, now))
print('unknown:', server.BoardHandler._quiet_run_state(NEW, now), server.BoardHandler._quiet_run_state(None, now))
")
for want in "agent_counts: True" "working: running" "stalled: stalled" "unknown: running running"; do
    if printf '%s\n' "$out" | grep -qx "$want"; then
        pass "$want"
    else
        fail "$want (got: $out)"
    fi
done

if [ "$FAILED" -eq 0 ]; then
    echo "all conversation-following tests passed"
else
    echo "$FAILED conversation-following test(s) failed"
    exit 1
fi
