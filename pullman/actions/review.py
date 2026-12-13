"""Writing to a pull request on GitHub from the PR view: comments, replies, resolves and reviews.

Every field is checked before `gh` is asked, since each one reaches its argv or its input.
"""

from __future__ import annotations

import re
from functools import partial

from ..providers.github import REVIEW_EVENTS, GitHubPRProvider
from .common import ActionError

# A GraphQL node id, such as `PRRT_kwDOAbc123`.
THREAD_RE = re.compile(r"^[A-Za-z0-9_=-]{1,128}$")
SHA_RE = re.compile(r"^[0-9a-f]{7,40}$")
SIDES = ("LEFT", "RIGHT")
LINE_RE = re.compile(r"^[1-9][0-9]{0,6}$")


def body(payload: dict, required: bool = True) -> str:
    """Returns the text to post, or raises ActionError when it is empty and `required`."""
    text = str(payload.get("body") or "")
    if required and not text.strip():
        raise ActionError("the comment is empty")
    return text if text.strip() else ""


def thread(payload: dict) -> str:
    """Returns the review thread named, or raises ActionError."""
    value = str(payload.get("thread") or "")
    if not THREAD_RE.match(value):
        raise ActionError("thread must be a review thread id")
    return value


def head(payload: dict, required: bool = True) -> str:
    """Returns the commit the page read the diff at, or "" when it sent none and need not."""
    value = str(payload.get("head") or "")
    if (value or required) and not SHA_RE.match(value):
        raise ActionError("head must be a commit sha")
    return value


def line_comment(raw: object) -> dict:
    """Returns one comment on a diff line as `path`, `line`, `side` and `body`."""
    if not isinstance(raw, dict):
        raise ActionError("a line comment must be an object")
    path = str(raw.get("path") or "")
    if not path:
        raise ActionError("no file was named")
    line = str(raw.get("line") if raw.get("line") is not None else "")
    if not LINE_RE.match(line):
        raise ActionError("line must be a line number")
    side = raw.get("side")
    if side not in SIDES:
        raise ActionError("side must be LEFT or RIGHT")
    return {"path": path, "line": int(line), "side": side, "body": body(raw)}


def review_write(github: GitHubPRProvider, kind: str, number: str, payload: dict) -> None:
    """Checks `payload` for a write of `kind`, then makes it on pull request `number`.

    Raises ActionError when a field is wrong, or with GitHub's reason when it refuses.
    """
    if kind == "comment":
        write, what = partial(github.comment, number, body(payload)), "post the comment"
    elif kind == "reply":
        write = partial(github.reply, number, thread(payload), body(payload))
        what = "post the reply"
    elif kind == "resolve":
        on = bool(payload.get("resolved"))
        write = partial(github.resolve, number, thread(payload), on)
        what = "resolve the conversation" if on else "unresolve the conversation"
    elif kind == "line-comment":
        c = line_comment(payload)
        write = partial(
            github.line_comment, number, head(payload), c["path"], c["line"], c["side"], c["body"]
        )
        what = "post the comment"
    elif kind == "review":
        event = payload.get("event")
        if event not in REVIEW_EVENTS:
            raise ActionError("event must be COMMENT, APPROVE or REQUEST_CHANGES")
        raw = payload.get("comments") or []
        if not isinstance(raw, list):
            raise ActionError("comments must be a list")
        comments = [line_comment(c) for c in raw]
        # GitHub takes an approval alone, but any other review needs something to say.
        text = body(payload, required=event != "APPROVE" and not comments)
        sha = head(payload, required=bool(comments))
        write = partial(github.submit_review, number, sha, event, text, comments)
        what = "submit the review"
    else:
        raise ActionError(f"no such write: {kind}")
    try:
        write()
    except RuntimeError as exc:
        raise ActionError(f"GitHub did not {what}: {exc}", 502) from exc
