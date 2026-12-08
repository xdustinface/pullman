#!/usr/bin/env bash
# The tree hash (`tree_hash` in providers/worktrees.py) against stored reference
# digests, and against the shell implementation when the machine has one.
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

T="$PULLMAN_TEST_HOME/tree-hash"
mkdir -p "$T"

# The shell port lives in a Claude toolbox, which CI does not have.
SHELL_LIB="$_PULLMAN_REAL_HOME/.claude/scripts/lib/tree-hash.sh"

# Fixed dates and identity make every commit, and so every digest, the same on any machine.
export GIT_AUTHOR_DATE="2026-01-01T00:00:00Z" GIT_COMMITTER_DATE="2026-01-01T00:00:00Z"

BASE="$T/base"
mkdir -p "$BASE/dir"
git -C "$BASE" init -q
printf 'one\n' >"$BASE/a.txt"
printf 'two\n' >"$BASE/dir/b.txt"
printf 'move me\n' >"$BASE/old.txt"
printf 'delete me\n' >"$BASE/gone.txt"
printf 'build/\n' >"$BASE/.gitignore"
ln -s a.txt "$BASE/link"
git -C "$BASE" add -A
git -C "$BASE" commit -qm base

# The digest each scenario must hash to. Changing one breaks every reader that
# compares a stored hash with a fresh one, such as a gate artifact or a run record.
expected() {
    case "$1" in
    clean | ignored) echo b49d016dc4f6d2112be9a0b82712ce3c1077fe4bb0870bf6570c1d0bcd70579b ;;
    modified) echo 990a5994372b2579b825fe78c11db0b9fe997c13258d065cc9c46c1c1f29889e ;;
    staged-and-modified) echo 10f1344db049ccaa12c4bc3a4719fe8fb53e557d9ee515e899c51c848048b0e1 ;;
    untracked) echo ed9dcaea838cd7974415c63618ef44699c0244f29f49a97bff1073420798f881 ;;
    renamed) echo 7735c8bd23fec89aa2f4b0cfcc1614312e127a5a1302f82ebc18b9a4f289f2b5 ;;
    deleted) echo 4d2929fb59ea5c2c43e7830119ba571496acfdec4bbe744d12683df17d1b8255 ;;
    symlinks) echo 2051985354d001994e12c40347151de346b048e33540f29faed17c0f06eef77f ;;
    esac
}

# Makes the scenario's worktree at $T/<name> from a fresh clone of the base.
scenario() {
    local dir="$T/$1"
    git clone -q "$BASE" "$dir"
    case "$1" in
    ignored) mkdir -p "$dir/build" && printf 'output\n' >"$dir/build/out.o" ;;
    modified) printf 'changed\n' >>"$dir/a.txt" ;;
    staged-and-modified)
        printf 'staged\n' >>"$dir/a.txt"
        git -C "$dir" add a.txt
        printf 'unstaged\n' >>"$dir/a.txt"
        ;;
    untracked)
        mkdir -p "$dir/new/deep"
        printf 'new\n' >"$dir/new/deep/c.txt"
        printf 'spaced\n' >"$dir/with space.txt"
        ;;
    renamed) git -C "$dir" mv old.txt moved.txt ;;
    deleted) rm "$dir/gone.txt" ;;
    symlinks)
        ln -sf dir/b.txt "$dir/link"
        ln -s dir/b.txt "$dir/newlink"
        ln -s missing "$dir/broken"
        ;;
    esac
}

py_hash() {
    PYTHONPATH="$BOARD" python3 -c '
import sys
from pullman.providers.worktrees import tree_hash
print(tree_hash(sys.argv[1]))' "$1"
}

section "reference digests"
for name in clean ignored modified staged-and-modified untracked renamed deleted symlinks; do
    scenario "$name"
    got=$(py_hash "$T/$name")
    want=$(expected "$name")
    [ "$got" = "$want" ] && pass "$name hashes to its reference digest" ||
        fail "$name hashed to $got, not $want"
done

section "the clean shortcut"
head=$(git -C "$T/clean" rev-parse HEAD)
short=$(PYTHONPATH="$BOARD" python3 -c '
import sys
from pullman.providers.worktrees import clean_tree_hash
print(clean_tree_hash(sys.argv[1]))' "$head")
[ "$(py_hash "$T/clean")" = "$short" ] && pass "a clean tree hashes to clean_tree_hash(HEAD)" ||
    fail "a clean tree's hash differs from clean_tree_hash(HEAD)"

section "a directory git cannot read"
mkdir -p "$T/not-a-repo"
[ "$(py_hash "$T/not-a-repo")" = None ] && pass "a directory outside any repo has no hash" ||
    fail "a directory outside any repo was hashed"

section "the shell implementation"
if [ -f "$SHELL_LIB" ]; then
    for name in clean ignored modified staged-and-modified untracked renamed deleted symlinks; do
        # shellcheck source=/dev/null
        got=$(source "$SHELL_LIB" && tree_hash "$T/$name")
        [ "$got" = "$(py_hash "$T/$name")" ] && pass "the shell hashes $name the same" ||
            fail "the shell hashed $name to $got, Python to $(py_hash "$T/$name")"
    done
else
    echo "  --  no shell tree-hash.sh at $SHELL_LIB, so only the reference digests were checked"
fi

finish
