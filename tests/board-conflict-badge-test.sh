#!/usr/bin/env bash
# Guard that a branch which no longer merges into its base says so as a badge,
# on every surface that draws a pull request.
#
# It used to be the third word of a muted status line — "not gated · 158 behind
# dev · conflicts" — which is the smallest thing on the card saying the largest
# thing about it: until the conflict is resolved the gate result above it is
# answering a question about a tree that cannot land, and no button on the
# surface can move the work forward. The only place it changed anything visible
# was the Ready column, where a conflicting card is washed red, and a conflict
# that has not reached that column yet is exactly the one worth catching early.
#
# Three things are checked:
#
#   1. Both renderers — the deck card and the pull-request view — draw it, and
#      draw it through the one helper, so they cannot drift on wording or on
#      what counts as a conflict.
#   2. Neither status line still says the word. Saying it in both places makes
#      the badge read as a repeat of a detail rather than as the blocker.
#   3. The fixture honours the view hash, which is what makes the badge (and
#      every other thing layered above the deck) checkable in a screenshot at
#      all: `?fixture=1#pr=2844` has to open that pull request's own view.
#
# Run standalone, optionally against a known-broken copy of the page:
#
#   bash scripts/tests/board-conflict-badge-test.sh [path/to/index.html]
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
HTML="${1:-$ROOT/scripts/board/web/index.html}"

status=0
fail() {
  printf 'FAIL: %s\n' "$1" >&2
  status=1
}
pass() { printf '  ok  %s\n' "$1"; }

[[ -f $HTML ]] || { fail "$HTML is missing"; exit 1; }

grep -qF 'function conflictChip(pr)' "$HTML" ||
  fail "conflictChip is gone, so nothing draws a conflict as a badge"

# One helper, used by both. A second spelling is how the card and the view came
# to disagree about everything else they both show.
uses=$(grep -cF 'conflictChip(pr)' "$HTML" || true)
if [[ $uses -ge 3 ]]; then
  pass "the badge is drawn from one helper by both renderers"
else
  fail "conflictChip appears $uses times (its definition plus each renderer, so 3 or more) — a pull-request surface is not drawing it"
fi

# The card draws it in the number row, beside the base it conflicts with.
awk '/function prCard\(/,/^}/' "$HTML" | grep -qF 'conflictChip(pr)' ||
  fail "the deck card no longer badges a conflicting pull request"

# The view has somewhere to put it, and writes it on every poll rather than at
# build time: trunk moves underneath an open view, and a header built once would
# still claim the branch merges cleanly.
grep -qF 'id="pv-conflict"' "$HTML" ||
  fail "the pull-request view has no element for the conflict badge"

grep -qF 'el("pv-conflict").innerHTML' "$HTML" ||
  fail "the pull-request view never fills its conflict badge in, so it stays empty"

# And neither status line repeats the word.
if grep -qF '"conflicts" :' "$HTML"; then
  fail "a status line still spells out 'conflicts' beside the badge that says it"
else
  pass "the status lines leave the word to the badge"
fi

# The UNKNOWN case is not a conflict and must keep its own words: "GitHub has
# not worked out whether this merges" is a different thing to say than "it does
# not".
grep -qF 'merge state computing' "$HTML" ||
  fail "an unresolved merge state no longer says so, so it now reads as mergeable"

# The fixture is the only way to look at any of this without a live board in
# exactly the right state.
awk '/^if \(FIXTURE\) \{/,/^\}/' "$HTML" | grep -qF 'poll().then(restoreView)' ||
  fail "the fixture ignores the view hash again, so no view above the deck can be screenshotted"

# Cards hold still while the pointer is over the deck. The deck re-sorts every
# two seconds on keys that move by themselves, so without this a card can slide
# out from under the pointer between deciding to click it and clicking.
grep -qF 'function stableOrder(column, list)' "$HTML" ||
  fail "nothing holds the card order, so the deck re-sorts under the pointer again"

grep -qF 'deck.addEventListener("pointerleave"' "$HTML" ||
  fail "the hold is never released, so the deck would freeze for good"

# `pointerout` fires while crossing between two cards inside the deck, which
# would release the hold mid-reach.
if awk '/function holdDeckWhileReading\(/,/^}/' "$HTML" | grep -qF 'pointerout'; then
  fail "the hold is released by pointerout, which fires between cards inside the deck"
fi

# `pointerleave` is the only release the deck itself can see, and it is missed
# whenever the pointer stops being why the cursor is there: a window switched
# away from, a session opened over the deck, a card re-rendered under the
# cursor. The hold then never lifts and the queue is frozen until something
# happens to fire a leave, which is why cards appeared to update only when a
# session was opened or closed.
for release in 'addEventListener("blur"' 'addEventListener("visibilitychange"'; do
  awk '/function holdDeckWhileReading\(/,/^}/' "$HTML" | grep -qF "$release" ||
    fail "a missed pointerleave freezes the deck for good: no $release release"
done

# And a floor under all of it, for a way out nobody has thought of yet.
awk '/function stableOrder\(/,/^}/' "$HTML" | grep -qF 'DECK_HOLD_MAX_MS' ||
  fail "the hold has no expiry, so one missed release freezes the order for good"

# The expiry measures from the last pointer activity, so entering the deck must
# stamp it — against the epoch every hold expires on the next sort instead.
awk '/function holdDeckWhileReading\(/,/^}/' "$HTML" |
  grep -qF 'DECK_HELD = true; DECK_HELD_AT = Date.now();' ||
  fail "entering the deck does not stamp the hold clock, so the hold expires at once"

# Both renderers name the skipped half, from one helper, so the two cannot
# drift into disagreeing about what a branch's gate did.
grep -qF 'function verdictWord(pr)' "$HTML" ||
  fail "nothing names the skipped gate half, so 'gate skipped' reads as a hole again"

if grep -qF 'VERDICT_WORD[pr.verdict] || pr.verdict, behind' "$HTML"; then
  fail "a renderer still words the verdict itself instead of going through verdictWord()"
fi

# Two unknown cards must not compare Infinity - Infinity, which is NaN and
# orders them arbitrarily — the churn this removes, for the newest cards.
awk '/function stableOrder\(/,/^}/' "$HTML" | grep -qF 'remembered.length + i' ||
  fail "a new card has no finite rank, so two of them sort arbitrarily"

if [[ $status -eq 0 ]]; then
  echo "OK: a conflicting pull request is badged wherever it is drawn"
fi
exit "$status"
