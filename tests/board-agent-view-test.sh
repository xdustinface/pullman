#!/usr/bin/env bash
# Guard the agent view: a session drawn from the driver's events. Each event kind
# renders, finished turns and runs of steps fold, requests sit in the bar at the top,
# every key answer and click sends the right contract command, Claude queues where
# Codex steers, and a subagent is one block under the tool call that started it.
# Wired to the board, Settings switches it on, it follows a session's event stream and
# resumes it, and every command is posted to the board.
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

grep -qF '<script src="js/agent.js"></script>' "$PAGE_SRC" ||
  fail "index.html does not load the agent view's script"

have node "the agent view cannot be rendered" || finish

OUT=$(page_js "$FIXTURES/board-agent-view-harness.js" --search '?fixture=1' 2>&1)
printf '%s\n' "$OUT" | grep -v '^ok ' | sed 's/^/  /'
printf '%s\n' "$OUT" | contains '^FAIL\|Error' && fail "the agent view does not behave as its checks expect"
printf '%s\n' "$OUT" | contains '^ok ' || fail "the agent view's checks did not run: $OUT"

[ "$FAILURES" -eq 0 ] && pass "the agent view renders the driver's events and answers with contract commands"

LIVE=$(page_js "$FIXTURES/board-agent-live-harness.js" 2>&1)
printf '%s\n' "$LIVE" | grep -v '^ok ' | sed 's/^/  /'
if printf '%s\n' "$LIVE" | contains '^FAIL\|Error'; then
  fail "the agent view is not wired to the board as its checks expect"
elif printf '%s\n' "$LIVE" | contains '^ok '; then
  pass "Settings switches the agent view on, and it follows the board's stream and posts every command"
else
  fail "the wired agent view's checks did not run: $LIVE"
fi
finish
