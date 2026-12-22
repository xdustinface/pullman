#!/usr/bin/env bash
# The public site must work from `website/public` by itself.
set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

section "static website"
website="$ROOT/website"
if have node "the site scripts cannot be checked"; then
    for script in "$website"/public/*.js "$website"/demo/*.js; do
        node --check "$script"
    done
    pass "the site scripts parse"
fi
python3 - "$website" <<'PY'
import gzip
import json
import re
import sys
from html.parser import HTMLParser
from pathlib import Path
from urllib.parse import urlsplit

website = Path(sys.argv[1])
site = (website / "public").resolve()


class Page(HTMLParser):
    def __init__(self, name):
        super().__init__()
        self.ids, self.targets, self.assets, self.downloads, self.screens = (set() for _ in range(5))
        self.feed((site / name).read_text())
        assert not self.targets - self.ids, f"Missing destinations: {self.targets - self.ids}"
        for asset in self.assets:
            path = (site / asset).resolve()
            assert path.is_relative_to(site) and path.is_file() and path.stat().st_size, asset

    def handle_starttag(self, tag, attrs):
        attrs = dict(attrs)
        if "id" in attrs:
            assert attrs["id"] not in self.ids, attrs["id"]
            self.ids.add(attrs["id"])
        if tag == "script":
            assert attrs.get("src"), "Keep the script external"
        if tag == "app-screen":
            self.screens.add(attrs["name"])
        assert not any(key.startswith("on") for key in attrs), tag
        for key in ("href", "src", "poster", "aria-controls", "aria-labelledby"):
            if key not in attrs:
                continue
            ref = urlsplit(attrs[key])
            if key.startswith("aria-"):
                self.targets.add(attrs[key])
            elif ref.scheme or ref.netloc:
                canonical = attrs.get("rel") == "canonical"
                assert (tag == "a" or canonical) and ref.scheme == "https", attrs[key]
                if "/download/" in ref.path:
                    self.downloads.add(attrs[key])
            elif ref.path:
                self.assets.add(ref.path)
            elif ref.fragment:
                self.targets.add(ref.fragment)


page = Page("index.html")
assert page.downloads == {
    f"https://github.com/xdustinface/pullman/releases/{channel}/{asset}"
    for channel in ("latest/download", "download/nightly")
    for asset in ("Pullman-macOS-arm64.dmg", "Pullman-linux-x86_64.AppImage")
}, page.downloads

# The screens are markup in a compressed file, so nobody reads them in a review.
class Screen(HTMLParser):
    def handle_starttag(self, tag, attrs):
        assert tag not in ("base", "embed", "iframe", "meta", "object", "script", "style"), tag
        for key, value in attrs:
            assert not key.startswith("on"), (tag, key)
            assert key not in ("action", "data", "formaction", "ping", "poster", "src", "srcset", "xlink:href"), (tag, key)
            assert key != "href" or value.startswith(("#", "https://github.com/acme/")), value
            assert key != "style" or "url(" not in value, value

    handle_startendtag = handle_starttag


pack = json.loads(gzip.decompress((site / "screens.pack").read_bytes()))
for screen in pack["screens"].values():
    Screen().feed(screen)
    assert not re.search(r"/Users/|/home/", screen)
for style in pack["styles"]:
    assert "url(" not in style and "@import" not in style

dive = (site / "dive.js").read_text()
named = page.screens | set(re.findall(r'screen: "([\w-]+)"', dive))
named |= set(re.findall(r'setAttribute\("name", "([\w-]+)"\)', (site / "site.js").read_text()))
assert named == set(pack["screens"]), named ^ set(pack["screens"])

boards = set(re.findall(r'board: "([\w-]+)"', dive))
bright = set(re.findall(r'"([\w-]+)"', re.search(r"const BRIGHT = \[(.*?)\]", dive)[1]))
pictures = {f"{board}-night" for board in boards} | {f"{board}-day" for board in bright}
assert pictures == {path.stem for path in (site / "media/wall").glob("*.webp")}, pictures
PY
pass "links, assets and downloads resolve, and the screens are complete and hold nothing that runs or loads"
finish
