"""File references shared in a conversation. Reading them never opens the files they name."""

from __future__ import annotations

import contextlib
import json
import re
import threading
from dataclasses import dataclass, field
from functools import lru_cache
from pathlib import Path
from urllib.parse import unquote

from . import agents, conversations, opened_prs, session_outputs

# Only uploads in prompts and deliberate links to deliverables in replies. Paths in
# commands, tool output, and lists of edited source files would swamp both.
_DROP = re.compile(r"""(?:^|[\s'"`(])((?:~?/)[^\s'"`<>]*?/drops/\d+-[0-9a-f]{8}/[\w.-]*\w)""")
_LINK = re.compile(r"\]\(<?(?:file://(?:localhost)?)?((?:~/|/(?!/))[^<>\n)]+)>?\)")
_OUTPUT = re.compile(
    r"\.(?:md|html?|pdf|txt|log|csv|xlsx?|docx?|pptx?|zip|tar|gz|png|jpe?g|gif|webp|svg|mp4|mov|"
    r"apk|aab|ipa|xcarchive|app|dmg|pkg|exe|msi|appimage|deb|rpm|sig|sha256)$",
    re.I,
)


@dataclass
class _Index:
    offset: int = 0
    turn: int = 0
    paths: list[tuple[int, str, str]] = field(default_factory=list)
    lock: threading.Lock = field(default_factory=threading.Lock)

    def add(self, obj: dict, codex: bool) -> None:
        if codex:
            payload = obj.get("payload") or {}
            if isinstance(payload, dict) and payload.get("type") == "thread_rolled_back":
                self.turn = max(0, self.turn - max(0, int(payload["num_turns"])))
                self.paths = [row for row in self.paths if row[0] <= self.turn]
                return
            entry = conversations.codex_entry(obj)
        else:
            if obj.get("isSidechain") or obj.get("isCompactSummary"):
                return
            entry = conversations.entry_text(opened_prs.sent_mid_turn(obj) or obj)
        if not entry:
            return
        role, text = entry
        if role == "user":
            self.turn += 1
            paths = _DROP.findall(text)
        else:
            paths = [unquote(p.split("#", 1)[0]) for p in _LINK.findall(text)]
            paths = [p for p in paths if _OUTPUT.search(p)]
        for path in paths:
            if len(path) <= 4096 and not session_outputs.has_control_character(path):
                self.paths.append((self.turn, path, role))


# No sidecar on disk. Reopening a panel or refreshing it while a turn runs reads
# only the new complete records. A replaced transcript gets its own index.
@lru_cache(maxsize=128)
def _index(_path: Path, _inode: int) -> _Index:
    return _Index()


def read(cid: str) -> list[tuple[str, str]]:
    """Return (path, speaker) pairs, newest first, from the main transcript only."""
    path = conversations.transcript(cid)
    if path is None:
        return []
    codex = agents.of_conversation(cid) == agents.CODEX
    try:
        stat = path.stat()
        held = _index(path, stat.st_ino)
        with held.lock, path.open("rb") as stream:
            if stream.seek(0, 2) < held.offset:
                held.paths.clear()
                held.turn = held.offset = 0
            stream.seek(held.offset)
            for line in stream:
                if not line.endswith(b"\n"):
                    break
                held.offset += len(line)
                # Most of a transcript is tool calls and results.
                if not any(
                    tag in line for tag in (b"/drops/", b"](", b"thread_rolled_back", b'"user"')
                ):
                    continue
                with contextlib.suppress(ValueError, TypeError, AttributeError, KeyError):
                    obj = json.loads(line)
                    if isinstance(obj, dict):
                        held.add(obj, codex)
            return list(dict.fromkeys((p, role) for _, p, role in reversed(held.paths)))
    except OSError:
        return []
