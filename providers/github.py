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

`statusCheckRollup` is the verdict only on a board whose `[github] verdict` is
`checks`. A failure that completes in under `check_noise_seconds` is a workflow
that could not start, such as one with no Actions minutes left, and is dropped
as infrastructure noise rather than read as a test result.
"""

from __future__ import annotations

import datetime as dt
import json
from concurrent.futures import ThreadPoolExecutor

from config import GitHubConfig
from model import PullRequest

from . import run

FIELDS = (
    "number,title,url,headRefName,headRefOid,baseRefName,isDraft,author,createdAt,updatedAt,"
    "mergeable,mergeStateStatus,labels,additions,deletions,statusCheckRollup,state,"
    "reviewDecision,isCrossRepository"
)
# What a search hit needs to draw as a row and then as an overview, in one call.
SEARCH_FIELDS = "number,title,state,isPullRequest,author,labels,updatedAt,commentsCount,url,body"
# A screenful and a bit. Past this the reader is not scanning a list any more,
# they are searching again with better words.
SEARCH_LIMIT = 12
# `gh` keeps issues and pull requests behind separate commands, and each kind is
# asked for on its own so neither can crowd the other out. `issues` alone drops
# every pull request unless it is also passed `--include-prs` — and with that
# flag the two share one ranking, where pull requests win on recency every time
# because each push bumps them. Measured on one query: 11 of 12 slots.
SEARCH_KINDS = ("issues", "prs")
# Long enough that a body reads as a description, short enough that a dozen of
# them are not a megabyte of JSON on a keystroke.
SEARCH_BODY_MAX = 6000
# Two words before anything is asked of GitHub: one letter matches half the
# repository and costs a round trip to say so.
SEARCH_QUERY_MIN = 3
SEARCH_QUERY_MAX = 120
# The board re-renders on every poll and every keystroke, and none of those are
# new questions. Short enough that a freshly filed issue is findable.
SEARCH_TTL_SECONDS = 120


def balance_search(issues: list[dict], pulls: list[dict]) -> list[dict]:
    """Merge the two kinds into one screenful, neither crowding the other out.

    Each kind is guaranteed half the screen, and whatever one leaves unused goes
    to the other, so a query matching only pull requests still fills the list.
    Both inputs arrive newest first, so taking a prefix of each keeps the most
    recent of that kind. The merged list is ordered by recency again, since
    that is what "newest first" means to the reader regardless of kind.
    """
    half = SEARCH_LIMIT // 2
    take_issues = min(len(issues), max(half, SEARCH_LIMIT - len(pulls)))
    take_pulls = min(len(pulls), SEARCH_LIMIT - take_issues)
    merged = issues[:take_issues] + pulls[:take_pulls]
    return sorted(merged, key=lambda row: row.get("updated") or "", reverse=True)


class GitHubPRProvider:
    """Lists open PRs for one repo."""

    kind = "github"
    name = "github"

    def __init__(self, cfg: GitHubConfig) -> None:
        self.cfg = cfg
        self._lookups: dict[str, dict] = {}
        self._details: dict[str, dict] = {}
        self._searches: dict[str, tuple[float, list]] = {}

    def search(self, query: str) -> list[dict]:
        """Issues and pull requests matching free text, newest first.

        Only ever asked when the board's own search found nothing, so this is
        the answer to "it is not here — is it anywhere". Both kinds, because
        the reader searching for a thing they half-remember does not know
        which one it was, and closed and merged ones too, because "we already
        did that, here is where" is the most useful answer this can give. The
        board's own list only ever holds open pull requests, so a merged one
        is exactly what this is for.

        The body comes back in the same call. It is the one field that makes
        the result readable rather than a title to go and look up elsewhere,
        and asking per result would be a round trip each on a list nobody may
        open. Bounded, because a design doc pasted into an issue runs to tens
        of thousands of characters and the overview shows a description, not a
        document.

        Cached briefly by query: the page re-renders on every poll and on
        every keystroke, and none of those are new questions. A failure caches
        nothing, so the next keystroke tries again rather than repeating an
        empty answer for two minutes.
        """
        wanted = " ".join(query.split())[:SEARCH_QUERY_MAX]
        if len(wanted) < SEARCH_QUERY_MIN:
            return []
        hit = self._searches.get(wanted)
        now = dt.datetime.now(dt.UTC).timestamp()
        if hit is not None and now - hit[0] < SEARCH_TTL_SECONDS:
            return hit[1]
        # Asked together rather than one after the other: each is a round trip
        # of well over a second, and the reader is waiting on a keystroke.
        with ThreadPoolExecutor(
            max_workers=len(SEARCH_KINDS), thread_name_prefix="board-search"
        ) as pool:
            issues, pulls = pool.map(lambda kind: self._search_kind(kind, wanted), SEARCH_KINDS)
        if issues is None and pulls is None:
            return []
        found = balance_search(issues or [], pulls or [])
        # Cached only when both halves answered. A kind that failed would
        # otherwise be missing from this query for two minutes, and a list with
        # no pull requests in it reads as "there are none" rather than as "that
        # half did not answer".
        if issues is not None and pulls is not None:
            self._searches[wanted] = (now, found)
        return found

    def _search_kind(self, kind: str, wanted: str) -> list[dict] | None:
        """One kind's matches, newest first, or `None` if GitHub did not answer."""
        try:
            raw = run(
                [
                    "gh",
                    "search",
                    kind,
                    wanted,
                    "--repo",
                    self.cfg.repo,
                    "--limit",
                    str(SEARCH_LIMIT),
                    "--sort",
                    "updated",
                    "--json",
                    SEARCH_FIELDS,
                ],
                timeout=30,
            )
            payload = json.loads(raw)
        except (RuntimeError, ValueError, OSError):
            return None
        if not isinstance(payload, list):
            return None
        return [self._search_row(row) for row in payload if isinstance(row, dict)]

    @staticmethod
    def _search_row(row: dict) -> dict:
        """One search hit, reduced to what the row and its overview draw."""
        body = str(row.get("body") or "")
        return {
            "number": row.get("number"),
            "title": row.get("title") or "",
            "state": str(row.get("state") or "").lower(),
            "pull": bool(row.get("isPullRequest")),
            "author": ((row.get("author") or {}).get("login")) or "",
            "labels": [lb.get("name") for lb in (row.get("labels") or []) if lb.get("name")][:4],
            "updated": row.get("updatedAt") or "",
            "comments": row.get("commentsCount") or 0,
            "url": row.get("url") or "",
            "body": body[:SEARCH_BODY_MAX],
            "truncated": len(body) > SEARCH_BODY_MAX,
        }

    def read(self) -> dict:
        author = ["--author", self.cfg.author] if self.cfg.author else []
        raw = run(
            [
                "gh",
                "pr",
                "list",
                "--repo",
                self.cfg.repo,
                "--state",
                "open",
                *author,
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

    def detail(self, number: str) -> dict | None:
        """The body and linked issues for one pull request, fetched on demand.

        Deliberately not in `FIELDS`. That field set is fetched for every open
        pull request on the list poll — around forty of them, every 45 seconds —
        and a body runs to ten thousand characters, so carrying it there would
        pay for forty descriptions a minute to render at most one. This is asked
        for only when somebody opens the drawer.

        Issue titles need their own call each: `closingIssuesReferences` carries
        a number and a URL and no title, and "closes #3335" alone tells the
        reader nothing they did not already have. A pull request links none or
        one in practice, so the cost is bounded; a failed title is dropped
        rather than failing the whole read, since the number still links out.
        """
        cached = self._details.get(number)
        if cached is not None:
            return cached
        try:
            raw = run(
                [
                    "gh",
                    "pr",
                    "view",
                    number,
                    "--repo",
                    self.cfg.repo,
                    "--json",
                    "body,closingIssuesReferences",
                ],
                timeout=30,
            )
            payload = json.loads(raw)
        except (RuntimeError, ValueError, OSError):
            return None
        if not isinstance(payload, dict):
            return None
        issues = []
        for ref in payload.get("closingIssuesReferences") or []:
            num = str(ref.get("number") or "").strip()
            if not num.isdigit():
                continue
            entry = {"number": num, "url": ref.get("url") or "", "title": ""}
            try:
                got = json.loads(
                    run(
                        ["gh", "issue", "view", num, "--repo", self.cfg.repo, "--json", "title"],
                        timeout=20,
                    )
                )
                entry["title"] = str(got.get("title") or "")
            except (RuntimeError, ValueError, OSError):
                pass
            issues.append(entry)
        out = {"body": str(payload.get("body") or ""), "issues": issues}
        # Cached for the process lifetime, like `lookup`. A description does
        # change, so the board is restarted to see an edit — which it is,
        # constantly. Re-reading it every open would spend a `gh` call on a
        # string that is the same one it showed a moment ago.
        self._details[number] = out
        return out


def parse_ts(value: object) -> float | None:
    if not isinstance(value, str) or not value:
        return None
    try:
        return dt.datetime.fromisoformat(value.replace("Z", "+00:00")).timestamp()
    except ValueError:
        return None


def check_name(check: dict) -> str:
    """What GitHub calls a check: a check run's name, a commit status's context."""
    return str(check.get("name") or check.get("context") or "")


def summarise_checks(
    rollup: object, noise_seconds: float, required: tuple[str, ...] = ()
) -> tuple[str, str | None, tuple[str, ...]]:
    """Reduce a check rollup to one word, after dropping the noise.

    Returns the word, a note on what was dropped, and the names of the checks
    that failed. With `required` only those checks count, and one GitHub has not
    reported yet is still running. The word is `none` when nothing counted,
    which is the honest answer on a repo whose CI is switched off: it is not
    `passed`.
    """
    checks = [c for c in rollup if isinstance(c, dict)] if isinstance(rollup, list) else []
    if required:
        checks = [c for c in checks if check_name(c) in required]
    running = len(set(required) - {check_name(c) for c in checks})
    failed: list[str] = []
    passed = 0
    dropped = 0
    for check in checks:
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
            failed.append(check_name(check) or "unnamed")
            continue
        if state in ("SUCCESS", "NEUTRAL", "SKIPPED"):
            passed += 1
    note = None
    if dropped:
        note = f"{dropped} check(s) dropped as noise: they failed in under {noise_seconds:g}s"
    if failed:
        return "failed", note, tuple(failed)
    if running:
        return "running", note, ()
    if passed:
        return "passed", note, ()
    return "none", note, ()


def to_pull_request(raw: dict, cfg: GitHubConfig) -> PullRequest | None:
    number = raw.get("number")
    if not isinstance(number, int):
        return None
    created = parse_ts(raw.get("createdAt"))
    updated = parse_ts(raw.get("updatedAt"))
    author = raw.get("author")
    labels = raw.get("labels")
    checks, checks_detail, failing = summarise_checks(
        raw.get("statusCheckRollup"), cfg.check_noise_seconds, cfg.required_checks
    )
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
        checks_failing=failing,
        review=str(raw.get("reviewDecision") or "") or None,
        fork=bool(raw.get("isCrossRepository")),
    )
