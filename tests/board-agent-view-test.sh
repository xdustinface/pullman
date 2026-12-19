#!/usr/bin/env bash
# Guard the agent view: a session drawn from the driver's events. Each event kind
# renders, the history is the reader's messages and the answers to them with the rest
# folded between, runs of steps fold, requests sit in the bar at the top,
# every key answer and click sends the right contract command, Claude queues where
# Codex steers, and a subagent is one block under the tool call that started it.
# Wired to the board, Settings switches it on, it follows a session's event stream and
# resumes it, every command is posted to the board, and the top bar moves a session
# between the terminal and the agent view. A background workflow has a card between the turns, and a converge run's is pinned below them.
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

grep -qF '<script src="js/agent.js"></script>' "$PAGE_SRC" ||
  fail "index.html does not load the agent view's script"

[ "$(grep -c 'id="pv-switch" data-pv-switch' "$PAGE_SRC")" -eq 1 ] &&
  grep -B1 'id="pv-gh"' "$PAGE_SRC" | contains 'id="pv-switch" data-pv-switch' ||
  fail "the top bar does not offer the other view once, beside the GitHub link"
grep -qF 'switchView(viewSwitch.dataset.session, viewSwitch.dataset.view)' "$PAGE_SRC" ||
  fail "pressing the top bar's view button moves nothing"

grep -qE '\.agview \.cpnote > span:not\(\.chip\) \{[^}]*white-space: nowrap' "$PAGE_SRC" ||
  fail "the composer's status line wraps a long command over several lines"
grep -qE '\.agview \.cpnote\.told > span \{ visibility: hidden;[^}]*\}' "$PAGE_SRC" ||
  fail "the status line repeats the running turn's line while that is in view, or shifts the transcript as it goes"

grep -qE '\.agturn \.trow \.facts \.files \{[^}]*contain: inline-size' "$PAGE_SRC" ||
  fail "a turn's list of changed files widens its column and squeezes the ask to a sliver"

grep -qF '.agmain:has(+ .agflow:not([hidden])) { min-height: 10%; }' "$PAGE_SRC" ||
  fail "an open converge card can squeeze the conversation out of a short window"

grep -qE '\.agjump:hover \.agjlist, \.agjump:has\(:focus-visible\) \.agjlist \{[^}]*display: flex' "$PAGE_SRC" ||
  fail "the list of the reader's messages opens for the pointer only, or not at all"

grep -qF '.agmain:has(> .agjump:not([hidden])) > .agscroll:not(.moving, .near) { --thumb: transparent; }' "$PAGE_SRC" ||
  fail "the history's scrollbar does not step back beside the marks, or also hides in a session without them"
grep -qE '\.agjump\.end \.agjnav \[data-by="1"\] \{[^}]*opacity' "$PAGE_SRC" ||
  fail "the step down looks the same at the end of the history, where nothing is below"

# A history row is an `.agrow` with short extra classes, so a page-wide rule for one of them restyles the row.
ROW_CLASSES=$(grep -oE '\.agrow(\.[a-z]+)+' "$PKG/web/board.css" | tr '.' '\n' | grep -vx 'agrow' | sort -u | grep .)
contains '^steps$' <<<"$ROW_CLASSES" || fail "the history rows' classes were not read from board.css: $ROW_CLASSES"
for class in $ROW_CLASSES; do
  bare=$(grep -nE "(^|[,}])[[:space:]]*\.${class}[[:space:]]*[,{]" "$PKG/web/board.css") &&
    fail "a page-wide .$class rule in board.css also restyles the agent view's history rows: $bare"
done

have node "the agent view cannot be rendered" || finish

# UTC keeps the events, a few hours into 1970, on one day.
OUT=$(TZ=UTC page_js "$FIXTURES/board-agent-view-harness.js" --search '?fixture=1' 2>&1)
printf '%s\n' "$OUT" | grep -v '^ok ' | sed 's/^/  /'
printf '%s\n' "$OUT" | contains '^FAIL\|Error' && fail "the agent view does not behave as its checks expect"
printf '%s\n' "$OUT" | contains '^ok ' || fail "the agent view's checks did not run: $OUT"

[ "$FAILURES" -eq 0 ] && pass "the agent view renders the driver's events and answers with contract commands"

# The page tells Pullman's own messages from the reader's by their words, so both sides must agree on them.
OWN=$(PYTHONPATH="$BOARD" python3 -c '
import json
from pullman import account_mover, error_retry
print(json.dumps([error_retry.prompt("API Error: overloaded."), account_mover.CARRY_ON_PROMPT, account_mover.REASK_PROMPT]))') ||
  fail "the messages Pullman sends a session could not be read"
SEEN=$(page_js - <<EOF 2>&1
console.log(JSON.stringify(${OWN:-[]}.map(text => agentSent(text).from)));
EOF
)
[ "$SEEN" = '["Pullman","Pullman","Pullman"]' ] ||
  fail "the agent view takes a message Pullman sends a session for one the reader typed: $SEEN"

FLOW=$(page_js "$FIXTURES/board-agent-flow-harness.js" --search '?fixture=1' 2>&1)
printf '%s\n' "$FLOW" | grep -v '^ok ' | sed 's/^/  /'
if printf '%s\n' "$FLOW" | contains '^FAIL\|Error'; then
  fail "a background workflow's card does not behave as its checks expect"
elif printf '%s\n' "$FLOW" | contains '^ok the sample run can be stopped'; then
  pass "a background workflow has one card that follows it, stops it and resumes it, and a converge run's is pinned"
else
  fail "the workflow card's checks did not run to their end: $FLOW"
fi

LIVE=$(page_js "$FIXTURES/board-agent-live-harness.js" 2>&1)
printf '%s\n' "$LIVE" | grep -v '^ok ' | sed 's/^/  /'
if printf '%s\n' "$LIVE" | contains '^FAIL\|Error'; then
  fail "the agent view is not wired to the board as its checks expect"
elif printf '%s\n' "$LIVE" | contains '^ok '; then
  pass "Settings switches the agent view on, it follows the board's stream, posts every command and moves a session between views"
else
  fail "the wired agent view's checks did not run: $LIVE"
fi
finish
