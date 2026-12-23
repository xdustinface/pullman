"""Condenses a conversation to what shows whether its work is finished.

That is every message the person sent, what the agent reported at the end of each turn, and how
the pull requests and issues it created stand. Tool calls and their output are left out: they
are most of a transcript, and where secrets show up.
"""

from __future__ import annotations

import contextlib
import re
from dataclasses import dataclass

from . import agents, conversations, opened_prs
from .account_moves import TURN_CLOSED
from .claude_driver import INTERRUPTED

USER = "user"
REPORT = "agent"

# About 20,000 tokens. Reports are cut first, the oldest before the newer ones.
MAX_CHARS = 80_000
MAX_MESSAGE = 6_000
MAX_REPORT = 4_000
# What a report keeps once the digest is too long.
SHORT_REPORT = 300

# Credentials by their shape, and a URL's token, so one pasted into a message stays here.
_SECRET = re.compile(
    r"\b(?:gh[pousr]_|github_pat_|glpat-|xox[abprs]-|sk-|AKIA|AIza)[A-Za-z0-9_-]{12,}"
    r"|(?<=[?&#]token=)[^\s&#)\"'<>]+"
    r"|(?<=Bearer )[A-Za-z0-9._~+/-]{16,}=*"
    r"|-----BEGIN [A-Z ]*PRIVATE KEY-----.*?(?:-----END [A-Z ]*PRIVATE KEY-----|\Z)",
    re.DOTALL,
)
# The digest sits inside this tag, so no text in it may open or close one.
_TAG = re.compile(r"<(?=/?session\b)", re.IGNORECASE)
_COMMENT = re.compile(r"<!--.*?-->", re.DOTALL)

# How a state of `GitHubPRProvider.outcomes` reads.
_STATES = {
    "open": "open",
    "draft": "a draft",
    "merged": "merged",
    "closed": "closed without merging",
    "issue_open": "open",
    "issue_completed": "closed as done",
    "issue_skipped": "closed as not planned",
}


@dataclass(frozen=True)
class Digest:
    text: str
    # What GitHub itself says is unfinished, each a `kind` and a `what`.
    open_work: tuple[dict, ...]


def build(cids: list[str], github=None) -> Digest | None:
    """Returns the digest of the conversations `cids`, oldest first, or None when nobody typed.

    The last one is the one in use, and OSError is raised when it cannot be read. The ones it
    replaced may be gone. `github` is the board's `GitHubPRProvider`, or None without one.
    """
    said = []
    for cid in cids[:-1]:
        with contextlib.suppress(OSError):
            said += exchange(cid)
    said += exchange(cids[-1])
    if not any(role == USER for role, _ in said):
        return None
    lines, open_work = _github(cids, github) if github is not None else ([], [])
    parts = _fit([(role, _clean(text)) for role, text in said])
    if lines:
        parts.append(_clean("[pull requests and issues it created]\n" + "\n".join(lines)))
    return Digest("<session>\n" + "\n\n".join(parts) + "\n</session>", tuple(open_work))


def exchange(cid: str, ended_only: bool = False) -> list[tuple[str, str]]:
    """Returns what the person said and what the agent reported at the end of each turn.

    With `ended_only`, a Claude turn still running reports nothing, and one that ended
    without words, on a final API error or by an interrupt reports "". Raises OSError when the
    transcript cannot be read.
    """
    if agents.of_conversation(cid) == agents.CODEX:
        said = []
        for role, text, _ in conversations.codex_messages(cid):
            if role == "user":
                said.append((USER, text))
            elif said and said[-1][0] == REPORT:
                said[-1] = (REPORT, text)
            else:
                said.append((REPORT, text))
        return said
    return _claude_exchange(cid, ended_only)


def _claude_exchange(cid: str, ended_only: bool) -> list[tuple[str, str]]:
    said: list[tuple[str, str]] = []
    # The agent's newest words in a turn that has not ended, and its unanswered questions.
    unclosed = ""
    asked: dict[str, str] = {}
    # Whether the newest turn ended, also when its last record holds no text.
    closed = False
    for rec in conversations.records(cid):
        if rec.get("isSidechain"):
            continue
        message = rec.get("message")
        if rec.get("type") == "assistant" and isinstance(message, dict):
            closed = message.get("stop_reason") in TURN_CLOSED
        # An API error that cut a response off carries "tool_use", and the turn goes on.
        if rec.get("isApiErrorMessage"):
            continue
        sent = opened_prs.sent_mid_turn(rec)
        text = opened_prs.typed(sent or rec)
        if text:
            if unclosed and not sent:
                said.append((REPORT, unclosed))
                unclosed = ""
            elif ended_only and not sent and said and said[-1][0] == USER:
                said.append((REPORT, ""))
            said.append((USER, text))
            closed = False
            continue
        content = message.get("content") if isinstance(message, dict) else None
        for block in content if isinstance(content, list) else []:
            if not isinstance(block, dict):
                continue
            if block.get("type") == "tool_use" and block.get("name") == "AskUserQuestion":
                asked[str(block.get("id"))] = _questions(block.get("input"))
            elif (
                block.get("type") == "tool_result"
                and asked.pop(str(block.get("tool_use_id")), None) is not None
            ):
                said += [(USER, answer) for answer in _answers(rec.get("toolUseResult"))]
        role, text = conversations.entry_text(rec) or ("", "")
        if role != "assistant":
            if text.startswith(INTERRUPTED):
                closed = True
            continue
        if message.get("stop_reason") in TURN_CLOSED:
            said.append((REPORT, text))
            unclosed = ""
        else:
            unclosed = text
    if ended_only:
        # Only here, since a textless record can carry the stop reason just before the text does.
        if closed and said and said[-1][0] == USER:
            said.append((REPORT, ""))
        return said
    if unclosed:
        said.append((REPORT, unclosed))
    said += [(REPORT, f"Asked the user, with no answer yet: {q}") for q in asked.values() if q]
    return said


def _questions(asked: object) -> str:
    listed = asked.get("questions") if isinstance(asked, dict) else None
    return "\n".join(
        str(q["question"])
        for q in (listed if isinstance(listed, list) else [])
        if isinstance(q, dict) and q.get("question")
    )


def _answers(result: object) -> list[str]:
    answers = result.get("answers") if isinstance(result, dict) else None
    if not isinstance(answers, dict):
        return []
    return [f"Asked: {question}\nAnswered: {answer}" for question, answer in answers.items()]


def without_secrets(text: str) -> str:
    """Returns `text` with everything shaped like a known credential left out."""
    return _SECRET.sub("[secret left out]", text)


def _clean(text: str) -> str:
    return _TAG.sub("‹", without_secrets(text))


def _cut(text: str, limit: int) -> str:
    """Returns `text` with its middle left out when it is longer than `limit`, and says so."""
    if len(text) <= limit:
        return text
    head = limit * 2 // 3
    tail = limit - head
    return f"{text[:head]}\n[{len(text) - limit} characters left out]\n{text[-tail:]}"


def _fit(said: list[tuple[str, str]]) -> list[str]:
    """Returns each message under its speaker's name, within `MAX_CHARS` together."""
    parts = [(role, _cut(text, MAX_MESSAGE if role == USER else MAX_REPORT)) for role, text in said]
    size = sum(len(text) for _, text in parts)
    for i, (role, text) in enumerate(parts):
        if size <= MAX_CHARS:
            break
        if role == REPORT:
            parts[i] = (role, _cut(text, SHORT_REPORT))
            size -= len(text) - len(parts[i][1])
    # The first message stays, since it says what the work is.
    first, rest = parts[0], parts[1:]
    dropped = 0
    while size > MAX_CHARS and len(rest) > 1:
        size -= len(rest.pop(0)[1])
        dropped += 1
    out = [f"[{role}]\n{text}" for role, text in (first, *rest)]
    if dropped:
        out.insert(1, f"[{dropped} earlier messages left out]")
    return out


def _github(cids: list[str], github) -> tuple[list[str], list[dict]]:
    """Returns a line per pull request and issue the conversations created, and what is open."""
    repo = github.cfg.repo
    found = opened_prs.created(cids, repo)
    if not found:
        return [], []
    held = github.outcomes(sorted(found, key=int))
    ours = [n for n in found if n not in held or n in opened_prs.opened_by(found, held)]
    closes = re.compile(
        rf"\b(?:close[sd]?|fix(?:e[sd])?|resolve[sd]?):?\s+(?:{re.escape(repo)})?#(\d+)\b",
        re.IGNORECASE,
    )
    named = {
        n: list(dict.fromkeys(closes.findall(_COMMENT.sub("", held[n]["body"]))))
        for n in ours
        if held.get(n)
    }
    missing = sorted({i for issues in named.values() for i in issues} - held.keys(), key=int)
    held = {**held, **(github.outcomes(missing) if missing else {})}
    lines, open_work = [], []
    for number in sorted(ours, key=int):
        it = held.get(number)
        if not it:
            lines.append(f"#{number}: GitHub did not say how it stands")
            what = f"GitHub did not say whether #{number} is finished"
            open_work.append({"kind": "unverified", "what": what})
            continue
        issue = it["state"].startswith("issue_")
        line = f"{'issue' if issue else 'pull request'} #{number} {it['title']!r}"
        line += f" is {_STATES.get(it['state'], it['state'])}"
        for i in named.get(number, []):
            state = (held.get(i) or {}).get("state", "")
            line += f", says it closes #{i} ({_STATES.get(state, 'state unknown')})"
            if it["state"] == "merged" and i not in held:
                what = f"GitHub did not say whether #{i} is finished, though #{number} closes it"
                open_work.append({"kind": "unverified", "what": what})
            if it["state"] == "merged" and state == "issue_open":
                what = f"#{i} is still open, though #{number} says it closes it: "
                open_work.append({"kind": "open-issue", "what": what + held[i]["title"]})
        lines.append(line)
        if it["state"] in ("open", "draft"):
            what = f"#{number} is {'a draft' if it['state'] == 'draft' else 'open'}: {it['title']}"
            open_work.append({"kind": "open-pr", "what": what})
    return lines, open_work
