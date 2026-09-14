#!/usr/bin/env bash
# Guard that every full-cover board overlay can actually be hidden.
#
# The UA stylesheet's `[hidden] { display: none }` is a bare attribute selector,
# so any class rule carrying its own `display:` outranks it. A `position: fixed;
# inset: 0` overlay written that way is painted over the whole board forever:
# the JS sets `hidden = true` and nothing moves, so Cancel, Save and Escape all
# look dead and every click lands on the dim instead of the deck. The board is
# unusable and the console is clean, which is the worst pairing to debug from.
#
# The file has carried a comment about this since the runner and the palette hit
# it. A comment did not survive the next overlay, so this is the guard: any rule
# that is `position: fixed` with a viewport inset AND its own `display:` must
# appear in a `[hidden]` override that turns it off.
#
# Run standalone:
#
#   bash scripts/tests/board-overlay-hidden-test.sh
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"

HTML="scripts/board/web/index.html"

status=0
fail() {
  printf 'FAIL: %s\n' "$1" >&2
  status=1
}

[[ -f $HTML ]] || { fail "$HTML is missing"; exit 1; }

# The selectors that switch an overlay off. Collected whole so a rule may be
# listed in any of several `[hidden]` lines, which is how the file already
# writes them (one shared line for the runner and the palette, another for the
# toast).
# Kept to plain fixed-string and simple-class matching on purpose: a script gets
# BSD grep, not whatever the interactive shell resolves, and a bracket
# expression carrying escaped brackets silently matches nothing under it.
hidden_rules=$(grep 'hidden]' "$HTML" | grep 'display: none' || true)

# Candidate overlays: a class rule that pins itself to the viewport and sets a
# display of its own. `inset: 0` is the form the file uses; the long-hand
# top/left pairing is matched too so a rewrite does not slip past.
while IFS= read -r line; do
  [[ $line == *"position: fixed"* ]] || continue
  [[ $line == *"inset: 0"* || $line == *"top: 0"* ]] || continue
  [[ $line == *"display:"* ]] || continue

  [[ $line == *"{"* ]] || continue
  # Leading `.name` of the rule, which is what a `[hidden]` override has to
  # name. Taken by trimming rather than by a pattern, for the grep reason above.
  cls=${line%%\{*}
  cls=${cls%%[![:alnum:]._-]*}
  cls=${cls%%,*}
  [[ $cls == .?* ]] || continue

  if ! printf '%s' "$hidden_rules" | grep -qF -- "${cls}[hidden]"; then
    fail "${cls} is a full-cover fixed overlay with its own display, but no ${cls}[hidden] rule turns it off. Without one it covers the whole board permanently and every control under it is dead. Add it to the shared [hidden] line in $HTML."
  fi
done < <(grep '^\.' "$HTML")

# The overlays that exist today, named so deleting one of their guards is a
# failure rather than a silent pass of a loop that found nothing.
for cls in .runner .palette .composedim; do
  grep -qF "$cls {" "$HTML" \
    || fail "$cls is gone from $HTML — if the overlay was renamed, rename it here too so it stays guarded."
done

if [[ $status -eq 0 ]]; then
  echo "OK: every full-cover board overlay has a [hidden] override"
fi
exit $status
