"""Board-wide preferences, durable beside the work prompts.

One file, in the board's own state directory, for the choices that belong to
the board rather than to a single card or a single browser tab: the model its
Claude sessions run on, whether they ask before acting, and how many build lanes
the machine offers.

Deliberately not `localStorage`: the page is not the only reader. The command a
session launches with is built server-side, the native shell and a browser tab
are two views of one board, and a preference held in one of them would be a
setting the other could not see. Deliberately not `.board.toml` either — that
file is authored by hand and read at startup, and this is changed by clicking a
dropdown.

Writes are atomic (tmp + rename) like every other store here, so a crash
mid-save leaves the previous choice rather than half a file.
"""

from __future__ import annotations

import json
import re

import lanes
import todos
from providers import write_json

# The models the board is willing to launch, by their Claude CLI alias.
#
# An allow-list rather than a free-text field, and not merely for tidiness: the
# chosen value is interpolated into the command string a session is spawned
# with, which reaches `bash -lc`. Anything arriving from the page is therefore
# checked against this tuple and dropped if it is not on it, so the worst a
# malformed or hostile value can do is leave the flag off.
MODELS = ("fable", "opus", "sonnet", "haiku")

# An exact model id as a transcript records it (`claude-opus-5-5`,
# `claude-haiku-4-5-20251001`). Accepted beside the aliases so a relaunch can
# keep precisely the model a conversation was on. Anchored and built from a
# closed alphabet, because the value reaches `bash -lc`.
_MODEL_ID = re.compile(r"claude-(?:fable|opus|sonnet|haiku)(?:-[0-9]+)+")

# What the board calls each one. The alias is what `claude --model` wants; this
# is what a person reading a dropdown wants.
MODEL_LABELS = {
    "fable": "Fable",
    "opus": "Opus",
    "sonnet": "Sonnet",
    "haiku": "Haiku",
}


def _path():
    return todos.state_dir() / "settings.json"


def clean_model(value: object) -> str | None:
    """The stored form of a model choice: an allowed alias, or `None`.

    `None` is a real answer and the default one — it means no `--model` flag at
    all, leaving whatever the operator's own Claude configuration picks. So an
    unset preference and a rejected one land in the same place, which is the
    safe one.
    """
    text = str(value or "").strip().lower()
    return text if text in MODELS or _MODEL_ID.fullmatch(text) else None


def load() -> dict:
    """Every preference on file, or none at all.

    A board with no state directory yet answers "no preferences" rather than
    raising, because this is read on the path that builds a session's command:
    a preference that cannot be found is a preference that was not set, and a
    session that cannot be launched over it would be a far worse answer.
    """
    try:
        raw = json.loads(_path().read_text("utf-8"))
    except (OSError, ValueError, RuntimeError):
        return {}
    return raw if isinstance(raw, dict) else {}


def save(values: dict) -> None:
    write_json(_path(), values, pretty=True)


def model() -> str | None:
    """The board's default model, or `None` to leave the flag off."""
    return clean_model(load().get("model"))


def set_model(value: object) -> str | None:
    values = load()
    chosen = clean_model(value)
    if chosen:
        values["model"] = chosen
    else:
        values.pop("model", None)
    save(values)
    return chosen


# Whether the board's sessions ask before acting. Stored as the operator's
# choice over `[claude] permission_mode`, and absent until one is made.
PROMPTS = ("on", "off")


def prompts() -> str | None:
    """The operator's choice of prompts, `on` or `off`, or None for the config's."""
    value = load().get("prompts")
    return value if value in PROMPTS else None


def set_prompts(value: object) -> str:
    if value not in PROMPTS:
        raise ValueError(f"prompts must be one of {', '.join(PROMPTS)}")
    values = load()
    values["prompts"] = value
    save(values)
    return value


def clean_lanes(value: object, pool_total: int) -> int | None:
    """A lane count the pool can actually offer, or `None` for "leave it alone".

    Bounded at both ends rather than trusted: below `MIN_LANES` the machine
    cannot run the operator's own build beside an agent's, which is what the
    pool is for, and above the pool's own total there is nothing to hand out.
    """
    try:
        wanted = int(str(value).strip())
    except (TypeError, ValueError):
        return None
    if wanted < lanes.MIN_LANES or wanted > pool_total:
        return None
    return wanted


def lane_total(pool_total: int) -> int:
    """The lane count in force: the operator's choice, or the pool's own total."""
    chosen = clean_lanes(load().get("lanes"), pool_total)
    return pool_total if chosen is None else chosen


def set_lane_total(value: object, pool_total: int) -> int | None:
    values = load()
    chosen = clean_lanes(value, pool_total)
    if chosen is None or chosen == pool_total:
        # The pool's own total is the absence of a choice, not a choice to
        # match it: leaving a number on file that happens to equal the default
        # would pin the board to it if the pool were ever resized.
        values.pop("lanes", None)
    else:
        values["lanes"] = chosen
    save(values)
    return chosen
