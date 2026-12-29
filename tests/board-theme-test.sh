#!/usr/bin/env bash
# Guard the page's own palette and the `[theme]` a project sets over it.
#
#   1. Every text colour in each palette of `web/board.css` holds WCAG AA,
#      4.5:1, on every ground and status wash it is drawn on, in both modes. A
#      palette edit that loses that fails here rather than in somebody's eyes.
#      A palette with its own washes also keeps the status cards apart. Every
#      merge queue column's header band shows against the column under it.
#      The statuses look different from each other, and in the colour-blind
#      safe palette also to a reader with each kind of colour blindness.
#      A pull request card is told by its colour and its text reads on it, and
#      no two palettes look alike.
#   2. `[theme]` reaches the page as tokens per theme, an accent only when one
#      is set, and the page sets and clears them as the theme flips.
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
import itertools
import math
import os
import re

css = open(os.environ["CSS"]).read()
DECL = re.compile(r"--([a-z0-9-]+):\s*(#[0-9a-fA-F]{6})\b")
WASH = re.compile(r"--([a-z]+)-wash:\s*color-mix\(in srgb, (#[0-9a-fA-F]{6}|var\(--[a-z]+\)) (\d+)%")


def block(marker):
    """The declarations of the rule whose selector line holds `marker`, its first one."""
    at = css.index(marker)
    body = css[css.rfind("\n", 0, at) + 1 :]
    return body[: body.index("\n}\n")]


PALETTES = list(dict.fromkeys(re.findall(r'\[data-palette="(\w+)"\] \{', css)))
pullman_day = dict(DECL.findall(block('[data-palette="pullman"] {')))


def declared_washes(rule):
    """Each tone's wash in a rule, as its colour and its share in percent."""
    return {tone: (colour, int(share)) for tone, colour, share in WASH.findall(rule)}


# The washes every palette works out from its own colours, unless it sets its own.
pullman_washes = {"day": declared_washes(block(":root, [data-palette] {"))}
pullman_washes["night"] = {
    **pullman_washes["day"],
    **declared_washes(block('[data-theme="night"] [data-palette] {')),
}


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


def oklab(colour):
    r, g, b = (c / 12.92 if c <= 0.04045 else ((c + 0.055) / 1.055) ** 2.4 for c in colour)
    lo = (0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b) ** (1 / 3)
    me = (0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b) ** (1 / 3)
    sh = (0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b) ** (1 / 3)
    return (
        0.2104542553 * lo + 0.7936177850 * me - 0.0040720468 * sh,
        1.9779984951 * lo - 2.4285922050 * me + 0.4505937099 * sh,
        0.0259040371 * lo + 0.7827717662 * me - 0.8086757660 * sh,
    )


def apart(a, b):
    """How different two colours look, in hundredths of OKLab."""
    return 100 * math.dist(oklab(a), oklab(b))


# How each kind of colour blindness sees linear RGB, at full severity: Machado, Oliveira and Fernandes, 2009.
BLINDNESS = {
    "protanopia": (
        (0.152286, 1.052583, -0.204868),
        (0.114503, 0.786281, 0.099216),
        (-0.003882, -0.048116, 1.051998),
    ),
    "deuteranopia": (
        (0.367322, 0.860646, -0.227968),
        (0.280085, 0.672501, 0.047413),
        (-0.011820, 0.042940, 0.968881),
    ),
    "tritanopia": (
        (1.255528, -0.076749, -0.178779),
        (-0.078411, 0.930809, 0.147602),
        (0.004733, 0.691367, 0.303900),
    ),
}


def seen(colour, matrix):
    """The colour as a reader with that colour blindness sees it."""
    lin = [c / 12.92 if c <= 0.04045 else ((c + 0.055) / 1.055) ** 2.4 for c in colour]
    out = [min(1, max(0, sum(m * c for m, c in zip(row, lin, strict=True)))) for row in matrix]
    return tuple(12.92 * c if c <= 0.0031308 else 1.055 * c ** (1 / 2.4) - 0.055 for c in out)


def closest(colours):
    """The two most alike of the named colours, as how far apart they are and their names."""
    return min((apart(colours[a], colours[b]), f"{a} and {b}") for a, b in itertools.combinations(colours, 2))


AA = 4.5
# What the high contrast palette holds on a panel and its cards.
AAA = 7.0
# What Umber's small text holds on every ground. Brown on brown reads poorly at plain AA.
SMALL = 6.9
# The least two statuses may differ in every palette.
STATUS_APART = 8.0
# The least a warning may differ from the accent, where only the colour tells two states apart.
WARN_APART = 6.0
# The least any two tones may differ in the colour-blind safe palette, for every reader.
BLIND_APART = 5.0
# The least two status cards may differ, in a palette that sets its own washes.
APART = 3.0
# The least an agent at work may differ from what is ready.
RUN = 10.0
# The least a column's header band may differ from the column under it.
BAND = 5.0
# The least two pull request cards may differ, by the softer tint they take.
CARDS = 2.5
# The least two palettes may differ, by `looks`.
THEMES = 10.0
# The least ink may differ from mut, so a title still leads the text around it.
STEP = 1.6
# The least a terminal selection may differ from the terminal behind it.
SELECTION = 1.2
GROUNDS = ("bg", "canvas", "surf", "surf2", "surf3")
TEXT = ("ink", "ink2", "mut", "faint", "accent", "run", "ok", "warn", "bad", "merged", "idle")
STATUSES = ("ok", "warn", "bad", "merged")
FILLS = (("accent-ink", "accent"), ("bad-ink", "bad"), ("warn-ink", "warn"))
TERMINAL = (("term-fg", "term-bg"), ("term-fg", "term-sel"))


# The tone of each merge queue header, by its rule. The plain `.bucket` one covers every other column.
HEADS = {
    selector: (tone, band)
    for selector, tone, band in re.findall(
        r"^([^\n{]*\.bucket[.\w]* > h3) \{[^}]*?\bcolor: var\(--(\w+)\);\s*background: var\(--(\w+)-wash\)", css, re.M
    )
}


# How much of each tone's wash a pull request card takes, by its state in the ready column.
CARD = {
    tone: int(share)
    for tone, share in re.findall(
        r"^\.bucket\.ready \.(?:pr)?card[^{]*\{[^}]*?\bbackground: color-mix\(in srgb, var\(--(\w+)-wash\) (\d+)%, var\(--surf2\)\)", css, re.M
    )
}


def looks(a, b):
    """How different two palettes look in one mode. The surfaces fill the page, so they weigh most."""
    return 1.5 * apart(a["surf"], b["surf"]) + 1.5 * apart(a["bg"], b["bg"]) + 0.6 * apart(a["accent"], b["accent"])


def palette(name):
    day_css = block(f'[data-palette="{name}"] {{')
    night_css = block(f'[data-theme="night"] [data-palette="{name}"] {{')
    # A token a palette leaves out falls back to Pullman's.
    day = {**pullman_day, **dict(DECL.findall(day_css))}
    night = {**day, **dict(DECL.findall(night_css))}
    washes = {"day": {**pullman_washes["day"], **declared_washes(day_css)}}
    washes["night"] = {**pullman_washes["night"], **declared_washes(night_css)}
    return day, night, washes


print(("ok   " if PALETTES and PALETTES[0] == "pullman" else "FAIL ") + f"the palettes, Pullman first: {PALETTES}")
want = {
    ".bucket > h3": ("idle", "idle"),
    ".bucket.needs > h3": ("warn", "warn"),
    ".bucket.ready > h3": ("ok", "ok"),
    ".buckets.coordinated .bucket.ready > h3": ("accent", "accent"),
}
print(("ok   " if HEADS == want else "FAIL ") + f"every merge queue column has a header band: {HEADS}")
strip = ".refcard .stand.t-run { --tone: var(--run); background: var(--run-wash); }"
print(("ok   " if strip in css else "FAIL ") + "a running converge's strip is in the colour of an agent at work")
tick = re.search(r"^\.cbox svg \{[^}]*\bstroke: ([^;]+);", css, re.M)
ok = tick is not None and tick[1] == "var(--accent-ink)"
print(("ok   " if ok else "FAIL ") + f"a checkbox's tick is in the ink for its accent fill: {tick and tick[1]}")
tab_lines = re.findall(r'\.mtabs button\[aria-selected="true"\][^{]*\{[^}]*border-bottom-color: ([^;]+);', css)
ok = set(tab_lines) == {"var(--accent)"}
print(("ok   " if ok else "FAIL ") + f"the selected board tab keeps its accent underline with a detail view open: {tab_lines}")
ok = ".machinesum.bad { background: var(--bad-wash); color: var(--ink2); }\n.machinesum.bad :is(.wait, .cpu .k) { color: inherit; }" in css
print(("ok   " if ok else "FAIL ") + "the status bar's quiet words take the stronger ink on its red wash")
ok = "\n::placeholder { color: var(--faint); opacity: 1; }\n" in css
print(("ok   " if ok else "FAIL ") + "every field's hint is in the theme's own small text, not the browser's grey")
words = dict(re.findall(r"\.pvword \{ background: color-mix\(in srgb, var\(--(ok|bad)\) (\d+)%, transparent\)", css))
print(("ok   " if set(words) == {"ok", "bad"} else "FAIL ") + f"a changed word in a diff is marked in its line's colour: {words}")
print(("ok   " if set(CARD) == {"ok", "warn", "bad", "merged"} else "FAIL ") + f"every pull request card takes its palette's own tint: {CARD}")
themes = {"day": {}, "night": {}}
for name in PALETTES:
    day, night, washes = palette(name)
    for theme, tokens in (("day", day), ("night", night)):
        c = {token: rgb(value) for token, value in tokens.items()}
        themes[theme][name] = c
        worst = []
        for fg in TEXT:
            for ground in GROUNDS:
                worst.append((ratio(c[fg], c[ground]), f"{fg} on {ground}"))
        cards = {}
        for tone, (colour, share) in washes[theme].items():
            tint = rgb(colour) if colour.startswith("#") else c[tone]
            for ground in ("surf", "surf2"):
                wash = over(tint, c[ground], share / 100)
                worst.append((ratio(c[tone], wash), f"{tone} on its wash over {ground}"))
                if tone == "bad":
                    # The status bar's machine line on trouble.
                    worst.append((ratio(c["ink2"], wash), f"ink2 on the bad wash over {ground}"))
            # A tinted card draws its secondary text in mut.
            wash = over(tint, c["surf"], share / 100)
            worst.append((ratio(c["mut"], wash), f"mut on the {tone} wash over surf"))
            if colour.startswith("#"):
                cards[tone] = wash
        tinted = {}
        for tone, part in CARD.items():
            colour, share = washes[theme][tone]
            tint = rgb(colour) if colour.startswith("#") else c[tone]
            tinted[tone] = over(tint, c["surf2"], share / 100 * part / 100)
            for fg in ("ink", "ink2", "mut", "faint", tone):
                worst.append((ratio(c[fg], tinted[tone]), f"{fg} on the {tone} card"))
        near, pair = closest(tinted)
        print(("ok   " if near >= CARDS else "FAIL ") + f"{name} {theme}: pull request cards look different, the closest {pair} at {near:.1f}")
        for fg, ground in FILLS + TERMINAL:
            worst.append((ratio(c[fg], c[ground]), f"{fg} on {ground}"))
        # The Stale column is tinted with canvas, the others show the panel.
        columns = {"panel": c["surf"], "stale": over(c["canvas"], c["surf"], 0.55)}
        bands = []
        for tone, _ in HEADS.values():
            colour, share = washes[theme][tone]
            tint = rgb(colour) if colour.startswith("#") else c[tone]
            for column, ground in columns.items():
                if column == "stale" and tone != "idle":
                    continue
                band = over(tint, ground, share / 100)
                bands.append((apart(band, ground), f"{tone} on the {column}"))
                worst.append((ratio(c[tone], band), f"{tone} on its header band over the {column}"))
        faintest, where = min(bands, default=(0, "none"))
        print(("ok   " if faintest >= BAND else "FAIL ") + f"{name} {theme}: every column header shows, the faintest {where} at {faintest:.1f}")
        low, what = min(worst)
        ok = low >= AA
        print(("ok   " if ok else "FAIL ") + f"{name} {theme}: every text colour holds {AA}:1, the lowest {what} at {low:.2f}")
        step = ratio(c["ink"], c["mut"])
        print(("ok   " if step >= STEP else "FAIL ") + f"{name} {theme}: ink stands out from mut, {step:.2f}:1")
        shown = ratio(c["term-sel"], c["term-bg"])
        print(("ok   " if shown >= SELECTION else "FAIL ") + f"{name} {theme}: a terminal selection shows, {shown:.2f}:1")
        gap = apart(c["run"], c["ok"])
        print(("ok   " if gap >= RUN else "FAIL ") + f"{name} {theme}: an agent at work does not look ready, {gap:.1f} apart")
        gap = apart(c["warn"], c["accent"])
        print(("ok   " if gap >= WARN_APART else "FAIL ") + f"{name} {theme}: a warning does not look like the accent, {gap:.1f} apart")
        near, pair = closest({tone: c[tone] for tone in STATUSES})
        print(("ok   " if near >= STATUS_APART else "FAIL ") + f"{name} {theme}: statuses look different, the closest {pair} at {near:.1f}")
        if name == "contrast":
            low, what = min((ratio(c[fg], c[ground]), f"{fg} on {ground}") for fg in TEXT for ground in ("surf", "surf2"))
            print(("ok   " if low >= AAA else "FAIL ") + f"{name} {theme}: every text colour holds {AAA}:1 on a panel, the lowest {what} at {low:.2f}")
        if name == "umber":
            low, what = min((ratio(c[fg], c[ground]), f"{fg} on {ground}") for fg in ("mut", "faint", "idle") for ground in GROUNDS)
            print(("ok   " if low >= SMALL else "FAIL ") + f"{name} {theme}: small text holds {SMALL}:1, the lowest {what} at {low:.2f}")
            code = []
            for tone, share in words.items():
                tint, line = washes[theme][tone]
                marked = over(c[tone], over(rgb(tint), c["surf"], line / 100), int(share) / 100)
                code += [(ratio(c[fg], marked), f"{fg} on a word the {tone} line marks") for fg in ("ink2", "faint", "accent", "warn", "bad")]
            low, what = min(code)
            print(("ok   " if low >= AA else "FAIL ") + f"{name} {theme}: code on a changed word holds {AA}:1, the lowest {what} at {low:.2f}")
        if name == "cvd":
            for kind, matrix in BLINDNESS.items():
                near, pair = closest({tone: seen(c[tone], matrix) for tone in (*STATUSES, "accent", "idle")})
                print(("ok   " if near >= BLIND_APART else "FAIL ") + f"{name} {theme}: tones look different with {kind}, the closest {pair} at {near:.1f}")
        if cards:
            near, pair = closest(cards)
            print(("ok   " if near >= APART else "FAIL ") + f"{name} {theme}: status cards look different, the closest {pair} at {near:.1f}")
for theme, looked in themes.items():
    near, pair = min((looks(looked[a], looked[b]), f"{a} and {b}") for a, b in itertools.combinations(looked, 2))
    print(("ok   " if near >= THEMES else "FAIL ") + f"{theme}: no two palettes look alike, the closest {pair} at {near:.1f}")
PY
)
report "$OUT"

section "the defaults are Pullman's own, and the palette keeps its accent"

OUT=$(PYTHONPATH="$BOARD" python3 - <<'PY' 2>&1
import os

from pullman import config, server

cfg = config.parse(b'name = "demo"\n', None, os.getcwd())
ok = (cfg.accent_day, cfg.accent_night) == (None, None) and cfg.theme == config.ThemeConfig()
print(("ok   " if ok else "FAIL ") + "a config with no [theme] sets no accent, so the palette's own shows")
ok = server.project_css(cfg) == ""
print(("ok   " if ok else "FAIL ") + f"and nothing is set over the palette: {server.project_css(cfg)!r}")
PY
)
report "$OUT"

if grep -n -i -w -E 'eucalypt|sage|ochre|Instrument Sans|Spline Sans|Darker Grotesque|tokens\.json' \
    "$PKG/web/board.css" "$PKG/web/index.html" "$PKG"/web/js/*.js; then
    fail "the page still carries another project's palette or brand fonts"
else
    pass "nothing of another project's palette or brand fonts is left in the page"
fi
grep -q '^  --system:      system-ui, ' "$PKG/web/board.css" &&
    grep -q '^  --system-mono: ui-monospace, ' "$PKG/web/board.css" &&
    grep -q '^  --ui:   var(--system);' "$PKG/web/board.css" &&
    grep -q '^  --mono: var(--system-mono);' "$PKG/web/board.css" &&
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
got = theme('[theme.day]\nok = "#0000ff"\nbad = "#990000"\nbad-wash = "#ffeeee"\n[theme.night]\nok = "#8888ff"\n')
day, night = dict(got.day), dict(got.night)
ok = all("var(--ok)" in side.get("ok-wash", "") for side in (day, night))
print(("ok   " if ok else "FAIL ") + f"a status colour the project sets tints its own wash: {day} {night}")
ok = day["bad-wash"] == "#ffeeee" and "warn-wash" not in day and "bad-wash" not in night
print(("ok   " if ok else "FAIL ") + "a wash the project sets is kept, and a status it leaves alone keeps the palette's")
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
print(("ok   " if ok else "FAIL ") + "each theme carries its own configured accent")
ok = "--ui: Inter, sans-serif;" in night and "--bg" not in night
print(("ok   " if ok else "FAIL ") + f"night carries the fonts but none of day's tokens: {night!r}")
one = config.parse(b'name = "demo"\n[theme]\naccent_day = "#506b3d"\n', None, os.getcwd())
ok = ':root[data-theme="night"]' not in server.project_css(one)
print(("ok   " if ok else "FAIL ") + "an accent set for day alone leaves night's to the palette")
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
