#!/usr/bin/env bash
# Guard what the page inserts of GitHub's rendered HTML: only known tags, no attribute the
# board acts on, every tag closed, and a task box clickable only when its marker is found.
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# Written to a file, since bash 3.2 cannot hold these quotes inside `$(...)`.
OUT=$(mktemp)
PKG="$PKG" PYTHONPATH="$BOARD" python3 - >"$OUT" <<'PYSRC' || fail "the cleaner raised"
import os
import re
from html.parser import HTMLParser
from pullman.ghbody import clean, image_url, tasks, tick, opening

PAGE = "https://github.com/o/r/pull/7"
def check(name, ok, got=""):
    print("ok" if ok else f"BAD {got!r}", name, sep="\t")
def same(name, html, want, body=None):
    got = clean(html, PAGE, body)
    check(name, got == want, got)

class Tags(HTMLParser):
    """Every tag and attribute in some HTML, and whether it closes what it opens in order."""
    def __init__(self, html):
        super().__init__()
        self.tags, self.attrs, self.open, self.ok = set(), set(), [], True
        self.feed(html); self.close()
        self.ok = self.ok and not self.open
    def handle_starttag(self, tag, attrs):
        self.tags.add(tag); self.attrs |= {k for k, _ in attrs}
        if tag not in ("br", "hr", "img", "input", "wbr"):
            self.open.append(tag)
    def handle_endtag(self, tag):
        self.ok = self.ok and bool(self.open) and self.open.pop() == tag

same("a fold, a table and a rule are kept",
     '<details open=""><summary><b>S</b></summary><table><tr><td align="right" colspan="2">1</td></tr></table></details><hr>',
     '<details open><summary><b>S</b></summary><table><tr><td align="right" colspan="2">1</td></tr></table></details><hr>')
same("an unknown tag is dropped and its text kept", '<g-emoji alias="warning">!</g-emoji>', "!")
same("text and attributes stay escaped", '<p title="x">&lt;script&gt; &amp; "q"</p>', "<p>&lt;script&gt; &amp; &quot;q&quot;</p>")
same("GitHub's classes are prefixed and the board's own are not let through",
     '<span class="pl-k chip rbtn">x</span>', '<span class="gh-pl-k">x</span>')
same("a snippet's line number becomes text",
     '<table><tr><td data-line-number="92" class="blob-num"></td></tr></table>',
     '<table><tr><td class="gh-blob-num">92</td></tr></table>')
SUGGESTION = ('<div class="my-2 border js-suggested-changes-blob diff-view" id=""><div class="f6 p-2">Suggested change</div><div class="blob-wrapper data"><table><tbody>'
     '<tr><td class="blob-num blob-num-deletion" data-line-number="69"></td><td class="px-2 blob-code-inner blob-code-deletion js-blob-code-deletion blob-code-marker-deletion">    a: <span class="pl-kos x x-first">b</span></td></tr>'
     '<tr><td class="blob-num blob-num-addition" data-line-number="69"></td><td class="px-2 blob-code-inner blob-code-addition js-blob-code-addition blob-code-marker-addition">    a: <span class="x x-last">c</span></td></tr>'
     '</tbody></table></div></div>')
same("a suggested change keeps its box, its lines' sides and its changed words", SUGGESTION,
     '<div class="gh-js-suggested-changes-blob"><div>Suggested change</div><div class="gh-blob-wrapper"><table><tbody>'
     '<tr><td class="gh-blob-num gh-blob-num-deletion">69</td><td class="gh-blob-code-inner gh-blob-code-deletion gh-blob-code-marker-deletion">    a: <span class="gh-pl-kos gh-x">b</span></td></tr>'
     '<tr><td class="gh-blob-num gh-blob-num-addition">69</td><td class="gh-blob-code-inner gh-blob-code-addition gh-blob-code-marker-addition">    a: <span class="gh-x">c</span></td></tr>'
     '</tbody></table></div></div>')
same("an outdated one that only deletes an empty line keeps its row",
     '<table><tr><td class="blob-num blob-num-hidden" data-line-number="\u00b7"></td><td class="blob-code-inner blob-code-marker-deletion"></td></tr></table>',
     '<table><tr><td class="gh-blob-num gh-blob-num-hidden"></td><td class="gh-blob-code-inner gh-blob-code-marker-deletion"></td></tr></table>')
same("a class that only resembles a kept one is dropped", '<p class="xx x-first js-suggested-changes js-other">t</p>', "<p>t</p>")
styles = open(os.path.join(os.environ["PKG"], "web/board.css")).read()
for name in sorted(set(re.findall(r"gh-(?:js|blob|x)[\w-]*", clean(SUGGESTION, PAGE)))):
    check(f"the stylesheet draws {name}", re.search(rf"\.{name}(?![\w-])", styles))
same("a diagram keeps its source and loses its spinner",
     '<pre>graph</pre><span class="js-render-enrichment-loader"><span>Loading</span></span>', "<pre>graph</pre>")

A = ' target="_blank" rel="noopener noreferrer"'
same("a relative link points at GitHub", '<a href="/o/r/commit/abc">c</a>', f'<a href="https://github.com/o/r/commit/abc"{A}>c</a>')
same("a footnote links to the pull request, not into the board", '<a href="#fn-1">1</a>', f'<a href="{PAGE}#fn-1"{A}>1</a>')
same("a link to this repo's pull request opens in the board", '<a href="https://github.com/o/r/pull/9">#9</a>',
     f'<a href="https://github.com/o/r/pull/9"{A} data-mention="9">#9</a>')
same("one to another repo does not", '<a href="https://github.com/o/r2/pull/9">x</a>', f'<a href="https://github.com/o/r2/pull/9"{A}>x</a>')
for url in ("javascript:alert(1)", "JaVaScRiPt:alert(1)", " javascript:alert(1)", "java&#9;script:alert(1)",
            "&#106;avascript:alert(1)", "data:text/html,x", "vbscript:x", "http://[bad", ""):
    got = clean(f'<a href="{url}">go</a>', PAGE)
    check(f"the link {url!r} is text or harmless", "go" in got and not re.search(r'href="(?!https?://)', got), got)

CAMO = "https://camo.githubusercontent.com/a"
same("an image from GitHub is kept with its size", f'<img src="{CAMO}" alt="x" height="32" width="9px" style="top:0" onerror="x()">',
     f'<img src="{CAMO}" alt="x" height="32">')
same("one from anywhere else is a link", '<img src="https://evil.test/a.png" alt="pic">', f'<a href="https://evil.test/a.png"{A}>pic</a>')
same("a themed picture sends one image per theme",
     f'<picture><source media="(prefers-color-scheme: dark)" srcset="{CAMO}d"><source media="(prefers-color-scheme: light)" srcset="{CAMO}l"><img src="{CAMO}l" alt=""></picture>',
     f'<img class="gh-day" src="{CAMO}l" alt=""><img class="gh-night" src="{CAMO}d" alt="">')
same("a video is a link", '<video src="https://github.com/user-attachments/assets/1">no</video>', f'<a href="https://github.com/user-attachments/assets/1"{A}>video</a>')
for url in ("https://camo.githubusercontent.com.evil.test/a", "http://camo.githubusercontent.com/a",
            "https://x@camo.githubusercontent.com/a", "//camo.githubusercontent.com/a", "https://[bad", None):
    check(f"{url!r} is no GitHub image", image_url(url) == "", image_url(url))

HOSTILE = [
    "<script>alert(1)</script>", "<style>*{display:none}</style>", "<svg><a href='/x'>s</a></svg>", "<iframe src='/'></iframe>",
    "<form action='/api/pr/merge'><button data-merge='7'>Merge</button></form>", "<p onclick='x()' style='position:fixed' id='toast'>p</p>",
    "<b data-merge='7' data-todo='1' data-pv-act='park' data-ghtask='0' data-mention='7' data-body='x' name='n'>b</b>",
    "</div></div><div class='board'>out", "<td>cell</td><tr><td>row", "<b><i>x</b></i>", "<a href='/a'><a href='/b'>n</a></a>",
    "<input type='checkbox' checked>", "<input type='text' value='x'>", "<svg><p>never closed", "<![if x]><p>y</p>", "<![bad", "<p", "<!--", "&#x0;&bogus;",
]
bad = []
for html in HOSTILE:
    got = clean(html, PAGE, "- [ ] x")
    seen = Tags(got)
    if seen.tags & {"script", "style", "svg", "iframe", "form", "button", "input"} or not seen.ok \
            or seen.attrs - {"href", "target", "rel"} or ("<td" in got and "<table" not in got) or got.count("<a ") > 1:
        bad.append((html, got))
check("hostile or broken markup leaves no script, control, stray tag or attribute", not bad, bad)

def marks(body):
    return "".join("x" if on else "_" for _, on in tasks(body))
for name, body, want in (
    ("every list kind has boxes", "- [ ] a\n* [x] b\n+ [X] c\n1. [ ] d\n2) [x] e", "_xx_x"),
    ("nested, quoted and empty ones count", "- a\n  - [x] b\n> - [ ] c\n- [ ]", "x__"),
    ("a fence hides its markers", "```md\n- [ ] a\n```\n- [x] b\n~~~\n- [ ] c", "x"),
    ("a longer fence ends only at its own length", "````\n```\n- [ ] a\n````\n- [x] b", "x"),
    ("a comment hides its markers", "<!-- one\n- [ ] a\n-->\n- [x] b\n<!-- open\n- [ ] c", "x"),
    ("a comment in a code span hides nothing", "`<!--`\n- [ ] a\n`-->`", "_"),
    ("a link and a plain bracket are no box", "- [x](u)\n- [y] b\n[ ] c\n-[ ] d", ""),
):
    check(name, marks(body) == want, marks(body))

CI = "Start it:\r\n\r\n- [ ] <!-- ci:once --> **Once**\r\n- [x] <!-- ci:auto --> **Always** \r\n"
check("a tick changes one character and keeps the line endings",
      tick(CI, 0, True) == CI.replace("[ ]", "[x]") and tick(CI, 1, False) == CI.replace("[x]", "[ ]"), tick(CI, 0, True))
try:
    tick(CI, 2, True)
    check("a box that is not there is an error", False)
except IndexError:
    check("a box that is not there is an error", True)

def box(on):
    return f'<li class="task-list-item"><input type="checkbox" disabled="" class="task-list-item-checkbox"{" checked" if on else ""}> a</li>'
def live(html, body):
    got = clean(html, PAGE, body)
    return got.count("data-ghtask"), got.count("disabled")
check("matching boxes are clickable", live(box(0) + box(1), "- [ ] a\n- [x] a") == (2, 0))
check("they are not for a viewer who may not edit", live(box(0), None) == (0, 1))
check("nor when the source holds another number of them", live(box(0), "- [ ] a\n- [ ] b") == (0, 1))
check("nor when one is in another state", live(box(0) + box(1), "- [x] a\n- [ ] a") == (0, 2))
check("a box keeps its tick", 'data-ghtask="1"' in clean(box(0) + box(1), PAGE, "- [ ] a\n- [x] a").split("checked")[1])

for name, html, want in (
    ("the first paragraph under a heading", "<h2>Summary</h2>\n<p dir='auto'>One  <b>two</b>\nthree.</p><p>Four.</p>", "One two three."),
    ("code is kept and links are only their words", "<p>Use <code>a &lt; b</code>, see <a href='/x'>#1</a></p>", "Use <code>a &lt; b</code>, see #1"),
    ("markup in text stays text", "<p>&lt;img src=x onerror=alert(1)&gt;</p>", "&lt;img src=x onerror=alert(1)&gt;"),
    ("a picture alone is no opening", "<p><a href='/x'><img src='y' alt='badge'></a></p><p>Text.</p>", "Text."),
    ("nor is what it closes", "<p>Fixes <a href='/x'>#12</a>, closes a/b#3.</p><p>Text.</p>", "Text."),
    ("nor where it was picked from", "<p>(cherry picked from commit <a><tt>d4a7745</tt></a>)</p>", ""),
    ("a sentence about a fix is", "<p>Fixes #12 by waiting longer.</p>", "Fixes #12 by waiting longer."),
    ("a list, a quote, a fold and an alert are passed over",
     "<ul><li><p>a</p></li></ul><blockquote><p>b</p></blockquote><details><p>c</p></details><div><p>d</p></div><p>e</p>", "e"),
    ("an empty description has none", "", ""),
    ("nor has a malformed one", "<p>a<![x", ""),
):
    check(f"opening: {name}", opening(html) == want, opening(html))
long = opening("<p>" + "word " * 200 + "</p>")
check("opening: a long one is cut at a word", len(long) <= 401 and long.endswith("word\u2026"), long[-20:])
PYSRC
while IFS=$'\t' read -r verdict name; do
    [ "$verdict" = ok ] && pass "$name" || fail "$name ($verdict)"
done <"$OUT"

finish
