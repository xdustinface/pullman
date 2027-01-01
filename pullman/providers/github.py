"""Open pull requests, read through `gh`.

`mergeable` UNKNOWN means GitHub has not computed it yet, so it renders as "computing".
A check failing in under `check_noise_seconds` is a workflow that could not start
(such as one out of Actions minutes) and is dropped as noise, not read as a result.
"""

from __future__ import annotations

import collections
import datetime as dt
import hashlib
import json
import math
import re
import threading
from collections.abc import Callable
from concurrent.futures import ThreadPoolExecutor
from typing import NamedTuple

from .. import ghbody
from ..config import GitHubConfig, StepConfig
from ..model import PullRequest
from . import CommandFailed, read_slot, run, run_bytes
from .blobs import BlobCache, Recent, SharedReads

FIELDS = (
    "number,title,url,headRefName,headRefOid,baseRefName,baseRefOid,isDraft,author,createdAt,updatedAt,"
    "mergeable,mergeStateStatus,labels,additions,deletions,statusCheckRollup,state,"
    "reviewDecision,isCrossRepository"
)
# Retained cards supply the PR view and failed logs on related tasks.
MERGED_FIELDS = (
    "number,title,url,headRefName,headRefOid,baseRefName,baseRefOid,author,createdAt,updatedAt,state,"
    "isCrossRepository,labels,statusCheckRollup,additions,deletions"
)
SEARCH_FIELDS = "number,title,state,isPullRequest,author,labels,updatedAt,commentsCount,url"
SEARCH_LIMIT = 12
# Searched separately, because with `--include-prs` pull requests win every
# recency ranking: each push bumps them.
SEARCH_KINDS = ("issues", "prs")
# Shorter queries match most of the repository and are not sent.
SEARCH_QUERY_MIN = 3
SEARCH_QUERY_MAX = 120
SEARCH_TTL_SECONDS = 120
# The search cache is emptied at this size, since every query and page is a new key.
SEARCHES_HELD_MAX = 200
# The Pull requests tab's page, and the most results GitHub's search answers for a query.
PULL_LIST_PAGE = 25
SEARCH_CAP = 1000
# The repository roles with write access, as GraphQL's `viewerPermission` names them.
WRITE_ROLES = ("ADMIN", "MAINTAIN", "WRITE")
# The open list's REST page, GitHub's largest.
PROBE_PAGE = 100
# Open pull requests whose check runs are probed each time, newest first.
PROBE_CHECKS_MAX = 8
# A mismatch that outlasts this many probes is left to `cache_seconds`. GitHub search,
# which `gh pr list --author` reads, can take a while to list a new pull request.
PROBE_RETRIES = 24
HEADER_END = re.compile(r"\r?\n\r?\n")
# The search qualifiers for each value of the Pull requests tab's filters.
PULL_FILTERS = {
    "state": {"open": "is:open", "merged": "is:merged", "closed": "is:closed is:unmerged"},
    "review": {
        "asks_you": "review-requested:@me",
        "approved": "review:approved",
        "changes": "review:changes_requested",
        "required": "review:required",
    },
    "checks": {"passed": "status:success", "failed": "status:failure", "running": "status:pending"},
    "draft": {"hide": "draft:false", "only": "draft:true"},
    "sort": {
        "updated": "sort:updated-desc",
        "newest": "sort:created-desc",
        "oldest": "sort:created-asc",
        "comments": "sort:comments-desc",
    },
}
# The most people, and the most labels, the sidebar lists.
PULL_NAMES_MAX = 12
# What a filter asked for with no value searches for. Any other means any.
PULL_FILTER_DEFAULTS = {"state": "open", "sort": "updated"}
# An author filter: `@me`, a login or an app, with a leading `-` for everyone but them. The
# underscore is in the logins of managed accounts.
AUTHOR = re.compile(r"-?(?:@me|app/[A-Za-z0-9-]+|[A-Za-z0-9](?:[A-Za-z0-9_-]{0,38})(?:\[bot\])?)")
# A qualifier in search text that would add another repository's pull requests to the results.
OTHER_REPOS = re.compile(r"(?:^|[\s(])(?:repo|org|user):", re.IGNORECASE)
# A qualifier in search text, such as `is:merged`, `label:"needs work"` or `NOT is:draft`.
QUALIFIER = re.compile(r'(?:^|(?<=[\s(]))(?:NOT\s+)?-?[\w-]+:(?:"[^"]*"|[^\s"])+')
# A qualifier that says where to look, such as `in:body`.
IN_QUALIFIER = re.compile(r"(?:^|[\s(])in:\S", re.IGNORECASE)
# A pull request number or a commit SHA. GitHub finds neither with `in:title`. A SHA needs a
# digit here, so that a word such as `defaced` stays a word.
PULL_ID = re.compile(r"#?\d+|(?=[a-f]*\d)[0-9a-f]{7,40}", re.IGNORECASE)
# What is not a word to look for: an excluded term, operators (only in capitals), grouping, quotes.
SEARCH_SYNTAX = re.compile(
    r'(?:(?<![^\s(])-|\bNOT\b\s*)(?:"[^"]*"|[^\s()"]*)|[(),"]|\b(?:AND|OR)\b'
)
# The files of one pull request with the viewer's Viewed state. The patches come
# from REST, since GraphQL has none.
FILES_QUERY = """
query($owner: String!, $name: String!, $number: Int!, $after: String,
      $revisionOnly: Boolean!) {
  repository(owner: $owner, name: $name) {
    pullRequest(number: $number) {
      id
      headRefOid
      baseRefOid
      updatedAt
      files(first: 100, after: $after) @skip(if: $revisionOnly) {
        pageInfo { hasNextPage endCursor }
        nodes { path viewerViewedState }
      }
    }
  }
}
"""
VIEWED_MUTATION = """
mutation($id: ID!, $path: String!) {
  %s(input: {pullRequestId: $id, path: $path}) { clientMutationId }
}
"""
VIEWED_MUTATIONS = {
    True: VIEWED_MUTATION % "markFileAsViewed",
    False: VIEWED_MUTATION % "unmarkFileAsViewed",
}
# A pull request or issue as `/api/refs` names it: owner, repo and number.
REF = re.compile(r"([A-Za-z0-9][A-Za-z0-9_-]{0,38})/([A-Za-z0-9._-]{1,100})#([1-9][0-9]{0,8})")
# The most references one read asks for. A query of 200 still costs one rate limit point.
REFS_MAX = 50
REFS_TTL_SECONDS = 30
# The cache is emptied at this size, since any text on the page can name new references.
REFS_HELD_MAX = 2000
REF_FIELDS = """{ issueOrPullRequest(number: %s) {
    __typename
    ... on PullRequest { state isDraft }
    ... on Issue { state stateReason(enableDuplicate: true) }
  } }"""
# How many pull requests one query reads for `pulls`.
PULLS_BATCH = 100
PULL_FIELDS = """{ issueOrPullRequest(number: %s) {
    __typename
    ... on PullRequest { number title state isDraft createdAt headRefName }
  } }"""
# What says whether the work behind a pull request or issue is finished, for `outcomes`.
OUTCOME_FIELDS = """{ issueOrPullRequest(number: %s) {
    __typename
    ... on PullRequest { number title state isDraft createdAt mergedAt body }
    ... on Issue { number title state stateReason(enableDuplicate: true) createdAt }
  } }"""
# What the popup on a mention shows, with the checks of the newest commit.
REF_CARD_FIELDS = """{ issueOrPullRequest(number: %s) {
    __typename
    ... on PullRequest {
      state isDraft title bodyHTML createdAt closedAt mergedAt additions deletions
      headRefName baseRefName isCrossRepository headRepositoryOwner { login }
      author { __typename login avatarUrl(size: 72) }
      repository { nameWithOwner }
      labels(first: 4) { nodes { name } }
      commits(last: 1) { nodes { commit { statusCheckRollup { contexts(first: 100) { nodes {
        __typename
        ... on CheckRun {
          name status conclusion startedAt completedAt detailsUrl
          checkSuite { workflowRun { workflow { name } } }
        }
        ... on StatusContext { context state targetUrl startedAt: createdAt }
      } } } } } }
    }
    ... on Issue {
      state stateReason(enableDuplicate: true) title bodyHTML createdAt closedAt
      author { __typename login avatarUrl(size: 72) }
      repository { nameWithOwner }
      labels(first: 4) { nodes { name } }
      comments { totalCount }
    }
  } }"""
# What can be typed after an `@`. The underscore is in the logins of managed accounts.
MENTION_TYPED = re.compile(r"[A-Za-z0-9_-]{0,39}")
# Everyone for an empty `typed`, ordered by account id, so the page ranks them itself.
MENTIONABLE_QUERY = """
query($owner: String!, $name: String!, $typed: String!) {
  repository(owner: $owner, name: $name) {
    mentionableUsers(first: 100, query: $typed) {
      pageInfo { hasNextPage }
      nodes { login name avatarUrl(size: 72) }
    }
  }
}
"""
# GitHub lists at most 3000 files of a pull request, 100 to a page.
FILES_PAGES = 30
# The most bytes one read of the files or their raw diff may answer with.
FILES_READ_MAX = 64 * 1024 * 1024
# How many of those reads run at once, how many requests may wait, and what is held after.
FILES_READERS = 4
FILES_REQUESTS = 16
FILES_HELD_CHARS = 128_000_000
# How often the files are read when the pull request changes meanwhile.
FILES_TRIES = 3
# The file versions held for one pull request, a few pushes of the longest list, and in all.
PULL_VERSIONS_MAX = 24_000
VERSIONS_HELD_MAX = 200_000
# A longer patch stays on GitHub, so one generated file cannot stall the page.
PATCH_MAX_CHARS = 1_000_000
# Files shown as they look, though GitHub can have a text diff for them.
DRAWN_TEXT = (".svg", ".pdf")
# How many file versions one query asks for.
VERSIONS_PAGE = 100
# What the repository holds for a file in Git LFS starts with this and is never longer.
LFS_POINTER = "version https://git-lfs.github.com/spec/"
LFS_POINTER_MAX_BYTES = 1024
# The largest file shown, which the page's `PREVIEW_MAX_BYTES` repeats, and how much is held.
BLOB_MAX_BYTES = 40_000_000
BLOBS_HELD_BYTES = 120_000_000
BLOB_TIMEOUT_SECONDS = 90
REPLY_MUTATION = """
mutation($id: ID!, $body: String!) {
  addPullRequestReviewThreadReply(input: {pullRequestReviewThreadId: $id, body: $body}) {
    comment { id }
  }
}
"""
RESOLVE_MUTATION = """
mutation($id: ID!) {
  %s(input: {threadId: $id}) { thread { id } }
}
"""
RESOLVE_MUTATIONS = {
    True: RESOLVE_MUTATION % "resolveReviewThread",
    False: RESOLVE_MUTATION % "unresolveReviewThread",
}
# The events a review is submitted with, as GitHub names them.
REVIEW_EVENTS = ("COMMENT", "APPROVE", "REQUEST_CHANGES")
# A conversation is read again after this long even when GitHub reports no change, since some
# changes do not show there.
CONVERSATION_TTL_SECONDS = 60
# How often GitHub is asked whether a conversation that is still held changed.
CONVERSATION_CHECK_SECONDS = 4
# Short, since the page waits for a conversation's checks and its full read together.
CONVERSATION_CHECK_TIMEOUT_SECONDS = 3
# How far this machine's clock may be from GitHub's.
CLOCK_SLACK_SECONDS = 5
# GitHub's largest page of comments.
COMMENTS_PAGE = 100
# The diff lines shown above a review thread, ending at its line.
EXCERPT_LINES = 4
# Twice the page's largest avatar, for sharp screens.
_AVATAR = "avatarUrl(size: 72)"
_ACTOR = f"{{ __typename login {_AVATAR} }}"
_REVIEWER = (
    f"{{ __typename ... on User {{ login {_AVATAR} }} ... on Bot {{ login {_AVATAR} }} "
    f"... on Mannequin {{ login {_AVATAR} }} ... on Team {{ name {_AVATAR} }} }}"
)
# What a row of the Pull requests tab shows that GitHub's search does not answer.
PULL_FACT_FIELDS = (
    "{ issueOrPullRequest(number: %s) { __typename ... on PullRequest { "
    "reviewDecision additions deletions mergeable headRefName baseRefName "
    f"author {_ACTOR} "
    f"latestOpinionatedReviews(first: 10) {{ nodes {{ author {_ACTOR} state }} }} "
    f"reviewRequests(first: 10) {{ nodes {{ requestedReviewer {_REVIEWER} }} }} "
    "commits(last: 1) { nodes { commit { statusCheckRollup { state contexts { "
    "checkRunCountsByState { state count } statusContextCountsByState { state count } "
    "} } } } } } } }"
)
# The latest pull requests in one state, for the people and labels the sidebar lists.
PULL_SAMPLE_QUERY = f"""
query($owner: String!, $name: String!, $states: [PullRequestState!]) {{
  viewer {{ __typename login {_AVATAR} }}
  repository(owner: $owner, name: $name) {{
    pullRequests(states: $states, first: 100, orderBy: {{field: UPDATED_AT, direction: DESC}}) {{
      nodes {{ author {_ACTOR} labels(first: 20) {{ nodes {{ name color }} }} }}
    }}
  }}
}}
"""
# Who reacted is left out. Naming them for every comment raises a query's rate limit cost from
# 1 to about 100. `name_reactors` asks for them.
_REACTIONS = "reactionGroups { content viewerHasReacted reactors { totalCount } }"
# The same with the first people of each reaction, for a query that reads few texts.
_NAMED_REACTIONS = """reactionGroups {
  content viewerHasReacted reactors(first: 10) { totalCount nodes { ... on Actor { login } } }
}"""
# How many nodes GitHub reads by id in one query.
NODES_PAGE = 100
REACTORS_QUERY = f"""
query($ids: [ID!]!) {{
  nodes(ids: $ids) {{ id ... on Reactable {{ {_NAMED_REACTIONS} }} }}
}}
"""
# What `written` reads of a description, comment or review.
_WRITTEN = f"id url body bodyHTML viewerCanUpdate viewerCanReact {_REACTIONS}"
# The kinds of text that can be hidden, and what `written` reads of them.
COMMENT_KINDS = ("IssueComment", "PullRequestReview", "PullRequestReviewComment")
_COMMENT = (
    f"{_WRITTEN} isMinimized minimizedReason viewerCanDelete viewerCanMinimize viewerCanUnminimize"
)


def _pull_query(fields: str) -> str:
    return f"""
query($owner: String!, $name: String!, $number: Int!) {{
  repository(owner: $owner, name: $name) {{
    pullRequest(number: $number) {{ {fields} }}
  }}
}}
"""


_OPENING = f"""
      {_WRITTEN}
      author {_ACTOR}
      createdAt
      reviewRequests(first: 20) {{ nodes {{ requestedReviewer {_REVIEWER} }} }}
      reviews(last: 100) {{ nodes {{ author {_ACTOR} state }} }}
      latestOpinionatedReviews(first: 100) {{ nodes {{ author {_ACTOR} state }} }}
      closingIssuesReferences(first: 100) {{ nodes {{ number url title }} }}
"""
# A pull request's description, reviewers and linked issues. GitHub answers them long before
# the rest.
OPENING_QUERY = _pull_query(_OPENING)
# The Conversation tab's whole content takes two queries, since GitHub cuts one off after about
# 10 seconds. Each reads its newest end, so a long pull request drops its oldest items.
THREADS_QUERY = _pull_query(f"""
      reviewThreads(last: 100) {{
        nodes {{
          id isResolved isOutdated path line originalLine diffSide
          comments(first: 100) {{
            nodes {{
              {_COMMENT}
              author {_ACTOR} createdAt state diffHunk pullRequestReview {{ id }}
            }}
          }}
        }}
      }}
""")
TIMELINE_QUERY = _pull_query(f"""{_OPENING}
      timelineItems(last: 200, itemTypes: [PULL_REQUEST_COMMIT, ISSUE_COMMENT,
          PULL_REQUEST_REVIEW, REVIEW_REQUESTED_EVENT, HEAD_REF_FORCE_PUSHED_EVENT,
          MERGED_EVENT, CLOSED_EVENT, REOPENED_EVENT, READY_FOR_REVIEW_EVENT,
          CONVERT_TO_DRAFT_EVENT, REVIEW_DISMISSED_EVENT]) {{
        nodes {{
          __typename
          ... on PullRequestCommit {{
            commit {{
              id oid messageHeadline committedDate
              author {{ name {_AVATAR} user {{ login {_AVATAR} }} }}
            }}
          }}
          ... on IssueComment {{ {_COMMENT} author {_ACTOR} createdAt }}
          ... on PullRequestReview {{ {_COMMENT} author {_ACTOR} state submittedAt }}
          ... on ReviewRequestedEvent {{
            actor {_ACTOR} createdAt requestedReviewer {_REVIEWER}
          }}
          ... on HeadRefForcePushedEvent {{
            actor {_ACTOR} createdAt beforeCommit {{ oid }} afterCommit {{ oid }}
          }}
          ... on MergedEvent {{ actor {_ACTOR} createdAt commit {{ oid }} }}
          ... on ClosedEvent {{ actor {_ACTOR} createdAt }}
          ... on ReopenedEvent {{ actor {_ACTOR} createdAt }}
          ... on ReadyForReviewEvent {{ actor {_ACTOR} createdAt }}
          ... on ConvertToDraftEvent {{ actor {_ACTOR} createdAt }}
          ... on ReviewDismissedEvent {{ previousReviewState review {{ id }} }}
        }}
      }}
""")
# How the checks of commits stand. GitHub needs up to 10 seconds to work that out for 200 of
# them, so the timeline is read without it.
COMMIT_CHECKS_QUERY = """
query($ids: [ID!]!) {
  nodes(ids: $ids) { ... on Commit { oid statusCheckRollup { state } } }
}
"""
# How many commits one of those queries asks for, and how many run at once. Smaller queries
# side by side answer sooner than one large one.
COMMIT_CHECKS_BATCH = 50
COMMIT_CHECKS_READERS = 4
# How `gh` reports a query GitHub cut off.
CUT_OFF = re.compile(r"HTTP 50[234]|may be the result of a timeout")
# One description, comment or review by node id, with the pull request it belongs to.
WRITTEN_QUERY = f"""
query($id: ID!) {{
  node(id: $id) {{
    __typename
    ... on PullRequest {{ {_WRITTEN} number repository {{ nameWithOwner }} }}
    ... on Issue {{ {_WRITTEN} number repository {{ nameWithOwner }} }}
    ... on IssueComment {{ {_COMMENT} issue {{ number }} repository {{ nameWithOwner }} }}
    ... on PullRequestReview {{
      {_COMMENT} pullRequest {{ number }} repository {{ nameWithOwner }}
    }}
    ... on PullRequestReviewComment {{
      {_COMMENT} pullRequest {{ number }} repository {{ nameWithOwner }}
    }}
  }}
}}
"""
# The mutation that rewrites each kind of node, its id field and the node it answers with.
_REWRITES = {
    "PullRequest": ("updatePullRequest", "pullRequestId", "pullRequest"),
    "Issue": ("updateIssue", "id", "issue"),
    "IssueComment": ("updateIssueComment", "id", "issueComment"),
    "PullRequestReview": ("updatePullRequestReview", "pullRequestReviewId", "pullRequestReview"),
    "PullRequestReviewComment": (
        "updatePullRequestReviewComment",
        "pullRequestReviewCommentId",
        "pullRequestReviewComment",
    ),
}
REWRITE_MUTATIONS = {
    kind: f"""
mutation($id: ID!, $body: String!) {{
  done: {name}(input: {{{field}: $id, body: $body}}) {{
    node: {node} {{ {_COMMENT if kind in COMMENT_KINDS else _WRITTEN} }}
  }}
}}
"""
    for kind, (name, field, node) in _REWRITES.items()
}
# The mutation that deletes each kind of text GitHub lets go. A review goes only while pending.
DELETE_MUTATIONS = {
    kind: f"mutation($id: ID!) {{ {name}(input: {{{field}: $id}}) {{ clientMutationId }} }}"
    for kind, name, field in (
        ("IssueComment", "deleteIssueComment", "id"),
        ("PullRequestReview", "deletePullRequestReview", "pullRequestReviewId"),
        ("PullRequestReviewComment", "deletePullRequestReviewComment", "id"),
    )
}
# Why a comment is hidden, as GitHub's `ReportedContentClassifiers` names it.
HIDE_REASONS = ("SPAM", "ABUSE", "OFF_TOPIC", "OUTDATED", "DUPLICATE", "RESOLVED", "LOW_QUALITY")
HIDE_MUTATION = """
mutation($id: ID!, $reason: ReportedContentClassifiers!) {
  minimizeComment(input: {subjectId: $id, classifier: $reason}) { clientMutationId }
}
"""
UNHIDE_MUTATION = """
mutation($id: ID!) { unminimizeComment(input: {subjectId: $id}) { clientMutationId } }
"""
# Each reaction, as GitHub's `ReactionContent` names it.
REACTIONS = ("THUMBS_UP", "THUMBS_DOWN", "LAUGH", "HOORAY", "CONFUSED", "HEART", "ROCKET", "EYES")
REACT_MUTATIONS = {
    act: f"""
mutation($id: ID!, $content: ReactionContent!) {{
  done: {name}(input: {{subjectId: $id, content: $content}}) {{ {_NAMED_REACTIONS} }}
}}
"""
    for act, name in (("react", "addReaction"), ("unreact", "removeReaction"))
}
# The timeline kind of each event that carries only who and when.
PLAIN_EVENTS = {
    "ClosedEvent": "closed",
    "ReopenedEvent": "reopened",
    "ReadyForReviewEvent": "ready",
    "ConvertToDraftEvent": "draft",
}
# A commit's check rollup in the page's check words.
ROLLUP_STATES = {
    "SUCCESS": "passed",
    "FAILURE": "failed",
    "ERROR": "failed",
    "PENDING": "running",
    "EXPECTED": "pending",
}
# The review states that say where a reviewer stands. A later comment keeps it.
STANDING = ("APPROVED", "CHANGES_REQUESTED", "DISMISSED")
HUNK_HEAD = re.compile(r"^@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@")


def balance_search(issues: list[dict], pulls: list[dict]) -> list[dict]:
    """Merges issues and pulls into one list of SEARCH_LIMIT, newest first.

    Each kind gets half, and any half one leaves unused goes to the other.
    """
    half = SEARCH_LIMIT // 2
    take_issues = min(len(issues), max(half, SEARCH_LIMIT - len(pulls)))
    take_pulls = min(len(pulls), SEARCH_LIMIT - take_issues)
    merged = issues[:take_issues] + pulls[:take_pulls]
    return sorted(merged, key=lambda row: row.get("updated") or "", reverse=True)


class ConversationWatch:
    """Says whether the conversations read from `repo` still stand, without rate limit.

    GitHub's "not modified" answer is free, so a conversation is read in full only once it
    changed. A resolved thread and a reaction to a review do not show here. The full read every
    CONVERSATION_TTL_SECONDS brings those.
    """

    def __init__(self, repo: str, pulls: bool = False) -> None:
        self.repo = repo
        # Whether the conversations are pull requests', which have comments on lines too.
        self.pulls = pulls
        # Each conversation's REST paths with their last ETag and body.
        self._etags: dict[str, dict[str, tuple[str, object]]] = {}
        self._asked: dict[str, float] = {}

    def stands(self, number: str, read_at: float, now: float) -> bool:
        """Whether what was read of `number` at `read_at` is still good to show at `now`.

        It is while GitHub cannot be asked, until it is CONVERSATION_TTL_SECONDS old.
        """
        if now - read_at >= CONVERSATION_TTL_SECONDS:
            return False
        if now - max(read_at, self._asked.get(number, 0.0)) < CONVERSATION_CHECK_SECONDS:
            return True
        self._asked[number] = now
        try:
            return not self._changed(number, read_at)
        except (RuntimeError, OSError, AttributeError, TypeError):
            return True

    def _changed(self, number: str, read_at: float) -> bool:
        """Whether `number` changed since the last call, or since `read_at` on the first one."""
        # Kept only once every path answered, so a failure does not lose a change.
        etags = dict(self._etags.get(number, {}))
        first = not etags
        changed, issue = conditional(
            etags, f"repos/{self.repo}/issues/{number}", CONVERSATION_CHECK_TIMEOUT_SECONDS
        )
        if first:
            updated = parse_ts(issue.get("updated_at")) or 0.0
            changed = updated > read_at - CLOCK_SLACK_SECONDS
        # The oldest come first, so the newest are on the last page.
        page = max(1, math.ceil((issue.get("comments") or 0) / COMMENTS_PAGE))
        paths = [f"issues/{number}/comments?per_page={COMMENTS_PAGE}&page={page}"]
        if self.pulls:
            newest = f"sort=updated&direction=desc&per_page={COMMENTS_PAGE}"
            paths.append(f"pulls/{number}/comments?{newest}")
        for path in paths:
            moved, _ = conditional(
                etags, f"repos/{self.repo}/{path}", CONVERSATION_CHECK_TIMEOUT_SECONDS
            )
            changed = moved or changed
        self._etags[number] = etags
        return changed


class Revision(NamedTuple):
    """What a pull request's diff depends on.

    `updated` also tells a push or retarget that was undone before the next look.
    """

    id: str
    head: str
    base: str
    updated: str


class RevisionMoved(RuntimeError):
    """The pull request changed while it was read, so the read has to start again."""


def files_size(found: dict) -> int:
    """Returns about how many characters the files of one pull request hold."""
    return sum(len(f["path"]) + len(f["patch"] or "") for f in found["files"])


class GitHubPRProvider:
    """Lists open PRs for one repo."""

    kind = "github"
    name = "github"

    def __init__(self, cfg: GitHubConfig) -> None:
        self.cfg = cfg
        self._lookups: dict[str, dict] = {}
        # Each pull request's conversation as (head, read at, conversation).
        self._conversations: dict[str, tuple[str, float, dict]] = {}
        # The node id of each commit in a pull request's last timeline, by its hash.
        self._commit_ids: dict[str, dict[str, str]] = {}
        self._watch = ConversationWatch(cfg.repo, pulls=True)
        # When each pull request was last written to from the board, and one tick at a time.
        self._wrote: dict[str, float] = {}
        self._tick_lock = threading.Lock()
        # Each pull request's files at the head they were read at.
        self._files: Recent[dict] = Recent(FILES_HELD_CHARS, files_size)
        self._file_reads = SharedReads()
        self._file_slots = threading.BoundedSemaphore(FILES_READERS)
        self._file_requests = threading.BoundedSemaphore(FILES_REQUESTS)
        # The size of each file version a pull request listed, by path and blob id, or 0 where
        # it is unknown. Versions of an earlier head stay, since a page drawn before a push
        # still asks for them. Serving one keeps its pull request's entry from being dropped first.
        self._versions: Recent[dict[tuple[str, str], int]] = Recent(VERSIONS_HELD_MAX, len)
        self._listings = SharedReads()
        self._blobs = BlobCache(BLOBS_HELD_BYTES)
        self._searches: dict[str, tuple[float, list | dict]] = {}
        # Each reference's last status and when it was read, by its lower-case name.
        self._refs: dict[str, tuple[float, str | None]] = {}
        # The login `gh` posts as, so the board acts only on the viewer's own pull requests.
        self.viewer: str | None = None
        # Whether the viewer has write access to the repository.
        self.can_write = False
        # Each probed REST path's last ETag and body.
        self._etags: dict[str, tuple[str, object]] = {}
        # How many probes in a row each mismatch has forced a re-read for.
        self._retries: dict[str, int] = {}
        # Failed jobs run again from the board, until the open list no longer shows them.
        self._rerun_jobs: set[int] = set()

    def search(self, query: str) -> list[dict]:
        """Returns issues and pull requests in any state matching free text, newest first.

        Cached by query for SEARCH_TTL_SECONDS, since the page re-renders on every
        poll and keystroke. A failure caches nothing, so the next keystroke retries.
        """
        wanted = " ".join(query.split())[:SEARCH_QUERY_MAX]
        if len(wanted) < SEARCH_QUERY_MIN:
            return []
        held = self._held_search(wanted)
        if held is not None:
            return held
        with ThreadPoolExecutor(
            max_workers=len(SEARCH_KINDS), thread_name_prefix="board-search"
        ) as pool:
            issues, pulls = pool.map(lambda kind: self._search_kind(kind, wanted), SEARCH_KINDS)
        if issues is None and pulls is None:
            return []
        found = balance_search(issues or [], pulls or [])
        # Cached only when both kinds answered, or a failed kind would stay missing.
        if issues is not None and pulls is not None:
            self._hold_search(wanted, found)
        return found

    def _held_search(self, key: str) -> list | dict | None:
        """Returns a cached answer younger than SEARCH_TTL_SECONDS, or None."""
        hit = self._searches.get(key)
        now = dt.datetime.now(dt.UTC).timestamp()
        return hit[1] if hit is not None and now - hit[0] < SEARCH_TTL_SECONDS else None

    def _hold_search(self, key: str, found: list | dict) -> None:
        """Caches one search's answer, emptying the cache first once it is full."""
        if len(self._searches) >= SEARCHES_HELD_MAX:
            self._searches = {}
        self._searches[key] = (dt.datetime.now(dt.UTC).timestamp(), found)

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
        }

    def refs(self, wanted: list[str]) -> dict[str, str | None]:
        """Returns the status of each pull request or issue, by the name it was asked for.

        `wanted` holds names that match `REF`. A status is a key of the page's `REF_STATES`,
        or None for one that is missing or private. A name GitHub did not answer is left out.
        """
        now = dt.datetime.now(dt.UTC).timestamp()
        if len(self._refs) > REFS_HELD_MAX:
            self._refs = {}
        held = self._refs
        # A merge is final. Anything else can still change.
        fresh = {
            key
            for key, (at, state) in list(held.items())
            if state == "merged" or now - at < REFS_TTL_SECONDS
        }
        ask = sorted({ref.lower() for ref in wanted} - fresh)
        if ask:
            for key, node in self._read_refs(ask, REF_FIELDS).items():
                held[key] = (now, ref_state(node) if node else None)
                fresh.add(key)
        return {ref: held[ref.lower()][1] for ref in wanted if ref.lower() in fresh}

    def pulls(self, numbers: list[str]) -> dict[str, dict]:
        """Returns the board repo's pull requests by number, in any state, keyed as `read` does.

        An empty entry stands for one that is missing, or an issue. One GitHub did not answer
        is left out.
        """
        out = {}
        for at in range(0, len(numbers), PULLS_BATCH):
            keys = [f"{self.cfg.repo}#{n}" for n in numbers[at : at + PULLS_BATCH]]
            for key, node in self._read_refs(keys, PULL_FIELDS).items():
                known = node is not None and node.get("__typename") == "PullRequest"
                out[key.rpartition("#")[2]] = (
                    {
                        "number": node["number"],
                        "title": node.get("title") or "",
                        "state": node.get("state"),
                        "draft": bool(node.get("isDraft")),
                        "created_ts": parse_ts(node.get("createdAt")),
                        "branch": node.get("headRefName") or "",
                    }
                    if known
                    else {}
                )
        return out

    def outcomes(self, numbers: list[str]) -> dict[str, dict]:
        """Returns how each of the board repo's pull requests and issues stands, by number.

        `state` is a key of the page's `REF_STATES`, and `body` is a pull request's own text. An
        empty entry stands for one that is missing. One GitHub did not answer is left out.
        """
        out = {}
        for at in range(0, len(numbers), PULLS_BATCH):
            keys = [f"{self.cfg.repo}#{n}" for n in numbers[at : at + PULLS_BATCH]]
            for key, node in self._read_refs(keys, OUTCOME_FIELDS).items():
                stands = {}
                if node is not None:
                    stands = {
                        "state": ref_state(node),
                        "title": node.get("title") or "",
                        "created_ts": parse_ts(node.get("createdAt")),
                        "merged_ts": parse_ts(node.get("mergedAt")),
                        "body": node.get("body") or "",
                    }
                out[key.rpartition("#")[2]] = stands
        return out

    def ref_card(self, ref: str) -> dict[str, dict | None]:
        """Returns what the popup on a mention shows, by the name it was asked for.

        None stands for a reference that is missing or private. The answer is empty when
        GitHub gave none. Nothing is cached, since the page keeps what it read.
        """
        return {
            key: self._card(node, key) if node else None
            for key, node in self._read_refs([ref], REF_CARD_FIELDS).items()
        }

    def _card(self, node: dict, ref: str) -> dict:
        """Returns a pull request or issue as the popup on a mention draws it."""
        event = next((e for e in ("merged", "closed") if node.get(f"{e}At")), "created")
        card = {
            "state": ref_state(node),
            # As GitHub writes it. The mention may differ in case, or name an issue moved since.
            "repo": str((node.get("repository") or {}).get("nameWithOwner") or ref.split("#")[0]),
            "title": str(node.get("title") or ""),
            "opening": ghbody.opening(str(node.get("bodyHTML") or "")),
            "event": "opened" if event == "created" else event,
            "at": parse_ts(node.get(f"{event}At")),
            **_who(node.get("author")),
            "avatars": avatars(node.get("author") or {}),
            "labels": [
                lb["name"] for lb in (node.get("labels") or {}).get("nodes") or [] if lb["name"]
            ],
        }
        if node.get("__typename") != "PullRequest":
            return {**card, "comments": (node.get("comments") or {}).get("totalCount") or 0}
        own = ref.split("#")[0].lower() == self.cfg.repo.lower()
        checks = list_checks(
            latest_checks(card_rollup(node)),
            self.cfg.check_noise_seconds,
            self.cfg.required_checks if own else (),
        )
        head = str(node.get("headRefName") or "")
        if head and node.get("isCrossRepository"):
            # GitHub names no owner once the fork is deleted.
            owner = (node.get("headRepositoryOwner") or {}).get("login") or "unknown fork"
            head = f"{owner}:{head}"
        return {
            **card,
            "head": head,
            "base": str(node.get("baseRefName") or ""),
            "additions": int(node.get("additions") or 0),
            "deletions": int(node.get("deletions") or 0),
            "check_list": list(checks),
        }

    def mentionable(self, typed: str) -> dict | None:
        """Returns the people a comment can mention whose login or name holds `typed`.

        `more` says that GitHub has others, past the 100 it lists at once. The answer is
        None on failure. Nothing is cached, since the page keeps what it read.
        """
        owner, _, name = self.cfg.repo.partition("/")
        try:
            data = _graphql(MENTIONABLE_QUERY, owner=owner, name=name, typed=typed)
            found = data["repository"]["mentionableUsers"]
            return {
                "people": [
                    {
                        "login": str(node["login"]),
                        "name": str(node.get("name") or ""),
                        "avatar": ghbody.image_url(node.get("avatarUrl")) or "",
                    }
                    for node in _nodes(found)
                ],
                "more": bool(found["pageInfo"]["hasNextPage"]),
            }
        except (RuntimeError, ValueError, OSError, KeyError, TypeError):
            return None

    @staticmethod
    def _read_refs(keys: list[str], fields: str) -> dict[str, dict | None]:
        """Returns each reference's `fields`, None for one that is missing or private.

        One that GitHub did not answer is left out.
        """
        names, parts, values = [], [], []
        for i, key in enumerate(keys):
            owner, repo, number = REF.fullmatch(key).groups()
            names += [f"$o{i}: String!", f"$r{i}: String!"]
            parts.append(f"q{i}: repository(owner: $o{i}, name: $r{i}) " + fields % number)
            values += ["-f", f"o{i}={owner}", "-f", f"r{i}={repo}"]
        query = f"query({', '.join(names)}) {{ {' '.join(parts)} }}"
        try:
            # `gh` exits 1 when a single reference is missing, and still prints the others.
            raw = run(
                ["gh", "api", "graphql", "-f", f"query={query}", *values], timeout=30, check=False
            )
            answer = json.loads(raw)
            data = answer.get("data") or {}
            hidden = {
                error["path"][0]
                for error in answer.get("errors") or []
                if error.get("type") in ("NOT_FOUND", "FORBIDDEN") and error.get("path")
            }
        except (RuntimeError, ValueError, OSError, AttributeError, TypeError):
            return {}
        out: dict[str, dict | None] = {}
        for i, key in enumerate(keys):
            node = (data.get(f"q{i}") or {}).get("issueOrPullRequest")
            if node:
                out[key] = node
            elif f"q{i}" in hidden:
                out[key] = None
        return out

    def pull_list(self, filters: dict[str, str], page: int) -> dict | None:
        """Returns one numbered page of every author's pull requests matching `filters`.

        `filters` is what `pull_query` takes. The board's own `author` setting does not apply.
        Cached like a search, and None when GitHub did not answer, which caches nothing.
        """
        query = pull_query(self.cfg.repo, filters)
        key = f"pulls\0{query}\0{page}"
        held = self._held_search(key)
        if held is not None:
            return held
        argv = ["gh", "api", "-X", "GET", "search/issues", "-f", f"q={query}"]
        argv += ["-F", f"per_page={PULL_LIST_PAGE}", "-F", f"page={page}"]
        try:
            found = json.loads(run(argv, timeout=30))
            items = [i for i in found["items"] if isinstance(i, dict) and i.get("number")]
            total = int(found["total_count"])
        except (RuntimeError, ValueError, OSError, KeyError, TypeError):
            return None
        keys = [f"{self.cfg.repo}#{i['number']}" for i in items]
        facts = self._read_refs(keys, PULL_FACT_FIELDS) if keys else {}
        shown = min(total, SEARCH_CAP)
        listing = {
            "total": total,
            "page": page,
            "pages": max(1, -(-shown // PULL_LIST_PAGE)),
            "results": [
                self._pull_list_row(i, facts.get(k) or {}) for i, k in zip(items, keys, strict=True)
            ],
            "avatars": avatars(facts),
        }
        self._hold_search(key, listing)
        return listing

    def pull_counts(self, filters: dict[str, str]) -> dict | None:
        """Returns what the Pull requests tab's sidebar offers, with how many each would show.

        Each value is counted with the other filters left on, as picking it would do. The
        people and labels are the most frequent of the 100 latest in the wanted state, and
        the picked ones. Cached like a search, and None when GitHub did not answer.
        """
        key = f"counts\0{pull_query(self.cfg.repo, filters)}"
        held = self._held_search(key)
        if held is not None:
            return held
        state = filters.get("state") or PULL_FILTER_DEFAULTS["state"]
        try:
            sample = self._pull_sample(state)
            people, labels = dict(sample["people"]), dict(sample["labels"])
            author, label = filters.get("author") or "", filters.get("label") or ""
            if author and author.lstrip("-") != "@me":
                people.setdefault(author, author.endswith("[bot]"))
            if label:
                labels.setdefault(label, "")
            offered = [
                (n, v) for n in ("state", "review", "checks", "draft") for v in PULL_FILTERS[n]
            ]
            offered += [("author", v) for v in ("@me", "-@me", *people)]
            offered += [("label", v) for v in labels]
            searches = [pull_query(self.cfg.repo, {**filters, n: v}) for n, v in offered]
            parts = [
                f"q{i}: search(type: ISSUE, first: 0, query: {json.dumps(search)}) {{ issueCount }}"
                for i, search in enumerate(searches)
            ]
            found = _graphql(f"{{ {' '.join(parts)} }}")
            counts: dict[str, dict[str, int]] = {}
            for i, (name, value) in enumerate(offered):
                counts.setdefault(name, {})[value] = int(found[f"q{i}"]["issueCount"])
        except (RuntimeError, ValueError, OSError, KeyError, TypeError, AttributeError):
            return None
        out = {
            "counts": counts,
            "viewer": sample["viewer"],
            "people": [{"value": v, "bot": bot} for v, bot in people.items()],
            "labels": [{"name": n, "color": color} for n, color in labels.items()],
            "avatars": sample["avatars"],
        }
        self._hold_search(key, out)
        return out

    def _pull_sample(self, state: str) -> dict:
        """Returns who wrote the latest pull requests in `state` and their labels, or raises.

        `people` maps each author filter to whether it is a bot, and `labels` each name to its
        colour, the most frequent first. The viewer is left out of `people`.
        """
        key = f"sample\0{state}"
        held = self._held_search(key)
        if held is not None:
            return held
        owner, _, name = self.cfg.repo.partition("/")
        data = _graphql(PULL_SAMPLE_QUERY, owner=owner, name=name, states=[state.upper()])
        nodes = _nodes(data["repository"]["pullRequests"])
        viewer = str((data.get("viewer") or {}).get("login") or "")
        authors = [_who(n["author"]) for n in nodes if n.get("author")]
        people = collections.Counter(
            (f"{who['author']}[bot]" if who["bot"] else who["author"], who["bot"])
            for who in authors
            if who["author"] != viewer
        )
        labels = collections.Counter(
            (lb["name"], lb.get("color") or "")
            for n in nodes
            for lb in _nodes(n.get("labels"))
            # `pull_query` refuses a name with a quote.
            if '"' not in lb["name"]
        )
        out = {
            "viewer": viewer,
            "people": dict(who for who, _ in people.most_common(PULL_NAMES_MAX)),
            "labels": dict(label for label, _ in labels.most_common(PULL_NAMES_MAX)),
            "avatars": avatars(data),
        }
        self._hold_search(key, out)
        return out

    @classmethod
    def _pull_list_row(cls, item: dict, facts: dict) -> dict:
        """Returns a search row, plus what the Pull requests tab adds to it."""
        user = item.get("user") or {}
        merged = (item.get("pull_request") or {}).get("merged_at")
        commits = (facts.get("commits") or {}).get("nodes") or [{}]
        rollup = ((commits[-1] or {}).get("commit") or {}).get("statusCheckRollup") or {}
        row = cls._search_row(
            {
                **item,
                "isPullRequest": True,
                "state": "merged" if merged else item.get("state"),
                "author": {"login": user.get("login")},
                "updatedAt": item.get("updated_at"),
                "commentsCount": item.get("comments"),
                "url": item.get("html_url"),
            }
        )
        row["labels"] = [
            {"name": lb.get("name"), "color": lb.get("color") or ""}
            for lb in (item.get("labels") or [])
            if lb.get("name")
        ][:4]
        row["closed"] = merged or item.get("closed_at") or ""
        row["draft"] = bool(item.get("draft"))
        row["bot"] = user.get("type") == "Bot"
        # GraphQL names a bot without the suffix, and its avatar goes by that name.
        row["author"] = row["author"].removesuffix("[bot]") if row["bot"] else row["author"]
        row["review"] = facts.get("reviewDecision") or ""
        row["checks"] = str(rollup.get("state") or "").lower()
        row["check_counts"] = check_counts(rollup.get("contexts") or {})
        row["additions"] = facts.get("additions")
        row["deletions"] = facts.get("deletions")
        row["conflict"] = facts.get("mergeable") == "CONFLICTING"
        row["head"] = facts.get("headRefName") or ""
        row["base"] = facts.get("baseRefName") or ""
        row["reviewers"] = reviewers(facts, row["author"])
        return row

    def read(self) -> dict:
        if self.viewer is None:
            self.viewer = self._read_viewer()
        if not self.can_write:
            self.can_write = self._read_can_write()
        pulls = self._list("open", FIELDS)
        self._attach_approvals(pulls)
        return {"repo": self.cfg.repo, "pulls": pulls}

    def _attach_approvals(self, pulls: list[dict]) -> None:
        """Use the same review evidence for queue cards and individual review cards."""
        if pulls and self.cfg.required_approvers:
            try:
                approved = approvals(self.cfg.repo, [p["number"] for p in pulls])
            except (RuntimeError, ValueError, OSError, KeyError, TypeError, AttributeError) as exc:
                # A failed lookup gives no evidence either way. Keep the cards visible.
                reason = (
                    str(exc)[:200]
                    if isinstance(exc, (RuntimeError, OSError))
                    else "invalid response"
                )
                for pull in pulls:
                    pull["approvalsError"] = f"could not read GitHub approvals ({reason})"
                return
            for pull in pulls:
                pull["approvedHeads"] = approved[pull["number"]]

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

    def _read_can_write(self) -> bool:
        """Returns whether the viewer has write access, or False if `gh` did not say."""
        argv = ["gh", "repo", "view", self.cfg.repo, "--json", "viewerPermission"]
        try:
            role = run([*argv, "--jq", ".viewerPermission"], timeout=30).strip()
        except RuntimeError:
            return False
        return role in WRITE_ROLES

    def may_stage(self, author: str | None) -> bool:
        """Returns whether the viewer may change the draft state of a pull request by `author`.

        GitHub lets the author and anyone with write access do so.
        """
        return self.can_write or (self.viewer is not None and author == self.viewer)

    def forget_searches(self) -> None:
        """Drops the cached searches, after a write that changes what they would show."""
        self._searches = {}

    def probe(self, pulls: list[dict]) -> bool:
        """Whether GitHub holds news the open list `pulls` lacks, asked without rate limit.

        Each REST read sends its last ETag, and GitHub's "not modified" answer is free.
        A changed open list or check-run list is news. So is an open list or a check
        result that `pulls` contradicts, or a job run again that `pulls` still shows, for
        up to PROBE_RETRIES probes in a row.
        Raises RuntimeError when GitHub cannot be asked.
        """
        open_path = f"repos/{self.cfg.repo}/pulls?state=open&per_page={PROBE_PAGE}"
        watched = self._unsettled(pulls)
        keep = {open_path} | {self._checks_path(sha) for sha in watched}
        self._etags = {path: held for path, held in self._etags.items() if path in keep}
        # A failed probe keeps the old ETags, so the next probe sees the same change again.
        before = dict(self._etags)
        try:
            changed, rows = conditional(self._etags, open_path)
            mismatched = set()
            if isinstance(rows, list) and self._lists_differ(rows, pulls):
                mismatched.add("open")
            for sha, rollup in watched.items():
                moved, payload = conditional(self._etags, self._checks_path(sha))
                changed = changed or moved
                runs = payload.get("check_runs") if isinstance(payload, dict) else None
                if isinstance(runs, list) and checks_differ(runs, rollup):
                    mismatched.add(sha)
            mismatched |= {f"job {job}" for job in self._still_listed(pulls)}
        except BaseException:
            self._etags = before
            raise
        self._retries = {key: self._retries.get(key, 0) + 1 for key in mismatched}
        return changed or any(count <= PROBE_RETRIES for count in self._retries.values())

    def _still_listed(self, pulls: list[dict]) -> set[int]:
        """Returns the jobs run again that `pulls` still shows, and forgets the others.

        GitHub gives every job of a run a new id when any of them is run again.
        """
        waiting = set(self._rerun_jobs)
        if not waiting:
            return waiting
        listed = {
            ids[1]
            for pull in pulls
            for check in pull.get("statusCheckRollup") or []
            if (ids := actions_job(check))
        }
        self._rerun_jobs -= waiting - listed
        return waiting & listed

    def _checks_path(self, sha: str) -> str:
        return f"repos/{self.cfg.repo}/commits/{sha}/check-runs?per_page={PROBE_PAGE}"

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
        fields = FIELDS + ",mergeCommit"
        raw = run(
            ["gh", "pr", "view", number, "--repo", self.cfg.repo, "--json", fields],
            timeout=30,
        )
        try:
            payload = json.loads(raw)
        except ValueError as exc:
            raise RuntimeError(f"gh returned output that is not JSON: {exc}") from exc
        if not isinstance(payload, dict):
            raise RuntimeError(f"gh returned something other than pull request #{number}")
        if payload.get("state") == "OPEN":
            self._attach_approvals([payload])
        return payload

    def commits(self, number: str) -> list[str]:
        """Returns the ids of one pull request's own commits, or raises RuntimeError.

        GitHub names at most the first 250.
        """
        # `gh pr view` stops at 100.
        path = f"repos/{self.cfg.repo}/pulls/{number}/commits?per_page=100"
        return run(["gh", "api", "--paginate", "--jq", ".[].sha", path], timeout=30).split()

    def _pull(self, query: str, number: str) -> dict:
        """Returns the fields of one pull request that `query` reads.

        Asks again once when GitHub cut the query off. It keeps the comments it had rendered
        by then, so the second try is faster. A linked issue that cannot be read fails no
        more than itself.
        """
        owner, _, name = self.cfg.repo.partition("/")
        argv = ["gh", "api", "graphql", "-f", f"query={query}"]
        argv += ["-f", f"owner={owner}", "-f", f"name={name}", "-F", f"number={number}"]

        def ask() -> str:
            try:
                return run(argv, timeout=30)
            except CommandFailed as exc:
                if only_issues_failed(exc.stdout):
                    return exc.stdout
                raise

        try:
            raw = ask()
        except CommandFailed as exc:
            if not CUT_OFF.search(str(exc)):
                raise
            raw = ask()
        return json.loads(raw)["data"]["repository"]["pullRequest"]

    def opening(self, number: str, held: bool = False) -> dict | None:
        """Returns one pull request's description, reviewers and linked issues, or None on failure.

        Never cached. The page draws it while `conversation` is still reading. With `held`, the
        last whole conversation read is returned instead when there is one, however old.
        """
        if held and (hit := self._conversations.get(number)) is not None:
            return hit[2]
        try:
            return to_opening(self._pull(OPENING_QUERY, number), self._page(number))
        except (RuntimeError, ValueError, OSError, KeyError, TypeError, AttributeError):
            return None

    def conversation(self, number: str, head: str = "") -> dict | None:
        """Returns what `opening` reads and the timeline, or None on failure.

        Cached per pull request and `head`, for as long as `ConversationWatch` says it stands.
        A failure caches nothing, so the next read retries.
        """
        now = dt.datetime.now(dt.UTC).timestamp()
        hit = self._conversations.get(number)
        if hit is not None and hit[0] == head and self._watch.stands(number, hit[1], now):
            return hit[2]
        # Kept for `opening`, but due: the change is reported only once and the read below may fail.
        # A write may have dropped it since, or another read replaced it.
        if hit is not None and self._conversations.get(number) is hit:
            self._conversations[number] = (hit[0], 0.0, hit[2])
        queries = (TIMELINE_QUERY, THREADS_QUERY)
        try:
            with ThreadPoolExecutor(
                max_workers=len(queries), thread_name_prefix="board-conversation"
            ) as pool:
                rest, threads = pool.map(lambda query: self._pull(query, number), queries)
            out = to_conversation({**rest, **threads}, self._page(number))
            self._commit_ids[number] = commit_ids(rest)
        except (RuntimeError, ValueError, OSError, KeyError, TypeError, AttributeError):
            return None
        name_reactors(conversation_texts(out))
        # A read that began before a write may not hold it.
        if self._wrote.get(number, 0.0) < now:
            self._conversations[number] = (head, now, out)
        return out

    def commit_checks(self, number: str) -> dict[str, str | None] | None:
        """Returns how the checks of each commit in the last timeline read stand, by hash.

        A commit without checks has None, and one GitHub did not answer for is left out.
        Returns None when no timeline was read or GitHub answered for no commit.
        """
        ids = self._commit_ids.get(number)
        if ids is None:
            return None
        nodes = list(ids.values())
        batches = [
            nodes[at : at + COMMIT_CHECKS_BATCH] for at in range(0, len(nodes), COMMIT_CHECKS_BATCH)
        ]
        with ThreadPoolExecutor(
            max_workers=COMMIT_CHECKS_READERS, thread_name_prefix="board-commit-checks"
        ) as pool:
            answers = [
                found for found in pool.map(read_commit_checks, batches) if found is not None
            ]
        if batches and not answers:
            return None
        return {sha: state for found in answers for sha, state in found.items()}

    def _page(self, number: str) -> str:
        return f"https://github.com/{self.cfg.repo}/pull/{number}"

    def _text_write(self, number: str, write: Callable[[str], dict | None]) -> dict | None:
        """Runs `write` with the page of pull request `number`, one text write at a time."""
        with self._tick_lock:
            try:
                return write(self._page(number))
            finally:
                # Dropped after a failure too, since a write that timed out may have landed.
                self._wrote[number] = dt.datetime.now(dt.UTC).timestamp()
                self._conversations.pop(number, None)

    def set_task(
        self, number: str, node_id: str, index: int, checked: bool, digest: str
    ) -> dict | None:
        """Ticks or clears one task box of a description, comment or review, as `rewrite_task`."""
        return self._text_write(
            number,
            lambda page: rewrite_task(self.cfg.repo, number, page, node_id, index, checked, digest),
        )

    def set_text(
        self, number: str, node_id: str, act: str, digest: str, body: str, reason: str
    ) -> dict | None:
        """Changes a description, comment or review, as `change_text`."""
        return self._text_write(
            number,
            lambda page: change_text(
                self.cfg.repo, number, page, node_id, act, digest, body, reason
            ),
        )

    def _viewed_state(
        self, number: str, *, revision_only: bool = False
    ) -> tuple[Revision, dict[str, str]]:
        """Returns the pull request's revision and each file's `viewerViewedState`.

        Raises RevisionMoved when the revision changes between two pages.
        """
        owner, _, name = self.cfg.repo.partition("/")
        viewed: dict[str, str] = {}
        revision, after = None, None
        for _ in range(FILES_PAGES):
            argv = ["gh", "api", "graphql", "-f", f"query={FILES_QUERY}"]
            argv += ["-f", f"owner={owner}", "-f", f"name={name}", "-F", f"number={number}"]
            if after:
                argv += ["-f", f"after={after}"]
            argv += ["-F", f"revisionOnly={str(revision_only).lower()}"]
            pull = json.loads(run(argv, timeout=30))["data"]["repository"]["pullRequest"]
            read = Revision(pull["id"], pull["headRefOid"], pull["baseRefOid"], pull["updatedAt"])
            if revision not in (None, read):
                raise RevisionMoved(f"pull request #{number} changed during the read")
            revision = read
            if revision_only:
                break
            page = pull["files"]
            for node in page["nodes"]:
                viewed[node["path"]] = node["viewerViewedState"]
            if not page["pageInfo"]["hasNextPage"]:
                break
            after = page["pageInfo"]["endCursor"]
        return revision, viewed

    def _held_files(self, number: str, head: str | None, base_sha: str | None) -> dict | None:
        """Returns the cached files of `number` when they are those of `head` and `base_sha`."""
        held = self._files.get(number)
        if held is None or not head or held["head"] != head:
            return None
        return held if not base_sha or held["base"] == base_sha else None

    def files(
        self, number: str, head: str | None, fresh: bool = False, base_sha: str | None = None
    ) -> dict | None:
        """Returns a pull request's changed files at `head`, with patches and Viewed state.

        Cached per head. `fresh` reads the Viewed state again for a cached head, and the
        patches too when the base moved, since that changes the diff without a push. It
        keeps the cached files when the Viewed state cannot be read. None when GitHub did
        not answer, which caches nothing. Raises ReadBusy when too many reads are running.
        """
        if not fresh and (held := self._held_files(number, head, base_sha)):
            return held

        def read() -> dict | None:
            # Another read may have ended since the look above.
            if not fresh and (held := self._held_files(number, head, base_sha)):
                return held
            with read_slot(self._file_slots, "Too many file lists are being read. Try again."):
                return self._read_files(number, head, base_sha)

        with read_slot(self._file_requests, "Too many readers waiting for files. Try again."):
            if fresh:
                # A read already running can predate a Viewed tick this one must show.
                return read()
            return self._file_reads.get(f"{number} {head} {base_sha}", read)

    def _read_files(self, number: str, head: str | None, base_sha: str | None) -> dict | None:
        """Reads the files from GitHub, or only their Viewed state when the diff is held."""
        cached = self._held_files(number, head, base_sha)
        if cached is not None:
            try:
                revision, viewed = self._viewed_state(number)
            except RevisionMoved:
                revision = None
            except (RuntimeError, ValueError, OSError, KeyError, TypeError):
                return cached
            if revision and (revision.head, revision.base) == (head, cached["base"]):
                for entry in cached["files"]:
                    entry["viewed"] = viewed.get(entry["path"]) == "VIEWED"
                if not cached["filled"]:
                    cached["filled"] = self._fill(number, cached)
                    self._files.put(number, cached)
                return cached
        for _ in range(FILES_TRIES):
            try:
                out = self._read_diff(number)
            except RevisionMoved:
                continue
            except (RuntimeError, ValueError, OSError, KeyError, TypeError):
                return None
            out["filled"] = self._fill(number, out)
            self._files.put(number, out)
            return out
        return None

    def _read_diff(self, number: str) -> dict:
        """Reads the files and patches once. Raises RevisionMoved when they may mix two diffs.

        REST takes only a PR number here, so the revision is compared around the read.
        """
        revision, viewed = self._viewed_state(number)
        lines = run(
            [
                "gh",
                "api",
                "--paginate",
                f"repos/{self.cfg.repo}/pulls/{number}/files?per_page=100",
                "--jq",
                ".[] | {filename, previous_filename, status, additions, deletions, patch, sha}",
            ],
            timeout=60,
            exact=True,
            limit=FILES_READ_MAX,
        )
        if self._viewed_state(number, revision_only=True)[0] != revision:
            raise RevisionMoved(f"pull request #{number} changed during the read")
        # `splitlines` would also split at U+0085, which `gh` writes unescaped in a patch.
        rows = [json.loads(line) for line in lines.split("\n") if line.strip()]
        return {
            "id": revision.id,
            "head": revision.head,
            "base": revision.base,
            "files": [
                {
                    "path": str(r.get("filename") or ""),
                    "previous": r.get("previous_filename") or None,
                    "status": str(r.get("status") or ""),
                    "additions": int(r.get("additions") or 0),
                    "deletions": int(r.get("deletions") or 0),
                    # Absent for a binary file, and for a large one until `_fill_patches`.
                    "patch": r.get("patch"),
                    # The version at the head, or the deleted one.
                    "blob": r.get("sha"),
                    "viewed": viewed.get(str(r.get("filename") or "")) == "VIEWED",
                }
                for r in rows
            ],
        }

    def merge_base(self, base: str, head: str) -> str:
        """Return the common ancestor of two pinned GitHub commits."""
        compare = f"repos/{self.cfg.repo}/compare/{base}...{head}"
        return run(["gh", "api", "--jq", ".merge_base_commit.sha", compare], timeout=30).strip()

    def shared_bases(self, base: str, head: str) -> list[str]:
        """Returns commits that together reach all history `head` shares with `base`.

        One merge base is not enough when the two branches merged each other. These are
        the parents of the commits only `head` has.
        """
        compare = f"repos/{self.cfg.repo}/compare/{base}...{head}?per_page=100"
        rows = '.total_commits, (.commits[] | [.sha, .parents[].sha] | join(" "))'
        lines = run(["gh", "api", "--paginate", "--jq", rows, compare], timeout=30).split("\n")
        # Each page starts with the total, which is shorter than any hash.
        totals = {line for line in lines if line.isdigit() and len(line) < 40}
        own = [line.split() for line in lines if line and line not in totals]
        shas = {commit[0] for commit in own}
        if totals != {str(len(shas))}:
            raise RuntimeError("GitHub did not list every commit of the comparison")
        parents = dict.fromkeys(sha for commit in own for sha in commit[1:] if sha not in shas)
        return list(parents) if own else [head]

    def _fill(self, number: str, found: dict) -> bool:
        """Adds what GitHub's file list leaves out. Returns False when GitHub did not answer."""
        patched = self._fill_patches(found)
        return self._fill_versions(number, found) and patched

    def _fill_patches(self, found: dict) -> bool:
        """Adds the patches GitHub's file list leaves out of `found` for their size.

        The compare endpoint's raw diff still holds them. A patch is added only when its
        lines match GitHub's counts. Returns False when GitHub did not answer.
        """
        missing = [
            f for f in found["files"] if f["patch"] is None and f["additions"] + f["deletions"]
        ]
        if not missing:
            return True
        try:
            diff = run(
                [
                    "gh",
                    "api",
                    "-H",
                    "Accept: application/vnd.github.diff",
                    f"repos/{self.cfg.repo}/compare/{found['base']}...{found['head']}",
                ],
                timeout=30,
                exact=True,
                limit=FILES_READ_MAX,
            )
        except (RuntimeError, OSError):
            return False
        patches = split_diff(diff)
        for entry in missing:
            patch = patches.get(entry["path"], "")
            marks = collections.Counter(line[:1] for line in patch.split("\n"))
            whole = (marks["+"], marks["-"]) == (entry["additions"], entry["deletions"])
            if whole and len(patch) <= PATCH_MAX_CHARS:
                entry["patch"] = patch
        return True

    def _fill_versions(self, number: str, found: dict) -> bool:
        """Adds `before` and `after` to the files of `found` the page shows without a diff.

        Each is the version's path, blob id and size, or None where the file does not exist.
        Both are None when either is a Git LFS pointer, which is not the file itself.
        `before` is the version at the merge base, which is what GitHub's diff starts from.
        A file with a patch has its version at the head listed too, so `blob` serves it.
        Returns False when GitHub did not answer.
        """
        wanted = [
            f
            for f in found["files"]
            if "after" not in f and (f["patch"] is None or f["path"].lower().endswith(DRAWN_TEXT))
        ]
        sizes: dict[tuple[str, str], int] = {}
        # GitHub's file list gives no sizes.
        unsized = [(f["path"], f["blob"]) for f in found["files"] if f["patch"] and f["blob"]]

        def add(held: dict | None) -> dict:
            held = held or {}
            new = {version: held.get(version, 0) for version in unsized} | sizes
            # The versions just read go last, so the oldest pushes are dropped first.
            older = {v: size for v, size in held.items() if v not in new}
            return dict([*older.items(), *new.items()][-PULL_VERSIONS_MAX:])

        if not wanted:
            self._versions.change(number, add)
            return True
        try:
            fork = self.merge_base(found["base"], found["head"])
            asks = []
            for f in wanted:
                if f["status"] not in ("added", "copied"):
                    asks.append((fork, f["previous"] or f["path"]))
                if f["status"] != "removed":
                    asks.append((found["head"], f["path"]))
            versions = {
                ask: {"path": ask[1], "blob": node["oid"], "size": node["byteSize"]}
                for ask, node in self._read_blobs(asks, "oid byteSize").items()
            }
            small = [ask for ask, v in versions.items() if v["size"] <= LFS_POINTER_MAX_BYTES]
            pointers = {
                ask
                for ask, node in self._read_blobs(small, "text").items()
                if (node["text"] or "").startswith(LFS_POINTER)
            }
        except (RuntimeError, ValueError, OSError, KeyError, TypeError):
            return False
        for f in wanted:
            sides = (fork, f["previous"] or f["path"]), (found["head"], f["path"])
            in_lfs = not pointers.isdisjoint(sides)
            f["before"], f["after"] = (None if in_lfs else versions.get(side) for side in sides)
            for version in filter(None, (f["before"], f["after"])):
                sizes[version["path"], version["blob"]] = version["size"]

        # `blob` reads the files again while there is no entry, so a failed lookup adds none.
        self._versions.change(number, add)
        return True

    def _read_blobs(self, asks: list[tuple[str, str]], fields: str) -> dict[tuple[str, str], dict]:
        """Returns `fields` of the file at each commit and path, leaving out what is not a file."""
        owner, _, name = self.cfg.repo.partition("/")
        blobs = {}
        for at in range(0, len(asks), VERSIONS_PAGE):
            page = {f"f{i}": ask for i, ask in enumerate(asks[at : at + VERSIONS_PAGE])}
            params = "".join(f", ${f}: String!" for f in page)
            parts = " ".join(
                f"{f}: object(expression: ${f}) {{ ... on Blob {{ {fields} }} }}" for f in page
            )
            query = (
                f"query($owner: String!, $name: String!{params}) "
                f"{{ repository(owner: $owner, name: $name) {{ {parts} }} }}"
            )
            places = {f: f"{commit}:{path}" for f, (commit, path) in page.items()}
            answer = _graphql(query, owner=owner, name=name, **places)["repository"]
            blobs |= {ask: answer[f] for f, ask in page.items() if answer[f]}
        return blobs

    def _list_versions(self, number: str) -> dict[tuple[str, str], int]:
        """Returns the versions of `number`, reading its files unless they are known by now.

        Raises RuntimeError when GitHub does not answer.
        """
        if (held := self._versions.get(number)) is not None:
            return held
        self.files(number, None)
        if (held := self._versions.get(number)) is None:
            raise RuntimeError(f"GitHub did not list the files of #{number}")
        return held

    def blob(self, number: str, path: str, oid: str) -> bytes | None:
        """Returns the contents of the version `oid` of `path` in pull request `number`.

        None when the pull request lists no such version or it is over `BLOB_MAX_BYTES`.
        Raises RuntimeError when GitHub does not answer, or sends more than that.
        """
        versions = self._versions.get(number)
        if versions is None:
            # A page left open over a board restart asks for files this process never read.
            versions = self._listings.get(number, lambda: self._list_versions(number))
        size = versions.get((path, oid))
        if size is None or size > BLOB_MAX_BYTES:
            return None
        argv = ["gh", "api", "-H", "Accept: application/vnd.github.raw"]
        argv.append(f"repos/{self.cfg.repo}/git/blobs/{oid}")
        return self._blobs.get(
            oid, lambda: run_bytes(argv, timeout=BLOB_TIMEOUT_SECONDS, limit=BLOB_MAX_BYTES)
        )

    def set_viewed(self, number: str, path: str, viewed: bool) -> None:
        """Marks or unmarks `path` as viewed on GitHub, for the viewer only.

        Raises RuntimeError when GitHub refuses or does not name the pull request.
        """
        cached = self._files.get(number)
        if cached is not None:
            pull_id = cached["id"]
        else:
            # A page left open over a board restart ticks files this process never read.
            try:
                pull_id = self._viewed_state(number, revision_only=True)[0].id
            except (ValueError, KeyError, TypeError) as exc:
                raise RuntimeError(f"gh returned no pull request #{number}") from exc
        run(
            [
                "gh",
                "api",
                "graphql",
                "-f",
                f"query={VIEWED_MUTATIONS[viewed]}",
                "-f",
                f"id={pull_id}",
                "-f",
                f"path={path}",
            ],
            timeout=30,
        )
        for entry in cached["files"] if cached else []:
            if entry["path"] == path:
                entry["viewed"] = viewed

    def _write(self, number: str, argv: list[str], stdin: str | None = None) -> None:
        """Runs one `gh api` write on pull request `number`, as the `gh` user.

        Raises RuntimeError with GitHub's own reason when it refuses. Expires the cached
        conversation, so the next read shows what was written.
        """
        try:
            run(argv, timeout=30, stdin=stdin)
        except CommandFailed as exc:
            raise RuntimeError(github_reason(exc.stdout) or str(exc)) from exc
        finally:
            # Expired after a failure too, since a write that timed out may have landed.
            self._wrote[number] = dt.datetime.now(dt.UTC).timestamp()
            self._conversations.pop(number, None)

    def comment(self, number: str, body: str) -> None:
        """Posts a comment on pull request `number`'s conversation."""
        path = f"repos/{self.cfg.repo}/issues/{number}/comments"
        self._write(number, ["gh", "api", "--method", "POST", path, "-f", f"body={body}"])

    def reply(self, number: str, thread: str, body: str) -> None:
        """Replies to review thread `thread` of pull request `number`."""
        argv = ["gh", "api", "graphql", "-f", f"query={REPLY_MUTATION}"]
        self._write(number, [*argv, "-f", f"id={thread}", "-f", f"body={body}"])

    def resolve(self, number: str, thread: str, resolved: bool) -> None:
        """Resolves review thread `thread` of pull request `number`, or opens it again."""
        argv = ["gh", "api", "graphql", "-f", f"query={RESOLVE_MUTATIONS[resolved]}"]
        self._write(number, [*argv, "-f", f"id={thread}"])

    def line_comment(
        self, number: str, head: str, path: str, line: int, side: str, body: str
    ) -> None:
        """Comments on one line of pull request `number`'s diff at `head`, outside a review.

        `side` is LEFT for a removed line, numbered as before the change, and RIGHT otherwise.
        """
        argv = ["gh", "api", "--method", "POST", f"repos/{self.cfg.repo}/pulls/{number}/comments"]
        argv += ["-f", f"body={body}", "-f", f"commit_id={head}", "-f", f"path={path}"]
        self._write(number, [*argv, "-F", f"line={line}", "-f", f"side={side}"])

    def rerun(self, job: int, whole_run: int | None = None) -> None:
        """Runs the failed Actions job `job` again, or every failed job of `whole_run`, its run.

        Jobs that depend on them run again too. Raises RuntimeError with GitHub's own reason
        when it refuses, as it does while the run still has a job going.
        """
        path = f"runs/{whole_run}/rerun-failed-jobs" if whole_run else f"jobs/{job}/rerun"
        # Noted first and kept after a timeout, since GitHub may have taken the request.
        self._rerun_jobs.add(job)
        self._retries.pop(f"job {job}", None)
        try:
            run(["gh", "api", "--method", "POST", f"repos/{self.cfg.repo}/actions/{path}"])
        except CommandFailed as exc:
            self._rerun_jobs.discard(job)
            raise RuntimeError(github_reason(exc.stdout) or str(exc)) from exc

    def submit_review(
        self, number: str, head: str, event: str, body: str, comments: list[dict]
    ) -> None:
        """Submits a review of pull request `number` with its line comments, in one request.

        `event` is one of REVIEW_EVENTS. Each comment carries `path`, `line`, `side` and
        `body`, on the diff at `head`.
        """
        review: dict = {"event": event}
        if body:
            review["body"] = body
        if head:
            review["commit_id"] = head
        if comments:
            review["comments"] = comments
        path = f"repos/{self.cfg.repo}/pulls/{number}/reviews"
        argv = ["gh", "api", "--method", "POST", path, "--input", "-"]
        self._write(number, argv, stdin=json.dumps(review))


def split_diff(diff: str) -> dict[str, str]:
    """Returns each file's hunks in a raw git `diff`, by the file's path.

    A deleted file goes by its old path. A file without hunks, such as a binary one, is left out.
    """
    patches = {}
    # Every line of a hunk starts with a marker, so only a file's header matches.
    for section in ("\n" + diff).split("\ndiff --git ")[1:]:
        header, found, hunks = section.partition("\n@@ ")
        if not found:
            continue
        names = {line[:4]: line[4:] for line in header.split("\n")}
        name = names.get("+++ ", "")
        if name == "/dev/null":
            name = names.get("--- ", "")
        patches[diff_path(name)] = "@@ " + hunks.removesuffix("\n")
    return patches


def diff_path(name: str) -> str:
    """Returns the path a git diff's header names, without its `a/` or `b/`."""
    # Git ends a path that holds a space with a tab.
    return unquote_path(name.removesuffix("\t"))[2:]


def unquote_path(name: str) -> str:
    """Returns a path as it is on disk, from a git diff's header that may quote it."""
    if not name.startswith('"'):
        return name
    # Git writes unusual characters as C escapes, and non-ASCII ones byte by byte in octal.
    raw = name[1:-1].encode().decode("unicode_escape")
    return raw.encode("latin-1").decode("utf-8", "replace")


def ref_state(node: dict) -> str:
    """Returns a pull request's or issue's status as a key of the page's `REF_STATES`."""
    state = str(node.get("state") or "").lower()
    if node.get("__typename") == "PullRequest":
        # GitHub can still call a merged or closed pull request a draft.
        return "draft" if state == "open" and node.get("isDraft") else state
    if state == "open":
        return "issue_open"
    skipped = node.get("stateReason") in ("NOT_PLANNED", "DUPLICATE")
    return "issue_skipped" if skipped else "issue_completed"


def card_rollup(node: dict) -> list[dict]:
    """Returns the checks in a `REF_CARD_FIELDS` answer, shaped as `gh pr list` reports them."""
    out = []
    for commit in (node.get("commits") or {}).get("nodes") or []:
        rollup = ((commit or {}).get("commit") or {}).get("statusCheckRollup") or {}
        for check in (rollup.get("contexts") or {}).get("nodes") or []:
            if check:
                run_of = (check.get("checkSuite") or {}).get("workflowRun") or {}
                out.append({**check, "workflowName": (run_of.get("workflow") or {}).get("name")})
    return out


def parse_ts(value: object) -> float | None:
    if not isinstance(value, str) or not value:
        return None
    try:
        return dt.datetime.fromisoformat(value.replace("Z", "+00:00")).timestamp()
    except ValueError:
        return None


def github_reason(answer: str) -> str:
    """Returns why GitHub refused a request, read from the JSON `gh api` printed, or "".

    REST puts the detail in `errors` beside a general `message`, and GraphQL in `errors` alone.
    """
    try:
        body = json.loads(answer)
    except ValueError:
        return ""
    if not isinstance(body, dict):
        return ""
    errors = body.get("errors") if isinstance(body.get("errors"), list) else []
    said = [e.get("message") if isinstance(e, dict) else e for e in errors]
    return ", ".join(s for s in said if isinstance(s, str) and s) or str(body.get("message") or "")


def _nodes(connection: object) -> list[dict]:
    """Returns a GraphQL connection's nodes that are objects, or none."""
    found = (connection or {}).get("nodes") if isinstance(connection, dict) else None
    return [n for n in found or [] if isinstance(n, dict)]


def _who(node: object) -> dict:
    """Returns an actor as its login and whether it is a bot. A deleted account is `ghost`."""
    node = node if isinstance(node, dict) else {}
    login = node.get("login") or node.get("name") or "ghost"
    return {"author": str(login), "bot": node.get("__typename") == "Bot"}


def pull_query(repo: str, filters: dict[str, str]) -> str:
    """Returns the GitHub search for the Pull requests tab's filters, or raises ValueError.

    Each of `PULL_FILTERS` takes one of its values, `author` matches `AUTHOR`, `label` is a
    label's name and `q` is free text that adds no other repository. Its words are looked for
    in titles, unless they are all numbers or SHAs (`PULL_ID`) or the text says where to look
    (`IN_QUALIFIER`). A missing or empty filter means any.
    """
    parts = [f"repo:{repo}", "is:pr"]
    for name, values in PULL_FILTERS.items():
        value = filters.get(name) or PULL_FILTER_DEFAULTS.get(name, "")
        if value and value not in values:
            raise ValueError(f"no such {name}: {value}")
        if value:
            parts.append(values[value])
    author = filters.get("author") or ""
    if author:
        if not AUTHOR.fullmatch(author):
            raise ValueError(f"not a GitHub login: {author}")
        parts.append(f"-author:{author[1:]}" if author.startswith("-") else f"author:{author}")
    label = filters.get("label") or ""
    if label:
        if '"' in label or len(label) > 100:
            raise ValueError(f"not a label: {label}")
        parts.append(f'label:"{label}"')
    text = " ".join((filters.get("q") or "").split())[:SEARCH_QUERY_MAX]
    if OTHER_REPOS.search(text):
        raise ValueError(f"the search stays in {repo}: {text}")
    if text:
        parts.append(text)
        words = SEARCH_SYNTAX.sub(" ", QUALIFIER.sub(" ", text)).split()
        by_id = bool(words) and all(PULL_ID.fullmatch(word) for word in words)
        # GitHub also searches descriptions and comments, where a common word is in every one.
        if not by_id and not IN_QUALIFIER.search(text):
            parts.append("in:title")
    return " ".join(parts)


def _graphql(query: str, **variables: object) -> dict:
    """Returns the data GitHub answers `query` with, or raises RuntimeError.

    Sent on stdin, since a long body does not fit in one argument on every system.
    """
    request = json.dumps({"query": query, "variables": variables})
    return json.loads(run(["gh", "api", "graphql", "--input", "-"], timeout=30, stdin=request))[
        "data"
    ]


def approvals(repo: str, numbers: list[int]) -> dict[int, dict[str, str]]:
    """Standing approval per login and PR, keyed to the commit reviewed.

    Batch the board's requests. Unlike gh pr list --json reviews, GraphQL tells
    a bot apart from a user with the same login. Read every page in order.
    """
    owner, name = repo.split("/")
    approved: dict[int, dict[str, str]] = {n: {} for n in numbers}
    for offset in range(0, len(numbers), 25):
        cursors = dict.fromkeys(numbers[offset : offset + 25], None)
        while cursors:
            parts = [
                f"p{n}: pullRequest(number: {n:d}) {{"
                f"reviews(first: 100, after: {json.dumps(cursor)}) {{"
                "pageInfo { hasNextPage endCursor } "
                "nodes { author { __typename login } state commit { oid } } } }"
                for n, cursor in cursors.items()
            ]
            data = _graphql(
                "query($owner: String!, $name: String!) { repository(owner: $owner, name: $name) { "
                + " ".join(parts)
                + " } }",
                owner=owner,
                name=name,
            )["repository"]
            for n, cursor in list(cursors.items()):
                page = data[f"p{n}"]["reviews"]
                for review in page["nodes"]:
                    author = review["author"]
                    # GitHub records thread replies as COMMENTED reviews, including
                    # replies an app posts to mark findings fixed after approval.
                    if not author or review["state"] not in STANDING:
                        continue
                    login = author["login"].lower()
                    if author["__typename"] == "Bot":
                        login += "[bot]"
                    approved[n].pop(login, None)
                    if review["state"] == "APPROVED" and review["commit"]:
                        approved[n][login] = review["commit"]["oid"]
                info = page["pageInfo"]
                if info["hasNextPage"] is False:
                    del cursors[n]
                elif info["endCursor"] and info["endCursor"] != cursor:
                    cursors[n] = info["endCursor"]
                else:
                    raise ValueError("missing review cursor")
    return approved


def missing_approvers(cfg: GitHubConfig, approved: dict, head: str) -> tuple[str, ...]:
    return tuple(
        name for name in cfg.required_approvers if not head or approved.get(name.lower()) != head
    )


def reactions(node: dict) -> list[dict]:
    """Returns each reaction a text has, with its count and whether the viewer is in it.

    `who` holds the logins of the first people who gave it, or none when they were not asked for.
    """
    out = []
    for group in node.get("reactionGroups") or []:
        reactors = group.get("reactors") or {}
        if count := reactors.get("totalCount") or 0:
            mine = bool(group.get("viewerHasReacted"))
            who = [_who(reactor)["author"] for reactor in _nodes(reactors)]
            out.append({"content": group["content"], "count": count, "mine": mine, "who": who})
    return out


def commit_ids(pull: dict) -> dict[str, str]:
    """Returns the node id of each commit in a `TIMELINE_QUERY` answer, by its hash."""
    commits = [n.get("commit") or {} for n in _nodes(pull.get("timelineItems"))]
    return {c["oid"]: c["id"] for c in commits if c.get("oid") and c.get("id")}


def read_commit_checks(ids: list[str]) -> dict[str, str | None] | None:
    """Returns how the checks of the commits with these node ids stand, or None on failure."""
    failed = set()
    try:
        try:
            nodes = _graphql(COMMIT_CHECKS_QUERY, ids=ids)["nodes"]
        except CommandFailed as exc:
            # GitHub answers what it can beside its errors, and `gh` then exits 1.
            answer = json.loads(exc.stdout)
            nodes = answer["data"]["nodes"]
            failed = {error["path"][1] for error in answer["errors"]}
        found = {
            node["oid"]: ROLLUP_STATES.get((node["statusCheckRollup"] or {}).get("state"))
            for at, node in enumerate(nodes)
            if node and at not in failed
        }
        return found or None
    except (RuntimeError, ValueError, OSError, LookupError, TypeError, AttributeError):
        return None


def name_reactors(texts: list[dict]) -> None:
    """Adds who reacted to each of `texts`, as `written` returned them.

    The reactions stay without names when GitHub does not answer.
    """
    reacted = {text["id"]: text for text in texts if text["reactions"]}
    ids = list(reacted)
    try:
        for at in range(0, len(ids), NODES_PAGE):
            for node in _graphql(REACTORS_QUERY, ids=ids[at : at + NODES_PAGE])["nodes"]:
                if node:
                    reacted[node["id"]]["reactions"] = reactions(node)
    except (RuntimeError, ValueError, OSError, KeyError, TypeError, AttributeError):
        return


def conversation_texts(conversation: dict) -> list[dict]:
    """Returns the description, comments and reviews of an issue or pull request as read."""
    texts = [conversation["description"]]
    for entry in conversation["timeline"]:
        if entry["kind"] == "thread":
            texts += entry["comments"]
        elif "reactions" in entry:
            texts.append(entry)
    return texts


def conditional(
    etags: dict[str, tuple[str, object]], path: str, timeout: float = 30
) -> tuple[bool, object]:
    """Returns whether REST `path` changed since it was last read, and its body.

    `etags` holds each path's last ETag and body. GitHub's "not modified" answer is free. The
    first read of a path is not a change, since there is nothing to compare.
    """
    held = etags.get(path)
    header = ["-H", f"If-None-Match: {held[0]}"] if held else []
    # `gh` exits 1 on a 304, so the answer is read from its status line.
    raw = run(["gh", "api", "-i", *header, path], timeout=timeout, check=False)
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
        etags[path] = (etag, body)
    else:
        etags.pop(path, None)
    return held is not None and held[1] != body, body


def written(node: dict, page: str) -> dict:
    """Returns what someone wrote on the issue or pull request at `page`, as the page draws it.

    That is its id, link, HTML, digest and reactions, what the viewer `can` do to it, and why it
    is `hidden`, or None. The digest names the markdown the HTML came from, which the writes
    compare before they change it. The markdown itself comes along only when the viewer may
    edit it.
    """
    body = str(node.get("body") or "")
    editable = body if node.get("viewerCanUpdate") else None
    rights = (
        ("edit", node.get("viewerCanUpdate")),
        ("delete", node.get("viewerCanDelete")),
        ("hide", node.get("viewerCanMinimize") or node.get("viewerCanUnminimize")),
        ("react", node.get("viewerCanReact")),
    )
    reason = str(node.get("minimizedReason") or "hidden").lower().replace("_", "-")
    out = {
        "id": node.get("id") or "",
        "url": str(node.get("url") or ""),
        "html": ghbody.clean(str(node.get("bodyHTML") or ""), page, editable).strip(),
        "digest": hashlib.sha256(body.encode("utf-8", "surrogatepass")).hexdigest()[:16],
        "can": [act for act, allowed in rights if allowed],
        "hidden": reason if node.get("isMinimized") else None,
        "reactions": reactions(node),
    }
    if editable is not None:
        out["body"] = editable
    return out


def own_text(repo: str, number: str, node_id: str) -> dict:
    """Returns the text `node_id` as WRITTEN_QUERY reads it.

    Raises RuntimeError when it is not part of issue or pull request `number` in `repo`, and
    KeyError or TypeError when GitHub knows no such text.
    """
    node = _graphql(WRITTEN_QUERY, id=node_id)["node"] or {}
    kind = node.get("__typename")
    where = node if kind in ("Issue", "PullRequest") else node.get("issue") or node["pullRequest"]
    if (
        str(where["number"]) != number
        or node["repository"]["nameWithOwner"].lower() != repo.lower()
    ):
        raise RuntimeError(f"it is not part of #{number}")
    return node


def rewrite_text(
    repo: str,
    number: str,
    page: str,
    node_id: str,
    digest: str,
    change: Callable[[str], str],
    what: str,
) -> dict | None:
    """Replaces a text of issue or pull request `number` on GitHub with `change` of its markdown.

    `digest` names the text the page drew, as `written` gave it. Returns the text as rewritten,
    or None when GitHub holds another one by now. Raises RuntimeError when GitHub refuses, or
    when the text is not part of `number` or not the viewer's to edit. `what` names the thing
    changed when GitHub's answer does not hold it.
    """
    try:
        node = own_text(repo, number, node_id)
        if not node["viewerCanUpdate"]:
            raise RuntimeError("you may not edit it")
        if written(node, page)["digest"] != digest:
            return None
        body = change(node["body"])
        done = _graphql(REWRITE_MUTATIONS[node["__typename"]], id=node_id, body=body)
        text = written(done["done"]["node"], page)
    except (ValueError, KeyError, TypeError, IndexError) as exc:
        raise RuntimeError(f"GitHub's answer holds no such {what}") from exc
    name_reactors([text])
    return text


def rewrite_task(
    repo: str, number: str, page: str, node_id: str, index: int, checked: bool, digest: str
) -> dict | None:
    """Ticks or clears one task box in a text of issue or pull request `number`."""

    def tick(body: str) -> str:
        return ghbody.tick(body, index, checked)

    return rewrite_text(repo, number, page, node_id, digest, tick, "task")


def change_text(
    repo: str, number: str, page: str, node_id: str, act: str, digest: str, body: str, reason: str
) -> dict | None:
    """Changes a text of issue or pull request `number` as `act`, one of the server's TEXT_ACTS.

    An edit replaces the markdown with `body`, and answers as `rewrite_text`. A hide gives
    `reason`, one of HIDE_REASONS. A react or unreact gives one of REACTIONS there, and answers
    with the text's `reactions`. The others answer with an empty dict. Raises RuntimeError
    when GitHub refuses, or when the text is not part of `number` or cannot be changed so.
    """
    if act == "edit":
        return rewrite_text(repo, number, page, node_id, digest, lambda _: body, "text")
    try:
        node = own_text(repo, number, node_id)
        kind = node["__typename"]
        if act in REACT_MUTATIONS:
            if not node["viewerCanReact"]:
                raise RuntimeError("you may not react to it")
            done = _graphql(REACT_MUTATIONS[act], id=node_id, content=reason)
            return {"reactions": reactions(done["done"])}
    except (ValueError, KeyError, TypeError) as exc:
        raise RuntimeError("GitHub's answer holds no such text") from exc
    if act == "delete":
        if kind not in DELETE_MUTATIONS:
            raise RuntimeError("GitHub cannot delete it")
        _graphql(DELETE_MUTATIONS[kind], id=node_id)
    elif kind not in COMMENT_KINDS:
        raise RuntimeError("GitHub cannot hide it")
    elif act == "hide":
        _graphql(HIDE_MUTATION, id=node_id, reason=reason)
    else:
        _graphql(UNHIDE_MUTATION, id=node_id)
    return {}


def avatars(value: object) -> dict[str, str]:
    """Returns the avatar URL of everyone named anywhere in a GraphQL answer, by name.

    A bot's name ends in `[bot]`, since a person can hold the same login. A login wins over
    a plain name, since anyone can commit under someone else's login as their git name.
    """
    return {**_avatars_by("name", value), **_avatars_by("login", value)}


def _avatars_by(field: str, value: object) -> dict[str, str]:
    """Returns the avatar URL of everyone in a GraphQL answer whose `field` names them."""
    out: dict[str, str] = {}
    if isinstance(value, dict):
        name = value.get(field)
        url = ghbody.image_url(value.get("avatarUrl"))
        if name and url:
            out[f"{name}[bot]" if value.get("__typename") == "Bot" else name] = url
    for inner in value.values() if isinstance(value, dict) else value:
        if isinstance(inner, (dict, list)):
            out.update(_avatars_by(field, inner))
    return out


def hunk_excerpt(hunk: object, count: int = EXCERPT_LINES) -> list[dict]:
    """Returns the last `count` lines of a diff hunk, each with its old and new line number.

    GitHub ends a review comment's hunk at the commented line.
    """
    lines = str(hunk or "").split("\n")
    head = HUNK_HEAD.match(lines[0])
    if not head:
        return []
    old, new = int(head[1]), int(head[2])
    rows = []
    for text in lines[1:]:
        mark = text[:1]
        if mark == "\\":
            continue
        if mark == "+":
            rows.append({"kind": "add", "old": None, "new": new, "text": text[1:]})
            new += 1
        elif mark == "-":
            rows.append({"kind": "del", "old": old, "new": None, "text": text[1:]})
            old += 1
        else:
            rows.append({"kind": "ctx", "old": old, "new": new, "text": text[1:]})
            old += 1
            new += 1
    return rows[-count:]


def timeline_entry(node: dict, page: str) -> dict | None:
    """Returns one timeline item as the page draws it, or None for one it does not."""
    kind = node.get("__typename")
    if kind == "PullRequestCommit":
        commit = node.get("commit") or {}
        who = commit.get("author") or {}
        return {
            "kind": "commit",
            "sha": commit.get("oid") or "",
            "subject": commit.get("messageHeadline") or "",
            "author": (who.get("user") or {}).get("login") or who.get("name") or "",
            "at": parse_ts(commit.get("committedDate")),
        }
    if kind == "IssueComment":
        return {
            "kind": "comment",
            **_who(node.get("author")),
            **written(node, page),
            "at": parse_ts(node.get("createdAt")),
        }
    if kind == "PullRequestReview":
        # A pending review is the viewer's own draft, which nobody else sees yet.
        if node.get("state") == "PENDING":
            return None
        return {
            "kind": "review",
            **_who(node.get("author")),
            "state": node.get("state") or "COMMENTED",
            **written(node, page),
            "at": parse_ts(node.get("submittedAt")),
        }
    at = parse_ts(node.get("createdAt"))
    if kind == "ReviewRequestedEvent":
        who = _who(node.get("requestedReviewer"))
        return {
            "kind": "review_requested",
            **_who(node.get("actor")),
            "who": who["author"],
            "at": at,
        }
    if kind == "HeadRefForcePushedEvent":
        return {
            "kind": "force_pushed",
            **_who(node.get("actor")),
            "before": (node.get("beforeCommit") or {}).get("oid") or "",
            "after": (node.get("afterCommit") or {}).get("oid") or "",
            "at": at,
        }
    if kind == "MergedEvent":
        return {
            "kind": "merged",
            **_who(node.get("actor")),
            "commit": (node.get("commit") or {}).get("oid") or "",
            "at": at,
        }
    if kind in PLAIN_EVENTS:
        return {"kind": PLAIN_EVENTS[kind], **_who(node.get("actor")), "at": at}
    return None


def review_thread(node: dict, page: str) -> dict | None:
    """Returns a review thread with its excerpt and comments, or None when it has none."""
    # A pending comment belongs to the viewer's own draft review.
    raw = [c for c in _nodes(node.get("comments")) if c.get("state") != "PENDING"]
    if not raw:
        return None
    comments = [
        {**_who(c.get("author")), **written(c, page), "at": parse_ts(c.get("createdAt"))}
        for c in raw
    ]
    return {
        "kind": "thread",
        "id": node.get("id") or "",
        "review": (raw[0].get("pullRequestReview") or {}).get("id") or "",
        "path": node.get("path") or "",
        "line": node.get("line") or node.get("originalLine"),
        "side": node.get("diffSide") or "RIGHT",
        "resolved": bool(node.get("isResolved")),
        "outdated": bool(node.get("isOutdated")),
        "excerpt": hunk_excerpt(raw[0].get("diffHunk")),
        "comments": comments,
        "at": comments[0]["at"],
    }


def place_thread(timeline: list[dict], thread: dict) -> None:
    """Inserts `thread` after its review and that review's earlier threads, as GitHub shows it.

    A thread whose review is not in the timeline goes where its first comment's time puts it.
    """
    reviews = (i for i, e in enumerate(timeline) if e["kind"] == "review")
    at = next((i for i in reviews if timeline[i]["id"] == thread["review"]), None)
    if at is not None:
        at += 1
        while (
            at < len(timeline)
            and timeline[at]["kind"] == "thread"
            and timeline[at]["review"] == thread["review"]
            and (timeline[at]["at"] or 0) <= (thread["at"] or 0)
        ):
            at += 1
    else:
        when = thread["at"] or 0
        at = next((i for i, e in enumerate(timeline) if (e["at"] or 0) > when), len(timeline))
    timeline.insert(at, thread)


def reviewers(pull: dict, author: str) -> list[dict]:
    """Returns who reviewed or is asked to, each with the state the sidebar shows.

    A reviewer's latest approval, change request or dismissal stands over a later comment.
    A pending request wins, since GitHub asks the reviewer again. The author is left out.
    """
    out: dict[str, dict] = {}
    # Thread replies count as reviews, so they can push a standing one out of `reviews`.
    standing = _nodes(pull.get("latestOpinionatedReviews"))
    for review in _nodes(pull.get("reviews")) + standing:
        who, state = _who(review.get("author")), review.get("state")
        if who["author"] == author or state == "PENDING":
            continue
        held = out.get(who["author"])
        if held is None or state in STANDING or held["state"] not in STANDING:
            out[who["author"]] = {**who, "state": state}
    for ask in _nodes(pull.get("reviewRequests")):
        who = _who(ask.get("requestedReviewer"))
        if who["author"] != "ghost":
            out[who["author"]] = {**who, "state": "REQUESTED"}
    return list(out.values())


def only_issues_failed(answer: str) -> bool:
    """Whether the linked issues are all that a pull request's GraphQL `answer` failed to read."""
    path = ["repository", "pullRequest", "closingIssuesReferences"]
    try:
        errors = json.loads(answer)["errors"]
        return bool(errors) and all(error["path"][:3] == path for error in errors)
    except (ValueError, KeyError, TypeError):
        return False


def linked_issues(pull: dict) -> list[dict] | None:
    """Returns the issues the pull request closes, or None when they could not be read.

    An issue that could not be read itself has no number.
    """
    found = pull.get("closingIssuesReferences")
    if not isinstance(found, dict):
        return None
    return [
        {key: str((node or {}).get(key) or "") for key in ("number", "url", "title")}
        for node in found.get("nodes") or []
    ]


def to_opening(pull: dict, page: str) -> dict:
    """Returns who opened the pull request at `page`, its description, reviewers and issues."""
    author = _who(pull["author"])
    return {
        **author,
        "created": parse_ts(pull.get("createdAt")),
        "description": written(pull, page),
        "avatars": avatars(pull),
        "reviewers": reviewers(pull, author["author"]),
        "issues": linked_issues(pull),
    }


def to_conversation(pull: dict, page: str) -> dict:
    """Returns the GraphQL answer for the pull request at `page` as the Conversation tab draws it.

    The timeline runs oldest first, with each review thread under the review that opened it.
    A dismissed review carries its verdict from before the dismissal as `was`.
    """
    items = _nodes(pull.get("timelineItems"))
    timeline = [e for n in items if (e := timeline_entry(n, page))]
    was = {
        (n.get("review") or {}).get("id"): n.get("previousReviewState")
        for n in items
        if n.get("__typename") == "ReviewDismissedEvent"
    }
    for e in timeline:
        if e["kind"] == "review" and was.get(e["id"]):
            e["was"] = was[e["id"]]
    # A merge closes the pull request too, often a second later, and GitHub shows only the merge.
    merged = next((e["at"] for e in timeline if e["kind"] == "merged"), None)
    if merged is not None:
        timeline = [e for e in timeline if e["kind"] != "closed" or (e["at"] or 0) < merged]
    for node in _nodes(pull.get("reviewThreads")):
        if thread := review_thread(node, page):
            place_thread(timeline, thread)
    return {**to_opening(pull, page), "timeline": timeline}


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
    if status in ("QUEUED", "PENDING", "WAITING", "REQUESTED"):
        return "queued"
    if state in ("PENDING", "EXPECTED"):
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


def check_counts(contexts: dict) -> dict[str, int]:
    """Returns how many of a commit's checks `passed`, `failed` and are still `running`."""
    out = {"passed": 0, "failed": 0, "running": 0}
    for name in ("checkRunCountsByState", "statusContextCountsByState"):
        for entry in contexts.get(name) or []:
            # GitHub gave up on a stale check, so it neither passed nor failed.
            if entry["state"] == "STALE":
                continue
            state = "FAILURE" if entry["state"] == "STARTUP_FAILURE" else entry["state"]
            out[check_state({"conclusion": state}) or "running"] += entry["count"]
    return out


RUN_ID = re.compile(r"/actions/runs/(\d+)")


def run_id(check: dict) -> int | None:
    """Returns the Actions workflow run a check belongs to, read from its log link."""
    match = RUN_ID.search(str(check.get("detailsUrl") or ""))
    return int(match.group(1)) if match else None


# Anchored, because another app's check can link to a run it is no job of.
ACTIONS_JOB = re.compile(r"https://github\.com/[^/]+/[^/]+/actions/runs/(\d+)/job/(\d+)")
# The conclusions GitHub runs a job again for. One that needs approval is not among them.
RERUN_CONCLUSIONS = ("FAILURE", "TIMED_OUT", "CANCELLED")


def actions_job(check: dict) -> tuple[int, int] | None:
    """Returns the run id and job id of a check that is an Actions job, else None."""
    match = ACTIONS_JOB.fullmatch(str(check.get("detailsUrl") or ""))
    if match is None or not check.get("workflowName"):
        return None
    return int(match.group(1)), int(match.group(2))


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


def _checks(rollup: object, required: tuple[str, ...]) -> list[str]:
    if not isinstance(rollup, list) or not all(isinstance(item, dict) for item in rollup):
        return ["invalid checks"]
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


def merge_blockers(pr: dict, cfg: GitHubConfig) -> list[str]:
    """One GitHub policy for cached cards and the final live read."""
    reasons = []
    if pr.get("state") != "OPEN" or pr.get("isDraft") is not False:
        reasons.append("pull request must be open and ready for review")
    # Optional jobs can leave the aggregate unstable. GitHub still enforces
    # its own required checks via BLOCKED, even with a shorter local list.
    allowed = ("CLEAN", "UNSTABLE", "HAS_HOOKS") if cfg.required_checks else ("CLEAN", "HAS_HOOKS")
    if pr.get("mergeable") != "MERGEABLE" or pr.get("mergeStateStatus") not in allowed:
        reasons.append(f"GitHub merge status: {pr.get('mergeStateStatus') or 'unknown'}")
    if "reviewDecision" not in pr or pr["reviewDecision"] not in (None, "", "APPROVED"):
        reasons.append(f"review: {pr.get('reviewDecision') or 'unknown'}")
    return reasons + _checks(pr.get("statusCheckRollup"), cfg.required_checks)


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
    A required check not reported yet is listed as `pending`. `run` is the workflow run of an
    Actions job, and `rerun` its job id when it failed in a way GitHub can run again.
    """
    checks = [c for c in rollup if isinstance(c, dict)] if isinstance(rollup, list) else []
    out = []
    for check in checks:
        state = run_state(check)
        if state is None or (state == "failed" and is_noise(check, noise_seconds)):
            continue
        workflow_run, job = actions_job(check) or (None, None)
        again = state == "failed" and check.get("conclusion") in RERUN_CONCLUSIONS
        out.append(
            {
                "name": check_name(check) or "unnamed",
                "workflow": str(check.get("workflowName") or "") or None,
                "state": state,
                "started": parse_ts(check.get("startedAt")),
                "completed": parse_ts(check.get("completedAt")),
                "url": str(check.get("detailsUrl") or check.get("targetUrl") or "") or None,
                "run": workflow_run,
                "rerun": job if again else None,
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
            "run": None,
            "rerun": None,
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


def ci_passed(rollup: object, cfg: GitHubConfig) -> bool:
    """Whether checks passed besides the review bot's and its `ci_skip`, which prove no build."""
    bot = cfg.review_bot
    skipped = {bot.check, *bot.ci_skip} if bot else set()
    checks = rollup if isinstance(rollup, list) else []
    rest = [c for c in checks if isinstance(c, dict) and check_name(c) not in skipped]
    required = tuple(name for name in cfg.required_checks if name not in skipped)
    return summarise_checks(rest, cfg.check_noise_seconds, required)[0] == "passed"


def without_held_out(
    rollup: object, steps: tuple[StepConfig, ...]
) -> tuple[object, frozenset[str]]:
    """Returns the rollup without the checks of steps kept out of the verdict, and which are open.

    A failed check stays in the rollup, so the failure still shows. An open one has not passed.
    """
    names = {step.check for step in steps if not step.in_verdict}
    if not names or not isinstance(rollup, list):
        return rollup, frozenset()
    rest, still_open = [], set()
    for check in rollup:
        name = check_name(check) if isinstance(check, dict) else ""
        if name not in names or check_state(check) == "failed":
            rest.append(check)
        elif check_state(check) != "passed":
            still_open.add(name)
    return rest, frozenset(still_open)


def step_checks(rollup: object, steps: tuple[StepConfig, ...]) -> dict[str, str] | None:
    """Returns the state of each check a step reads, by name, leaving out one not reported."""
    if not steps:
        return None
    wanted = {step.check for step in steps}
    found = {}
    for check in rollup if isinstance(rollup, list) else []:
        name = check_name(check) if isinstance(check, dict) else ""
        state = run_state(check) if name in wanted else None
        if state is not None:
            found[name] = state
    return found


def waiting_steps(
    steps: tuple[StepConfig, ...], states: dict[str, str] | None, labels: tuple[str, ...]
) -> tuple[str, ...]:
    """Returns the names of the steps that wait on the pull request's author."""
    return tuple(
        step.name
        for step in steps
        if step.waiting_label in labels
        and step.done_label not in labels
        and (states or {}).get(step.check) != "failed"
    )


def to_pull_request(raw: dict, cfg: GitHubConfig) -> PullRequest | None:
    number = raw.get("number")
    if not isinstance(number, int):
        return None
    created = parse_ts(raw.get("createdAt"))
    updated = parse_ts(raw.get("updatedAt"))
    author = raw.get("author")
    labels = raw.get("labels")
    latest = latest_checks(raw.get("statusCheckRollup"))
    rollup, held_open = without_held_out(latest, cfg.steps)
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
    states = step_checks(latest, cfg.steps)
    # A draft is still being worked on, so none of its steps waits yet.
    waiting = () if draft else waiting_steps(cfg.steps, states, names)
    owed = {s.check for s in cfg.steps if not s.in_verdict and s.name in waiting}
    # A held-out check that has not reported on this commit is as open as a pending one. With no
    # other report either, nothing passed, so the verdict stays "none".
    unreported = owed - set(states or {}) if checks == "passed" else set()
    # Only a pull request with nothing else left to do waits on its author for a held-out step.
    if (
        checks in ("passed", "none")
        and review != "CHANGES_REQUESTED"
        and (owed & held_open or unreported)
    ):
        checks = "waiting"
    elif held_open and checks == "none":
        checks = "running"
    jobs = list_checks(rollup, cfg.check_noise_seconds, cfg.required_checks)
    # Derive placeholders from all reports, even those held out of the queue verdict.
    state = str(raw.get("state") or "OPEN").upper()
    display = list_checks(latest, 0, cfg.required_checks if state == "OPEN" else ())
    allowed = {job["rerun"] for job in jobs if job["rerun"]}
    for job in display:
        if job["rerun"] not in allowed:
            job["rerun"] = None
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
        state=state,
        head_sha=str(raw.get("headRefOid") or "") or None,
        base_sha=str(raw.get("baseRefOid") or "") or None,
        checks=checks,
        checks_detail=checks_detail,
        checks_failing=failing,
        check_list=jobs,
        display_checks=display if display != jobs else None,
        checks_known=isinstance(raw.get("statusCheckRollup"), list),
        labels_known=isinstance(labels, list),
        merge_blockers=tuple(merge_blockers(raw, cfg))
        if cfg.required_checks or cfg.required_approvers
        else (),
        step_checks=states,
        waiting_steps=waiting,
        review=review,
        approvals_error=raw.get("approvalsError"),
        missing_approvers=()
        if raw.get("approvalsError")
        else missing_approvers(cfg, raw.get("approvedHeads", {}), raw.get("headRefOid") or ""),
        bot_approved=bool(cfg.review_bot)
        and not _checks(raw.get("statusCheckRollup"), (cfg.review_bot.check,)),
        ci_passed=ci_passed(rollup, cfg),
        fork=bool(raw.get("isCrossRepository")),
    )
