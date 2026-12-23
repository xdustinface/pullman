# /// script
# requires-python = ">=3.11"
# dependencies = ["playwright", "pillow>=10.4"]
# ///
"""Run 'uv run scripts/record-readme.py' with Chrome installed. Shows sample repositories only."""

import tempfile
from importlib import import_module
from io import BytesIO
from pathlib import Path

from PIL import Image, ImageDraw
from playwright.sync_api import Browser, Page, sync_playwright

# The hyphen in the name rules out an import statement.
website = import_module("record-website")

ASSETS = website.ROOT / "assets"
SCALE = 1.25
SEARCH_DIFF = website.Screen(
    "#pr=412", ('[data-pv-tab="files"]', '[data-pvf="goto"][data-path="src/api/search.rs"]')
)
PULLMAN_TASKS = website.Screen("&repo=pullman", (website.TASKS,))
# Each screen holds for the given milliseconds, then the pointer clicks what leads to the next one.
TOUR = [
    (website.SCREENS["queue"], 2600, '[data-pr-open="412"] h5'),
    (website.SCREENS["review"], 3000, '[data-pv-tab="files"]'),
    (SEARCH_DIFF, 2800, "#pv-related .relrow"),
    (website.SCREENS["answer"], 3000, "#pv-switch"),
    (website.SCREENS["terminal"], 2400, '#sysbar [data-repo="pullman"]'),
    (PULLMAN_TASKS, 3200, ""),
]


def picture(page: Page) -> Image.Image:
    shot = Image.open(BytesIO(page.screenshot(animations="disabled"))).convert("RGB")
    # The default method drops colours that only a few pixels have, such as an agent's mark.
    return shot.quantize(colors=253, method=Image.Quantize.MAXCOVERAGE, kmeans=2)


def record(browser: Browser, address: str) -> None:
    frames, durations = [], []
    x, y = 1100 * SCALE, 640 * SCALE
    for screen, pause, target in TOUR:
        print(f"Capturing {screen.query} {' '.join(screen.clicks)}", flush=True)
        page = website.open_screen(browser, address, screen, "night", SCALE)
        # Taken once, so moving the pointer never changes the colours of the UI.
        frame = picture(page)
        frames.append(frame)
        durations.append(pause)
        if target:
            bounds = page.locator(target).first.bounding_box()
            if not bounds:
                raise RuntimeError(f"Missing demo target {target}")
            end_x = (bounds["x"] + bounds["width"] / 2) * SCALE
            end_y = (bounds["y"] + bounds["height"] / 2) * SCALE
            # Headless screenshots omit the pointer. Animate a marker to the click target.
            for step in range(1, 11):
                t = step / 10
                ease = t * t * (3 - 2 * t)
                point = (round(x + ease * (end_x - x)), round(y + ease * (end_y - y)))
                cursor = frame.copy()
                draw = ImageDraw.Draw(cursor)
                radius = (11 if step == 10 else 7) * SCALE
                draw.circle(point, radius + 3 * SCALE, fill="#102c27")
                draw.circle(point, radius, fill="#62f5bf", outline="#ffffff")
                frames.append(cursor)
                durations.append(140 if step == 10 else 50)
            x, y = end_x, end_y
        page.close()

    still = website.open_screen(browser, address, TOUR[0][0], "night", 2)
    picture(still).save(ASSETS / "board.png", optimize=True)
    frames[0].save(
        ASSETS / "tour.gif", save_all=True, append_images=frames[1:], duration=durations, loop=0
    )


if __name__ == "__main__":
    with sync_playwright() as playwright, tempfile.TemporaryDirectory() as folder:
        chrome = playwright.chromium.launch(channel="chrome")
        record(chrome, website.app_page(Path(folder)))
        chrome.close()
