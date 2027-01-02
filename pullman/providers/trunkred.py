"""The open claims on a red trunk, as the repo's claims script lists them.

The script runs instead of its files being read, because `list` also settles a
claim whose fix has merged. It runs in the main checkout to see the trunk's record.
"""

from __future__ import annotations

import contextlib
import json
import re
from pathlib import Path

from ..config import TrunkRedConfig
from . import run

OPEN_STATUSES = ("suspected", "confirmed")
SHA_RE = re.compile(r"[0-9a-f]{7,40}")
# How a squash merge and a merge commit name their pull request.
MERGED_RE = re.compile(r"\(#(\d+)\)$|^Merge pull request #(\d+)")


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
        for claim in claims:
            claim["broke"] = self._broke(claim.get("broke_sha"))
        return {"script": str(self.script), "claims": claims}

    def _broke(self, sha: object) -> dict | None:
        """Returns the commit a claim blames: its `subject`, when it landed and its `pr`."""
        if not isinstance(sha, str) or not SHA_RE.fullmatch(sha):
            return None
        # The checkout may not have fetched it yet.
        with contextlib.suppress(OSError, RuntimeError, ValueError):
            raw = run(["git", "log", "-1", "--format=%ct%x09%s", sha, "--"], cwd=self.checkout)
            at, _, subject = raw.strip().partition("\t")
            named = MERGED_RE.search(subject)
            number = int(named[1] or named[2]) if named else None
            return {"sha": sha, "at": float(at), "subject": subject, "pr": number}
        return None
