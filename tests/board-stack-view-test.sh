#!/usr/bin/env bash
# Tests the stack the board draws for a pull request (`stackAround` in
# scripts/board/web/index.html).
#
# The chain is built from `base` and `branch` alone — what GitHub says each pull
# targets and carries — so the cases that matter are the ones where those do not
# describe a tidy line: a chain whose bottom is a branch rather than the trunk, a
# pull with two children rather than one, and a `base` loop, which would
# otherwise be walked forever while the reader waits for a panel that never
# opens.
#
# The function is lifted out of the page and run for real rather than grepped
# for, because what is worth asserting here is the shape it returns.
#
# Run standalone:
#
#   bash scripts/tests/board-stack-view-test.sh
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
HTML="$ROOT/scripts/board/web/index.html"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

command -v node >/dev/null || { echo "FAIL: node is needed to run the page's own function" >&2; exit 1; }

# From the function's opening line to the first `}` in the first column, which is
# how every top-level function in that file ends.
awk '/^function stackAround\(pull\) \{/,/^\}/' "$HTML" > "$WORK/fn.js"
[[ -s "$WORK/fn.js" ]] || { echo "FAIL: stackAround was not found in $HTML" >&2; exit 1; }

cat "$WORK/fn.js" > "$WORK/test.js"
cat >> "$WORK/test.js" <<'JS'

let STATE = null;
const failures = [];

// The tree as [number, [children…]], plus the root's base and how deep the pull
// being viewed sits — which is the whole of what the panel draws.
function check(name, pulls, current, expected) {
  STATE = { pulls, project: { trunk: "dev" } };
  globalThis.STATE = STATE;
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

// The same chain draws the same tree wherever it is viewed from — only the
// depth of the pull being looked at moves.
const chain = [p(1, "a", "dev"), p(2, "b", "a"), p(3, "c", "b")];
const chainTree = [1, [[2, [[3, []]]]]];
check("a chain is drawn whole from the middle", chain, 2,
  { foot: "dev", tree: chainTree, depth: 1 });
check("a chain is drawn whole from the bottom", chain, 1,
  { foot: "dev", tree: chainTree, depth: 0 });
check("a chain is drawn whole from the top", chain, 3,
  { foot: "dev", tree: chainTree, depth: 2 });

// The case a view rooted at the pull itself gets wrong: a sibling based on the
// same branch is invisible from there, and it is exactly what decides merge
// order.
check("a sibling on the same base is shown, not hidden",
  [p(1, "a", "dev"), p(2, "b", "a"), p(3, "c", "a")],
  2, { foot: "dev", tree: [1, [[2, []], [3, []]]], depth: 1 });

check("a branching stack keeps each branch's own depth",
  [p(1, "a", "dev"), p(2, "b", "a"), p(3, "c", "b"), p(4, "d", "a")],
  3, { foot: "dev", tree: [1, [[2, [[3, []]]], [4, []]]], depth: 2 });

// A pull alone on the trunk is its own whole stack.
check("an unstacked pull stands alone", [p(1, "a", "dev")], 1,
  { foot: "dev", tree: [1, []], depth: 0 });

// The bottom's base is a branch nobody in the read carries — a parent that has
// merged, or a chain cut from something long gone. It is still the bottom, and
// the panel names that base rather than claiming the trunk.
check("a stack whose base is not the trunk still terminates",
  [p(1, "a", "gone"), p(2, "b", "a")],
  2, { foot: "gone", tree: [1, [[2, []]]], depth: 1 });

// `base` pointing round a loop must not be walked forever.
check("a cycle in the bases does not hang",
  [p(1, "a", "b"), p(2, "b", "a")],
  1, { foot: "a", tree: [2, [[1, []]]], depth: 1 });

// A pull with no branch cannot be placed and must not join somebody else's
// stack by matching an empty base against an empty branch.
check("a pull with no branch is left out",
  [p(1, "a", "dev"), { number: 2, branch: "", base: "", title: "t2" }],
  1, { foot: "dev", tree: [1, []], depth: 0 });

if (failures.length) {
  for (const line of failures) console.error(`FAIL: ${line}`);
  process.exit(1);
}
console.log("OK: the stack is walked in both directions");
JS

node "$WORK/test.js"
