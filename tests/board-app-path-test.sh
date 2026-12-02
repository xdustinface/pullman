#!/usr/bin/env bash
# Guard what the board's native shell hands its server. A double-clicked .app
# gets launchd's bare PATH, so build.sh bakes the keys BoardShell.swift reads,
# and the shell sets the child's environment from them. Needs no compile.
set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

SWIFT="$BOARD/shell/BoardShell.swift"
BUILD="$BOARD/shell/build.sh"

# Only the `Key`-suffixed constants are Info.plist keys.
swift_keys="$(sed -n 's/.*static let [A-Za-z]*Key = "\(PatchlyBoard[A-Za-z]*\)".*/\1/p' "$SWIFT" | sort -u)"
# The build writes them in the Info.plist heredoc or with `plutil -replace`.
# Comment lines are stripped, so a commented-out key reads as absent.
build_body="$(grep -v '^[[:space:]]*#' "$BUILD")"
build_keys="$(
	{
		sed -n 's/.*<key>\(PatchlyBoard[A-Za-z]*\)<\/key>.*/\1/p' <<<"$build_body"
		sed -n 's/.*plutil -replace \(PatchlyBoard[A-Za-z]*\) .*/\1/p' <<<"$build_body"
	} | sort -u
)"

if [ -z "$swift_keys" ]; then
	fail "$SWIFT declares no PatchlyBoard Info.plist keys, which cannot be right"
fi

while IFS= read -r key; do
	[ -n "$key" ] || continue
	grep -qx "$key" <<<"$build_keys" || fail "$SWIFT reads $key, but $BUILD never bakes it"
done <<<"$swift_keys"

while IFS= read -r key; do
	[ -n "$key" ] || continue
	grep -qx "$key" <<<"$swift_keys" || fail "$BUILD bakes $key, but $SWIFT never reads it"
done <<<"$build_keys"

grep -q 'process.environment = ' "$SWIFT" ||
	fail "$SWIFT does not set the board's environment, so it inherits launchd's PATH"

# Nothing may be written into the .app after `codesign`. A broken seal leaves
# macOS no identity to match a permission grant to, so every read asks again.
BUILD="$BOARD/shell/build.sh"
stamp_at=$(grep -n '>"\$stamp_file"' "$BUILD" | cut -d: -f1 | head -1 || true)
sign_at=$(grep -n 'codesign --force' "$BUILD" | cut -d: -f1 | head -1 || true)
if [ -z "$stamp_at" ] || [ -z "$sign_at" ]; then
	fail "the build does not stamp or does not sign, so this guard is reading the wrong file"
elif [ "$stamp_at" -gt "$sign_at" ]; then
	fail "the build stamp is written after signing, which breaks the seal and re-asks every permission"
fi

grep -q 'codesign --verify --strict "$app"' "$BUILD" ||
	fail "the build never verifies the signature it just made, so a broken seal is silent"

[ "$FAILURES" -eq 0 ] && pass "shell bakes its env, and signs a bundle nothing is added to after ($(tr '\n' ' ' <<<"$swift_keys"))"
finish
