"""What a task card says about its session: its last words, its model, when it was used and how
big it is."""

from __future__ import annotations

from pathlib import Path

from . import agents, conversations, digest, opened_prs, sessions, workflow
from .agent_driver import log_path, said_last_turn
from .antigravity_driver import conversation_missing
from .providers import UnreadableState

# A card shows two lines of the reply.
SAID_MAX = 300

# Each conversation's last words, context, model and effort, with the transcript size they were
# read at.
_READ: dict[str, tuple[int, str, int | None, str | None, str | None]] = {}


def read(cards: list[dict]) -> dict[str, dict]:
    """Returns the facts of each card whose session's conversation is known, by todo id.

    `said` is the first paragraph of the agent's last reply, `at` when the session last wrote,
    to the minute, and `context` the tokens its conversation holds. `model` is the model that
    last answered and `effort` its level, or None before the first reply, and `agent` the agent it
    runs on.
    `subagents`, `turns` and `files` are counts, and `answered_at` is when the person last
    answered it. A conversation with no transcript on this machine is only `gone`. One that
    Antigravity no longer has is `gone` beside its other facts.
    """
    try:
        counts = opened_prs.counts()
    except UnreadableState:
        counts = {}
    out = {}
    for card in cards:
        card_id = str(card["id"])
        try:
            cid = workflow.claude_id(card_id, sessions.WORK_KIND)
        except UnreadableState:
            continue
        if not card.get("session") or not cid:
            continue
        if agents.of_conversation(cid) == agents.ANTIGRAVITY:
            # ACP keeps its own history. Pullman has the messages in the session log.
            name = sessions.session_name(card_id, sessions.WORK_KIND)
            path = log_path(name)
            try:
                at = path.stat().st_mtime
            except OSError:
                at = 0
            out[card_id] = {
                "agent": agents.ANTIGRAVITY,
                "model": agents.NEON,
                "at": at // 60 * 60,
                "said": headline(said_last_turn(path)),
                "gone": conversation_missing(name, cid),
                **counts.get(card_id, {}),
            }
            continue
        files = conversations.transcript_files(cid)
        # `transcript_files` still returns a path it found earlier after the file was deleted.
        if not files or not files[0].is_file():
            out[card_id] = {"gone": True}
            continue
        said, context, model, effort = _last_reply(cid, files[0])
        out[card_id] = {
            "said": said,
            "context": context,
            "agent": agents.of_conversation(cid),
            "model": model,
            "effort": effort,
            # The page draws everything again when a fact changes, so not for every second.
            "at": (conversations.last_written(cid) or 0) // 60 * 60,
            # A background workflow keeps its `journal.jsonl` beside its subagents' transcripts.
            "subagents": sum(f.match("agent-*.jsonl") for f in files[1:]),
            **counts.get(card_id, {}),
        }
    return out


def _last_reply(cid: str, path: Path) -> tuple[str, int | None, str | None, str | None]:
    try:
        size = path.stat().st_size
    except OSError:
        return "", None, None, None
    held = _READ.get(cid)
    if held is None or held[0] != size:
        held = (
            size,
            headline(conversations.last_reply(cid)),
            conversations.context_tokens(cid),
            *conversations.last_answered(cid),
        )
        _READ[cid] = held
    return held[1:]


def headline(reply: str) -> str:
    """Returns the first paragraph of a reply on one line, without secrets or a heading above it."""
    body = "\n".join(
        "" if conversations.MD_HEADING.match(line) else line for line in reply.split("\n")
    )
    said = next((" ".join(p.split()) for p in body.split("\n\n") if p.strip()), "")
    # A token cut in two would no longer look like one.
    said = digest.without_secrets(said)
    return said if len(said) <= SAID_MAX else said[:SAID_MAX].rstrip() + "…"
