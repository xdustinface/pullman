#!/usr/bin/env bash
# How the board names its sessions (sessions.py).
#
# A session name reaches a zmx argument and is the only key from a card to its
# session, so every name the board builds must parse back to the same name, and
# nothing else may parse as one of ours. Needs nothing installed.
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# Every case drives the module the way the board does, through python, as the
# fixture board `rocket` unless it adopts another name itself.
py() { PYTHONPATH="$BOARD" python3 -c "import sessions; sessions.adopt('rocket')
$1" 2>&1; }

echo "== names =="
out=$(py "
print(sessions.session_name(349))
print(sessions.session_name(349, 'review'))
print(sessions.parse_name('rocket-pr-349'))
print(sessions.parse_name('rocket-pr-349-review'))
print(sessions.parse_name('some-unrelated-session'))
")
[ "$(echo "$out" | sed -n 1p)" = "rocket-pr-349" ] &&
	pass "a main session is named for its PR" || fail "main name wrong: $out"
[ "$(echo "$out" | sed -n 2p)" = "rocket-pr-349-review" ] &&
	pass "a review session carries its kind" || fail "review name wrong: $out"
[ "$(echo "$out" | sed -n 3p)" = "('349', 'main')" ] &&
	pass "a main name parses back" || fail "main parse wrong: $out"
[ "$(echo "$out" | sed -n 4p)" = "('349', 'review')" ] &&
	pass "a review name parses back" || fail "review parse wrong: $out"
[ "$(echo "$out" | sed -n 5p)" = "None" ] &&
	pass "someone else's session is not ours to touch" || fail "foreign parse wrong: $out"

# The two namespaces must not be able to name each other's sessions. A name
# that parses is one that spells itself again, and `rocket-pr-<n>-work` broke
# that: it parsed, and rebuilding it produced `rocket-work-<n>` — a different
# session, in the other namespace. `_wanted_session` rebuilds every name it is
# handed, so that is a request for one session served from another.
out=$(py "
print(sessions.parse_name('rocket-pr-343-work'))
print(sessions.session_name('a26aeb60a56e', 'work'))
print(sessions.parse_name('rocket-work-a26aeb60a56e'))
crossed = []
for name in ['rocket-pr-349', 'rocket-pr-349-review', 'rocket-work-a26aeb60a56e',
             'rocket-ask', 'rocket-dev-red-lead']:
    pr, kind = sessions.parse_name(name)
    if sessions.session_name(pr, kind) != name:
        crossed.append(name)
print('crossed', crossed)
")
[ "$(echo "$out" | sed -n 1p)" = "None" ] &&
	pass "a PR session cannot claim the work kind, which is the other namespace" ||
	fail "pr-work parse wrong: $out"
[ "$(echo "$out" | sed -n 2p)" = "rocket-work-a26aeb60a56e" ] &&
	pass "and a real work session is still named for its todo" || fail "work name wrong: $out"
[ "$(echo "$out" | sed -n 3p)" = "('a26aeb60a56e', 'work')" ] &&
	pass "and parses back" || fail "work parse wrong: $out"
[ "$(echo "$out" | sed -n 4p)" = "crossed []" ] &&
	pass "every name the board owns spells itself again" || fail "round trip broken: $out"

# The board's own sessions, keyed by no card: one fixed name each, and no pull
# request can borrow their kind to reach one.
out=$(py "
print(sessions.session_name(sessions.ASK_ID, sessions.ASK_KIND))
print(sessions.parse_name('rocket-ask'))
print(sessions.parse_name('rocket-pr-7-ask'), sessions.parse_name('rocket-pr-7-devred'))
try:
    sessions.session_name('7', sessions.ASK_KIND); print('ACCEPTED')
except sessions.SessionError: print('refused')
")
[ "$(echo "$out" | sed -n 1p)" = "rocket-ask" ] &&
	pass "the ask session has one fixed name" || fail "ask name wrong: $out"
[ "$(echo "$out" | sed -n 2p)" = "('ask', 'ask')" ] &&
	pass "which parses back as the board's own, so its terminal can be opened" || fail "ask parse wrong: $out"
[ "$(echo "$out" | sed -n 3p)" = "None None" ] &&
	pass "a PR session cannot claim a fixed session's kind" || fail "pr-fixed parse wrong: $out"
[ "$(echo "$out" | sed -n 4p)" = "refused" ] &&
	pass "and nothing but its own id names a fixed session" || fail "ask id accepted: $out"

out=$(py "
for bad in ['not-a-number', '', '349; rm -rf /']:
    try:
        sessions.session_name(bad); print('ACCEPTED', repr(bad))
    except sessions.SessionError: print('refused')
")
[ "$(echo "$out" | grep -c refused)" = "3" ] &&
	pass "a PR number that is not a number is refused before it reaches zmx" ||
	fail "bad PR accepted: $out"


echo "== the board's name =="
# For `patchly` every name is exactly what that board's live sessions already
# carry, so moving to derived names migrates nothing.
out=$(py "
sessions.adopt('patchly')
print(sessions.session_name(349), sessions.session_name(349, 'converge'),
      sessions.session_name('a26aeb60a56e', 'work'),
      *(sessions.fixed_name(k) for k in (sessions.ASK_KIND, sessions.COORD_KIND, sessions.TRUNK_RED_KIND)))
")
[ "$out" = "patchly-pr-349 patchly-pr-349-converge patchly-work-a26aeb60a56e patchly-ask patchly-coordinator patchly-dev-red-lead" ] &&
	pass "a board named patchly keeps exactly today's session names" || fail "patchly names moved: $out"

out=$(PYTHONPATH="$BOARD" python3 -c "
import sessions
try:
    sessions.session_name(1); print('ACCEPTED')
except sessions.SessionError: print('refused')
" 2>&1)
[ "$(echo "$out" | sed -n 1p)" = "refused" ] &&
	pass "nothing is named before a board name is adopted" || fail "named without a board: $out"

# The name starts every session name and reaches zmx, so the config refuses
# anything but a short lowercase slug, with a message saying what to set.
out=$(PYTHONPATH="$BOARD" python3 -c "
import pathlib, config, sessions
for name in ['a', 'rocket', 'patchly', 'my-repo-2', '0x', 'a' * 32]:
    print('ok' if config.parse(f'name = \"{name}\"'.encode(), None, pathlib.Path('/tmp')).name == name else 'wrong', name)
for name in ['Rocket', '-rocket', 'my.repo', 'my_repo', 'two words', 'a' * 33, 'rocket\\\\n']:
    try:
        config.parse(('name = ' + repr(name).replace(\"'\", '\"')).encode(), None, pathlib.Path('/tmp/x'))
        print('ACCEPTED', repr(name))
    except config.ConfigError as exc:
        print('refused', 'Set \`name\`' in str(exc))
for name in ['', 'Rocket', 'a' * 33, 'rocket\\n']:
    try:
        sessions.adopt(name); print('ADOPTED', repr(name))
    except sessions.SessionError: pass
" 2>&1)
[ "$(echo "$out" | grep -c '^ok ')" = "6" ] &&
	pass "a lowercase slug of up to 32 characters is a board name" || fail "good names: $out"
[ "$(echo "$out" | grep -c '^refused True$')" = "7" ] && ! echo "$out" | contains -E "ACCEPTED|ADOPTED" &&
	pass "anything else is refused by the config and by adopt, saying what to set" || fail "bad names: $out"

# A board directory with no `name` falls back to the directory's own name,
# which must then pass the same check rather than slip through unvalidated.
mkdir -p "$PULLMAN_TEST_HOME/Mixed.Case"
out=$(PYTHONPATH="$BOARD" python3 -c "
import pathlib, config
try:
    config.parse(b'repo_root = \".\"', pathlib.Path('$PULLMAN_TEST_HOME/Mixed.Case/board.toml'), pathlib.Path('/tmp'))
    print('ACCEPTED')
except config.ConfigError as exc: print('refused', 'Mixed.Case' in str(exc))
" 2>&1)
[ "$out" = "refused True" ] &&
	pass "a default name taken from the directory is checked too" || fail "default name: $out"

echo "== two boards' names =="
# zmx lists every board's sessions, and each board ends what it reads as its
# own. One board's name can be another's plus a suffix (`a` and `a-pr`,
# `a-work`, `a-pr-1`), so a prefix alone would hand one board the other's
# sessions. Every name each board can build must parse on that board alone.
out=$(py "
def names(board):
    sessions.adopt(board)
    built = [sessions.session_name(n, k) for n in ('1', '5', '349')
             for k in ('main', 'review', 'converge', 'merge', 'fix')]
    built += [sessions.session_name(w, 'work') for w in ('abcd', 'a26aeb60a56e', 'main', 'review')]
    return built + [sessions.fixed_name(k) for k in sessions.FIXED]

def owned(board, candidates):
    sessions.adopt(board)
    return [n for n in candidates if sessions.parse_name(n)]

boards = ['a', 'a-pr', 'a-pr-1', 'a-pr-5', 'a-pr-1-review', 'a-pr-1-pr', 'a-work', 'a-work-abcd',
          'a-work-abcd-pr', 'a-ask', 'a-coordinator', 'a-dev', 'a-dev-red', 'a-dev-red-lead',
          'a-main', 'pr', 'work', 'rocket', 'patchly', 'patchly-pr', 'patchly-work']
built = {b: names(b) for b in boards}
print('own', [b for b in boards if owned(b, built[b]) != built[b]])
print('crossed', [(b, other, n) for b in boards for other in boards if other != b for n in owned(other, built[b])])
")
[ "$(echo "$out" | sed -n 1p)" = "own []" ] &&
	pass "every board reads back every name it builds" || fail "own names: $out"
[ "$(echo "$out" | sed -n 2p)" = "crossed []" ] &&
	pass "and none of another board's, even one whose name extends its own" || fail "crossed: $out"

# The cases that a prefix match, or a looser parse, used to let through.
out=$(py "
sessions.adopt('a')
for name in ['a-work-coordinator', 'a-pr-1-dev-red-lead', 'a-pr-1-pr-5', 'a-pr-1-work-abcd',
             'a-pr-pr-1', 'a-pr-1-main', 'a-pr-١', 'a-work-ab-cd', 'ab-pr-1', 'a-pr-1-ask']:
    print(name, sessions.parse_name(name))
try:
    sessions.session_name('coordinator', 'work'); print('ACCEPTED')
except sessions.SessionError: print('refused')
")
[ "$(echo "$out" | grep -c ' None$')" = "10" ] &&
	pass "another board's name, a kind that is not one, or a non-ASCII number parses as none of ours" ||
	fail "loose parse: $out"
[ "$(echo "$out" | tail -1)" = "refused" ] &&
	pass "and no work id may spell a fixed session of a board named <board>-work" || fail "work id: $out"

finish
