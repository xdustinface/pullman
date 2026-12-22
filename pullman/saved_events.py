"""The events of a conversation no agent runs, so the page can draw it without starting one."""

from __future__ import annotations

import contextlib
from pathlib import Path

from . import agents, conversations
from .agent_driver import LogCopy, last_state, log_path, trimmed_history
from .claude_driver import BACKFILL_TURNS, ClaudeSession

# Codex files its commands in a format of its own that can change, so only messages are read.
CODEX_MESSAGES_ONLY = (
    "Codex ran this part in a terminal, so only its messages show here, not its commands."
)


def saved_events(session: str, conversation: str, cwd: Path) -> list[dict]:
    """Returns the events of `session` with the turns of `conversation` its log lacks.

    Nothing is written. The events are trimmed to what a page draws.
    """
    log = LogCopy(log_path(session))
    logged = log.seq
    if agents.of_conversation(conversation) == agents.CODEX:
        _replay_codex(session, log, conversation)
    else:
        ClaudeSession.replay(session, log, conversation, cwd)
    if last_state(log.read()) != "exited":
        log.append(session, "state", {"state": "exited"})
    return trimmed_history(log.read(), logged)


def _replay_codex(session: str, log: LogCopy, conversation: str) -> None:
    """Adds the messages of `conversation` after the last ones `log` holds, as finished turns.

    Only the newest `BACKFILL_TURNS` turns are added.
    """
    said = [
        (e.get("role"), _words(e.get("text"))) for e in log.read() if e.get("type") == "message"
    ]
    messages = []
    with contextlib.suppress(OSError):
        messages = conversations.codex_messages(conversation)
    rows = [(role, _words(text)) for role, text, _ in messages]
    # Two messages in a row, since a short one such as "continue" can come up again.
    held = next(
        (
            i
            for i in range(len(rows), 0, -1)
            if said and rows[max(0, i - 2) : i] == said[-min(i, 2) :]
        ),
        0,
    )
    starts = [i for i, (role, *_) in enumerate(messages) if i >= held and role == "user"]
    if len(starts) > BACKFILL_TURNS:
        held = starts[-BACKFILL_TURNS]
    missed = messages[held:]
    if not missed:
        return
    log.append(session, "notice", {"level": "info", "text": CODEX_MESSAGES_ONLY})
    turn, at = None, None

    def end() -> None:
        if turn is not None:
            stamp = {"at": at} if at is not None else {}
            log.append(session, "turn.end", {"turn": turn, "status": "completed", **stamp})

    for number, (role, text, when) in enumerate(missed, held):
        if role == "user" or turn is None:
            end()
            turn = f"saved-{number}"
        at = when if when is not None else at
        stamp = {"at": at} if at is not None else {}
        item = f"saved-{number}"
        log.append(
            session, "message", {"turn": turn, "item": item, "role": role, "text": text, **stamp}
        )
    end()


def _words(text: object) -> str:
    return " ".join(str(text or "").split())
