"""GitHub's rendering of a comment made safe for the page, and the task boxes in its source.

GitHub sanitises `bodyHTML` for its own page, not for this one. Here a `data-*` attribute is a
live button and a stray closing tag leaves the comment's card, so every tag is rebuilt from an
allowlist.
"""

from __future__ import annotations

import re
from html import escape
from html.parser import HTMLParser
from urllib.parse import urljoin, urlsplit

# The hosts images come from. The server's Content-Security-Policy allows the same ones.
IMAGE_HOSTS = (
    "avatars.githubusercontent.com",
    "camo.githubusercontent.com",
    "private-user-images.githubusercontent.com",
    "raw.githubusercontent.com",
    "user-images.githubusercontent.com",
    "github.com",
    "github.githubassets.com",
)

_TEXT_TAGS = (
    "a abbr b blockquote br cite code dd del details div dl dt em h1 h2 h3 h4 h5 h6 hr i ins kbd "
    "li ol p pre q s samp section small span strong sub summary sup table tbody td tfoot th thead "
    "tr tt u ul var wbr"
)
_TAGS = frozenset(_TEXT_TAGS.split())
_VOID = frozenset(
    [
        "area",
        "base",
        "br",
        "col",
        "embed",
        "hr",
        "img",
        "input",
        "link",
        "meta",
        "source",
        "track",
        "wbr",
    ]
)
# In a cell of the page's own table, one of these on its own would close that cell.
_TABLE_PARTS = frozenset(["tbody", "td", "tfoot", "th", "thead", "tr"])
# Dropped with everything inside.
_DROPPED = frozenset(
    [
        "button",
        "embed",
        "form",
        "iframe",
        "math",
        "noscript",
        "object",
        "script",
        "select",
        "style",
        "svg",
        "template",
        "textarea",
        "title",
        "video",
        "audio",
    ]
)
# GitHub's spinner for a diagram it draws with its own scripts.
_LOADER = "js-render-enrichment-loader"
# GitHub's classes that `board.css` styles, each kept with a `gh-` prefix so that a comment
# cannot borrow one of the board's own.
_CLASSES = re.compile(
    r"pl-[a-z0-9]{1,4}|blob-[a-z-]{1,30}|markdown-alert(?:-[a-z]{1,12})?|task-list-item"
    r"|contains-task-list|footnotes|sr-only|Box|Box-header|js-suggested-changes-blob|x"
)
# The plain attributes kept on any tag, each with the values it may hold.
_ATTRS = {
    "align": re.compile(r"left|right|center"),
    "dir": re.compile(r"auto|ltr|rtl"),
    "colspan": re.compile(r"\d{1,3}"),
    "rowspan": re.compile(r"\d{1,3}"),
    "start": re.compile(r"\d{1,9}"),
}
_SIZE = re.compile(r"\d{1,4}%?")
_LINK = re.compile(r"(?:https?://|mailto:)", re.I)

# The longest opening `opening` returns. The popup shows four lines of it.
_OPENING_MAX = 400
# A paragraph that only says what the pull request closes or where it was picked from.
_BOOKKEEPING = re.compile(
    r"(?:(?:close[sd]?|fix(?:e[sd])?|resolve[sd]?|part of|refs?):? [^ ]{0,200}#\d+[ ,.]*)+"
    r"|\(cherry picked from commit \w+\)",
    re.I,
)

_BULLET = r"(?:[-+*]|\d{1,9}[.)])[ \t]+"
# The parts of a body where a task marker is only text: fences, HTML comments and code spans.
_LITERAL = re.compile(
    rf"^[ \t>]*(?:{_BULLET})*(?P<fence>`{{3,}}|~{{3,}})[^\n]*"
    r"(?:\n(?:.*?^[ \t>]*(?P=fence)[`~]*[ \t]*\r?$|.*\Z)|\Z)"
    r"|<!--(?:.*?-->|.*\Z)"
    r"|(?<!`)(?P<tick>`+)(?!`)[^\n]*?(?<!`)(?P=tick)(?!`)",
    re.M | re.S,
)
_TASK = re.compile(rf"^(?:[ \t]|>)*(?:{_BULLET})+\[([ xX])\](?=\s|\Z)", re.M)


def tasks(body: str) -> list[tuple[int, bool]]:
    """Returns each task box of a markdown body: its mark's offset and whether it is ticked."""
    plain = _LITERAL.sub(lambda m: re.sub(r"[^\n]", "\0", m[0]), body)
    return [(m.start(1), m[1] != " ") for m in _TASK.finditer(plain)]


def tick(body: str, index: int, checked: bool) -> str:
    """Returns `body` with its task box number `index` ticked or cleared, and nothing else changed.

    Raises IndexError when the body has no such box.
    """
    at = tasks(body)[index][0]
    return body[:at] + ("x" if checked else " ") + body[at + 1 :]


def image_url(url: object) -> str:
    """Returns `url` when it is an https image on one of GitHub's hosts, else ""."""
    text = str(url or "")
    try:
        parts = urlsplit(text)
    except ValueError:
        return ""
    return text if parts.scheme == "https" and parts.netloc in IMAGE_HOSTS else ""


class _Cleaner(HTMLParser):
    """Rebuilds a fragment from allowed tags, closing every tag it opens."""

    def __init__(self, page: str) -> None:
        super().__init__(convert_charrefs=True)
        self.page = page
        self.out: list[str] = []
        # Where each task box sits in `out`, and whether it is ticked.
        self.boxes: list[tuple[int, bool]] = []
        self._open: list[str] = []
        self._skipping: list[str] = []
        # The light and dark sources of the <picture> being read.
        self._sources: dict[str, str] = {}

    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        found = {name: value or "" for name, value in attrs}
        classes = found.get("class", "").split()
        if self._skipping:
            if tag not in _VOID:
                self._skipping.append(tag)
            return
        if tag in _DROPPED or _LOADER in classes:
            if tag in ("video", "audio"):
                self._link(found.get("src", ""), tag)
            if tag not in _VOID:
                self._skipping.append(tag)
        elif tag == "picture":
            self._sources = {}
        elif tag == "source":
            scheme = re.search(r"prefers-color-scheme:\s*(light|dark)", found.get("media", ""))
            src = image_url((found.get("srcset", "").split() or [""])[0])
            if scheme and src:
                self._sources[scheme[1]] = src
        elif tag == "img":
            self._image(found)
        elif tag == "input":
            if "task-list-item-checkbox" in classes:
                self.boxes.append((len(self.out), "checked" in found))
                self.out.append("")
        elif tag in _TAGS:
            self._element(tag, found, classes)

    def _element(self, tag: str, found: dict[str, str], classes: list[str]) -> None:
        if tag in _TABLE_PARTS and "table" not in self._open:
            return
        attrs = ""
        if tag == "a":
            # A link inside a link would end the outer one.
            attrs = "" if "a" in self._open else self._href(found.get("href", ""))
            if not attrs:
                return
        kept = " ".join(f"gh-{c}" for c in classes if _CLASSES.fullmatch(c))
        if kept:
            attrs += f' class="{kept}"'
        for name, shape in _ATTRS.items():
            if name in found and shape.fullmatch(found[name]):
                attrs += f' {name}="{found[name]}"'
        if tag == "details" and "open" in found:
            attrs += " open"
        self.out.append(f"<{tag}{attrs}>")
        if tag not in _VOID:
            self._open.append(tag)
        # GitHub's stylesheet draws a snippet's line numbers from this attribute.
        line = found.get("data-line-number", "")
        if tag == "td" and line.isdecimal():
            self.out.append(line)

    def handle_startendtag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        self.handle_starttag(tag, attrs)
        if tag not in _VOID:
            self.handle_endtag(tag)

    def handle_endtag(self, tag: str) -> None:
        if self._skipping:
            if tag in self._skipping:
                while self._skipping.pop() != tag:
                    pass
            return
        if tag == "picture":
            self._sources = {}
        if tag in self._open:
            while (last := self._open.pop()) != tag:
                self.out.append(f"</{last}>")
            self.out.append(f"</{tag}>")

    def handle_data(self, data: str) -> None:
        if not self._skipping:
            self.out.append(escape(data))

    def _href(self, url: str) -> str:
        """Returns a link's attributes, or "" for a URL that may not become one."""
        try:
            # Relative to the pull request, since a bare `#note` would change the board's view.
            full = urljoin(self.page, url.strip())
        except ValueError:
            return ""
        if not url.strip() or not _LINK.match(full):
            return ""
        attrs = f' href="{escape(full)}" target="_blank" rel="noopener noreferrer"'
        repo = self.page.rsplit("/pull/", 1)[0]
        mention = re.fullmatch(rf"{re.escape(repo)}/(?:issues|pull)/(\d+)", full, re.I)
        return attrs + (f' data-mention="{mention[1]}"' if mention else "")

    def _link(self, url: str, text: str) -> None:
        attrs = "" if "a" in self._open else self._href(url)
        self.out.append(f"<a{attrs}>{escape(text)}</a>" if attrs else escape(text))

    def _image(self, found: dict[str, str]) -> None:
        alt = found.get("alt", "")
        plain = image_url(found.get("src"))
        light = self._sources.get("light") or plain
        dark = self._sources.get("dark") or plain
        if not light or not dark:
            self._link(found.get("src", ""), alt or "image")
            return
        size = "".join(
            f' {name}="{found[name]}"'
            for name in ("width", "height")
            if _SIZE.fullmatch(found.get(name, ""))
        )
        # The board has its own day and night switch, so both are sent and the theme picks one.
        shown = [(light, "")] if light == dark else [(light, "gh-day"), (dark, "gh-night")]
        for src, theme in shown:
            kind = f' class="{theme}"' if theme else ""
            self.out.append(f'<img{kind} src="{escape(src)}" alt="{escape(alt)}"{size}>')

    def result(self, states: list[bool] | None) -> str:
        """Returns the rebuilt HTML, its boxes clickable only when `states` matches them."""
        live = states is not None and states == [checked for _, checked in self.boxes]
        for index, (at, checked) in enumerate(self.boxes):
            mark = " checked" if checked else ""
            use = f' data-ghtask="{index}"' if live else " disabled"
            self.out[at] = f'<input type="checkbox" aria-label="Task"{mark}{use}>'
        return "".join(self.out + [f"</{tag}>" for tag in reversed(self._open)])


def clean(rendered: str, page: str, body: str | None = None) -> str:
    """Returns GitHub's `rendered` HTML of a comment on the pull request at `page`, made safe.

    `body` is the comment's markdown when the viewer may edit it. Its task boxes are clickable
    only if they match the rendered ones in number, order and state.
    """
    cleaner = _Cleaner(page)
    try:
        cleaner.feed(rendered)
        cleaner.close()
    except AssertionError:
        # `HTMLParser` raises this on a malformed `<![` section.
        return f"<p>{escape(re.sub(r'<[^>]*>', '', rendered))}</p>"
    return cleaner.result(None if body is None else [checked for _, checked in tasks(body)])


class _Opening(HTMLParser):
    """Finds the first paragraph that is prose, outside any list, quote, fold or alert."""

    def __init__(self) -> None:
        super().__init__(convert_charrefs=True)
        self.found = ""
        self._open: list[str] = []
        # The paragraph being read, as pieces of text and whether each is code.
        self._parts: list[tuple[str, bool]] = []

    def handle_starttag(self, tag: str, _attrs: list[tuple[str, str | None]]) -> None:
        if tag == "br":
            self.handle_data(" ")
        if tag not in _VOID:
            self._open.append(tag)

    def handle_endtag(self, tag: str) -> None:
        if tag not in self._open:
            return
        if self._open == ["p"] and not self.found:
            self._finish()
        while self._open.pop() != tag:
            pass

    def handle_data(self, data: str) -> None:
        if self._open[:1] == ["p"] and not self.found:
            self._parts.append((data, "code" in self._open))

    def _finish(self) -> None:
        parts, self._parts = self._parts, []
        text = " ".join("".join(t for t, _ in parts).split())
        if not text or _BOOKKEEPING.fullmatch(text):
            return
        out, left = [], _OPENING_MAX
        for piece, code in parts:
            shown = re.sub(r"\s+", " ", piece)
            cut = len(shown) > left
            if cut:
                shown = shown[:left].rsplit(" ", 1)[0] + "\u2026"
            left -= len(shown)
            out.append(f"<code>{escape(shown)}</code>" if code else escape(shown))
            if cut:
                break
        self.found = "".join(out).strip()


def opening(rendered: str) -> str:
    """Returns the first paragraph of GitHub's `rendered` HTML, or "" when it has none.

    It is escaped text with `<code>` as its only tag, so it holds no link and no image.
    """
    finder = _Opening()
    try:
        finder.feed(rendered)
        finder.close()
    except AssertionError:
        # `HTMLParser` raises this on a malformed `<![` section.
        return ""
    return finder.found
