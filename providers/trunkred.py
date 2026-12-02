"""The open claims on a red trunk, as the repo's own record lists them.

Read by running the record's script rather than its files, because `list` is
also what settles a claim whose fix PR has merged: reading the directory would
show a claim as open for as long as nobody else happened to run the script.
The script and the git questions it asks both belong to the main checkout, so a
board running from an older branch still reads the record as the trunk has it.
"""

from __future__ import annotations

import json
from pathlib import Path

from config import TrunkRedConfig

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
