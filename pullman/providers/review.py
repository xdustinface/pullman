"""The open pull requests waiting on the operator's review, as `[review] command` names them.

The command prints a JSON list, one entry per pull request:

    [{"number": 123, "why": "approved by kestrel-review, self-reviewed"}]

`why` is optional. The command runs in the main checkout. With `[github] author` set, the
board's own list holds only that author's pull requests, so each one named here is read on
its own. Listing every author's instead times out on a busy repository.
"""

from __future__ import annotations

import json
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from ..config import ReviewConfig
from . import run
from .github import GitHubPRProvider

# Bounds what a runaway command can put on the page, and the reads it costs.
MAX_FLAGGED = 50
READERS = 8
WHY_MAX = 160


def flagged(payload: object) -> list[dict]:
    """Returns the entries a command's answer names, or raises ValueError naming what is wrong."""
    if not isinstance(payload, list):
        raise ValueError("the answer must be a JSON list")
    if len(payload) > MAX_FLAGGED:
        raise ValueError(f"the answer names {len(payload)}, more than {MAX_FLAGGED}")
    out: dict[int, dict] = {}
    for i, entry in enumerate(payload):
        where = f"entry #{i + 1}"
        if not isinstance(entry, dict):
            raise ValueError(f"{where} must be an object")
        number = entry.get("number")
        if isinstance(number, bool) or not isinstance(number, int) or number <= 0:
            raise ValueError(f"{where} number must be a pull request number")
        why = entry.get("why")
        if why is not None and not isinstance(why, str):
            raise ValueError(f"{where} why must be a string")
        out.setdefault(number, {"number": number, "why": (why or "").strip()[:WHY_MAX] or None})
    return list(out.values())


class ReviewProvider:
    """Runs `[review] command`, and reads the pull requests it names that the board lacks."""

    kind = "review"
    name = "review"

    def __init__(self, cfg: ReviewConfig, github: GitHubPRProvider, root: Path) -> None:
        self.cfg = cfg
        self.github = github
        self.root = root

    def read(self) -> dict:
        raw = run(list(self.cfg.command), cwd=self.root, timeout=120)
        try:
            payload = json.loads(raw)
        except ValueError as exc:
            raise RuntimeError(f"the command did not print JSON: {exc}") from exc
        try:
            named = flagged(payload)
        except ValueError as exc:
            raise RuntimeError(f"the command's JSON is not a review list: {exc}") from exc
        # None means the board's own list already holds every author's pull requests.
        pulls = None
        if self.github.cfg.author and named:
            numbers = [str(entry["number"]) for entry in named]
            with ThreadPoolExecutor(
                max_workers=min(READERS, len(numbers)), thread_name_prefix="board-review"
            ) as pool:
                pulls = [pull for pull in pool.map(self._view, numbers) if pull is not None]
            if not pulls:
                raise RuntimeError(
                    f"none of the {len(numbers)} pull requests to review could be read"
                )
        return {"flagged": named, "pulls": pulls}

    def _view(self, number: str) -> dict | None:
        """Returns one pull request, or None when it cannot be read.

        A failed read leaves only that one out, and the panel names it as missing.
        """
        try:
            return self.github.view(number)
        except (RuntimeError, OSError):
            return None
