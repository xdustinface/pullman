"""The repo's issues, read through `gh`: the open list, closed ones by page, and one with its
timeline.

A busy repo has hundreds of open issues and GitHub answers a hundred at a time, so the open
list is kept in memory. Between full reads only the issues changed since are asked for.
"""

from __future__ import annotations

import threading
import time
from collections.abc import Callable

from .github import (
    _ACTOR,
    _COMMENT,
    _WRITTEN,
    ConversationWatch,
    _graphql,
    _nodes,
    _who,
    avatars,
    change_text,
    conversation_texts,
    name_reactors,
    parse_ts,
    ref_state,
    rewrite_task,
    timeline_entry,
    written,
)

# How old the open list may get before a page that shows it has it read again.
LIST_TTL_SECONDS = 25
# How often every open issue is read again. Closing a part does not touch its parent's
# `updatedAt`, and a deleted or transferred issue is never reported as changed.
FULL_EVERY_SECONDS = 600
# GitHub's largest page.
PAGE = 100
CLOSED_PAGE = 50
# Open pull requests read for the issues they close, newest first.
LINKS_PAGES = 5
# Label changes by one person this close together are one entry, as GitHub shows them.
LABELS_APART_SECONDS = 60

_ROW = f"""
  number title url state stateReason createdAt updatedAt closedAt
  author {_ACTOR}
  labels(first: 20) {{ nodes {{ name color }} }}
  milestone {{ title }}
  comments {{ totalCount }}
  parent {{ number title }}
  subIssuesSummary {{ total completed }}
"""
LIST_QUERY = f"""
query($owner: String!, $name: String!, $first: Int!, $after: String,
    $states: [IssueState!], $since: DateTime) {{
  repository(owner: $owner, name: $name) {{
    issues(first: $first, after: $after, states: $states, filterBy: {{since: $since}},
        orderBy: {{field: UPDATED_AT, direction: DESC}}) {{
      totalCount
      pageInfo {{ hasNextPage endCursor }}
      nodes {{ {_ROW} }}
    }}
    closed: issues(states: [CLOSED]) {{ totalCount }}
  }}
}}
"""
# Read from the pull requests, since linking one does not touch the issue's `updatedAt`.
LINKS_QUERY = """
query($owner: String!, $name: String!, $after: String) {
  repository(owner: $owner, name: $name) {
    pullRequests(states: [OPEN], first: 100, after: $after,
        orderBy: {field: CREATED_AT, direction: DESC}) {
      pageInfo { hasNextPage endCursor }
      nodes { number title url isDraft closingIssuesReferences(first: 20) { nodes { number url } } }
    }
  }
}
"""
_REF = "__typename number title url state"
ISSUE_QUERY = f"""
query($owner: String!, $name: String!, $number: Int!) {{
  repository(owner: $owner, name: $name) {{
    issue: issueOrPullRequest(number: $number) {{ __typename ... on Issue {{
      {_ROW} {_WRITTEN}
      parent {{ {_REF} stateReason }}
      subIssues(first: 100) {{ nodes {{ {_REF} stateReason }} }}
      closedByPullRequestsReferences(first: 10, includeClosedPrs: true) {{
        nodes {{ {_REF} isDraft }}
      }}
      timelineItems(last: 200, itemTypes: [ISSUE_COMMENT, CLOSED_EVENT, REOPENED_EVENT,
          LABELED_EVENT, UNLABELED_EVENT, MILESTONED_EVENT, DEMILESTONED_EVENT,
          RENAMED_TITLE_EVENT, CROSS_REFERENCED_EVENT]) {{
        nodes {{
          __typename
          ... on IssueComment {{ {_COMMENT} author {_ACTOR} createdAt }}
          ... on ClosedEvent {{
            actor {_ACTOR} createdAt stateReason
            closer {{ ... on PullRequest {{ {_REF} isDraft }} }}
          }}
          ... on ReopenedEvent {{ actor {_ACTOR} createdAt }}
          ... on LabeledEvent {{ actor {_ACTOR} createdAt label {{ name color }} }}
          ... on UnlabeledEvent {{ actor {_ACTOR} createdAt label {{ name color }} }}
          ... on MilestonedEvent {{ actor {_ACTOR} createdAt milestoneTitle }}
          ... on DemilestonedEvent {{ actor {_ACTOR} createdAt milestoneTitle }}
          ... on RenamedTitleEvent {{ actor {_ACTOR} createdAt previousTitle currentTitle }}
          ... on CrossReferencedEvent {{
            actor {_ACTOR} createdAt willCloseTarget
            source {{
              ... on PullRequest {{ {_REF} isDraft }}
              ... on Issue {{ {_REF} stateReason }}
            }}
          }}
        }}
      }}
    }} }}
  }}
}}
"""
# Each reason the page may close an issue with, as GitHub names it.
CLOSE_REASONS = {"completed": "COMPLETED", "not_planned": "NOT_PLANNED"}
# Found through `issue`, which answers nothing for a pull request's number.
ID_QUERY = """
query($owner: String!, $name: String!, $number: Int!) {
  repository(owner: $owner, name: $name) { issue(number: $number) { id } }
}
"""
CLOSE_MUTATION = """
mutation($id: ID!, $reason: IssueClosedStateReason!) {
  closeIssue(input: {issueId: $id, stateReason: $reason}) { issue { state } }
}
"""
REOPEN_MUTATION = "mutation($id: ID!) { reopenIssue(input: {issueId: $id}) { issue { state } } }"
COMMENT_MUTATION = """
mutation($id: ID!, $body: String!) {
  addComment(input: {subjectId: $id, body: $body}) { clientMutationId }
}
"""
# The repo's labels and open milestones, by page.
OPTIONS_QUERY = """
query($owner: String!, $name: String!, $after: String) {
  repository(owner: $owner, name: $name) {
    labels(first: 100, after: $after, orderBy: {field: NAME, direction: ASC}) {
      pageInfo { hasNextPage endCursor }
      nodes { id name color }
    }
    milestones(first: 100, states: [OPEN], orderBy: {field: DUE_DATE, direction: ASC}) {
      nodes { id title }
    }
  }
}
"""
# The milestones whose title matches, closed ones too.
MILESTONE_QUERY = """
query($owner: String!, $name: String!, $title: String!) {
  repository(owner: $owner, name: $name) {
    milestones(first: 100, query: $title) { nodes { id title } }
  }
}
"""
OPTIONS_PAGES = 5
OPTIONS_TTL_SECONDS = 300
LABEL_MUTATIONS = {
    on: f"""
mutation($id: ID!, $labels: [ID!]!) {{
  {name}(input: {{labelableId: $id, labelIds: $labels}}) {{ clientMutationId }}
}}
"""
    for on, name in ((True, "addLabelsToLabelable"), (False, "removeLabelsFromLabelable"))
}
MILESTONE_MUTATION = """
mutation($id: ID!, $milestone: ID) {
  updateIssue(input: {id: $id, milestoneId: $milestone}) { clientMutationId }
}
"""
# What a malformed or refused answer raises while it is taken apart.
ANSWER_ERRORS = (RuntimeError, ValueError, OSError, KeyError, TypeError, AttributeError)


def _label(node: dict) -> dict:
    return {"name": str(node.get("name") or ""), "color": str(node.get("color") or "")}


def _ref(node: object) -> dict | None:
    """Returns a linked issue or pull request with its status as the page's `REF_STATES` key."""
    if not isinstance(node, dict) or not node.get("number"):
        return None
    return {
        "number": node["number"],
        "title": node.get("title") or "",
        "url": node.get("url") or "",
        "state": ref_state(node),
    }


def _refs(connection: object) -> list[dict]:
    return [ref for ref in map(_ref, _nodes(connection)) if ref]


def to_row(node: dict) -> dict:
    """Returns one issue as a row of the page's list."""
    parts = node.get("subIssuesSummary") or {}
    parent = node.get("parent") or {}
    return {
        "number": node["number"],
        "title": node.get("title") or "",
        "url": node.get("url") or "",
        "state": ref_state(node),
        **_who(node.get("author")),
        "created": parse_ts(node.get("createdAt")),
        "updated": parse_ts(node.get("updatedAt")),
        "closed": parse_ts(node.get("closedAt")),
        "labels": [_label(n) for n in _nodes(node.get("labels"))],
        "milestone": (node.get("milestone") or {}).get("title"),
        "comments": (node.get("comments") or {}).get("totalCount") or 0,
        "parent": {"number": parent["number"], "title": parent.get("title") or ""}
        if parent.get("number")
        else None,
        "parts": [parts["completed"], parts["total"]] if parts.get("total") else None,
    }


def event(node: dict, page: str) -> dict | None:
    """Returns one item of an issue's timeline as the page draws it, or None to leave it out."""
    kind = node.get("__typename")
    who = {**_who(node.get("actor")), "at": parse_ts(node.get("createdAt"))}
    if kind in ("LabeledEvent", "UnlabeledEvent"):
        label = [_label(node.get("label") or {})]
        on = kind == "LabeledEvent"
        return {"kind": "labels", **who, "added": label * on, "removed": label * (not on)}
    if kind in ("MilestonedEvent", "DemilestonedEvent"):
        on = kind == "MilestonedEvent"
        return {"kind": "milestone", **who, "title": node.get("milestoneTitle") or "", "on": on}
    if kind == "RenamedTitleEvent":
        before, after = node.get("previousTitle") or "", node.get("currentTitle") or ""
        return {"kind": "renamed", **who, "before": before, "after": after}
    if kind == "CrossReferencedEvent":
        source = _ref(node.get("source"))
        closes = bool(node.get("willCloseTarget"))
        return {"kind": "mentioned", **who, "ref": source, "closes": closes} if source else None
    entry = timeline_entry(node, page)
    if entry and kind == "ClosedEvent":
        entry["reason"] = str(node.get("stateReason") or "").lower()
        entry["ref"] = _ref(node.get("closer"))
    return entry


def timeline(nodes: list[dict], page: str) -> list[dict]:
    """Returns an issue's timeline, with label changes made together joined into one entry."""
    out: list[dict] = []
    for entry in filter(None, (event(node, page) for node in nodes)):
        last = out[-1] if out else {}
        if (
            entry["kind"] == last.get("kind") == "labels"
            and entry["author"] == last["author"]
            and (entry["at"] or 0) - (last["at"] or 0) <= LABELS_APART_SECONDS
        ):
            last["added"] += entry["added"]
            last["removed"] += entry["removed"]
            continue
        out.append(entry)
    return out


class IssueProvider:
    """One repo's issues."""

    def __init__(self, repo: str) -> None:
        self.repo = repo
        self._lock = threading.Lock()
        # The open issues by number, and the open pull request that closes each one.
        self._rows: dict[int, dict] = {}
        self._links: dict[int, dict] = {}
        # The avatar URL of everyone who opened one of them.
        self._avatars: dict[str, str] = {}
        # Sent back by the page, so an unchanged list is not sent twice. It starts at the
        # clock, so that a restarted board never repeats an earlier one's.
        self._version = int(time.time() * 1000)
        self._reading = False
        # Whether `fresh` was asked for during a read, which then reads everything once it ends.
        self._again = False
        # Whether a pause holds new reads.
        self.blocked = lambda: False
        # Whether every open issue has been read once.
        self._complete = False
        # When every open issue was last read.
        self._full_at = 0.0
        # When the last read ended, well or not, and why it failed.
        self._at = 0.0
        self._error: str | None = None
        self._total = 0
        self._closed = 0
        # Counts this board's own writes. A read that one landed in may hold the old state.
        self._writes = 0
        # The newest `updatedAt` seen, where the next read of changes starts.
        self._since: str | None = None
        # The labels and milestones an issue can get, as (read at, answer with node ids).
        self._options: tuple[float, dict] | None = None
        self._tick_lock = threading.Lock()
        # Each opened issue as (read at, issue).
        self._issues: dict[str, tuple[float, dict]] = {}
        self._watch = ConversationWatch(repo)

    def _ask(self, query: str, **variables: object) -> dict:
        owner, _, name = self.repo.partition("/")
        return _graphql(query, owner=owner, name=name, **variables)["repository"]

    def busy(self) -> bool:
        with self._lock:
            return self._reading

    # -- the open list -------------------------------------------------------

    def listing(self, have: str = "", fresh: bool = False) -> dict:
        """Returns the open issues as held, and starts a read behind it when they are old.

        `have` is the version the page holds, which leaves `issues` out when it is current.
        `fresh` reads every issue again, which also drops a deleted or transferred one.
        """
        with self._lock:
            old = time.time() - self._at >= LIST_TTL_SECONDS
            if self._reading:
                self._again = self._again or fresh
            elif fresh or old:
                stale = time.time() - self._full_at >= FULL_EVERY_SECONDS
                # Without a starting point, a read of changes would page through every closed issue.
                full = fresh or not self._complete or stale or self._since is None
                self._start(full)
            out = {
                "version": str(self._version),
                "reading": self._reading,
                "complete": self._complete,
                "error": self._error,
                "at": self._at or None,
                "total": len(self._rows) if self._complete else self._total,
                "closed": self._closed,
            }
            if have != out["version"]:
                out["issues"] = [
                    {**row, "pull": self._links.get(number)} for number, row in self._rows.items()
                ]
                out["avatars"] = self._avatars
            return out

    def _start(self, full: bool) -> None:
        """Starts a read on its own thread. Needs the lock."""
        self._reading = True
        threading.Thread(target=self._read, args=(full,), daemon=True).start()

    def _read(self, full: bool) -> None:
        """Brings the held list up to date. Runs on its own thread, one at a time."""
        error = None
        writes = self._writes
        try:
            self._read_issues(full)
            links = self._read_links()
            with self._lock:
                if links != self._links:
                    self._links = links
                    self._version += 1
        except ANSWER_ERRORS as exc:
            error = str(exc) or type(exc).__name__
        finally:
            with self._lock:
                self._reading = False
                self._at = time.time() if writes == self._writes else 0.0
                self._error = error
                if self._again:
                    self._again = False
                    if self.blocked():
                        # The first listing after the pause reads every issue instead.
                        self._at = self._full_at = 0.0
                    else:
                        self._start(True)

    def _read_issues(self, full: bool) -> None:
        states = ["OPEN"] if full else ["OPEN", "CLOSED"]
        since = None if full else self._since
        found: dict[int, dict | None] = {}
        newest = self._since or ""
        after = None
        while True:
            answer = self._ask(LIST_QUERY, first=PAGE, after=after, states=states, since=since)
            page = answer["issues"]
            part: dict[int, dict | None] = {}
            for node in _nodes(page):
                part[node["number"]] = to_row(node) if node["state"] == "OPEN" else None
                newest = max(newest, node["updatedAt"])
            # An issue touched between two pages moves up the order and would come twice.
            found = {**part, **found}
            with self._lock:
                # A new dict, since an answer on its way out may still hold the last one.
                self._avatars = {**self._avatars, **avatars(page)}
                self._closed = answer["closed"]["totalCount"]
                if full:
                    self._total = page["totalCount"]
                # The first read shows each page as it lands, since all of them take a while.
                if not self._complete:
                    self._apply(part)
            if not page["pageInfo"]["hasNextPage"]:
                break
            after = page["pageInfo"]["endCursor"]
        with self._lock:
            if full:
                found = {**dict.fromkeys(self._rows), **found}
                self._full_at = time.time()
            self._apply(found)
            self._complete = True
            self._since = newest or None

    def _apply(self, changes: dict[int, dict | None]) -> None:
        """Puts changed rows in and takes closed ones, given as None, out. Needs the lock."""
        rows = {**self._rows, **changes}
        rows = {number: row for number, row in rows.items() if row is not None}
        if rows != self._rows:
            self._rows = rows
            self._version += 1

    def _read_links(self) -> dict[int, dict]:
        """Returns the open pull request that closes each issue, the newest when several do."""
        links: dict[int, dict] = {}
        after = None
        for _ in range(LINKS_PAGES):
            page = self._ask(LINKS_QUERY, after=after)["pullRequests"]
            for pull in _nodes(page):
                ref = _ref({**pull, "__typename": "PullRequest", "state": "OPEN"})
                for issue in _nodes(pull.get("closingIssuesReferences")):
                    # A pull request can close another repo's issue, which may share a number.
                    if f"/{self.repo}/issues/".lower() in str(issue.get("url")).lower():
                        links.setdefault(issue["number"], ref)
            if not page["pageInfo"]["hasNextPage"]:
                break
            after = page["pageInfo"]["endCursor"]
        return links

    # -- closed issues, and one issue ----------------------------------------

    def closed(self, after: str | None) -> dict | None:
        """Returns one page of closed issues, latest touched first, or None on failure."""
        try:
            page = self._ask(
                LIST_QUERY, first=CLOSED_PAGE, after=after, states=["CLOSED"], since=None
            )["issues"]
            info = page["pageInfo"]
            return {
                "issues": [to_row(node) for node in _nodes(page)],
                "avatars": avatars(page),
                "total": page["totalCount"],
                "next": info["endCursor"] if info["hasNextPage"] else None,
            }
        except ANSWER_ERRORS:
            return None

    def issue(self, number: str) -> dict | None:
        """Returns one issue with its description, timeline and links, or None on failure.

        A pull request's number answers only `is_pull`. An issue is cached for as long as
        `ConversationWatch` says it stands. A failure caches nothing.
        """
        now = time.time()
        hit = self._issues.get(number)
        if hit is not None and self._watch.stands(number, hit[0], now):
            return hit[1]
        # Dropped, since the change is reported only once and the read below may fail.
        with self._lock:
            self._issues.pop(number, None)
        writes = self._writes
        page = self._page(number)
        try:
            node = self._ask(ISSUE_QUERY, number=int(number))["issue"]
            if node["__typename"] == "PullRequest":
                return {"is_pull": True}
            out = {
                **to_row(node),
                "description": written(node, page),
                "timeline": timeline(_nodes(node.get("timelineItems")), page),
                "parent": _ref(node.get("parent")),
                "children": _refs(node.get("subIssues")),
                "pulls": _refs(node.get("closedByPullRequestsReferences")),
                "avatars": avatars(node),
            }
        except ANSWER_ERRORS:
            return None
        name_reactors(conversation_texts(out))
        # A read that began before a write may not hold it.
        with self._lock:
            if writes == self._writes:
                self._issues[number] = (now, out)
        return out

    def _page(self, number: str) -> str:
        return f"https://github.com/{self.repo}/issues/{number}"

    def options(self) -> dict:
        """Returns the repo's labels and open milestones, each with its node `id`.

        Cached for OPTIONS_TTL_SECONDS. Raises RuntimeError when GitHub does not answer.
        """
        now = time.time()
        if self._options is not None and now - self._options[0] < OPTIONS_TTL_SECONDS:
            return self._options[1]
        labels: list[dict] = []
        after = None
        try:
            for _ in range(OPTIONS_PAGES):
                answer = self._ask(OPTIONS_QUERY, after=after)
                labels += [{**_label(node), "id": node["id"]} for node in _nodes(answer["labels"])]
                info = answer["labels"]["pageInfo"]
                if not info["hasNextPage"]:
                    break
                after = info["endCursor"]
            found = _nodes(answer["milestones"])
            out = {
                "labels": labels,
                "milestones": [{"id": node["id"], "title": node["title"]} for node in found],
            }
        except (ValueError, KeyError, TypeError) as exc:
            raise RuntimeError("its answer holds no labels") from exc
        self._options = (now, out)
        return out

    # -- writes --------------------------------------------------------------

    def _write(self, number: str, mutation: str, **variables: object) -> None:
        """Runs `mutation` on issue `number`, or raises RuntimeError with GitHub's reason.

        The next reads ask GitHub again, after a failure too, since a write that timed out may
        have landed.
        """
        try:
            found = self._ask(ID_QUERY, number=int(number))["issue"]
            _graphql(mutation, id=found["id"], **variables)
        except (ValueError, KeyError, TypeError) as exc:
            raise RuntimeError("it did not answer with that issue") from exc
        finally:
            with self._lock:
                self._wrote(number)

    def _wrote(self, number: str) -> None:
        """Has the next reads ask GitHub again. Needs the lock."""
        self._at = 0.0
        self._writes += 1
        self._issues.pop(number, None)

    def set_state(self, number: str, reason: str | None) -> None:
        """Closes issue `number` for `reason`, a key of CLOSE_REASONS, or reopens it with None."""
        if reason is None:
            self._write(number, REOPEN_MUTATION)
            return
        self._write(number, CLOSE_MUTATION, reason=CLOSE_REASONS[reason])
        with self._lock:
            self._closed += 1
            self._apply({int(number): None})

    def comment(self, number: str, body: str) -> None:
        """Posts a comment on issue `number`."""
        self._write(number, COMMENT_MUTATION, body=body)

    def set_label(self, number: str, name: str, on: bool) -> None:
        """Puts the label `name` on issue `number`, or takes it off."""
        found = [label["id"] for label in self.options()["labels"] if label["name"] == name]
        if not found:
            raise RuntimeError(f"the repo has no label {name}")
        self._write(number, LABEL_MUTATIONS[on], labels=found)

    def set_milestone(self, number: str, title: str | None) -> None:
        """Puts issue `number` in the milestone `title`, or with None in none.

        The milestone may be closed, since an Undo can put an issue back in one.
        """
        if title is None:
            self._write(number, MILESTONE_MUTATION, milestone=None)
            return
        try:
            nodes = _nodes(self._ask(MILESTONE_QUERY, title=title)["milestones"])
            found = [node["id"] for node in nodes if node["title"] == title]
        except (ValueError, KeyError, TypeError) as exc:
            raise RuntimeError("its answer holds no milestones") from exc
        if not found:
            raise RuntimeError(f"the repo has no milestone {title}")
        self._write(number, MILESTONE_MUTATION, milestone=found[0])

    def _text_write(self, number: str, write: Callable[[str], dict | None]) -> dict | None:
        """Runs `write` with the page of issue `number`, one text write at a time."""
        with self._tick_lock:
            try:
                return write(self._page(number))
            finally:
                with self._lock:
                    self._wrote(number)

    def set_task(
        self, number: str, node_id: str, index: int, checked: bool, digest: str
    ) -> dict | None:
        """Ticks or clears one task box of issue `number` or its comments, as `rewrite_task`."""
        return self._text_write(
            number,
            lambda page: rewrite_task(self.repo, number, page, node_id, index, checked, digest),
        )

    def set_text(
        self, number: str, node_id: str, act: str, digest: str, body: str, reason: str
    ) -> dict | None:
        """Changes issue `number`'s text or one of its comments, as `change_text`."""
        return self._text_write(
            number,
            lambda page: change_text(self.repo, number, page, node_id, act, digest, body, reason),
        )
