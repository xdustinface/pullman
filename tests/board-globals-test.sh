#!/usr/bin/env bash
# Guard that the board page declares every global it reads, and reports the ones
# it does not.
#
# Reading an undeclared identifier in JavaScript throws a ReferenceError, and on
# this page that is close to invisible: the throw kills the one function it
# happens in while everything around it keeps working, and inside an `async`
# function it becomes a rejected promise that never reaches the console at all.
#
# That is not hypothetical. `PRVIEW_REVIVED` was read in `showNoSession` and
# declared nowhere, so opening a pull request whose session had been reclaimed
# tore the terminal down, threw before rebuilding anything, and left an empty
# pane that swallowed every keystroke typed into it without a word. The board
# looked healthy throughout.
#
# Two things are checked, because either alone leaves the hole open:
#
#   1. Every one of the page's own state globals is declared before use. The
#      page names them in upper snake case, which is what makes this checkable
#      without parsing the whole file.
#   2. The page installs handlers for `error` and `unhandledrejection`, so an
#      escaped throw is shown rather than swallowed.
#
# Run standalone:
#
#   bash tests/board-globals-test.sh
set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# The page's source to check, every file as one text. Takes a path so the guard
# itself can be checked against a copy of a version known to be broken, which is
# the only way to know it catches anything rather than passing everything.
HTML="${1:-$PAGE_SRC}"

[[ -f $HTML ]] || { fail "$HTML is missing"; finish; }

# The scan lives in Python because the check is "used but never declared", which
# needs two passes over the same text and a set difference — unreadable in shell
# and, with BSD grep, not reliably expressible at all.
if HTML="$HTML" python3 <<'PY'
import os
import re
import sys

path = os.environ["HTML"]
src = open(path, encoding="utf-8").read()

# Comments only. String literals are deliberately left in: stripping them needs a
# real tokenizer (the page is full of template literals carrying `${}` markup),
# and a half-correct one silently swallows whole regions of the file, which is
# how an earlier attempt at this reported the declarations themselves missing.
code = re.sub(r"<!--.*?-->", "", src, flags=re.S)
code = re.sub(r"/\*.*?\*/", "", code, flags=re.S)
code = re.sub(r"(?m)//.*$", "", code)

# The page's own state, by its naming convention. Anchored to these prefixes
# rather than to every upper-case word so that prose, HTTP verbs and real
# browser globals cannot be mistaken for it.
PREFIXES = (
    "PRVIEW",
    "TERM",
    "LOG",
    "PAL",
    "STATE",
    "SCRIPT_ERRORS",
    "TOAST",
    "BACKLOG",
    "TODO",
    "WORK",
)
pattern = r"\b((?:%s)[A-Z0-9_]*)\b" % "|".join(PREFIXES)

used = set(re.findall(pattern, code))
declared = set(re.findall(r"\b(?:let|const|var)\s+" + pattern, code))
# A `for (const TERM_X of ...)` and a destructured binding declare too.
declared |= set(re.findall(r"\b(?:let|const|var)\s*[({][^)}]*?" + pattern, code))

missing = sorted(used - declared)

status = 0
if missing:
    print("FAIL: read but never declared in %s:" % path, file=sys.stderr)
    for name in missing:
        line = next((i for i, l in enumerate(code.splitlines(), 1) if name in l), "?")
        print("  %s (first read around line %s)" % (name, line), file=sys.stderr)
    print(
        "  An undeclared read throws a ReferenceError and, inside an async\n"
        "  function, is never reported. Declare it with the other page state.",
        file=sys.stderr,
    )
    status = 1

for event in ("error", "unhandledrejection"):
    if 'addEventListener("%s"' % event not in code:
        print(
            'FAIL: %s installs no window "%s" handler, so an escaped throw is '
            "silent" % (path, event),
            file=sys.stderr,
        )
        status = 1

sys.exit(status)
PY
then
    pass "every page global is declared, and script errors are reported"
else
    fail "the page reads an undeclared global or swallows script errors"
fi

finish
