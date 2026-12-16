#!/usr/bin/env bash
# Guard that the page declares every upper-snake-case state global it reads,
# and installs `error` and `unhandledrejection` handlers. An undeclared read
# throws, and inside an `async` function nothing reports it.
set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# Takes a path so the guard can be checked against a known-broken copy.
HTML="${1:-$PAGE_SRC}"

[[ -f $HTML ]] || { fail "$HTML is missing"; finish; }

if HTML="$HTML" python3 <<'PY'
import os
import re
import sys

path = os.environ["HTML"]
src = open(path, encoding="utf-8").read()

# Comments only. Stripping string literals would need a real tokenizer.
code = re.sub(r"<!--.*?-->", "", src, flags=re.S)
code = re.sub(r"/\*.*?\*/", "", code, flags=re.S)
code = re.sub(r"(?m)//.*$", "", code)

# Prefixes rather than every upper-case word, so prose and browser globals never match.
PREFIXES = (
    "PRVIEW",
    "TERM",
    "LOG",
    "PAL",
    "PEOPLE",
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

# The toast names what went wrong and where. WebKit's stack lists only frames, so the
# message has to be added, and a stack that already starts with it is not doubled.
if OUT=$(page_js - 2>&1 <<'JS'
const toasts = [];
toast = text => toasts.push(text);
console.error = () => {};
const webkit = new TypeError("undefined is not an object (evaluating 'a.b')");
webkit.stack = "dimensions@http://x/xterm.js:1:10\nsyncScrollArea@http://x/xterm.js:1:20\nanon@http://x/a.js:1:1";
reportScriptError(webkit);
const chrome = new TypeError("Cannot read properties of undefined (reading 'b')");
chrome.stack = "TypeError: Cannot read properties of undefined (reading 'b')\n    at get dimensions (x:1:10)\n    at syncScrollArea (x:1:20)\n    at anon (x:1:1)";
reportScriptError(chrome);
reportScriptError("a bare string");
const want = [
  "undefined is not an object (evaluating 'a.b') dimensions@http://x/xterm.js:1:10 syncScrollArea@http://x/xterm.js:1:20",
  "TypeError: Cannot read properties of undefined (reading 'b')     at get dimensions (x:1:10)     at syncScrollArea (x:1:20)",
  "a bare string",
];
want.forEach((text, i) => {
  const got = toasts[i] || "";
  console.log(got.endsWith(`stopped working: ${text}`) ? `ok ${i}` : `FAIL ${i}: ${got}`);
});
JS
) && printf '%s\n' "$OUT" | contains '^ok 2' && ! printf '%s\n' "$OUT" | contains 'FAIL\|Error'; then
    pass "a script error's toast carries its message and its first frames"
else
    fail "a script error's toast drops its message or its frames: $OUT"
fi

finish
