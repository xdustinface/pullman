#!/usr/bin/env bash
# Guard that a pull request's added and removed line counts are drawn by one helper,
# coloured like GitHub's, on both the deck card and the pull-request view.
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

awk '/function prCard\(/,/^}/' "$PAGE_SRC" | contains -F 'diffStat(pr)' ||
  fail "the deck card does not draw the line counts through diffStat"

# A long base branch or author shortens, so the counts are never pushed out of the card.
grep -qF '.prcard .n > * { flex: none; }' "$PAGE_SRC" &&
  grep -F '.prcard .n > :is(.prauthor, .basechip)' "$PAGE_SRC" | contains -F 'min-width: 0; overflow: hidden; text-overflow: ellipsis' ||
  fail "a long name in a card's header does not shorten, so it pushes the line counts out of the card"

grep -qF 'id="pv-diff"' "$PAGE_SRC" ||
  fail "the pull-request view has no element for the line counts"

grep -qF 'el("pv-diff").innerHTML = pr && !finishedPull(pr) ? diffStat(pr)' "$PAGE_SRC" ||
  fail "the pull-request view never fills in its line counts, or keeps them on a closed one"

if have node "the line counts cannot be rendered"; then
  OUT=$(page_js - 2>&1 <<'JS'
console.log("big", diffStat({ additions: 66, deletions: 1272 }));
console.log("zero", diffStat({ additions: 0, deletions: 0 }));
console.log("missing", diffStat({}));
console.log("none", JSON.stringify(diffStat(null)));
console.log("cls", diffStat({ additions: 1, deletions: 2 }, "chip mono"));
JS
)
  printf '%s\n' "$OUT" | contains -xF 'big <span class="diffstat" title="66 lines added, 1,272 removed"><span class="add">+66</span> <span class="del">−1,272</span></span>' ||
    fail "a large count is not split into thousands, or the colours are lost: $OUT"
  printf '%s\n' "$OUT" | contains -F 'zero <span class="diffstat" title="0 lines added, 0 removed"><span class="add">+0</span> <span class="del">−0</span>' ||
    fail "an empty diff does not read +0 −0: $OUT"
  printf '%s\n' "$OUT" | contains -F 'missing <span class="diffstat" title="0 lines added, 0 removed">' ||
    fail "a pull request without counts prints something other than zero: $OUT"
  printf '%s\n' "$OUT" | contains -xF 'none ""' ||
    fail "an unread pull request still draws line counts: $OUT"
  printf '%s\n' "$OUT" | contains -F 'cls <span class="diffstat chip mono"' ||
    fail "the card's chip classes are not applied to the line counts: $OUT"
fi

[ "$FAILURES" -eq 0 ] && pass "line counts are drawn in green and red on the card and the view"
finish
