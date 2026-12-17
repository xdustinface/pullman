#!/usr/bin/env bash
# `scripts/check-changelog.sh`: only a release branch may edit CHANGELOG.md.
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

R="$PULLMAN_TEST_HOME/changelog-guard"
git init -q -b main "$R"
printf 'old\n' >"$R/CHANGELOG.md"
git -C "$R" add -A
git -C "$R" commit -qm one
git -C "$R" update-ref refs/remotes/origin/main HEAD

# Commits a change to <file> on a new <branch> off main, then checks the guard exits <want>.
check() {
    local branch="$1" file="$2" want="$3" rc=0
    git -C "$R" switch -q -c "$branch" main
    printf '%s\n' "$branch" >>"$R/$file"
    git -C "$R" add -A
    git -C "$R" commit -qm change
    OUT=$(cd "$R" && bash "$SCRIPTS/check-changelog.sh" 2>&1) || rc=$?
    if [ "$rc" = "$want" ]; then pass "$branch editing $file exits $want"; else fail "$branch editing $file exited $rc, not $want: $OUT"; fi
}

section "who may edit the changelog"
check feat/other a.txt 0
check chore/release-0.1.0 CHANGELOG.md 0
check feat/entry CHANGELOG.md 1
if contains "## Changelog" <<<"$OUT"; then pass "the refusal says where the entry goes"; else fail "the refusal does not say where the entry goes: $OUT"; fi

section "a changelog edit that came from main"
git -C "$R" switch -q feat/other
git -C "$R" update-ref refs/remotes/origin/main chore/release-0.1.0
if OUT=$(cd "$R" && bash "$SCRIPTS/check-changelog.sh" 2>&1); then pass "a branch behind a release is not blamed for it"; else fail "a branch behind a release is blamed for it: $OUT"; fi

finish
