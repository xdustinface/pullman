#!/usr/bin/env bash
# Guard that `hidden` hides every element. A class rule with its own `display:`
# outranks the UA's `[hidden] { display: none }`, so without a rule that puts it
# back, a full-cover overlay covers the board for good and a hidden tab still shows.
set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

CSS="$PKG/web/board.css"

[[ -f $CSS ]] || { fail "$CSS is missing"; finish; }

grep -qxF '[hidden] { display: none !important; }' "$CSS" \
  || fail "$CSS has no '[hidden] { display: none !important; }' rule, so an element with a display of its own (an overlay, a tab, a button) stays on screen when the page hides it."

# Any other `display: ... !important` would beat the global rule on the element it styles.
others=$(grep 'display:[^;]*!important' "$CSS" | grep -vxF '[hidden] { display: none !important; }' || true)
[[ -z $others ]] || fail "these rules set display with !important, which beats [hidden] on the elements they style: $others"

[ "$FAILURES" -eq 0 ] && pass "every element the page hides stays hidden"
finish
