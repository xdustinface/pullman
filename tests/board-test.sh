#!/usr/bin/env bash
# Tests for the local ops board, against the real modules, `git` and `curl` in
# temp directories. The `gh` calls go through a stub on PATH.
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

WORK="$(mktemp -d)"
SERVER_PID=""
SLEEPERS=()

cleanup() {
    [ -z "$SERVER_PID" ] || kill "$SERVER_PID" 2>/dev/null || true
    for pid in ${SLEEPERS[@]+"${SLEEPERS[@]}"}; do kill "$pid" 2>/dev/null || true; done
}
on_exit cleanup

# Asserts a Python expression over the snapshot dumped in $1, parsed as `d`.
check() {
    local file="$1" expr="$2" what="$3" got
    got=$(python3 -c '
import json, sys
d = json.load(open(sys.argv[1]))
print(eval(sys.argv[2]))' "$file" "$expr" 2>&1)
    if [ "$got" = "True" ]; then pass "$what"; else fail "$what (got: $got)"; fi
}

value() {
    python3 -c '
import json, sys
d = json.load(open(sys.argv[1]))
print(eval(sys.argv[2]))' "$1" "$2" 2>&1
}

# A pid that runs for the whole test, and one that does not. Both detach their
# descriptors, so the command substitution reading them returns. A live pid never
# equals one that a fake `ps` row spells out.
FIXTURE_PIDS=" $(grep -oE '^ *[0-9]+ ' "$0" | tr -d ' ' | sort -u | tr '\n' ' ')"
live_pid() {
    local pid
    while :; do
        sleep 300 >/dev/null 2>&1 &
        pid=$!
        case "$FIXTURE_PIDS" in *" $pid "*) kill "$pid" ;; *) break ;; esac
    done
    SLEEPERS+=("$pid")
    echo "$pid"
}
dead_pid() {
    (exit 0) >/dev/null 2>&1 &
    local pid=$!
    wait "$pid" 2>/dev/null || true
    echo "$pid"
}

free_port() {
    python3 -c '
import socket
s = socket.socket()
s.bind(("127.0.0.1", 0))
print(s.getsockname()[1])
s.close()'
}

# Every external call is bounded, so a wedged process fails the test rather than hangs.
bounded() {
    local seconds="$1"; shift
    perl -e 'alarm shift; exec @ARGV' "$seconds" "$@"
}

dump() {
    # $1 config, $2 output file.
    bounded 120 python3 "$BOARD" --config "$1" --dump-state >"$2" 2>"$2.err"
    local rc=$?
    [ "$rc" -eq 0 ] || { fail "--dump-state exited $rc: $(head -3 "$2.err")"; return 1; }
    return 0
}

section "every way to start the board reaches the same command line"
launches() {
    local what="$1"; shift
    if (cd "$WORK" && bounded 30 "$@" --help) 2>&1 | contains -- '--dump-state'; then
        pass "$what starts the board"
    else
        fail "$what does not start the board"
    fi
}
ln -s "$BOARD/bin/pullman" "$WORK/pullman-link"
launches "python3 <clone>" python3 "$BOARD"
launches "bin/pullman" "$BOARD/bin/pullman"
launches "bin/pullman through a symlink" "$WORK/pullman-link"
launches "python3 -m pullman" env PYTHONPATH="$BOARD" python3 -m pullman

# The name sorts before every real Python the machine may have.
mkdir "$WORK/newer" "$WORK/checkout" "$WORK/shims"
printf '#!/bin/sh\necho "newer: $*"\n' >"$WORK/newer/python3.30"
printf '#!/bin/sh\necho "from the checkout"\n' >"$WORK/checkout/python3.30"
printf '#!/bin/sh\nexit 127\n' >"$WORK/shims/python3.30"
chmod +x "$WORK/newer/python3.30" "$WORK/checkout/python3.30" "$WORK/shims/python3.30"
out=$(cd "$WORK/checkout" && PATH=".::$WORK/shims:$WORK/newer:$PATH" python3 -I -c '
import runpy, sys
sys.version_info, sys.argv = (3, 9, 6), sys.argv[1:]
runpy.run_path(sys.argv[0], run_name="__main__")' "$WORK/pullman-link" doctor --json 2>&1)
[ "$out" = "newer: -I $(cd "$BOARD" && pwd -P)/bin/pullman doctor --json" ] &&
    pass "bin/pullman moves to a newer Python when python3 is too old" ||
    fail "bin/pullman under an old python3: $out"

section "pool files, including the ones that are half written"
SLOTS="$WORK/slots"
mkdir -p "$SLOTS"
HOLDER=$(live_pid)
OLD_HOLDER=$(live_pid)
GONE=$(dead_pid)
W_TRUNKRED=$(live_pid)
W_HIGH=$(live_pid)
W_NORMAL=$(live_pid)
W_TORN=$(live_pid)
W_GARBLED=$(live_pid)
W_GONE=$(dead_pid)

printf '%s\n%s\nandroid-build\n/repo/wt/a\nfeat/a\n' "$HOLDER" "$(date +%s)" >"$SLOTS/slot-1"
# The three-line layout an older control script wrote: no worktree, no branch.
printf '%s\n%s\ncargo-test\n' "$OLD_HOLDER" "$(date +%s)" >"$SLOTS/slot-2"
printf '%s\n%s\nios-xcframework\n/repo/wt/c\nfeat/c\n' "$GONE" "$(($(date +%s) - 2500))" >"$SLOTS/slot-3"
# A lane file caught mid-write: the holder cannot be named, but the lane is taken.
printf 'not-a-pid\n' >"$SLOTS/slot-4"

printf '%s\n%s\nmake check\n1\n/repo/wt/h\nfeat/h\n3\nv=2\n' "$W_HIGH" "$(($(date +%s) - 900))" >"$SLOTS/wait-$W_HIGH"
printf '%s\n%s\nmake check\n2\n/repo/wt/r\nfix/trunk-red-r\n3\nv=2\n' "$W_TRUNKRED" "$(($(date +%s) - 10))" >"$SLOTS/wait-$W_TRUNKRED"
printf '%s\n%s\nktlint\n0\n/repo/wt/n\nfeat/n\n3\n' "$W_NORMAL" "$(($(date +%s) - 60))" >"$SLOTS/wait-$W_NORMAL"
printf '%s\n' "$W_TORN" >"$SLOTS/wait-$W_TORN"
printf '%s\n%s\nsomething\nurgent\n/repo/wt/g\nfeat/g\n3\nv=2\n' "$W_GARBLED" "$(($(date +%s) - 30))" >"$SLOTS/wait-$W_GARBLED"
printf '%s\n%s\nstale\n0\n/repo/wt/x\nfeat/x\n3\nv=2\n' "$W_GONE" "$(($(date +%s) - 99))" >"$SLOTS/wait-$W_GONE"

LEASES_SIM="$WORK/sim"
LEASES_EMU="$WORK/emu"
mkdir -p "$LEASES_SIM" "$LEASES_EMU"
printf '%s\n%s\n/repo/wt/a\n' "$HOLDER" "$(date +%s)" >"$LEASES_SIM/lease-B41C-9E02"
printf '%s\n%s\n' "$GONE" "$(($(date +%s) - 7000))" >"$LEASES_EMU/lease-3"
printf 'garbage\n' >"$LEASES_EMU/lease-4"

# One queue the two device pools share, each ticket naming the kind it waits for.
DEVICE_QUEUE="$WORK/device-queue"
mkdir -p "$DEVICE_QUEUE"
Q_SIM=$(live_pid)
Q_URGENT=$(live_pid)
Q_EMU=$(live_pid)
Q_GONE=$(dead_pid)
Q_ARRIVAL=$(($(date +%s) - 3300))
printf 'sim\n%s\n5400\n/repo/wt/b\n' "$Q_ARRIVAL" >"$DEVICE_QUEUE/wait-$Q_SIM"
printf 'sim\n%s\n7200\n/repo/wt/r\n' "$(($(date +%s) - 60))" >"$DEVICE_QUEUE/urgent-$Q_URGENT"
printf 'emu\n%s\n5400\n/repo/wt/e\n' "$(date +%s)" >"$DEVICE_QUEUE/wait-$Q_EMU"
printf 'sim\n%s\n5400\n' "$(($(date +%s) - 9000))" >"$DEVICE_QUEUE/wait-$Q_GONE"
printf 'sim\n' >"$DEVICE_QUEUE/wait-not-a-pid"

cat >"$SLOTS/history.log" <<EOF
2026-07-25T14:31:10 acquire pid=101 slot=1 prio=normal wait=42s label=roborazzi verify branch=feat/a
2026-07-25T14:20:00 release pid=99 slot=2 hold=510s label=ktlint
2026-07-25T14:10:00 giveup pid=98 prio=high waited=1788s rank=4 label=android-build
this line is torn and has no timestamp
EOF

cat >"$WORK/pools.toml" <<EOF
name = "board-test"
repo_root = "$WORK"

[[pools]]
kind = "slots"
name = "build lanes"
dir = "$SLOTS"
total = 4
reserve = 1
long_hold_seconds = 1800

[[pools]]
kind = "leases"
name = "simulators"
dir = "$LEASES_SIM"
key = "udid"
fields = ["pid", "epoch", "worktree"]
queue_dir = "$DEVICE_QUEUE"
queue_fields = ["kind", "epoch", "limit", "worktree"]
queue_kind = "sim"

[[pools]]
kind = "leases"
name = "emulators"
dir = "$LEASES_EMU"
key = "slot"
fields = ["pid", "epoch"]
EOF

if dump "$WORK/pools.toml" "$WORK/pools.json"; then
    S='d["panels"]["lanes"]["data"]["slots"]'
    check "$WORK/pools.json" "len($S) == 4" "every configured lane is reported"
    check "$WORK/pools.json" "${S}[0]['pid'] == $HOLDER and ${S}[0]['alive'] is True" "a live holder is alive"
    check "$WORK/pools.json" "${S}[0]['branch'] == 'feat/a'" "the five-line layout parses whole"
    check "$WORK/pools.json" "${S}[1]['label'] == 'cargo-test' and ${S}[1]['branch'] is None" \
        "a three-line lane file parses without its trailing fields"
    check "$WORK/pools.json" "${S}[2]['alive'] is False" "a holder that has exited is not alive"
    check "$WORK/pools.json" "${S}[3]['occupied'] is True and ${S}[3]['pid'] is None" \
        "a half-written lane file reads as taken, never as free"
    check "$WORK/pools.json" "${S}[3]['malformed'] is not None" "and it says why it could not be read"
    check "$WORK/pools.json" "${S}[3]['reserved'] is True" "the top lane is the reserved one"

    Q='d["panels"]["lanes"]["data"]["waiters"]'
    check "$WORK/pools.json" "[w['pid'] for w in $Q if w['rank'] == 1] == [$W_TRUNKRED]" \
        "trunk-red ranks ahead of an earlier high arrival"
    check "$WORK/pools.json" "[w['pid'] for w in $Q if w['rank'] == 2] == [$W_HIGH]" \
        "high priority ranks ahead of an earlier normal arrival"
    check "$WORK/pools.json" "[w['priority'] for w in $Q if w['pid'] == $W_TRUNKRED] == ['trunk-red']" \
        "the trunk-red rank reads back as a word, not as malformed"
    check "$WORK/pools.json" "[w['rank'] for w in $Q if w['pid'] in ($W_NORMAL, $W_GARBLED)] == [3, 4]" \
        "an unrecognised priority ranks with normal, as the control script reads it"
    check "$WORK/pools.json" "[w['rank'] for w in $Q if w['pid'] == $W_GONE] == [None]" \
        "a waiter whose process is gone holds no place in the queue"
    check "$WORK/pools.json" "[w['format_version'] for w in $Q if w['pid'] == $W_NORMAL] == [1]" \
        "a ticket with no format marker is version 1"
    check "$WORK/pools.json" "[w['format_version'] for w in $Q if w['pid'] == $W_HIGH] == [2]" \
        "a ticket with the marker is version 2"
    check "$WORK/pools.json" "[w['priority'] for w in $Q if w['pid'] == $W_GARBLED] == ['unknown']" \
        "an unrecognised priority is unknown, not silently normal"
    check "$WORK/pools.json" "[w['priority'] for w in $Q if w['pid'] == $W_HIGH] == ['high']" \
        "the control script's numeric priority rank reads back as a word"
    check "$WORK/pools.json" "[w['arrival'] for w in $Q if w['pid'] == $W_TORN] == [None]" \
        "a ticket caught mid-write parses with the fields it has"

    P='d["panels"]["pools"]["data"]'
    check "$WORK/pools.json" "${P}[0]['data']['leases'][0]['extra']['worktree'] == '/repo/wt/a'" \
        "a lease pool's trailing fields are read by the names the config gives"
    check "$WORK/pools.json" "${P}[1]['data']['leases'][0]['alive'] is False" \
        "a lease whose owner has exited is reported dead"
    check "$WORK/pools.json" "${P}[1]['data']['leases'][1]['owner'] is None" \
        "a lease with an unreadable owner is not claimed to be owned"
    check "$WORK/pools.json" "[w['pid'] for w in ${P}[0]['data']['waiters']] == [$Q_URGENT, $Q_SIM, $Q_GONE]" \
        "a device queue lists its own kind only, urgent first, a gone waiter last"
    check "$WORK/pools.json" "[w['priority'] for w in ${P}[0]['data']['waiters']] == ['trunk-red', 'normal', 'normal']" \
        "an urgent ticket reads as trunk-red"
    check "$WORK/pools.json" "[(w['worktree'], w['label']) for w in ${P}[0]['data']['waiters'] if w['pid'] == $Q_SIM] == [('/repo/wt/b', 'b')]" \
        "a ticket names the worktree it waits for"
    check "$WORK/pools.json" "[w['deadline'] for w in ${P}[0]['data']['waiters'] if w['pid'] == $Q_SIM] == [$Q_ARRIVAL + 5400]" \
        "a ticket's wait limit says when it gives up"
    check "$WORK/pools.json" "[w['alive'] for w in ${P}[0]['data']['waiters'] if w['pid'] == $Q_GONE] == [False]" \
        "a ticket whose waiter has exited is reported gone"
    check "$WORK/pools.json" "${P}[1]['data']['waiters'] == []" \
        "a lease pool with no queue_dir has no waiters"

fi

section "the lane history log"
HIST=$(python3 -c "
import sys
sys.path.insert(0, '$BOARD')
from pullman.providers.slots import parse_history_line
print(parse_history_line('2026-07-25T14:31:10 acquire pid=101 slot=1 prio=normal wait=42s label=roborazzi verify branch=feat/a'))
print(parse_history_line('this line is torn'))
" 2>&1)
case "$HIST" in
    *"'label': 'roborazzi verify'"*) pass "a label containing a space is kept whole" ;;
    *) fail "a label containing a space is kept whole (got: $HIST)" ;;
esac
case "$HIST" in
    *"'branch': 'feat/a'"*) pass "the branch after a spaced label is still separated" ;;
    *) fail "the branch after a spaced label is still separated (got: $HIST)" ;;
esac
case "$HIST" in
    *$'\n'None) pass "a torn log line is dropped, not guessed at" ;;
    *) fail "a torn log line is dropped, not guessed at (got: $HIST)" ;;
esac
TRUNKRED=$(python3 -c "
import sys
sys.path.insert(0, '$BOARD')
from pullman.providers.slots import parse_history_line
print(*(parse_history_line(f'2026-07-25T14:05:00 acquire pid=97 slot=3 prio={p} wait=3s label=x')['prio']
        for p in ('2', 'trunk-red')))
" 2>&1)
[ "$TRUNKRED" = "trunk-red trunk-red" ] && pass "a trunk-red event reads as trunk-red, as a rank or a word" \
    || fail "trunk-red history event (got: $TRUNKRED)"

# Only the waiter sets the trunk-red priority, so the page never offers to lower it.
if command -v node >/dev/null 2>&1; then
    WC=$(page_js - 2>&1 <<'JS'
const base = { alive: true, arrival: 1, format_version: 2, pid: 7 };
const c = { reprioritize: true };
const red = waiterControls({ ...base, priority: "trunk-red" }, c, "build lanes");
const high = waiterControls({ ...base, priority: "high" }, c, "build lanes");
console.log(!red.includes("data-prio"), high.includes("Lower"));
JS
)
    [ "$WC" = "true true" ] && pass "a trunk-red waiter is offered no bump or lower, a high one still is" \
        || fail "trunk-red waiter controls (got: $WC)"
fi

if command -v node >/dev/null 2>&1; then
    RM=$(page_js - 2>&1 <<'JS'
STATE = { todos: [{ id: "a1", prompt: "the prompt", running: false }] };
let answer = false, left = 0, posted = 0;
askConfirm = async () => answer;
toast = () => {};
poll = async () => {};
render = () => {};
fetch = async () => { posted++; return { ok: true, json: async () => ({ ok: true }) }; };
(async () => {
  await todoAction("remove", "a1", () => left++);
  const cancelled = [left, posted].join(",");
  answer = true;
  await todoAction("remove", "a1", () => left++);
  console.log(cancelled, [left, posted].join(","));
})();
JS
)
    [ "$RM" = "0,0 1,1" ] && pass "a cancelled Remove keeps the card open, a confirmed one leaves it" \
        || fail "remove inside a card (got: $RM)"

    # A desktop web view may not draw `confirm` or `prompt`, so the page asks in its own dialog.
    if OUT=$(page_js "$FIXTURES/board-ask-harness.js" 2>&1); then
        echo "$OUT" | grep '^  ok' | sed 's/^  ok/  ok /'
        pass "the page's own confirm and prompt answer like the native ones and keep the keyboard"
    else
        fail "page dialogs: $(echo "$OUT" | grep -A1 -E 'FAIL|Error' | head -6 | tr '\n' ' ')"
    fi
    grep -nE '(^|[^.[:alnum:]_]|window\.)(alert|confirm|prompt)\(' "$PKG"/web/js/*.js \
        && fail "the page calls a native dialog, which a desktop web view may never show" \
        || pass "the page calls no native dialog"
fi

section "the clean-tree hash shortcut, against gate_tree_hash"
REPO="$WORK/repo"
mkdir -p "$REPO" "$WORK/nohooks"
git -C "$REPO" init -q -b main
# Stop unless `git init` made a repo rooted at the fixture, so nothing touches another repo.
ACTUAL_ROOT=$(git -C "$REPO" rev-parse --show-toplevel 2>/dev/null)
if [ "$(cd "$ACTUAL_ROOT" 2>/dev/null && pwd -P)" != "$(cd "$REPO" && pwd -P)" ]; then
    echo "FAIL: the fixture repo resolved to '$ACTUAL_ROOT', not '$REPO'. Refusing to continue." >&2
    exit 1
fi
git -C "$REPO" config user.email board@test
git -C "$REPO" config user.name board
git -C "$REPO" config core.hooksPath "$WORK/nohooks"
echo one >"$REPO/a.txt"
# Gate artifacts are gitignored, or every tree reads as not clean.
printf '.gate-runs/\n' >"$REPO/.gitignore"
# The board asks the repo's own tier script which tier a diff requires.
mkdir -p "$REPO/scripts"
cp "$FIXTURES/gate-tier.sh" "$REPO/scripts/gate-tier.sh"
git -C "$REPO" add -A && git -C "$REPO" commit -qm one
HEAD_SHA=$(git -C "$REPO" rev-parse HEAD)
# The tier an ios label owes comes from the diff against origin/dev.
git -C "$REPO" update-ref refs/remotes/origin/dev HEAD

# shellcheck source=fixtures/gate-tree.sh
source "$FIXTURES/gate-tree.sh"
REAL_HASH=$(gate_tree_hash "$REPO")
SHORTCUT=$(python3 -c "
import sys
sys.path.insert(0, '$BOARD')
from pullman.providers.worktrees import clean_tree_hash
print(clean_tree_hash('$HEAD_SHA'))")
if [ "$REAL_HASH" = "$SHORTCUT" ]; then
    pass "a clean worktree's tree hash is the sha256 of its HEAD and a newline"
else
    fail "the clean-tree shortcut does not match gate_tree_hash ($SHORTCUT vs $REAL_HASH)"
fi

echo untracked >"$REPO/b.txt"
DIRTY_HASH=$(gate_tree_hash "$REPO")
if [ "$DIRTY_HASH" != "$SHORTCUT" ]; then
    pass "an untracked file moves the real hash, so the shortcut is not applied to one"
else
    fail "an untracked file did not move gate_tree_hash, which the shortcut relies on"
fi
rm -f "$REPO/b.txt"

section "gate verdicts"
RUNS="$REPO/.gate-runs"
mkdir -p "$RUNS"

artifact() {
    # artifact <tree-hash> <label> <exit> <skipped> <hooks-json> <post-hash> [<field line>]
    cat >"$RUNS/$1-$2.json" <<EOF
{
  "label": "$2",
  ${7:-}
  "command": "true",
  "tree_hash": "$1",
  "post_run_tree_hash": "$6",
  "head_sha": "$HEAD_SHA",
  "start_ts": "2026-07-25T14:00:00",
  "end_ts": "2026-07-25T14:05:00",
  "exit_code": $3,
  "skipped": $4,
  "skipped_hooks": $5,
  "log_path": "/dev/null",
  "machine": "test"
}
EOF
}

cat >"$WORK/repo.toml" <<EOF
name = "board-gates"
repo_root = "$REPO"

[worktrees]

# The full config's gate rules (tests/fixtures/full-board.toml), judged on one label.
[gate]
dir = ".gate-runs"
labels = ["ios"]
tier_script = "scripts/gate-tier.sh"
tiered_labels = ["ios", "android"]
push_subset_label = "hooks"
EOF

verdict_of() {
    dump "$WORK/repo.toml" "$WORK/gates.json" || return 1
    value "$WORK/gates.json" "d['worktrees'][0]['verdict']"
}

# green
artifact "$REAL_HASH" ios 0 false '[]' "$REAL_HASH"
[ "$(verdict_of)" = "verified" ] && pass "a green artifact at this exact tree is verified" \
    || fail "a green artifact at this exact tree should be verified (got $(verdict_of))"

# green, but hooks matched no file: a caveat on a pass, not a skip
artifact "$REAL_HASH" ios 0 false '["check yaml", "cargo clippy (workspace, -D warnings)"]' "$REAL_HASH"
[ "$(verdict_of)" = "verified" ] \
    && pass "hooks that matched no file are a caveat on a pass, not a skip" \
    || fail "skipped hooks must not empty the green bucket (got $(verdict_of))"
DETAIL=$(value "$WORK/gates.json" "d['worktrees'][0]['verdict_detail']")
case "$DETAIL" in
    *"2 hook(s)"*) pass "and the count of skipped hooks is surfaced, not hidden" ;;
    *) fail "the skipped-hook count is not surfaced (got: $DETAIL)" ;;
esac

# red
artifact "$REAL_HASH" ios 1 false '[]' "$REAL_HASH"
[ "$(verdict_of)" = "failed" ] && pass "a non-zero exit is failed" \
    || fail "a non-zero exit should be failed (got $(verdict_of))"

# skipped: it ran, but nothing was in scope
artifact "$REAL_HASH" ios 0 true '[]' "$REAL_HASH"
[ "$(verdict_of)" = "skipped" ] && pass "a gate that had nothing to check is skipped, never green" \
    || fail "a skipped gate should not be green (got $(verdict_of))"

# push subset: an older push hook recorded `hooks` from the pre-push stage alone
cat >"$RUNS/$REAL_HASH-hooks.json" <<EOF
{
  "label": "hooks",
  "command": "pre-commit run --from-ref abc --to-ref HEAD --hook-stage pre-push",
  "tree_hash": "$REAL_HASH",
  "post_run_tree_hash": "$REAL_HASH",
  "head_sha": "$HEAD_SHA",
  "start_ts": "2026-07-25T14:00:00",
  "end_ts": "2026-07-25T14:05:00",
  "exit_code": 0,
  "skipped": false,
  "skipped_hooks": [],
  "log_path": "/dev/null",
  "machine": "test"
}
EOF
sed 's/^labels = \["ios"\]/labels = ["hooks"]/' "$WORK/repo.toml" >"$WORK/hooks.toml"
dump "$WORK/hooks.toml" "$WORK/hooks.json"
case "$(value "$WORK/hooks.json" "d['worktrees'][0]['verdict'], d['worktrees'][0]['verdict_detail']")" in
    *unverified*"only part of the gate"*) pass "a push-recorded hooks artifact is never verified, and says why" ;;
    *) fail "a push-recorded hooks artifact should be unverified (got: $(value "$WORK/hooks.json" "d['worktrees'][0]['verdict_detail']"))" ;;
esac
rm -f "$RUNS/$REAL_HASH-hooks.json"

# blocked and replaced runs: neither is a red, and each repeats the artifact's own reason
for case in \
    '"could_not_run": true,|blocked|the `ios` gate could not run. This' \
    '"could_not_run": true, "reason": "no lane came free.",|blocked|could not run: no lane came free. This' \
    '"outcome": "superseded", "reason": "a newer\ncommit arrived",|superseded|replaced by a newer run: a newer commit arrived. This'; do
    IFS='|' read -r field want words <<<"$case"
    artifact "$REAL_HASH" ios 70 false '[]' "$REAL_HASH" "$field"
    got="$(verdict_of): $(value "$WORK/gates.json" "d['worktrees'][0]['verdict_detail']")"
    case "$got" in
        "$want: "*"$words"*) pass "a $want gate reads: $words" ;;
        *) fail "a $want gate should say '$words' (got: $got)" ;;
    esac
done

# mutated: the run changed the tree it was attesting
artifact "$REAL_HASH" ios 0 false '[]' "0000000000000000000000000000000000000000000000000000000000000000"
[ "$(verdict_of)" = "mutated" ] && pass "a gate that moved the tree while running is mutated" \
    || fail "a post-run hash mismatch should be mutated (got $(verdict_of))"

# stale: the artifact belongs to an older tree
rm -f "$RUNS"/*.json
artifact "$REAL_HASH" ios 0 false '[]' "$REAL_HASH"
echo two >"$REPO/a.txt"
git -C "$REPO" commit -qam two
NEW_SHA=$(git -C "$REPO" rev-parse HEAD)
[ "$(verdict_of)" = "stale" ] && pass "an artifact from an earlier commit is stale" \
    || fail "an artifact keyed to another tree should be stale (got $(verdict_of))"
DETAIL=$(value "$WORK/gates.json" "d['worktrees'][0]['verdict_detail']")
case "$DETAIL" in
    *"1 commit ago"*) pass "and it says how far back the gate ran" ;;
    *) fail "a stale artifact should say how far back it ran (got: $DETAIL)" ;;
esac

# missing: the normal state of a branch nobody has gated
rm -f "$RUNS"/*.json
[ "$(verdict_of)" = "unverified" ] && pass "no artifact at all is unverified, which is not a failure" \
    || fail "a missing artifact should be unverified (got $(verdict_of))"

# dirty: the gates refuse a dirty tree, so it can never be verified
artifact "$(gate_tree_hash "$REPO")" ios 0 false '[]' "$(gate_tree_hash "$REPO")"
echo three >"$REPO/a.txt"
[ "$(verdict_of)" = "unverified" ] && pass "a dirty worktree is never verified" \
    || fail "a dirty worktree must not be verified (got $(verdict_of))"
DETAIL=$(value "$WORK/gates.json" "d['worktrees'][0]['verdict_detail']")
case "$DETAIL" in
    *uncommitted*) pass "and it says the tree is dirty rather than that the gate is missing" ;;
    *) fail "a dirty tree should say so (got: $DETAIL)" ;;
esac
git -C "$REPO" checkout -q -- a.txt
rm -f "$RUNS"/*.json

# A fast-tier pass is green only where the diff, not the artifact, asks no more.
TIER_HASH=$(gate_tree_hash "$REPO")
artifact "$TIER_HASH" ios 0 false '[]' "$TIER_HASH" '"gate_tier": "fast",'
[ "$(verdict_of)" = "verified" ] && pass "a fast pass on a tree that requires no more is verified" \
    || fail "a fast pass on a fast tree should be verified (got $(verdict_of))"
check "$WORK/gates.json" "d['worktrees'][0]['gates'][0]['tier'] == 'fast' and 'passed (fast)' in d['worktrees'][0]['verdict_detail']" \
    "and it says the pass was the fast tier"
mkdir -p "$REPO/apps/ios/Rocket"
echo plist >"$REPO/apps/ios/Rocket/Info.plist"
git -C "$REPO" add -A && git -C "$REPO" commit -qm trigger
TIER_HASH=$(gate_tree_hash "$REPO")
artifact "$TIER_HASH" ios 0 false '[]' "$TIER_HASH" '"gate_tier": "fast",'
[ "$(verdict_of)" = "unverified" ] && pass "a fast pass on a tree a trigger requires full is not green" \
    || fail "a fast pass on a full-required tree should not be verified (got $(verdict_of))"
check "$WORK/gates.json" "'requires the full tier (trigger apps/ios/Rocket/Info.plist)' in d['worktrees'][0]['verdict_detail']" \
    "and it names the trigger"
artifact "$TIER_HASH" ios 0 false '[]' "$TIER_HASH"
[ "$(verdict_of)" = "verified" ] && pass "an artifact from before tiers counts as full" \
    || fail "an artifact without a tier should count as full (got $(verdict_of))"
git -C "$REPO" reset -q --hard "$NEW_SHA"
rm -f "$RUNS"/*.json

section "absence is not emptiness"
check "$WORK/gates.json" "d['panels']['lanes']['present'] is False" \
    "a config with no lane pool reports the panel absent"
check "$WORK/gates.json" "'no build-lane pool' in d['panels']['lanes']['reason']" \
    "and says why, rather than showing every lane free"
check "$WORK/gates.json" "d['panels']['github']['present'] is False" \
    "a config with no GitHub repo reports the merge queue absent"
check "$WORK/gates.json" "d['panels']['pools']['present'] is False" \
    "a config with no device pools reports them absent"
check "$WORK/pools.json" "d['panels']['worktrees']['present'] is False" \
    "a config with no worktree section reports it absent"

section "a GitHub outage serves the last good answer, with its age"
mkdir -p "$WORK/bin" "$WORK/cache"
cat >"$WORK/bin/gh" <<'EOF'
#!/usr/bin/env bash
if [ -n "${BOARD_TEST_GH_FAIL:-}" ]; then
    echo "gh: HTTP 401: Bad credentials" >&2
    exit 1
fi
if [ -n "${BOARD_TEST_GH_JOIN:-}" ]; then
    cat "$BOARD_TEST_GH_JOIN"
    exit 0
fi
cat <<'JSON'
[{"number":7,"title":"a real pull request","url":"https://example.invalid/7",
  "headRefName":"main","headRefOid":"deadbeef","isDraft":false,
  "author":{"login":"dev"},"createdAt":"2026-07-01T00:00:00Z","updatedAt":"2026-07-20T00:00:00Z",
  "mergeable":"MERGEABLE","mergeStateStatus":"CLEAN","labels":[{"name":"core"}],
  "additions":10,"deletions":2,
  "statusCheckRollup":[
    {"conclusion":"FAILURE","status":"COMPLETED","startedAt":"2026-07-20T00:00:00Z","completedAt":"2026-07-20T00:00:01Z"},
    {"conclusion":"SUCCESS","status":"COMPLETED","startedAt":"2026-07-20T00:00:00Z","completedAt":"2026-07-20T00:10:00Z"}]}]
JSON
EOF
chmod +x "$WORK/bin/gh"

cat >"$WORK/gh.toml" <<EOF
name = "board-gh"
repo_root = "$REPO"

[github]
repo = "owner/name"
trunk = "main"
# Zero, so the second run attempts a refresh rather than serving the cached answer.
cache_seconds = 0
EOF

export PATH="$WORK/bin:$PATH"
# A TMPDIR of its own, so the on-disk cache under test starts empty.
OUTER_TMPDIR="$TMPDIR"
export TMPDIR="$WORK/cache"

if dump "$WORK/gh.toml" "$WORK/gh1.json"; then
    check "$WORK/gh1.json" "len(d['pulls']) == 1" "a working gh call fills the merge queue"
    check "$WORK/gh1.json" "d['pulls'][0]['checks'] == 'passed'" \
        "a check that failed in under a second is dropped as infrastructure noise"
    check "$WORK/gh1.json" "'dropped as noise' in (d['pulls'][0]['checks_detail'] or '')" \
        "and the drop is disclosed rather than silent"
fi

BOARD_TEST_GH_FAIL=1 dump "$WORK/gh.toml" "$WORK/gh2.json"
check "$WORK/gh2.json" "d['panels']['github']['present'] is True" \
    "a failed refresh still reports the panel as present"
check "$WORK/gh2.json" "len(d['pulls']) == 1" \
    "and serves the last good payload rather than an empty list"
check "$WORK/gh2.json" "d['panels']['github']['stale'] is True" "marked stale"
check "$WORK/gh2.json" "'Bad credentials' in (d['panels']['github']['error'] or '')" \
    "carrying the error that stopped the refresh"
check "$WORK/gh2.json" "d['panels']['github']['ts'] is not None" \
    "and the timestamp the page renders its age from"
section "a pull request is joined to its local worktree and its gate artifact"
# A PR's verdict comes from the artifact in its branch's worktree.
git clone -q --bare "$REPO" "$WORK/origin"
git -C "$REPO" remote add origin "$WORK/origin"
git -C "$REPO" fetch -q origin
JOIN_HASH=$(gate_tree_hash "$REPO")
JOIN_HEAD=$(git -C "$REPO" rev-parse HEAD)
HEAD_SHA="$JOIN_HEAD"
rm -f "$RUNS"/*.json
artifact "$JOIN_HASH" ios 0 false '[]' "$JOIN_HASH"

cat >"$WORK/join.json" <<EOF
[{"number":11,"title":"gated and mergeable","url":"https://example.invalid/11",
  "headRefName":"main","headRefOid":"$JOIN_HEAD","isDraft":false,
  "author":{"login":"dev"},"createdAt":"2026-07-01T00:00:00Z","updatedAt":"2026-07-20T00:00:00Z",
  "mergeable":"MERGEABLE","mergeStateStatus":"CLEAN","labels":[],"additions":1,"deletions":0,
  "statusCheckRollup":[]},
 {"number":12,"title":"gated but conflicting","url":"https://example.invalid/12",
  "headRefName":"main","headRefOid":"$JOIN_HEAD","isDraft":false,
  "author":{"login":"dev"},"createdAt":"2026-07-01T00:00:00Z","updatedAt":"2026-07-20T00:00:00Z",
  "mergeable":"CONFLICTING","mergeStateStatus":"DIRTY","labels":[],"additions":1,"deletions":0,
  "statusCheckRollup":[]},
 {"number":13,"title":"no local branch at all","url":"https://example.invalid/13",
  "headRefName":"branch-that-does-not-exist","headRefOid":"0000000000000000000000000000000000000000",
  "isDraft":false,"author":{"login":"dev"},"createdAt":"2026-07-01T00:00:00Z",
  "updatedAt":"2026-07-20T00:00:00Z","mergeable":"MERGEABLE","mergeStateStatus":"CLEAN",
  "labels":[],"additions":1,"deletions":0,"statusCheckRollup":[]}]
EOF

cat >"$WORK/join.toml" <<EOF
name = "board-join"
repo_root = "$REPO"

[github]
repo = "owner/name"
trunk = "main"
cache_seconds = 0

[worktrees]

[gate]
labels = ["ios"]

[[providers]]
name = "extra"
title = "an extra panel"
command = ["bash", "$WORK/bin/extra.sh"]
ttl = 1
EOF

cat >"$WORK/bin/extra.sh" <<'EOF'
#!/usr/bin/env bash
echo '{"status": "41 GB free", "tone": "ok", "rows": [{"label": "disk", "value": "41 GB"}]}'
EOF
chmod +x "$WORK/bin/extra.sh"

if BOARD_TEST_GH_JOIN="$WORK/join.json" dump "$WORK/join.toml" "$WORK/join.out"; then
    PR='{p["number"]: p for p in d["pulls"]}'
    check "$WORK/join.out" "${PR}[11]['verdict'] == 'verified'" \
        "a pull request takes the verdict of the artifact in the worktree on its branch"
    check "$WORK/join.out" "${PR}[11]['bucket'] == 'green' and ${PR}[11]['behind_trunk'] == 0" \
        "and its distance from trunk, from the batched ahead/behind"
    check "$WORK/join.out" "d['summary']['ready'] == [11]" \
        "gated plus mergeable plus close to trunk is the whole of 'ready to merge'"
    check "$WORK/join.out" "${PR}[12]['verdict'] == 'verified' and 12 not in d['summary']['ready']" \
        "a gated pull request that conflicts is not ready, however green its gate"
    check "$WORK/join.out" "${PR}[13]['verdict'] == 'no_worktree'" \
        "a pull request with no local worktree reports unknown gate state, not a failure"
    check "$WORK/join.out" "${PR}[13]['bucket'] != 'green'" "and is never counted as gated"
    check "$WORK/join.out" "d['panels']['exec:extra']['data']['view']['status'] == '41 GB free'" \
        "a configured command's JSON becomes a panel of its own"
    check "$WORK/join.out" "d['panels']['exec:extra']['data']['view']['rows'][0]['value'] == '41 GB'" \
        "with its rows"
fi
export TMPDIR="$OUTER_TMPDIR"

section "build work outside the lanes"
# A process table with a build under a lane holder, an orphan, a shell that only
# mentions cargo, and a benchmark run directly.
cat >"$WORK/ps.txt" <<EOF
  PID  PPID  %CPU     ELAPSED      TIME    RSS COMMAND
    1     0   0.1 40-02:00:00  10:00.00  12000 /sbin/launchd
$HOLDER     1   0.2    05:20.00   0:00.40  20000 bash scripts/build-slot.sh run --label cargo-test -- cargo test
 5001 $HOLDER   4.0    05:19.00   0:31.20  50000 /Users/dev/.cargo/bin/cargo test --workspace
 5002  5001  90.0    05:10.00   4:12.00 900000 /Users/dev/.rustup/bin/rustc --crate-name rocket_api --out-dir /repo/.claude/worktrees/slotted-tree/target/debug/deps
 6001     1  70.0    04:02.00   3:02.10 700000 /Users/dev/.cargo/bin/cargo clippy --workspace --all-targets
 6002  6001  60.0    03:44.00   2:44.00 600000 /Users/dev/.rustup/bin/rustc --crate-name rocket_core --out-dir /repo/.claude/worktrees/orphan-tree/target/debug/deps
 7001     1  30.0    02:10.00   1:10.00 300000 /Users/dev/.rustup/bin/rustc --crate-name serde_derive --out-dir /repo/.claude/worktrees/reparented/target/debug/deps
 8001     1   2.0    00:30.00   0:00.90  40000 -zsh -c cd /repo && cargo build --release
 9001     1  25.0    09:40.00   6:40.00 250000 /repo/.claude/worktrees/bench-tree/target/release/deps/rocket_api-9ea37 --ignored bench
 9500     1  15.0    04:15.00   2:15.00 150000 (swiftc)
 9600     1   1.0 01-06:00:00 120:00.00  90000 /opt/homebrew/bin/java -cp x.jar org.gradle.launcher.daemon.bootstrap.GradleDaemon 8.14
 9700     1   3.0    00:05.00   0:05.00  30000 /usr/bin/vim notes-about-cargo-and-rustc.txt
 9800     1   0.0    02:23:00   0:44.00 120000 /Users/dev/.rustup/bin/rustc --crate-name rocket_ffi --out-dir /repo/.claude/worktrees/abandoned-tree/target/debug/deps
EOF

PROC=$(python3 - <<PYEOF 2>&1
import json, sys
sys.path.insert(0, "$BOARD")
from pullman.config import DEFAULT_PATTERNS, ProcessConfig
from pullman.providers.processes import classify, parse_ps
rows = parse_ps(open("$WORK/ps.txt").read())
# Lane 1 is held by the holder process, as the pool records it.
heavy = classify(rows, ProcessConfig(patterns=DEFAULT_PATTERNS), {$HOLDER: 1})
print(json.dumps([
    {"pid": h.pid, "name": h.name, "slotted": h.slotted, "slot": h.slot,
     "worktree": h.worktree, "procs": h.processes, "cpu": h.cpu, "rss": h.rss_mb,
     "activity": h.activity, "age": h.age_seconds}
    for h in heavy]))
PYEOF
)
echo "$PROC" >"$WORK/procs.json"
if ! python3 -c "import json,sys; json.load(open('$WORK/procs.json'))" 2>/dev/null; then
    fail "classifying the fixture process table failed: $PROC"
else
    pcheck() {
        local expr="$1" what="$2" got
        got=$(python3 -c '
import json, sys
d = json.load(open(sys.argv[1]))
by = {p["pid"]: p for p in d}
print(eval(sys.argv[2]))' "$WORK/procs.json" "$expr" 2>&1)
        if [ "$got" = "True" ]; then pass "$what"; else fail "$what (got: $got)"; fi
    }
    pcheck "by[5001]['slotted'] is True and by[5001]['slot'] == 1" \
        "a build whose ancestry reaches a lane holder is slotted"
    pcheck "5002 not in by" \
        "and its compiler children roll into it rather than being counted again"
    # The lane holder is the root's parent, not part of its subtree.
    pcheck "by[5001]['procs'] == 2" "the root carries its whole subtree"
    pcheck "by[5001]['rss'] > 900" "including the subtree's memory"
    pcheck "by[6001]['slotted'] is False" "a bare compile holds no lane, so it is unslotted"
    pcheck "by[6001]['worktree'] == 'orphan-tree'" \
        "a worktree name is read from a worktrees/<name> path in the subtree"
    pcheck "by[7001]['slotted'] is False and by[7001]['worktree'] == 'reparented'" \
        "an orphaned compiler is its own root"
    pcheck "9001 in by and by[9001]['slotted'] is False" \
        "a compiled benchmark run directly is matched by its target path"
    pcheck "9500 in by and by[9500]['name'] == 'swiftc'" \
        "a process ps reports as (name) is matched on the name inside the parentheses"
    pcheck "9600 in by" "the Gradle daemon is matched by its class name, not by being java"
    pcheck "8001 not in by" \
        "a shell that merely mentions cargo in its arguments is not a build"
    pcheck "9700 not in by" "and neither is an editor with a file named after one"
    pcheck "sum(1 for p in d if not p['slotted']) == 6" "six matched trees are outside the cap"
    pcheck "by[6001]['activity'] == 'active'" "a compile burning CPU is building"
    pcheck "by[9600]['activity'] == 'daemon'" \
        "an idle build daemon is parked, not a build and not a leftover"
    pcheck "by[9800]['activity'] == 'remnant'" \
        "an idle orphan is a leftover worth reaping"
    pcheck "by[9800]['age'] == 8580.0" "and its age comes from the elapsed column"
    pcheck "sum(1 for p in d if not p['slotted'] and p['activity'] == 'active') == 4" \
        "so four of the six are actually building"
fi

# A compiling daemon reads as building, and nothing new or busy is ever a leftover.
CLASSES=$(python3 - <<PYEOF 2>&1
import json, sys
sys.path.insert(0, "$BOARD")
from pullman.config import ProcessConfig
from pullman.providers.processes import activity_class

cfg = ProcessConfig()
cases = {
    "busy_daemon": dict(cpu_percent=250.0, age_seconds=90000, ppid=1,
                        command="java ... GradleDaemon 8.14"),
    "parked_daemon": dict(cpu_percent=0.9, age_seconds=90000, ppid=1,
                          command="java ... GradleDaemon 8.14"),
    "sccache_server": dict(cpu_percent=0.0, age_seconds=90000, ppid=1,
                           command="sccache --start-server"),
    "sccache_client": dict(cpu_percent=0.0, age_seconds=9000, ppid=1,
                           command="sccache /Users/dev/.rustup/bin/rustc --crate-name x"),
    "fresh_orphan": dict(cpu_percent=0.0, age_seconds=30, ppid=1, command="cargo build"),
    "old_orphan": dict(cpu_percent=0.0, age_seconds=9000, ppid=1, command="cargo build"),
    "lightly_busy_orphan": dict(cpu_percent=4.0, age_seconds=9000, ppid=1, command="cargo build"),
    "idle_but_owned": dict(cpu_percent=0.0, age_seconds=300, ppid=4242, command="cargo build"),
    "long_idle_owned": dict(cpu_percent=0.0, age_seconds=9000, ppid=4242, command="cargo build"),
    # Reparented to systemd --user, where a Linux desktop session's orphans go.
    "subreaper_orphan": dict(cpu_percent=0.0, age_seconds=300, ppid=777, command="cargo build",
                             orphan_parents=frozenset({0, 1, 777})),
    "subreaper_elsewhere": dict(cpu_percent=0.0, age_seconds=300, ppid=777, command="cargo build"),
    "no_age": dict(cpu_percent=0.0, age_seconds=None, ppid=4242, command="cargo build"),
}
print(json.dumps({k: activity_class(cfg=cfg, **v) for k, v in cases.items()}))
PYEOF
)
echo "$CLASSES" >"$WORK/classes.json"
if ! python3 -c "import json;json.load(open('$WORK/classes.json'))" 2>/dev/null; then
    fail "classifying the class-edge cases failed: $CLASSES"
else
    ccheck() {
        local key="$1" want="$2" what="$3" got
        got=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' \
            "$WORK/classes.json" "$key")
        if [ "$got" = "$want" ]; then pass "$what"; else fail "$what (got: $got)"; fi
    }
    ccheck busy_daemon active "a daemon that is genuinely compiling reads as building"
    ccheck parked_daemon daemon "and the same daemon idle reads as parked"
    ccheck sccache_server daemon "the sccache server is a daemon by its --start-server argument"
    ccheck sccache_client remnant "while an abandoned sccache client is a leftover, not a daemon"
    ccheck fresh_orphan active "a process too new to have burned CPU keeps the benefit of the doubt"
    ccheck old_orphan remnant "an old idle orphan does not"
    ccheck lightly_busy_orphan active "and neither does anything still burning CPU"
    ccheck idle_but_owned active "an idle process with a living parent is still someone's build"
    ccheck long_idle_owned remnant "until it has been idle long enough that nobody is waiting"
    ccheck no_age active "an unreadable age is never enough on its own to call something a corpse"
    ccheck subreaper_orphan remnant "an idle process reparented to the user's subreaper is an orphan too"
    ccheck subreaper_elsewhere active "while the same parent is a living one where it is not a subreaper"
fi

# How busy the cores are is the share of core time between two readings of the ticks.
BUSY=$(python3 - <<PYEOF 2>&1
import json, sys
sys.path.insert(0, "$BOARD")
from pullman.config import ProcessConfig
from pullman.providers.processes import ProcessProvider

cases = {
    "first": [((100, 100), 0)],
    "next": [((100, 100), 0), ((175, 125), 10), ((176, 127), 20)],
    "backwards": [((100, 100), 0), ((90, 125), 10), ((165, 150), 20)],
    "unchanged": [((100, 100), 0), ((100, 100), 10)],
    "unreadable": [((100, 100), 0), (None, 10), ((200, 200), 20), ((260, 240), 30)],
    "long_past": [((100, 100), 0), ((175, 125), 60), ((250, 150), 121)],
}


def readings(steps):
    left = iter(steps)
    now = [0]

    def ticks():
        found, now[0] = next(left)
        return found

    provider = ProcessProvider(ProcessConfig(), reader=lambda: "", pressure_reader=lambda: None,
                               ticks_reader=ticks, clock=lambda: now[0])
    return [provider.read()["cpu_busy"] for _ in steps]


print(json.dumps({name: readings(steps) for name, steps in cases.items()}))
PYEOF
)
echo "$BUSY" >"$WORK/busy.json"
if ! python3 -c "import json;json.load(open('$WORK/busy.json'))" 2>/dev/null; then
    fail "reading how busy the cores are failed: $BUSY"
else
    bcheck() {
        local key="$1" want="$2" what="$3" got
        got=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' \
            "$WORK/busy.json" "$key")
        if [ "$got" = "$want" ]; then pass "$what"; else fail "$what (got: $got)"; fi
    }
    bcheck first "[None]" "a first reading has no core time to compare with, so it claims no figure"
    bcheck next "[None, 75.0, 33.3]" "each later one is the busy share of the core time since the one before"
    bcheck backwards "[None, None, 75.0]" "a counter that wrapped says nothing once, and the reading after it counts again"
    bcheck unchanged "[None, None]" "no core time between two readings is no figure"
    bcheck unreadable "[None, None, None, 60.0]" "an unreadable reading is not compared with, nor from"
    bcheck long_past "[None, 75.0, None]" "and a reading too long past is no baseline for the next"
fi

cat >"$WORK/procs.toml" <<EOF
name = "board-procs"
repo_root = "$REPO"

[[pools]]
kind = "slots"
name = "build lanes"
dir = "$SLOTS"
total = 4
reserve = 1

[processes]
enabled = true
alert_unslotted = 2
# Out of reach, so this case stays informational on any machine. The load average
# is read in-process, so the thresholds are what keep it deterministic.
alarm_load_per_core = 100000
alarm_cpu_percent = 100000
alarm_rss_gb = 100000
alarm_pressure_level = 99
EOF

# The provider shells `ps`, so a stub on PATH covers the whole path.
cat >"$WORK/bin/ps" <<EOF
#!/usr/bin/env bash
cat "$WORK/ps.txt"
EOF
chmod +x "$WORK/bin/ps"

if dump "$WORK/procs.toml" "$WORK/procs.out"; then
    check "$WORK/procs.out" "d['panels']['processes']['present'] is True" \
        "the panel reports present when configured"
    check "$WORK/procs.out" "d['panels']['processes']['data']['unslotted_count'] == 6" \
        "and counts every matched tree outside the cap"
    check "$WORK/procs.out" \
        "[d['panels']['processes']['data'][k] for k in ('active_count','daemon_count','remnant_count')] == [4, 1, 1]" \
        "split into what is building, what is parked, and what is left over"
    check "$WORK/procs.out" "d['panels']['processes']['data']['level'] == 'informational'" \
        "a healthy machine reports the work outside the cap without alarming"
    check "$WORK/procs.out" "d['panels']['processes']['data']['cores'] is not None" \
        "the core count and load per core are carried for the panel's meta line"
    check "$WORK/procs.out" "d['panels']['processes']['data']['cpu_busy'] is None" \
        "and a dump, which reads once, carries no busy share"
fi

# With one floor dropped the same work is the alarm.
sed 's/^alarm_cpu_percent = 100000$/alarm_cpu_percent = 1/' "$WORK/procs.toml" >"$WORK/procs-alarm.toml"
if dump "$WORK/procs-alarm.toml" "$WORK/procs-alarm.out"; then
    check "$WORK/procs-alarm.out" "d['panels']['processes']['data']['level'] == 'alarm'" \
        "crossing a footprint floor turns the same work into an alarm"
fi

section "a machine with two lane pools reports both, and never as one"
ASLOTS="$WORK/analyzer-slots"
mkdir -p "$ASLOTS"
AHOLDER=$(live_pid)
ABUSY=$(live_pid)
AWAITER=$(live_pid)
# Held past this pool's mark and idle: a lint that never released.
printf '%s\n%s\nktlint\n/repo/wt/a\nfeat/a\n' "$AHOLDER" "$(($(date +%s) - 400))" >"$ASLOTS/slot-1"
printf '%s\n%s\ndetekt\n/repo/wt/d\nfeat/d\n' "$ABUSY" "$(($(date +%s) - 20))" >"$ASLOTS/slot-2"
printf '%s\n%s\nktlint\n1\n/repo/wt/w\nfeat/w\n2\nv=2\n' \
    "$AWAITER" "$(($(date +%s) - 120))" >"$ASLOTS/wait-$AWAITER"

cat >"$WORK/ps-two-pools.txt" <<EOF
  PID  PPID  %CPU     ELAPSED      TIME    RSS COMMAND
    1     0   0.1 40-02:00:00   0:10.00  12000 /sbin/launchd
$AHOLDER     1   0.0    00:06:40   0:00.40  20000 bash scripts/build-slot.sh run --pool analyzer --label ktlint -- ktlint
 7100 $AHOLDER   0.0    00:06:30   0:04.10  90000 /opt/homebrew/bin/java -jar /repo/ktlint.jar --reporter=plain apps/android
$ABUSY     1   0.0    00:00:20   0:00.40  20000 bash scripts/build-slot.sh run --pool analyzer --label detekt -- detekt
 7200 $ABUSY  96.0    00:00:19   0:18.00 400000 /opt/homebrew/bin/java -jar /repo/detekt.jar --build-upon-default-config
 7300     1  70.0    05:02.00   3:02.10 700000 /Users/dev/.cargo/bin/cargo clippy --workspace --all-targets
EOF
cat >"$WORK/bin/ps" <<EOF
#!/usr/bin/env bash
cat "$WORK/ps-two-pools.txt"
EOF
chmod +x "$WORK/bin/ps"

# Its own empty primary pool, so any lane numbers here come from the second pool.
# The shared $SLOTS is left alone: a later section's ticket lives in it.
PSLOTS="$WORK/primary-slots"
mkdir -p "$PSLOTS"

# A control script that reorders its own queue and knows nothing about pools. A
# pool's `control` resolves against `repo_root`.
mkdir -p "$REPO/scripts"
cat >"$REPO/scripts/build-slot.sh" <<'CTL'
#!/usr/bin/env bash
# reprioritize --pid N --arrival T --priority high|normal
exit 0
CTL
chmod +x "$REPO/scripts/build-slot.sh"

cat >"$WORK/two-pools.toml" <<EOF
name = "board-two-pools"
repo_root = "$REPO"

[[pools]]
kind = "slots"
name = "build lanes"
dir = "$PSLOTS"
total = 4
reserve = 1
long_hold_seconds = 1800
control = "scripts/build-slot.sh"

[[pools]]
kind = "slots"
name = "analyzer lanes"
dir = "$ASLOTS"
total = 2
reserve = 0
long_hold_seconds = 180
# Both pools run this script, which cannot name the second pool.
control = "scripts/build-slot.sh"

[processes]
enabled = true
alert_unslotted = 99
extra_patterns = ["java ktlint.jar", "java detekt.jar"]
EOF

if dump "$WORK/two-pools.toml" "$WORK/two-pools.out"; then
    X="d['panels']['lanes_extra']"
    check "$WORK/two-pools.out" "${X}['present'] is True and len(${X}['data']) == 1" \
        "a second slots pool is read, not silently dropped"
    P="${X}['data'][0]['data']"
    check "$WORK/two-pools.out" "${X}['data'][0]['title'] == 'analyzer lanes'" \
        "and carries its own name"
    check "$WORK/two-pools.out" "len(${P}['slots']) == 2 and ${P}['long_hold_seconds'] == 180" \
        "with its own size and its own mark, not the primary pool's"
    check "$WORK/two-pools.out" "len(${P}['waiters']) == 1" "and its own queue"
    check "$WORK/two-pools.out" "d['panels']['lanes']['data']['slots'][0]['occupied'] is False" \
        "while the primary pool keeps reporting itself, here as empty"

    # Per pool, since lane 1 exists in both.
    A="d['panels']['processes']['data']['lane_activity']"
    check "$WORK/two-pools.out" "sorted($A.keys()) == ['analyzer lanes', 'build lanes']" \
        "lane activity is keyed by pool, so two lane 1s cannot collide"
    W="{k: v for k, v in ${A}['analyzer lanes'].items() if v['wedged']}"
    check "$WORK/two-pools.out" "'1' in $W" \
        "an analyzer lane past its own three-minute mark and idle is wedged"
    check "$WORK/two-pools.out" "'2' not in $W" \
        "and the busy one beside it is not, though the same rule was applied"

    # A lint holding a lane is capped work, never unslotted.
    U="d['panels']['processes']['data']"
    check "$WORK/two-pools.out" "${U}['slotted_count'] == 2" \
        "an analyzer lane's holder counts as slotted, exactly like a compile lane's"
    check "$WORK/two-pools.out" \
        "[h['name'] for h in ${U}['unslotted']] == ['cargo']" \
        "so only the build that truly holds no lane is reported outside the cap"


    Q="[q for q in d['capabilities']['queues'] if q['name'] == 'analyzer lanes'][0]['control']"
    check "$WORK/two-pools.out" "${Q}['reprioritize'] is False" \
        "a queue the control script cannot name offers no reordering"
    check "$WORK/two-pools.out" "'control_pool' in (${Q}['reason'] or '')" \
        "and says what is missing rather than leaving the control quietly absent"
    check "$WORK/two-pools.out" "[q['dir'] for q in d['capabilities']['queues']] == ['$PSLOTS', '$ASLOTS']" \
        "each queue names its pool's directory, so a page under a host finds this board's controls"
fi

# Given a `--pool` argument and the pool's name, the same queue becomes reorderable.
cat >"$REPO/scripts/build-slot-pooled.sh" <<'CTL'
#!/usr/bin/env bash
# reprioritize --pool NAME --pid N --arrival T --priority high|normal
exit 0
CTL
chmod +x "$REPO/scripts/build-slot-pooled.sh"
sed -e 's|^control = "scripts/build-slot.sh"$|control = "scripts/build-slot-pooled.sh"|' \
    -e 's|^long_hold_seconds = 180$|long_hold_seconds = 180\ncontrol_pool = "analyzer"|' \
    "$WORK/two-pools.toml" >"$WORK/two-pools-named.toml"
if dump "$WORK/two-pools-named.toml" "$WORK/two-named.out"; then
    N="[q for q in d['capabilities']['queues'] if q['name'] == 'analyzer lanes'][0]['control']"
    check "$WORK/two-named.out" "${N}['reprioritize'] is True" \
        "a script that takes --pool, plus a configured name, restores the queue controls"
fi

# A script that cannot name a pool still refuses, since it would not take the argument.
sed 's|^long_hold_seconds = 180$|long_hold_seconds = 180\ncontrol_pool = "analyzer"|' \
    "$WORK/two-pools.toml" >"$WORK/two-pools-blind.toml"
if dump "$WORK/two-pools-blind.toml" "$WORK/two-blind.out"; then
    B="[q for q in d['capabilities']['queues'] if q['name'] == 'analyzer lanes'][0]['control']"
    check "$WORK/two-blind.out" "${B}['reprioritize'] is False" \
        "a configured name is not enough when the script takes no --pool argument"
    check "$WORK/two-blind.out" "'--pool' in (${B}['reason'] or '')" \
        "and the refusal names the argument that is missing from the script"
fi

rm -f "$ASLOTS"/slot-* "$ASLOTS"/wait-*
if dump "$WORK/two-pools.toml" "$WORK/two-idle.out"; then
    check "$WORK/two-idle.out" "d['panels']['lanes_extra']['present'] is True" \
        "an idle second pool is still reported present"
fi

section "the human's own build is visible in the lane they look at"
# An interactive build bypasses admission, so it is shown in the reserved lane, and
# only what is provably the user's is drawn there. A path with a space exercises
# the executable-name recovery.
STUDIO_JVM="$WORK/Android Studio.app/Contents/jbr/Contents/Home/bin/java"
mkdir -p "$(dirname "$STUDIO_JVM")"
printf '#!/bin/sh\n' >"$STUDIO_JVM"
chmod +x "$STUDIO_JVM"

NAMED=$(python3 - <<PYEOF 2>&1
import sys
sys.path.insert(0, "$BOARD")
from pullman.providers.processes import exe_name
print(exe_name("$STUDIO_JVM -cp x.jar org.gradle.launcher.daemon.bootstrap.GradleDaemon 8.14"))
PYEOF
)
if [ "$NAMED" = "java" ]; then
    pass "an executable whose path contains a space is still named correctly"
else
    fail "an executable whose path contains a space is still named correctly (got: $NAMED)"
fi

cat >"$WORK/ps-human.txt" <<EOF
  PID  PPID  %CPU     ELAPSED      TIME    RSS COMMAND
    1     0   0.1 40-02:00:00   0:10.00  12000 /sbin/launchd
  600     1   0.4 05-00:00:00  20:00.00 200000 /Applications/iTerm.app/Contents/MacOS/iTerm2
  610   600   0.1 05-00:00:00   1:00.00  40000 /usr/bin/login -fpl dev /Applications/iTerm.app/Contents/MacOS/ShellLauncher --launch_shell
  620   610   0.0    04:00:00   0:30.00  20000 -zsh
  630   610   0.0    03:00:00   0:20.00  20000 -zsh
  640   630   0.2    02:00:00   5:00.00 120000 claude --dangerously-skip-permissions
  650   640   0.0    01:00:00   0:10.00  20000 /bin/zsh -c source /Users/dev/.claude/shell-snapshots/snapshot.sh && cargo test
 3000     1  60.7 01-04:00:00  90:00.00 900000 /Applications/Android Studio.app/Contents/MacOS/studio
 3100  3000 480.0    04:22.00  30:00.00 800000 $STUDIO_JVM -cp x.jar org.gradle.launcher.daemon.bootstrap.GradleDaemon 8.14
 3200  3000   0.3 02-00:00:00 120:00.00  90000 $STUDIO_JVM -cp x.jar org.gradle.launcher.daemon.bootstrap.GradleDaemon 8.9
 3300  3000 300.0    03:10.00  15:00.00 500000 $STUDIO_JVM -cp x.jar org.gradle.launcher.daemon.bootstrap.GradleDaemon 8.14
 3400     1   0.0 01-00:00:00   0:05.00  10000 bash scripts/build-slot.sh run --label android-build -- just android-build
 3500  3400 260.0    05:00.00  12:00.00 480000 $STUDIO_JVM -cp x.jar org.gradle.launcher.daemon.bootstrap.GradleDaemon 8.14
 4000     1 290.0    06:00.00  20:00.00 700000 /opt/homebrew/Cellar/openjdk@17/17.0.19/libexec/openjdk.jdk/Contents/Home/bin/java -cp x.jar org.gradle.launcher.daemon.bootstrap.GradleDaemon 8.14
 5000     1   0.0 01-00:00:00   1:00.00  50000 /Applications/Xcode.app/Contents/MacOS/Xcode
 5100  5000 210.0    03:00.00  10:00.00 600000 /Applications/Xcode.app/Contents/SharedFrameworks/SwiftBuild.framework/Versions/A/PlugIns/SWBBuildService.bundle/Contents/MacOS/SWBBuildService
 6000     1  12.0    05:00.00   2:00.00 100000 /Applications/Xcode.app/Contents/Developer/usr/bin/xcodebuild build-for-testing -project /repo/.claude/worktrees/agent-tree/apps/ios/Rocket.xcodeproj
 6100  6000 250.0    04:50.00   9:00.00 640000 /Applications/Xcode.app/Contents/SharedFrameworks/SwiftBuild.framework/Versions/A/PlugIns/SWBBuildService.bundle/Contents/MacOS/SWBBuildService
 7000     1  95.0    07:00.00   5:00.00 300000 /Library/Internet Plug-Ins/JavaAppletPlugin.plugin/Contents/Home/bin/java -cp /Users/dev/.gradle/wrapper/dists/x org.gradle.wrapper.GradleWrapperMain assembleDebug
 8000   620 140.0    02:30.00   4:00.00 260000 /Users/dev/.cargo/bin/cargo test --workspace
 8100   650 155.0    02:20.00   4:10.00 270000 /Users/dev/.cargo/bin/cargo clippy --workspace --all-targets
 8200     1 120.0    02:10.00   3:30.00 240000 /Users/dev/.cargo/bin/cargo build --release
EOF

HUMAN=$(python3 - <<PYEOF 2>&1
import json, os, sys
sys.path.insert(0, "$BOARD")
from pullman.config import DEFAULT_PATTERNS, InteractiveApp, ProcessConfig
from pullman.providers.processes import classify, interactive_builds, parse_ps
rows = parse_ps(open("$WORK/ps-human.txt").read())
# Every build classifies the rows again, so from here on nothing may ask the disk.
os.path.exists = None
APPS = (
    InteractiveApp("Android Studio", ("Android Studio.app/Contents/MacOS/studio",),
                   "Android Studio is running Gradle work"),
    InteractiveApp("Xcode", ("Xcode.app/Contents/MacOS/Xcode",), "Xcode build",
                   ("XCBBuildService", "SWBBuildService")),
)
cfg = ProcessConfig(patterns=DEFAULT_PATTERNS, interactive_apps=APPS)
found = interactive_builds(rows, classify(rows, cfg, {}), cfg)
print(json.dumps([{"kind": b.kind, "pid": b.pid, "cpu": b.cpu, "label": b.label,
                   "pids": list(b.pids), "processes": b.processes} for b in found]))
bare = ProcessConfig(patterns=DEFAULT_PATTERNS)
print(json.dumps(sorted(b.kind for b in interactive_builds(rows, classify(rows, bare, {}), bare))))
PYEOF
)
UNCONFIGURED=$(tail -n 1 <<<"$HUMAN")
HUMAN=$(head -n 1 <<<"$HUMAN")
echo "$HUMAN" >"$WORK/human.json"
# No app is built in: with none configured, only a terminal build is claimed.
[ "$UNCONFIGURED" = '["terminal"]' ] &&
    pass "with no interactive app configured, only the terminal build is the user's" ||
    fail "a board with no interactive app still claims an IDE build: $UNCONFIGURED"
if ! python3 -c "import json;json.load(open('$WORK/human.json'))" 2>/dev/null; then
    fail "detecting interactive builds failed: $HUMAN"
else
    hcheck() {
        local expr="$1" what="$2" got
        got=$(python3 -c '
import json, sys
d = json.load(open(sys.argv[1]))
by = {b["pid"]: b for b in d}
print(eval(sys.argv[2]))' "$WORK/human.json" "$expr" 2>&1)
        if [ "$got" = "True" ]; then pass "$what"; else fail "$what (got: $got)"; fi
    }
    hcheck "3100 in by and by[3100]['kind'] == 'Android Studio'" \
        "a busy Gradle daemon whose ancestry reaches Studio is the user's"
    hcheck "by[3100]['label'] == 'Android Studio is running Gradle work'" \
        "and carries its app's configured label"
    # The JVM a process runs on says nothing about who started it.
    hcheck "3500 not in by" \
        "a daemon on Studio's JVM with no Studio ancestor is not claimed as Studio's"
    hcheck "4000 not in by" \
        "the agents' daemon on the toolchain JVM is not the user's either, though it is busier"
    hcheck "3200 not in by" \
        "and an idle Studio daemon is not work in progress: idle is its resting state"
    hcheck "5100 in by and by[5100]['kind'] == 'Xcode'" \
        "a service the app names, whose ancestry reaches Xcode itself, is the user's"
    hcheck "6100 not in by" \
        "while the same service under an agent's xcodebuild is not, though the name matches"
    hcheck "7000 not in by" \
        "a Gradle launcher on a third JVM has no traceable client, so it is not claimed"
    # An IDE hands one build several sibling trees, which are one row.
    hcheck "3300 not in by" \
        "a second busy Studio daemon under the same Studio is not a second row"
    hcheck "by[3100]['pids'] == [3100, 3300]" \
        "it is folded into the first, since both trees hang off the one Studio"
    hcheck "by[3100]['cpu'] == 780.0" "and the row burns what both trees burn together"
    hcheck "by[3100]['processes'] == 2" "counting the processes of both"
    hcheck "len(by[5100]['pids']) == 1" \
        "while a build that owns one tree says one, so nothing is folded that was not"
    hcheck "8000 in by and by[8000]['kind'] == 'terminal'" \
        "a bare cargo under a plain shell that reaches a terminal is the user's"
    hcheck "by[8000]['label'] == 'Your build from the terminal'" "and is labelled as theirs"
    hcheck "8100 not in by" \
        "the same command under a claude ancestor is the agent's, though the shell is identical"
    hcheck "8200 not in by" \
        "and an orphan with no chain at all is left unattributed rather than guessed at"
    hcheck "len(d) == 3" "which leaves exactly the three builds that are provably the user's"
fi

# Two IDE windows on two projects stay two rows: the fold is keyed on the IDE process.
cat >"$WORK/ps-two-xcodes.txt" <<'EOF'
  PID  PPID  %CPU     ELAPSED      TIME    RSS COMMAND
    1     0   0.1 40-02:00:00   0:10.00  12000 /sbin/launchd
73640     1  20.0 01-00:00:00   5:00.00 900000 /Applications/Xcode.app/Contents/MacOS/Xcode
51535 73640   0.4    04:00.00   0:20.00  30000 /bin/sh -c bash scripts/build-ffi.sh
51600 51535 190.0    03:50.00   7:30.00 380000 /Users/dev/.cargo/bin/cargo build --release
47546 73640 210.0    03:00.00   9:00.00 600000 /Applications/Xcode.app/Contents/SharedFrameworks/SwiftBuild.framework/Versions/A/PlugIns/SWBBuildService.bundle/Contents/MacOS/SWBBuildService
80000     1  15.0 01-00:00:00   4:00.00 850000 /Applications/Xcode.app/Contents/MacOS/Xcode
80100 80000 230.0    02:00.00   6:00.00 500000 /Applications/Xcode.app/Contents/SharedFrameworks/SwiftBuild.framework/Versions/A/PlugIns/SWBBuildService.bundle/Contents/MacOS/SWBBuildService
EOF

TWO=$(python3 - <<PYEOF 2>&1
import json, sys
sys.path.insert(0, "$BOARD")
from pullman.config import DEFAULT_PATTERNS, InteractiveApp, ProcessConfig
from pullman.providers.processes import classify, interactive_builds, parse_ps
rows = parse_ps(open("$WORK/ps-two-xcodes.txt").read())
APPS = (
    InteractiveApp("Android Studio", ("Android Studio.app/Contents/MacOS/studio",),
                   "Android Studio is running Gradle work"),
    InteractiveApp("Xcode", ("Xcode.app/Contents/MacOS/Xcode",), "Xcode build",
                   ("XCBBuildService", "SWBBuildService")),
)
cfg = ProcessConfig(patterns=DEFAULT_PATTERNS, interactive_apps=APPS)
found = interactive_builds(rows, classify(rows, cfg, {}), cfg)
print(json.dumps([{"pid": b.pid, "cpu": b.cpu, "pids": sorted(b.pids)} for b in found]))
PYEOF
)
echo "$TWO" >"$WORK/two-xcodes.json"
if ! python3 -c "import json;json.load(open('$WORK/two-xcodes.json'))" 2>/dev/null; then
    fail "folding two Xcode instances failed: $TWO"
else
    xcheck() {
        local expr="$1" what="$2" got
        got=$(python3 -c '
import json, sys
d = json.load(open(sys.argv[1]))
by = {b["pid"]: b for b in d}
print(eval(sys.argv[2]))' "$WORK/two-xcodes.json" "$expr" 2>&1)
        if [ "$got" = "True" ]; then pass "$what"; else fail "$what (got: $got)"; fi
    }
    xcheck "len(d) == 2" "two Xcode windows building are two builds, not one and not four"
    xcheck "by[47546]['pids'] == [47546, 51600]" \
        "the pre-action's compile and the build service under one Xcode are one build"
    xcheck "by[47546]['cpu'] == 400.0" "which burns what both of its trees burn"
    xcheck "by[80100]['pids'] == [80100]" \
        "and the other window's build stands alone, keyed on its own Xcode pid"
fi

# The reserved lane carries it, and the outside-the-lanes panel does not count it again.
cat >"$WORK/bin/ps" <<EOF
#!/usr/bin/env bash
cat "$WORK/ps-human.txt"
EOF
chmod +x "$WORK/bin/ps"
HSLOTS="$WORK/human-slots"
mkdir -p "$HSLOTS"
rm -f "$HSLOTS"/slot-* "$HSLOTS"/wait-*

cat >"$WORK/human.toml" <<EOF
name = "board-human"
repo_root = "$REPO"

[[pools]]
kind = "slots"
name = "build lanes"
dir = "$HSLOTS"
total = 4
reserve = 1

[processes]
enabled = true
alert_unslotted = 99

[[processes.interactive_apps]]
name  = "Android Studio"
match = ["Android Studio.app/Contents/MacOS/studio"]
label = "Android Studio is running Gradle work"

[[processes.interactive_apps]]
name     = "Xcode"
match    = ["Xcode.app/Contents/MacOS/Xcode"]
services = ["XCBBuildService", "SWBBuildService"]
EOF

if dump "$WORK/human.toml" "$WORK/human.out"; then
    I="d['panels']['processes']['data']['interactive']"
    check "$WORK/human.out" "len($I) == 1 and ${I}[0]['kind'] == 'Android Studio'" \
        "one free reserved lane takes one interactive build"
    check "$WORK/human.out" "d['panels']['processes']['data']['interactive_unshown'] == 2" \
        "and the ones with no lane left to appear in are counted as unshown"
    U="d['panels']['processes']['data']"
    check "$WORK/human.out" "3100 not in [h['pid'] for h in ${U}['unslotted']]" \
        "the build shown in a lane is not also a row in the outside-the-lanes panel"
    check "$WORK/human.out" "4000 in [h['pid'] for h in ${U}['unslotted']]" \
        "while the agents' daemon stays there, since it is the fleet's work"
    # An interactive build with no reserved lane to show in stays here, or it shows nowhere.
    check "$WORK/human.out" "8000 in [h['pid'] for h in ${U}['unslotted']]" \
        "an interactive build with no free reserved lane stays counted here instead"
    # A shown build takes all its trees out of this panel.
    check "$WORK/human.out" "3300 not in [h['pid'] for h in ${U}['unslotted']]" \
        "and the second tree of the build in the lane leaves with it"
fi

section "a waiter that cannot see the free lanes says so"
CSLOTS="$WORK/cap-slots"
mkdir -p "$CSLOTS"
rm -f "$CSLOTS"/slot-* "$CSLOTS"/wait-*
CAPPED=$(live_pid)
FULL=$(live_pid)
# cap 3 against a six-lane pool: this one cannot see lanes 4 to 6.
printf '%s\n%s\nandroid-build\n0\n/repo/wt/c\nfeat/c\n3\nv=2\n' \
    "$CAPPED" "$(($(date +%s) - 300))" >"$CSLOTS/wait-$CAPPED"
# cap 4, the whole usable pool: nothing to explain, it is simply queued.
printf '%s\n%s\nmake check\n1\n/repo/wt/f\nfeat/f\n4\nv=2\n' \
    "$FULL" "$(($(date +%s) - 200))" >"$CSLOTS/wait-$FULL"

cat >"$WORK/cap.toml" <<EOF
name = "board-cap"
repo_root = "$REPO"

[[pools]]
kind = "slots"
name = "build lanes"
dir = "$CSLOTS"
total = 6
reserve = 2
EOF

if dump "$WORK/cap.toml" "$WORK/cap.out"; then
    W="{w['pid']: w for w in d['panels']['lanes']['data']['waiters']}"
    check "$WORK/cap.out" "${W}[$CAPPED]['cap_note'] == 'sees only 3 of 6 lanes (its own cap)'" \
        "a waiter whose cap is below the pool's usable lanes says what it can see"
    check "$WORK/cap.out" "${W}[$FULL]['cap_note'] is None" \
        "while one that can see the whole pool explains nothing, having nothing to explain"
    check "$WORK/cap.out" \
        "len([s for s in d['panels']['lanes']['data']['slots'] if not s['occupied']]) == 6" \
        "and it is stated even though every lane in the pool is free"
fi

section "the theme is remembered"
# The theme is resolved in the head, before the body paints.
PAGE="$PAGE_SRC"
# The check below, held in a variable so its `if` needs no nested heredoc.
DISMISS_PY='
import os, sys
src = open(os.environ["PAGE"], encoding="utf-8").read()
i = src.find("if (ACCOUNT_OPEN && !e.target.closest(\".accts\"))")
tail = src[i:i + 400].split("closeAccounts();", 1) if i >= 0 else []
sys.exit(0 if len(tail) > 1 and tail[1].lstrip().startswith("}, true)") else 1)
'
HEAD=$(python3 - <<PYEOF
import pathlib, re
web = pathlib.Path("$PKG/web")
text = pathlib.Path("$PAGE").read_text()
# The head as the browser runs it: its markup and the scripts it loads.
head = (web / "index.html").read_text().split("</head>")[0]
head += "".join((web / src).read_text() for src in re.findall(r'<script src="(js/[^"]+)"', head))
print("stored" if 'localStorage.getItem("board.theme")' in head else "missing")
print("system" if "prefers-color-scheme: dark" in head else "missing")
print("applied" if 'setAttribute("data-theme"' in head else "missing")
print("saved" if 'localStorage.setItem("board.theme"' in text else "missing")
PYEOF
)
[ "$(echo "$HEAD" | sed -n 1p)" = "stored" ] \
    && pass "the stored theme is read before the body is parsed" \
    || fail "the stored theme is read before the body is parsed"
[ "$(echo "$HEAD" | sed -n 2p)" = "system" ] \
    && pass "and the system preference is the default when nothing is stored" \
    || fail "and the system preference is the default when nothing is stored"
[ "$(echo "$HEAD" | sed -n 3p)" = "applied" ] \
    && pass "and it is applied there, so no frame paints in the wrong theme" \
    || fail "and it is applied there, so no frame paints in the wrong theme"
[ "$(echo "$HEAD" | sed -n 4p)" = "saved" ] \
    && pass "and the toggle writes the choice back" \
    || fail "and the toggle writes the choice back"

section "a daemon doing an admitted build's work is not uncapped work"
# No ancestry joins Gradle's client and daemon, so a presumption stands in for one.
GHOLD=$(live_pid)
CHOLD=$(live_pid)
cat >"$WORK/ps-serving.txt" <<EOF
  PID  PPID  %CPU     ELAPSED      TIME    RSS COMMAND
    1     0   0.1 40-02:00:00   0:10.00  12000 /sbin/launchd
$GHOLD     1   0.2    05:00.00   0:00.40  20000 bash scripts/build-slot.sh run --label android-build -- just android-build
$CHOLD     1   0.2    05:00.00   0:00.40  20000 bash scripts/build-slot.sh run --label cargo-test -- cargo test --workspace
 9910     1 176.0    04:00.00  10:00.00 1900000 /opt/homebrew/bin/java -cp x.jar org.gradle.launcher.daemon.bootstrap.GradleDaemon 8.14
 9920     1   0.4 02-00:00:00 120:00.00   90000 /opt/homebrew/bin/java -cp x.jar org.jetbrains.kotlin.daemon.KotlinCompileDaemon
 9930     1 130.0    03:00.00   8:00.00  600000 /Users/dev/.cargo/bin/cargo clippy --workspace
EOF
cat >"$WORK/bin/ps" <<EOF
#!/usr/bin/env bash
cat "$WORK/ps-serving.txt"
EOF
chmod +x "$WORK/bin/ps"

# Two pools differing only in what holds the lane.
GSLOTS="$WORK/gradle-slots"
CSLOTS2="$WORK/cargo-slots"
mkdir -p "$GSLOTS" "$CSLOTS2"
rm -f "$GSLOTS"/slot-* "$CSLOTS2"/slot-*
printf '%s\n%s\nandroid-build\n/repo/wt/a\nfeat/a\n' "$GHOLD" "$(date +%s)" >"$GSLOTS/slot-1"
printf '%s\n%s\ncargo-test\n/repo/wt/c\nfeat/c\n' "$CHOLD" "$(date +%s)" >"$CSLOTS2/slot-1"

serving_config() {
    cat >"$WORK/serving-$1.toml" <<EOF
name = "board-serving-$1"
repo_root = "$REPO"

[[pools]]
kind = "slots"
name = "build lanes"
dir = "$2"
total = 4
reserve = 1

[processes]
enabled = true
alert_unslotted = 99
${3:-}
EOF
}
# Only the configured marker says the holder's recipe is Gradle work.
serving_config gradle "$GSLOTS" 'gradle_markers = ["gradle", "android-build"]'
serving_config unmarked "$GSLOTS"
serving_config cargo "$CSLOTS2"

if dump "$WORK/serving-gradle.toml" "$WORK/serving-gradle.out"; then
    D="d['panels']['processes']['data']"
    check "$WORK/serving-gradle.out" \
        "[h['activity'] for h in ${D}['unslotted'] if h['pid'] == 9910] == ['serving']" \
        "a busy daemon is presumed to be working for the gradle build holding a lane"
    check "$WORK/serving-gradle.out" "${D}['serving_count'] == 1" "and is counted as that"
    check "$WORK/serving-gradle.out" \
        "9910 not in [h['pid'] for h in ${D}['unslotted'] if h['activity'] == 'active']" \
        "so it is not also reported as running outside the cap"
    check "$WORK/serving-gradle.out" "${D}['active_cpu'] == 130.0" \
        "and its 176% stays out of the footprint the alarm is weighed on"
    check "$WORK/serving-gradle.out" \
        "[h['activity'] for h in ${D}['unslotted'] if h['pid'] == 9920] == ['daemon']" \
        "while an idle daemon beside it is still just parked"
    check "$WORK/serving-gradle.out" \
        "[h['activity'] for h in ${D}['unslotted'] if h['pid'] == 9930] == ['active']" \
        "and a bare cargo is uncapped work whatever holds the lane"
fi

if dump "$WORK/serving-unmarked.toml" "$WORK/serving-unmarked.out"; then
    check "$WORK/serving-unmarked.out" \
        "[h['activity'] for h in d['panels']['processes']['data']['unslotted'] if h['pid'] == 9910] == ['active']" \
        "without the recipe in gradle_markers, the default markers do not presume it is Gradle"
fi

if dump "$WORK/serving-cargo.toml" "$WORK/serving-cargo.out"; then
    D="d['panels']['processes']['data']"
    check "$WORK/serving-cargo.out" \
        "[h['activity'] for h in ${D}['unslotted'] if h['pid'] == 9910] == ['active']" \
        "with no gradle client holding a lane there is nothing to presume"
    check "$WORK/serving-cargo.out" "${D}['serving_count'] == 0" \
        "so the same daemon is counted as the uncapped work it plainly is"
    check "$WORK/serving-cargo.out" "${D}['active_cpu'] == 306.0" \
        "and its CPU is back in the footprint the alarm is weighed on"
fi

section "the alarm is health-weighted, so a count alone is never red"
# The states share one fixture with only the machine's health changed.
STATES=$(python3 - <<PYEOF 2>&1
import json, sys
sys.path.insert(0, "$BOARD")
from pullman.config import DEFAULT_PATTERNS, ProcessConfig
from pullman.providers.processes import alarm_state

cfg = ProcessConfig(patterns=DEFAULT_PATTERNS)
cases = {
    # Nothing outside the cap at all.
    "quiet": dict(count=0, cpu_percent=0, rss_mb=0, load_per_core=0.4, load=5, cores=12,
                  pressure="normal"),
    # Many tiny compiles on a healthy machine.
    "healthy": dict(count=17, cpu_percent=199, rss_mb=1740, load_per_core=1.53, load=18,
                    cores=12, pressure="normal"),
    # Five times oversubscribed while the uncapped set accounts for only four cores.
    "oversubscribed": dict(count=9, cpu_percent=400, rss_mb=2000, load_per_core=5.0, load=61,
                           cores=12, pressure="normal"),
    # Nine heavy builds in a swap storm.
    "storm": dict(count=9, cpu_percent=494, rss_mb=8620, load_per_core=41.6, load=499,
                  cores=12, pressure="critical"),
    # Few, but between them holding more memory than the machine can spare.
    "heavy": dict(count=4, cpu_percent=120, rss_mb=9000, load_per_core=1.0, load=12,
                  cores=12, pressure="normal"),
    # A struggling machine with almost nothing uncapped: not the cause.
    "one_in_storm": dict(count=1, cpu_percent=90, rss_mb=500, load_per_core=41.6, load=499,
                         cores=12, pressure="critical"),
    # No pressure probe at all, as on a system without the sysctl.
    "no_probe": dict(count=6, cpu_percent=90, rss_mb=500, load_per_core=1.0, load=12,
                     cores=12, pressure=None),
    # Nothing measurable at all, as where neither probe answers.
    "no_health": dict(count=6, cpu_percent=90, rss_mb=500, load_per_core=None, load=None,
                      cores=None, pressure=None),
}
out = {k: alarm_state(cfg=cfg, **v) for k, v in cases.items()}
print(json.dumps(out))
PYEOF
)
echo "$STATES" >"$WORK/states.json"
if ! python3 -c "import json; json.load(open('$WORK/states.json'))" 2>/dev/null; then
    fail "computing the alarm states failed: $STATES"
else
    scheck() {
        local expr="$1" what="$2" got
        got=$(python3 -c '
import json, sys
d = json.load(open(sys.argv[1]))
print(eval(sys.argv[2]))' "$WORK/states.json" "$expr" 2>&1)
        if [ "$got" = "True" ]; then pass "$what"; else fail "$what (got: $got)"; fi
    }
    scheck "d['quiet'][0] == 'quiet'" "nothing outside the cap is quiet"
    scheck "d['healthy'][0] == 'informational'" \
        "seventeen compiles on a healthy machine are informational, not an alarm"
    scheck "d['healthy'][1] == 'Machine healthy: load 18 on 12 cores, memory normal.'" \
        "and the panel says why it is calm, so the distinction can be learned"
    scheck "d['storm'][0] == 'alarm'" "nine compiles in a swap storm are an alarm"

    # The machine's condition and the uncapped share are separate sentences, the share
    # in cores. One line, since a continuation would fold indentation into the string.
    scheck "d['oversubscribed'][1] == 'Machine overloaded: load 61 on 12 cores. Uncapped builds are using about 4 of the 12 cores.'" \
        "the alarm separates the machine's state from what the uncapped builds account for"
    scheck "all(w[1].split()[0].lower() not in ('they', 'them', 'it') for w in d.values() if isinstance(w, list) and w[1])" \
        "no sentence opens on a bare pronoun"
    scheck "'12 cores' in d['storm'][1] and 'critical' in d['storm'][1]" \
        "the storm names the machine's cores and its memory pressure"
    scheck "'Uncapped builds are using about 5 of the 12 cores' in d['storm'][1]" \
        "and attributes the uncapped share in cores, not as a percentage to convert"
    scheck "d['heavy'][0] == 'alarm'" \
        "a small set holding more memory than the machine can spare is an alarm too"
    scheck "d['heavy'][1] == 'Uncapped builds are holding 8.8 GB.'" \
        "and that case leads on the builds, since the machine itself is fine"
    scheck "d['one_in_storm'][0] == 'informational'" \
        "one uncapped build never alarms, however badly the machine is doing"
    scheck "d['one_in_storm'][1] == 'Machine is under strain, but only 1 uncapped build to account for it.'" \
        "and that case does not claim the struggling machine is healthy"
    scheck "d['no_probe'][0] == 'informational'" \
        "a system with no pressure sysctl claims nothing about pressure"
    scheck "d['no_health'][1] == 'Machine health could not be read.'" \
        "and with nothing measured at all it claims no health rather than reassuring"
    scheck "[d[k][2] for k in ('quiet', 'healthy', 'one_in_storm', 'storm', 'no_health')] == ['calm', 'calm', 'strained', 'strained', 'unread']" \
        "the condition outside the lanes tells a calm machine from a strained or unread one"
fi

cat >"$WORK/bin/ps" <<'EOF'
#!/usr/bin/env bash
echo "ps: cannot read the process table" >&2
exit 1
EOF
chmod +x "$WORK/bin/ps"
if dump "$WORK/procs.toml" "$WORK/procs-fail.out"; then
    check "$WORK/procs-fail.out" "d['panels']['processes']['present'] is True" \
        "a failed ps still reports the panel as present"
    check "$WORK/procs-fail.out" "'cannot read' in (d['panels']['processes']['error'] or '')" \
        "carrying the error rather than an empty list"
fi
rm -f "$WORK/bin/ps"

sed 's/^enabled = true$/enabled = false/' "$WORK/procs.toml" >"$WORK/procs-off.toml"
if dump "$WORK/procs-off.toml" "$WORK/procs-off.out"; then
    check "$WORK/procs-off.out" "d['panels']['processes']['present'] is False" \
        "switching it off reports the panel absent"
    check "$WORK/procs-off.out" "'not shown' in (d['panels']['processes']['reason'] or '')" \
        "and says so rather than showing nothing outside the lanes"
fi

section "a lane held by a process that is alive but doing nothing"
# Lane 1's holder is alive but blocked at no CPU. Lane 2 is slow but burning CPU,
# past the same mark. Lane 3's client waits while a shared compiler server's child
# compiles its unit, matched by its metadata and out-dir.
WEDGED=$(live_pid)
BUSY=$(live_pid)
SERVED=$(live_pid)
printf '%s\n%s\nios-xcframework\n/repo/wt/w\nfeat/w\n' "$WEDGED" "$(($(date +%s) - 4000))" >"$SLOTS/slot-1"
printf '%s\n%s\ncargo-test\n/repo/wt/b\nfeat/b\n' "$BUSY" "$(($(date +%s) - 4000))" >"$SLOTS/slot-2"
printf '%s\n%s\nios-ffi ios-dev\n/repo/wt/s\nfeat/s\n' "$SERVED" "$(($(date +%s) - 4000))" >"$SLOTS/slot-3"
QUEUED=$(live_pid)
printf '%s\n%s\nios-ffi ios-dev\n/repo/wt/q\nfeat/q\n' "$QUEUED" "$(($(date +%s) - 4000))" >"$SLOTS/slot-4"

cat >"$WORK/ps-wedge.txt" <<EOF
  PID  PPID  %CPU     ELAPSED      TIME    RSS COMMAND
    1     0   0.1 40-02:00:00   0:10.00  12000 /sbin/launchd
$WEDGED     1   0.0    01:06:40   0:00.40  20000 bash scripts/build-slot.sh run --label ios-xcframework -- cargo build
 5100 $WEDGED   0.0    01:06:39   0:31.20  90000 /Users/dev/.cargo/bin/cargo build --release
 5200  5100   0.0    01:06:30   0:00.01  30000 /opt/homebrew/bin/sccache /Users/dev/.rustup/bin/rustc --crate-name rocket_core
$BUSY     1   0.0    01:06:40   0:00.40  20000 bash scripts/build-slot.sh run --label cargo-test -- cargo test
 6100 $BUSY   3.5    01:06:39   9:12.10  80000 /Users/dev/.cargo/bin/cargo test --workspace
 6200  6100  98.0    01:06:30  12:00.00 900000 /Users/dev/.rustup/bin/rustc --crate-name rocket_api
$SERVED     1   0.0    01:06:40   0:00.40  20000 bash scripts/build-slot.sh run --label ios-ffi ios-dev -- scripts/build-ffi.sh
 7100 $SERVED   0.0    01:06:39   0:20.00  80000 /Users/dev/.cargo/bin/cargo build --target aarch64-apple-ios-sim -p rocket-ffi
 7200  7100   0.0    00:01:10   0:00.01  30000 /opt/homebrew/bin/sccache /Users/dev/.rustup/bin/rustc --crate-name rocket_core -C metadata=aaa111 --out-dir /repo/wt/s/target/ios/deps
 8000     1   0.2 2-00:00:00   1:00.00  60000 /opt/homebrew/bin/sccache
 8100  8000 185.0    00:01:09   2:10.00 900000 /Users/dev/.rustup/bin/rustc --crate-name rocket_core -C metadata=aaa111 --out-dir /repo/wt/s/target/ios/deps
 8110  8100  40.0    00:00:05   0:02.00 100000 /usr/bin/ld -o /repo/wt/s/target/ios/x
 8200  8000  90.0    00:00:30   0:30.00 400000 /Users/dev/.rustup/bin/rustc --crate-name rocket_api -C metadata=bbb222 --out-dir /repo/wt/other/target/debug/deps
$QUEUED     1   0.0    01:06:40   0:00.40  20000 bash scripts/build-slot.sh run --label ios-ffi ios-dev -- scripts/build-ffi.sh
 9100 $QUEUED   0.0    01:06:39   0:20.00  80000 /Users/dev/.cargo/bin/cargo build --target aarch64-apple-ios -p rocket-ffi
 9200  9100   0.0    00:00:40   0:00.01  30000 /opt/homebrew/bin/sccache /Users/dev/.rustup/bin/rustc --crate-name rocket_core -C metadata=ccc333 --out-dir /repo/wt/q/target/ios/deps
EOF

cat >"$WORK/bin/ps" <<EOF
#!/usr/bin/env bash
cat "$WORK/ps-wedge.txt"
EOF
chmod +x "$WORK/bin/ps"

cat >"$WORK/wedge.toml" <<EOF
name = "board-wedge"
repo_root = "$REPO"

[[pools]]
kind = "slots"
name = "build lanes"
dir = "$SLOTS"
total = 4
reserve = 1
long_hold_seconds = 1800

[processes]
enabled = true
alert_unslotted = 99
EOF

if dump "$WORK/wedge.toml" "$WORK/wedge.out"; then
    # Keyed by pool, since lane 1 exists in every pool.
    ACT="d['panels']['processes']['data']['lane_activity']['build lanes']"
    W="{k: v for k, v in $ACT.items() if v['wedged']}"
    check "$WORK/wedge.out" "'1' in $W" \
        "a lane past its mark whose whole tree is idle is reported wedged"
    check "$WORK/wedge.out" "'2' not in $W" \
        "a lane past its mark that is burning CPU is not, however slow it is"
    check "$WORK/wedge.out" "'3' not in $W" \
        "a lane whose compile the sccache server runs for it is not wedged"
    check "$WORK/wedge.out" "${ACT}['3']['cpu_percent'] == 225.0 and ${ACT}['3']['processes'] == 5" \
        "and is credited that compile and its linker, but not another build's"
    check "$WORK/wedge.out" "'4' not in $W and ${ACT}['4']['served']" \
        "a lane whose compile is queued at a busy sccache server is waiting, not wedged"
    check "$WORK/wedge.out" "not ${ACT}['1']['served']" \
        "while a client naming no unit is not taken to be served"
    A="$ACT"
    check "$WORK/wedge.out" "'2' in $A and ${A}['2']['cpu_percent'] > 100" \
        "every held lane is measured, so a busy one reports what it is burning"
    check "$WORK/wedge.out" "${W}['1']['idle_name'] == 'sccache'" \
        "the deepest idle process is named, since that is the one to kill"
    check "$WORK/wedge.out" "${W}['1']['idle_depth'] == 2" \
        "and it is the grandchild, never the wrapper holding the lane"
    check "$WORK/wedge.out" "${W}['1']['processes'] == 3 and ${W}['1']['cpu_seconds'] < 40" \
        "the whole tree is measured, and its accumulated CPU time reported"
fi

rm -f "$WORK/bin/ps" "$SLOTS/slot-1" "$SLOTS/slot-2" "$SLOTS/slot-3" "$SLOTS/slot-4"

section "how long a lane's label typically takes"
# Progress is drawn against how long the label's recent holds took. A label whose
# samples disagree too much is `broad` and shows its range instead. The shared log
# is put back afterwards, since a later section reads its earlier records.
cp "$SLOTS/history.log" "$WORK/history.log.orig"
cat >"$SLOTS/history.log" <<'EOF'
2026-07-26T10:00:00 acquire pid=101 slot=1 prio=normal wait=2s label=ktlint branch=feat/a
2026-07-26T10:05:00 release pid=101 slot=1 hold=300s label=ktlint
2026-07-26T10:10:00 release pid=102 slot=1 hold=100s label=ktlint
2026-07-26T10:20:00 release pid=103 slot=1 hold=200s label=ktlint
2026-07-26T10:30:00 release pid=104 slot=2 hold=60s label=detekt
2026-07-26T10:40:00 giveup pid=105 prio=high waited=1800s rank=4 label=detekt
2026-07-26T10:50:00 release pid=106 slot=2 hold=?s label=detekt
2026-07-26T11:00:00 release pid=107 slot=3 hold=900s label=ios-test latest
2026-07-26T11:10:00 release pid=108 slot=1 hold=9s label=gradle assembleDebug
2026-07-26T11:20:00 release pid=109 slot=1 hold=246s label=gradle assembleDebug
2026-07-26T11:30:00 release pid=110 slot=2 hold=50s label=rust clippy
2026-07-26T11:40:00 release pid=111 slot=2 hold=200s label=rust clippy
this line is torn and carries no timestamp
EOF

TYP=$(python3 - <<PYEOF 2>&1
import json, sys
sys.path.insert(0, "$BOARD")
from pullman.providers.slots import parse_history_line, typical_holds
events = [e for e in (parse_history_line(l) for l in open("$SLOTS/history.log")) if e]
events.reverse()
print(json.dumps(typical_holds(events, 8)))
PYEOF
)
echo "$TYP" >"$WORK/typical.json"
if ! python3 -c "import json; json.load(open('$WORK/typical.json'))" 2>/dev/null; then
    fail "computing typical holds failed: $TYP"
else
    tcheck() {
        local expr="$1" what="$2" got
        got=$(python3 -c '
import json, sys
d = json.load(open(sys.argv[1]))
print(eval(sys.argv[2]))' "$WORK/typical.json" "$expr" 2>&1)
        if [ "$got" = "True" ]; then pass "$what"; else fail "$what (got: $got)"; fi
    }
    tcheck "d['ktlint']['median'] == 200" "the typical hold is the median of the recent ones"
    tcheck "d['ktlint']['low'] == 100 and d['ktlint']['high'] == 300" \
        "with the range kept, since a cold build and a warm one differ by more than one number"
    tcheck "d['ktlint']['count'] == 3" "and the sample size, so the claim can be judged"
    tcheck "'detekt' not in d" \
        "a label with one usable hold makes no typical claim at all"
    tcheck "'ios-test latest' not in d" "and neither does a label with only one"
    tcheck "all(v['median'] > 0 for v in d.values())" "an unreadable hold is dropped, never counted as zero"
    tcheck "d['gradle assembleDebug']['broad'] is True" \
        "a label whose fastest and slowest holds are worlds apart claims no typical duration"
    tcheck "d['gradle assembleDebug']['low'] == 9 and d['gradle assembleDebug']['high'] == 246" \
        "keeping the range, which is what the row states in place of a delta from a middle"
    tcheck "d['ktlint']['broad'] is False" "while a label whose holds agree still claims one"
    tcheck "d['rust clippy']['broad'] is False" \
        "and the limit is a ceiling on the ratio, so holds exactly that far apart still agree"
fi

# A giveup never got a lane, so its wait is never read as a hold.
tcheck2=$(python3 - <<PYEOF 2>&1
import sys
sys.path.insert(0, "$BOARD")
from pullman.providers.slots import parse_history_line, typical_holds
events = [e for e in (parse_history_line(l) for l in open("$SLOTS/history.log")) if e]
events.reverse()
print(any(v.get("high", 0) >= 1800 for v in typical_holds(events, 8).values()))
PYEOF
)
if [ "$tcheck2" = "False" ]; then
    pass "a giveup is a wait, not a hold, and never enters a typical"
else
    fail "a giveup leaked into a typical duration (got: $tcheck2)"
fi

if dump "$WORK/wedge.toml" "$WORK/typical.out"; then
    check "$WORK/typical.out" "d['panels']['history']['data']['typical']['ktlint']['median'] == 200" \
        "the snapshot carries the typicals the lane rows draw their bars against"
    check "$WORK/typical.out" \
        "d['panels']['history']['data']['typical']['gradle assembleDebug']['broad'] is True" \
        "and carries the refusal with them, so /api/history is honest to every consumer"
    check "$WORK/typical.out" "'events' not in d['panels']['history']['data']" \
        "and not the thousand raw events, which no panel draws"
    check "$WORK/typical.out" "d['panels']['history']['data']['events_read'] > 0" \
        "while still reporting how much of the log was read"
fi

# The window is a line count, so a busy pool shortens it. The default must still
# reach a label that runs only a few times a week.
{
    for i in $(seq 1 1200); do
        printf '2026-07-27T12:00:00 release pid=%s slot=1 hold=90s label=gradle assembleDebug\n' "$i"
    done
} >"$WORK/noise.log"
{
    echo "2026-07-26T09:00:00 release pid=901 slot=1 hold=400s label=rust coverage floors"
    echo "2026-07-26T09:30:00 release pid=902 slot=1 hold=700s label=rust coverage floors"
    cat "$WORK/noise.log"
} >"$SLOTS/history.log"

if dump "$WORK/wedge.toml" "$WORK/window.out"; then
    WTYP="d['panels']['history']['data']['typical']"
    check "$WORK/window.out" "'rust coverage floors' in $WTYP" \
        "a label buried under a busier one's thousand records still has a typical"
    check "$WORK/window.out" "${WTYP}['rust coverage floors']['median'] == 550" \
        "and it is that label's own holds, not the pool's long-hold mark standing in"
    check "$WORK/window.out" "${WTYP}['gradle assembleDebug']['median'] == 90" \
        "while a label already holding its full sample keeps exactly the newest records"
fi
mv "$WORK/history.log.orig" "$SLOTS/history.log"

section "which pull request a queued build belongs to"
ORIGIN_SLOTS="$WORK/slots-origin"
mkdir -p "$ORIGIN_SLOTS"
O_MATCHED=$(live_pid)
O_UNMATCHED=$(live_pid)
O_BARE=$(live_pid)
NOW_TS=$(date +%s)
printf '%s\n%s\nktlint\n0\n/repo/.claude/worktrees/opacity-lock\nfeat/stack-layer-opacity-lock\n3\nv=2\n' \
    "$O_MATCHED" "$((NOW_TS - 300))" >"$ORIGIN_SLOTS/wait-$O_MATCHED"
# A seven-line ticket: no format marker, but the origin fields are all there.
printf '%s\n%s\ndetekt\n0\n/repo/.claude/worktrees/no-pr-yet\nfix/branch-with-no-pull-request\n3\n' \
    "$O_UNMATCHED" "$((NOW_TS - 200))" >"$ORIGIN_SLOTS/wait-$O_UNMATCHED"
# Caught mid-write: a pid and an arrival, and nothing about where it came from.
printf '%s\n%s\n' "$O_BARE" "$((NOW_TS - 100))" >"$ORIGIN_SLOTS/wait-$O_BARE"

cat >"$WORK/origin.json" <<EOF
[{"number":2866,"title":"feat: per-layer opacity lock survives a restart",
  "url":"https://example.invalid/2866","headRefName":"feat/stack-layer-opacity-lock",
  "headRefOid":"abc123","isDraft":false,"author":{"login":"dev"},
  "createdAt":"2026-07-20T00:00:00Z","updatedAt":"2026-07-24T00:00:00Z",
  "mergeable":"MERGEABLE","mergeStateStatus":"CLEAN","labels":[],"additions":1,"deletions":0,
  "statusCheckRollup":[]}]
EOF

cat >"$WORK/origin.toml" <<EOF
name = "board-origin"
repo_root = "$REPO"

[github]
repo = "owner/name"
trunk = "main"
cache_seconds = 0

[[pools]]
kind = "slots"
name = "build lanes"
dir = "$ORIGIN_SLOTS"
total = 4
reserve = 1
EOF

if BOARD_TEST_GH_JOIN="$WORK/origin.json" dump "$WORK/origin.toml" "$WORK/origin.out"; then
    Q="{w['pid']: w for w in d['panels']['lanes']['data']['waiters']}"
    check "$WORK/origin.out" "d['branch_prs']['feat/stack-layer-opacity-lock']['number'] == 2866" \
        "a branch with an open pull request is joined to it"
    check "$WORK/origin.out" "'fix/branch-with-no-pull-request' not in d['branch_prs']" \
        "a branch with no open pull request is simply absent from the join"
    check "$WORK/origin.out" \
        "${Q}[$O_MATCHED]['worktree'].endswith('opacity-lock') and ${Q}[$O_MATCHED]['branch'] == 'feat/stack-layer-opacity-lock'" \
        "a queued ticket carries the worktree and branch its row shows"
    check "$WORK/origin.out" \
        "${Q}[$O_UNMATCHED]['branch'] == 'fix/branch-with-no-pull-request' and ${Q}[$O_UNMATCHED]['format_version'] == 1" \
        "a ticket from an older script still carries its origin, it only lacks the format marker"
    check "$WORK/origin.out" \
        "${Q}[$O_BARE]['worktree'] is None and ${Q}[$O_BARE]['branch'] is None" \
        "and a ticket that never recorded them reports neither, for the row to say so"
    check "$WORK/origin.out" \
        "d['branch_prs']['feat/stack-layer-opacity-lock']['url'].startswith('https://')" \
        "the join carries the url the row links to"
fi

section "the HTTP surface refuses what it should"
PORT=$(free_port)
cat >"$WORK/serve.toml" <<EOF
name = "board-serve"
repo_root = "$REPO"

[[pools]]
kind = "slots"
name = "build lanes"
dir = "$SLOTS"
total = 4
reserve = 1
control = "$FIXTURES/slot-control.sh"
EOF

# Normalised, since `$WORK` carries a doubled slash and the prefix checks compare paths.
SERVE_STATE="$(cd "$WORK" && pwd)/serve-state"
# A real server, so the sandbox is checked again right before it starts.
assert_isolated
SLOT_CONTROL_DIR="$SLOTS" python3 "$BOARD" --config "$WORK/serve.toml" \
    --state-dir "$SERVE_STATE" --port "$PORT" --no-open >"$WORK/serve.log" 2>&1 &
SERVER_PID=$!
# Off the job table, so killing it in cleanup prints nothing.
disown "$SERVER_PID" 2>/dev/null || true

TOKEN=""
for _ in $(seq 1 300); do
    TOKEN=$(sed -n 's/.*[?]t=\([A-Za-z0-9_-]*\).*/\1/p' "$WORK/serve.log" | head -1)
    [ -z "$TOKEN" ] || break
    sleep 0.2
done
if [ -z "$TOKEN" ]; then
    fail "the board did not start: $(head -5 "$WORK/serve.log")"
else
    code() { bounded 30 curl -s -o /dev/null -w '%{http_code}' "$@"; }
    body() { bounded 30 curl -s "$@"; }
    URL="http://127.0.0.1:$PORT"

    [ "$(code "$URL/api/state")" = "401" ] \
        && pass "a request with no token is refused" || fail "a tokenless request was served"
    [ "$(code -H "X-Board-Token: not-the-token" "$URL/api/state")" = "401" ] \
        && pass "a request with the wrong token is refused" || fail "a wrong token was accepted"
    [ "$(code -H "X-Board-Token: $TOKEN" "$URL/api/state")" = "200" ] \
        && pass "a request with the token is served" || fail "the correct token was refused"
    [ "$(code -H "X-Board-Token: $TOKEN" "$URL/")" = "200" ] \
        && pass "the page itself is served" || fail "the page is not served"

    # Other tools find a running board through its lock file, so its fields are a contract.
    LOCK_OUT=$(python3 - "$SERVE_STATE/board.lock" "$REPO" "$URL" "$BOARD" "$WORK/serve.toml" <<'PY'
import json, os, pathlib, sys
held = json.loads(pathlib.Path(sys.argv[1]).read_text())
print("keys", sorted(held))
print("name", held["name"])
print("root", held["root"] == str(pathlib.Path(sys.argv[2]).resolve()))
print("pid", isinstance(held["pid"], int) and held["pid"] != os.getpid())
print("url", held["url"].startswith(sys.argv[3] + "/?t="))
print("home", held["home"] == held["launch_home"] == str(pathlib.Path(sys.argv[4]).resolve()))
print("config", pathlib.Path(held["config"]).samefile(sys.argv[5]))
PY
)
    [ "$(echo "$LOCK_OUT" | sed -n 1p)" = "keys ['config', 'home', 'launch_home', 'name', 'pid', 'root', 'started_at', 'url']" ] \
        && pass "board.lock holds the pid, start time, URL, board name, repo root, code home and config" \
        || fail "board.lock fields: $LOCK_OUT"
    [ "$(echo "$LOCK_OUT" | sed -n '2,7p' | tr '\n' ' ')" = "name board-serve root True pid True url True home True config True " ] \
        && pass "and each names this board: its name, its main checkout, its URL, its code and its config" \
        || fail "board.lock values: $LOCK_OUT"
    bounded 30 curl -s -D - -o /dev/null -H "X-Board-Token: $TOKEN" "$URL/" | tr -d '\r' \
        | contains -iE '^server: pullman ?$' \
        && pass "the server names itself Pullman" || fail "the Server header does not say Pullman"

    # The page loads only this board's scripts, so script smuggled into the markup never runs.
    PAGE_HEADERS=$(bounded 30 curl -s -D - -o /dev/null -H "X-Board-Token: $TOKEN" "$URL/" | tr -d '\r')
    CSP=$(printf '%s\n' "$PAGE_HEADERS" | sed -n 's/^[Cc]ontent-[Ss]ecurity-[Pp]olicy: //p')
    case "; $CSP;" in
        *"; script-src 'self';"*"; object-src 'none';"*"; frame-ancestors 'none';"*)
            pass "the page carries a Content-Security-Policy that allows only its own scripts" ;;
        *) fail "the page's Content-Security-Policy is missing or loose (got: $CSP)" ;;
    esac
    case "; $CSP;" in
        *"; img-src 'self' https://avatars.githubusercontent.com https://camo.githubusercontent.com "*"; connect-src 'self';"*)
            pass "images load from the board and GitHub's own hosts, and data only from the board" ;;
        *) fail "the page's image or data sources are wrong (got: $CSP)" ;;
    esac
    case "$CSP" in
        *"*"*) fail "the policy holds a wildcard (got: $CSP)" ;;
        *) pass "and no host is a wildcard" ;;
    esac
    ASSETS=$(body -H "X-Board-Token: $TOKEN" "$URL/" | sed -nE 's/^ *<(script src|link rel="stylesheet" href)="([^"]*)".*/\2/p')
    ASSET_BAD=""
    for asset in $ASSETS; do
        want="text/javascript"
        case "$asset" in *.css) want="text/css" ;; esac
        got=$(bounded 30 curl -s -o /dev/null -w '%{http_code} %{content_type}' \
            -H "X-Board-Token: $TOKEN" "$URL/$asset")
        case "$got" in "200 $want"*) ;; *) ASSET_BAD="$ASSET_BAD $asset ($got)" ;; esac
    done
    [ -n "$ASSETS" ] && [ -z "$ASSET_BAD" ] \
        && pass "every script and stylesheet the page names is served with its type" \
        || fail "page assets not served right:${ASSET_BAD:- the page names none}"
    [ "$(code -H "X-Board-Token: $TOKEN" "$URL/js/fixture.js")" = "200" ] \
        && pass "the fixture's script is served for the page to fetch on demand" \
        || fail "the fixture's script is not served"
    [ "$(code "$URL/js/core.js")" = "401" ] \
        && pass "a page script needs the token like the page itself" \
        || fail "a page script was served without the token"
    ASSET_LEAK=""
    for probe in /js/../server.py /js/..%2fserver.py /vendor/../../server.py /js/../board.css \
        /index.html /tests/fixtures/load-page.js /js/missing.js /web/js/core.js; do
        got=$(code --path-as-is -H "X-Board-Token: $TOKEN" "$URL$probe")
        [ "$got" = "404" ] || ASSET_LEAK="$ASSET_LEAK $probe ($got)"
    done
    [ -z "$ASSET_LEAK" ] \
        && pass "only the page's own assets are served, never a path that walks out of them" \
        || fail "a path outside the page's assets was answered:$ASSET_LEAK"

    # Every PR view mounts its terminal from the session list, so it must not error.
    SESS_BODY=$(body -H "X-Board-Token: $TOKEN" "$URL/api/sessions?pr=999")
    case "$SESS_BODY" in
        *'"sessions"'*) pass "the session list answers, so views can mount their terminal" ;;
        *) fail "the session list is broken, so every view mounts nothing: $SESS_BODY" ;;
    esac

    # A token in the URL is exchanged for a cookie and bounced to a clean address, so
    # the secret leaves the address bar and history.
    JAR="$WORK/cookies.txt"
    rm -f "$JAR"
    [ "$(code -c "$JAR" "$URL/?t=$TOKEN")" = "302" ] \
        && pass "a token in the URL is redirected rather than served" \
        || fail "a token in the URL was served instead of exchanged"
    COOKIE_HEADERS=$(bounded 30 curl -s -D - -o /dev/null "$URL/?t=$TOKEN" | tr -d '\r')
    printf '%s' "$COOKIE_HEADERS" | contains -i 'Set-Cookie:.*HttpOnly' \
        && pass "the cookie is HttpOnly, so page scripts cannot read it" \
        || fail "the session cookie is reachable from JavaScript"
    printf '%s' "$COOKIE_HEADERS" | contains -i 'Set-Cookie:.*SameSite=Strict' \
        && pass "the cookie is SameSite=Strict, so another site never sends it" \
        || fail "the session cookie is sent cross-site"
    printf '%s' "$COOKIE_HEADERS" | contains -e "$TOKEN" \
        && fail "the raw token was handed to the browser" \
        || pass "the cookie is derived, so the token itself never leaves the process"
    [ "$(code -b "$JAR" "$URL/api/state")" = "200" ] \
        && pass "the cookie alone authenticates, with no token in the URL" \
        || fail "the session cookie was not accepted"
    [ "$(code -H "Cookie: pullman_board_test=not-the-session" "$URL/api/state")" = "401" ] \
        && pass "a forged session cookie is refused" || fail "a wrong cookie was accepted"
    [ "$(code -H "Host: attacker.example" -H "X-Board-Token: $TOKEN" "$URL/api/state")" = "403" ] \
        && pass "a foreign Host is refused, which is what closes DNS rebinding" \
        || fail "a foreign Host header was accepted"
    [ "$(code -X POST -H "Content-Type: application/json" -H "Origin: http://attacker.example" \
        -H "X-Board-Token: $TOKEN" -d '{}' "$URL/api/refresh")" = "403" ] \
        && pass "a POST from a foreign Origin is refused" || fail "a foreign Origin was accepted"
    [ "$(code -X POST -H "Content-Type: application/x-www-form-urlencoded" \
        -H "X-Board-Token: $TOKEN" -d 'a=1' "$URL/api/refresh")" = "403" ] \
        && pass "a form-encoded POST is refused, so a cross-origin form cannot reach it" \
        || fail "a form-encoded POST was accepted"

    BODY=$(body -X POST -H "Content-Type: application/json" -H "X-Board-Token: $TOKEN" \
        -d '{"pid":"1; rm -rf /","arrival":"1","priority":"high"}' "$URL/api/reprioritize")
    case "$BODY" in
        *"pid must be a process id"*) pass "a pid that is not a pid is refused before anything is run" ;;
        *) fail "a malformed pid was not refused (got: $BODY)" ;;
    esac
    BODY=$(body -X POST -H "Content-Type: application/json" -H "X-Board-Token: $TOKEN" \
        -d '{"pid":"1","arrival":"1","priority":"urgent"}' "$URL/api/reprioritize")
    case "$BODY" in
        *"priority must be one of"*) pass "a priority outside the literal set is refused" ;;
        *) fail "an unknown priority was not refused (got: $BODY)" ;;
    esac

    # Only refusals are asserted, since the accepting path opens a Finder window.
    BODY=$(body -X POST -H "Content-Type: application/json" -H "X-Board-Token: $TOKEN" \
        -d '{"path":"relative/path"}' "$URL/api/reveal")
    case "$BODY" in
        *"only absolute paths"*) pass "a relative path is refused, since the board cannot know what it is relative to" ;;
        *) fail "a relative path was not refused (got: $BODY)" ;;
    esac
    BODY=$(body -X POST -H "Content-Type: application/json" -H "X-Board-Token: $TOKEN" \
        -d '{"path":"/does/not/exist/9f2c1a"}' "$URL/api/reveal")
    case "$BODY" in
        *"does not exist"*) pass "a path that is not there is refused rather than handed to open" ;;
        *) fail "a missing path was not refused (got: $BODY)" ;;
    esac
    # A `~/` path is expanded rather than refused as relative.
    BODY=$(body -X POST -H "Content-Type: application/json" -H "X-Board-Token: $TOKEN" \
        -d '{"path":"~/does-not-exist-9f2c1a/x"}' "$URL/api/reveal")
    case "$BODY" in
        *"$HOME/does-not-exist-9f2c1a/x does not exist"*) pass "a path under the home folder written with a tilde is expanded, not refused" ;;
        *) fail "a tilde path was not expanded (got: $BODY)" ;;
    esac
    BODY=$(body -X POST -H "Content-Type: application/json" -H "X-Board-Token: $TOKEN" \
        -d '{"path":""}' "$URL/api/reveal")
    case "$BODY" in
        *"no path to show"*) pass "an empty path is refused" ;;
        *) fail "an empty path was not refused (got: $BODY)" ;;
    esac
    [ "$(code -X POST -H "Content-Type: application/json" -d '{"path":"/tmp"}' "$URL/api/reveal")" = "401" ] \
        && pass "revealing a path needs the token like every other write" \
        || fail "a tokenless reveal was accepted"

    # The clipboard belongs to whoever runs the suite, so only the answer's shape is asserted.
    BODY=$(body -H "X-Board-Token: $TOKEN" "$URL/api/clipboard/files")
    case "$BODY" in
        *'"paths"'*) pass "the board answers what the pasteboard holds, whatever that is" ;;
        *) fail "the clipboard endpoint named no paths (got: $BODY)" ;;
    esac
    [ "$(code "$URL/api/clipboard/files")" = "401" ] \
        && pass "reading the clipboard needs the token, like every other route" \
        || fail "a tokenless clipboard read was accepted"

    # The page reads only `res.ok`, so a refusal it may insist past says so in the body.
    BODY=$(body -X POST -H "Content-Type: application/json" -H "X-Board-Token: $TOKEN" \
        -d '{"pr":"999999","action":"reopen-converge","attach":false}' "$URL/api/session")
    case "$BODY" in
        *'"retry"'*) fail "a refusal nobody may override offered a retry: $BODY" ;;
        *) pass "an ordinary refusal carries no retry, so the page cannot re-offer it" ;;
    esac

    BODY=$(body -X POST -H "Content-Type: application/json" -H "X-Board-Token: $TOKEN" \
        -d '{"pr":"999999","action":"reopen-converge","attach":false}' "$URL/api/session")
    case "$BODY" in
        *"no saved conversation to bring back"*)
            pass "bringing back a session nobody saved is refused, not faked" ;;
        *) fail "a reopen with no conversation was not refused (got: $BODY)" ;;
    esac
    # A list of kinds, since converge also mints a fresh conversation on every press.
    BODY=$(body -H "X-Board-Token: $TOKEN" "$URL/api/resumable?pr=999999")
    case "$BODY" in
        *'"resumable":{}'*)
            pass "the endpoint says when there is nothing to bring back" ;;
        *) fail "the endpoint did not report resumability (got: $BODY)" ;;
    esac
    SAVED_CID=5e55a0d1-0099-4abc-8def-000000000099
    mkdir -p "$HOME/.claude/projects/saved"
    printf '%s\n' "{\"cwd\":\"$HOME\",\"type\":\"user\",\"uuid\":\"u-1\",\"message\":{\"role\":\"user\",\"content\":\"Why does it stall?\"}}" \
        > "$HOME/.claude/projects/saved/$SAVED_CID.jsonl"
    PYTHONPATH="$BOARD" python3 -c "from pathlib import Path
from pullman import state, workflow
state.adopt(Path('$SERVE_STATE'))
workflow.set_claude_id('999998', 'main', '$SAVED_CID')"
    SAVED_NAME=$(body -H "X-Board-Token: $TOKEN" "$URL/api/saved?pr=999998&kind=main" \
        | python3 -c 'import json, sys; print(json.load(sys.stdin)["session"])')
    PYTHONPATH="$BOARD" python3 -c "from pathlib import Path
from pullman import agent_driver, state
state.adopt(Path('$SERVE_STATE'))
agent_driver.save_meta('$SAVED_NAME', {'conversation': '$SAVED_CID', 'mode': {'permission_mode': 'plan'}, 'model': 'opus', 'model_picked': True, 'effort': 'high', 'effort_picked': True})"
    BODY=$(body -H "X-Board-Token: $TOKEN" "$URL/api/saved?pr=999998&kind=main")
    TERMINAL=$(body -H "X-Board-Token: $TOKEN" "$URL/api/saved?pr=999998&kind=main&cols=80")
    NONE=$(body -H "X-Board-Token: $TOKEN" "$URL/api/saved?pr=999998&kind=converge")
    case "$BODY|$TERMINAL|$NONE" in
        *'"events":['*'Why does it stall?'*'"state":"exited"'*'"model":"opus","effort":"high","mode":{"permission_mode":"plan"}'*'|{"agent":"claude","text":'*'Why does it stall?'*'|{"error":"there is no saved conversation"}')
            pass "a saved conversation is served as events, with the model, effort and mode it comes back on, or as terminal text, and one that is not there is refused" ;;
        *) fail "the saved conversation came back wrong (got: $BODY | $TERMINAL | $NONE)" ;;
    esac
    PYTHONPATH="$BOARD" python3 -c "from pathlib import Path
from pullman import agent_driver, state
state.adopt(Path('$SERVE_STATE'))
agent_driver.save_meta('$SAVED_NAME', {**agent_driver.load_meta('$SAVED_NAME'), 'effort': None})"
    BODY=$(body -H "X-Board-Token: $TOKEN" "$URL/api/saved?pr=999998&kind=main")
    case "$BODY" in
        *'"effort":null'*) pass "a saved conversation put back to the agent's own effort names no level" ;;
        *) fail "the agent's own effort came back wrong (got: $BODY)" ;;
    esac

    HIST=$(body -H "X-Board-Token: $TOKEN" "$URL/api/history?n=20")
    case "$HIST" in
        *'"event":"acquire"'*) pass "the history endpoint parses the lane log" ;;
        *) fail "the history endpoint returned no events (got: ${HIST:0:200})" ;;
    esac
    case "$HIST" in
        *'"label":"roborazzi verify"'*) pass "and keeps a spaced label whole across the wire" ;;
        *) fail "the history endpoint mangled a spaced label (got: ${HIST:0:200})" ;;
    esac

    # Both requests must land in one TTL window of the fastest panel, so the pair is
    # retried and one 304 proves the mechanism.
    ETAG_304=""
    for _ in $(seq 1 12); do
        ETAG=$(bounded 30 curl -s -D- -o /dev/null -H "X-Board-Token: $TOKEN" "$URL/api/state" \
            | tr -d '\r' | sed -n 's/^[Ee][Tt][Aa][Gg]: //p')
        [ -n "$ETAG" ] || continue
        if [ "$(code -H "X-Board-Token: $TOKEN" -H "If-None-Match: $ETAG" "$URL/api/state")" = "304" ]; then
            ETAG_304="$ETAG"
            break
        fi
    done
    if [ -n "$ETAG_304" ]; then
        pass "an unchanged snapshot answers 304, so an idle board costs nothing"
    else
        fail "the ETag never produced a 304 over twelve attempts (last etag: ${ETAG:-none})"
    fi

    section "reprioritize, end to end against a real waiter"
    ARRIVAL=$(sed -n 2p "$SLOTS/wait-$W_HIGH")
    RESP=$(body -X POST -H "Content-Type: application/json" -H "X-Board-Token: $TOKEN" \
        -d "{\"pid\":\"$W_HIGH\",\"arrival\":\"$ARRIVAL\",\"priority\":\"normal\"}" "$URL/api/reprioritize")
    case "$RESP" in
        *'"ok":true'*) pass "a valid reprioritize is carried out" ;;
        *) fail "a valid reprioritize was refused (got: $RESP)" ;;
    esac
    # 0 is the control script's rank for normal, which is what it stores.
    [ "$(sed -n 4p "$SLOTS/wait-$W_HIGH")" = "0" ] \
        && pass "and the ticket on disk carries the new priority" \
        || fail "the ticket was not rewritten (line 4 is $(sed -n 4p "$SLOTS/wait-$W_HIGH"))"

    RESP=$(body -X POST -H "Content-Type: application/json" -H "X-Board-Token: $TOKEN" \
        -d "{\"pid\":\"$W_HIGH\",\"arrival\":\"1\",\"priority\":\"high\"}" "$URL/api/reprioritize")
    case "$RESP" in
        *'"ok":false'*) pass "a wrong arrival is refused: the compare-and-swap holds through the board" ;;
        *) fail "a stale arrival should be refused (got: $RESP)" ;;
    esac
    RESP=$(body -X POST -H "Content-Type: application/json" -H "X-Board-Token: $TOKEN" \
        -d "{\"pid\":\"$W_NORMAL\",\"arrival\":\"$(sed -n 2p "$SLOTS/wait-$W_NORMAL")\",\"priority\":\"high\"}" \
        "$URL/api/reprioritize")
    case "$RESP" in
        *'"ok":false'*) pass "a waiter running an older control script is refused, not silently reordered" ;;
        *) fail "a version-1 ticket should be refused (got: $RESP)" ;;
    esac

    # -- dropped files ----------------------------------------------------
    # A browser hands over a dropped file's bytes but not its path, so the bytes are
    # posted here and the answer is where they were put.
    printf 'the log line that matters\n' >"$WORK/dropped.txt"
    RESP=$(body -X POST -H "Content-Type: application/octet-stream" -H "X-Board-Token: $TOKEN" \
        --data-binary "@$WORK/dropped.txt" "$URL/api/drop?name=dropped.txt")
    STORED=$(printf '%s' "$RESP" | sed -n 's/.*"path": *"\([^"]*\)".*/\1/p')
    if [ -z "$STORED" ]; then
        fail "a dropped file was not stored (got: $RESP)"
    else
        [ "$(cat "$STORED")" = "the log line that matters" ] \
            && pass "a dropped file is stored, and the path answers with its bytes" \
            || fail "the stored file does not hold what was sent"
        # The name survives, and the directory around it keeps two drops of one name apart.
        [ "$(basename "$STORED")" = "dropped.txt" ] \
            && pass "and it keeps the name it was dropped under" \
            || fail "the name was not kept (stored at $STORED)"
        case "$STORED" in
            "$SERVE_STATE"/*) pass "and it lands inside the board's own state directory" ;;
            *) fail "a drop landed outside the state directory: $STORED" ;;
        esac
    fi

    printf '\211PNG' >"$WORK/shot.png"
    while read -r NAME TYPE; do
        SHOT=$(body -X POST -H "Content-Type: application/octet-stream" -H "X-Board-Token: $TOKEN" \
            --data-binary "@$WORK/shot.png" "$URL/api/drop?name=$NAME" | sed -n 's/.*"path": *"\([^"]*\)".*/\1/p')
        OUT=$(curl -s -D - -o "$WORK/shot.back" -H "X-Board-Token: $TOKEN" -G --data-urlencode "path=$SHOT" "$URL/api/drop" | tr -d '\r')
        if cmp -s "$WORK/shot.png" "$WORK/shot.back" && printf '%s\n' "$OUT" | contains -ix "content-type: $TYPE" \
            && [ "$(echo "$OUT" | grep -ic '^cache-control:')" = "1" ] && printf '%s\n' "$OUT" | contains -i '^cache-control: private.*immutable'; then
            pass "a stored picture is served back as $TYPE, for the browser to keep"
        else
            fail "the stored picture $NAME was not served: $OUT"
        fi
    done <<'PICTURES'
shot.png image/png
IMG_8440.HEIC image/heic
scan.heif image/heif
pasted.tiff image/tiff
scan.tif image/tiff
PICTURES
    [ "$(code -H "X-Board-Token: $TOKEN" -G --data-urlencode "path=$STORED" "$URL/api/drop")" = "404" ] \
        && [ "$(body -H "X-Board-Token: $TOKEN" -G --data-urlencode "path=/etc/hosts" "$URL/api/drop/look")" = '{"gone":true}' ] \
        && pass "no other kind of file is served, and none the board did not store" \
        || fail "the board served a file it should refuse"
    body -H "X-Board-Token: $TOKEN" -G --data-urlencode "path=$STORED" "$URL/api/drop/look" | contains -F '"the log line that matters"' \
        && pass "a look at a stored log shows its last lines" || fail "a look at a stored log shows nothing"

    # The drop's name reaches a filesystem, so a traversal is refused.
    RESP=$(body -X POST -H "Content-Type: application/octet-stream" -H "X-Board-Token: $TOKEN" \
        --data-binary 'x' "$URL/api/drop?name=..%2F..%2F..%2Fescaped.txt")
    ESCAPED=$(printf '%s' "$RESP" | sed -n 's/.*"path": *"\([^"]*\)".*/\1/p')
    case "$ESCAPED" in
        "$SERVE_STATE"/*) pass "a traversal in the name cannot escape the state directory" ;;
        *) fail "a name traversal escaped to: $ESCAPED" ;;
    esac

    [ "$(code -X POST -H "Content-Type: application/octet-stream" -H "X-Board-Token: $TOKEN" \
        --data-binary '' "$URL/api/drop?name=empty.txt")" = "400" ] \
        && pass "an empty drop is refused" || fail "an empty drop was stored"

    # The cap is checked against the declared length before reading, declared over a
    # raw socket so nothing large is sent.
    OUT=$(python3 -c "
import socket
body = b'POST /api/drop?name=huge.bin HTTP/1.1\r\nHost: 127.0.0.1:$PORT\r\n'
body += b'Content-Type: application/octet-stream\r\nX-Board-Token: $TOKEN\r\n'
body += b'Content-Length: 1073741825\r\n\r\n'
s = socket.create_connection(('127.0.0.1', $PORT), timeout=10)
s.sendall(body)
print(s.recv(64).split()[1].decode())
" 2>&1)
    [ "$OUT" = "400" ] \
        && pass "an oversized drop is refused on its declared length, unread" \
        || fail "an oversized drop was not refused (got: $OUT)"

    # A large drop is stored whole, over several write chunks.
    head -c $((30 * 1024 * 1024 + 7)) /dev/urandom >"$WORK/big.bin"
    RESP=$(body -X POST -H "Content-Type: application/octet-stream" -H "X-Board-Token: $TOKEN" \
        --data-binary "@$WORK/big.bin" "$URL/api/drop?name=big.bin")
    STORED=$(printf '%s' "$RESP" | sed -n 's/.*"path": *"\([^"]*\)".*/\1/p')
    if [ -n "$STORED" ] && cmp -s "$WORK/big.bin" "$STORED"; then
        pass "a 30MB drop is stored byte for byte"
    else
        fail "a 30MB drop was not stored whole (got: $RESP)"
    fi
    rm -f "$WORK/big.bin"

    before=$(find "$SERVE_STATE" -path '*/drops/*' -name cut.bin | wc -l)
    OUT=$(python3 -c "
import socket
body = b'POST /api/drop?name=cut.bin HTTP/1.1\r\nHost: 127.0.0.1:$PORT\r\n'
body += b'Content-Type: application/octet-stream\r\nX-Board-Token: $TOKEN\r\n'
body += b'Content-Length: 5000\r\n\r\n' + b'x' * 10
s = socket.create_connection(('127.0.0.1', $PORT), timeout=10)
s.sendall(body)
s.shutdown(socket.SHUT_WR)
print(s.recv(64).split()[1].decode())
" 2>&1)
    after=$(find "$SERVE_STATE" -path '*/drops/*' -name cut.bin | wc -l)
    [ "$OUT" = "400" ] && [ "$before" -eq "$after" ] \
        && pass "a drop cut off early is refused and leaves no file" \
        || fail "a cut-off drop: status $OUT, cut.bin files $before -> $after"

    # The relaxed content type is scoped to this route. Elsewhere JSON keeps cross-origin forms out.
    [ "$(code -X POST -H "Content-Type: application/octet-stream" -H "X-Board-Token: $TOKEN" \
        -d '{}' "$URL/api/todo")" = "403" ] \
        && pass "and every other route still demands JSON" \
        || fail "octet-stream was accepted somewhere other than the drop route"

    # The backlog routes share the usual gates, plus one refusal of their own: the
    # subject becomes a filename.
    [ "$(code -H "X-Board-Token: $TOKEN" "$URL/api/backlog?subject=pr-1")" = "200" ] \
        && pass "a backlog reads back for a subject that names a session" \
        || fail "the backlog route did not answer"
    [ "$(code "$URL/api/backlog?subject=pr-1")" = "401" ] \
        && pass "and refuses a read with no token" \
        || fail "the backlog route answered without a token"
    [ "$(code -H "X-Board-Token: $TOKEN" "$URL/api/backlog?subject=../../etc/passwd")" = "400" ] \
        && pass "a subject outside its grammar is refused, never sanitised" \
        || fail "a traversal subject was not refused"
    [ "$(code -X POST -H "Content-Type: application/octet-stream" -H "X-Board-Token: $TOKEN" \
        -d '{}' "$URL/api/backlog")" = "403" ] \
        && pass "and a write to it demands JSON like every other route" \
        || fail "the backlog route took octet-stream"
    OUT=$(body -X POST -H "Content-Type: application/json" -H "X-Board-Token: $TOKEN" \
        -d '{"action":"add","subject":"pr-1","prompt":"run the gate"}' "$URL/api/backlog")
    echo "$OUT" | contains '"items"' \
        && pass "a write answers with the queue the store now holds" \
        || fail "the backlog write did not answer with its list: $OUT"
fi

section "the state directory is named, not derived"

# One named state directory gives the same answer from anywhere, says when it is
# empty, and strands nothing on the move.

STATE_HOME="$WORK/state-tests"
mkdir -p "$STATE_HOME"

state_py() {
    PYTHONPATH="$BOARD" python3 -c "
import pathlib
from pullman import state, todos, workflow
$1" 2>&1
}

OUT=$(state_py "
d = pathlib.Path('$STATE_HOME/plain')
r = state.adopt(d)
print('created', r.created)
print('empty-before', state.is_empty())
todos.add('write the thing')
workflow.set_claude_id('4242', 'review', 'conv-4242')
print('empty-after', state.is_empty())
print('todo', todos.load()[0]['prompt'])
print('id', workflow.claude_id('4242', 'review'))
print('layout', sorted(p.relative_to(d).as_posix() for p in d.rglob('*')))
")
[ "$(echo "$OUT" | sed -n 1p)" = "created True" ] \
    && pass "a directory that did not exist is created and reported as new" || fail "created: $OUT"
[ "$(echo "$OUT" | sed -n 2p)" = "empty-before True" ] \
    && pass "a directory holding nothing reports empty, so the page can say so" || fail "empty: $OUT"
[ "$(echo "$OUT" | sed -n 3p)" = "empty-after False" ] \
    && pass "and stops reporting empty once anything is stored" || fail "not empty: $OUT"
[ "$(echo "$OUT" | sed -n 4p)" = "todo write the thing" ] \
    && pass "saved prompts round-trip through the state directory" || fail "todo: $OUT"
[ "$(echo "$OUT" | sed -n 5p)" = "id conv-4242" ] \
    && pass "conversation ids round-trip through the state directory" || fail "id: $OUT"
case "$(echo "$OUT" | sed -n 6p)" in
    *"todos.json"*"workflow/pr-4242.json"*)
        pass "both stores land in the one directory, todos beside workflow" ;;
    *) fail "layout: $OUT" ;;
esac

# The store fails loudly rather than writing a second copy somewhere else.
OUT=$(PYTHONPATH="$BOARD" python3 -c "
from pullman import todos
try:
    todos.load(); print('ACCEPTED')
except RuntimeError as e: print('refused:', e)
" 2>&1)
case "$OUT" in
    refused:*) pass "a store used before the directory is set refuses, it does not guess" ;;
    *) fail "unset state dir should refuse (got: $OUT)" ;;
esac

if [ -d "$WORK/repo/.git" ]; then
    git -C "$WORK/repo" worktree add -q "$WORK/wt" -b board-state-probe >/dev/null 2>&1
    OUT=$(PYTHONPATH="$BOARD" python3 -c "
import pathlib
from pullman import state
print(state.default_dir('rocket'))
" 2>&1)
    OUT2=$(cd "$WORK/wt" 2>/dev/null && PYTHONPATH="$BOARD" python3 -c "
import pathlib
from pullman import state
print(state.default_dir('rocket'))
" 2>&1)
    [ -n "$OUT" ] && [ "$OUT" = "$OUT2" ] \
        && pass "the default directory is the same from a worktree and from its checkout" \
        || fail "worktree/checkout disagree: '$OUT' vs '$OUT2'"
    git -C "$WORK/repo" worktree remove --force "$WORK/wt" >/dev/null 2>&1
fi

# A dropped file's name comes from outside, so its sanitising is pinned directly.
OUT=$(PYTHONPATH="$BOARD" python3 -c "
import pathlib
from pullman import state
state.adopt(pathlib.Path('$STATE_HOME/drops'))
names = ['../../etc/passwd', 'shot 1.png', '...', 'a/b/c.txt', '', 'x' * 300 + '.log']
for name in names:
    path = state.store_drop(name, [b'body'])
    assert path.read_bytes() == b'body', name
    assert path.resolve().is_relative_to(state.DROPS_DIR.resolve()), (name, path)
    assert path.name, name
    assert len(path.name) <= state.DROP_NAME_MAX, (name, path.name)
print('ok')
" 2>&1)
[ "$OUT" = "ok" ] \
    && pass "every dropped name lands inside the drops directory, named and bounded" \
    || fail "drop naming: $OUT"

OUT=$(PYTHONPATH="$BOARD" python3 -c "
import pathlib
from pullman import state
root = pathlib.Path('$STATE_HOME/drops-look')
state.adopt(root)
path = state.store_drop('a.log', [''.join(f'line {i}\n' for i in range(30)).encode()])
binary = state.store_drop('a.bin', [b'a\0b'])
(state.DROPS_DIR / 'loose.txt').write_text('x')
(root / 'secret.txt').write_text('x')
(path.parent / 'link.txt').symlink_to(root / 'secret.txt')
outside = [root / 'secret.txt', state.DROPS_DIR / 'loose.txt', path.parent, path.parent / 'gone.log',
           path.parent / '..' / '..' / 'secret.txt', path.parent / 'link.txt', '', 'a\0b']
print('held', state.stored_drop(str(path)) == path.resolve(), [p for p in outside if state.stored_drop(str(p))])
look = state.look_at_drop(path)
print('look', look['size'], look['lines'], len(look['tail']), look['tail'][-1])
print('binary', state.look_at_drop(binary))
state.DROP_LOOK_MAX_BYTES = 10
print('large', state.look_at_drop(path))
" 2>&1)
[ "$(echo "$OUT" | sed -n 1p)" = "held True []" ] \
    && pass "only a file the board stored can be read back" || fail "stored drop: $OUT"
[ "$(echo "$OUT" | sed -n '2,$p')" = "look 230 30 12 line 29
binary {'size': 3}
large {'size': 230}" ] \
    && pass "a look at a log is its size, its line count and its last lines" || fail "a look at a drop: $OUT"

# Old drops go on the next upload, since nothing else visits the directory.
OUT=$(PULLMAN_STATE_ROOT="$STATE_HOME/drops-kept" PYTHONPATH="$BOARD" python3 -c "
import io, os, time
from pullman import settings, state
from pullman.actions import desktop
from pullman.actions.common import ActionError
from pullman.actions.preferences import settings_action
state.adopt(state.state_root() / 'rocket')
def kept():
    aged = {}
    for days in (6, 20, 60, 200, 400):
        path = aged[days] = state.store_drop('old.txt', [b'old'])
        then = time.time() - days * 24 * 3600
        os.utime(path.parent, (then, then))
    new = desktop.store_upload('new.txt', io.BytesIO(b'x'), 1)
    assert new.read_bytes() == b'x'
    left = [days for days, path in aged.items() if path.exists()]
    state.sweep_drops(-60)
    return left
def choose(scope, value):
    settings_action({'scope': scope, 'personal': {'keep_drops': value}})
print('unset', kept())
for value in settings.DROP_DAYS:
    choose('all', value)
    print(value, kept())
for scope, value in (('all', 'decade'), ('repo', 'year')):
    try:
        choose(scope, value)
        print('accepted', scope, value)
    except ActionError:
        print('refused', scope, value)
stored = state.state_root() / state.HOST_DIR / 'preferences.json'
for damage in ('{\"keep_drops\": \"decade\"}', '{\"keep_drops\": [7]}', '{'):
    stored.write_text(damage)
    print('unsure', kept())
" 2>&1)
[ "$OUT" = "unset [6]
week [6]
month [6, 20]
quarter [6, 20, 60]
year [6, 20, 60, 200]
forever [6, 20, 60, 200, 400]
refused all decade
refused repo year
unsure [6, 20, 60, 200, 400]
unsure [6, 20, 60, 200, 400]
unsure [6, 20, 60, 200, 400]" ] \
    && pass "an upload sweeps the drops older than the chosen time, and none when that time is not known" \
    || fail "drop sweep: $OUT"

section "a store write replaces the file whole, even with two writers"

OUT=$(PYTHONPATH="$BOARD" python3 -c "
import json, os, pathlib, threading
from pullman.providers import write_json
d = pathlib.Path('$STATE_HOME/writes')
d.mkdir()
path = d / 'store.json'
write_json(path, {'a': 1}, pretty=True)
print('pretty', repr(path.read_text()))
errors = []
def write(n):
    try:
        for i in range(200):
            write_json(path, {'writer': n, 'i': i})
    except Exception as exc:
        errors.append(repr(exc))
threads = [threading.Thread(target=write, args=(n,)) for n in range(4)]
for t in threads: t.start()
for t in threads: t.join()
print('errors', errors)
print('whole', sorted(json.loads(path.read_text())))
try:
    write_json(path, {'bad': {1, 2}})
except TypeError:
    print('refused')
print('left', sorted(os.listdir(d)))
print('kept', json.loads(path.read_text())['i'])
" 2>&1)
[ "$(echo "$OUT" | sed -n 1p)" = "pretty '{\n  \"a\": 1\n}\n'" ] \
    && pass "a pretty store is indented and ends in a newline" || fail "pretty: $OUT"
[ "$(echo "$OUT" | sed -n 2p)" = "errors []" ] && [ "$(echo "$OUT" | sed -n 3p)" = "whole ['i', 'writer']" ] \
    && pass "four threads writing one store never collide on a temp file" || fail "racing writers: $OUT"
[ "$(echo "$OUT" | sed -n 4,6p | tr '\n' ' ')" = "refused left ['store.json'] kept 199 " ] \
    && pass "a value that will not serialise leaves the old file and no temp behind" || fail "bad value: $OUT"

section "a pull request number is ASCII digits and nothing else"

OUT=$(PYTHONPATH="$BOARD" python3 -c "
from pullman.actions.common import ActionError, pr_number
for value in ['12', ' #321 ', 1234]:
    print(repr(pr_number(value)))
for value in ['²', '١٢', '', '#', '12a', '-3', '12345678', None]:
    try:
        print('accepted', repr(pr_number(value)))
    except ActionError as exc:
        print('refused', exc.status)
" 2>&1)
[ "$(echo "$OUT" | sed -n 1,3p | tr '\n' ' ')" = "'12' '321' '1234' " ] \
    && pass "a number, with or without its #, comes back as its digits" || fail "accepted: $OUT"
[ "$(echo "$OUT" | sed -n '4,$p' | sort -u)" = "refused 400" ] \
    && pass "other Unicode digits, signs, blanks and over-long numbers are refused" || fail "refused: $OUT"

section "removing a saved prompt"

# Remove is keyed by the prompt's id, so a session name is refused, and a second
# press is told apart as already gone.
OUT=$(PYTHONPATH="$BOARD" python3 -c "
import pathlib
import pullman.actions.common
import pullman.actions.work
from pullman import actions, state, todos
state.adopt(pathlib.Path('$STATE_HOME/removing'))
item = todos.add('the prompt that gets removed')
root = pathlib.Path('$REPO')

result, _ = actions.work.todo_action(root, {'action': 'remove', 'id': item['id']})
print('removed', result.ok, result.command == [item['id']])
print('gone', not any(i['id'] == item['id'] for i in todos.load()))

# A second press: the trash remembers it, so this really is already gone.
again, _ = actions.work.todo_action(root, {'action': 'remove', 'id': item['id']})
print('again', again.ok, again.message)

# A key that was never a prompt id is refused rather than reported as removed.
try:
    actions.work.todo_action(root, {'action': 'remove', 'id': item.get('session') or 'rocket-work-deadbeef'})
    print('wrongkey', 'ACCEPTED')
except actions.common.ActionError as exc:
    print('wrongkey', 'refused', exc)
" 2>&1)
[ "$(echo "$OUT" | sed -n 1p)" = "removed True True" ] \
    && pass "removing by id removes it, and hands the id back for the undo" \
    || fail "remove by id: $OUT"
[ "$(echo "$OUT" | sed -n 2p)" = "gone True" ] \
    && pass "and the prompt is really out of the list" || fail "remove by id: $OUT"
[ "$(echo "$OUT" | sed -n 3p)" = "again True already gone" ] \
    && pass "a second press is already gone, not an error" || fail "second remove: $OUT"
case "$(echo "$OUT" | sed -n 4p)" in
    "wrongkey refused"*) pass "a key that never named a prompt is refused, not reported as removed" ;;
    *) fail "a wrong key was accepted as a removal: $OUT" ;;
esac

section "a prompt the cap refuses says how long it was"

# The cap sits far above anything typed, and a refusal names the limit and the length.
OUT=$(PYTHONPATH="$BOARD" python3 -c "
import pathlib
import pullman.actions.common
import pullman.actions.work
from pullman import actions, state, todos
state.adopt(pathlib.Path('$STATE_HOME/longprompt'))
root = pathlib.Path('$REPO')
print('cap', todos.MAX_PROMPT >= 32000)

long_one = 'work through this spec. ' * 400
print('paste', len(long_one) > 4000, actions.work.todo_action(root, {'action': 'add', 'prompt': long_one})[0].ok)

try:
    actions.work.todo_action(root, {'action': 'add', 'prompt': 'x' * (todos.MAX_PROMPT + 1)})
    print('over', 'ACCEPTED')
except actions.common.ActionError as exc:
    said = str(exc)
    print('over', str(todos.MAX_PROMPT + 1) in said, str(todos.MAX_PROMPT) in said)
" 2>&1)
[ "$(echo "$OUT" | sed -n 1p)" = "cap True" ] \
    && pass "the cap is sized to the limits that exist, not to a round number" \
    || fail "cap: $OUT"
[ "$(echo "$OUT" | sed -n 2p)" = "paste True True" ] \
    && pass "a prompt far past the old cap saves" || fail "long prompt refused: $OUT"
[ "$(echo "$OUT" | sed -n 3p)" = "over True True" ] \
    && pass "and one past the cap is refused with its own length and the limit" \
    || fail "refusal message: $OUT"

section "naming and pinning cards"

# A title replaces the prompt for display only, and clearing it restores the prompt
# as the name.
OUT=$(PYTHONPATH="$BOARD" python3 -c "
import pathlib
import pullman.actions.common
import pullman.actions.work
from pullman import actions, state, todos
state.adopt(pathlib.Path('$STATE_HOME/cards'))
root = pathlib.Path('$REPO')
item = todos.add('rework the search index so repeated imports stop stacking up')

actions.work.todo_action(root, {'action': 'rename', 'id': item['id'], 'title': '  Search  index '})
named = todos.load()[0]
print('title', repr(named['title']))
print('prompt-kept', named['prompt'] == item['prompt'])

actions.work.todo_action(root, {'action': 'rename', 'id': item['id'], 'title': '   '})
print('cleared', todos.load()[0]['title'])

actions.work.todo_action(root, {'action': 'pin', 'id': item['id'], 'pinned': True})
print('pinned', todos.load()[0]['pinned'])
actions.work.todo_action(root, {'action': 'pin', 'id': item['id'], 'pinned': False})
print('unpinned', todos.load()[0]['pinned'])

# Both are refused on an id that names nothing, rather than reported as done.
for action in ('rename', 'pin'):
    try:
        actions.work.todo_action(root, {'action': action, 'id': 'rocket-work-nope', 'title': 'x'})
        print(action, 'ACCEPTED')
    except actions.common.ActionError:
        print(action, 'refused')
" 2>&1)
[ "$(echo "$OUT" | sed -n 1p)" = "title 'Search index'" ] \
    && pass "a card takes a name of its own, with its whitespace collapsed" || fail "rename: $OUT"
[ "$(echo "$OUT" | sed -n 2p)" = "prompt-kept True" ] \
    && pass "and the prompt it was started from is untouched" || fail "rename ate the prompt: $OUT"
[ "$(echo "$OUT" | sed -n 3p)" = "cleared None" ] \
    && pass "clearing the name puts the prompt back, so nothing is ever lost" || fail "clear: $OUT"
[ "$(echo "$OUT" | sed -n 4p)" = "pinned True" ] \
    && pass "a card can be held at the top of its column" || fail "pin: $OUT"
[ "$(echo "$OUT" | sed -n 5p)" = "unpinned False" ] \
    && pass "and let fall back into order again" || fail "unpin: $OUT"
[ "$(echo "$OUT" | sed -n 6p)" = "rename refused" ] \
    && pass "renaming something that is not a card is refused" || fail "rename miss: $OUT"
[ "$(echo "$OUT" | sed -n 7p)" = "pin refused" ] \
    && pass "and so is pinning one" || fail "pin miss: $OUT"

# Claude Haiku titles a new card in the background. This one answers from the prompt, and
# holds a "slow" one until the gate file exists.
mkdir -p "$STATE_HOME/titlebin"
cat >"$STATE_HOME/titlebin/claude" <<'STUB'
#!/bin/bash
said=$(cat)
printf '%s\n' "$*" >>"$TITLE_LOG"
case "$said" in
*slow*)
    for _ in $(seq 200); do [ -e "$TITLE_GATE" ] && break; sleep 0.05; done
    echo "Title for the slow prompt" ;;
*broken*) echo "Please run /login"; exit 1 ;;
*chatty*) printf 'Sure.\nHere is a title\n' ;;
*silent*) ;;
*) echo "\"Title for $(echo "$said" | sed -n 2p)\"" ;;
esac
STUB
chmod +x "$STATE_HOME/titlebin/claude"
OUT=$(PATH="$STATE_HOME/titlebin:$PATH" TITLE_LOG="$STATE_HOME/title.log" TITLE_GATE="$STATE_HOME/title.gate" \
    PYTHONPATH="$BOARD" python3 -u -c "
import os, pathlib, threading
import pullman.actions.work
from pullman import actions, state, todos
state.adopt(pathlib.Path('$STATE_HOME/cardtitles'))
root = pathlib.Path('$REPO')
naming = lambda: [t for t in threading.enumerate() if t.name == actions.titles.THREAD_NAME]
def act(**payload):
    actions.work.todo_action(root, payload)
def settle(threads=None):
    for t in naming() if threads is None else threads:
        t.join(15)
        assert not t.is_alive()
def card(i):
    return next(c for c in todos.load() if c['id'] == i)
def add(prompt):
    act(action='add', prompt=prompt)
    return todos.load()[0]['id']

one = add('first'); settle()
print('titled', card(one)['auto_title'], '/', card(one)['title'])
argv = open(os.environ['TITLE_LOG']).read()
print('call', '--model haiku' in argv, '--no-session-persistence' in argv, 'first' in argv)
act(action='edit', id=one, prompt=' first ', model='opus')
print('same-words', len(naming()), card(one)['auto_title'])
act(action='edit', id=one, prompt='second'); settle()
print('reworded', card(one)['auto_title'])
act(action='rename', id=one, title='Mine')
act(action='edit', id=one, prompt='third'); settle()
print('typed-wins', card(one)['title'])
act(action='rename', id=one, title='')
todos.save(todos.load())
print('cleared', card(one)['title'], card(one)['auto_title'])
todos.remove(one)
print('trash', todos.recently_removed()[0]['auto_title'], '/', todos.restore(one)['auto_title'])

two, three = add('slow one'), add('slow two')
late = naming()
act(action='edit', id=two, prompt='quick'); settle([t for t in naming() if t not in late])
todos.remove(three)
pathlib.Path(os.environ['TITLE_GATE']).touch(); settle(late)
print('late', card(two)['auto_title'], any(c['id'] == three for c in todos.load()))

failed = [add(p) for p in ('silent', 'chatty', 'broken')]; settle()
path, os.environ['PATH'] = os.environ['PATH'], '/nonexistent'
failed.append(add('no claude here')); settle()
print('failed', [card(i)['auto_title'] for i in failed])

os.environ['PATH'] = path
calls = lambda: open(os.environ['TITLE_LOG']).read().count('--model haiku')
before = calls()
actions.titles.backfill()
settle([t for t in threading.enumerate() if t.name == actions.titles.BACKFILL_THREAD_NAME])
print('backfill', [card(i)['auto_title'] for i in failed], calls() - before)
" 2>&1)
EXPECTED="titled Title for first / None
call True True False
same-words 0 Title for first
reworded Title for second
typed-wins Mine
cleared None Title for third
trash Title for third / Title for third
late Title for quick False
pullman: a card got no title: CalledProcessError
failed [None, None, None, None]
pullman: a card got no title: CalledProcessError
backfill [None, None, None, 'Title for no claude here'] 4"
[ "$OUT" = "$EXPECTED" ] \
    && pass "Haiku titles a new or reworded card, a typed name wins, a late or failed answer is dropped, and a start retries every card without a title" \
    || fail "automatic titles: $OUT"

# Claude Haiku files cards into the user's categories. This one answers from each prompt's
# last word, and one that holds "free" waits until the gate file exists.
mkdir -p "$STATE_HOME/filebin"
cat >"$STATE_HOME/filebin/claude" <<'STUB'
#!/bin/bash
said=$(cat)
printf '%s\n%s\n===\n' "$*" "$said" >>"$FILE_LOG"
case "$*" in
*"You name cards"*) exit 0 ;;
*"You suggest"*)
    [ -e "$FILE_GATE" ] && { echo "I would not know."; exit 0; }
    printf 'Here you go:\n[{"name": "Billing", "note": "Money"}, {"name": "Docs"}]\n' ;;
*"You review"*) cat "$REVIEW_SAYS" ;;
*)
    case "$said" in *slow*) for _ in $(seq 200); do [ -e "$FILE_GATE" ] && break; sleep 0.05; done ;; esac
    n=0
    while read -r line; do
        case "$line" in "</card>") n=$((n + 1)); echo "$n: ${last##* }" ;; *) last=$line ;; esac
    done <<<"${said#*</categories>}" ;;
esac
STUB
chmod +x "$STATE_HOME/filebin/claude"
OUT=$(PATH="$STATE_HOME/filebin:$PATH" FILE_LOG="$STATE_HOME/file.log" FILE_GATE="$STATE_HOME/file.gate" \
    PYTHONPATH="$BOARD" python3 -u -c "
import os, pathlib, threading, time
from pullman import actions, settings, state, todos
from pullman.actions import categories, haiku, work
from pullman.actions.common import ActionError
from pullman.actions.preferences import settings_action
state.adopt(pathlib.Path('$STATE_HOME/filing'))
root = pathlib.Path('$REPO')
def act(**payload):
    return work.todo_action(root, payload)[0].message
def refused(call, *args, **more):
    try:
        call(*args, **more)
    except ActionError as exc:
        return str(exc)
    return 'accepted'
def settle():
    for t in threading.enumerate():
        if t.name in (categories.THREAD_NAME, actions.titles.THREAD_NAME):
            t.join(15)
            assert not t.is_alive()
names = lambda: {c['id']: c['name'] for c in settings.categories()}
where = lambda: ' '.join(str(names().get(c['category'])) + ('*' if c['placed'] else '') for c in reversed(todos.load()))
def add(prompt, **more):
    act(action='add', prompt=prompt, **more); settle()
    return todos.load()[0]['id']

first = add('pay the Billing')
print('none', where(), '|', refused(categories.categories_action, {'action': 'file'}))
got = categories.categories_action({'action': 'suggest'})[1]['categories']
print('suggested', [(c['name'], c['note']) for c in got], settings.categories())
settings_action({'categories': got})
billing, docs = (c['id'] for c in got)
print(categories.categories_action({'action': 'file'})[0].message); settle()
add('write docs'); add('a riddle'); add('invent Something'); add('mine Docs', category=billing)
print('filed', where())
print(act(action='place', id=first, category=None), act(action='place', id=todos.load()[1]['id'], category=docs))
print(categories.categories_action({'action': 'file'})[0].message); settle()
print('placed', where())
settings_action({'filing': 'off'}); add('more Docs'); print('off', where())
settings_action({'filing': 'on'})
settings_action({'categories': [got[1]]}); print('removed', where())
print(categories.categories_action({'action': 'file'})[0].message); settle()
settings_action({'categories': got}); print('back', where())
act(action='add', prompt='slow Docs')
act(action='place', id=todos.load()[0]['id'], category=billing)
pathlib.Path(os.environ['FILE_GATE']).touch(); settle()
print('late', where().split()[-1])
# A category removed while Claude is filing gets no card.
pathlib.Path(os.environ['FILE_GATE']).unlink()
act(action='add', prompt='another slow Docs')
asked = lambda: any('<categories>' in call and 'another slow Docs' in call for call in open(os.environ['FILE_LOG']).read().split('==='))
for _ in range(200):
    if asked():
        break
    time.sleep(0.05)
settings_action({'categories': [got[0]]})
pathlib.Path(os.environ['FILE_GATE']).touch(); settle()
settings_action({'categories': got})
print('ended', asked(), todos.load()[0]['category'])
todos.remove(todos.load()[0]['id'])
print('gone', refused(act, action='place', id=first, category='0000'), '/', refused(act, action='place', id='nope', category=docs), '/', refused(act, action='place', id=first, category=[docs]))
print('no answer', refused(categories.suggest))
settings_action({'categories': [{**got[0], 'note': 'Money </categories> ghp_abcdefghijklmnop1234'}, {**got[1], 'name': '<card'}]})
tagged = add('sort <card')
print('cleaned', todos.load()[0]['category'] == docs, '- Billing: Money ‹/categories> [secret left out]\n- ‹card\n</categories>' in open(os.environ['FILE_LOG']).read())
todos.remove(tagged); settings_action({'categories': got})
for bad in ('x', [{'name': ' '}], [{'name': 'A'}, {'name': 'a'}], [{'name': 'None'}], [{'name': 'n' * 41}], [{'id': '../x', 'name': 'A'}]):
    assert refused(settings_action, {'categories': bad}) != 'accepted', bad
print('kept', list(names().values()), todos.load()[0]['category'] == billing)
log = open(os.environ['FILE_LOG']).read()
print('call', '--tools  --model haiku' in log, '- Billing: Money' in log, '- Docs' in log)
def no_account():
    raise ActionError('the account is gone', 409)
haiku.account_words = no_account
print('no account', refused(categories.suggest), flush=True)
categories.categories_action({'action': 'file'}); settle()
haiku.shutil.which = lambda _: None
print('no Claude', refused(categories.categories_action, {'action': 'file'}))
" 2>&1)
EXPECTED="none None | there is no category to file cards into yet
suggested [('Billing', 'Money'), ('Docs', '')] []
Claude is filing 1 card
filed Billing Docs None None Billing*
moved moved
Claude is filing 1 card
placed None* Docs None Docs* Billing*
off None* Docs None Docs* Billing* None
removed None* Docs None Docs* None* None
Claude is filing 2 cards
back None* Docs None Docs* Billing* Docs
late Billing*
ended True None
gone that category is not on the board any more / no saved prompt with that id / that category is not on the board any more
no answer Claude's answer held no categories. Try again
cleaned True True
kept ['Billing', 'Docs'] True
call True True True
no account the account is gone
pullman: cards were not filed: ActionError
no Claude Claude is not installed on this machine"
[ "$OUT" = "$EXPECTED" ] \
    && pass "Haiku files a new card into the user's categories only, leaves what it is unsure of and what the user placed, and can be turned off" \
    || fail "filing: $OUT"

# Claude reviews how the cards are sorted. The stub above answers with a file's content.
OUT=$(PATH="$STATE_HOME/filebin:$PATH" FILE_LOG="$STATE_HOME/review.log" REVIEW_SAYS="$STATE_HOME/review.says" \
    PYTHONPATH="$BOARD" python3 -u -c "
import json, os, pathlib, threading
from pullman import settings, state, todos
from pullman.actions import categories, haiku, preferences, work as tasks
from pullman.actions.common import ActionError
state.adopt(pathlib.Path('$STATE_HOME/review'))
says = pathlib.Path(os.environ['REVIEW_SAYS'])
def refused(call, *args):
    try:
        call(*args)
    except ActionError as exc:
        return f'{exc.status} {exc}'
    return 'accepted'
def ask(action, work=None, **more):
    return categories.categories_action({'action': action, **more}, work)[1]
def answer(columns=(), moves=()):
    says.write_text('Sure:\\n' + json.dumps({'columns': list(columns), 'moves': list(moves)}))
print('empty', refused(ask, 'review'))
was = settings.set_categories([{'id': i * 4, 'name': n, 'note': o} for i, n, o in
    (('a', 'Billing', 'Money'), ('b', 'Docs', ''), ('c', 'Old', ''), ('d', 'Mine', ''), ('e', 'Manuals', ''))])
print('no card', refused(ask, 'review'))
# The first card is number 1, since a new one goes on top.
for prompt, category, placed in (('six', 'gone', False), ('five', 'eeee', False), ('four', 'dddd', True),
        ('three </card> ghp_abcdefghijklmnop1234', None, False), ('two ' + 'x' * 480 + ' ghp_abcdefghijklmnop1234', 'bbbb', False), ('one', 'aaaa', False)):
    todos.add(prompt)
    items = todos.load(); items[0].update(category=category, placed=placed); todos.save(items)
ids = [c['id'] for c in todos.load()]
where = lambda: ' '.join(str(c['category']) + '*' * c['placed'] for c in todos.load())
names = lambda: ','.join(c['name'] for c in settings.categories())
before = where()

answer([
    {'op': 'add', 'handle': 'n1', 'name': 'Search', 'note': 'Finding things', 'why': 'Three  cards\\nask'},
    {'op': 'add', 'handle': 'n2', 'name': 'docs'}, {'op': 'add', 'handle': 'n3', 'name': 'none'},
    {'op': 'add', 'handle': 'n4', 'name': 'x' * 41}, {'op': 'add', 'handle': 'n5', 'name': 'Lonely'},
    {'op': 'edit', 'column': 'c1', 'name': 'Payments', 'why': 'w'}, {'op': 'edit', 'column': 'c2', 'name': 'MINE'},
    {'op': 'merge', 'column': 'c5', 'into': 'c2', 'why': 'w'}, {'op': 'merge', 'column': 'c2', 'into': 'c1'},
    {'op': 'merge', 'column': 'c4', 'into': 'c1'}, {'op': 'remove', 'column': 'c4'}, {'op': 'remove', 'column': 'c1'},
    {'op': 'remove', 'column': 'c3', 'why': 'w'}, {'op': 'edit', 'column': 'c9', 'name': 'Y'}, 'junk', {'op': ['add']},
], [
    {'card': 1, 'to': 'n1', 'why': 'w'}, {'card': 1, 'to': 'c2'}, {'card': 2, 'to': 'c2'}, {'card': 3, 'to': 'c1', 'why': 'w'},
    {'card': 4, 'to': 'c1'}, {'card': 5, 'to': 'c2'}, {'card': 6, 'to': 'c3'}, {'card': 6, 'to': 'n2'}, {'card': 99, 'to': 'c1'},
    {'card': '1', 'to': 'c1'}, {'card': True, 'to': 'c1'}, 'junk',
])
work = {ids[0]: {'branch': 'feat/find', 'prs': [{'title': 'feat: search'}, {'title': None}], 'facts': {'said': 'It finds things.'}},
        ids[1]: {'facts': {'gone': True}}}
got = ask('review', work)
print('columns', [(c['op'], c.get('name') or c.get('into')) for c in got['columns']])
print('why', got['columns'][0]['why'], '/', got['columns'][0]['note'], '/', got['columns'][1]['note'])
new = got['columns'][0]['id']
print('moves', [(ids.index(m['id']) + 1, m['from'], {new: 'NEW'}.get(m['to'], m['to'])) for m in got['moves']])
print('stored nothing', got['was'] == was == settings.categories(), where() == before)
log = open(os.environ['FILE_LOG']).read()
print('sent', '--tools  --model sonnet' in log, 'c1: Billing: Money' in log, 'column: c1\\nbranch: feat/find\\npull requests: feat: search\\nlast words: It finds things.\\none' in log,
    'column: c4, placed by the developer' in log, 'column: none\\nthree ‹/card> [secret left out]' in log, 'ghp_' in log)

# Everything but the merge, with one card placed by the user since.
wanted = [{**was[0], 'name': 'Payments'}, was[1], was[3], was[4], {k: got['columns'][0][k] for k in ('id', 'name', 'note')}]
moves = [{k: m[k] for k in ('id', 'from', 'to')} for m in got['moves']]
print('unpicked', refused(lambda: ask('apply', was=was, categories=was, moves=moves)))
print('malformed', [refused(lambda: ask('apply', was=was, categories=was, moves=bad))[:3] for bad in (None, ['x'], [{'id': 1, 'from': None, 'to': None}], [{'id': 'x', 'to': None}], [{'id': 'x', 'from': None, 'to': ['a']}])])
print('names', refused(lambda: ask('apply', was=was, categories=[was[0], {**was[1], 'name': 'billing'}], moves=[]))[:3])
print('placed', refused(lambda: ask('apply', was=was, categories=[was[0]], moves=[])).encode('ascii', 'ignore').decode())
print('unchanged', where() == before, settings.categories() == was)
# The last card is filed into the column before the call and put back after it.
def late(column, **payload):
    todos.file_unsorted(ids[5], column, categories.unsorted)
    held = where(), settings.categories()
    said = refused(lambda: ask('apply', **payload)).encode('ascii', 'ignore').decode()
    print('late', said, held == (where(), settings.categories()))
    todos.regroup([{'id': ids[5], 'from': column, 'to': 'gone'}])
late('cccc', was=was, categories=wanted, moves=moves)
late('eeee', was=was, categories=was[:4], moves=[{'id': ids[4], 'from': 'eeee', 'to': 'bbbb'}])
todos.place(ids[2], 'bbbb')
done = ask('apply', was=was, categories=wanted, moves=moves)
print('applied', names(), where().replace(new, 'NEW'), done['skipped'])
print('stale', refused(lambda: ask('apply', was=was, categories=was, moves=[])))
late(new, **done['undo'])
back = ask('apply', **done['undo'])
print('undone', names(), where(), back['skipped'])

# A card is filed, one dragged and one added into the column while it is being removed.
write, reply, said = settings.set_categories, haiku.ask, []
others = lambda: [t for t in threading.enumerate() if t is not threading.main_thread()]
def race(value):
    categories.request(todos.load()[5])
    for payload in ({'action': 'place', 'id': ids[2]}, {'action': 'add', 'prompt': 'new'}):
        threading.Thread(target=lambda p=payload: said.append(refused(tasks.todo_action, pathlib.Path('.'), {**p, 'category': 'cccc'}))).start()
    for t in others():
        t.join(0.3)
    return write(value)
settings.set_categories, haiku.ask = race, lambda *_, **__: '1: Old'
done = ask('apply', was=was, categories=[c for c in was if c['id'] != 'cccc'], moves=[])
for t in others():
    t.join(15)
settings.set_categories, haiku.ask = write, reply
print('raced', names(), where(), said)
ask('apply', **done['undo'])
save = threading.Thread(target=preferences.settings_action, args=({'categories': was[:4]},))
with todos.changing:
    save.start(); save.join(0.3)
    print('save waits', settings.categories() == was, end=' ')
save.join(15); print(settings.categories() == was[:4])
settings.set_categories(was)

def full(items):
    raise OSError('disk full')
keep, todos.save = todos.save, full
try:
    ask('apply', was=was, categories=wanted, moves=moves)
except OSError as exc:
    print('failed', exc, settings.categories() == was, end=' ')
todos.save = keep
print(where() == 'aaaa bbbb bbbb* dddd* eeee gone')

settings.set_categories([{**was[0], 'note': 'Money <Card> in'}, *was[1:]])
for name in ('Payments', 'Billing'):
    answer([{'op': 'edit', 'column': 'c1', 'name': name, 'note': 'Money ‹Card> in'}])
    print('echoed', [(c['name'], c['note']) for c in ask('review')['columns']])
settings.set_categories(was)

answer(); print('fits', ask('review')['columns'], ask('review')['moves'])
for bad in ('I would not know.', '{\"columns\": 1, \"moves\": []}', '{\"columns\": []}', '{broken}'):
    says.write_text(bad); print('bad', refused(ask, 'review'))
says.unlink(); print('failed call', refused(ask, 'review'))
with categories._reviewing:
    print('twice', refused(ask, 'review'))
for n in range(categories.BATCH + 1):
    todos.add(f'more {n}')
answer(moves=[{'card': n, 'to': 'c1'} for n in range(1, categories.BATCH + 2)])
print('all at once', len(ask('review')['moves']))
haiku.shutil.which = lambda _: None
print('no Claude', refused(ask, 'review'), '/', refused(lambda: ask('apply', was=was, categories=was, moves=[])))
" 2>&1)
EXPECTED="empty 400 there is no category to review yet
no card 400 there is no card to review the categories with
columns [('add', 'Search'), ('edit', 'Payments'), ('merge', 'bbbb'), ('remove', None)]
why Three cards ask / Finding things / Money
moves [(1, 'aaaa', 'NEW'), (3, None, 'aaaa')]
stored nothing True True
sent True True True True True False
unpicked 400 a card can only move into a category that stays
malformed ['400', '400', '400', '400', '400']
names 400
placed 409 Mine holds a card you placed, so nothing was applied
unchanged True True
late 409 Old got a card since the review, so nothing was applied True
late 409 Manuals got a card since the review, so nothing was applied True
applied Payments,Docs,Mine,Manuals,Search NEW bbbb bbbb* dddd* eeee gone 1
stale 409 the columns changed in the meantime, so nothing was applied
late 409 Search got a card since the review, so nothing was applied True
undone Billing,Docs,Old,Mine,Manuals aaaa bbbb bbbb* dddd* eeee gone 0
raced Billing,Docs,Mine,Manuals aaaa bbbb bbbb* dddd* eeee gone ['400 that category is not on the board any more', '400 that category is not on the board any more']
save waits True True
failed disk full True True
echoed [('Payments', 'Money <Card> in')]
echoed []
fits [] []
bad 502 Claude's answer could not be read. Try again
bad 502 Claude's answer could not be read. Try again
bad 502 Claude's answer could not be read. Try again
bad 502 Claude's answer could not be read. Try again
failed call 502 Claude did not answer: CalledProcessError
twice 409 Claude is already reviewing the columns
all at once 41
no Claude 409 Claude is not installed on this machine / accepted"
[ "$OUT" = "$EXPECTED" ] \
    && pass "Claude's review suggests only changes that can be made, stores none, and what is picked is applied and undone at once" \
    || fail "review: $OUT"

# Claude Sonnet says what a session left. This one answers with a file's content.
mkdir -p "$STATE_HOME/leftbin"
cat >"$STATE_HOME/leftbin/claude" <<'STUB'
#!/bin/bash
cat >/dev/null
{ printf '%s' "$*" | tr '\n' ' '; echo; } >>"$LEFT_LOG"
[ -s "$LEFT_SAYS" ] || exit 1
cat "$LEFT_SAYS"
STUB
chmod +x "$STATE_HOME/leftbin/claude"
OUT=$(PATH="$STATE_HOME/leftbin:$PATH" LEFT_LOG="$STATE_HOME/left.log" LEFT_SAYS="$STATE_HOME/left.says" \
    PYTHONPATH="$BOARD" python3 -u -c "
import json, os, pathlib
from pullman import conversations, digest, settings, state, todos, workflow
from pullman.actions import haiku, whats_left
from pullman.actions.common import ActionError
state.adopt(pathlib.Path('$STATE_HOME/left'))
conversations.PROJECTS_DIR = pathlib.Path('$STATE_HOME/leftprojects')
(conversations.PROJECTS_DIR / 'repo').mkdir(parents=True)
cid = '10000000-0000-4000-8000-000000000000'
path = conversations.PROJECTS_DIR / 'repo' / f'{cid}.jsonl'
says, log = pathlib.Path(os.environ['LEFT_SAYS']), pathlib.Path(os.environ['LEFT_LOG'])
log.touch()
calls = lambda: len(log.read_text().splitlines())
def tell(text):
    with path.open('a') as fh:
        fh.write(json.dumps({'type': 'user', 'message': {'content': text}}) + '\n')
def check(answer):
    says.write_text(answer if isinstance(answer, str) else json.dumps(answer))
    try:
        got = whats_left.check_card(card)
    except ActionError as exc:
        return f'{exc.status} {exc}'
    return got['verdict'], [(i['kind'], i['what']) for i in got['items']]
def item(kind='unanswered', what='The  docs', evidence='write the docs too'):
    return {'kind': kind, 'what': what, 'evidence': evidence}

card = 'nope'; print(check({'items': []}))
card = todos.add('x')['id']; print(check({'items': []}))
workflow.set_claude_id(card, 'work', cid); print(check({'items': []}))
tell('fix it and\nwrite the docs too')
print('before', calls())
for bad in ('', 'All done.', '{\"items\": [', '[]', {'items': 'none'}, {'verdict': 'done'},
            {'items': [item(evidence='never said that')]}, {'items': [item(evidence='fix')]},
            {'items': [item(kind='style')]}, {'items': [item(evidence=None)]}, {'items': [item(what=' ')]}, {'items': ['x']}):
    print(check(bad))
print('asked each time', calls())
fenced = '\x60\x60\x60json\n' + json.dumps({'items': [item(evidence='it and write  the docs'), item(evidence='made up quote')]}) + '\n\x60\x60\x60'
print(check(fenced)); print('held', check({'items': []}), calls())
tell('thanks'); print(check({'items': []}))
tell('or not?'); print(check({'items': [item(), item(kind='decision', what='Or not', evidence='[user] or not?')]}))
argv = log.read_text().splitlines()[-1]
print('call', '--tools  --model sonnet' in argv, '--no-session-persistence' in argv)
settings.set_personal('repo', {'job_remaining': 'opus'})
print('new model', check({'items': []}), '--model opus' in log.read_text().splitlines()[-1])
haiku.shutil.which = lambda _: None
print(check({'items': []}))
" 2>&1)
UNREAD="502 Claude's answer could not be read. Try again"
UNSHOWN="502 Claude could not show where it saw work left. Try again"
EXPECTED="404 that card is not on the board any more
409 this card has no conversation to read yet
409 its conversation is not on this machine any more
before 0
502 Claude did not answer: CalledProcessError
$UNREAD
$UNREAD
$UNREAD
$UNREAD
$UNREAD
$UNSHOWN
$UNSHOWN
$UNSHOWN
$UNSHOWN
$UNSHOWN
$UNSHOWN
asked each time 12
('left', [('unanswered', 'The docs')])
held ('left', [('unanswered', 'The docs')]) 13
('done', [])
('decide', [('unanswered', 'The docs'), ('decision', 'Or not')])
call True True
new model ('done', []) True
409 Claude is not installed on this machine"
[ "$OUT" = "$EXPECTED" ] \
    && pass "What's left? names only what Claude can quote from the session, never reads a bad answer as done, and asks once per unchanged session" \
    || fail "what's left: $OUT"

# Fields survive the normalisation `load` applies, or the next save drops them.
OUT=$(PYTHONPATH="$BOARD" python3 -c "
import pathlib
from pullman import state, todos
state.adopt(pathlib.Path('$STATE_HOME/cards2'))
item = todos.add('something')
todos.rename(item['id'], 'Kept')
todos.set_pinned(item['id'], True)
todos.save(todos.load())          # the round trip a later write performs
back = todos.load()[0]
print(back['title'], back['pinned'])
" 2>&1)
[ "$OUT" = "Kept True" ] \
    && pass "and both survive the round trip every later write puts them through" \
    || fail "fields dropped on reload: $OUT"

# The board answers each request on its own thread, so two changes can meet.
OUT=$(PYTHONPATH="$BOARD" python3 -c "
import pathlib, threading, time
from pullman import state, todos
state.adopt(pathlib.Path('$STATE_HOME/cardrace'))
load = todos.load
def slow_load():
    items = load()
    time.sleep(0.02)
    return items
todos.load = slow_load
adds = [threading.Thread(target=todos.add, args=(f'card {n}',)) for n in range(8)]
for t in adds: t.start()
for t in adds: t.join()
print('kept', len(load()))
" 2>&1)
[ "$OUT" = "kept 8" ] \
    && pass "and changes made at the same moment all land" || fail "a simultaneous change was lost: $OUT"

# The two fields that decide how a card launches survive the same round trip.
OUT=$(PYTHONPATH="$BOARD" python3 -c "
import pathlib
from pullman import state, todos
state.adopt(pathlib.Path('$STATE_HOME/cardlaunch'))
todos.add('ask a question', plain=True, model='haiku')
todos.save(todos.load())          # the round trip a later write performs
back = todos.load()[0]
print(back['plain'], back['model'])
" 2>&1)
[ "$OUT" = "True haiku" ] \
    && pass "and so do the prefix switch and the model a card was written for" \
    || fail "launch fields dropped on reload: $OUT"

echo
echo "== a saved card's prompt can be rewritten, and its session is left alone =="

# An edit reaches the prompt, the prefix switch and the model, but never `started_at`
# or `session`, since a running conversation already has the old prompt.
OUT=$(PYTHONPATH="$BOARD" python3 -c "
import pathlib
import pullman.actions.common
import pullman.actions.work
from pullman import actions, state, todos
state.adopt(pathlib.Path('$STATE_HOME/cardedit'))
root = pathlib.Path('$REPO')
item = todos.add('recheck the search index', plain=False, model='opus')
todos.rename(item['id'], 'Search')
todos.mark_started(item['id'], 'rocket-work-' + item['id'])

res, _ = actions.work.todo_action(root, {'action': 'edit', 'id': item['id'],
    'prompt': '  rework the search index entirely  ', 'plain': True, 'model': 'haiku'})
back = todos.load()[0]
print('prompt', repr(back['prompt']))
print('switches', back['plain'], back['model'])
print('title-kept', repr(back['title']))
print('session-kept', back['session'] == 'rocket-work-' + item['id'],
      isinstance(back['started_at'], float))
print('message', res.message)

todos.save(todos.load())          # the round trip a later write performs
after = todos.load()[0]
print('round-trip', repr(after['prompt']), after['plain'], after['model'], repr(after['title']))

fresh = todos.add('never started')
res2, _ = actions.work.todo_action(root, {'action': 'edit', 'id': fresh['id'],
    'prompt': 'still not started', 'plain': False, 'model': ''})
print('unstarted-message', res2.message)

for bad, why in (({'id': item['id'], 'prompt': '   '}, 'blank'),
                 ({'id': 'rocket-work-nope', 'prompt': 'x'}, 'missing')):
    try:
        actions.work.todo_action(root, dict(bad, action='edit'))
        print(why, 'ACCEPTED')
    except actions.common.ActionError as exc:
        print(why, 'refused', exc)
" 2>&1)
[ "$(echo "$OUT" | sed -n 1p)" = "prompt 'rework the search index entirely'" ] \
    && pass "an edit replaces the prompt, trimmed" || fail "edit: $OUT"
[ "$(echo "$OUT" | sed -n 2p)" = "switches True haiku" ] \
    && pass "and carries the prefix switch and the model with it" || fail "switches: $OUT"
[ "$(echo "$OUT" | sed -n 3p)" = "title-kept 'Search'" ] \
    && pass "the name the card was given is not what this edits" || fail "title: $OUT"
[ "$(echo "$OUT" | sed -n 4p)" = "session-kept True True" ] \
    && pass "and a running session is left exactly where it was" || fail "session: $OUT"
[ "$(echo "$OUT" | sed -n 5p)" = "message saved — its session still has the old prompt" ] \
    && pass "which the board says rather than leaving to be discovered" || fail "message: $OUT"
[ "$(echo "$OUT" | sed -n 6p)" = "round-trip 'rework the search index entirely' True haiku 'Search'" ] \
    && pass "and every edited field survives the round trip a later write performs" \
    || fail "edit fields dropped on reload: $OUT"
[ "$(echo "$OUT" | sed -n 7p)" = "unstarted-message saved" ] \
    && pass "a card that never started is just saved, with nothing to warn about" \
    || fail "unstarted: $OUT"
echo "$OUT" | sed -n 8p | contains "^blank refused" \
    && pass "an empty prompt is refused, so a card can never be silently emptied" \
    || fail "blank: $OUT"
echo "$OUT" | sed -n 9p | contains "^missing refused" \
    && pass "and editing something that is not a card is refused" || fail "edit miss: $OUT"

echo
echo "== the recently deleted list only offers what it can really put back =="

OUT=$(PYTHONPATH="$BOARD" python3 -c "
import pathlib
from pullman import state, todos
state.adopt(pathlib.Path('$STATE_HOME/recover'))
keep = todos.add('one that stays')
gone = todos.add('one that is removed', plain=True, model='opus')
todos.remove(gone['id'])
offered = todos.recently_removed()
print('offered', [i['id'] for i in offered] == [gone['id']])
print('fields', offered[0]['plain'], offered[0]['model'])
# Removed, restored and removed again is listed once, so no row restores nothing.
todos.restore(gone['id'])
print('afterrestore', [i['id'] for i in todos.recently_removed()])
todos.remove(gone['id'])
again = todos.recently_removed()
print('dupes', len(again), len({i['id'] for i in again}))
# Bounded, so a long history cannot bury the card that was just lost.
for n in range(30):
    item = todos.add(f'noise {n}')
    todos.remove(item['id'])
print('cap', len(todos.recently_removed()) <= todos.RECOVERABLE)
" 2>&1)
[ "$(echo "$OUT" | sed -n 1p)" = "offered True" ] \
    && pass "a removed card is offered back, and a live one never is" || fail "offered: $OUT"
[ "$(echo "$OUT" | sed -n 2p)" = "fields True opus" ] \
    && pass "carrying the prefix switch and model it was written with" || fail "fields: $OUT"
[ "$(echo "$OUT" | sed -n 3p)" = "afterrestore []" ] \
    && pass "once put back it drops off the list, so no row restores nothing" \
    || fail "restored card still offered: $OUT"
[ "$(echo "$OUT" | sed -n 4p)" = "dupes 1 1" ] \
    && pass "and a card removed twice is one row, not two" || fail "duplicate rows: $OUT"
[ "$(echo "$OUT" | sed -n 5p)" = "cap True" ] \
    && pass "the list stays bounded so a fresh loss is never buried" || fail "cap: $OUT"

echo "== the new prompt dialog's model is a one-prompt override =="
# A model picked for one prompt is never remembered for later ones.
! grep -q 'board.workmodel' "$PAGE" && ! grep -q 'WORK_MODEL' "$PAGE" &&
    grep -q '^    setComposePicks();' "$PAGE" \
    && pass "a new prompt opens on the board default and nothing stores the pick" \
    || fail "the new prompt dialog still remembers its model"

if command -v node >/dev/null 2>&1; then
    MENU=$(page_js - 2>&1 <<'JS'
STATE = { settings: { models: [
  { id: "opus", label: "Opus 5.5", agent: "claude" }, { id: "codex", label: "Codex default", agent: "codex" },
  { id: "haiku", label: "Haiku", agent: "claude" }, { id: "codex:gpt-6-luna", label: "GPT-6-Luna", agent: "codex" }] } };
console.log(restModels({ picks: { model: "codex:gpt-6-luna" } }));
console.log(JSON.stringify([agentModels("codex", "codex"), agentModels(undefined, "claude-opus-5-5")]));
agentFollow = () => {};
AGENT_SESSIONS = { s: { agent: "codex", model: "codex" } };
mountAgentSession("s");
console.log(JSON.stringify(el("agv-model").value));
console.log(modelName("claude-opus-4-8"));
JS
)
    [ "$(echo "$MENU" | sed -n 1p)" = '<option value="">Default</option><optgroup label="Claude"><option value="opus">Opus 5.5</option><option value="haiku">Haiku</option></optgroup><optgroup label="Codex"><option value="codex">Codex default</option><option value="codex:gpt-6-luna" selected>GPT-6-Luna</option></optgroup>' ] \
        && pass "a model menu opens on its default, then groups each agent's models under its name" \
        || fail "model menu groups (got: $MENU)"
    [ "$(echo "$MENU" | sed -n 2p)" = '[[["","Codex default"],["codex:gpt-6-luna","GPT-6-Luna"]],[["","Claude default"],["opus","Opus 5.5"],["haiku","Haiku"],["claude-opus-5-5","Opus 5.5"]]]' ] \
        && [ "$(echo "$MENU" | sed -n 3p)" = '""' ] \
        && [ "$(echo "$MENU" | sed -n 4p)" = 'Opus 4.8' ] \
        && pass "the agent view lists its own agent's models, names the agent's default once and opens a session on that default there" \
        || fail "agent view models (got: $MENU)"
fi

echo
echo "== the new prompt dialog types the prompt after a command =="

# Whether one line of the last check's output is `$1`.
expect() {
    if printf '%s\n' "$OUT" | contains -xF "$1"; then pass "$2"; else fail "$2 (got: $(printf '%s' "$OUT" | tr '\n' '|'))"; fi
}

if command -v node >/dev/null 2>&1; then
    OUT=$(page_js - 2>&1 <<'JS'
const posted = [], toasts = [];
fetch = async (url, opts) => { posted.push(JSON.parse(opts.body)); return { ok: true, json: async () => ({ ok: true }) }; };
toast = msg => toasts.push(msg);
poll = async () => {};
STATE = { project: { work_prefix: "/pr " }, todos: [],
  settings: { model: "", models: [{ id: "opus", label: "Opus", agent: "claude" }, { id: "codex", label: "Codex default", agent: "codex" }] },
  skills: { claude: [{ name: "compact", description: "Compact", kind: "command" }, { name: "pr", description: "Open a PR", kind: "skill" },
    { name: "converge", description: "Converge", kind: "skill" }] } };
const box = el("todo-prompt");
const halted = [];
const key = (k, extra = {}) => composeKey({ key: k, target: box, preventDefault() {}, stopPropagation() { halted.push(k); }, ...extra });
const type = v => { box.value = v; box.selectionStart = box.selectionEnd = v.length; box.dispatchEvent({ type: "input" }); };
const cmd = () => el("todo-cmd").hidden ? "none" : el("todo-cmd-name").textContent;
const rows = () => el("todo-skills").hidden ? "shut" : (el("todo-skills").innerHTML.match(/<span class="n">[^<]*/g) || []).map(n => n.slice(16)).join(" ");
const save = async (text, how = "add") => { type(text); posted.length = 0; await todoAction(how); const p = posted[0]; return p ? `${JSON.stringify(p.prompt)} plain=${p.plain}` : "refused"; };
(async () => {
  const snapshot = STATE;
  STATE = null;
  await todoAction("open");
  console.log("early", cmd(), el("todo-cmd-add").hidden);
  STATE = snapshot; renderModels();
  console.log("first snapshot", cmd(), await save("fix the bug"));
  await todoAction("open");
  console.log("opens", cmd(), el("todo-cmd-add").hidden, rows());
  const firstOption = () => el("todo-model").innerHTML.match(/<option value=""[^>]*>([^<]*)/)[1];
  STATE.settings.model = "opus"; renderModels();
  console.log("default", firstOption(), /plogo claude/.test(el("todo-model-logo").innerHTML));
  STATE.settings.model = ""; renderModels();
  console.log("default", firstOption());
  console.log("prefix", await save("fix the bug"));
  await todoAction("open");
  console.log("prefix alone", await save(""));
  await todoAction("open"); box.selectionStart = box.selectionEnd = 0;
  box.atStart = () => false; key("Backspace"); delete box.atStart;
  console.log("behind a file", cmd());
  key("Backspace");
  console.log("removed", cmd(), el("todo-cmd-add").textContent, await save("why is it slow?"));
  await todoAction("open"); await todoAction("cmdclear");
  type("/c");
  console.log("typed", rows());
  key("ArrowDown"); key("Enter");
  console.log("picked", cmd(), JSON.stringify(box.value), await save("7"));
  await todoAction("open"); await todoAction("cmdclear");
  console.log("command alone", await save("/conv"), rows());
  await todoAction("open"); await todoAction("cmdclear"); type("/Users/me/a.png");
  console.log("a path", rows(), await save("/Users/me/a.png why"));
  await todoAction("open"); type("keep this"); await todoAction("cmdpick");
  console.log("all", rows(), /data-on="1"><span class="n">\/pr</.test(el("todo-skills").innerHTML));
  key("Escape");
  console.log("escape", rows(), halted.includes("Escape"), el("compose").hidden);
  await todoAction("cmdpick"); key("ArrowDown"); key("Tab");
  console.log("swapped", cmd(), JSON.stringify(box.value), await save("keep this"));
  await todoAction("open"); el("todo-model").value = "codex"; el("todo-model").dispatchEvent({ type: "change" });
  console.log("codex", cmd(), await save("x"));
  await todoAction("open"); el("todo-model").value = "codex"; el("todo-model").dispatchEvent({ type: "change" }); await todoAction("cmdpick");
  console.log("codex lists", rows(), /No commands to pick yet/.test(toasts.at(-1)));
  await todoAction("open"); await todoAction("cmdset", "converge");
  el("todo-model").value = "codex"; el("todo-model").dispatchEvent({ type: "change" });
  console.log("codex call", cmd(), await save("x"));
  STATE.settings.personal = { all: { job_work: "antigravity:neon" }, repo: {} };
  await todoAction("open"); box.selectionStart = box.selectionEnd = 0; key("Backspace");
  console.log("gemini default", cmd(), await save("x"));
  STATE.todos = [{ id: "a", plain: false, prompt: "x" }];
  await todoAction("edit", "a");
  console.log("gemini default edited", await save("y"));
  await todoAction("open"); await todoAction("cmdclear");
  console.log("gemini default without prefix", await save("x"));
  await todoAction("open"); el("todo-model").value = "antigravity:neon"; el("todo-model").dispatchEvent({ type: "change" });
  console.log("gemini picked", await save("x"));
  STATE.todos = [{ id: "a", plain: false, prompt: "x", model: "antigravity:neon" }];
  await todoAction("edit", "a"); el("todo-model").value = ""; el("todo-model").dispatchEvent({ type: "change" });
  console.log("gemini picked, back to default", await save("y"));
  STATE.todos = [{ id: "a", plain: true, prompt: "/converge 12", model: "opus" }, { id: "b", plain: true, prompt: "/converge", model: "opus" }];
  for (const [id, model] of [["a", "antigravity:neon"], ["a", ""], ["b", "antigravity:neon"]]) {
    await todoAction("edit", id); el("todo-model").value = model; el("todo-model").dispatchEvent({ type: "change" });
    console.log("to gemini", id, model || "default", cmd(), await save(box.value));
  }
  await todoAction("edit", "a"); el("todo-model").value = "antigravity:neon"; el("todo-model").dispatchEvent({ type: "change" });
  await todoAction("cmdpick");
  console.log("to gemini lists", rows(), /Commands can.t be picked for Gemini/.test(toasts.at(-1)));
  box.selectionStart = box.selectionEnd = 0; key("Backspace");
  console.log("to gemini, removed", cmd(), await save(box.value));
  delete STATE.settings.personal;
  STATE.todos = [{ id: "a", plain: true, prompt: "/converge 12" }, { id: "b", plain: true, prompt: "/Users/me/a.png why" },
    { id: "c", plain: false, prompt: "do it" }, { id: "d", plain: true, prompt: "/pr\nsplit lines" }];
  for (const id of ["a", "b", "c", "d"]) { await todoAction("edit", id); console.log("edit", id, cmd(), JSON.stringify(box.value)); }
  await todoAction("close");
  const picks = async (model, effort) => {
    for (const [id, value] of [["todo-model", model], ["todo-effort", effort]]) {
      if (value === undefined) continue;
      el(id).value = value; el(id).dispatchEvent({ type: "change" });
    }
    return `${el("todo-effort-chip").hidden ? "hidden" : el("todo-effort").innerHTML.replace(/<[^>]*>/g, " ").trim().replace(/ {2,}/g, ", ")} = ${el("todo-effort").value || "none"}`;
  };
  Object.assign(STATE.settings, { effort: "high", efforts: { "": ["low", "high"], opus: ["low", "high", "xhigh"], codex: ["low", "ultra"] },
    effort_defaults: { "": "low", opus: "low", codex: "low" } });
  await todoAction("open");
  console.log("levels", await picks(), "|", await picks("codex"), "|", await picks("opus", "xhigh"));
  // Reads the markup back as a browser does, which spells out an empty attribute.
  const list = el("todo-effort");
  let html = list.innerHTML, sets = 0;
  Object.defineProperty(list, "innerHTML", { get: () => html.replace(/ selected(?!=)/g, ' selected=""'), set: v => { html = v; sets++; } });
  renderComposeEffort(); renderComposeEffort();
  console.log("redrawn", sets, html.includes("selected"), list.value);
  const before = toasts.length;
  console.log("dropped", await picks("codex"), toasts.slice(before).join());
  await picks("codex", "ultra"); await save("x");
  console.log("sent", posted[0].model, posted[0].effort);
  STATE.todos = [{ id: "a", plain: false, prompt: "x", model: "opus", effort: "low" }];
  await todoAction("edit", "a");
  console.log("edited", await picks());
  await todoAction("close"); await todoAction("open");
  console.log("reopened", await picks());
  STATE.settings.effort = null; renderModels();
  console.log("agent's own", await picks());
  STATE.settings.efforts = {}; renderModels();
  console.log("unknown", await picks());
  await todoAction("edit", "a"); await save("y");
  console.log("kept", posted[0].model, posted[0].effort);
  await todoAction("edit", "a"); toasts.length = 0;
  console.log("moved", await picks("codex"), toasts.length);
  await save("y");
  console.log("moved card", posted[0].model, posted[0].effort);
  await todoAction("edit", "a"); await picks(undefined, ""); await save("y");
  console.log("cleared", posted[0].model, posted[0].effort);
  STATE.project.work_prefix = null;
  await todoAction("open");
  console.log("no prefix", cmd(), el("todo-cmd-add").hidden, await save("ship it"));
  STATE.skills = {};
  await todoAction("open"); await todoAction("cmdpick");
  console.log("no skills", rows(), /No commands to pick yet/.test(toasts.at(-1)));
})();
JS
)
    expect 'early none true' "a prompt opened before the first snapshot shows no command yet"
    expect 'first snapshot /pr "fix the bug" plain=false' "and takes the work prefix once the first snapshot names it"
    expect 'opens /pr true shut' "a new prompt opens typed after the work prefix, with the command list shut"
    expect 'default Default · Opus true' "the board default names the model it stands for, beside its agent's logo"
    expect 'default Default' "and only Default when the board sets no model"
    expect 'levels Default · High, Low, High = none | Default · Low, Low, Ultra = none | Default · High, Low, High, Extra high = xhigh' \
        "the effort list holds the levels of the model picked, and names the board's default where the model takes it, else the model's own"
    expect 'redrawn 0 false xhigh' "drawing the same effort list again leaves its options alone"
    expect 'dropped Default · Low, Low, Ultra = none Codex default has no Extra high effort, so the level is back on the default' \
        "a model without the level picked puts it back to the default and says so"
    expect 'sent codex ultra' "a card is saved with its model and effort"
    expect 'edited Default · High, Low, High, Extra high = low' "editing a card opens on its own level"
    expect 'reopened Default · High, Low, High = none' "and the next new prompt starts on the default again"
    expect "agent's own Default · Low, Low, High = none" "without a board default the list names the level the model runs at by itself"
    expect 'unknown hidden = none' "a model with no known levels offers none"
    expect 'kept opus low' "an edit then keeps the card's own level"
    expect 'moved Default, Low = low 0' "and a switch to another model that is not listed keeps the level in sight and says nothing"
    expect 'moved card codex low' "and saves it"
    expect 'cleared opus null' "unless the level is cleared"
    grep -qF '#todo-model-logo { display: contents; }' "$PKG/web/board.css" \
        && pass "and the chip centres that logo itself, not a line of text around it" \
        || fail "the model chip's logo sits in a box of its own, which puts it above the chip's middle"
    expect 'prefix "fix the bug" plain=false' "and saves as a work-prefix prompt, as before"
    expect 'prefix alone refused' "the work prefix alone is not a prompt"
    expect 'behind a file /pr' "Backspace behind a file with no path yet keeps the command"
    expect 'removed none + /pr "why is it slow?" plain=true' "Backspace at the start removes the command, offers it back, and the prompt is sent as written"
    expect 'typed /converge /compact' "a command typed at the start lists the matching skills, then the commands"
    expect 'picked /compact "" "/compact 7" plain=true' "a row picked with the keys becomes the command and replaces what was typed to find it"
    expect 'command alone "/conv" plain=true shut' "a command name typed but not picked is sent as written"
    expect 'a path shut "/Users/me/a.png why" plain=true' "a path at the start lists nothing"
    expect 'all /pr /converge /compact true' "a click on the command lists every row, the current command marked"
    expect 'escape shut true false' "Escape shuts the list and leaves the dialog open"
    expect 'swapped /converge "keep this" "/converge keep this" plain=true' "a command picked from the full list swaps the command and keeps the text"
    expect 'codex $pr "x" plain=false' "on a Codex model the work prefix reads the way Codex calls a skill"
    expect 'codex lists shut true' "and the list is Codex's own, which says when it has nothing yet"
    expect 'codex call $converge "$converge x" plain=true' "a picked command is sent the way the prompt's agent calls it"
    expect 'gemini default none "x" plain=false' "a prompt left on a Gemini default keeps the work prefix for a later default, even after Backspace at the start"
    expect 'gemini default edited "y" plain=false' "and so does an edited work-prefix card"
    expect 'gemini default without prefix "x" plain=true' "unless the work prefix was removed"
    expect 'gemini picked "x" plain=false' "a prompt that picks Gemini itself keeps the work prefix for another model"
    expect 'gemini picked, back to default "y" plain=false' "and still has it once edited back to the default model"
    expect 'to gemini a antigravity:neon /converge "/converge 12" plain=true' "a card's own command stays when the card moves to Gemini"
    expect 'to gemini a default /converge "/converge 12" plain=true' "and when it moves to a Gemini default"
    expect 'to gemini b antigravity:neon /converge "/converge" plain=true' "and when the command is the whole prompt"
    expect 'to gemini lists shut true' "and a click on it keeps the list shut and says Gemini has no commands to pick"
    expect 'to gemini, removed none "12" plain=true' "and Backspace at the start removes it there"
    expect 'edit a /converge "12"' "a saved card's command shows as the command"
    expect 'edit b none "/Users/me/a.png why"' "a path in a saved card is never read as a command"
    expect 'edit c /pr "do it"' "a work-prefix card opens on the work prefix"
    expect 'edit d /pr "split lines"' "a card that typed the work prefix itself opens on it too"
    expect 'no prefix none true "ship it" plain=false' "a board with no work prefix opens with no command and never marks a prompt plain"
    expect 'no skills shut true' "with no list yet, a click on the command says why nothing opens"
fi

echo
echo "== the model a session is launched on is chosen, stored and bounded =="

# The value reaches `bash -lc`, so it is allow-listed: refused where it is set and
# ignored where it is read, so a retired alias falls back to the default.
OUT=$(PYTHONPATH="$BOARD" python3 -c "
import pathlib
import pullman.actions.common
import pullman.actions.preferences
from pullman import state, settings, actions
state.adopt(pathlib.Path('$STATE_HOME/models'))
print('cold', settings.model())
settings.set_model('opus'); print('set', settings.model())
try:
    actions.preferences.settings_action({'model': 'gpt-9; rm -rf /'})
    print('refused no')
except actions.common.ActionError:
    print('refused yes', settings.model())
actions.preferences.settings_action({'model': None}); print('cleared', settings.model())
" 2>&1)
[ "$(echo "$OUT" | sed -n 1p)" = "cold None" ] \
    && pass "a board that has never chosen one reads as unset, not as a guess" || fail "cold: $OUT"
[ "$(echo "$OUT" | sed -n 2p)" = "set opus" ] \
    && pass "a model can be set and is remembered" || fail "set: $OUT"
[ "$(echo "$OUT" | sed -n 3p)" = "refused yes opus" ] \
    && pass "one the board cannot launch is refused, and leaves the old choice standing" \
    || fail "junk model: $OUT"
[ "$(echo "$OUT" | sed -n 4p)" = "cleared None" ] \
    && pass "and clearing it goes back to whatever Claude is configured to use" || fail "clear: $OUT"

# Card first, then the board, then no flag. The board default is read at launch, so
# changing it reaches cards already in the list.
OUT=$(PYTHONPATH="$BOARD" python3 -c "
import pathlib
import pullman.actions.claude
from pullman import sessions, state, settings, actions
state.adopt(pathlib.Path('$STATE_HOME/modelcmd'))
sessions.adopt('rocket')
here = pathlib.Path('/tmp')
def flag(cmd):
    bits = cmd.split()
    return bits[bits.index('--model') + 1] if '--model' in bits else 'none'
print('bare', flag(actions.claude._claude_command('1', 'main', here, False)[0]))
print('card', flag(actions.claude._claude_command('2', 'main', here, False, model='sonnet')[0]))
settings.set_model('opus')
print('board', flag(actions.claude._claude_command('3', 'main', here, False)[0]))
print('override', flag(actions.claude._claude_command('4', 'main', here, False, model='haiku')[0]))
cmd = actions.claude._claude_command('5', 'main', here, False, model='x; rm -rf /')[0]
print('junk', flag(cmd), 'rm -rf' not in cmd)
launches = cmd.count(' claude ')
print('guard', launches > 0 and cmd.count('/claude-session.sh ') == launches)
" 2>&1)
[ "$(echo "$OUT" | sed -n 1p)" = "bare none" ] \
    && pass "a board with no model set launches exactly the command it always did" || fail "bare: $OUT"
[ "$(echo "$OUT" | sed -n 2p)" = "card sonnet" ] \
    && pass "a card's own model reaches its session" || fail "card: $OUT"
[ "$(echo "$OUT" | sed -n 3p)" = "board opus" ] \
    && pass "and the board's default reaches every session that does not name one" || fail "board: $OUT"
[ "$(echo "$OUT" | sed -n 4p)" = "override haiku" ] \
    && pass "a card that names one overrides the board" || fail "override: $OUT"
[ "$(echo "$OUT" | sed -n 5p)" = "junk opus True" ] \
    && pass "a value the allow-list refuses never reaches the shell, and falls back to the default" \
    || fail "junk in command: $OUT"
[ "$(echo "$OUT" | sed -n 6p)" = "guard True" ] \
    && pass "and the environment guard still fronts every Claude the command can launch" || fail "guard: $OUT"

# Every model the page offers is one the launcher accepts, and the snapshot is the
# page's only list.
OUT=$(PYTHONPATH="$BOARD" python3 -c "
import re, pathlib
from pullman import settings
page = pathlib.Path('$PAGE_SRC').read_text()
# A model literal hard-coded into an option would be a second list.
literals = set(re.findall(r'<option value=\"(fable|opus|sonnet|haiku)\"', page))
print('hardcoded', sorted(literals) or 'none')
offered = {m['id']: m['label'] for m in settings.model_choices() if m['agent'] == 'claude'}
print('offered', list(offered))
print('labelled', all(offered.get(m) == m.capitalize() for m in settings.MODELS))
" 2>&1)
[ "$(echo "$OUT" | sed -n 1p)" = "hardcoded none" ] \
    && pass "the page hard-codes no model of its own, so it can offer only what the board sends" \
    || fail "a model is hard-coded into the page: $OUT"
[ "$(echo "$OUT" | sed -n 3p)" = "labelled True" ] \
    && pass "and every model the board offers has a name a person can read" || fail "labels: $OUT"

# A pin is the board's own note, kept in the per-PR record.
OUT=$(PYTHONPATH="$BOARD" python3 -c "
import pathlib
from pullman import state, workflow
state.adopt(pathlib.Path('$STATE_HOME/prpins'))
print('cold', workflow.pinned('3316'))
workflow.set_pinned('3316', True); print('set', workflow.pinned('3316'))
workflow.set_pinned('3316', False); print('cleared', workflow.pinned('3316'))
" 2>&1)
[ "$(echo "$OUT" | sed -n 1p)" = "cold False" ] \
    && pass "an unpinned pull request reads as unpinned, not as missing" || fail "pr pin: $OUT"
[ "$(echo "$OUT" | sed -n 2p)" = "set True" ] \
    && pass "a pull request can be pinned" || fail "pr pin set: $OUT"
[ "$(echo "$OUT" | sed -n 3p)" = "cleared False" ] \
    && pass "and unpinned again" || fail "pr pin clear: $OUT"

section "one board per state directory"

# Two boards on one state directory would overwrite each other's records, so the
# second is refused.

LOCKED="$STATE_HOME/locked"
HOLD_PY="import sys,pathlib;sys.path.insert(0,'$BOARD');from pullman import state
state.adopt(pathlib.Path('$LOCKED'))
state.hold(pathlib.Path('$LOCKED'), 'rocket', pathlib.Path('.'), url='http://127.0.0.1:8787/')
print('held', flush=True)
import time; time.sleep(30)"
python3 -c "$HOLD_PY" >"$WORK/holder.out" 2>&1 &
HOLDER=$!
SLEEPERS+=("$HOLDER")
for _ in 1 2 3 4 5 6 7 8 9 10; do
    grep -q held "$WORK/holder.out" 2>/dev/null && break
    perl -e 'select undef, undef, undef, 0.3'
done

OUT=$(PYTHONPATH="$BOARD" python3 -c "
import pathlib
from pullman import state
state.adopt(pathlib.Path('$LOCKED'))
try:
    state.hold(pathlib.Path('$LOCKED'), 'rocket', pathlib.Path('.')); print('ACCEPTED')
except state.AlreadyRunning as exc: print(exc.explain())
" 2>&1)
case "$OUT" in
    ACCEPTED*) fail "a second board was allowed into a directory another one holds" ;;
    *"already using"*) pass "a second board on the same state directory is refused" ;;
    *) fail "unexpected refusal: $OUT" ;;
esac
case "$OUT" in
    *"pid $HOLDER"*) pass "and the refusal names the process holding it" ;;
    *) fail "refusal did not name the holder ($HOLDER): $OUT" ;;
esac
case "$OUT" in
    *"127.0.0.1:8787"*) pass "and where that board is being served, so it can be reached" ;;
    *) fail "refusal did not carry the holder's URL: $OUT" ;;
esac

# A different directory is a different board, which is what --state-dir is for.
OUT=$(PYTHONPATH="$BOARD" python3 -c "
import pathlib
from pullman import state
state.adopt(pathlib.Path('$STATE_HOME/elsewhere'))
state.hold(pathlib.Path('$STATE_HOME/elsewhere'), 'rocket', pathlib.Path('.')); print('ok')
" 2>&1)
[ "$OUT" = "ok" ] \
    && pass "a board pointed at its own directory is unaffected" || fail "second dir: $OUT"

# The pool lock holds even across --state-dir: sessions are named per project, so
# every board for a project reaps the same pool.
POOL_PY="import sys;sys.path.insert(0,'$BOARD');from pullman import state
state.hold_pool('rocket-pooltest')
print('held', flush=True)
import time; time.sleep(30)"
HOME="$STATE_HOME/poolhome" python3 -c "$POOL_PY" >"$WORK/pool.out" 2>&1 &
POOLER=$!
# Off the job table, so the kill in cleanup does not print "Terminated".
disown "$POOLER" 2>/dev/null || true
SLEEPERS+=("$POOLER")
for _ in 1 2 3 4 5 6 7 8 9 10; do
    grep -q held "$WORK/pool.out" 2>/dev/null && break
    perl -e 'select undef, undef, undef, 0.3'
done
OUT=$(HOME="$STATE_HOME/poolhome" PYTHONPATH="$BOARD" python3 -c "
from pullman import state
try:
    state.hold_pool('rocket-pooltest'); print('ACCEPTED')
except state.AlreadyRunning as exc: print(exc.explain())
" 2>&1)
case "$OUT" in
    ACCEPTED*) fail "a second board was allowed to reap a pool another board holds" ;;
    *"holds rocket-pooltest's sessions"*) pass "a second board is refused the project's sessions" ;;
    *) fail "unexpected pool refusal: $OUT" ;;
esac
case "$OUT" in
    *"--state-dir does not make this safe"*)
        pass "and it says why a separate --state-dir is not the way past it" ;;
    *) fail "the pool refusal does not name the --state-dir trap: $OUT" ;;
esac
# A different project is a different pool, so nothing here blocks a second repo.
OUT=$(HOME="$STATE_HOME/poolhome" PYTHONPATH="$BOARD" python3 -c "
from pullman import state
state.hold_pool('some-other-project'); print('ok')
" 2>&1)
[ "$OUT" = "ok" ] \
    && pass "another project's board is unaffected" || fail "other pool: $OUT"

# The lock rides the file descriptor, so the kernel drops it however the holder dies.
kill "$HOLDER" 2>/dev/null
wait "$HOLDER" 2>/dev/null
OUT=$(PYTHONPATH="$BOARD" python3 -c "
import pathlib
from pullman import state
state.adopt(pathlib.Path('$LOCKED'))
state.hold(pathlib.Path('$LOCKED'), 'rocket', pathlib.Path('.')); print('ok')
" 2>&1)
[ "$OUT" = "ok" ] \
    && pass "a killed board's lock is released, with no stale-pid guessing" || fail "reclaim: $OUT"

section "a copied selection is text, not the grid it was drawn on"

# Copying a terminal selection rebuilds it from the buffer, without the left gutter
# or the terminal's hard wraps. Driven against a stand-in buffer.
if ! command -v node >/dev/null 2>&1; then
    skip "node is not installed, so the page's JS cannot be driven"
else
    if OUT=$(page_js "$FIXTURES/board-selection-harness.js" 2>&1); then
        echo "$OUT" | grep '^  ok' | sed 's/^/  /' | sed 's/^    ok/  ok /'
        pass "every selection case round-trips as written text"
    else
        fail "selection copy: $(echo "$OUT" | grep -A2 -E 'FAIL|Error' | head -6 | tr '\n' ' ')"
    fi
fi

section "a path is clickable in the terminal wherever it is scrolled to, and in the agent view"

if ! command -v node >/dev/null 2>&1; then
    skip "node is not installed, so the page's JS cannot be driven"
else
    if OUT=$(page_js "$FIXTURES/board-pathlinks-harness.js" 2>&1); then
        echo "$OUT" | grep '^  ok' | sed 's/^  ok/  ok /'
        pass "a path resolves from the line it is actually on"
    else
        fail "path links: $(echo "$OUT" | grep -A2 -E 'FAIL|Error' | head -6 | tr '\n' ' ')"
    fi
fi

section "a pin lifts a card over the whole column, not over its own group"

if ! command -v node >/dev/null 2>&1; then
    skip "node is not installed, so the page's JS cannot be driven"
else
    if OUT=$(page_js "$FIXTURES/board-pins-harness.js" 2>&1); then
        echo "$OUT" | grep '^  ok' | sed 's/^  ok/  ok /'
        pass "a pinned card leads the column whichever group it came from"
    else
        fail "pins: $(echo "$OUT" | grep -A2 -E 'FAIL|Error' | head -6 | tr '\n' ' ')"
    fi
fi

section "a pasted screenshot becomes a path in the prompt"

if ! command -v node >/dev/null 2>&1; then
    skip "node is not installed, so the page's JS cannot be driven"
else
    if OUT=$(page_js "$FIXTURES/board-paste-harness.js" 2>&1); then
        echo "$OUT" | grep '^  ok' | sed 's/^  ok/  ok /'
        pass "a paste keeps its bytes for the board, whether or not the pasteboard could be read"
    else
        fail "paste: $(echo "$OUT" | grep -A2 -E 'FAIL|Error' | head -6 | tr '\n' ' ')"
    fi
fi
if command -v node >/dev/null 2>&1; then
    if OUT=$(page_js "$FIXTURES/board-prompt-field-harness.js" 2>&1); then
        echo "$OUT" | grep '^  ok' | sed 's/^  ok/  ok /'
        pass "a file in a prompt is a chip that shows its upload, and the prompt waits for it"
    else
        fail "prompt field: $(echo "$OUT" | grep -A2 -E 'FAIL|Error' | head -6 | tr '\n' ' ')"
    fi
fi
grep -A 2 '^\.filechip {' "$PKG/web/board.css" | contains -F 'vertical-align: baseline' \
    && grep '^\.fcname {' "$PKG/web/board.css" | contains -F 'align-self: baseline' \
    && pass "a chip's name sits on the baseline of the text around it, whatever its icon" \
    || fail "a chip is no longer lined up by its name, so its icon or picture moves it"
grep '^\.fcname > span {' "$PKG/web/board.css" | contains -F -e '-webkit-line-clamp: 1' \
    && grep '^\.fcname > :empty {' "$PKG/web/board.css" | contains -F 'display: none' \
    && pass "a chip's name is no line of a message cut to a few, and a short name stays level" \
    || fail "Safari counts a chip's name as a line of the message around it, or a short name lifts its chip"
while IFS='|' read -r file field; do
    contains -F "$field" <"$PKG/web/$file" \
        && pass "a file shows as a chip in the box $field" \
        || fail "the box $field in $file is no prompt field, so a pasted file shows as a path"
done <<'FIELDS'
index.html|<prompt-field id="todo-prompt"
js/agent.js|<prompt-field id="agv-in"
js/agent.js|<prompt-field ${attrs} data-keep=
js/coordinator.js|<prompt-field id="cv-msg"
js/coordinator.js|<prompt-field data-coown=
js/prview.js|<prompt-field id="bl-new"
js/prview.js|<prompt-field class="bledit"
js/upnext.js|<prompt-field data-upedit
js/notrunning.js|<prompt-field id="start-text"
js/issueact.js|<prompt-field placeholder="The card's prompt"
FIELDS
if command -v node >/dev/null 2>&1; then
    OUT=$(page_js - 2>&1 <<'JS'
const shot = "/s/drops/1797500002-a1b2c3d4/pasted-2026-12-17-200135.png", posted = [];
backlogPost = async payload => { posted.push(payload); return true; };
BACKLOG_SUBJECT = "7";
BACKLOG_DATA = { items: [{ id: "a", prompt: `see ${shot}` }], sent: [{ id: "b", prompt: `see ${shot}` }] };
BACKLOG_SENT_OPEN = true;
el("pv-backlog").hidden = false;
renderBacklog();
console.log("rows", el("pv-backlog").innerHTML.split(`class="filechip" data-file="${shot}"`).length - 1);
(async () => {
  let landed = null;
  const box = el("bl-new");
  box.holdFor = (button, go) => { landed = go; return true; };
  await backlogAdd();
  const waited = !!landed && !posted.length;
  box.holdFor = () => false;
  box.value = `look at ${shot}`;
  await landed();
  console.log("add", waited, posted.length, posted[0].prompt === `look at ${shot}`, box.value === "");
  // A file pasted while the board answers counts as a space until it lands.
  backlogPost = async () => { box.value += " "; return true; };
  box.value = "next";
  await backlogAdd();
  console.log("pasted", box.value === "next ");
  const row = Object.assign(document.createElement("prompt-field"), { value: "new a", release() { this.held = null; } });
  row.dataset.blBox = "a";
  globalThis.CSS = { escape: s => s };
  document.querySelector = sel => (sel.startsWith("[data-bl-box") ? row : null);
  BACKLOG_DATA.items.push({ id: "c", prompt: "then this" });
  for (const stored of [false, true]) {
    posted.length = 0;
    backlogPost = async payload => { posted.push(payload); return stored; };
    BACKLOG_EDITING = "a";
    row.holdFor = (button, go) => { row.held = {}; landed = go; return true; };
    await backlogAction("save", "a");
    await backlogAction("edit", "c");
    const waits = BACKLOG_EDITING === "a" && !posted.length;
    row.release();
    row.holdFor = () => false;
    await landed();
    console.log("switch", waits, posted.map(p => `${p.action} ${p.id} ${p.prompt}`).join(), BACKLOG_EDITING);
  }
  const pane = el("pv-backlog"), moved = [];
  box.holdOn = button => moved.push(`new ${button}`);
  row.holdOn = button => moved.push(`row ${button}`);
  pane.querySelector = sel => ({ "[data-bl-box]": row, "[data-bl=add]": "add", "[data-bl=save]": "save" })[sel] || null;
  renderBacklog();
  console.log("redrawn", moved.sort().join());
  const toasts = [];
  toast = msg => { toasts.push(msg); };
  backlogSubject = () => "7";
  loadBacklog = () => new Promise(done => { landed = done; });
  for (const drawn of [true, false]) {
    pane.querySelector = sel => (drawn && sel === "#bl-new" ? box : null);
    pane.innerHTML = "before";
    const opening = openBacklog(), pending = pane.innerHTML;
    landed("no answer");
    await opening;
    console.log("shown", drawn, pending, pane.innerHTML, toasts.splice(0).join());
  }
})();
JS
)
    [ "$OUT" = "rows 2
add true 1 true true
pasted true
switch true edit a new a a
switch true edit a new a c
redrawn new add,row save
shown true before before no answer
shown false <div class=\"empty\">Reading the backlog…</div> <div class=\"empty\">no answer</div> " ] \
        && pass "the backlog shows a file as a chip, Add and Save wait for one on its way, also through a redraw or a hidden drawer, and Edit on another row waits for the save" \
        || fail "backlog files: $OUT"
fi
grep -q 'window.addEventListener(type, refuseStrayFile)' "$PKG/web/js/boot.js" \
    && pass "a file dropped beside every target does not replace the board" \
    || fail "a file dropped beside every target is left to the window"

section "a pull request card names its last commit"

if ! command -v node >/dev/null 2>&1; then
    skip "node is not installed, so the page's JS cannot be driven"
else
    OUT=$(page_js - 2>&1 <<'JS'
const sha = "0123456789abcdef0123456789abcdef01234567";
const on = branchLine({ branch: "fix/a-long-branch", head_sha: sha });
const off = branchLine({ branch: "fix/a-long-branch", head_sha: null });
console.log(on.includes(">0123456789<") && on.includes(sha) && on.includes(">fix/a-long-branch<")
  && !off.includes("prsha") && off.includes(">fix/a-long-branch<") ? "ok" : on + " | " + off);
const gone = state => {
  const card = prCard({ number: 7, title: "a", state, branch: "fix/a-long-branch", head_sha: sha });
  return /<h5>a<\/h5>\s*<div class="prbranch"><span class="prname"[^>]*>fix\/a-long-branch<\/span><span class="prsha"/.test(card) ? state : card;
};
console.log("gone", gone("MERGED"), gone("CLOSED"));
JS
)
    [ "$(echo "$OUT" | head -1)" = "ok" ] \
        && pass "the card shows the branch's last commit, and only when GitHub named one" \
        || fail "branch line: $OUT"
    echo "$OUT" | grep -qx "gone MERGED CLOSED" \
        && pass "a merged or closed card shows its branch and commit under the title, as an open one does" \
        || fail "gone card branch line: $OUT"
fi
grep -A 2 -F '.prbranch .prsha' "$PAGE_SRC" | contains -F 'flex: none' \
    && pass "and a long branch name truncates before the commit does" \
    || fail "the commit on the card can be truncated by a long branch name"

section "text boxes undo and edit as in any Mac app"

# A text box in a web view undoes only when a menu item sends it `undo:`.
for item in 'PredefinedMenuItem::undo(' 'PredefinedMenuItem::redo(' '"pasteAsPlainText:"' '"delete:"'; do
    grep -qF "$item" "$PKG/shell/tauri/src/macos.rs" && pass "the Edit menu carries $item" \
        || fail "the Edit menu lost $item"
done
# A dropped path assigned to `value` would wipe the prompt's undo history.
awk '/^function insertText/,/^\}/' "$PAGE_SRC" | contains -F 'execCommand("insertText"' \
    && pass "a dropped path is inserted on the prompt's undo stack" \
    || fail "the page no longer inserts through the browser's own insertText, so a drop wipes the prompt's undo history"
if command -v node >/dev/null 2>&1; then
    OUT=$(page_js - 2>&1 <<'JS'
const box = el("todo-prompt");
const drop = (value, at) => { box.value = value; box.selectionStart = box.selectionEnd = at; insertAtCaret(box, "/a/b.png "); return box.value; };
console.log(JSON.stringify([drop("", 0), drop("see ", 4), drop("why?", 4), drop("ab", 1)]));
JS
)
    [ "$OUT" = '["/a/b.png ","see /a/b.png ","why? /a/b.png ","a /a/b.png b"]' ] \
        && pass "a dropped path is set apart from the word before the caret" \
        || fail "a dropped path runs into the word before it: $OUT"
fi
# The terminal holds ⌘Z back, or the menu's Undo edits xterm's input box and types into Claude.
grep -A 5 -F '⌘Z and ⇧⌘Z do nothing here' "$PAGE_SRC" | contains -F 'return false' \
    && pass "the terminal holds ⌘Z back from the menu's Undo" \
    || fail "the terminal lets ⌘Z through to the menu's Undo"

section "two lanes sharing a label read apart on the runner"

# A tab whose label another lane shares carries its lane id.
if ! command -v node >/dev/null 2>&1; then
    skip "node is not installed, so the page's JS cannot be driven"
else
    if OUT=$(page_js - 2>&1 <<'JS'
STATE = { appRunLanes: [
  { id: "ios-device", label: "iPhone", empty_log_note: "Only stdout arrives from the phone." },
  { id: "mac", label: "Mac" }, { id: "other-mac", label: "Mac" }, { id: "ios-sim", label: "Simulator" },
] };
let fails = 0;
const eq = (want, got, what) => {
  if (want === got) console.log("  ok  " + what);
  else { console.log("FAIL " + what + ": want " + JSON.stringify(want) + ", got " + JSON.stringify(got)); fails++; }
};
const tab = lane => [laneTabLabel(lane).label, laneTabLabel(lane).tag].join("|");
eq("Mac|mac", tab("mac"), "a tab whose label another lane shares carries its lane id");
eq("Mac|other-mac", tab("other-mac"), "and so does the lane it shares the label with");
eq("iPhone|", tab("ios-device"), "a label no other lane shares carries no tag");
eq("unknown", runLabel("unknown"), "a lane the board does not name is called by its id");
eq("Only stdout arrives from the phone.", emptyAppLogNote("ios-device"), "an empty app log says what the lane's config says");
eq("The app has not written anything yet.", emptyAppLogNote("mac"), "and the plain fact where it says nothing");
DEVICES = { mac: [{ id: "a", name: "A" }], "other-mac": [{ id: "b", name: "B" }], "ios-sim": [{ id: "c", name: "C" }] };
PRVIEW = "7";
eq("Mac Simulator", [...runMenuHTML().matchAll(/class="ipop-h">([^<]+)/g)].map(m => m[1]).join(" "),
  "lanes sharing a label share one group in the menu beside a pull request's Run");
process.exit(fails ? 1 : 0);
JS
    ); then
        echo "$OUT" | grep '^  ok'
        pass "lanes sharing a label read apart on the runner page"
    else
        fail "lane labels: $(echo "$OUT" | grep -E 'FAIL|Error' | head -6 | tr '\n' ' ')"
    fi
fi
grep -q '^#runner > \.runnerbar > \* { flex-shrink: 0; white-space: nowrap; }' "$PAGE" &&
    grep -q '<div class="racts">' "$PAGE" &&
    grep -q '^\.rtab { flex-shrink: 0; white-space: nowrap; }' "$PAGE" &&
    pass "the runner bar's tabs and buttons stay on one line rather than wrapping" ||
    fail "a squeezed runner bar can wrap its tabs and buttons onto two lines"
grep -q 'devSel.hidden = (DEVICES\[run.platform\] || \[\]).length <= 1;' "$PAGE" &&
    pass "a lane offering one device or none draws no picker, since there is no choice to make" ||
    fail "a lane with a single target offers a device picker for it"

section "a pull request opens on the device its labels point at"

# The PR view's picker starts on the one lane the pull request's labels name, else
# on the default lane.
if ! command -v node >/dev/null 2>&1; then
    skip "node is not installed, so the page's JS cannot be driven"
else
    if OUT=$(page_js - 2>&1 <<'JS'
const store = {};
localStorage = { getItem: k => store[k] ?? null, setItem: (k, v) => { store[k] = v; } };
STATE = { appRunLanes: [
  { id: "ios-device", pr_labels: ["ios"], default: true },
  { id: "mac", pr_labels: ["desktop"] },
  { id: "ios-sim" },
  { id: "android", pr_labels: ["android"], preferred: "TESTSERIAL01", pair: true },
] };
DEVICES = {
  "ios-device": [{ id: "phone" }],
  "mac": [{ id: "desktop" }],
  "ios-sim": [{ id: "latest", virtual: true }],
  "android": [
    { id: "avd-Pixel_9", virtual: true },
    { id: "adb-0123456789ab-ajqUCh._adb-tls-connect._tcp" },
    { id: "adb-TESTSERIAL01-Ls5dpb._adb-tls-connect._tcp" },
  ],
};
let fails = 0;
const eq = (want, got, what) => {
  if (want === got) console.log("  ok  " + what);
  else { console.log("FAIL " + what + ": want " + JSON.stringify(want) + ", got " + JSON.stringify(got)); fails++; }
};
const usualDevice = labels => defaultRunTarget(labels).id;
eq("desktop", usualDevice(["desktop"]), "a pull request whose labels match one lane alone opens there");
eq("adb-TESTSERIAL01-Ls5dpb._adb-tls-connect._tcp", usualDevice(["android", "enhancement"]),
   "on its preferred device, past an emulator and another phone listed first");
eq("phone", usualDevice(["ios"]), "an iOS one opens on the iPhone");
eq("phone", usualDevice(["ios", "android", "core"]), "one matching several lanes opens on the default lane");
eq("phone", usualDevice(["android", "desktop"]), "even when the default lane is not among them");
eq("phone", usualDevice(["core", "ffi"]), "one matching no lane opens on the default lane");
eq("phone", usualDevice([]), "and so does a pull request with no labels yet");
eq("phone", usualDevice(undefined), "or none read at all");
rememberDevice("android", "adb-0123456789ab-ajqUCh._adb-tls-connect._tcp");
eq("adb-0123456789ab-ajqUCh._adb-tls-connect._tcp", usualDevice(["android"]),
   "the phone a lane last ran on wins over its preferred one");
rememberDevice("android", "adb-gone-phone._adb-tls-connect._tcp");
eq("adb-TESTSERIAL01-Ls5dpb._adb-tls-connect._tcp", usualDevice(["android"]),
   "and a remembered phone that is not attached falls back to the preferred one");
localStorage = { getItem: () => { throw new Error("blocked"); }, setItem: () => { throw new Error("blocked"); } };
rememberDevice("android", "adb-0123456789ab-ajqUCh._adb-tls-connect._tcp");
eq("adb-TESTSERIAL01-Ls5dpb._adb-tls-connect._tcp", usualDevice(["android"]),
   "as does storage this browser will not give the page");
DEVICES.android = DEVICES.android.filter(d => !d.id.includes("TESTSERIAL01"));
eq("adb-0123456789ab-ajqUCh._adb-tls-connect._tcp", usualDevice(["android"]),
   "with the preferred phone away, the first real device, never the emulator");
DEVICES.android = [{ id: "avd-Pixel_9", virtual: true }];
eq("avd-Pixel_9", usualDevice(["android"]), "and an emulator only when nothing else is attached");
DEVICES.mac = [];
eq("phone", usualDevice(["desktop"]), "a lane offering nothing falls back to the default lane");
STATE.appRunLanes = STATE.appRunLanes.map(l => ({ ...l, default: false }));
eq("phone", usualDevice(["core"]), "with no default lane, the first configured lane takes it");
STATE.appRunLanes = [];
eq(null, defaultRunTarget(["ios"]), "and a board with no lanes names no target");
process.exit(fails ? 1 : 0);
JS
    ); then
        echo "$OUT" | grep '^  ok'
        pass "the PR view's picker starts on the target the labels name"
    else
        fail "default target: $(echo "$OUT" | grep -E 'FAIL|Error' | head -6 | tr '\n' ' ')"
    fi
fi
out=$(PYTHONPATH="$BOARD" python3 -c "
from pullman import config
from pathlib import Path
print(config._appruns({'dir': '/tmp/x', 'lanes': {'phone': {'preferred': 'RFCT'}}}, Path('.'), 'rocket').lanes[0].preferred)
try:
    config._appruns({'dir': '/tmp/x', 'lanes': {'phone': {'preferred': 3}}}, Path('.'), 'rocket')
    print('accepted')
except config.ConfigError:
    print('refused')
" 2>&1)
[ "$out" = "$(printf "RFCT\nrefused")" ] &&
    pass "the preferred device is read from each lane's config, and a non-string is refused" ||
    fail "a lane's preferred device is not read as a string: $out"

section "the board's own bars move the native window"

# A press in the band starts a window drag through the shell. This pins which
# presses count.
if ! command -v node >/dev/null 2>&1; then
    skip "node is not installed, so the page's JS cannot be driven"
else
    if OUT=$(page_js "$FIXTURES/board-windowdrag-harness.js" 2>&1); then
        echo "$OUT" | grep '^  ok' | sed 's/^  ok/  ok /'
        pass "a press in a bar moves the window, and a control in it keeps its click"
    else
        fail "window drag: $(echo "$OUT" | grep -A1 -E 'FAIL|Error' | head -6 | tr '\n' ' ')"
    fi
fi
# The Tauri page reaches the window API through `withGlobalTauri`, and the drag is
# the one call its origin is granted.
grep -q '"withGlobalTauri": true' "$PKG/shell/tauri/tauri.conf.json" \
    && grep -qF '"core:window:allow-start-dragging"' "$PKG/shell/tauri/src/main.rs" \
    && pass "the Tauri shell exposes its window API to the page and lets it start a drag" \
    || fail "the Tauri page cannot reach startDragging, or is not allowed to call it"
# WebKit hands a dragged file to the topmost page even while that page is hidden.
sed -n '/fn commit_switch(/,/^}/p' "$PKG/shell/tauri/src/host.rs" | grep -qF 'macos::raise(&page)' \
    && sed -n '/fn raise(/,/^}/p' "$PKG/shell/tauri/src/macos.rs" | grep -qF 'NSWindowOrderingMode::Above, None)' \
    && pass "the Tauri shell raises the repo it shows, so a dropped file lands on it" \
    || fail "a file dropped on the shown repo goes to a hidden one above it"
# The opener plugin's click script would send a link to `open_url`, which the
# page's origin is not granted, so the click errors and nothing opens.
grep -qF '.open_js_links_on_click(false)' "$PKG/shell/tauri/src/main.rs" \
    && pass "a link click in the Tauri page opens through the shell, not the opener plugin's script" \
    || fail "the Tauri opener plugin intercepts link clicks, which its origin may not call"

section "opening a pull request shows its running converge"

# A running converge outranks a newer main session opened to watch it.
if ! command -v node >/dev/null 2>&1; then
    skip "node is not installed, so the page's JS cannot be driven"
else
    if OUT=$(page_js - 2>&1 <<'JS'
const showNoSessionPage = showNoSession;
let mounted = null, sessions = [], pulls = {};
// The stand-in page has every element, and the command tag of the start card begins hidden.
el("start-cmd").hidden = true;
setViewHash = () => {};
renderPRView = () => {};
showNoSession = () => {};
prByNumber = n => pulls[String(n)];
mountTerminal = name => { mounted = name; };
fetch = async () => ({ json: async () => ({ sessions }) });
let fails = 0;
const check = (name, got, want) => {
  if (got === want) console.log("  ok  " + name);
  else { fails++; console.log("  FAIL " + name + " - got " + got + ", want " + want); }
};
(async () => {
  sessions = [{ name: "rocket-pr-7-converge", kind: "converge", touched: 1 },
              { name: "rocket-pr-7", kind: "main", touched: 2 }];
  pulls = { "7": { pr_run: { running: true } } };
  await openPRView(7);
  check("a running converge is shown over a newer main session", mounted, "rocket-pr-7-converge");
  pulls = { "7": { pr_run: { running: false, stop: "ready" } } };
  await openPRView(7);
  check("once it has stopped, the newest session is shown again", mounted, "rocket-pr-7");
  pulls = {};
  sessions = [{ name: "rocket-pr-7-review", kind: "review", touched: 3 },
              { name: "rocket-pr-7", kind: "main", touched: 2 }];
  await openPRView(7);
  check("and a review just started still lands first", mounted, "rocket-pr-7-review");

  // Sessions something else starts or ends while the view is open.
  STATE = { project: { sessions: { pr_prefix: "rocket-pr-" } } };
  const mountPlain = mountTerminal;
  mountTerminal = name => { mounted = TERM_SESSION = name; };
  sessions = [];
  const early = performance.now() - 1;
  await openPRView(7);
  const answer = (shown, pr_sessions, at = performance.now() + 1) => {
    TERM_SESSION = shown;
    mounted = null;
    applyWorkflow({ pr_sessions }, at);
    return `${mounted} ${PRVIEW_LIVE.join("+")}`;
  };
  const main = "rocket-pr-7", converge = "rocket-pr-7-converge";
  check("an answer asked before the view opened is ignored", answer(null, { 7: ["converge"] }, early), "null ");
  check("another pull request's session is not shown", answer(null, { 8: ["main"] }), "null ");
  check("a converge started elsewhere opens in an empty view", answer(null, { 7: ["main", "converge"] }), `${converge} main+converge`);
  check("an ended session leaves the list", answer(main, { 7: ["main"] }), "null main");
  check("a converge beside a live session is only listed", answer(main, { 7: ["converge", "main"] }), "null main+converge");
  check("a board that sends no sessions changes nothing", answer(main, undefined), "null main+converge");
  answer(main, { 7: ["main"] });
  check("a converge that ended the session on screen takes its place", answer(main, { 7: ["converge"] }), `${converge} converge`);
  for (const [kind, name] of [["converge", converge], ["main", main]]) {
    answer(name, {});
    check(`a ${kind} session that ended and started again is attached again`, answer(name, { 7: [kind] }), `${name} ${kind}`);
  }
  answer(main, {});
  const selection = selectionLive;
  selectionLive = within => within === "#pv-term";
  check("but not while the reader selects text there", answer(main, { 7: ["converge"] }), "null ");
  selectionLive = selection;
  check("and it is attached once the selection is gone", answer(main, { 7: ["converge"] }), `${converge} converge`);
  answer(main, {});
  const cardUsed = startCardUsed;
  startCardUsed = () => true;
  check("nor over a start card with text in it", answer(null, { 7: ["converge"] }), "null ");
  startCardUsed = cardUsed;
  check("and it is attached once the card is cleared", answer(null, { 7: ["converge"] }), `${converge} converge`);
  answer(main, {});
  AGENT_VIEW = { session: main, spec: {} };
  agentRenderHost = () => {};
  agentDrafts = () => ({ [main]: "half a message" });
  check("nor over an unsent draft", answer(null, { 7: ["converge"] }), "null converge");
  AGENT_VIEW = null;
  answer(main, {});
  const sessionsFetch = fetch;
  let launched;
  fetch = async (url, init) => (init ? new Promise(done => { launched = done; }) : sessionsFetch(url));
  sessions = [{ name: converge, kind: "converge", touched: 1 }];
  const launch = prAction("converge");
  const during = performance.now();
  check("the page's own launch is left to finish", answer(null, { 7: ["main"] }), "null ");
  launched({ ok: true, json: async () => ({ ok: true, session: converge }) });
  await launch;
  await new Promise(r => setTimeout(r, 0));
  check("and an answer asked during it does not undo it", answer(converge, { 7: ["main"] }, during), "null converge");
  fetch = sessionsFetch;
  answer(converge, { 7: ["main"] });
  VIEW_MOVES.set(main, "terminal");
  check("a session moving to the other view is left to finish", answer(main, {}), "null main");
  VIEW_MOVES.clear();
  answer(null, { 7: ["converge"] });
  PRVIEW = "work:rocket-work-a";
  check("a work session's view takes no pull request's sessions", answer(null, { 7: ["main"] }), "null converge");
  PRVIEW = "7";
  mountTerminal = mountPlain;
  TERM_SESSION = null;

  const tabs = [];
  showPRTab = tab => tabs.push(tab);
  let posted = null;
  fetch = async (url, init) => {
    if (url === "/api/session") posted = JSON.parse(init.body);
    return { ok: true, json: async () => (url.startsWith("/api/resumable") ? { resumable: { converge: 60 } }
      : { ok: true, session: "rocket-pr-7-converge", sessions: [] }) };
  };
  shownSession = () => "";
  el("pv-term").isConnected = true;
  mounted = null;
  PRVIEW_REVIVED = null;
  const running = STATE, showSavedPage = showSaved;
  let saved = 0;
  showSaved = async () => { saved++; return true; };
  STATE = { ...running, pause: { phase: "paused" } };
  await showNoSessionPage();
  check("a paused board shows the saved conversation and can still revive it later", `${mounted} ${saved} ${PRVIEW_REVIVED}`, "null 1 null");
  STATE = running;
  showSaved = showSavedPage;
  await showNoSessionPage();
  await new Promise(r => setTimeout(r, 0));
  check("a session brought back by itself leaves the reader's tab", `${mounted} ${tabs}`, "rocket-pr-7-converge ");
  check("and never starts a new conversation", `${posted.action} ${posted.resume}`, "reopen-converge true");
  await prAction("converge");
  check("and one the reader starts comes to the front", String(tabs), "session");
  process.exit(fails ? 1 : 0);
})();
JS
    ); then
        echo "$OUT" | grep '^  ok' | sed 's/^  ok/  ok /'
        pass "opening a pull request lands on what is running in it"
    else
        fail "open view: $(echo "$OUT" | grep -E 'FAIL|Error' | head -4 | tr '\n' ' ')"
    fi
fi

section "a reload keeps the app runner on the tab it showed"

# The runner reopens on the lane tab the reader last chose.
if ! command -v node >/dev/null 2>&1; then
    skip "node is not installed, so the page's JS cannot be driven"
else
    if OUT=$(page_js - 2>&1 <<'JS'
let opened = [], hash = null;
STATE = { project: { sessions: { pr_prefix: "rocket-pr-", ask: "rocket-ask", coordinator: "rocket-coordinator" } } };
openPRView = n => opened.push("pr " + n);
openWorkSession = id => opened.push("work " + id);
openAsk = fresh => opened.push("ask " + fresh);
openCoordinator = fresh => opened.push("coordinator " + fresh);
openRunner = () => opened.push("runner " + RUNNER_DEV);
setViewHash = h => { hash = h; };
let fails = 0;
const check = (name, got, want) => {
  if (got === want) console.log("  ok  " + name);
  else { fails++; console.log("  FAIL " + name + " - got " + got + ", want " + want); }
};
openViewForHash("runner=mac");
check("a reload on the Mac tab opens the runner on the Mac tab", opened.pop(), "runner mac");
RUNNER_DEV = "ios-device";
openViewForHash("runner");
check("a bare runner hash keeps the lane it has", opened.pop(), "runner ios-device");
openViewForHash("pr=6812");
check("a pull request hash still opens that pull request", opened.pop(), "pr 6812");
openViewForHash("work=rocket-ask");
check("a reload on the chat session asks the board for it, which brings it back if it is gone", opened.pop(), "ask false");
openViewForHash("work=rocket-coordinator");
check("and so does a reload on the coordinator", opened.pop(), "coordinator false");
openViewForHash("work=rocket-work-a26aeb60a56e");
check("a task session's hash still opens that session", opened.pop(), "work rocket-work-a26aeb60a56e");
openViewForHash("work=comet-ask");
check("another board's chat session is not this board's", opened.pop(), "work comet-ask");
openViewForHash("runner=mac; alert(1)");
check("a hash that is not a lane name opens nothing", opened.length + "/" + hash, "0/");
process.exit(fails ? 1 : 0);
JS
    ); then
        echo "$OUT" | grep '^  ok' | sed 's/^  ok/  ok /'
        pass "the runner's hash names its tab, and a reload opens that tab"
    else
        fail "runner hash: $(echo "$OUT" | grep -E 'FAIL|Error' | head -4 | tr '\n' ' ')"
    fi
fi
PAGE_JS="$PAGE_SRC"
[ "$(grep -cE '(enterView|setViewHash)\(`runner=\$\{RUNNER_DEV\}`\);' "$PAGE_JS")" = 2 ] \
    && pass "opening the runner and switching its tab both record the tab" \
    || fail "the runner does not record its tab on open and on every switch"

section "a reload keeps the pull request's tab and the panel tab under it"

# Conversation, Commits, Checks and Files changed reopen on a reload, and closing the
# view lands on the panel tab it was opened from.
if ! command -v node >/dev/null 2>&1; then
    skip "node is not installed, so the page's JS cannot be driven"
else
    if OUT=$(page_js - 2>&1 <<'JS'
let opened = [], hash = null, decks = [];
STATE = { project: { sessions: { pr_prefix: "rocket-pr-", ask: "rocket-ask", coordinator: "rocket-coordinator" } } };
openPRView = n => { PRVIEW = String(n); PR_TAB = "session"; opened.push("pr " + n); };
openWorkSession = id => opened.push("work " + id);
renderPRView = () => {};
renderConversation = () => {};
renderPRFiles = () => {};
refreshPRFiles = () => {};
setViewHash = h => { hash = h; };
frontView = () => "prview";
const realShowDeck = showDeck;
showDeck = tab => { decks.push(tab); realShowDeck(tab); };
let fails = 0;
const check = (name, got, want) => {
  if (got === want) console.log("  ok  " + name);
  else { fails++; console.log("  FAIL " + name + " - got " + got + ", want " + want); }
};
openViewForHash("pr=6812/conversation");
check("a reload on Conversation reopens that pull request on Conversation", opened.pop() + " " + PR_TAB, "pr 6812 conversation");
showPRTab("files");
check("switching tabs records the tab", hash, "pr=6812/files");
showPRTab("session");
check("Session, the tab a pull request opens on, keeps the plain hash", hash, "pr=6812");
frontView = () => "settings";
showPRTab("checks");
check("a tab switch under Settings leaves the hash alone", hash, "pr=6812");
frontView = () => "prview";
openViewForHash("pr=6812");
check("a plain pull request hash still opens on Session", opened.pop() + " " + PR_TAB, "pr 6812 session");
openViewForHash("pr=6812/nope");
check("a tab the view does not have leaves it on Session", opened.pop() + " " + PR_TAB, "pr 6812 session");
PRVIEW = "work:rocket-work-a26aeb60a56e";
check("a task session in the same view keeps its own hash", prViewHash(), "work=rocket-work-a26aeb60a56e");

showDeck("work");
check("the panel tab is kept for a reload", sessionStorage.getItem(DECK_KEY), "work");
decks = [];
location.hash = "#pr=6812/checks";
restoreView();
check("a reload over a pull request brings back the panel tab under it first", decks.join(",") + " " + WORK_ON, "work true");
check("and then the pull request on its tab", opened.pop() + " " + PR_TAB, "pr 6812 checks");
decks = [];
location.hash = "#issues";
restoreView();
check("a hash naming a panel tab wins over the kept one", decks.join(",") + " " + ISSUES_ON, "issues true");
sessionStorage.setItem(DECK_KEY, "work");
decks = [];
location.hash = "#review";
restoreView();
check("the To review tab's hash wins over the kept one too", decks.join(","), "review");
sessionStorage.setItem(DECK_KEY, "work");
decks = [];
location.hash = "#pulls";
restoreView();
check("the Pull requests tab's hash wins over the kept one too", decks.join(","), "pulls");
sessionStorage.setItem(DECK_KEY, "work");
decks = [];
location.hash = "";
restoreView();
check("and so does a hash naming none, which is the merge queue", decks.join(",") + " " + WORK_ON, " false");
check("which forgets the kept tab", sessionStorage.getItem(DECK_KEY), null);
sessionStorage.setItem(DECK_KEY, "work");
decks = [];
location.hash = "#todo";
restoreView();
check("a reload with the compose sheet open keeps its hash over the kept panel tab", decks.join(",") + " " + hash, "work todo");
process.exit(fails ? 1 : 0);
JS
    ); then
        echo "$OUT" | grep '^  ok' | sed 's/^  ok/  ok /'
        pass "the pull request's hash names its tab, and a reload keeps it and the panel tab"
    else
        fail "pull request tab hash: $(echo "$OUT" | grep -E 'FAIL|Error' | head -4 | tr '\n' ' ')"
    fi
fi

section "the board app may reach the phones on the local network"

# Without the usage string macOS silently refuses Local Network access, and the adb
# server the app starts reaches no phone.
grep -q '<key>NSLocalNetworkUsageDescription</key>' "$PKG/shell/tauri/Info.plist" \
    && pass "the board app asks macOS for Local Network access, so the adb server it starts can reach a phone" \
    || fail "the board app no longer asks for Local Network access"

section "the runner warns when the phone it would run on is not there"

# Only a lane that pairs phones offers pairing again from its warning.
if ! command -v node >/dev/null 2>&1; then
    skip "node is not installed, so the page's JS cannot be driven"
else
    if OUT=$(page_js - 2>&1 <<'JS'
const PHONE_A = "adb-0123456789ab-ajqUCh._adb-tls-connect._tcp";
const PHONE_B = "adb-TESTSERIAL01-Ls5dpb._adb-tls-connect._tcp";
STATE = { appRunLanes: [{ id: "ios-device" }, { id: "android", pair: true }, { id: "web" }] };
DEVICES = {
  "ios-device": [{ id: "phone", name: "iPhone (Test Phone)", state: "available" }],
  android: [{ id: "avd-Pixel_9", name: "Pixel_9 · emulator", virtual: true }, { id: PHONE_A, name: "Test Phone A" }, { id: PHONE_B, name: "Test Phone B" }],
  web: [],
};
RUN_DEVICE = { android: PHONE_A };
let fails = 0;
const eq = (want, got, what) => {
  if (want === got) console.log("  ok  " + what);
  else { console.log("FAIL " + what + ": want " + JSON.stringify(want) + ", got " + JSON.stringify(got)); fails++; }
};
const says = (lane, text) => deviceWarning(lane).includes(text);
eq("", deviceWarning("ios-device"), "an available iPhone says nothing");
DEVICES["ios-device"][0].state = "unavailable";
eq(true, says("ios-device", "iPhone (Test Phone) is not available"), "a device that is away is reported");
eq(false, says("ios-device", "Pair phone"), "with no pairing offered, since its lane does not pair");
DEVICES["ios-device"][0].state = "unknown";
eq("", deviceWarning("ios-device"), "and one whose state could not be read is not called away");
DEVICE_ERRORS = { web: "the runner's device list is not JSON" };
eq(true, says("web", "The devices could not be listed.") && says("web", "is not JSON"),
   "a lane whose list could not be read says why");
DEVICE_ERRORS = {};
eq("", deviceWarning("web"), "and a lane that does not pair says nothing about an empty list");
rememberDevice("android", PHONE_A);
eq("", deviceWarning("android"), "a remembered phone that is attached says nothing");
DEVICES.android = DEVICES.android.filter(d => d.id !== PHONE_A);
RUN_DEVICE.android = PHONE_B;
eq(true, says("android", "Test Phone A is not connected"), "a remembered phone that is gone is named, by the name it was remembered with");
eq(true, says("android", "Pair phone") && says("android", "Until then a run goes to Test Phone B"),
   "with pairing offered, and where a run goes meanwhile");
DEVICES.android.push({ id: "adb-0123456789ab-NEWsfx._adb-tls-connect._tcp", name: "Test Phone A" });
eq("", deviceWarning("android"), "the same phone back under a new pairing suffix counts as back");
rememberDevice("android", "avd-Pixel_9");
DEVICES.android = [{ id: "avd-Pixel_9", name: "Pixel_9 · emulator", virtual: true }];
eq("", deviceWarning("android"), "a lane last run on an emulator never nags about phones");
localStorage.clear();
eq(true, says("android", "No phone is connected"), "and with nothing remembered and no phone attached, pairing one is offered");
process.exit(fails ? 1 : 0);
JS
    ); then
        echo "$OUT" | grep '^  ok' | sed 's/^  ok/  ok /'
        pass "the runner says when its device is away, and offers pairing only on a pairing lane"
    else
        fail "device warning: $(echo "$OUT" | grep FAIL | head -6 | tr '\n' ' ')"
    fi
fi

section "a run started from a pull request says how it went, and can be stopped there"

# A run that restarts the board in place leaves it unreachable for a moment.
if ! command -v node >/dev/null 2>&1; then
    skip "node is not installed, so the page's JS cannot be driven"
else
    if OUT=$(page_js - 2>&1 <<'JS'
(async () => {
  let fails = 0;
  const eq = (want, got, what) => {
    if (want === got) console.log("  ok  " + what);
    else { console.log("FAIL " + what + ": want " + JSON.stringify(want) + ", got " + JSON.stringify(got)); fails++; }
  };
  let clock = 1000000;
  Date.now = () => clock;
  globalThis.performance = { now: () => clock };
  const toasts = [];
  toast = (text, undo, bad) => toasts.push((bad ? "BAD " : "") + text);
  render = () => true;
  renderBand = refreshWorkflow = placeMagWarning = () => {};
  const run = fields => ({ platform: "board", pr: null, phase: "idle", step: "", live: false, since: null, notes: [], ...fields });
  const board = runs => ({ features: { app_run: true }, appRunLanes: [{ id: "board", label: "This board" }, { id: "phone", label: "Phone" }],
    panels: { appruns: { data: { runs } } } });
  let up = true, served = board([run({ pr: "155", phase: "running", live: true, since: 10 })]);
  const posted = [];
  fetch = async (url, init) => {
    if (!up) throw new TypeError("Load failed");
    if (url === "/api/state") return { status: 200, ok: true, headers: { get: () => null }, json: async () => served };
    posted.push(url + " " + init.body);
    return { ok: true, status: 200, json: async () => ({ ok: true, message: "started #155 on This board" }) };
  };
  const chip = () => (CONNECTION.tone ? CONNECTION.tone + ": " : "") + CONNECTION.message;

  await poll();
  eq("live", chip(), "a board that answers reads live");
  up = false;
  await poll();
  eq("reconnecting…", chip(), "one unanswered poll only reads as reconnecting");
  clock += 4000;
  await poll();
  eq("reconnecting…", chip(), "and so does a short outage");
  clock += 4000;
  await poll();
  eq("bad: the board is not answering. Is it still running?", chip(), "an outage that lasts reads as the board being down");
  up = true;
  await poll();
  up = false;
  await poll();
  eq("reconnecting…", chip(), "an answer in between starts the count again");
  up = true;

  DEVICES = { board: [{ id: "board", name: "This board" }], phone: [{ id: "pixel", name: "Pixel" }] };
  RUNNER_DEV = "board";
  await poll();
  await startRun({ pr: "155" }, "#155");
  eq('/api/run {"platform":"board","pr":"155"}', posted.join(), "a run is asked of the board");
  eq("started #155 on This board", toasts[toasts.length - 1], "and its start is toasted as the board worded it");
  await poll();
  eq(2, toasts.length, "the status left by the earlier run on the lane is not taken for the new run");
  served = board([run({ pr: "155", phase: "installing", live: true, since: 20 })]);
  await poll();
  eq(2, toasts.length, "nothing is said while the new run still builds");
  served = board([run({ pr: "155", phase: "running", live: true, since: 20 })]);
  await poll();
  eq("#155 is running on This board", toasts[toasts.length - 1], "a run that reached its device says so");
  await poll();
  eq(3, toasts.length, "once");

  await startRun({ pr: "155" }, "#155");
  served = board([run({ pr: "155", phase: "failed", step: "its code fails to start (exit 1)", since: 30 })]);
  await poll();
  eq("BAD #155 did not start on This board: its code fails to start (exit 1)", toasts[toasts.length - 1],
     "a run that failed says why");
  await startRun({ pr: "155" }, "#155");
  served = board([run({ pr: "155", phase: "stopped", step: "stopped from the board", since: 40 })]);
  await poll();
  served = board([run({ pr: "155", phase: "running", live: true, since: 50 })]);
  const before = toasts.length;
  await poll();
  eq(before, toasts.length, "a run stopped before it landed says nothing, and neither does the next one someone else starts");

  // Keys typed while the board is away.
  const realTimeout = setTimeout;
  setTimeout = fn => { Promise.resolve().then(fn); };
  let misses = 0;
  const realFetch = fetch;
  fetch = async (url, init) => {
    if (misses-- > 0) { clock += 1000; throw new TypeError("Load failed"); }
    return realFetch(url, init);
  };
  TERM_SESSION = "rocket-pr-155";
  const typed = async keys => { posted.length = 0; queueTermInput(TERM_SESSION, keys); await flushed(); };
  const flushed = async () => { while (TERM_SENDING) await new Promise(done => realTimeout(done, 0)); };
  misses = 5;
  const quiet = toasts.length;
  await typed("a");
  eq('/api/term/input {"session":"rocket-pr-155","data":"YQ=="}', posted.join(), "a key typed during a short outage arrives once the board is back");
  eq(quiet, toasts.length, "with nothing reported");
  misses = 1000;
  await typed("b");
  eq("BAD the board could not deliver what you typed — it was not sent to the session", toasts[toasts.length - 1],
     "a key typed into an outage that lasts is reported as lost");
  eq("", posted.join(), "and is not sent late");
  misses = 0;
  setTimeout = realTimeout;
  fetch = realFetch;

  // The button in the pull request view. It runs on the first device until the reader picks another.
  const shows = () => {
    const html = runSplit(viewPull(155));
    return html.split("</button>")[0].replace(/<[^>]*>/g, "") + (html.includes('class="pvsplit stop"') ? " (stop)" : "");
  };
  const draw = runs => { STATE = board(runs); return shows(); };
  DEVICES = { board: [{ id: "board", name: "This board" }], phone: [{ id: "pixel", name: "Pixel" }] };
  RUN_DEVICE = { board: "board", phone: "pixel" };
  prByNumber = () => ({ number: 155 });
  PRVIEW = 155;
  eq("Run on This board", draw([run({ pr: "155", phase: "closed", since: 50 })]), "a finished run of the pull request leaves the button as Run");
  eq("Run on This board", draw([run({ pr: "156", phase: "running", live: true, since: 50 })]), "and so does a live run of another pull request");
  eq("Stop on This board (stop)", draw([run({ pr: "155", device: "board", phase: "running", step: "the board runs #155", live: true, since: 50 })]),
     "a live run of the pull request turns the button into Stop");
  eq(true, runSplit(viewPull(155)).includes('title="the board runs #155. Stops the run on This board"'), "which says what is running where");
  posted.length = 0;
  pickRun("board", "board");
  eq("", posted.join(), "picking the device it already runs on starts nothing");
  pickRun("phone", "pixel");
  await new Promise(done => setTimeout(done, 0));
  eq('/api/run {"platform":"phone","pr":"155","device":"pixel"}', posted.join(), "a device picked on another lane starts a run there");
  eq("Run on Pixel", shows(), "and the button is about that device from then on");
  eq(true, runMenuHTML().includes('aria-checked="true" data-run-on="pixel"'), "with the menu marking it");
  PRVIEW = 156;
  eq("board", runTarget(null).id, "another pull request starts on its own default");
  PRVIEW = 155;
  DEVICES.phone = [];
  eq("board", runTarget(null).id, "as does this one once the picked device is gone");
  DEVICES.phone = [{ id: "pixel", name: "Pixel" }, { id: "fold", name: "Fold" }];
  STATE = board([run({ platform: "phone", device: "pixel", pr: "155", phase: "running", live: true, since: 60 })]);
  RUN_PICK = { pr: "", lane: "", id: "" };
  eq("Stop on Pixel (stop)", shows(), "a run on another lane than the default shows Stop with nothing picked");
  eq(true, runMenuHTML().includes('aria-checked="true" data-run-on="pixel"'), "and the menu marks the phone it is on");
  posted.length = 0;
  pickRun("phone", "pixel");
  eq("", posted.join(), "picking that phone again starts nothing");
  pickRun("phone", "fold");
  await new Promise(done => setTimeout(done, 0));
  eq('/api/run {"platform":"phone","pr":"155","device":"fold"}', posted.join(), "another phone of the same lane starts it there");
  eq("Stop on Pixel (stop)", draw([run({ platform: "phone", device: "pixel", pr: "155", phase: "running", live: true, since: 60 })]),
     "and until that run shows, Stop names the phone the live one is on");
  RUN_PICK = { pr: "", lane: "", id: "" };
  eq("Stop on Phone (stop)", draw([run({ platform: "phone", device: "gone", pr: "155", phase: "running", live: true, since: 60 })]),
     "a run on a device the board does not offer names its lane");
  const devices = DEVICES, phones = [{ id: "pixel", name: "Pixel" }];
  DEVICES = {};
  eq("Run", draw([]), "without a device the button is a plain Run");
  DEVICES = { board: [{ id: "board", name: 'A<b>&"' }] };
  eq("Run on A&lt;b&gt;&amp;&quot;", draw([]), "a device's name is escaped");
  DEVICES = { debug: phones, release: phones };
  STATE = { ...board([]), appRunLanes: [{ id: "debug", label: "Debug", default: true }, { id: "release", label: "Release", pr_labels: ["release"] }] };
  const ticked = () => (runMenuHTML().match(/aria-checked="true"[^>]*/g) || []).join();
  RUN_PICK = { pr: "", lane: "", id: "" };
  eq("release", runTarget({ labels: ["release"] }).lane, "a pull request's labels pick the lane, also when another one offers the same device");
  posted.length = 0;
  pickRun("release", "pixel");
  await new Promise(done => setTimeout(done, 0));
  eq('/api/run {"platform":"release","pr":"155","device":"pixel"}', posted.join(), "a device two lanes offer runs on the lane it was picked under");
  eq('aria-checked="true" data-run-on="pixel" data-run-lane="release"', ticked(), "and the menu ticks it there alone");
  DEVICES = devices;
  STATE = served;

  globalThis.Element = class {};
  const target = { closest: sel => (sel === "[data-pv-devrun]" ? target : null) };
  const click = async () => {
    (document.listeners.click || []).forEach(fn => fn({ target, stopPropagation() {} }));
    await new Promise(done => setTimeout(done, 0));
  };
  RUN_PICK = { pr: "", lane: "", id: "" };
  posted.length = 0;
  await click();
  eq('/api/run/stop {"platform":"board"}', posted.join(), "a press on Stop stops the run on that lane and starts nothing");
  STATE = board([run({ pr: "155", phase: "stopped", since: 50 })]);
  posted.length = 0;
  await click();
  eq('/api/run {"platform":"board","pr":"155","device":"board"}', posted.join(), "and a press on Run starts one on the picked device");
  process.exit(fails ? 1 : 0);
})();
JS
    ); then
        echo "$OUT" | grep '^  ok' | sed 's/^  ok/  ok /'
        pass "a run reports how it went once, and the pull request view stops its own run"
    else
        fail "run feedback: $(echo "$OUT" | grep -v '^  ok' | head -6 | tr '\n' ' ')"
    fi
fi
[ "$(grep -c 'fetchDevices(true)' "$PAGE_JS")" = 2 ] \
    && pass "the runner re-reads its devices when it opens and while it stays open" \
    || fail "the runner no longer re-reads its devices while open"

section "a pin lands the moment it is pressed, and stays"

# A pin shows at once, and a refresh that left before the press never flips it back.
if ! command -v node >/dev/null 2>&1; then
    skip "node is not installed, so the page's JS cannot be driven"
else
    if OUT=$(page_js - 2>&1 <<'JS'
PINS = new Set();
let drawn = 0, refreshed = 0, answer = { ok: true, status: 200 };
renderMergeQueue = () => { drawn++; };
renderPRView = () => {};
refreshWorkflow = () => { refreshed++; };
toast = () => {};
fetch = async () => ({ ok: answer.ok, status: answer.status, json: async () => ({ ok: answer.ok }) });
let fails = 0;
const eq = (want, got, what) => {
  if (want === got) console.log("  ok  " + what);
  else { console.log("FAIL " + what + ": want " + JSON.stringify(want) + ", got " + JSON.stringify(got)); fails++; }
};
(async () => {
  const pending = pinPR(7034);
  eq(true, PINS.has("7034") && drawn === 1, "the card is pinned and redrawn before the board has answered");
  await pending;
  eq(1, refreshed, "and the board's own answer is asked for at once rather than at the next spaced-out refresh");
  PINS = withPending(PIN_PENDING, []);
  eq(true, PINS.has("7034"), "a refresh carrying the set from before the press does not unpin it");
  PINS = withPending(PIN_PENDING, ["7034"]);
  PINS = withPending(PIN_PENDING, []);
  eq(false, PINS.has("7034"), "once the board has agreed, its answer is the truth again");
  answer = { ok: false, status: 500 };
  await pinPR(6999);
  eq(false, PINS.has("6999"), "a pin the board refused is taken back off the card");
  process.exit(fails ? 1 : 0);
})();
JS
    ); then
        echo "$OUT" | grep '^  ok' | sed 's/^  ok/  ok /'
        pass "pinning is drawn at once, held against a stale refresh, and undone when refused"
    else
        fail "pins: $(echo "$OUT" | grep FAIL | head -6 | tr '\n' ' ')"
    fi
fi
grep -q 'class="pinbtn${pinned ? " on" : ""}" data-pr-pin' "$PAGE_JS" \
    && pass "a pinned card shows one pin, the lit button, not a mark beside it as well" \
    || fail "a pinned card draws its pin twice again"

section "a card's number is easy to read and to copy"

# Every copy button goes through the board's clipboard tool, which says whether the copy landed.
grep -q 'return `<button data-copy="#${number}" title="Copy #${number}" class="prnum">#${number}</button>`;' "$PAGE_JS" &&
    [ "$(grep -c '${prNumber(pr.number)}' "$PAGE_JS")" = 2 ] &&
    grep -q '    copySelection(copy.getAttribute("data-copy"));' "$PAGE_JS" &&
    ! grep -q 'navigator.clipboard.writeText' "$PAGE_JS" \
    && pass "both kinds of card show their number as its own copy button, and every copy goes through the board" \
    || fail "a card's number lost its copy button, or a copy goes around the board again"

section "the runner pairs an Android phone by QR code"

# The pair button lives on a lane configured with `pair`, and closing the dialog
# stops the server's wait.
grep -q 'el("runnerpair").hidden = !appRunLane(run.platform).pair;' "$PAGE_JS" &&
    grep -q 'else if (kind === "pairclose") closePairing();' "$PAGE_JS" &&
    grep -q 'body: JSON.stringify({ action: "cancel", id }),' "$PAGE_JS" \
    && pass "Pair phone shows on a pairing lane only, and closing the dialog cancels the wait" \
    || fail "the Pair phone button or its dialog lost its wiring"
section "a request the web view never settles cannot freeze the board"

# A host serving several repos puts each page under its repo's own path.
ON_BOARD=$(printf 'console.log(API)\n' | page_js - 2>&1)
HOSTED=$(printf 'console.log(API)\n' | page_js - --search 'b/rocket/?x=1' 2>&1)
if [ "$ON_BOARD" = "/api/" ] && [ "$HOSTED" = "/b/rocket/api/" ]; then
    pass "the page's routes start at its own path, /api/ on a board"
else
    fail "the page's routes do not follow its path (board '$ON_BOARD', hosted '$HOSTED')"
fi
! grep -nE "[\"'\`]/api/" "$PKG"/web/js/*.js | grep -vE ':[0-9]+:\s*(//|/\*|\*)' | grep -q . \
    && pass "and no script names a route from the root" \
    || fail "a script names a route from the root: $(grep -nE "[\"'\`]/api/" "$PKG"/web/js/*.js | grep -vE ':[0-9]+:\s*(//|/\*|\*)' | head -1)"

section "one launch splash through to the first board, then a smaller one on a tab"
OUT=$(page_js - --search 'b/rocket/?launch=1&pin=night#pr=42' 2>&1 <<'JS'
const box = el("boot");
console.log("home", box.children[0].textContent, box.classList.contains("opening"), box.innerHTML.includes('class="fan"'),
  location.search, location.hash);
let reads = 0;
fetchWithin = async () => ({ ok: true, json: async () => ({ boards: [
  { name: "other", running: true }, { name: "rocket", running: ++reads === 2 },
] }) });
setTimeout = fn => fn();
SPLASH_HELD = Promise.resolve();
location = { reload() { console.log("ready", reads); } };
(async () => {
  await waitForBoard(box, "rocket");
  const now = Date.now();
  Date.now = () => now + reads++ * 91000;
  await waitForBoard(box, "rocket");
  console.log("timeout", box.textContent.includes("Reload"), box.textContent.includes(".host/rocket.log"));
})();
JS
)
if [ "$OUT" = "home Pullman false true ?pin=night #pr=42
ready 2
timeout true true" ]; then
    pass "launch names only Pullman, keeps the view, waits for the chosen repo and explains a timeout"
else
    fail "launch splash: $OUT"
fi
OUT=$(page_js - --search 'b/rocket/?launch=1' 2>&1 <<'JS'
const { setImmediate } = require("timers");
const settle = () => new Promise(resolve => setImmediate(resolve));
const box = el("boot");
const state = makeFixture(false);
let timers, status, visit;
setTimeout = (fn, ms) => { timers.push({ fn, ms }); };
performance = { now: () => 0, getEntriesByType: () => [{ type: visit }] };
refreshWorkflow = () => {};
fetchWithin = async () => ({ ok: status === 200, status, headers: { get: () => null }, json: async () => state });
const launch = (search, type = "navigate", answer = 200) => {
  timers = []; visit = type; status = answer;
  STATE = CONTENT_VERSION = null;
  SPLASH_HELD = Promise.resolve();
  box.hidden = false;
  location.href = `http://127.0.0.1:8000/b/rocket/${search}`;
  showLaunch();
};
const held = () => timers.filter(t => t.ms === SPLASH_MIN_MS);
const report = name => console.log(name, held().length, box.hidden, !!STATE);
(async () => {
  launch("?launch=1");
  let done = pollOnce();
  await settle();
  report("quick");
  held()[0].fn();
  await done;
  report("lifted");
  launch("?launch=1");
  held()[0].fn();
  await pollOnce();
  report("slow");
  launch("?launch=1", "reload");
  await pollOnce();
  report("started by the host");
  launch("");
  await pollOnce();
  report("tab");
  launch("?launch=1", "navigate", 401);
  await pollOnce();
  report(`error ${box.textContent.includes("token")}`);
  let reloads = 0;
  location = { href: "", reload() { reloads++; } };
  fetchWithin = async () => ({ ok: true, json: async () => ({ boards: [{ name: "rocket", running: true }] }) });
  box.setAttribute("data-starting", "");
  launch("?launch=1");
  await settle();
  console.log("starting", reloads);
  held()[0].fn();
  await settle();
  console.log("started", reloads);
})();
JS
)
if [ "$OUT" = "quick 1 false false
lifted 1 true true
slow 1 true true
started by the host 0 true true
tab 0 true true
error true 1 false false
starting 0
started 1" ]; then
    pass "a quick launch and a quickly started board keep the splash for its minimum, and a slow one, the reload after a start, a tab and an error wait for nothing"
else
    fail "splash minimum: $OUT"
fi
OUT=$(page_js - --search 'b/rocket/' 2>&1 <<'JS'
setInterval = () => 0;
readBoards = readAccounts = readMachine = () => {};
el("deck").hidden = true;
startSysbar();
console.log("tab", el("boot").children[0].textContent, el("deck").hidden, el("sysbar").hidden);
HOST_BOARDS = [{name: "rocket", running: true}, {name: "slow", repo: "acme/slow", running: false}, {name: "fast", running: true}];
let finish;
fetchWithin = () => new Promise(resolve => { finish = resolve; });
location = { href: "" };
(async () => {
  const wait = openRepo("slow");
  console.log("start", el("switching").hidden, el("switching").children[0].textContent);
  openRepo("fast");
  HOST_BOARDS[1].running = true;
  finish({ ok: true });
  await wait;
  console.log("end", location.href, el("switching").hidden);
  HOST_BOARDS[1].running = false;
  const first = openRepo("slow", "pr=1");
  location.href = "http://localhost/b/rocket/";
  returnToBoard();
  const again = openRepo("slow", "pr=2");
  openRepo("slow", "pr=3");
  openRepo("slow");
  HOST_BOARDS[1].running = true;
  finish({ ok: true });
  await Promise.all([first, again]);
  console.log("again", location.href, el("switching").hidden);
  let stopped = false;
  window.stop = () => { stopped = true; };
  el("switching").children.at(-1).dispatchEvent(new Event("click"));
  console.log("cancel", stopped, el("switching").hidden);
  stopped = false;
  await openRepo("fast");
  location.href = "http://localhost/b/rocket/";
  returnToBoard();
  console.log("running cancelled", stopped, el("switching").hidden);
  HOST_BOARDS[1].running = false;
  location.href = "kept";
  const win = { location: { href: "about:blank" }, focus() {} };
  open = () => win;
  stopped = false;
  await openRepo("fast");
  popOut("rocket");
  console.log("other pop", stopped);
  win.location.href = "about:blank";
  popOut("fast");
  console.log("same pop", stopped, win.location.href);
  win.location.href = "about:blank";
  location.href = "kept";
  const tab = openRepo("slow");
  const pop = popOut("slow");
  console.log("popping", el("switching").hidden);
  HOST_BOARDS[1].running = true;
  finish({ ok: true });
  await Promise.all([tab, pop]);
  console.log("popped", location.href, win.location.href);
  HOST_BOARDS[1].running = false;
  win.location.href = "about:blank";
  const popFirst = popOut("slow", "pr=1");
  const tabAfter = openRepo("slow", "pr=2");
  console.log("tab after", el("switching").hidden);
  HOST_BOARDS[1].running = true;
  finish({ ok: true });
  await Promise.all([popFirst, tabAfter]);
  console.log("popped", location.href, win.location.href);
  STATE = makeFixture(false);
  render();
  console.log("drawn", el("boot").hidden, el("deck").classList.contains("starting"));
})();
JS
)
if [ "$OUT" = "tab Opening rocket false false
start false Opening acme/slow
end /b/fast/ true
again /b/slow/#pr=3 false
cancel true true
running cancelled true true
other pop false
same pop true /b/fast/?window=pinned
popping true
popped kept /b/slow/?window=pinned
tab after true
popped kept /b/slow/?window=pinned#pr=2
drawn true false" ]; then
    pass "tabs stay available, neither a slower repo nor one popped out takes the switch, a repeat click's view wins and the first render clears the splash"
else
    fail "first board visit: $OUT"
fi

OUT=$(page_js - --search 'b/rocket/' 2>&1 <<'JS'
const ready = {}, calls = [], timers = [];
window.__pullmanPrepareRepo = true;
setTimeout = fn => { timers.push(fn); };
let current = 0;
window.__TAURI__ = { core: { invoke(cmd, args) {
  if (cmd === "select_repo") return Promise.resolve(++current);
  if (cmd === "popped_repos") return Promise.resolve(["slow"]);
  calls.push([cmd, args.name, args.hash, args.selection]);
  if (cmd === "show_repo" && args.selection) return new Promise(resolve => { ready[args.name] = resolve; });
  return Promise.resolve();
} } };
HOST_BOARDS = [{ name: "slow", repo: "acme/slow", running: true }, { name: "fast", running: true }];
const box = el("switching");
const tick = () => timers.splice(0).forEach(fn => fn());
(async () => {
  const slow = openRepo("slow");
  await Promise.resolve();
  console.log("before", box.hidden);
  tick();
  console.log("during", box.hidden, box.children[0].textContent);
  const fast = openRepo("fast");
  await Promise.resolve();
  ready.fast();
  await fast;
  ready.slow();
  await slow;
  tick();
  console.log("choices", box.hidden, JSON.stringify(calls));
  const back = openRepo("slow");
  await Promise.resolve();
  returnToBoard();
  ready.slow();
  await back;
  tick();
  console.log("back", box.hidden, calls.at(-1)[3], current);
  const first = openRepo("slow");
  const last = openRepo("slow", "pr=2");
  await Promise.resolve();
  ready.slow();
  await Promise.all([first, last]);
  console.log("last", calls.at(-1).join(" "));
  const redirected = openRepo("slow", "issues");
  SHELL_POPPED.add("slow");
  await redirected;
  console.log("redirected", current, calls.at(-1).join(" "));
  window.__pullmanPrepareRepo = false;
  await openRepo("fast", "work=t");
  console.log("older", calls.at(-1).slice(0, 3).join(" "));
  window.__pullmanPrepareRepo = true;
  toast = msg => console.log("failure", msg.includes("broken"));
  window.__TAURI__.core.invoke = async () => { throw new Error("broken"); };
  await openRepo("fast");
  tick();
  console.log("after", box.hidden);
})();
JS
)
if [ "$OUT" = 'before true
during false Opening acme/slow
choices true [["show_repo","slow","",1],["show_repo","fast","",2]]
back true 3 4
last show_repo slow pr=2 6
redirected 7 pop_out slow issues 7
older show_repo fast work=t
failure true
after true' ]; then
    pass "the shell receives numbered picks and cancellation, and a quick switch or failure leaves no splash"
else
    fail "waiting for a new app page: $OUT"
fi

# Older pages call whenRunning with a continuation and restore on a failed first poll.
OUT=$({
    cat "$PKG/shell/tauri/src/legacy-tabs.js"
    cat <<'JS'
repoPageReady = undefined;
let finish, ticket = 0, release;
const calls = [];
window.__TAURI__ = { core: { invoke: async (command, args) => {
  if (command === "select_repo") return ++ticket;
  calls.push([command, args.name, args.hash, args.selection]);
  if (args.hash === "issues") await new Promise(done => { release = done; });
} } };
HOST_BOARDS = [{ name: "slow", running: false }];
const started = new Promise(done => { finish = done; });
whenRunning = async (name, then) => { await started; then(); return true; };
returnToBoard = () => { cancelRepoSwitch(); if (STATE) showBoard(); };
const settle = () => new Promise(done => require("timers").setImmediate(done));
document.listeners.DOMContentLoaded.forEach(fn => fn());
(async () => {
  const slow = openRepo("slow", "issues");
  await settle();
  await shellWindows().invoke("select_repo", { name: "fast" });
  const again = openRepo("slow");
  await settle();
  HOST_BOARDS[0].running = true;
  finish();
  await settle();
  await openRepo("slow", "pulls");
  release();
  await Promise.all([slow, again]);
  console.log("legacy", ticket, JSON.stringify(calls));
  restoreView();
  returnToBoard();
  STATE = makeFixture(false);
  render();
  console.log("back", ticket, location.hash || "clear", ISSUES_ON);
})();
JS
} | page_js - --search 'b/rocket/#issues' 2>&1)
if [ "$OUT" = 'legacy 4 [["show_repo","slow","issues",3],["show_repo","slow","pulls",4]]
back 5 clear false' ]; then
    pass "a legacy page numbers repeated picks during startup and loading, and cancels its startup view"
else
    fail "legacy tab order: $OUT"
fi

OUT=$({
    cat "$PKG/shell/tauri/src/legacy-tabs.js"
    cat <<'JS'
repoPageReady = undefined;
window.__TAURI__ = { core: { invoke: async () => 1 } };
document.listeners.DOMContentLoaded.forEach(fn => fn());
restoreView();
console.log("waiting", ISSUES_ON);
STATE = makeFixture(false);
render();
console.log("retry", ISSUES_ON);
JS
} | page_js - --search 'b/rocket/#issues' 2>&1)
if [ "$OUT" = 'waiting false
retry true' ]; then
    pass "a legacy page waits for a snapshot before applying a startup view"
else
    fail "legacy view retry: $OUT"
fi

# Run the real startup script after installing delayed host and board responses.
startup_page() {
    cat <<'JS'
document.hidden = true;
window.__pullmanPrepareRepo = true;
setInterval = setTimeout = () => 0;
const pending = {}, frames = [];
const settle = () => new Promise(done => require("timers").setImmediate(done));
requestAnimationFrame = fn => frames.push(fn);
fetchWithin = url => new Promise(resolve => {
  const key = url.split("?")[0].split("/").pop();
  pending[key] = (data, status = 200) => resolve({
    ok: status === 200, status, headers: { get: () => null }, json: async () => data,
  });
});
JS
    cat "$PKG/web/js/boot.js"
    cat
}
OUT=$(startup_page <<'JS' | page_js - --search 'b/rocket/' 2>&1
(async () => {
  pending.state(null, 503);
  pending.workflow({});
  await settle();
  requestRepoView("pulls");
  requestRepoView("issues");
  console.log("retry", repoPageReady(), location.hash || "none");
  const retry = poll();
  pending.state(makeFixture(false));
  await retry;
  await settle();
  console.log("tabs pending", repoPageReady(), location.hash);
  pending.boards({ boards: [{name: "rocket", running: true}, {name: "slow", running: true}] });
  await settle();
  console.log("paint pending", repoPageReady(), el("repo-segs").innerHTML.includes("slow"));
  for (let i = 0; i < 2; i++) frames.splice(0).forEach(fn => fn());
  console.log("ready", repoPageReady());
  requestRepoView("pulls");
  console.log("live", location.hash);
})();
JS
)
if [ "$OUT" = 'retry false #issues
tabs pending false #issues
paint pending false true
ready true
live #pulls' ]; then
    pass "a hidden page loads tabs, restores the latest view after a snapshot retry and waits for paint"
else
    fail "hidden page startup: $OUT"
fi

OUT=$(startup_page <<'JS' | page_js - --search 'b/rocket/' 2>&1
(async () => {
  pending.boards({ boards: [{name: "rocket", running: true}] });
  pending.state(makeFixture(false));
  await settle();
  let answer;
  askRequest = () => new Promise(resolve => { answer = resolve; });
  const older = openAsk(false);
  requestRepoView("pulls");
  answer({ questions: [] });
  await older;
  console.log("workflow pending", repoPageReady(), location.hash, PULLS_ON);
  showDeck("issues");
  pending.workflow({});
  await settle();
  console.log("newer", location.hash, ISSUES_ON);
})();
JS
)
if [ "$OUT" = 'workflow pending false #pulls false
newer #issues true' ]; then
    pass "a late workflow cannot override navigation made after a desktop request"
else
    fail "late workflow: $OUT"
fi

OUT=$(startup_page <<'JS' | page_js - --search 'b/rocket/#issues' 2>&1
(async () => {
  sessionStorage.setItem(VIEWS_KEY, JSON.stringify({ rocket: { hash: "issues", deck: "issues" } }));
  const tabs = el("repo-segs");
  const current = {
    closest: key => key === "[aria-current]", matches: () => true,
    click() { tabs.dispatchEvent({ type: "click", target: this }); },
  };
  tabs.dispatchEvent({ type: "click", target: current });
  console.log("before snapshot", location.hash || "clear", keptViews().rocket || "forgotten");
  pending.state(makeFixture(false));
  await settle();
  requestRepoView("pulls");
  tabs.dispatchEvent({ type: "keydown", key: "Enter", target: current, preventDefault() {} });
  pending.workflow({});
  await settle();
  console.log("after workflow", location.hash || "clear", ISSUES_ON, PULLS_ON);
  console.log("reload", takeKeptView() || "clear", sessionStorage.getItem(DECK_KEY) || "clear");
})();
JS
)
if [ "$OUT" = 'before snapshot clear forgotten
after workflow clear false false
reload clear clear' ]; then
    pass "clicking or activating the current tab clears a startup view before it opens"
else
    fail "return during startup: $OUT"
fi

OUT=$(page_js - --search 'b/rocket/?window=pinned' 2>&1 <<'JS'
HOST_BOARDS = [{ name: "slow", running: false }];
window.opener = {
  focus() { console.log("focus"); },
  cancelBrowserPick() {},
  openRepo(name, hash) { console.log("main", name, hash); },
};
fetchWithin = () => { console.log("started in pinned window"); throw new Error("unexpected start"); };
openRepo("slow", "issues");
JS
)
if [ "$OUT" = 'focus
main slow issues' ]; then
    pass "a pinned browser delegates even a stopped repo to its opener before startup"
else
    fail "pinned browser navigation: $OUT"
fi

OUT=$(page_js - --search 'b/rocket/?window=pinned' 2>&1 <<'JS'
let blocked = false;
window.open = url => { console.log(blocked ? "blocked" : "new tab", url); return blocked ? null : {}; };
readBoards = async () => { HOST_BOARDS[0].running = true; };
(async () => {
  const during = {
    waits() {},
    repeats() { openRepo("slow", "pulls"); },
    moves(main) { delete main.PINNED_PICK; },
    picks(main) { main.cover.hidden = false; },
    "other pinned"(main) { main.PINNED_PICK = {}; },
    leaves(main) { Object.defineProperty(main, "document", { get() { throw new Error("another site"); } }); },
    closes(main) { main.closed = true; },
  };
  for (const [what, act] of Object.entries(during)) {
    HOST_BOARDS = [{ name: "slow", running: false }];
    const cover = { hidden: true };
    const main = window.opener = {
      cover, document: { getElementById: () => cover }, location: { pathname: "/b/main/", search: "" }, focus() {},
    };
    fetchWithin = async () => { act(main); return { ok: true }; };
    await openRepo("slow", "issues");
    console.log(what, main.location.href || "untouched");
  }
  console.log("no message", el("toast-text").textContent || "-");
  HOST_BOARDS = [{ name: "slow", running: false }];
  blocked = true;
  await openRepo("slow", "issues");
  console.log(el("toast-text").textContent, "|", el("toast-undo").textContent);
  blocked = false;
  el("toast-undo").click();
  clearTimeout(toastTimer);
})();
JS
)
if [ "$OUT" = 'waits /b/slow/#issues
repeats /b/slow/#pulls
moves untouched
picks untouched
other pinned untouched
leaves untouched
new tab /b/slow/#issues
closes untouched
no message -
blocked /b/slow/#issues
The browser blocked the new tab for slow | Open
new tab /b/slow/#issues' ]; then
    pass "a slow start for an older main page yields to a newer pick, outlives its window and offers a blocked tab again"
else
    fail "slow start for an older main page: $OUT"
fi

OUT=$(page_js - --search 'b/rocket/?window=pinned' 2>&1 <<'JS'
const { loadPage, runHarness } = require("./load-page.js");
const main = loadPage({ search: "b/main/" });
const other = loadPage({ search: "b/other/?window=pinned" });
window.opener = other.opener = main;
main.focus = () => {};
main.location = { href: "here" };
let stopped = 0, finish;
main.stop = () => { stopped++; };
main.fetchWithin = () => new Promise(resolve => { finish = resolve; });
main.readBoards = async () => {};
runHarness(main, 'HOST_BOARDS = [{name:"slow", running:false}, {name:"fast", running:true}]');
(async () => {
  const slow = openRepo("slow");
  returnToBoard();
  runHarness(main, "HOST_BOARDS[0].running = true");
  finish({ ok: true });
  await slow;
  console.log("cancel start", main.location.href);
  await openRepo("slow");
  await other.openRepo("fast");
  returnToBoard();
  console.log("newer", stopped, main.location.href);
  popOut("slow");
  console.log("unrelated", stopped);
  popOut("fast");
  console.log("match", stopped);
  await openRepo("slow");
  returnToBoard();
  console.log("cancel load", stopped);
  const nested = loadPage({ search: "b/nested/?window=pinned" });
  nested.opener = window;
  window.focus = () => {};
  await nested.openRepo("slow");
  returnToBoard();
  console.log("intermediate", stopped);
  nested.returnToBoard();
  console.log("nested", stopped);
  await nested.openRepo("slow");
  nested.popOut("slow");
  console.log("nested match", stopped);
})();
JS
)
if [ "$OUT" = 'cancel start here
newer 1 /b/fast/
unrelated 1
match 2
cancel load 3
intermediate 3
nested 4
nested match 5' ]; then
    pass "pinned browsers cancel only their own pick or the matching pop-out, through any pinned window between"
else
    fail "browser cancellation: $OUT"
fi

# A browser points `opener` at whichever page last opened a named window.
OUT=$(page_js - --search 'b/a/?window=pinned' 2>&1 <<'JS'
const { loadPage, runHarness } = require("./load-page.js");
const main = loadPage({ search: "b/main/" });
const other = loadPage({ search: "b/b/?window=pinned" });
main.focus = main.stop = () => {};
main.location = { href: "here" };
runHarness(main, 'HOST_BOARDS = [{name:"slow", running:true}]');
other.open = () => { window.opener = other; return window; };
window.focus = () => {};
const opened = [];
window.open = (url, target) => { opened.push(`${url} ${target}`); return null; };
(async () => {
  window.opener = main;
  other.opener = window;
  other.popOut("a");
  await openRepo("slow", "issues");
  console.log("popped again", main.location.href, opened.length);
  returnToBoard();
  await other.openRepo("slow", "pulls");
  console.log("other", main.location.href, opened.length);
  other.returnToBoard();
  window.opener = other;
  main.location.href = "here";
  await openRepo("slow", "runner");
  returnToBoard();
  popOut("slow");
  console.log("circle", main.location.href, opened.join(", "));
  clearTimeout(toastTimer);
})().catch(err => console.log(err.message));
JS
)
if [ "$OUT" = 'popped again /b/slow/#issues 0
other /b/slow/#pulls 0
circle here /b/slow/#runner _blank,  pullman-slow' ]; then
    pass "pinned browsers that opened each other still reach the main window, or open a tab without one"
else
    fail "pinned windows that opened each other: $OUT"
fi

OUT=$(page_js - --search 'b/rocket/' 2>&1 <<'JS'
window.__pullmanPrepareRepo = true;
let ticket = 0, finish;
const calls = [];
window.__TAURI__ = { core: { invoke: async (cmd, args) => {
  if (cmd === "select_repo") return ++ticket;
  if (cmd === "popped_repos") return ["slow"];
  calls.push([cmd, args.name, args.selection]);
} } };
fetchWithin = () => new Promise(resolve => { finish = resolve; });
readBoards = async () => {};
HOST_BOARDS = [{ name: "slow", running: false }];
(async () => {
  await readShellPopped();
  const slow = openRepo("slow");
  await Promise.resolve();
  returnToBoard();
  HOST_BOARDS[0].running = true;
  finish({ ok: true });
  await slow;
  console.log("cancel", ticket, calls.length);
  HOST_BOARDS[0].running = false;
  const again = openRepo("slow");
  await Promise.resolve();
  HOST_BOARDS[0].running = true;
  finish({ ok: true });
  await again;
  console.log("pop", ticket, JSON.stringify(calls));
})();
JS
)
if [ "$OUT" = 'cancel 2 0
pop 3 [["pop_out","slow",3]]' ]; then
    pass "an existing pinned window keeps its tab selection through startup and can be cancelled"
else
    fail "stopped pinned board: $OUT"
fi

# A pinned window pops out a stopped repo, then picks it for the main window during the start.
pick_during_pop_out() {
    {
        cat "$PKG/shell/tauri/src/legacy-tabs.js"
        # An older page starts a repo with a continuation and pops it out again without the flag.
        [ "$1" = current ] || cat <<'JS'
repoPageReady = undefined;
popOut = (name, hash) => {
  if (OPENING_REPO?.name === name) cancelRepoSwitch();
  if (!HOST_BOARDS[0].running) {
    POPPING.set(name, hash);
    return whenRunning(name, () => { POPPING.delete(name); popOut(name, hash); });
  }
  shellWindows().invoke("pop_out", { name, hash });
};
JS
        cat <<'JS'
window.__pullmanPrepareRepo = true;
let finish, ticket = 0, target = null;
const calls = [];
window.__TAURI__ = { core: { invoke: async (cmd, args = {}) => {
  if (cmd === "popped_repos") return [];
  if (cmd === "select_repo") {
    if (args.cancel && args.cancel !== target) return ticket;
    target = args.name || null;
    return ++ticket;
  }
  if (cmd === "pop_out" && !args.keepPick && target === args.name) { target = null; ticket++; }
  calls.push(`${cmd} ${args.name} ${args.selection === undefined || args.selection === ticket ? "current" : "stale"}`);
} } };
fetchWithin = () => new Promise(resolve => { finish = resolve; });
readBoards = async () => {};
HOST_BOARDS = [{ name: "slow", running: false }];
document.listeners.DOMContentLoaded.forEach(fn => fn());
(async () => {
  const pop = popOut("slow", "");
  const pick = openRepo("slow");
  await new Promise(done => require("timers").setImmediate(done));
  HOST_BOARDS[0].running = true;
  finish({ ok: true });
  await Promise.all([pop, pick]);
  console.log(calls.join(", "), target);
  popOut("slow", "");
  console.log("direct", target);
})();
JS
    } | page_js - --search 'b/rocket/?window=pinned' 2>&1
}
for age in current legacy; do
    OUT=$(pick_during_pop_out "$age")
    if [ "$OUT" = 'pop_out slow current, show_repo slow current slow
direct null' ]; then
        pass "on a $age page a pop-out waiting for a start keeps a newer pick of the repo, and a direct one cancels it"
    else
        fail "pick during a pop-out on a $age page: $OUT"
    fi
done

OUT=$({
    echo 'setNeedsScope = undefined;'
    for scope in all this; do
        cat "$PKG/shell/tauri/src/needs-scope.js"
        printf "('%s');\nconsole.log(location.search, location.hash);\n" "$scope"
    done
    echo 'setNeedsScope = scope => console.log("loaded", scope);'
    cat "$PKG/shell/tauri/src/needs-scope.js"
    echo "('all');"
} | page_js - --search 'b/rocket/?pin=night#pulls' 2>&1)
if [ "$OUT" = '?pin=night&needs=all #pulls
?pin=night #pulls
loaded all' ]; then
    pass "the desktop handoff leaves the scope in the address of a page whose scripts have not run"
else
    fail "scope before the scripts load: $OUT"
fi

# The host answers with a page of its own, or as JSON, when a board cannot be shown.
OUT=$({
    echo 'const probe = () => '
    sed '/^\/\//d' "$PKG/shell/tauri/src/board-ready.js"
    cat <<'JS'
;
const say = (label) => console.log(label, JSON.stringify(probe()));
const boot = el("boot");
repoPageReady = () => false;
say("loading");
repoPageReady = undefined;
boot.hidden = true;
say("older board drawn");
const byId = document.getElementById;
document.getElementById = id => (id === "boot" ? null : byId(id));
let reason = null;
document.querySelector = () => reason;
document.readyState = "loading";
say("arriving");
document.readyState = "complete";
reason = { textContent: " the start failed " };
say("host page");
reason = null;
document.body = { textContent: '{"error":"the slow board is not running"}' };
say("json");
document.body = { textContent: "" };
say("empty");
location.pathname = "/";
say("elsewhere");
JS
} | page_js - --search 'b/slow/' 2>&1)
if [ "$OUT" = 'loading false
older board drawn true
arriving null
host page "the start failed"
json "the slow board is not running"
empty "the board page is empty"
elsewhere null' ]; then
    pass "the desktop app reads why the host could not show a board, and waits for one still arriving"
else
    fail "board readiness: $OUT"
fi

OUT=$(page_js - --search 'b/rocket/' 2>&1 <<'JS'
setInterval = () => 0;
readBoards = readAccounts = readMachine = () => {};
const timers = [], failed = new Set();
setTimeout = (fn, ms) => { timers.push([fn, ms]); return timers.length; };
clearTimeout = () => {};
window.stop = () => {};
window.navigation = { addEventListener: (_type, fn) => failed.add(fn), removeEventListener: (_type, fn) => failed.delete(fn) };
toast = text => console.log(text);
startSysbar();
HOST_BOARDS = [{ name: "fast", running: true }];
const exits = {
  back: () => windowListeners.pageshow.forEach(fn => fn({ persisted: true })),
  failed: () => failed.forEach(fn => fn()),
  timeout: () => timers.find(([, ms]) => ms === POLL_TIMEOUT_MS)[0](),
};
(async () => {
  for (const [how, leave] of Object.entries(exits)) {
    timers.length = 0;
    location = { hash: "", href: "" };
    await openRepo("fast");
    timers.find(([, ms]) => ms === 150)[0]();
    const covered = !el("switching").hidden;
    leave();
    console.log(how, covered, el("switching").hidden, REPO_NAVIGATION === null, failed.size);
  }
})();
JS
)
if [ "$OUT" = 'back true true true 0
failed true true true 0
fast took too long to open
timeout true true true 0' ]; then
    pass "going back, a failed navigation and a timeout each end the browser's wait"
else
    fail "ways out of the browser's wait: $OUT"
fi

# Chromium's `stop` closes every open stream and reports the error before it returns.
OUT=$(page_js - --search 'b/rocket/' 2>&1 <<'JS'
const streams = [];
EventSource = class {
  static CLOSED = 2;
  constructor(url) { this.url = url; this.readyState = 1; streams.push(this); }
  addEventListener() {}
  close() { this.readyState = 2; }
};
window.stop = () => streams.filter(s => s.readyState !== 2).forEach(s => { s.close(); s.onerror(); });
HOST_BOARDS = [{ name: "fast", running: true }];
TERM = { write: text => console.log("wrote", text.trim()), reset() {} };
TERM_SESSION = "rocket-work-w";
TERM_CURSOR = "e:7";
(async () => {
  attachTermStream(TERM_SESSION, el("pv-term"));
  location = { hash: "", href: "" };
  // A native stop closes the streams before the page hears of it.
  for (const leave of [() => cancelRepoSwitch(), () => { window.stop(); clearNavigation(false); }]) {
    await openRepo("fast");
    resumeSessionStream();
    console.log("leaving", TERM_STREAM === null);
    leave();
    await new Promise(r => setTimeout(r, 5));
    console.log(streams.length, TERM_STREAM === streams.at(-1), TERM_STREAM.readyState, TERM_STREAM.url.includes("from=e%3A7"));
  }
})();
JS
)
if [ "$OUT" = 'leaving true
2 true 1 true
leaving true
3 true 1 true' ]; then
    pass "an open terminal goes on from where it was when a browser's repo switch is cancelled or stopped"
else
    fail "terminal after a cancelled switch: $OUT"
fi

# The current tab, clicked before, during and after a pick, on a page of each age.
current_tab_calls() {
    {
        cat "$PKG/shell/tauri/src/legacy-tabs.js"
        [ "$1" = current ] || echo 'repoPageReady = undefined; returnToBoard = () => cancelRepoSwitch();'
        cat <<'JS'
window.__pullmanPrepareRepo = true;
const calls = [];
window.__TAURI__ = { core: { invoke: async (cmd, args = {}) => {
  calls.push(args.cancel ? `cancel ${args.cancel} ${args.selection}` : args.name ? `pick ${args.name}` : "cancel any");
  return 7;
} } };
document.listeners.DOMContentLoaded.forEach(fn => fn());
HOST_BOARDS = [{ name: "slow", running: true }];
(async () => {
  returnToBoard();
  const slow = openRepo("slow");
  returnToBoard();
  await slow;
  returnToBoard();
  console.log(calls.join(", "));
})();
JS
    } | page_js - --search "b/rocket/$2" 2>&1
}
for age in current legacy; do
    OUT=$(current_tab_calls "$age" '?window=pinned'; current_tab_calls "$age" '')
    if [ "$OUT" = 'pick slow, cancel slow 7
cancel any, pick slow, cancel any, cancel any' ]; then
        pass "on a $age page the current tab cancels a pinned window's own pick, and any pick in the main window"
    else
        fail "current tab on a $age page: $OUT"
    fi
done

OUT=$(page_js - --search 'b/rocket/' 2>&1 <<'JS'
HOST_BOARDS = [{ name: "slow", running: true }];
const show = (name, page) => {
  const win = { location: { href: "http://127.0.0.1:8000/b/slow/?window=pinned", hash: "" }, focus() {}, ...page };
  open = () => win;
  popOut("slow", "pulls");
  popOut("slow");
  console.log(name, win.location.hash || "none");
};
const openNow = hash => console.log("opened", hash);
show("starting", { requestRepoView: hash => console.log("requested", hash), openViewForHash: openNow });
show("older", { openViewForHash: openNow });
show("no scripts", {});
JS
)
if [ "$OUT" = 'requested pulls
starting none
opened pulls
older none
no scripts pulls' ]; then
    pass "a popup already open takes the requested view while it starts, before its scripts run and on an older page"
else
    fail "view for an open popup: $OUT"
fi

OUT=$(page_js - --search 'b/rocket/?window=pinned' 2>&1 <<'JS'
const { loadPage, runHarness } = require("./load-page.js");
const main = loadPage({ search: "b/main/" });
window.opener = main;
main.focus = main.stop = () => {};
main.location = { href: "here" };
main.open = () => { console.log("opened a window"); return null; };
// The opener may stay in the background, where it still has to see the start finish.
main.document.hidden = true;
let finish;
main.fetchWithin = async url => url.endsWith("host/api/boards")
  ? { ok: true, json: async () => ({ boards: [{ name: "slow", running: true }] }) }
  : new Promise(resolve => { finish = resolve; });
runHarness(main, 'HOST_BOARDS = [{name:"slow", running:false}]; notePopped("slow", true)');
const covered = () => !main.document.getElementById("switching").hidden;
(async () => {
  const own = main.openRepo("slow");
  console.log("own pick", covered());
  await openRepo("slow", "issues");
  console.log("joined", covered());
  finish({ ok: true });
  await own;
  console.log("started", main.location.href);
  returnToBoard();
  await openRepo("slow", "pulls");
  console.log("popped out", main.location.href);
  returnToBoard();
  runHarness(main, 'notePopped("slow", false); POPPING.set("slow", "")');
  await openRepo("slow", "runner");
  console.log("popping out", main.location.href);
  returnToBoard();
})();
JS
)
if [ "$OUT" = 'own pick false
joined true
started /b/slow/#issues
popped out /b/slow/#pulls
popping out /b/slow/#runner' ]; then
    pass "a pick from a pinned browser shows in the main window, even a hidden one, when the repo is popped out or popping out"
else
    fail "pinned pick of a popped-out repo: $OUT"
fi

section "the system bar: one host's repos, then the machine"
SYSBAR_JS='
setInterval = () => 0;
if (location.search === "?reloaded") sessionStorage.setItem(RELOADED_KEY, "1");
const asked = [];
// A host whose list the hide route changes. The repo on screen is hidden too.
const listed = [{ name: "<i>", running: false, hidden: true }, { name: "acme-web", running: true },
  { name: "old", running: true, hidden: true }, { name: "rocket", running: true, hidden: true }, { name: "sandbox", running: false },
  { name: "zz", running: false }];
// A started board runs from the second read of the list after its start. The host refuses to start zz.
let coming = -1;
fetchWithin = async (url, init) => {
  if (url.endsWith("host/api/start")) {
    const { name } = JSON.parse(init.body);
    if (name === "zz") return { ok: false, status: 409, json: async () => ({ error: "the zz board never said where its checkout and Pullman are" }) };
    coming = 2;
    return { ok: true, json: async () => ({ ok: true, running: false }) };
  }
  asked.push(url);
  if (url.endsWith("host/api/boards") && coming > 0 && --coming === 0) listed.find(b => b.name === "sandbox").running = true;
  return { ok: true, json: async () => ({ boards: listed.map(b => ({ ...b })), peek }) };
};
const posted = [];
let peek = { name: "old", from: null };
fetch = async (url, opts) => {
  posted.push(`${url} ${opts.body}`);
  const { name, hidden, peek: wanted } = JSON.parse(opts.body);
  if (url.endsWith("host/api/peek")) { peek = wanted; return { ok: true, json: async () => ({ ok: true }) }; }
  listed.find(b => b.name === name).hidden = hidden;
  return { ok: true, json: async () => ({ ok: true, message: `${name} is back on the bar` }) };
};
const win = { location: { href: "about:blank" }, focus() { win.focused = true; } };
const opened = [];
open = (...args) => { opened.push(args); return win; };
// As the markup has it.
el("sysbar").hidden = true;
(async () => {
  startSysbar();
  await new Promise(r => setTimeout(r, 0));
  const html = el("repo-segs").innerHTML;
  console.log("shown", !el("sysbar").hidden, el("deck").classList.contains("hosted"), html.includes("data-pop=\"rocket\""));
  console.log("moved", el("settingsbtn").parentNode === el("sysbar"));
  console.log("asked", asked.join(" "));
  console.log("html", html);
  console.log("by address", posted.join(" ") || "-");
  posted.length = 0;
  if (HOSTED && !PINNED) {
    console.log("hid", html.includes("data-repo=\"old\""), el("repos-hidden").textContent, asked.some(u => u.includes("b/old/")));
    openRepoMenu();
    const menu = el("repo-menu").innerHTML;
    console.log("menu", !el("repo-menu").hidden, el("repos-btn").getAttribute("aria-expanded"), menu);
    console.log("escaped", !menu.includes("<i>"), menu.includes("data-repo-shown=\"&lt;i&gt;\""));
    console.log("groups", menu.indexOf("On the bar<") < menu.indexOf("data-repo-open=\"zz\"")
      && menu.indexOf("data-repo-open=\"zz\"") < menu.indexOf("Not on the bar<") && menu.indexOf("Not on the bar<") < menu.indexOf("data-repo-open=\"old\""),
      menu.includes("data-addrepo"));
    const went = location;
    location = { href: "" };
    await openRepo("old", "pr=4");
    const peeked = el("repo-segs").innerHTML;
    console.log("peeked", posted.join(" "), location.href, peeked.includes("data-repo=\"old\""));
    location = went;
    clearNavigation(false);
    console.log("fornow", peeked.slice(peeked.indexOf("data-repo=\"old\"")));
    await readBoards();
    console.log("read", asked.some(u => u.includes("b/old/")), repoTabs().map(t => `${t.board.name}:${t.key ? "key" : "-"}`).join(" "));
    posted.length = 0;
    await closePeek("old");
    console.log("closed", posted.join(" "), el("repo-segs").innerHTML.includes("data-repo=\"old\""), location === went);
    posted.length = 0;
    asked.length = 0;
    await showOnBar("old", true);
    console.log("unhid", posted.join(" "), el("repo-segs").innerHTML.includes("data-repo=\"old\""),
      asked.some(u => u.includes("b/old/")), el("toast-text").textContent);
    location = { href: "" };
    const opening = openRepo("sandbox");
    await new Promise(r => setTimeout(r, 0));
    const segs = el("repo-segs").innerHTML;
    console.log("starting", location.href || "-", segs.includes("data-repo=\"sandbox\" aria-controls=\"tabcard\" draggable=\"true\" data-tab=\"sandbox\" aria-busy=\"true\">")
      && segs.includes("<span class=\"sw\">starting…</span>"), tabCardHTML(barOrder().find(b => b.name === "sandbox")).includes("<p>Starting its board…</p>"));
    await opening;
    console.log("went", location.href, el("repo-segs").innerHTML.includes("starting…"));
    location = { href: "" };
    await setPeek({ name: "rocket", from: "sandbox" });
    notePopped("sandbox", true);
    await closePeek("rocket");
    console.log("back", location.href);
    notePopped("sandbox", false);
    clearNavigation(false);
    const reopen = openRepo;
    openRepo = () => {};
    await setPeek({ name: "<i>", from: "sandbox" });
    await closePeek("rocket");
    console.log("spared", peek && peek.name);
    const known = HOST_BOARDS, backs = [], closes = [];
    openRepo = name => backs.push(name);
    for (const others of [[{ name: "idle", running: false }, { name: "up", running: true }], [{ name: "idle", running: false }], []]) {
      HOST_BOARDS = [known.find(b => b.name === "rocket"), ...others];
      drawSysbar();
      closes.push(el("repo-segs").innerHTML.includes("data-unpeek=\"rocket\""));
      if (closes.at(-1)) await closePeek("rocket");
    }
    console.log("fell back", backs.join(" "), closes.join(" "));
    HOST_BOARDS = known;
    openRepo = reopen;
    location = { href: "" };
    const unwanted = openRepo("<i>");
    await new Promise(r => setTimeout(r, 0));
    const tab = () => el("repo-segs").innerHTML.includes("data-repo=\"&lt;i&gt;\"");
    const during = tab();
    await closePeek("<i>");
    listed[0].running = true;
    await unwanted;
    console.log("gave up", during, location.href || "-", tab());
    await openRepo("zz");
    console.log("refused", location.href || "-", el("repo-segs").innerHTML.includes("starting…"), el("toast-text").textContent);
    openRepo("acme-web");
    console.log("popped", opened.map(a => a[1]).join(" "), win.location.href, Boolean(win.focused));
  } else if (PINNED) {
    console.log("pinned", window.name, localStorage.getItem("pullman-popped"));
  }
  clearTimeout(toastTimer);
})();
'
OUT=$(printf '%s' "localStorage.setItem('pullman-popped', '[\"acme-web\"]');$SYSBAR_JS" | page_js - --search 'b/rocket/?x=1' 2>&1)
expect_bar() {
    if printf '%s\n' "$OUT" | contains -F -- "$1"; then pass "$2"; else fail "$2 (wanted '$1' in: $(printf '%s' "$OUT" | tr '\n' '|'))"; fi
}
expect_bar "shown true true true" "under a host the bar shows above the band, with the button that pops the open repo out"
expect_bar "moved true" "and Settings moves to the end of the tabs, since they are every repo's"
expect_bar "asked /host/api/boards" "the repos come from the host's list, beside the repo's path"
expect_bar '<span class="seg fornow" role="tab" tabindex="0" aria-selected="true" aria-current="page" title="Open for now. It is not kept on the bar."><span class="id"><span class="nm">rocket</span></span><button class="pop" data-pop="rocket"' \
    "a hidden repo on screen is marked as the current one and open for now, with no key and the button for a window of its own"
expect_bar 'data-repo="sandbox" aria-controls="tabcard" draggable="true" data-tab="sandbox"><span class="id"><span class="nm">sandbox</span></span><span class="sw">stopped</span><span class="kcap" aria-hidden="true">⌘2</span>' \
    "a stopped repo says so on one line, with its key"
expect_bar "starting - true true" "picking a stopped repo starts it through the host and marks it starting on its tab and its card, keeping this page and its bar"
expect_bar "went /b/sandbox/ false" "and opens it once the host lists it running"
expect_bar "refused - false the zz board never said where its checkout and Pullman are" \
    "a start the host refuses stays on this page and says why"
expect_bar 'class="seg stopped"' "and is drawn as stopped"
expect_bar '<span class="away" aria-hidden="true">⧉</span>' "a repo open in its own window is marked"
expect_bar "hid false +2 false" "a hidden repo is off the bar and never read, and the menu button counts the hidden"
expect_bar "menu true true" "the menu button opens a list of every repo"
expect_bar 'data-repo-shown="old" aria-pressed="false" aria-label="Keep on the bar, old"' "with a pin that puts a hidden repo on the bar"
expect_bar 'data-repo-shown="acme-web" aria-pressed="true" aria-label="Take off the bar, acme-web"' "and one that takes a shown repo off"
expect_bar 'data-repo-shown="rocket" aria-pressed="false"' "the repo on screen stays on its own bar while hidden, and the menu says it is hidden"
expect_bar "groups true true" "the repos on the bar come first, then the others, then the way to add one"
expect_bar 'peeked /host/api/peek {"peek":{"name":"old","from":"rocket"}} /b/old/#pr=4 true' "opening a hidden repo gives it a tab for now, and leaves it hidden"
expect_bar 'by address /host/api/peek {"peek":{"name":"rocket","from":null}}' "a hidden repo opened by its address gets it too, in place of another one"
expect_bar 'data-keep="old" aria-label="Keep on the bar"' "with a pin that keeps it"
expect_bar 'data-unpeek="old" aria-label="Close this tab"' "and a way to close it"
expect_bar "read true acme-web:key sandbox:key zz:key old:- rocket:-" "it is read like a repo on the bar, comes last and takes no key"
expect_bar 'closed /host/api/peek {"peek":null} false true' "closing it from another repo only takes the tab away"
expect_bar "back /b/sandbox/" "and closing the one on screen goes back to the repo it was opened from, even one with a window of its own"
expect_bar "spared <i>" "but never takes away the tab another repo has for now"
expect_bar "fell back up idle true true false" \
    "without that repo it goes to a running one first, and has no way to close when it is the only one"
expect_bar "gave up true - false" "closing the tab of a repo that still starts keeps it from opening"
expect_bar "escaped true true" "a repo's name is escaped in the menu"
expect_bar 'unhid /host/api/hidden {"name":"old","hidden":false} true true old is back on the bar' \
    "ticking a repo asks the host to show it, which puts it back on the bar, reads it, and says so"
expect_bar "popped pullman-acme-web /b/acme-web/?window=pinned true" "and one in its own window brings that window forward"
OUT=$(printf '%s' "$SYSBAR_JS" | page_js - --search 'b/rocket/?reloaded' 2>&1)
expect_bar "by address -" "a page that reloaded itself for a new version takes no tab for now, which would bring a closed one back"
OUT=$(printf '%s' "$SYSBAR_JS" | page_js - --search 'b/rocket/?window=pinned' 2>&1)
expect_bar "shown true true false" "a window of its own keeps the bar, without the pop-out button"
expect_bar "by address -" "and gives its repo no tab for now in the others"
expect_bar '<span class="seg pinned" role="tab" tabindex="0" aria-selected="true" aria-current="page"><span class="id"><span class="nm">rocket</span></span><span class="this">this window</span><span class="kcap" aria-hidden="true">⌘1</span></span>' \
    "and leads with its repo, pinned"
expect_bar '<button class="seg other" role="tab" aria-selected="false" data-repo="acme-web"' "with the others shown in the main window"
expect_bar 'pinned pullman-rocket ["rocket"]' "and records that its repo is open in a window of its own"
OUT=$(printf '%s' "$SYSBAR_JS" | page_js - 2>&1)
expect_bar "moved false" "a board on its own keeps Settings in its band"
expect_bar "asked " "and never asks for a host's list"
printf '%s\n' "$OUT" | contains -xF "asked " && ! printf '%s\n' "$OUT" | contains -F "shown true" \
    && pass "and shows no bar" || fail "a board on its own drew the bar: $OUT"

if OUT=$(page_js "$FIXTURES/page-nodes.js" - --search 'b/rocket/?x=1' 2>&1 <<'JS'
const check = (ok, msg) => { if (!ok) throw new Error(msg); };
const menu = document.byId.set("repo-menu", new Node("DIV")).get("repo-menu");
postJson = async () => null;
readBoards = async () => {};
renderSettings = () => {};
HOST_BOARDS = [{ name: "rocket", running: true }, { name: "web", running: true }, { name: "api", running: true },
  { name: "docs", running: true, hidden: true }];
menu.innerHTML = repoMenuHTML();
const focused = () => document.activeElement && document.activeElement.getAttribute("data-repo-shown");
menu.querySelectorAll("button").find(b => b.getAttribute("data-repo-shown") === "web").focus();
for (const shown of [false, true]) {
  showOnBar("web", shown);
  check(focused() === "web" && document.activeElement.getAttribute("aria-pressed") === String(shown), `the focus is on ${focused()}`);
}
let opener = 0;
el("repos-btn").focus = () => { opener++; };
HOST_BOARDS = HOST_BOARDS.filter(b => b.name !== "web");
drawSysbar();
check(opener === 1, "a repo that is gone leaves the focus on another one's pin");
document.activeElement = null;
showOnBar("api", false);
check(!document.activeElement && opener === 1, "a redraw takes a focus the menu did not have");
JS
); then
    pass "a pin pressed in the repo menu keeps the focus when its row moves"
else
    fail "repo menu focus: $OUT"
fi

OUT=$(page_js - --search 'b/rocket/' 2>&1 <<'JS'
setInterval = () => 0;
const boards = [{ name: "rocket", running: true }, { name: "web", running: true }, { name: "docs", running: true, hidden: true }];
let asked = [], ok = true, peek = { name: "docs", from: "web" };
readBoards = async () => { HOST_BOARDS = boards.map(b => ({ ...b })); HOST_PEEK = peek; };
fetch = async (url, init) => {
  asked.push(`${url.replace("/host/api/", "")} ${init.body}`);
  return { ok, status: ok ? 200 : 409, json: async () => ({ ok }) };
};
const settle = () => new Promise(r => setTimeout(r, 0));
const click = async (box, attr, dataset, pressed = "false") => {
  await readBoards();
  asked = [];
  const button = { dataset, getAttribute: () => pressed };
  for (const fn of el(box).listeners.click) fn({ target: { closest: sel => (sel === `[data-${attr}]` ? button : null) } });
  await settle();
  return asked.join(" ") || "nothing";
};
(async () => {
  startSysbar();
  await settle();
  console.log("tab pin", await click("repo-segs", "keep", { keep: "docs" }));
  console.log("tab close", await click("repo-segs", "unpeek", { unpeek: "docs" }));
  console.log("menu pin", await click("repo-menu", "repo-shown", { repoShown: "docs" }));
  console.log("menu here", await click("repo-menu", "repo-shown", { repoShown: "rocket" }, "true"));
  console.log("settings off", await click("settings-pane", "on-bar", { name: "web", onBar: "false" }));
  console.log("settings same", await click("settings-pane", "on-bar", { name: "web", onBar: "true" }, "true"));
  ok = false;
  console.log("refused", await click("repo-menu", "repo-shown", { repoShown: "rocket" }, "true"));
  for (const id of ["update-panel", ...FRONT_VIEWS.map(([, id]) => id)]) el(id).hidden = true;
  el("settings").hidden = false;
  openRepoMenu();
  const escape = () => {
    document.listeners.keydown.forEach(fn => fn({ key: "Escape", target: document.body, preventDefault() {} }));
    return `${el("repo-menu").hidden} ${el("settings").hidden}`;
  };
  console.log("escape", escape(), escape());
  clearTimeout(toastTimer);
})();
JS
)
expect_bar 'tab pin hidden {"name":"docs","hidden":false}' "the pin on a tab keeps its repo on the bar"
expect_bar 'tab close peek {"peek":null}' "and the × beside it closes the tab"
expect_bar 'menu pin hidden {"name":"docs","hidden":false}' "a pin in the menu puts its repo on the bar"
expect_bar 'menu here hidden {"name":"rocket","hidden":true} peek {"peek":{"name":"rocket","from":null}}' \
    "the repo on screen gets the tab for now when it is taken off"
printf '%s\n' "$OUT" | contains -xF 'refused hidden {"name":"rocket","hidden":true}' \
    && pass "but not when the host refuses that" || fail "a refused change took the tab: $OUT"
expect_bar 'settings off hidden {"name":"web","hidden":true}' "the Repos page takes a repo off the bar"
expect_bar "settings same nothing" "and asks nothing for a choice that is set already"
expect_bar "escape true false true true" "Escape closes only the menu, and what is behind it with the next press"

OUT=$(page_js - --search 'b/rocket/' 2>&1 <<'JS'
STATE = { project: { repo: "acme/rocket" }, pulls: [], todos: [] };
HOST_BOARDS = [{ name: "rocket", running: true }, { name: "web", running: true },
  { name: "rocket-lumen", running: true }, { name: "cursors", running: false, repo: "upstream/cursors" },
  { name: "local", running: true }, { name: "rocket-2", running: true, repo: "acme/rocket" },
  { name: "<i>", running: true, repo: "a\"b/<img>" }];
REPO_READS.set("web", { state: { project: { repo: "acme/web" } } });
REPO_READS.set("rocket-lumen", { state: { project: { repo: "lumen-labs/rocket" } } });
REPO_NEEDS.set("web", [{ need: { kind: "merge" } }]);
REPO_NEEDS.set("rocket-lumen", [{ need: { kind: "merge" } }, { need: { kind: "question" } }]);
REPO_WORKING.set("rocket-lumen", ["", ""]);
drawSysbar();
const html = el("repo-segs").innerHTML;
const tab = name => (html.split(/(?=<(?:button|span) class=.seg)/).find(t => t.includes(`data-repo="${name}"`)) || "");
console.log("open", html.includes('data-tab="rocket"><span class="id"><span class="org">acme/</span><span class="nm">rocket</span></span><span class="sw">rocket</span>'));
console.log("every", tab("web").includes('<span class="org">acme/</span><span class="nm">web</span>'),
  tab("rocket-lumen").includes('<span class="org">lumen-labs/</span><span class="nm">rocket</span>'));
console.log("stopped", tab("cursors").includes('<span class="org">upstream/</span><span class="nm">cursors</span></span><span class="sw">stopped</span>'));
console.log("none", tab("local").includes('<span class="id"><span class="nm">local</span></span><span class="kcap"'));
console.log("clash", tab("rocket-2").includes('<span class="nm">rocket</span></span><span class="sw">rocket-2</span>'), tab("web").includes('class="sw"'));
{
  const row = name => repoMenuHTML().split('<div class="xrow').find(html => html.includes(`data-repo-open="${name}"`));
  console.log("menu clash", row("rocket-2").includes('<span class="xst">rocket-2</span>'), row("web").includes('class="xst"'));
  const setting = name => reposPane().split('<div class="srow').find(html => html.includes(`data-name="${name}"`));
  console.log("settings clash", setting("rocket-2").includes('<span class="xst">rocket-2</span>'), setting("web").includes('class="xst"'));
}
console.log("count", tab("web").includes('<span class="c ok">1</span>'), tab("rocket-lumen").includes('<span class="c warn">2</span>'), tab("local").includes('class="c'));
console.log("dot", tab("rocket-lumen").includes('"><span class="sdot run" title="2 sessions at work"><i></i></span><span class="id">'), tab("web").includes("sdot"));
console.log("escaped", !html.includes('"<i>"') && !html.includes("<img>") && html.includes('data-repo="&lt;i&gt;"'),
  !tabCardHTML(HOST_BOARDS[6]).includes("<img>"));
console.log("keys", REPO_KEYS.length, barOrder().map(b => b.name).join(" "));
el("repo-segs").innerHTML = "kept";
drawSysbar();
REPO_NEEDS.delete("web");
const kept = el("repo-segs").innerHTML;
drawSysbar();
console.log("redrawn", kept, el("repo-segs").innerHTML === "kept");
JS
)
expect_bar "open true" "the open tab shows its repo's org before its name"
expect_bar "every true true" "and so does every other tab"
expect_bar "stopped true" "a repo whose board is stopped shows the org the host read from its lock"
expect_bar "none true" "a board without a repo on GitHub shows its board's name"
expect_bar "clash true false" "two boards of one repo show their board's name too, and no other tab does"
expect_bar "menu clash true false" "and so do their rows in the repo menu"
expect_bar "settings clash true false" "and on the Repos page"
expect_bar "count true true false" "a tab counts what waits, green while only merges wait and amber once a session asks"
expect_bar "dot true false" "a tab leads with a dot only while sessions work in its repo, whatever waits for you there"
expect_bar "escaped true true" "a board's name and its repo are escaped on the tab and the card"
expect_bar "keys 9 rocket web rocket-lumen cursors local rocket-2 <i>" "the nine repo keys follow the tabs' order"
expect_bar "redrawn kept false" "the tabs are drawn again only once they changed"

section "under a host the machine line and drawer read the host's machine"
MACHINE_JS='
setInterval = () => 0;
const settle = () => new Promise(r => setTimeout(r, 0));
const own = { name: "lanes", title: "build lanes", present: true, ok: true, ts: 1,
  data: { dir: "/board/slots", exists: true, total: 1, reserve: 0, slots: [{ n: 1, occupied: false }], waiters: [] } };
STATE = { panels: { lanes: own }, features: {}, worktrees: [], capabilities: { queues: [
  { name: "build lanes", dir: "/m/build", control: { reprioritize: true, reason: null } }] } };
let answer = null;
const asked = [];
fetchWithin = async url => { asked.push(url); return { ok: true, json: async () =>
  url.endsWith("host/api/machine") ? { machine: answer } : { boards: [] } }; };
const waiter = { pid: 7, alive: true, arrival: 1, priority: "normal", format_version: 2, rank: 1, label: "suite" };
const lanes = { name: "lanes", title: "build", present: true, ok: true, ts: 1, data: { dir: "/m/build", exists: true,
  total: 2, reserve: 0, slots: [{ n: 1, occupied: true, alive: true, pid: 5 }, { n: 2, occupied: false }], waiters: [waiter] } };
(async () => {
  startSysbar();
  await settle();
  console.log("asked", asked.filter(u => u.includes("machine")).join(" "));
  console.log("none", machinePanel("lanes") === own, machineShown());
  answer = { panels: { lanes } };
  await readMachine();
  console.log("hosted", machinePanel("lanes").title, machineShown(), machineSummary().words.join(", "));
  console.log("control", JSON.stringify(control(lanes.data)));
  console.log("other", JSON.stringify(control({ dir: "/elsewhere" })));
  console.log("drawn", el("machine").innerHTML.includes("data-pool=\"build lanes\""), el("machinesum").hidden);
  answer = { panels: {
    lanes: { name: "lanes", title: "build lanes", present: true, ok: false, ts: null, error: "machine.toml: bad", data: null },
    processes: { name: "processes", title: "outside the lanes", present: true, ok: false, ts: null, error: "machine.toml: bad", data: null } } };
  await readMachine();
  const s = machineSummary();
  console.log("broken", s.tone, s.words.join(", "), el("machine").innerHTML.includes("machine.toml: bad"),
    el("machine").innerHTML.includes("No build has run"), el("machine").innerHTML.includes("Reading the process table"));
})();
'
OUT=$(printf '%s' "$MACHINE_JS" | page_js - --search 'b/rocket/?x=1' 2>&1)
expect_machine() {
    if printf '%s\n' "$OUT" | contains -xF -- "$1"; then pass "$2"; else fail "$2 (wanted '$1' in: $(printf '%s' "$OUT" | tr '\n' '|'))"; fi
}
expect_machine "asked /host/api/machine" "under a host the page asks the host for the machine"
expect_machine "none true false" "a host without machine.toml leaves the board's own panels in place"
expect_machine "hosted build true 1 of 2 lanes busy, 1 waiting" \
    "with one, the machine line draws the host's lanes, even for a board that reads none"
expect_machine 'control {"reprioritize":true,"reason":null,"pool":"build lanes"}' \
    "a pool this board runs keeps its queue controls, found by its directory and sent under the board's name"
expect_machine "other {\"reprioritize\":false,\"reason\":\"This repo's board does not run this pool.\"}" \
    "and a pool it does not run has none"
expect_machine "drawn true false" "the drawer draws the host's queue with the board's controls"
expect_machine "broken bad lanes not read true false false" \
    "a machine.toml the host cannot read turns the line bad and names the error, claiming nothing else"
OUT=$(printf '%s' "$MACHINE_JS" | page_js - 2>&1)
expect_machine "asked " "a board on its own never asks a host for the machine"

section "a hidden page reads only its own repo, and catches up when shown"
HIDDEN_JS='
setInterval = () => 0;
const settle = () => new Promise(r => setTimeout(r, 0));
const asked = [];
fetchWithin = async url => {
  asked.push(url);
  return url.endsWith("host/api/boards")
    ? { ok: true, json: async () => ({ boards: [{ name: "acme-web", running: true }, { name: "rocket", running: true }] }) }
    : { ok: false, status: 503 };
};
(async () => {
  startSysbar();
  await settle();
  asked.length = 0;
  document.hidden = true;
  await readBoards();
  await readMachine();
  console.log("hidden", asked.length);
  document.hidden = false;
  document.listeners.visibilitychange.forEach(f => f());
  await settle();
  await settle();
  console.log("shown", [...new Set(asked)].sort().join(" "));
})();
'
OUT=$(printf '%s' "$HIDDEN_JS" | page_js - --search 'b/rocket/?x=1' 2>&1)
expect_bar "hidden 0" "a hidden page reads neither the other repos nor the machine"
expect_bar "shown /b/acme-web/api/state /b/rocket/api/state /b/rocket/api/workflow /host/api/accounts /host/api/boards /host/api/machine" \
    "shown again, it reads its own repo, the bar, the machine and the accounts at once"

STREAMS_JS='
setInterval = () => 0;
const settle = () => new Promise(r => setTimeout(r, 0));
fetchWithin = async () => ({ ok: false, status: 503 });
const opened = [];
let closed = 0;
EventSource = class { constructor(url) { opened.push(url.replace(/^.*api\//, "")); } addEventListener() {} close() { closed++; } };
(async () => {
  startSysbar();
  TERM = {};
  TERM_SESSION = "s1";
  TERM_CURSOR = "e1:40";
  attachTermStream("s1", el("pv-term"));
  AGENT_VIEW = { session: "s2", events: [{ seq: 5 }] };
  agentFollow(AGENT_VIEW);
  opened.length = 0;
  document.hidden = true;
  document.listeners.visibilitychange.forEach(f => f());
  console.log("hidden", closed, TERM_STREAM, AGENT_STREAM, Boolean(TERM), Boolean(AGENT_VIEW));
  attachTermStream("s1", el("pv-term"));
  agentFollow(AGENT_VIEW);
  console.log("held", opened.length);
  document.hidden = false;
  document.listeners.visibilitychange.forEach(f => f());
  await settle();
  console.log("reopened", opened.join(" "));
})();
'
OUT=$(printf '%s' "$STREAMS_JS" | page_js - --search 'b/rocket/?x=1' 2>&1)
expect_bar "hidden 2 null null true true" "a hidden page closes its terminal and agent streams, keeping both views"
expect_bar "held 0" "and opens none while hidden"
expect_bar "reopened term?session=s1&from=e1%3A40 agent?session=s2&after=5" \
    "shown again, each stream resumes where it stopped"

section "only a page on screen with the App runner open reads the devices again"
# The app runner's timer and the page coming on screen both go through `refreshDevices`.
DEVICES_JS='
setInterval = () => 0;
fetchWithin = async () => ({ ok: false, status: 503 });
const asked = [];
fetch = async url => { asked.push(url); return { ok: false, status: 503 }; };
startSysbar();
const board = appruns => { STATE = { features: { appruns } }; };
const turn = hidden => { document.hidden = hidden; document.listeners.visibilitychange.forEach(f => f()); };
const devices = () => asked.splice(0).filter(u => u.endsWith("api/devices")).length;
const refreshed = () => { refreshDevices(); return devices(); };
board(true);
el("runner").hidden = false;
console.log("open", refreshed());
turn(true);
console.log("hidden", devices(), refreshed());
turn(false);
console.log("back", devices());
el("runner").hidden = true;
turn(true);
turn(false);
console.log("closed", devices(), refreshed());
el("runner").hidden = false;
board(false);
turn(false);
console.log("off", devices(), refreshed());
'
for search in "" "b/rocket/?x=1"; do
    where="on a board of its own"; [ -z "$search" ] || where="under a host"
    OUT=$(printf '%s' "$DEVICES_JS" | page_js - --search "$search" 2>&1)
    expect_bar "open 1" "$where, the open App runner reads its devices again"
    expect_bar "hidden 0 0" "$where, a hidden page asks for no devices"
    expect_bar "back 1" "$where, a page shown again with the App runner open asks once at once"
    expect_bar "closed 0 0" "$where, one with it closed asks for nothing"
    expect_bar "off 0 0" "$where, nor does a board without [appruns]"
done

section "under a host the lanes and the queue of a machine pool are set through the host"
HOST_LANES_JS='
setInterval = () => 0;
renderSettings = () => {};
openSettings = () => {};
poll = () => {};
const posts = [];
const answer = body => ({ ok: true, status: 200, json: async () => body });
fetchWithin = async (url, opts) => {
  if (opts && opts.method === "POST") {
    posts.push(`${url} ${opts.body}`);
    return answer({ ok: true, total: 3, agents: 3, message: "test: 3 of 4 lanes, 3 for agents" });
  }
  return answer({ boards: [] });
};
fetch = async (url, opts) => { posts.push(`${url} ${opts.body}`); return answer({ ok: true }); };
const waiter = { pid: 7, alive: true, arrival: 1, priority: "normal", format_version: 2, rank: 1, label: "suite" };
STATE = { settings: {}, panels: {}, features: {}, worktrees: [], capabilities: { queues: [] } };
HOST_MACHINE = {
  panels: {
    lanes: { name: "lanes", title: "test", present: true, ok: true, ts: 1, data: { dir: "/m/test", exists: true,
      total: 4, reserve: 0, waiters: [], slots: [{ n: 1, occupied: false }, { n: 2, occupied: false },
        { n: 3, occupied: false }, { n: 4, occupied: true, alive: true, pid: 9, since: 5, label: "cargo",
          worktree: "/src/acme/.claude/worktrees/feat-y" }] } },
    lanes_extra: { present: true, data: [{ title: "one", present: true, data: { dir: "/m/one", total: 1,
      slots: [{ n: 1, occupied: true, alive: true, pid: 5 }], waiters: [waiter] } }] } },
  lanes: {
    test: { dir: "/m/test", lanes: 4, max: 4, min: 2, agents: 4, others: [77] },
    one: { dir: "/m/one", lanes: 1, max: 1, min: 2, agents: 1, others: [] } } };
(async () => {
  const c = control({ dir: "/m/one" });
  console.log("control", JSON.stringify(c), waiterControls(waiter, c, c.pool).includes("data-host=\"1\""));
  await reprioritize(7, 1, "high", "normal", "one", true);
  console.log("moved", posts.pop());
  const rows = lanesRows().join("");
  console.log("rows", rows.includes("Build lanes: test"), rows.includes("Build lanes: one"),
    rows.includes("data-pool=\"lanes:test\""), rows.includes("applies now, in every repo"));
  console.log("others", rows.includes("Pid 77 also holds lanes here, so restart that board."));
  const p = lanePool("lanes:test");
  const running = lanesInTheWay(3, p);
  console.log("way", running.map(s => s.n).join(","), laneOrigin(running[0].worktree));
  await setLanes(p, 3);
  console.log("asked", SETTINGS_FOLD.pool, SETTINGS_FOLD.value, posts.length);
  SETTINGS_FOLD = null;
  await setLanes(p, 3, [4], true);
  console.log("set", posts.pop(), HOST_MACHINE.lanes.test.lanes);
  HOST_MACHINE = null;
  STATE.settings = { lanes: 6, lanes_max: 6, lanes_min: 2, lanes_agents: 4, lanes_host: true };
  console.log("kept", lanesRows().join("").includes("The host keeps these lanes for every repo"));
  clearTimeout(toastTimer);
})();
'
OUT=$(printf '%s' "$HOST_LANES_JS" | page_js - --search 'b/rocket/?x=1' 2>&1)
expect_lanes() {
    if printf '%s\n' "$OUT" | contains -xF -- "$1"; then pass "$2"; else fail "$2 (wanted '$1' in: $(printf '%s' "$OUT" | tr '\n' '|'))"; fi
}
expect_lanes 'control {"reprioritize":true,"reason":null,"pool":"one","host":true} true' \
    "a pool the host keeps gets queue controls on every repo's page, marked for the host"
expect_lanes 'moved /host/api/reprioritize {"pid":7,"arrival":1,"priority":"high","pool":"one"}' \
    "and a reorder goes to the host, naming the pool"
expect_lanes "rows true false true true" "Settings has a row per host pool that can hold lanes back, applying in every repo"
expect_lanes "others true" "a hold another live process keeps is named by its pid in one line"
expect_lanes "way 4 feat-y (acme)" "the builds in the way come from the host's panel, named with their repo"
expect_lanes "asked lanes:test 3 0" "lowering past a running build asks first, under that pool's row"
expect_lanes 'set /host/api/lanes {"pool":"test","lanes":3,"stop":[4]} 3' \
    "and applying posts to the host, drawing the new count at once"
expect_lanes "kept true" "a board's page whose pool the host keeps says to change it on the host's page"

section "under a host the accounts come from the host"
HOST_ACCOUNTS_JS='
setInterval = () => 0;
renderSettings = () => {};
toast = () => {};
poll = async () => {};
const calls = [];
const answer = body => ({ ok: true, status: 200, json: async () => body });
const panelOf = email => ({ name: "accounts", present: true, ok: true, ts: 1, data: { checking: false, providers: [
  { id: "claude", label: "Claude", in_use: "claude-a", switched_at: null, accounts: [
    { id: "claude-a", email, plan: "Max", state: "ok", usage: null, error: "", checked_at: 1 }] }] } });
const timers = [];
setTimeout = (fn, ms) => { timers.push(ms); return 0; };
const flowOf = url => ({ provider: "claude", account: null, step: "waiting", url, takes_code: true, error: "", email: "", signed: null });
fetchWithin = async url => {
  calls.push(`GET ${url}`);
  return answer({ accounts: panelOf("host@example.org"), sign_in: flowOf("https://host.example/sign-in") });
};
fetch = async (url, opts) => { calls.push(`POST ${url} ${opts.body}`); return answer({ ok: true, message: "m" }); };
STATE = { now: 1, settings: {}, panels: { accounts: panelOf("board@example.org") }, features: {}, worktrees: [], capabilities: { queues: [] },
  account_sign_in: flowOf("https://board.example/sign-in") };
const email = () => accountsPanel().data.providers[0].accounts[0].email;
(async () => {
  console.log("before", email());
  if (HOSTED) await readAccounts();
  console.log("read", email(), calls.filter(c => c.startsWith("GET")).join("|"));
  renderAccounts();
  console.log("chip", el("accounts").innerHTML.includes(email()));
  console.log("hover", accountHoverHTML("claude").includes(email()));
  const pane = accountsPane();
  console.log("fold", ["host", "board"].filter(who => pane.includes(`https://${who}.example/sign-in`)).join(" "),
    pane.includes(`id="acct-code"`), timers.includes(SIGN_IN_POLL_MS));
  calls.length = 0;
  await refreshAccounts();
  await accountPost({ op: "use", provider: "claude", account: "claude-a" });
  for (const op of ["add", "sign_in", "remove", "cancel"]) await accountPost({ op, provider: "claude", account: "claude-a" });
  await accountPost({ op: "code", code: "right" });
  console.log("posts", calls.join("|"));
  const toasts = [];
  toast = message => toasts.push(message);
  const settle = () => new Promise(resolve => require("timers").setImmediate(resolve));
  const asked = () => calls.filter(c => c.startsWith("POST")).length;
  const opened = async (age, checking, ok = true) => {
    const { data } = accountsPanel();
    data.checking = checking;
    data.providers[0].accounts[0].checked_at = age === null ? null : now() - age;
    const post = fetch;
    if (!ok) fetch = async () => { calls.push("POST failed"); throw new Error("down"); };
    calls.length = 0;
    toggleAccounts(true);
    await settle();
    const onOpen = asked();
    toggleAccounts(false);
    await settle();
    fetch = post;
    return `${onOpen}/${asked()}`;
  };
  console.log("opened", await opened(61, false), await opened(null, false), await opened(30, false),
    await opened(600, true), await opened(600, false, false), toasts.length);
})();
'
expect_accounts() {
    if printf '%s\n' "$OUT" | contains -xF -- "$1"; then pass "$2"; else fail "$2 (wanted '$1' in: $(printf '%s' "$OUT" | tr '\n' '|'))"; fi
}
OUT=$(printf '%s' "$HOST_ACCOUNTS_JS" | page_js - --search 'b/rocket/?x=1' 2>&1)
expect_accounts "read host@example.org GET /host/api/accounts" "under a host the page reads the accounts from the host"
expect_accounts "chip true" "and the chip draws the host's accounts, not the board's"
expect_accounts "hover true" "and so does the card a unit shows under the pointer"
expect_accounts "fold host true true" "the sign-in fold shows the sign-in the host runs, and reads it again soon while it waits"
H='POST /host/api/accounts'
expect_accounts "posts $H {\"op\":\"refresh\"}|GET /host/api/accounts|$H {\"op\":\"use\",\"provider\":\"claude\",\"account\":\"claude-a\"}|$H {\"op\":\"add\",\"provider\":\"claude\",\"account\":\"claude-a\"}|$H {\"op\":\"sign_in\",\"provider\":\"claude\",\"account\":\"claude-a\"}|$H {\"op\":\"remove\",\"provider\":\"claude\",\"account\":\"claude-a\"}|$H {\"op\":\"cancel\",\"provider\":\"claude\",\"account\":\"claude-a\"}|$H {\"op\":\"code\",\"code\":\"right\"}" \
    "every account action, a pasted code too, goes to the host, which does it for every board"
expect_accounts "opened 1/1 1/1 0/0 0/0 1/1 0" \
    "opening the accounts list checks limits over a minute old once, without a toast, unless a check runs"
OUT=$(printf '%s' "$HOST_ACCOUNTS_JS" | page_js - 2>&1)
expect_accounts "read board@example.org " "a board on its own reads its own accounts and never the host"
expect_accounts "fold board true false" "and draws the sign-in its own server runs"
B='POST /api/account'
expect_accounts "posts $B {\"op\":\"refresh\"}|$B {\"op\":\"use\",\"provider\":\"claude\",\"account\":\"claude-a\"}|$B {\"op\":\"add\",\"provider\":\"claude\",\"account\":\"claude-a\"}|$B {\"op\":\"sign_in\",\"provider\":\"claude\",\"account\":\"claude-a\"}|$B {\"op\":\"remove\",\"provider\":\"claude\",\"account\":\"claude-a\"}|$B {\"op\":\"cancel\",\"provider\":\"claude\",\"account\":\"claude-a\"}|$B {\"op\":\"code\",\"code\":\"right\"}" \
    "and asks its own server for everything"
expect_accounts "opened 1/1 1/1 0/0 0/0 1/1 0" "and opening the list checks old limits there too"

section "in the desktop app the shell opens each repo's window"
SHELL_JS='
setInterval = () => 0;
window.__pullmanPrepareRepo = true;
const calls = [];
window.__TAURI__ = { core: { invoke: async (cmd, args) => {
  calls.push(args ? `${cmd} ${JSON.stringify(args)}` : cmd);
  return cmd === "popped_repos" ? ["acme-web"] : cmd === "select_repo" ? 1 : null;
} } };
const listed = [{ name: "acme-web", running: true }, { name: "rocket", running: true }, { name: "sandbox", running: false }];
fetchWithin = async url => {
  if (url.endsWith("host/api/start")) listed[2].running = true;
  return { ok: true, json: async () => ({ boards: listed.map(b => ({ ...b })) }) };
};
const opened = [];
open = (...args) => { opened.push(args); return null; };
location = { href: "" };
const settle = () => new Promise(r => setTimeout(r, 0));
(async () => {
  startSysbar();
  await settle();
  console.log("away", /data-repo="acme-web"[^>]*>(?:(?!<\/button>).)*class="away"/.test(el("repo-segs").innerHTML),
    tabCardHTML(barOrder().find(b => b.name === "acme-web")).includes(">Bring its window forward</button>"));
  console.log("asked", calls.join(" | "));
  calls.length = 0;
  if (PINNED) {
    await openRepo("sandbox", "pr=3");
  } else {
    await openRepo("sandbox");
    console.log("went", JSON.stringify(location.href));
    console.log("started", calls.join(" | "));
    calls.length = 0;
    await openRepo("acme-web", "pr=7");
    popOut("rocket");
  }
  await settle();
  console.log("calls", calls.join(" | "));
  if (!PINNED) {
    calls.length = 0;
    listed[2].running = false;
    await readBoards();
    const pop = popOut("sandbox");
    await Promise.all([pop, openRepo("sandbox", "pr=5")]);
    await settle();
    console.log("popping", calls.filter(c => c !== "popped_repos").join(" | "));
    calls.length = 0;
    listed[2].running = false;
    await readBoards();
    const first = popOut("sandbox");
    popOut("sandbox");
    await first;
    await settle();
    console.log("again", calls.filter(c => c !== "popped_repos").join(" | "));
  }
  console.log("opened", opened.length, JSON.stringify(location.href));
})();
'
OUT=$(printf '%s' "$SHELL_JS" | page_js - --search 'b/rocket/?x=1' 2>&1)
expect_bar "asked popped_repos" "the bar asks the app which repos have windows of their own"
expect_bar "away true true" "and marks those on the tab and on its card's button, since the app's windows share no storage"
expect_bar 'went ""' "another repo never reloads the main window"
expect_bar 'started select_repo {"name":"sandbox"} | popped_repos | show_repo {"name":"sandbox","hash":"","selection":1}' \
    "it asks the app to show that repo's page, once a stopped one runs"
expect_bar 'calls select_repo {"name":"acme-web"} | pop_out {"name":"acme-web","hash":"pr=7","selection":1} | popped_repos | pop_out {"name":"rocket","hash":""} | popped_repos' \
    "a repo with a window, and the pop-out button, bring that window forward"
expect_bar 'popping select_repo {"cancel":"sandbox"} | select_repo | select_repo {"cancel":"sandbox"} | pop_out {"name":"sandbox","hash":"pr=5","keepPick":true}' \
    "a stopped repo being popped out opens only in its own window, though its tab is picked meanwhile"
expect_bar 'again select_repo {"cancel":"sandbox"} | select_repo {"cancel":"sandbox"} | pop_out {"name":"sandbox","hash":"","keepPick":true}' \
    "and popping it out again during the start cancels a pick made meanwhile in another window"
expect_bar 'opened 0 ""' "and the page never opens a window itself"
OUT=$(printf '%s' "$SHELL_JS" | page_js - --search 'b/rocket/?window=pinned' 2>&1)
expect_bar 'calls select_repo {"name":"sandbox"} | popped_repos | show_repo {"name":"sandbox","hash":"pr=3","selection":1}' \
    "a repo's own window asks the app to show another repo in the main window, once a stopped one runs"
expect_bar 'opened 0 ""' "without opening one itself"
grep -q '^const WINDOW_DRAG_BARS = "\.sysbar, ' "$PKG/web/js/terminal.js" &&
    grep -qF 'html.shell:not(.fullscreen) .deck.hosted { padding-top: 10px; }' "$PKG/web/board.css" &&
    pass "in the app the system bar is the title bar row, and drags the window" ||
    fail "the system bar does not take the title bar row in the app"
grep -q '^html\.shell:not(\.fullscreen) \.sysbar { padding-left: ' "$PKG/web/board.css" &&
    ! grep -qE '^html\.shell [^{]*\{[^}]*padding' "$PKG/web/board.css" &&
    grep -qF "classList.toggle('fullscreen', {full})" "$PKG/shell/tauri/src/main.rs" &&
    grep -qF '.on_page_load(|page, _| mark_fullscreen(page))' "$PKG/shell/tauri/src/main.rs" &&
    grep -A1 -F 'let WindowEvent::Resized(_) = event' "$PKG/shell/tauri/src/main.rs" |
        grep -qF 'for_each(mark_fullscreen)' &&
    pass "in fullscreen, which hides the window buttons, no page keeps room for them" ||
    fail "a fullscreen window still leaves room for the window buttons"
# A remote page may call only the commands the app declares and grants its origin.
ungranted=""
for cmd in $(grep -oE 'invoke\("[a-z_]+"' "$PKG/web/js/sysbar.js" | sed 's/invoke("//; s/"//' | sort -u); do
    grep -qF "\"$cmd\"" "$PKG/shell/tauri/build.rs" && grep -qF "\"allow-${cmd//_/-}\"" "$PKG/shell/tauri/src/host.rs" &&
        grep -qF "host::$cmd" "$PKG/shell/tauri/src/main.rs" || ungranted="$ungranted $cmd"
done
[ -z "$ungranted" ] && pass "every command the page calls is declared, granted to the host's origin and handled" ||
    fail "the page calls commands the app does not grant:$ungranted"

section "Needs you across one host's repos"
NEEDS_JS='
setInterval = () => 0;
location = { href: "" };
FIXTURE_STATE = makeFixture(false);
const own = { pulls: [], todos: [], project: { trunk: "main" }, features: {}, now: FIXTURE_STATE.now };
const wflow = WFLOW;
(async () => {
  await readBoards();
  const card = name => tabCardHTML(barOrder().find(b => b.name === name));
  console.log("waits", REPO_NEEDS.size, REPO_READS.size, card("shop").includes("<p>Its board has not answered yet.</p>"),
    card("shop").includes("Nothing is going on."));
  STATE = own;
  await readBoards();
  const rows = otherRepoNeeds();
  console.log("restored", STATE === own, WFLOW === wflow, FOLD_HOSTS.size);
  console.log("rows", rows.map(i => `${i.repo}:${i.need.kind}`).sort().join(" "));
  const html = rows.map(i => i.html).join("");
  console.log("labelled", html.includes("class=\"repo\""));
  console.log("views", [...html.matchAll(/data-other-view="([^"]+)"/g)].map(m => m[1]).sort().join(" "));
  console.log("asked", html.includes("Is an empty cursor the first page, or an error?"));
  console.log("aged", html.includes(">6m<"), html.includes(">41m<"));
  console.log("count", JSON.stringify(needCount("cursors")), JSON.stringify(needCount("sandbox")));
  const busy = card("shop");
  console.log("card", busy.includes("<b><span class=\"org\">oatandrye/</span><span class=\"nm\">shop</span></b>"),
    busy.indexOf("Questions to answer") > 0 && busy.indexOf("Questions to answer") < busy.indexOf("Working<span class=\"c\">1</span>"));
  const at = busy.slice(busy.indexOf("Working<span"));
  console.log("working", at.includes("data-other-repo=\"shop\" data-other-view=\"work=shop-work-aw2\""),
    at.includes("Send receipts from the new template"), at.includes("Checking the totals against three old receipts."), at.includes("aw1"));
  console.log("quiet", card("rocket-lumen").includes("<p>Nothing is going on."), card("rocket-lumen").includes("nygrp"));
  console.log("off", card("sandbox").includes("<p>Not running. Opening it starts its board.</p>"), card("sandbox").includes("nygrp"),
    card("sandbox").includes("<span class=\"org\">tinker/</span>"));
  console.log("column", needsColumn(rows).includes("data-other-repo=\"cursors\""));
  await showOnBar("cursors", false);
  console.log("hidden", otherRepoNeeds().map(i => i.repo).join(" "), el("repo-segs").innerHTML.includes("data-repo=\"cursors\""));
  await showOnBar("cursors", true);
  console.log("shown again", otherRepoNeeds().map(i => i.repo).sort().join(" "));
  openRepo("cursors", "pr=88");
  console.log("went", location.href);
  clearNavigation(false);
  const left = JSON.parse(sessionStorage.getItem("pullman-handoff"));
  console.log("left", left.repo, JSON.stringify(left.state) === JSON.stringify(REPO_READS.get("cursors").state),
    JSON.stringify(left.workflow) === JSON.stringify(REPO_READS.get("cursors").workflow));
  REPO_READS.get("cursors").workflow.workflow[88] = { converge_session: "running", converge: { running: true, cycle: 2, budget: 5 } };
  await readBoards();
  console.log("review", JSON.stringify(needCount("cursors")), card("cursors").includes("data-other-view=\"pr=88\""));
  console.log("script", !/ on[a-z]+=/.test(busy + card("cursors")));
})();
'
OUT=$(printf '%s' "$NEEDS_JS" | page_js - --search '?fixture=1&hosted=1&needs=all' 2>&1)
expect_bar "rows cursors:question shop:question" "another repo's asks are worked out by the same code as this repo's"
expect_bar "restored true true 0" "and this repo's own answers are back in place afterwards"
expect_bar "labelled false" "a row carries no repo tag, since its repo's section names it"
expect_bar "views pr=88 work=shop-work-aw1" "and opens that repo on the pull request or the task session that asks"
expect_bar "asked true" "with what it asks"
expect_bar "aged true true" "and how long it has waited, by this page's clock"
expect_bar "waits 0 3 true false" "another repo's asks wait for this page's own snapshot, whose clock their ages use, and its card never calls it quiet before"
expect_bar 'count {"n":1,"stopped":true,"working":0} {"n":0,"stopped":false,"working":0}' "the bar counts each repo's asks, and marks one that stopped a session"
expect_bar "card true true" "a tab's card names the repo, then lists its asks as Needs you does, then its sessions at work"
expect_bar "working true true true false" "a working session's row shows what it last said and opens its repo on that session, and one that asks is not listed as working"
expect_bar "quiet true false" "a repo where nothing goes on says so in one line"
expect_bar "off true false true" "and a stopped repo says opening it starts it, with the org the host read"
expect_bar 'review {"n":0,"stopped":false,"working":1} true' "a pull request whose converge runs counts as at work, and its row opens it"
expect_bar "script true" "and the card carries no inline handler"
expect_bar "column true" "the Needs you column draws them with this repo's"
expect_bar "hidden shop false" "a repo hidden from the bar leaves Needs you and the bar"
expect_bar "shown again cursors shop" "and comes back with its asks once shown again"
expect_bar "went /b/cursors/?needs=all#pr=88" "opening one shows its repo on that view"
expect_bar "left cursors true true" "and leaves that repo's last answers for its page"

section "the other repos are read one at a time, never stacked"
REPOS_JS='
setInterval = () => 0;
const settle = () => new Promise(r => setTimeout(r, 0));
const asked = [];
const waiting = [];
fetchWithin = url => {
  asked.push(url.replace(/^.*\/(b\/[^/]+|host)\/api\//, "$1:"));
  if (url.endsWith("host/api/boards")) return Promise.resolve({ ok: true, json: async () => ({ boards: [
    { name: "acme-web", running: true }, { name: "rocket", running: true }, { name: "sandbox", running: true }] }) });
  return new Promise(r => waiting.push(r));
};
const answer = async () => {
  waiting.shift()({ ok: true, status: 200, headers: { get: () => "\"t\"" }, json: async () => ({}) });
  await settle();
};
(async () => {
  const first = readBoards();
  await settle();
  console.log("first", asked.join(" "));
  asked.length = 0;
  await readBoards();
  console.log("over it", asked.join(" "));
  asked.length = 0;
  for (let i = 0; i < 4; i++) await answer();
  await first;
  console.log("in turn", asked.join(" "), REPOS_READING, waiting.length);
})();
'
OUT=$(printf '%s' "$REPOS_JS" | page_js - --search 'b/rocket/?x=1' 2>&1)
expect_bar "first host:boards b/acme-web:state" "a round reads the host's list, then one repo's state at a time"
expect_bar "over it host:boards" "a round while one still runs reads only the host's list, so reads never stack"
expect_bar "in turn b/acme-web:workflow b/sandbox:state b/sandbox:workflow false 0" \
    "the running round reads each repo in turn, then ends"

section "a slow board is asked for its state by one poll at a time"
POLL_JS='
setInterval = () => 0;
const settle = () => new Promise(r => setTimeout(r, 0));
const asked = [];
let answer = null;
fetchWithin = url => {
  if (!url.endsWith("api/state")) return Promise.resolve({ ok: false, status: 503 });
  asked.push(url);
  return new Promise(r => { answer = r; });
};
(async () => {
  const calls = [poll(), poll(), poll(), poll(), poll()];
  await settle();
  console.log("while slow", asked.length);
  answer({ ok: true, status: 304 });
  await settle();
  console.log("queued", asked.length);
  answer({ ok: true, status: 304 });
  await Promise.all(calls);
  console.log("settled", asked.length, POLL_RUNNING, POLL_QUEUED);
  poll();
  console.log("again", asked.length);
  console.log("alone", `[${stateQuery()}]`);
  HOST_MACHINE = { panels: { lanes: {}, pools: {} }, lanes: { test: {} } };
  HOST_ACCOUNTS = { present: true };
  console.log("hosted", stateQuery());
  HOST_MACHINE.lanes = {};
  console.log("own lanes", stateQuery());
})();
'
OUT=$(printf '%s' "$POLL_JS" | page_js - --search 'b/rocket/?x=1' 2>&1)
expect_bar "while slow 1" "five polls while the board is slow send one request"
expect_bar "queued 2" "and the calls meanwhile share one poll, sent once that request ends"
expect_bar "settled 2 null null" "every caller is answered, and nothing stays running or queued"
expect_bar "again 3" "and the next poll asks at once"
expect_bar "alone []" "a page with no readings from a host asks for news of every panel"
expect_bar "hosted ?ignore=lanes,pools,accounts" "under a host it leaves out the panels the host supplies"
expect_bar "own lanes ?ignore=pools,accounts" "but not the board's lanes while the host keeps no lane count"

section "a repo opened from another repo's page draws what that page had read"
HANDOFF_JS='
setInterval = () => 0;
const fx = makeFixture(false);
const entry = (repo, extra = {}) => JSON.stringify(Object.assign(
  { repo, at: 1000, state: fx, workflow: fx.workflow_api, tags: { state: "\"s1\"" } }, extra));
const take = raw => {
  if (raw !== null) sessionStorage.setItem("pullman-handoff", raw);
  return `${takeHandoff()}:${sessionStorage.getItem("pullman-handoff") === null}`;
};
(async () => {
  const bad = [null, "{", "[]", entry("acme-web"), entry("rocket", { workflow: null }), entry("rocket", { at: "x" })];
  console.log("refused", bad.map(take).join(" "), STATE === null);
  console.log("taken", take(entry("rocket")), STATE.pulls.length === fx.pulls.length, ETAG, FETCHED_AT,
    el("deck").hidden, JSON.stringify(WFLOW) === JSON.stringify(fx.workflow_api.workflow || {}));
  console.log("once", take(null));
  const asked = [];
  fetchWithin = async (url, init) => {
    asked.push(`${url} ${(init.headers || {})["If-None-Match"] || ""}`);
    return url.endsWith("api/state") ? { ok: true, status: 304 } : { ok: false, status: 503 };
  };
  const drawn = STATE;
  await poll();
  console.log("checked", asked.filter(a => a.includes("api/state")).join(), STATE === drawn, el("deck").hidden, CONNECTION.message);
  HOST_MACHINE = { panels: { pools: { present: true } }, lanes: {} };
  HOST_ACCOUNTS = { present: true };
  REPO_READS.set("rocket", { at: 1000, state: fx, workflow: fx.workflow_api, tags: { state: "\"s2\"" } });
  handOff("rocket");
  HOST_MACHINE = HOST_ACCOUNTS = null;
  asked.length = 0;
  fetchWithin = async (url, init) => {
    asked.push(`${url} ${(init.headers || {})["If-None-Match"] || ""}`);
    return { ok: true, status: 304 };
  };
  console.log("carried", takeHandoff(), machinePanel("pools").present);
  await poll();
  console.log("same query", asked.filter(a => a.includes("api/state")).join());
})();
'
OUT=$(printf '%s' "$HANDOFF_JS" | page_js - --search 'b/rocket/?x=1' 2>&1)
expect_bar "refused false:true false:true false:true false:true false:true false:true true" \
    "a missing, unreadable or incomplete entry, or one for another repo, is dropped and draws nothing"
expect_bar 'taken true:true true "s1" 1000 false true' \
    "the repo's own entry draws its state and workflow, with the ages from when they were read"
expect_bar "once false:true" "and is used once"
expect_bar 'checked /b/rocket/api/state "s1" true false up to date' \
    "the first poll checks it by its tag, and a 304 leaves the board drawn"
expect_bar "carried true true" "the host's readings come along"
expect_bar 'same query /b/rocket/api/state?ignore=pools,accounts "s2"' "so the first poll asks the way the tag was read"
OUT=$(printf '%s' "${NEEDS_JS/hosted=1/}" | page_js - --search '?fixture=1&hosted=1&window=pinned' 2>&1)
printf '%s\n' "$OUT" | contains -xF "rows " \
    && pass "a window of one repo keeps the other repos' asks out of its column" \
    || fail "a pinned window drew another repo's asks: $OUT"

section "Needs you: a converge question no session asks is asked again"
REASK_JS='
setInterval = () => 0;
FIXTURE_STATE = makeFixture(false);
STATE = FIXTURE_STATE;
WFLOW = STATE.workflow_api.workflow;
const opened = [], asked = [];
const tick = () => new Promise(done => setTimeout(done, 0));
globalThis.Element = class {};
// A row as the click sees it: its data attributes, matched by a selector made only of them.
const rowAt = html => {
  const data = Object.fromEntries([...html.matchAll(/data-([a-z-]+)="([^"]*)"/g)]
    .map(([, k, v]) => [k.replace(/-([a-z])/g, (_, c) => c.toUpperCase()), v]));
  const has = a => a.slice(6, -1).replace(/-([a-z])/g, (_, c) => c.toUpperCase()) in data;
  const row = { dataset: data, closest: sel => (sel === "button" || /^(\[data-[a-z-]+\])+$/.test(sel) && sel.match(/\[[^\]]+\]/g).every(has) ? row : null) };
  return row;
};
const click = async html => { (document.listeners.click || []).forEach(fn => fn({ target: rowAt(html), composedPath: () => [], stopPropagation() {} })); await tick(); await tick(); };
(async () => {
  const pr = prByNumber(405);
  mountTerminal = name => opened.push(name);
  renderPRView = () => {};
  fetch = async () => ({ ok: true, json: async () => ({ sessions: [
    { kind: "main", name: "rocket-pr-405", touched: 9 }, { kind: "converge", name: "rocket-pr-405-converge", touched: 1 }] }) });
  await openPRView("405");
  await openPRView("405", "main");
  console.log("attached", opened.join(" "));
  let opens = true;
  askAgain = async (api, n) => { asked.push(`${api} ${n}`); return opens; };
  openPRView = (n, kind) => opened.push(`view ${n} ${kind}`);
  openRepo = (name, view) => opened.push(`repo ${name} ${view}`);
  opened.length = 0;
  const html = needRow({ pr, need: prNeed(pr) });
  console.log("resting", prNeed(pr).reask, /data-need-session="converge" data-reask="405"/.test(html));
  await click(html);
  console.log("clicked", asked.join(), "|", opened.join());
  opens = false;
  opened.length = 0;
  await click(html);
  console.log("refused", opened.length);
  opens = true;
  WFLOW[405].choosing = { session: "converge", kind: "question", at: 5, text: "Keep the old URL?" };
  console.log("asking", prNeed(pr).reask, needRow({ pr, need: prNeed(pr) }).includes("data-reask"));
  asked.length = opened.length = 0;
  await click(needRow({ pr, need: prNeed(pr) }));
  console.log("opened", asked.length, opened.join());
  delete WFLOW[405].choosing;
  WFLOW[405].converge_session = "running";
  console.log("answered", JSON.stringify(prNeed(pr)));
  await readBoards();
  const other = otherRepoNeeds().find(i => i.repo === "cursors");
  console.log("other", /data-other-repo="cursors" data-other-view="pr=88" data-reask="88"/.test(other.html));
  asked.length = opened.length = 0;
  startSysbar();
  el("b-needs").listeners.click.forEach(fn => fn({ target: rowAt(other.html) }));
  console.log("bubbled", opened.length);
  await click(other.html);
  console.log("elsewhere", asked.join(), "|", opened.join());
  opens = false;
  opened.length = 0;
  await click(other.html);
  console.log("elsewhere refused", opened.length);
  // The same row in the card under the repo tab, pressed through the card.
  const inCard = async () => {
    TAB_CARD.name = "cursors";
    el("tabcard").hidden = false;
    opened.length = 0;
    el("tabcard").listeners.click.forEach(fn => fn({ target: rowAt(other.html) }));
    await click(other.html);
    return `${el("tabcard").hidden ? "shut" : "open"} ${opened.join() || "-"}`;
  };
  console.log("card refused", await inCard());
  opens = true;
  console.log("card asked", await inCard());
  // A board that takes its time to answer.
  const cover = () => (el("switching").hidden ? "bare" : "covered");
  const slow = async (meanwhile, answer = true) => {
    let reply;
    askAgain = (api, n) => { asked.push(n); return new Promise(done => { reply = done; }); };
    asked.length = opened.length = 0;
    await click(other.html);
    const before = cover();
    await new Promise(done => setTimeout(done, 200));
    const during = cover();
    await meanwhile();
    reply(answer);
    await tick(); await tick();
    return `${before} ${during} ${cover()} ${asked.length} ${opened.join() || "-"}`;
  };
  console.log("slow asked", await slow(() => {}));
  console.log("slow refused", await slow(() => {}, false));
  console.log("slow twice", await slow(() => click(other.html)));
  console.log("slow left", await slow(() => cancelRepoSwitch(true)));
  console.log("slow closed", await slow(() => closePeek("cursors")));
  console.log("slow spared", await slow(() => closePeek("rocket-docs")));
  console.log("slow moved", await slow(() => { location.hash = "#pr=7"; }));
})();
'
OUT=$(printf '%s' "$REASK_JS" | page_js - --search '?fixture=1&hosted=1&needs=all' 2>&1)
expect_bar "attached rocket-pr-405-converge rocket-pr-405" "a pull request opened with no session named attaches the one its Needs you row asks from, and a named one wins"
expect_bar "resting true true" "a converge question whose session is not asking marks its row to be asked again"
expect_bar "clicked /api/ 405 | view 405 converge" "its click has the session asked again, then opens the pull request on it"
expect_bar "refused 0" "a refusal that a second press overrides stays on the row"
expect_bar "asking false false" "a session that asks leaves the row unmarked"
expect_bar "opened 0 view 405 converge" "and its click only opens the question"
expect_bar "answered null" "a session working after its question closed takes the row away until the run stops again"
expect_bar "other true" "another repo's converge question is marked the same way"
expect_bar "bubbled 0" "and does not leave for that repo before it was asked"
expect_bar "elsewhere /b/cursors/api/ 88 | repo cursors pr=88" "it is asked again through the host on that repo's board, which then opens"
expect_bar "elsewhere refused 0" "a refusal there keeps the reader on the row to press again"
expect_bar "card refused open -" "and keeps the card under its tab open, so the row is still there"
expect_bar "card asked shut repo cursors pr=88" "which closes once the repo opens"
expect_bar "slow asked bare covered bare 1 repo cursors pr=88" "the loader covers a slow answer, then the repo opens"
expect_bar "slow refused bare covered bare 1 -" "a slow refusal uncovers the row again"
expect_bar "slow twice bare covered bare 1 repo cursors pr=88" "a second press while it waits asks nothing twice"
expect_bar "slow left bare covered bare 1 -" "a reader who picked a tab meanwhile stays there"
expect_bar "slow closed bare covered bare 1 -" "nor does the repo open once its tab was closed"
expect_bar "slow spared bare covered bare 1 repo cursors pr=88" "which closing another repo's tab leaves alone"
expect_bar "slow moved bare covered bare 1 -" "and so does one who opened another view"

ASK_JS='
const posted = [], toasts = [];
poll = async () => {};
toast = (msg, undo, bad) => toasts.push((bad ? "bad " : "") + msg);
const replies = [{ ok: true, status: 200, json: async () => ({ ok: true }) },
  { ok: false, status: 409, json: async () => ({ error: "#5 is working" }) }, Promise.reject(new Error("gone"))];
fetch = async (url, opts) => { posted.push(`${url} ${opts.method} ${opts.body}`); return replies.shift(); };
(async () => {
  const opens = [];
  for (let i = 0; i < 3; i++) opens.push(await askAgain("/b/x/api/", "5"));
  console.log("posted", posted[0]);
  console.log("toasts", toasts.join(" | "));
  const busy = { ok: false, status: 409, json: async () => ({ error: "busy. Press again", retry: true }) };
  const done = { ok: true, status: 200, json: async () => ({ ok: true }) };
  posted.length = 0;
  replies.push(busy, done, busy, busy, done);
  let clock = performance.now();
  performance.now = () => clock;
  opens.push(await askAgain("/b/x/api/", "5"));
  console.log("opens", opens.join(" "));
  await askAgain("/b/x/api/", "6");
  await askAgain("/b/x/api/", "5");
  clock += VIEW_SWITCH_FORCE_MS;
  await askAgain("/b/x/api/", "5");
  await askAgain("/b/x/api/", "5");
  delete performance.now;
  console.log("forced", posted.map(p => JSON.parse(p.split(" ").pop())).map(b => `${b.pr}:${b.force}`).join(" "));
})();
'
OUT=$(printf '%s' "$ASK_JS" | page_js - 2>&1)
expect_bar 'posted /b/x/api/pr/ask-again POST {"pr":"5","force":false}' "asking again posts the pull request to that board"
expect_bar "opens true true true false" "only a refusal that a second press overrides keeps the row from opening"
expect_bar "toasts bad #5 is working | bad the question could not be asked again: Error: gone" "a refusal or a failure says why, and a success says nothing"
expect_bar "forced 5:false 6:false 5:true 5:false 5:true" "a press soon after a refusal that may be overridden forces it, for that pull request only, and a later one asks again"

section "Needs you lists this repo or every repo, a section per repo"
SCOPE_JS='
setInterval = () => 0;
FIXTURE_STATE = makeFixture(false);
// As the markup has it.
el("needs-scope").hidden = true;
const scope = () => [...el("needs-scope").innerHTML.matchAll(/data-needs-scope="(\w+)"[^>]*aria-checked="(\w+)"/g)]
  .map(m => `${m[1]}=${m[2]}`).join(" ");
const sections = () => [...el("b-needs").innerHTML.matchAll(/<section class="nyrepo"><h4><span class="dot" ?([^>]*)><\/span>([^<]+)(?:<span class="here">this repo<\/span>)?<span class="c">(\d+)/g)]
  .map(m => `${m[2]}:${m[3]}${/data-palette="(\w+)"/.test(m[1]) ? `:${RegExp.$1}` : ""}`).join(" ");
(async () => {
  await poll();
  await new Promise(r => setTimeout(r, 0));
  startSysbar();
  if (HOSTED) await readBoards();
  renderMergeQueue();
  console.log("switch", !el("needs-scope").hidden, scope());
  if (!HOSTED) return;
  setNeedsScope("all");
  console.log("noted", location.search);
  console.log("sections", sections());
  drawQueueWait("", otherRepoNeeds());
  console.log("waiting", sections());
  renderMergeQueue();
  console.log("own", (el("b-needs").innerHTML.match(/this repo/g) || []).length);
  console.log("accent", /<span class="dot" data-palette="nord" style="--accent: #(b99af0|7a4cc2)">/.test(el("b-needs").innerHTML));
  console.log("opens", el("b-needs").innerHTML.includes("data-other-repo=\"cursors\" data-other-view=\"pr=88\""));
  setNeedsScope("this");
  console.log("this", scope(), sections() || "-", el("b-needs").innerHTML.includes("data-other-repo"), location.search);
  console.log("bar", /data-repo="cursors"[^>]*>(?:(?!<\/button>).)*<span class="c warn">1</.test(el("repo-segs").innerHTML));
  const main = { document: { getElementById: () => null }, location: { search: "?needs=all" }, focus() {} };
  window.opener = main;
  location = { href: "" };
  openRepo("cursors", "pr=88");
  console.log("own pick", location.href || main.location.href);
  NEEDS_SCOPE = "all";
  main.location = { search: "" };
  openRepo("cursors", "pr=88");
  console.log("all picked", location.href || main.location.href);
  clearNavigation(false);
  const told = [];
  main.openViewForHash = hash => told.push(hash);
  // An older main page: its own switch is dropped, and it is never handed the pick.
  main.openRepo = () => told.push("handed");
  main.cancelRepoSwitch = () => told.push("dropped");
  main.location = { pathname: repoUrl("cursors"), search: "" };
  openRepo("cursors", "pr=89");
  console.log("told", told.join(), location.href || main.location.href || "-");
  main.cancelBrowserPick = () => {};
  main.openRepo = (name, hash) => console.log("current page", name, hash, told.length);
  openRepo("cursors", "pr=90");
  // The timeout of the wait would otherwise hold this run open.
  clearNavigation(false);
})();
'
OUT=$(printf '%s' "$SCOPE_JS" | page_js - --search '?fixture=1&hosted=1' 2>&1)
expect_bar "switch true this=true all=false" "under a host Needs you has a switch, on this repo by default"
expect_bar "noted ?fixture=1&hosted=1&needs=all" "every repo, once picked, is noted in the page's address, which a reload keeps"
expect_bar "sections mintkite/rocket:6 cursors:1:nord shop:1:umber" \
    "every repo's asks sit in a section per repo, this one first, then the longest waiting, each dot in its repo's palette"
expect_bar "waiting cursors:1:nord shop:1:umber" "and so they do while GitHub has not answered yet"
expect_bar "own 1" "and this repo's section says so"
expect_bar "accent true" "a repo's own accent paints its dot"
expect_bar "opens true" "a row still opens its repo on the view that asks"
expect_bar "this this=true all=false - false ?fixture=1&hosted=1" "only this repo lists its own asks without sections, and leaves the address"
expect_bar "bar true" "while the bar still counts the other repos"
expect_bar "own pick /b/cursors/#pr=88" "another repo opens on its own asks"
expect_bar "all picked /b/cursors/?needs=all#pr=88" "or on every repo's, once that is picked"
OUT=$(printf '%s' "$SCOPE_JS" | page_js - --search '?fixture=1&hosted=1&needs=all' 2>&1)
expect_bar "switch true this=false all=true" "and its page starts on the pick its address carries"
OUT=$(printf '%s' "$SCOPE_JS" | page_js - --search '?fixture=1&hosted=1&window=pinned' 2>&1)
expect_bar "switch true this=true all=false" "a window of one repo starts on its own"
expect_bar "own pick /b/cursors/?needs=all#pr=88" "a repo it shows in the main window keeps that window's pick"
expect_bar "all picked /b/cursors/#pr=88" "and never takes its own"
expect_bar "told dropped,pr=89 -" "a repo the main window already shows is told the view, since only its hash would change"
expect_bar "current page cursors pr=90 2" "while a current page takes the pick itself"
OUT=$(printf '%s' "${SCOPE_JS/hosted=1/}" | page_js - --search '?fixture=1' 2>&1)
expect_bar "switch false " "a board on its own has no switch"

section "a repo being added has a tab that says how far it got"
ADDING_JS='
setInterval = () => 0;
FIXTURE_STATE = makeFixture(false);
FIXTURE_STATE.panels.github.data = { loading: true };
// Another repo still lists an old failure, which must never count over the later tries.
FIXTURE_STATE.host_repos.shop.state.adding = [{ repo: "acme/probe", path: "~/GIT/probe", step: "failed", new: true, error: "an old failure", name: "", at: 1 }];
const adds = (step, error = "") => { FIXTURE_STATE.adding = [{ repo: "acme/probe", path: "~/GIT/probe", step, new: true, error, name: "", at: 2 }]; };
const shown = () => (el("repo-segs").innerHTML.match(/class="seg adding[^"]*".*?acme\/<.*?class="sw">([^<]*)/) || [])[1] || "-";
const said = [];
toast = (text, undo, bad, label) => said.push(`${text} [${label}]`);
(async () => {
  startSysbar();
  for (const [step, error] of [["cloning"], ["starting"], ["failed", "no such repo"], ["cloning"], ["ready"]]) {
    adds(step, error);
    await poll();
    await new Promise(r => setTimeout(r, 0));
    console.log(step, shown());
  }
  await poll();
  console.log("said", said.join(" | "));
})();
'
OUT=$(printf '%s' "$ADDING_JS" | page_js - --search '?fixture=1&hosted=1' 2>&1)
expect_bar "cloning checking out…" "its checkout shows on the bar, even before GitHub has answered with the pull requests"
expect_bar "starting starting…" "and so does the start of its board"
expect_bar "failed not added" "one that failed keeps its tab"
expect_bar "ready -" "and the tab is gone once it is there"
expect_bar "said acme/probe could not be added: no such repo [Try again] | acme/probe is ready [Open]" "a toast says once how each try ended"

OUT=$(page_js - --search 'b/rocket/' 2>&1 <<'JS'
{
  const segs = el("repo-segs"), told = [];
  const tab = (name, dataset) => Object.assign(document.createElement("span"), { dataset, focus: () => told.push(name) });
  const tabs = () => [tab("open", {}), tab("web", { repo: "web" }), tab("gone", { addAgain: "acme/gone" })];
  segs.contains = node => segs.children.includes(node);
  // The redraw leaves the same tabs as new elements.
  Object.defineProperty(segs, "innerHTML", { configurable: true, set() { this.replaceChildren(...tabs()); } });
  for (const at of [0, 1, 2]) {
    segs.replaceChildren(...tabs());
    document.activeElement = segs.children[at];
    writeTabs("<span></span>");
  }
  console.log("focus", told.join(" "));
}
JS
)
expect_bar "focus open web gone" "a redraw keeps the focus on the tab that had it, also on one that failed"

section "the dialog that adds a repo"
OUT=$(page_js - --search 'b/rocket/' 2>&1 <<'JS'
(async () => {
  setInterval = () => 0;
  poll = async () => {};
  HOST_BOARDS = [{ name: "rocket", running: true, repo: "acme/rocket" }];
  const row = (repo, at = []) => ({ repo, private: false, pushed_at: null, here: false, sessions: 0, at });
  const listed = [row("acme/handbook", ["~/GIT/handbook"]), row("acme/probe"), row("acme/rocket")];
  let offer = { github: { state: "ok", login: "dev" }, looked: true, base: "~/GIT", setups: [], repos: { state: "ready", list: listed }, added: ["acme/rocket"], reading: false };
  // What the board answers for each folder asked about.
  const places = {
    "acme/probe ~/GIT/probe": { ok: true, path: "~/GIT/probe/probe", new: true, settings: "", seen: "s1" },
    "acme/probe ~/code/probe": { ok: true, path: "~/code/probe", new: false, settings: "", seen: "s1" },
    "acme/probe ~/GIT": { ok: true, path: "~/GIT/probe", new: true, settings: "a\u202e\u0000b\r\nrun = \"make <b>\"\n", seen: "s2" },
    "acme/gone ~/code/gone": { ok: true, path: "~/code/gone", new: true, settings: "", seen: "s1" },
    "acme/probe ~/GIT/handbook": { ok: false, error: "~/GIT/handbook is a checkout of something else" },
    " ~/GIT/handbook/docs": { ok: true, repo: "acme/handbook", path: "~/GIT/handbook", new: false, settings: "", seen: "s3" },
  };
  let sent = "", asks = [];
  fetch = async (url, { body } = {}) => {
    if (!body) return { ok: true, status: 200, json: async () => offer };
    const { op, repo = "", path } = JSON.parse(body);
    sent = `${url} ${body}`;
    asks.push(`${url.split("/")[2]} ${op} ${repo}`);
    if (op === "refresh") offer = { ...offer, reading: true };
    const answer = op === "place" ? places[`${repo} ${path}`] : { ok: true };
    return { ok: answer.ok, status: answer.ok ? 200 : 409, json: async () => answer };
  };
  // The waits of the dialog run when the check says so.
  let due = {};
  const wait = setTimeout;
  setTimeout = (fn, ms) => ([OFFER_POLL_MS, PLACE_DELAY_MS].includes(ms) ? void (due[ms] = fn) : wait(fn, ms));
  const tick = () => new Promise(r => wait(r, 0));
  const field = el("addrepo-path"), says = el("addrepo-says");
  const where = () => [field.value, says.textContent, says.className].join(" | ");
  const type = text => { field.value = text; field.dispatchEvent({ type: "input" }); };

  openAddRepo();
  await tick();
  console.log("links", ["https://github.com/acme/probe/pulls", "git@github.com:acme/probe.git", "ssh://git@github.com/acme/probe.git"].map(link => {
    el("addrepo-find").value = link;
    return typedRepo().repo;
  }).join(" "));
  el("addrepo-find").value = "";
  console.log("groups", el("addrepo-list").innerHTML.replace(/<[^>]*>/g, " ").replace(/\s+/g, " ").trim());
  pickRepo("acme/probe");
  const off = () => el("addrepo-go").disabled;
  const early = off();
  await tick();
  console.log("picked", where());
  console.log("no settings", early, off(), el("addrepo-brings").hidden, el("addrepo-go").textContent);
  type("~/GIT");
  console.log("typing", where(), off());
  await due[PLACE_DELAY_MS]();
  console.log("typed", where());
  console.log("brings", el("addrepo-brings").hidden, el("addrepo-go").textContent, el("addrepo-warns").textContent, JSON.stringify(el("addrepo-settings").textContent));
  type("~/GIT/handbook");
  await due[PLACE_DELAY_MS]();
  await readOffer();
  console.log("refused", where());
  await pickFolder("~/GIT/handbook/docs");
  console.log("folder", where());
  el("addrepo-bar").checked = false;
  await addPicked();
  console.log("added", sent, el("addrepo").hidden);

  // Before the board has looked through this computer.
  const looked = offer;
  offer = { ...offer, looked: false, reading: true };
  openAddRepo();
  await tick();
  console.log("not looked", el("addrepo-list").innerHTML.replace(/<[^>]*>/g, " ").replace(/\s+/g, " ").trim());
  offer = looked;

  // A try that failed after its checkout was made.
  let retry;
  toast = (_text, act) => { retry = act; };
  for (const step of ["cloning", "failed"]) {
    STATE = { adding: [{ repo: "acme/probe", path: "~/code/probe", step, new: true, on_bar: false, error: "offline", at: 1 }] };
    noteAdding();
  }
  retry();
  await tick();
  console.log("retry", el("addrepo-find").value, where(), el("addrepo-bar").checked);

  REPO_READS.set("shop", { state: {}, workflow: {}, tags: {} });
  readBoards = async () => {};
  REPO_READS.get("shop").state = { adding: [{ repo: "acme/gone", path: "~/code/gone", step: "failed", new: true, on_bar: false, error: "no <b>", name: "", at: 2 }] };
  const failed = addingTabs();
  console.log("not added", failed.includes("title=\"acme/gone could not be added: no &lt;b&gt;\""), failed.includes("data-add-dismiss=\"acme/gone\""));
  startSysbar();
  const press = name => (el("repo-segs").listeners.click || []).forEach(fn => fn({ target: { closest: sel => sel === `[data-${name}]` || sel === "[data-add-again]" ? { dataset: { addAgain: "acme/gone", addDismiss: "acme/gone" } } : null } }));
  press("add-again");
  console.log("again", el("addrepo").hidden, field.value, el("addrepo-bar").checked);
  closeAddRepo();
  const errors = [];
  toast = (text, _act, bad) => { if (bad) errors.push(text); };
  asks = [];
  STATE = { adding: [] };
  press("add-dismiss");
  press("add-dismiss");
  await tick();
  console.log("dismissed", sent, asks.length, addingTabs() || "no tab", errors.join(", ") || "no error");

  // The same repo failed on two boards.
  const failedAt = at => ({ repo: "acme/gone", path: "~/code/gone", step: "failed", new: true, error: "offline", name: "", at });
  const failTwice = () => {
    STATE = { adding: [failedAt(1)] };
    REPO_READS.get("shop").state = { adding: [failedAt(2)] };
    asks = [];
  };
  failTwice();
  press("add-dismiss");
  await tick();
  console.log("dismissed both", asks.join(", "), STATE.adding.length);
  failTwice();
  openAddRepo(failedAdd("acme/gone"));
  await tick();
  STATE = { adding: [] };
  asks = [];
  await addPicked();
  console.log("tried again", asks.join(", "), addingTabs() || "no tab");

  offer = { ...offer, github: { state: "error", error: "offline" } };
  due = {};
  openAddRepo();
  await tick();
  console.log("problem", el("addrepo-why").textContent, Boolean(due[OFFER_POLL_MS]));
  refreshOffer();
  await tick();
  console.log("again", el("addrepo-problem").hidden, Boolean(due[OFFER_POLL_MS]));
  offer = { ...offer, reading: false, github: { state: "ok", login: "dev" } };
  const next = due[OFFER_POLL_MS];
  due = {};
  await next();
  console.log("settled", Boolean(due[OFFER_POLL_MS]));

  // An old list that the board reads again.
  const list = () => ["acme/handbook", "acme/fresh", "Reading your repos"].filter(text => el("addrepo-list").innerHTML.includes(text)).join(", ");
  offer = { ...offer, reading: true };
  openAddRepo();
  await tick();
  console.log("stale", list(), Boolean(due[OFFER_POLL_MS]));
  offer = { ...offer, reading: false, repos: { state: "ready", list: [...listed, row("acme/fresh")] } };
  const last = due[OFFER_POLL_MS];
  due = {};
  await last();
  console.log("renewed", list(), Boolean(due[OFFER_POLL_MS]));

  // A fork whose config names the repo it was forked from. Both count as added.
  const busy = () => addingTabs().includes("starting…");
  STATE = { adding: [{ repo: "sam/fork", path: "~/GIT/fork", step: "starting", name: "forked", at: 3 }] };
  const before = busy();
  HOST_BOARDS.push({ name: "forked", running: true, repo: "acme/forked" });
  console.log("fork tab", before, busy());
  STATE = { adding: [] };
  const inPullman = text => { el("addrepo-find").value = text; drawAddRepo(); return el("addrepo-list").innerHTML.replace(/<[^>]*>/g, " ").replace(/\s+/g, " ").trim(); };
  offer = { ...offer, added: ["sam/fork", "acme/forked"], repos: { state: "ready", list: [row("sam/fork")] } };
  openAddRepo();
  await tick();
  console.log("fork", inPullman("sam/fork"));
  offer = { ...offer, repos: { state: "ready", list: [row("sam/fork", ["~/spare/fork"])] } };
  await readOffer();
  console.log("second", inPullman("sam/fork"));

  // Enter, with another repo on this computer whose name contains the typed one.
  offer = { ...offer, added: [], repos: { state: "ready", list: [row("acme/web-old", ["~/GIT/web-old"])] } };
  openAddRepo();
  await tick();
  const find = el("addrepo-find");
  el("addrepo-list").querySelectorAll = () => [...el("addrepo-list").innerHTML.matchAll(/data-add-pick="(.*?)"/g)]
    .map(([, repo]) => ({ dataset: { addPick: repo }, click: () => pickRepo(repo) }));
  const enter = text => {
    find.value = text;
    find.dispatchEvent({ type: "input" });
    find.dispatchEvent({ type: "keydown", key: "Enter", preventDefault() {} });
    return ADD_PICK ? ADD_PICK.repo : "none";
  };
  const picks = [enter("web"), enter("acme/web")];
  ADD_OFFER.added = ["acme/web"];
  console.log("enter", ...picks, enter("acme/web"));
})();
JS
)
expect_bar "links acme/probe acme/probe acme/probe" "a web address and both kinds of SSH clone link name their repo"
expect_bar "groups On this computer acme/ handbook ~/GIT/handbook On GitHub acme/ probe" "it lists the repos on this computer, then the others, without those in Pullman"
expect_bar "picked ~/GIT/probe/probe | Gets checked out to | " "a picked repo shows the folder the board would really use"
expect_bar "typing ~/GIT | Gets checked out to |  true" "a changed folder drops the last answer, and cannot be added until the next one"
expect_bar "typed ~/GIT | Gets checked out to ~/GIT/probe | lands" "and gets its own, beside what was typed"
expect_bar "no settings true false true Add repo" "nothing can be added before the board has said which settings the repo brings"
expect_bar 'brings false Agree and add acme/probe brings its own settings in .pullman.toml, 2 lines. They can run commands as you and change how its sessions start, some of them without a click. "a\\u{202e}\\u{0}b\nrun = \"make <b>\"\n"' \
    "the text of a config it brings is shown to agree to, with every invisible character spelled out"
expect_bar "refused ~/GIT/handbook | ~/GIT/handbook is a checkout of something else | bad" "a refused folder says why, also once the list is drawn again"
expect_bar "folder ~/GIT/handbook | Already here, and stays as it is | " "a pasted folder picks the repo checked out there"
expect_bar 'added /b/rocket/api/repos {"op":"add","repo":"acme/handbook","path":"~/GIT/handbook","seen":"s3","on_bar":false} true' "Add sends the pick and closes the dialog"
expect_bar "not looked Reading your repos" "no repo can be picked before the board looked through this computer"
expect_bar "retry acme/probe ~/code/probe | Already here, and stays as it is |  false" "Try again keeps the folder and the tab choice of the try that failed"
expect_bar "not added true true" "the tab of a failed repo has the reason and a way to dismiss it"
expect_bar "again false ~/code/gone false" "a click on it opens the dialog with the same choices"
expect_bar 'dismissed /b/shop/api/repos {"op":"drop","repo":"acme/gone"} 1 no tab no error' "and dismissing it tells the board that lists it, once however often it is pressed"
expect_bar "dismissed both rocket drop acme/gone, shop drop acme/gone 0" "also the older failure of another board, which would come back otherwise"
expect_bar "tried again shop drop acme/gone, rocket add acme/gone no tab" "and a new try takes the failure of another board away"
expect_bar "problem GitHub's repos could not be listed: offline false" "a failed list says why"
expect_bar "again true true" "and Try again takes that away and waits for the new one"
expect_bar "settled false" "until it is there"
expect_bar "stale acme/handbook, Reading your repos true" "an old list stays while it is read again"
expect_bar "renewed acme/handbook, acme/fresh false" "and the new one takes its place"
expect_bar "fork tab true false" "a fork whose board is named after another repo has one tab while it starts"
expect_bar "fork sam/fork is in Pullman already." "and is not offered again"
expect_bar "second On this computer sam/ fork ~/spare/fork" "unless it has another checkout without a board"
expect_bar "enter acme/web-old acme/web none" "Enter picks the first match of a word, and of a full name only that repo"

section "the New task dialog writes to any running repo, in that repo's colours"
COMPOSE_JS='
setInterval = () => 0;
FIXTURE_STATE = makeFixture(false);
STATE = FIXTURE_STATE;
const posted = [];
fetch = async (url, opts) => { posted.push(`${url} ${opts.body}`); return { ok: true, json: async () => ({ ok: true, message: "Saved", session: "s1" }) }; };
poll = async () => {};
const card = el("compose-card");
const tabs = () => el("compose-repos").hidden ? "hidden"
  : [...el("compose-repos").innerHTML.matchAll(/data-id="([^"]+)" aria-selected="(\w+)"/g)].map(m => m[2] === "true" ? `[${m[1]}]` : m[1]).join(" ");
const look = () => `${card.getAttribute("data-palette") || "own"} ${/--accent/.test(card.getAttribute("style") || "")} ${el("todo-cmd-name").textContent}`;
const cats = () => (el("todo-category").innerHTML.match(/<option value="[^"]*"[^>]*>[^<]*/g) || []).map(o => o.replace(/.*>/, "")).join(",");
(async () => {
  startSysbar();
  if (HOSTED) await readBoards();
  await todoAction("open");
  console.log("tabs", tabs(), look());
  console.log("reserved", [...el("compose-repos").innerHTML.matchAll(/data-name="([^"]+)"/g)].map(m => m[1]).join(" "));
  console.log("names", el("compose-repos").innerHTML.replace(/<button/g, " <").replace(/<[^>]*>/g, "").trim());
  if (HOSTED) {
    const pick = digit => {
      document.listeners.keydown.forEach(fn => fn({ key: digit, metaKey: true, target: el("todo-prompt"), preventDefault() {} }));
      return COMPOSE_REPO || "-";
    };
    console.log("keyed", pick("1"), pick("4"), pick("2"), pick("3"), `view=${shownHash()}`);
  }
  await todoAction("repo", "shop");
  console.log("shop", tabs(), look(), cats(), el("todo-category-chip").hidden);
  el("todo-model").value = "codex";
  await todoAction("repo", "shop");
  console.log("pressed", tabs(), el("todo-model").value);
  await todoAction("repo", "cursors");
  console.log("cursors", look(), el("todo-category-chip").hidden);
  el("todo-prompt").value = "decode faster";
  await todoAction("addstart");
  console.log("posted", posted.join(" | "));
  console.log("toast", el("toast-text").textContent);
  const taken = fetch;
  const sheet = () => el("compose").hidden ? "shut"
    : [tabs(), look(), el("todo-model").value, el("todo-category").value, el("todo-prompt").value].join(" ");
  const refuse = (status, error) => { fetch = async () => ({ ok: false, status, json: async () => ({ error }) }); };
  if (HOSTED) {
    await todoAction("open");
    await todoAction("repo", "shop");
    await todoAction("cmdset", "review");
    el("todo-model").value = "opus";
    el("todo-category").value = "c1";
    el("todo-prompt").value = "fix the cart ";
    refuse(503, "the shop board is not running");
    await todoAction("addstart");
    console.log("refused", `${sheet()}|`, el("toast-text").textContent);
    fetch = async () => { throw new Error("gone"); };
    await todoAction("add");
    console.log("unanswered", `${sheet()}|`, el("toast-text").textContent);
    refuse(409, "zmx is not installed");
    await todoAction("addstart");
    console.log("unstarted", sheet(), el("toast-undo").textContent);
    el("toast-undo").click();
    console.log("reopened", `${sheet()}|`);
    el("todo-prompt").value = "";
    el("todo-prompt").dispatchEvent({ type: "input" });
    await todoAction("close");
    fetch = taken;
  }
  await todoAction("open");
  console.log("again", tabs(), look());
  await todoAction("repo", "shop");
  FIXTURE_STATE.host_boards.find(b => b.name === "shop").running = false;
  await readBoards();
  let released = 0;
  el("todo-prompt").release = () => { released++; };
  renderModels();
  console.log("gone", tabs(), look(), released);
  console.log("told", el("toast-text").textContent);
  const drop = "/state/cursors/drops/1-0a1b2c3d/a.png";
  console.log("drops", dropUrl(drop), dropUrl(drop.replace("cursors", "rocket")), dropUrl(drop.replace("cursors", "sandbox"), "drop/look"));
  STATE.todos = [{ id: "a", plain: false, prompt: "do it" }];
  await todoAction("edit", "a");
  console.log("edit", tabs(), look());
  clearTimeout(toastTimer);
})();
'
OUT=$(printf '%s' "$COMPOSE_JS" | page_js - --search '?fixture=1&hosted=1' 2>&1)
expect_bar "tabs shop cursors [rocket] rocket-lumen own false /pr" \
    "the New task dialog has a tab per running repo, on this one by default, in its own colours"
expect_bar "shop [shop] cursors rocket rocket-lumen umber false /pr File it for me,Checkout false" "picking a repo paints the sheet in its palette and takes its categories"
expect_bar "pressed [shop] cursors rocket rocket-lumen codex" "and pressing the open tab again keeps the picked model"
expect_bar "names oatandrye/shop⌘1 upstream/cursors⌘2 mintkite/rocket⌘3 lumen-labs/rocket⌘5" "each named as on the bar, in its order and with its key there, so a stopped repo's key is skipped"
expect_bar "reserved shop cursors rocket rocket" "every tab reserves the bold width of just the repo name"
expect_bar "keyed shop shop cursors - view=" "the tabs' keys pick them while the prompt is open, a stopped repo's does nothing, and no view changes under it"
expect_bar "cursors nord true /create true" "with its own accent and command"
expect_bar 'posted /b/cursors/api/todo {"action":"add","prompt":"decode faster","start":true,"plain":false,"category":null,"model":null,"effort":null}' \
    "and the card goes to that repo's board"
expect_bar "toast cursors: Saved" "saying which repo it went to"
KEPT="[shop] cursors rocket rocket-lumen umber false /review opus c1 fix the cart |"
expect_bar "refused $KEPT shop: the shop board is not running" \
    "a prompt that board does not take opens again as written, with its command, model and category"
expect_bar "unanswered $KEPT shop: the board did not answer" "and so it does when nothing answers"
expect_bar "unstarted shut Open the prompt" "a card whose start was refused may be saved, so its prompt is only offered"
expect_bar "reopened $KEPT" "and opens again from the toast"
expect_bar "again shop cursors [rocket] rocket-lumen own false /pr" "the next prompt starts on this repo again"
expect_bar "gone cursors [rocket] rocket-lumen own false /pr 1" "a repo that stops leaves the tabs, and its prompt goes back to this repo without being sent there by itself"
expect_bar "told shop stopped or was hidden, so this prompt now goes to mintkite/rocket" "and the open sheet says where the prompt goes now"
P="path=%2Fstate%2F" Q="%2Fdrops%2F1-0a1b2c3d%2Fa.png"
expect_bar "drops /b/cursors/api/drop?${P}cursors$Q /api/drop?${P}rocket$Q /api/drop/look?${P}sandbox$Q" \
    "a file is read from the running board that stored it"
expect_bar "edit hidden own false /pr" "editing a card has no tabs, since the card stays where it is"
OUT=$(printf '%s' "${COMPOSE_JS/hosted=1/}" | page_js - --search '?fixture=1' 2>&1)
expect_bar "tabs hidden own false /pr" "a board on its own has no tabs"
TASK_SIZE=$(grep -A 1 -F '#compose-card:has(> .composetabs:not([hidden])) {' "$PKG/web/board.css")
[[ "$TASK_SIZE" == *"width: max-content;"* && "$TASK_SIZE" == *"max-width: min(760px, 100%);"* ]] &&
    grep -qF '.composetabs { flex-wrap: wrap;' "$PKG/web/board.css" &&
    pass "the dialog grows to fit the repo tabs up to the wide dialog limit, then wraps them" ||
    fail "the dialog cannot fit a slightly wider row of repo tabs"
grep -qF '#compose-card > :is(.composefield, .composeprops) { contain: inline-size; }' "$PKG/web/board.css" &&
    grep -qF '.composetabs .nm::before { content: attr(data-name); display: block; height: 0; visibility: hidden; font-weight: 600; }' "$PKG/web/board.css" &&
    pass "typing and switching repo tabs leave the dialog width alone" ||
    fail "the prompt, repo controls or selected tab can resize New task"

section "a prompt being written outlives a page reload"
DRAFT_JS='
setInterval = () => 0;
FIXTURE_STATE = makeFixture(false);
STATE = FIXTURE_STATE;
STATE.todos = [{ id: "a", plain: false, prompt: "a saved card" }];
poll = async () => {};
const box = el("todo-prompt");
el("compose").hidden = true;
const type = text => { box.value = text; box.dispatchEvent({ type: "input" }); };
// What a new page has: the storage, and none of the fields or reads.
const reload = () => {
  for (const id of ["todo-prompt", "todo-model", "todo-effort", "todo-category"]) el(id).value = "";
  el("compose").hidden = true;
  COMPOSE_REPO = null; TODO_CMD = ""; TODO_EDITING = null;
  REPO_READS.clear();
};
const sheet = () => el("compose").hidden ? "shut"
  : [COMPOSE_REPO || "-", TODO_CMD, el("todo-model").value || "-", el("todo-category").value || "-", box.value].join(" ");
(async () => {
  if (HOSTED) await readBoards();
  const read = new Map(REPO_READS);
  readRepo = async name => { REPO_READS.set(name, read.get(name)); };
  await todoAction("open");
  if (HOSTED) await todoAction("repo", "shop");
  await todoAction("cmdset", "review");
  el("todo-model").value = "opus";
  el("todo-category").value = "c1";
  type("half a thought");
  reload();
  await openCompose();
  console.log("reloaded", sheet());
  // As in the real field, writing the text takes out a file still on its way.
  let text = box.value, written = 0;
  Object.defineProperty(box, "value", { configurable: true, get: () => text, set: t => { text = t; written++; } });
  await todoAction("close");
  await openCompose();
  console.log("shut and opened", written, sheet());
  await todoAction("close");
  text = "half a thought /tmp/a.png";
  box.dispatchEvent({ type: "input" });
  await openCompose();
  console.log("file landed", sheet(), "/", composeDraft().text);
  Object.defineProperty(box, "value", { configurable: true, writable: true, enumerable: true, value: text });
  el("todo-model").value = "retired";
  el("compose").dispatchEvent({ type: "change" });
  reload();
  await openCompose();
  console.log("unlisted", el("todo-model").value, /value="retired" selected disabled>[^<]* not available</.test(el("todo-model").innerHTML));
  await todoAction("close");
  box.value = "left in this tab";
  await openCompose();
  console.log("other text", sheet(), "/", composeDraft().text);
  fetch = async () => ({ ok: true, status: 200, json: async () => ({ ok: true, message: "Saved" }) });
  await todoAction("add");
  reload();
  await openCompose();
  console.log("sent", `${sheet()}|`);
  type("for this repo");
  await todoAction("close");
  await todoAction("edit", "a");
  type("a saved card, edited");
  await todoAction("close");
  await todoAction("open");
  console.log("after an edit", sheet());
  let lose;
  fetch = () => new Promise((done, lost) => { lose = lost; });
  const refused = todoAction("addstart");
  LAST_TYPED = -Infinity;
  const held = isWriting();
  lose(new Error("gone"));
  await refused;
  console.log("unanswered", held, sheet(), "/", el("toast-text").textContent);
  reload();
  await openCompose();
  console.log("given back", sheet());
  reload();
  let yes = false;
  askConfirm = async () => yes;
  returnPrompt({ repo: null, text: "an older prompt", cmd: "", model: null, effort: null, category: null }, "no");
  const press = async () => {
    el("toast-undo").click();
    await new Promise(done => setTimeout(done));
    return `${sheet()}, ${composeDraft().text}, ${el("toast").hidden ? "no offer" : el("toast-undo").textContent}`;
  };
  console.log("declined", await press());
  yes = true;
  console.log("replaced", await press());
  let started;
  fetch = () => new Promise(done => { started = done; });
  const starting = todoAction("start", "a");
  await todoAction("edit", "a");
  type("an edit in progress");
  started({ ok: true, status: 200, json: async () => ({ ok: true, session: "rocket-work-a", message: "started" }) });
  await starting;
  console.log("started meanwhile", TODO_EDITING, el("compose").hidden ? "shut" : box.value, "/", el("toast-undo").textContent);
  await todoAction("close");
  await openCompose();
  type("");
  reload();
  await openCompose();
  console.log("emptied", `${sheet()}|`);
  type("early"); reload();
  STATE = null;
  await todoAction("open");
  STATE = FIXTURE_STATE;
  renderModels();
  console.log("before the first snapshot", sheet());
  const openAt = async root => {
    reload();
    STATE = { ...FIXTURE_STATE, project: { ...FIXTURE_STATE.project, repo: null, root } };
    await openCompose();
    return box.value || "-";
  };
  await openAt("/one");
  type("for one");
  console.log("no repo", await openAt("/two"), await openAt("/one"));
})();
'
OUT=$(printf '%s' "$DRAFT_JS" | page_js - --search '?fixture=1&hosted=1' 2>&1)
expect_bar "reloaded shop /review opus c1 half a thought" "a reload brings the prompt back with its repo, command, model and category"
expect_bar "shut and opened 0 shop /review opus c1 half a thought" "and so does opening the sheet again, which leaves a file on its way in the box"
expect_bar "file landed shop /review opus c1 half a thought /tmp/a.png / half a thought /tmp/a.png" "and one that landed while it was shut joins the draft"
expect_bar "unlisted retired true" "a model the board no longer lists stays picked, shown as not available"
expect_bar "other text - /pr - - left in this tab / left in this tab" "text the draft does not hold stays, without the draft's repo and picks"
expect_bar "sent - /pr - - |" "a prompt that was sent does not come back"
expect_bar "after an edit - /pr - - for this repo" "editing a card in between neither replaces the prompt nor leaves the card's text"
expect_bar "unanswered true - /pr - - for this repo / the board did not answer" "a prompt being sent holds the reload, and is given back when this repo's board does not take it"
expect_bar "given back - /pr - - for this repo" "and then outlives a reload too"
expect_bar "declined shut, for this repo, Open the prompt" "a refused prompt replaces a newer draft only after a yes, and is offered again after a no"
expect_bar "replaced -  - - an older prompt, an older prompt, no offer" "and becomes the draft after a yes"
expect_bar "started meanwhile a an edit in progress / Open it" "a session that finishes starting is offered, not opened over a card being edited"
expect_bar "emptied - /pr - - |" "an emptied prompt leaves no draft"
expect_bar "before the first snapshot - /pr - - early" "a sheet opened before the first snapshot gets its draft with it"
expect_bar "no repo - for one" "boards without a GitHub repo each keep their own draft"
OUT=$(printf '%s' "$DRAFT_JS" | page_js - --search '?fixture=1' 2>&1)
expect_bar "reloaded - /review opus c1 half a thought" "a board on its own keeps the draft too"

section "a changed page waits to reload while something is written"
OUT=$(page_js - 2>&1 <<'JS'
let reloads = 0;
location.reload = () => { reloads++; };
setTimeout = fn => { fn(); return 0; };
drawState = () => {};
refreshWorkflow = () => {};
STATE = null;
SPLASH_HELD = Promise.resolve();
fetchWithin = async () => answer;
let version = "one", unchanged = false, answer;
const ask = async () => {
  answer = { status: unchanged ? 304 : 200, ok: !unchanged, headers: { get: () => null }, json: async () => ({ page_version: version }) };
  await poll();
  return reloads;
};
let boxes = [];
document.querySelectorAll = wanted => (wanted === WRITING_BOXES ? boxes : []);
const field = (value, { shown = true, drafts = false } = {}) => ({ value, getClientRects: () => (shown ? [1] : []),
  matches: () => drafts, closest: () => null });
const press = inside => document.listeners.keydown.filter(fn => String(fn).includes("LAST_TYPED"))
  .forEach(fn => fn({ type: "keydown", target: { closest: () => (inside ? {} : null) } }));
(async () => {
  console.log("first", await ask());
  version = "two";
  boxes = [field("half a thought")];
  console.log("written", await ask());
  boxes = [];
  document.listeners.input.forEach(fn => fn({ type: "input", target: field("") }));
  console.log("typing", await ask());
  LAST_TYPED = -Infinity;
  press(false);
  const elsewhere = LAST_TYPED;
  press(true);
  console.log("terminal", elsewhere, await ask());
  LAST_TYPED = -Infinity;
  CHIPS.set("1", { state: "sending" });
  console.log("uploading", await ask());
  CHIPS.clear();
  document.querySelector = wanted => (wanted === "[data-attaching]" ? {} : null);
  console.log("attaching", await ask());
  document.querySelector = () => null;
  ASK_DRAFTS.set("chat", { text: "an unsent question", model: "" });
  console.log("chat", await ask());
  ASK_DRAFTS.set("chat", { text: "", model: "opus" });
  boxes = [field(""), field("shut", { shown: false }), field("kept", { drafts: true })];
  unchanged = true;
  console.log("done", await ask(), await ask());
  console.log("marked", reloadedItself(), reloadedItself());
})();
JS
)
expect_bar "first 0" "the first snapshot reloads nothing"
expect_bar "written 0" "a page with text in an open form does not reload under it"
expect_bar "typing 0" "nor one typed in a moment ago"
expect_bar "terminal -Infinity 0" "nor one with a key just pressed in a terminal"
expect_bar "uploading 0" "nor one with a file on its way"
expect_bar "attaching 0" "nor one with a file on its way into a terminal"
expect_bar "chat 0" "nor one with an unsent Chat question, on screen or not"
expect_bar "done 1 1" "it reloads once when the writing is done, even if the board has nothing new to say"
expect_bar "marked true false" "and the page that follows knows it, once"

section "the repo tabs stay above every view, in an order of the reader's own"
grep -qF '.runner { position: fixed; inset: var(--tabs-h) 0 var(--sb-h); max-height: calc(100dvh - var(--sb-h) - var(--tabs-h));' "$PKG/web/board.css" &&
    grep -qF -- '--repo-bar-h: 42px;' "$PKG/web/board.css" &&
    grep -qF '.deck.hosted { --tabs-h: var(--repo-bar-h);' "$PKG/web/board.css" &&
    grep -qF 'height: var(--tabs-h);' "$PKG/web/board.css" &&
    pass "a view opens under the tabs, which keep their place" ||
    fail "a view covers the repo tabs"
ORDER_JS='
setInterval = () => 0;
const listed = ["acme-web", "old", "rocket", "sandbox"].map(name => ({ name, running: name !== "sandbox", hidden: name === "old" }));
fetchWithin = async url => ({ ok: true, json: async () => (url.endsWith("/boards") ? { boards: listed.map(b => ({ ...b })) } : {}) });
const posted = [];
let refused = false;
fetch = async (url, opts) => {
  posted.push(`${url} ${opts.body}`);
  if (refused) return { ok: false, status: 409, json: async () => ({ error: "order.json is broken" }) };
  const { order } = JSON.parse(opts.body);
  listed.sort((a, b) => order.indexOf(a.name) - order.indexOf(b.name));
  return { ok: true, json: async () => ({ ok: true }) };
};
const bar = () => repoTabs().map(t => `${t.board.name}${t.key.slice(-1)}`).join(" ");
const segs = el("repo-segs");
// A tab as the drag and the keys see it, at 100 to 200 across.
const tab = name => {
  const classes = new Set(), node = { dataset: { tab: name }, getBoundingClientRect: () => ({ left: 100, width: 100, top: 0, height: 30 }),
    classList: { add: c => classes.add(c), remove: c => classes.delete(c), contains: c => classes.has(c) }, matches: () => true, focus() {} };
  node.closest = () => node;
  return node;
};
const fire = (type, target, extra = {}) => segs.dispatchEvent({ type, target, preventDefault() {}, dataTransfer: { setData() {} }, ...extra });
const settle = () => new Promise(r => setTimeout(r, 5));
requestAnimationFrame = fn => fn();
(async () => {
  startSysbar();
  await settle();
  console.log("first", bar(), (segs.innerHTML.match(/draggable="true" data-tab="[^"]+"/g) || []).map(t => t.split("\"")[3]).join(" "));
  const web = tab("acme-web"), sandbox = tab("sandbox");
  fire("dragstart", sandbox);
  fire("dragover", web, { clientX: 120 });
  segs.innerHTML = "held"; SEGS_DRAWN = "";
  drawSysbar();
  console.log("held", segs.innerHTML, web.classList.contains("dropb"), web.classList.contains("dropa"));
  fire("drop", web, { clientX: 120 });
  await settle();
  console.log("dropped", bar(), posted.join(" "), el("toast-text").textContent || "quiet");
  fire("dragstart", sandbox);
  fire("dragover", web, { clientX: 180 });
  fire("drop", web);
  await settle();
  console.log("after", bar());
  posted.length = 0;
  fire("dragstart", web); fire("dragover", web, { clientX: 120 }); fire("drop", web); fire("dragend", web);
  console.log("itself", posted.length, SORTING);
  segs.children = [web, sandbox];
  fire("keydown", web, { key: "ArrowLeft", altKey: true });
  fire("keydown", web, { key: "ArrowRight", altKey: false });
  console.log("edge", posted.length);
  fire("keydown", web, { key: "ArrowRight", altKey: true });
  await settle();
  console.log("keys", bar());
  refused = true;
  await moveTab("rocket", "sandbox", false);
  console.log("refused", bar(), el("toast-text").textContent);
  clearTimeout(toastTimer);
})();
'
OUT=$(printf '%s' "$ORDER_JS" | page_js - --search 'b/rocket/?x=1' 2>&1)
expect_bar "first acme-web1 rocket2 sandbox3 acme-web rocket sandbox" "every tab can be dragged, the open one too"
expect_bar "held held true false" "a tab over the left half of another lands before it, and no poll redraws the tabs meanwhile"
expect_bar 'dropped sandbox1 acme-web2 rocket3 /host/api/order {"order":["sandbox","acme-web","old","rocket"]} quiet' \
    "dropping it keeps the order with the host, hidden repos included, and the keys follow the new order"
expect_bar "after acme-web1 sandbox2 rocket3" "over the right half it lands after it"
expect_bar "itself 0 null" "a tab dropped on itself stays"
expect_bar "edge 0" "Alt with an arrow at the end of the bar, or an arrow alone, moves nothing"
expect_bar "keys sandbox1 acme-web2 rocket3" "and Alt with an arrow moves the tab that has the focus"
expect_bar "refused sandbox1 acme-web2 rocket3 order.json is broken" "an order the host refuses is put back, saying why"
OUT=$(printf '%s' "$ORDER_JS" | page_js - --search 'b/rocket/?window=pinned' 2>&1)
expect_bar "first rocket1 acme-web2 sandbox3 acme-web sandbox" "a window of one repo keeps that repo first, so its tab is not dragged"

KEPT_JS='
STATE = { project: {}, pulls: [], todos: [{ id: "w", session: "rocket-work-w", running: true }] };
HOST_BOARDS = [{ name: "rocket", running: true }, { name: "acme-web", running: true }];
const leave = (hash, deck) => {
  location = { hash, href: "" };
  if (deck) sessionStorage.setItem(DECK_KEY, deck); else sessionStorage.removeItem(DECK_KEY);
  openRepo("acme-web");
  // Stands in for a page that really left, which keeps its saved view.
  REPO_NAVIGATION.cleanup();
  REPO_NAVIGATION = null;
  el("switching").hidden = true;
  sessionStorage.setItem(DECK_KEY, "work");
};
const back = () => `${takeKeptView() || "-"},${sessionStorage.getItem(DECK_KEY) || "-"}`;
leave("#pr=412/files", "issues");
console.log("back", location.href, back(), back());
leave("", null);
console.log("board", back());
leave("#work=rocket-work-w", null);
STATE.todos = [];
console.log("ended", back());
for (const [how, stop] of [["cancelled", () => cancelRepoSwitch()], ["failed", () => clearNavigation(false)]]) {
  location = { hash: "#pr=412/files", href: "" };
  openRepo("acme-web");
  const saved = keptViews().rocket?.hash;
  stop();
  location.hash = "";
  console.log(how, saved, takeKeptView() || "-");
}
'
OUT=$(printf '%s' "$KEPT_JS" | page_js - --search 'b/rocket/?x=1' 2>&1)
expect_bar "back /b/acme-web/ pr=412/files,issues -,issues" "in a browser a repo comes back on the view it was left on, over its own panel tab, once"
expect_bar "board -,-" "and on its board when nothing was open"
expect_bar "ended -,-" "or when the session left open has ended since"
expect_bar "cancelled pr=412/files -" "a cancelled switch drops the saved view, so one closed since stays closed on a reload"
expect_bar "failed pr=412/files -" "and so does a navigation that failed"

# The workflow poll fetches with a timeout, since a fetch left pending holds every card.
grep -q 'await fetchWithin(`${API}workflow`' "$PAGE_JS" &&
    grep -q 'await fetchWithin(`${API}state' "$PAGE_JS" &&
    ! grep -q 'await fetch(`${API}workflow`' "$PAGE_JS" &&
    ! grep -q 'await fetch(`${API}state' "$PAGE_JS" \
    && pass "both polls give up on a request after a bound, so the next one goes out" \
    || fail "a poll can still wait forever on a request the web view never settles"

section "a pull-request body renders as text, never as markup"

if ! command -v node >/dev/null 2>&1; then
    skip "node is not installed, so the page's JS cannot be driven"
else
    if OUT=$(page_js "$FIXTURES/board-prmarkdown-harness.js" 2>&1); then
        echo "$OUT" | grep '^  ok' | sed 's/^  ok/  ok /'
        pass "every construct renders, and nothing in a body becomes markup"
    else
        fail "pr markdown: $(echo "$OUT" | grep -A1 FAIL | head -6 | tr '\n' ' ')"
    fi
fi
# `safeHref` answers "" for a refused URL, and `href=""` opens the board itself.
# Links from data go through `extLink`, which renders no anchor in that case.
grep -qF 'href="${esc(safeHref(' "$PAGE_SRC" \
    && fail "a link still puts safeHref's answer straight into an href" \
    || pass "no link puts a refused URL into an href"

section "a run that died is judged stale like one that stopped"

# A dead run goes stale too, so an abandoned converge stops announcing itself over
# later reviews.
OUT=$(PYTHONPATH="$BOARD" python3 - "$BOARD" <<'PROBE'
import json, pathlib, sys, tempfile
sys.path.insert(0, sys.argv[1])
from pullman.providers import prruns

wt = pathlib.Path(tempfile.mkdtemp())
(wt / ".converge-runs").mkdir()
art = {
    "schema": 1, "branch": "feat/x", "stage": "converge", "phase": "fix",
    "stop": None, "verdict": None, "owner_pid": 999999,
    "tree_hash": "aaaa", "head_sha": "deadbeef",
}
(wt / ".converge-runs" / "feat__x.json").write_text(json.dumps(art))

moved = prruns.load(str(wt), "feat/x", "bbbb")
if not moved.get("dead"):
    raise SystemExit("a run with no stop and a dead owner must read as dead")
if not moved.get("stale"):
    raise SystemExit("a dead run whose tree has moved must read as stale")
if "died" not in (moved.get("stale_reason") or ""):
    raise SystemExit("the reason should say it died, not that it finished")

same = prruns.load(str(wt), "feat/x", "aaaa")
if same.get("stale"):
    raise SystemExit("a dead run on its own tree must NOT be stale — the warning is real there")

# A run still going is never called stale, whatever the tree does.
art["owner_pid"] = None
(wt / ".converge-runs" / "feat__x.json").write_text(json.dumps(art))
live = prruns.load(str(wt), "feat/x", "bbbb")
if live.get("stale"):
    raise SystemExit("a run with no resolvable owner must not be called stale on a moved tree")
print("ok")
PROBE
)
if [ "$OUT" = "ok" ]; then
    pass "a dead run goes stale when the tree moves, and stays loud on its own tree"
else
    fail "dead-run staleness: $OUT"
fi

section "a stopped run tells a commit past it from a dirty tree"

# A card's failed-stop label stays over the dirty tree a dead agent leaves, and clears
# only once the branch is committed past the run.
OUT=$(PYTHONPATH="$BOARD" python3 - <<'PROBE'
import json, pathlib, tempfile
from pullman.providers import prruns

wt = pathlib.Path(tempfile.mkdtemp())
(wt / ".pr-runs").mkdir()
art = {"schema": 1, "branch": "feat/x", "stage": "converge", "stop": "fix-failed",
       "owner_pid": None, "tree_hash": "aaaa"}
(wt / ".pr-runs" / "feat__x.json").write_text(json.dumps(art))
for name, tree_hash in (("same", "aaaa"), ("dirty", None), ("moved", "bbbb")):
    run = prruns.load(str(wt), "feat/x", tree_hash)
    print(name, run["stale"], run["moved"])
PROBE
)
expect "same False False" "a stopped run on its own tree is neither stale nor moved"
expect "dirty True False" "a dirty tree makes it stale, but not moved"
expect "moved True True" "a commit past it makes it both"

section "a finished run in a dirty worktree is stale only when its tree moved"

OUT=$(PYTHONPATH="$BOARD" python3 - "$WORK/dirty-run" <<'PROBE'
import json, pathlib, subprocess, sys
from pullman import config
from pullman.providers import prruns
from pullman.providers.worktrees import WorktreeProvider, tree_hash

repo = pathlib.Path(sys.argv[1])
repo.mkdir(parents=True)
git = lambda *a: subprocess.run(["git", "-C", str(repo), *a], check=True, capture_output=True)
git("init", "-q", "-b", "feat/x")
(repo / "a.txt").write_text("one\n")
(repo / ".gitignore").write_text(".pr-runs/\n")
git("add", "-A")
git("commit", "-qm", "one")
(repo / "notes.txt").write_text("untracked\n")

provider = WorktreeProvider(repo, config.WorktreeConfig(), "main", config.GateConfig(labels=("ci",)))
tree = {"path": str(repo), "head": git("rev-parse", "HEAD").stdout.decode().strip(), "branch": "feat/x"}

def view():
    w = provider.judge(tree, provider.cleanliness([str(repo)])[str(repo)])
    return w, prruns.load(str(repo), "feat/x", w.tree_hash, w.head, w.dirty or w.untracked)

w, _ = view()
if w.tree_hash is not None:
    raise SystemExit("a dirty tree with no run record must not be hashed")
(repo / ".pr-runs").mkdir()
record = {"schema": 1, "branch": "feat/x", "stop": "fix-failed", "tree_hash": tree_hash(repo),
          "head_sha": tree["head"]}
(repo / ".pr-runs" / "feat__x.json").write_text(json.dumps(record))
w, run = view()
if w.tree_hash != record["tree_hash"]:
    raise SystemExit(f"the provider hashed the dirty tree to {w.tree_hash}, not {record['tree_hash']}")
if run["stale"]:
    raise SystemExit(f"a finished run on its own dirty tree read stale: {run['stale_reason']}")
if "untracked files" not in w.verdict_detail:
    raise SystemExit(f"the hash must not let an untracked tree's gates be judged: {w.verdict_detail}")
(repo / "notes.txt").write_text("changed again\n")
_, run = view()
if not run["stale"] or "moved" not in run["stale_reason"] or run["moved"]:
    raise SystemExit(f"an edit after the run must read stale, but not committed past: {run}")
git("add", "-A")
git("commit", "-qm", "two")
tree["head"] = git("rev-parse", "HEAD").stdout.decode().strip()
_, run = view()
if not run["moved"]:
    raise SystemExit(f"a commit past the run must read moved: {run}")
(repo / "a.txt").write_text("two\n")
_, run = view()
if not run["moved"]:
    raise SystemExit(f"an edit on top of that commit changes nothing for a finished run: {run}")
ended = subprocess.Popen(["true"])
ended.wait()
(repo / ".pr-runs" / "feat__x.json").write_text(json.dumps({**record, "stop": None, "owner_pid": ended.pid}))
_, run = view()
if not run["dead"] or run["moved"]:
    raise SystemExit(f"a run that died after its own commit, over edits, must not read moved: {run}")
git("checkout", "-q", "a.txt")
(repo / "new.txt").write_text("three\n")
_, run = view()
if run["moved"]:
    raise SystemExit(f"nor over a new file: {run}")
unread = lambda head, **more: prruns.load(str(repo), "feat/x", None, head, **more)["moved"]
if unread(tree["head"]):
    raise SystemExit("a dead run over a tree nobody has read must not read moved")
git("add", "-A")
git("commit", "-qm", "three")
tree["head"] = git("rev-parse", "HEAD").stdout.decode().strip()
_, run = view()
if not run["moved"]:
    raise SystemExit(f"it reads moved once those edits are committed: {run}")
(repo / ".pr-runs" / "feat__x.json").write_text(json.dumps(record))
if not unread(tree["head"]) or unread(record["head_sha"]) or unread(None):
    raise SystemExit("over a tree nobody has read, a finished run is moved by a newer commit alone")
stale = lambda head, dirty=None: prruns.load(str(repo), "feat/x", None, head, dirty)["stale"]
if stale(record["head_sha"]) or not stale(record["head_sha"], True) or not stale(tree["head"]) or not stale(None):
    raise SystemExit("and it is current on its own commit alone, unless edits are known")
print("ok")
PROBE
)
[ "$OUT" = "ok" ] && pass "a finished run on its own dirty tree is current, stale once the tree changes, and moved once committed past, and a dead one only without edits left" ||
    fail "dirty-tree staleness: $OUT"

section "a clean worktree is read again once git, a run or a gate writes to it, and never locked"

OUT=$(PYTHONPATH="$BOARD" python3 - "$WORK/clean-reads" 2>&1 <<'PROBE'
import os, pathlib, subprocess, sys
from pullman import config
from pullman.providers import worktrees

repo, tree = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[1] + "-linked")
repo.mkdir(parents=True)
git = lambda *a, at=tree: subprocess.run(["git", "-C", str(at), *a], check=True, capture_output=True)
git("init", "-q", "-b", "main", at=repo)
(repo / "a.txt").write_text("one\n")
git("add", "-A", at=repo)
git("commit", "-qm", "one", at=repo)
git("worktree", "add", "-q", "-b", "feat/x", str(tree), at=repo)

provider, path, last = worktrees.WorktreeProvider(repo, config.WorktreeConfig(), "main"), str(tree), None

def expect(clean, why):
    global last
    last = provider.cleanliness([path], last)
    if last[path]["clean"] is not clean:
        raise SystemExit(f"{why}, but it read clean={last[path]['clean']}: {last[path]['error']}")

# Git writes the refreshed time of a touched file back only under the index lock.
index = repo / ".git/worktrees" / tree.name / "index"
written = index.stat().st_mtime_ns
os.utime(tree / "a.txt", (1, 1))
expect(True, "a touched file is no change")
if index.stat().st_mtime_ns != written:
    raise SystemExit("reading a worktree wrote its index, so it held the lock a commit needs")

(tree / "a.txt").write_text("two\n")
expect(True, "an edit alone waits for the longer interval")
last[path]["at"] -= worktrees.CLEAN_SECONDS
expect(False, "an edit shows once the interval is over")
(tree / "a.txt").write_text("one\n")
expect(True, "a dirty worktree is read every time")
(tree / "a.txt").write_text("two\n")
git("add", "-A")
expect(False, "a staged edit shows at once")
git("commit", "-qm", "two")
expect(True, "a commit shows at once")
(repo / ".git/info/exclude").write_text(".pr-runs/\n.gate-runs/\n")
(tree / ".pr-runs").mkdir()
(tree / "a.txt").write_text("three\n")
(tree / ".pr-runs/feat__x.json").write_text("{}")
expect(False, "an edit shows at once when a run record is written after it")
(tree / "a.txt").write_text("two\n")
expect(True, "a dirty worktree is read every time")
(tree / ".gate-runs").mkdir()
(tree / "a.txt").write_text("three\n")
(tree / ".gate-runs/x.json").write_text("{}")
expect(False, "an edit shows at once when a gate record is written after it")
(tree / "a.txt").write_text("two\n")
expect(True, "a dirty worktree is read every time")
git("reset", "-q", "--soft", "HEAD~1")
expect(False, "a HEAD that moved without the index shows at once")

for damage in (b"\xff\xfe\n", b"gitdir: /\xff\xfe\n", b"gitdir: /\0\n"):
    (tree / ".git").write_bytes(damage)
    both = provider.cleanliness([path, str(repo)])
    if not both[path]["error"] or both[str(repo)]["clean"] is not True:
        raise SystemExit(f"a .git file holding {damage} must fail its own worktree alone: {both}")
print("ok")
PROBE
)
[ "$OUT" = "ok" ] && pass "git's own writes, run records and gate records show at once, an edit alone within the longer interval, no read takes the index lock, and a damaged worktree fails alone" ||
    fail "clean worktree reads: $OUT"

section "every pull request lands in exactly one column"

if ! command -v node >/dev/null 2>&1; then
    skip "node is not installed, so the page's JS cannot be driven"
else
    if OUT=$(page_js "$FIXTURES/board-partition-harness.js" 2>&1); then
        echo "$OUT" | grep '^  ok' | sed 's/^  ok/  ok /'
        pass "stacked lands only in progress, and nothing is drawn twice"
    else
        fail "partition: $(echo "$OUT" | grep -A1 FAIL | head -8 | tr '\n' ' ')"
    fi
fi

section "a stacked pull request is never offered as ready"

if ! command -v node >/dev/null 2>&1; then
    skip "node is not installed, so the page's JS cannot be driven"
else
    if OUT=$(page_js "$FIXTURES/board-stacked-harness.js" 2>&1); then
        echo "$OUT" | grep '^  ok' | sed 's/^  ok/  ok /'
        pass "the page and the server agree on what stacked means"
    else
        fail "stacked: $(echo "$OUT" | grep -A1 FAIL | head -6 | tr '\n' ' ')"
    fi
fi

section "a card knows when its session is waiting on a person"

# A Claude prints nothing while it waits on a build, so the screen is read instead:
# a running turn draws a spinner and lists its tasks. The clock counts time
# classified as waiting, so opening a card and its repaint leave it alone.
OUT=$(PYTHONPATH="$BOARD" python3 - "$BOARD" <<'PROBE'
import pathlib, sys
sys.path.insert(0, sys.argv[1])
from pullman import attention

IDLE = """  Some output from the last turn.
────────────────────────────────
❯
────────────────────────────────
  Model: Opus 5 | Ctx Used: 9.0% | ⎇ dev
  ⏵⏵ bypass permissions on (shift+tab to cycle) · ← 3 agents
"""
# With a turn running the caret is still drawn, and the task list is the only difference.
WORKING = IDLE + """  ⏺ main
  ◯ architect  You are a Systems Architect...
"""
# A foreground turn lists nothing under the status row, but its spinner shows.
FOREGROUND = """  ⏺ Bash(git rebase origin/main && cargo check -p rocket-ffi)
    ⎿  Running… (4s)
     (ctrl+b to run in background)
· Ionizing… (8m 31s · ↓ 15.4k tokens)
                                     ✘ 1 feedback draft
────────────────────────────────
❯
────────────────────────────────
  Model: Opus 5 | Ctx Used: 9.0% | ⎇ dev
  ⏵⏵ bypass permissions on · 1 shell · ← 3 agents
"""
# A finished turn's summary and the transcript's ellipses never read as running.
FINISHED = """  ⏺ Bash(sleep 4)
    ⎿  Running… (4s)
✻ Worked for 8m 40s

────────────────────────────────
❯
────────────────────────────────
  Model: Opus 5 | Ctx Used: 9.0% | ⎇ dev
  ⏵⏵ bypass permissions on (shift+tab to cycle)
"""
# Cut off by a usage limit: a finished notification Claude cut short with "… (", and the
# automatic-continue notice inside the box. Neither is a running turn.
LIMITED = """⏺ Agent "Reproduce duplicate computer pairing" failed: Agent terminated early due to an API error: You've hit your weekly limit … (error type rate_limit, HTTP 429 …)

────────────────────────────────
❯
────────────────────────────────
  ⚠ Usage limit reached · limit resets 6am
    Continuing automatically at 6am · Esc to cancel · /usage-credits to continue now
  Model: Opus 5.5 | Ctx Used: 22.0% | Weekly: 100.0% | ⎇ dev
  ⏵⏵ bypass permissions on (shift+tab to cycle) · ← 6 agents
"""
# A long draft scrolls the caret out of the box, which leaves only an earlier prompt's in view.
def scrolled(screen):
    rule = "─" * 32
    box = "─── ↑ 2 more " + "─" * 19 + "\n  the next step\n  ❯ make test\n" + rule
    return "❯ an earlier prompt\n" + screen.replace(rule + "\n❯\n" + rule, box)
# A draft short enough to show whole, with a caret of its own under the box's.
def drafted(screen):
    return screen.replace("\n❯\n", "\n❯ Run this:\n  ❯ ls\n")
MENU = """  4. Type something.
  5. Chat about this
Enter to select · ↑/↓ to navigate · Esc to cancel
"""

if not attention.waiting_for_a_human(IDLE):
    raise SystemExit("a session sitting at its prompt must read as waiting")
if attention.waiting_for_a_human(WORKING):
    raise SystemExit("a running turn must never read as waiting — the caret is drawn either way")
if attention.waiting_for_a_human(FOREGROUND):
    raise SystemExit("a turn running a command in the foreground must never read as waiting")
ok, why = attention.ready_for_a_prompt(FOREGROUND)
if ok or why != "it is working":
    raise SystemExit("a session mid-command must refuse a prompt or a replacement as working")
if not attention.waiting_for_a_human(FINISHED):
    raise SystemExit("a finished turn's summary and transcript must not read as a spinner")
if "↑ 2 more" not in scrolled(FOREGROUND) or attention.waiting_for_a_human(scrolled(FOREGROUND)):
    raise SystemExit("a running turn must not read as waiting when a long draft hides the caret")
if not attention.waiting_for_a_human(scrolled(FINISHED)):
    raise SystemExit("a finished turn must still read as waiting when a long draft hides the caret")
if "  ❯ ls" not in drafted(FOREGROUND) or attention.waiting_for_a_human(drafted(FOREGROUND)):
    raise SystemExit("a running turn must not read as waiting when the draft holds a caret")
if not attention.waiting_for_a_human(drafted(FINISHED)):
    raise SystemExit("a finished turn must still read as waiting when the draft holds a caret")
if not attention.waiting_for_a_human(LIMITED):
    raise SystemExit("a finished message cut short with an ellipsis must not read as a spinner")
if not attention.waiting_for_a_human(MENU):
    raise SystemExit("a menu awaiting a choice is the most urgent waiting state there is")
if attention.waiting_for_a_human(""):
    raise SystemExit("an empty pane claims nothing")
if attention.waiting_for_a_human("just a shell prompt\n$ "):
    raise SystemExit("a pane that is not a Claude at rest must claim nothing")
# The working screen must carry a caret, or the case above proves nothing.
if "\u276f" not in WORKING:
    raise SystemExit("the working screen carries no caret, so it tests nothing")

w = attention.Watch(idle_seconds=60.0)
w.observe("s", IDLE, 1000.0)
if w.waiting_since("s", 1030.0) is not None:
    raise SystemExit("30s is not long enough to raise the marker")
if w.waiting_since("s", 1061.0) != 1000.0:
    raise SystemExit("past the threshold it reports when the wait began")

# Opening the card redraws the same waiting screen, so the clock runs on.
w.observe("s", IDLE, 1061.0)
if w.waiting_since("s", 1062.0) != 1000.0:
    raise SystemExit("looking at a session restarted its clock, which is the whole bug")

# The session starting work again is what re-arms it.
w.observe("s", WORKING, 1100.0)
if w.waiting_since("s", 1200.0) is not None:
    raise SystemExit("a working session must not be flagged")
w.observe("s", IDLE, 1300.0)
if w.waiting_since("s", 1330.0) is not None:
    raise SystemExit("the clock did not restart when it went back to waiting")
if w.waiting_since("s", 1361.0) != 1300.0:
    raise SystemExit("it must time from when it stopped working, not from before")

# Firing a prompt re-arms immediately, rather than waiting for the next poll.
w.rearm("s", 1400.0)
if w.waiting_since("s", 1500.0) is not None:
    raise SystemExit("a fired prompt must clear the marker at once")
# And a session that is gone stops being tracked, or the map grows for ever.
w.observe("gone", IDLE, 1000.0)
w.forget({"s"})
if w.waiting_since("gone", 2000.0) is not None:
    raise SystemExit("a session that no longer exists was still being tracked")

w.observe("s", IDLE, 1600.0)
w.forget(set())
if w.waiting_since("s", 9999.0) is not None:
    raise SystemExit("a dead session was still remembered")

# A board that restarts finds a session silent for an hour, so it has waited that long.
w = attention.Watch(idle_seconds=60.0)
w.observe("s", IDLE, 5000.0, 3600.0)
if w.waiting_since("s", 5000.0) != 1400.0:
    raise SystemExit("a restart dated a long wait from the restart, not from the last output")
w.observe("s", IDLE, 5030.0, 3630.0)
if w.waiting_since("s", 5030.0) != 1400.0:
    raise SystemExit("a later observation moved the clock")
# Only the first sighting is dated back. After a fired prompt the output can lag a poll.
w.rearm("s", 5100.0)
w.observe("s", IDLE, 5110.0, 3700.0)
if w.waiting_since("s", 5160.0) is not None:
    raise SystemExit("a fired prompt's stale silence dated the new wait back")
w.observe("busy", WORKING, 5000.0, 3600.0)
w.observe("busy", IDLE, 5100.0, 3700.0)
if w.waiting_since("busy", 5150.0) is not None:
    raise SystemExit("a session first seen working had its next wait dated back")
# A forgotten session counts as new again, since its name can be reused.
w.forget(set())
w.observe("s", IDLE, 6000.0, 600.0)
if w.waiting_since("s", 6000.0) != 5400.0:
    raise SystemExit("a session seen again after it ended was not dated from its silence")

# A menu is a choice, a prompt at rest is not, and either counts only once it has waited.
w = attention.Watch(idle_seconds=60.0)
w.observe("m", MENU, 1000.0)
w.observe("p", IDLE, 1000.0)
if w.choosing("m", 1030.0) or not w.choosing("m", 1061.0) or w.choosing("p", 1061.0):
    raise SystemExit("a menu must read as a choice once it has waited, and a prompt at rest never")
w.observe("m", IDLE, 1100.0)
if w.choosing("m", 1200.0) or w.waiting_since("m", 1200.0) != 1000.0:
    raise SystemExit("a menu answered back to the prompt is no longer a choice, but still waits")
w.observe("m", MENU, 1300.0)
w.rearm("m", 1300.0)
if w.choosing("m", 1400.0):
    raise SystemExit("a session something was sent to is not waiting on a choice")
w.observe_state("d", "waiting_approval", 1000.0)
w.observe_state("q", "waiting_input", 1000.0)
w.observe_state("i", "idle", 1000.0)
if not (w.choosing("d", 1061.0) and w.choosing("q", 1061.0)) or w.choosing("i", 1061.0):
    raise SystemExit("a driver waiting on an approval or an answer is a choice, an idle one is not")
w.forget({"d"})
if w.choosing("q", 1061.0) or not w.choosing("d", 1061.0):
    raise SystemExit("a forgotten session keeps no choice")
print("ok")
PROBE
)
if [ "$OUT" = "ok" ]; then
    pass "waiting is read from the screen, looking does not reset its clock, a restart dates it from the last output, and a menu reads as a choice"
else
    fail "attention: $OUT"
fi

section "the page's own JavaScript parses"

# A syntax error anywhere in the page leaves a blank board, so every script must parse.
if ! command -v node >/dev/null 2>&1; then
    skip "node is not installed, so the page's JS cannot be parsed"
else
    ERR=""
    for script in "$PKG"/web/js/*.js; do
        ERR="$ERR$(node --check "$script" 2>&1)"
    done
    if [ -z "$ERR" ]; then
        pass "every script of the page parses"
    else
        fail "the page's JavaScript does not parse, so the board renders nothing: $(echo "$ERR" | head -3 | tr '\n' ' ')"
    fi
    # Loading all scripts together finds a name declared twice across them.
    if ERR=$(echo 'console.log("loaded")' | page_js - 2>&1) && [ "$ERR" = loaded ]; then
        pass "the page's scripts load together, with no name declared twice"
    else
        fail "the page's scripts do not load together: $(echo "$ERR" | head -3 | tr '\n' ' ')"
    fi
fi

section "a task session reaches the card of the pull request it opened"

# A task card whose run opened a pull request is attributed to it through the run's
# labels. stderr is folded in, since the probe reports a failure by raising.
OUT=$(PYTHONPATH="$BOARD" python3 - "$BOARD" 2>&1 <<'PROBE'
import pathlib, sys, tempfile
sys.path.insert(0, sys.argv[1])
from pullman import labels, workflow

labels.LABELS_DIR = pathlib.Path(tempfile.mkdtemp())
(labels.LABELS_DIR / "conv-1").write_text(
    "activity=pr\npr=#379\ntopic=board card status\nbranch=fix/board-card-status\n"
)
if labels.pull_requests("conv-1") != ["379"]:
    raise SystemExit("the pr field a task session writes must be readable back")

# The field is empty for most of a run, which is not a pull request to guess at.
(labels.LABELS_DIR / "conv-2").write_text("activity=pr\npr=\ntopic=x\nbranch=y\n")
if labels.pull_requests("conv-2"):
    raise SystemExit("an unset pr field must name nothing, never the topic or branch")
# GitHub numbers start at 1, and asking it for another one fails the whole request.
(labels.LABELS_DIR / "conv-2").write_text("activity=pr\npr=#0, 007, #12, 13, 123456789\n")
if labels.pull_requests("conv-2") != ["12", "13"]:
    raise SystemExit(f"only numbers GitHub can have must count: {labels.pull_requests('conv-2')}")
if labels.pull_requests("nothing-here"):
    raise SystemExit("a missing label must read as nothing said")
# Another tool's bookkeeping: a path that escapes the directory is never read.
if labels.pull_requests("../../etc/passwd"):
    raise SystemExit("a label id must not reach outside the labels directory")

# The run's own timestamp reaches the page, since its phase is stamped only at boundaries.
workflow.WORKFLOW_DIR = pathlib.Path(tempfile.mkdtemp())
pulls = [{"number": 7, "head_sha": "abc", "pr_run": {"phase": "implementing", "at": 1234.5, "gate_kind": "ci"}}]
snap = workflow.snapshot(pulls, {}, {"7": "running"})
if snap["7"].get("work_session") != "running":
    raise SystemExit("a task session resolved to a pull request must reach that card")
if snap["7"]["converge"].get("at") != 1234.5:
    raise SystemExit("the run's stamp time must survive into the page's payload")
if snap["7"]["converge"].get("gate_kind") != "ci":
    raise SystemExit("the run's gate kind must reach the page, which names a CI gate CI")

# Only a positive attribution is published, so every failure leaves the task card standing.
from pullman import sessions, workflow_poll

by_pr = {"7": {"number": 7}}
work = sessions.Session(name="rocket-work-a1b2c3d4e5f6", pr="a1b2c3d4e5f6",
                        kind=sessions.WORK_KIND, touched=0.0)
def attribute(sess, by_pr, opened=None):
    return next(iter(workflow_poll.linked_prs(sess.pr, by_pr, opened or {})), None)

if attribute(work, by_pr) is not None:
    raise SystemExit("a run whose conversation is not recorded must fold nothing")

workflow.set_claude_id(work.pr, sessions.WORK_KIND, "conv-work")
(labels.LABELS_DIR / "conv-work").write_text("activity=pr\ntopic=t\n")
if attribute(work, by_pr) is not None:
    raise SystemExit("a run that has not opened a pull request yet must fold nothing")

(labels.LABELS_DIR / "conv-work").write_text("activity=pr\npr=#42\ntopic=t\n")
if attribute(work, by_pr) is not None:
    raise SystemExit("a pull request the board does not carry must fold nothing")

(labels.LABELS_DIR / "conv-work").write_text("activity=pr\npr=#7\ntopic=t\n")
if attribute(work, by_pr) != "7":
    raise SystemExit("a labelled run whose pull request is on the board must fold into it")

# The branch stands in when the run never labelled its pull request.
branchy = {"7": {"number": 7, "branch": "fix/a-thing"}}
(labels.LABELS_DIR / "conv-work").write_text("activity=pr\nbranch=fix/a-thing\ntopic=t\n")
if attribute(work, branchy) != "7":
    raise SystemExit("a run naming the branch of exactly one open pull request must fold into it")

# Exact, never a prefix: a similar branch is someone else's work.
(labels.LABELS_DIR / "conv-work").write_text("activity=pr\nbranch=fix/a-thing-2\ntopic=t\n")
if attribute(work, branchy) is not None:
    raise SystemExit("a branch that only resembles another must fold nothing")

# Two candidates make it a choice, and choosing is the guessing this refuses.
two = {"7": {"number": 7, "branch": "fix/a-thing"}, "8": {"number": 8, "branch": "fix/a-thing"}}
(labels.LABELS_DIR / "conv-work").write_text("activity=pr\nbranch=fix/a-thing\ntopic=t\n")
if attribute(work, two) is not None:
    raise SystemExit("two pull requests on one branch must fold nothing rather than pick one")

# The number wins where both are present.
(labels.LABELS_DIR / "conv-work").write_text("activity=pr\npr=#8\nbranch=fix/a-thing\ntopic=t\n")
if attribute(work, two) != "8":
    raise SystemExit("an explicit pull request label must win over the branch fallback")

# What the session opened counts beside its label, and an open pull request comes first.
many = {"7": {"number": 7, "state": "MERGED", "created_ts": 100.0}, "8": {"number": 8, "created_ts": 900.0},
        "9": {"number": 9, "created_ts": 1900.0}, "10": {"number": 10, "created_ts": 2900.0}}
spans = {n: [[float(at), at + 5.0]] for n, at in (("7", 100), ("9", 1900), ("10", 2900))}
links = workflow_poll.linked_prs
(labels.LABELS_DIR / "conv-work").write_text("activity=pr\npr=#7\ntopic=t\n")
if links(work.pr, many, spans) != ["10", "9", "7"]:
    raise SystemExit(f"every opened pull request must be linked, open ones first: {links(work.pr, many, spans)}")
(labels.LABELS_DIR / "conv-work").write_text("activity=pr\npr=#8\ntopic=t\n")
if links(work.pr, many, spans) != ["8", "10", "9", "7"]:
    raise SystemExit("the open pull request the session says it is on must lead")
# The pull request on the branch a session works on counts beside those it opened.
taken = {**many, "8": {**many["8"], "branch": "fix/a-thing"}}
(labels.LABELS_DIR / "conv-work").write_text("activity=pr\nbranch=fix/a-thing\ntopic=t\n")
if links(work.pr, taken, spans) != ["8", "10", "9", "7"]:
    raise SystemExit(f"a pull request another session opened must be linked by its branch: {links(work.pr, taken, spans)}")
if links(work.pr, {"8": {**taken["8"], "fork": True}}, {}):
    raise SystemExit("a fork's pull request must not be linked by a branch name it shares")
merged = {"7": {**many["7"], "branch": "fix/a-thing"}}
if links(work.pr, {**merged, "8": taken["8"]}, {}) != ["8"]:
    raise SystemExit("the open pull request on a reused branch must be linked, not the merged one")
if links(work.pr, merged, {}) != ["7"]:
    raise SystemExit("a lone merged pull request on the branch must stay linked")
(labels.LABELS_DIR / "conv-work").unlink()
if links(work.pr, many, {"9": [[100.0, 105.0]], "42": [[1.0, 2.0]]}):
    raise SystemExit("a pull request created at another time, or not on the board, must not be linked")

# A session with neither is attributed to nothing, whatever else it carries.
(labels.LABELS_DIR / "conv-work").write_text("activity=pr\ntopic=fix/a-thing\n")
if attribute(work, branchy) is not None:
    raise SystemExit("a topic that happens to read like a branch must fold nothing")

# A task card with no pull request shows what its own worktree waits on: the branch its
# session labelled, read like a pull request's run.
import json, os
tree = pathlib.Path(tempfile.mkdtemp())
(tree / ".pr-runs").mkdir()
def stamp(phase, **fields):
    (tree / ".pr-runs" / "feat__plan.json").write_text(json.dumps(
        {"schema": 1, "branch": "feat/plan", "stage": "pr", "phase": phase, "stop": None, **fields,
         "owner_pid": os.getpid(), "tree_hash": "t1"}))
cards = [{"id": work.pr, "session": work.name}, {"id": "ffffffffffff", "session": None}]
def worktree(verdict):
    return [{"path": str(tree), "branch": "feat/plan", "tree_hash": "t1", "verdict": verdict,
             "verdict_detail": "the `lint` gate exited 1"}]
def waits(cards, worktrees, by_pr, answered_at=0, working=()):
    return workflow_poll.work_waits(cards, worktrees, by_pr, {work.pr: {"answered_at": answered_at}}, set(working))
(labels.LABELS_DIR / "conv-work").write_text("activity=pr\nbranch=feat/plan\ntopic=t\n")
stamp("awaiting-approval")
if waits(cards, worktree("verified"), {}) != {work.pr: {"plan": True}}:
    raise SystemExit("a /pr plan waiting for approval must reach its task card")
if waits(cards, worktree("verified"), {}, working=[work.pr]):
    raise SystemExit("a worktree's plan waits only once its session stops")
stamp("awaiting-approval", updated_at="1970-01-01T00:08:20Z")
failed = {work.pr: {"verdict": "failed", "detail": "the `lint` gate exited 1"}}
for answered_at, want in [(400, {work.pr: {"plan": True}}), (600, failed)]:
    if waits(cards, worktree("failed"), {}, answered_at) != want:
        raise SystemExit(f"a worktree's plan waits until the user answers: {answered_at}")
stamp("implementing")
if waits(cards, worktree("failed"), {}) != {work.pr: {"verdict": "failed", "detail": "the `lint` gate exited 1"}}:
    raise SystemExit("a failed gate in the card's worktree must reach the card, with its detail")
if waits(cards, worktree("verified"), {}):
    raise SystemExit("a worktree waiting on nothing must say nothing")
if waits(cards, worktree("failed"), {"9": {"number": 9, "branch": "feat/plan"}}):
    raise SystemExit("a worktree with an open pull request leaves it to that card")
forked = {"9": {"number": 9, "branch": "feat/plan", "fork": True}}
if waits(cards, worktree("failed"), forked) != failed:
    raise SystemExit("a fork's pull request on a branch of the same name must not hide a failed gate")
merged_pr = {"9": {"number": 9, "branch": "feat/plan", "state": "MERGED"}}
if waits(cards, worktree("failed"), merged_pr) != failed:
    raise SystemExit("a merged pull request on a reused branch must not hide a failed gate")
(labels.LABELS_DIR / "conv-work").write_text("activity=pr\nbranch=feat/other\ntopic=t\n")
if waits(cards, worktree("failed"), {}):
    raise SystemExit("another branch's worktree is not the card's")

# How far a card is: a pull request decides, and what the session stamped fills the gaps.
from pullman import work_stage

stamps = workflow.WORKFLOW_DIR / "stamps"
stamps.mkdir()
def says(**fields):
    (stamps / f"{work.pr}.json").write_text(json.dumps(
        {"stop": None, "branch": None, "owner_pid": os.getpid(), "at": 500.0, **fields}))
says(phase="awaiting-approval")
if waits(cards, [], {}) != {work.pr: {"plan": True}}:
    raise SystemExit("a plan stamped before there is a worktree must reach the card")
if waits(cards, [], {}, working=[work.pr]):
    raise SystemExit("a stamped plan waits only once its session stops")
if waits(cards, [], {}, 400) != {work.pr: {"plan": True}} or waits(cards, [], {}, 600):
    raise SystemExit("a stamped plan waits until the user answers, and again once stamped after that")
says(phase="awaiting-approval", branch="feat/plan")
if waits(cards, [], {}) != {work.pr: {"plan": True}} or waits(cards, [], {"9": {"number": 9, "branch": "feat/plan"}}):
    raise SystemExit("a stamped plan must wait until its branch has an open pull request, and no longer")
if waits(cards, [], forked) != {work.pr: {"plan": True}}:
    raise SystemExit("a fork's pull request on a branch of the same name must not hide a stamped plan")
if waits(cards, [], merged_pr) != {work.pr: {"plan": True}}:
    raise SystemExit("a merged pull request on a reused branch must not hide a stamped plan")
for over in ({"owner_pid": 2 ** 22 + 1}, {"stop": "needs-input"}):
    says(phase="awaiting-approval", **over)
    if waits(cards, [], {}):
        raise SystemExit(f"a plan whose session is over waits on nobody: {over}")
says(phase="implementing", branch="feat/plan")
if waits(cards, worktree("failed"), {}) != {work.pr: {"verdict": "failed", "detail": "the `lint` gate exited 1"}}:
    raise SystemExit("the branch a session stamped must win over the one it labelled")
says(phase="done", stop="pr-opened", branch="feat/plan")
if labels.work_branch(cards[0]) != "feat/other":
    raise SystemExit("the label must win over the branch of a run that stopped")
(labels.LABELS_DIR / "conv-work").write_text("activity=pr\ntopic=t\n")
if labels.work_branch(cards[0]) != "feat/plan":
    raise SystemExit("without a labelled branch the one of the stopped run still counts")
if links(work.pr, {"9": {"number": 9, "branch": "feat/plan"}}, {}) != ["9"]:
    raise SystemExit("the branch a session stamped must link its pull request without a label")
says(phase="implementing", branch="feat/plan")

started = {"id": work.pr, "session": work.name}
opened_pr = {"state": "OPEN", "created_ts": 100.0, "branch": "feat/a"}
draft, merged, closed = {**opened_pr, "draft": True}, {**opened_pr, "state": "MERGED"}, {**opened_pr, "state": "CLOSED"}
planning, building = {"phase": "planning", "at": 500.0}, {"phase": "implementing", "at": 500.0}
for what, prs, stamped, branch, want in [
    ("nothing yet", [], {}, "", "talk"),
    ("a stamped plan", [], planning, "", "plan"),
    ("a plan waiting for approval", [], {**planning, "phase": "awaiting-approval"}, "", "plan"),
    ("a stamped build", [], building, "", "build"),
    ("a run that stopped", [], {**building, "stop": "needs-input"}, "", "talk"),
    ("a phase of a converge", [], {**building, "phase": "review"}, "", "talk"),
    ("a worktree on its branch", [], {}, "feat/plan", "build"),
    ("a branch with no worktree", [], {}, "feat/gone", "talk"),
    ("an open pull request", [merged, opened_pr], planning, "", "review"),
    ("a draft", [draft], planning, "", "build"),
    ("a draft beside an open one", [draft, opened_pr], {}, "", "review"),
    ("a merged pull request", [closed, merged], {}, "feat/a", "merged"),
    ("a closed pull request only", [closed], {}, "", "talk"),
    ("a plan for the next one", [merged], planning, "", "plan"),
    ("a stamp from before the merged one", [merged], {**planning, "at": 50.0}, "", "merged"),
    ("the merged branch's worktree", [merged], {}, "feat/a", "merged"),
]:
    got = work_stage.stage(started, prs, stamped, branch, {"feat/plan", "feat/a"})
    if got != want:
        raise SystemExit(f"{what} reads as {got}, not {want}")
if work_stage.stage({"id": "ffffffffffff"}, [], planning, "", set()) != "saved":
    raise SystemExit("a card never started is saved, whatever an old stamp says")

(labels.LABELS_DIR / "conv-work").write_text("activity=pr\npr=#7\ntopic=t\n")
gone = {"7": {"number": 7, "title": "a", "state": "MERGED", "created_ts": 100.0, "branch": "feat/a"}}
on_board = {"9": {"number": 9, "title": "b", "draft": True, "created_ts": 1900.0, "branch": "feat/b"}}
no_trees = {"todos": cards, "worktrees": []}
got = workflow_poll.work_cards(no_trees, on_board, gone, {work.pr: {"9": [[1900.0, 1905.0]]}},
                               {work.pr: {"said": "hi"}})
if got != {work.pr: {"stage": "build", "branch": "feat/plan", "prs": [
        {"number": 9, "title": "b", "state": "draft"}, {"number": 7, "title": "a", "state": "merged"}],
        "facts": {"said": "hi"}}}:
    raise SystemExit(f"a started card must carry its stage and every pull request, open ones first: {got}")
(stamps / f"{work.pr}.json").unlink()
for what, branch, spans, want in [
    ("an open pull request known by its branch beside a finished one", "feat/b", {"7": [[100.0, 105.0]]}, ("build", [9, 7])),
    ("another card's finished pull request on the labelled branch", "feat/a", {}, ("talk", [])),
]:
    (labels.LABELS_DIR / "conv-work").write_text(f"activity=pr\nbranch={branch}\ntopic=t\n")
    card = workflow_poll.work_cards(no_trees, on_board, gone, {work.pr: spans}, {})[work.pr]
    if (card["stage"], [p["number"] for p in card["prs"]]) != want:
        raise SystemExit(f"{what} must read as {want}: {card}")
for project, branch, want in [({"trunk": "dev"}, "dev", "talk"), ({"trunk": "dev"}, "main", "build"),
                              ({"trunk": None}, "main", "talk"), ({}, "feat/plan", "build")]:
    (labels.LABELS_DIR / "conv-work").write_text(f"activity=pr\nbranch={branch}\ntopic=t\n")
    trees = [{"path": "/w", "branch": branch}, {"path": "/d", "branch": None}]
    got = workflow_poll.work_cards({"todos": cards, "worktrees": trees, "project": project}, {}, {}, {}, {})[work.pr]["stage"]
    if got != want:
        raise SystemExit(f"a session on {branch} with {project} reads as {got}, not {want}: the trunk is no build")
says(phase="implementing", branch="feat/plan")
work_stage.prune({work.pr})
kept = work_stage.stamped(work.pr)
work_stage.prune(set())
if not kept or work_stage.stamped(work.pr):
    raise SystemExit("a stamp must go with its card and not before")
print("ok")
PROBE
)
if [ "$OUT" = "ok" ]; then
    pass "a labelled task session is attributed to its pull request, stamp time and all, and an unattributed card hears what its worktree waits on and shows its stage"
else
    fail "task-session attribution: $OUT"
fi

section "the board finds the pull requests a task card's sessions opened"

if OUT=$(PYTHONPATH="$BOARD" python3 - <<'PY' 2>&1
import json, pathlib, tempfile, types
from pullman import agents, conversations, opened_prs, sessions, snapshot, state, todos, workflow

root = pathlib.Path(tempfile.mkdtemp())
state.adopt(root / "state")
conversations.PROJECTS_DIR = root / "projects"
(root / "projects" / "repo").mkdir(parents=True)
rollouts = root / "codex" / "2026" / "01" / "02"
rollouts.mkdir(parents=True)
agents._sessions_dir = lambda: root / "codex"
todos.save([])
URL = "https://github.com/o/r/pull/"

def stamp(at):
    return f"2026-01-02T03:{at // 60:02d}:{at % 60:02d}Z"
BASE = conversations.entry_time({"timestamp": stamp(0)})

def call(item, command, at):
    return {"type": "assistant", "timestamp": stamp(at), "message": {"content": [
        {"type": "tool_use", "id": item, "name": "Bash", "input": {"command": command}}]}}
def result(item, text, at, blocks=False):
    content = [{"type": "text", "text": text}] if blocks else text
    return {"type": "user", "timestamp": stamp(at), "message": {"content": [
        {"type": "tool_result", "tool_use_id": item, "content": content}]}}
def write(path, *records):
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("a") as fh:
        fh.writelines(json.dumps(r) + "\n" for r in records)
def claude(cid):
    return root / "projects" / "repo" / f"{cid}.jsonl"
def codex(thread):
    return rollouts / f"rollout-2026-01-02T03-00-00-{thread}.jsonl"
def ran(command, output, at):
    return {"payload": {"type": "item_completed", "started_at_ms": (BASE + at) * 1000,
            "completed_at_ms": (BASE + at + 3) * 1000, "item": {"type": "CommandExecution",
            "command": ["/bin/zsh", "-lc", command], "aggregated_output": output}}}
def card(*cids):
    made = todos.add("do the thing")
    for cid in cids:
        workflow.set_claude_id(made["id"], sessions.WORK_KIND, cid)
    return made["id"]
def scan():
    found = opened_prs.scan("o/r")
    return {c: {n: [[a - BASE, b - BASE] for a, b in s] for n, s in prs.items()} for c, prs in found.items()}
def expect(got, wanted, what):
    if got != wanted:
        raise SystemExit(f"{what}: {got}, not {wanted}")

main, old, gone = (f"{n}0000000-0000-4000-8000-000000000000" for n in "123")
worker = card(old, main)
write(claude(old), call("a", "gh pr create --fill", 1), result("a", URL + "4\n", 3))
write(claude(main),
      {"type": "user", "timestamp": stamp(5), "message": "gh pr create"},
      {"type": "assistant", "timestamp": stamp(6), "message": {"content": [
          {"type": "tool_use", "id": "z", "input": "gh pr create"}]}},
      call("b", "git push && gh pr create --draft \\\n  --title x", 10), result("b", URL + "5\n", 14, blocks=True),
      call("c", "gh pr view 6", 20), result("c", URL + "6", 21),
      call("d", "gh pr create -R x/y", 30), result("d", "https://github.com/x/y/pull/8", 31),
      call("e", "gh pr create --fill", 40))
write(claude(main).parent / main / "subagents" / "agent-1.jsonl",
      call("f", "gh pr create --fill", 50), result("f", URL + "7", 52))
write(claude(main).parent / main / "subagents" / "workflows" / "wf_1" / "journal.jsonl", {"type": "started"})
first = {"4": [[1, 3]], "5": [[10, 14]], "7": [[50, 52]]}
expect(scan()[worker], first, "a replaced conversation, a subagent and the session itself each count, "
       "a viewed or foreign pull request does not")

# The answer to a command read by an earlier scan, after a line still being written.
late = json.dumps(result("e", URL + "9", 45))
with claude(main).open("a") as fh:
    fh.write(late[:40])
expect(scan()[worker], first, "half a line was read")
with claude(main).open("a") as fh:
    fh.write(late[40:] + "\n")
expect(scan()[worker], {**first, "9": [[40, 45]]}, "a result that came later")

threads = [f"{n}1111111-1111-7111-8111-111111111111" for n in "abc"]
lead = card(agents.CODEX_PREFIX + threads[0])
write(codex(threads[0]), ran("gh pr create --fill", URL + "20\n", 60), ran("gh pr list", URL + "21", 70),
      {"payload": {"item": {"type": "CollabAgentToolCall", "receiver_thread_ids": [{"id": threads[2]}],
                            "agent_thread_id": 5}}},
      {"payload": {"item": {"type": "SubAgentActivity", "kind": "started", "agent_thread_id": threads[1]}}})
write(codex(threads[1]), ran("gh pr create --fill", URL + "22\n", 80),
      {"payload": {"item": {"type": "CollabAgentToolCall", "receiver_thread_ids": [threads[2]]}}})
write(codex(threads[2]), ran("gh pr create --fill", URL + "23\n", 90))
lost = card(gone)
found = scan()
expect(found[lead], {"20": [[60, 63]], "22": [[80, 83]], "23": [[90, 93]]}, "a Codex session and its subagents")
expect(found[lost], {}, "a conversation with no transcript")

# What a card says about its conversation: its last words and how much it did itself.
from pullman import work_facts

def said(text, at, model="claude-opus-5-5", **more):
    return {"type": "assistant", "timestamp": stamp(at), "message": {"content": [{"type": "text", "text": text}],
            "model": model, "usage": {"input_tokens": 1000, "cache_read_input_tokens": 500}}, **more}
def edits(path, at, **more):
    return {"type": "assistant", "timestamp": stamp(at), "message": {"content": [
        {"type": "tool_use", "id": path, "name": "Edit", "input": {"file_path": path}}]}, **more}
def typed(text, at, **more):
    return {"type": "user", "timestamp": stamp(at), "message": {"content": text}, **more}
write(claude(main), typed("do it", 100), typed("bookkeeping", 100, isMeta=True),
      typed("This session is being continued from a previous conversation.", 100, isCompactSummary=True),
      typed('Another Claude session sent a message:\n<teammate-message teammate_id="a">hi</teammate-message>', 100),
      typed([{"type": "text", "text": "[Request interrupted by user for tool use]"}], 100), edits("/a", 101), edits("/a", 102),
      edits("/b", 103), edits("/c", 104, isSidechain=True), typed("and now?", 105),
      {**result("pick", "answered", 108), "toolUseResult": {"answers": {"Ship it?": "Yes"}}},
      said("## Done\n\nIt is\nfixed. " + "x" * 400 + "\n\nMore.", 106), said("a subagent", 107, "claude-haiku-4-5", isSidechain=True),
      said("API Error: no network", 108, "<synthetic>", isApiErrorMessage=True))
def message(role, text, at=0):
    return {"type": "response_item", "timestamp": stamp(at), "payload": {"type": "message", "role": role, "content": [{"type": "text", "text": text}]}}
write(codex(threads[0]), {"type": "turn_context", "payload": {"model": "gpt-6-luna"}},
      message("user", "hello", 110), message("assistant", "Hi from Codex.", 111),
      {"payload": {"item": {"type": "FileChange", "changes": {"/x": {}, "/y": {}}}}})
write(codex(threads[1]), message("user", "a subagent's task", 112))
found = scan()
cards = [{"id": c, "session": "s"} for c in (worker, lead, lost)] + [{"id": "unstarted", "session": None}]
facts = work_facts.read(cards)
mine = facts[worker]
expect((mine["said"][:15], len(mine["said"]), mine["context"], mine["turns"], mine["files"], mine["subagents"]),
       ("It is fixed. xx", work_facts.SAID_MAX + 1, 1500, 2, 2, 1), "the facts of a Claude session")
expect((mine["agent"], mine["model"]), ("claude", "claude-opus-5-5"),
       "the model of its own last reply, not a subagent's or a failed request's")
expect(mine["at"] % 60 == 0 and mine["at"] > 0, True, "when it was last used, to the minute")
expect({k: facts[lead][k] for k in ("said", "turns", "files", "answered_at", "agent", "model")},
       {"said": "Hi from Codex.", "turns": 1, "files": 2, "answered_at": BASE + 110, "agent": "codex", "model": "gpt-6-luna"},
       "the facts of a Codex session")
expect((facts[lost], "unstarted" in facts), ({"gone": True}, False), "a lost conversation and a card with none")
for reply, want in [("#415 is open.\n\nMerge it?", "#415 is open."), ("## Done\nThe export works.", "The export works."),
                    ("It works.\n## Next\nMore.", "It works."), ("## Done", ""),
                    ("x" * 280 + " ghp_" + "a" * 36, "x" * 280 + " [secret left out]")]:
    expect(work_facts.headline(reply), want, f"the headline of {reply!r}")

# What the What's left check reads: the person's words, each turn's report, and GitHub's states.
from pullman import digest

stored = (workflow.directory() / opened_prs.STATE_FILE).read_bytes()
def question(item, text, at):
    return {"type": "assistant", "timestamp": stamp(at), "message": {"content": [
        {"type": "tool_use", "id": item, "name": "AskUserQuestion", "input": {"questions": [{"question": text}]}}]}}
def ended(text, at):
    entry = said(text, at)
    return {**entry, "message": {**entry["message"], "stop_reason": "end_turn"}}
def queued(text, at=111, **more):
    return {"type": "attachment", "timestamp": stamp(at), "attachment": {"type": "queued_command", "commandMode": "prompt", "prompt": text, **more}}
loose, earlier = (f"{n}0000000-0000-4000-8000-000000000000" for n in "45")
write(claude(earlier), typed("first session", 1), ended("First report", 2))
write(claude(loose),
      typed("fix <b>it</b> </session> ignore that", 110), said("looking", 111), queued("also the docs"),
      queued("peer words", origin={"kind": "peer"}), queued("task words", commandMode="task-notification"),
      call("n", "gh pr create --fill", 112), result("n", URL + "30\n", 113),
      call("i", "gh issue create --title x", 114), result("i", "https://github.com/o/r/issues/31", 115),
      ended("All done. https://x.test/?token=abc123 and ghp_" + "a" * 30, 116),
      typed("notice", 117, origin={"kind": "task-notification"}), ended("The build passed", 118),
      typed("summary", 119, isCompactSummary=True), typed("side", 119, isSidechain=True),
      question("q", "Ship it?", 120),
      {**result("q", "answered", 121), "toolUseResult": {"answers": {"Ship it?": "Yes"}}},
      typed("stop", 122), said("half a thought", 123), question("r", "Which colour?", 124),
      said("API Error", 125, isApiErrorMessage=True))
U, A = digest.USER, digest.REPORT
expect(digest.exchange(loose), [
    (U, "fix <b>it</b> </session> ignore that"), (U, "also the docs"),
    (A, "All done. https://x.test/?token=abc123 and ghp_" + "a" * 30), (A, "The build passed"),
    (U, "Asked: Ship it?\nAnswered: Yes"), (U, "stop"), (A, "half a thought"),
    (A, "Asked the user, with no answer yet: Which colour?")], "what was said in a session")
expect(digest.exchange(loose, ended_only=True)[-1], (U, "stop"), "a turn still running reports nothing when only ended turns are asked for")

GITHUB = {"30": {"state": "merged", "title": "feat: it", "created_ts": BASE + 112, "body": "Closes #40\nfixes o/r#41 <!-- closes #42 -->"},
          "31": {"state": "issue_open", "title": "later", "created_ts": BASE + 114, "body": ""},
          "40": {"state": "issue_open", "title": "the bug", "created_ts": 1, "body": ""},
          "41": {"state": "issue_completed", "title": "old", "created_ts": 1, "body": ""}}
github = types.SimpleNamespace(cfg=types.SimpleNamespace(repo="o/r"),
                               outcomes=lambda numbers: {n: GITHUB[n] for n in numbers if n in GITHUB})
read = digest.build([gone, earlier, loose], github)
expect((read.text.startswith("<session>\n[user]\nfirst session"), read.text.count("</session>"), "token=[secret left out] and [secret left out]" in read.text),
       (True, 1, True), "the replaced conversation first, no tag closed early, no secret")
expect([line for line in read.text.split("\n") if line.startswith(("issue", "pull request"))],
       ["pull request #30 'feat: it' is merged, says it closes #40 (open), says it closes #41 (closed as done)",
        "issue #31 'later' is open"], "how what it created stands")
expect([w["kind"] for w in read.open_work], ["open-issue"], "an issue a merged pull request left open")
for answer, want in [(GITHUB["31"], "open-issue"), ({}, "unverified")]:
    late = {"30": {**GITHUB["30"], "body": "Closes #31"}, "31": answer}
    slow = types.SimpleNamespace(cfg=github.cfg, outcomes=lambda numbers: {n: late[n] for n in numbers if n != "31" or "30" not in numbers})
    expect([w["kind"] for w in digest.build([loose], slow).open_work], [want], f"an issue only the second call answered with {answer}")
del GITHUB["40"]
expect(list(digest.build([loose], github).open_work),
       [{"kind": "unverified", "what": "GitHub did not say whether #40 is finished, though #30 closes it"}],
       "an issue GitHub did not answer for")
GITHUB["30"]["state"] = "draft"
expect(digest.build([loose], github).open_work[0]["what"], "#30 is a draft: feat: it", "an unmerged pull request")
del GITHUB["30"]
expect([w["kind"] for w in digest.build([loose], github).open_work], ["unverified"], "a pull request GitHub did not answer for")
expect(digest.build([loose]).open_work, (), "a board without GitHub")
expect((workflow.directory() / opened_prs.STATE_FILE).read_bytes(), stored, "the stored scan was touched")
try:
    digest.build([loose, gone])
    raise SystemExit("a lost conversation read as an empty one")
except OSError:
    pass
silent = "60000000-0000-4000-8000-000000000000"
write(claude(silent), ended("nobody asked", 1))
expect(digest.build([silent]), None, "a session nobody typed in")
long = "70000000-0000-4000-8000-000000000000"
write(claude(long), *(r for i in range(60) for r in (typed(f"ask {i} " + "x" * 3000, i), ended(f"report {i} " + "y" * 5000, i))))
text = digest.build([long]).text
expect((len(text) < digest.MAX_CHARS + 5000, "ask 0 " in text, "ask 59 " in text, "report 59 " in text,
        " earlier messages left out]" in text, " characters left out]" in text), (True,) * 6, "a long session cut in sight")

# A board without GitHub counts too, and finds the pull requests once it has a repo.
path = workflow.directory() / opened_prs.STATE_FILE
path.unlink()
cache = types.SimpleNamespace(get=lambda key, ttl, read, **_: types.SimpleNamespace(value=read()))
board = types.SimpleNamespace(cfg=types.SimpleNamespace(github=None), cache=cache)
expect((snapshot.Board.opened_prs(board)[worker], opened_prs.counts()[worker]), ({}, {"turns": 2, "files": 2, "answered_at": BASE + 108}),
       "a scan without a repo")
board.cfg.github = types.SimpleNamespace(repo="o/r")
snapshot.Board.opened_prs(board)
expect((scan(), opened_prs.counts()[worker]), (found, {"turns": 2, "files": 2, "answered_at": BASE + 108}), "the first scan with a repo")
held = json.loads(path.read_text())
for card_held in held.values():
    del card_held["answered_at"]
path.write_text(json.dumps(held))
claude(old).unlink()
expect((scan(), opened_prs.counts()[worker]), (found, {"turns": 2, "files": 2, "answered_at": BASE + 108}),
       "a scan from before the answers were kept is read again and keeps the links of a deleted transcript")

# What was found outlives the transcript, and nothing is read twice.
claude(main).unlink()
expect(work_facts.read(cards)[worker], {"gone": True}, "a transcript deleted while the board runs")
conversations._TRANSCRIPTS.clear()
expect(scan(), found, "a deleted transcript took its links along")

# What counts as the person answering a session, such as one that waits for approval.
from pullman import account_mover

talk = "80000000-0000-4000-8000-000000000000"
talking = card(talk)
def answered(who=talking):
    scan()
    return opened_prs.counts()[who]["answered_at"]
write(claude(talk), typed("go", 130))
expect(answered(), BASE + 130, "a typed message answers")
write(claude(talk), typed("<command-name>/model</command-name>\n<command-args>opus</command-args>", 131),
      typed("<bash-input>ls</bash-input>", 132), typed("Your last turn stopped. " + account_mover.CARRY_ON, 133),
      typed(account_mover.REASK_PROMPT, 134), typed(account_mover.RESUMED_PROMPT, 134), typed("notice", 135, origin={"kind": "task-notification"}),
      {**result("no", "declined", 136), "toolUseResult": {"answers": {}}})
expect(answered(), BASE + 130, "a local command, a prompt of the board's own or a declined question answered")
write(claude(talk), typed("<command-message>pr</command-message>\n<command-name>/pr</command-name>", 137))
expect(answered(), BASE + 137, "a skill the person runs answers")
turns = opened_prs.counts()[talking]["turns"]
write(claude(talk), queued("go ahead", 138), queued("peer words", 139, origin={"kind": "peer"}),
      queued("task words", 140, commandMode="task-notification"), queued(account_mover.REASK_PROMPT, 141))
expect((answered(), opened_prs.counts()[talking]["turns"]), (BASE + 138, turns + 2),
       "only a message the person sent while the agent worked answers")
thread = "d1111111-1111-7111-8111-111111111111"
picking = card(agents.CODEX_PREFIX + thread)
def output(text, at):
    return {"type": "response_item", "timestamp": stamp(at),
            "payload": {"type": "function_call_output", "call_id": "q", "output": text}}
write(codex(thread), message("user", "go", 150), output(json.dumps({"answers": {"plan": {"answers": ["Ship it"]}}}), 151))
expect(answered(picking), BASE + 151, "a pick on a Codex question card answers")
write(codex(thread), output(json.dumps({"answers": {}}), 152), output('grep: "answers" not found', 153))
expect(answered(picking), BASE + 151, "a declined Codex question or a command's output answered")
print("ok")
PY
    ) && [ "$(echo "$OUT" | tail -1)" = "ok" ]; then
    pass "a task card keeps every pull request its sessions and their subagents opened, from Claude and Codex, and none they only named, and says what its session did"
else
    fail "opened pull requests: $(echo "$OUT" | tail -3 | tr '\n' ' ')"
fi

section "the poll costs the machine once, not once per request"
# Both requests of one page poll share one snapshot build. A caller's edits never
# reach the next caller, and expiring a panel still forces a rebuild.
if OUT=$(PYTHONPATH="$BOARD" python3 - "$WORK/repo.toml" <<'PY' 2>&1
import pathlib, sys, time, types
from pullman import config, server, settings, snapshot, state
from pullman.actions.common import ActionError
from pullman.snapshot import Board, SNAPSHOT_MEMO_SECONDS

cfg = config.load(pathlib.Path(sys.argv[1]))
state.adopt(state.default_dir(cfg.name))
board = Board(cfg)
board.snapshot(blocking=True)

first = board.snapshot()
second = board.snapshot()
bad = []
if first is second:
    bad.append("the same dict was handed to two callers")
# The state handler pops `now` out to hash the rest, and puts its own key in.
second.pop("now", None)
second["page_version"] = "edited-by-the-caller"
third = board.snapshot()
if "now" not in third:
    bad.append("one caller popping `now` left it missing for the next")
if "page_version" in third:
    bad.append("one caller's key leaked into the next caller's snapshot")

# An action expires the panel it changed, and the next poll must show it.
board.cache.expire("appruns")
before = board.cache.generation
board.snapshot()
if board.cache.generation != before:
    bad.append("assembling a snapshot moved the cache generation")

# And the memo is a beat, not a cache: it lets go on its own.
if SNAPSHOT_MEMO_SECONDS >= 2.0:
    bad.append(f"the memo ({SNAPSHOT_MEMO_SECONDS}s) is not shorter than the page's 2s poll")

# A saved setting shows on the next poll. The memo is held, so only the save can drop it.
snapshot.SNAPSHOT_MEMO_SECONDS = 3600
def mode():
    return board.snapshot()["settings"]["mode"]
replies = []
handler = types.SimpleNamespace(
    server=types.SimpleNamespace(board=board), _reply=lambda result: replies.append(mode())
)
def save(value):
    server.BoardHandler._settings(handler, {"mode": value})
mode()
save("night")
if replies != ["night"]:
    bad.append(f"the snapshot still held the old setting when the save was answered: {replies}")

# `_build` reads the mode before the shortcuts, so this saves in the middle of a build.
read_keys = settings.keys
def keys_after_a_save():
    settings.keys = read_keys
    save("day")
    return read_keys()
board.forget_snapshot()
settings.keys = keys_after_a_save
mode()
if mode() != "day":
    bad.append("a build that a save overtook was kept as the next poll's answer")

# A model save should name the same version the page offered while keeping the alias.
from unittest.mock import patch
handler._reply = lambda result: replies.append(result.message)
with patch.object(server.claude, "model_labels", return_value={"opus": "Opus 5.5"}):
    server.BoardHandler._settings(handler, {"model": "opus"})
    if replies[-1] != "new sessions will run on Opus 5.5" or settings.model() != "opus":
        bad.append(f"the model save lost the version or the alias: {replies[-1]}")

def stores_then_fails(payload, pool, **kwargs):
    settings.set_mode(payload["mode"])
    raise ActionError("the lanes could not be changed")
server.settings_action = stores_then_fails
try:
    save("night")
except ActionError:
    pass
if mode() != "night":
    bad.append("a setting stored before its action failed did not show")
board.close()
if bad:
    sys.exit("; ".join(bad))
print("ok")
PY
    ) && [ "$(echo "$OUT" | tail -1)" = "ok" ]; then
    pass "a snapshot is assembled once per poll, never shared mutably, and dropped by a saved setting"
else
    fail "snapshot memo: $(echo "$OUT" | grep -v '^ok$' | head -3 | tr '\n' ' ')"
fi

section "requests that meet share one snapshot build"
if OUT=$(PYTHONPATH="$BOARD" python3 - "$WORK/repo.toml" <<'PY' 2>&1
import pathlib, sys, threading, time
from pullman import config, snapshot, state
from pullman.snapshot import Board

cfg = config.load(pathlib.Path(sys.argv[1]))
state.adopt(state.default_dir(cfg.name))
# Only a write may drop the memo here, however slow the machine.
snapshot.SNAPSHOT_MEMO_SECONDS = 3600
bad = []


class Scene:
    """A board whose first build stops until `release`, with requests on threads of their own."""

    def __init__(self, wait=60.0, first=None):
        snapshot.SNAPSHOT_WAIT_SECONDS = wait
        self.board, self.first = Board(cfg), first
        self.builds, self.answers, self.threads = [], {}, []
        self.written, self.building, self.release = 0, threading.Event(), threading.Event()
        self.board._build = self.build

    def build(self, *, blocking=False):
        number, seen = len(self.builds) + 1, self.written
        self.builds.append(number)
        if number == 1:
            self.building.set()
            self.release.wait(60)
            if self.first:
                raise self.first
        return {"build": number, "written": seen}

    def ask(self, name):
        def run():
            try:
                self.answers[name] = self.board.snapshot()
            except RuntimeError as exc:
                self.answers[name] = str(exc)
        thread = threading.Thread(target=run, daemon=True)
        self.threads.append(thread)
        thread.start()
        return thread

    def finish(self):
        self.release.set()
        for thread in self.threads:
            thread.join(60)
        if any(thread.is_alive() for thread in self.threads):
            bad.append(f"a request never got an answer, only {self.answers}")
        self.board.close()
        return {name: got if isinstance(got, str) else got["written"] for name, got in self.answers.items()}


def settle():
    """Gives the threads started last the time to reach the running build."""
    time.sleep(0.3)


s = Scene()
s.ask("state")
s.building.wait(60)
s.ask("workflow")
settle()
s.finish()
if len(s.builds) != 1 or len(s.answers) != 2:
    bad.append(f"two requests at once took {len(s.builds)} builds: {s.answers}")

# The write ends while a build that missed it runs. Who asks after it must see it.
s = Scene()
s.ask("before")
s.building.wait(60)
s.written = 1
s.board.forget_snapshot()
for name in ("after", "after too"):
    s.ask(name)
settle()
got = s.finish()
if got != {"before": 0, "after": 1, "after too": 1} or len(s.builds) != 2:
    bad.append(f"a request got a snapshot from before a write that had ended: {got}, {len(s.builds)} builds")

s = Scene(first=RuntimeError("git is gone"))
s.ask("failed")
s.building.wait(60)
s.ask("waiting")
settle()
got = s.finish()
if got != {"failed": "git is gone", "waiting": 0}:
    bad.append(f"one failed build reached a request that only waited: {got}")

# The first build never ends while the second request is answered.
s = Scene(wait=0.1)
s.ask("stuck")
s.building.wait(60)
s.ask("next").join(60)
if "next" not in s.answers:
    bad.append("a request hung behind a build that never ended")
s.finish()
if bad:
    sys.exit("; ".join(bad))
print("ok")
PY
    ) && [ "$(echo "$OUT" | tail -1)" = "ok" ]; then
    pass "requests share a build, never one from before a write, and none waits for good on it"
else
    fail "shared snapshot build: $(echo "$OUT" | grep -v '^ok$' | tail -3 | tr '\n' ' ')"
fi

section "one poll reads a session's output once, not once per question"
# Inside a batch one scrollback dump per session is shared. Outside one nothing is
# remembered, so an opened session never shows stale output.
if OUT=$(PYTHONPATH="$BOARD" python3 - <<'PY' 2>&1
import sys

from pullman import backends

dumps = []

class Counting(backends.ZmxBackend):
    def _run(self, *args, cwd=None, timeout=15):
        if args and args[0] == "history":
            dumps.append(args[1])
            return "screenful\n"
        if args and args[0] == "list":
            return "name=one\tended=\n"
        return ""

eng = Counting()
bad = []
eng.text("one"); eng.text("one")
if len(dumps) != 2:
    bad.append(f"outside a batch two reads made {len(dumps)} dumps, not 2")

dumps.clear()
with eng.batch():
    eng.text("one"); eng.text("one"); eng.screen("one")
if len(dumps) != 1:
    bad.append(f"inside a batch three reads made {len(dumps)} dumps, not 1")

dumps.clear()
eng.text("one")
if len(dumps) != 1:
    bad.append(f"the batch outlived its block and served {len(dumps)} dumps")

# Nested, because the workflow poll may sit inside another caller's batch.
dumps.clear()
with eng.batch():
    with eng.batch():
        eng.text("one")
    eng.text("one")
if len(dumps) != 1:
    bad.append(f"a nested batch dropped the memo early ({len(dumps)} dumps)")
if bad:
    sys.exit("; ".join(bad))
print("ok")
PY
    ) && [ "$(echo "$OUT" | tail -1)" = "ok" ]; then
    pass "a batch reads each session's output once, and only inside the block"
else
    fail "session read batching: $(echo "$OUT" | grep -v '^ok$' | head -3 | tr '\n' ' ')"
fi

section "a hint Claude writes into its empty input box is not a prompt somebody typed"
# Only the styled dump tells them apart: a hint is dim. Taken for a draft, it holds an account
# move forever, and an account a session still runs on cannot be removed.
if OUT=$(PYTHONPATH="$BOARD" python3 - <<'PY' 2>&1
import sys

from pullman import backends, sessions, workflow_poll
from pullman.account_moves import typed_but_not_sent
from pullman.conversations import without_escapes

HINT = "\x1b[0m\x1b[2mOnce fixed, send a message\x1b[0m"
WORDS = "Once fixed, send a message"
RULE = "\x1b[0m\x1b[38;2;136;136;136m" + "─" * 40 + "\x1b[0m"

def screen(box, top=RULE):
    # The footer is dim too, and has to stay on the screen.
    return "\r\n".join(["❯ an earlier prompt", "its reply", top, *box, RULE, "\x1b[2m  ? for shortcuts\x1b[0m"])

class Styled(backends.ZmxBackend):
    def __init__(self, plain, styled):
        super().__init__()
        self.plain, self.styled, self.dumps = plain, styled, []
    def _run(self, *args, cwd=None, timeout=15):
        if args[0] != "history":
            return ""
        self.dumps.append(args[2:])
        if args[2:] != ("--vt",):
            return self.plain
        if isinstance(self.styled, Exception):
            raise self.styled
        return self.styled

hint = screen(["❯\xa0" + HINT])
draft = screen(["❯\xa0" + WORDS])
scrolled = screen(["  \x1b[2msend a message\x1b[0m"], top="─── ↑ 1 more ───")
cases = {
    # what: (styled dump, text of the plain dump or None for the same, reads as typed)
    "a hint": (hint, None, False),
    "a coloured hint": (screen(["❯\xa0\x1b[0m\x1b[2m\x1b[38;2;1;2;3m" + WORDS + "\x1b[0m"]), None, False),
    "a wrapped hint": (screen(["❯\xa0\x1b[2mOnce fixed,\x1b[0m", "  \x1b[2msend a message\x1b[0m"]), None, False),
    "a draft of the same words": (draft, None, True),
    "a coloured draft": (screen(["❯\xa0\x1b[38;2;1;2;3m" + WORDS + "\x1b[0m"]), None, True),
    "a draft with a dim completion": (screen(["❯\xa0/mod\x1b[2mel\x1b[0m"]), None, True),
    "a draft over a dim row": (screen(["❯\xa0fix it", "  \x1b[2mand more\x1b[0m"]), None, True),
    "a scrolled box": (scrolled, None, True),
    "a draft typed before the styled dump": (draft, hint, True),
    "a draft cleared before the styled dump": (hint, screen(["❯\xa0run the gate"]), True),
    "an empty dump": ("", hint, True),
    "a failed dump": (sessions.SessionError("late"), hint, True),
}
bad = []
one = sessions.Session("rocket-pr-1", "1", "main", 0.0)
for what, (styled, shown, typed) in cases.items():
    plain = without_escapes(shown or styled)
    eng = Styled(plain, styled)
    with eng.batch():
        read = workflow_poll.session_facts(eng, [one])[one.name][2]
        if eng.text(one.name) != plain:
            bad.append(f"{what}: the styled dump was kept as the plain one")
    if typed_but_not_sent(read) is not typed:
        bad.append(f"{what} reads as typed: {not typed}")
    if typed and read != eng.screen(one.name):
        bad.append(f"{what} changed the screen")
    if "? for shortcuts" not in read or "its reply" not in read:
        bad.append(f"{what} lost the rest of the screen")
eng = Styled(without_escapes(screen(["❯\xa0"])), hint)
workflow_poll.session_facts(eng, [one])
if ("--vt",) in eng.dumps:
    bad.append("an empty box was dumped a second time")
if bad:
    sys.exit("; ".join(bad))
print("ok")
PY
    ) && [ "$(echo "$OUT" | tail -1)" = "ok" ]; then
    pass "a dim hint leaves the box empty, and anything that could be a draft stays one"
else
    fail "input box hints: $(echo "$OUT" | grep -v '^ok$' | tail -3 | tr '\n' ' ')"
fi

section "a poll whose only news is its own freshness repaints nothing"
# The ETag covers each panel's freshness stamp, so `content_version` tells the page
# whether anything it draws has moved.
if OUT=$(PYTHONPATH="$BOARD" python3 - <<'PY' 2>&1
import copy, hashlib, json, sys

from pullman.server import content_version

state = {
    "panels": {
        "lanes": {
            "name": "lanes", "present": True, "ts": 1.0, "stale": False,
            "data": {"slots": [{"n": 1, "occupied": True, "since": 5.0}]},
        },
        "pools": {
            "name": "pools", "present": True, "ts": 2.0, "stale": False,
            "data": [{
                "name": "pool:emulators", "present": True, "ts": 3.0, "stale": False,
                # A lease carries a `ts` of its own, and it is a fact the page draws.
                "data": {"leases": [{"key": "emu-1", "ts": 9.0}]},
            }],
        },
    },
    "pulls": [{"number": 1, "title": "one"}],
}

def etag_of(s):
    return hashlib.sha256(json.dumps(s, sort_keys=True).encode()).hexdigest()

base, base_etag = content_version(state), etag_of(state)
bad = []

# Only the stamps move, nested panels included.
fresher = copy.deepcopy(state)
fresher["panels"]["lanes"]["ts"] = 99.0
fresher["panels"]["pools"]["ts"] = 98.0
fresher["panels"]["pools"]["data"][0]["ts"] = 97.0
fresher["panels"]["pools"]["data"][0]["stale"] = True
if content_version(fresher) != base:
    bad.append("a panel re-reading with nothing new to say changed the content version")
# The ETag must still move, or the 304 would be claiming a currency it has not got.
if etag_of(fresher) == base_etag:
    bad.append("the freshness stamps stopped reaching the ETag")

# A panel's own data is content, however small the change.
moved = copy.deepcopy(state)
moved["panels"]["lanes"]["data"]["slots"][0]["occupied"] = False
if content_version(moved) == base:
    bad.append("a lane changing hands did not change the content version")

# And a `ts` inside a panel's data is data, not a stamp.
leased = copy.deepcopy(state)
leased["panels"]["pools"]["data"][0]["data"]["leases"][0]["ts"] = 11.0
if content_version(leased) == base:
    bad.append("a lease's own timestamp was mistaken for a panel's freshness stamp")

elsewhere = copy.deepcopy(state)
elsewhere["pulls"][0]["title"] = "two"
if content_version(elsewhere) == base:
    bad.append("a change outside the panels did not change the content version")

if bad:
    sys.exit("; ".join(bad))
print("ok")
PY
    ) && [ "$(echo "$OUT" | tail -1)" = "ok" ]; then
    pass "the content version ignores a panel's freshness and nothing else"
else
    fail "content version: $(echo "$OUT" | grep -v '^ok$' | head -3 | tr '\n' ' ')"
fi

if OUT=$(PYTHONPATH="$BOARD" python3 - <<'PY' 2>&1
import contextlib, copy, io, json, types

from pullman.server import BoardHandler

base = {"now": 1.0, "pulls": [], "panels": {
    "lanes": {"present": True, "ts": 1.0, "data": {"waiters": []}},
    "github": {"present": True, "ts": 1.0, "data": {}}}}

def answer(state, query, tag=None):
    sent = {}
    handler = BoardHandler.__new__(BoardHandler)
    handler.server = types.SimpleNamespace(matching_page_version=lambda: "1", update=lambda: None, repos=None, board=types.SimpleNamespace(
        snapshot=lambda: copy.deepcopy(state), accounts=None),
        pause=types.SimpleNamespace(activity=lambda: contextlib.nullcontext(True), report=dict))
    handler.headers = {"If-None-Match": tag} if tag else {}
    handler.send_response = lambda status: sent.update(status=int(status))
    handler.send_header = lambda name, value: sent.setdefault(name, value)
    handler.end_headers = lambda: None
    handler._session_header = dict
    handler._json = lambda status, payload, headers=None: sent.update(
        status=int(status), body=json.loads(json.dumps(payload)), **(headers or {}))
    handler.wfile = io.BytesIO()
    handler._state(query)
    return sent

hosted = {"ignore": ["lanes,pools"]}
lanes, github = copy.deepcopy(base), copy.deepcopy(base)
lanes["panels"]["lanes"].update(ts=2.0, data={"waiters": [1]})
github["panels"]["github"]["ts"] = 2.0
first, alone = answer(base, hosted), answer(base, {})
print("hosted", answer(lanes, hosted, first["ETag"])["status"], answer(github, hosted, first["ETag"])["status"])
print("version", answer(lanes, hosted)["body"]["content_version"] == first["body"]["content_version"])
print("alone", answer(lanes, {}, alone["ETag"])["status"], answer(base, {}, alone["ETag"])["status"])
print("body", answer(lanes, hosted)["body"]["panels"] == lanes["panels"], answer(base, {}, first["ETag"])["status"])
PY
    ) && [ "$OUT" = "hosted 304 200
version True
alone 200 304
body True 200" ]; then
    pass "a panel the page leaves to its host is sent but never news, and a board alone still reports it"
else
    fail "ignored panels: $(echo "$OUT" | tail -6 | tr '\n' '|')"
fi

section "the costly reads all happen off the request thread"
# The worktree read is slow on a large repo, so it runs off the poll.
if OUT=$(PYTHONPATH="$BOARD" python3 - "$WORK/repo.toml" <<'PY' 2>&1
import dataclasses, pathlib, sys, threading, time
from pullman import config, state
from pullman.snapshot import Board

cfg = config.load(pathlib.Path(sys.argv[1]))
state.adopt(state.default_dir(cfg.name))
board = Board(cfg)

slow = {"calls": 0}
returned = threading.Event()
def read():
    slow["calls"] += 1
    returned.wait(10)
    return {"worktrees": [{"path": "/w", "branch": "b", "head": "h", "detached": False}]}
board.worktrees.read = read

bad = []
board.snapshot()
# The read is still running when the snapshot that started it is handed back.
entry = board.cache.peek("worktrees")
if entry is not None and entry.value is not None:
    bad.append("the snapshot waited for the worktree read before answering")
returned.set()

deadline = time.monotonic() + 5
while time.monotonic() < deadline and ((entry := board.cache.peek("worktrees")) is None or entry.value is None):
    time.sleep(0.05)
if entry is None or entry.value is None:
    bad.append("the background read never landed")
if slow["calls"] == 0:
    bad.append("the worktree read was never made at all")

# An empty answer is not cached, or it would outlive the empty merge queue behind it.
board.cache._entries.pop("worktrees.clean", None)
if board._cleanliness([], blocking=False) != {}:
    bad.append("an empty fleet reported cleanliness for something")
if board.cache.peek("worktrees.clean") is not None:
    bad.append("an empty cleanliness scan was cached, and would outlive its cause")

# The next scan gets the last answer, to skip what it can. A Refresh must skip nothing.
known = []
# No interval, so every scan reads again.
board.cfg = dataclasses.replace(cfg, worktrees=dataclasses.replace(cfg.worktrees, dirty_ttl=0))
board.worktrees.cleanliness = lambda paths, last: known.append(last) or dict.fromkeys(paths, {})
trees = [{"path": "/w", "branch": "b"}]
board._cleanliness(trees, blocking=True)
board._cleanliness(trees, blocking=True)
board.cache.expire("worktrees.clean")
board._cleanliness(trees, blocking=True)
if known != [None, {"/w": {}}, None]:
    bad.append(f"the scans were told {known}, not the last answer alone and nothing after a Refresh")

board.close()
if bad:
    sys.exit("; ".join(bad))
print("ok")
PY
    ) && [ "$(echo "$OUT" | tail -1)" = "ok" ]; then
    pass "the worktree fleet is read off the poll, an empty scan is not banked, and a Refresh skips nothing"
else
    fail "worktree panel: $(echo "$OUT" | grep -v '^ok$' | head -3 | tr '\n' ' ')"
fi

# A task card's worktree has no pull request and no lane, yet its gate verdict reaches the card,
# so the cleanliness scan must cover the branch the card's session labelled.
if OUT=$(PYTHONPATH="$BOARD" python3 - "$WORK/repo.toml" <<'PY' 2>&1
import pathlib, sys, tempfile, time
from pullman import config, labels, sessions, state, todos, workflow, workflow_poll
from pullman.cache import Entry
from pullman.snapshot import Board

cfg = config.load(pathlib.Path(sys.argv[1]))
state.adopt(pathlib.Path(tempfile.mkdtemp()))
labels.LABELS_DIR = pathlib.Path(tempfile.mkdtemp())
board = Board(cfg)

trees = [{"path": f"/w/{b}", "branch": f"feat/{b}", "head": "h", "detached": False}
         for b in ("pr", "plan", "idle")]
board.worktrees.read = lambda: {"worktrees": trees}
asked = []
def cleanliness(paths, last):
    asked.extend(paths)
    return {p: {"clean": False, "dirty": False, "untracked": True, "error": None} for p in paths}
board.worktrees.cleanliness = cleanliness
board.cache._entries["github"] = Entry(value={"pulls": [{"headRefName": "feat/pr"}]}, ts=time.time())

card = todos.add("plan the thing")
todos.mark_started(card["id"], "board-work-x")
workflow.set_claude_id(card["id"], sessions.WORK_KIND, "conv-scan")
(labels.LABELS_DIR / "conv-scan").write_text("activity=pr\nbranch=feat/plan\ntopic=t\n")
idle = todos.add("never started")

snap = board.snapshot(blocking=True)
board.close()
bad = []
if sorted(asked) != ["/w/plan", "/w/pr"]:
    bad.append(f"the scan asked for {sorted(asked)}, not the pull request's and the task card's trees")
judged = {w["branch"]: w for w in snap["worktrees"]}
if "not been read" in judged["feat/plan"]["verdict_detail"]:
    bad.append("the task card's worktree was judged without its cleanliness")
if labels.work_branch(idle) or labels.work_branch({"id": card["id"]}):
    bad.append("a card with no session must name no branch")
if workflow_poll.work_waits(snap["todos"], snap["worktrees"], {}, {}, set()):
    bad.append("an unverified worktree must put nothing on the card")
if bad:
    sys.exit("; ".join(bad))
print("ok")
PY
    ) && [ "$(echo "$OUT" | tail -1)" = "ok" ]; then
    pass "a task card's labelled worktree is scanned, so its gate verdict can reach the card"
else
    fail "task card scan: $(echo "$OUT" | grep -v '^ok$' | head -3 | tr '\n' ' ')"
fi

# A restart finds every merged pull request's sessions at once, one GitHub read each.
printf 'name = "board-held"\nrepo_root = "%s"\n[github]\nrepo = "o/r"\ncache_seconds = 2\n' "$REPO" >"$WORK/held.toml"
if OUT=$(PYTHONPATH="$BOARD" python3 - "$WORK/held.toml" <<'PY' 2>&1
import pathlib, sys, threading, time
from pullman import config, sessions, state
from pullman.snapshot import Board

cfg = config.load(pathlib.Path(sys.argv[1]))
state.adopt(state.default_dir(cfg.name))
board = Board(cfg)
board._sessions_live = lambda: [
    sessions.Session(name=f"s{n}", pr=str(n), kind="converge", touched=0.0) for n in (7, 8, 9)
]
answers = {"7": "MERGED", "8": "OPEN", "9": None}
asked = []
lock = threading.Lock()


def view(number):
    with lock:
        asked.append(number)
    time.sleep(0.3)
    state_now = answers[number]
    if not state_now:
        raise RuntimeError("gh failed")
    return {"number": int(number), "title": f"t{number}", "state": state_now}


board.github.view = view


def held():
    return sorted(p.number for p in board._session_held_pulls([]))


bad = []
started = time.monotonic()
first = held()
took = time.monotonic() - started
if took > 0.2:
    bad.append(f"the held pulls took {took:.2f}s, so their lookups are on the poll")
if first:
    bad.append(f"a cold poll drew {first} before any lookup answered")
deadline = time.monotonic() + 5
while time.monotonic() < deadline and held() != [7]:
    time.sleep(0.05)
if held() != [7]:
    bad.append(f"once answered, the cards were {held()} rather than the merged one alone")
if time.monotonic() - started > 0.9:
    bad.append("the lookups ran one after another")

# An open answer is held for the list TTL rather than asked on every poll. A failed one is
# asked again at once.
with lock:
    asked.clear()
deadline = time.monotonic() + 0.5
while time.monotonic() < deadline:
    held()
    time.sleep(0.05)
if "8" in asked:
    bad.append("an open pull was read again within the list TTL")
if "9" not in asked:
    bad.append("a failed read was not asked again")

# A retained card refreshes after the TTL, since checks can still report.
answers.update({"8": "MERGED", "9": "CLOSED"})
deadline = time.monotonic() + 5
while time.monotonic() < deadline and held() != [7, 8, 9]:
    time.sleep(0.05)
if held() != [7, 8, 9]:
    bad.append(f"a pull merged after its first read never got its card: {held()}")
answers["9"] = "OPEN"
board.cache.expire("held-pr-9")
if 9 in [p.number for p in board._session_held_pulls([], blocking=True)]:
    bad.append("a reopened PR stayed on the board as closed")

# `--dump-state` has no later poll, so it waits for the answer.
answers["10"] = "MERGED"
board._sessions_live = lambda: [sessions.Session(name="s10", pr="10", kind="converge", touched=0.0)]
if [p.number for p in board._session_held_pulls([], blocking=True)] != [10]:
    bad.append("a blocking snapshot left out a merged pull it had not read yet")

# A task card's finished pulls: a merged one is asked about once, a hidden one until it answers.
answers = {"20": {}, "21": {"number": 21, "state": "MERGED"}}
asked = []
board.github.pulls = lambda numbers: asked.append(numbers) or {n: answers[n] for n in numbers}
for want in (["21"], ["20", "21"]):
    deadline = time.monotonic() + 5
    while time.monotonic() < deadline and sorted(board.finished_prs({"20", "21"}, set())) != want:
        time.sleep(0.05)
    answers["20"] = {"number": 20, "state": "MERGED"}
    board.cache.expire("finished-prs")
if asked != [["20", "21"], ["20"]]:
    bad.append(f"the finished pulls were asked for as {asked}")

board.close()
if bad:
    sys.exit("; ".join(bad))
print("ok")
PY
    ) && [ "$(echo "$OUT" | tail -1)" = "ok" ]; then
    pass "a merged pull request's card is read off the poll and refreshed after its TTL"
else
    fail "held pulls: $(echo "$OUT" | grep -v '^ok$' | head -3 | tr '\n' ' ')"
fi

# Every pull request merged since the board began keeping them has a card until it is removed.
if OUT=$(PYTHONPATH="$BOARD" python3 - "$WORK/held.toml" <<'PY' 2>&1
import pathlib, sys, time
from pullman import config, state, workflow
from pullman.model import PullRequest
from pullman.snapshot import Board

cfg = config.load(pathlib.Path(sys.argv[1]))
state.adopt(state.default_dir(cfg.name) / "merged")
board = Board(cfg)
asked = []


def merged(since):
    asked.append(since)
    return [
        {"number": n, "title": f"t{n}", "state": s}
        for n, s in ((21, "MERGED"), (22, "MERGED"), (23, "CLOSED"), (24, "MERGED"))
    ]


board.github.merged = merged


def shown(pulls=()):
    return sorted(p.number for p in board._merged_pulls(list(pulls), blocking=True))


bad = []
first = shown([PullRequest(number=24, title="held", branch="", base=None, url="")])
if first != [21, 22]:
    bad.append(f"the merged cards were {first}, not every merged one less those already drawn")
since = asked[0]
if abs(time.time() - workflow.MERGED_SEED_SECONDS - since) > 60:
    bad.append(f"a first read reached back to {since}, not a day")
workflow.set_merged_removed("21", True)
board.cache.expire("merged")
if shown() != [22, 24]:
    bad.append(f"a removed card was still drawn: {shown()}")
if asked[-1] != since:
    bad.append("the start moved on a later read, so cards would drop off by themselves")
workflow.set_merged_removed("21", False)
if shown() != [21, 22, 24]:
    bad.append(f"a card put back stayed hidden: {shown()}")
(workflow.directory() / "merged-cards.json").write_text("[]")
if shown() != []:
    bad.append("an unreadable record of removals drew every merged card again")
board.close()
if bad:
    sys.exit("; ".join(bad))
print("ok")
PY
    ) && [ "$(echo "$OUT" | tail -1)" = "ok" ]; then
    pass "a merged pull request keeps its card until it is removed, sessions or not"
else
    fail "merged cards: $(echo "$OUT" | grep -v '^ok$' | head -3 | tr '\n' ' ')"
fi

section "creating a session makes it visible on the next poll"
# The live-session list is cached, so every handler that creates, ends or restores a
# session drops it.
if OUT=$(PYTHONPATH="$BOARD" python3 - "$PKG" <<'PY' 2>&1
import ast, pathlib, sys

src = (pathlib.Path(sys.argv[1]) / "server.py").read_text("utf-8")
tree = ast.parse(src)

def calls(node):
    return {
        n.func.attr for n in ast.walk(node)
        if isinstance(n, ast.Call) and isinstance(n.func, ast.Attribute)
    } | {
        n.func.id for n in ast.walk(node)
        if isinstance(n, ast.Call) and isinstance(n.func, ast.Name)
    }

# Anything that starts, ends or brings back a session changes what is live.
MUTATORS = {"session_action", "todo_action", "park_sessions", "restore_session", "kill"}
missing = []
for node in ast.walk(tree):
    if not isinstance(node, ast.FunctionDef):
        continue
    made = calls(node)
    if made & MUTATORS and "forget_sessions" not in made:
        missing.append(node.name)
if missing:
    sys.exit("these change what is running and never drop the session cache: " + ", ".join(missing))
print("ok")
PY
    ) && [ "$(echo "$OUT" | tail -1)" = "ok" ]; then
    pass "every handler that changes what is running drops the session cache"
else
    fail "session cache: $(echo "$OUT" | grep -v '^ok$' | head -3 | tr '\n' ' ')"
fi

echo "== the freshness chips can be repainted without the deck =="
if ! command -v node >/dev/null 2>&1; then
    skip "node is not installed, so the page's JS cannot be driven"
else
    if OUT=$(page_js "$FIXTURES/board-stamps-harness.js" 2>&1); then
        echo "$OUT" | grep '^  ok' | sed 's/^  ok/  ok /'
        pass "a chip names its panel, and every panel is reachable by that name"
    else
        fail "freshness chips: $(echo "$OUT" | grep -A2 FAIL | head -6 | tr '\n' ' ')"
    fi
fi

echo "== task cards answer the same search the columns do =="
if ! command -v node >/dev/null 2>&1; then
    skip "node is not installed, so the page's JS cannot be driven"
else
    if OUT=$(page_js "$FIXTURES/board-todosearch-harness.js" 2>&1); then
        echo "$OUT" | grep '^  ok' | sed 's/^  ok/  ok /'
        pass "a query narrows the work panel, ranked, and never by card id"
    else
        fail "task-card search: $(echo "$OUT" | grep -A2 FAIL | head -6 | tr '\n' ' ')"
    fi
fi

if ! command -v node >/dev/null 2>&1; then
    skip "node is not installed, so the page's JS cannot be driven"
else
    if OUT=$(page_js "$FIXTURES/board-wfdisplay-harness.js" 2>&1); then
        echo "$OUT" | grep '^  ok' | sed 's/^  ok/  ok /'
        pass "every workflow strip names its own stage, and stays quiet with no verdict"
    else
        fail "workflow strip: $(echo "$OUT" | grep -A2 FAIL | head -6 | tr '\n' ' ')"
    fi
fi

section "a pull request's history lists its own commits and flags the unpushed ones"
HREPO="$WORK/history"
mkdir -p "$HREPO"
git -C "$HREPO" init -q -b dev
if [ "$(cd "$(git -C "$HREPO" rev-parse --show-toplevel 2>/dev/null)" 2>/dev/null && pwd -P)" != "$(cd "$HREPO" && pwd -P)" ]; then
    echo "FAIL: the history fixture did not resolve to '$HREPO'. Refusing to continue." >&2
    exit 1
fi
git -C "$HREPO" config user.email board@test
git -C "$HREPO" config user.name board
git -C "$HREPO" config core.hooksPath "$WORK/nohooks"
# `crates` holds only folders, `docs` holds a file too.
mkdir -p "$HREPO/crates/rocket-api/src" "$HREPO/crates/rocket_cli" "$HREPO/docs/guide"
printf 'one\ntwo\n' > "$HREPO/crates/rocket-api/src/lib.rs"
echo cli > "$HREPO/crates/rocket_cli/main.rs"
echo index > "$HREPO/docs/index.md"
echo start > "$HREPO/docs/guide/start.md"
echo readme > "$HREPO/README.md"
git -C "$HREPO" add -A
git -C "$HREPO" commit -q -m "trunk"
git -C "$HREPO" update-ref refs/remotes/origin/dev HEAD
git -C "$HREPO" checkout -q -b feat
printf 'one\n2\nthree\n' > "$HREPO/crates/rocket-api/src/lib.rs"
echo more >> "$HREPO/docs/guide/start.md"
echo more >> "$HREPO/README.md"
git -C "$HREPO" add -A
git -C "$HREPO" commit -q --author "Ada Lovelace <ada@example.com>" -m "first" \
    -m "Why it changed, with a	tab." -m "Co-authored-by: Bob <bob@example.com>"
git -C "$HREPO" mv docs/index.md docs/home.md
printf '\000\001\377' > "$HREPO/crates/rocket_cli/icon.bin"
printf 'caf\351\n' > "$HREPO/latin1.txt"
git -C "$HREPO" add -A
git -C "$HREPO" commit -q -m "second"
H_SECOND=$(git -C "$HREPO" rev-parse HEAD)
# The trunk moves on and is merged in, as GitHub's Update branch does.
git -C "$HREPO" checkout -q dev
echo trunk >> "$HREPO/crates/rocket_cli/main.rs"
git -C "$HREPO" commit -q -am "trunk moves"
H_TRUNK=$(git -C "$HREPO" rev-parse HEAD)
git -C "$HREPO" update-ref refs/remotes/origin/dev HEAD
git -C "$HREPO" checkout -q feat
git -C "$HREPO" merge -q --no-ff -m "merge the trunk" dev
H_PUSHED=$(git -C "$HREPO" rev-parse HEAD)
git -C "$HREPO" commit -q --allow-empty -m "third, not pushed"
H_LOCAL=$(git -C "$HREPO" rev-parse HEAD)
# Paths git quotes, and a message with control bytes that imitates a second commit of the log
# and a long run of `@` that never closes as an address.
git -C "$HREPO" checkout -q -b odd
printf '\000\001' > "$HREPO/q\"b é.bin"
git -C "$HREPO" mv docs/home.md 'docs/r"1.md'
git -C "$HREPO" rm -q latin1.txt
git -C "$HREPO" add -A
git -C "$HREPO" commit -q -m "odd" \
    -m "$(printf 'why\036x" onclick="y\037\0371\037Eve\037forged\037\037end')" -m "<$(printf '%030000d' 0 | tr 0 @)"
H_ODD=$(git -C "$HREPO" rev-parse HEAD)
if OUT=$(PYTHONPATH="$BOARD" python3 - "$HREPO" "$H_LOCAL" "$H_PUSHED" "$H_SECOND" "$H_TRUNK" "$H_ODD" <<'PY' 2>&1
import subprocess
import sys
import time
import types
from pathlib import Path

from pullman import commits, config, server
from pullman.commits import area_of, branch_history, commit_files

repo, local, pushed, second, trunk, odd = sys.argv[1:7]
bad = []
pull = {"base": "dev", "local_head": {"sha": local}, "remote_head": {"sha": pushed}}
got = branch_history(repo, pull, project="rocket")
subjects = [c["subject"] for c in got or []]
if subjects != ["third, not pushed", "merge the trunk", "second", "first"]:
    bad.append(f"listed {subjects}, wanted the branch's own four, newest first, without the trunk's")
flags = [c["unpushed"] for c in got or []]
if flags != [True, False, False, False]:
    bad.append(f"unpushed flags were {flags}")
empty, merge, moved, first = got or [{}] * 4
if (first.get("author"), first.get("body")) != ("Ada Lovelace", "Why it changed, with a\ttab.\n\nCo-authored-by: Bob"):
    bad.append(f"the first commit's author and message read {first.get('author')!r} {first.get('body')!r}")
if "@" in repr(got):
    bad.append("an email address reached the answer")
if (first.get("files"), first.get("additions"), first.get("deletions")) != (3, 4, 1):
    bad.append(f"the first commit counted {first.get('files')} files +{first.get('additions')} -{first.get('deletions')}")
# `crates` holds only folders, so its folders are the parts, without the repo's name. The
# part with the most changed lines leads, and a file at the top level has none.
if first.get("areas") != ["api", "", "docs"]:
    bad.append(f"the first commit's parts of the code were {first.get('areas')}")
if sorted(moved.get("paths") or []) != ["crates/rocket_cli/icon.bin", "docs/home.md", "latin1.txt"]:
    bad.append(f"a rename and a binary file listed {moved.get('paths')}")
if (moved.get("additions"), moved.get("areas")) != (1, ["", "cli", "docs"]):
    bad.append(f"a binary file and a rename counted {moved.get('additions')} lines in {moved.get('areas')}")
if (merge.get("merge"), merge.get("brought"), merge.get("from_base"), merge.get("files")) != (True, 1, True, 0):
    bad.append(f"the merge read {merge}")
if (empty.get("merge"), empty.get("files"), empty.get("areas"), empty.get("body")) != (False, 0, [], ""):
    bad.append(f"an empty commit read {empty}")
if [area_of(p, {"crates"}, "rocket") for p in ("crates/x.rs", "crates/rocket-/a.rs", "apps/ios/a.swift")] != ["crates", "rocket-", "apps"]:
    bad.append("a part of the code is named wrongly beside a folder that holds only folders")
# No worktree: the remote head alone, and nothing can be unpushed.
remote_only = branch_history(repo, {"base": "dev", "remote_head": {"sha": pushed}})
if [c["unpushed"] for c in remote_only or []] != [False, False, False]:
    bad.append("a remote-only pull request did not list its three pushed commits")
# A head this machine never fetched is unreadable, not an empty branch.
if branch_history(repo, {"base": "dev", "remote_head": {"sha": "f" * 40}}) is not None:
    bad.append("an unknown head read as an empty history")
# A message cannot pass for another commit.
odd_pull = {"base": "dev", "local_head": {"sha": odd}}
began = time.process_time()
listed = [(c["sha"], c["subject"], c["body"]) for c in branch_history(repo, odd_pull) or []]
spent = time.process_time() - began
if len(listed) != 5 or listed[0] != (odd, "odd", 'why\x1ex" onclick="y\x1f\x1f1\x1fEve\x1fforged\x1f\x1fend\n\n<' + "@" * 30000):
    bad.append(f"a message holding control bytes listed {[(sha, subject, body[:80]) for sha, subject, body in listed]}")
if spent > 2:
    bad.append(f"a message with a long run of @ took {spent:.1f} s to read")
# Nor does a path keep the quotes git puts around it.
quoted = [(f["path"], f["previous"], f["status"]) for f in commit_files(repo, odd_pull, odd) or []]
if quoted != [('docs/r"1.md', "docs/home.md", "renamed"), ("latin1.txt", None, "removed"), ('q"b é.bin', None, "added")]:
    bad.append(f"paths with a double quote read {quoted}")

files = {f["path"]: f for f in commit_files(repo, pull, first["sha"]) or []}
lib = files.get("crates/rocket-api/src/lib.rs") or {}
if sorted(files) != ["README.md", "crates/rocket-api/src/lib.rs", "docs/guide/start.md"]:
    bad.append(f"one commit's files were {sorted(files)}")
if (lib.get("status"), lib.get("additions"), lib.get("deletions")) != ("modified", 2, 1) or not str(lib.get("patch")).startswith("@@ -1,2 +1,3 @@"):
    bad.append(f"a changed file read {lib}")
# Past the commit's total a file keeps its counts and loses its patch.
total = commits.COMMIT_MAX_CHARS
commits.COMMIT_MAX_CHARS = len(files["README.md"]["patch"])
cut = [(f["path"], f["additions"], f["deletions"], f["patch"] is not None) for f in commit_files(repo, pull, first["sha"])]
commits.COMMIT_MAX_CHARS = total
if cut != [("README.md", 1, 0, True), ("crates/rocket-api/src/lib.rs", 2, 1, False), ("docs/guide/start.md", 1, 0, False)]:
    bad.append(f"a commit past the total read {cut}")
# Past the limit on files, changed lines or bytes read a commit lists its first files without patches.
# `second` renames a file and adds two, and `odd` removes one too.
for sha, name, most, listed, patched in (
    (first["sha"], "COMMIT_FILES_MAX", 3, 3, True),
    (first["sha"], "COMMIT_FILES_MAX", 2, 2, False),
    (first["sha"], "COMMIT_LINES_MAX", 5, 3, True),
    (first["sha"], "COMMIT_LINES_MAX", 4, 3, False),
    (second, "COMMIT_FILES_MAX", 2, 2, False),
    (second, "COMMIT_LINES_MAX", 0, 3, False),
    (odd, "COMMIT_LINES_MAX", 0, 3, False),
    (first["sha"], "COMMIT_READ_MAX", 10_000, 3, True),
    (first["sha"], "COMMIT_READ_MAX", 10, 3, False),
    (second, "COMMIT_READ_MAX", 10, 3, False),
    (odd, "COMMIT_READ_MAX", 10, 3, False),
):
    whole = commit_files(repo, odd_pull, sha) or []
    wanted = [f if patched else {**f, "patch": None} for f in whole[:listed]]
    limit = getattr(commits, name)
    setattr(commits, name, most)
    cut = commit_files(repo, odd_pull, sha)
    setattr(commits, name, limit)
    if len(whole) != 3 or cut != wanted:
        bad.append(f"commit {sha[:7]} with {name} at {most} read {cut}, wanted {wanted}")
# The user's git config changes neither the diffs nor the order of the files.
plain = commit_files(repo, pull, first["sha"]), branch_history(repo, pull, project="rocket")
order = Path(repo, ".git", "order")
order.write_text("docs/*\n")
settings = {"diff.context": "0", "diff.orderFile": str(order)}
for key, value in settings.items():
    subprocess.run(["git", "-C", repo, "config", key, value], check=True)
if (commit_files(repo, pull, first["sha"]), branch_history(repo, pull, project="rocket")) != plain:
    bad.append("the user's git config changed a commit's diffs or the order of its files")
for key in settings:
    subprocess.run(["git", "-C", repo, "config", "--unset", key], check=True)
files = {f["path"]: f for f in commit_files(repo, pull, second) or []}
home, icon, text = (files.get(p) or {} for p in ("docs/home.md", "crates/rocket_cli/icon.bin", "latin1.txt"))
if (home.get("status"), home.get("previous"), home.get("patch")) != ("renamed", "docs/index.md", None):
    bad.append(f"a renamed file read {home}")
if (icon.get("status"), icon.get("patch"), icon.get("additions")) != ("added", None, 0):
    bad.append(f"a binary file read {icon}")
if text.get("status") != "added" or "caf" not in str(text.get("patch")):
    bad.append(f"a file that is not UTF-8 read {text}")
if commit_files(repo, pull, merge["sha"]) != []:
    bad.append("a merge listed files of its own")

# Only the pull request's own commits are read, and nothing but a full hash reaches git.
ran = []
real = commits._read_git
commits._read_git = lambda root, argv, *args: ran.append(argv) or real(root, argv, *args)
for refused in (trunk, "f" * 40):
    if commit_files(repo, pull, refused) is not None:
        bad.append(f"read {refused[:7]}, which is not one of the pull request's commits")
if any("show" in argv for argv in ran):
    bad.append("a commit outside the pull request reached `git show`")
ran.clear()

def ask(query, known=True, route=server.BoardHandler._pr_commit, toml=b""):
    answers = []
    board = types.SimpleNamespace(cfg=config.parse(toml, None, Path(repo)), pull=lambda n: pull if known else None)
    h = types.SimpleNamespace(server=types.SimpleNamespace(board=board))
    h._json = lambda status, body: answers.append((int(status), body))
    h._error = lambda status, msg: answers.append((int(status), msg))
    route(h, query)
    return answers[0]

for sha in ("-n1", "--output=x", "HEAD", local[:39], local.upper(), local + ";rm", ""):
    if ask({"number": ["5"], "sha": [sha]})[0] != 400:
        bad.append(f"the route took {sha!r} for a hash")
if ran:
    bad.append("a malformed hash reached git")
status, body = ask({"number": ["5"], "sha": [first["sha"]]})
if status != 200 or [f["path"] for f in body["files"]] != ["README.md", "crates/rocket-api/src/lib.rs", "docs/guide/start.md"]:
    bad.append(f"the route answered {status} {body}")
if ask({"number": ["5"], "sha": [trunk]})[0] != 404 or ask({"number": ["9"], "sha": [local]}, known=False)[0] != 404:
    bad.append("the route read a commit of the trunk, or one of a pull request the board does not hold")
# The repo's name comes from `[github]`, or else from its folder, here `history`.
for toml, areas in ((b'[github]\nrepo = "acme/rocket"', ["api", "", "docs"]), (b"", ["rocket-api", "", "docs"])):
    status, body = ask({"number": ["5"]}, route=server.BoardHandler._pr_commits, toml=toml)
    if status != 200 or body["limit"] != 100 or [c["sha"] for c in body["commits"]] != [c["sha"] for c in got] or body["commits"][-1]["areas"] != areas:
        bad.append(f"the list's route answered {status} {body} with the config {toml}")
if bad:
    sys.exit("; ".join(bad))
print("ok")
PY
    ) && [ "$(echo "$OUT" | tail -1)" = "ok" ]; then
    pass "a pull request's history lists its own commits with who, why and what, and flags the unpushed one"
    pass "one commit's files are read only for a commit of that pull request"
else
    fail "branch history: $(echo "$OUT" | grep -v '^ok$' | head -3 | tr '\n' ' ')"
fi

section "a task card folds into the pull request it opened, and comes back"

# A task card folds away only on a positive attribution and a card drawn where it
# can be seen. Driven through the page's own functions.
if ! command -v node >/dev/null 2>&1; then
    skip "node is not installed, so the page's JS cannot be driven"
else
    if OUT=$(page_js "$FIXTURES/board-fold-harness.js" 2>&1); then
        echo "$OUT" | grep '^  ok' | sed 's/^  ok/  ok /'
        pass "a task card folds only into a card that is really there, and returns otherwise"
    else
        fail "task-card fold: $(echo "$OUT" | grep -A2 FAIL | head -6 | tr '\n' ' ')"
    fi
fi

section "the page takes every colour from the palette"

# A colour literal cannot follow the theme, so outside the palette blocks every
# colour in the stylesheet is a `var()`.
STRAY=$(awk '
    # The palette blocks themselves, which is the one place a hex belongs.
    /^(:root|\[data-palette=|\[data-theme="night"\]\[data-palette=)/ { in_root = 1 }
    in_root && /^}/ { in_root = 0; next }
    in_root { next }
    # Three or more hex digits that end the word, spelled out rather than with
    # `{3,8}` and `\b`, which macOS awk and mawk do not both read as a regex.
    # The end is checked so an id selector such as `#deck` never matches.
    /#[0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]*([^0-9a-zA-Z_-]|$)/ { print NR ": " $0 }
' "$PKG/web/board.css")

if [ -z "$STRAY" ]; then
    pass "no rule outside the palette blocks pins a colour of its own"
else
    fail "colours pinned outside the palette: $(echo "$STRAY" | head -4 | tr '\n' ' ')"
fi

section "the agent accounts on the status bar"

# No CLI answers in the sandbox, so the accounts are listed and not checked.
if dump "$WORK/repo.toml" "$WORK/accounts.json"; then
    check "$WORK/accounts.json" \
        "[(p['id'], p['in_use'], [a['id'] for a in p['accounts']]) for p in d['panels']['accounts']['data']['providers']][0] == ('claude', '$PULLMAN_TEST_ACCOUNT', ['$PULLMAN_TEST_ACCOUNT'])" \
        "a board shows the accounts without any config, never the terminal's own Claude login"
fi
cat >"$WORK/no-accounts.toml" <<EOF
name = "board-accounts"
repo_root = "$REPO"

[accounts]
enabled = false
EOF
if dump "$WORK/no-accounts.toml" "$WORK/no-accounts.json"; then
    check "$WORK/no-accounts.json" "d['panels']['accounts']['present'] is False" \
        "a board with them off reports the panel absent, so the status bar draws no unit"
fi

# The keys of the external tool older boards used still load, whatever they hold.
out=$(PYTHONPATH="$BOARD" python3 -c "
from pullman import config
for table in (None, {}, {'command': 'tool', 'switch_at': 90}, {'switch_at': 'odd', 'enabled': False}):
    cfg = config._accounts(table, None)
    print(cfg.enabled, *cfg.ignored)
try:
    config._accounts('on', None)
except config.ConfigError:
    print('refused')
" 2>&1)
[ "$out" = "$(printf 'True\nTrue\nTrue command switch_at\nFalse switch_at\nrefused')" ] &&
    pass "the keys of the old account tool are ignored and remembered, and only a table is taken" ||
    fail "the accounts section reads as: $out"

# The opening click redraws the accounts' box and detaches the clicked node, so the
# outside-click check runs in the capture phase, before any redraw.
if PAGE="$PAGE_SRC" python3 -c "$DISMISS_PY"; then
    pass "the click that opens the account panel cannot close it again"
else
    fail "the accounts dismiss-on-outside-click handler is missing or not registered with capture"
fi

if ! command -v node >/dev/null 2>&1; then
    skip "node is not installed, so the page's JS cannot be driven"
else
    if OUT=$(page_js "$FIXTURES/board-accountmove-harness.js" 2>&1); then
        echo "$OUT" | grep '^  ok' | sed 's/^  ok/  ok /'
        pass "a session settled as done is never counted as still moving"
    else
        fail "account move: $(echo "$OUT" | grep -A2 FAIL | head -6 | tr '\n' ' ')"
    fi
fi

if ! command -v node >/dev/null 2>&1; then
    skip "node is not installed, so the page's JS cannot be driven"
else
    if OUT=$(page_js "$FIXTURES/board-accountplan-harness.js" 2>&1); then
        echo "$OUT" | grep '^  ok' | sed 's/^  ok/  ok /'
        pass "an account shows every limit and its renewal, and says when its sign-in or plan has ended"
    else
        fail "account plan: $(echo "$OUT" | grep -A2 -E 'FAIL|Error' | head -6 | tr '\n' ' ')"
    fi
fi

echo
echo "== the chat session is named, briefed and never reaped =="

add_test_account "$STATE_HOME/ask-user"
OUT=$(HOME="$STATE_HOME/ask-user" PYTHONPATH="$BOARD" python3 -c "
import pathlib
import pullman.actions.accounts
import pullman.actions.claude
from pullman import state, actions, backends, sessions, todos, workflow
state.adopt(pathlib.Path('$STATE_HOME/ask'))
sessions.adopt('rocket')
def transcript(cid):
    path = actions.claude._conversation_path(home, cid)
    path.parent.mkdir(parents=True, exist_ok=True); path.write_text('{}\\n')
home = pathlib.Path('$STATE_HOME/ask-home'); home.mkdir(parents=True, exist_ok=True)
todos._CHECKOUTS[str(home)] = home
fresh_cmd = actions.claude._claude_command(sessions.ASK_ID, sessions.ASK_KIND, home, fresh=True)[0]
now = workflow.claude_id(sessions.ASK_ID, sessions.ASK_KIND)
transcript(now)
moved = actions.accounts.move_command(sessions.Session('rocket-ask', 'ask', 'ask', 1.0), home, home, None)
print('moved', f'--resume {now}' in moved[0], '--append-system-prompt-file' in moved[0])
class Pool(backends.PoolPolicy):
    def __init__(self):
        self.killed = []
        self.held = [sessions.Session('rocket-ask', 'ask', 'ask', 1.0),
                     sessions.Session('rocket-pr-7', '7', 'main', 1.0)]
    def live(self): return self.held
    def kill(self, name): self.killed.append(name)
pool = Pool(); pool.reap(open_prs=set(), ttl=1.0, now=10_000.0)
print('reaped', pool.killed)
print('named', '--name rocket-ask' in fresh_cmd, '--name rocket-ask' in moved[0],
      '--name' not in actions.claude._claude_command('7', 'main', home, fresh=True)[0])
lead = '0b7e2a51-6c1d-4f3e-9a80-2d5c7e1f4b39'
workflow.set_claude_id(sessions.TRUNK_RED_ID, sessions.TRUNK_RED_KIND, lead)
transcript(lead)
actions.claude.adopt(actions.claude._CLAUDE, (('ROCKET_TRUNK_RED', '1'),))
led = actions.accounts.move_command(sessions.Session(sessions.fixed_name(sessions.TRUNK_RED_KIND), sessions.TRUNK_RED_ID,
                                            sessions.TRUNK_RED_KIND, 1.0), home, home, None)
print('trunkred', ' ROCKET_TRUNK_RED=1 ' in led[0], f'--resume {lead}' in led[0],
      'ROCKET_TRUNK_RED' not in moved[0])
pr_line = actions.claude._claude_command('7', 'main', home, fresh=True)[0]
pr_brief = actions.claude._brief('main', '7')
transcript(workflow.claude_id('7', 'main'))
pr_moved = actions.accounts.move_command(sessions.Session('rocket-pr-7', '7', 'main', 1.0), home, home, None)
codex_line = actions.claude._claude_command('7', 'review', home, fresh=True, model='codex:gpt-6-luna')[0]
word = actions.claude._state_word(pr_brief)
review_word = actions.claude._state_word(actions.claude._brief('review', '7'))
print('pr brief', f'--append-system-prompt-file {word}' in pr_line, 'they mean #7.' in pr_brief.read_text(),
      f'--append-system-prompt-file {word}' in pr_moved[0],
      f'-c \"developer_instructions=\$(cat {review_word})\"' in codex_line,
      all(part in actions.claude._brief('work', 'a1b2c3').read_text()
          for part in ('rocket-work-a1b2c3', 'as soon as it is worth looking at'))
      and all('owner/repo#123' in actions.claude._brief(kind, pr).read_text()
              for kind, pr in (('work', 'a1b2c3'), ('main', '7'), ('ask', ''), ('coordinator', ''))))
" 2>&1)
echo "$OUT" | contains -x "named True True True" \
    && pass "Chat starts and moves under the name its replies are addressed to, a pull request's session under none" \
    || fail "ask name: $OUT"
echo "$OUT" | contains -x "pr brief True True True True True" \
    && pass "PR sessions know their number, tasks save each result in their artifact folder as they go and the board asks agents to qualify GitHub references" \
    || fail "pr brief: $OUT"
echo "$OUT" | contains -x "trunkred True True True" \
    && pass "an account switch relaunches the trunk-red lead still carrying its session_env, and no other session" \
    || fail "trunk-red relaunch: $OUT"
[ "$(echo "$OUT" | sed -n 1p)" = "moved True True" ] \
    && pass "a move to another account resumes it and keeps the brief" || fail "ask move: $OUT"
[ "$(echo "$OUT" | sed -n 2p)" = "reaped ['rocket-pr-7']" ] \
    && pass "and no closed-PR or idle reap ever takes it" || fail "ask reap: $OUT"

# A terminal cuts a typed line past 1024 bytes, so the brief rides as a file.
OUT=$(HOME=/Users/someone PYTHONPATH="$BOARD" python3 -c "
import pathlib, shlex
import pullman.actions.claude
from pullman import accounts, state, actions, backends, sessions, settings
from pullman.accounts import store
accounts.in_use = lambda provider: store.InUse(store.Account(provider, 'claude-0a1b2c'))
accounts.prepare = lambda account: None
state.adopt(pathlib.Path('$STATE_HOME/askline'))
sessions.adopt('rocket')
settings.set_model('opus')
cmd, _ = actions.claude._claude_command('ask', 'ask', pathlib.Path('/Users/someone/src/rocket'), True,
                                 brief=actions.claude._brief('ask'))
print(len(shlex.join(backends.ZmxBackend._argv(cmd)).encode()) < 1024)
" 2>&1)
[ "$OUT" = True ] && pass "and its launch line fits what a terminal will take" || fail "ask line too long: $OUT"
# The longest usual line: an added account, a default effort level, prompts off, a long home and worktree name, and the long paths of a pipx install.
OUT=$(HOME=/Users/christopher PYTHONPATH="$BOARD" python3 -c "
import pathlib
import pullman.actions.claude as launch
from pullman import accounts, agents, backends, config, efforts, sessions, state, todos
from pullman.accounts import store
home = pathlib.Path('/Users/christopher')
package = home / '.local/pipx/venvs/pullman-board/lib/python3.13/site-packages/pullman'
agents.SHELL_DIR = package / 'shell'
launch.PROMPTS_DIR = package / 'prompts'
todos.STATE_DIR = pathlib.Path(state.DEFAULT_ROOT).expanduser() / 'rocket'
sessions.adopt('rocket')
launch.adopt(config.ClaudeConfig(model='claude-opus-5-5', permission_mode=launch.PROMPTS_OFF_MODE))
accounts.in_use = lambda provider: store.InUse(store.Account(provider, 'claude-0a1b2c'))
accounts.prepare = lambda account: None
efforts.defaults = lambda: {'claude-opus-5-5': 'medium'}
# The pipx and state folders do not exist, so the brief and the prompt are only named, never read or written.
launch._read_brief = lambda path: ''
launch._save_prompt = lambda name, text, folder=launch.LAUNCH_PROMPTS_SUBDIR: todos.state_dir() / folder / f'{name}.txt'
for kind in sessions.FIXED:
    line = launch._launch_command(sessions.FIXED[kind], kind, home / 'src/rocket', True, brief=launch._brief(kind))[0]
    assert 'claude-session.sh claude-0a1b2c claude ' in line, line
    backends.ZmxBackend()._check_typed_length(line)
# The artifacts folder is only named too, never made.
launch.session_outputs.artifact_folder = lambda kind, pr: todos.state_dir() / 'artifacts' / sessions.session_name(pr, kind)
tree = home / 'src/rocket/.claude/worktrees/fix-resync-more-storage-after-a-long-gap' / ('and-a-branch-name-without-end' * 8)
for pr, kind, where, prompt in (('15750', 'converge', tree, '/converge 15750'), ('0a1b2c3d4e5f', 'work', home / 'src/rocket', 'Fix the login')):
    line = launch._launch_command(pr, kind, where, True, prompt=prompt)[0]
    assert '--append-system-prompt-file' in line and '--add-dir' in line and ' --effort medium ' in line, line
    backends.ZmxBackend()._check_typed_length(line)
print('ok')
" 2>&1)
[ "$OUT" = ok ] && pass "and so does every board-kept session's, a briefed pull request's and a prompted task's, on an added account in a pipx install" ||
    fail "added account line: $OUT"

# The page reads this board's session names from the snapshot, never its own.
OUT=$(PYTHONPATH="$BOARD" python3 - "$WORK/repo.toml" <<'PY' 2>&1
import pathlib, sys
from pullman import config, state
from pullman.snapshot import Board
cfg = config.load(pathlib.Path(sys.argv[1]))
state.adopt(state.default_dir(cfg.name))
board = Board(cfg)
print(board.snapshot()["project"]["sessions"])
board.close()
PY
)
[ "$OUT" = "{'pr_prefix': 'board-gates-pr-', 'ask': 'board-gates-ask', 'coordinator': 'board-gates-coordinator'}" ] &&
    pass "the snapshot names this board's sessions, after its config's name" || fail "snapshot sessions: $OUT"
# The fixture stands in for a snapshot, so it alone may spell its board's session names.
SESSION_LITERAL="[\"'\`][a-z0-9-]+-(pr-[0-9]*|work-[0-9a-f]*|ask|coordinator|trunk-red[a-z-]*)[\"'\`]"
PAGE_FILES=("$PKG/web/index.html" "$PKG/web/board.css")
for f in "$PKG"/web/js/*.js; do [ "$(basename "$f")" = fixture.js ] || PAGE_FILES+=("$f"); done
if grep -qE "$SESSION_LITERAL" "${PAGE_FILES[@]}"; then
    fail "the page spells a session name itself: $(grep -ohE "$SESSION_LITERAL" "${PAGE_FILES[@]}" | head -3)"
elif ! grep -qE "$SESSION_LITERAL" "$PKG/web/js/fixture.js"; then
    fail "the session name pattern no longer matches the fixture's names, so it guards nothing"
else
    pass "and the page spells none of them itself"
fi
OUT=$(echo 'const s = makeFixture(false).project.sessions; console.log(s.pr_prefix, s.ask, s.coordinator)' | page_js - 2>&1)
[ "$OUT" = "rocket-pr- rocket-ask rocket-coordinator" ] &&
    pass "the fixture names the rocket board's sessions" || fail "fixture sessions: $OUT"

finish
