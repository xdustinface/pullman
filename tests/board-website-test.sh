#!/usr/bin/env bash
# The public site must work from the website directory by itself.
set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

section "static website"
site="$ROOT/website"
if have node "the site scripts cannot be syntax-checked"; then
    node --check "$site/theme.js"
    node --check "$site/site.js"
fi
python3 - "$site" <<'PY'
import sys
from html.parser import HTMLParser
from pathlib import Path
from urllib.parse import urlsplit

site = Path(sys.argv[1])
ids = set()
targets = set()
assets = set()
downloads = set()


class Page(HTMLParser):
    def handle_starttag(self, tag, attrs):
        attrs = dict(attrs)
        if "id" in attrs:
            assert attrs["id"] not in ids, attrs["id"]
            ids.add(attrs["id"])
        if tag == "script":
            assert attrs.get("src"), "Keep the script external"
        assert not any(key.startswith("on") for key in attrs), tag
        for key in ("href", "src", "poster"):
            if key not in attrs:
                continue
            ref = urlsplit(attrs[key])
            if ref.scheme or ref.netloc:
                assert tag == "a" and ref.scheme == "https", attrs[key]
                if "/download/" in ref.path:
                    downloads.add(attrs[key])
            elif ref.path:
                assets.add(ref.path)
            elif ref.fragment:
                targets.add(ref.fragment)


Page().feed((site / "index.html").read_text())
assert downloads == {
    f"https://github.com/xdustinface/pullman/releases/{channel}/{asset}"
    for channel in ("latest/download", "download/nightly")
    for asset in ("Pullman-macOS-arm64.dmg", "Pullman-linux-x86_64.AppImage")
}, downloads
assert not targets - ids, f"Missing destinations: {targets - ids}"
for asset in assets:
    path = (site / asset).resolve()
    assert path.is_relative_to(site.resolve()) and path.is_file() and path.stat().st_size, asset
PY
pass "page links and SVG references resolve and the site includes its own assets"
finish
