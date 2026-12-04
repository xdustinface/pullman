#!/usr/bin/env bash
# A stable local identity to sign the board with, created once and reused.
#
# The board was ad-hoc signed (`codesign --sign -`), which has no identity at
# all: the signature is just a hash of the bits, so every rebuild produces a
# different one. macOS records a permission grant against the signature, so each
# rebuild made the app a stranger again and every prompt came back — including
# the App Data one it genuinely needs, since the board reads Claude's own
# transcripts to decide whether a session can be resumed rather than restarted.
#
# So: a self-signed code-signing certificate, in a keychain of its own.
#
# Its own keychain rather than the login one for two reasons. It never asks for
# the login password, which a script has no business wanting, and it can set its
# own partition list — without that, `codesign` raises a keychain prompt of its
# own on every build, which trades one dialog for another.
#
# The key signs a developer tool on this machine and nothing else. It is not a
# distribution identity, it grants no trust to anybody, and a machine that has
# lost it simply makes another.
set -uo pipefail

BOARD_SIGN_NAME="Patchly Board (local)"
BOARD_SIGN_KEYCHAIN="$HOME/Library/Keychains/patchly-board.keychain-db"
# Beside the board's other state, 0600. It protects a local signing key whose
# only power is signing this app, so it is kept where the board keeps things
# rather than being asked for.
BOARD_SIGN_PASS_FILE="${XDG_STATE_HOME:-$HOME/.local/state}/pullman/board-signing.pass"
# Compatibility: the password an existing keychain was made with. Goes before publication.
_board_sign_old_pass="${XDG_STATE_HOME:-$HOME/.local/state}/ops-board/board-signing.pass"
if [ ! -s "$BOARD_SIGN_PASS_FILE" ] && [ -s "$_board_sign_old_pass" ]; then
	BOARD_SIGN_PASS_FILE="$_board_sign_old_pass"
fi

# Print the identity to sign with, creating it if this machine has none.
#
# Every failure returns non-zero and explains itself; the caller falls back to
# ad-hoc signing, because a board that will not build is far worse than a board
# that prompts.
board_signing_identity() {
	local pass
	if ! pass=$(_board_signing_password); then
		return 1
	fi

	if security find-certificate -c "$BOARD_SIGN_NAME" "$BOARD_SIGN_KEYCHAIN" >/dev/null 2>&1; then
		security unlock-keychain -p "$pass" "$BOARD_SIGN_KEYCHAIN" >/dev/null 2>&1 || return 1
		# Re-asserted every time: the search list is machine state and something
		# else rewriting it would silently take the identity away again.
		_board_signing_on_search_list
		printf '%s\n' "$BOARD_SIGN_NAME"
		return 0
	fi

	_board_signing_create "$pass" || return 1
	printf '%s\n' "$BOARD_SIGN_NAME"
}

_board_signing_password() {
	if [ -s "$BOARD_SIGN_PASS_FILE" ]; then
		cat "$BOARD_SIGN_PASS_FILE"
		return 0
	fi
	mkdir -p "$(dirname "$BOARD_SIGN_PASS_FILE")" 2>/dev/null || return 1
	# Generated rather than fixed, so nothing in the repository is a password
	# and two machines never share one.
	#
	# One command rather than `tr </dev/urandom | head -c`: under `pipefail`
	# that pipeline reports failure, because `head` leaving after its 32 bytes
	# closes the pipe and `tr` dies of SIGPIPE. It produced an empty password and
	# returned early, and every step afterwards then failed against a keychain
	# whose password was the empty string.
	local generated
	generated=$(openssl rand -hex 32) || return 1
	[ -n "$generated" ] || return 1
	(
		umask 077
		printf '%s' "$generated" >"$BOARD_SIGN_PASS_FILE"
	) || return 1
	printf '%s' "$generated"
}

_board_signing_create() {
	local pass="$1" work rc
	work=$(mktemp -d) || exit 1
	# The steps run in a subshell so the directory can be removed on every path
	# without a `trap ... RETURN`, which fires again when the *calling* function
	# returns — by which point `work` is out of scope and, under `set -u`, the
	# cleanup itself is the error.
	(

	# `codeSigning` is what makes it usable by `codesign` at all, and the basic
	# constraint keeps it a leaf: a certificate that could sign others would be
	# a small certificate authority sitting in a developer's keychain.
	openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
		-keyout "$work/key.pem" -out "$work/cert.pem" \
		-subj "/CN=$BOARD_SIGN_NAME" \
		-addext "keyUsage=critical,digitalSignature" \
		-addext "extendedKeyUsage=critical,codeSigning" \
		-addext "basicConstraints=critical,CA:false" \
		>/dev/null 2>&1 || exit 1

	# The algorithms are named rather than left to openssl. OpenSSL 3 defaults to
	# AES-256 with a SHA-256 MAC, which Apple's Security framework cannot read at
	# all: the import fails with "MAC verification failed (wrong password?)",
	# which sends anybody debugging it after the password instead.
	openssl pkcs12 -export -out "$work/identity.p12" \
		-inkey "$work/key.pem" -in "$work/cert.pem" \
		-name "$BOARD_SIGN_NAME" -passout "pass:$pass" \
		-certpbe PBE-SHA1-3DES -keypbe PBE-SHA1-3DES -macalg SHA1 \
		>/dev/null 2>&1 || exit 1

	if [ ! -f "$BOARD_SIGN_KEYCHAIN" ]; then
		security create-keychain -p "$pass" "$BOARD_SIGN_KEYCHAIN" >/dev/null 2>&1 || exit 1
		# No auto-lock: a keychain that relocks on a timer would start prompting
		# again halfway through a day's builds, which is the whole complaint.
		security set-keychain-settings "$BOARD_SIGN_KEYCHAIN" >/dev/null 2>&1 || true
	fi
	security unlock-keychain -p "$pass" "$BOARD_SIGN_KEYCHAIN" >/dev/null 2>&1 || exit 1

	# `-T /usr/bin/codesign` names the one tool allowed to use the key.
	security import "$work/identity.p12" -k "$BOARD_SIGN_KEYCHAIN" \
		-P "$pass" -T /usr/bin/codesign >/dev/null 2>&1 || exit 1

	# Without this, macOS asks for permission the first time codesign touches the
	# key — and asks again after every change to the keychain. It is the step
	# that makes the whole thing quiet, and it needs the keychain's own password,
	# which is why this keychain exists rather than the login one.
	security set-key-partition-list -S apple-tool:,apple: -s -k "$pass" \
		"$BOARD_SIGN_KEYCHAIN" >/dev/null 2>&1 || exit 1

	# `codesign` refuses an identity it does not consider valid, and a
	# self-signed certificate is not valid for code signing until it is trusted
	# for it. This is the one step that cannot be done quietly: writing a trust
	# setting is an authenticated action, so macOS asks once, here, rather than
	# on every build afterwards.
	security add-trusted-cert -r trustRoot -p codeSign \
		-k "$BOARD_SIGN_KEYCHAIN" "$work/cert.pem" >/dev/null 2>&1 || exit 1

	_board_signing_on_search_list
	)
	rc=$?
	rm -rf "$work"
	return "$rc"
}

# Put the keychain on the user's search list, keeping everything already there.
#
# `codesign` resolves an identity through the search list and nothing else:
# passing `--keychain` does not help, and the failure is the unhelpful "no
# identity found" even with the identity present, valid and trusted. Rewriting
# the list is why the existing entries are read first — `list-keychains -s`
# replaces it outright, so a naive call would drop the login keychain and take
# every other credential on the machine out of reach.
_board_signing_on_search_list() {
	local current
	current=$(security list-keychains -d user | sed 's/^[[:space:]]*"//;s/"$//') || return 1
	case "$current" in
	*"$BOARD_SIGN_KEYCHAIN"*) return 0 ;;
	esac
	# shellcheck disable=SC2086 - each path is its own argument, deliberately
	security list-keychains -d user -s $current "$BOARD_SIGN_KEYCHAIN" >/dev/null 2>&1
}
