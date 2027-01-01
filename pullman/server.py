"""The loopback HTTP surface, guarded as a privileged local surface.

Guards, in order:

1. `Host` must name a loopback address and the bound port, which blocks DNS rebinding.
2. Every request carries the board token, or the session cookie derived from it.
3. A POST must be `application/json`, which a cross-origin form cannot send without
   a preflight the board never answers.
4. A POST that carries an `Origin` must carry this board's own.

No CORS header is ever sent.
"""

from __future__ import annotations

import base64
import contextlib
import errno
import hashlib
import hmac
import io
import json
import os
import re
import secrets
import shlex
import threading
import time
import traceback
from collections.abc import Callable
from dataclasses import replace
from functools import partial
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import BinaryIO, ClassVar
from urllib.parse import parse_qs, urlencode, urlparse

from . import (
    account_moves,
    account_watch,
    adbpair,
    agents,
    artifacts,
    attention,
    backends,
    backlog,
    code_restart,
    config,
    config_editor,
    conversations,
    coordinator,
    drivers,
    efforts,
    error_retry,
    features,
    labels,
    merge_check,
    pause,
    restart,
    session_outputs,
    sessions,
    settings,
    state,
    terminals,
    todos,
    trunkred,
    workflow,
    workflow_poll,
)
from .account_mover import REASK_PROMPT
from .actions import categories, claude, claude_levels, merged_worktrees, titles, whats_left
from .actions.accounts import account_action, take_host_switch
from .actions.buttons import run_button
from .actions.categories import categories_action
from .actions.claude import (
    consume_fresh,
    conversation_age,
    driver_mode,
    is_fresh,
    opening_mode,
    saved_conversation,
)
from .actions.common import ActionError, ActionResult, PermanentRefusal, pr_number
from .actions.desktop import (
    attach_terminal,
    clipboard_files,
    open_in_editor,
    reveal_path,
    set_clipboard,
    store_upload,
)
from .actions.gate import start_gate
from .actions.pr_sessions import (
    RESUMABLE_KINDS,
    ask_converge_again,
    dismiss_sessions,
    keep_settings,
    live_sessions,
    park_sessions,
    session_action,
    session_ended,
    switch_view,
)
from .actions.preferences import settings_action
from .actions.questions import ask_action
from .actions.queue import reprioritize
from .actions.review import THREAD_RE, review_write
from .actions.review import body as comment_body
from .actions.runs import list_devices, start_run, stop_run
from .actions.work import (
    BacklogAutosend,
    backlog_action,
    backlog_subject,
    handover,
    todo_action,
)
from .agent_driver import (
    AgentError,
    LiveTail,
    code_changed,
    earlier_history,
    log_path,
    logged_output,
    recent_start,
    trimmed_history,
)
from .commits import (
    HISTORY_LIMIT,
    SHA,
    HistoryTimeout,
    HistoryTooLarge,
    branch_history,
    commit_files,
    has_commit,
    history_budget,
    history_slot,
    history_tip,
    project_name,
    target_tip,
)
from .ghbody import IMAGE_HOSTS
from .model import find_pull
from .providers import ReadBusy, UnreadableState, file_stamp, run
from .providers.github import (
    HIDE_REASONS,
    MENTION_TYPED,
    PULL_FILTERS,
    PULL_LIST_PAGE,
    REACTIONS,
    REF,
    REFS_MAX,
    SEARCH_CAP,
)
from .providers.issues import CLOSE_REASONS
from .providers.worktrees import local_branch
from .saved_events import saved_events
from .snapshot import Board

TOKEN_HEADER = "X-Board-Token"  # noqa: S105 - a header name, not a secret
TOKEN_PARAM = "t"  # noqa: S105 - a query parameter name, not a secret
# The desktop app opens its first page with its key in this parameter.
APP_PARAM = "app"
# Never a board's cookie name, which holds no hyphen.
APP_COOKIE = "pullman-app"
# Several times per waiter poll, so the board takes a freed lane before a queued
# build that re-checks every few seconds claims it.
LANE_CAP_TICK_SECONDS = 0.25
# Past the kill's own deadline, so a view waits out any move that recreates its session.
MOVE_ATTACH_WAIT = 15.0
# How long a key waits for a pty attached on its behalf to print.
INPUT_ATTACH_WAIT = 1.0
MAX_BODY_BYTES = 64 * 1024
# Fits a moved task card: its prompt and a full queue of the longest prompts, sent in one request.
MAX_CARD_BYTES = 8 * 1024 * 1024
# Below the body cap, so an oversized paste gets its own refusal message.
MAX_PASTE_CHARS = 32 * 1024
# How often an agent's event stream rereads its log without being woken, and how long it stays
# silent before it writes a heartbeat, which is how it notices a closed tab.
AGENT_POLL_SECONDS = 1.0
AGENT_HEARTBEAT_SECONDS = 15.0
# The page's commands that answer a person, after which the session is no longer waiting.
AGENT_ANSWERS = ("send", "steer", "approve")
WEB = Path(__file__).resolve().parent / "web"
PAGE = WEB / "index.html"
# The only suffixes served from `web/`. Not `mimetypes`, which reads system tables
# that may give a wrong type, and under `nosniff` a mistyped script does not run.
ASSET_TYPES = {
    ".css": "text/css; charset=utf-8",
    ".js": "text/javascript; charset=utf-8",
}
ASSET_DIRS = ("", "js", "vendor")
# The pictures a prompt can show. No SVG, which can carry script. Only WebKit shows HEIC
# and TIFF, and the page falls back to an icon in any other browser.
DROP_IMAGE_TYPES = {
    ".png": "image/png",
    ".jpg": "image/jpeg",
    ".jpeg": "image/jpeg",
    ".gif": "image/gif",
    ".webp": "image/webp",
    ".heic": "image/heic",
    ".heif": "image/heif",
    ".tif": "image/tiff",
    ".tiff": "image/tiff",
}
# What a pull request's file is shown as. An SVG can carry script, so it gets `FILE_POLICY`.
PREVIEW_TYPES = {
    **DROP_IMAGE_TYPES,
    ".avif": "image/avif",
    ".bmp": "image/bmp",
    ".ico": "image/x-icon",
    ".svg": "image/svg+xml",
    ".mp4": "video/mp4",
    ".m4v": "video/mp4",
    ".mov": "video/quicktime",
    ".webm": "video/webm",
    ".pdf": "application/pdf",
}
_TEXT = "text/plain; charset=utf-8"
# What the Artifacts panel's files are shown as. Any other file is a text or not shown at all.
# A page runs no script under `FILE_POLICY`.
ARTIFACT_TYPES = {
    **PREVIEW_TYPES,
    ".html": "text/html; charset=utf-8",
    ".htm": "text/html; charset=utf-8",
}
# How much of a file is read to tell a text from binary data.
TEXT_PROBE_BYTES = 8192
SEND_CHUNK = 256 * 1024
# Keeps a file opened by its address from running script or loading anything. Chrome does not
# draw a PDF under it, so a PDF, which its viewer isolates, is only kept out of other sites.
FILE_POLICY = (
    "sandbox; default-src 'none'; style-src 'unsafe-inline'; img-src data:; font-src data:; "
    "frame-ancestors 'self'"
)
PDF_POLICY = "frame-ancestors 'self'"
BYTE_RANGE = re.compile(r"bytes=(\d{0,20})-(\d{0,20})")
# Inline style stays allowed: the page and xterm.js set `style` attributes and
# xterm injects `<style>`.
CONTENT_SECURITY_POLICY = (
    "default-src 'self'; script-src 'self'; style-src 'self' 'unsafe-inline'; "
    f"img-src 'self' {' '.join(f'https://{host}' for host in IMAGE_HOSTS)}; "
    "connect-src 'self'; object-src 'none'; base-uri 'none'; "
    "form-action 'none'; frame-ancestors 'none'"
)


def project_css(cfg) -> str:
    """Returns the project's accent and `[theme]` tokens as a stylesheet, one rule per theme.

    The day rule leaves the night theme alone, so a token only day sets never shows at night.
    An accent the config leaves out is left out here too, so the palette's own shows.
    """
    rules = []
    for selector, accent, tokens in (
        (':root:not([data-theme="night"])', cfg.accent_day, cfg.theme.day),
        (':root[data-theme="night"]', cfg.accent_night, cfg.theme.night),
    ):
        chosen = [*tokens, ("accent", accent)] if accent else list(tokens)
        if chosen:
            body = "".join(f"  --{name}: {value};\n" for name, value in chosen)
            rules.append(f"{selector} {{\n{body}}}\n")
    return "".join(rules)


def byte_range(header: str | None, size: int) -> tuple[int, int] | None:
    """Returns where the range a `Range` header asks for starts and ends in `size` bytes.

    The start is not below the end for a range outside the file. None for no range, several
    or a malformed one, which are answered with the whole file.
    """
    asked = BYTE_RANGE.fullmatch(header or "")
    if asked is None or asked[0] == "bytes=-":
        return None
    first, last = asked.groups()
    if not first:
        return max(0, size - int(last)), size
    if last and int(last) < int(first):
        return None
    return int(first), min(size, int(last) + 1) if last else size


def artifact_files(query: dict) -> list[dict]:
    """Returns the files shared in the pull requests and work cards `query` names."""
    prs = dict.fromkeys(pr_number(n) for n in query.get("pr", []))
    work = set(query.get("work", []))
    saved = session_outputs.pr_kinds() if prs else {}
    sources = [
        ("pr", number, dict.fromkeys((*RESUMABLE_KINDS, *saved.get(number, ())))) for number in prs
    ]
    if work:
        sources.extend(
            ("work", card["id"], (sessions.WORK_KIND,))
            for card in todos.load()
            if card["id"] in work and card.get("session")
        )
    files = []
    for source, key, kinds in sources:
        for kind in kinds:
            name = sessions.session_name(key, kind)
            files.extend({source: key, "kind": kind, **f} for f in session_outputs.outputs(name))
            cid = workflow.claude_id(key, kind)
            if cid:
                files.extend(
                    {source: key, "path": path, "role": role} for path, role in artifacts.read(cid)
                )
    return files


def page_version() -> str:
    """Returns a fingerprint of the page and its assets from their `file_stamp`s."""
    stamps = [f"{p.name}:{s}" for p in sorted(_page_files()) if (s := file_stamp(p))]
    if not stamps:
        return "0"
    return hashlib.sha256("|".join(stamps).encode("utf-8")).hexdigest()[:16]


def _page_files() -> list[Path]:
    found = [PAGE]
    for sub in ASSET_DIRS:
        folder = WEB / sub
        with contextlib.suppress(OSError):
            found += [p for p in folder.iterdir() if p.suffix in ASSET_TYPES and p.is_file()]
    return found


def _without_panel_stamps(value):
    """Returns `value` without each panel envelope's `ts` and `stale` fields.

    Only the envelope, which alone has both `name` and `present`. The same fields
    nested inside a panel are data the page draws.
    """
    if isinstance(value, dict):
        panel = "name" in value and "present" in value
        drop = {"ts", "stale"} if panel else set()
        return {k: _without_panel_stamps(v) for k, v in value.items() if k not in drop}
    if isinstance(value, list):
        return [_without_panel_stamps(v) for v in value]
    return value


def content_version(state: dict) -> str:
    """Returns a fingerprint of the board state without the panels' freshness stamps.

    The ETag covers the stamps, which change on nearly every poll. This value tells
    the page whether anything it draws changed, so it can repaint the stamps alone.
    """
    stripped = _without_panel_stamps(state)
    body = json.dumps(stripped, separators=(",", ":"), sort_keys=True).encode("utf-8")
    return hashlib.sha256(body).hexdigest()[:32]


class LocalServer(ThreadingHTTPServer):
    """A threading server on loopback that carries the token and the cookie derived from it."""

    daemon_threads = True
    allow_reuse_address = True

    def __init__(
        self,
        address: tuple[str, int],
        handler: type[BoardHandler],
        name: str,
        token: str,
        once: bool = False,
    ) -> None:
        # Before binding, since a refused bind calls `server_close`.
        self.closed = threading.Event()
        super().__init__(address, handler)
        self.token = token
        self.once = once
        self.served = threading.Event()
        # The argv to exec once the server stops, and what it runs.
        self.restart: tuple[list[str], str] | None = None
        self.restart_lock = threading.Lock()
        # The cookie value is derived from the token, so the token never leaves in a
        # cookie, and a stable token keeps a bookmark working across restarts.
        self.session = hmac.new(
            token.encode("utf-8"), b"pullman-session", hashlib.sha256
        ).hexdigest()
        self.cookie = session_cookie_name(name)

    @property
    def hosts(self) -> tuple[str, ...]:
        host, port = self.server_address[0], self.server_address[1]
        return (f"{host}:{port}", f"localhost:{port}", f"127.0.0.1:{port}", f"[::1]:{port}")

    @property
    def origins(self) -> tuple[str, ...]:
        return tuple(f"http://{host}" for host in self.hosts)

    @property
    def url(self) -> str:
        host, port = self.server_address[0], self.server_address[1]
        return f"http://{host}:{port}/?{TOKEN_PARAM}={self.token}"

    def forget_snapshot(self) -> None:
        """Called before each answer to a write. The setup server keeps no snapshot."""

    def server_close(self) -> None:
        self.closed.set()
        super().server_close()


class BoardServer(LocalServer):
    """The server of one board."""

    def __init__(self, address: tuple[str, int], board: Board, token: str, once: bool) -> None:
        super().__init__(address, BoardHandler, board.cfg.name, token, once)
        self.board = board
        self.terminals = terminals.Terminals()
        self.drivers = drivers.Drivers(
            {
                agents.CODEX: {"codex": shlex.split(agents.command(agents.CODEX))},
                agents.CLAUDE: {"claude": shlex.split(agents.command(agents.CLAUDE))},
            },
            cfg=board.cfg,
        )
        board.drivers = self.drivers
        # A prompt sent by itself restarts the session's wait clock, as a pressed one does.
        self.autosend = BacklogAutosend(
            self.drivers, lambda name: self.attention.rearm(name, time.time())
        )
        # What adds other repos to Pullman, a `repo_setup.RepoAdder`. Only `pullman` sets it.
        self.repos = None
        self.pause = pause.Controller(self)
        self.autosend.blocked = self.pause.blocked
        if hasattr(board, "cache"):
            board.cache.blocked = self.pause.blocked
            if board.issues:
                board.issues.blocked = self.pause.blocked
        self.last_workflow = {}
        self.last_state = None
        self.drivers.observers.append(self.autosend.heard)
        self.last_maintenance = 0.0
        # Sessions that printed something between the last two workflow polls.
        self.printed_last: set[str] = set()
        # How long each session has been waiting on a person.
        self.attention = attention.Watch()
        # Why each session still due an account move is not being moved yet.
        self.move_waiting: dict[str, str] = {}
        # When sessions were last checked for having outlived the macOS login.
        self.login_checked_at = 0.0
        # When merged pull requests' sessions were last checked for being at rest.
        self.merged_checked_at = 0.0
        # Whether each task session on a merged or closed card may run something in the
        # background, and when that was last checked.
        self.background: dict[str, bool] = {}
        self.background_checked_at = 0.0
        self.account_watch = account_watch.Watch()
        self.error_retry = error_retry.Watch()
        self.code_watch = code_restart.Watch()
        self._page_version = page_version()

    def server_close(self) -> None:
        super().server_close()
        if hasattr(self, "drivers"):
            self.drivers.stop_workflows()

    def service_actions(self) -> None:
        """Refresh task streams even when no browser is polling the workflow view."""
        super().service_actions()
        self.drivers.poll_tasks()

    def forget_snapshot(self) -> None:
        self.board.forget_snapshot()

    def matching_page_version(self) -> str:
        """Returns the `page_version` of the last page that matched the code this board runs.

        An open page reloads when it changes, so after an update it waits for the restart.
        """
        current = page_version()
        if not code_changed(self.code_watch.code):
            self._page_version = current
        return self._page_version

    def update(self) -> dict | None:
        """Returns what the page's restart needs when the code on disk is newer, else None.

        `home` is the worktree to stay on, or None for the launch code. `cuts` names what a
        restart now would cut off.
        """
        if not code_changed(self.code_watch.code):
            return None
        home = restart.home()
        return {
            "home": None if home == restart.launch_home() else str(home),
            "cuts": self._restart_cuts(),
        }

    def _restart_cuts(self) -> list[str]:
        accounts = self.board.accounts
        cuts = {
            "a session being moved, restarted or sent a prompt": account_moves.in_progress(),
            "an account sign-in that is not finished": accounts and accounts.sign_ins.waiting(),
            "a phone being paired": adbpair.active(),
            "a repo being added": self.repos and self.repos.busy(),
            "Claude filing cards into categories": categories.busy(),
            "Claude reviewing the task columns": categories.reviewing(),
            "a queued prompt about to be sent": self.autosend.busy(),
            "the current step of a Converge run of Codex or Antigravity": (
                self.drivers.hosts_converge()
            ),
            "an agent that is starting or runs inside the board": self.drivers.cut_by_restart(),
            "anything an idle Codex session inside the board left running": (
                self.drivers.codex_inside()
            ),
        }
        return [what for what, cut in cuts.items() if cut]


def pull_filters(query: dict) -> dict[str, str]:
    """Returns the pull request filters of a request's query, as `pull_query` takes them."""
    return {name: (query.get(name) or [""])[0] for name in (*PULL_FILTERS, "author", "label", "q")}


def tick_task(provider, number: str, payload: dict) -> dict:
    """Ticks or clears the task box `payload` names through `provider`. Returns the new text."""
    index, checked = payload.get("index"), payload.get("checked")
    if type(index) is not int or index < 0 or type(checked) is not bool:
        raise ActionError("a task needs its index and whether it is checked")
    if provider is None:
        raise ActionError("this board reads no GitHub repository", 409)
    node_id, digest = str(payload.get("id") or ""), str(payload.get("digest") or "")
    try:
        text = provider.set_task(number, node_id, index, checked, digest)
    except RuntimeError as exc:
        raise ActionError(f"GitHub did not change the task: {exc}", 502) from exc
    if text is None:
        raise ActionError("the text changed on GitHub since it was drawn, so try again", 409)
    return text


# Each change a text can take, as the page names it, and the words for GitHub refusing it.
TEXT_ACTS = {
    "edit": "edit",
    "delete": "delete",
    "hide": "hide",
    "unhide": "show",
    "react": "add the reaction to",
    "unreact": "take the reaction off",
}
# What the `reason` of a change may be, for the changes that take one.
TEXT_REASONS = {"hide": HIDE_REASONS, "react": REACTIONS, "unreact": REACTIONS}


def set_text(provider, number: str, payload: dict) -> dict:
    """Changes the text `payload` names through `provider`, as its `act` says.

    Returns the text as edited, its reactions after one is added or taken off, or an empty dict.
    """
    act = payload.get("act")
    if act not in TEXT_ACTS:
        raise ActionError(f"act must be one of {', '.join(TEXT_ACTS)}")
    node_id = str(payload.get("id") or "")
    if not THREAD_RE.match(node_id):
        raise ActionError("id must name a text")
    reasons = TEXT_REASONS.get(act, ("",))
    reason = payload.get("reason") if act in TEXT_REASONS else ""
    if reason not in reasons:
        raise ActionError(f"reason must be one of {', '.join(reasons)}")
    body = comment_body(payload) if act == "edit" else ""
    if provider is None:
        raise ActionError("this board reads no GitHub repository", 409)
    digest = str(payload.get("digest") or "")
    try:
        text = provider.set_text(number, node_id, act, digest, body, reason)
    except RuntimeError as exc:
        raise ActionError(f"GitHub did not {TEXT_ACTS[act]} it: {exc}", 502) from exc
    if text is None:
        raise ActionError("the text changed on GitHub since it was drawn, so try again", 409)
    return text


def github_pr_number(raw: object) -> str:
    """Match the nine-digit references the page opens for reading and review."""
    value = str(raw or "").strip().removeprefix("#")
    if not re.fullmatch(r"[0-9]{1,9}", value) or not int(value):
        raise ActionError("pr must be a pull request number")
    return str(int(value))


def read_detail(board, number: str) -> dict:
    """Expose the outcome without sending command output to the page."""
    try:
        pull = board.pull_detail(number)
    except ReadBusy:
        raise
    except (RuntimeError, OSError, ValueError) as exc:
        raise ActionError(
            f"GitHub unavailable for pull request #{number}. Check gh access and try again.",
            HTTPStatus.BAD_GATEWAY,
        ) from exc
    if pull is None:
        raise ActionError(f"GitHub could not find pull request #{number}", HTTPStatus.NOT_FOUND)
    return pull


def history_pull(board, number: str) -> dict | None:
    """Use one range for both the list and its membership check."""
    pull = board.pull(number)
    if not board.cfg.github:
        return pull
    pull = pull or read_detail(board, number)
    try:
        base, head = pull.get("base_sha"), pull.get("head_sha")
        root = board.cfg.repo_root
        tip = history_tip(pull)
        with history_slot():
            if not tip or not has_commit(root, tip):
                return pull
            fetched = bool(base) and has_commit(root, base)
            if tip != head:
                # The worktree can be rebased past the base GitHub recorded, or that base may
                # not be fetched yet. A merged target can hold the worktree's own commits.
                merged = pull.get("state") == "MERGED" and fetched
                target = None if merged else target_tip(root, pull)
                bases = [sha for sha in (base if fetched else None, target) if sha]
                if not bases:
                    raise ActionError(
                        "Fetch the target branch to compare the local worktree with it.",
                        HTTPStatus.CONFLICT,
                    )
                return {**pull, "history_bases": bases}
        if base and not fetched:
            if not head or not SHA.fullmatch(head) or not SHA.fullmatch(base):
                raise RuntimeError("The comparison base is unavailable")
            bases = board.history_bases(base, head)
            with history_slot():
                if not all(has_commit(root, sha) for sha in bases):
                    raise RuntimeError("A common ancestor is missing from the local repository")
            return {**pull, "history_bases": bases}
        return pull
    except (ReadBusy, HistoryTimeout, HistoryTooLarge):
        raise
    except (RuntimeError, OSError, ValueError) as exc:
        raise ActionError(
            f"The comparison base for pull request #{number} is unavailable.",
            HTTPStatus.BAD_GATEWAY,
        ) from exc


# Local history remains available while a board is paused. State and workflow serve
# their last readings. All requests that can start work or contact GitHub drain first.
PAUSE_READS = {
    "/api/healthz",
    "/api/state",
    "/api/workflow",
    "/api/sessions",
    "/api/agent",
    "/api/agent/earlier",
    "/api/agent/output",
    "/api/term",  # A reader can stay attached for the session's entire lifetime.
    "/api/term/history",
    "/api/backlog",
    "/api/saved",
    "/api/resumable",
    "/api/artifacts",
    "/api/artifact",
    "/api/pr-file",  # `_pr_file` drains its GitHub read itself, so an open video holds no pause.
    "/api/history",
    "/api/coordinator/log",
    "/api/drop",
    "/api/drop/look",
}


# These start no work. New task stores attachments on the open board even when the
# task goes to another repo. A paused board still rejects task submissions and terminal input.
PAUSE_WRITES = {
    "/api/pause",
    "/api/restart",
    "/api/term/resize",
    "/api/clipboard",
    "/api/clipboard/files",
    "/api/drop",
}


class BoardHandler(BaseHTTPRequestHandler):
    server_version = "pullman"
    # The page served at `/`.
    page: ClassVar[Path] = PAGE
    sys_version = ""
    protocol_version = "HTTP/1.1"

    # -- plumbing ----------------------------------------------------------

    def log_message(self, fmt: str, *args) -> None:
        """Logs nothing, since every poll would be logged."""

    def _send_head(
        self, status: int, length: int, content_type: str, extra: dict | None = None
    ) -> None:
        # Before the reply, because the page polls as soon as it has one. Keys typed into a
        # terminal change nothing a snapshot shows.
        if self.command == "POST" and not self.path.startswith("/api/term/"):
            self.server.forget_snapshot()
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(length))
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Referrer-Policy", "no-referrer")
        if self.close_connection:
            self.send_header("Connection", "close")
        for key, value in {"Cache-Control": "no-store", **(extra or {})}.items():
            self.send_header(key, value)
        self.end_headers()

    def _send(self, status: int, body: bytes, content_type: str, extra: dict | None = None) -> None:
        try:
            self._send_head(status, len(body), content_type, extra)
            if self.command != "HEAD":
                self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            # The browser went away, as on a reload, so nobody is left to answer.
            self.close_connection = True

    def _send_file(
        self, source: BinaryIO, size: int, content_type: str, extra: dict | None = None
    ) -> None:
        """Sends the `size` bytes of `source`, whole or the range asked for, a chunk at a time."""
        pdf = content_type == PREVIEW_TYPES[".pdf"]
        headers = {
            "Content-Security-Policy": PDF_POLICY if pdf else FILE_POLICY,
            "Cross-Origin-Resource-Policy": "same-origin",
            "Accept-Ranges": "bytes",
            **(extra or {}),
        }
        status, start, end = HTTPStatus.OK, 0, size
        span = byte_range(self.headers.get("Range"), size)
        if span is not None:
            start, end = span
            if start >= end:
                status, end = HTTPStatus.REQUESTED_RANGE_NOT_SATISFIABLE, start
                headers["Content-Range"] = f"bytes */{size}"
            else:
                status = HTTPStatus.PARTIAL_CONTENT
                headers["Content-Range"] = f"bytes {start}-{end - 1}/{size}"
        try:
            self._send_head(status, end - start, content_type, headers)
            # A range can start past what `seek` accepts.
            if self.command == "HEAD" or start >= end:
                return
            source.seek(start)
            while start < end:
                chunk = source.read(min(SEND_CHUNK, end - start))
                if not chunk:
                    # The file shrank, so the promised length cannot be met.
                    self.close_connection = True
                    return
                self.wfile.write(chunk)
                start += len(chunk)
        except OSError as exc:
            # The promised length cannot be met, so the connection cannot be kept.
            self.close_connection = True
            # A video player drops a request it no longer needs, as when the reader seeks.
            if not isinstance(exc, (BrokenPipeError, ConnectionResetError)):
                raise

    def _json(self, status: int, payload: dict, extra: dict | None = None) -> None:
        body = json.dumps(payload, separators=(",", ":")).encode("utf-8")
        self._send(status, body, "application/json; charset=utf-8", extra)

    def _reply(
        self, result: ActionResult, extra: dict | None = None, status: int = HTTPStatus.OK
    ) -> None:
        """Replies with an action's outcome plus the fields in `extra`."""
        self._json(status, {"ok": result.ok, "message": result.message, **(extra or {})})

    def _error(self, status: int, message: str, retry: bool = False) -> None:
        body = {"error": message}
        if retry:
            # Marks a refusal a second press may override. The page ignores the status.
            body["retry"] = True
        self._json(status, body)

    # -- guards ------------------------------------------------------------

    def _authorised(self, query: dict) -> bool:
        supplied = self.headers.get(TOKEN_HEADER) or (query.get(TOKEN_PARAM) or [""])[0]
        if supplied and hmac.compare_digest(supplied, self.server.token):
            return True
        return hmac.compare_digest(self._cookie(self.server.cookie), self.server.session)

    def _cookie(self, wanted: str) -> str:
        """Returns cookie `wanted` as the browser sent it, or empty."""
        raw = self.headers.get("Cookie") or ""
        for part in raw.split(";"):
            name, _, value = part.strip().partition("=")
            if name == wanted:
                return value
        return ""

    def _session_header(self, name: str | None = None) -> dict:
        """Returns the `Set-Cookie` header for the cookie that replaces the URL token.

        `name` is the cookie to set, by default this server's own.
        """
        return {"Set-Cookie": set_cookie(name or self.server.cookie, self.server.session)}

    def _from_app(self, key: str | None) -> bool:
        """Whether the page is asked for by the desktop app, or by the host in front of it.

        The host sends the token in its header, which a browser's navigation cannot carry.
        """
        header = self.headers.get(TOKEN_HEADER) or ""
        if header and hmac.compare_digest(header, self.server.token):
            return True
        return bool(key) and same(self._cookie(APP_COOKIE), key)

    def _host_ok(self) -> bool:
        host = (self.headers.get("Host") or "").strip().lower()
        return host in {h.lower() for h in self.server.hosts}

    def _post_ok(self, route: str) -> str | None:
        """Returns why the POST is refused, or None when it may proceed.

        A raw upload route also accepts `application/octet-stream`. An HTML form
        cannot send that type either, so it still needs a preflight.
        """
        content_type = (self.headers.get("Content-Type") or "").split(";")[0].strip().lower()
        allowed = ("application/json",)
        if route in self.RAW_POST_ROUTES:
            allowed += ("application/octet-stream",)
        if content_type not in allowed:
            return f"a POST to this board must be {' or '.join(allowed)}"
        origin = self.headers.get("Origin")
        if origin and origin not in self.server.origins:
            return "that Origin is not this board"
        return None

    # Whether headers went out, so a late failure in a stream never sends a second set.
    responded = False

    def handle_one_request(self) -> None:
        # One handler serves every request on a kept connection.
        self.responded = False
        super().handle_one_request()

    def end_headers(self) -> None:
        self.responded = True
        super().end_headers()

    def _body(self, limit: int) -> dict:
        try:
            length = int(self.headers.get("Content-Length") or 0)
        except ValueError as exc:
            raise ActionError("Content-Length is not a number") from exc
        if length <= 0:
            return {}
        if length > limit:
            raise ActionError("the request body is too large")
        try:
            payload = json.loads(self.rfile.read(length).decode("utf-8"))
        except (ValueError, UnicodeDecodeError) as exc:
            raise ActionError(f"the request body is not JSON: {exc}") from exc
        if not isinstance(payload, dict):
            raise ActionError("the request body must be a JSON object")
        return payload

    # -- routes ------------------------------------------------------------

    def do_GET(self) -> None:
        parsed = urlparse(self.path)
        query = parse_qs(parsed.query)
        if not self._host_ok():
            self._error(HTTPStatus.FORBIDDEN, "unexpected Host header")
            return
        route = parsed.path.rstrip("/") or "/"
        if not self._authorised(query):
            # A browser without its cookie gets a page explaining how to get in.
            if route == "/" and "text/html" in (self.headers.get("Accept") or ""):
                self._locked_page()
                return
            self._error(HTTPStatus.UNAUTHORIZED, "missing or wrong board token")
            return
        try:
            if route in PAUSE_READS or not route.startswith("/api/"):
                self._get_route(route, query)
            else:
                with self._activity(route):
                    self._get_route(route, query)
        except ReadBusy as exc:
            self._error(HTTPStatus.SERVICE_UNAVAILABLE, str(exc))
        except HistoryTimeout as exc:
            self._error(HTTPStatus.GATEWAY_TIMEOUT, str(exc))
        except HistoryTooLarge as exc:
            self._error(HTTPStatus.REQUEST_ENTITY_TOO_LARGE, str(exc))
        except ActionError as exc:
            self._error(exc.status, str(exc), exc.retry)
        except (sessions.SessionError, UnreadableState) as exc:
            self._error(HTTPStatus.CONFLICT, str(exc))
        except Exception as exc:  # noqa: BLE001 - see the POST handler
            traceback.print_exc()
            if not self.responded:
                self._error(HTTPStatus.INTERNAL_SERVER_ERROR, f"the board hit an error: {exc}")
        self._maybe_stop()

    do_HEAD = do_GET

    def _refused_feature(self, route: str) -> bool:
        """Answers 404 when the config turns the route's feature off."""
        why = features.refusal(route, self.server.board.features)
        if why:
            self._error(HTTPStatus.NOT_FOUND, why)
        return why is not None

    def _get_route(self, route: str, query: dict) -> None:
        handler = self.GET_ROUTES.get(route)
        if handler is not None:
            if self._refused_feature(route):
                return
            if route not in ("/api/pr-commits", "/api/pr-commit"):
                handler(self, query)
                return
            with history_budget():
                handler(self, query)
        elif route.endswith(tuple(ASSET_TYPES)):
            self._asset(route)
        else:
            self._error(HTTPStatus.NOT_FOUND, "no such endpoint")

    @contextlib.contextmanager
    def _activity(self, route):
        if not isinstance(self.server, BoardServer) or route in PAUSE_WRITES:
            yield
            return
        with self.server.pause.activity() as admitted:
            if not admitted:
                raise ActionError("This repo is paused. Resume it to continue.", 409)
            yield

    def do_POST(self) -> None:
        parsed = urlparse(self.path)
        query = parse_qs(parsed.query)
        if not self._host_ok():
            self._error(HTTPStatus.FORBIDDEN, "unexpected Host header")
            return
        if not self._authorised(query):
            self._error(HTTPStatus.UNAUTHORIZED, "missing or wrong board token")
            return
        route = parsed.path.rstrip("/") or "/"
        refused = self._post_ok(route)
        if refused:
            self._error(HTTPStatus.FORBIDDEN, refused)
            return
        try:
            # Raw uploads are read before `_body`, which parses JSON under a small cap.
            if self._refused_feature(route):
                return
            raw = self.RAW_POST_ROUTES.get(route)
            if raw is not None:
                with self._activity(route):
                    raw(self, query)
                return
            payload = self._body(MAX_CARD_BYTES if route == "/api/todo" else MAX_BODY_BYTES)
            handler = self.POST_ROUTES.get(route)
            if handler is None:
                self._error(HTTPStatus.NOT_FOUND, "no such endpoint")
            else:
                with self._activity(route):
                    handler(self, payload)
        except ActionError as exc:
            self._error(exc.status, str(exc), exc.retry)
        except (sessions.SessionError, UnreadableState) as exc:
            # zmx refusing or an unreadable state file is an ordinary outcome, not a board bug.
            self._error(HTTPStatus.CONFLICT, str(exc))
        except Exception as exc:  # noqa: BLE001 - the alternative is no reply at all
            # Without a reply the browser reports a network error, as if the board were down.
            traceback.print_exc()
            if not self.responded:
                self._error(HTTPStatus.INTERNAL_SERVER_ERROR, f"the board hit an error: {exc}")
        self._maybe_stop()

    # -- handlers ----------------------------------------------------------

    # Never includes the tokenised link, since any unauthenticated caller can reach it.
    LOCKED = """<!doctype html><meta charset="utf-8">
<title>Pullman — locked</title>
<style>
 body{background:#0d1117;color:#c9d1d9;margin:0;min-height:100vh;
      font:15px/1.6 ui-sans-serif,-apple-system,system-ui,sans-serif;
      display:flex;align-items:center;justify-content:center}
 main{max-width:34rem;padding:2rem}
 h1{font-size:1.25rem;margin:0 0 .75rem;color:#e6edf3}
 p{margin:0 0 .75rem;color:#8b949e}
 code{background:#161b22;border:1px solid #30363d;border-radius:6px;padding:.15rem .4rem;
      font:13px ui-monospace,SFMono-Regular,Menlo,monospace;color:#c9d1d9}
</style>
<main>
 <h1>This board needs its link once</h1>
 <p>The board hands out a cookie the first time you open the link it prints when it
    starts. This browser does not have that cookie yet, so there is nothing to show.</p>
 <p>Open the URL from the terminal the board was started in, or start it again with
    <code>just board</code>. It will drop you back here, and this address will keep
    working from then on.</p>
</main>
"""

    def _locked_page(self) -> None:
        self._send(HTTPStatus.UNAUTHORIZED, self.LOCKED.encode("utf-8"), "text/html; charset=utf-8")

    # In the look of the host's own pages. The redirect that led here set the session cookie,
    # so the board's files load.
    DESKTOP_ONLY = """<!doctype html><html lang=en><meta charset=utf-8>
<title>Pullman is set to open only in the desktop app</title>
<link rel=stylesheet href=board.css>
<script src=board-theme.js></script><script src=js/theme.js></script>
<main class=hostpage><h1>Pullman is set to open only in the desktop app</h1>
<p>This browser is not the Pullman app, so the board is not shown here.
Open the Pullman app instead.</p>
<p>To open Pullman in a browser again, remove <code>only = true</code> under <code>[desktop]</code>
in <code>{path}</code>.</p></main>
"""

    def _page(self, query: dict) -> None:
        key = state.app_key()
        given = (query.get(APP_PARAM) or [""])[0]
        # A URL token is exchanged for the cookie and redirected away, so the secret
        # leaves the address bar and history. The desktop app's key is exchanged the same way.
        if (query.get(TOKEN_PARAM) or [""])[0] or given:
            # Keeps the rest of the query, such as which pull request or theme to open.
            rest = {k: v for k, v in query.items() if k not in (TOKEN_PARAM, APP_PARAM)}
            tail = urlencode(rest, doseq=True)
            self.send_response(HTTPStatus.FOUND)
            self.send_header("Location", f"/?{tail}" if tail else "/")
            for name, value in self._session_header().items():
                self.send_header(name, value)
            if key and given and same(given, key):
                self.send_header("Set-Cookie", set_cookie(APP_COOKIE, key))
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        if config.desktop_only() and not self._from_app(key):
            body = self.DESKTOP_ONLY.format(path=config.USER_CONFIG_DIR / config.MACHINE_FILE)
            csp = {"Content-Security-Policy": CONTENT_SECURITY_POLICY}
            self._send(HTTPStatus.FORBIDDEN, body.encode(), "text/html; charset=utf-8", csp)
            return
        try:
            body = self.page.read_bytes()
        except OSError:
            self._error(HTTPStatus.INTERNAL_SERVER_ERROR, f"the page is missing at {self.page}")
            return
        # Re-issued on every page load, so opening the board renews the cookie.
        headers = {"Content-Security-Policy": CONTENT_SECURITY_POLICY, **self._session_header()}
        self._send(HTTPStatus.OK, body, "text/html; charset=utf-8", headers)

    def _state(self, query: dict) -> None:
        """Serves the snapshot with an ETag over everything but `now`.

        The ETag includes each panel's `ts`, so a 304 also means no reading is
        fresher. `content_version` tells the page separately whether anything it
        draws changed. Neither covers the panels `ignore` names, which a page under
        a host draws from the host's own reading.
        """
        board = self.server.board
        with self.server.pause.activity() as admitted:
            if admitted or self.server.last_state is None:
                self.server.last_state = board.snapshot()
            state = dict(self.server.last_state)
        if not admitted:
            # Sessions rejoin and end during a pause, and a request admitted before it can still
            # add a card after the snapshot was taken.
            state.update(board.session_fields())
        state["pause"] = self.server.pause.report()
        # The page never re-fetches its own HTML, so it reloads when this changes.
        state["page_version"] = self.server.matching_page_version()
        state["update"] = self.server.update()
        # Outside the cached panel, so each step of a sign-in shows on the next poll.
        state["account_sign_in"] = board.accounts and board.accounts.sign_ins.shown()
        # The repos this board adds to Pullman, which every repo's page draws.
        state["adding"] = self.server.repos.adding() if self.server.repos else []
        del state["now"]
        ignored = (query.get("ignore") or [""])[0].split(",")
        panels = {name: p for name, p in state["panels"].items() if name not in ignored}
        covered = {**state, "panels": panels}
        body = json.dumps(covered, separators=(",", ":"), sort_keys=True).encode("utf-8")
        etag = '"' + hashlib.sha256(body).hexdigest()[:32] + '"'
        # Added after the ETag is computed, so the ETag does not cover it.
        state["content_version"] = content_version(covered)
        # The page's clock runs from it, and a paused board serves an old snapshot.
        state["now"] = time.time()
        if self.headers.get("If-None-Match") == etag:
            self.send_response(HTTPStatus.NOT_MODIFIED)
            self.send_header("ETag", etag)
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            return
        self._json(HTTPStatus.OK, state, {"ETag": etag})

    def _history(self, query: dict) -> None:
        try:
            limit = max(1, min(2000, int((query.get("n") or ["200"])[0])))
        except ValueError:
            limit = 200
        board = self.server.board
        if board.slots is None:
            self._json(
                HTTPStatus.OK,
                {"present": False, "reason": "there is no build-lane pool to log", "events": []},
            )
            return
        self._json(HTTPStatus.OK, board.slots.read_history(limit))

    def _start_run(self, payload: dict) -> None:
        """Starts a device run. The build is detached, so this answers at once."""
        board = self.server.board
        cfg = board.cfg.appruns
        if cfg is None:
            raise ActionError("the app runner is not configured", 409)
        # Held so a restart cannot exec while the previous run is waited out, which
        # would drop this run unstarted.
        with self.server.restart_lock:
            if self.server.restart is not None:
                raise ActionError("the board is restarting. Run it again once it is back", 409)
            result = start_run(cfg, board.cfg.repo_root, payload)
        # The run writes its first status at once, so the next poll shows it starting.
        board.cache.expire("appruns")
        self._reply(
            result,
            {"command": result.command},
            HTTPStatus.OK if result.ok else HTTPStatus.CONFLICT,
        )

    def _account(self, payload: dict) -> None:
        """Switches, adds, signs in or removes an account, or checks the limits of all."""
        board = self.server.board
        if board.accounts is None:
            raise ActionError("accounts are off in the board config", 409)
        result = account_action(board.accounts, payload, drivers=self.server.drivers)
        board.cache.expire("accounts")
        self._reply(result)

    def _account_moved(self, payload: dict) -> None:
        """Moves this board's sessions onto the account a host switched every board to."""
        if self.server.board.accounts is None:
            raise ActionError("accounts are off in the board config", 409)
        drivers = self.server.drivers
        result, moving = take_host_switch(payload.get("provider"), payload.get("previous"), drivers)
        self._reply(result, {"moving": moving})

    def _stop_run(self, payload: dict) -> None:
        board = self.server.board
        cfg = board.cfg.appruns
        if cfg is None:
            raise ActionError("the app runner is not configured", 409)
        result = stop_run(cfg.dir, cfg.lane_ids, payload)
        board.cache.expire("appruns")
        self._reply(result)

    def _session(self, payload: dict) -> None:
        """Opens a PR's session, or types one of its commands into it."""
        board = self.server.board
        # The PR's own worktree when known, so commands act on that branch.
        tree = self._pull_worktree(board, pr_number(payload.get("pr")))
        snap = board.snapshot()
        pulls = (snap.get("pulls") or []) + (snap.get("review_pulls") or [])
        number = pr_number(payload.get("pr"))
        # Asked about a pull request it does not list yet, such as one opened a moment ago.
        if number and board.github is not None and not find_pull(pulls, number):
            board.cache.expire("github")
            if str(payload.get("action", "")).strip() == "converge":
                # A converge is held to the pull request's base, and refused while stacked.
                found = board.github.lookup(number) or {}
                if base := found.get("baseRefName"):
                    pulls.append(
                        {"number": number, "branch": found.get("headRefName"), "base": base}
                    )
        if (
            str(payload.get("action", "")).strip() == "merge"
            and (github := board.cfg.github)
            and (github.required_checks or github.required_approvers)
        ):
            head = (find_pull(pulls, number) or {}).get("head_sha") or ""
            reasons = merge_check.blockers(github, number, head)
            if reasons:
                raise ActionError("Cannot merge: " + ", ".join(reasons), 409)
        drivers = self.server.drivers
        # These can type into the main session, which starts a turn the wait must not send into.
        if payload.get("action") in ("rebase", "merge"):
            self.server.autosend.cancel(f"pr-{number}")
        start = partial(
            session_action,
            board.cfg.repo_root,
            cwd=tree,
            pulls=pulls,
            actions=board.cfg.actions,
            drivers=drivers,
            restore=partial(merged_worktrees.for_reply, board, number, starting=True),
            github=board.cfg.github,
        )
        try:
            result = start(payload)
        except PermanentRefusal:
            action = str(payload.get("action", "open")).strip()
            if action != "open" or payload.get("cid") or payload.get("resume"):
                raise
            result = start({**payload, "new": True})
            told = "Its last conversation could not continue, so this is a new one"
            result = replace(result, message=f"{result.message}. {told}")
        cfg = board.cfg
        if (
            payload.get("action") == "converge"
            and cfg.coordinator
            and cfg.github
            # The coordinator may act on a list read before a take back, which must hold.
            and payload.get("from") != sessions.fixed_name(sessions.COORD_KIND)
        ):
            mine = find_pull(snap.get("pulls") or [], number)
            if not coordinator.hand_over_converged(number, mine, cfg.github, time.time()):
                unsaved = f"{result.message}, but it could not be handed to the coordinator"
                result = replace(result, message=unsaved)
        board.forget_sessions()
        name = result.command[0]
        view = drivers.describe(name)
        # Only on request: commands typed into a session the operator already
        # watches must not raise a second window. A driver session has no terminal.
        if payload.get("attach", False) and view["view"] == "terminal":
            attach_terminal(name, board.cfg.terminal)
        self._reply(result, {"session": name, **view})

    def _ask_again(self, payload: dict) -> None:
        """Has a pull request's converge session ask again the question its run stopped on."""
        board = self.server.board
        number = pr_number(payload.get("pr"))
        snap = board.snapshot()
        drivers = self.server.drivers
        result = ask_converge_again(
            board.cfg.repo_root,
            payload,
            REASK_PROMPT,
            cwd=self._pull_worktree(board, number),
            pulls=snap.get("pulls") or [],
            actions=board.cfg.actions,
            drivers=drivers,
            restore=partial(merged_worktrees.for_reply, board, number, starting=True),
        )
        board.forget_sessions()
        name = result.command[0]
        self._reply(result, {"session": name, **drivers.describe(name)})

    def _ask(self, payload: dict) -> None:
        board = self.server.board
        result = ask_action(board.cfg.repo_root, self.server.drivers, payload, board)
        if payload.get("action") != "list":
            board.forget_sessions()
        self._json(HTTPStatus.OK, result)

    def _coordinator(self, payload: dict) -> None:
        """Opens the coordinator, starting it or a fresh conversation in it as asked.

        A new session gets a pass at once, so it never sits idle until the next tick.
        """
        board = self.server.board
        cfg = board.cfg.coordinator
        if cfg is None:
            raise ActionError("this board's config has no [coordinator] enabled", 409)
        gh = board.cfg.github
        lines = coordinator.digest(
            board.snapshot().get("pulls") or [],
            gh.trunk if gh else "main",
            time.time(),
            gh.trunk_patterns if gh else (),
            board.stopped_on_error,
        )
        prompt = coordinator.launch_message(
            lines, todos.main_checkout(board.cfg.repo_root), merge=coordinator.merging(cfg)
        )
        result = coordinator.open_session(
            board.cfg.repo_root, prompt, fresh=bool(payload.get("fresh")), model=cfg.model
        )
        board.forget_sessions()
        self._reply(result, {"session": result.command[0]})

    def _coordinator_log(self, _query: dict) -> None:
        """The coordinator's latest passes, newest first, with the log lines each wrote."""
        self._json(HTTPStatus.OK, {"ok": True, "passes": coordinator.read_log()})

    def _coordinator_message(self, payload: dict) -> None:
        """Types the operator's words into the coordinator session."""
        self._reply(coordinator.tell(str(payload.get("text") or ""), answer=payload.get("answer")))

    def _sessions_list(self, query: dict) -> None:
        """Lists live sessions in either view, optionally for one pull request."""
        drivers = self.server.drivers
        wanted = str((query.get("pr") or [""])[0]).strip().lstrip("#")
        live = [
            {
                "name": s.name,
                "pr": s.pr,
                "kind": s.kind,
                "touched": s.touched,
                **drivers.describe(s.name),
            }
            for s in live_sessions(backends.current(), drivers)
            if not wanted or s.pr == wanted
        ]
        self._json(HTTPStatus.OK, {"sessions": live})

    def _todo(self, payload: dict) -> None:
        """Adds or removes a saved prompt, or starts one as a task session."""
        cfg = self.server.board.cfg
        drivers = self.server.drivers
        result, session = todo_action(
            cfg.repo_root, payload, prefix=cfg.work.prefix, drivers=drivers
        )
        self.server.board.forget_sessions()
        extra = {}
        if session:
            extra.update(session=session, **drivers.describe(session))
        action = str(payload.get("action", ""))
        if action == "remove" and result.command:
            extra["removed"] = result.command[0]
        if action == "add" and result.command and not session:
            extra["added"] = result.command[0]
            # Tells the page that this board is new enough to take a moved card's queue and name.
            extra["queued"] = len(payload.get("queue") or [])
        self._reply(result, extra)

    def _handover(self, query: dict) -> None:
        """Returns what a task card takes along when it moves to another repo's board."""
        card = (query.get("id") or [""])[0]
        self._json(HTTPStatus.OK, handover(card, self.server.board.cfg))

    def _categories(self, payload: dict) -> None:
        """Has Claude file the task cards or suggest how to sort them, or save what was picked."""
        self._reply(*categories_action(payload, self.server.last_workflow.get("work_cards")))

    def _whats_left(self, payload: dict) -> None:
        """Has Claude read what a task card's session leaves unfinished."""
        found = whats_left.check_card(payload.get("id"), self.server.board.github)
        self._json(HTTPStatus.OK, {"ok": True, **found})

    def _backlog(self, query: dict) -> None:
        """Returns one session's queued prompts.

        Not in the snapshot, which carries only the counts, to keep every poll small.
        """
        subject = (query.get("subject") or [""])[0]
        try:
            data = self._backlog_read(subject)
        except backlog.BacklogError as exc:
            raise ActionError(str(exc)) from exc
        self._json(HTTPStatus.OK, data)

    def _backlog_read(self, subject: str) -> dict:
        """Returns the stored backlog of `subject`, with `sends_at` for a prompt about to go."""
        data = backlog.load(subject)
        data["sends_at"] = self.server.autosend.due(backlog.clean_subject(subject))
        return data

    def _backlog_post(self, payload: dict) -> None:
        """Changes a session's queue, or sends the top prompt into the session."""
        try:
            result = backlog_action(payload, self.server.drivers, self.server.autosend)
        except backlog.BacklogError as exc:
            raise ActionError(str(exc)) from exc
        subject = backlog.clean_subject(payload.get("subject"))
        if str(payload.get("action", "")) == "run" and result.command:
            # A prompt was just typed in, so the session's wait clock restarts.
            self.server.attention.rearm(result.command[0], time.time())
        # Read back from disk, so the drawer shows the stored order.
        self._reply(result, self._backlog_read(subject))

    def _pin(self, payload: dict) -> None:
        """Pins a pull request to the top of its column, or unpins it."""
        number = pr_number(payload.get("pr"))
        workflow.set_pinned(number, bool(payload.get("pinned")))
        self._json(HTTPStatus.OK, {"ok": True, "pinned": workflow.pinned(number)})

    def _hand(self, payload: dict) -> None:
        """Hands a pull request to the coordinator, takes it back, or with null drops the choice."""
        number = pr_number(payload.get("pr"))
        handed = payload.get("handed")
        if "handed" not in payload or not isinstance(handed, bool | None):
            raise ActionError("`handed` must be true, false or null")
        workflow.set_handed(number, handed)
        # Before the reply, because the page polls as soon as it has one.
        self.server.board.forget_snapshot()
        # A take back holds the coordinator off, so one that was not written must not pass as done.
        if workflow.handed(number) is not handed:
            raise ActionError("the choice could not be saved", HTTPStatus.INTERNAL_SERVER_ERROR)
        self._json(HTTPStatus.OK, {"ok": True, "handed": handed})

    def _dismiss(self, payload: dict) -> None:
        """Removes a merged or closed pull request's card by ending its sessions.

        A closed pull's card exists only while its sessions do, and a merged one is also hidden
        until restored. The conversations survive and can be resumed.
        """
        number = pr_number(payload.get("pr"))
        board = self.server.board
        engine = backends.current()
        pull = board.pull(number)
        held = pull or {}
        drivers = self.server.drivers
        names = dismiss_sessions(
            engine,
            number,
            str(payload.get("title", "")).strip(),
            local_branch(number, held.get("branch"), bool(held.get("fork"))),
            drivers=drivers,
        )
        if pull is None or pull.get("state") == "MERGED":
            workflow.set_merged_removed(number, True)
        self.server.board.forget_sessions()
        # A session that survives its kill brings the card back, so say so.
        left = [s.name for s in live_sessions(engine, drivers) if s.pr == number]
        if left:
            raise ActionError(
                f"#{number} still has {len(left)} session"
                f"{'s' if len(left) != 1 else ''} that would not end, "
                "so its card will come back",
                409,
            )
        suffix = f" — ended {len(names)} session{'s' if len(names) != 1 else ''}" if names else ""
        kept = merged_worktrees.remove_clean(board, number)
        answer = {"ok": True, "message": f"#{number} removed{suffix}"}
        if kept:
            answer["warning"] = f"Kept worktree for #{number}. Check {', '.join(kept)}"
        self._json(HTTPStatus.OK, answer)

    def _pr_viewed(self, payload: dict) -> None:
        """Marks or unmarks one file of a pull request as viewed, on GitHub."""
        number = github_pr_number(payload.get("pr"))
        path = str(payload.get("path") or "")
        if not path:
            raise ActionError("no file was named", 400)
        board = self.server.board
        if board.github is None:
            raise ActionError("this board reads no GitHub repository", 409)
        viewed = bool(payload.get("viewed"))
        try:
            board.github.set_viewed(number, path, viewed)
        except RuntimeError as exc:
            word = "viewed" if viewed else "unviewed"
            raise ActionError(f"GitHub did not mark {path} {word}: {exc}", 502) from exc
        self._json(HTTPStatus.OK, {"ok": True})

    def _review_write(self, kind: str, payload: dict) -> None:
        """Makes one write of `kind` on a pull request, as `review_write` checks it."""
        number = github_pr_number(payload.get("pr"))
        board = self.server.board
        if board.github is None:
            raise ActionError("this board reads no GitHub repository", 409)
        review_write(board.github, kind, number, payload)
        if kind == "review":
            # A review can change where the pull request stands on the board.
            board.cache.expire("github")
        self._json(HTTPStatus.OK, {"ok": True})

    def _pr_comment(self, payload: dict) -> None:
        """Posts a comment on a pull request's conversation."""
        self._review_write("comment", payload)

    def _pr_reply(self, payload: dict) -> None:
        """Replies to a review thread."""
        self._review_write("reply", payload)

    def _pr_resolve(self, payload: dict) -> None:
        """Resolves a review thread, or with `resolved` false opens it again."""
        self._review_write("resolve", payload)

    def _pr_line_comment(self, payload: dict) -> None:
        """Comments on one line of a pull request's diff, outside a review."""
        self._review_write("line-comment", payload)

    def _pr_review(self, payload: dict) -> None:
        """Submits a review with its line comments."""
        self._review_write("review", payload)

    def _pr_task(self, payload: dict) -> None:
        """Ticks or clears one task box of a pull request's text on GitHub, and returns the text."""
        text = tick_task(self.server.board.github, github_pr_number(payload.get("pr")), payload)
        self._json(HTTPStatus.OK, {"ok": True, "text": text})

    def _pr_text(self, payload: dict) -> None:
        """Changes one text of a pull request on GitHub, as `set_text`."""
        text = set_text(self.server.board.github, github_pr_number(payload.get("pr")), payload)
        self._json(HTTPStatus.OK, {"ok": True, "text": text})

    def _pr_rerun(self, payload: dict) -> None:
        """Runs a pull request's failed Actions job again, or every failed job of one run."""
        number = pr_number(payload.get("pr"))
        run_id, job = payload.get("run"), payload.get("job")
        if type(run_id) is not int or (job is not None and type(job) is not int):
            raise ActionError("a re-run needs its workflow run, and may name one job of it")
        board = self.server.board
        if board.github is None:
            raise ActionError("this board reads no GitHub repository", 409)
        # Only what the board lists as failed here, so no request can start any other run.
        failed = [
            c["rerun"]
            for c in (board.pull(number) or {}).get("check_list") or []
            if c["run"] == run_id and c["rerun"] and job in (None, c["rerun"])
        ]
        if not failed:
            raise ActionError(f"#{number} no longer shows that check as failed", 409)
        try:
            board.github.rerun(failed[0], None if job else run_id)
        except RuntimeError as exc:
            raise ActionError(f"GitHub did not re-run it: {exc}", 502) from exc
        finally:
            # After a failure too, since a request that timed out may have landed.
            board.cache.expire("github")
            board.cache.expire("review")
        self._json(HTTPStatus.OK, {"ok": True})

    def _ready(self, payload: dict) -> None:
        """Marks a draft pull request ready for review, or converts an open one to a draft.

        Only a literal `true` in `draft` asks for a draft. A pull request the board does not
        hold is read from GitHub, since the Pull requests tab lists those too.
        """
        number = pr_number(payload.get("pr"))
        draft = payload.get("draft") is True
        board = self.server.board
        pull = board.pull(number)
        if pull is None:
            # Not `lookup`, whose cached closed state would outlive a reopen.
            try:
                found = board.github.view(number)
            except RuntimeError as exc:
                raise ActionError(f"#{number} could not be read from GitHub: {exc}", 502) from exc
            author = (found.get("author") or {}).get("login")
            pull = {"draft": found.get("isDraft"), "state": found.get("state"), "author": author}
        if str(pull.get("state") or "OPEN").upper() != "OPEN":
            raise ActionError(f"#{number} is not open", 409)
        if bool(pull.get("draft")) == draft:
            raise ActionError(f"#{number} is {'a draft already' if draft else 'not a draft'}", 409)
        if not board.github.may_stage(pull.get("author")):
            if board.github.viewer is None:
                raise ActionError("the board has not read your GitHub login yet", 409)
            repo = board.cfg.github.repo
            raise ActionError(f"#{number} is not yours and you have no write access to {repo}", 409)
        args = ["gh", "pr", "ready", number, "--repo", board.cfg.github.repo]
        try:
            run([*args, "--undo"] if draft else args)
        except RuntimeError as exc:
            doing = f"converting #{number} to a draft" if draft else f"marking #{number} ready"
            raise ActionError(f"{doing} failed: {exc}", 502) from exc
        board.github.forget_searches()
        board.cache.expire("github")
        board.cache.expire("review")
        said = f"#{number} is a draft now" if draft else f"#{number} is ready for review"
        self._json(HTTPStatus.OK, {"ok": True, "message": said})

    def _run_button(self, payload: dict) -> None:
        """Runs a configured button's shell command for one pull request, in the main checkout."""
        number = pr_number(payload.get("pr"))
        board = self.server.board
        snap = board.snapshot()
        try:
            message = run_button(
                str(payload.get("id") or ""),
                number,
                board.cfg.actions,
                (snap.get("pulls") or []) + (snap.get("review_pulls") or []),
                cwd=todos.main_checkout(board.cfg.repo_root),
                repo=board.cfg.github.repo if board.cfg.github else None,
                head=str(payload.get("head") or ""),
                steps=board.cfg.github.steps if board.cfg.github else (),
                viewer=board.github.viewer if board.github else None,
            )
        finally:
            # After a failure too, since a command that failed halfway may have changed GitHub.
            board.cache.expire("github")
        self._json(HTTPStatus.OK, {"ok": True, "message": message})

    # Session kind to the action that resumes it. `main`'s open already resumes,
    # and a kind absent here is not reopened on restore.
    _RESTORE_ACTIONS = {"main": "open", "converge": "reopen-converge"}

    def _park(self, payload: dict) -> None:
        """Ends a pull request's sessions, keeping its card and conversations.

        Refuses a closed pull request, or a merged one without a kept merged card, whose card
        would vanish with its sessions.
        """
        number = pr_number(payload.get("pr"))
        board = self.server.board
        pull = board.pull(number)
        state = (pull or {}).get("state")
        if state and state != "OPEN" and not (state == "MERGED" and board.kept_merged(number)):
            raise ActionError(
                f"#{number} is {str(state).lower()}, and its card is drawn from these "
                "sessions — parking them would remove it. Use Remove for that.",
                409,
            )
        ended = park_sessions(
            backends.current(),
            lambda s: s.pr == number and s.kind != sessions.WORK_KIND,
            self.server.drivers,
        )
        board.forget_sessions()
        if not ended:
            self._json(HTTPStatus.OK, {"ok": True, "message": f"#{number} had nothing running"})
            return
        word = "session" if len(ended) == 1 else "sessions"
        self._json(
            HTTPStatus.OK,
            {"ok": True, "message": f"#{number} parked — {len(ended)} {word} closed, work kept"},
        )

    def _restore_pr(self, payload: dict) -> None:
        """Brings back a dismissed pull request's card by reopening its sessions.

        Each session resumes its conversation. A kind that fails to reopen is
        reported, not fatal. A listed merged card shows again even when no session reopens.
        An unlisted one, or an open or closed one, gets a new main session when no retry can
        bring its conversations back and no main session is running.
        """
        number = pr_number(payload.get("pr"))
        entry = next((e for e in workflow.recently_dismissed() if str(e.get("pr")) == number), None)
        if entry is None:
            raise ActionError(f"#{number} is not in the list of removed pull requests", 404)

        board = self.server.board

        def show_card(note: str = "") -> None:
            workflow.set_merged_removed(number, False)
            workflow.forget_dismissed(number)
            board.forget_sessions()
            self._json(HTTPStatus.OK, {"ok": True, "message": f"#{number} is back{note}"})

        if not entry.get("kinds") and board.listed_merged(number):
            show_card()
            return
        tree = self._pull_worktree(board, number, str(entry.get("branch") or "").strip())

        start = partial(
            session_action,
            board.cfg.repo_root,
            cwd=tree,
            drivers=self.server.drivers,
            restore=partial(
                merged_worktrees.for_reply,
                board,
                number,
                starting=True,
                rebuild=True,
                current=tree,
            ),
        )
        opened, refused = [], []
        permanent = True
        kinds = [kind for kind in entry.get("kinds") or [] if kind in self._RESTORE_ACTIONS]
        for kind in kinds or ["main"]:
            try:
                start({"pr": number, "action": self._RESTORE_ACTIONS[kind]})
                opened.append(kind)
            except ActionError as err:
                refused.append(f"{kind} ({err})")
                permanent = permanent and isinstance(err, PermanentRefusal)
        # Either something reopens or the entry is kept, so the undo is never spent
        # on a card that stays gone.
        if not opened:
            if board.listed_merged(number):
                show_card(f". Its sessions did not reopen: {'; '.join(refused)}")
                return
            elif permanent and not session_ended(
                sessions.session_name(number, "main"), backends.current(), self.server.drivers
            ):
                # A main session started since the removal already draws the card.
                opened.append("main (already running)")
            elif permanent:
                # No retry brings the old sessions back, and an unlisted card needs one to show.
                start({"pr": number, "action": "open", "new": True})
                opened.append("main (new conversation)")
            else:
                raise ActionError(f"#{number} could not be put back: {'; '.join(refused)}", 409)

        # Its reopened sessions draw the card even when the record of removed cards is unreadable.
        with contextlib.suppress(UnreadableState):
            workflow.set_merged_removed(number, False)
        workflow.forget_dismissed(number)
        board.forget_sessions()
        note = f" — reopened {', '.join(opened)}"
        if refused:
            note += f"; {', '.join(refused)} did not reopen"
        self._json(HTTPStatus.OK, {"ok": True, "message": f"#{number} is back{note}"})

    def _pull_worktree(self, board, number: str, branch: str = "") -> Path | None:
        """Returns the worktree a pull request's sessions run in, or None.

        The snapshot can miss a just-opened or dismissed pull, so the branch also
        comes from `branch` or GitHub, and is matched against git's worktrees too.
        """
        pull = board.pull(number) or {}
        if pull.get("worktree"):
            return Path(pull["worktree"])
        # A fork's branch name says nothing about a local branch of that name.
        if pull.get("fork"):
            return None
        branch = branch or str(pull.get("branch") or "").strip()
        if not branch and board.github is not None:
            found = board.github.lookup(number) or {}
            if found.get("isCrossRepository"):
                return None
            branch = str(found.get("headRefName") or "").strip()
        if not branch:
            return None
        for tree in board.snapshot().get("worktrees") or []:
            if tree.get("branch") == branch and tree.get("path"):
                return Path(tree["path"])
        provider = getattr(board, "worktrees", None)
        if provider is None:
            return None
        try:
            path = provider.path_of(branch)
        except RuntimeError:
            return None
        return Path(path) if path else None

    def _workflow(self, _query: dict) -> None:
        with self.server.pause.activity() as admitted:
            if admitted:
                self.server.last_workflow = workflow_poll.poll(self.server)
            result = self.server.last_workflow
            if not admitted:
                result = workflow_poll.over_cached(result, workflow_poll.paused(self.server))
        self._json(HTTPStatus.OK, result)

    def _read_pause(self, _query: dict) -> None:
        self._json(HTTPStatus.OK, self.server.pause.report())

    def _change_pause(self, payload: dict) -> None:
        if payload.get("manual") is True:
            self.server.pause.finish_manually()
        else:
            self.server.pause.set(payload.get("scope"), payload.get("paused"))
        self._json(HTTPStatus.OK, {"ok": True, **self.server.pause.report()})

    def _repos(self, _query: dict) -> None:
        """Serves the repos that can be added to Pullman."""
        self._json(HTTPStatus.OK, self._adder().offer())

    def _repos_post(self, payload: dict) -> None:
        """Adds a repo, says its folder and settings, forgets a failed one, or reads again."""
        repos, op = self._adder(), payload.get("op")
        if op == "place":
            self._json(HTTPStatus.OK, repos.place(payload))
        elif op == "refresh":
            self._reply(repos.refresh())
        elif op == "add":
            self._reply(repos.add(payload))
        elif op == "drop":
            self._reply(repos.drop(payload))
        else:
            raise ActionError("unknown repo action")

    def _adder(self):
        if self.server.repos is None:
            raise ActionError("this board cannot add repos", 409)
        if os.environ.get(config.CONFIG_ENV):
            why = f"${config.CONFIG_ENV} names one config for every repo. Start Pullman without it"
            raise ActionError(why, 409)
        return self.server.repos

    def _artifacts(self, query: dict) -> None:
        """Read shared file names for the visible PRs and work cards, never arbitrary paths."""
        self._json(HTTPStatus.OK, {"files": artifact_files(query)})

    def _artifact(self, query: dict) -> None:
        """Serves an upload, or a file `artifact_files` lists for the query, and nothing else."""
        path = (query.get("path") or [""])[0]
        source = None
        if state.stored_drop(path) or any(f["path"] == path for f in artifact_files(query)):
            source = session_outputs.open_file(path)
        if source is None:
            raise ActionError("the board has no such file to show", status=HTTPStatus.NOT_FOUND)
        with source:
            content_type = ARTIFACT_TYPES.get(Path(path).suffix.lower())
            if content_type is None:
                if b"\0" in source.read(TEXT_PROBE_BYTES):
                    raise ActionError(
                        "there is no preview for this kind of file",
                        status=HTTPStatus.UNSUPPORTED_MEDIA_TYPE,
                    )
                content_type = _TEXT
            self._send_file(source, os.fstat(source.fileno()).st_size, content_type)

    def _resumable(self, query: dict) -> None:
        """Returns the age of each conversation of a pull request that can be brought back."""
        pr = pr_number((query.get("pr") or [""])[0])
        # Every resumable kind is listed, since a reclaimed session's conversation is
        # otherwise unreachable. Claude files each one under the directory it ran in.
        pull = self.server.board.pull(pr) or {}
        cwd, home = self._conversation_homes(pull)
        # Other cards automatically reopen recent conversations on sight.
        merged = pull.get("state") == "MERGED"
        self._json(
            HTTPStatus.OK,
            {
                # The permission mode a new session of each agent starts in.
                "modes": {agent: driver_mode(agent) for agent in (agents.CLAUDE, agents.CODEX)},
                # Seconds since each conversation was last written.
                "resumable": {
                    kind: round(age)
                    for kind in RESUMABLE_KINDS
                    if (age := conversation_age(pr, kind, cwd, home, read_only=merged)) is not None
                },
            },
        )

    def _conversation_homes(self, pull: dict) -> tuple[Path, Path]:
        """Returns where a pull request's sessions run, and the main checkout, where a task
        session launches before it makes its worktree."""
        board = self.server.board
        worktree = pull.get("worktree")
        tree = Path(worktree) if worktree else None
        home = todos.main_checkout(board.cfg.repo_root)
        return (tree if tree and tree.is_dir() else home), home

    def _saved(self, query: dict) -> None:
        """Returns a conversation no agent runs: rendered for a terminal of `cols` columns, or
        without `cols` as the agent view's events. Antigravity runs only in the agent view, so
        it always gets the events. Starts nothing."""
        pr = pr_number((query.get("pr") or [""])[0])
        kind = (query.get("kind") or [""])[0]
        if kind not in RESUMABLE_KINDS:
            raise ActionError(f"kind must be one of {', '.join(RESUMABLE_KINDS)}")
        pull = self.server.board.pull(pr) or {}
        launch = saved_conversation(pr, kind, *self._conversation_homes(pull))
        if launch is None:
            raise ActionError("there is no saved conversation", HTTPStatus.NOT_FOUND)
        found = {"agent": launch.agent}
        cols = (query.get("cols") or [""])[0]
        if cols and launch.agent != agents.ANTIGRAVITY:
            width = min(int(cols), 500) if cols.isdecimal() else 0
            found["text"] = conversations.transcript_text(
                launch.conversation, width=width, live=False
            )
        else:
            name = sessions.session_name(pr, kind)
            events = saved_events(name, launch.conversation, launch.cwd)
            found |= {"session": name, "events": events}
            # What a message without a pick brings it back on.
            kept = keep_settings(launch, self.server.drivers)
            effort = None if kept.effort == efforts.OWN else kept.effort
            found |= {"model": kept.model, "effort": effort, "mode": opening_mode(kept)}
        self._json(HTTPStatus.OK, found)

    def _gate(self, payload: dict) -> None:
        board = self.server.board
        wanted = pr_number(payload.get("pr"))
        pull = board.pull(wanted) or {}
        tree = Path(pull["worktree"]) if pull.get("worktree") else None
        payload = {**payload, "sha": str(pull.get("head_sha") or "")}
        result = start_gate(payload, cwd=tree, gate=board.cfg.gate)
        self._reply(result)

    # -- terminal ----------------------------------------------------------

    def _asset(self, route: str) -> None:
        """Serves a stylesheet or script directly inside one of `ASSET_DIRS`.

        The resolved path must stay in that directory, so neither `..` nor a symlink
        can escape it.
        """
        folder, _, name = route.lstrip("/").rpartition("/")
        kind = ASSET_TYPES.get(Path(name).suffix)
        base = (WEB / folder).resolve()
        target = (base / name).resolve()
        if (
            folder not in ASSET_DIRS
            or kind is None
            or target.parent != base
            or not base.is_relative_to(WEB.resolve())
            or not target.is_file()
        ):
            self._error(HTTPStatus.NOT_FOUND, "no such asset")
            return
        self._send(HTTPStatus.OK, target.read_bytes(), kind)

    def _wanted_session(self, value: str) -> str:
        """Returns the session name rebuilt from its parts, refusing one the board does not own.

        Rebuilt rather than trusted, because the name reaches a zmx argument.
        """
        parsed = sessions.parse_name(str(value or "").strip())
        if not parsed:
            raise ActionError("that is not one of this board's sessions")
        return sessions.session_name(parsed[0], parsed[1])

    def _devices(self, _query: dict) -> None:
        board = self.server.board
        self._json(HTTPStatus.OK, list_devices(board.cfg.appruns, board.cfg.repo_root))

    def _adb_pair_status(self, query: dict) -> None:
        found = adbpair.status((query.get("id") or [""])[0])
        if found is None:
            self._error(HTTPStatus.NOT_FOUND, "no such pairing, or a newer one replaced it")
        else:
            self._json(HTTPStatus.OK, found)

    def _adb_pair(self, payload: dict) -> None:
        """Starts a QR pairing and returns its code, or cancels one."""
        if payload.get("action") == "cancel":
            adbpair.cancel(str(payload.get("id") or ""))
            self._json(HTTPStatus.OK, {"ok": True})
            return
        try:
            pairing = adbpair.start()
        except adbpair.PairError as exc:
            self._error(HTTPStatus.SERVICE_UNAVAILABLE, str(exc))
            return
        self._json(HTTPStatus.OK, {**pairing.view(), "svg": pairing.svg})

    def _pr_detail(self, query: dict) -> None:
        """Read one PR from GitHub independently of the board's author filter."""
        number = github_pr_number((query.get("number") or [""])[0])
        pull = read_detail(self.server.board, number)
        self._json(HTTPStatus.OK, {"ok": True, "pull": pull})

    def _pr_opening(self, query: dict) -> None:
        """Returns a pull request's description, reviewers and linked issues.

        With `held=1` it answers at once with the last conversation read, timeline included, if any.
        """
        number = github_pr_number((query.get("number") or [""])[0])
        held = (query.get("held") or [""])[0] == "1"
        provider = self.server.board.github
        found = provider.opening(number, held) if provider is not None else None
        if found is None:
            self._error(HTTPStatus.BAD_GATEWAY, "GitHub did not answer")
            return
        self._json(HTTPStatus.OK, {"ok": True, **found})

    def _pr_conversation(self, query: dict) -> None:
        """Returns a pull request's description, reviewers and timeline, read from GitHub."""
        number = github_pr_number((query.get("number") or [""])[0])
        board = self.server.board
        provider = board.github
        if provider is None:
            self._error(HTTPStatus.CONFLICT, "this board reads no GitHub repository")
            return
        # A pushed head re-reads at once, rather than waiting out the cache.
        pull = board.pull(number) or board.held_detail(number) or {}
        head = str(pull.get("head_sha") or "")
        found = provider.conversation(number, head)
        if found is None:
            self._error(HTTPStatus.BAD_GATEWAY, "GitHub did not answer")
            return
        self._json(HTTPStatus.OK, {"ok": True, **found})

    def _pr_commit_checks(self, query: dict) -> None:
        """Returns how the checks of each commit in a pull request's timeline stand."""
        number = github_pr_number((query.get("number") or [""])[0])
        provider = self.server.board.github
        checks = provider.commit_checks(number) if provider is not None else None
        if checks is None:
            self._error(HTTPStatus.BAD_GATEWAY, "GitHub did not answer")
            return
        self._json(HTTPStatus.OK, {"ok": True, "checks": checks})

    def _pr_files(self, query: dict) -> None:
        """Returns a pull request's changed files from GitHub, at its pushed head."""
        # Validated as a number because it reaches a `gh` argument.
        number = github_pr_number((query.get("number") or [""])[0])
        board = self.server.board
        pull = board.pull(number) or board.held_detail(number) or {}
        fresh = (query.get("fresh") or [""])[0] == "1"
        files = (
            board.github.files(number, pull.get("head_sha"), fresh, pull.get("base_sha"))
            if board.github
            else None
        )
        if files is None:
            self._error(HTTPStatus.BAD_GATEWAY, f"GitHub did not list the files of #{number}")
            return
        self._json(
            HTTPStatus.OK,
            {"ok": True, "head": files["head"], "base": files.get("base"), "files": files["files"]},
        )

    def _pr_file(self, query: dict) -> None:
        """Serves one version of a file a pull request changes, whole or the range asked for."""
        number = github_pr_number((query.get("number") or [""])[0])
        path, blob = ((query.get(name) or [""])[0] for name in ("path", "blob"))
        content_type = PREVIEW_TYPES.get(Path(path).suffix.lower())
        github = self.server.board.github
        try:
            with self._activity("/api/pr-file"):
                data = github.blob(number, path, blob) if github and content_type else None
        except (RuntimeError, OSError) as exc:
            raise ActionError(
                f"GitHub did not send the file: {exc}", status=HTTPStatus.BAD_GATEWAY
            ) from exc
        if data is None:
            raise ActionError(f"#{number} has no such file to show", status=HTTPStatus.NOT_FOUND)
        # A blob id names its contents, so they never change.
        cache = {"Cache-Control": "private, max-age=604800, immutable"}
        self._send_file(io.BytesIO(data), len(data), content_type, cache)

    def _pr_commits(self, query: dict) -> None:
        """Returns a pull request's recent commits from local git, uncached."""
        number = github_pr_number((query.get("number") or [""])[0])
        board = self.server.board
        pull = history_pull(board, number)
        if pull is None:
            self._error(
                HTTPStatus.NOT_FOUND, "that pull request is not in the board's current read"
            )
            return
        github = board.cfg.github
        project = project_name(github.repo if github else None, board.cfg.repo_root)
        with history_slot():
            commits = branch_history(board.cfg.repo_root, pull, project=project)
        self._json(HTTPStatus.OK, {"commits": commits, "limit": HISTORY_LIMIT})

    def _pr_commit(self, query: dict) -> None:
        """Returns the files one of a pull request's commits changed, from local git, uncached."""
        number = github_pr_number((query.get("number") or [""])[0])
        sha = (query.get("sha") or [""])[0]
        if not SHA.fullmatch(sha):
            self._error(HTTPStatus.BAD_REQUEST, "sha must be a commit's full hash")
            return
        board = self.server.board
        pull = history_pull(board, number)
        files = None
        if pull is not None:
            with history_slot():
                files = commit_files(board.cfg.repo_root, pull, sha)
        if files is None:
            self._error(HTTPStatus.NOT_FOUND, "that commit is not one of this pull request's")
            return
        self._json(HTTPStatus.OK, {"ok": True, "sha": sha, "files": files})

    def _refs(self, query: dict) -> None:
        """Returns the status of each `owner/repo#123` asked for, null for one GitHub hides."""
        wanted = query.get("ref") or []
        if len(wanted) > REFS_MAX or not all(REF.fullmatch(ref) for ref in wanted):
            self._error(
                HTTPStatus.BAD_REQUEST, f"ref must be owner/repo#number, {REFS_MAX} at most"
            )
            return
        provider = self.server.board.github
        states = provider.refs(wanted) if provider is not None else {}
        if wanted and not states:
            self._error(HTTPStatus.BAD_GATEWAY, "GitHub did not answer")
            return
        self._json(HTTPStatus.OK, {"ok": True, "states": states})

    def _ref_card(self, query: dict) -> None:
        """Returns what the popup on one `owner/repo#123` shows, null for one GitHub hides."""
        wanted = query.get("ref") or []
        if len(wanted) != 1 or not REF.fullmatch(wanted[0]):
            self._error(HTTPStatus.BAD_REQUEST, "ref must be one owner/repo#number")
            return
        provider = self.server.board.github
        cards = provider.ref_card(wanted[0]) if provider is not None else {}
        if not cards:
            self._error(HTTPStatus.BAD_GATEWAY, "GitHub did not answer")
            return
        self._json(HTTPStatus.OK, {"ok": True, "card": cards[wanted[0]]})

    def _mentionable(self, query: dict) -> None:
        """Returns the people a comment can mention, by the part of a name typed after `@`."""
        typed = (query.get("q") or [""])[0]
        if not MENTION_TYPED.fullmatch(typed):
            self._error(HTTPStatus.BAD_REQUEST, "q must be part of a GitHub login")
            return
        provider = self.server.board.github
        found = provider.mentionable(typed) if provider is not None else None
        if found is None:
            self._error(HTTPStatus.BAD_GATEWAY, "GitHub did not answer")
            return
        self._json(HTTPStatus.OK, {"ok": True, **found})

    def _search(self, query: dict) -> None:
        """Returns GitHub issues and pull requests matching the query, empty when unreachable."""
        wanted = (query.get("q") or [""])[0]
        provider = self.server.board.github
        found = provider.search(wanted) if provider is not None else []
        self._json(HTTPStatus.OK, {"ok": True, "query": wanted, "results": found})

    def _issues(self, query: dict) -> None:
        """Returns the open issues the board holds, or with `state=closed` one page of those."""
        provider = self.server.board.issues
        if (query.get("state") or ["open"])[0] != "closed":
            have = (query.get("have") or [""])[0]
            fresh = (query.get("fresh") or [""])[0] == "1"
            self._json(HTTPStatus.OK, {"ok": True, **provider.listing(have, fresh)})
            return
        page = provider.closed((query.get("after") or [""])[0] or None)
        if page is None:
            self._error(HTTPStatus.BAD_GATEWAY, "GitHub did not answer")
            return
        self._json(HTTPStatus.OK, {"ok": True, **page})

    def _issue(self, query: dict) -> None:
        """Returns one issue's description, timeline and links, read from GitHub."""
        number = pr_number((query.get("number") or [""])[0])
        found = self.server.board.issues.issue(number)
        if found is None:
            self._error(HTTPStatus.BAD_GATEWAY, f"GitHub did not return issue #{number}")
            return
        self._json(HTTPStatus.OK, {"ok": True, **found})

    def _issue_state(self, payload: dict) -> None:
        """Closes one issue with a reason and an optional comment, or opens it again."""
        number = pr_number(payload.get("number"))
        state, reason = payload.get("state"), payload.get("reason")
        if state not in ("open", "closed"):
            raise ActionError("state must be open or closed")
        if state == "closed" and reason not in CLOSE_REASONS:
            raise ActionError(f"reason must be one of {', '.join(CLOSE_REASONS)}")
        issues = self.server.board.issues
        try:
            issues.set_state(number, reason if state == "closed" else None)
        except RuntimeError as exc:
            what = "close" if state == "closed" else "reopen"
            raise ActionError(f"GitHub did not {what} #{number}: {exc}", 502) from exc
        comment, warning = str(payload.get("comment") or ""), None
        if state == "closed" and comment.strip():
            # The issue is closed by now, so a lost comment is told rather than failing the close.
            try:
                issues.comment(number, comment)
            except RuntimeError as exc:
                warning = f"#{number} is closed, but the comment was not posted: {exc}"
        self._json(HTTPStatus.OK, {"ok": True, "warning": warning})

    def _issue_options(self, _query: dict) -> None:
        """Returns the labels and milestones an issue can get."""
        try:
            found = self.server.board.issues.options()
        except RuntimeError as exc:
            raise ActionError(f"GitHub did not list the labels: {exc}", 502) from exc
        self._json(
            HTTPStatus.OK,
            {
                "ok": True,
                "labels": [{"name": x["name"], "color": x["color"]} for x in found["labels"]],
                "milestones": [x["title"] for x in found["milestones"]],
            },
        )

    def _issue_edit(self, payload: dict) -> None:
        """Puts a label on one issue or takes it off with `on` false, or sets its milestone."""
        number = pr_number(payload.get("number"))
        issues = self.server.board.issues
        label, milestone = payload.get("label"), payload.get("milestone")
        if label is not None:
            if not isinstance(label, str) or type(payload.get("on")) is not bool:
                raise ActionError("a label needs its name and whether it is on")
            write = partial(issues.set_label, number, label, payload["on"])
        elif "milestone" in payload and (milestone is None or isinstance(milestone, str)):
            write = partial(issues.set_milestone, number, milestone)
        else:
            raise ActionError("nothing to change was named")
        try:
            write()
        except RuntimeError as exc:
            raise ActionError(f"GitHub did not change #{number}: {exc}", 502) from exc
        self._json(HTTPStatus.OK, {"ok": True})

    def _issue_comment(self, payload: dict) -> None:
        """Posts a comment on an issue."""
        number = pr_number(payload.get("number"))
        text = comment_body(payload)
        try:
            self.server.board.issues.comment(number, text)
        except RuntimeError as exc:
            raise ActionError(f"GitHub did not post the comment: {exc}", 502) from exc
        self._json(HTTPStatus.OK, {"ok": True})

    def _issue_task(self, payload: dict) -> None:
        """Ticks or clears one task box of an issue's text on GitHub, and returns the text."""
        text = tick_task(self.server.board.issues, pr_number(payload.get("number")), payload)
        self._json(HTTPStatus.OK, {"ok": True, "text": text})

    def _issue_text(self, payload: dict) -> None:
        """Changes an issue's text or one of its comments on GitHub, as `set_text`."""
        text = set_text(self.server.board.issues, pr_number(payload.get("number")), payload)
        self._json(HTTPStatus.OK, {"ok": True, "text": text})

    def _pulls(self, query: dict) -> None:
        """Returns one numbered page of every author's pull requests, filtered as asked."""
        provider = self.server.board.github
        if provider is None:
            self._error(HTTPStatus.CONFLICT, "this board reads no GitHub repository")
            return
        filters = pull_filters(query)
        number = (query.get("page") or ["1"])[0]
        pages = SEARCH_CAP // PULL_LIST_PAGE
        if not (number.isascii() and number.isdigit()) or not 1 <= int(number) <= pages:
            self._error(HTTPStatus.BAD_REQUEST, f"no such page: {number}")
            return
        try:
            page = provider.pull_list(filters, int(number))
        except ValueError as exc:
            self._error(HTTPStatus.BAD_REQUEST, str(exc))
            return
        if page is None:
            self._error(HTTPStatus.BAD_GATEWAY, "GitHub did not answer")
            return
        self._json(HTTPStatus.OK, {"ok": True, **page})

    def _pull_counts(self, query: dict) -> None:
        """Returns what the pull request filters offer, with how many each would show."""
        provider = self.server.board.github
        if provider is None:
            self._error(HTTPStatus.CONFLICT, "this board reads no GitHub repository")
            return
        try:
            found = provider.pull_counts(pull_filters(query))
        except ValueError as exc:
            self._error(HTTPStatus.BAD_REQUEST, str(exc))
            return
        if found is None:
            self._error(HTTPStatus.BAD_GATEWAY, "GitHub did not answer")
            return
        self._json(HTTPStatus.OK, {"ok": True, **found})

    def _attached_terminal(self, name: str, engine) -> terminals.Terminal:
        """Returns the session's shared pty, opening it on first view.

        Both the history and the stream call this, so whichever runs first opens it.
        The history's padding and resume cursor are measured against this terminal.
        """
        drivers = self.server.drivers
        # A move kills the session, then creates it again, and a board that just started has
        # not rejoined its conversations yet. Either way the session is back shortly.
        deadline = time.monotonic() + MOVE_ATTACH_WAIT
        while time.monotonic() < deadline and (
            drivers.rejoining(name)
            or (account_moves.is_moving(name) and not backends.current().exists(name))
        ):
            time.sleep(0.2)
        if drivers.running(name) is not None:
            raise ActionError("that session runs in the agent view", HTTPStatus.CONFLICT)
        # `zmx attach` creates a bare shell under a name it does not hold.
        if not backends.current().exists(name):
            raise ActionError("that session has no terminal", HTTPStatus.CONFLICT)
        # The browser's last size, so attaching does not resize the pty and force a repaint.
        cols, rows = engine.preferred_size()
        # Mouse-reporting requests are stripped so click-and-drag selects text.
        return self.server.terminals.open(
            name,
            engine.attach_argv(name),
            size=(rows, cols),
            strip_mouse=True,
        )

    def _term_stream(self, query: dict) -> None:
        """Streams one session's output as server-sent events.

        Tabs on the same session share one pty, so they never fight over its size.
        """
        try:
            name = self._wanted_session((query.get("session") or [""])[0])
        except ActionError as exc:
            self._error(exc.status, str(exc), exc.retry)
            return
        engine = backends.current()
        if not engine.available():
            self._error(HTTPStatus.CONFLICT, f"{engine.kind} is not installed")
            return
        term = self._attached_terminal(name, engine)

        self.send_response(HTTPStatus.OK)
        self.send_header("Content-Type", "text/event-stream; charset=utf-8")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Connection", "close")
        self.close_connection = True
        self.end_headers()

        # The epoch tells a page that kept its terminal whether this is still the same
        # pty. `mouse` says the program wants mouse events, so the page sends the wheel
        # as the wheel rather than as page keys. `launched` says the agent was started just
        # now, so the page keeps the terminal hidden until the agent has drawn.
        hello = json.dumps(
            {"epoch": term.epoch, "mouse": term.wants_mouse, "launched": consume_fresh(name)}
        )
        self.wfile.write(f"event: backend\ndata: {hello}\n\n".encode())
        self.wfile.flush()

        # Resumes from `Last-Event-ID` on a browser reconnect, or from `from` when the
        # page opens a new stream for a terminal it kept. A cursor from another pty is
        # dropped, and the reader starts at the oldest retained byte.
        cursor = term.resume_cursor(
            self.headers.get("Last-Event-ID") or (query.get("from") or [""])[0]
        )
        # Registered so the terminal never trims bytes this reader has not read.
        rid = term.register_reader(cursor)
        try:
            # A cold session asks for mouse events after the hello, so a change is re-sent.
            announced_mouse = term.wants_mouse
            while term.alive:
                term.touched = time.time()
                if term.wants_mouse != announced_mouse:
                    announced_mouse = term.wants_mouse
                    again = json.dumps({"epoch": term.epoch, "mouse": announced_mouse})
                    self.wfile.write(f"event: backend\ndata: {again}\n\n".encode())
                    self.wfile.flush()
                # A cursor behind the oldest retained byte means bytes were lost, so
                # the stream marks the spot with a `gap` event.
                behind = cursor is not None and cursor < term.dropped
                chunk, cursor = term.read_from(cursor)
                term.update_reader(rid, cursor)
                if behind:
                    self.wfile.write(b"event: gap\ndata: {}\n\n")
                if chunk:
                    term.trace(chunk)
                    # Base64, since a newline in raw output would end the event early.
                    payload = base64.b64encode(chunk).decode("ascii")
                    # The id is the position after this chunk, which a reconnect sends back.
                    self.wfile.write(f"id: {term.epoch}:{cursor}\ndata: {payload}\n\n".encode())
                else:
                    # The heartbeat write fails once the tab is gone, ending the attachment.
                    self.wfile.write(b": .\n\n")
                self.wfile.flush()
                if not chunk:
                    time.sleep(0.05)
        except (BrokenPipeError, ConnectionResetError, OSError):
            pass
        finally:
            # Always, or a gone reader lets the buffer grow to its hard cap.
            term.drop_reader(rid)

    def _agent_stream(self, query: dict) -> None:
        """Streams a driver session's events as server-sent events: its history, then live.

        Each event's id is its `seq`, so a browser that reconnects resumes after the last one it
        got. The log is the source, with the events a full disk has not taken yet, so the stream
        is in order and holds no event twice. The history is trimmed to what a page draws. A
        `ready` event follows it, even an empty one.

        With `recent`, the older part of a long history from the start holds a tool call without
        its output and folder, and leaves out a subagent's steps. A `recent` event leads the
        history with `until`, which `/api/agent/earlier` takes to answer that part whole.
        """
        name = self._wanted_session((query.get("session") or [""])[0])
        resume = self.headers.get("Last-Event-ID") or (query.get("after") or ["0"])[0]
        try:
            after = max(0, int(resume))
        except ValueError as exc:
            raise ActionError("after must be a number") from exc
        path = log_path(name)
        until = recent_start(path) if query.get("recent") and not after else 0
        tail = LiveTail(path, light_until=until)
        board = self.server.drivers
        seen = board.version(name)

        self.send_response(HTTPStatus.OK)
        self.send_header("Content-Type", "text/event-stream; charset=utf-8")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Connection", "close")
        self.close_connection = True
        self.end_headers()

        written = time.monotonic()
        backlog = True
        try:
            if until:
                self.wfile.write(f'event: recent\ndata: {{"until": {until}}}\n\n'.encode())
            while not self.server.closed.is_set():
                events = trimmed_history(tail.events(after)) if backlog else tail.read(after)
                for event in events:
                    after = event["seq"]
                    self.wfile.write(f"id: {after}\ndata: {json.dumps(event)}\n\n".encode())
                if backlog:
                    # Ends the backlog, so a page draws it once rather than as it arrives.
                    self.wfile.write(b"event: ready\ndata: {}\n\n")
                if events or backlog or time.monotonic() - written >= AGENT_HEARTBEAT_SECONDS:
                    if not events and not backlog:
                        self.wfile.write(b": .\n\n")
                    self.wfile.flush()
                    written = time.monotonic()
                    backlog = False
                seen = board.wait(name, seen, AGENT_POLL_SECONDS)
        except OSError:
            pass

    def _agent_earlier(self, query: dict) -> None:
        """Answers the whole trimmed history of the log's lines that start before byte `until`."""
        name = self._wanted_session((query.get("session") or [""])[0])
        try:
            until = int((query.get("until") or [""])[0])
        except ValueError as exc:
            raise ActionError("until must be a number") from exc
        # Encoded one by one, since the board's other threads stand still during each `dumps`.
        events = b",".join(json.dumps(e).encode() for e in earlier_history(log_path(name), until))
        body = b'{"ok":true,"events":[' + events + b"]}"
        self._send(HTTPStatus.OK, body, "application/json; charset=utf-8")

    def _agent_output(self, query: dict) -> None:
        """Answers the whole output of a tool call whose end, numbered `seq`, the history cut."""
        name = self._wanted_session((query.get("session") or [""])[0])
        try:
            seq = int((query.get("seq") or [""])[0])
        except ValueError as exc:
            raise ActionError("seq must be a number") from exc
        output = logged_output(log_path(name), seq)
        if output is None:
            raise ActionError("the session's log no longer holds that output", 404)
        self._json(HTTPStatus.OK, {"ok": True, "output": output})

    def _agent_command(self, payload: dict) -> None:
        """Runs one of the page's commands on a driver session and answers its result.

        A message to a session whose agent exited resumes its conversation first. `move` moves
        the session to the view it names, on the same conversation. `restart` runs the agent
        view's session in a new host, on the same conversation.
        """
        name = self._wanted_session(payload.get("session", ""))
        number, kind = sessions.parse_name(name)
        if kind == sessions.QUESTION_KIND:
            raise ActionError("Use Chat to message this conversation", 409)
        if kind == sessions.ASK_KIND:
            raise ActionError("The earlier shared conversation is read only", 409)
        drivers, engine, board = self.server.drivers, backends.current(), self.server.board
        command = payload.get("command")
        restore = None
        if number.isdecimal() and kind != sessions.WORK_KIND:
            restore = partial(merged_worktrees.for_reply, board, number, kind)
        if command in ("move", "restart"):
            view = "agent" if command == "restart" else str(payload.get("view") or "")
            force, restart = bool(payload.get("force")), command == "restart"
            root = board.cfg.repo_root
            tree = self._pull_worktree(board, number) if restore else None
            switch_view(root, name, view, engine, drivers, force, restart, restore, tree)
            board.forget_sessions()
            self._json(HTTPStatus.OK, {"ok": True, "session": name, **drivers.describe(name)})
            return
        # Marked before the wait, so a restart about to begin sees the session was used.
        drivers.touch(name)
        deadline = time.monotonic() + MOVE_ATTACH_WAIT
        while (
            account_moves.is_moving(name) or drivers.rejoining(name)
        ) and time.monotonic() < deadline:
            time.sleep(0.05)
        if command == "send" and drivers.running(name) is None:
            if engine.exists(name):
                raise ActionError("that session runs in a terminal now, open it there", 409)
            tree = self._pull_worktree(board, number) if restore else None
            root = board.cfg.repo_root
            switch_view(root, name, "agent", engine, drivers, restore=restore, tree=tree)
            board.forget_sessions()
        subject = backlog_subject(name) if command in ("send", "steer") else None
        if subject is not None:
            # The driver reads idle until the new turn starts, so the wait could send into it.
            self.server.autosend.cancel(subject)
        try:
            result = drivers.command(name, payload)
        except AgentError as exc:
            raise ActionError(str(exc), HTTPStatus.CONFLICT) from exc
        if command in AGENT_ANSWERS:
            self.server.attention.rearm(name, time.time())
        self._json(HTTPStatus.OK, {"ok": True, "result": result})

    def _term_history(self, query: dict) -> None:
        """Serves what the session printed before the current pty attached.

        A pty can replay only what the session still holds. This record stops where
        the stream's replay starts, so the reader sees each part once.
        """
        try:
            name = self._wanted_session((query.get("session") or [""])[0])
        except ActionError as exc:
            self._error(exc.status, str(exc), exc.retry)
            return
        # The transcript file, as `claude --resume` reprints it, is the preferred
        # source. Scrollback misses the middle of long messages, which the UI paints
        # in place.
        parsed = sessions.parse_name(name)
        # A session the board just relaunched with a resume reprints everything
        # itself, so it gets an empty record. The stream that follows reports the launch.
        if is_fresh(name):
            self.send_response(HTTPStatus.OK)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Content-Length", "0")
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            return
        # Opened here, since the padding and cursor below need a terminal on a first view.
        engine = backends.current()
        try:
            term = self._attached_terminal(name, engine) if engine.available() else None
        except ActionError as exc:
            # Names the view the session shows in, so the page can move to it at once.
            body = {"error": str(exc), **self.server.drivers.describe(name)}
            self._json(exc.status, body)
            return
        # A session on the alternate screen redraws its own history, so a record would
        # show the conversation twice. Asked after the open, waiting for the attach to
        # set its modes, because a first view would otherwise read as normal screen.
        if term is not None and term.on_alternate_screen(wait=1.0):
            self.send_response(HTTPStatus.OK)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Content-Length", "0")
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            return
        cid = workflow.claude_id(*parsed) if parsed else None
        # The record stops where the attach's repaint starts, so the tail is not shown twice.
        screen = engine.screen(name) if engine.available() else ""
        if term is not None:
            # The replay starts at the last full paint, which can sit several
            # screenfuls behind the visible screen.
            screen = f"{screen}\n{conversations.screen_from_replay(term.replay_tail())}"
        # Wrapped to the terminal's width, so lines break at spaces, not mid-word.
        cols = (term.size or (0, 0))[1] if term is not None else 0
        body = conversations.transcript_text(cid or "", screen, cols).encode("utf-8", "replace")
        if not body:
            # Without a transcript, the session's scrollback: incomplete but clean.
            body = backends.current().history_above_screen(name).encode("utf-8", "replace")
        if not body and term is not None:
            # Last, the board's byte recording, stripped of sequences that would erase it.
            body = term.history_before_this_pty()
        if body and term is not None:
            # A screen of blank rows, because the stream's first frame erases the
            # viewport and would otherwise erase the record's tail. `term.size` is
            # `(rows, cols)`.
            rows = term.size[0] if term.size else 50
            body += b"\r\n" * max(rows, 10)
        self.send_response(HTTPStatus.OK)
        if term is not None:
            # The last full paint, not the live edge, where an idle session shows no
            # input box until it next prints. Prefixed by the pty's epoch.
            self.send_header("X-Board-Cursor", f"{term.epoch}:{term.frame_edge()}")
        self.send_header("Content-Type", "application/octet-stream")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        with contextlib.suppress(OSError):
            self.wfile.write(body)

    def _input_terminal(self, name: str) -> terminals.Terminal:
        """Returns the session's pty for typing, attaching one when a live session has none.

        A board restarted in place holds no pty until a page's stream reconnects, and a key
        typed before then still belongs to the session. A session that is not there is
        refused, since attaching to it would create a bare shell under its name.
        """
        term = self.server.terminals.get(name)
        if term is not None:
            return term
        engine = backends.current()
        if account_moves.is_moving(name) or not engine.available() or not engine.exists(name):
            raise ActionError("that session has no terminal open", 409)
        term = self._attached_terminal(name, engine)
        # A new pty echoes and line-edits what it is sent until the attach takes it over,
        # and Ctrl-C would end the attach. The attach's first output says it has.
        deadline = time.monotonic() + INPUT_ATTACH_WAIT
        while term.live_edge() == 0 and time.monotonic() < deadline:
            time.sleep(0.02)
        return term

    def _term_input(self, payload: dict) -> None:
        name = self._wanted_session(payload.get("session", ""))
        term = self._input_terminal(name)
        try:
            data = base64.b64decode(str(payload.get("data", "")), validate=True)
        except (ValueError, TypeError) as exc:
            raise ActionError("input must be base64") from exc
        if len(data) > 4096:
            raise ActionError("that is too much input for one request")
        term.write(data)
        self._json(HTTPStatus.OK, {"ok": True})

    def _term_paste(self, payload: dict) -> None:
        """Sends clipboard text into the pane as one bracketed paste.

        Separate from `/api/term/input`, which is capped at a few keystrokes.
        """
        name = self._wanted_session(payload.get("session", ""))
        text = str(payload.get("text", ""))
        if not text:
            raise ActionError("there is nothing to paste")
        if len(text) > MAX_PASTE_CHARS:
            raise ActionError(
                f"that is {len(text)} characters, more than the {MAX_PASTE_CHARS} a paste carries"
            )
        backends.current().paste(name, text)
        self._json(HTTPStatus.OK, {"ok": True, "chars": len(text)})

    def _drop(self, query: dict) -> None:
        """Stores a dropped or pasted file and returns its path.

        A browser never reveals a file's location, so a session gets its own copy. The
        name comes from the query, and `state.store_drop` reduces it to a bare filename.
        """
        name = (query.get("name") or [""])[0]
        try:
            length = int(self.headers.get("Content-Length") or 0)
        except ValueError as exc:
            raise ActionError("Content-Length is not a number") from exc
        path = store_upload(name, self.rfile, length)
        self._json(HTTPStatus.OK, {"ok": True, "path": str(path)})

    def _term_note(self, payload: dict) -> None:
        """Records in the terminal trace that the page discarded bytes it was sent."""
        name = self._wanted_session(payload.get("session", ""))
        term = self.server.terminals.get(name)
        if term is None:
            raise ActionError("that session has no terminal open", 409)
        term.note(str(payload.get("note", ""))[:400])
        self._json(HTTPStatus.OK, {"ok": True})

    def _term_resize(self, payload: dict) -> None:
        name = self._wanted_session(payload.get("session", ""))
        term = self.server.terminals.get(name)
        if term is None:
            raise ActionError("that session has no terminal open", 409)
        try:
            rows, cols = int(payload.get("rows", 24)), int(payload.get("cols", 80))
        except (TypeError, ValueError) as exc:
            raise ActionError("rows and cols must be numbers") from exc
        term.resize(rows, cols)
        # New sessions start at the remembered size, so the next attach does not
        # resize and repaint. `term.size` is the clamped size the pty accepted.
        if term.size:
            backends.current().remember_size(term.size[1], term.size[0])
        self._json(HTTPStatus.OK, {"ok": True, "rows": rows, "cols": cols})

    def _reprioritize(self, payload: dict) -> None:
        board = self.server.board
        # An unnamed pool means the default one.
        wanted = str(payload.get("pool", "") or "").strip()
        providers = [board.slots, *board.extra_slots] if board.slots else []
        provider = next((p for p in providers if p.name == wanted), None) if wanted else board.slots
        if wanted and provider is None:
            raise ActionError(f"no lane pool named '{wanted}' is configured")
        pool = provider.cfg if provider else None
        result = reprioritize(
            pool.control if pool else None,
            board.cfg.repo_root,
            payload,
            pool.control_pool if pool and provider and not provider.primary else None,
        )
        board.cache.expire("pool:lanes")
        board.cache.expire("history")
        self._reply(
            result,
            {"exit_code": result.exit_code, "command": result.command},
            HTTPStatus.OK if result.ok else HTTPStatus.CONFLICT,
        )

    def _restart(self, payload: dict) -> None:
        """Restarts the board in place on a worktree's Pullman, or on its launch code.

        The target is test-run first, so a broken one is refused while this board serves.
        """
        board = self.server.board
        home = restart.target(board.cfg.repo_root, payload.get("home"))
        launch = restart.launcher(home)
        busy = ActionError("the board is already restarting", HTTPStatus.SERVICE_UNAVAILABLE, True)
        if self.server.restart is not None:
            raise busy
        restart.preflight(launch)
        where = str(home) if home else "its launch code"
        with self.server.restart_lock:
            if self.server.restart is not None:
                raise busy
            port = self.server.server_address[1]
            self.server.restart = ([*launch, *restart.board_args(port)], where)
        # A client gone before the reply must not leave the restart recorded but never run.
        try:
            self._json(HTTPStatus.OK, {"ok": True, "message": f"restarting on {where}"})
        finally:
            threading.Thread(target=self.server.shutdown, daemon=True).start()

    def _refresh(self, payload: dict) -> None:
        name = str(payload.get("provider") or "").strip()
        if not name:
            raise ActionError("name the provider to refresh")
        keys = {
            "lanes": "pool:lanes",
            "history": "history",
            "worktrees": "worktrees",
            "cleanliness": "worktrees.clean",
            "github": "github",
        }
        key = keys.get(name, name)
        expired = self.server.board.cache.expire(key)
        # The review list is part of the merge queue, so its Refresh reads both.
        if key == "github":
            self.server.board.cache.expire("review")
        self._json(HTTPStatus.OK, {"ok": True, "provider": name, "had_cache": expired})

    def _configuration(self, payload: dict) -> None:
        try:
            result = config_editor.edit(self.server.board.cfg, payload)
        except (config.ConfigError, ValueError, TypeError, OSError, OverflowError) as exc:
            raise ActionError(str(exc), 409) from exc
        self._json(HTTPStatus.OK, {"ok": True, **result})

    def _settings(self, payload: dict) -> None:
        board = self.server.board
        try:
            names = claude.model_labels(board.cache) if "model" in payload else None
            result = settings_action(payload, board.lane_pool(), labels=names)
        finally:
            # Before the reply, because the page polls as soon as it has one. Also after a
            # failure, because the lane count is stored before the lanes are changed.
            board.forget_snapshot()
        self._reply(result)

    def _clipboard_files(self, params: dict) -> None:
        # A browser is handed a copied file's icon, not the file, so the paths come
        # from the system pasteboard. Empty for a text clipboard.
        paste = self.command == "POST"
        paths = clipboard_files(store=paste and params.get("store") is True, include_image=paste)
        self._json(HTTPStatus.OK, {"ok": True, "paths": paths})

    def _clipboard(self, payload: dict) -> None:
        self._reply(set_clipboard(payload))

    def _stored_drop(self, query: dict) -> Path:
        path = state.stored_drop((query.get("path") or [""])[0])
        if path is None:
            raise ActionError("the board holds no such file", status=HTTPStatus.NOT_FOUND)
        return path

    def _drop_image(self, query: dict) -> None:
        """Serves a picture the board stored. Any other file is refused, so none can run here."""
        path = self._stored_drop(query)
        content_type = DROP_IMAGE_TYPES.get(path.suffix.lower())
        if content_type is None:
            raise ActionError("that file is not a picture", status=HTTPStatus.NOT_FOUND)
        # Kept by the browser, since a stored file never changes and each redraw asks again.
        cache = {"Cache-Control": "private, max-age=604800, immutable"}
        self._send(HTTPStatus.OK, path.read_bytes(), content_type, cache)

    def _drop_look(self, query: dict) -> None:
        path = state.stored_drop((query.get("path") or [""])[0])
        # Said outright, since a 404 can also mean that the board lacks this route.
        self._json(HTTPStatus.OK, state.look_at_drop(path) if path else {"gone": True})

    def _reveal(self, payload: dict) -> None:
        self._reply(reveal_path(payload))

    def _open_editor(self, payload: dict) -> None:
        """Opens the worktree of a pull request or a task in the chosen editor.

        A pull request's branch is checked out first. A task card, named by `work`, only opens
        the worktree its session made.
        """
        board = self.server.board
        if card_id := str(payload.get("work") or ""):
            self._reply(open_in_editor({"path": str(self._work_worktree(board, card_id))}))
            return
        number = pr_number(payload.get("pr"))
        tree = self._pull_worktree(board, number)
        if tree is None or not tree.is_dir():
            # A rebuilt worktree is detached, so its branch does not find it.
            tree = merged_worktrees.rebuilt(board, number)
            if tree is None:
                tree = self._add_pull_worktree(board, number)
            elif merged_worktrees.outdated(board, number, tree):
                # The rebuilt worktree often has the name the branch's own would get.
                tree = self._add_pull_worktree(board, number, suffix=f"-{number}")
        self._reply(open_in_editor({"path": str(tree)}))

    def _work_worktree(self, board, card_id: str) -> Path:
        """Returns the worktree of the branch the task card's session works on."""
        card = next((c for c in board.work_cards() if str(c.get("id")) == card_id), None)
        branch = labels.work_branch(card) if card else ""
        for tree in board.snapshot().get("worktrees") or []:
            if branch and tree.get("branch") == branch and tree.get("path"):
                return Path(tree["path"])
        raise ActionError("that task has no worktree to open", 409)

    def _add_pull_worktree(self, board, number: str, **options) -> Path:
        pull = board.pull(number) or {}
        branch, fork = str(pull.get("branch") or "").strip(), bool(pull.get("fork"))
        if not branch and board.github is not None:
            found = board.github.lookup(number) or {}
            branch = str(found.get("headRefName") or "").strip()
            fork = bool(found.get("isCrossRepository"))
        provider = getattr(board, "worktrees", None)
        if not branch or provider is None:
            raise ActionError(f"#{number} has no branch the board can check out", 409)
        under = todos.main_checkout(board.cfg.repo_root) / ".claude" / "worktrees"
        try:
            path = provider.add_for_pull(int(number), branch, fork, under, **options)
        except RuntimeError as exc:
            raise ActionError(f"#{number} could not be checked out: {exc}", 409) from exc
        board.cache.expire("worktrees")
        return Path(path)

    def _project_css(self, _query: dict) -> None:
        """Serves the project's `[theme]` as a stylesheet, so the first paint is in its colours."""
        self._send(HTTPStatus.OK, project_css(self.server.board.cfg).encode(), ASSET_TYPES[".css"])

    def _board_theme_js(self, _query: dict) -> None:
        """Serves the board's mode and palette as a script the page runs before its first paint.

        The app window forgets `localStorage` on every launch, so only the board can
        tell a fresh window which look was picked.
        """
        look = {"mode": settings.mode(), "palette": settings.palette()}
        body = f"window.BOARD_THEME = {json.dumps(look)};\n"
        self._send(HTTPStatus.OK, body.encode(), ASSET_TYPES[".js"])

    def _healthz(self, _query: dict) -> None:
        self._json(HTTPStatus.OK, {"ok": True, "project": self.server.board.cfg.name})

    def _maybe_stop(self) -> None:
        if self.server.once:
            self.server.served.set()
            threading.Thread(target=self.server.shutdown, daemon=True).start()

    # -- route table -------------------------------------------------------

    # Exact paths only. Any other GET with an `ASSET_TYPES` suffix is an asset.
    GET_ROUTES: ClassVar[dict[str, Callable[[BoardHandler, dict], None]]] = {
        "/": _page,
        "/project.css": _project_css,
        "/board-theme.js": _board_theme_js,
        "/api/sessions": _sessions_list,
        "/api/coordinator/log": _coordinator_log,
        "/api/workflow": _workflow,
        "/api/resumable": _resumable,
        "/api/artifacts": _artifacts,
        "/api/artifact": _artifact,
        "/api/saved": _saved,
        "/api/backlog": _backlog,
        "/api/todo/handover": _handover,
        "/api/pr-commits": _pr_commits,
        "/api/pr-commit": _pr_commit,
        "/api/pr-detail": _pr_detail,
        "/api/pr-opening": _pr_opening,
        "/api/pr-conversation": _pr_conversation,
        "/api/pr-commit-checks": _pr_commit_checks,
        "/api/pr-files": _pr_files,
        "/api/pr-file": _pr_file,
        "/api/devices": _devices,
        "/api/adb-pair": _adb_pair_status,
        "/api/term": _term_stream,
        "/api/term/history": _term_history,
        "/api/agent": _agent_stream,
        "/api/agent/earlier": _agent_earlier,
        "/api/agent/output": _agent_output,
        "/api/state": _state,
        "/api/pause": _read_pause,
        "/api/history": _history,
        "/api/repos": _repos,
        "/api/refs": _refs,
        "/api/ref": _ref_card,
        "/api/mentionable": _mentionable,
        "/api/search": _search,
        "/api/pulls": _pulls,
        "/api/pulls/counts": _pull_counts,
        "/api/issues": _issues,
        "/api/issue": _issue,
        "/api/issue/options": _issue_options,
        "/api/clipboard/files": _clipboard_files,
        "/api/drop": _drop_image,
        "/api/drop/look": _drop_look,
        "/api/healthz": _healthz,
    }
    # Handed the parsed JSON body.
    POST_ROUTES: ClassVar[dict[str, Callable[[BoardHandler, dict], None]]] = {
        "/api/pause": _change_pause,
        "/api/reprioritize": _reprioritize,
        "/api/run": _start_run,
        "/api/run/stop": _stop_run,
        "/api/pr/dismiss": _dismiss,
        "/api/pr/pin": _pin,
        "/api/pr/hand": _hand,
        "/api/pr/ask-again": _ask_again,
        "/api/pr/restore": _restore_pr,
        "/api/pr/park": _park,
        "/api/pr/ready": _ready,
        "/api/pr/run": _run_button,
        "/api/pr/viewed": _pr_viewed,
        "/api/pr/comment": _pr_comment,
        "/api/pr/reply": _pr_reply,
        "/api/pr/resolve": _pr_resolve,
        "/api/pr/line-comment": _pr_line_comment,
        "/api/pr/review": _pr_review,
        "/api/pr/task": _pr_task,
        "/api/pr/text": _pr_text,
        "/api/pr/rerun": _pr_rerun,
        "/api/issue/state": _issue_state,
        "/api/issue/edit": _issue_edit,
        "/api/issue/comment": _issue_comment,
        "/api/issue/task": _issue_task,
        "/api/issue/text": _issue_text,
        "/api/backlog": _backlog_post,
        "/api/todo": _todo,
        "/api/categories": _categories,
        "/api/whats-left": _whats_left,
        "/api/account": _account,
        "/api/account/moved": _account_moved,
        "/api/adb-pair": _adb_pair,
        "/api/repos": _repos_post,
        "/api/settings": _settings,
        "/api/configuration": _configuration,
        "/api/session": _session,
        "/api/ask": _ask,
        "/api/coordinator": _coordinator,
        "/api/coordinator/message": _coordinator_message,
        "/api/term/input": _term_input,
        "/api/term/note": _term_note,
        "/api/term/resize": _term_resize,
        "/api/term/paste": _term_paste,
        "/api/agent": _agent_command,
        "/api/gate": _gate,
        "/api/refresh": _refresh,
        "/api/restart": _restart,
        "/api/clipboard": _clipboard,
        "/api/clipboard/files": _clipboard_files,
        "/api/reveal": _reveal,
        "/api/pr/open-editor": _open_editor,
    }
    # Handed the query, and read the raw body themselves.
    RAW_POST_ROUTES: ClassVar[dict[str, Callable[[BoardHandler, dict], None]]] = {
        "/api/drop": _drop,
    }


def mint_token() -> str:
    return secrets.token_urlsafe(24)


def same(supplied: str, secret: str) -> bool:
    """Compares in constant time. As bytes, since text a caller sent may not be ASCII."""
    return hmac.compare_digest(supplied.encode("utf-8", "replace"), secret.encode("utf-8"))


def set_cookie(name: str, value: str) -> str:
    """Returns a `Set-Cookie` value for the board's cookies.

    No `Secure` flag, because the board is plain HTTP and such a cookie would not be set.
    """
    return f"{name}={value}; HttpOnly; SameSite=Strict; Path=/; Max-Age=31536000"


def session_cookie_name(board: str) -> str:
    """Returns the session cookie's name for the board called `board`.

    Per board, because cookies are scoped by host and not by port.
    """
    return "pullman_" + re.sub(r"[^a-z0-9_]", "_", board.lower())


# Clear of the usual local servers (8000, 8080, 8443, Jupyter's 8888) and of 9000 and up.
PORT_RANGE = range(8700, 8850)


def default_ports(name: str) -> list[int]:
    """Returns the ports the board called `name` tries, in order, when no port is set.

    The first comes from a hash of the name, so a board keeps its URL across restarts.
    """
    start = int.from_bytes(hashlib.sha256(name.encode()).digest()[:4], "big")
    return [PORT_RANGE[(start + i) % len(PORT_RANGE)] for i in range(len(PORT_RANGE))]


def bind(
    name: str, port: int | None, make: Callable[[tuple[str, int]], LocalServer]
) -> LocalServer:
    """Returns the server `make` binds on `port`, else on the first free one of `default_ports`.

    With every default port taken, the last refusal is raised.
    """
    candidates = [port] if port is not None else default_ports(name)
    for candidate in candidates:
        try:
            return make(("127.0.0.1", candidate))
        except OSError as exc:
            if exc.errno not in (errno.EADDRINUSE, errno.EACCES) or candidate == candidates[-1]:
                raise
    raise AssertionError("no port was tried")


def serve(
    board: Board, port: int | None, *, once: bool = False, token: str | None = None
) -> BoardServer:
    """Binds the board to loopback on `port`, else on the first free one of `default_ports`.

    The caller runs `serve_forever`. Raises `OSError` as `bind` does.
    """
    # A restart drops the lane cap, so it is taken again, without stopping a build.
    with contextlib.suppress(OSError):
        board.apply_lane_cap()
    httpd = bind(
        board.cfg.name,
        port,
        lambda address: BoardServer(address, board, token or mint_token(), once),
    )
    threading.Thread(
        target=_keep_lane_cap, args=(httpd,), name="board-lane-cap", daemon=True
    ).start()
    # Marked before the first request, which would otherwise read these sessions as not running.
    httpd.drivers.expect_saved()
    # Its own thread, since resuming each Codex thread takes a round trip to the daemon.
    threading.Thread(target=httpd.drivers.reattach_all, name="board-drivers", daemon=True).start()
    if not httpd.pause.blocked():
        titles.backfill()
        categories.resume(httpd.pause.root)
    threading.Thread(target=httpd.pause.watch, name="board-pause", daemon=True).start()
    if board.trunk_red is not None and board.trunk_red.cfg.lead:
        threading.Thread(
            target=_keep_trunk_red, args=(httpd,), name="board-trunk-red", daemon=True
        ).start()
    if board.cfg.coordinator is not None:
        threading.Thread(
            target=_keep_coordinator, args=(httpd,), name="board-coordinator", daemon=True
        ).start()
    threading.Thread(
        target=claude_levels.watch, args=(httpd.closed,), name="board-claude-levels", daemon=True
    ).start()
    return httpd


def _keep_lane_cap(httpd: BoardServer) -> None:
    """Takes each lane a build over the cap gives up, before a queued build can.

    Its own timer, since the page's poll backs off and stops while no page is open.
    """
    while not httpd.closed.wait(LANE_CAP_TICK_SECONDS):
        with contextlib.suppress(OSError):
            httpd.board.apply_lane_cap()


def _keep_trunk_red(httpd: BoardServer) -> None:
    """Keeps one lead session on a red trunk, and wakes the sessions waiting on it.

    Its own timer, since no page may be open while the trunk is red.
    """
    while not httpd.closed.wait(trunkred.TICK_SECONDS):
        try:
            with httpd.pause.activity() as admitted:
                if admitted:
                    trunkred.supervise(httpd.board)
        except Exception as exc:  # noqa: BLE001 - a dead supervisor stops fixing the trunk for good
            print(f"board: trunk-red supervision failed: {type(exc).__name__}: {exc}", flush=True)


def _keep_coordinator(httpd: BoardServer) -> None:
    """Keeps the coordinator alive, and wakes it when a pull request moves."""
    while not httpd.closed.wait(coordinator.TICK_SECONDS):
        try:
            with httpd.pause.activity() as admitted:
                if admitted:
                    coordinator.supervise(httpd.board)
        except Exception as exc:  # noqa: BLE001 - a dead supervisor stops coordinating for good
            print(f"board: coordinator supervision failed: {type(exc).__name__}: {exc}", flush=True)
