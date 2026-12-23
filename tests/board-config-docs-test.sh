#!/usr/bin/env bash
# Guard that docs/configuration.md has a heading for every top-level key the
# config parser reads, so a new section cannot ship undocumented.
set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

DOC="$ROOT/docs/configuration.md"
[[ -f $DOC ]] || { fail "$DOC is missing"; finish; }

# The keys the parser reads from the top-level table, as `pullman doctor` knows them.
keys=$(cd "$PULLMAN_TEST_HOME" && PYTHONPATH="$BOARD" python3 - <<'PY'
import pathlib

from pullman import config

print("\n".join(sorted(config.known_keys({"name": "rocket"}, None, pathlib.Path.cwd())[()])))
PY
)

# Named, so a parser change that hides the keys from the scan cannot pass silently.
for known in name github pools providers claude; do
  printf '%s\n' "$keys" | contains -x "$known" \
    || fail "the scan of the config parser no longer finds '$known'. Update how this test reads the keys."
done

while IFS= read -r key; do
  [[ -n $key ]] || continue
  # A heading such as "## `name`", "## `[github]`" or "## `[[pools]]`".
  if grep -qE "^#+ \`(\[\[?)?${key}(\]\]?)?\`" "$DOC"; then
    pass "$key is documented"
  else
    fail "the config parser reads '$key', but docs/configuration.md has no heading for it. Add a section explaining it."
  fi
done <<<"$keys"

finish
