#!/usr/bin/env bash
# `pullman stamp` (stamp.py): the run record it writes, read back the way the board reads it.
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

T="$PULLMAN_TEST_HOME/stamp"
mkdir -p "$T"

pullman() { python3 "$BOARD" "$@"; }

# Prints one field of a JSON file, as Python's repr.
field() {
    python3 -c 'import json, sys; print(repr(json.load(open(sys.argv[1])).get(sys.argv[2])))' "$1" "$2"
}

# Prints the board's view of <worktree>'s run record for <branch>, one `key=value` per line.
board_view() {
    PYTHONPATH="$BOARD" python3 -c '
import sys
from pullman.providers import prruns
from pullman.providers.worktrees import tree_hash
view = prruns.load(sys.argv[1], sys.argv[2], tree_hash(sys.argv[1]))
for key in ("stage", "phase", "budget", "gate_kind", "stop", "verdict", "running", "stale", "blockers", "areas"):
    print(f"{key}={view[key] if view else None}")' "$1" "$2"
}

MAIN="$T/main"
mkdir -p "$MAIN"
git -C "$MAIN" init -q
printf 'one\n' >"$MAIN/a.txt"
git -C "$MAIN" add -A
git -C "$MAIN" commit -qm one
WT="$T/wt"
git -C "$MAIN" worktree add -q -b feat/x "$WT"
RECORD="$WT/.pr-runs/feat__x.json"

section "usage"

out=$(pullman stamp --root "$T/missing" --phase review 2>&1)
[ $? = 2 ] && printf '%s' "$out" | contains "no such worktree" && pass "a missing worktree exits 2" ||
    fail "missing worktree: $out"
out=$(pullman stamp --root "$WT" 2>&1)
[ $? = 2 ] && printf '%s' "$out" | contains -- "--phase is required" && pass "no --phase exits 2" ||
    fail "no --phase: $out"
out=$(pullman stamp --root "$WT" --phase gate --gate-kind cloud 2>&1)
[ $? = 2 ] && pass "a gate kind other than ci or local exits 2" || fail "--gate-kind cloud: $out"
[ ! -e "$RECORD" ] && pass "and none of them writes a record" || fail "a refused stamp wrote $RECORD"

section "the first stamp"

pullman stamp --root "$WT" --phase review --budget 5 --gate-kind ci --pid $$ --scope "correctness x2" --areas correctness,tests
rc=$?
[ "$rc" = 0 ] && [ -f "$RECORD" ] && pass "it writes .pr-runs/<branch with / as __>.json" ||
    fail "exit $rc, record: $(ls -la "$WT/.pr-runs" 2>&1)"
[ "$(field "$RECORD" schema)" = 1 ] && [ "$(field "$RECORD" branch)" = "'feat/x'" ] &&
    pass "with schema 1 and the real branch" || fail "record: $(cat "$RECORD")"
[ "$(field "$RECORD" stage)" = "'converge'" ] && pass "the stage comes from the phase" ||
    fail "stage: $(field "$RECORD" stage)"
want=$(PYTHONPATH="$BOARD" python3 -c 'import sys; from pullman.providers.worktrees import tree_hash; print(tree_hash(sys.argv[1]))' "$WT")
[ "$(field "$RECORD" tree_hash)" = "'$want'" ] && pass "the tree hash is the worktree's" ||
    fail "tree_hash: $(field "$RECORD" tree_hash), want $want"
[ "$(field "$RECORD" head_sha)" = "'$(git -C "$WT" rev-parse HEAD)'" ] && pass "and so is the head" ||
    fail "head_sha: $(field "$RECORD" head_sha)"
[ "$(field "$RECORD" started_at)" = "$(field "$RECORD" updated_at)" ] &&
    [ "$(field "$RECORD" finished_at)" = None ] && pass "it starts now and is not finished" ||
    fail "times: $(cat "$RECORD")"
[ -z "$(git -C "$WT" status --porcelain)" ] && pass "the record leaves the worktree clean" ||
    fail "status: $(git -C "$WT" status --porcelain)"
[ "$(grep -cx '.pr-runs/' "$MAIN/.git/info/exclude")" = 1 ] &&
    pass "through the shared info/exclude" || fail "exclude: $(cat "$MAIN/.git/info/exclude")"
view=$(board_view "$WT" feat/x)
printf '%s' "$view" | contains -Fx "running=True" && printf '%s' "$view" | contains -Fx "budget=5" &&
    printf '%s' "$view" | contains -Fx "areas=['correctness', 'tests']" && printf '%s' "$view" | contains -Fx "gate_kind=ci" &&
    pass "the board reads it as a live run with its budget, areas and CI gate" || fail "board view: $view"

section "later stamps"

started=$(field "$RECORD" started_at)
sleep 1
pullman stamp --root "$WT" --phase fix --cycle 2 --pid $$
[ "$(field "$RECORD" budget)" = 5 ] && [ "$(field "$RECORD" gate_kind)" = "'ci'" ] &&
    pass "a stamp without --budget or --gate-kind keeps the recorded ones" ||
    fail "budget: $(field "$RECORD" budget), gate_kind: $(field "$RECORD" gate_kind)"
[ "$(field "$RECORD" started_at)" = "$started" ] && [ "$(field "$RECORD" updated_at)" != "$started" ] &&
    pass "it keeps the start time and moves the update time" || fail "times: $(cat "$RECORD")"
[ "$(grep -cx '.pr-runs/' "$MAIN/.git/info/exclude")" = 1 ] && pass "and adds no second exclude line" ||
    fail "exclude: $(cat "$MAIN/.git/info/exclude")"

out=$(pullman stamp --root "$WT" --phase implementing --pid $$ 2>&1)
[ $? = 0 ] && printf '%s' "$out" | contains "already records a converge" &&
    [ "$(field "$RECORD" phase)" = "'fix'" ] &&
    pass "a late stamp from before review leaves a converge's record alone" ||
    fail "early stamp: $out, phase $(field "$RECORD" phase)"

section "the closing stamp merges the workflow result"

cat >"$T/result.json" <<'EOF'
{
  "verdict": {
    "verdict": "READY",
    "summary": "Clean.",
    "blockers": ["pkg/x.py:12 drops the error", "README.md the example is wrong",
                 "Nothing names a file here", {"title": "a titled one", "file": "y.py", "line": "7"}]
  },
  "classification": {"areas": [{"key": "correctness", "include": true},
                               {"key": "tests", "include": false, "why": "no tests touched"}]},
  "needsInput": [{"title": "Keep the flag?"}],
  "cycles": 3,
  "gate": {"passed": true, "summary": "green", "trunkRedClaims": ["claim-1", 4]}
}
EOF
pullman stamp --root "$WT" --phase "done" --stop ready --pid $$ --result "$T/result.json"
[ "$(field "$RECORD" verdict)" = "'READY'" ] && [ "$(field "$RECORD" cycle)" = 3 ] &&
    [ "$(field "$RECORD" finished_at)" != None ] && pass "the verdict, cycles and finish time are recorded" ||
    fail "record: $(cat "$RECORD")"
blockers=$(python3 -c 'import json, sys; print([(b["file"], b["line"]) for b in json.load(open(sys.argv[1]))["blockers"]])' "$RECORD")
[ "$blockers" = "[('pkg/x.py', 12), ('README.md', None), (None, None), ('y.py', 7)]" ] &&
    pass "a blocker's leading path and line are read from its prose" || fail "blockers: $blockers"
[ "$(field "$RECORD" classification)" = "{'source': 'classifier', 'reviewed': ['correctness'], 'skipped': [{'key': 'tests', 'why': 'no tests touched'}], 'paired_correctness': False, 'summary': None}" ] &&
    [ "$(field "$RECORD" areas_reviewed)" = "['correctness']" ] &&
    pass "the classifier's areas replace the stamped ones" || fail "classification: $(field "$RECORD" classification)"
[ "$(field "$RECORD" gate)" = "{'passed': True, 'summary': 'green', 'failures': [], 'trunkRedClaims': ['claim-1'], 'devRedClaims': ['claim-1']}" ] &&
    pass "the gate keeps only string claims, under the older name too" || fail "gate: $(field "$RECORD" gate)"
view=$(board_view "$WT" feat/x)
printf '%s' "$view" | contains -Fx "stop=ready" && printf '%s' "$view" | contains -Fx "running=False" &&
    printf '%s' "$view" | contains -Fx "stale=False" && printf '%s' "$view" | contains -Fx "verdict=READY" &&
    pass "the board reads a finished, current run" || fail "board view: $view"
covered=$(git -C "$WT" rev-parse HEAD)
printf '{"verdict": {"verdict": "READY", "head": "%s"}}' "$covered" >"$T/covered.json"
pullman stamp --root "$WT" --phase "done" --stop ready --pid $$ --result "$T/covered.json"
board_view "$WT" feat/x | contains -Fx "stale=False" && pass "so is one whose verdict names the commit it covered" ||
    fail "board view: $(board_view "$WT" feat/x)"
printf 'two\n' >>"$WT/a.txt"
git -C "$WT" commit -qam two
board_view "$WT" feat/x | contains -Fx "stale=True" && pass "and a stale one once the tree moves" ||
    fail "board view after a commit: $(board_view "$WT" feat/x)"
for stop in ready gate-blocked; do
    pullman stamp --root "$WT" --phase "done" --stop "$stop" --pid $$ --result "$T/covered.json"
    board_view "$WT" feat/x | contains -Fx "stale=True" && [ "$(field "$RECORD" head_sha)" = "'$covered'" ] &&
        pass "a commit made between the verdict and a $stop stamp is stale too" || fail "record: $(cat "$RECORD")"
done
pullman stamp --root "$WT" --phase "done" --stop needs-approval --pid $$ --result "$T/covered.json"
board_view "$WT" feat/x | contains -Fx "stale=False" && [ "$(field "$RECORD" verdict)" = None ] &&
    pass "a run that stopped short of ready stays current and drops a READY for an earlier commit" ||
    fail "record: $(cat "$RECORD")"
printf '{"verdict": {"verdict": "READY", "head": "%s"}}' "$(git -C "$WT" rev-parse HEAD)" >"$T/current.json"
pullman stamp --root "$WT" --phase "done" --stop gate-blocked --pid $$ --result "$T/current.json"
[ "$(field "$RECORD" verdict)" = "'READY'" ] && pass "but keeps a READY for the current one" ||
    fail "record: $(cat "$RECORD")"
for stop in needs-input decision-unapplied; do
    pullman stamp --root "$WT" --phase "done" --stop "$stop" --pid $$ --result "$T/current.json"
    [ "$(field "$RECORD" verdict)" = None ] && pass "unless the run stopped with $stop" ||
        fail "record: $(cat "$RECORD")"
done
python3 -c 'import json, sys; print(json.dumps({**json.load(open(sys.argv[1])), "decisionsUnapplied": ["Keep the flag?"]}))' \
    "$T/current.json" >"$T/unapplied.json"
pullman stamp --root "$WT" --phase "done" --stop gate-blocked --pid $$ --result "$T/unapplied.json"
[ "$(field "$RECORD" verdict)" = None ] && pass "or left an answer unapplied" || fail "record: $(cat "$RECORD")"
pullman stamp --root "$WT" --phase "done" --stop ready --pid $$ --result "$T/result.json"
board_view "$WT" feat/x | contains -Fx "stale=False" &&
    [ "$(field "$RECORD" head_sha)" = "'$(git -C "$WT" rev-parse HEAD)'" ] &&
    pass "and a verdict that names no commit keeps the worktree's" || fail "record: $(cat "$RECORD")"

printf 'not json' >"$T/bad.json"
pullman stamp --root "$WT" --phase "done" --stop ready --pid $$ --result "$T/bad.json"
field "$RECORD" result_error | contains "could not read the workflow result" &&
    pass "an unreadable result is noted, and the stamp still lands" || fail "record: $(cat "$RECORD")"

section "a result lasts for the rest of its run"

pullman stamp --root "$WT" --clear
pullman stamp --root "$WT" --phase review --pid $$ --scope "correctness x2" --areas correctness
[ "$(field "$RECORD" gate_kind)" = None ] && board_view "$WT" feat/x | contains -Fx "gate_kind=local" &&
    pass "a run that never names its gate kind reads as a local gate" ||
    fail "gate_kind: $(field "$RECORD" gate_kind), board view: $(board_view "$WT" feat/x)"
printf '{"gateKind": "ci"}' >"$T/result-ci.json"
pullman stamp --root "$WT" --phase review --pid $$ --result "$T/result-ci.json"
[ "$(field "$RECORD" gate_kind)" = "'ci'" ] && pass "a result's gateKind sets it" ||
    fail "gate_kind: $(field "$RECORD" gate_kind)"
pullman stamp --root "$WT" --phase verdict --pid $$ --result "$T/result.json"
pullman stamp --root "$WT" --phase gate --pid $$
[ "$(field "$RECORD" verdict)" = "'READY'" ] && [ "$(field "$RECORD" cycle)" = 3 ] &&
    [ "$(python3 -c 'import json, sys; print(len(json.load(open(sys.argv[1]))["blockers"]))' "$RECORD")" = 4 ] &&
    [ "$(field "$RECORD" needs_input)" = "[{'title': 'Keep the flag?'}]" ] &&
    [ "$(field "$RECORD" review_scope)" = "'correctness x2'" ] &&
    [ "$(field "$RECORD" areas_reviewed)" = "['correctness']" ] &&
    pass "a later stamp without --result keeps the verdict, blockers, questions, cycle and scope" ||
    fail "record after a gate stamp: $(cat "$RECORD")"
pullman stamp --root "$WT" --phase "done" --stop gate-failed --pid $$
view=$(board_view "$WT" feat/x)
printf '%s' "$view" | contains -Fx "stop=gate-failed" && printf '%s' "$view" | contains -Fx "verdict=READY" &&
    pass "and so does the closing stamp, so the board shows the verdict the run reached" ||
    fail "board view: $view"

pullman stamp --root "$WT" --phase review --pid $$
[ "$(field "$RECORD" verdict)" = None ] && [ "$(field "$RECORD" blockers)" = "[]" ] &&
    [ "$(field "$RECORD" cycle)" = None ] &&
    pass "a stamp after a stop starts a new run with nothing carried" || fail "record: $(cat "$RECORD")"

pullman stamp --root "$WT" --phase verdict --pid $$ --result "$T/result.json"
pullman stamp --root "$WT" --phase gate --pid 1
[ "$(field "$RECORD" verdict)" = None ] && [ "$(field "$RECORD" owner_pid)" = 1 ] &&
    pass "so does a stamp from another owner" || fail "record: $(cat "$RECORD")"

pullman stamp --root "$WT" --phase verdict --pid $$ --result "$T/bad.json"
pullman stamp --root "$WT" --phase fix --pid $$ --areas spec
field "$RECORD" result_error | contains "could not read" && pass "a result error lasts for the run too" ||
    fail "record: $(cat "$RECORD")"
printf '{"verdict": {"verdict": "ADDRESS FIRST", "blockers": ["one"]}, "areasReviewed": ["spec", "tests"]}' >"$T/result2.json"
pullman stamp --root "$WT" --phase verdict --pid $$ --result "$T/result.json"
pullman stamp --root "$WT" --phase verdict --pid $$ --result "$T/result2.json"
[ "$(field "$RECORD" verdict)" = "'ADDRESS FIRST'" ] && [ "$(field "$RECORD" classification)" = None ] &&
    [ "$(field "$RECORD" needs_input)" = "[]" ] && [ "$(field "$RECORD" gate)" = None ] &&
    [ "$(field "$RECORD" result_error)" = None ] && [ "$(field "$RECORD" areas_reviewed)" = "['spec', 'tests']" ] &&
    pass "a new result replaces every field the last one set, and clears the error" ||
    fail "record: $(cat "$RECORD")"

section "clear"

mkdir -p "$WT/.converge-runs"
cp "$RECORD" "$WT/.converge-runs/feat__x.json"
pullman stamp --root "$WT" --clear
[ $? = 0 ] && [ ! -e "$RECORD" ] && [ ! -e "$WT/.converge-runs/feat__x.json" ] &&
    pass "--clear removes the record under both directory names" || fail "left: $(ls -a "$WT"/.*-runs)"
[ "$(board_view "$WT" feat/x | head -n 1)" = "stage=None" ] && pass "so the board shows no run" ||
    fail "board view: $(board_view "$WT" feat/x)"

section "a run that began under .converge-runs/"

pullman stamp --root "$WT" --phase review --budget 5 --gate-kind local --pid $$
mv "$RECORD" "$WT/.converge-runs/feat__x.json"
started=$(field "$WT/.converge-runs/feat__x.json" started_at)
sleep 1
pullman stamp --root "$WT" --phase review --cycle 4 --pid $$
[ "$(field "$RECORD" budget)" = 5 ] && [ "$(field "$RECORD" gate_kind)" = "'local'" ] &&
    [ "$(field "$RECORD" started_at)" = "$started" ] &&
    pass "the next stamp carries its budget, gate kind and start into .pr-runs/" ||
    fail "record: $(cat "$RECORD")"
pullman stamp --root "$WT" --clear

section "odd worktrees"

pullman stamp --root "$WT" --phase review --pid $$ --stage custom
[ "$(field "$RECORD" stage)" = "'custom'" ] && pass "--stage overrides the phase's stage" ||
    fail "stage: $(field "$RECORD" stage)"
pullman stamp --root "$WT" --phase sleeping --pid $$
[ "$(field "$RECORD" stage)" = "'unknown'" ] && pass "an unknown phase is recorded with stage unknown" ||
    fail "stage: $(field "$RECORD" stage)"

git -C "$WT" checkout -q --detach
short=$(git -C "$WT" rev-parse --short HEAD)
pullman stamp --root "$WT" --phase review --pid $$
[ -f "$WT/.pr-runs/detached-$short.json" ] && pass "a detached head is recorded as detached-<short sha>" ||
    fail "records: $(ls "$WT/.pr-runs")"

IGNORED="$T/ignored"
mkdir -p "$IGNORED"
git -C "$IGNORED" init -q
printf '.pr-runs/\n' >"$IGNORED/.gitignore"
git -C "$IGNORED" add -A
git -C "$IGNORED" commit -qm ignore
pullman stamp --root "$IGNORED" --phase review --pid $$
! grep -q 'pr-runs' "$IGNORED/.git/info/exclude" 2>/dev/null &&
    pass "a repo that already ignores the records gets no exclude line" ||
    fail "exclude: $(cat "$IGNORED/.git/info/exclude")"

mkdir -p "$T/plain"
out=$(pullman stamp --root "$T/plain" --phase review 2>&1)
[ $? = 0 ] && printf '%s' "$out" | contains "could not hash the tree" && [ ! -e "$T/plain/.pr-runs" ] &&
    pass "a directory outside any repo is warned about, never stamped, and not an error" ||
    fail "plain directory: $out"

section "a run directory that is a symlink"

LINKED="$T/linked"
mkdir -p "$LINKED" "$T/elsewhere"
git -C "$LINKED" init -q -b topic
git -C "$LINKED" commit -q --allow-empty -m one
ln -s "$T/elsewhere" "$LINKED/.pr-runs"
printf 'mine\n' >"$T/elsewhere/topic.json"
for args in "--phase review" "--clear"; do
    # shellcheck disable=SC2086
    out=$(pullman stamp --root "$LINKED" $args --pid $$ 2>&1)
    [ $? = 1 ] && printf '%s' "$out" | contains "is a symlink" && [ "$(cat "$T/elsewhere/topic.json")" = mine ] &&
        pass "stamp $args refuses it and leaves its target alone" || fail "symlinked .pr-runs, $args: $out"
done
rm "$LINKED/.pr-runs"
ln -s "$T/elsewhere" "$LINKED/.converge-runs"
printf '{"budget": 9}\n' >"$T/elsewhere/topic.json"
pullman stamp --root "$LINKED" --phase review --pid $$
[ "$(field "$LINKED/.pr-runs/topic.json" budget)" = None ] && pass "and an old one is not read either" ||
    fail "record: $(cat "$LINKED/.pr-runs/topic.json" 2>&1)"

section "a task session's card hears of it too"

STATE="$T/state"
CARD="$STATE/workflow/stamps/a1b2c3d4e5f6.json"
in_session() {
    env PULLMAN_BOARD=rocket PULLMAN_STATE_DIR="$STATE" ZMX_SESSION="$1" python3 "$BOARD" stamp "${@:2}"
}
out=$(env -u PULLMAN_BOARD -u PULLMAN_STATE_DIR python3 "$BOARD" stamp --phase planning 2>&1)
[ $? = 0 ] && printf '%s' "$out" | contains "nothing was recorded" &&
    pass "without --root, a run outside a board is told nothing was recorded, and goes on" || fail "no board: $out"
in_session rocket-pr-7-converge --phase planning 2>/dev/null
[ ! -e "$STATE" ] && pass "a pull request's session has no task card to tell" || fail "wrote $(ls -R "$STATE")"
in_session rocket-work-a1b2c3d4e5f6 --phase planning --pid $$
[ "$(field "$CARD" phase)" = "'planning'" ] && [ "$(field "$CARD" branch)" = None ] &&
    [ "$(field "$CARD" owner_pid)" = $$ ] && pass "a plan reaches the card before there is a worktree" ||
    fail "card: $(cat "$CARD" 2>&1)"
git -C "$WT" checkout -q feat/x
pullman stamp --root "$WT" --clear
in_session rocket-work-a1b2c3d4e5f6 --root "$WT" --phase implementing --pid $$
[ "$(field "$CARD" branch)" = "'feat/x'" ] && [ "$(field "$CARD" phase)" = "'implementing'" ] &&
    [ "$(field "$RECORD" phase)" = "'implementing'" ] && pass "with a worktree, the card and the run record both hear" ||
    fail "card: $(cat "$CARD" 2>&1), record: $(cat "$RECORD" 2>&1)"
in_session rocket-work-a1b2c3d4e5f6 --clear
[ ! -e "$CARD" ] && [ -f "$RECORD" ] && pass "--clear without --root clears only the card" || fail "card: $(cat "$CARD" 2>&1)"

finish
