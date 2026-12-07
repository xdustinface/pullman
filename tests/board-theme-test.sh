#!/usr/bin/env bash
# Guard the page's own palette and the `[theme]` a project sets over it.
#
#   1. Every text colour in `web/board.css` holds WCAG AA, 4.5:1, on every
#      ground and status wash it is drawn on, in both themes. A palette edit
#      that loses that fails here rather than in somebody's eyes.
#   2. `[theme]` reaches the page as tokens per theme, and the page sets and
#      clears them as the theme flips.
#   3. The defaults are Pullman's own: system fonts and the accent the
#      stylesheet declares, with nothing left of another project's brand.
#
# Run standalone:
#
#   bash tests/board-theme-test.sh
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

report() {
    while IFS= read -r line; do
        case "$line" in
        "ok   "*) pass "${line#ok   }" ;;
        "FAIL "*) fail "${line#FAIL }" ;;
        *) [ -n "$line" ] && fail "unexpected output: $line" ;;
        esac
    done <<<"$1"
}

section "every text colour is readable on what it sits on"

OUT=$(PYTHONPATH="$BOARD" CSS="$PKG/web/board.css" python3 - <<'PY' 2>&1
import os
import re

css = open(os.environ["CSS"]).read()
DECL = re.compile(r"--([a-z0-9-]+):\s*(#[0-9a-fA-F]{6})\b")
WASH = re.compile(r"--([a-z]+)-wash:\s*color-mix\(in srgb, var\(--[a-z]+\) (\d+)%")


def block(start):
    body = css[css.index(start) :]
    return body[: body.index("\n}\n")]


day_css, night_css = block(":root {"), block(':root[data-theme="night"] {')
day = dict(DECL.findall(day_css))
night = {**day, **dict(DECL.findall(night_css))}
washes = {"day": dict(WASH.findall(day_css))}
washes["night"] = {**washes["day"], **dict(WASH.findall(night_css))}


def rgb(hex_colour):
    return tuple(int(hex_colour[i : i + 2], 16) / 255 for i in (1, 3, 5))


def luminance(colour):
    lin = [c / 12.92 if c <= 0.03928 else ((c + 0.055) / 1.055) ** 2.4 for c in colour]
    return 0.2126 * lin[0] + 0.7152 * lin[1] + 0.0722 * lin[2]


def ratio(a, b):
    hi, lo = sorted((luminance(a), luminance(b)), reverse=True)
    return (hi + 0.05) / (lo + 0.05)


def over(fg, ground, share):
    return tuple(f * share + g * (1 - share) for f, g in zip(fg, ground, strict=True))


AA = 4.5
GROUNDS = ("bg", "canvas", "surf", "surf2", "surf3")
TEXT = ("ink", "ink2", "mut", "faint", "accent", "ok", "warn", "bad", "merged", "idle")
FILLS = (("accent-ink", "accent"), ("bad-ink", "bad"), ("warn-ink", "warn"))
TERMINAL = (("term-fg", "term-bg"), ("term-fg", "term-sel"))

for theme, tokens in (("day", day), ("night", night)):
    c = {name: rgb(value) for name, value in tokens.items()}
    worst = []
    for fg in TEXT:
        for ground in GROUNDS:
            worst.append((ratio(c[fg], c[ground]), f"{fg} on {ground}"))
    for tone, share in washes[theme].items():
        for ground in ("surf", "surf2"):
            wash = over(c[tone], c[ground], int(share) / 100)
            worst.append((ratio(c[tone], wash), f"{tone} on its wash over {ground}"))
    for fg, ground in FILLS + TERMINAL:
        worst.append((ratio(c[fg], c[ground]), f"{fg} on {ground}"))
    low, what = min(worst)
    ok = low >= AA
    print(("ok   " if ok else "FAIL ") + f"{theme}: every text colour holds {AA}:1, the lowest {what} at {low:.2f}")
PY
)
report "$OUT"

section "the defaults are Pullman's own"

OUT=$(PYTHONPATH="$BOARD" CSS="$PKG/web/board.css" python3 - <<'PY' 2>&1
import os
import re

from pullman import config

css = open(os.environ["CSS"]).read()
night = css[css.index(':root[data-theme="night"] {') :]
day_accent = re.search(r"--accent:\s*(#[0-9a-f]{6})", css).group(1)
night_accent = re.search(r"--accent:\s*(#[0-9a-f]{6})", night).group(1)
ok = (config.ACCENT_DAY, config.ACCENT_NIGHT) == (day_accent, night_accent)
print(("ok   " if ok else "FAIL ") + "the config's default accent is the one the stylesheet declares")
cfg = config.parse(b'name = "demo"\n', None, os.getcwd())
ok = (cfg.accent_day, cfg.accent_night) == (day_accent, night_accent) and cfg.theme == config.ThemeConfig()
print(("ok   " if ok else "FAIL ") + "and a config with no [theme] gets it, with nothing set over the palette")
PY
)
report "$OUT"

if grep -n -i -w -E 'eucalypt|sage|ochre|Instrument Sans|Spline Sans|Darker Grotesque|tokens\.json' \
    "$PKG/web/board.css" "$PKG/web/index.html" "$PKG"/web/js/*.js; then
    fail "the page still carries another project's palette or brand fonts"
else
    pass "nothing of another project's palette or brand fonts is left in the page"
fi
grep -q '^  --ui:   system-ui, ' "$PKG/web/board.css" &&
    grep -q '^  --mono: ui-monospace, ' "$PKG/web/board.css" &&
    grep -q '^  --disp: var(--ui);' "$PKG/web/board.css" \
    && pass "the page's faces default to the system's own" \
    || fail "a default font is no longer the system's own"

section "[theme] reaches the page as tokens per theme"

OUT=$(PYTHONPATH="$BOARD" python3 - <<'PY' 2>&1
import os

from pullman import config


def theme(body):
    return config.parse(f'name = "demo"\n[theme]\n{body}'.encode(), None, os.getcwd()).theme


got = theme(
    'font_ui = "Inter, sans-serif"\nfont_display = "Inter Display"\n'
    '[theme.day]\nbg = "#fafafa"\n[theme.night]\nink = "#eeeeee"\n'
)
ok = dict(got.day) == {"ui": "Inter, sans-serif", "disp": "Inter Display", "bg": "#fafafa"}
print(("ok   " if ok else "FAIL ") + f"day carries the fonts and its own tokens: {dict(got.day)}")
ok = dict(got.night) == {"ui": "Inter, sans-serif", "disp": "Inter Display", "ink": "#eeeeee"}
print(("ok   " if ok else "FAIL ") + f"night carries the same fonts and its own tokens: {dict(got.night)}")
for body, why in (
    ('[theme.day]\naccent = "#000000"', "the accent, which accent_day sets"),
    ('[theme.day]\n"--bg" = "#000000"', "a name written with its dashes"),
    ('[theme.night]\nbg = 3', "a value that is not a string"),
    ('day = "dark"', "a theme that is not a table"),
    ("font_mono = 12", "a font that is not a family list"),
    ('[theme.day]\nbg = "#000; color: red"', "a value that would end its declaration"),
    ('font_ui = "Inter } body { x: y"', "a font that would end its rule"),
    ('accent_night = "#000 }"', "an accent that would end its rule"),
):
    try:
        theme(body)
    except config.ConfigError:
        print(f"ok   refused: {why}")
    else:
        print(f"FAIL accepted: {why}")
PY
)
report "$OUT"

section "the page is in the project's colours from its first paint"

OUT=$(PYTHONPATH="$BOARD" python3 - <<'PY' 2>&1
import os

from pullman import config, server

cfg = config.parse(
    b'name = "demo"\n[theme]\naccent_day = "#506b3d"\naccent_night = "#85aa5d"\n'
    b'font_ui = "Inter, sans-serif"\n[theme.day]\nbg = "#fafafa"\n',
    None,
    os.getcwd(),
)
css = server.project_css(cfg)
day, night = css.split(':root[data-theme="night"]')
ok = day.startswith(':root:not([data-theme="night"]) {') and "--bg: #fafafa;" in day
print(("ok   " if ok else "FAIL ") + f"day's tokens apply to the day theme alone: {day!r}")
ok = "--accent: #506b3d;" in day and "--accent: #85aa5d;" in night
print(("ok   " if ok else "FAIL ") + "each theme carries its own accent")
ok = "--ui: Inter, sans-serif;" in night and "--bg" not in night
print(("ok   " if ok else "FAIL ") + f"night carries the fonts but none of day's tokens: {night!r}")
PY
)
report "$OUT"
# After board.css, so the project's rules win over the page's own at equal specificity.
if grep -A1 'href="board.css"' "$PKG/web/index.html" | grep -q 'href="project.css"'; then
    pass "the page links the project's stylesheet straight after its own"
else
    fail "the page does not link project.css straight after board.css"
fi

if ! command -v node >/dev/null 2>&1; then
    skip "node is not installed, so the page's JS cannot be driven"
elif OUT=$(page_js "$FIXTURES/board-theme-harness.js" 2>&1); then
    echo "$OUT" | grep '^  ok'
    pass "the page sets the project's tokens and clears them as the theme flips"
else
    fail "theme tokens: $(echo "$OUT" | grep -A1 FAIL | head -6 | tr '\n' ' ')"
fi

finish
