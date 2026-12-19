"""Read-only merge checks for the board and the agent about to run gh pr merge."""

from __future__ import annotations

import json
import re

from .config import GitHubConfig
from .providers import run
from .providers.github import approvals, merge_blockers, missing_approvers

FIELDS = (
    "number,state,isDraft,headRefOid,mergeable,mergeStateStatus,reviewDecision,statusCheckRollup"
)


def valid_target(number: str, head: str) -> bool:
    return bool(re.fullmatch(r"[1-9][0-9]*", number) and re.fullmatch(r"[0-9a-f]{40}", head))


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
        return reasons + merge_blockers(pr, cfg)
    except (RuntimeError, OSError) as exc:
        return [f"could not verify the pull request on GitHub: {str(exc)[:240]}"]
    except (AttributeError, KeyError, TypeError, ValueError):
        return ["could not verify the pull request: invalid GitHub response"]
