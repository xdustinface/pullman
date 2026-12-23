# /// script
# requires-python = ">=3.11"
# dependencies = ["playwright", "pillow>=10.4"]
# ///
"""Run 'uv run scripts/record-website.py' with Chrome installed. Uses only the sample repositories.

Add names of screens, such as 'review diff', to record only those. When the app's styles changed,
all screens are recorded. The pictures are 'wall' and 'preview'.
"""

import gzip
import json
import re
import sys
import tempfile
import threading
from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from io import BytesIO
from pathlib import Path
from typing import NamedTuple

from PIL import Image
from playwright.sync_api import Browser, Page, sync_playwright

ROOT = Path(__file__).resolve().parents[1]
APP = ROOT / "pullman/web"
DEMO = ROOT / "website/demo"
PUBLIC = ROOT / "website/public"
PACK = PUBLIC / "screens.pack"
QUERY = (
    "?fixture=1&hosted=1&features=github,worktrees,gate,coordinator,review,fix,merge,converge,"
    "to_review,gate_verdicts,work_prefix,accounts"
)
# The app has no Branches tab yet. Its screens, `branches`, `file`, `line` and `blame`, come from
# the `branches-files` design round. They stay as they are in the pack, except for the repos on top.
REPO_BAR = re.compile(r'<div class="sysbar".*?(?=<div class="band">)', re.DOTALL)
BRANCHES_TAB = (
    '<button role="tab"><svg viewBox="0 0 24 24" aria-hidden="true"><path d="M6 3v12M18 9a3 3 0 '
    '100-6 3 3 0 000 6M6 21a3 3 0 100-6 3 3 0 000 6M18 9a9 9 0 01-9 9"/></svg>'
    'Branches<span class="mono">11</span></button>'
)


class Screen(NamedTuple):
    """Where a screen is: what the address adds, what to click, and a script to run at the end."""

    query: str = ""
    clicks: tuple[str, ...] = ()
    script: str = ""


TASKS = '[data-board-tab="work"]'
SESSION = "#work=rocket-work-s1"
SCREENS = {
    "queue": Screen("&needs=all"),
    "stage": Screen(clicks=(TASKS,)),
    "category": Screen(clicks=(TASKS, '#panel-work button:text-is("Category")')),
    "opened": Screen(clicks=(TASKS, '#panel-work button:text-is("Last opened")')),
    "pulls": Screen(clicks=('[data-board-tab="pulls"]',)),
    "issues": Screen(clicks=('[data-board-tab="issues"]',)),
    "coordinator": Screen(clicks=("#coordbtn",)),
    "chat": Screen(clicks=("#askbtn",)),
    "compose": Screen(
        clicks=("#todobtn",),
        script="""const box = document.querySelector("#todo-prompt");
        box.value = "Search takes ten seconds on large accounts. Find out why and fix it.";
        box.dispatchEvent(new Event("input", { bubbles: true }));""",
    ),
    "review": Screen("#pr=412"),
    "conversation": Screen("#pr=412", ('[data-pv-tab="conversation"]',)),
    "checks": Screen("#pr=412", ('[data-pv-tab="checks"]',)),
    "diff": Screen("#pr=412", ('[data-pv-tab="files"]',)),
    "terminal": Screen(f"&terminal=rocket-work-s1{SESSION}"),
    "answer": Screen(SESSION),
    "history": Screen(
        SESSION, ("text=The whole turn",), 'document.querySelector("#agv-tx").scrollTop = 0'
    ),
}
# The boards seen from afar, as pictures.
WALL = {
    "rocket": SCREENS["stage"],
    "pullman": Screen("&repo=pullman", ('[data-board-tab="pulls"]',)),
    "pixel-garden": Screen("&repo=pixel-garden", (TASKS,)),
    "billing": Screen("&repo=billing"),
    "birds": Screen("&repo=birds", (TASKS,)),
    "shop": Screen("&repo=shop"),
    "homelab": Screen("&repo=homelab"),
    "birds-session": Screen("&repo=birds#work=birds-work-m1"),
}
BRIGHT = ("rocket", "shop")


def app_page(folder: Path) -> str:
    """Writes the app's page with the sample repositories in it and returns its address."""
    scripts = "".join(
        f'<script src="{(DEMO / name).as_uri()}"></script>'
        for name in ("sessions.js", "world.js", "freeze.js")
    )
    html = (APP / "index.html").read_text()
    for before, added in (
        ("<head>", f'<base href="{APP.as_uri()}/">'),
        ('<span class="tabdivider"', BRANCHES_TAB),
        ('<script src="js/boot.js">', scripts),
    ):
        if html.count(before) != 1:
            raise RuntimeError(f"The app's page has no single {before}")
        html = html.replace(before, before + added if before == "<head>" else added + before)
    path = folder / "index.html"
    path.write_text(html)
    return path.as_uri()


def open_screen(browser: Browser, address: str, screen: Screen, theme: str, scale: float) -> Page:
    page = browser.new_page(
        viewport={"width": 1440, "height": 900},
        device_scale_factor=scale,
        timezone_id="Etc/GMT-10",  # UTC+10, as in the sample data.
    )
    page.set_default_timeout(5000)
    page.on("pageerror", lambda error: print(f"  {error}", flush=True))
    # The app's own sample data belongs to another owner.
    fixture = (APP / "js/fixture.js").read_text().replace("acme/", "mintkite/")
    page.route("**/js/fixture.js", lambda route: route.fulfill(body=fixture))
    query, _, view = screen.query.partition("#")
    page.goto(f"{address}{QUERY}&pin={theme}{query}{'#' + view if view else ''}")
    page.wait_for_selector("#deck:not([hidden])")
    page.wait_for_timeout(500)
    for selector in screen.clicks:
        page.locator(selector).first.click()
        page.wait_for_timeout(300)
    if screen.script:
        page.evaluate(f"() => {{ {screen.script} }}")
    # The app asks for the status of the links on screen, and draws it the next time.
    page.evaluate("paintRefs().then(paintRefs)")
    # No button is hovered or holds the focus.
    page.mouse.move(1, 899)
    page.evaluate("document.activeElement.blur()")
    page.wait_for_timeout(300)
    return page


def shadow_styles(css: str) -> str:
    """Turns the app's stylesheet into one for a shadow root the size of a screen.

    `app-html` and `app-body` take the place of the page's root and body, a container query that of
    each query for the window's width, and `--vw` and `--vh` that of its units.
    """
    css = re.sub(r"/\*.*?\*/", "", css, flags=re.DOTALL)
    css = re.sub(r"@media\s*(\((?:min|max)-width:[^{]+?)\s*\{", r"@container screen \1 {", css)
    css = re.sub(r"(-?\d*\.?\d+)[dsl]?(vh|vw)\b", r"calc(var(--\2) * \1)", css)
    css = css.replace(":root", ".app-root")
    css = re.sub(r"(^|[\s,}])(html|body)(?=[\s.,:>\[{])", r"\1app-\2", css)
    return re.sub(r"\n\s*", "\n", css).strip()


def record_screens(browser: Browser, address: str, names: list[str]) -> None:
    pack = json.loads(gzip.decompress(PACK.read_bytes()))
    styles = shadow_styles((APP / "board.css").read_text())
    if styles != pack["styles"][0]:
        names = list(SCREENS)  # They share the styles, so the others would no longer match.
    for name in names:
        print(f"Freezing {name}", flush=True)
        page = open_screen(browser, address, SCREENS[name], "day", 1)
        pack["screens"][name] = page.evaluate("freezePage()")
        page.close()
    repos = REPO_BAR.search(pack["screens"]["queue"])[0]
    for name in pack["screens"].keys() - SCREENS.keys():
        pack["screens"][name] = REPO_BAR.sub(lambda _: repos, pack["screens"][name])
    pack["styles"][0] = styles
    text = json.dumps(pack, ensure_ascii=False, sort_keys=True)
    PACK.write_bytes(gzip.compress(text.encode(), 9, mtime=0))


def record_wall(browser: Browser, address: str) -> None:
    for name, screen in WALL.items():
        for theme in ("day", "night") if name in BRIGHT else ("night",):
            print(f"Picturing {name}, {theme}", flush=True)
            page = open_screen(browser, address, screen, theme, 1.5)
            picture = Image.open(BytesIO(page.screenshot(animations="disabled")))
            picture.convert("RGB").save(
                PUBLIC / f"media/wall/{name}-{theme}.webp", quality=78, method=6
            )
            page.close()


def record_preview(browser: Browser) -> None:
    """Takes the picture shown where the website is linked."""

    class Handler(SimpleHTTPRequestHandler):
        def log_message(self, *args: object) -> None:
            pass

    with ThreadingHTTPServer(("127.0.0.1", 0), partial(Handler, directory=PUBLIC)) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        page = browser.new_page(
            viewport={"width": 1200, "height": 630}, color_scheme="light", reduced_motion="reduce"
        )
        page.goto(f"http://127.0.0.1:{server.server_port}/", wait_until="networkidle")
        page.wait_for_timeout(500)
        page.screenshot(path=PUBLIC / "media/preview.png")
        server.shutdown()


if __name__ == "__main__":
    wanted = sys.argv[1:] or [*SCREENS, "wall", "preview"]
    if unknown := set(wanted) - {*SCREENS, "wall", "preview"}:
        sys.exit(f"No such screen: {', '.join(sorted(unknown))}")
    with sync_playwright() as playwright, tempfile.TemporaryDirectory() as folder:
        chrome = playwright.chromium.launch(channel="chrome")
        app = app_page(Path(folder))
        if screens := [name for name in wanted if name in SCREENS]:
            record_screens(chrome, app, screens)
        if "wall" in wanted:
            record_wall(chrome, app)
        if "preview" in wanted:
            record_preview(chrome)
        chrome.close()
