#!/usr/bin/env bash
# `pullman-lane run`: a command waits for a lane of a machine pool, runs in it and gives it
# back, by the files the bash lane script writes, so both share one pool. Also its `status`
# and `reprioritize`, and `tests/run.sh` queueing the suite through it. Run standalone:
#
#   bash tests/board-lane-run-test.sh
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

MANIFEST="$PKG/host/Cargo.toml"
# As in board-host-test.sh: the real toolchain, the crate's own target, no compiler wrapper.
real_cargo() {
    RUSTUP_HOME="${RUSTUP_HOME:-$_PULLMAN_REAL_HOME/.rustup}" \
        CARGO_HOME="${CARGO_HOME:-$_PULLMAN_REAL_HOME/.cargo}" RUSTC_WRAPPER="" cargo "$@"
}
if ! use_real cargo "pullman-lane is neither built nor tested"; then
    finish
fi
if ! out=$(real_cargo build --locked --quiet --manifest-path "$MANIFEST" 2>&1); then
    fail "pullman-lane does not compile: $out"
    finish
fi
LANE="$PKG/host/target/debug/pullman-lane"

# A person's run unless a check says otherwise, and quick polls so the checks run fast.
unset CLAUDECODE
export PULLMAN_LANE_POLL_SECONDS=0.05
POOL="$PULLMAN_STATE_ROOT/.lanes/test"
T="$PULLMAN_TEST_HOME/lane-run"
IN="$T/in"
GO="$T/go"
R="$T/repo"
mkdir -p "$IN" "$GO" "$R" "$HOME/.config/pullman"
git init -q -b main "$R"
git -C "$R" commit -q --allow-empty -m one
cd "$R" || exit 1
# Every command left waiting on a go file is let go when the test ends.
on_exit "touch '$GO'/{a..z} 2>/dev/null"

# Waits up to two minutes for <condition>, so a loaded machine is slow but never flaky.
until_true() {
    local _
    for _ in $(seq 2400); do
        eval "$1" && return 0
        sleep 0.05
    done
    return 1
}

# A command that marks itself in $IN/<id>, then runs until $GO/<id> exists.
blocker() {
    printf 'touch %q; [ "$(ls %q | wc -l)" -le "${LIMIT:-99}" ] || touch %q; until [ -e %q ]; do sleep 0.05; done; rm %q' \
        "$IN/$1" "$IN" "$T/overflow" "$GO/$1" "$IN/$1"
}

# Starts `pullman-lane run <args>` holding <id>'s blocker, with its pid in LAST.
hold() {
    local id=$1
    shift
    rm -f "$GO/$id"
    "$LANE" run "$@" -- bash -c "$(blocker "$id")" 2>"$T/$id.err" &
    LAST=$!
}

line() { sed -n "$1p" "$2" 2>/dev/null; }

section "a run holds a lane while its command runs"
began=$(date +%s)
hold a --pool test --lanes 2 --label "build app"
A=$LAST
until_true "[ -e '$IN/a' ]" || fail "the first run never started its command"
took=$(($(date +%s) - began))
[ "$(line 1 "$POOL/slot-1")" = "$A" ] && [ "$(line 3 "$POOL/slot-1")" = "build app" ] &&
    [ "$(line 4 "$POOL/slot-1")" = "$R" ] && [ "$(line 5 "$POOL/slot-1")" = main ] &&
    [ "$(line 6 "$POOL/slot-1")" -ge 1 ] && [ "$(line 7 "$POOL/slot-1")" = human ] &&
    pass "lane 1's file names the runner, the label, the worktree, the branch, a job share and the kind" ||
    fail "slot-1: $(cat "$POOL/slot-1" 2>/dev/null)"
contains -F "takes lane 1 of pool 'test' (2 lanes from --lanes)" <"$T/a.err" &&
    pass "the start line says how many lanes there are and where that came from" ||
    fail "start line: $(cat "$T/a.err")"
touch "$GO/a"
wait "$A"
rc=$?
[ "$rc" = 0 ] && [ ! -e "$POOL/slot-1" ] &&
    pass "the lane is given back when the command exits" || fail "exit $rc, slot-1 left: $(ls "$POOL")"
waited=$(sed -nE "s/.*acquire pid=$A slot=1 prio=0 jobs=[0-9]+ wait=([0-9]+)s label=build app branch=main$/\1/p" "$POOL/history.log")
# The lane was free, so the wait is at most the time the run took to start. A run that
# starts just before a new second begins logs 1s.
[ -n "$waited" ] && [ "$waited" -le "$took" ] &&
    grep -qE "release pid=$A slot=1 hold=[0-9]+s label=build app$" "$POOL/history.log" &&
    pass "history.log has the run's acquire and release lines" || fail "history, for a run that took ${took}s to start: $(cat "$POOL/history.log")"

"$LANE" run --pool test -- sh -c 'exit 3' 2>/dev/null
[ $? = 3 ] && pass "the run exits with its command's code" || fail "the command's exit code was lost"
out=$("$LANE" run --pool test -- sh -c 'echo "$PULLMAN_LANE_HELD"; '"$LANE"' run --pool test --wait 5 -- echo inner' 2>/dev/null)
[ "$out" = "test:1"$'\n'"inner" ] &&
    pass "a run inside another runs straight through, without waiting on its own lane" ||
    fail "nested run: $out"
"$LANE" run --pool test 2>/dev/null
[ $? = 64 ] && pass "a run without a command exits 64" || fail "a bad call did not exit 64"
"$LANE" run --pool ../x -- true 2>/dev/null
[ $? = 64 ] && pass "a pool name that leaves the lanes directory exits 64" || fail "--pool ../x was taken"
"$LANE" run --pool nowhere -- missing-program-xyz 2>/dev/null
[ $? = 127 ] && pass "a command that does not exist exits 127, as from a shell" ||
    fail "a missing command did not exit 127"
mkdir "$R/bin"
printf '#!/bin/sh\ntouch "%s"\n' "$T/planted" | tee "$R/git" >"$R/bin/git"
chmod +x "$R/git" "$R/bin/git"
for entry in bin ""; do
    rm -f "$T/planted"
    PATH="$entry:$PATH" "$LANE" run --pool test --label "planted '$entry'" --supersede -- true 2>/dev/null
    rc=$?
    [ "$rc" = 0 ] && [ ! -e "$T/planted" ] &&
        grep -qF "label=planted '$entry' branch=main" "$POOL/history.log" &&
        pass "a run never starts the worktree's own git through the PATH entry '$entry'" ||
        fail "PATH entry '$entry': exit $rc, planted git ran: $([ -e "$T/planted" ] && echo yes), $(tail -2 "$POOL/history.log")"
done
rm -r "${R:?}/bin" "$R/git"

section "the number of lanes"
out=$("$LANE" run --pool fresh -- true 2>&1)
printf '%s' "$out" | contains -F "takes lane 1 of pool 'fresh' (1 lane by default" &&
    [ -d "$PULLMAN_STATE_ROOT/.lanes/fresh" ] &&
    pass "a pool nobody declared has one lane, in its own directory under the state root" ||
    fail "undeclared pool: $out"
cat >"$HOME/.config/pullman/machine.toml" <<'EOF'
[[pools]]
name = "test"
total = 2
reserve = 1

[[pools]]
name = "devices"
kind = "leases"
dir = "/tmp"
EOF
out=$("$LANE" run --pool test --lanes 5 -- true 2>&1)
printf '%s' "$out" | contains -F "(2 lanes from machine.toml)" &&
    pass "a pool machine.toml declares keeps its total whatever --lanes says" || fail "declared pool: $out"
"$LANE" run --pool devices -- true 2>"$T/err"
[ $? = 64 ] && contains "leases pool" <"$T/err" &&
    pass "a leases pool is refused, since it leases devices" || fail "leases pool: $(cat "$T/err")"
hold h --pool test
H=$LAST
until_true "[ -e '$IN/h' ]" || fail "the person's run never started"
CLAUDECODE=1 "$LANE" run --pool test --wait 0 -- true 2>"$T/err"
[ $? = 76 ] && contains -F "1 for agents" <"$T/err" &&
    pass "an agent may not take the reserved lane, and gives up with 76 when --wait runs out" ||
    fail "agent cap: $(cat "$T/err")"
out=$("$LANE" run --pool test --wait 5 -- sh -c "sed -n 1p '$POOL/slot-2'; echo \$PPID" 2>/dev/null)
[ "$(printf '%s' "$out" | sed -n 1p)" = "$(printf '%s' "$out" | sed -n 2p)" ] &&
    pass "a person's run takes the reserved lane at once" || fail "reserved lane: $out"
touch "$GO/h"
wait "$H"
rm "$HOME/.config/pullman/machine.toml"

section "the queue"
hold a --pool test --label first
A=$LAST
until_true "[ -e '$IN/a' ]" || fail "the holder never started"
hold b --pool test --label normal
B=$LAST
until_true "[ -s '$POOL/wait-$B' ]" || fail "the normal run took no ticket"
hold c --pool test --label urgent --priority high
C=$LAST
until_true "[ -s '$POOL/wait-$C' ]" || fail "the high run took no ticket"
[ "$(line 4 "$POOL/wait-$B")" = 0 ] && [ "$(line 4 "$POOL/wait-$C")" = 1 ] &&
    [ "$(line 7 "$POOL/wait-$B")" = 1 ] && [ "$(line 8 "$POOL/wait-$B")" = v=2 ] &&
    [ "$(line 9 "$POOL/wait-$B")" = "$(line 2 "$POOL/wait-$B")" ] && [ -z "$(line 10 "$POOL/wait-$B")" ] &&
    pass "a ticket holds the priority as a digit, the cap, v=2 and the epoch it ranks from" ||
    fail "tickets: $(cat "$POOL/wait-$B") / $(cat "$POOL/wait-$C")"
until_true "contains -F 'held by: 1=pid $A' <'$T/b.err'" &&
    contains -F "normal waits for a lane of pool 'test' (1 lane by default" <"$T/b.err" &&
    pass "a waiter says what it waits for and who holds the lanes" || fail "waiting: $(cat "$T/b.err")"
touch "$GO/a"
until_true "[ -e '$IN/c' ]" || fail "the high run never got the lane"
[ ! -e "$IN/b" ] && [ -e "$POOL/wait-$B" ] &&
    pass "a high run takes the lane before a normal one that came first" ||
    fail "the normal run went first"
"$LANE" run --pool test --wait 0 -- true 2>"$T/err"
[ $? = 76 ] && ! ls "$POOL" | contains "^wait-$" && grep -q "giveup pid=" "$POOL/history.log" &&
    pass "a run whose wait runs out exits 76, leaves no ticket and logs giveup" ||
    fail "wait: $(cat "$T/err")"
[ "$(line 11 "$POOL/wait-$B")" = picks ] && [ -e "$POOL/.next" ] &&
    pass "a ticket says its run reads the picks, and the pool says it can be ordered" || fail "picks: $(cat "$POOL/wait-$B")"
# Outside the picked worktree.
cd "$T" || exit 1
hold d --pool test --label unpicked --priority high
D=$LAST
cd "$R" || exit 1
until_true "[ -s '$POOL/wait-$D' ]" || fail "the second high run took no ticket"
printf '%s\t%s\n' "$(line 5 "$POOL/wait-$B")" "$(($(date +%s) - 100))" >"$T/next" && mv "$T/next" "$POOL/.next"
touch "$GO/c"
until_true "[ -e '$IN/b' ] || [ -e '$IN/d' ]" || fail "neither run got the lane"
[ -e "$IN/b" ] && [ ! -e "$IN/d" ] &&
    pass "a run of a picked worktree goes before a high one of another" || fail "the pick did not go first"
[ "$(cut -f2 "$POOL/.next")" -gt "$(($(date +%s) - 90))" ] &&
    pass "a pick is renewed while its worktree queues" || fail "the pick was not renewed: $(cat "$POOL/.next")"
touch "$GO/b" "$GO/d"
wait "$A" "$B" "$C" "$D" && pass "every run of the queue ended well" || fail "a queued run failed"
rm -f "$GO"/*

section "status and reprioritize"
hold a --pool test --label first
A=$LAST
until_true "[ -e '$IN/a' ]" || fail "the holder never started"
"$LANE" run --pool test --label later -- true 2>/dev/null &
W=$!
until_true "[ -s '$POOL/wait-$W' ]" || fail "the waiter took no ticket"
out=$("$LANE" status --pool test)
printf '%s\n' "$out" | contains -E "^1 +$A " && printf '%s\n' "$out" | contains -E "^1 +$W +normal .* later$" &&
    pass "status lists who holds each lane and who waits, in order" || fail "status: $out"
arrival=$(line 2 "$POOL/wait-$W")
"$LANE" reprioritize --pool test --pid "$W" --arrival 1 --priority high 2>"$T/err"
[ $? = 1 ] && contains "joined the queue at" <"$T/err" &&
    pass "reprioritize refuses a waiter that joined at another time" || fail "reprioritize CAS: $(cat "$T/err")"
"$LANE" reprioritize --pool test --pid "$W" --arrival "$arrival" --priority urgent 2>/dev/null
[ $? = 64 ] && pass "reprioritize refuses a priority it does not know with 64" || fail "a bad priority was taken"
"$LANE" reprioritize --pool test --pid "$W" --arrival "$arrival" --priority high 2>/dev/null &&
    [ "$(line 4 "$POOL/wait-$W")" = 1 ] && grep -q "reprioritize pid=$W from=normal to=high" "$POOL/history.log" &&
    pass "reprioritize rewrites the priority line and logs it" || fail "reprioritize: $(cat "$POOL/wait-$W")"
touch "$GO/a"
wait "$A" "$W"
"$LANE" status --pool test --history 2 | contains "release pid=$W" &&
    pass "status --history tails the pool's log" || fail "status --history"
rm -f "$GO"/*

section "lanes held by others"
# A live process that started now, standing in for a board.
sleep 600 &
LIVE=$!
disown "$LIVE"
on_exit "kill $LIVE 2>/dev/null"
printf '%s\n%s\nboard: lane cap 1\n' "$LIVE" "$(date +%s)" >"$POOL/slot-1"
"$LANE" run --pool test --wait 0 -- true 2>/dev/null
[ $? = 76 ] && pass "a lane a live board holds back is not taken" || fail "a held lane was taken"
printf '%s\n%s\nold build\n' "$LIVE" 1000 >"$POOL/slot-1"
"$LANE" run --pool test --wait 5 -- true 2>/dev/null &&
    pass "a lane whose holder pid now names a later process is taken back" || fail "a reused pid kept its lane"
sh -c 'exit 0' &
DEAD=$!
wait "$DEAD"
printf '%s\n%s\ngone\n' "$DEAD" "$(date +%s)" >"$POOL/slot-1"
"$LANE" run --pool test --wait 5 -- true 2>/dev/null && [ ! -e "$POOL/slot-1" ] &&
    pass "a dead holder's lane is taken back" || fail "a dead holder kept its lane"
printf '%s\n%s\nx\n0\n\n\n1\nv=3\n%s\n' "$LIVE" "$(date +%s)" "$(date +%s)" >"$POOL/wait-$LIVE"
"$LANE" run --pool test --wait 5 -- true 2>"$T/err"
[ $? = 65 ] && contains -F "format v=3" <"$T/err" &&
    pass "a ticket in a newer format stops the run with 65 rather than being misread" ||
    fail "newer ticket: $(cat "$T/err")"
rm -f "$POOL/wait-$LIVE"

section "signals and a dead runner"
"$LANE" run --pool test -- bash -c "trap 'touch $IN/termed; exit 5' TERM; touch $IN/s; while :; do sleep 0.05; done" 2>/dev/null &
S=$!
until_true "[ -e '$IN/s' ]" || fail "the command never started"
kill -TERM "$S"
wait "$S"
rc=$?
[ "$rc" = 5 ] && [ -e "$IN/termed" ] && [ ! -e "$POOL/slot-1" ] &&
    pass "TERM reaches the command, and the lane is given back once it has exited" ||
    fail "TERM: exit $rc, $(ls "$IN" "$POOL")"
hold a --pool test
A=$LAST
until_true "[ -e '$IN/a' ]" || fail "the holder never started"
"$LANE" run --pool test -- true 2>/dev/null &
W=$!
until_true "[ -s '$POOL/wait-$W' ]" || fail "the waiter took no ticket"
kill -TERM "$W"
wait "$W"
rc=$?
[ "$rc" = 143 ] && [ ! -e "$POOL/wait-$W" ] &&
    pass "a waiter that is stopped leaves the queue" || fail "stopped waiter: exit $rc"
touch "$GO/a"
wait "$A"
"$LANE" run --pool test -- bash -c "echo \$\$ >$IN/kpid; while :; do sleep 0.05; done" 2>/dev/null &
K=$!
until_true "[ -s '$IN/kpid' ]" || fail "the command never started"
kill -KILL "$K"
wait "$K" 2>/dev/null
until_true "! kill -0 $(cat "$IN/kpid") 2>/dev/null" &&
    pass "a runner killed outright has its command stopped by its guard" ||
    fail "the command outlived its killed runner"
"$LANE" run --pool test --wait 5 -- true 2>/dev/null &&
    pass "and its lane goes to the next run" || fail "a killed runner kept its lane"
# A person's stop has a third line. An app run that takes the lane leaves it out.
for why in "Pullman\nstopped|was stopped from Pullman" "an app run|gave its lane up to an app run"; do
    rm -f "$IN/ppid"
    "$LANE" run --pool test --label "slow build" -- bash -c "echo \$\$ >$IN/ppid; while :; do sleep 0.05; done" 2>"$T/stopped.err" &
    P=$!
    until_true "[ -s '$IN/ppid' ]" || fail "the command never started"
    printf '%s\n%b\n' "$$" "${why%|*}" >"$POOL/.preempt-$P"
    kill -TERM "$(cat "$IN/ppid")"
    wait "$P"
    rc=$?
    [ "$rc" = 75 ] && [ ! -e "$POOL/slot-1" ] && [ ! -e "$POOL/.preempt-$P" ] &&
        contains -F "slow build ${why#*|} while it ran" <"$T/stopped.err" &&
        grep -qE "preempted pid=$P slot=1 hold=[0-9]+s label=slow build$" "$POOL/history.log" &&
        pass "a run that ${why#*|} exits 75, says so and gives its lane back" ||
        fail "ended run: exit $rc, $(cat "$T/stopped.err"), $(ls -A "$POOL")"
done
rm -f "$GO"/*

section "--supersede"
hold a --pool test --label other
A=$LAST
until_true "[ -e '$IN/a' ]" || fail "the holder never started"
"$LANE" run --pool test --label suite --supersede -- true 2>"$T/old.err" &
OLD=$!
until_true "[ -s '$POOL/wait-$OLD' ]" || fail "the older run took no ticket"
[ "$(line 10 "$POOL/wait-$OLD")" = supersede ] &&
    pass "a run that may be superseded says so on its ticket's tenth line" || fail "ticket: $(cat "$POOL/wait-$OLD")"
# The older run's place, set far back so taking it over shows.
sed '9s/.*/1000/' "$POOL/wait-$OLD" >"$T/ticket" && mv "$T/ticket" "$POOL/wait-$OLD"
"$LANE" run --pool test --label suite -- true 2>/dev/null &
PLAIN=$!
until_true "[ -s '$POOL/wait-$PLAIN' ]" || fail "the plain run took no ticket"
"$LANE" run --pool test --label suite --supersede -- true 2>/dev/null &
NEW=$!
wait "$OLD"
rc=$?
[ "$rc" = 71 ] && contains "newer run of the same work" <"$T/old.err" &&
    grep -q "superseded pid=$OLD waited=[0-9]*s label=suite" "$POOL/history.log" &&
    pass "an older run of the same work leaves the queue with 71" || fail "older run: exit $rc, $(cat "$T/old.err")"
until_true "[ \"\$(line 9 '$POOL/wait-$NEW')\" = 1000 ]" &&
    pass "the newer run takes over the older one's place" || fail "newer ticket: $(cat "$POOL/wait-$NEW")"
kill -0 "$PLAIN" 2>/dev/null && [ -e "$POOL/wait-$PLAIN" ] &&
    pass "a run without --supersede is left alone, even with the same label" || fail "the plain run left"
# Its own repo, since a commit in the first would supersede the newer run waiting there too.
R2="$T/repo2"
git init -q -b main "$R2"
git -C "$R2" commit -q --allow-empty -m one
(cd "$R2" && exec "$LANE" run --pool test --label moved --supersede -- true) 2>"$T/moved.err" &
MOVED=$!
until_true "[ -s '$POOL/wait-$MOVED' ]" || fail "the run took no ticket"
git -C "$R2" commit -q --allow-empty -m two
wait "$MOVED"
rc=$?
[ "$rc" = 71 ] && contains "HEAD moved from" <"$T/moved.err" && contains "push" <"$T/moved.err" &&
    pass "a run whose worktree's HEAD moved while it waited leaves with 71, and says to push again" ||
    fail "HEAD moved: exit $rc, $(cat "$T/moved.err")"
touch "$GO/a"
wait "$A" "$PLAIN" "$NEW" && pass "the runs still queued then ran" || fail "a run after the superseded ones failed"
rm -f "$GO"/*

section "one pool shared with the bash lane script"
SCRIPT="$FIXTURES/lane-script.sh"
SHARED="$T/shared"
mkdir -p "$SHARED"
rm -f "$IN"/* "$GO"/*
cat >"$HOME/.config/pullman/machine.toml" <<EOF
[[pools]]
name = "shared"
dir = "$SHARED"
total = 2
EOF
# A command that finds more than two inside marks an overflow.
export LIMIT=2
pids=()
for id in a b c; do
    hold "$id" --pool shared --label "ours $id"
    pids+=("$LAST")
done
for id in d e f; do
    bash "$SCRIPT" "$SHARED" 2 "script $id" bash -c "$(blocker "$id")" &
    pids+=("$!")
done
until_true "[ \"\$(ls '$IN' | wc -l)\" -eq 2 ] && [ \"\$(ls '$SHARED' | grep -c '^wait-')\" -eq 4 ]" ||
    fail "two runs never held the lanes with four queued: $(ls "$IN" "$SHARED")"
for _ in 1 2 3 4 5 6; do
    id=$(ls "$IN" | head -1)
    [ -n "$id" ] || until_true "[ -n \"\$(ls '$IN')\" ]"
    id=$(ls "$IN" | head -1)
    touch "$GO/$id"
    until_true "[ ! -e '$IN/$id' ]" || fail "$id never finished"
done
ok=1
for pid in "${pids[@]}"; do wait "$pid" || ok=0; done
[ "$ok" = 1 ] && [ ! -e "$T/overflow" ] && [ "$(ls "$GO" | wc -l)" -eq 6 ] &&
    pass "six runs, three of each, share two lanes without a third command ever inside" ||
    fail "shared pool: overflow=$([ -e "$T/overflow" ] && echo yes), $(ls "$GO")"
[ "$(grep -c ' acquire ' "$SHARED/history.log")" = 6 ] && [ "$(grep -c ' release ' "$SHARED/history.log")" = 6 ] &&
    [ "$(ls -A "$SHARED" | sort | paste -sd' ' -)" = ".next history.log" ] &&
    pass "both log each lane taken and given back, and leave nothing behind" ||
    fail "shared pool left: $(ls -a "$SHARED")"
# A holder that died before it wrote `ts` leaves a lock that ages from its folder's own time.
mkdir "$SHARED/.lock"
touch -t 202001010000 "$SHARED/.lock"
bash "$SCRIPT" "$SHARED" 2 "old lock" touch "$T/stole" &
STEALER=$!
until_true "! kill -0 $STEALER 2>/dev/null" || kill "$STEALER"
wait "$STEALER" && [ -e "$T/stole" ] && [ ! -e "$SHARED/.lock" ] &&
    pass "the script takes over an old lock that has no ts file" ||
    fail "the script did not take over an old lock without a ts file: $(ls -A "$SHARED")"
unset LIMIT
rm "$HOME/.config/pullman/machine.toml"
rm -f "$GO"/*

section "the test suite queues through pullman-lane"
S="$T/suite"
mkdir -p "$S/tests"
cp "$TESTS/run.sh" "$TESTS/suite_lock.py" "$S/tests/"
# shellcheck disable=SC2016 # expands when the stand-in test runs.
printf '#!/usr/bin/env bash\necho "${PULLMAN_LANE_HELD:-none}" >>"%s"\n' "$T/suite-ran" >"$S/tests/board-a-test.sh"
git init -q -b main "$S"
git -C "$S" add -A
git -C "$S" commit -qm one
# Both runs test the same tree, and the second must not skip what the first passed.
export PULLMAN_TEST_FORCE=1
out=$(cd "$S" && PULLMAN_LANE_BINARY="$LANE" bash tests/run.sh 2>&1)
rc=$?
[ "$rc" = 0 ] && [ "$(cat "$T/suite-ran")" = test:1 ] &&
    printf '%s' "$out" | contains -F "queues for a lane through $LANE" &&
    grep -q "acquire pid=[0-9]* slot=1 .* label=test suite branch=main" "$POOL/history.log" &&
    grep -qs "main in " "$S/.git/pullman-test-suite".*.lock &&
    pass "a whole-suite run takes a lane of the test pool and the suite lock inside it" ||
    fail "suite through the lane: exit $rc, $out"
printf '%s' "$out" | contains -F "takes lane 1 of pool 'test' (3 lanes from --lanes)" &&
    pass "and the test pool has three lanes when machine.toml does not declare it" || fail "suite lanes: $out"
out=$(cd "$S" && bash tests/run.sh 2>&1)
printf '%s' "$out" | contains "suite lock only" &&
    pass "without pullman-lane built it says the suite takes the suite lock only" || fail "no lane: $out"

finish
