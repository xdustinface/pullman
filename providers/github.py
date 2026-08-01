"""Open pull requests, read through `gh`.

This is the one expensive read on the board (about four seconds against a repo
with forty open PRs), so it is always served from cache and refreshed off the
request thread. When the refresh fails, whether offline, unauthenticated or rate
limited, the last good payload is served with its age and the error attached,
because a board that renders an empty PR list while GitHub is unreachable is
worse than no board at all.

Two GitHub fields need judgement rather than display.

`mergeable` is real, but UNKNOWN is not a state: GitHub computes it lazily, so
UNKNOWN means "ask again in a moment", and it renders as "computing".

`statusCheckRollup` is not real here. With Actions minutes exhausted the checks
that appear are workflows that failed to start, which complete in under a
second. Any failure that fast is dropped as infrastructure noise, and the panel
says checks are not the source of truth.
"""

from __future__ import annotations

import datetime as dt
import json

from config import GitHubConfig
from model import PullRequest

from . import run

FIELDS = (
    "number,title,url,headRefName,headRefOid,baseRefName,isDraft,author,createdAt,updatedAt,"
    "mergeable,mergeStateStatus,labels,additions,deletions,statusCheckRollup,state"
)


class GitHubPRProvider:
    """Lists open PRs for one repo."""

    kind = "github"
    name = "github"

    def __init__(self, cfg: GitHubConfig) -> None:
        self.cfg = cfg
        self._lookups: dict[str, dict] = {}

    def read(self) -> dict:
        raw = run(
            [
                "gh",
                "pr",
                "list",
                "--repo",
                self.cfg.repo,
                "--state",
                "open",
                "--limit",
                str(self.cfg.limit),
                "--json",
                FIELDS,
            ],
            timeout=90,
        )
        try:
            payload = json.loads(raw)
        except ValueError as exc:
            raise RuntimeError(f"gh returned output that is not JSON: {exc}") from exc
        if not isinstance(payload, list):
            raise RuntimeError("gh returned something other than a list of pull requests")
        return {"repo": self.cfg.repo, "pulls": payload}

    def lookup(self, number: str) -> dict | None:
        """One pull request by number, for pulls outside the open list.

        Cached for the process lifetime: this exists to render merged pulls
        whose sessions are still alive, and a merged pull's record is final for
        every field the board shows. A reopened pull re-enters the open list,
        which always wins over this cache.
        """
        cached = self._lookups.get(number)
        if cached is not None:
            return cached
        try:
            raw = run(
                ["gh", "pr", "view", number, "--repo", self.cfg.repo, "--json", FIELDS],
                timeout=30,
            )
            payload = json.loads(raw)
        except (RuntimeError, ValueError, OSError):
            return None
        if not isinstance(payload, dict):
            return None
        self._lookups[number] = payload
        return payload


def parse_ts(value: object) -> float | None:
    if not isinstance(value, str) or not value:
        return None
    try:
        return dt.datetime.fromisoformat(value.replace("Z", "+00:00")).timestamp()
    except ValueError:
        return None


def summarise_checks(rollup: object, noise_seconds: float) -> tuple[str, str | None]:
    """Reduce a check rollup to one word, after dropping the noise.

    Returns `none` when there is nothing to report, which is the honest answer
    on a repo whose CI is switched off: it is not `passing`.
    """
    if not isinstance(rollup, list) or not rollup:
        return "none", None
    running = 0
    failed = 0
    passed = 0
    dropped = 0
    for check in rollup:
        if not isinstance(check, dict):
            continue
        state = str(check.get("conclusion") or check.get("state") or "").upper()
        status = str(check.get("status") or "").upper()
        if status in ("IN_PROGRESS", "QUEUED", "PENDING", "WAITING") or state == "PENDING":
            running += 1
            continue
        if state in ("FAILURE", "TIMED_OUT", "CANCELLED", "ACTION_REQUIRED", "ERROR"):
            started = parse_ts(check.get("startedAt"))
            completed = parse_ts(check.get("completedAt"))
            if (
                started is not None
                and completed is not None
                and (completed - started) < noise_seconds
            ):
                dropped += 1
                continue
            failed += 1
            continue
        if state in ("SUCCESS", "NEUTRAL", "SKIPPED"):
            passed += 1
    note = None
    if dropped:
        note = f"{dropped} check(s) dropped as noise: they failed in under {noise_seconds:g}s"
    if failed:
        return "failed", note
    if running:
        return "running", note
    if passed:
        return "passed", note
    return "none", note


def to_pull_request(raw: dict, cfg: GitHubConfig) -> PullRequest | None:
    number = raw.get("number")
    if not isinstance(number, int):
        return None
    created = parse_ts(raw.get("createdAt"))
    updated = parse_ts(raw.get("updatedAt"))
    author = raw.get("author")
    labels = raw.get("labels")
    checks, checks_detail = summarise_checks(raw.get("statusCheckRollup"), cfg.check_noise_seconds)
    return PullRequest(
        number=number,
        title=str(raw.get("title") or ""),
        branch=str(raw.get("headRefName") or ""),
        base=str(raw.get("baseRefName") or "") or None,
        url=str(raw.get("url") or ""),
        draft=bool(raw.get("isDraft")),
        author=str(author.get("login"))
        if isinstance(author, dict) and author.get("login")
        else None,
        created_at=raw.get("createdAt") if isinstance(raw.get("createdAt"), str) else None,
        updated_at=raw.get("updatedAt") if isinstance(raw.get("updatedAt"), str) else None,
        created_ts=created,
        updated_ts=updated,
        additions=int(raw.get("additions") or 0),
        deletions=int(raw.get("deletions") or 0),
        labels=tuple(
            str(item.get("name"))
            for item in (labels if isinstance(labels, list) else [])
            if isinstance(item, dict) and item.get("name")
        ),
        mergeable=str(raw.get("mergeable") or "UNKNOWN").upper(),
        merge_state=str(raw.get("mergeStateStatus") or "") or None,
        state=str(raw.get("state") or "OPEN").upper(),
        head_sha=str(raw.get("headRefOid") or "") or None,
        checks=checks,
        checks_detail=checks_detail,
    )
