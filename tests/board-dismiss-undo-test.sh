#!/usr/bin/env bash
# Guard the two halves of removing a merged card: when it may be offered, and
# how it is taken back.
#
# Dismissing a merged pull request kills every session it has. The card exists
# *because* the sessions do, so there is no flag to put back, and recovery comes
# in two tiers that must not be confused for one another. Inside the grace the
# board has not been told yet, so the undo is a true undo — nothing was
# destroyed. Past it the sessions really are gone, and the card is put back by
# reopening them: their conversations outlive them on disk, so what returns is
# the work rather than an empty card. The first tier is exact and the second is
# a reconstruction, which is why the grace is not removed now that the trash
# exists. Two consequences, and this holds both:
#
#   1. The exit is withheld while any of those sessions is still printing. A
#      merge run keeps working long after the merge itself, rebasing stacked
#      children and closing resolved issues, and offering to end it mid-rebase is
#      offering to kill the work.
#   2. Inside the grace, taking a removal back is a real undo rather than an
#      attempt to rebuild what was destroyed: the board is told nothing for
#      twenty seconds, so the card comes back because it never went.
#
# The second is the one that fails quietly. If the request went out immediately
# and the undo tried to resurrect the sessions, everything on screen would look
# identical right up to the moment somebody needed it.
#
# Run standalone:
#
#   bash scripts/tests/board-dismiss-undo-test.sh
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"

HTML="scripts/board/web/index.html"
SERVER="scripts/board/server.py"

# Counted rather than flagged, so a section can tell whether *it* failed. As a
# flag, a section that opened already-failing saw no change and printed an "ok"
# directly contradicting the failures above it.
fails=0
fail() {
  printf 'FAIL: %s\n' "$1" >&2
  fails=$((fails + 1))
}
section_start=0
begin() { section_start=$fails; }
pass() { [[ $fails -eq $section_start ]] && printf '  ok  %s\n' "$1"; return 0; }

for f in "$HTML" "$SERVER"; do
  [[ -f $f ]] || { fail "$f is missing"; exit 1; }
done

# -- a reload spends the grace, it does not cancel it ------------------------

begin

# The grace lives in the page, so a refresh used to destroy the timer before it
# fired: the board was never told, the sessions never ended, and the card came
# back on the next poll with nothing to explain it. Readers reload often, and
# the twenty seconds a removal waits is exactly when they do.
grep -qF 'addEventListener("pagehide", flushPendingDismissals)' "$HTML" ||
  fail "nothing spends a pending removal when the page goes away, so a reload cancels it"

# Without this the request is cancelled along with the document, which is the
# same silence with an extra step in it.
grep -qF 'keepalive: true' "$HTML" ||
  fail "the parting request is not marked keepalive, so the browser drops it in flight"

# The card is drawn because the sessions are alive, so a kill that quietly
# failed reported success and the card returned anyway.
grep -qF 'left = [s.name for s in engine.live() if s.pr == number]' "$SERVER" ||
  fail "the server no longer re-checks that the sessions it killed are actually gone"

pass "a reload commits a pending removal, and a kill that failed says so"

# -- the exit waits for silence ---------------------------------------------

begin

grep -qF 'busy: set[str] = set()' "$SERVER" ||
  fail "the server no longer reports which pull requests have a session printing"

# Working means printing across two polls, not "printed at some point recently".
# One burst is not work, and opening a session is exactly one burst: the attach
# repaints, the resize announces itself, Claude redraws its prompt. Judged on a
# window, looking at an idle session took its own remove button away.
grep -qF 'if sess.name in printed_before:' "$SERVER" ||
  fail "busy is decided from a single poll again, so merely opening a session marks it as working"

grep -qF 'self.server.printed_last = printing' "$SERVER" ||
  fail "the previous poll's printing set is never recorded, so the comparison always sees nothing"

awk '/busy: set\[str\] = set\(\)/,/self.server.printed_last/' "$SERVER" | grep -qF 'CONVERGE_QUIET_SECONDS' &&
  fail "the dismiss gate is back on the converge threshold, which answers a different question"

# Whatever is printing is work somebody is waiting on, so this must not be
# narrowed to one kind of session.
awk '/busy: set\[str\] = set\(\)/,/by_pr = /' "$SERVER" | grep -qF 'sess.kind' &&
  fail "busy is judged on the kind of session; a merge run is not the only thing worth waiting for"

grep -qF '"busy": sorted(busy)' "$SERVER" ||
  fail "the busy set is computed but never sent"

grep -qF 'WF_BUSY.has(String(pr.number))' "$HTML" ||
  fail "the card offers its exit without asking whether a session is still printing"

grep -qF 'pvDismiss.hidden = !gone || WF_BUSY.has(String(PRVIEW))' "$HTML" ||
  fail "the pull request view still offers Remove while the deck refuses it"

# The busy set changing on its own has to redraw, or the button lingers.
grep -qF 'body.busy || []' "$HTML" ||
  fail "the page does not read the busy set out of the answer"
awk '/async function refreshWorkflow/,/^\}/' "$HTML" | grep -qF 'WFLOW_SIG' ||
  fail "the redraw still compares the workflow alone, so a change in busy is discarded"
pass "the exit is withheld while a session is printing"

# -- taking a removal back ---------------------------------------------------

begin

grep -qF 'const DISMISS_GRACE_MS = 20000' "$HTML" ||
  fail "the grace is no longer twenty seconds"

# The load-bearing one: nothing may be sent until the grace expires.
awk '/^function dismissPR\(number\)/,/^\}/' "$HTML" | grep -qF 'fetch(' &&
  fail "dismissPR asks the board straight away, so the sessions are already dead and the undo has nothing to give back"

awk '/^function dismissPR\(number\)/,/^\}/' "$HTML" | grep -qF 'setTimeout(() => reallyDismissPR' ||
  fail "the removal is not deferred, so it cannot be taken back"

grep -qF 'function undoLastDismiss()' "$HTML" ||
  fail "there is no undo"

grep -qF 'PENDING_DISMISS.has(String(p.number))' "$HTML" ||
  fail "a pending removal is not hidden from the deck, so the card stays until it really goes"

# ⌘Z belongs to the deck and to text boxes, not to a session's terminal.
awk '/⌘Z takes back a removal/,/^  \}/' "$HTML" | grep -qF 'el("prview").hidden' ||
  fail "⌘Z fires over a session, where the keystroke belongs to whatever is running"
awk '/⌘Z takes back a removal/,/^  \}/' "$HTML" | grep -qF '!isTyping(ev.target)' ||
  fail "⌘Z fires inside a text box, where it already means undo the typing"
pass "a removal waits out its grace and can be taken back"

# -- a removal stays gone while the board is ending it ------------------------

begin

# Ending the sessions takes seconds. The grace's hiding used to be lifted the
# moment the request went out, so every poll answered during the kill, and one
# issued before the answer but landing after it, drew the card back for a
# moment before it went for good.
if ! command -v node >/dev/null 2>&1; then
  echo "  --  skipped: node is not installed, so the page's JS cannot be driven"
else
  RM_JS=$(mktemp -t board-removing-XXXXXX.js)
  python3 - "$HTML" "$RM_JS" <<'EXTRACT'
import pathlib, sys
page = pathlib.Path(sys.argv[1]).read_text()
start = page.index("let REMOVING = new Map();")
state = page[start:page.index("\n}\n", page.index("function settleRemovals(", start)) + 3]
start = page.index("async function reallyDismissPR(key) {")
fn = page[start:page.index("\n}\n", start) + 3]
pathlib.Path(sys.argv[2]).write_text("""
let PENDING_DISMISS = new Map(), ETAG = "x", TOKEN = "t", toasts = [];
let answer = null;
const fetch = () => new Promise((resolve, reject) => { answer = { resolve, reject }; });
const reply = ok => answer.resolve({ ok, status: ok ? 200 : 409, json: async () => ({ ok }) });
const toast = m => toasts.push(m);
const render = () => {};
const dismissBody = key => key;
const poll = () => { POLL_SEQ++; };
const tick = () => new Promise(r => setTimeout(r, 0));
let fails = 0;
const check = (name, got, want) => {
  if (got === want) console.log("  ok  " + name);
  else { fails++; console.log("  FAIL " + name + " - got " + got + ", want " + want); }
};
""" + state + fn + """
(async () => {
  reallyDismissPR("42");
  settleRemovals(++POLL_SEQ);
  check("a poll answered while the sessions are being ended keeps the card hidden", REMOVING.has("42"), true);
  const before = ++POLL_SEQ;
  reply(true);
  await tick(); await tick();
  settleRemovals(before);
  check("a poll issued before the board confirmed keeps it hidden", REMOVING.has("42"), true);
  settleRemovals(POLL_SEQ);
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
""")
EXTRACT
  if OUT=$(node "$RM_JS" 2>&1); then
    echo "$OUT" | grep '^  ok'
  else
    fail "removing: $(echo "$OUT" | grep -E 'FAIL|Error' | head -4 | tr '\n' ' ')"
  fi
  rm -f "$RM_JS"
fi

grep -qF '&& !REMOVING.has(String(p.number)));' "$HTML" ||
  fail "a removal the board is still carrying out is not hidden from the deck"
awk '/^async function poll\(\)/,/^\}/' "$HTML" | grep -qF 'settleRemovals(seq)' ||
  fail "the poll never hands a confirmed removal back to the board's list, so a card started again stays hidden"
pass "a removal stays gone while the board ends its sessions"

# --- the second tier: putting one back after the grace has been spent ---------
#
# The kinds are recorded *before* the kill, because afterwards there is nothing
# left to read them off — ending the sessions is what removes the card. Record
# after, and the trash entry is always empty and every restore opens a blank
# session beside output the reader can still see.
dismiss_body=$(awk '/def _dismiss\(/,/def _restore_pr\(/' "$SERVER")
printf '%s\n' "$dismiss_body" | grep -qF 'workflow.remember_dismissed(' ||
  fail "a dismissal records nothing, so nothing can be put back"

remember_line=$(printf '%s
' "$dismiss_body" | grep -n 'remember_dismissed' | cut -d: -f1 | head -1)
kill_line=$(printf '%s
' "$dismiss_body" | grep -n 'engine.kill(' | cut -d: -f1 | head -1)
[ -n "$remember_line" ] && [ -n "$kill_line" ] && [ "$remember_line" -lt "$kill_line" ] ||
  fail "the dismissal records its sessions after killing them, so it records nothing"

# Reopened, never started: a restore that minted fresh ids would bring the card
# back attached to empty conversations while the old ones sat unreachable on
# disk — the exact failure `reopen-*` exists to prevent.
awk '/_RESTORE_ACTIONS = /,/}/' "$SERVER" | grep -qF 'reopen-review' ||
  fail "restoring a review starts a new conversation instead of resuming the old one"
awk '/_RESTORE_ACTIONS = /,/}/' "$SERVER" | grep -qF 'reopen-converge' ||
  fail "restoring a converge starts a new conversation instead of resuming the old one"

# Every recorded kind refusing must not spend the entry: that would be the
# removal again, with the way back gone too.
awk '/def _restore_pr\(/,/def _maintain\(/' "$SERVER" | grep -qF 'if not opened:' ||
  fail "a restore that reopened nothing still drops the entry, so the card is gone for good"

grep -qF 'data-pr-restore' "$HTML" ||
  fail "the trash list offers no way to put a pull request back"
awk '/list.innerHTML = items.map/,/^  }).join/' "$HTML" | grep -qF 'if (t.pr)' ||
  fail "a dismissed pull request is drawn as a work card, so its restore never runs"
pass "a dismissed pull request is recorded before the kill and put back by reopening it"

if [[ $fails -eq 0 ]]; then
  echo "OK: the exit waits for silence, and a removal can be undone or put back"
fi
exit $(( fails > 0 ? 1 : 0 ))
