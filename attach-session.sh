#!/usr/bin/env bash
# Attach a terminal window to one of the board's pull-request sessions.
#
# The board opens a terminal window by handing this script to the terminal
# emulator, rather than handing it a `tmux attach` directly. Two reasons, both
# learned the hard way:
#
# 1. A GUI-launched application does not inherit a login shell's PATH. On this
#    machine tmux lives in /opt/homebrew/bin, which is not on the minimal PATH
#    such an application gets, so `tmux attach` failed with "command not found",
#    the command exited, and the terminal closed the window it had just opened.
#    From the outside that is a window that flashes red and vanishes, which says
#    nothing about what went wrong. tmux is therefore located explicitly.
#
# 2. When the command a terminal was opened for exits, the terminal closes the
#    window. That is right for a finished session and useless for a failure, so
#    a failure holds the window open and says what happened instead.
set -uo pipefail

SOCKET="${PATCHLY_BOARD_SOCKET:-patchly-board}"
NAME="${1:-}"
# The caller knows where tmux is, because the board runs with a real PATH. It is
# passed in rather than searched for, and the search is only the fallback for
# somebody running this script by hand.
TMUX_BIN="${2:-}"

hold() {
	echo
	echo "$*"
	echo
	echo "This window stays open so the reason is readable. Press return to close it."
	read -r _ || true
	exit 1
}

[ -n "$NAME" ] || hold "usage: attach-session.sh <session-name> [tmux-path]"

if [ -z "$TMUX_BIN" ] || [ ! -x "$TMUX_BIN" ]; then
	TMUX_BIN=$(command -v tmux 2>/dev/null || true)
fi
for candidate in /opt/homebrew/bin/tmux /usr/local/bin/tmux /usr/bin/tmux; do
	[ -n "$TMUX_BIN" ] && [ -x "$TMUX_BIN" ] && break
	[ -x "$candidate" ] && TMUX_BIN="$candidate"
done
[ -n "$TMUX_BIN" ] && [ -x "$TMUX_BIN" ] || hold "tmux could not be found, so there is no session to attach to."

"$TMUX_BIN" -L "$SOCKET" has-session -t "$NAME" 2>/dev/null ||
	hold "There is no session called '$NAME' any more. It may have been reclaimed to keep the warm set bounded — open the pull request again to start a new one."

# `exec` so the window belongs to tmux rather than to this wrapper: a detached
# `tmux attach` should end the window, and a wrapper still sitting underneath it
# would leave the window open on a dead shell.
exec "$TMUX_BIN" -L "$SOCKET" attach -t "$NAME"
