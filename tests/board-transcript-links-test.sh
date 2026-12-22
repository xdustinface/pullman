#!/usr/bin/env bash
# Guard that a link in a session's transcript opens. Bare URLs (the web-links
# addon) and OSC 8 hyperlinks (`options.linkHandler`) route through one opener.
# xterm's default handler cannot open in the board's window, and a confirm
# first would spend the user gesture the open needs.
set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

HTML="$PAGE_SRC"
XTERM="$PKG/web/vendor/xterm.js"

[[ -f $HTML ]] || { fail "$HTML is missing"; finish; }

grep -qF 'function openTranscriptLink(' "$HTML" ||
  fail "the shared opener is gone, so the two kinds of link can drift apart"

grep -qF 'linkHandler: { activate:' "$HTML" ||
  fail "no linkHandler is set, so OSC 8 hyperlinks fall back to xterm's own handler and cannot open in this window"

grep -qF 'linkHandler: { activate: (ev, uri) => openTranscriptLink(uri, ev) }' "$HTML" ||
  fail "the linkHandler does not route through the shared opener"

grep -qF 'new window.WebLinksAddon.WebLinksAddon((ev, uri) => openTranscriptLink(uri, ev))' "$HTML" ||
  fail "the web-links addon does not route through the shared opener"

# A program can print any URL, and a `javascript:` one would run in the board.
awk '/function openTranscriptLink\(/,/^}/' "$HTML" | contains -F 'if (safeHref(uri))' ||
  fail "the opener does not check the link's scheme, so a printed javascript: URL could run"

awk '/function openTranscriptLink\(/,/^}/' "$HTML" | contains -F 'confirm(' &&
  fail "the opener confirms before opening, which spends the user gesture and gets the open refused"

# Notes when the vendored xterm's default changes, so this guard can be revisited.
if [[ -f $XTERM ]]; then
  grep -qF 'Do you want to navigate to' "$XTERM" ||
    echo "  note: vendored xterm no longer carries the confirming default; this guard's reasoning is worth re-reading"
fi

[ "$FAILURES" -eq 0 ] && pass "both kinds of transcript link open through one opener"
finish
