#!/usr/bin/env bash
# Attach a terminal window to one of the board's pull-request sessions.
#
# The board opens a terminal window by handing this script to the terminal
# emulator, rather than handing it a `zmx attach` directly. Two reasons, both
# learned the hard way:
#
# 1. A GUI-launched application does not inherit a login shell's PATH. On this
#    machine zmx lives in /opt/homebrew/bin, which is not on the minimal PATH
#    such an application gets, so a bare `zmx attach` fails with "command not
#    found", the command exits, and the terminal closes the window it had just
#    opened. From the outside that is a window that flashes red and vanishes,
#    which says nothing about what went wrong. zmx is therefore located
#    explicitly.
#
# 2. When the command a terminal was opened for exits, the terminal closes the
#    window. That is right for a finished session and useless for a failure, so
#    a failure holds the window open and says what happened instead.
set -uo pipefail

NAME="${1:-}"
# The caller knows where zmx is, because the board runs with a real PATH. It is
# passed in rather than searched for, and the search is only the fallback for
# somebody running this script by hand.
ZMX_BIN="${2:-}"

hold() {
	echo
	echo "$*"
	echo
	echo "This window stays open so the reason is readable. Press return to close it."
	read -r _ || true
	exit 1
}

[ -n "$NAME" ] || hold "usage: attach-session.sh <session-name> [zmx-path]"

if [ -z "$ZMX_BIN" ] || [ ! -x "$ZMX_BIN" ]; then
	ZMX_BIN=$(command -v zmx 2>/dev/null || true)
fi
for candidate in /opt/homebrew/bin/zmx /usr/local/bin/zmx /usr/bin/zmx; do
	[ -n "$ZMX_BIN" ] && [ -x "$ZMX_BIN" ] && break
	[ -x "$candidate" ] && ZMX_BIN="$candidate"
done
[ -n "$ZMX_BIN" ] && [ -x "$ZMX_BIN" ] || hold "zmx could not be found, so there is no session to attach to."

# Checked first because `zmx attach` creates a session that does not exist, and
# a bare shell under the board's name is not the session the reader asked for.
"$ZMX_BIN" list 2>/dev/null | tr '\t' '\n' | grep -qxF "name=$NAME" ||
	hold "There is no session called '$NAME' any more. Open the pull request again to start a new one."

# `exec` so the window belongs to zmx rather than to this wrapper: a detached
# `zmx attach` should end the window, and a wrapper still sitting underneath it
# would leave the window open on a dead shell.
exec "$ZMX_BIN" attach "$NAME"
