# /// script
# requires-python = ">=3.11"
# dependencies = ["playwright", "pillow>=10.4"]
# ///
"""Run 'uv run scripts/record-readme.py' with Chrome installed. Uses only the demo board."""

from io import BytesIO
from pathlib import Path

from PIL import Image, ImageDraw
from playwright.sync_api import Page, sync_playwright

ROOT = Path(__file__).resolve().parents[1]
ASSETS = ROOT / "assets"
BOARD = (ROOT / "pullman/web/index.html").as_uri() + (
    "?fixture=1&features=github,worktrees,gate,appruns,coordinator,review,fix,merge,"
    "converge,to_review,gate_verdicts,work_prefix"
)
# Each shot holds for the given milliseconds, then clicks through to the next.
TOUR = [
    ('[data-pr-open="412"] h5', 2300),
    ('[data-pv-tab="conversation"]', 0),
    ('[data-pv-tab="checks"]', 2500),
    ('[data-pv-tab="files"]', 1800),
    ('[data-pvf="goto"][data-path="src/api/search.rs"]', 1500),
    ('[data-pv="close"]', 2700),
    ('[data-deck="work"]:visible', 500),
    ('[data-deck="queue"]:visible', 2500),
]


def record(page: Page) -> None:
    page.set_default_timeout(5000)
    page.goto(BOARD)
    page.locator(TOUR[0][0]).wait_for()
    # Keep the busy queue, but show a successful refresh instead of the demo's 401.
    page.evaluate("""async () => {
        Object.assign(FIXTURE_STATE.panels.github, {
            ok: true, stale: false, error: null, ts: FIXTURE_STATE.now - 20
        });
        FIXTURE_STATE.coordinator.supervisor.machine.problems = [];
        await poll();
        await document.fonts.ready;
    }""")
    still = page.screenshot(animations="disabled")
    frames, durations = [], []
    # Quantize each view once so moving the pointer never changes the colours of the UI.
    x, y = 920, 530
    for selector, pause in TOUR:
        target = page.locator(selector)
        if not pause:
            target.click()
            continue
        target.wait_for()
        bounds = target.bounding_box()
        if not bounds:
            raise RuntimeError(f"Missing demo target {selector}")
        end_x = bounds["x"] + bounds["width"] / 2
        end_y = bounds["y"] + bounds["height"] / 2
        print(f"Capturing {selector}", flush=True)
        png = page.screenshot(animations="disabled")
        frame = Image.open(BytesIO(png)).convert("RGB").quantize(colors=253)
        frames.append(frame)
        durations.append(pause)

        # Headless screenshots omit the pointer. Animate a marker to the real click target.
        for step in range(1, 11):
            t = step / 10
            ease = t * t * (3 - 2 * t)
            point = (round(x + ease * (end_x - x)), round(y + ease * (end_y - y)))
            cursor = frame.copy()
            draw = ImageDraw.Draw(cursor)
            radius = 11 if step == 10 else 7
            draw.circle(point, radius + 3, fill="#102c27")
            draw.circle(point, radius, fill="#62f5bf", outline="#ffffff")
            frames.append(cursor)
            durations.append(140 if step == 10 else 50)
        target.click()
        x, y = end_x, end_y

    page.locator(TOUR[0][0]).wait_for()
    output = BytesIO()
    frames[0].save(
        output, format="GIF", save_all=True, append_images=frames[1:], duration=durations, loop=0
    )
    (ASSETS / "board.png").write_bytes(still)
    (ASSETS / "tour.gif").write_bytes(output.getvalue())


if __name__ == "__main__":
    with sync_playwright() as playwright:
        browser = playwright.chromium.launch(channel="chrome")
        record(
            browser.new_page(
                viewport={"width": 1440, "height": 824},
                color_scheme="dark",
                offline=True,
                timezone_id="Australia/Sydney",
            )
        )
        browser.close()
