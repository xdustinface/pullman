#!/usr/bin/env bash
# Guard what the board's native shell hands its server. A double-clicked .app
# gets launchd's bare PATH, so build.sh bakes the keys BoardShell.swift reads,
# and the shell sets the child's environment from them. Needs no compile.
set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

SWIFT="$PKG/shell/BoardShell.swift"
BUILD="$PKG/shell/build.sh"

# Only the `Key`-suffixed constants are Info.plist keys.
swift_keys="$(sed -n 's/.*static let [A-Za-z]*Key = "\(Pullman[A-Za-z]*\)".*/\1/p' "$SWIFT" | sort -u)"
# The build writes them in the Info.plist heredoc or with `plutil -replace`.
# Comment lines are stripped, so a commented-out key reads as absent.
build_body="$(grep -v '^[[:space:]]*#' "$BUILD")"
build_keys="$(
	{
		sed -n 's/.*<key>\(Pullman[A-Za-z]*\)<\/key>.*/\1/p' <<<"$build_body"
		sed -n 's/.*plutil -replace \(Pullman[A-Za-z]*\) .*/\1/p' <<<"$build_body"
	} | sort -u
)"

if [ -z "$swift_keys" ]; then
	fail "$SWIFT declares no Pullman Info.plist keys, which cannot be right"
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
BUILD="$PKG/shell/build.sh"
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

section "the Tauri shell bakes the same values at compile time"

RUST="$PKG/shell/tauri/src/main.rs"
TAURI_BUILD="$PKG/shell/tauri/build.sh"
rust_keys="$(sed -n 's/.*option_env!("\(PULLMAN_SHELL_[A-Z_]*\)").*/\1/p' "$RUST" | sort -u)"
tauri_keys="$(grep -v '^[[:space:]]*#' "$TAURI_BUILD" | sed -n 's/^ *\(PULLMAN_SHELL_[A-Z_]*\)=.*/\1/p' | sort -u)"
if [ -z "$rust_keys" ]; then
	fail "$RUST reads no baked values, which cannot be right"
elif [ "$rust_keys" = "$tauri_keys" ]; then
	pass "every value the Tauri shell reads is baked, and nothing else ($(tr '\n' ' ' <<<"$rust_keys"))"
else
	fail "the Tauri shell reads [$(tr '\n' ' ' <<<"$rust_keys")] but the build bakes [$(tr '\n' ' ' <<<"$tauri_keys")]"
fi
grep -qF 'command.env("PATH", path)' "$RUST" ||
	fail "$RUST does not set the board's PATH, so it inherits launchd's"
# The stamp sits beside the app, so writing it can never break the seal.
grep -qF 'stamp_file="$out_dir/' "$TAURI_BUILD" ||
	fail "the Tauri build stamp is not kept beside the app"
grep -qF 'codesign --verify --strict "$app"' "$TAURI_BUILD" ||
	fail "the Tauri build never verifies the signature it made, so a broken seal is silent"
grep -qF 'board_signing_identity' "$TAURI_BUILD" ||
	fail "the Tauri build does not sign with the Swift shell's identity, so grants are lost"

section "each project gets its own app, named and rooted by its config"

WORK=$(mktemp -d "$TMPDIR/app.XXXXXX")
for project in rocket comet; do
	git init -q "$WORK/$project"
	printf 'name = "%s"\n' "$project" >"$WORK/$project/.pullman.toml"
	git -C "$WORK/$project" add -A
	git -C "$WORK/$project" commit -qm init
done
git -C "$WORK/rocket" worktree add -q "$WORK/rocket-wt" -b side
mkdir -p "$WORK/bare"

dry() { bash "$BUILD" --dry-run "$1" 2>&1; }
field() { sed -n "s/^$1: *//p"; }

rocket=$(dry "$WORK/rocket-wt")
comet=$(dry "$WORK/comet")
[ "$(field app <<<"$rocket")" = "$PKG/shell/build/Pullman · rocket.app" ] &&
	[ "$(field 'bundle id' <<<"$rocket")" = "dev.pullman.board.rocket" ] &&
	pass "the app and its bundle id carry the config's name" ||
	fail "rocket would build as: $rocket"
[ "$(field 'bundle id' <<<"$comet")" = "dev.pullman.board.comet" ] &&
	[ "$(field app <<<"$comet")" != "$(field app <<<"$rocket")" ] &&
	pass "a second project builds a second app beside the first" ||
	fail "comet would build as: $comet"
[ "$(field 'repo root' <<<"$rocket")" = "$(cd "$WORK/rocket" && pwd -P)" ] &&
	pass "built from a linked worktree, the app still runs in the main checkout" ||
	fail "the repo root baked from a worktree is $(field 'repo root' <<<"$rocket")"
[ "$(field pullman <<<"$rocket")" = "$ROOT" ] &&
	pass "the app runs the clone that built it" ||
	fail "the baked clone is $(field pullman <<<"$rocket")"
[ "$(PULLMAN_APP_BUNDLE_ID=gold.rocket.board dry "$WORK/rocket" | field 'bundle id')" = "gold.rocket.board" ] &&
	pass "a project can keep the bundle id its permissions were granted to" ||
	fail "PULLMAN_APP_BUNDLE_ID did not set the bundle id"
if out=$(PULLMAN_APP_BUNDLE_ID='gold rocket' dry "$WORK/rocket"); then
	fail "a bundle id with a space was accepted: $out"
else
	pass "a malformed bundle id is refused"
fi
tauri=$(bash "$TAURI_BUILD" --dry-run "$WORK/rocket-wt" 2>&1)
[ "$(grep -v '^app:' <<<"$tauri")" = "$(grep -v '^app:' <<<"$rocket")" ] &&
	pass "the Tauri shell builds the same app for the same project" ||
	fail "the Tauri shell would build: $tauri"
if out=$(dry "$WORK/bare"); then
	fail "a checkout with no config still built: $out"
else
	grep -q "no board config found" <<<"$out" &&
		pass "a checkout with no config is refused, naming what was tried" ||
		fail "a checkout with no config failed without saying why: $out"
fi
finish
