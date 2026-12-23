#!/usr/bin/env bash
# A frozen copy of the queueing part of the bash lane script a consumer repo runs today: its
# pool lock and stale steal, its reaping, its queue ranking, and how it claims and releases a
# lane. Trimmed to that, and copied as it stood on 2026-12-18. It exists only to prove that
# `pullman-lane` and that script speak the same files, so both can share one pool directory.
# Do not change it to match `pullman-lane`: a change here would hide the very drift it checks.
# Its one addition is in `read_lock_state`, which also works with GNU `stat`.
#
#   lane-script.sh <pool dir> <lanes> <label> <command...>
#
# LANE_SCRIPT_POLL is the seconds between looks at the queue.
set -euo pipefail

SLOT_DIR="${1:?pool dir}"
SLOTS="${2:?lanes}"
LABEL="${3:?label}"
shift 3
LOCK_DIR="$SLOT_DIR/.lock"
POLL_SECONDS="${LANE_SCRIPT_POLL:-0.1}"
HISTORY_FILE="$SLOT_DIR/history.log"
TICKET_FORMAT_MARKER="v=2"
TICKET_RANK_LINE=9
LOCK_STALE_SECONDS=120
STEAL_LOCK_STALE_SECONDS=15
mkdir -p "$SLOT_DIR"

log() { echo "lane-script: $*" >&2; }
pid_alive() { kill -0 "$1" 2>/dev/null; }

lock_is_stale() {
    local holder="$1" ts="$2" now="$3"
    if [ -n "$holder" ]; then
        ! pid_alive "$holder"
    else
        [ $((now - ts)) -gt "$LOCK_STALE_SECONDS" ]
    fi
}

read_lock_state() {
    local dir="$1"
    holder=$(cat "$dir/pid" 2>/dev/null || true)
    nonce=$(cat "$dir/nonce" 2>/dev/null || true)
    ts=$(cat "$dir/ts" 2>/dev/null || true)
    # GNU `stat -f` prints the file system's status, so the BSD form comes second. It still runs
    # on Linux when the folder is gone for the first call, so anything but a number is dropped.
    [ -n "$ts" ] || ts=$(stat -c %Y "$dir" 2>/dev/null || stat -f %m "$dir" 2>/dev/null || true)
    case "$ts" in '' | *[!0-9]*) ts="$now" ;; esac
}

steal_lock_acquire() {
    local steal="$LOCK_DIR-steal" holder nonce ts now
    if mkdir "$steal" 2>/dev/null; then
        date +%s >"$steal/ts" 2>/dev/null || true
        printf '%s\n' "$$" >"$steal/pid" 2>/dev/null || true
        [ "$(cat "$steal/pid" 2>/dev/null || true)" = "$$" ] && return 0
        return 1
    fi
    now=$(date +%s)
    read_lock_state "$steal"
    if { [ -n "$holder" ] && ! pid_alive "$holder"; } ||
        [ $((now - ts)) -gt "$STEAL_LOCK_STALE_SECONDS" ]; then
        rm -rf "$steal" 2>/dev/null || true
    fi
    return 1
}

steal_stale_lock() {
    local want_holder="$1" want_nonce="$2" holder nonce ts now
    steal_lock_acquire || {
        sleep 0.1
        return 0
    }
    now=$(date +%s)
    if [ -d "$LOCK_DIR" ]; then
        read_lock_state "$LOCK_DIR"
        if [ "$holder" = "$want_holder" ] && [ "$nonce" = "$want_nonce" ] &&
            lock_is_stale "$holder" "$ts" "$now"; then
            rm -rf "$LOCK_DIR" 2>/dev/null || true
        fi
    fi
    if [ "$(cat "$LOCK_DIR-steal/pid" 2>/dev/null || true)" = "$$" ]; then
        rm -rf "$LOCK_DIR-steal" 2>/dev/null || true
    fi
}

global_lock() {
    local nonce holder ts now
    while true; do
        if mkdir "$LOCK_DIR" 2>/dev/null; then
            nonce="$$-$(date +%s)-$RANDOM"
            date +%s >"$LOCK_DIR/ts" 2>/dev/null || true
            printf '%s\n' "$nonce" >"$LOCK_DIR/nonce" 2>/dev/null || true
            printf '%s\n' "$$" >"$LOCK_DIR/pid" 2>/dev/null || true
            if [ "$(cat "$LOCK_DIR/pid" 2>/dev/null || true)" = "$$" ]; then
                return 0
            fi
            continue
        fi
        now=$(date +%s)
        read_lock_state "$LOCK_DIR"
        if lock_is_stale "$holder" "$ts" "$now"; then
            steal_stale_lock "$holder" "$nonce"
            continue
        fi
        sleep 0.3
    done
}

global_unlock() {
    local holder
    [ -d "$LOCK_DIR" ] || return 0
    holder=$(cat "$LOCK_DIR/pid" 2>/dev/null || true)
    if [ "$holder" = "$$" ]; then
        rm -rf "$LOCK_DIR"
    fi
}

slot_file() { echo "$SLOT_DIR/slot-$1"; }
ticket_file() { echo "$SLOT_DIR/wait-$1"; }

history_note() {
    printf '%s %s\n' "$(date '+%Y-%m-%dT%H:%M:%S')" "$*" >>"$HISTORY_FILE" 2>/dev/null || true
}

reap_dead_slots() {
    local f owner
    for f in "$SLOT_DIR"/slot-*; do
        [ -e "$f" ] || continue
        owner=$(sed -n 1p "$f" 2>/dev/null || true)
        if [ -z "$owner" ] || ! pid_alive "$owner"; then
            rm -f "$f"
        fi
    done
}

reap_dead_tickets() {
    local f
    for f in "$SLOT_DIR"/wait-*; do
        [ -e "$f" ] || continue
        read_fields "$f"
        if [ -z "$F1" ] || ! pid_alive "$F1"; then rm -f "$f"; fi
    done
}

FREE_SLOTS=0
count_free_slots() {
    local cap="$1" n
    FREE_SLOTS=0
    for ((n = 1; n <= cap; n++)); do
        [ -e "$SLOT_DIR/slot-$n" ] || FREE_SLOTS=$((FREE_SLOTS + 1))
    done
}

# shellcheck disable=SC2034 # kept whole, as frozen, though this copy reads fewer fields
read_fields() {
    local line n=0
    F1="" F2="" F3="" F4="" F5="" F6="" F7="" F9=""
    while IFS= read -r line || [ -n "$line" ]; do
        n=$((n + 1))
        case "$n" in
        1) F1="$line" ;;
        2) F2="$line" ;;
        3) F3="$line" ;;
        4) F4="$line" ;;
        5) F5="$line" ;;
        6) F6="$line" ;;
        7) F7="$line" ;;
        8) ;;
        "$TICKET_RANK_LINE") F9="$line" ;;
        *) break ;;
        esac
    done <"$1" 2>/dev/null || true
}

QUEUE_RANK=1
NARROWER_AHEAD=0
compute_queue_rank() {
    local myprio="$1" myts="$2" mycap="$3" f owner ts prio cap ahead=0
    NARROWER_AHEAD=0
    for f in "$SLOT_DIR"/wait-*; do
        [ -e "$f" ] || continue
        read_fields "$f"
        owner="$F1"
        case "$owner" in '' | *[!0-9]*) continue ;; esac
        [ "$owner" = "$$" ] && continue
        ts="$F9"
        case "$ts" in '' | *[!0-9]*) ts="$F2" ;; esac
        case "$ts" in '' | *[!0-9]*) ts=0 ;; esac
        prio="$F4"
        case "$prio" in '' | *[!0-9]*) prio=0 ;; esac
        cap="$F7"
        case "$cap" in '' | *[!0-9]*) cap="$mycap" ;; esac
        [ "$cap" -ge 1 ] || cap="$mycap"
        if [ "$prio" -gt "$myprio" ] ||
            { [ "$prio" -eq "$myprio" ] && [ "$ts" -lt "$myts" ]; } ||
            { [ "$prio" -eq "$myprio" ] && [ "$ts" -eq "$myts" ] && [ "$owner" -lt "$$" ]; }; then
            count_free_slots "$cap"
            [ "$FREE_SLOTS" -gt 0 ] || continue
            ahead=$((ahead + 1))
            [ "$cap" -ge "$mycap" ] || NARROWER_AHEAD=1
        fi
    done
    QUEUE_RANK=$((ahead + 1))
}

publish_file() {
    local dest="$1" tmp="$SLOT_DIR/.publish-$$"
    shift
    # shellcheck disable=SC2059 # the format is the caller's literal
    printf "$@" >"$tmp"
    mv -f "$tmp" "$dest"
}

PRIORITY=0
TICKET_TS=""
RANK_TS=""
WORKTREE_ROOT=$(git rev-parse --show-toplevel 2>/dev/null || true)
BRANCH=$(git rev-parse --abbrev-ref HEAD 2>/dev/null || true)
write_ticket() {
    publish_file "$(ticket_file "$$")" '%s\n%s\n%s\n%s\n%s\n%s\n%s\n%s\n%s\n' \
        "$$" "$TICKET_TS" "$LABEL" "$PRIORITY" "$WORKTREE_ROOT" "$BRANCH" "$SLOTS" \
        "$TICKET_FORMAT_MARKER" "$RANK_TS"
}
remove_ticket() { rm -f "$(ticket_file "$$")"; }

SLOT=""
SLOT_TS=""
release_slot() {
    local owner held=""
    [ -n "$SLOT" ] || return 0
    owner=$(sed -n 1p "$(slot_file "$SLOT")" 2>/dev/null || true)
    if [ "$owner" = "$$" ]; then
        rm -f "$(slot_file "$SLOT")"
        [ -z "$SLOT_TS" ] || held=$(($(date +%s) - SLOT_TS))
        history_note "release pid=$$ slot=$SLOT hold=${held:-?}s label=$LABEL"
    fi
    SLOT=""
}

acquire_slot() {
    local n
    while true; do
        SLOT=""
        global_lock
        trap 'global_unlock; release_slot; remove_ticket' EXIT
        reap_dead_slots
        reap_dead_tickets
        if [ -z "$TICKET_TS" ]; then
            TICKET_TS=$(date +%s)
            RANK_TS="$TICKET_TS"
        fi
        if [ -e "$(ticket_file "$$")" ]; then
            read_fields "$(ticket_file "$$")"
            case "$F4" in 0 | 1 | 2) PRIORITY="$F4" ;; esac
        else
            write_ticket
        fi
        compute_queue_rank "$PRIORITY" "$RANK_TS" "$SLOTS"
        count_free_slots "$SLOTS"
        if [ "$QUEUE_RANK" -le "$FREE_SLOTS" ]; then
            if [ "$NARROWER_AHEAD" = 1 ]; then
                for ((n = SLOTS; n >= 1; n--)); do
                    if [ ! -e "$(slot_file "$n")" ]; then
                        SLOT="$n"
                        break
                    fi
                done
            else
                for ((n = 1; n <= SLOTS; n++)); do
                    if [ ! -e "$(slot_file "$n")" ]; then
                        SLOT="$n"
                        break
                    fi
                done
            fi
        fi
        if [ -n "$SLOT" ]; then
            SLOT_TS=$(date +%s)
            publish_file "$(slot_file "$SLOT")" '%s\n%s\n%s\n%s\n%s\n%s\n%s\n' \
                "$$" "$SLOT_TS" "$LABEL" "$WORKTREE_ROOT" "$BRANCH" 1 agent
            remove_ticket
            history_note "acquire pid=$$ slot=$SLOT prio=$PRIORITY jobs=1 wait=0s label=$LABEL branch=${BRANCH:-?}"
        fi
        global_unlock
        if [ -n "$SLOT" ]; then
            trap release_slot EXIT
            return 0
        fi
        trap remove_ticket EXIT
        sleep "$POLL_SECONDS"
    done
}

acquire_slot
rc=0
"$@" || rc=$?
release_slot
trap - EXIT
exit "$rc"
