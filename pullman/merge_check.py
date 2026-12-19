"""Read-only merge checks for the board and the agent about to run gh pr merge."""

from __future__ import annotations

import json
import os
import re
import subprocess

from .config import GitHubConfig
from .providers.github import check_name, latest_checks

FIELDS = (
    "number,state,isDraft,headRefOid,mergeable,mergeStateStatus,reviewDecision,statusCheckRollup"
)


def _read(*args: str) -> object:
    # Always name the configured repo. A session may have another project in GH_REPO.
    env = {k: v for k, v in os.environ.items() if k != "GH_REPO"}
    result = subprocess.run(  # noqa: S603 - fixed gh subcommands, no shell
        ["gh", *args], env=env, capture_output=True, text=True, timeout=30, check=True
    )
    return json.loads(result.stdout)


def _approvals(cfg: GitHubConfig, number: str, head: str) -> list[str]:
    if not cfg.required_approvers:
        return []
    pages = _read(
        "api", "--paginate", "--slurp", f"repos/{cfg.repo}/pulls/{number}/reviews?per_page=100"
    )
    if not isinstance(pages, list) or not all(isinstance(page, list) for page in pages):
        raise ValueError("invalid reviews")
    # GitHub returns reviews in submission order. Never revive a dismissed approval.
    latest = {}
    for page in pages:
        for review in page:
            login = (review.get("user") or {}).get("login")
            if login and review.get("state") != "PENDING":
                latest[login.lower()] = review
    reasons = []
    for name in cfg.required_approvers:
        review = latest.get(name.lower(), {})
        if review.get("state") != "APPROVED" or review.get("commit_id") != head:
            reasons.append(f"waiting for {name} to approve {head[:9]}")
    return reasons


def _checks(rollup: object, required: tuple[str, ...]) -> list[str]:
    if not isinstance(rollup, list) or not all(isinstance(item, dict) for item in rollup):
        raise ValueError("invalid checks")
    reasons = []
    seen = set()
    for check in latest_checks(rollup):
        name = check_name(check)
        if required and name not in required:
            continue
        seen.add(name)
        state = check.get("conclusion") or check.get("state") or check.get("status")
        if check.get("status") not in (None, "COMPLETED"):
            state = check["status"]
        if state != "SUCCESS" and not (not required and state == "SKIPPED"):
            reasons.append(f"{name or 'unnamed check'}: {state or 'unknown'}")
    return [*reasons, *(f"missing check: {name}" for name in required if name not in seen)]


def blockers(cfg: GitHubConfig, number: str, head: str) -> list[str]:
    """A clean diff is insufficient. Require GitHub to report the PR itself as CLEAN too."""
    if not re.fullmatch(r"[1-9][0-9]*", number) or not re.fullmatch(r"[0-9a-f]{40}", head):
        return ["need a pull request number and its full head SHA"]
    try:
        reasons = _approvals(cfg, number, head)
        pr = _read("pr", "view", number, "--repo", cfg.repo, "--json", FIELDS)
        if (
            not isinstance(pr, dict)
            or pr.get("number") != int(number)
            or pr.get("headRefOid") != head
        ):
            return ["pull request or head changed, refresh and check again"]
        if pr.get("state") != "OPEN" or pr.get("isDraft") is not False:
            reasons.append("pull request must be open and ready for review")
        if pr.get("mergeable") != "MERGEABLE" or pr.get("mergeStateStatus") != "CLEAN":
            reasons.append(f"GitHub merge status: {pr.get('mergeStateStatus') or 'unknown'}")
        if pr["reviewDecision"] not in (None, "", "APPROVED"):
            reasons.append(f"review: {pr['reviewDecision']}")
        return reasons + _checks(pr["statusCheckRollup"], cfg.required_checks)
    except (AttributeError, KeyError, OSError, TypeError, ValueError, subprocess.SubprocessError):
        return ["could not verify the pull request on GitHub"]
