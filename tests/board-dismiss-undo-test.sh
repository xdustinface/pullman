#!/usr/bin/env bash
# Removing a merged card kills its sessions. The remove button is withheld while
# a session is printing. Inside the grace the board is told nothing, so undo is
# exact. After it, a restore reopens the saved conversations.
set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

HTML="$PAGE_SRC"
SERVER="$PKG/server.py"
POLL="$PKG/workflow_poll.py"

# A section prints "ok" only when it had no failure.
section_start=0
begin() { section_start=$FAILURES; }
pass() { [[ $FAILURES -eq $section_start ]] && printf '  ok  %s\n' "$1"; return 0; }

for f in "$HTML" "$SERVER" "$POLL"; do
  [[ -f $f ]] || { fail "$f is missing"; finish; }
done

# -- a reload spends the grace, it does not cancel it ------------------------

begin

# The grace timer lives in the page, so leaving the page must send the removal.
grep -qF 'addEventListener("pagehide", flushPendingDismissals)' "$HTML" ||
  fail "nothing spends a pending removal when the page goes away, so a reload cancels it"

grep -qF 'keepalive: true' "$HTML" ||
  fail "the parting request is not marked keepalive, so the browser drops it in flight"

grep -qF 'left = [s.name for s in live_sessions(engine, drivers) if s.pr == number]' "$SERVER" ||
  fail "the server no longer re-checks that the sessions it killed are actually gone"

pass "a reload commits a pending removal, and a kill that failed says so"

# -- the exit waits for silence ---------------------------------------------

begin

grep -qF 'busy: set[str] = set()' "$POLL" ||
  fail "the server no longer reports which pull requests have a session printing"

# Busy means printing across two polls. Opening a session prints one burst,
# which must not count as work.
grep -qF 'if sess.name in printed_before:' "$POLL" ||
  fail "busy is decided from a single poll, so merely opening a session marks it as working"

grep -qF 'server.printed_last = printing' "$POLL" ||
  fail "the previous poll's printing set is never recorded, so the comparison always sees nothing"

awk '/busy: set\[str\] = set\(\)/,/server.printed_last/' "$POLL" | contains -F 'CONVERGE_QUIET_SECONDS' &&
  fail "the dismiss gate uses the converge threshold, which answers a different question"

awk '/busy: set\[str\] = set\(\)/,/by_pr = /' "$POLL" | contains -F 'sess.kind' &&
  fail "busy is judged on the kind of session; a merge run is not the only thing worth waiting for"

grep -qF '"busy": sorted(busy)' "$POLL" ||
  fail "the busy set is computed but never sent"

grep -qF 'const leave = exitWithheld(pr.number)' "$HTML" ||
  fail "the card offers its exit without asking whether a session is still printing"

grep -qF 'pvDismiss.hidden = !listed || !gone || exitWithheld(PRVIEW)' "$HTML" ||
  fail "the pull request view still offers Remove while the deck refuses it"

grep -qF 'body.busy || []' "$HTML" ||
  fail "the page does not read the busy set out of the answer"
awk '/^function applyWorkflow/,/^\}/' "$HTML" | contains -F 'WFLOW_SIG' ||
  fail "the redraw compares the workflow alone, so a change in busy is discarded"
pass "the exit is withheld while a session is printing"

# -- taking a removal back ---------------------------------------------------

begin

grep -qF 'const DISMISS_GRACE_MS = 20000' "$HTML" ||
  fail "the grace is no longer twenty seconds"

# Nothing may be sent until the grace expires.
awk '/^function dismissPR\(number, work = \[\]\)/,/^\}/' "$HTML" | contains -F 'fetch(' &&
  fail "dismissPR asks the board straight away, so the sessions are already dead and the undo has nothing to give back"

awk '/^function dismissPR\(number, work = \[\]\)/,/^\}/' "$HTML" | contains -F 'setTimeout(() => reallyDismissPR' ||
  fail "the removal is not deferred, so it cannot be taken back"

grep -qF 'function undoLastDismiss()' "$HTML" ||
  fail "there is no undo"

grep -qF 'PENDING_DISMISS.has(String(p.number))' "$HTML" ||
  fail "a pending removal is not hidden from the deck, so the card stays until it really goes"

# ⌘Z belongs to the deck and to text boxes, not to a session's terminal.
awk '/Undo takes back a removal/,/^  \}/' "$HTML" | contains -F 'el("prview").hidden' ||
  fail "⌘Z fires over a session, where the keystroke belongs to whatever is running"
awk '/Undo takes back a removal/,/^  \}/' "$HTML" | contains -F '!isTyping(ev.target)' ||
  fail "⌘Z fires inside a text box, where it already means undo the typing"
pass "a removal waits out its grace and can be taken back"

# -- a removal stays gone while the board is ending it ------------------------

begin

# Ending the sessions takes seconds, and no poll answered meanwhile may draw the card back.
if ! command -v node >/dev/null 2>&1; then
  skip "node is not installed, so the page's JS cannot be driven"
else
  if OUT=$(page_js - 2>&1 <<'JS'
let toasts = [];
let answer = null;
ETAG = "x";
fetch = () => new Promise((resolve, reject) => { answer = { resolve, reject }; });
const reply = ok => answer.resolve({ ok, status: ok ? 200 : 409, json: async () => ({ ok }) });
toast = m => toasts.push(m);
render = () => {};
dismissBody = key => key;
poll = () => { POLL_SEQ++; };
const tick = () => new Promise(r => setTimeout(r, 0));
let fails = 0;
const check = (name, got, want) => {
  if (got === want) console.log("  ok  " + name);
  else { fails++; console.log("  FAIL " + name + " - got " + got + ", want " + want); }
};
(async () => {
  reallyDismissPR("42");
  settleConfirmed(++POLL_SEQ);
  check("a poll answered while the sessions are being ended keeps the card hidden", REMOVING.has("42"), true);
  const before = ++POLL_SEQ;
  reply(true);
  await tick(); await tick();
  settleConfirmed(before);
  check("a poll issued before the board confirmed keeps it hidden", REMOVING.has("42"), true);
  settleConfirmed(POLL_SEQ);
  check("the first poll issued after the confirmation hands the card back to the board", REMOVING.has("42"), false);

  reallyDismissPR("43");
  reply(false);
  await tick(); await tick();
  check("a removal the board refused shows the card again at once", REMOVING.has("43"), false);

  reallyDismissPR("44");
  answer.reject(new Error("down"));
  await tick(); await tick();
  check("a removal the board never answered shows the card again at once", REMOVING.has("44"), false);
  process.exit(fails ? 1 : 0);
})();
JS
  ); then
    echo "$OUT" | grep '^  ok'
  else
    fail "removing: $(echo "$OUT" | grep -E 'FAIL|Error' | head -4 | tr '\n' ' ')"
  fi
fi

grep -qF '&& !REMOVING.has(String(p.number)));' "$HTML" ||
  fail "a removal the board is still carrying out is not hidden from the deck"
awk '/^async function pollOnce\(\)/,/^\}/' "$HTML" | contains -F 'settleConfirmed(seq)' ||
  fail "the poll never hands a confirmed removal back to the board's list, so a card started again stays hidden"
pass "a removal stays gone while the board ends its sessions"

# --- putting one back after the grace has been spent ---------------------------
#
# The session kinds are recorded before the kill, since nothing is left to read after.
awk '/def _dismiss\(/,/def _restore_pr\(/' "$SERVER" | contains -F 'dismiss_sessions(' ||
  fail "the dismiss button does not end the sessions through the shared dismissal"
dismiss_body=$(awk '/^def dismiss_sessions\(/,0' "$PKG/actions/pr_sessions.py")
printf '%s\n' "$dismiss_body" | contains -F 'workflow.remember_dismissed(' ||
  fail "a dismissal records nothing, so nothing can be put back"

remember_line=$(printf '%s
' "$dismiss_body" | grep -n 'remember_dismissed' | cut -d: -f1 | head -1)
kill_line=$(printf '%s
' "$dismiss_body" | grep -n 'end_session(' | cut -d: -f1 | head -1)
[ -n "$remember_line" ] && [ -n "$kill_line" ] && [ "$remember_line" -lt "$kill_line" ] ||
  fail "the dismissal records its sessions after killing them, so it records nothing"

# A restore reopens the old conversations, never starts fresh ones.
awk '/_RESTORE_ACTIONS = /,/}/' "$SERVER" | contains -F 'reopen-review' ||
  fail "restoring a review starts a new conversation instead of resuming the old one"
awk '/_RESTORE_ACTIONS = /,/}/' "$SERVER" | contains -F 'reopen-converge' ||
  fail "restoring a converge starts a new conversation instead of resuming the old one"

# A restore that reopened nothing keeps the trash entry.
awk '/def _restore_pr\(/,/def _workflow\(/' "$SERVER" | contains -F 'if not opened:' ||
  fail "a restore that reopened nothing still drops the entry, so the card is gone for good"

grep -qF 'data-pr-restore' "$HTML" ||
  fail "the trash list offers no way to put a pull request back"
awk '/list.innerHTML = items.map/,/^  }).join/' "$HTML" | contains -F 'if (t.pr)' ||
  fail "a dismissed pull request is drawn as a task card, so its restore never runs"
pass "a dismissed pull request is recorded before the kill and put back by reopening it"

finish
