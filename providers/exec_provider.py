"""An escape hatch: any command that prints JSON becomes a panel.

Projects differ in what else is worth watching, and the board should not need a
new provider module for each one. A `[[providers]]` entry names a command whose
stdout is parsed as JSON and handed to the page as-is.
"""

from __future__ import annotations

import json

from config import ExecProviderConfig

from . import run


class ExecProvider:
    """Runs a configured command and parses its stdout as JSON."""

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
        return {"command": list(self.cfg.command), "payload": payload}
