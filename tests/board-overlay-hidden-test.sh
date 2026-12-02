#!/usr/bin/env bash
# Guard that every full-cover board overlay can be hidden. A class rule with its
# own `display:` outranks the UA's `[hidden] { display: none }`, so each fixed,
# viewport-inset overlay needs a `[hidden]` override that turns it off.
set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

HTML="$PAGE_SRC"

[[ -f $HTML ]] || { fail "$HTML is missing"; finish; }

# Every `[hidden]` line that switches something off. Plain matching only, since
# BSD grep silently mismatches escaped bracket expressions.
hidden_rules=$(grep 'hidden]' "$HTML" | grep 'display: none' || true)

# Candidate overlays: a class rule fixed to the viewport with a display of its own.
while IFS= read -r line; do
  [[ $line == *"position: fixed"* ]] || continue
  [[ $line == *"inset: 0"* || $line == *"top: 0"* ]] || continue
  [[ $line == *"display:"* ]] || continue

  [[ $line == *"{"* ]] || continue
  # The rule's leading `.name`, taken by trimming rather than by a pattern.
  cls=${line%%\{*}
  cls=${cls%%[![:alnum:]._-]*}
  cls=${cls%%,*}
  [[ $cls == .?* ]] || continue

  if ! printf '%s' "$hidden_rules" | contains -F -- "${cls}[hidden]"; then
    fail "${cls} is a full-cover fixed overlay with its own display, but no ${cls}[hidden] rule turns it off. Without one it covers the whole board permanently and every control under it is dead. Add it to the shared [hidden] line in $HTML."
  fi
done < <(grep '^\.' "$HTML")

# Named, so a loop that finds nothing cannot pass silently.
for cls in .runner .palette .composedim; do
  grep -qF "$cls {" "$HTML" \
    || fail "$cls is gone from $HTML. If the overlay was renamed, rename it here too so it stays guarded."
done

[ "$FAILURES" -eq 0 ] && pass "every full-cover board overlay has a [hidden] override"
finish
