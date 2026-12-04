"""Board-wide preferences: session model, permission prompts and lane count.

Stored server-side, not in `localStorage`, because the server builds each session's
launch command and the native shell and browser tabs must all see one value.
"""

from __future__ import annotations

import json
import re

from . import lanes, todos
from .providers import write_json

# Claude CLI model aliases. An allow-list because the chosen value is interpolated
# into a command that reaches `bash -lc`.
MODELS = ("fable", "opus", "sonnet", "haiku")

# An exact model id as a transcript records it, so a relaunch keeps the same model.
# Matched in full against a closed alphabet because the value reaches `bash -lc`.
_MODEL_ID = re.compile(r"claude-(?:fable|opus|sonnet|haiku)(?:-[0-9]+)+")

MODEL_LABELS = {
    "fable": "Fable",
    "opus": "Opus",
    "sonnet": "Sonnet",
    "haiku": "Haiku",
}


def _path():
    return todos.state_dir() / "settings.json"


def clean_model(value: object) -> str | None:
    """Returns an allowed alias or model id, or `None` for no `--model` flag."""
    text = str(value or "").strip().lower()
    return text if text in MODELS or _MODEL_ID.fullmatch(text) else None


def load() -> dict:
    """Returns every stored preference, or `{}` when none can be read.

    Never raises: a session's launch command is built from this.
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


# Whether sessions ask before acting. Overrides `[claude] permission_mode` once set.
PROMPTS = ("on", "off")


def prompts() -> str | None:
    """Returns the stored `on` or `off`, or None to use the config's mode."""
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
    """Returns a lane count between `lanes.MIN_LANES` and `pool_total`, or `None`."""
    try:
        wanted = int(str(value).strip())
    except (TypeError, ValueError):
        return None
    if wanted < lanes.MIN_LANES or wanted > pool_total:
        return None
    return wanted


def lane_total(pool_total: int) -> int:
    """Returns the chosen lane count, or the pool's own total."""
    chosen = clean_lanes(load().get("lanes"), pool_total)
    return pool_total if chosen is None else chosen


def set_lane_total(value: object, pool_total: int) -> int | None:
    values = load()
    chosen = clean_lanes(value, pool_total)
    if chosen is None or chosen == pool_total:
        # Storing the default would pin the count if the pool were resized.
        values.pop("lanes", None)
    else:
        values["lanes"] = chosen
    save(values)
    return chosen
