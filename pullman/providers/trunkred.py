"""The open claims on a red trunk, as the repo's claims script lists them.

The script runs instead of its files being read, because `list` also settles a
claim whose fix has merged. It runs in the main checkout to see the trunk's record.
"""

from __future__ import annotations

import json
from pathlib import Path

from ..config import CI_RED_SCRIPT, TrunkRedConfig
from . import run

OPEN_STATUSES = ("suspected", "confirmed")


class TrunkRedProvider:
    """Runs `<script> --repo <checkout> list --json` and keeps the open claims."""

    kind = "trunk-red"

    def __init__(self, cfg: TrunkRedConfig, checkout: Path) -> None:
        self.cfg = cfg
        self.checkout = checkout
        self.script = checkout / cfg.script

    def available(self) -> bool:
        return self.script.is_file()

    def read(self) -> dict:
        raw = run(
            ["python3", str(self.script), "--repo", str(self.checkout), "list", "--json"],
            cwd=self.checkout,
            timeout=30,
            github_auth=str(self.script) == CI_RED_SCRIPT,
        )
        try:
            listed = json.loads(raw)
        except ValueError as exc:
            raise RuntimeError(f"{self.cfg.script} list did not print JSON: {exc}") from exc
        if not isinstance(listed, list):
            raise RuntimeError(f"{self.cfg.script} list did not print a list of claims")
        claims = [
            c
            for c in listed
            if isinstance(c, dict) and c.get("id") and c.get("status") in OPEN_STATUSES
        ]
        return {"script": str(self.script), "claims": claims}
