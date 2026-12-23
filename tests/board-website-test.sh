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
    node --input-type=module - "$website/worker.mjs" <<'JS'
import assert from "node:assert/strict";
import { pathToFileURL } from "node:url";

const { default: worker } = await import(pathToFileURL(process.argv[2]));
const film = new Uint8Array(6_000_000).map((_, i) => i % 251);
let file = () => new Response("Try again", { status: 503 });
const ASSETS = { fetch: async () => file() };
const ask = async headers => {
  const answer = await worker.fetch(new Request("https://example.org/media/tour.mp4", { headers }), { ASSETS });
  const body = new Uint8Array(await answer.arrayBuffer());
  return [answer.status, answer.headers.get("Content-Range"), body.length, body[0]];
};
assert.equal((await ask({ Range: "bytes=0-1" }))[0], 503, "An error is passed on and not kept as the film");
file = () => new Response(film, { headers: { ETag: '"new"', "Content-Type": "video/mp4" } });
for (const [headers, answer] of [
  [{}, [200, null, 6_000_000, 0]],
  [{ Range: "bytes=0-1" }, [206, "bytes 0-1/6000000", 2, 0]],
  [{ Range: "bytes=1000-1999" }, [206, "bytes 1000-1999/6000000", 1000, 1000 % 251]],
  [{ Range: "bytes=0-" }, [206, "bytes 0-4194303/6000000", 4194304, 0]],
  [{ Range: "bytes=4194304-9999999" }, [206, "bytes 4194304-5999999/6000000", 1805696, 4194304 % 251]],
  [{ Range: "bytes=-500" }, [206, "bytes 5999500-5999999/6000000", 500, 5999500 % 251]],
  [{ Range: "bytes=6000000-" }, [416, "bytes */6000000", 0, undefined]],
  [{ Range: "bytes=0-1,4-5" }, [200, null, 6_000_000, 0]],
  [{ Range: "bytes=0-1", "If-Range": '"new"' }, [206, "bytes 0-1/6000000", 2, 0]],
  [{ Range: "bytes=0-1", "If-Range": '"old"' }, [200, null, 6_000_000, 0]],
]) assert.deepEqual(await ask(headers), answer, JSON.stringify(headers));
JS
    pass "the film can be asked for in parts"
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
            path = (site / asset.removeprefix("/")).resolve()
            path = path / "index.html" if path == site else path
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


Page("404.html")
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
            assert key != "href" or value.startswith(("#", "https://github.com/mintkite/")), value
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
