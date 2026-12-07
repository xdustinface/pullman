"""Board-wide preferences: session model, permission prompts, lane count and editor.

Stored server-side, not in `localStorage`, because the server builds each session's
launch command and the native shell and browser tabs must all see one value.
"""

from __future__ import annotations

import json
import re

from . import agents, lanes, platforms, todos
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
    """Returns an allowed Claude alias or model id, or a Codex model value, else `None`."""
    text = str(value or "").strip().lower()
    if text in MODELS or _MODEL_ID.fullmatch(text):
        return text
    return agents.clean_codex_model(text)


def model_choices() -> list[dict]:
    """Returns the models the pickers offer: Claude's always, and Codex's when it is installed.

    Claude is never dropped, because the board's PATH can miss a `claude` the login shell finds.
    """
    choices = [{"id": m, "label": MODEL_LABELS[m]} for m in MODELS]
    if agents.CODEX in agents.installed():
        choices.append({"id": agents.CODEX, "label": "Codex"})
        choices += [{"id": m, "label": f"Codex · {label}"} for m, label in agents.codex_models()]
    return choices


def model_label(model: str | None) -> str:
    """Returns the name the pickers show for `model`, or the default's name for none."""
    if not model:
        return default_label()
    return next((c["label"] for c in model_choices() if c["id"] == model), model)


def default_label() -> str:
    """Names what a session runs on when nothing picks a model."""
    return "Codex default" if agents.of_model(None) == agents.CODEX else "Claude default"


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


def store(key: str, value: object) -> None:
    """Writes one preference, or removes it for `None`, keeping every other one.

    Every setter goes through here with a value its `clean_*` check already passed.
    """
    values = load()
    if value is None:
        values.pop(key, None)
    else:
        values[key] = value
    save(values)


def model() -> str | None:
    """The board's default model, or `None` to leave the flag off."""
    return clean_model(load().get("model"))


def set_model(value: object) -> str | None:
    chosen = clean_model(value)
    store("model", chosen)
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
    store("prompts", value)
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
    chosen = clean_lanes(value, pool_total)
    # Storing the default would pin the count if the pool were resized.
    store("lanes", None if chosen == pool_total else chosen)
    return chosen


# The editors a worktree can be opened in: id, label and the macOS app `open -a`
# names, `None` for the system default. An allow-list because the app reaches a
# command line. The first one installed is the default.
EDITORS = (
    ("zed", "Zed", "Zed"),
    ("cursor", "Cursor", "Cursor"),
    ("vscode", "VS Code", "Visual Studio Code"),
    ("sublime", "Sublime Text", "Sublime Text"),
    ("default", "System default", None),
)


def editor_app(editor_id: object) -> tuple[str, str | None] | None:
    """Returns the label and app of an allowed editor id, or `None` for any other value."""
    for known, label, app in EDITORS:
        if known == editor_id:
            return label, app
    return None


def installed_editors() -> list[dict]:
    """Returns the editors this machine has, as `{"id", "label"}` in table order."""
    return [
        {"id": known, "label": label}
        for known, label, app in EDITORS
        if platforms.app_installed(app)
    ]


def editor() -> str | None:
    """Returns the chosen editor while it is installed, else the first installed one."""
    installed = [e["id"] for e in installed_editors()]
    chosen = load().get("editor")
    if chosen in installed:
        return chosen
    return installed[0] if installed else None


def set_editor(value: object) -> str | None:
    """Stores an installed editor, or clears the choice for `None` or an empty value."""
    if value:
        found = editor_app(value)
        if found is None:
            raise ValueError(f"{value!r} is not an editor the board can open")
        if not platforms.app_installed(found[1]):
            raise ValueError(f"{found[0]} is not installed on this machine")
    store("editor", value or None)
    return editor()
