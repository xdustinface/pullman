#!/usr/bin/env bash
# Guard that no tracked file names the first downstream project, outside the
# few places that still need to until publication.
set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# Built from parts so this file is no match of its own.
WORD="patch""ly"

# Every entry goes before publication.
ALLOWED=(
    CLAUDE.md  # names the consumer
)

# `leaks <root> [allowed...]` prints each tracked file under <root> whose path or content holds the word.
leaks() {
    local root="$1"
    shift
    {
        git -C "$root" grep -il -e "$WORD" || true
        git -C "$root" ls-files | grep -i -e "$WORD" || true
    } | LC_ALL=C sort -u | grep -vxF -f <(printf '%s\n' "$@") || true
}

if ! git -C "$ROOT" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    skip "$ROOT is not a git checkout, so its tracked files cannot be listed"
    finish
fi

OUT=$(leaks "$ROOT" ${ALLOWED[@]+"${ALLOWED[@]}"})
[ -z "$OUT" ] && pass "no tracked file names the downstream project outside the allowlist" ||
    fail "tracked files name the downstream project: $(echo "$OUT" | tr '\n' ' ')"

REPO="$PULLMAN_TEST_HOME/names-repo"
mkdir -p "$REPO/tests" "$REPO/docs"
git -C "$REPO" init -q
echo "see Patch""ly" >"$REPO/docs/notes.md"
echo "x" >"$REPO/docs/${WORD}-notes.md"
echo "$WORD" >"$REPO/tests/allowed.sh"
echo "nothing" >"$REPO/README.md"
echo "$WORD" >"$REPO/untracked.md"
git -C "$REPO" add docs tests README.md
OUT=$(leaks "$REPO" tests/allowed.sh | tr '\n' ' ')
[ "$OUT" = "docs/notes.md docs/${WORD}-notes.md " ] &&
    pass "and the guard finds the word in any case, in a path too, skipping allowed and untracked files" ||
    fail "guard on a known-broken repo: $OUT"

finish
