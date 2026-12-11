#!/usr/bin/env python3
"""Names the open pull requests a review bot approved and their author self-reviewed.

A `[review] command` for Pullman. It prints the JSON list the board reads:

    [{"number": 123, "why": "approved by manki-review, self-reviewed by octocat"}]

A pull request is named when all of these hold:

- it is not a draft, and is not yours;
- you have not approved or requested changes on its head commit already;
- the approver's last approve, request-changes or dismiss review approves the head commit;
- its author or an assignee posted the self-review phrase for that head.

The phrase is the one dashpay's PR hygiene bot reads: a comment or review body that is only
`/self-reviewed`, `/self-review`, `/selfreview` or `/self review`, in any case, optionally
followed by the head's full commit hash. An edited comment does not count, a review body counts
only on the head commit, and a bare phrase counts only once the head commit exists.

    review-self-reviewed.py --repo dashpay/rust-dashcore --approver manki-review
"""

from __future__ import annotations

import argparse
import datetime as dt
import json
import re
import subprocess
import sys

# Copied from dashpay/stale_prs_are_bad, pr_review/policy.py.
ATTESTATION = re.compile(r"/self[- ]?review(?:ed)?(?:\s+(?P<head>[0-9a-fA-F]{40}))?", re.IGNORECASE)
DECISIVE = ("APPROVED", "CHANGES_REQUESTED", "DISMISSED")

QUERY = """
query($owner: String!, $name: String!, $after: String) {
  viewer { login }
  repository(owner: $owner, name: $name) {
    pullRequests(states: OPEN, first: 50, after: $after) {
      pageInfo { hasNextPage endCursor }
      nodes {
        number
        isDraft
        headRefOid
        author { login __typename }
        assignees(first: 20) { nodes { login } }
        commits(last: 1) { nodes { commit { oid committedDate } } }
        reviews(last: 100) {
          nodes { author { login __typename } state body submittedAt commit { oid } }
        }
        comments(last: 100) {
          nodes { author { login __typename } body createdAt includesCreatedEdit }
        }
      }
    }
  }
}
"""


def login(actor: dict | None) -> str:
    """Returns an actor's login in lower case, without the `[bot]` suffix REST adds."""
    return str((actor or {}).get("login") or "").lower().removesuffix("[bot]")


def is_bot(actor: dict | None) -> bool:
    return (actor or {}).get("__typename") == "Bot"


def when(value: object) -> float:
    try:
        return dt.datetime.fromisoformat(str(value).replace("Z", "+00:00")).timestamp()
    except ValueError:
        return 0.0


def nodes(connection: dict | None) -> list[dict]:
    return [n for n in (connection or {}).get("nodes") or [] if isinstance(n, dict)]


def last_decision(reviews: list[dict], who: str) -> dict | None:
    """Returns the last review by `who` that approved, requested changes or was dismissed."""
    mine = [r for r in reviews if login(r.get("author")) == who and r.get("state") in DECISIVE]
    # GitHub lists reviews oldest first, so a stable sort keeps that order between equal times.
    return sorted(mine, key=lambda r: when(r.get("submittedAt")))[-1] if mine else None


def decided(review: dict | None, head: str, states: tuple[str, ...] = ("APPROVED",)) -> bool:
    """Whether `review` is in one of `states` and was left on the commit `head`."""
    if review is None or review.get("state") not in states:
        return False
    return str((review.get("commit") or {}).get("oid") or "").lower() == head


def attester(pr: dict, me: str) -> str | None:
    """Returns who self-reviewed the head commit, or None when nobody it counts for did."""
    head = str(pr.get("headRefOid") or "").lower()
    commits = nodes(pr.get("commits"))
    head_time = when(commits[-1]["commit"].get("committedDate")) if commits else None
    holders = {login(pr.get("author"))} | {login(a) for a in nodes(pr.get("assignees"))}
    holders.discard(me)
    written = [
        (c.get("author"), c.get("body"), c.get("createdAt"))
        for c in nodes(pr.get("comments"))
        if not c.get("includesCreatedEdit")
    ]
    written += [
        (r.get("author"), r.get("body"), r.get("submittedAt"))
        for r in nodes(pr.get("reviews"))
        if str((r.get("commit") or {}).get("oid") or "").lower() == head
    ]
    for author, body, at in written:
        said = ATTESTATION.fullmatch(str(body or "").strip())
        if not said or is_bot(author) or login(author) not in holders:
            continue
        if said["head"]:
            if said["head"].lower() != head:
                continue
        elif head_time is None or when(at) <= head_time:
            continue
        return str(author["login"])
    return None


def flag(prs: list[dict], me: str, approver: str) -> list[dict]:
    """Returns the pull requests waiting on `me`, newest first, each with why."""
    me, approver = me.lower(), approver.lower().removesuffix("[bot]")
    out = []
    for pr in prs:
        if pr.get("isDraft") or login(pr.get("author")) == me:
            continue
        head = str(pr.get("headRefOid") or "").lower()
        reviews = nodes(pr.get("reviews"))
        mine, bot = last_decision(reviews, me), last_decision(reviews, approver)
        if decided(mine, head, ("APPROVED", "CHANGES_REQUESTED")) or not decided(bot, head):
            continue
        who = attester(pr, me)
        if who is None:
            continue
        out.append(
            {"number": pr["number"], "why": f"approved by {approver}, self-reviewed by {who}"}
        )
    return sorted(out, key=lambda e: -e["number"])


def read(repo: str) -> tuple[str, list[dict]]:
    """Returns the viewer's login and every open pull request, read page by page."""
    owner, _, name = repo.partition("/")
    prs: list[dict] = []
    after = None
    while True:
        argv = [
            "gh",
            "api",
            "graphql",
            "-f",
            f"query={QUERY}",
            "-F",
            f"owner={owner}",
            "-F",
            f"name={name}",
        ]
        if after:
            argv += ["-F", f"after={after}"]
        done = subprocess.run(  # noqa: S603 - an argv list, never a shell
            argv, capture_output=True, text=True, timeout=90, check=False
        )
        if done.returncode != 0:
            raise RuntimeError(
                (done.stderr or done.stdout).strip() or f"gh exited {done.returncode}"
            )
        data = json.loads(done.stdout)["data"]
        page = data["repository"]["pullRequests"]
        prs += nodes(page)
        if not page["pageInfo"]["hasNextPage"]:
            return data["viewer"]["login"], prs
        after = page["pageInfo"]["endCursor"]


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--repo", required=True, help="owner/name")
    parser.add_argument("--approver", required=True, help="the review bot's login")
    args = parser.parse_args()
    if args.repo.count("/") != 1:
        parser.error("--repo must be owner/name")
    try:
        me, prs = read(args.repo)
    except (
        RuntimeError,
        ValueError,
        KeyError,
        TypeError,
        OSError,
        subprocess.SubprocessError,
    ) as exc:
        print(f"review-self-reviewed: {exc}", file=sys.stderr)
        return 1
    json.dump(flag(prs, me, args.approver), sys.stdout)
    print()
    return 0


if __name__ == "__main__":
    sys.exit(main())
