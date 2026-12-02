#!/usr/bin/env bash
# How the board names its sessions (scripts/board/sessions.py).
#
# A session name reaches a zmx argument and is the only key from a card to its
# session, so every name the board builds must parse back to the same name, and
# nothing else may parse as one of ours. Needs nothing installed.
set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
BOARD="$ROOT/scripts/board"
FAILED=0

pass() { printf '  ok  %s\n' "$1"; }
fail() {
	printf '  NOT OK  %s\n' "$1"
	FAILED=$((FAILED + 1))
}

# Every case drives the module the way the board does, through python.
py() { PYTHONPATH="$BOARD" python3 -c "$1" 2>&1; }

echo "== names =="
out=$(py "
import sessions
print(sessions.session_name(3049))
print(sessions.session_name(3049, 'review'))
print(sessions.parse_name('patchly-pr-3049'))
print(sessions.parse_name('patchly-pr-3049-review'))
print(sessions.parse_name('some-unrelated-session'))
")
[ "$(echo "$out" | sed -n 1p)" = "patchly-pr-3049" ] &&
	pass "a main session is named for its PR" || fail "main name wrong: $out"
[ "$(echo "$out" | sed -n 2p)" = "patchly-pr-3049-review" ] &&
	pass "a review session carries its kind" || fail "review name wrong: $out"
[ "$(echo "$out" | sed -n 3p)" = "('3049', 'main')" ] &&
	pass "a main name parses back" || fail "main parse wrong: $out"
[ "$(echo "$out" | sed -n 4p)" = "('3049', 'review')" ] &&
	pass "a review name parses back" || fail "review parse wrong: $out"
[ "$(echo "$out" | sed -n 5p)" = "None" ] &&
	pass "someone else's session is not ours to touch" || fail "foreign parse wrong: $out"

# The two namespaces must not be able to name each other's sessions. A name
# that parses is one that spells itself again, and `patchly-pr-<n>-work` broke
# that: it parsed, and rebuilding it produced `patchly-work-<n>` — a different
# session, in the other namespace. `_wanted_session` rebuilds every name it is
# handed, so that is a request for one session served from another.
out=$(py "
import sessions
print(sessions.parse_name('patchly-pr-3343-work'))
print(sessions.session_name('a26aeb60a56e', 'work'))
print(sessions.parse_name('patchly-work-a26aeb60a56e'))
crossed = []
for name in ['patchly-pr-3049', 'patchly-pr-3049-review', 'patchly-work-a26aeb60a56e',
             'patchly-ask', 'patchly-dev-red-lead']:
    pr, kind = sessions.parse_name(name)
    if sessions.session_name(pr, kind) != name:
        crossed.append(name)
print('crossed', crossed)
")
[ "$(echo "$out" | sed -n 1p)" = "None" ] &&
	pass "a PR session cannot claim the work kind, which is the other namespace" ||
	fail "pr-work parse wrong: $out"
[ "$(echo "$out" | sed -n 2p)" = "patchly-work-a26aeb60a56e" ] &&
	pass "and a real work session is still named for its todo" || fail "work name wrong: $out"
[ "$(echo "$out" | sed -n 3p)" = "('a26aeb60a56e', 'work')" ] &&
	pass "and parses back" || fail "work parse wrong: $out"
[ "$(echo "$out" | sed -n 4p)" = "crossed []" ] &&
	pass "every name the board owns spells itself again" || fail "round trip broken: $out"

# The board's own sessions, keyed by no card: one fixed name each, and no pull
# request can borrow their kind to reach one.
out=$(py "
import sessions
print(sessions.session_name(sessions.ASK_ID, sessions.ASK_KIND))
print(sessions.parse_name('patchly-ask'))
print(sessions.parse_name('patchly-pr-7-ask'), sessions.parse_name('patchly-pr-7-devred'))
try:
    sessions.session_name('7', sessions.ASK_KIND); print('ACCEPTED')
except sessions.SessionError: print('refused')
")
[ "$(echo "$out" | sed -n 1p)" = "patchly-ask" ] &&
	pass "the ask session has one fixed name" || fail "ask name wrong: $out"
[ "$(echo "$out" | sed -n 2p)" = "('ask', 'ask')" ] &&
	pass "which parses back as the board's own, so its terminal can be opened" || fail "ask parse wrong: $out"
[ "$(echo "$out" | sed -n 3p)" = "None None" ] &&
	pass "a PR session cannot claim a fixed session's kind" || fail "pr-fixed parse wrong: $out"
[ "$(echo "$out" | sed -n 4p)" = "refused" ] &&
	pass "and nothing but its own id names a fixed session" || fail "ask id accepted: $out"

out=$(py "
import sessions
for bad in ['not-a-number', '', '3049; rm -rf /']:
    try:
        sessions.session_name(bad); print('ACCEPTED', repr(bad))
    except sessions.SessionError: print('refused')
")
[ "$(echo "$out" | grep -c refused)" = "3" ] &&
	pass "a PR number that is not a number is refused before it reaches zmx" ||
	fail "bad PR accepted: $out"

if [ "$FAILED" -eq 0 ]; then
	echo "board-sessions: all checks passed"
else
	echo "board-sessions: $FAILED check(s) failed"
fi
exit "$((FAILED > 0))"
