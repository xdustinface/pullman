"""Board-wide preferences, durable beside the work prompts.

One file, in the board's own state directory, for the choices that belong to
the board rather than to a single card or a single browser tab. Today that is
the model its Claude sessions run on.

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
import os

import todos

# The models the board is willing to launch, by their Claude CLI alias.
#
# An allow-list rather than a free-text field, and not merely for tidiness: the
# chosen value is interpolated into the command string a session is spawned
# with, which reaches `bash -lc`. Anything arriving from the page is therefore
# checked against this tuple and dropped if it is not on it, so the worst a
# malformed or hostile value can do is leave the flag off.
MODELS = ("fable", "opus", "sonnet", "haiku")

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
    return text if text in MODELS else None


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
    path = _path()
    tmp = path.with_suffix(f".tmp-{os.getpid()}")
    tmp.write_text(json.dumps(values, indent=2) + "\n", "utf-8")
    tmp.replace(path)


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
