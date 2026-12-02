#!/usr/bin/env bash
# Guard that a link in a session's transcript opens.
#
# The terminal produces two kinds, and they are activated by different code:
#
#   - bare URLs, found by pattern by the web-links addon
#   - marked-up links such as `[#3316](https://…)`, which Claude writes as OSC 8
#     hyperlinks and xterm activates through `options.linkHandler`
#
# With no `linkHandler` set, xterm falls back to its own, which cannot work in
# the board's window: it confirms, then calls `window.open()` with no address and
# assigns the location to the result. The shell hands external URLs to the real
# browser rather than opening a second web view, so that call answers null and
# xterm gives up with a console line. On screen: a dialog that asked, was
# answered, and did nothing — while bare URLs in the same transcript worked,
# because those went through the page's own opener.
#
# So both must route through one opener, and it must not ask anything first:
# answering a modal spends the user gesture the browser requires, and the open
# that follows is refused.
#
# Run standalone:
#
#   bash scripts/tests/board-transcript-links-test.sh
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"

HTML="scripts/board/web/index.html"
XTERM="scripts/board/web/vendor/xterm.js"

status=0
fail() {
  printf 'FAIL: %s\n' "$1" >&2
  status=1
}

[[ -f $HTML ]] || { fail "$HTML is missing"; exit 1; }

grep -qF 'function openTranscriptLink(' "$HTML" ||
  fail "the shared opener is gone; the two kinds of link will drift apart again"

# The hyperlink half. Without this xterm uses its own handler, which is the bug.
grep -qF 'linkHandler: { activate:' "$HTML" ||
  fail "no linkHandler is set, so OSC 8 hyperlinks fall back to xterm's own handler and cannot open in this window"

grep -qF 'linkHandler: { activate: (ev, uri) => openTranscriptLink(uri) }' "$HTML" ||
  fail "the linkHandler does not route through the shared opener"

# The bare-URL half, through the same opener.
grep -qF 'new window.WebLinksAddon.WebLinksAddon((ev, uri) => openTranscriptLink(uri))' "$HTML" ||
  fail "the web-links addon does not route through the shared opener"

# A program can print any URL, and a `javascript:` one would run in the board.
awk '/function openTranscriptLink\(/,/^}/' "$HTML" | grep -qF 'if (safeHref(uri))' ||
  fail "the opener does not check the link's scheme, so a printed javascript: URL could run"

# Nothing may ask first: the modal is what spends the gesture.
awk '/function openTranscriptLink\(/,/^}/' "$HTML" | grep -qF 'confirm(' &&
  fail "the opener confirms before opening, which spends the user gesture and gets the open refused"

# The fallback this exists to avoid, so the guard still means something if the
# vendored copy is ever updated and its default changes.
if [[ -f $XTERM ]]; then
  grep -qF 'Do you want to navigate to' "$XTERM" ||
    echo "  note: vendored xterm no longer carries the confirming default; this guard's reasoning is worth re-reading"
fi

if [[ $status -eq 0 ]]; then
  echo "OK: both kinds of transcript link open through one opener"
fi
exit "$status"
