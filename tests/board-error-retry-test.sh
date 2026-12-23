#!/usr/bin/env bash
# A session an API error stopped: the board reads the error off its conversation, prompts it to
# carry on on a growing schedule, and hands it to the reader only once no retry can clear it.
#
# The session backend is a fake, and each transcript is written by hand.
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

WORK=$(mktemp -d)

expect() {
	if printf '%s\n' "$OUT" | contains -xF "$1"; then pass "$2"; else fail "$2 (wanted '$1' in: $(printf '%s' "$OUT" | tr '\n' '|'))"; fi
}

py() {
	{ echo "from pullman import sessions; sessions.adopt('rocket')"; cat; } |
		PYTHONPATH="$BOARD" python3 - "$WORK" 2>&1
}

section "reading the error that ended a turn"
OUT=$(py <<'PY'
import json, pathlib, sys
from datetime import datetime, timezone
from pullman import agents, account_moves as m
d = pathlib.Path(sys.argv[1]) / "read"; d.mkdir()
iso = lambda t: datetime.fromtimestamp(t, timezone.utc).isoformat().replace("+00:00", "Z")
line = lambda e: json.dumps(e) + "\n"
def error(text, at=5000.0):
    return line({"type": "assistant", "isApiErrorMessage": True, "timestamp": iso(at),
                 "message": {"model": "<synthetic>", "content": [{"type": "text", "text": text}]}})
asked = line({"type": "user", "message": {"content": "go"}})
offline = "API Error: Can't reach the API server — check your internet or DNS (ENOTFOUND)"
weekly = "You've hit your weekly limit · resets 6am"
def read(name, text, **kw):
    path = d / name
    path.write_text(text)
    return m.last_error(path, **kw), m.limit_hit(path, **kw)
print("offline", read("offline.jsonl", asked + error(offline)))
print("limit", read("limit.jsonl", asked + error(weekly)))
print("answered", read("answered.jsonl", asked + error(offline) + asked +
                       line({"type": "assistant", "message": {"stop_reason": "end_turn"}})))
print("retried", read("retried.jsonl", asked + error(offline) + asked))
log = line({"seq": 1, "type": "turn.start", "at": 4000.0}) + line(
    {"seq": 2, "type": "turn.end", "at": 5000.0, "status": "failed", "error": "Connection lost mid-response"})
print("driver", read("driver.log", log, log=True))
full = line({"seq": 2, "type": "usage", "at": 4500.0, "limits": {"five_hour": {"used_percentage": 100}}})
gone = line({"seq": 1, "type": "turn.start", "at": 4000.0}) + full + line(
    {"seq": 3, "type": "turn.end", "at": 5000.0, "status": "failed", "error": "Claude exited", "lost": True})
print("lost", read("lost.log", gone, log=True))
rollout = line({"type": "event_msg", "timestamp": iso(5000.0), "payload": {
    "type": "error", "message": "stream disconnected", "codex_error_info": "response_stream_disconnected"}})
print("codex", read("codex.jsonl", rollout, agent=agents.CODEX))
PY
)
expect "offline (TurnError(at=5000.0, text=\"API Error: Can't reach the API server — check your internet or DNS (ENOTFOUND)\", limit=False), None)" \
	"a network failure that ended the turn is read, and is not a usage limit"
expect "limit (TurnError(at=5000.0, text=\"You've hit your weekly limit · resets 6am\", limit=True), (5000.0, \"You've hit your weekly limit · resets 6am\"))" \
	"a usage limit still reads as one, so the account move keeps handling it"
expect "answered (None, None)" "an answer after the error clears it"
expect "retried (None, None)" "and so does a prompt sent after it"
expect "driver (TurnError(at=5000.0, text='Connection lost mid-response', limit=False), None)" \
	"a driver session's failed turn is read from its event log"
expect "lost (None, None)" "a turn cut off by a lost agent is neither an API error nor a usage limit"
expect "codex (TurnError(at=5000.0, text='stream disconnected', limit=False), None)" \
	"and a Codex error from its rollout"

section "the schedule"
OUT=$(py <<'PY'
from pullman import error_retry as r
from pullman.account_moves import TurnError
offline = "API Error: Can't reach the API server (ENOTFOUND)"
w = r.Watch()
w.observe({"s": TurnError(1000.0, offline, False)}, {"s"}, {"s"}, 1000.0)
stop = w.stops["s"]
print("first", stop.retry_at(), w.retrying(1000.0), w.report("s", 1000.0))
for i, wait in enumerate(r.RETRY_AFTER):
    stop.tries, stop.sent_at = i + 1, stop.at + wait
    stop.at = stop.sent_at + 200.0
    print("try", i + 1, stop.retry_at() and stop.retry_at() - stop.at, stop.needs_a_person(stop.at))
print("gave-up", w.retrying(stop.at), w.report("s", stop.at)["needs_you"], w.report("s", stop.at)["retry_at"])
# The last prompt never landed: the old error still ends the conversation.
lost = r.Stop(1000.0, offline, tries=len(r.RETRY_AFTER), sent_at=2000.0)
print("unanswered", lost.needs_a_person(2000.0 + 60), lost.needs_a_person(2000.0 + r.RETRY_AFTER[-1]))
again = r.Stop(1000.0, offline, tries=1, sent_at=2000.0)
print("resent", again.retry_at() == 2000.0 + r.RETRY_AFTER[1])
for text in ("Failed to authenticate. API Error: 401 Invalid bearer token", "Please run /login · API Error: 403",
             "Not logged in · Please run /login", "Login expired · Please run /login",
             "Claude Code can't use your Claude subscription, usually because a payment is past due",
             "Your organization has disabled Claude subscription access for Claude Code",
             "This session belongs to another account, so nothing was sent.", "Prompt is too long"):
    print("person", r.Stop(1000.0, text).needs_a_person(1000.0), r.Stop(1000.0, text).retry_at())
for text in (offline, "API Error: Your computer went to sleep mid-response.",
             "API Error: Connection lost mid-response.", "API Error: The response stopped arriving.",
             "API Error: 529 Overloaded", "API Error: Connection dropped (ECONNRESET)."):
    print("retried", r.Stop(1000.0, text).needs_a_person(1000.0))
old = r.Watch()
old.observe({"s": TurnError(1000.0, offline, False)}, {"s"}, {"s"}, 1000.0 + r.RETRY_WITHIN)
print("old", old.report("s", 1000.0 + r.RETRY_WITHIN)["needs_you"], old.stops["s"].retry_at())
# Working on the prompt: the error no longer ends its conversation, but its tries are kept.
w = r.Watch()
w.observe({"s": TurnError(1000.0, offline, False)}, {"s"}, {"s"}, 1000.0)
w.stops["s"].tries = 2
w.observe({}, set(), {"s"}, 1100.0)
print("working", w.report("s", 1100.0), w.retrying(1100.0), w.stops["s"].tries)
# A prompt held back by a draft the user then sent, on a session first seen with an old error.
w.stops["s"].held_since, w.stops["s"].retry = 1300.0 - r.RETRY_AFTER[-1], False
w.observe({"s": TurnError(1300.0, offline, False)}, {"s"}, {"s"}, 1300.0)
s = w.stops["s"]
print("failed-again", s.tries, s.at, s.held_since, s.retry, s.needs_a_person(1300.0))
w.observe({}, {"s"}, {"s"}, 1400.0)
print("finished", w.stops)
w.observe({"s": TurnError(1500.0, offline, False)}, {"s"}, {"s"}, 1500.0)
w.observe({}, set(), set(), 1600.0)
print("gone", w.stops)
PY
)
expect "first 1060.0 {'s'} {'text': \"API Error: Can't reach the API server (ENOTFOUND)\", 'at': 1000.0, 'tries': 0, 'retry_at': 1060.0, 'needs_you': False}" \
	"a new error is retried a minute after it, and waits on nobody meanwhile"
expect "try 1 300.0 False" "the second prompt goes five minutes after the next error"
expect "try 4 3600.0 False" "the waits grow to an hour"
expect "try 5 None True" "and after the last prompt fails too, the reader is asked"
expect "gave-up set() True None" "a session the board gave up on waits on the reader, with nothing more scheduled"
expect "unanswered False True" "a last prompt that never landed is waited on for the longest wait, then handed over"
expect "resent True" "a prompt that never landed is sent again, timed from when it was sent"
if [ "$(printf '%s\n' "$OUT" | grep -c '^person True None$')" = 8 ]; then
	pass "a login, billing, account or oversized-conversation error goes straight to the reader"
else
	fail "a login, billing, account or oversized-conversation error goes straight to the reader ($OUT)"
fi
if [ "$(printf '%s\n' "$OUT" | grep -c '^retried False$')" = 6 ]; then
	pass "network, sleep, dropped-stream and overload errors are retried"
else
	fail "network, sleep, dropped-stream and overload errors are retried ($OUT)"
fi
expect "old True None" "an error a day old when first seen is not retried, since its work may have been dropped"
expect "working None set() 2" "a session working on the prompt reports no error and keeps its count of tries"
expect "failed-again 2 1300.0 0.0 True False" "a later error carries the count on, and is retried on its own clock"
expect "finished {}" "a turn that ends without an error ends the run of retries"
expect "gone {}" "and a session that is gone is forgotten"

section "prompting the session"
REST='────
❯
────
  ⏵⏵ bypass permissions on'
DRAFT='────
❯ fix the tile cache
────
  ⏵⏵ bypass permissions on'
OUT=$(REST="$REST" DRAFT="$DRAFT" py <<'PY'
import json, os, pathlib, sys, threading, time, types
from datetime import datetime, timezone
from pullman import account_mover, account_watch, error_retry, sessions, state, account_moves as m
d = pathlib.Path(sys.argv[1]) / "prompt"; d.mkdir()
state.adopt(d / "state")
iso = lambda t: datetime.fromtimestamp(t, timezone.utc).isoformat().replace("+00:00", "Z")
line = lambda e: json.dumps(e) + "\n"
now = time.time()
def stopped(name, text, at):
    (d / (name + ".jsonl")).write_text(line({"type": "user", "message": {"content": "go"}}) + line(
        {"type": "assistant", "isApiErrorMessage": True, "timestamp": iso(at),
         "message": {"content": [{"type": "text", "text": text}]}}))
offline = "API Error: Can't reach the API server (ENOTFOUND)"
stopped("rocket-pr-1", offline, now - 120)
stopped("rocket-pr-2", "Not logged in · Please run /login", now - 120)
stopped("rocket-pr-3", offline, now - 120)
stopped("rocket-pr-4", offline, now - 30)
coordinator = sessions.fixed_name(sessions.COORD_KIND)
stopped(coordinator, offline, now - 120)
account_mover.conversation_file = lambda sess, where, root: d / (sess.name + ".jsonl")
names = ["rocket-pr-1", "rocket-pr-2", "rocket-pr-3", "rocket-pr-4"]
live = [sessions.Session(name=n, pr=n.rsplit("-", 1)[1], kind="converge", touched=0.0) for n in names]
live.append(sessions.Session(name=coordinator, pr=sessions.COORD_ID, kind=sessions.COORD_KIND, touched=0.0))
names.append(coordinator)
sent = []
landed = threading.Event()
class Engine:
    def launched(self, name): return (d, 1)
    def wait_until_ready(self, name, timeout): return True
    def send_prompt(self, name, text):
        sent.append((name, text)); landed.set(); return True
server = types.SimpleNamespace(
    board=types.SimpleNamespace(cfg=types.SimpleNamespace(repo_root=d), accounts=None),
    account_watch=account_watch.Watch(), error_retry=error_retry.Watch(),
    drivers=types.SimpleNamespace(running=lambda name: None))
# Three at rest, one with text typed into its box.
facts = {n: (False, 0.0, os.environ["REST"]) for n in names}
facts["rocket-pr-3"] = (False, 0.0, os.environ["DRAFT"])
waiting = {n: now - 100 for n in names}
account_mover.find_cut_off(server, Engine(), live, facts, [])
print("errors", sorted(server.account_watch.errors), server.account_watch.cut_off)
retrying = error_retry.advance(server, Engine(), live, facts, waiting, now)
landed.wait(5)
deadline = time.time() + 5
while time.time() < deadline and m.is_moving("rocket-pr-1"): time.sleep(0.02)
print("retrying", sorted(retrying))
print("sent", [name for name, _ in sent])
print("prompt", sent[0][1])
print("once", sorted(error_retry.advance(server, Engine(), live, facts, waiting, now + 5)), len(sent))
held = now + error_retry.RETRY_AFTER[-1]
print("held", sorted(error_retry.advance(server, Engine(), live, facts, waiting, held)),
      server.error_retry.report("rocket-pr-3", held)["needs_you"])
PY
)
expect "errors ['rocket-coordinator', 'rocket-pr-1', 'rocket-pr-2', 'rocket-pr-3', 'rocket-pr-4'] {}" \
	"the board's scan finds every session an API error stopped, none of them cut off by a limit"
expect "retrying ['rocket-pr-1', 'rocket-pr-3', 'rocket-pr-4']" \
	"every error a retry may clear waits on nobody, and a login error waits on the reader"
expect "sent ['rocket-pr-1']" \
	"only the session whose retry is due and whose box is empty is prompted, never the coordinator, which its supervisor wakes"
expect "prompt Your last turn stopped on an error: API Error: Can't reach the API server (ENOTFOUND). Check where you were and carry on with what was interrupted, restarting any subagent or workflow that died with it." \
	"the prompt names the error and asks it to carry on"
expect "once ['rocket-pr-1', 'rocket-pr-3', 'rocket-pr-4'] 1" "a prompted session is not prompted again before its next wait"
expect "held ['rocket-pr-1', 'rocket-pr-4'] True" \
	"a session the board could not prompt for the longest wait goes to the reader"

rm -rf "$WORK"
finish
