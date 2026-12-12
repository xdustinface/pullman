"""Open pull requests, read through `gh`.

`mergeable` UNKNOWN means GitHub has not computed it yet, so it renders as "computing".
A check failing in under `check_noise_seconds` is a workflow that could not start
(such as one out of Actions minutes) and is dropped as noise, not read as a result.
"""

from __future__ import annotations

import datetime as dt
import json
import re
from concurrent.futures import ThreadPoolExecutor

from ..config import GitHubConfig, SelfReviewConfig
from ..model import PullRequest
from . import run

FIELDS = (
    "number,title,url,headRefName,headRefOid,baseRefName,isDraft,author,createdAt,updatedAt,"
    "mergeable,mergeStateStatus,labels,additions,deletions,statusCheckRollup,state,"
    "reviewDecision,isCrossRepository"
)
# A merged card shows no checks or review, so its list skips the costly fields.
MERGED_FIELDS = "number,title,url,headRefName,headRefOid,baseRefName,author,updatedAt,state"
SEARCH_FIELDS = "number,title,state,isPullRequest,author,labels,updatedAt,commentsCount,url,body"
SEARCH_LIMIT = 12
# Searched separately, because with `--include-prs` pull requests win every
# recency ranking: each push bumps them.
SEARCH_KINDS = ("issues", "prs")
SEARCH_BODY_MAX = 6000
# Shorter queries match most of the repository and are not sent.
SEARCH_QUERY_MIN = 3
SEARCH_QUERY_MAX = 120
SEARCH_TTL_SECONDS = 120
CLOSED_PAGE = 20
# The open list's REST page, GitHub's largest.
PROBE_PAGE = 100
# Open pull requests whose check runs are probed each time, newest first.
PROBE_CHECKS_MAX = 8
# A mismatch that outlasts this many probes is left to `cache_seconds`. GitHub search,
# which `gh pr list --author` reads, can take a while to list a new pull request.
PROBE_RETRIES = 24
HEADER_END = re.compile(r"\r?\n\r?\n")
# The search qualifier for each filter the closed list offers.
CLOSED_FILTERS = {"all": "", "merged": " is:merged", "closed": " is:unmerged"}
# GitHub search cannot sort by closing time, so the latest touched come first.
CLOSED_QUERY = """
query($q: String!, $first: Int!, $after: String) {
  search(type: ISSUE, query: $q, first: $first, after: $after) {
    pageInfo { hasNextPage endCursor }
    nodes {
      ... on PullRequest {
        number title state url updatedAt closedAt mergedAt body
        author { login }
        labels(first: 4) { nodes { name } }
        comments { totalCount }
      }
    }
  }
}
"""


def balance_search(issues: list[dict], pulls: list[dict]) -> list[dict]:
    """Merges issues and pulls into one list of SEARCH_LIMIT, newest first.

    Each kind gets half, and any half one leaves unused goes to the other.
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
        self._searches: dict[str, tuple[float, list | dict]] = {}
        # The login `gh` posts as, so the board acts only on the viewer's own pull requests.
        self.viewer: str | None = None
        # Each probed REST path's last ETag and body.
        self._etags: dict[str, tuple[str, object]] = {}
        # How many probes in a row each mismatch has forced a re-read for.
        self._retries: dict[str, int] = {}

    def search(self, query: str) -> list[dict]:
        """Returns issues and pull requests in any state matching free text, newest first.

        Cached by query for SEARCH_TTL_SECONDS, since the page re-renders on every
        poll and keystroke. A failure caches nothing, so the next keystroke retries.
        """
        wanted = " ".join(query.split())[:SEARCH_QUERY_MAX]
        if len(wanted) < SEARCH_QUERY_MIN:
            return []
        hit = self._searches.get(wanted)
        now = dt.datetime.now(dt.UTC).timestamp()
        if hit is not None and now - hit[0] < SEARCH_TTL_SECONDS:
            return hit[1]
        with ThreadPoolExecutor(
            max_workers=len(SEARCH_KINDS), thread_name_prefix="board-search"
        ) as pool:
            issues, pulls = pool.map(lambda kind: self._search_kind(kind, wanted), SEARCH_KINDS)
        if issues is None and pulls is None:
            return []
        found = balance_search(issues or [], pulls or [])
        # Cached only when both kinds answered, or a failed kind would stay missing.
        if issues is not None and pulls is not None:
            self._searches[wanted] = (now, found)
        return found

    def _search_kind(self, kind: str, wanted: str) -> list[dict] | None:
        """Returns one kind's matches, newest first, or None if GitHub did not answer."""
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

    def closed(self, which: str, after: str | None) -> dict | None:
        """Returns one page of merged or closed pull requests and the cursor for the next.

        `which` is a key of `CLOSED_FILTERS`. The author filter follows the open list.
        Cached like a search, and None when GitHub did not answer, which caches nothing.
        """
        query = f"repo:{self.cfg.repo} is:pr is:closed sort:updated-desc"
        query += CLOSED_FILTERS[which]
        if self.cfg.author:
            query += f" author:{self.cfg.author}"
        key = f"closed\0{query}\0{after or ''}"
        hit = self._searches.get(key)
        now = dt.datetime.now(dt.UTC).timestamp()
        if hit is not None and now - hit[0] < SEARCH_TTL_SECONDS:
            return hit[1]
        argv = ["gh", "api", "graphql", "-f", f"query={CLOSED_QUERY}", "-f", f"q={query}"]
        argv += ["-F", f"first={CLOSED_PAGE}"]
        if after:
            argv += ["-f", f"after={after}"]
        try:
            found = json.loads(run(argv, timeout=30))["data"]["search"]
            nodes = [n for n in found["nodes"] if isinstance(n, dict) and n.get("number")]
            more = found["pageInfo"]
        except (RuntimeError, ValueError, OSError, KeyError, TypeError):
            return None
        page = {
            "results": [self._closed_row(n) for n in nodes],
            "next": more.get("endCursor") if more.get("hasNextPage") else None,
        }
        self._searches[key] = (now, page)
        return page

    @classmethod
    def _closed_row(cls, node: dict) -> dict:
        """Returns a search row, plus when the pull request was merged or closed."""
        row = cls._search_row(
            {
                **node,
                "isPullRequest": True,
                "labels": (node.get("labels") or {}).get("nodes"),
                "commentsCount": (node.get("comments") or {}).get("totalCount"),
            }
        )
        row["closed"] = node.get("mergedAt") or node.get("closedAt") or ""
        return row

    def read(self) -> dict:
        if self.viewer is None:
            self.viewer = self._read_viewer()
        return {"repo": self.cfg.repo, "pulls": self._list("open", FIELDS)}

    def merged(self, since: float) -> list[dict]:
        """Returns the pull requests merged at or after `since`, or raises RuntimeError."""
        stamp = dt.datetime.fromtimestamp(since, dt.UTC).strftime("%Y-%m-%dT%H:%M:%SZ")
        return self._list("merged", MERGED_FIELDS, f"merged:>={stamp}")

    def _list(self, state: str, fields: str, search: str | None = None) -> list[dict]:
        """Returns `gh pr list` in `state`, with the open list's author filter and limit."""
        author = ["--author", self.cfg.author] if self.cfg.author else []
        query = ["--search", search] if search else []
        raw = run(
            [
                "gh",
                "pr",
                "list",
                "--repo",
                self.cfg.repo,
                "--state",
                state,
                *author,
                *query,
                "--limit",
                str(self.cfg.limit),
                "--json",
                fields,
            ],
            timeout=90,
        )
        try:
            payload = json.loads(raw)
        except ValueError as exc:
            raise RuntimeError(f"gh returned output that is not JSON: {exc}") from exc
        if not isinstance(payload, list):
            raise RuntimeError("gh returned something other than a list of pull requests")
        return payload

    def _read_viewer(self) -> str | None:
        """Returns the login `gh` is signed in as, or None if `gh` did not say."""
        try:
            login = run(["gh", "api", "user", "--jq", ".login"], timeout=30).strip()
        except RuntimeError:
            return None
        return login or None

    def probe(self, pulls: list[dict]) -> bool:
        """Whether GitHub holds news the open list `pulls` lacks, asked without rate limit.

        Each REST read sends its last ETag, and GitHub's "not modified" answer is free.
        A changed open list or check-run list is news. So is an open list or a check
        result that `pulls` contradicts, for up to PROBE_RETRIES probes in a row.
        Raises RuntimeError when GitHub cannot be asked.
        """
        open_path = f"repos/{self.cfg.repo}/pulls?state=open&per_page={PROBE_PAGE}"
        watched = self._unsettled(pulls)
        keep = {open_path} | {self._checks_path(sha) for sha in watched}
        self._etags = {path: held for path, held in self._etags.items() if path in keep}
        # A failed probe keeps the old ETags, so the next probe sees the same change again.
        before = dict(self._etags)
        try:
            changed, rows = self._conditional(open_path)
            mismatched = set()
            if isinstance(rows, list) and self._lists_differ(rows, pulls):
                mismatched.add("open")
            for sha, rollup in watched.items():
                moved, payload = self._conditional(self._checks_path(sha))
                changed = changed or moved
                runs = payload.get("check_runs") if isinstance(payload, dict) else None
                if isinstance(runs, list) and checks_differ(runs, rollup):
                    mismatched.add(sha)
        except BaseException:
            self._etags = before
            raise
        self._retries = {key: self._retries.get(key, 0) + 1 for key in mismatched}
        return changed or any(count <= PROBE_RETRIES for count in self._retries.values())

    def _checks_path(self, sha: str) -> str:
        return f"repos/{self.cfg.repo}/commits/{sha}/check-runs?per_page={PROBE_PAGE}"

    def _conditional(self, path: str) -> tuple[bool, object]:
        """Returns whether `path` changed since it was last read, and its body.

        The first read of a path is not a change, since there is nothing to compare.
        """
        held = self._etags.get(path)
        header = ["-H", f"If-None-Match: {held[0]}"] if held else []
        # `gh` exits 1 on a 304, so the answer is read from its status line.
        raw = run(["gh", "api", "-i", *header, path], timeout=30, check=False)
        parts = HEADER_END.split(raw, maxsplit=1)
        lines = parts[0].splitlines()
        status = lines[0].split()[1] if lines and len(lines[0].split()) > 1 else ""
        if held and status == "304":
            return False, held[1]
        if status != "200":
            raise RuntimeError(f"GitHub answered {path} with {status or 'nothing'}")
        try:
            body = json.loads(parts[1]) if len(parts) > 1 else None
        except ValueError as exc:
            raise RuntimeError(f"GitHub answered {path} with something not JSON") from exc
        etag = next(
            (line.split(":", 1)[1].strip() for line in lines if line.lower().startswith("etag:")),
            "",
        )
        if etag:
            self._etags[path] = (etag, body)
        else:
            self._etags.pop(path, None)
        return held is not None and held[1] != body, body

    def _lists_differ(self, rows: list, pulls: list[dict]) -> bool:
        """Whether the REST open list holds other pull requests than `pulls`.

        Unknowable when either list may be cut short, or when `author` cannot be matched.
        """
        if len(rows) >= PROBE_PAGE or len(pulls) >= self.cfg.limit:
            return False
        author = self.cfg.author
        if author == "@me":
            author = self.viewer
            if author is None:
                return False
        # GitHub logins ignore case, and `gh pr list --author` takes any case.
        wanted = (author or "").removeprefix("app/").lower()
        listed = {
            row.get("number")
            for row in rows
            if isinstance(row, dict)
            and (
                not wanted
                or str((row.get("user") or {}).get("login") or "").removesuffix("[bot]").lower()
                == wanted
            )
        }
        return listed != {pull.get("number") for pull in pulls}

    @staticmethod
    def _unsettled(pulls: list[dict]) -> dict[str, list]:
        """Returns the head commits whose checks can still change, with each one's rollup.

        Those are the newest PROBE_CHECKS_MAX pull requests with a check still running
        or none reported yet.
        """
        out: dict[str, list] = {}
        for pull in sorted(pulls, key=lambda p: -(p.get("number") or 0)):
            sha = pull.get("headRefOid")
            rollup = latest_checks(pull.get("statusCheckRollup") or [])
            if not sha or not isinstance(rollup, list):
                continue
            if not rollup or any(check_state(c) == "running" for c in rollup):
                out[sha] = rollup
            if len(out) >= PROBE_CHECKS_MAX:
                break
        return out

    def lookup(self, number: str) -> dict | None:
        """Returns one pull request by number, for pulls outside the open list.

        A merged or closed pull is cached for the process lifetime, since its fields are final.
        A reopened pull returns to the open list, which wins over this cache. An open one is
        read again, since it can merge.
        """
        cached = self._lookups.get(number)
        if cached is not None:
            return cached
        try:
            payload = self.view(number)
        except (RuntimeError, OSError):
            return None
        if str(payload.get("state") or "OPEN").upper() != "OPEN":
            self._lookups[number] = payload
        return payload

    def view(self, number: str) -> dict:
        """Returns one pull request by number, read now, or raises RuntimeError."""
        raw = run(
            ["gh", "pr", "view", number, "--repo", self.cfg.repo, "--json", FIELDS], timeout=30
        )
        try:
            payload = json.loads(raw)
        except ValueError as exc:
            raise RuntimeError(f"gh returned output that is not JSON: {exc}") from exc
        if not isinstance(payload, dict):
            raise RuntimeError(f"gh returned something other than pull request #{number}")
        return payload

    def detail(self, number: str) -> dict | None:
        """Returns the body and closing issues of one pull request, fetched on demand.

        Kept out of `FIELDS` because the list poll fetches those for every open pull.
        Each issue title costs its own call, since `closingIssuesReferences` has none.
        A failed title is left empty, since the number still links out.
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
        # Cached for the process lifetime: an edited description shows after a restart.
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
    """Returns a check run's name or a commit status's context."""
    return str(check.get("name") or check.get("context") or "")


def run_state(check: dict) -> str | None:
    """Returns one check's state as the check list draws it, or None for any other state.

    The states are `failed`, `running`, `queued`, `pending`, `passed` and `skipped`.
    """
    state = str(check.get("conclusion") or check.get("state") or "").upper()
    status = str(check.get("status") or "").upper()
    if status == "IN_PROGRESS":
        return "running"
    if status in ("QUEUED", "PENDING", "WAITING"):
        return "queued"
    if state == "PENDING":
        return "pending"
    if state in ("FAILURE", "TIMED_OUT", "CANCELLED", "ACTION_REQUIRED", "ERROR"):
        return "failed"
    if state == "SKIPPED":
        return "skipped"
    if state in ("SUCCESS", "NEUTRAL"):
        return "passed"
    return None


VERDICT_STATE = {
    "running": "running",
    "queued": "running",
    "pending": "running",
    "failed": "failed",
    "passed": "passed",
    "skipped": "passed",
}


def check_state(check: dict) -> str | None:
    """Returns `running`, `failed` or `passed` for one check, or None for any other state."""
    return VERDICT_STATE.get(run_state(check) or "")


RUN_ID = re.compile(r"/actions/runs/(\d+)")


def run_id(check: dict) -> int | None:
    """Returns the Actions workflow run a check belongs to, read from its log link."""
    match = RUN_ID.search(str(check.get("detailsUrl") or ""))
    return int(match.group(1)) if match else None


def checks_differ(runs: list, rollup: list) -> bool:
    """Whether a commit's REST check runs show a result its rollup lacks.

    That is a run reported while the rollup holds no check run, or every run
    finished while the rollup still shows a check run running. The rollup's
    commit statuses are left out, since the REST endpoint never lists them.
    """
    runs = [r for r in runs if isinstance(r, dict)]
    if not runs:
        return False
    check_runs = [c for c in rollup if c.get("__typename") != "StatusContext"]
    if not check_runs:
        return True
    finished = all(str(r.get("status") or "").lower() == "completed" for r in runs)
    return finished and any(check_state(c) == "running" for c in check_runs)


def latest_checks(rollup: object) -> object:
    """Returns the rollup with every check another report of it has replaced left out.

    GitHub runs a workflow again on the same commit when its pull request is labelled,
    edited or marked ready, and the rollup holds every run. Only a workflow's newest run
    is kept, and of a check reported twice under one name, only the later report.
    A check without a name cannot be matched to another, so it is always kept.
    """
    if not isinstance(rollup, list):
        return rollup
    checks = [c for c in rollup if isinstance(c, dict)]
    newest: dict[str, int] = {}
    for check in checks:
        workflow, run = check.get("workflowName"), run_id(check)
        if workflow and run is not None:
            newest[workflow] = max(run, newest.get(workflow, run))
    latest: dict[tuple[str, str | int], dict] = {}
    for check in checks:
        workflow, run = check.get("workflowName"), run_id(check)
        if workflow and run is not None and run != newest[workflow]:
            continue
        key = (str(workflow or ""), check_name(check) or id(check))
        held = latest.get(key)
        if held is None or (parse_ts(check.get("startedAt")) or 0) >= (
            parse_ts(held.get("startedAt")) or 0
        ):
            latest[key] = check
    return list(latest.values())


def is_noise(check: dict, noise_seconds: float) -> bool:
    """Whether a check finished in under `noise_seconds`, too fast for a real failure."""
    started = parse_ts(check.get("startedAt"))
    completed = parse_ts(check.get("completedAt"))
    return started is not None and completed is not None and (completed - started) < noise_seconds


def list_checks(
    rollup: object, noise_seconds: float, required: tuple[str, ...] = ()
) -> tuple[dict, ...]:
    """Returns every check for the page's check list: its name, state, times and log link.

    A failure dropped as noise is left out, as `summarise_checks` leaves it out.
    A required check not reported yet is listed as `pending`.
    """
    checks = [c for c in rollup if isinstance(c, dict)] if isinstance(rollup, list) else []
    out = []
    for check in checks:
        state = run_state(check)
        if state is None or (state == "failed" and is_noise(check, noise_seconds)):
            continue
        out.append(
            {
                "name": check_name(check) or "unnamed",
                "workflow": str(check.get("workflowName") or "") or None,
                "state": state,
                "started": parse_ts(check.get("startedAt")),
                "completed": parse_ts(check.get("completedAt")),
                "url": str(check.get("detailsUrl") or check.get("targetUrl") or "") or None,
            }
        )
    reported = {check_name(c) for c in checks}
    out.extend(
        {
            "name": name,
            "workflow": None,
            "state": "pending",
            "started": None,
            "completed": None,
            "url": None,
        }
        for name in required
        if name not in reported
    )
    return tuple(out)


def summarise_checks(
    rollup: object, noise_seconds: float, required: tuple[str, ...] = ()
) -> tuple[str, str | None, tuple[str, ...]]:
    """Reduces a check rollup to a word, a note on dropped noise, and the failed check names.

    With `required`, only those checks count, and one not reported yet is running.
    The word is `none`, never `passed`, when no check counted.
    """
    checks = [c for c in rollup if isinstance(c, dict)] if isinstance(rollup, list) else []
    if required:
        checks = [c for c in checks if check_name(c) in required]
    running = len(set(required) - {check_name(c) for c in checks})
    failed: list[str] = []
    passed = 0
    dropped = 0
    for check in checks:
        state = check_state(check)
        if state == "running":
            running += 1
            continue
        if state == "failed":
            if is_noise(check, noise_seconds):
                dropped += 1
                continue
            failed.append(check_name(check) or "unnamed")
            continue
        if state == "passed":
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


def without_self_review(
    rollup: object, self_review: SelfReviewConfig | None
) -> tuple[object, bool]:
    """Returns the rollup without the self-review check, and whether that check has not passed.

    A failed self-review check stays in the rollup, so the failure still shows.
    """
    if self_review is None or not isinstance(rollup, list):
        return rollup, False
    held = [
        c
        for c in rollup
        if isinstance(c, dict) and check_name(c) == self_review.check and check_state(c) != "failed"
    ]
    rest = [c for c in rollup if not any(c is h for h in held)]
    return rest, any(check_state(c) != "passed" for c in held)


def to_pull_request(raw: dict, cfg: GitHubConfig) -> PullRequest | None:
    number = raw.get("number")
    if not isinstance(number, int):
        return None
    created = parse_ts(raw.get("createdAt"))
    updated = parse_ts(raw.get("updatedAt"))
    author = raw.get("author")
    labels = raw.get("labels")
    rollup, unreviewed = without_self_review(
        latest_checks(raw.get("statusCheckRollup")), cfg.self_review
    )
    checks, checks_detail, failing = summarise_checks(
        rollup, cfg.check_noise_seconds, cfg.required_checks
    )
    names = tuple(
        str(item.get("name"))
        for item in (labels if isinstance(labels, list) else [])
        if isinstance(item, dict) and item.get("name")
    )
    review = str(raw.get("reviewDecision") or "") or None
    draft = bool(raw.get("isDraft"))
    # Only a pull request with nothing else left to do waits on its author's self-review.
    # An empty rest leaves nothing to pass, and the held-out check is never reported as absent.
    if (
        unreviewed
        and checks in ("passed", "none")
        and not draft
        and review != "CHANGES_REQUESTED"
        and cfg.self_review is not None
        and cfg.self_review.waiting_label in names
    ):
        checks = "self_review"
    elif unreviewed and checks == "none":
        checks = "running"
    return PullRequest(
        number=number,
        title=str(raw.get("title") or ""),
        branch=str(raw.get("headRefName") or ""),
        base=str(raw.get("baseRefName") or "") or None,
        url=str(raw.get("url") or ""),
        draft=draft,
        author=str(author.get("login"))
        if isinstance(author, dict) and author.get("login")
        else None,
        created_at=raw.get("createdAt") if isinstance(raw.get("createdAt"), str) else None,
        updated_at=raw.get("updatedAt") if isinstance(raw.get("updatedAt"), str) else None,
        created_ts=created,
        updated_ts=updated,
        additions=int(raw.get("additions") or 0),
        deletions=int(raw.get("deletions") or 0),
        labels=names,
        mergeable=str(raw.get("mergeable") or "UNKNOWN").upper(),
        merge_state=str(raw.get("mergeStateStatus") or "") or None,
        state=str(raw.get("state") or "OPEN").upper(),
        head_sha=str(raw.get("headRefOid") or "") or None,
        checks=checks,
        checks_detail=checks_detail,
        checks_failing=failing,
        check_list=list_checks(rollup, cfg.check_noise_seconds, cfg.required_checks),
        review=review,
        fork=bool(raw.get("isCrossRepository")),
    )
