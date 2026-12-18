#!/usr/bin/env bash
# On a trusted checkout, set LEAK_DENYLIST as in the leak-check workflow (one private term per line).
set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# Keep terms out of command arguments and matching paths out of the report.
terms="$PULLMAN_TEST_HOME/terms"
write_terms() {
    printf '%s\n' "$1" | tr -d '\r' | sed '/^[[:space:]]*$/d' >"$terms"
}

check_names() {
    local root="$1"
    git -C "$root" ls-files -z | tr '\0' '\n' >"$PULLMAN_TEST_HOME/paths" || return 2
    if grep -iF -f "$terms" "$PULLMAN_TEST_HOME/paths" >/dev/null; then
        echo "path"
    elif [ "$?" -ne 1 ]; then
        return 2
    fi
    if git -C "$root" grep -ilF -f "$terms" >/dev/null; then
        echo "content"
    elif [ "$?" -ne 1 ]; then
        return 2
    fi
}

REPO="$PULLMAN_TEST_HOME/names-repo"
mkdir -p "$REPO/docs"
git -C "$REPO" init -q
echo "see Demo.Client" >"$REPO/docs/notes.md"
echo "x" >"$REPO/docs/TEAM-notes.md"
echo "DemoXClient" >"$REPO/README.md"
echo "demo.client" >"$REPO/untracked.md"
git -C "$REPO" add docs README.md

write_terms $'team-notes\r\n   \n\ndemo.client\r'
OUT=$(check_names "$REPO")
[ "$OUT" = $'path\ncontent' ] && pass "the guard checks tracked names and contents in any case" ||
    fail "expected matches in both names and contents"
git -C "$REPO" rm -qf -r docs
OUT=$(check_names "$REPO")
[ -z "$OUT" ] && pass "the guard ignores blank terms and untracked files and matches literally" ||
    fail "unexpected match in a clean repo"

write_terms "${LEAK_DENYLIST:-}"
if [ -s "$terms" ]; then
    OUT=$(check_names "$ROOT")
    [ -z "$OUT" ] && pass "no tracked names or contents match the private list" ||
        fail "a tracked name or content matches the private list"
fi

finish
