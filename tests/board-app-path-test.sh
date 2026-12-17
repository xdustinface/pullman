#!/usr/bin/env bash
# Guard what the board's native shell hands its server. A double-clicked .app
# gets launchd's bare PATH, so build.sh bakes the values main.rs reads at compile
# time, and the shell sets the child's environment from them. Needs no compile.
set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

RUST="$PKG/shell/tauri/src/main.rs"
BUILD="$PKG/shell/tauri/build.sh"
rust_keys="$(sed -n 's/.*option_env!("\(PULLMAN_SHELL_[A-Z_]*\)").*/\1/p' "$RUST" | sort -u)"
tauri_keys="$(grep -v '^[[:space:]]*#' "$BUILD" | sed -n 's/^ *\(PULLMAN_SHELL_[A-Z_]*\)=.*/\1/p' | sort -u)"
if [ -z "$rust_keys" ]; then
	fail "$RUST reads no baked values, which cannot be right"
elif [ "$rust_keys" = "$tauri_keys" ]; then
	pass "every value the shell reads is baked, and nothing else ($(tr '\n' ' ' <<<"$rust_keys"))"
else
	fail "the shell reads [$(tr '\n' ' ' <<<"$rust_keys")] but the build bakes [$(tr '\n' ' ' <<<"$tauri_keys")]"
fi
grep -qF 'command.env("PATH", path)' "$RUST" ||
	fail "$RUST does not set the board's PATH, so it inherits launchd's"
# The stamp sits beside the app, so writing it can never break the seal.
grep -qF 'stamp_file="$out_dir/' "$BUILD" ||
	fail "the build stamp is not kept beside the app, so writing it can break the seal"
grep -qF 'codesign --verify --strict "$app"' "$BUILD" ||
	fail "the build never verifies the signature it made, so a broken seal is silent"
grep -qF '"$lsregister" -f "$app"' "$BUILD" ||
	fail "the build never registers the new app with macOS, so the Dock keeps its old icon"
grep -qF 'board_signing_identity' "$BUILD" ||
	fail "the build does not sign with the stable local identity, so grants are lost"
grep -qF '"${PULLMAN_SIGN_NAME:-}" "${PULLMAN_SIGN_KEYCHAIN:-}" "${PULLMAN_SIGN_PASS_FILE:-}"' "$BUILD" ||
	fail "the build stamp ignores the signing identity, so changing it keeps the old app"

SIGN_VARS='source "$PKG/shell/signing.sh"; printf "%s|%s|%s\n" "$BOARD_SIGN_NAME" "$BOARD_SIGN_KEYCHAIN" "$BOARD_SIGN_PASS_FILE"'
OUT=$(env -u PULLMAN_SIGN_NAME -u PULLMAN_SIGN_KEYCHAIN -u PULLMAN_SIGN_PASS_FILE XDG_STATE_HOME=/xdg bash -c "$SIGN_VARS")
[ "$OUT" = "Pullman (local)|$HOME/Library/Keychains/pullman.keychain-db|/xdg/pullman/board-signing.pass" ] &&
	pass "the app signs as Pullman by default, its password beside the board's state" || fail "signing defaults: $OUT"
OUT=$(PULLMAN_SIGN_NAME="Old Board" PULLMAN_SIGN_KEYCHAIN=/k/old.keychain-db PULLMAN_SIGN_PASS_FILE=/p/old.pass bash -c "$SIGN_VARS")
[ "$OUT" = "Old Board|/k/old.keychain-db|/p/old.pass" ] &&
	pass "and an existing identity is kept through PULLMAN_SIGN_*, so macOS keeps the app's grants" ||
	fail "signing overrides: $OUT"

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
case "$(uname -s)" in
Darwin) rocket_app="$PKG/shell/tauri/build/Pullman · rocket.app" ;;
*) rocket_app="$PKG/shell/tauri/build/pullman-rocket.deb" ;;
esac
[ "$(field app <<<"$rocket")" = "$rocket_app" ] &&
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
host=$(dry --host)
case "$(uname -s)" in
Darwin) host_app="$PKG/shell/tauri/build/Pullman.app" ;;
*) host_app="$PKG/shell/tauri/build/pullman.deb" ;;
esac
[ "$(field app <<<"$host")" = "$host_app" ] &&
	[ "$(field 'bundle id' <<<"$host")" = "dev.pullman.host" ] &&
	[ "$(field 'repo root' <<<"$host")" = "every repo, through the host" ] &&
	pass "--host builds one app named Pullman for every repo, beside the projects' apps" ||
	fail "the host app would build as: $host"
if out=$(bash "$BUILD" --dry-run --host "$WORK/rocket" 2>&1); then
	fail "--host with a repo was accepted: $out"
else
	grep -q "takes no repo" <<<"$out" && pass "and --host takes no repo" || fail "--host with a repo: $out"
fi
if out=$(dry "$WORK/bare"); then
	fail "a checkout with no config still built: $out"
else
	grep -q "no board config found" <<<"$out" &&
		pass "a checkout with no config is refused, naming what was tried" ||
		fail "a checkout with no config failed without saying why: $out"
fi
finish
