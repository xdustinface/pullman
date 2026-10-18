#!/usr/bin/env bash
# Guard what the board's native shell hands its server.
#
# A double-clicked .app gets launchd's PATH (/usr/bin:/bin:/usr/sbin:/sbin), and
# the board shells out to tmux, gh and just, none of which are on it. The board
# does not fail to start without them: it renders, refuses every session with
# "tmux is not installed", and reports a machine with nothing running on it. So
# the failure looks like a quiet machine rather than a broken app, which is why
# it stood for a day and why it is worth a guard rather than a comment.
#
# Two things are checked, neither of which needs a compile:
#
#   * the baked Info.plist keys agree — build.sh writes exactly the keys
#     BoardShell.swift reads, in both directions. This is the rename that would
#     silently reinstate the bug, since a key the app cannot find is not an
#     error, it is an inherited environment.
#   * the shell still sets the child's environment at all.
#
# Run standalone:
#
#   bash scripts/tests/board-app-path-test.sh
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"

SWIFT="scripts/board/shell/BoardShell.swift"
BUILD="scripts/board/shell/build.sh"

status=0
fail() {
	echo "board-app-path: $1" >&2
	status=1
}

# The Swift side declares its keys as `static let <name>Key = "PatchlyBoard..."`.
# Only the `Key`-suffixed ones are Info.plist keys; `windowAutosaveName` shares
# the prefix without being one, so the suffix is what selects them.
swift_keys="$(sed -n 's/.*static let [A-Za-z]*Key = "\(PatchlyBoard[A-Za-z]*\)".*/\1/p' "$SWIFT" | sort -u)"
# The build side writes them two ways: inline in the Info.plist heredoc, and
# through `plutil -replace` for values too punctuation-heavy to interpolate.
# Comment lines are stripped first, so a key commented out reads as absent rather
# than as baked — that being the cheapest shape this regression can take.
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

# The keys agreeing is not the same as the PATH reaching the child: the shell
# has to put it in the environment it spawns the board with.
grep -q 'process.environment = ' "$SWIFT" ||
	fail "$SWIFT no longer sets the board's environment, so it inherits launchd's PATH"

# The signature has to seal the whole bundle, so nothing may be written into the
# .app after `codesign` runs. A file added afterwards makes the signature fail to
# verify, and an app whose signature does not verify has no identity for macOS to
# match a permission grant against — so every read of Claude's transcripts asks
# again, and the board polls those every couple of seconds. The build stamp was
# written one line past the signing block and produced exactly that: a permission
# dialog every few seconds, saying nothing about why.
BUILD="scripts/board/shell/build.sh"
stamp_at=$(grep -n '>"\$stamp_file"' "$BUILD" | cut -d: -f1 | head -1 || true)
sign_at=$(grep -n 'codesign --force' "$BUILD" | cut -d: -f1 | head -1 || true)
if [ -z "$stamp_at" ] || [ -z "$sign_at" ]; then
	fail "the build no longer stamps or no longer signs, so this guard is reading the wrong file"
elif [ "$stamp_at" -gt "$sign_at" ]; then
	fail "the build stamp is written after signing, which breaks the seal and re-asks every permission"
fi

# And the build checks its own work, because the only symptom is a dialog.
grep -q 'codesign --verify --strict "$app"' "$BUILD" ||
	fail "the build never verifies the signature it just made, so a broken seal is silent"

if [ "$status" -eq 0 ]; then
	echo "board-app-path: shell bakes its env, and signs a bundle nothing is added to after ($(tr '\n' ' ' <<<"$swift_keys"))"
fi
exit "$status"
