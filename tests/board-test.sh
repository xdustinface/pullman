#!/usr/bin/env bash
# Tests for the local ops board (scripts/board).
#
# The board's whole job is to be honest about a machine it does not control, so
# what is tested is mostly the ways that honesty can fail: a half-written pool
# file read as free, a gate artifact from another tree read as a pass, a GitHub
# outage read as "no open pull requests", a request that reaches `subprocess`
# before it is validated.
#
# Everything runs against the real modules, real `git`, real `curl` and the real
# `scripts/gate-verify.sh`, in temp directories. No toolchain, no network: the
# `gh` calls go through a stub on PATH. Run standalone:
#
#   bash scripts/tests/board-test.sh
set -uo pipefail

# Clear the caller's git environment before anything else.
#
# This runs as a pre-commit hook, and pre-commit hands a hook the outer repo's
# git environment. `git init` under an inherited GIT_DIR re-initialises that repo
# instead of the fixture, and every later `git -C <fixture>` then operates on the
# real checkout: the first run inside the hook staged a deletion of the entire
# tree. Clearing these is what makes the fixture repo a fixture.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY \
    GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_COMMON_DIR GIT_PREFIX \
    GIT_CONFIG GIT_CONFIG_COUNT GIT_AUTHOR_DATE GIT_COMMITTER_DATE 2>/dev/null || true

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
BOARD="$ROOT/scripts/board"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/board-test.XXXXXX")"
FAILURES=0
SERVER_PID=""
# The machine's record of a breakage claimed on dev feeds an item into every
# snapshot, so a real claim would change what the endpoint checks below see.
export PATCHLY_DEV_RED_DIR="$WORK/dev-red"
SLEEPERS=()

cleanup() {
    [ -z "$SERVER_PID" ] || kill "$SERVER_PID" 2>/dev/null || true
    for pid in ${SLEEPERS[@]+"${SLEEPERS[@]}"}; do kill "$pid" 2>/dev/null || true; done
    rm -rf "$WORK"
}
trap cleanup EXIT

fail() { echo "FAIL: $*" >&2; FAILURES=$((FAILURES + 1)); }
pass() { echo "  ok  $*"; }
section() { echo; echo "== $* =="; }

# Assert a Python expression over the dumped snapshot in $1. `d` is the parsed
# state. Keeping the assertions as expressions is what lets one helper cover
# every shape without a query language.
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

# A pid that is running for the duration of the test, and one that is not.
#
# Both detach their descriptors. These run inside a command substitution, and a
# background child that inherits its stdout keeps that pipe open for its whole
# life, so a bare `sleep 300 &` would hang the assignment reading it for five
# minutes rather than returning a pid.
live_pid() {
    sleep 300 >/dev/null 2>&1 &
    local pid=$!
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

# Every external call is bounded. A wedged `git`, `curl` or board process must
# fail the test with a message, not hang a pre-push hook indefinitely.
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

# ---------------------------------------------------------------------------
section "pool files, including the ones that are half written"
# ---------------------------------------------------------------------------
SLOTS="$WORK/slots"
mkdir -p "$SLOTS"
HOLDER=$(live_pid)
OLD_HOLDER=$(live_pid)
GONE=$(dead_pid)
W_DEVRED=$(live_pid)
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

printf '%s\n%s\njust gate\n1\n/repo/wt/h\nfeat/h\n3\nv=2\n' "$W_HIGH" "$(($(date +%s) - 900))" >"$SLOTS/wait-$W_HIGH"
printf '%s\n%s\njust gate\n2\n/repo/wt/r\nfix/dev-red-r\n3\nv=2\n' "$W_DEVRED" "$(($(date +%s) - 10))" >"$SLOTS/wait-$W_DEVRED"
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
release_command = ["bash", "sim-pool.sh", "release", "--udid", "{key}"]

[[pools]]
kind = "leases"
name = "emulators"
dir = "$LEASES_EMU"
key = "slot"
fields = ["pid", "epoch"]
release_command = ["bash", "emu-pool.sh", "release", "--slot", "{key}"]
EOF

if dump "$WORK/pools.toml" "$WORK/pools.json"; then
    S='d["panels"]["lanes"]["data"]["slots"]'
    check "$WORK/pools.json" "len($S) == 4" "every configured lane is reported"
    check "$WORK/pools.json" "$S[0]['pid'] == $HOLDER and $S[0]['alive'] is True" "a live holder is alive"
    check "$WORK/pools.json" "$S[0]['branch'] == 'feat/a'" "the five-line layout parses whole"
    check "$WORK/pools.json" "$S[1]['label'] == 'cargo-test' and $S[1]['branch'] is None" \
        "a three-line lane file parses without its trailing fields"
    check "$WORK/pools.json" "$S[2]['alive'] is False" "a holder that has exited is not alive"
    check "$WORK/pools.json" "$S[3]['occupied'] is True and $S[3]['pid'] is None" \
        "a half-written lane file reads as taken, never as free"
    check "$WORK/pools.json" "$S[3]['malformed'] is not None" "and it says why it could not be read"
    check "$WORK/pools.json" "$S[3]['reserved'] is True" "the top lane is the reserved one"

    Q='d["panels"]["lanes"]["data"]["waiters"]'
    check "$WORK/pools.json" "[w['pid'] for w in $Q if w['rank'] == 1] == [$W_DEVRED]" \
        "dev-red ranks ahead of an earlier high arrival"
    check "$WORK/pools.json" "[w['pid'] for w in $Q if w['rank'] == 2] == [$W_HIGH]" \
        "high priority ranks ahead of an earlier normal arrival"
    check "$WORK/pools.json" "[w['priority'] for w in $Q if w['pid'] == $W_DEVRED] == ['dev-red']" \
        "the dev-red rank reads back as a word, not as malformed"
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
    check "$WORK/pools.json" "$P[0]['data']['leases'][0]['extra']['worktree'] == '/repo/wt/a'" \
        "a lease pool's trailing fields are read by the names the config gives"
    check "$WORK/pools.json" "$P[1]['data']['leases'][0]['alive'] is False" \
        "a lease whose owner has exited is reported dead"
    check "$WORK/pools.json" "$P[1]['data']['leases'][1]['owner'] is None" \
        "a lease with an unreadable owner is not claimed to be owned"

    check "$WORK/pools.json" \
        "any(i['kind'] == 'lease' and i['severity'] == 'stuck' for i in d['items'])" \
        "a dead-owner lease is stuck"
    check "$WORK/pools.json" \
        "any('release --slot 3' in (i['command'] or '') for i in d['items'])" \
        "and it offers the pool's own release command"
    check "$WORK/pools.json" \
        "any(i['key'] == 'lane-3' and i['severity'] == 'attention' for i in d['items'])" \
        "a leaked lane is attention, not stuck: the next build reclaims it"
    check "$WORK/pools.json" "any(i['key'] == 'lane-4-malformed' for i in d['items'])" \
        "an unreadable lane raises an item of its own"
fi

# ---------------------------------------------------------------------------
section "the lane history log"
# ---------------------------------------------------------------------------
HIST=$(python3 -c "
import sys
sys.path.insert(0, '$BOARD')
from providers.slots import parse_history_line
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
DEVRED=$(python3 -c "
import sys
sys.path.insert(0, '$BOARD')
from providers.slots import parse_history_line
print(parse_history_line('2026-07-25T14:05:00 acquire pid=97 slot=3 prio=2 wait=3s label=x')['prio'],
      parse_history_line('2026-07-25T14:05:00 acquire pid=97 slot=3 prio=dev-red wait=3s label=x')['prio'])
" 2>&1)
[ "$DEVRED" = "dev-red dev-red" ] && pass "a dev-red event reads as dev-red, as a rank or a word" \
    || fail "dev-red history event (got: $DEVRED)"

# Only the waiter sets dev-red, and the control script refuses it by hand, so
# the page must not offer a Lower that would demote the build every branch waits on.
if command -v node >/dev/null 2>&1; then
    WC=$(python3 - "$ROOT" <<'EXTRACT' | node 2>&1
import pathlib, sys
page = (pathlib.Path(sys.argv[1]) / "scripts/board/web/index.html").read_text()
start = page.index("function waiterControls(w, control, pool) {")
fn = page[start:page.index("\n}\n", start) + 3]
print("const esc = s => String(s);\n" + fn + """
const base = { alive: true, arrival: 1, format_version: 2, pid: 7 };
const c = { reprioritize: true };
const red = waiterControls({ ...base, priority: "dev-red" }, c, "build lanes");
const high = waiterControls({ ...base, priority: "high" }, c, "build lanes");
console.log(!red.includes("data-prio"), high.includes("Lower"));
""")
EXTRACT
)
    [ "$WC" = "true true" ] && pass "a dev-red waiter is offered no bump or lower, a high one still is" \
        || fail "dev-red waiter controls (got: $WC)"
fi

# Remove inside a card leaves the card only once the removal is confirmed, so a
# cancel keeps the reader where they were.
if command -v node >/dev/null 2>&1; then
    RM=$(python3 - "$ROOT" <<'EXTRACT' | node 2>&1
import pathlib, sys
page = (pathlib.Path(sys.argv[1]) / "scripts/board/web/index.html").read_text()
start = page.index("async function todoAction(kind, id, confirmed = null) {")
fn = page[start:page.index("\n}\n", start) + 3]
print(fn + """
let STATE = { todos: [{ id: "a1", prompt: "the prompt", running: false }] };
let TOKEN = "t", ETAG = null, answer = false, left = 0, posted = 0;
const confirm = () => answer;
const toast = () => {};
const poll = async () => {};
const render = () => {};
const fetch = async () => { posted++; return { ok: true, json: async () => ({ ok: true }) }; };
(async () => {
  await todoAction("remove", "a1", () => left++);
  const cancelled = [left, posted].join(",");
  answer = true;
  await todoAction("remove", "a1", () => left++);
  console.log(cancelled, [left, posted].join(","));
})();
""")
EXTRACT
)
    [ "$RM" = "0,0 1,1" ] && pass "a cancelled Remove keeps the card open, a confirmed one leaves it" \
        || fail "remove inside a card (got: $RM)"
fi

# ---------------------------------------------------------------------------
section "the clean-tree hash shortcut, against the real gate_tree_hash"
# ---------------------------------------------------------------------------
REPO="$WORK/repo"
mkdir -p "$REPO" "$WORK/nohooks"
git -C "$REPO" init -q -b main
# Belt and braces against the inherited-environment trap above: if `git init`
# did not produce a repo rooted at the fixture, every assertion below would be
# made against whatever repo it did find. Stop rather than touch it.
ACTUAL_ROOT=$(git -C "$REPO" rev-parse --show-toplevel 2>/dev/null)
if [ "$(cd "$ACTUAL_ROOT" 2>/dev/null && pwd -P)" != "$(cd "$REPO" && pwd -P)" ]; then
    echo "FAIL: the fixture repo resolved to '$ACTUAL_ROOT', not '$REPO'. Refusing to continue." >&2
    exit 1
fi
git -C "$REPO" config user.email board@test
git -C "$REPO" config user.name board
# The developer's own hooks have no business running inside a fixture.
git -C "$REPO" config core.hooksPath "$WORK/nohooks"
echo one >"$REPO/a.txt"
# Gate artifacts live in the worktree, so a real repo gitignores them. Without
# that the artifacts are untracked files, every tree reads as not-clean, and
# nothing could ever be verified.
printf '.gate-runs/\n' >"$REPO/.gitignore"
git -C "$REPO" add -A && git -C "$REPO" commit -qm one
HEAD_SHA=$(git -C "$REPO" rev-parse HEAD)
# gate-verify.sh, the oracle below, works out the tier an ios label owes from the
# diff against origin/dev, so the fixture carries one at its first commit.
git -C "$REPO" update-ref refs/remotes/origin/dev HEAD

# shellcheck source=../lib/gate-tree.sh
source "$ROOT/scripts/lib/gate-tree.sh"
REAL_HASH=$(gate_tree_hash "$REPO")
SHORTCUT=$(python3 -c "
import sys
sys.path.insert(0, '$BOARD')
from providers.worktrees import clean_tree_hash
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

# ---------------------------------------------------------------------------
section "gate verdicts, with scripts/gate-verify.sh as the oracle"
# ---------------------------------------------------------------------------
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
enabled = true
gate_dir = ".gate-runs"
gates = ["ios"]
gate_command = "just gate   # in {worktree}"
EOF

verdict_of() {
    dump "$WORK/repo.toml" "$WORK/gates.json" || return 1
    value "$WORK/gates.json" "d['worktrees'][0]['verdict']"
}

# green
artifact "$REAL_HASH" ios 0 false '[]' "$REAL_HASH"
[ "$(verdict_of)" = "verified" ] && pass "a green artifact at this exact tree is verified" \
    || fail "a green artifact at this exact tree should be verified (got $(verdict_of))"
bounded 60 bash "$ROOT/scripts/gate-verify.sh" --dir "$REPO" ios >/dev/null 2>&1 \
    && pass "and gate-verify.sh agrees" || fail "gate-verify.sh disagrees with 'verified'"

# green, but hooks matched no file: gate-verify calls this OK, so the board must too
artifact "$REAL_HASH" ios 0 false '["check yaml", "cargo clippy (workspace, -D warnings)"]' "$REAL_HASH"
[ "$(verdict_of)" = "verified" ] \
    && pass "hooks that matched no file are a caveat on a pass, not a skip" \
    || fail "skipped hooks must not empty the green bucket (got $(verdict_of))"
DETAIL=$(value "$WORK/gates.json" "d['worktrees'][0]['verdict_detail']")
case "$DETAIL" in
    *"2 hook(s)"*) pass "and the count of skipped hooks is surfaced, not hidden" ;;
    *) fail "the skipped-hook count is not surfaced (got: $DETAIL)" ;;
esac
# Captured rather than piped: `pipefail` would otherwise take gate-verify's own
# non-zero exit as the pipeline's status and read a matched grep as a failure.
VERIFY=$(bounded 60 bash "$ROOT/scripts/gate-verify.sh" --dir "$REPO" ios 2>&1)
case "$VERIFY" in
    *"hook(s) skipped"*) pass "and gate-verify.sh reports the same caveat" ;;
    *) fail "gate-verify.sh does not report the skipped hooks (got: $VERIFY)" ;;
esac

# red
artifact "$REAL_HASH" ios 1 false '[]' "$REAL_HASH"
[ "$(verdict_of)" = "failed" ] && pass "a non-zero exit is failed" \
    || fail "a non-zero exit should be failed (got $(verdict_of))"
bounded 60 bash "$ROOT/scripts/gate-verify.sh" --dir "$REPO" ios >/dev/null 2>&1 \
    && fail "gate-verify.sh passed a red artifact" || pass "and gate-verify.sh fails it too"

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
sed 's/gates = \["ios"\]/gates = ["hooks"]/' "$WORK/repo.toml" >"$WORK/hooks.toml"
dump "$WORK/hooks.toml" "$WORK/hooks.json"
case "$(value "$WORK/hooks.json" "d['worktrees'][0]['verdict'], d['worktrees'][0]['verdict_detail']")" in
    *unverified*"recorded by a push"*) pass "a push-recorded hooks artifact is never verified, and says why" ;;
    *) fail "a push-recorded hooks artifact should be unverified (got: $(value "$WORK/hooks.json" "d['worktrees'][0]['verdict_detail']"))" ;;
esac
bounded 60 bash "$ROOT/scripts/gate-verify.sh" --dir "$REPO" hooks >/dev/null 2>&1 \
    && fail "gate-verify.sh passed a push-recorded hooks artifact" || pass "and gate-verify.sh refuses it too"
rm -f "$RUNS/$REAL_HASH-hooks.json"

# mutated: the run changed the tree it was attesting
artifact "$REAL_HASH" ios 0 false '[]' "0000000000000000000000000000000000000000000000000000000000000000"
[ "$(verdict_of)" = "mutated" ] && pass "a gate that moved the tree while running is mutated" \
    || fail "a post-run hash mismatch should be mutated (got $(verdict_of))"
VERIFY=$(bounded 60 bash "$ROOT/scripts/gate-verify.sh" --dir "$REPO" ios 2>&1)
case "$VERIFY" in
    *"mutated the tree"*) pass "and gate-verify.sh names the same problem" ;;
    *) fail "gate-verify.sh does not report the mutation (got: $VERIFY)" ;;
esac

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

# A fast-tier pass (#8275) is green only where the diff asks no more of it, and
# the board works that out from the diff, never from the artifact.
TIER_HASH=$(gate_tree_hash "$REPO")
artifact "$TIER_HASH" ios 0 false '[]' "$TIER_HASH" '"gate_tier": "fast",'
[ "$(verdict_of)" = "verified" ] && pass "a fast pass on a tree that requires no more is verified" \
    || fail "a fast pass on a fast tree should be verified (got $(verdict_of))"
check "$WORK/gates.json" "d['worktrees'][0]['gates'][0]['tier'] == 'fast' and 'passed (fast)' in d['worktrees'][0]['verdict_detail']" \
    "and it says the pass was the fast tier"
VERIFY=$(bounded 60 bash "$ROOT/scripts/gate-verify.sh" --dir "$REPO" ios 2>&1)
case "$VERIFY" in
    *"exit 0, fast, ran"*) pass "and gate-verify.sh agrees, naming the tier" ;;
    *) fail "gate-verify.sh disagrees with a fast pass on a fast tree (got: $VERIFY)" ;;
esac
mkdir -p "$REPO/apps/ios/Patchly"
echo plist >"$REPO/apps/ios/Patchly/Info.plist"
git -C "$REPO" add -A && git -C "$REPO" commit -qm trigger
TIER_HASH=$(gate_tree_hash "$REPO")
artifact "$TIER_HASH" ios 0 false '[]' "$TIER_HASH" '"gate_tier": "fast",'
[ "$(verdict_of)" = "unverified" ] && pass "a fast pass on a tree a trigger requires full is not green" \
    || fail "a fast pass on a full-required tree should not be verified (got $(verdict_of))"
check "$WORK/gates.json" "'requires the full tier (trigger apps/ios/Patchly/Info.plist)' in d['worktrees'][0]['verdict_detail']" \
    "and it names the trigger"
bounded 60 bash "$ROOT/scripts/gate-verify.sh" --dir "$REPO" ios >/dev/null 2>&1 \
    && fail "gate-verify.sh passed a fast artifact on a full-required tree" || pass "and gate-verify.sh refuses it too"
artifact "$TIER_HASH" ios 0 false '[]' "$TIER_HASH"
[ "$(verdict_of)" = "verified" ] && pass "an artifact from before tiers counts as full" \
    || fail "an artifact without a tier should count as full (got $(verdict_of))"
git -C "$REPO" reset -q --hard "$NEW_SHA"
rm -f "$RUNS"/*.json

# ---------------------------------------------------------------------------
section "absence is not emptiness"
# ---------------------------------------------------------------------------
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

# ---------------------------------------------------------------------------
section "a GitHub outage serves the last good answer, with its age"
# ---------------------------------------------------------------------------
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
# Zero, so the second run actually attempts a refresh: a value still inside its
# TTL would be served fresh and the failure path would never be reached.
cache_seconds = 0
EOF

export PATH="$WORK/bin:$PATH"
# An isolated TMPDIR so the on-disk cache under test is this test's, not the
# developer's real board cache.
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
# ---------------------------------------------------------------------------
section "a pull request is joined to its local worktree and its gate artifact"
# ---------------------------------------------------------------------------
# This is the board's central claim, so it is asserted end to end: the verdict
# on a PR comes from an artifact in the worktree on its branch, and "ready to
# merge" is that verdict plus a clean merge state plus a small distance from
# trunk. An `origin` is needed for the distance to exist at all.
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
enabled = true
gate_dir = ".gate-runs"
gates = ["ios"]
gate_command = "just gate   # in {worktree}"

[[providers]]
name = "extra"
title = "an extra panel"
command = ["bash", "$WORK/bin/extra.sh"]
ttl = 1
EOF

cat >"$WORK/bin/extra.sh" <<'EOF'
#!/usr/bin/env bash
echo '{"headroom": 41}'
EOF
chmod +x "$WORK/bin/extra.sh"

if BOARD_TEST_GH_JOIN="$WORK/join.json" dump "$WORK/join.toml" "$WORK/join.out"; then
    PR='{p["number"]: p for p in d["pulls"]}'
    check "$WORK/join.out" "$PR[11]['verdict'] == 'verified'" \
        "a pull request takes the verdict of the artifact in the worktree on its branch"
    check "$WORK/join.out" "$PR[11]['bucket'] == 'green' and $PR[11]['behind_trunk'] == 0" \
        "and its distance from trunk, from the batched ahead/behind"
    check "$WORK/join.out" "d['summary']['ready'] == [11]" \
        "gated plus mergeable plus close to trunk is the whole of 'ready to merge'"
    check "$WORK/join.out" "$PR[12]['verdict'] == 'verified' and 12 not in d['summary']['ready']" \
        "a gated pull request that conflicts is not ready, however green its gate"
    check "$WORK/join.out" \
        "any(i['key'] == 'pr-12' and i['severity'] == 'stuck' for i in d['items'])" \
        "and it is raised as stuck rather than quietly left out"
    check "$WORK/join.out" "$PR[13]['verdict'] == 'no_worktree'" \
        "a pull request with no local worktree reports unknown gate state, not a failure"
    check "$WORK/join.out" "$PR[13]['bucket'] != 'green'" "and is never counted as gated"
    check "$WORK/join.out" "d['panels']['exec:extra']['data']['payload'] == {'headroom': 41}" \
        "a configured command's JSON becomes a panel of its own"
fi
unset TMPDIR

# ---------------------------------------------------------------------------
section "build work outside the lanes"
# ---------------------------------------------------------------------------
# A fixture process table covering every shape that matters: a build under a
# lane holder, an orphan whose parent died, a shell that merely mentions cargo
# in its arguments, and a compiled benchmark run directly.
cat >"$WORK/ps.txt" <<EOF
  PID  PPID  %CPU     ELAPSED      TIME    RSS COMMAND
    1     0   0.1 40-02:00:00  10:00.00  12000 /sbin/launchd
$HOLDER     1   0.2    05:20.00   0:00.40  20000 bash scripts/build-slot.sh run --label cargo-test -- cargo test
 5001 $HOLDER   4.0    05:19.00   0:31.20  50000 /Users/dev/.cargo/bin/cargo test --workspace
 5002  5001  90.0    05:10.00   4:12.00 900000 /Users/dev/.rustup/bin/rustc --crate-name patchly_store --out-dir /repo/.claude/worktrees/slotted-tree/target/debug/deps
 6001     1  70.0    04:02.00   3:02.10 700000 /Users/dev/.cargo/bin/cargo clippy --workspace --all-targets
 6002  6001  60.0    03:44.00   2:44.00 600000 /Users/dev/.rustup/bin/rustc --crate-name patchly_core --out-dir /repo/.claude/worktrees/orphan-tree/target/debug/deps
 7001     1  30.0    02:10.00   1:10.00 300000 /Users/dev/.rustup/bin/rustc --crate-name uniffi_bindgen --out-dir /repo/.claude/worktrees/reparented/target/debug/deps
 8001     1   2.0    00:30.00   0:00.90  40000 -zsh -c cd /repo && cargo build --release
 9001     1  25.0    09:40.00   6:40.00 250000 /repo/.claude/worktrees/bench-tree/target/release/deps/patchly_store-9ea37 --ignored bench
 9500     1  15.0    04:15.00   2:15.00 150000 (tippecanoe)
 9600     1   1.0 01-06:00:00 120:00.00  90000 /opt/homebrew/bin/java -cp x.jar org.gradle.launcher.daemon.bootstrap.GradleDaemon 8.14
 9700     1   3.0    00:05.00   0:05.00  30000 /usr/bin/vim notes-about-cargo-and-rustc.txt
 9800     1   0.0    02:23:00   0:44.00 120000 /Users/dev/.rustup/bin/rustc --crate-name patchly_ffi --out-dir /repo/.claude/worktrees/abandoned-tree/target/debug/deps
EOF

PROC=$(python3 - <<PYEOF 2>&1
import json, sys
sys.path.insert(0, "$BOARD")
from config import DEFAULT_PATTERNS, ProcessConfig
from providers.processes import classify, parse_ps
rows = parse_ps(open("$WORK/ps.txt").read())
# Lane 1 is held by the build-slot.sh process, exactly as the pool records it.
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
    # The lane holder is the root's parent, not part of its subtree: cargo plus
    # the one rustc it forked.
    pcheck "by[5001]['procs'] == 2" "the root carries its whole subtree"
    pcheck "by[5001]['rss'] > 900" "including the subtree's memory"
    pcheck "by[6001]['slotted'] is False" "a bare compile holds no lane, so it is unslotted"
    pcheck "by[6001]['worktree'] == 'orphan-tree'" \
        "a worktree name is read from a worktrees/<name> path in the subtree"
    pcheck "by[7001]['slotted'] is False and by[7001]['worktree'] == 'reparented'" \
        "an orphaned compiler is its own root"
    pcheck "9001 in by and by[9001]['slotted'] is False" \
        "a compiled benchmark run directly is matched by its target path"
    pcheck "9500 in by and by[9500]['name'] == 'tippecanoe'" \
        "a process ps reports as (name) is matched on the name inside the parentheses"
    pcheck "9600 in by" "the Gradle daemon is matched by its class name, not by being java"
    pcheck "8001 not in by" \
        "a shell that merely mentions cargo in its arguments is not a build"
    pcheck "9700 not in by" "and neither is an editor with a file named after one"
    pcheck "sum(1 for p in d if not p['slotted']) == 6" "six matched trees are outside the cap"
    # The three sub-classes. Reporting all six as builds outside the cap is what
    # made the panel read as six problems when it was four.
    pcheck "by[6001]['activity'] == 'active'" "a compile burning CPU is building"
    pcheck "by[9600]['activity'] == 'daemon'" \
        "an idle build daemon is parked, not a build and not a leftover"
    pcheck "by[9800]['activity'] == 'remnant'" \
        "an idle orphan is a leftover worth reaping"
    pcheck "by[9800]['age'] == 8580.0" "and its age comes from the elapsed column"
    pcheck "sum(1 for p in d if not p['slotted'] and p['activity'] == 'active') == 4" \
        "so four of the six are actually building"
fi

# The rules that decide a class, at their edges. A daemon that is genuinely
# compiling must read as building, and nothing new or still busy may be called a
# leftover, because that is the mistake that costs someone a live build.
CLASSES=$(python3 - <<PYEOF 2>&1
import json, sys
sys.path.insert(0, "$BOARD")
from config import ProcessConfig
from providers.processes import activity_class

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
# Pinned out of reach so this case is informational whatever the machine
# running the test is doing. \`os.getloadavg\` is in-process and cannot be
# stubbed on PATH, so the thresholds are what make the outcome deterministic.
alarm_load_per_core = 100000
alarm_cpu_percent = 100000
alarm_rss_gb = 100000
alarm_pressure_level = 99
EOF

# The provider shells `ps`, so a stub on PATH exercises the whole path from the
# command through to the panel and the verdict.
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
    check "$WORK/procs.out" "d['summary']['unslotted'] == 4" \
        "the summary carries the builds that are running, never the parked and the dead"
    check "$WORK/procs.out" \
        "any(s['n'] == 4 and s['label'] == 'building outside the cap' for s in d['summary']['verdict'])" \
        "the verdict line claims only what is measured to be running"
    check "$WORK/procs.out" \
        "any(i['key'] == 'processes-remnants' and i['severity'] == 'attention' for i in d['items'])" \
        "a leftover raises a nudge with the command to clear it, never an alarm"
    check "$WORK/procs.out" \
        "[i for i in d['items'] if i['key'] == 'processes-remnants'][0]['command'] == 'kill 9800'" \
        "and the command names the leftover, not the whole class"
    # Pinned whole, because the fault this replaced was one word: calling an
    # idle corpse a heavy build claimed a weight nothing had measured.
    check "$WORK/procs.out" \
        "[i for i in d['items'] if i['key'] == 'processes-remnants'][0]['title'] == '1 idle leftover is holding 117 MB'" \
        "the nudge says what is measured: idle, and the memory it holds"
    check "$WORK/procs.out" "d['panels']['processes']['data']['level'] == 'informational'" \
        "a healthy machine reports the work outside the cap without alarming"
    check "$WORK/procs.out" \
        "[s['tone'] for s in d['summary']['verdict'] if 'outside the cap' in s['label']] == ['idle']" \
        "the verdict chip is muted to match"
    check "$WORK/procs.out" "any(i['key'] == 'processes-unslotted' for i in d['items']) is False" \
        "and it raises no card, because nothing here is a decision"
    check "$WORK/procs.out" "d['panels']['processes']['data']['cores'] is not None" \
        "the core count and load per core are carried for the panel's meta line"
fi

# The same fixture with one floor dropped: the work is now heavy enough to be
# the alarm, and every part of the board follows.
sed 's/^alarm_cpu_percent = 100000$/alarm_cpu_percent = 1/' "$WORK/procs.toml" >"$WORK/procs-alarm.toml"
if dump "$WORK/procs-alarm.toml" "$WORK/procs-alarm.out"; then
    check "$WORK/procs-alarm.out" "d['panels']['processes']['data']['level'] == 'alarm'" \
        "crossing a footprint floor turns the same work into an alarm"
    check "$WORK/procs-alarm.out" \
        "[s['tone'] for s in d['summary']['verdict'] if 'outside the cap' in s['label']] == ['bad']" \
        "the verdict chip goes loud with it"
    check "$WORK/procs-alarm.out" \
        "any(i['key'] == 'processes-unslotted' and i['severity'] == 'stuck' for i in d['items'])" \
        "and only then is a card raised"
    check "$WORK/procs-alarm.out" \
        "[i for i in d['items'] if i['key'] == 'processes-unslotted'][0]['title'] == '4 builds are running outside the cap while the machine struggles'" \
        "whose title claims only the builds that are running, and says why it matters"
fi

# ---------------------------------------------------------------------------
section "a machine with two lane pools reports both, and never as one"
# ---------------------------------------------------------------------------
# ktlint and detekt hold their own semaphore, so the machine has two pools with
# different sizes, different queues and marks an order of magnitude apart. The
# failure this guards against is the board reading only the first: half the
# machine unreported while the page looks complete.
ASLOTS="$WORK/analyzer-slots"
mkdir -p "$ASLOTS"
AHOLDER=$(live_pid)
ABUSY=$(live_pid)
AWAITER=$(live_pid)
# Held well past this pool's own three-minute mark, and idle: a lint that
# finished and never released.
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

# Its own empty primary pool, so anything the board says about lanes here comes
# from the second pool and cannot be the first one's numbers wearing its name.
# The shared $SLOTS is left alone: a later section's ticket lives in it.
PSLOTS="$WORK/primary-slots"
mkdir -p "$PSLOTS"

# A control script that can reorder its own queue and knows nothing about pools,
# which is the state of the real one today. Written into the fixture repo,
# because a pool's `control` resolves against `repo_root`.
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
slow_wait_seconds = 60
# The same script both pools are driven by. It knows its own default pool and
# has no way to name this one, which is what the refusal below asserts.
control = "scripts/build-slot.sh"

[processes]
enabled = true
alert_unslotted = 99
extra_patterns = ["java ktlint.jar", "java detekt.jar"]
EOF

if dump "$WORK/two-pools.toml" "$WORK/two-pools.out"; then
    X="d['panels']['lanes_extra']"
    check "$WORK/two-pools.out" "$X['present'] is True and len($X['data']) == 1" \
        "a second slots pool is read, not silently dropped"
    P="$X['data'][0]['data']"
    check "$WORK/two-pools.out" "$X['data'][0]['title'] == 'analyzer lanes'" \
        "and carries its own name"
    check "$WORK/two-pools.out" "len($P['slots']) == 2 and $P['long_hold_seconds'] == 180" \
        "with its own size and its own mark, not the primary pool's"
    check "$WORK/two-pools.out" "len($P['waiters']) == 1" "and its own queue"
    check "$WORK/two-pools.out" "d['panels']['lanes']['data']['slots'][0]['occupied'] is False" \
        "while the primary pool keeps reporting itself, here as empty"

    # Per pool, because lane 1 exists in both and one map would have them
    # overwrite each other.
    A="d['panels']['processes']['data']['lane_activity']"
    check "$WORK/two-pools.out" "sorted($A.keys()) == ['analyzer lanes', 'build lanes']" \
        "lane activity is keyed by pool, so two lane 1s cannot collide"
    W="{k: v for k, v in $A['analyzer lanes'].items() if v['wedged']}"
    check "$WORK/two-pools.out" "'1' in $W" \
        "an analyzer lane past its own three-minute mark and idle is wedged"
    check "$WORK/two-pools.out" "'2' not in $W" \
        "and the busy one beside it is not, though the same rule was applied"
    check "$WORK/two-pools.out" \
        "any(i['key'] == 'analyzer-lanes-lane-1-long' and i['severity'] == 'stuck' for i in d['items'])" \
        "the wedged analyzer lane raises its own card under its own key"
    check "$WORK/two-pools.out" \
        "'of analyzer lanes' in [i for i in d['items'] if i['key'] == 'analyzer-lanes-lane-1-long'][0]['title']" \
        "whose title names the pool, since 'lane 1' says nothing on a two-pool machine"
    check "$WORK/two-pools.out" \
        "\"3m mark\" in [i for i in d['items'] if i['key'] == 'analyzer-lanes-lane-1-long'][0]['why']" \
        "and is judged against its own pool's mark, not the compile pool's half hour"

    # The whole point of watching the pool: a lint that holds a lane is capped
    # work. Counting it as unslotted would report every lint as uncapped.
    U="d['panels']['processes']['data']"
    check "$WORK/two-pools.out" "$U['slotted_count'] == 2" \
        "an analyzer lane's holder counts as slotted, exactly like a compile lane's"
    check "$WORK/two-pools.out" \
        "[h['name'] for h in $U['unslotted']] == ['cargo']" \
        "so only the build that truly holds no lane is reported outside the cap"

    V="[s for s in d['summary']['verdict'] if 'analyzer' in (s['label'] or '')]"
    check "$WORK/two-pools.out" "len($V) == 1 and $V[0]['tone'] == 'idle'" \
        "a busy second pool earns one muted chip, never a share of the headline"
    check "$WORK/two-pools.out" "$V[0]['label'] == '2/2 analyzer lanes busy'" \
        "which says how much of that pool is busy in its own words"
    check "$WORK/two-pools.out" "$V[0]['sub'] == '1 waiting'" "and that someone is queued for it"
    check "$WORK/two-pools.out" \
        "[s['label'] for s in d['summary']['verdict'] if 'lanes running' in (s['label'] or '')] == ['of 4 lanes running']" \
        "the headline still counts the primary pool alone, never the two added together"

    Q="[q for q in d['capabilities']['queues'] if q['name'] == 'analyzer lanes'][0]['control']"
    check "$WORK/two-pools.out" "$Q['reprioritize'] is False" \
        "a queue the control script cannot name offers no reordering"
    check "$WORK/two-pools.out" "'control_pool' in ($Q['reason'] or '')" \
        "and says what is missing rather than leaving the control quietly absent"
fi

# The refusal is about naming the pool, not about the pool being second: give the
# script a `--pool` argument and tell the board the name, and the same queue
# becomes reorderable.
cat >"$REPO/scripts/build-slot-pooled.sh" <<'CTL'
#!/usr/bin/env bash
# reprioritize --pool NAME --pid N --arrival T --priority high|normal
exit 0
CTL
chmod +x "$REPO/scripts/build-slot-pooled.sh"
sed -e 's|^control = "scripts/build-slot.sh"$|control = "scripts/build-slot-pooled.sh"|' \
    -e 's|^slow_wait_seconds = 60$|slow_wait_seconds = 60\ncontrol_pool = "analyzer"|' \
    "$WORK/two-pools.toml" >"$WORK/two-pools-named.toml"
if dump "$WORK/two-pools-named.toml" "$WORK/two-named.out"; then
    N="[q for q in d['capabilities']['queues'] if q['name'] == 'analyzer lanes'][0]['control']"
    check "$WORK/two-named.out" "$N['reprioritize'] is True" \
        "a script that takes --pool, plus a configured name, restores the queue controls"
fi

# A script that cannot name a pool refuses even when the board was told a name,
# because the board would otherwise pass an argument the script does not take.
sed 's|^slow_wait_seconds = 60$|slow_wait_seconds = 60\ncontrol_pool = "analyzer"|' \
    "$WORK/two-pools.toml" >"$WORK/two-pools-blind.toml"
if dump "$WORK/two-pools-blind.toml" "$WORK/two-blind.out"; then
    B="[q for q in d['capabilities']['queues'] if q['name'] == 'analyzer lanes'][0]['control']"
    check "$WORK/two-blind.out" "$B['reprioritize'] is False" \
        "a configured name is not enough when the script takes no --pool argument"
    check "$WORK/two-blind.out" "'--pool' in ($B['reason'] or '')" \
        "and the refusal names the argument that is missing from the script"
fi

# The same two pools with the analyzer one idle: it still draws, and the verdict
# says nothing about it, because an idle pool is not news.
rm -f "$ASLOTS"/slot-* "$ASLOTS"/wait-*
if dump "$WORK/two-pools.toml" "$WORK/two-idle.out"; then
    check "$WORK/two-idle.out" "d['panels']['lanes_extra']['present'] is True" \
        "an idle second pool is still reported present"
    check "$WORK/two-idle.out" \
        "[s for s in d['summary']['verdict'] if 'analyzer' in (s['label'] or '')] == []" \
        "but earns no verdict chip at all, since nothing is happening in it"
fi

# ---------------------------------------------------------------------------
section "the human's own build is visible in the lane they look at"
# ---------------------------------------------------------------------------
# An interactive build bypasses admission by design, so the reserved lanes read
# idle while the user's build burns cores. It is shown in the reserved lane as
# occupancy without admission semantics. The rule has to be exact in both
# directions: attributing an agent's build to the user is the same confusion
# inverted, so only what is provably theirs is drawn there.
# A real file at a path containing a space, so the executable-name recovery is
# exercised on every machine rather than only where Studio happens to be
# installed. The marker the board matches on is a fragment of this path.
STUDIO_JVM="$WORK/Android Studio.app/Contents/jbr/Contents/Home/bin/java"
mkdir -p "$(dirname "$STUDIO_JVM")"
printf '#!/bin/sh\n' >"$STUDIO_JVM"
chmod +x "$STUDIO_JVM"

NAMED=$(python3 - <<PYEOF 2>&1
import sys
sys.path.insert(0, "$BOARD")
from providers.processes import exe_name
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
 6000     1  12.0    05:00.00   2:00.00 100000 /Applications/Xcode.app/Contents/Developer/usr/bin/xcodebuild build-for-testing -project /repo/.claude/worktrees/agent-tree/apps/ios/Patchly.xcodeproj
 6100  6000 250.0    04:50.00   9:00.00 640000 /Applications/Xcode.app/Contents/SharedFrameworks/SwiftBuild.framework/Versions/A/PlugIns/SWBBuildService.bundle/Contents/MacOS/SWBBuildService
 7000     1  95.0    07:00.00   5:00.00 300000 /Library/Internet Plug-Ins/JavaAppletPlugin.plugin/Contents/Home/bin/java -cp /Users/dev/.gradle/wrapper/dists/x org.gradle.wrapper.GradleWrapperMain assembleDebug
 8000   620 140.0    02:30.00   4:00.00 260000 /Users/dev/.cargo/bin/cargo test --workspace
 8100   650 155.0    02:20.00   4:10.00 270000 /Users/dev/.cargo/bin/cargo clippy --workspace --all-targets
 8200     1 120.0    02:10.00   3:30.00 240000 /Users/dev/.cargo/bin/cargo build --release
EOF

HUMAN=$(python3 - <<PYEOF 2>&1
import json, sys
sys.path.insert(0, "$BOARD")
from config import DEFAULT_PATTERNS, ProcessConfig
from providers.processes import classify, interactive_builds, parse_ps
rows = parse_ps(open("$WORK/ps-human.txt").read())
cfg = ProcessConfig(patterns=DEFAULT_PATTERNS)
found = interactive_builds(rows, classify(rows, cfg, {}), cfg)
print(json.dumps([{"kind": b.kind, "pid": b.pid, "cpu": b.cpu, "label": b.label,
                   "pids": list(b.pids), "processes": b.processes} for b in found]))
PYEOF
)
echo "$HUMAN" >"$WORK/human.json"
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
    hcheck "3100 in by and by[3100]['kind'] == 'studio'" \
        "a busy Gradle daemon whose ancestry reaches Studio is the user's"
    hcheck "by[3100]['label'] == 'Android Studio is running Gradle work'" \
        "and says what is known, since Studio runs Gradle for a sync nobody clicked"
    # The live false positive: an agent used Studio's bundled JBR as its
    # JAVA_HOME while Studio was not running at all, and the board claimed two
    # Studio builds. The JVM a process runs on says nothing about who asked.
    hcheck "3500 not in by" \
        "a daemon on Studio's JVM with no Studio ancestor is not claimed as Studio's"
    hcheck "4000 not in by" \
        "the agents' daemon on the toolchain JVM is not the user's either, though it is busier"
    hcheck "3200 not in by" \
        "and an idle Studio daemon is not work in progress: idle is its resting state"
    hcheck "5100 in by and by[5100]['kind'] == 'xcode'" \
        "a build service whose ancestry reaches Xcode itself is the user's"
    hcheck "6100 not in by" \
        "while the same service under an agent's xcodebuild is not, though the name matches"
    hcheck "7000 not in by" \
        "a Gradle launcher on a third JVM has no traceable client, so it is not claimed"
    # The live bug: one build drawn twice. An IDE hands its build several
    # sibling trees, and claiming each root on its own made the reserved lanes
    # report two builds where the user had started one.
    hcheck "3300 not in by" \
        "a second busy Studio daemon under the same Studio is not a second row"
    hcheck "by[3100]['pids'] == [3100, 3300]" \
        "it is folded into the first, since both trees hang off the one Studio"
    hcheck "by[3100]['cpu'] == 780.0" "and the row burns what both trees burn together"
    hcheck "by[3100]['processes'] == 2" "counting the processes of both"
    hcheck "len(by[5100]['pids']) == 1" \
        "while a build that owns one tree says one, so nothing is folded that was not"
    # The user's own command line, which is now their main way of building.
    hcheck "8000 in by and by[8000]['kind'] == 'terminal'" \
        "a bare cargo under a plain shell that reaches a terminal is the user's"
    hcheck "by[8000]['label'] == 'Your build from the terminal'" "and is labelled as theirs"
    hcheck "8100 not in by" \
        "the same command under a claude ancestor is the agent's, though the shell is identical"
    hcheck "8200 not in by" \
        "and an orphan with no chain at all is left unattributed rather than guessed at"
    hcheck "len(d) == 3" "which leaves exactly the three builds that are provably the user's"
fi

# Two windows on two projects are two builds and must stay two rows: the fold is
# keyed on the IDE process the chain reached, which is the only thing that tells
# one instance from another once the app name and the service name are identical.
cat >"$WORK/ps-two-xcodes.txt" <<'EOF'
  PID  PPID  %CPU     ELAPSED      TIME    RSS COMMAND
    1     0   0.1 40-02:00:00   0:10.00  12000 /sbin/launchd
73640     1  20.0 01-00:00:00   5:00.00 900000 /Applications/Xcode.app/Contents/MacOS/Xcode
51535 73640   0.4    04:00.00   0:20.00  30000 /bin/sh -c bash scripts/build-ios-xcframework.sh
51600 51535 190.0    03:50.00   7:30.00 380000 /Users/dev/.cargo/bin/cargo build --release
47546 73640 210.0    03:00.00   9:00.00 600000 /Applications/Xcode.app/Contents/SharedFrameworks/SwiftBuild.framework/Versions/A/PlugIns/SWBBuildService.bundle/Contents/MacOS/SWBBuildService
80000     1  15.0 01-00:00:00   4:00.00 850000 /Applications/Xcode.app/Contents/MacOS/Xcode
80100 80000 230.0    02:00.00   6:00.00 500000 /Applications/Xcode.app/Contents/SharedFrameworks/SwiftBuild.framework/Versions/A/PlugIns/SWBBuildService.bundle/Contents/MacOS/SWBBuildService
EOF

TWO=$(python3 - <<PYEOF 2>&1
import json, sys
sys.path.insert(0, "$BOARD")
from config import DEFAULT_PATTERNS, ProcessConfig
from providers.processes import classify, interactive_builds, parse_ps
rows = parse_ps(open("$WORK/ps-two-xcodes.txt").read())
cfg = ProcessConfig(patterns=DEFAULT_PATTERNS)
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
    # The live case exactly: the FFI pre-action's compile and the build service
    # are separate children of the same Xcode, and were drawn as two lane rows.
    xcheck "by[47546]['pids'] == [47546, 51600]" \
        "the pre-action's compile and the build service under one Xcode are one build"
    xcheck "by[47546]['cpu'] == 400.0" "which burns what both of its trees burn"
    xcheck "by[80100]['pids'] == [80100]" \
        "and the other window's build stands alone, keyed on its own Xcode pid"
fi

# End to end: the reserved lane carries it, and the outside-the-lanes panel does
# not also count it. Being in both places would be the same build reported twice.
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
EOF

if dump "$WORK/human.toml" "$WORK/human.out"; then
    I="d['panels']['processes']['data']['interactive']"
    check "$WORK/human.out" "len($I) == 1 and $I[0]['kind'] == 'studio'" \
        "one free reserved lane takes one interactive build"
    check "$WORK/human.out" "d['panels']['processes']['data']['interactive_unshown'] == 2" \
        "and the ones with no lane left to appear in are counted as unshown"
    U="d['panels']['processes']['data']"
    check "$WORK/human.out" "3100 not in [h['pid'] for h in $U['unslotted']]" \
        "the build shown in a lane is not also a row in the outside-the-lanes panel"
    check "$WORK/human.out" "4000 in [h['pid'] for h in $U['unslotted']]" \
        "while the agents' daemon stays there, since it is the fleet's work"
    # The exclusion covers what is shown, and only that. An interactive build
    # with no lane left to appear in stays in the panel it was already in, or it
    # would be a build the board knows about and mentions nowhere.
    check "$WORK/human.out" "8000 in [h['pid'] for h in $U['unslotted']]" \
        "an interactive build with no free reserved lane stays counted here instead"
    # The other half of the fold: a shown build takes every tree it owns out of
    # this panel, or the trees it was drawn with would be counted here as well.
    check "$WORK/human.out" "3300 not in [h['pid'] for h in $U['unslotted']]" \
        "and the second tree of the build in the lane leaves with it"
fi

# ---------------------------------------------------------------------------
section "a waiter that cannot see the free lanes says so"
# ---------------------------------------------------------------------------
# The live puzzle this comes from: a build sat in the queue while lane 4 was
# free, because its worktree ran an older copy of the control script whose own
# cap was 3. A free lane beside a waiting build, with nothing said about it,
# reads as a broken pool.
CSLOTS="$WORK/cap-slots"
mkdir -p "$CSLOTS"
rm -f "$CSLOTS"/slot-* "$CSLOTS"/wait-*
CAPPED=$(live_pid)
FULL=$(live_pid)
# cap 3 against a six-lane pool: this one cannot see lanes 4 to 6.
printf '%s\n%s\nandroid-build\n0\n/repo/wt/c\nfeat/c\n3\nv=2\n' \
    "$CAPPED" "$(($(date +%s) - 300))" >"$CSLOTS/wait-$CAPPED"
# cap 4, the whole usable pool: nothing to explain, it is simply queued.
printf '%s\n%s\njust gate\n1\n/repo/wt/f\nfeat/f\n4\nv=2\n' \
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
    check "$WORK/cap.out" "$W[$CAPPED]['cap_note'] == 'sees only 3 of 6 lanes (its own cap)'" \
        "a waiter whose cap is below the pool's usable lanes says what it can see"
    check "$WORK/cap.out" "$W[$FULL]['cap_note'] is None" \
        "while one that can see the whole pool explains nothing, having nothing to explain"
    # Lanes 4 to 6 are free in this pool, which is the contradiction the note
    # exists to resolve: the board must not leave it standing unexplained.
    check "$WORK/cap.out" \
        "len([s for s in d['panels']['lanes']['data']['slots'] if not s['occupied']]) == 6" \
        "and it is stated even though every lane in the pool is free"
fi

# ---------------------------------------------------------------------------
section "the theme is remembered"
# ---------------------------------------------------------------------------
# The harness cannot run the page's JavaScript, so what is pinned here is the
# contract the browser check relies on: the theme is resolved in the head,
# before the body paints, and it is stored. A day frame that flips to night on
# every load is the fault being prevented.
PAGE="$BOARD/web/index.html"
# The check below, held in a variable so its `if` needs no nested heredoc.
DISMISS_PY='
import os, sys
src = open(os.environ["PAGE"], encoding="utf-8").read()
i = src.find("if (ACCOUNT_OPEN && !e.target.closest(\".accts\"))")
tail = src[i:i + 400].split("closeAccounts();", 1) if i >= 0 else []
sys.exit(0 if len(tail) > 1 and tail[1].lstrip().startswith("}, true)") else 1)
'
HEAD=$(python3 - <<PYEOF
import pathlib
text = pathlib.Path("$PAGE").read_text()
head = text[: text.index("</head>")]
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

# ---------------------------------------------------------------------------
section "a daemon doing an admitted build's work is not uncapped work"
# ---------------------------------------------------------------------------
# From the user's screenshot: a Gradle daemon burning 176% was reported as
# building outside the cap while the same panel's footer counted the slotted
# gradle build it was computing for. Gradle's client and its daemon are separate
# process trees, so no ancestry joins them; a presumption stands in for one.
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
EOF
}
serving_config gradle "$GSLOTS"
serving_config cargo "$CSLOTS2"

if dump "$WORK/serving-gradle.toml" "$WORK/serving-gradle.out"; then
    D="d['panels']['processes']['data']"
    check "$WORK/serving-gradle.out" \
        "[h['activity'] for h in $D['unslotted'] if h['pid'] == 9910] == ['serving']" \
        "a busy daemon is presumed to be working for the gradle build holding a lane"
    check "$WORK/serving-gradle.out" "$D['serving_count'] == 1" "and is counted as that"
    check "$WORK/serving-gradle.out" \
        "9910 not in [h['pid'] for h in $D['unslotted'] if h['activity'] == 'active']" \
        "so it is not also reported as running outside the cap"
    check "$WORK/serving-gradle.out" "$D['active_cpu'] == 130.0" \
        "and its 176% stays out of the footprint the alarm is weighed on"
    check "$WORK/serving-gradle.out" \
        "[h['activity'] for h in $D['unslotted'] if h['pid'] == 9920] == ['daemon']" \
        "while an idle daemon beside it is still just parked"
    check "$WORK/serving-gradle.out" \
        "[h['activity'] for h in $D['unslotted'] if h['pid'] == 9930] == ['active']" \
        "and a bare cargo is uncapped work whatever holds the lane"
fi

if dump "$WORK/serving-cargo.toml" "$WORK/serving-cargo.out"; then
    D="d['panels']['processes']['data']"
    check "$WORK/serving-cargo.out" \
        "[h['activity'] for h in $D['unslotted'] if h['pid'] == 9910] == ['active']" \
        "with no gradle client holding a lane there is nothing to presume"
    check "$WORK/serving-cargo.out" "$D['serving_count'] == 0" \
        "so the same daemon is counted as the uncapped work it plainly is"
    check "$WORK/serving-cargo.out" "$D['active_cpu'] == 306.0" \
        "and its CPU is back in the footprint the alarm is weighed on"
fi

# ---------------------------------------------------------------------------
section "the alarm is health-weighted, so a count alone is never red"
# ---------------------------------------------------------------------------
# Seventeen small incremental compiles on an idle machine and nine
# cross-compiles in a swap storm are not the same event. Colouring them alike is
# how a reader learns to ignore the colour, so the three states are asserted
# from the same fixture with only the machine's health changed.
STATES=$(python3 - <<PYEOF 2>&1
import json, sys
sys.path.insert(0, "$BOARD")
from config import DEFAULT_PATTERNS, ProcessConfig
from providers.processes import alarm_state, pressure_name

cfg = ProcessConfig(patterns=DEFAULT_PATTERNS)
cases = {
    # Nothing outside the cap at all.
    "quiet": dict(count=0, cpu_percent=0, rss_mb=0, load_per_core=0.4, load=5, cores=12,
                  pressure="normal"),
    # The user's report: 17 tiny compiles, load 18 on 12 cores, 199% CPU.
    "healthy": dict(count=17, cpu_percent=199, rss_mb=1740, load_per_core=1.53, load=18,
                    cores=12, pressure="normal"),
    # The sentence the copy fix came from: the machine is five times
    # oversubscribed while the uncapped set accounts for only four of its cores.
    "oversubscribed": dict(count=9, cpu_percent=400, rss_mb=2000, load_per_core=5.0, load=61,
                           cores=12, pressure="normal"),
    # The incident: nine monsters in a swap storm.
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
out["pressure_names"] = [pressure_name("1"), pressure_name("2"), pressure_name("4"),
                         pressure_name("bogus"), pressure_name(None)]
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

    # The copy rule: the machine's condition and what the uncapped builds
    # account for are separate sentences, each naming its own subject, and the
    # uncapped share is given in cores so it compares with the load beside it.
    # Kept on one line: a shell continuation would fold its indentation into the
    # string literal being compared.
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
    scheck "d['pressure_names'] == ['normal', 'warning', 'critical', None, None]" \
        "the pressure levels map to words, and anything unreadable to nothing"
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
    check "$WORK/procs-fail.out" "d['summary']['unslotted'] == 0" \
        "and claims nothing about what is running"
fi
rm -f "$WORK/bin/ps"

sed 's/^enabled = true$/enabled = false/' "$WORK/procs.toml" >"$WORK/procs-off.toml"
if dump "$WORK/procs-off.toml" "$WORK/procs-off.out"; then
    check "$WORK/procs-off.out" "d['panels']['processes']['present'] is False" \
        "switching it off reports the panel absent"
    check "$WORK/procs-off.out" "'not shown' in (d['panels']['processes']['reason'] or '')" \
        "and says so rather than showing nothing outside the lanes"
fi

# ---------------------------------------------------------------------------
section "a lane held by a process that is alive but doing nothing"
# ---------------------------------------------------------------------------
# The failure this exists for: sccache died under memory pressure and its
# clients blocked forever on a socket that would never answer, holding two lanes
# for over an hour. Every holder was alive, so liveness said nothing, and the
# board reported two healthy over-budget lanes.
#
# Lane 1 is that shape. Lane 2 is a build that is genuinely slow and burning
# CPU, which must not be confused with it. Both are past the same mark.
#
# Lane 3 is the shape the shared sccache server produces: its client waits at no
# CPU while the server's own rustc child compiles that client's unit, outside
# every build tree. That compile is the lane's work, matched by its metadata and
# out-dir, and a server child compiling some other build's unit is not.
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
 5200  5100   0.0    01:06:30   0:00.01  30000 /opt/homebrew/bin/sccache /Users/dev/.rustup/bin/rustc --crate-name patchly_core
$BUSY     1   0.0    01:06:40   0:00.40  20000 bash scripts/build-slot.sh run --label cargo-test -- cargo test
 6100 $BUSY   3.5    01:06:39   9:12.10  80000 /Users/dev/.cargo/bin/cargo test --workspace
 6200  6100  98.0    01:06:30  12:00.00 900000 /Users/dev/.rustup/bin/rustc --crate-name patchly_store
$SERVED     1   0.0    01:06:40   0:00.40  20000 bash scripts/build-slot.sh run --label ios-ffi ios-dev -- scripts/build-ios-xcframework.sh
 7100 $SERVED   0.0    01:06:39   0:20.00  80000 /Users/dev/.cargo/bin/cargo build --target aarch64-apple-ios-sim -p patchly-ffi
 7200  7100   0.0    00:01:10   0:00.01  30000 /opt/homebrew/bin/sccache /Users/dev/.rustup/bin/rustc --crate-name patchly_core -C metadata=aaa111 --out-dir /repo/wt/s/target/ios/deps
 8000     1   0.2 2-00:00:00   1:00.00  60000 /opt/homebrew/bin/sccache
 8100  8000 185.0    00:01:09   2:10.00 900000 /Users/dev/.rustup/bin/rustc --crate-name patchly_core -C metadata=aaa111 --out-dir /repo/wt/s/target/ios/deps
 8110  8100  40.0    00:00:05   0:02.00 100000 /usr/bin/ld -o /repo/wt/s/target/ios/x
 8200  8000  90.0    00:00:30   0:30.00 400000 /Users/dev/.rustup/bin/rustc --crate-name patchly_store -C metadata=bbb222 --out-dir /repo/wt/other/target/debug/deps
$QUEUED     1   0.0    01:06:40   0:00.40  20000 bash scripts/build-slot.sh run --label ios-ffi ios-dev -- scripts/build-ios-xcframework.sh
 9100 $QUEUED   0.0    01:06:39   0:20.00  80000 /Users/dev/.cargo/bin/cargo build --target aarch64-apple-ios -p patchly-ffi
 9200  9100   0.0    00:00:40   0:00.01  30000 /opt/homebrew/bin/sccache /Users/dev/.rustup/bin/rustc --crate-name patchly_core -C metadata=ccc333 --out-dir /repo/wt/q/target/ios/deps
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
    # Keyed by pool now, because lane 1 exists in every pool.
    ACT="d['panels']['processes']['data']['lane_activity']['build lanes']"
    W="{k: v for k, v in $ACT.items() if v['wedged']}"
    check "$WORK/wedge.out" "'1' in $W" \
        "a lane past its mark whose whole tree is idle is reported wedged"
    check "$WORK/wedge.out" "'2' not in $W" \
        "a lane past its mark that is burning CPU is not, however slow it is"
    check "$WORK/wedge.out" "'3' not in $W" \
        "a lane whose compile the sccache server runs for it is not wedged"
    check "$WORK/wedge.out" "$ACT['3']['cpu_percent'] == 225.0 and $ACT['3']['processes'] == 5" \
        "and is credited that compile and its linker, but not another build's"
    check "$WORK/wedge.out" "'4' not in $W and $ACT['4']['served']" \
        "a lane whose compile is queued at a busy sccache server is waiting, not wedged"
    check "$WORK/wedge.out" "not $ACT['1']['served']" \
        "while a client naming no unit is not taken to be served"
    A="$ACT"
    check "$WORK/wedge.out" "'2' in $A and $A['2']['cpu_percent'] > 100" \
        "every held lane is measured, so a busy one reports what it is burning"
    check "$WORK/wedge.out" "$W['1']['idle_name'] == 'sccache'" \
        "the deepest idle process is named, since that is the one to kill"
    check "$WORK/wedge.out" "$W['1']['idle_depth'] == 2" \
        "and it is the grandchild, never the wrapper holding the lane"
    check "$WORK/wedge.out" "$W['1']['processes'] == 3 and $W['1']['cpu_seconds'] < 40" \
        "the whole tree is measured, and its accumulated CPU time reported"

    L="[i for i in d['items'] if i['key'] == 'lane-1-long'][0]"
    check "$WORK/wedge.out" "$L['severity'] == 'stuck'" \
        "the wedged lane is stuck, not merely attention"
    check "$WORK/wedge.out" "'nothing in it is running' in $L['title']" \
        "and says what is actually wrong with it"
    check "$WORK/wedge.out" "$L['command'] == 'kill ' + str($W['1']['idle_pid'])" \
        "offering the grandchild's pid to kill, not the lane holder's"
    check "$WORK/wedge.out" "any(i['key'] == 'processes-unslotted' for i in d['items']) is False" \
        "and the unslotted alert stays out of the way at a high threshold"

    B="[i for i in d['items'] if i['key'] == 'lane-2-long'][0]"
    check "$WORK/wedge.out" "$B['severity'] == 'attention'" \
        "the busy over-budget lane stays attention"
    check "$WORK/wedge.out" "'held a long time' in $B['title']" "and reads as slow rather than wedged"
    check "$WORK/wedge.out" \
        "sum(1 for s in d['summary']['verdict'] if s['tone'] == 'bad' and s['label'] == 'stuck') == 1" \
        "the verdict's stuck count carries the wedged lane"
fi

# Without the process table there is nothing to judge activity by, so the lane
# must fall back to the old wording rather than guess.
sed 's/^enabled = true$/enabled = false/' "$WORK/wedge.toml" >"$WORK/wedge-off.toml"
if dump "$WORK/wedge-off.toml" "$WORK/wedge-off.out"; then
    check "$WORK/wedge-off.out" \
        "[i for i in d['items'] if i['key'] == 'lane-1-long'][0]['severity'] == 'attention'" \
        "with no process provider a long-held lane claims nothing about being wedged"
fi
rm -f "$WORK/bin/ps" "$SLOTS/slot-1" "$SLOTS/slot-2" "$SLOTS/slot-3" "$SLOTS/slot-4"

# ---------------------------------------------------------------------------
section "how long a lane's label typically takes"
# ---------------------------------------------------------------------------
# Percent-complete is not observable from outside a build. What is observable is
# how long this label's recent holds took, so the bar runs against that and the
# copy says "typically" rather than pretending to know.
#
# It stops pretending entirely once a label's own samples disagree too much. One
# label covering two kinds of build is the common cause, and the middle of the
# two describes neither, so such a label is marked `broad` and the row states its
# range. The false alarm is not the reason for it. A blended median cries wolf
# over the long job, and worse, says nothing at all when the short one is stuck.
#
# The shared log is saved and put back afterwards: a later section asserts
# against the records written earlier, and silently rewriting a fixture another
# test depends on is its own kind of dishonesty.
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
from providers.slots import parse_history_line, typical_holds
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

# A giveup is a waiter that never got a lane, so its wait must never be read as
# a hold. The 1800s giveup above would dominate detekt's median if it were.
tcheck2=$(python3 - <<PYEOF 2>&1
import sys
sys.path.insert(0, "$BOARD")
from providers.slots import parse_history_line, typical_holds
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

# How far back the window reaches is a line count, not a span, so a busy pool
# shortens it. A label that runs a few times a week then falls out of it and its
# bar is measured against `long_hold_seconds` instead, which is a flag-this-as-
# long threshold and says nothing about that label: on Patchly `rust coverage
# floors` really runs 4m to 12m and was drawn against a 30m mark. The window has
# to outlive a quiet label, so the default is pinned here against a log where
# one exists.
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
    check "$WORK/window.out" "$WTYP['rust coverage floors']['median'] == 550" \
        "and it is that label's own holds, not the pool's long-hold mark standing in"
    check "$WORK/window.out" "$WTYP['gradle assembleDebug']['median'] == 90" \
        "while a label already holding its full sample keeps exactly the newest records"
fi
mv "$WORK/history.log.orig" "$SLOTS/history.log"

# ---------------------------------------------------------------------------
section "which pull request a queued build belongs to"
# ---------------------------------------------------------------------------
# A queued row that says only pid and label does not tell anyone whose work is
# waiting. The ticket already records the worktree and branch, so the branch is
# joined to the open pull requests the board already fetches.
#
# Note the three cases are not "v2 versus v1": a seven-line ticket from an older
# script still carries worktree and branch, it only lacks the format marker. The
# absent case is a ticket that genuinely never recorded them.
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
        "$Q[$O_MATCHED]['worktree'].endswith('opacity-lock') and $Q[$O_MATCHED]['branch'] == 'feat/stack-layer-opacity-lock'" \
        "a queued ticket carries the worktree and branch its row shows"
    check "$WORK/origin.out" \
        "$Q[$O_UNMATCHED]['branch'] == 'fix/branch-with-no-pull-request' and $Q[$O_UNMATCHED]['format_version'] == 1" \
        "a ticket from an older script still carries its origin, it only lacks the format marker"
    check "$WORK/origin.out" \
        "$Q[$O_BARE]['worktree'] is None and $Q[$O_BARE]['branch'] is None" \
        "and a ticket that never recorded them reports neither, for the row to say so"
    check "$WORK/origin.out" \
        "d['branch_prs']['feat/stack-layer-opacity-lock']['url'].startswith('https://')" \
        "the join carries the url the row links to"
fi

# ---------------------------------------------------------------------------
section "the HTTP surface refuses what it should"
# ---------------------------------------------------------------------------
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
control = "$ROOT/scripts/build-slot.sh"
EOF

# Normalised, because `$TMPDIR` ends in a slash and so `$WORK` carries a doubled
# one, which Python collapses — leaving the prefix checks below comparing two
# spellings of the same directory.
SERVE_STATE="$(cd "$WORK" && pwd)/serve-state"
PATCHLY_BUILD_SLOT_DIR="$SLOTS" python3 "$BOARD" --config "$WORK/serve.toml" \
    --state-dir "$SERVE_STATE" --port "$PORT" --no-open >"$WORK/serve.log" 2>&1 &
SERVER_PID=$!
# Off the job table, so killing it in cleanup does not print "Terminated" as if
# something had gone wrong.
disown "$SERVER_PID" 2>/dev/null || true

TOKEN=""
for _ in $(seq 1 60); do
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

    # The session list is what every PR view mounts its terminal from, so a
    # handler error here is a blank terminal over a live session — measured on
    # a live board when a removed pool attribute was still read in the
    # response: every view showed "no session" while the session sat there.
    SESS_BODY=$(body -H "X-Board-Token: $TOKEN" "$URL/api/sessions?pr=999")
    case "$SESS_BODY" in
        *'"sessions"'*) pass "the session list answers, so views can mount their terminal" ;;
        *) fail "the session list is broken, so every view mounts nothing: $SESS_BODY" ;;
    esac

    # A token in the URL is a bootstrap, not a session: it is exchanged for a
    # cookie and bounced to a clean address, so the secret stops living in the
    # address bar and in history. These pin that exchange, and the properties
    # that make the cookie worth having.
    JAR="$WORK/cookies.txt"
    rm -f "$JAR"
    [ "$(code -c "$JAR" "$URL/?t=$TOKEN")" = "302" ] \
        && pass "a token in the URL is redirected rather than served" \
        || fail "a token in the URL was served instead of exchanged"
    COOKIE_HEADERS=$(bounded 30 curl -s -D - -o /dev/null "$URL/?t=$TOKEN" | tr -d '\r')
    printf '%s' "$COOKIE_HEADERS" | grep -qi 'Set-Cookie:.*HttpOnly' \
        && pass "the cookie is HttpOnly, so page scripts cannot read it" \
        || fail "the session cookie is reachable from JavaScript"
    printf '%s' "$COOKIE_HEADERS" | grep -qi 'Set-Cookie:.*SameSite=Strict' \
        && pass "the cookie is SameSite=Strict, so another site never sends it" \
        || fail "the session cookie is sent cross-site"
    printf '%s' "$COOKIE_HEADERS" | grep -q "$TOKEN" \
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

    # Revealing a path hands it to `open -R`, so what it refuses matters more
    # than what it accepts. Only the refusals are asserted here on purpose: the
    # accepting path opens a Finder window on whoever is running the suite.
    BODY=$(body -X POST -H "Content-Type: application/json" -H "X-Board-Token: $TOKEN" \
        -d '{"path":"scripts/board"}' "$URL/api/reveal")
    case "$BODY" in
        *"only absolute paths"*) pass "a relative path is refused, since the pane's directory is unknown" ;;
        *) fail "a relative path was not refused (got: $BODY)" ;;
    esac
    BODY=$(body -X POST -H "Content-Type: application/json" -H "X-Board-Token: $TOKEN" \
        -d '{"path":"/does/not/exist/9f2c1a"}' "$URL/api/reveal")
    case "$BODY" in
        *"does not exist"*) pass "a path that is not there is refused rather than handed to open" ;;
        *) fail "a missing path was not refused (got: $BODY)" ;;
    esac
    # A `~/…` path names one place, so it is expanded rather than refused as
    # relative. Asserted on a path that is not there, for the same reason.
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

    # What a paste is really carrying, read from the pasteboard rather than from
    # the page — which is handed a copied file's *icon* in its place, a real PNG
    # of the wrong picture that nothing in the page can tell from the file. The
    # clipboard here belongs to whoever is running the suite, so only the shape
    # of the answer is asserted, never its contents.
    BODY=$(body -H "X-Board-Token: $TOKEN" "$URL/api/clipboard/files")
    case "$BODY" in
        *'"paths"'*) pass "the board answers what the pasteboard holds, whatever that is" ;;
        *) fail "the clipboard endpoint named no paths (got: $BODY)" ;;
    esac
    [ "$(code "$URL/api/clipboard/files")" = "401" ] \
        && pass "reading the clipboard needs the token, like every other route" \
        || fail "a tokenless clipboard read was accepted"

    # A refusal the page may insist past has to say so in the body. The page
    # reads `res.ok` and never the status, so a 409 alone cannot tell a refusal
    # it may override from one it may not, and every refusal would either be
    # re-offered or none would.
    BODY=$(body -X POST -H "Content-Type: application/json" -H "X-Board-Token: $TOKEN" \
        -d '{"pr":"999999","action":"reopen-review","attach":false}' "$URL/api/session")
    case "$BODY" in
        *'"retry"'*) fail "a refusal nobody may override offered a retry: $BODY" ;;
        *) pass "an ordinary refusal carries no retry, so the page cannot re-offer it" ;;
    esac

    # Bringing a reclaimed session back must refuse when there is nothing to
    # bring back, rather than minting an id and opening an empty conversation
    # beside the output that made the button look worth pressing.
    BODY=$(body -X POST -H "Content-Type: application/json" -H "X-Board-Token: $TOKEN" \
        -d '{"pr":"999999","action":"reopen-review","attach":false}' "$URL/api/session")
    case "$BODY" in
        *"no saved conversation to bring back"*)
            pass "bringing back a session nobody saved is refused, not faked" ;;
        *) fail "a reopen with no conversation was not refused (got: $BODY)" ;;
    esac
    # A list of kinds rather than a flag for the review alone: converge mints a
    # fresh conversation every time its button is pressed, so once its session
    # was reclaimed the old one sat on disk with nothing on the page pointing at
    # it, and pressing the button again was how a working session was lost.
    BODY=$(body -H "X-Board-Token: $TOKEN" "$URL/api/review?pr=999999")
    case "$BODY" in
        *'"resumable":{}'*)
            pass "the review endpoint says when there is nothing to bring back" ;;
        *) fail "the review endpoint did not report resumability (got: $BODY)" ;;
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

    # Both requests must fall inside one TTL window of the fastest panel, which
    # is the pool at one second: a refresh between them moves that panel's
    # timestamp, the snapshot genuinely differs, and a 304 would be wrong. So
    # the pair is retried rather than slept between, and one 304 proves the
    # mechanism.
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

    # ------------------------------------------------------------------
    section "reprioritize, end to end against a real waiter"
    # ------------------------------------------------------------------
    if ! grep -q 'reprioritize' "$ROOT/scripts/build-slot.sh"; then
        echo "  SKIP: this branch's scripts/build-slot.sh has no 'reprioritize' subcommand."
        echo "        The board detects that and hides the control, so there is nothing to round-trip."
        if dump "$WORK/serve.toml" "$WORK/serve.json"; then
            check "$WORK/serve.json" \
                "d['capabilities']['reprioritize']['reprioritize'] is False \
                 and 'cannot be changed from here' in d['capabilities']['reprioritize']['reason']" \
                "the page is told queue reordering is unavailable, and why"
        fi
        RESP=$(body -X POST -H "Content-Type: application/json" -H "X-Board-Token: $TOKEN" \
            -d "{\"pid\":\"$W_HIGH\",\"arrival\":\"1\",\"priority\":\"normal\"}" "$URL/api/reprioritize")
        case "$RESP" in
            *"no \`reprioritize\` subcommand"*) pass "and the endpoint refuses rather than shelling a command that does not exist" ;;
            *) fail "the endpoint should refuse when the control script cannot do it (got: $RESP)" ;;
        esac
    else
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
    fi

    # -- dropped files ----------------------------------------------------
    #
    # A file reaches a Claude session as a path it can open, and the page never
    # has one: a browser hands over a dropped file's bytes and withholds where
    # they came from, and a pasted screenshot has no file behind it at all. So
    # the bytes are posted here and the answer is where they were put.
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
        # The name is what makes the path read as the thing it is rather than
        # as a hash, so it survives; the directory around it is what keeps two
        # drops of the same name apart.
        [ "$(basename "$STORED")" = "dropped.txt" ] \
            && pass "and it keeps the name it was dropped under" \
            || fail "the name was not kept (stored at $STORED)"
        case "$STORED" in
            "$SERVE_STATE"/*) pass "and it lands inside the board's own state directory" ;;
            *) fail "a drop landed outside the state directory: $STORED" ;;
        esac
    fi

    # The name is the one part of a drop that comes from outside, and it reaches
    # a filesystem. A traversal must not resolve to one.
    RESP=$(body -X POST -H "Content-Type: application/octet-stream" -H "X-Board-Token: $TOKEN" \
        --data-binary 'x' "$URL/api/drop?name=..%2F..%2F..%2Fescaped.txt")
    ESCAPED=$(printf '%s' "$RESP" | sed -n 's/.*"path": *"\([^"]*\)".*/\1/p')
    case "$ESCAPED" in
        "$SERVE_STATE"/*) pass "a traversal in the name cannot escape the state directory" ;;
        *) fail "a name traversal escaped to: $ESCAPED" ;;
    esac

    # A body with nothing in it is a drop that carried no file, which is a
    # sentence rather than an empty file written under a name.
    [ "$(code -X POST -H "Content-Type: application/octet-stream" -H "X-Board-Token: $TOKEN" \
        --data-binary '' "$URL/api/drop?name=empty.txt")" = "400" ] \
        && pass "an empty drop is refused" || fail "an empty drop was stored"

    # The cap is checked against the declared length, before a byte is read, so
    # an oversized drop costs nothing rather than being written and then
    # rejected. Declared over a raw socket for exactly that reason: sending 1GB
    # to prove 1GB is refused would be the waste this guards against.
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

    # A drop well past a screenshot is stored whole: the cap is for the disk,
    # and a large log is exactly what gets dropped. Over several write chunks,
    # so the file is put back together from more than one.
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

    # An upload cut off before its declared length leaves no partial file behind
    # for a session to be handed.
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

    # The relaxed content type is scoped to this one route. Everywhere else the
    # JSON requirement is what stops a cross-origin form reaching the board.
    [ "$(code -X POST -H "Content-Type: application/octet-stream" -H "X-Board-Token: $TOKEN" \
        -d '{}' "$URL/api/todo")" = "403" ] \
        && pass "and every other route still demands JSON" \
        || fail "octet-stream was accepted somewhere other than the drop route"

    # The backlog carries the operator's own words for a session, so its two
    # routes inherit the same gates as everything else — and its subject becomes
    # a filename, which is the one refusal that is its own.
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
    echo "$OUT" | grep -q '"items"' \
        && pass "a write answers with the queue the store now holds" \
        || fail "the backlog write did not answer with its list: $OUT"
fi

section "the state directory is named, not derived"

# The board used to resolve its stores from wherever it ran, and a board started
# in a worktree then looked for its conversations in a folder that had none —
# starting empty ones under ids that already pointed at real transcripts. These
# checks are about that: one named directory, the same answer from anywhere, an
# honest word when it is empty, and nothing stranded by the move.

STATE_HOME="$WORK/state-tests"
mkdir -p "$STATE_HOME"

state_py() {
    PYTHONPATH="$BOARD" python3 -c "
import pathlib, state, todos, workflow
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

# The store must fail loudly rather than inventing a second copy somewhere: a
# board that silently wrote its state to the wrong place is the whole failure.
OUT=$(PYTHONPATH="$BOARD" python3 -c "
import todos
try:
    todos.load(); print('ACCEPTED')
except RuntimeError as e: print('refused:', e)
" 2>&1)
case "$OUT" in
    refused:*) pass "a store used before the directory is set refuses, it does not guess" ;;
    *) fail "unset state dir should refuse (got: $OUT)" ;;
esac

# The carry-forward: state that lived beside the main checkout has to arrive in
# the new directory, or the move reads as every prompt and conversation being
# lost — which is the incident this whole change is about.
LEGACY="$WORK/legacy-checkout"
mkdir -p "$LEGACY/.board-state"
printf '[{"id":"abc1","prompt":"from the old home"}]' > "$LEGACY/.board-todos.json"
printf '[{"id":"abc2","prompt":"binned earlier"}]' > "$LEGACY/.board-todos-removed.json"
printf '{"claude":{"review":"conv-old"}}' > "$LEGACY/.board-state/pr-77.json"

OUT=$(state_py "
r = state.adopt(pathlib.Path('$STATE_HOME/moved'), legacy_root=pathlib.Path('$LEGACY'))
print('carried', len(r.carried))
print('todo', todos.load()[0]['prompt'])
print('trash', (todos.restore('abc2') or {}).get('prompt'))
print('id', workflow.claude_id('77', 'review'))
print('original-kept', pathlib.Path('$LEGACY/.board-todos.json').exists())
todos.add('added since the move')
r2 = state.adopt(pathlib.Path('$STATE_HOME/moved'), legacy_root=pathlib.Path('$LEGACY'))
print('second-run', len(r2.carried), todos.load()[0]['prompt'])
")
[ "$(echo "$OUT" | sed -n 1p)" = "carried 3" ] \
    && pass "all three old stores are carried into the new directory" || fail "carry: $OUT"
[ "$(echo "$OUT" | sed -n 2p)" = "todo from the old home" ] \
    && pass "a saved prompt survives the move" || fail "carried todo: $OUT"
[ "$(echo "$OUT" | sed -n 3p)" = "trash binned earlier" ] \
    && pass "so does the trash, so an undo still works after the move" || fail "carried trash: $OUT"
[ "$(echo "$OUT" | sed -n 4p)" = "id conv-old" ] \
    && pass "and the conversation id, which is the pointer that must not break" || fail "carried id: $OUT"
[ "$(echo "$OUT" | sed -n 5p)" = "original-kept True" ] \
    && pass "the old copy is left in place, so a bad move is recoverable" || fail "original: $OUT"
[ "$(echo "$OUT" | sed -n 6p)" = "second-run 0 added since the move" ] \
    && pass "a second run carries nothing and never stomps newer state" || fail "second run: $OUT"

# The point of the whole change: the answer does not depend on where the board
# was started from. A worktree and its main checkout must resolve identically.
if [ -d "$WORK/repo/.git" ]; then
    git -C "$WORK/repo" worktree add -q "$WORK/wt" -b board-state-probe >/dev/null 2>&1
    OUT=$(PYTHONPATH="$BOARD" python3 -c "
import pathlib, state
print(state.default_dir('patchly'))
" 2>&1)
    OUT2=$(cd "$WORK/wt" 2>/dev/null && PYTHONPATH="$BOARD" python3 -c "
import pathlib, state
print(state.default_dir('patchly'))
" 2>&1)
    [ -n "$OUT" ] && [ "$OUT" = "$OUT2" ] \
        && pass "the default directory is the same from a worktree and from its checkout" \
        || fail "worktree/checkout disagree: '$OUT' vs '$OUT2'"
    git -C "$WORK/repo" worktree remove --force "$WORK/wt" >/dev/null 2>&1
fi

# A dropped file's name comes from outside and reaches a filesystem, so what is
# left of it after sanitising is worth pinning directly rather than only through
# the endpoint above.
OUT=$(PYTHONPATH="$BOARD" python3 -c "
import pathlib, state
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

# Housekeeping, since nothing else ever visits the directory: a drop older than
# the TTL goes on the next one's way past.
OUT=$(PYTHONPATH="$BOARD" python3 -c "
import os, pathlib, state, time
state.adopt(pathlib.Path('$STATE_HOME/drops-ttl'))
old = state.store_drop('old.txt', [b'old'])
stale = time.time() - state.DROP_TTL_SECONDS - 60
os.utime(old.parent, (stale, stale))
state.store_drop('new.txt', [b'new'])
print('swept' if not old.exists() else 'kept')
" 2>&1)
[ "$OUT" = "swept" ] \
    && pass "and a drop past its TTL is swept by the next one" || fail "drop sweep: $OUT"

section "removing a saved prompt"

# Remove is keyed by the prompt's own id, and the pull-request view is keyed by
# its tmux session name. Handing the name over removed nothing and reported
# "already gone" while doing it, so the button read as broken and the card was
# still there afterwards. What makes that impossible to hide is the board
# telling a second press of Remove apart from a call that never named a prompt.
OUT=$(PYTHONPATH="$BOARD" python3 -c "
import pathlib, actions, state, todos
state.adopt(pathlib.Path('$STATE_HOME/removing'))
item = todos.add('the prompt that gets removed')
root = pathlib.Path('$REPO')

result, _ = actions.todo_action(root, {'action': 'remove', 'id': item['id']})
print('removed', result.ok, result.command == [item['id']])
print('gone', not any(i['id'] == item['id'] for i in todos.load()))

# A second press: the trash remembers it, so this really is already gone.
again, _ = actions.todo_action(root, {'action': 'remove', 'id': item['id']})
print('again', again.ok, again.message)

# A key that was never a prompt id — a session name, say — is refused rather
# than reported as a removal that happened.
try:
    actions.todo_action(root, {'action': 'remove', 'id': item.get('session') or 'patchly-work-deadbeef'})
    print('wrongkey', 'ACCEPTED')
except actions.ActionError as exc:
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

# The cap bounds a line typed into a session and a file every poll parses, and
# both of those sit far above anything anyone writes. At 4000 it refused prompts
# a person had actually typed, and said only "too long to save": neither the
# limit nor the length, so the only way to find either was to cut words and
# press the button again.
OUT=$(PYTHONPATH="$BOARD" python3 -c "
import pathlib, actions, state, todos
state.adopt(pathlib.Path('$STATE_HOME/longprompt'))
root = pathlib.Path('$REPO')
print('cap', todos.MAX_PROMPT >= 32000)

# A prompt of the size someone really pastes in is saved, not refused.
long_one = 'work through this spec. ' * 400
print('paste', len(long_one) > 4000, actions.todo_action(root, {'action': 'add', 'prompt': long_one})[0].ok)

try:
    actions.todo_action(root, {'action': 'add', 'prompt': 'x' * (todos.MAX_PROMPT + 1)})
    print('over', 'ACCEPTED')
except actions.ActionError as exc:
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

section "copy-mode before input reaches a pane"

# Only a wheel or an arrow key puts a pane into copy-mode, and those are exactly
# the input the board never checks before. So it watched the one event that
# makes its cached answer wrong go past and kept trusting the answer anyway —
# scroll, then type inside the window, and the keystrokes went to copy-mode,
# where a slash opens a search prompt and everything after it vanishes into it.
OUT=$(PYTHONPATH="$BOARD" python3 -c "
import server
now = 100.0
typing, wheel = b'/pr do the thing', b'\x1b[<64;10;10M'
print('cold', server._copy_mode_stance(typing, 0.0, now))
print('warm', server._copy_mode_stance(typing, now - 0.1, now))
print('stale', server._copy_mode_stance(typing, now - 5.0, now))
print('scroll', server._copy_mode_stance(wheel, now - 0.1, now))
" 2>&1)
[ "$(echo "$OUT" | sed -n 1p)" = "cold check" ] \
    && pass "the first thing typed asks tmux whether the pane is in a mode" || fail "cold: $OUT"
[ "$(echo "$OUT" | sed -n 2p)" = "warm skip" ] \
    && pass "and a burst behind it rides the answer instead of asking per key" || fail "warm: $OUT"
[ "$(echo "$OUT" | sed -n 3p)" = "stale check" ] \
    && pass "an answer old enough to have gone stale is asked again" || fail "stale: $OUT"
[ "$(echo "$OUT" | sed -n 4p)" = "scroll forget" ] \
    && pass "and a scroll throws the answer away, since scrolling is what makes it wrong" \
    || fail "scroll did not invalidate the cached answer: $OUT"

section "naming and pinning cards"

# The prompt is what the work is, and it is often a paragraph — which makes a
# poor card. A title replaces it for display only: the prompt is still what gets
# typed into the session, and clearing the title puts it back as the name, so
# renaming can never lose what the user wrote.
OUT=$(PYTHONPATH="$BOARD" python3 -c "
import pathlib, actions, state, todos
state.adopt(pathlib.Path('$STATE_HOME/cards'))
root = pathlib.Path('$REPO')
item = todos.add('rework the honeycomb so repeated passes stop stacking up')

actions.todo_action(root, {'action': 'rename', 'id': item['id'], 'title': '  Honeycomb  passes '})
named = todos.load()[0]
print('title', repr(named['title']))
print('prompt-kept', named['prompt'] == item['prompt'])

actions.todo_action(root, {'action': 'rename', 'id': item['id'], 'title': '   '})
print('cleared', todos.load()[0]['title'])

actions.todo_action(root, {'action': 'pin', 'id': item['id'], 'pinned': True})
print('pinned', todos.load()[0]['pinned'])
actions.todo_action(root, {'action': 'pin', 'id': item['id'], 'pinned': False})
print('unpinned', todos.load()[0]['pinned'])

# Both are refused on an id that names nothing, rather than reported as done.
for action in ('rename', 'pin'):
    try:
        actions.todo_action(root, {'action': action, 'id': 'patchly-work-nope', 'title': 'x'})
        print(action, 'ACCEPTED')
    except actions.ActionError:
        print(action, 'refused')
" 2>&1)
[ "$(echo "$OUT" | sed -n 1p)" = "title 'Honeycomb passes'" ] \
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

# The fields have to survive the normalisation `load` puts every record through:
# that rebuild is what a stored card is reduced to, so a field missing from it
# is a field silently dropped on the next save.
OUT=$(PYTHONPATH="$BOARD" python3 -c "
import pathlib, state, todos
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

# The same rebuild, for the two fields that decide how a card is launched. Both
# have been dropped by it: `plain` silently, for as long as it has existed, so a
# card saved with the /pr switch off ran /pr anyway once it had been reloaded.
OUT=$(PYTHONPATH="$BOARD" python3 -c "
import pathlib, state, todos
state.adopt(pathlib.Path('$STATE_HOME/cardlaunch'))
todos.add('ask a question', plain=True, model='haiku')
todos.save(todos.load())          # the round trip a later write performs
back = todos.load()[0]
print(back['plain'], back['model'])
" 2>&1)
[ "$OUT" = "True haiku" ] \
    && pass "and so do the /pr switch and the model a card was written for" \
    || fail "launch fields dropped on reload: $OUT"

# == editing a saved card ==
echo
echo "== a saved card's prompt can be rewritten, and its session is left alone =="

# Unlike a rename, this replaces the words that get typed into the session. So
# what matters is the boundary: it must reach the prompt, the /pr switch and the
# model, and it must not reach `started_at` or `session` — a card whose session
# is already running keeps it, because that conversation was handed the old
# prompt and no edit can reach back into it.
OUT=$(PYTHONPATH="$BOARD" python3 -c "
import pathlib, actions, state, todos
state.adopt(pathlib.Path('$STATE_HOME/cardedit'))
root = pathlib.Path('$REPO')
item = todos.add('recheck the honeycomb', plain=False, model='opus')
todos.rename(item['id'], 'Honeycomb')
todos.mark_started(item['id'], 'patchly-work-' + item['id'])

res, _ = actions.todo_action(root, {'action': 'edit', 'id': item['id'],
    'prompt': '  rework the honeycomb entirely  ', 'plain': True, 'model': 'haiku'})
back = todos.load()[0]
print('prompt', repr(back['prompt']))
print('switches', back['plain'], back['model'])
print('title-kept', repr(back['title']))
print('session-kept', back['session'] == 'patchly-work-' + item['id'],
      isinstance(back['started_at'], float))
print('message', res.message)

todos.save(todos.load())          # the round trip a later write performs
after = todos.load()[0]
print('round-trip', repr(after['prompt']), after['plain'], after['model'], repr(after['title']))

fresh = todos.add('never started')
res2, _ = actions.todo_action(root, {'action': 'edit', 'id': fresh['id'],
    'prompt': 'still not started', 'plain': False, 'model': ''})
print('unstarted-message', res2.message)

for bad, why in (({'id': item['id'], 'prompt': '   '}, 'blank'),
                 ({'id': 'patchly-work-nope', 'prompt': 'x'}, 'missing')):
    try:
        actions.todo_action(root, dict(bad, action='edit'))
        print(why, 'ACCEPTED')
    except actions.ActionError as exc:
        print(why, 'refused', exc)
" 2>&1)
[ "$(echo "$OUT" | sed -n 1p)" = "prompt 'rework the honeycomb entirely'" ] \
    && pass "an edit replaces the prompt, trimmed" || fail "edit: $OUT"
[ "$(echo "$OUT" | sed -n 2p)" = "switches True haiku" ] \
    && pass "and carries the /pr switch and the model with it" || fail "switches: $OUT"
[ "$(echo "$OUT" | sed -n 3p)" = "title-kept 'Honeycomb'" ] \
    && pass "the name the card was given is not what this edits" || fail "title: $OUT"
[ "$(echo "$OUT" | sed -n 4p)" = "session-kept True True" ] \
    && pass "and a running session is left exactly where it was" || fail "session: $OUT"
[ "$(echo "$OUT" | sed -n 5p)" = "message saved — its session still has the old prompt" ] \
    && pass "which the board says rather than leaving to be discovered" || fail "message: $OUT"
[ "$(echo "$OUT" | sed -n 6p)" = "round-trip 'rework the honeycomb entirely' True haiku 'Honeycomb'" ] \
    && pass "and every edited field survives the round trip a later write performs" \
    || fail "edit fields dropped on reload: $OUT"
[ "$(echo "$OUT" | sed -n 7p)" = "unstarted-message saved" ] \
    && pass "a card that never started is just saved, with nothing to warn about" \
    || fail "unstarted: $OUT"
echo "$OUT" | sed -n 8p | grep -q "^blank refused" \
    && pass "an empty prompt is refused, so a card can never be silently emptied" \
    || fail "blank: $OUT"
echo "$OUT" | sed -n 9p | grep -q "^missing refused" \
    && pass "and editing something that is not a card is refused" || fail "edit miss: $OUT"

# == putting a removed card back ==
echo
echo "== the recently deleted list only offers what it can really put back =="

OUT=$(PYTHONPATH="$BOARD" python3 -c "
import pathlib, state, todos
state.adopt(pathlib.Path('$STATE_HOME/recover'))
keep = todos.add('one that stays')
gone = todos.add('one that is removed', plain=True, model='opus')
todos.remove(gone['id'])
offered = todos.recently_removed()
print('offered', [i['id'] for i in offered] == [gone['id']])
print('fields', offered[0]['plain'], offered[0]['model'])
# Removed, put back, removed again: the trash holds it twice, and a list that
# showed both would carry a row whose press restores nothing.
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
    && pass "carrying the /pr switch and model it was written with" || fail "fields: $OUT"
[ "$(echo "$OUT" | sed -n 3p)" = "afterrestore []" ] \
    && pass "once put back it drops off the list, so no row restores nothing" \
    || fail "restored card still offered: $OUT"
[ "$(echo "$OUT" | sed -n 4p)" = "dupes 1 1" ] \
    && pass "and a card removed twice is one row, not two" || fail "duplicate rows: $OUT"
[ "$(echo "$OUT" | sed -n 5p)" = "cap True" ] \
    && pass "the list stays bounded so a fresh loss is never buried" || fail "cap: $OUT"

echo "== the new prompt dialog's model is a one-prompt override =="
# A pick there used to be remembered for every later prompt, a second default
# beside the header's that outlived the prompt it was made for.
! grep -q 'board.workmodel' "$PAGE" && ! grep -q 'WORK_MODEL' "$PAGE" &&
    grep -q 'if (el("todo-model")) el("todo-model").value = "";' "$PAGE" &&
    grep -q 'const wanted = modelOptions(cardSel.value, "Board default");' "$PAGE" \
    && pass "a new prompt opens on the board default and nothing stores the pick" \
    || fail "the new prompt dialog still remembers its model"

# == the board's model setting ==
echo
echo "== the model a session is launched on is chosen, stored and bounded =="

# The value reaches a command string that is handed to `bash -lc`, so the
# allow-list is what stands between the page and the shell. Anything not on it
# is refused where it is set and ignored where it is read: loud at the door,
# quiet at the launch, so a retired alias costs the default and not the session.
OUT=$(PYTHONPATH="$BOARD" python3 -c "
import pathlib, state, settings, actions
state.adopt(pathlib.Path('$STATE_HOME/models'))
print('cold', settings.model())
settings.set_model('opus'); print('set', settings.model())
try:
    actions.settings_action({'model': 'gpt-9; rm -rf /'})
    print('refused no')
except actions.ActionError:
    print('refused yes', settings.model())
actions.settings_action({'model': None}); print('cleared', settings.model())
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

# Card first, then the board, then no flag at all. The board default is read at
# launch rather than copied onto the card, so changing it reaches the prompts
# still sitting in the list.
OUT=$(PYTHONPATH="$BOARD" python3 -c "
import pathlib, state, settings, actions
state.adopt(pathlib.Path('$STATE_HOME/modelcmd'))
here = pathlib.Path('/tmp')
def flag(cmd):
    bits = cmd.split()
    return bits[bits.index('--model') + 1] if '--model' in bits else 'none'
print('bare', flag(actions._claude_command('1', 'main', here, False)[0]))
print('card', flag(actions._claude_command('2', 'main', here, False, model='sonnet')[0]))
settings.set_model('opus')
print('board', flag(actions._claude_command('3', 'main', here, False)[0]))
print('override', flag(actions._claude_command('4', 'main', here, False, model='haiku')[0]))
cmd = actions._claude_command('5', 'main', here, False, model='x; rm -rf /')[0]
print('junk', flag(cmd), 'rm -rf' not in cmd)
launches = cmd.count('claude --permission-mode')
print('guard', launches > 0 and cmd.count(actions.CLAUDE_ENV_GUARD + ' claude --permission-mode') == launches)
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

# Every model the page can offer has to be one the launcher will accept, or the
# board offers a choice it then silently ignores. The page builds its dropdowns
# from the snapshot rather than from a list of its own, so this is the check
# that the snapshot is the only list.
OUT=$(PYTHONPATH="$BOARD" python3 -c "
import re, pathlib, settings
page = pathlib.Path('$ROOT/scripts/board/web/index.html').read_text()
# A model literal hard-coded into an option would be a second list.
literals = set(re.findall(r'<option value=\"(fable|opus|sonnet|haiku)\"', page))
print('hardcoded', sorted(literals) or 'none')
print('offered', [m['id'] for m in [{'id': x} for x in settings.MODELS]])
print('labelled', all(m in settings.MODEL_LABELS for m in settings.MODELS))
" 2>&1)
[ "$(echo "$OUT" | sed -n 1p)" = "hardcoded none" ] \
    && pass "the page hard-codes no model of its own, so it can offer only what the board sends" \
    || fail "a model is hard-coded into the page: $OUT"
[ "$(echo "$OUT" | sed -n 3p)" = "labelled True" ] \
    && pass "and every model the board offers has a name a person can read" || fail "labels: $OUT"

# A pull request is what GitHub says it is, so its pin is the board's own note
# and lives in the per-PR record beside the verdict and the gate.
OUT=$(PYTHONPATH="$BOARD" python3 -c "
import pathlib, state, workflow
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

# Two boards sharing a directory both reap sessions on their own timers and both
# write the same conversation-id and verdict records, so one can evict what the
# other is holding and the last writer wins in silence. The second is refused.

LOCKED="$STATE_HOME/locked"
HOLD_PY="import sys,pathlib;sys.path.insert(0,'$BOARD');import state
state.adopt(pathlib.Path('$LOCKED'))
state.hold(pathlib.Path('$LOCKED'), url='http://127.0.0.1:8787/')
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
import pathlib, state
state.adopt(pathlib.Path('$LOCKED'))
try:
    state.hold(pathlib.Path('$LOCKED')); print('ACCEPTED')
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
import pathlib, state
state.adopt(pathlib.Path('$STATE_HOME/elsewhere'))
state.hold(pathlib.Path('$STATE_HOME/elsewhere')); print('ok')
" 2>&1)
[ "$OUT" = "ok" ] \
    && pass "a board pointed at its own directory is unaffected" || fail "second dir: $OUT"

# And the lock that --state-dir must not get past. The directory lock guards
# the records; the sessions are named per project and live in one daemon, so
# every board for a project reaps the same pool wherever its records go. A
# second board started with its own directory was admitted beside the first,
# and its reaper — judging a pool it had no cards for — collected fifteen live
# work sessions the running board was holding.
POOL_PY="import sys;sys.path.insert(0,'$BOARD');import state
state.hold_pool('patchly-pooltest')
print('held', flush=True)
import time; time.sleep(30)"
HOME="$STATE_HOME/poolhome" python3 -c "$POOL_PY" >"$WORK/pool.out" 2>&1 &
POOLER=$!
SLEEPERS+=("$POOLER")
for _ in 1 2 3 4 5 6 7 8 9 10; do
    grep -q held "$WORK/pool.out" 2>/dev/null && break
    perl -e 'select undef, undef, undef, 0.3'
done
OUT=$(HOME="$STATE_HOME/poolhome" PYTHONPATH="$BOARD" python3 -c "
import state
try:
    state.hold_pool('patchly-pooltest'); print('ACCEPTED')
except state.AlreadyRunning as exc: print(exc.explain())
" 2>&1)
case "$OUT" in
    ACCEPTED*) fail "a second board was allowed to reap a pool another board holds" ;;
    *"holds patchly-pooltest's sessions"*) pass "a second board is refused the project's sessions" ;;
    *) fail "unexpected pool refusal: $OUT" ;;
esac
case "$OUT" in
    *"--state-dir does not make this safe"*)
        pass "and it says why a separate --state-dir is not the way past it" ;;
    *) fail "the pool refusal does not name the --state-dir trap: $OUT" ;;
esac
# A different project is a different pool, so nothing here blocks a second repo.
OUT=$(HOME="$STATE_HOME/poolhome" PYTHONPATH="$BOARD" python3 -c "
import state
state.hold_pool('some-other-project'); print('ok')
" 2>&1)
[ "$OUT" = "ok" ] \
    && pass "another project's board is unaffected" || fail "other pool: $OUT"

# The lock rides the file descriptor, so the kernel drops it when the holder
# dies however it died. A pid file would have to guess whether a pid is stale,
# and guessing wrong either strands the directory or lets a second board in.
kill "$HOLDER" 2>/dev/null
wait "$HOLDER" 2>/dev/null
OUT=$(PYTHONPATH="$BOARD" python3 -c "
import pathlib, state
state.adopt(pathlib.Path('$LOCKED'))
state.hold(pathlib.Path('$LOCKED')); print('ok')
" 2>&1)
[ "$OUT" = "ok" ] \
    && pass "a killed board's lock is released, with no stale-pid guessing" || fail "reclaim: $OUT"

section "a copied selection is text, not the grid it was drawn on"

# The complaint this answers: an email draft copied out of a board terminal
# arrived with the output's left gutter on every line and the terminal's own
# hard wraps baked in. Neither is in the text — both belong to the character
# grid xterm drew it on — so the copy path rebuilds the selection from the
# buffer, which still knows which rows are continuations and where the columns
# were. Driven against a stand-in buffer, so no browser is involved.
if ! command -v node >/dev/null 2>&1; then
    echo "  --  skipped: node is not installed, so the page's JS cannot be driven"
else
    SEL_JS=$(mktemp -t board-selection-XXXXXX.js)
    if python3 - "$ROOT" "$SEL_JS" <<'EXTRACT'
import pathlib, sys
root, out = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
page = (root / "scripts/board/web/index.html").read_text()
pieces = []
for anchor in ("function selectionAsText() {", "function reflowScreenRows("):
    start = page.index(anchor)
    pieces.append(page[start:page.index("\n}\n", start) + 3])
i = page.index("const SCREEN_ITEM_START =")
pieces.append(page[i:page.index("\n", i) + 1])
harness = (root / "scripts/tests/fixtures/board-selection-harness.js").read_text()
out.write_text("\n".join(pieces) + "\nlet TERM;\n" + harness)
EXTRACT
    then
        if OUT=$(node "$SEL_JS" 2>&1); then
            echo "$OUT" | grep '^  ok' | sed 's/^/  /' | sed 's/^    ok/  ok /'
            pass "every selection case round-trips as written text"
        else
            fail "selection copy: $(echo "$OUT" | grep -A2 FAIL | head -6 | tr '\n' ' ')"
        fi
    else
        fail "could not extract selectionAsText() from the page — has it been renamed?"
    fi
    rm -f "$SEL_JS"
fi

section "a path in the terminal is clickable wherever it is scrolled to"

if ! command -v node >/dev/null 2>&1; then
    echo "  --  skipped: node is not installed, so the page's JS cannot be driven"
else
    PL_JS=$(mktemp -t board-pathlinks-XXXXXX.js)
    if python3 - "$ROOT" "$PL_JS" <<'EXTRACT'
import pathlib, sys
root, out = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
page = (root / "scripts/board/web/index.html").read_text()
pieces = []
for anchor in ("const PATH_RE =", "const PATH_TRAILING =", "const PATH_LINE_SUFFIX ="):
    i = page.index(anchor)
    pieces.append(page[i:page.index("\n", i) + 1])
start = page.index("function pathLinks(row) {")
end = page.index("\n}\n", start) + 3
harness = (root / "scripts/tests/fixtures/board-pathlinks-harness.js").read_text()
out.write_text("".join(pieces) + "\n" + harness + "\n" + page[start:end])
EXTRACT
    then
        if OUT=$(node "$PL_JS" 2>&1); then
            echo "$OUT" | grep '^  ok' | sed 's/^  ok/  ok /'
            pass "a path resolves from the line it is actually on"
        else
            fail "path links: $(echo "$OUT" | grep -A2 FAIL | head -6 | tr '\n' ' ')"
        fi
    else
        fail "could not extract pathLinks() from the page — has it been renamed?"
    fi
    rm -f "$PL_JS"
fi

section "a pin lifts a card over the whole column, not over its own group"

if ! command -v node >/dev/null 2>&1; then
    echo "  --  skipped: node is not installed, so the page's JS cannot be driven"
else
    PN_JS=$(mktemp -t board-pins-XXXXXX.js)
    if python3 - "$ROOT" "$PN_JS" <<'EXTRACT'
import pathlib, sys
root, out = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
page = (root / "scripts/board/web/index.html").read_text()
fn = ""
for name in ("function isPinned(", "function pinnedPRs(", "function pinnedCards(", "function readyColumn("):
    start = page.index(name)
    fn += page[start:page.index("\n}\n", start) + 3] + "\n"
harness = (root / "scripts/tests/fixtures/board-pins-harness.js").read_text()
out.write_text("let PINS;\n" + fn + "\n" + harness)
EXTRACT
    then
        if OUT=$(node "$PN_JS" 2>&1); then
            echo "$OUT" | grep '^  ok' | sed 's/^  ok/  ok /'
            pass "a pinned card leads the column whichever group it came from"
        else
            fail "pins: $(echo "$OUT" | grep -A2 FAIL | head -6 | tr '\n' ' ')"
        fi
    else
        fail "could not extract the pin helpers from the page — have they been renamed?"
    fi
    rm -f "$PN_JS"
fi

section "a pasted screenshot becomes a path in the prompt"

if ! command -v node >/dev/null 2>&1; then
    echo "  --  skipped: node is not installed, so the page's JS cannot be driven"
else
    PS_JS=$(mktemp -t board-paste-XXXXXX.js)
    if python3 - "$ROOT" "$PS_JS" <<'EXTRACT'
import pathlib, sys
root, out = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
page = (root / "scripts/board/web/index.html").read_text()
fn = ""
for name in ("async function transferPaths(", "async function storeFile(",
             "async function clipboardPaths(", "function uriListPaths("):
    start = page.index(name)
    fn += page[start:page.index("\n}\n", start) + 3] + "\n"
harness = (root / "scripts/tests/fixtures/board-paste-harness.js").read_text()
out.write_text(harness.replace("(async () => {", fn + "\n(async () => {", 1))
EXTRACT
    then
        if OUT=$(node "$PS_JS" 2>&1); then
            echo "$OUT" | grep '^  ok' | sed 's/^  ok/  ok /'
            pass "a paste keeps its bytes for the board, whether or not the pasteboard could be read"
        else
            fail "paste: $(echo "$OUT" | grep -A2 -E 'FAIL|Error' | head -6 | tr '\n' ' ')"
        fi
    else
        fail "could not extract the paste helpers from the page — have they been renamed?"
    fi
    rm -f "$PS_JS"
fi
grep -q 'mountPathTarget(el("todo-prompt"), text => insertAtCaret(el("todo-prompt"), text));' "$ROOT/scripts/board/web/index.html" \
    && pass "the new work prompt box takes pasted and dropped files" \
    || fail "the new work prompt box no longer takes pasted files"

section "a pull request card names its last commit"

# Beside the branch, so which commit a card describes can be told at a glance
# and matched against a gate run, a log or a phone build.
if ! command -v node >/dev/null 2>&1; then
    echo "  --  skipped: node is not installed, so the page's JS cannot be driven"
else
    OUT=$(python3 - "$ROOT" <<'EXTRACT' | node 2>&1
import pathlib, sys
page = (pathlib.Path(sys.argv[1]) / "scripts/board/web/index.html").read_text()
start = page.index("const esc = s =>")
js = page[start:page.index("\n\n", start)] + "\n"
start = page.index("function branchLine(")
js += page[start:page.index("\n}\n", start) + 3]
js += """
const sha = "0123456789abcdef0123456789abcdef01234567";
const on = branchLine({ branch: "fix/a-long-branch", head_sha: sha });
const off = branchLine({ branch: "fix/a-long-branch", head_sha: null });
console.log(on.includes(">0123456789<") && on.includes(sha) && on.includes(">fix/a-long-branch<")
  && !off.includes("prsha") && off.includes(">fix/a-long-branch<") ? "ok" : on + " | " + off);
"""
print(js)
EXTRACT
)
    [ "$OUT" = "ok" ] \
        && pass "the card shows the branch's last commit, and only when GitHub named one" \
        || fail "branch line: $OUT"
fi
grep -A 2 -F '.prbranch .prsha' "$ROOT/scripts/board/web/index.html" | grep -qF 'flex: none' \
    && pass "and a long branch name truncates before the commit does" \
    || fail "the commit on the card can be truncated by a long branch name"

section "accounts that need a login share one row"

if ! command -v node >/dev/null 2>&1; then
    echo "  --  skipped: node is not installed, so the page's JS cannot be driven"
else
    OUT=$(python3 - "$ROOT" <<'EXTRACT' | node 2>&1
import pathlib, sys
page = (pathlib.Path(sys.argv[1]) / "scripts/board/web/index.html").read_text()
start = page.index("const esc = s =>")
js = page[start:page.index("\n\n", start)] + "\n"
start = page.index("function accountLoginRow(")
js += page[start:page.index("\n}\n", start) + 3]
js += """
const two = accountLoginRow([{ name: "five", kind: "dead" }, { name: "one", kind: "nologin" }]);
const one = accountLoginRow([{ name: "four", kind: "nologin" }]);
const checks = [
  [accountLoginRow([]) === "", "no row when every account is logged in"],
  [two.split("arow").length === 2, "two accounts share one row"],
  [two.includes("Not logged in"), "the row says why"],
  [two.includes("<code>claude-account five</code> or <code>claude-account one</code>"), "the row gives each login command"],
  [two.includes('data-act="refresh"') && !two.includes("data-to"), "the row checks again and is never a switch target"],
  [one.includes("Run <code>claude-account four</code> in a terminal"), "a single account reads as one command"],
];
const bad = checks.filter(([ok]) => !ok).map(([, what]) => what);
console.log(bad.length ? bad.join("; ") + " | " + two : "ok");
"""
print(js)
EXTRACT
)
    [ "$OUT" = "ok" ] \
        && pass "idle accounts with no working login collapse into one row with each login command" \
        || fail "account login row: $OUT"
fi
grep -qF 'vs.filter(v => !v.active && (v.kind === "nologin" || v.kind === "dead"))' "$ROOT/scripts/board/web/index.html" \
    && pass "and the account in use always keeps its own row" \
    || fail "the collapsed login row no longer leaves the account in use out"

section "text boxes undo and edit as in any Mac app"

# A text box in a WKWebView undoes only when a menu item sends it `undo:`.
SHELL_SRC="$ROOT/scripts/board/shell/BoardShell.swift"
for item in 'Selector(("undo:")), keyEquivalent: "z"' 'Selector(("redo:")), keyEquivalent: "Z"' \
    'NSTextView.pasteAsPlainText(_:)' 'NSText.delete(_:)'; do
    grep -qF "$item" "$SHELL_SRC" && pass "the Edit menu carries $item" \
        || fail "the Edit menu lost $item"
done
# A dropped path assigned to `value` would wipe the prompt's undo history.
awk '/^function insertAtCaret/,/^\}/' "$ROOT/scripts/board/web/index.html" | grep -qF 'execCommand("insertText"' \
    && pass "a dropped path is inserted on the prompt's undo stack" \
    || fail "insertAtCaret no longer inserts through insertText, so a drop wipes the prompt's undo history"
# The terminal holds ⌘Z back, or the menu's Undo edits xterm's input box and types into Claude.
grep -A 5 -F '⌘Z and ⇧⌘Z do nothing here' "$ROOT/scripts/board/web/index.html" | grep -qF 'return false' \
    && pass "the terminal holds ⌘Z back from the menu's Undo" \
    || fail "the terminal lets ⌘Z through to the menu's Undo"

section "the desktop app's Mac lane reads apart from the iPhone app's"

# Both Mac lanes are labelled "Mac". In the grouped picker that is right, since
# each option names what it runs; a tab shows the label alone, so a tab whose
# label another lane shares carries its device's own wording.
if ! command -v node >/dev/null 2>&1; then
    echo "  --  skipped: node is not installed, so the page's JS cannot be driven"
else
    ML_JS=$(mktemp -t board-maclane-XXXXXX.js)
    if python3 - "$ROOT" "$ML_JS" <<'EXTRACT'
import pathlib, sys
root, out = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
page = (root / "scripts/board/web/index.html").read_text()
fn = ""
for name in ("function runLabel(", "function deviceLanes(", "function laneTabLabel(", "function emptyAppLogNote("):
    start = page.index(name)
    fn += page[start:page.index("\n}\n", start) + 3] + "\n"
harness = r"""
const STATE = { appRunLabels: { "ios-device": "iPhone", "mac": "Mac", "other-mac": "Mac", "ios-sim": "Simulator" } };
const DEVICES = {
  "ios-device": [{ id: "phone", label: "iPhone (None)" }],
  "other-mac": [{ id: "other", label: "This Mac · something else", tag: "other" }],
  "mac": [{ id: "desktop", label: "This Mac · Desktop app", tag: "desktop" }],
  "ios-sim": [{ id: "latest", label: "iPhone · newest iOS · simulator" }],
};
let fails = 0;
const eq = (want, got, what) => {
  if (want === got) console.log("  ok  " + what);
  else { console.log("FAIL " + what + ": want " + JSON.stringify(want) + ", got " + JSON.stringify(got)); fails++; }
};
const tab = lane => [laneTabLabel(lane).label, laneTabLabel(lane).tag].join("|");
eq("Mac|desktop", tab("mac"), "a tab whose label another lane shares carries a short tag saying what it runs");
eq("Mac|other", tab("other-mac"), "and so does the lane it shares the label with");
eq("iPhone|", tab("ios-device"), "a label no other lane shares carries no tag");
eq("Simulator|", tab("ios-sim"), "however its device is described");
eq(true, emptyAppLogNote("mac").includes("unified log"), "an empty desktop log says what arrives there");
eq(true, emptyAppLogNote("ios-sim").includes("simulator"), "and every iOS lane gets the iOS note, not the generic one");
process.exit(fails ? 1 : 0);
"""
out.write_text(fn + harness)
EXTRACT
    then
        if OUT=$(node "$ML_JS" 2>&1); then
            echo "$OUT" | grep '^  ok'
            pass "the two Mac lanes read apart on the runner page"
        else
            fail "mac lane: $(echo "$OUT" | grep FAIL | head -6 | tr '\n' ' ')"
        fi
    else
        fail "could not extract the lane helpers from the page — have they been renamed?"
    fi
    rm -f "$ML_JS"
fi
grep -q '^#runner > \.runnerbar > \* { flex-shrink: 0; white-space: nowrap; }' "$PAGE" &&
    grep -q '<div class="racts">' "$PAGE" &&
    grep -q '^\.rtab { flex-shrink: 0; white-space: nowrap; }' "$PAGE" &&
    pass "the runner bar's tabs and buttons stay on one line rather than wrapping" ||
    fail "a squeezed runner bar can wrap its tabs and buttons onto two lines"
grep -q 'devSel.hidden = PICKERLESS_LANES.has(run.platform);' "$PAGE" &&
    grep -q 'const PICKERLESS_LANES = new Set(\["mac"\]);' "$PAGE" &&
    pass "the Mac lane draws no device picker, since its one target is this Mac" ||
    fail "the Mac lane offers a device picker for its single target"
grep -q 'groups.set(name, (groups.get(name) || "") + deviceOptions(pl, false));' "$PAGE" &&
    pass "lanes sharing a label share one group in the pull request view's picker" ||
    fail "the pull request view's picker draws a heading per lane, so 'Mac' appears twice"

section "a pull request opens on the device its labels point at"

# Every pull request carries component labels (scripts/label-pr.sh), so the PR
# view's picker starts on the target those name rather than on the last pick:
# desktop alone runs on this Mac, Android alone on the preferred phone, and
# anything else on the iPhone, a mix of apps included.
if ! command -v node >/dev/null 2>&1; then
    echo "  --  skipped: node is not installed, so the page's JS cannot be driven"
else
    DT_JS=$(mktemp -t board-defaulttarget-XXXXXX.js)
    if python3 - "$ROOT" "$DT_JS" <<'EXTRACT'
import pathlib, sys
root, out = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
page = (root / "scripts/board/web/index.html").read_text()
fn = ""
i = page.index("const LAST_DEVICE_KEY =")
fn += page[i:page.index("\n", i) + 1]
for name in ("function lastDevices(", "function rememberDevice(", "function phoneKey(", "function findDevice(",
             "function laneTarget(", "function defaultRunTarget("):
    start = page.index(name)
    fn += page[start:page.index("\n}\n", start) + 3] + "\n"
harness = r"""
const store = {};
let localStorage = { getItem: k => store[k] ?? null, setItem: (k, v) => { store[k] = v; } };
let STATE = { appRunPreferred: { android: "RFCT40LLLGB" } };
let DEVICES = {
  "ios-device": [{ id: "phone" }],
  "mac": [{ id: "desktop" }],
  "android": [
    { id: "avd-Pixel_9" },
    { id: "adb-10fc422d89ca-ajqUCh._adb-tls-connect._tcp" },
    { id: "adb-RFCT40LLLGB-Ls5dpb._adb-tls-connect._tcp" },
  ],
};
let fails = 0;
const eq = (want, got, what) => {
  if (want === got) console.log("  ok  " + what);
  else { console.log("FAIL " + what + ": want " + JSON.stringify(want) + ", got " + JSON.stringify(got)); fails++; }
};
eq("desktop", defaultRunTarget(["desktop"]), "a desktop-only pull request opens on this Mac's desktop app");
eq("adb-RFCT40LLLGB-Ls5dpb._adb-tls-connect._tcp", defaultRunTarget(["android", "enhancement"]),
   "an Android-only one opens on the preferred phone, past an emulator and another phone listed first");
eq("phone", defaultRunTarget(["ios"]), "an iOS one opens on the iPhone");
eq("phone", defaultRunTarget(["ios", "android", "core"]), "a mixed one prefers the iPhone");
eq("phone", defaultRunTarget(["android", "desktop"]), "even a mix without iOS");
eq("phone", defaultRunTarget(["core", "ffi"]), "the shared crates alone open on the iPhone");
eq("phone", defaultRunTarget([]), "and so does a pull request with no labels yet");
eq("phone", defaultRunTarget(undefined), "or none read at all");
rememberDevice("android", "adb-10fc422d89ca-ajqUCh._adb-tls-connect._tcp");
eq("adb-10fc422d89ca-ajqUCh._adb-tls-connect._tcp", defaultRunTarget(["android"]),
   "the phone a lane last ran on wins over its preferred one");
rememberDevice("android", "adb-gone-phone._adb-tls-connect._tcp");
eq("adb-RFCT40LLLGB-Ls5dpb._adb-tls-connect._tcp", defaultRunTarget(["android"]),
   "and a remembered phone that is not attached falls back to the preferred one");
localStorage = { getItem: () => { throw new Error("blocked"); }, setItem: () => { throw new Error("blocked"); } };
rememberDevice("android", "adb-10fc422d89ca-ajqUCh._adb-tls-connect._tcp");
eq("adb-RFCT40LLLGB-Ls5dpb._adb-tls-connect._tcp", defaultRunTarget(["android"]),
   "as does storage this browser will not give the page");
DEVICES.android = DEVICES.android.filter(d => !d.id.includes("RFCT40LLLGB"));
eq("adb-10fc422d89ca-ajqUCh._adb-tls-connect._tcp", defaultRunTarget(["android"]),
   "with the preferred phone away, the first real phone, never the emulator");
DEVICES.android = [{ id: "avd-Pixel_9" }];
eq("avd-Pixel_9", defaultRunTarget(["android"]), "and an emulator only when nothing else is attached");
DEVICES.mac = [];
eq("phone", defaultRunTarget(["desktop"]), "a lane offering nothing falls back to the iPhone");
process.exit(fails ? 1 : 0);
"""
out.write_text(fn + harness)
EXTRACT
    then
        if OUT=$(node "$DT_JS" 2>&1); then
            echo "$OUT" | grep '^  ok'
            pass "the PR view's picker starts on the target the labels name"
        else
            fail "default target: $(echo "$OUT" | grep FAIL | head -6 | tr '\n' ' ')"
        fi
    else
        fail "could not extract the default-target helpers from the page — have they been renamed?"
    fi
    rm -f "$DT_JS"
fi
grep -q 'ev.target.dataset.picked = "1";' "$PAGE" &&
    grep -q 'if (!pvSel.dataset.picked || !offered(pvSel.value)) {' "$PAGE" &&
    pass "a pick of the reader's own holds over the default until another pull request opens" ||
    fail "the PR view's default overrides a device the reader picked"
out=$(PYTHONPATH="$BOARD" python3 -c "
import config
print(config._appruns({'dir': '/tmp/x', 'preferred': {'android': 'RFCT'}}, __import__('pathlib').Path('.')).preferred)
try:
    config._appruns({'dir': '/tmp/x', 'preferred': {'android': 3}}, __import__('pathlib').Path('.'))
    print('accepted')
except config.ConfigError:
    print('refused')
" 2>&1)
[ "$out" = "$(printf "{'android': 'RFCT'}\nrefused")" ] &&
    pass "the preferred device per lane is read from the config, and a non-string is refused" ||
    fail "[appruns.preferred] is not read as a table of strings: $out"

section "the board's own bars move the native window"

# The shell keeps a real title bar, but the page runs up underneath it, so only
# the strip it covers could drag the window and the lower part of the band took
# every press. The page now names a press in a bar to the shell, which starts the
# drag; this pins which presses count, and that both sides use one message name.
if ! command -v node >/dev/null 2>&1; then
    echo "  --  skipped: node is not installed, so the page's JS cannot be driven"
else
    WD_JS=$(mktemp -t board-windowdrag-XXXXXX.js)
    if python3 - "$ROOT" "$WD_JS" <<'EXTRACT'
import pathlib, sys
root, out = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
page = (root / "scripts/board/web/index.html").read_text()
pieces = []
for anchor in ("const WINDOW_DRAG_BARS =", "const WINDOW_DRAG_KEEPS =", "const WINDOW_DRAG_SURFACES ="):
    i = page.index(anchor)
    pieces.append(page[i:page.index("\n", i) + 1])
start = page.index("function startsWindowDrag(")
pieces.append(page[start:page.index("\n}\n", start) + 3])
harness = (root / "scripts/tests/fixtures/board-windowdrag-harness.js").read_text()
out.write_text(harness.split("let fails")[0] + "".join(pieces) + "\nlet fails" + harness.split("let fails", 1)[1])
EXTRACT
    then
        if OUT=$(node "$WD_JS" 2>&1); then
            echo "$OUT" | grep '^  ok' | sed 's/^  ok/  ok /'
            pass "a press in a bar moves the window, and a control in it keeps its click"
        else
            fail "window drag: $(echo "$OUT" | grep -A1 FAIL | head -6 | tr '\n' ' ')"
        fi
    else
        fail "could not extract startsWindowDrag() from the page — has it been renamed?"
    fi
    rm -f "$WD_JS"
fi
page_name=$(sed -n 's/^const WINDOW_DRAG_MESSAGE = "\(.*\)";$/\1/p' "$ROOT/scripts/board/web/index.html")
shell_name=$(sed -n 's/^ *static let windowDragMessage = "\(.*\)"$/\1/p' "$ROOT/scripts/board/shell/BoardShell.swift")
[ -n "$page_name" ] && [ "$page_name" = "$shell_name" ] \
    && pass "the page and the shell name the drag message the same" \
    || fail "the drag message differs between the page ('$page_name') and the shell ('$shell_name')"

section "opening a pull request shows its running converge"

# A main session opened after a converge, to watch it, is the newer one, and
# newest first hid the converge that was actually running behind it.
if ! command -v node >/dev/null 2>&1; then
    echo "  --  skipped: node is not installed, so the page's JS cannot be driven"
else
    OV_JS=$(mktemp -t board-openview-XXXXXX.js)
    if python3 - "$ROOT" "$OV_JS" <<'EXTRACT'
import pathlib, sys
root, out = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
page = (root / "scripts/board/web/index.html").read_text()
start = page.index("async function openPRView(number) {")
fn = page[start:page.index("\n}\n", start) + 3]
out.write_text("""
let PRVIEW = null, PRVIEW_LIVE = [], mounted = null, sessions = [], pulls = {};
const setViewHash = () => {}, renderPRView = () => {}, showNoSession = () => {};
const el = () => ({ hidden: true });
const prByNumber = n => pulls[String(n)];
const mountTerminal = name => { mounted = name; };
const fetch = async () => ({ json: async () => ({ sessions }) });
let fails = 0;
const check = (name, got, want) => {
  if (got === want) console.log("  ok  " + name);
  else { fails++; console.log("  FAIL " + name + " - got " + got + ", want " + want); }
};
""" + fn + """
(async () => {
  sessions = [{ name: "patchly-pr-7-converge", kind: "converge", touched: 1 },
              { name: "patchly-pr-7", kind: "main", touched: 2 }];
  pulls = { "7": { pr_run: { running: true } } };
  await openPRView(7);
  check("a running converge is shown over a newer main session", mounted, "patchly-pr-7-converge");
  pulls = { "7": { pr_run: { running: false, stop: "ready" } } };
  await openPRView(7);
  check("once it has stopped, the newest session is shown again", mounted, "patchly-pr-7");
  pulls = {};
  sessions = [{ name: "patchly-pr-7-review", kind: "review", touched: 3 },
              { name: "patchly-pr-7", kind: "main", touched: 2 }];
  await openPRView(7);
  check("and a review just started still lands first", mounted, "patchly-pr-7-review");
  process.exit(fails ? 1 : 0);
})();
""")
EXTRACT
    then
        if OUT=$(node "$OV_JS" 2>&1); then
            echo "$OUT" | grep '^  ok' | sed 's/^  ok/  ok /'
            pass "opening a pull request lands on what is running in it"
        else
            fail "open view: $(echo "$OUT" | grep FAIL | head -4 | tr '\n' ' ')"
        fi
    else
        fail "could not extract openPRView() from the page"
    fi
    rm -f "$OV_JS"
fi

section "a reload keeps the app runner on the tab it showed"

# The runner came back after a reload, but always on its first lane: the tab was
# never recorded, so a reader on the Mac tab was put back on the iPhone one.
if ! command -v node >/dev/null 2>&1; then
    echo "  --  skipped: node is not installed, so the page's JS cannot be driven"
else
    RH_JS=$(mktemp -t board-runnerhash-XXXXXX.js)
    if python3 - "$ROOT" "$RH_JS" <<'EXTRACT'
import pathlib, sys
root, out = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
page = (root / "scripts/board/web/index.html").read_text()
i = page.index("const RUNNER_HASH =")
hash_line = page[i:page.index("\n", i) + 1]
for name in ("const ASK_SESSION =", "const COORD_SESSION ="):
    i = page.index(name)
    hash_line += page[i:page.index("\n", i) + 1]
start = page.index("function openViewForHash(h) {")
fn = page[start:page.index("\n}\n", start) + 3]
out.write_text("""
let RUNNER_DEV = null, opened = [], hash = null;
const openPRView = n => opened.push("pr " + n);
const openWorkSession = id => opened.push("work " + id);
const openAsk = fresh => opened.push("ask " + fresh);
const openCoordinator = fresh => opened.push("coordinator " + fresh);
const openRunner = () => opened.push("runner " + RUNNER_DEV);
const setViewHash = h => { hash = h; };
let fails = 0;
const check = (name, got, want) => {
  if (got === want) console.log("  ok  " + name);
  else { fails++; console.log("  FAIL " + name + " - got " + got + ", want " + want); }
};
""" + hash_line + fn + """
openViewForHash("runner=mac");
check("a reload on the Mac tab opens the runner on the Mac tab", opened.pop(), "runner mac");
RUNNER_DEV = "ios-device";
openViewForHash("runner");
check("a bare runner hash keeps the lane it has", opened.pop(), "runner ios-device");
openViewForHash("pr=6812");
check("a pull request hash still opens that pull request", opened.pop(), "pr 6812");
openViewForHash("work=patchly-ask");
check("a reload on the ask session asks the board for it, which brings it back if it is gone", opened.pop(), "ask false");
openViewForHash("work=patchly-coordinator");
check("and so does a reload on the coordinator", opened.pop(), "coordinator false");
openViewForHash("work=patchly-work-a26aeb60a56e");
check("a work session's hash still opens that session", opened.pop(), "work patchly-work-a26aeb60a56e");
openViewForHash("runner=mac; alert(1)");
check("a hash that is not a lane name opens nothing", opened.length + "/" + hash, "0/");
process.exit(fails ? 1 : 0);
""")
EXTRACT
    then
        if OUT=$(node "$RH_JS" 2>&1); then
            echo "$OUT" | grep '^  ok' | sed 's/^  ok/  ok /'
            pass "the runner's hash names its tab, and a reload opens that tab"
        else
            fail "runner hash: $(echo "$OUT" | grep FAIL | head -4 | tr '\n' ' ')"
        fi
    else
        fail "could not extract openViewForHash() from the page"
    fi
    rm -f "$RH_JS"
fi
PAGE_JS="$ROOT/scripts/board/web/index.html"
[ "$(grep -c 'setViewHash(`runner=${RUNNER_DEV}`);' "$PAGE_JS")" = 2 ] \
    && pass "opening the runner and switching its tab both record the tab" \
    || fail "the runner does not record its tab on open and on every switch"

section "the board app may reach the phones on the local network"

# Without the usage string macOS refuses the app Local Network access silently,
# and everything it starts with it: an adb server the device list starts can
# then reach no phone, so every phone reads as gone.
grep -q '<key>NSLocalNetworkUsageDescription</key>' "$ROOT/scripts/board/shell/build.sh" \
    && pass "the board app asks macOS for Local Network access, so the adb server it starts can reach a phone" \
    || fail "the board app no longer asks for Local Network access"

section "the runner warns when the phone it would run on is not there"

# Android can be fixed from the runner by pairing again, so its warning offers
# that; the iPhone has no such step and is only reported.
if ! command -v node >/dev/null 2>&1; then
    echo "  --  skipped: node is not installed, so the page's JS cannot be driven"
else
    DW_JS=$(mktemp -t board-devicewarn-XXXXXX.js)
    if python3 - "$ROOT" "$DW_JS" <<'EXTRACT'
import pathlib, sys
root, out = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
page = (root / "scripts/board/web/index.html").read_text()
i = page.index("const LAST_DEVICE_KEY =")
fn = page[i:page.index("\n", i) + 1]
for name in ("function lastDevices(", "function rememberDevice(", "function phoneKey(",
             "function findDevice(", "function deviceWarning("):
    start = page.index(name)
    fn += page[start:page.index("\n}\n", start) + 3] + "\n"
harness = r"""
const esc = s => String(s);
const store = {};
const localStorage = { getItem: k => store[k] ?? null, setItem: (k, v) => { store[k] = v; } };
const XIAOMI = "adb-10fc422d89ca-ajqUCh._adb-tls-connect._tcp";
const SAMSUNG = "adb-RFCT40LLLGB-Ls5dpb._adb-tls-connect._tcp";
let DEVICES = {
  "ios-device": [{ id: "phone", label: "iPhone (None)", available: true }],
  android: [{ id: "avd-Pixel_9", label: "Pixel_9 · emulator" }, { id: XIAOMI, label: "Mi A3" }, { id: SAMSUNG, label: "SM-A336E" }],
};
let RUN_DEVICE = { android: XIAOMI };
let fails = 0;
const eq = (want, got, what) => {
  if (want === got) console.log("  ok  " + what);
  else { console.log("FAIL " + what + ": want " + JSON.stringify(want) + ", got " + JSON.stringify(got)); fails++; }
};
const says = (lane, text) => deviceWarning(lane).includes(text);
eq("", deviceWarning("ios-device"), "an available iPhone says nothing");
DEVICES["ios-device"][0].available = false;
eq(true, says("ios-device", "iPhone (None) is not available"), "an iPhone that is away is reported");
eq(false, says("ios-device", "Pair phone"), "with no pairing offered, since the iPhone has none");
delete DEVICES["ios-device"][0].available;
eq("", deviceWarning("ios-device"), "and one devicectl could not ask about is not called away");
rememberDevice("android", XIAOMI);
eq("", deviceWarning("android"), "a remembered phone that is attached says nothing");
DEVICES.android = DEVICES.android.filter(d => d.id !== XIAOMI);
RUN_DEVICE.android = SAMSUNG;
eq(true, says("android", "Mi A3 is not connected"), "a remembered phone that is gone is named, by the label it was remembered with");
eq(true, says("android", "Pair phone") && says("android", "Until then a run goes to SM-A336E"),
   "with pairing offered, and where a run goes meanwhile");
DEVICES.android.push({ id: "adb-10fc422d89ca-NEWsfx._adb-tls-connect._tcp", label: "Mi A3" });
eq("", deviceWarning("android"), "the same phone back under a new pairing suffix counts as back");
rememberDevice("android", "avd-Pixel_9");
DEVICES.android = [{ id: "avd-Pixel_9", label: "Pixel_9 · emulator" }];
eq("", deviceWarning("android"), "a lane last run on an emulator never nags about phones");
for (const k of Object.keys(store)) delete store[k];
eq(true, says("android", "No phone is connected"), "and with nothing remembered and no phone attached, pairing one is offered");
process.exit(fails ? 1 : 0);
"""
out.write_text(fn + harness)
EXTRACT
    then
        if OUT=$(node "$DW_JS" 2>&1); then
            echo "$OUT" | grep '^  ok' | sed 's/^  ok/  ok /'
            pass "the runner says when its phone is away, and offers pairing only for Android"
        else
            fail "device warning: $(echo "$OUT" | grep FAIL | head -6 | tr '\n' ' ')"
        fi
    else
        fail "could not extract the device warning from the page"
    fi
    rm -f "$DW_JS"
fi
[ "$(grep -c 'fetchDevices(true)' "$PAGE_JS")" = 2 ] \
    && pass "the runner re-reads its devices when it opens and while it stays open" \
    || fail "the runner no longer re-reads its devices while open"

section "a pin lands the moment it is pressed, and stays"

# The pins come with the workflow refresh, which a busy board spaces out, so a
# pin waited seconds to show and a second press re-sent the old value. And a
# refresh that left before the press carries the old set, which must not flip
# the card back.
if ! command -v node >/dev/null 2>&1; then
    echo "  --  skipped: node is not installed, so the page's JS cannot be driven"
else
    PN_JS=$(mktemp -t board-pins-XXXXXX.js)
    if python3 - "$ROOT" "$PN_JS" <<'EXTRACT'
import pathlib, sys
root, out = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
page = (root / "scripts/board/web/index.html").read_text()
a = page.index("const PIN_PENDING = new Map();")
b = page.index("\n}\n", page.index("function withPendingPins(")) + 3
start = page.index("async function pinPR(")
fn = page[a:b] + page[start:page.index("\n}\n", start) + 3]
out.write_text(r"""
let PINS = new Set(), drawn = 0, refreshed = 0, answer = { ok: true, status: 200 };
const TOKEN = "t";
const renderMergeQueue = () => { drawn++; };
const renderPRView = () => {};
const refreshWorkflow = () => { refreshed++; };
const toast = () => {};
let fetch = async () => ({ ok: answer.ok, status: answer.status, json: async () => ({ ok: answer.ok }) });
""" + fn + r"""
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
  PINS = withPendingPins([]);
  eq(true, PINS.has("7034"), "a refresh carrying the set from before the press does not unpin it");
  PINS = withPendingPins(["7034"]);
  PINS = withPendingPins([]);
  eq(false, PINS.has("7034"), "once the board has agreed, its answer is the truth again");
  answer = { ok: false, status: 500 };
  await pinPR(6999);
  eq(false, PINS.has("6999"), "a pin the board refused is taken back off the card");
  process.exit(fails ? 1 : 0);
})();
""")
EXTRACT
    then
        if OUT=$(node "$PN_JS" 2>&1); then
            echo "$OUT" | grep '^  ok' | sed 's/^  ok/  ok /'
            pass "pinning is drawn at once, held against a stale refresh, and undone when refused"
        else
            fail "pins: $(echo "$OUT" | grep FAIL | head -6 | tr '\n' ' ')"
        fi
    else
        fail "could not extract the pin code from the page"
    fi
    rm -f "$PN_JS"
fi
grep -q '<div class="n"><button' "$PAGE_JS" \
    && pass "a pinned card shows one pin, the lit button, not a mark beside it as well" \
    || fail "a pinned card draws its pin twice again"

section "a card's number is easy to read and to copy"

# Every copy button goes through the board's `pbcopy`, which says whether the
# copy landed: the web view refuses some clipboard writes outright, and the old
# browser route then reported a copy that never happened.
grep -q 'return `<span class="prnum">#${number}</span><button class="copybtn" data-copy="#${number}"`' "$PAGE_JS" &&
    [ "$(grep -c '${prNumber(pr.number)}' "$PAGE_JS")" = 2 ] &&
    grep -q '    copySelection(copy.getAttribute("data-copy"));' "$PAGE_JS" &&
    ! grep -q 'navigator.clipboard.writeText' "$PAGE_JS" \
    && pass "both kinds of card show their number with a copy button, and every copy goes through the board" \
    || fail "a card's number lost its copy button, or a copy goes around the board again"

section "the runner pairs an Android phone by QR code"

# Pairing only means anything for a phone on wireless adb, so the button lives on
# the Android tab alone, and closing the dialog stops the server's wait for it.
grep -q 'el("runnerpair").hidden = run.platform !== "android";' "$PAGE_JS" &&
    grep -q 'else if (kind === "pairclose") closePairing();' "$PAGE_JS" &&
    grep -q 'body: JSON.stringify({ action: "cancel", id }),' "$PAGE_JS" \
    && pass "Pair phone shows on the Android tab only, and closing the dialog cancels the wait" \
    || fail "the Pair phone button or its dialog lost its wiring"
section "a request the web view never settles cannot freeze the board"

# The workflow poll refuses to start while one is out, so a fetch WebKit left
# pending across a suspended window held every card in its column until a reload.
[ "$(grep -c 'await fetchWithin("/api/' "$PAGE_JS")" = 2 ] &&
    ! grep -q 'await fetch("/api/workflow"' "$PAGE_JS" &&
    ! grep -q 'await fetch("/api/state"' "$PAGE_JS" \
    && pass "both polls give up on a request after a bound, so the next one goes out" \
    || fail "a poll can still wait forever on a request the web view never settles"

section "a pull-request body renders as text, never as markup"

if ! command -v node >/dev/null 2>&1; then
    echo "  --  skipped: node is not installed, so the page's JS cannot be driven"
else
    MD_JS=$(mktemp -t board-prmarkdown-XXXXXX.js)
    if python3 - "$ROOT" "$MD_JS" <<'EXTRACT'
import pathlib, sys
root, out = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
page = (root / "scripts/board/web/index.html").read_text()
def cut(first, last):
    start = page.index(first)
    return page[start:page.index("\n}\n", page.index(last, start)) + 3]
harness = (root / "scripts/tests/fixtures/board-prmarkdown-harness.js").read_text()
helpers = cut("const esc = ", "function safeHref(url) {")
out.write_text(helpers + "\n" + cut("function prMarkdown(src) {", "function prMarkdown(src) {")
               + "\n" + harness)
EXTRACT
    then
        if OUT=$(node "$MD_JS" 2>&1); then
            echo "$OUT" | grep '^  ok' | sed 's/^  ok/  ok /'
            pass "every construct renders, and nothing in a body becomes markup"
        else
            fail "pr markdown: $(echo "$OUT" | grep -A1 FAIL | head -6 | tr '\n' ' ')"
        fi
    else
        fail "could not extract prMarkdown() from the page — has it been renamed?"
    fi
    rm -f "$MD_JS"
fi

section "the wheel is only taken from the reader for a backend that wants it"

if ! command -v node >/dev/null 2>&1; then
    echo "  --  skipped: node is not installed, so the page's JS cannot be driven"
else
    IM_JS=$(mktemp -t board-inputmodes-XXXXXX.js)
    if python3 - "$ROOT" "$IM_JS" <<'EXTRACT'
import pathlib, sys
root, out = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
page = (root / "scripts/board/web/index.html").read_text()
start = page.index("function assertInputModes() {")
end = page.index("\n}\n", start) + 3
harness = (root / "scripts/tests/fixtures/board-inputmodes-harness.js").read_text()
out.write_text(harness + "\n" + page[start:end])
EXTRACT
    then
        if OUT=$(node "$IM_JS" 2>&1); then
            echo "$OUT" | grep '^  ok' | sed 's/^  ok/  ok /'
            pass "an unannounced backend asserts nothing, and only tmux gets the mouse modes"
        else
            fail "input modes: $(echo "$OUT" | grep -A1 FAIL | head -6 | tr '\n' ' ')"
        fi
    else
        fail "could not extract assertInputModes() from the page — has it been renamed?"
    fi
    rm -f "$IM_JS"
fi

section "a run that died is judged stale like one that stopped"

# A dead run has no `stop` by definition, and staleness used to be computed only
# for a stopped one — so a converge abandoned days and several commits ago
# stayed "fresh" for ever and went on announcing "died mid-run — worktree state
# unknown" over the top of the review that had happened since. Observed on
# #3064, whose artifact was four days old.
OUT=$(PYTHONPATH="$ROOT/scripts/board" python3 - "$ROOT" <<'PROBE'
import json, pathlib, sys, tempfile
sys.path.insert(0, str(pathlib.Path(sys.argv[1]) / "scripts" / "board"))
from providers import prruns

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

section "every pull request lands in exactly one column"

if ! command -v node >/dev/null 2>&1; then
    echo "  --  skipped: node is not installed, so the page's JS cannot be driven"
else
    PT_JS=$(mktemp -t board-partition-XXXXXX.js)
    if python3 - "$ROOT" "$PT_JS" <<'EXTRACT'
import pathlib, sys
root, out = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
page = (root / "scripts/board/web/index.html").read_text()
start = page.index("function partitionPulls(pulls, inFlow, stackedTest) {")
end = page.index("\n}\n", start) + 3
harness = (root / "scripts/tests/fixtures/board-partition-harness.js").read_text()
out.write_text(harness + "\n" + page[start:end])
EXTRACT
    then
        if OUT=$(node "$PT_JS" 2>&1); then
            echo "$OUT" | grep '^  ok' | sed 's/^  ok/  ok /'
            pass "stacked lands only in progress, and nothing is drawn twice"
        else
            fail "partition: $(echo "$OUT" | grep -A1 FAIL | head -8 | tr '\n' ' ')"
        fi
    else
        fail "could not extract partitionPulls() from the page — has it been renamed?"
    fi
    rm -f "$PT_JS"
fi

section "a stacked pull request is never offered as ready"

if ! command -v node >/dev/null 2>&1; then
    echo "  --  skipped: node is not installed, so the page's JS cannot be driven"
else
    SK_JS=$(mktemp -t board-stacked-XXXXXX.js)
    if python3 - "$ROOT" "$SK_JS" <<'EXTRACT'
import pathlib, sys
root, out = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
page = (root / "scripts/board/web/index.html").read_text()
start = page.index("function isStacked(p) {")
end = page.index("\n}\n", start) + 3
harness = (root / "scripts/tests/fixtures/board-stacked-harness.js").read_text()
out.write_text(harness + "\n" + page[start:end])
EXTRACT
    then
        if OUT=$(node "$SK_JS" 2>&1); then
            echo "$OUT" | grep '^  ok' | sed 's/^  ok/  ok /'
            pass "the page and the server agree on what stacked means"
        else
            fail "stacked: $(echo "$OUT" | grep -A1 FAIL | head -6 | tr '\n' ' ')"
        fi
    else
        fail "could not extract isStacked() from the page — has it been renamed?"
    fi
    rm -f "$SK_JS"
fi

section "a card knows when its session is waiting on a person"

# Silence is not the signal and must not become one: a Claude prints nothing at
# all while it waits on a build or a subagent, which is why the pool's own idle
# floor is 900 seconds. The screen is read instead — a running turn draws a
# spinner above its input box and lists its tasks under the status row, and a
# finished one does neither.
#
# The clock is how long it has been classified as waiting, so that *looking* at
# a session leaves it alone. Attaching repaints the pane, and a repaint is
# output, so any clock driven by activity stamps or by the screen's bytes would
# restart the moment somebody opens the card.
OUT=$(PYTHONPATH="$ROOT/scripts/board" python3 - "$ROOT" <<'PROBE'
import pathlib, sys
sys.path.insert(0, str(pathlib.Path(sys.argv[1]) / "scripts" / "board"))
import attention

IDLE = """  Some output from the last turn.
────────────────────────────────
❯
────────────────────────────────
  Model: Opus 5 | Ctx Used: 9.0% | ⎇ dev
  ⏵⏵ bypass permissions on (shift+tab to cycle) · ← 3 agents
"""
# The same pane with a turn running: the caret is still drawn — messages can be
# queued into it — and the task list underneath is the only difference.
WORKING = IDLE + """  ⏺ main
  ◯ architect  You are a Systems Architect...
"""
# A turn thinking or running a command in the foreground lists nothing under
# the status row. Its spinner, straight above the box, is what says so.
FOREGROUND = """  ⏺ Bash(git rebase origin/dev && cargo check -p patchly-ffi)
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
# The turn's summary stays on screen once it ends, and the transcript above it
# is full of ellipses and brackets, so neither reads as a turn still running.
FINISHED = """  ⏺ Bash(sleep 4)
    ⎿  Running… (4s)
✻ Worked for 8m 40s

────────────────────────────────
❯
────────────────────────────────
  Model: Opus 5 | Ctx Used: 9.0% | ⎇ dev
  ⏵⏵ bypass permissions on (shift+tab to cycle)
"""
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
if not attention.waiting_for_a_human(MENU):
    raise SystemExit("a menu awaiting a choice is the most urgent waiting state there is")
if attention.waiting_for_a_human(""):
    raise SystemExit("an empty pane claims nothing")
if attention.waiting_for_a_human("just a shell prompt\n$ "):
    raise SystemExit("a pane that is not a Claude at rest must claim nothing")
# The working screen has to carry a caret, or the case above proves nothing:
# the whole point is that the caret cannot be the discriminator.
if "\u276f" not in WORKING:
    raise SystemExit("the working screen carries no caret, so it tests nothing")

w = attention.Watch(idle_seconds=60.0)
w.observe("s", IDLE, 1000.0)
if w.waiting_since("s", 1030.0) is not None:
    raise SystemExit("30s is not long enough to raise the marker")
if w.waiting_since("s", 1061.0) != 1000.0:
    raise SystemExit("past the threshold it reports when the wait began")

# Opening the card must not reset it. The repaint redraws the same waiting
# screen, so the classification is unmoved and the clock runs on.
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

# And a session that is gone is dropped rather than accumulating for ever.
w.observe("s", IDLE, 1600.0)
w.forget(set())
if w.waiting_since("s", 9999.0) is not None:
    raise SystemExit("a dead session was still remembered")
print("ok")
PROBE
)
if [ "$OUT" = "ok" ]; then
    pass "waiting is read from the screen, and looking at a session does not reset its clock"
else
    fail "attention: $OUT"
fi

section "the page's own JavaScript parses"

# The cheapest check there is, and it was missing. A syntax error anywhere in
# the page is not a broken feature, it is a **blank board**: the browser abandons
# the whole script block, so nothing renders at all and the failure looks like
# the server being down rather than like the one edit that caused it. Turning an
# arrow function's expression body into a block and forgetting to close it did
# exactly that, and every other suite here passed while the board was dead.
if ! command -v node >/dev/null 2>&1; then
    echo "  --  skipped: node is not installed, so the page's JS cannot be parsed"
else
    # A directory with a fixed name inside it, not `mktemp -t …js`: macOS puts
    # its random suffix on the *end*, so the file would not be named `.js` at
    # all and `node --check` refuses it by extension — a guard that fails
    # identically whether or not the page is broken.
    PAGE_JS="$(mktemp -d -t board-page)/page.js"
    python3 - "$ROOT" "$PAGE_JS" <<'EXTRACT'
import pathlib, re, sys
root, out = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
page = (root / "scripts/board/web/index.html").read_text()
# Every script block, concatenated the way the browser sees them.
blocks = re.findall(r"<script[^>]*>(.*?)</script>", page, re.S)
if not blocks:
    raise SystemExit("no <script> blocks found — has the page been restructured?")
out.write_text("\n".join(blocks))
EXTRACT
    if ERR=$(node --check "$PAGE_JS" 2>&1); then
        pass "every script block in the page parses"
    else
        fail "the page's JavaScript does not parse, so the board renders nothing: $(echo "$ERR" | head -3 | tr '\n' ' ')"
    fi
    rm -f "$PAGE_JS"
fi

section "a /pr run reaches the card of the pull request it opened"

# The largest single source of a card disagreeing with its session: a `/pr` run
# started from the todo list is keyed by a todo id, because no pull request
# existed when it began, and nothing re-keys it when the run opens one. So the
# card looked for `patchly-pr-<n>-*`, found nothing, and reported no session at
# all while `patchly-work-<id>` sat beside it doing the work.
# stderr folded in, because the probe reports a failure by raising and the
# message goes to stderr — without this every failure in this section reads as
# an empty one, which is the least useful thing a test can say.
OUT=$(PYTHONPATH="$ROOT/scripts/board" python3 - "$ROOT" 2>&1 <<'PROBE'
import pathlib, sys, tempfile
sys.path.insert(0, str(pathlib.Path(sys.argv[1]) / "scripts" / "board"))
import labels, workflow

labels.LABELS_DIR = pathlib.Path(tempfile.mkdtemp())
(labels.LABELS_DIR / "conv-1").write_text(
    "activity=pr\npr=#3790\ntopic=board card status\nbranch=fix/board-card-status\n"
)
if labels.pull_requests("conv-1") != ["3790"]:
    raise SystemExit("the pr field a /pr run writes must be readable back")

# The field is empty for most of a run, which is not a pull request to guess at.
(labels.LABELS_DIR / "conv-2").write_text("activity=pr\npr=\ntopic=x\nbranch=y\n")
if labels.pull_requests("conv-2"):
    raise SystemExit("an unset pr field must name nothing, never the topic or branch")
if labels.pull_requests("nothing-here"):
    raise SystemExit("a missing label must read as nothing said")
# Another tool's bookkeeping: a path that escapes the directory is never read.
if labels.pull_requests("../../etc/passwd"):
    raise SystemExit("a label id must not reach outside the labels directory")

# And the run's own timestamp reaches the page, because the artifact is stamped
# at phase boundaries only — a phase is a claim about when it was written.
workflow.WORKFLOW_DIR = pathlib.Path(tempfile.mkdtemp())
pulls = [{"number": 7, "head_sha": "abc", "pr_run": {"phase": "implementing", "at": 1234.5}}]
snap = workflow.snapshot(pulls, {}, {}, set(), {"7": "running"})
if snap["7"].get("work_session") != "running":
    raise SystemExit("a work session resolved to a pull request must reach that card")
if snap["7"]["converge"].get("at") != 1234.5:
    raise SystemExit("the run's stamp time must survive into the page's payload")

# And the resolution the page folds a work card on. Only a positive answer is
# ever published: the fold removes a card from the work panel, so every way the
# link can fail has to leave the card standing rather than take the session off
# the board entirely.
import server, sessions

by_pr = {"7": {"number": 7}}
work = sessions.Session(name="patchly-work-a1b2c3d4e5f6", pr="a1b2c3d4e5f6",
                        kind=sessions.WORK_KIND, touched=0.0)
attribute = server.BoardHandler._attributed_pr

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

# The branch is the fallback for the call that gets dropped: a run labels its
# branch when the worktree is made and its pull request only once `gh pr create`
# returns, so a run that never makes the second call leaves a session and a pull
# request naming the same branch with nothing joining them.
branchy = {"7": {"number": 7, "branch": "fix/a-thing"}}
(labels.LABELS_DIR / "conv-work").write_text("activity=pr\nbranch=fix/a-thing\ntopic=t\n")
if attribute(work, branchy) != "7":
    raise SystemExit("a run naming the branch of exactly one open pull request must fold into it")

# Exact, never near. A branch that merely looks like another is a different
# branch, and folding on a prefix would attach a card to somebody else's work.
(labels.LABELS_DIR / "conv-work").write_text("activity=pr\nbranch=fix/a-thing-2\ntopic=t\n")
if attribute(work, branchy) is not None:
    raise SystemExit("a branch that only resembles another must fold nothing")

# Two candidates make it a choice, and choosing is the guessing this refuses.
two = {"7": {"number": 7, "branch": "fix/a-thing"}, "8": {"number": 8, "branch": "fix/a-thing"}}
(labels.LABELS_DIR / "conv-work").write_text("activity=pr\nbranch=fix/a-thing\ntopic=t\n")
if attribute(work, two) is not None:
    raise SystemExit("two pull requests on one branch must fold nothing rather than pick one")

# The number still wins where both are present: it is what the run said about
# itself, and the branch is only ever standing in for a missing answer.
(labels.LABELS_DIR / "conv-work").write_text("activity=pr\npr=#8\nbranch=fix/a-thing\ntopic=t\n")
if attribute(work, two) != "8":
    raise SystemExit("an explicit pull request label must win over the branch fallback")

# A session with neither is attributed to nothing, whatever else it carries.
(labels.LABELS_DIR / "conv-work").write_text("activity=pr\ntopic=fix/a-thing\n")
if attribute(work, branchy) is not None:
    raise SystemExit("a topic that happens to read like a branch must fold nothing")
print("ok")
PROBE
)
if [ "$OUT" = "ok" ]; then
    pass "a labelled /pr run is attributed to its pull request, stamp time and all"
else
    fail "work-session attribution: $OUT"
fi

section "the workflow strip names the run it is describing"

# The artifact behind this covers a whole `/pr` run — plan, implement, converge,
# publish — so naming any of them "converge" points the reader at a session that
# was never started, and a run carrying no verdict has no staleness to report at
# all. Both had already been got right for a died run and wrong one line below.
section "the poll costs the machine once, not once per request"
# The page's 2s poll makes two requests, and both need the snapshot: `/api/state`
# serves it and `/api/workflow` reads the pull requests out of it. Assembling it
# judges every worktree in the fleet, so building it twice per poll was half of
# what the board spent on a loaded machine. Three things have to hold together:
# the second build inside one poll is free, a caller's own edits to what it was
# handed never reach the next caller, and expiring a panel still forces the
# rebuild an action needs for its result to show.
if OUT=$(PYTHONPATH="$BOARD" python3 - "$ROOT" <<'PY' 2>&1
import pathlib, sys, time
import config, state
from snapshot import Board, SNAPSHOT_MEMO_SECONDS

cfg = config.load(pathlib.Path(sys.argv[1]) / ".board.toml")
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
board.close()
if bad:
    sys.exit("; ".join(bad))
print("ok")
PY
    ) && [ "$(echo "$OUT" | tail -1)" = "ok" ]; then
    pass "a snapshot is assembled once per poll and never shared mutably"
else
    fail "snapshot memo: $(echo "$OUT" | grep -v '^ok$' | head -3 | tr '\n' ' ')"
fi

section "one poll reads a session's output once, not once per question"
# A poll asks every session how long it has been quiet and what is on its
# screen, and on zmx both are answered by dumping the scrollback through a
# subprocess. Two dumps per session per poll, over a fleet of sixty, was the
# single biggest thing the board spent. Inside a batch the dump is shared;
# outside one nothing is remembered, because a reader opening a session must
# never be shown output from a second ago.
if OUT=$(PYTHONPATH="$BOARD" python3 - <<'PY' 2>&1
import sys

import backends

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

section "a poll whose only news is its own freshness repaints nothing"
# The page rebuilt its whole deck twice a second to draw identical pixels. The
# ETag covers each panel's freshness stamp on purpose, and the lane pool re-reads
# every second, so the ETag never matched once in 90 measured polls while the two
# payloads either side of a poll differed in ten leaves out of 482KB — every one
# of them a stamp. `content_version` is the second answer the page needs to tell
# "nothing you draw has moved" from "nothing at all has moved".
if OUT=$(PYTHONPATH="$BOARD" python3 - <<'PY' 2>&1
import copy, hashlib, json, sys

from server import content_version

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

section "the costly reads all happen off the request thread"
# Four git calls, one of them walking every local branch in the repository. At
# load 150 over 123 worktrees and 408 branches that was 400-700ms, paid by
# whichever poll happened to land when the TTL ran out. Every other panel this
# expensive was moved off the poll long ago; this one was missed.
if OUT=$(PYTHONPATH="$BOARD" python3 - "$ROOT" <<'PY' 2>&1
import pathlib, sys, time
import config, state
from snapshot import Board

cfg = config.load(pathlib.Path(sys.argv[1]) / ".board.toml")
state.adopt(state.default_dir(cfg.name))
board = Board(cfg)

slow = {"calls": 0}
def read():
    slow["calls"] += 1
    time.sleep(0.6)
    return {"worktrees": [{"path": "/w", "branch": "b", "head": "h", "detached": False}]}
board.worktrees.read = read

bad = []
started = time.monotonic()
board.snapshot()
took = time.monotonic() - started
if took > 0.4:
    bad.append(f"a cold snapshot took {took:.2f}s, so something costly is still on the thread")
# The direct proof, rather than the clock: the read is still running when the
# snapshot that started it has already been handed back.
entry = board.cache.peek("worktrees")
if entry is not None and entry.value is not None:
    bad.append("the snapshot waited for the worktree read before answering")

# It really did go and read, and the answer lands for a later poll.
deadline = time.monotonic() + 5
while time.monotonic() < deadline and not (board.cache.peek("worktrees") or {}) :
    time.sleep(0.05)
entry = board.cache.peek("worktrees")
if entry is None or entry.value is None:
    bad.append("the background read never landed")
if slow["calls"] == 0:
    bad.append("the worktree read was never made at all")

# Nothing to ask about is not an answer worth keeping for a minute: cached, it
# would outlive the empty merge queue that caused it.
board.cache._entries.pop("worktrees.clean", None)
if board._cleanliness([], blocking=False) != {}:
    bad.append("an empty fleet reported cleanliness for something")
if board.cache.peek("worktrees.clean") is not None:
    bad.append("an empty cleanliness scan was cached, and would outlive its cause")

board.close()
if bad:
    sys.exit("; ".join(bad))
print("ok")
PY
    ) && [ "$(echo "$OUT" | tail -1)" = "ok" ]; then
    pass "the worktree fleet is read off the poll, and an empty scan is not banked"
else
    fail "worktree panel: $(echo "$OUT" | grep -v '^ok$' | head -3 | tr '\n' ' ')"
fi

section "creating a session makes it visible on the next poll"
# The live-session list is cached for ten seconds, so a handler that changes what
# is running and does not drop it leaves the board answering out of the list it
# read before the button was pressed. Every handler that creates, ends or restores
# a session has to drop it; `_session`, the one pressed most, did not.
if OUT=$(PYTHONPATH="$BOARD" python3 - "$ROOT" <<'PY' 2>&1
import ast, pathlib, sys

src = (pathlib.Path(sys.argv[1]) / "scripts/board/server.py").read_text("utf-8")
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
    echo "  --  skipped: node is not installed, so the page's JS cannot be driven"
else
    ST_JS=$(mktemp -t board-stamps-XXXXXX.js)
    if python3 - "$ROOT" "$ST_JS" <<'EXTRACT'
import pathlib, re, sys
root, out = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
page = (root / "scripts/board/web/index.html").read_text()
parts = []
for fn in ("function panelChip(", "function panelsByName(", "function repaintNeeded(",
           "function cannotLandReason("):
    start = page.index(fn)
    parts.append(page[start:page.index("\n}\n", start) + 3])
harness = (root / "scripts/tests/fixtures/board-stamps-harness.js").read_text()
floor = re.search(r"^const RENDER_FLOOR_MS = .*$", page, re.M).group(0)
out.write_text(floor + "\n" + "\n".join(parts) + "\n" + harness)
EXTRACT
    then
        if OUT=$(node "$ST_JS" 2>&1); then
            echo "$OUT" | grep '^  ok' | sed 's/^  ok/  ok /'
            pass "a chip names its panel, and every panel is reachable by that name"
        else
            fail "freshness chips: $(echo "$OUT" | grep -A2 FAIL | head -6 | tr '\n' ' ')"
        fi
    else
        fail "could not extract panelChip() from the page — has it been renamed?"
    fi
    rm -f "$ST_JS"
fi

echo "== work cards answer the same search the columns do =="
if ! command -v node >/dev/null 2>&1; then
    echo "  --  skipped: node is not installed, so the page's JS cannot be driven"
else
    TS_JS=$(mktemp -t board-todosearch-XXXXXX.js)
    if python3 - "$ROOT" "$TS_JS" <<'EXTRACT'
import pathlib, sys
root, out = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
page = (root / "scripts/board/web/index.html").read_text()
# `todoScores` scores through the same `fieldScore` a pull request title uses,
# and names cards through `cardName`, so both come along rather than being
# stubbed into agreeing with whatever the checks expect.
parts = []
for fn in ("function subsequenceSpan(", "function fieldScore(", "function cardName(",
           "function todoScores("):
    start = page.index(fn)
    parts.append(page[start:page.index("\n}\n", start) + 3])
harness = (root / "scripts/tests/fixtures/board-todosearch-harness.js").read_text()
out.write_text("\n".join(parts) + "\n" + harness)
EXTRACT
    then
        if OUT=$(node "$TS_JS" 2>&1); then
            echo "$OUT" | grep '^  ok' | sed 's/^  ok/  ok /'
            pass "a query narrows the work panel, ranked, and never by card id"
        else
            fail "work-card search: $(echo "$OUT" | grep -A2 FAIL | head -6 | tr '\n' ' ')"
        fi
    else
        fail "could not extract todoScores() from the page — has it been renamed?"
    fi
    rm -f "$TS_JS"
fi

if ! command -v node >/dev/null 2>&1; then
    echo "  --  skipped: node is not installed, so the page's JS cannot be driven"
else
    WF_JS=$(mktemp -t board-wfdisplay-XXXXXX.js)
    if python3 - "$ROOT" "$WF_JS" <<'EXTRACT'
import pathlib, sys
root, out = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
page = (root / "scripts/board/web/index.html").read_text()
# From the stamp-age helper rather than from `wfDisplay` itself, so the age the
# strip reports is driven here too rather than stubbed into always agreeing.
page.index("function wfDisplay(number) {")
start = page.index("const WF_STAMP_FLOOR_SECONDS")
end = page.index("\n}\n", page.index("function wfDisplay(number) {")) + 3
harness = (root / "scripts/tests/fixtures/board-wfdisplay-harness.js").read_text()
# Page first. The harness runs its checks as it is read, and the extracted block
# opens with a `const` — appended after them, every check reading it died in the
# temporal dead zone instead of reporting anything.
out.write_text(page[start:end] + "\n" + harness)
EXTRACT
    then
        if OUT=$(node "$WF_JS" 2>&1); then
            echo "$OUT" | grep '^  ok' | sed 's/^  ok/  ok /'
            pass "every workflow strip names its own stage, and stays quiet with no verdict"
        else
            fail "workflow strip: $(echo "$OUT" | grep -A2 FAIL | head -6 | tr '\n' ' ')"
        fi
    else
        fail "could not extract wfDisplay() from the page — has it been renamed?"
    fi
    rm -f "$WF_JS"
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
git -C "$HREPO" commit -q --allow-empty -m "trunk"
git -C "$HREPO" update-ref refs/remotes/origin/dev HEAD
git -C "$HREPO" checkout -q -b feat
git -C "$HREPO" commit -q --allow-empty -m "first"
git -C "$HREPO" commit -q --allow-empty -m "second"
H_PUSHED=$(git -C "$HREPO" rev-parse HEAD)
git -C "$HREPO" commit -q --allow-empty -m "third, not pushed"
H_LOCAL=$(git -C "$HREPO" rev-parse HEAD)
if OUT=$(PYTHONPATH="$BOARD" python3 - "$HREPO" "$H_LOCAL" "$H_PUSHED" <<'PY' 2>&1
import sys
from snapshot import branch_history

repo, local, pushed = sys.argv[1:4]
bad = []
pull = {"base": "dev", "local_head": {"sha": local}, "remote_head": {"sha": pushed}}
got = branch_history(repo, pull)
subjects = [c["subject"] for c in got or []]
if subjects != ["third, not pushed", "second", "first"]:
    bad.append(f"listed {subjects}, wanted the branch's own three, newest first, without the trunk")
flags = [c["unpushed"] for c in got or []]
if flags != [True, False, False]:
    bad.append(f"unpushed flags were {flags}")
# No worktree: the remote head alone, and nothing can be unpushed.
remote_only = branch_history(repo, {"base": "dev", "remote_head": {"sha": pushed}})
if [c["unpushed"] for c in remote_only or []] != [False, False]:
    bad.append("a remote-only pull request did not list its two pushed commits")
# A head this machine never fetched is unreadable, not an empty branch.
if branch_history(repo, {"base": "dev", "remote_head": {"sha": "f" * 40}}) is not None:
    bad.append("an unknown head read as an empty history")
if bad:
    sys.exit("; ".join(bad))
print("ok")
PY
    ) && [ "$(echo "$OUT" | tail -1)" = "ok" ]; then
    pass "a pull request's history lists its own commits, flags the unpushed one, and says when it cannot read"
else
    fail "branch history: $(echo "$OUT" | grep -v '^ok$' | head -3 | tr '\n' ' ')"
fi

section "a work card folds into the pull request it opened, and comes back"

# The fold removes a card from the work panel, so every one of its preconditions
# is a way to lose a running session off the board entirely. The rule is that
# nothing goes on the absence of evidence: a positive attribution *and* a card
# actually drawn where somebody can see it, or the work card stays exactly where
# it is. Driven through the page's own functions rather than described here.
if ! command -v node >/dev/null 2>&1; then
    echo "  --  skipped: node is not installed, so the page's JS cannot be driven"
else
    FOLD_JS=$(mktemp -t board-fold-XXXXXX.js)
    if python3 - "$ROOT" "$FOLD_JS" <<'EXTRACT'
import pathlib, sys
root, out = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
page = (root / "scripts/board/web/index.html").read_text()


def span(first: str, last: str) -> str:
    """The page from one anchor to the end of the declaration the other opens."""
    start = page.index(first)
    end = page.index("\n}\n", page.index(last, start)) + 3 if last.startswith("function ") \
        else page.index(last, start) + len(last)
    return page[start:end]


# The globals the fold is decided from, the work panel that spends them, and the
# row the pull request's card draws — taken from the page so a rename here fails
# the suite instead of testing a copy that no longer exists.
blocks = [
    span("let WFLOW = {};", "let FOLD_HOSTS = new Set();"),
    # The search scorers, because the work panel narrows to the same query the
    # columns do and so calls into them. Contiguous in the page, from the
    # subsequence matcher through the work-card scorer.
    span("function subsequenceSpan(hay, term) {", "function todoScores(query) {"),
    span("function pinnedFirst(rows) {", "function renderWork() {"),
    span("function foldedState(t) {", "function foldedRows(number) {"),
]
harness = (root / "scripts/tests/fixtures/board-fold-harness.js").read_text()
# Page first: the harness runs its checks as it is read, and the extracted
# blocks open with `let` declarations every one of those checks reads.
out.write_text("\n".join(blocks) + "\n" + harness)
EXTRACT
    then
        if OUT=$(node "$FOLD_JS" 2>&1); then
            echo "$OUT" | grep '^  ok' | sed 's/^  ok/  ok /'
            pass "a work card folds only into a card that is really there, and returns otherwise"
        else
            fail "work-card fold: $(echo "$OUT" | grep -A2 FAIL | head -6 | tr '\n' ' ')"
        fi
    else
        fail "could not extract the fold functions from the page — have they been renamed?"
    fi
    rm -f "$FOLD_JS"
fi

section "the page takes every colour from the palette"

# A colour pinned in a rule rather than taken from a variable is one that cannot
# follow the theme, and the direction it fails in is silent: the saved-review
# text was a fixed light grey, perfectly legible over a dark card and all but
# invisible over a light one, so that panel simply could not be read in day.
# Both `:root` blocks are where colour is allowed to be a literal; everywhere
# else in the stylesheet it has to be a `var()`.
PAGE="$ROOT/scripts/board/web/index.html"
STRAY=$(awk '
    /^<style>/ { in_style = 1; next }
    /^<\/style>/ { in_style = 0 }
    !in_style { next }
    # The palette blocks themselves, which is the one place a hex belongs.
    /^:root/ { in_root = 1 }
    in_root && /^}/ { in_root = 0; next }
    in_root { next }
    # `#fff` on a solid status fill is a deliberate literal, and named as such
    # rather than silently tolerated by the pattern.
    /color: #fff; }$/ { next }
    /#[0-9a-fA-F]{3,8}\b/ { print NR ": " $0 }
' "$PAGE")

if [ -z "$STRAY" ]; then
    pass "no rule outside the palette blocks pins a colour of its own"
else
    fail "colours pinned outside the palette: $(echo "$STRAY" | head -4 | tr '\n' ' ')"
fi

# ---------------------------------------------------------------------------
section "the Claude accounts in the header, and switching between them"
# ---------------------------------------------------------------------------
# A stand-in for the account tool: status comes from a file, and every switch
# and refresh it is asked for is logged, so a refused request can be proven to
# have run nothing.
ACCT="$WORK/accounts"
mkdir -p "$ACCT"
cat >"$ACCT/tool" <<'EOF'
#!/bin/bash
dir="$(dirname "$0")"
case "$1" in
    status) cat "$dir/status.json" ;;
    use) echo "use $2" >>"$dir/log"; echo "switched to $2 (x@example.com), running sessions follow within 30 s" ;;
    refresh) echo "refresh" >>"$dir/log"; sleep 1 ;;
    *) exit 2 ;;
esac
EOF
chmod +x "$ACCT/tool"
cat >"$ACCT/status.json" <<'EOF'
{"active": "one", "accounts": [
  {"name": "one", "logged_in": true, "active": true, "email": "a@example.com", "plan": "Max 20x",
   "limits": {"updated_at": 1789000000, "seven_day": {"used_percentage": 60, "resets_at": 1789747200}}},
  {"name": "two", "logged_in": true, "active": false, "email": "b@example.com", "plan": "Max 20x", "limits": null},
  {"name": "four", "logged_in": false, "active": false, "email": "", "plan": "", "limits": null}]}
EOF
: >"$ACCT/log"

cat >"$WORK/accounts.toml" <<EOF
name = "board-accounts"
repo_root = "$REPO"

[accounts]
command = "$ACCT/tool"
EOF
if dump "$WORK/accounts.toml" "$WORK/accounts.json"; then
    check "$WORK/accounts.json" \
        "d['panels']['accounts']['present'] and d['panels']['accounts']['data']['active'] == 'one'" \
        "a configured account tool puts the active account in the snapshot"
    check "$WORK/accounts.json" \
        "[a['name'] for a in d['panels']['accounts']['data']['accounts']] == ['one', 'two', 'four']" \
        "every account the tool lists is carried, logged in or not"
fi
if dump "$WORK/repo.toml" "$WORK/no-accounts.json"; then
    check "$WORK/no-accounts.json" "d['panels']['accounts']['present'] is False" \
        "a board with no [accounts] reports the panel absent, so the header draws no chip"
fi

# Only a name the tool itself just listed, with a login, reaches `use`. The
# page is not trusted with the name, and a refused switch must run nothing.
OUT=$(PYTHONPATH="$BOARD" python3 -c "
import pathlib, time, account_moves, actions, backends, sessions, state
from config import AccountsConfig
from providers.accounts import AccountsProvider
# A throwaway state directory and a fake session list, so a switch here never
# reads or records the sessions running on the machine the test is run on.
state.adopt(pathlib.Path('$ACCT/state'))
class Engine:
    def live(self):
        return [sessions.Session(name=n, pr='1', kind='main', touched=0.0)
                for n in ('patchly-pr-1', 'patchly-pr-2')]
backends.current = lambda: Engine()
p = AccountsProvider(AccountsConfig(command=pathlib.Path('$ACCT/tool')))
print('use', actions.account_action(p, {'op': 'use', 'name': 'two'}).message)
print('owed', account_moves.pending()['sessions'])
for bad in ('nobody', 'four', 'two; rm -rf /', ''):
    try:
        actions.account_action(p, {'op': 'use', 'name': bad})
        print('refused no', bad)
    except actions.ActionError as exc:
        print('refused', exc.status)
print('first', actions.account_action(p, {'op': 'refresh'}).message)
print('second', actions.account_action(p, {'op': 'refresh'}).message)
print('running', p.read()['refreshing'])
for _ in range(50):
    if not p.refreshing():
        break
    time.sleep(0.1)
print('done', p.read()['refreshing'])
try:
    actions.account_action(p, {'op': 'delete'})
    print('op no')
except actions.ActionError:
    print('op refused')
" 2>&1)
# The tool's own line promised running sessions would follow within 30 s, and
# they kept their login for hours. The board says what it will actually do.
[ "$(echo "$OUT" | sed -n 1p)" = "use switched to two. New sessions start on it now, and the 2 running sessions move over one by one as each finishes what it is doing" ] \
    && pass "a switch says running sessions move over as each finishes, not that they already have" \
    || fail "use: $OUT"
[ "$(echo "$OUT" | sed -n 2p)" = "owed ['patchly-pr-1', 'patchly-pr-2']" ] \
    && pass "and every session running at the moment of the switch is owed a move" || fail "owed: $OUT"
[ "$(echo "$OUT" | sed -n 3,6p | tr '\n' ' ')" = "refused 400 refused 409 refused 400 refused 400 " ] \
    && pass "an unknown, logged-out, hostile or empty name is refused" || fail "refusals: $OUT"
[ "$(cat "$ACCT/log" | head -n 1)" = "use two" ] && [ "$(grep -c '^use' "$ACCT/log")" = "1" ] \
    && pass "and a refused switch never reaches the tool" || fail "tool log: $(cat "$ACCT/log")"
[ "$(echo "$OUT" | sed -n 7,8p | tr '\n' '|')" = "first checking every account's limits|second a limits check is already running|" ] \
    && pass "a refresh starts once, and a second press while it runs starts nothing" || fail "refresh: $OUT"
[ "$(echo "$OUT" | sed -n 9,10p | tr '\n' ' ')" = "running True done False " ] \
    && pass "the panel reports a refresh as running until it exits" || fail "refreshing: $OUT"
[ "$(echo "$OUT" | sed -n 11p)" = "op refused" ] \
    && pass "an unknown account action is refused" || fail "op: $OUT"

echo 'not json' >"$ACCT/status.json"
OUT=$(PYTHONPATH="$BOARD" python3 -c "
import pathlib, actions
from config import AccountsConfig
from providers.accounts import AccountsProvider
p = AccountsProvider(AccountsConfig(command=pathlib.Path('$ACCT/tool')))
try:
    actions.account_action(p, {'op': 'use', 'name': 'two'})
    print('garbage no')
except actions.ActionError as exc:
    print('garbage', exc.status)
" 2>&1)
[ "$OUT" = "garbage 409" ] && [ "$(grep -c '^use' "$ACCT/log")" = "1" ] \
    && pass "a tool that answers garbage refuses every switch rather than guessing" \
    || fail "garbage status: $OUT"

OUT=$(PYTHONPATH="$BOARD" python3 -c "
from providers.accounts import NAME
print([bool(NAME.match(n)) for n in ('first.last+x@dash.org', 'two', '../x', 'a/b', 'A@b.org', '')])
" 2>&1)
[ "$OUT" = "[True, True, False, False, False, False]" ] \
    && pass "the board takes an email as an account name and still refuses a path" \
    || fail "account name rule: $OUT"

# The click that opens the account panel also redraws the box the chip lives in,
# which detaches the node that was clicked. A detached node reports no ancestor,
# so a dismiss-on-outside-click handler reading `closest(".accts")` in the bubble
# phase calls that very click an outside one and closes the panel again in the
# same gesture: the chip looks dead, and nothing reaches the console. Reading it
# in the capture phase, before any redraw, is what keeps it open.
if PAGE="$PAGE" python3 -c "$DISMISS_PY"; then
    pass "the click that opens the account panel cannot close it again"
else
    fail "the accounts dismiss-on-outside-click handler is missing or not registered with capture"
fi

if ! command -v node >/dev/null 2>&1; then
    echo "  --  skipped: node is not installed, so the page's JS cannot be driven"
else
    AM_JS=$(mktemp -t board-accountmove-XXXXXX.js)
    if python3 - "$ROOT" "$AM_JS" <<'EXTRACT'
import pathlib, sys
root, out = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
page = (root / "scripts/board/web/index.html").read_text()
start = page.index("function accountMoveText(")
fn = page[start:page.index("\n}\n", start) + 3]
harness = (root / "scripts/tests/fixtures/board-accountmove-harness.js").read_text()
out.write_text(fn + "\n" + harness)
EXTRACT
    then
        if OUT=$(node "$AM_JS" 2>&1); then
            echo "$OUT" | grep '^  ok' | sed 's/^  ok/  ok /'
            pass "a session settled as done is never counted as still moving"
        else
            fail "account move: $(echo "$OUT" | grep -A2 FAIL | head -6 | tr '\n' ' ')"
        fi
    else
        fail "could not extract accountMoveText() from the page — has it been renamed?"
    fi
    rm -f "$AM_JS"
fi

if ! command -v node >/dev/null 2>&1; then
    echo "  --  skipped: node is not installed, so the page's JS cannot be driven"
else
    AP_JS=$(mktemp -t board-accountplan-XXXXXX.js)
    if python3 - "$ROOT" "$AP_JS" <<'EXTRACT'
import pathlib, sys
root, out = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
page = (root / "scripts/board/web/index.html").read_text()
code = ""
for name in ("const ACCOUNT_STALE =", "const ACCOUNT_MONTHS =", "const ACCOUNT_PAID_TYPES ="):
    start = page.index(name)
    code += page[start:page.index(";\n", start) + 2]
for name in ("function accountWindow(", "function accountRenewal(", "function accountView("):
    start = page.index(name)
    code += page[start:page.index("\n}\n", start) + 3] + "\n"
harness = (root / "scripts/tests/fixtures/board-accountplan-harness.js").read_text()
out.write_text(code + "\n" + harness)
EXTRACT
    then
        if OUT=$(node "$AP_JS" 2>&1); then
            echo "$OUT" | grep '^  ok' | sed 's/^  ok/  ok /'
            pass "an account says when it renews, when its plan has ended, and when its login has died"
        else
            fail "account plan: $(echo "$OUT" | grep -A2 -E 'FAIL|Error' | head -6 | tr '\n' ' ')"
        fi
    else
        fail "could not extract the account plan helpers from the page — have they been renamed?"
    fi
    rm -f "$AP_JS"
fi

# ---------------------------------------------------------------------------
section "a breakage claimed on dev"
# ---------------------------------------------------------------------------
OUT=$(PYTHONPATH="$BOARD" python3 -c '
import time
import devred
claims = [
    {"id": "ios-a", "half": "ios", "status": "confirmed", "owner_alive": True, "created_at": 1,
     "confirmed_at": time.time(), "fix_pr": 77, "issue": 6455,
     "targets": [{"kind": "test", "target": "PatchlyTests/A/testA"}]},
    {"id": "ghost", "half": "android", "status": "suspected", "owner_alive": False, "created_at": 1,
     "targets": [{"kind": "compile", "target": "compile"}]},
]
items = {i.key: i for i in devred.items(time.time(), claims)}
assert set(items) == {"dev-red-ios-a", "dev-red-ghost"}, sorted(items)
a = items["dev-red-ios-a"]
assert a.severity == "stuck" and a.rank == 0, a
assert a.title == "dev is red: ios: PatchlyTests/A/testA", a.title
assert "Fix PR #77" in a.why and "alive" in a.why, a.why
g = items["dev-red-ghost"].why
assert items["dev-red-ghost"].title == "dev may be red: android does not compile", items["dev-red-ghost"].title
assert "free for the next session" in g, g
late = devred.items(time.time() + 49 * 3600, claims)
assert any("overdue" in i.title for i in late), [i.title for i in late]
assert devred.items(time.time(), []) == []
print("ok")' 2>&1)
if [ "$OUT" = ok ]; then
    pass "open claims become the top item, and no claims shows nothing"
else
    fail "dev-red items: $OUT"
fi

# == the ask session ==
echo
echo "== the ask session is one conversation, kept, briefed and never reaped =="

# A stand-in engine, because what matters is what the board asks of it: which
# directory, which command, and whether it resumes or replaces.
OUT=$(HOME="$STATE_HOME/ask-user" PYTHONPATH="$BOARD" python3 -c "
import pathlib, state, actions, backends, sessions, todos, workflow
state.adopt(pathlib.Path('$STATE_HOME/ask'))
def transcript(cid):
    path = actions._conversation_path(home, cid)
    path.parent.mkdir(parents=True, exist_ok=True); path.write_text('{}\\n')
home = pathlib.Path('$STATE_HOME/ask-home'); home.mkdir(parents=True, exist_ok=True)
todos._CHECKOUTS[str(home)] = home
class Engine:
    def __init__(self): self.calls, self.up = [], set()
    def available(self): return True
    def ensure(self, pr, cwd, command, kind):
        name = sessions.session_name(pr, kind); started = name not in self.up
        self.up.add(name); self.calls.append(('ensure', cwd, command)); return name, started
    def restart(self, pr, cwd, command, kind):
        name = sessions.session_name(pr, kind); self.up.add(name)
        self.calls.append(('restart', cwd, command)); return name
e = Engine()
first = actions.start_ask(home, engine=e)
cid = workflow.claude_id(sessions.ASK_ID, sessions.ASK_KIND)
print('first', first.command[0], first.message, e.calls[-1][1] == home)
cmd = e.calls[-1][2]
print('briefed', f'--append-system-prompt-file {actions.ASK_BRIEF}' in cmd, cid in cmd)
transcript(cid)
e.up.clear()
again = actions.start_ask(home, engine=e)
cmd = e.calls[-1][2]
print('again', again.message, workflow.claude_id(sessions.ASK_ID, sessions.ASK_KIND) == cid,
      f'--resume {cid}' in cmd, '--append-system-prompt-file' in cmd)
print('open', actions.start_ask(home, engine=e).message)
fresh = actions.start_ask(home, fresh=True, engine=e)
now = workflow.claude_id(sessions.ASK_ID, sessions.ASK_KIND)
print('fresh', e.calls[-1][0], now != cid, cid in workflow.superseded_ids(sessions.ASK_ID, sessions.ASK_KIND))
transcript(now)
fresh_cmd = e.calls[-1][2]
moved = actions.move_command(sessions.Session('patchly-ask', 'ask', 'ask', 1.0), home, home, None)
print('moved', f'--resume {now}' in moved[0], '--append-system-prompt-file' in moved[0])
class Pool(backends.PoolPolicy):
    def __init__(self):
        self.killed = []
        self.held = [sessions.Session('patchly-ask', 'ask', 'ask', 1.0),
                     sessions.Session('patchly-pr-7', '7', 'main', 1.0)]
    def live(self): return self.held
    def kill(self, name): self.killed.append(name)
pool = Pool(); pool.reap(open_prs=set(), ttl=1.0, now=10_000.0)
print('reaped', pool.killed)
print('named', '--name patchly-ask' in fresh_cmd, '--name patchly-ask' in moved[0],
      '--name' not in actions._claude_command('7', 'main', home, fresh=True)[0])
z = backends.ZmxBackend()
print('fits', all(z._check_typed_length(actions._claude_command(
    sessions.FIXED[k][0], k, home, fresh=True, model='opus', brief=actions._brief(k))[0]) is None
    for k in sessions.FIXED))
lead = '0b7e2a51-6c1d-4f3e-9a80-2d5c7e1f4b39'
workflow.set_claude_id(sessions.DEV_RED_ID, sessions.DEV_RED_KIND, lead)
transcript(lead)
led = actions.move_command(sessions.Session(sessions.DEV_RED_NAME, sessions.DEV_RED_ID,
                                            sessions.DEV_RED_KIND, 1.0), home, home, None)
print('devred', ' PATCHLY_DEV_RED=1 ' in led[0], f'--resume {lead}' in led[0],
      'PATCHLY_DEV_RED' not in moved[0])
" 2>&1)
[ "$(echo "$OUT" | sed -n 1p)" = "first patchly-ask ask session started True" ] \
    && pass "Ask starts its session in the main checkout" || fail "ask start: $OUT"
echo "$OUT" | grep -qx "named True True True" \
    && pass "Ask starts and moves under the name its replies are addressed to, a pull request's session under none" \
    || fail "ask name: $OUT"
echo "$OUT" | grep -qx "devred True True True" \
    && pass "an account switch relaunches the dev-red lead still marked as dev-red work, and no other session" \
    || fail "dev-red relaunch: $OUT"
echo "$OUT" | grep -qx "fits True" \
    && pass "every board-kept session's launch line fits in what a terminal keeps of a typed line" \
    || fail "launch line length: $OUT"
[ "$(echo "$OUT" | sed -n 2p)" = "briefed True True" ] \
    && pass "briefed from its file, on a conversation id the board remembers" || fail "ask brief: $OUT"
[ "$(echo "$OUT" | sed -n 3p)" = "again ask session started True True True" ] \
    && pass "brought back after it stopped, it resumes the same conversation, still briefed" || fail "ask again: $OUT"
[ "$(echo "$OUT" | sed -n 4p)" = "open ask session open" ] \
    && pass "and pressing it while it runs only opens it" || fail "ask open: $OUT"
[ "$(echo "$OUT" | sed -n 5p)" = "fresh restart True True" ] \
    && pass "a fresh chat replaces it, and the old conversation stays recorded" || fail "ask fresh: $OUT"
[ "$(echo "$OUT" | sed -n 6p)" = "moved True True" ] \
    && pass "a move to another account resumes it and keeps the brief" || fail "ask move: $OUT"
[ "$(echo "$OUT" | sed -n 7p)" = "reaped ['patchly-pr-7']" ] \
    && pass "and no closed-PR or idle reap ever takes it" || fail "ask reap: $OUT"

# zmx types the launch line into a shell, and the terminal cuts a line past
# 1024 bytes, so a brief inlined into it left an unclosed quote and no Claude.
# Measured as the line is typed, for a home of an ordinary length on a model.
OUT=$(HOME=/Users/someone PYTHONPATH="$BOARD" python3 -c "
import pathlib, shlex, state, actions, backends, settings
state.adopt(pathlib.Path('$STATE_HOME/askline'))
settings.set_model('opus')
cmd, _ = actions._claude_command('ask', 'ask', pathlib.Path('/Users/someone/GIT/patchly'), True,
                                 brief=actions._brief('ask'))
print(len(shlex.join(backends.ZmxBackend._argv(cmd)).encode()) < 1024)
" 2>&1)
[ "$OUT" = True ] && pass "and its launch line fits what a terminal will take" || fail "ask line too long: $OUT"

OUT=$(PYTHONPATH="$BOARD" python3 -c "
import pathlib, re, sessions
page = pathlib.Path('$ROOT/scripts/board/web/index.html').read_text()
print(re.search(r'const ASK_SESSION = \"([^\"]+)\"', page).group(1) == sessions.ASK_NAME)
" 2>&1)
[ "$OUT" = True ] && pass "the page names the ask session the board does" || fail "ask name on page: $OUT"

echo
if [ "$FAILURES" -eq 0 ]; then
    echo "board-test: all checks passed"
    exit 0
fi
echo "board-test: $FAILURES check(s) failed" >&2
exit 1
