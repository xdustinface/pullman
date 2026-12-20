#!/usr/bin/env bash
# The app runner for Pullman's own repo: it runs a pull request on this repo's
# board by restarting the board in place on the pull request's code. The run
# stays live while the board runs that code, and stopping it puts the board back
# on the code it was launched with.
#
#   run-board.sh --platform <platform> (--pr <n> | --ref <ref>) [--device <id>]
#
# The board starts it from the main checkout with PULLMAN_RUN_DIR, PULLMAN_RUN_LANE,
# PULLMAN_RUN_HOME and PULLMAN_RUN_PYTHON set. CONTRIBUTING.md has the config.
set -uo pipefail

PLATFORM="" PR="" REF="" DEVICE=""
while [ $# -gt 0 ]; do
	case "$1" in
	--platform | --pr | --ref | --device)
		if [ $# -lt 2 ]; then
			echo "run-board: $1 needs a value" >&2
			exit 2
		fi
		case "$1" in
		--platform) PLATFORM=$2 ;;
		--pr) PR=$2 ;;
		--ref) REF=$2 ;;
		--device) DEVICE=$2 ;;
		esac
		shift 2
		;;
	*)
		echo "run-board: unknown argument $1" >&2
		exit 2
		;;
	esac
done
if [ -z "${PULLMAN_RUN_DIR:-}" ] || { [ -z "$PR" ] && [ -z "$REF" ]; }; then
	echo "run-board: the board starts this with PULLMAN_RUN_DIR set, and --pr or --ref" >&2
	exit 2
fi

LANE=${PULLMAN_RUN_LANE:-$PLATFORM}
RUN_DIR=$PULLMAN_RUN_DIR
PY=("${PULLMAN_RUN_PYTHON:-python3}" -I)
# The Pullman that asks the board to restart: the clone this runner belongs to.
CODE=$(cd "${PULLMAN_RUN_HOME:-$(dirname "$0")}/.." && pwd)
ROOT=$(cd "$(git rev-parse --show-toplevel)" && pwd -P) || exit 2
# The run's own checkout, at the pushed head. The pull request's worktree may be
# mid-edit, and the board would serve its half-written page.
TREE="$ROOT/.claude/worktrees/run-$LANE"
STARTED=$(date +%s)
SHA="" BRANCH=""

mkdir -p "$RUN_DIR"
: >"$RUN_DIR/run-$LANE.log"

status() {
	printf '%s\n' "$$" "$STARTED" "$PR" "$SHA" "$BRANCH" "$DEVICE" "$TREE" "" "$1" "$2" \
		>"$RUN_DIR/run-$LANE.tmp" && mv -f "$RUN_DIR/run-$LANE.tmp" "$RUN_DIR/run-$LANE"
}

history() {
	printf '%s|%s|%s|%s|%s\n' "$(date +%s)" "$PR" "$SHA" "$BRANCH" "$1" >>"$RUN_DIR/history-$LANE"
}

fail() {
	echo "run-board: $*"
	status failed "$*"
	history 0
	# A run this one replaced left the board on this checkout, which may now hold
	# another commit. No run is live to put it back, so this one does.
	if [ "$(board_home)" = "$TREE" ]; then
		echo "run-board: putting the board back on its launch code"
		"${PY[@]}" "$CODE" restart 2>&1
	fi
	exit 1
}

# Prints the folder of the Pullman code the board runs. Fails while no board serves.
board_home() {
	"${PY[@]}" "$CODE" locate --json 2>/dev/null |
		"${PY[@]}" -c 'import json, sys; print(json.load(sys.stdin).get("home", ""))' 2>/dev/null
}

# Prints the board's home, waiting out a restart that holds no lock for a moment.
# Fails once no board serves.
await_home() {
	for _ in 1 2 3 4 5 6 7 8 9 10; do
		board_home && return 0
		sleep 1
	done
	return 1
}

# Whether a new run has taken the lane. The board stops the old run before it
# starts a new one, and gives up waiting on it after 2s.
superseded() {
	for _ in $(seq 30); do
		owner=$(head -n 1 "$RUN_DIR/run-$LANE" 2>/dev/null) || owner=""
		[ -n "$owner" ] && [ "$owner" != "$$" ] && return 0
		sleep 0.1
	done
	return 1
}

stopped() {
	trap - TERM INT
	# The new run restarts the board on its own code and owns the status file.
	# Putting the board back here would cut off the request that starts it.
	superseded && exit 0
	# Decided by the board's home, not by this run's own progress: a run this one
	# replaced may have left the board on this checkout.
	home=$(await_home) || home=""
	if [ "$home" = "$TREE" ]; then
		echo "run-board: putting the board back on its launch code"
		"${PY[@]}" "$CODE" restart 2>&1
	fi
	status stopped "stopped from the board"
	exit 0
}
trap stopped TERM INT

if [ -n "$PR" ]; then
	status starting "fetching #$PR"
	src="refs/pull/$PR/head"
	BRANCH=$(gh pr view "$PR" --json headRefName --jq .headRefName 2>/dev/null) || BRANCH=""
else
	status starting "fetching $REF"
	src=$REF
	BRANCH=$REF
fi
# A ref of the run's own, since other sessions fetch in this checkout too.
ref="refs/pullman/run-$LANE"
if git fetch --quiet origin "+$src:$ref"; then
	SHA=$(git rev-parse "$ref^{commit}")
elif [ -n "$REF" ] && SHA=$(git rev-parse --verify --quiet "$REF^{commit}"); then
	echo "run-board: $REF is not on origin, so the local one runs"
else
	fail "$src could not be fetched from origin"
fi

status building "checking out ${SHA:0:12}"
if [ -f "$TREE/.git" ]; then
	git -C "$TREE" checkout --quiet --force --detach "$SHA" || fail "$TREE could not check out $SHA"
else
	git worktree prune
	git worktree add --quiet --force --detach "$TREE" "$SHA" || fail "$TREE could not be created"
fi

status installing "restarting the board on ${SHA:0:12}"
# A stop signals the whole group. The client ignores it, so `stopped` runs only
# once the restart has landed and can put the board back.
if ! said=$(trap '' TERM INT; "${PY[@]}" "$CODE" restart --from "$TREE" 2>&1); then
	echo "$said"
	fail "$(printf '%s\n' "$said" | tail -n 1 | sed 's/^pullman: //')"
fi
echo "$said"

status running "the board runs ${PR:+#$PR at }${SHA:0:12}"
history 1
echo "app-run: streaming"
echo "The board runs the code in $TREE. Stop this run to put it back on its launch code."

# Live while the board runs this code. It ends when the board stops or moves on.
while true; do
	sleep 5 &
	wait $!
	if ! home=$(await_home); then
		status closed "the board stopped"
		exit 0
	fi
	if [ "$home" != "$TREE" ]; then
		status closed "the board moved to $home"
		exit 0
	fi
done
