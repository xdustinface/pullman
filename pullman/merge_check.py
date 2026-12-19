"""Read-only merge checks for the board and the agent about to run gh pr merge."""

from __future__ import annotations

import json
import re

from .config import GitHubConfig
from .providers import run
from .providers.github import approvals, check_name, latest_checks, missing_approvers

FIELDS = (
    "number,state,isDraft,headRefOid,mergeable,mergeStateStatus,reviewDecision,statusCheckRollup"
)


def valid_target(number: str, head: str) -> bool:
    return bool(re.fullmatch(r"[1-9][0-9]*", number) and re.fullmatch(r"[0-9a-f]{40}", head))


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
    """Check approvals first and re-read the live head and GitHub policy last."""
    if not valid_target(number, head):
        return ["need a pull request number and its full head SHA"]
    try:
        approved = approvals(cfg.repo, [int(number)])[int(number)] if cfg.required_approvers else {}
        reasons = [
            f"waiting for {name} to approve {head[:9]}"
            for name in missing_approvers(cfg, approved, head)
        ]
        pr = json.loads(
            run(
                ["gh", "pr", "view", number, "--repo", cfg.repo, "--json", FIELDS],
                env={"GH_REPO": ""},
            )
        )
        if (
            not isinstance(pr, dict)
            or pr.get("number") != int(number)
            or pr.get("headRefOid") != head
        ):
            return ["pull request or head changed, refresh and check again"]
        if pr.get("state") != "OPEN" or pr.get("isDraft") is not False:
            reasons.append("pull request must be open and ready for review")
        # Optional jobs can leave the aggregate unstable. GitHub still enforces
        # its own required checks via BLOCKED, even with a shorter local list.
        allowed = ("CLEAN", "UNSTABLE", "HAS_HOOKS") if cfg.required_checks else ("CLEAN",)
        if pr.get("mergeable") != "MERGEABLE" or pr.get("mergeStateStatus") not in allowed:
            reasons.append(f"GitHub merge status: {pr.get('mergeStateStatus') or 'unknown'}")
        if pr["reviewDecision"] not in (None, "", "APPROVED"):
            reasons.append(f"review: {pr['reviewDecision']}")
        return reasons + _checks(pr["statusCheckRollup"], cfg.required_checks)
    except (RuntimeError, OSError) as exc:
        return [f"could not verify the pull request on GitHub: {str(exc)[:240]}"]
    except (AttributeError, KeyError, TypeError, ValueError):
        return ["could not verify the pull request: invalid GitHub response"]
