"""Reads the pull request a session reports working on, from its label file.

A `/pr` run started from a todo is keyed by the todo id, and nothing re-keys the session once it
opens a pull request. An external tool writes a label file per conversation id whose `pr=` field
links the two. That file is not a promised interface, so every failure reads as "no label".
"""

from __future__ import annotations

import re
from pathlib import Path

from . import sessions, work_stage, workflow
from .providers import UnreadableState

# Where the external label tool writes one file per conversation id. A module global so a test
# can point it at its own directory.
LABELS_DIR = Path.home() / ".claude" / "session-labels"

# `pr=` may list several numbers, comma-separated, each with or without `#`.
_PR_RE = re.compile(r"(?<!\d)([1-9]\d{0,6})\b")
# A label is a few short lines. Anything larger is something else left at that path.
MAX_BYTES = 4096


def _field(conversation_id: str, key: str) -> str:
    if not conversation_id or "/" in conversation_id or conversation_id in (".", ".."):
        return ""
    try:
        raw = (LABELS_DIR / conversation_id).read_bytes()[:MAX_BYTES].decode("utf-8", "replace")
    except OSError:
        return ""
    for line in raw.splitlines():
        name, sep, value = line.partition("=")
        if sep and name.strip() == key:
            return value.strip()
    return ""


def pull_requests(conversation_id: str) -> list[str]:
    """Returns the pull request numbers this conversation's label names, possibly none.

    None is normal until the run opens a pull request. Never guess one from the topic or branch:
    a session claiming the wrong pull request is worse than one claiming none.
    """
    return _PR_RE.findall(_field(conversation_id, "pr"))


def branch(conversation_id: str) -> str:
    """Returns the branch this conversation's label names, or empty.

    The fallback for a run that labelled its branch but never its `pr`. Only usable as an exact
    match.
    """
    return _field(conversation_id, "branch")


def work_branch(card: dict) -> str:
    """Returns the branch the work card's session works on, or empty.

    The branch of a stamped run wins until that run stops. After that the session's label
    wins, since the session may have moved on to another branch without stamping it.
    """
    if not card.get("session"):
        return ""
    stamp = work_stage.stamped(str(card.get("id") or ""))
    stamped = str(stamp.get("branch") or "")
    if stamped and not stamp.get("stop"):
        return stamped
    try:
        cid = workflow.claude_id(str(card.get("id") or ""), sessions.WORK_KIND)
    except UnreadableState:
        return stamped
    return branch(cid or "") or stamped
