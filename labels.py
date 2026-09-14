"""What a session's own Claude says it is working on.

The board keys a session by the thing it was opened for, and for a `/pr` run
started from the todo list that thing is a todo id — there is no pull request
yet, which is the whole point of the card. When the run later opens one,
nothing re-keys the session, so the pull request's card looks at
`patchly-pr-<n>-*`, finds nothing, and reports no session at all while
`patchly-work-<id>` sits beside it doing the work. That is the single largest
source of a card disagreeing with its session.

The link already exists and nobody was reading it. Every workflow command
labels its own session through `~/.claude/scripts/session-label.sh`, which
writes `~/.claude/session-labels/<conversation-id>` — and `/pr` sets `pr=` in
it the moment `gh pr create` returns. The board already remembers each
session's conversation id (`workflow.claude_id`), because that is what lets an
evicted session be resumed. So the two halves meet here: conversation id in,
pull request numbers out.

Read-only and best-effort by design. This is another tool's bookkeeping, not an
interface it promises, so every failure answers "nothing said" and leaves the
board exactly where it was before this module existed — a session attributed to
no pull request, which is the old behaviour rather than a wrong one.
"""

from __future__ import annotations

import re
from pathlib import Path

# Where session-label.sh files its labels. A module global rather than a
# constant so a test can point it at a directory it wrote itself, instead of
# depending on whatever the operator's own sessions happen to be doing.
LABELS_DIR = Path.home() / ".claude" / "session-labels"

# The file is `key=value` lines, and the value may name several pull requests
# comma-separated. Matched by shape rather than split on commas alone, so the
# `#` the writer includes is optional and stray spacing costs nothing.
_PR_RE = re.compile(r"#?(\d{1,7})\b")
# A label is four short lines. Anything appreciably larger is not one, and
# reading it would be reading whatever else has been left at that path.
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
    """The pull request numbers this conversation says it is working on.

    A list because the label allows several, and empty whenever there is no
    label, no `pr` field, or nothing number-shaped in it — which is the normal
    state for most of a `/pr` run, since the field stays empty until a pull
    request actually exists. Never invent one from the topic or the branch: a
    session claiming the wrong pull request is worse than one claiming none.
    """
    return _PR_RE.findall(_field(conversation_id, "pr"))


def branch(conversation_id: str) -> str:
    """The branch this conversation says it is working on, or empty.

    The fallback for the pull request above, and only ever usable as an exact
    match: a `/pr` run labels its branch the moment the worktree exists and its
    pull request only once `gh pr create` returns, so a run that drops the
    second call leaves a session that plainly belongs to a pull request on the
    board with nothing joining the two. The branch is what both of them already
    know.
    """
    return _field(conversation_id, "branch")
