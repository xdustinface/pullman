"""An escape hatch: any command that prints JSON in the shape below becomes a panel.

Projects differ in what else is worth watching, and the board should not need a
new provider module for each one. A `[[providers]]` entry names a command whose
stdout is one JSON object, drawn in the machine panel by one generic renderer:

    {
      "title":   "Nightly",                  optional, replaces the configured title
      "status":  "red",                      optional word shown as a chip by the title
      "tone":    "bad",                      optional colour of that chip: ok, warn or bad
      "summary": "Running ios at 1a2b3c.",   optional line under the title
      "rows": [                              optional, at most MAX_ROWS
        {"label": "ios", "value": "green", "tone": "ok",
         "detail": "at 1a2b3c4d5e", "at": 1764000000}
      ],
      "link": {"url": "https://ci.example/run/42", "label": "Open the run"}
    }

Every row key is optional, but a row needs one of `label`, `value` or `detail`.
`value` is drawn as a chip coloured by the row's `tone`, and `at` (epoch
seconds) as an age. A `link` must be http or https. Anything else makes the
panel say what is wrong with the answer, rather than draw a guess.
"""

from __future__ import annotations

import json

from config import ExecProviderConfig

from . import run

TONES = ("ok", "warn", "bad")
# Enough for a status list, and a bound on what a runaway command can put on
# the page.
MAX_ROWS = 50


def _text(table: dict, key: str, where: str) -> str | None:
    value = table.get(key)
    if value is not None and not isinstance(value, str):
        raise ValueError(f"{where} {key} must be a string")
    return value or None


def _tone(table: dict, where: str) -> str | None:
    tone = _text(table, "tone", where)
    if tone is not None and tone not in TONES:
        raise ValueError(f"{where} tone must be one of {', '.join(TONES)}")
    return tone


def _row(entry: object, where: str) -> dict:
    if not isinstance(entry, dict):
        raise ValueError(f"{where} must be an object")
    row = {key: _text(entry, key, where) for key in ("label", "value", "detail")}
    if not any(row.values()):
        raise ValueError(f"{where} needs a label, value or detail")
    at = entry.get("at")
    if at is not None and (isinstance(at, bool) or not isinstance(at, (int, float))):
        raise ValueError(f"{where} at must be a number of seconds")
    return {**row, "tone": _tone(entry, where), "at": at}


def view(payload: object) -> dict:
    """The panel a provider's answer describes, or ValueError naming what is wrong."""
    if not isinstance(payload, dict):
        raise ValueError("the answer must be a JSON object")
    rows = payload.get("rows", [])
    if not isinstance(rows, list):
        raise ValueError("rows must be a list")
    if len(rows) > MAX_ROWS:
        raise ValueError(f"rows holds {len(rows)}, more than {MAX_ROWS}")
    link = payload.get("link")
    if link is not None:
        if not isinstance(link, dict):
            raise ValueError("link must be an object with a url")
        url = _text(link, "url", "link")
        if not url or not url.startswith(("https://", "http://")):
            raise ValueError("link url must be an http or https address")
        link = {"url": url, "label": _text(link, "label", "link") or url}
    return {
        "title": _text(payload, "title", "the answer"),
        "status": _text(payload, "status", "the answer"),
        "tone": _tone(payload, "the answer"),
        "summary": _text(payload, "summary", "the answer"),
        "rows": [_row(entry, f"row #{i + 1}") for i, entry in enumerate(rows)],
        "link": link,
    }


class ExecProvider:
    """Runs a configured command and reads its stdout as a panel."""

    kind = "exec"

    def __init__(self, cfg: ExecProviderConfig) -> None:
        self.cfg = cfg
        self.name = cfg.name

    def read(self) -> dict:
        raw = run(list(self.cfg.command), timeout=60)
        try:
            payload = json.loads(raw)
        except ValueError as exc:
            raise RuntimeError(f"the command did not print JSON: {exc}") from exc
        try:
            shown = view(payload)
        except ValueError as exc:
            raise RuntimeError(f"the command's JSON is not a provider panel: {exc}") from exc
        return {"command": list(self.cfg.command), "view": shown}
