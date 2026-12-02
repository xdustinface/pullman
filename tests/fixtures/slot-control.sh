#!/usr/bin/env bash
# Stand-in for a build-lane pool's control script. Only `reprioritize` is stood
# in, rewriting a waiter's ticket the way the board expects it rewritten.
#
#   slot-control.sh reprioritize [--pool NAME] --pid PID --arrival EPOCH --priority high|normal
#
# A ticket is `wait-<pid>` in $PATCHLY_BUILD_SLOT_DIR: line 2 the arrival epoch,
# line 4 the priority rank, line 8 the format marker `v=2`. A ticket without the
# marker belongs to a waiter that would ignore the rewrite, so it is refused.
set -euo pipefail

[ "${1:-}" = reprioritize ] || {
    echo "slot-control: only reprioritize is stood in" >&2
    exit 64
}
shift
pid="" arrival="" priority=""
while [ $# -ge 2 ]; do
    case "$1" in
    --pid) pid=$2 ;;
    --arrival) arrival=$2 ;;
    --priority) priority=$2 ;;
    --pool) ;;
    *)
        echo "reprioritize: unknown argument $1" >&2
        exit 64
        ;;
    esac
    shift 2
done
case "$priority" in
high) rank=1 ;;
normal) rank=0 ;;
*)
    echo "reprioritize: --priority must be high or normal (got '$priority')" >&2
    exit 64
    ;;
esac

ticket="${PATCHLY_BUILD_SLOT_DIR:?}/wait-$pid"
[ -f "$ticket" ] || {
    echo "pid $pid is not waiting" >&2
    exit 1
}
[ "$(sed -n 2p "$ticket")" = "$arrival" ] || {
    echo "pid $pid joined the queue at another time, so it is not the waiter this call named" >&2
    exit 1
}
[ "$(sed -n 8p "$ticket")" = v=2 ] || {
    echo "pid $pid is running an older control script and cannot be reprioritized safely" >&2
    exit 1
}
sed "4s/.*/$rank/" "$ticket" >"$ticket.new"
mv "$ticket.new" "$ticket"
echo "pid $pid is now $priority"
