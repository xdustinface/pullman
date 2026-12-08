#!/usr/bin/env bash
# Guard that docs/configuration.md has a heading for every top-level key the
# config parser reads, so a new section cannot ship undocumented.
set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

DOC="$ROOT/docs/configuration.md"
[[ -f $DOC ]] || { fail "$DOC is missing"; finish; }

# The keys the parser reads from the top-level table, plus every feature section.
# Recorded while a config is parsed, so it holds however the parser is split up.
keys=$(cd "$PULLMAN_TEST_HOME" && PYTHONPATH="$BOARD" python3 - <<'PY'
import pathlib
import tomllib

from pullman import config

read = set()


class Recording(dict):
    def get(self, key, default=None):
        read.add(key)
        return super().get(key, default)

    def __getitem__(self, key):
        read.add(key)
        return super().__getitem__(key)


loads = tomllib.loads
tomllib.loads = lambda text: Recording(loads(text))
config.parse(b'name = "rocket"\n', None, pathlib.Path.cwd())
print("\n".join(sorted(read | set(config.SECTIONS))))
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
