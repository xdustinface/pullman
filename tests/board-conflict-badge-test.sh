#!/usr/bin/env bash
# Guard that a branch which no longer merges into its base says so as a badge,
# drawn by one helper on both the deck card and the pull-request view. Also
# covers the deck's order hold. Takes an optional path to a copy of the page.
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

HTML="${1:-$PAGE_SRC}"

[[ -f $HTML ]] || { fail "$HTML is missing"; finish; }

grep -qF 'function conflictChip(pr)' "$HTML" ||
  fail "conflictChip is gone, so nothing draws a conflict as a badge"

uses=$(grep -cF 'conflictChip(pr)' "$HTML" || true)
if [[ $uses -ge 3 ]]; then
  pass "the badge is drawn from one helper by both renderers"
else
  fail "conflictChip appears $uses times (its definition plus each renderer, so 3 or more) — a pull-request surface is not drawing it"
fi

awk '/function prCard\(/,/^}/' "$HTML" | contains -F 'conflictChip(pr)' ||
  fail "the deck card does not badge a conflicting pull request"

# The view refills the badge on every poll, since the trunk moves under an open view.
grep -qF 'id="pv-conflict"' "$HTML" ||
  fail "the pull-request view has no element for the conflict badge"

grep -qF 'el("pv-conflict").innerHTML' "$HTML" ||
  fail "the pull-request view never fills its conflict badge in, so it stays empty"

if grep -qF '"conflicts" :' "$HTML"; then
  fail "a status line still spells out 'conflicts' beside the badge that says it"
else
  pass "the status lines leave the word to the badge"
fi

# An unknown merge state is not a conflict and keeps its own words.
grep -qF 'merge state computing' "$HTML" ||
  fail "an unresolved merge state does not say so, so it reads as mergeable"

# The fixture honours the view hash, so a view above the deck can be screenshotted.
{ awk '/^if \(FIXTURE\) \{/,/^\}/' "$HTML" | contains -F 'then(bootViews)' &&
  awk '/^function bootViews\(\) \{/,/^\}/' "$HTML" | contains -F 'restoreView()'; } ||
  fail "the fixture ignores the view hash, so no view above the deck can be screenshotted"
# A reload restores the view once the board has said which sessions open in the agent view,
# or an agent session opens a terminal only to swap it out. A workflow handed over from the
# page before counts as said.
{ [ "$(grep -cF 'poll().then(() => FIRST_WORKFLOW).then(bootViews)' "$PKG/web/js/boot.js")" = 1 ] &&
  grep -qF 'if (handed) bootViews(); else first.then(() => FIRST_WORKFLOW).then(bootViews);' "$PKG/web/js/boot.js" &&
  awk '/^function takeHandoff\(\) \{/,/^\}/' "$PKG/web/js/sysbar.js" | contains -F 'firstWorkflowDone()'; } ||
  fail "a reload restores the view before the board names the agent view's sessions"

# Cards hold still while the pointer is over the deck, so none slides away before a click.
grep -qF 'function stableOrder(column, list)' "$HTML" ||
  fail "nothing holds the card order, so the deck re-sorts under the pointer"

grep -qF 'deck.addEventListener("pointerleave"' "$HTML" ||
  fail "the hold is never released, so the deck would freeze for good"

if awk '/function holdDeckWhileReading\(/,/^}/' "$HTML" | contains -F 'pointerout'; then
  fail "the hold is released by pointerout, which fires between cards inside the deck"
fi

# `pointerleave` is missed when the window loses focus or is hidden, so those release it too.
for release in 'addEventListener("blur"' 'addEventListener("visibilitychange"'; do
  awk '/function holdDeckWhileReading\(/,/^}/' "$HTML" | contains -F "$release" ||
    fail "a missed pointerleave freezes the deck for good: no $release release"
done

awk '/function stableOrder\(/,/^}/' "$HTML" | contains -F 'DECK_HOLD_MAX_MS' ||
  fail "the hold has no expiry, so one missed release freezes the order for good"

# The expiry measures from the last pointer activity, so entering the deck stamps it.
awk '/function holdDeckWhileReading\(/,/^}/' "$HTML" |
  grep -qF 'DECK_HELD = true; DECK_HELD_AT = Date.now();' ||
  fail "entering the deck does not stamp the hold clock, so the hold expires at once"

# Both renderers name a skipped gate half through one helper.
grep -qF 'function verdictWord(pr)' "$HTML" ||
  fail "nothing names the skipped gate half, so 'gate skipped' reads as a hole"

if grep -qF 'VERDICT_WORD[pr.verdict] || pr.verdict, behind' "$HTML"; then
  fail "a renderer still words the verdict itself instead of going through verdictWord()"
fi

# New cards get a finite rank, since Infinity - Infinity is NaN.
awk '/function stableOrder\(/,/^}/' "$HTML" | contains -F 'remembered.length + i' ||
  fail "a new card has no finite rank, so two of them sort arbitrarily"

[ "$FAILURES" -eq 0 ] && pass "a conflicting pull request is badged wherever it is drawn"
finish
