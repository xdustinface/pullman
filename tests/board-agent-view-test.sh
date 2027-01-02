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

[ "$(grep -c 'id="pv-switch" data-pv-switch' "$PAGE_SRC")" -eq 1 ] ||
  fail "a task's header and a pull request's tab row do not share one switch to the other view"
grep -qF '.pvterm.moving > :not(.pvmove) { visibility: hidden; }' "$PAGE_SRC" ||
  fail "the old view still shows and takes the caret under the loader of a move"
grep -qE '^\.agwait \{ display: none; \}' "$PAGE_SRC" && grep -qE '\.pvterm\.loading \.agwait \{[^}]*display: grid' "$PAGE_SRC" ||
  fail "a history still on its way shows no loader, or the loader outlives it"
grep -qF 'switchView(viewSwitch.dataset.session, viewSwitch.dataset.view)' "$PAGE_SRC" ||
  fail "pressing the top bar's view button moves nothing"

grep -qE '\.agview \.cpnote > span:not\(\.chip\) \{[^}]*white-space: nowrap' "$PAGE_SRC" ||
  fail "the composer's status line wraps a long command over several lines"
grep -qE '\.agview \.cpnote\.told > span \{ visibility: hidden;[^}]*\}' "$PAGE_SRC" ||
  fail "the status line repeats the running turn's line while that is in view, or shifts the transcript as it goes"

grep -qF '.agdock .agtasks.open { flex: 0 1 auto; min-height:' "$PAGE_SRC" ||
  fail "the folded line of background work takes the height of its open list"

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
from pullman import account_mover, error_retry, trunkred
print(json.dumps([error_retry.prompt("API Error: overloaded."), account_mover.CARRY_ON_PROMPT, account_mover.REASK_PROMPT, account_mover.ANSWERED_PROMPT, account_mover.RESUMED_PROMPT, trunkred.nudge_message(["ci-ci"], "main")]))') ||
  fail "the messages Pullman sends a session could not be read"
SEEN=$(page_js - <<EOF 2>&1
console.log(JSON.stringify(${OWN:-[]}.map(text => agentSent(text).from)));
EOF
)
[ "$SEEN" = '["Pullman","Pullman","Pullman","Pullman","Pullman","Pullman"]' ] ||
  fail "the agent view takes a message Pullman sends a session for one the reader typed: $SEEN"

# The board leaves events out of a history. The page must draw the same conversation without them.
HISTORIES=$(PYTHONPATH="$BOARD" python3 - <<'PY'
import json
import pathlib, tempfile
from pullman.agent_driver import LogTail, earlier_history, trimmed_history

log = []
def add(type_, **fields):
    log.append({"seq": len(log) + 1, "at": 1000.5 + len(log), "session": "rocket-pr-1", "type": type_, **fields})
    return len(log)

out = []
add("turn.start", turn="t")
add("message.delta", turn="t", item="m", text="Loo")
out.append(add("message.delta", turn="t", item="m", text="king"))
add("tool.start", turn="t", item="c", kind="command", title="make")
out.append(add("tool.output", turn="t", item="c", text="a"))
add("message", turn="t", item="m", role="assistant", text="Looking")
out.append(add("tool.output", turn="t", item="c", text="b"))
add("tool.end", turn="t", item="c", kind="command", title="make", status="completed", exit_code=0, output="ab")
add("tool.output", turn="t", item="c", text="late")
add("tool.output", turn="t", item="unstarted", text="x")
out.append(add("tool.output", turn="t", item="unstarted", text="y"))
add("tool.end", turn="t", item="unstarted", kind="command", title="ls", status="completed", output="")
add("tool.start", turn="t", item="bare", kind="command", title="true")
add("tool.output", turn="t", item="bare", text="kept")
add("tool.end", turn="t", item="bare", kind="command", title="true", status="completed")
add("tool.start", turn="t", item="ag", kind="agent", title="Explore")
add("tool.start", turn="t", item="step", kind="command", title="find", parent="ag")
add("state", state="exited")
add("notice", level="error", text="It broke.")
# The first piece after the exit is what says the subagent works on.
add("tool.output", turn="t", item="step", text="1", parent="ag")
out.append(add("tool.output", turn="t", item="step", text="2", parent="ag"))
add("tool.end", turn="t", item="step", kind="command", title="find", status="completed", output="12", parent="ag")
add("tool.start", turn="t", item="on", kind="command", title="sleep")
add("tool.output", turn="t", item="on", text="still ")
add("tool.output", turn="t", item="on", text="running")
add("message.delta", turn="t", item="m2", text="Now ")
add("message.delta", turn="t", item="m2", text="this")
# A piece after a notice is what takes the notice into its turn.
add("tool.start", turn="t", item="end", kind="command", title="wait")
add("state", state="exited")
add("tool.output", turn="t", item="end", text="1")
add("notice", level="info", text="It was read back.")
add("tool.output", turn="t", item="end", text="2")
add("tool.end", turn="t", item="end", kind="command", title="wait", status="completed", output="12", backfill=True)
# A step tells a note from a report, keeps a turn without a prompt, and tells a steering message from a prompt.
def ran(turn, item):
    add("tool.start", turn=turn, item=item, kind="command", title="make")
    add("tool.end", turn=turn, item=item, kind="command", title="make", status="completed", output="ok")
add("turn.start", turn="noted")
add("message", turn="noted", item="ask", role="user", text="Build it")
add("message", turn="noted", item="note", role="assistant", text="Building.")
ran("noted", "build")
add("message", turn="noted", item="report", role="assistant", text="Built.")
add("turn.end", turn="noted", status="completed")
add("turn.start", turn="alone")
ran("alone", "check")
add("turn.end", turn="alone", status="completed")
add("turn.start", turn="steered")
ran("steered", "look")
add("message", turn="steered", item="steer", role="user", text="Also the docs")
add("turn.end", turn="steered", status="completed")
add("turn.start", turn="t2")
trimmed = trimmed_history(log)
sent = [e["seq"] for e in trimmed]
if sent != [e["seq"] for e in log if e["seq"] not in out]:
    raise SystemExit("kept " + repr(sent))
# Wherever the recent part starts, with the older one before it.
with tempfile.TemporaryDirectory() as folder:
    path = pathlib.Path(folder) / "log.ndjson"
    lines = [json.dumps(e) + "\n" for e in log]
    path.write_text("".join(lines))
    light, joined = [], []
    for n in range(1, len(lines)):
        until = sum(map(len, lines[:n]))
        light.append(trimmed_history(LogTail(path, light_until=until).events()))
        earlier = earlier_history(path, until)
        joined.append(earlier + [e for e in light[-1] if e["seq"] > earlier[-1]["seq"]])
print(json.dumps([[log, trimmed, *joined], light]))
PY
) || fail "the history was not trimmed as expected: $HISTORIES"
SAME=$(page_js - <<EOF 2>&1
const [same, light] = ${HISTORIES:-[[[]], []]};
const [whole, ...others] = same.map(log => JSON.stringify(agentFold(log)));
const odd = others.find(other => other !== whole);
console.log(!odd && whole.includes("still running") ? "same" : whole + "\n" + odd);
// Without the details of the older steps each turn has its number, prompt, reports and first item, which
// names its fold. The first message of "t" is the exception, since its pieces came before a step.
const outline = m => JSON.stringify([m.state, m.turns.map(t => [t.id, t.n, t.prompt && t.prompt.id,
  t.items.filter((it, i) => it.t === "msg" && agentIsReport(t.items, i)).map(it => it.id), t.id !== "t" && t.items[0] && t.items[0].id])]);
const full = agentFold(same[0]);
const wrong = light.map(log => agentFold(log)).find(m => outline(m) !== outline(full) || m.turns.some(t => t.items.some(it => it.id === "step")));
if (wrong) console.log("without the details of the older steps: " + outline(wrong) + "\n" + outline(full));
EOF
)
[ "$SAME" = same ] && pass "a history without the replaced pieces, or sent in two parts, draws the same conversation" ||
  fail "the page draws a trimmed history differently: $SAME"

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
ASK=$(page_js - 2>&1 <<'JS'
const msg = (turn, item, role, text, phase) => ({ type: "message", turn, item, role, text, phase, at: 100 });
const log = agentFold([
  msg("1", "1a", "user", "First idea"),
  msg("1", "1b", "assistant", "A preliminary note"),
  msg("1", "1c", "assistant", "Useful answer", "final_answer"),
  msg("1", "1d", "user", "Second idea"),
  msg("1", "1e", "assistant", "Other answer"),
  { type: "turn.end", turn: "1", status: "completed" },
  msg("2", "2a", "assistant", "Unsolicited"),
  msg("3", "3a", "user", "<untrusted>"),
  { type: "turn.end", turn: "3", status: "failed", error: "offline" },
]);
const rows = askExchanges(log);
if (rows.length !== 3 || rows[0].question !== "<untrusted>" || !rows[0].status.includes("offline")) throw Error("wrong history");
if (rows[1].answer !== "Other answer" || rows[2].answer !== "Useful answer") throw Error("answer crossed a message");
const prompt = askWorkPrompt(rows[2]);
if (!prompt.includes("First idea") || !prompt.includes("Useful answer") || /Second|Other|preliminary/.test(prompt)) throw Error(prompt);
if (askRow(rows[0], true).includes("<untrusted>")) throw Error("unsafe question");
if (askRow(rows[0], true).includes("Turn into a task")) throw Error("offered to send an incomplete answer");
const [failed, cut, done] = askExchanges(agentFold([
  msg("4", "4a", "user", "Answered idea"),
  { type: "approval.request", turn: "4", request: "q", kind: "question", questions: [{ id: "a", header: "Scope" }] },
  { type: "approval.resolved", request: "q", decision: "accept", answers: { a: "All of it" } },
  msg("4", "4b", "assistant", "Full answer", "final_answer"),
  msg("4", "4c", "user", "Cut off idea"),
  { type: "turn.end", turn: "4", status: "interrupted" },
  msg("5", "5a", "user", "Doomed idea"),
  msg("5", "5b", "assistant", "usage limit reached"),
  { type: "turn.end", turn: "5", status: "failed", error: "usage limit reached" },
]));
if (done.question !== "Answered idea" || done.answer !== "Full answer") throw Error("an answer to the agent split its exchange");
if (done.status || !askRow(done, true).includes("Turn into a task")) throw Error("an answered question took the turn's status");
if (cut.answer || cut.status !== "Interrupted.") throw Error("an interrupted question lost its status");
if (failed.answer || askRow(failed, true).split("usage limit reached").length !== 2) throw Error("an error shows twice");
console.log("ok");
JS
)
[ "$ASK" = ok ] && pass "Chat pairs each question with its own answer and hands off just that exchange" ||
  fail "the Chat log mixed questions or handed over the wrong text: $ASK"
finish
