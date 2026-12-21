#!/usr/bin/env bash
# Tests the stack the board draws for a pull request (`stackAround` in
# web/js/queue.js), built from each pull's `base` and `branch` alone.
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

WORK="$(mktemp -d)"

have node "the page's own function cannot be run" || finish

cat >"$WORK/test.js" <<'JS'
const failures = [];

// The tree as [number, [children…]], the root's base and the viewed pull's depth.
function check(name, pulls, current, expected, review_pulls = []) {
  STATE = { pulls, review_pulls, project: { trunk: "dev" } };
  const pull = pulls.find(p => p.number === current);
  const got = stackAround(pull);
  const flat = (n) => [n.pull.number, n.children.map(flat)];
  const shape = { foot: got.root.base, tree: flat(got.tree), depth: got.depthOf };
  const a = JSON.stringify(shape);
  const b = JSON.stringify(expected);
  if (a !== b) failures.push(`${name}: expected ${b}, got ${a}`);
  else console.log(`  ok  ${name}`);
}

const p = (number, branch, base) => ({ number, branch, base, title: `t${number}` });

const chain = [p(1, "a", "dev"), p(2, "b", "a"), p(3, "c", "b")];
const chainTree = [1, [[2, [[3, []]]]]];
check("a chain is drawn whole from the middle", chain, 2,
  { foot: "dev", tree: chainTree, depth: 1 });
check("a chain is drawn whole from the bottom", chain, 1,
  { foot: "dev", tree: chainTree, depth: 0 });
check("a chain is drawn whole from the top", chain, 3,
  { foot: "dev", tree: chainTree, depth: 2 });

const fork = [{ ...p(1, "shared", "dev"), fork: true }, p(2, "topic", "shared")];
check("a fork with a local branch name cannot acquire children", fork, 1,
  { foot: "dev", tree: [1, []], depth: 0 });
check("a local base cannot make a fork the parent", fork, 2,
  { foot: "shared", tree: [2, []], depth: 0 });

for (const state of ["CLOSED", "MERGED"]) {
  const cards = [{ ...p(1, "a", "dev"), state }, p(2, "b", "a")];
  check(state + " cannot acquire children", cards, 1, { foot: "dev", tree: [1, []], depth: 0 });
  check(state + " supersedes an open review copy", cards, 2,
    { foot: "a", tree: [2, []], depth: 0 }, [p(1, "a", "dev")]);
  check(state + " cannot be a live parent", cards, 2, { foot: "a", tree: [2, []], depth: 0 });
}

const release = [p(1, "dev", "release"), p(2, "topic", "dev")];
check("landing trunk on a release does not pull in other work", release, 1,
  { foot: "release", tree: [1, []], depth: 0 });
check("a PR landing on trunk has no parent", release, 2,
  { foot: "dev", tree: [2, []], depth: 0 });

// A sibling based on the same branch is drawn too.
check("a sibling on the same base is shown, not hidden",
  [p(1, "a", "dev"), p(2, "b", "a"), p(3, "c", "a")],
  2, { foot: "dev", tree: [1, [[2, []], [3, []]]], depth: 1 });

check("a branching stack keeps each branch's own depth",
  [p(1, "a", "dev"), p(2, "b", "a"), p(3, "c", "b"), p(4, "d", "a")],
  3, { foot: "dev", tree: [1, [[2, [[3, []]]], [4, []]]], depth: 2 });

check("an unstacked pull stands alone", [p(1, "a", "dev")], 1,
  { foot: "dev", tree: [1, []], depth: 0 });

// A bottom based on a branch no pull carries keeps that base, not the trunk.
check("a stack whose base is not the trunk still terminates",
  [p(1, "a", "gone"), p(2, "b", "a")],
  2, { foot: "gone", tree: [1, [[2, []]]], depth: 1 });

// `base` pointing round a loop must not be walked forever.
check("a cycle in the bases does not hang",
  [p(1, "a", "b"), p(2, "b", "a")],
  1, { foot: "a", tree: [2, [[1, []]]], depth: 1 });

// A pull with no branch never joins a stack by matching empty strings.
check("a pull with no branch is left out",
  [p(1, "a", "dev"), { number: 2, branch: "", base: "", title: "t2" }],
  1, { foot: "dev", tree: [1, []], depth: 0 });

if (failures.length) {
  for (const line of failures) console.error(`FAIL: ${line}`);
  process.exit(1);
}
JS

if page_js "$WORK/test.js"; then
    pass "the stack is walked in both directions"
else
    fail "the stack is not walked as drawn"
fi

finish
