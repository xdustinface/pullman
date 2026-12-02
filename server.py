"""The loopback HTTP surface.

The board reads a developer machine's build queue and can reorder it, so it is
treated as a privileged local surface even though it never leaves the loopback
interface. Four guards, checked in this order:

1. `Host` must name the loopback address the socket is bound to. A browser
   pointed at an attacker-controlled name that resolves to 127.0.0.1 sends that
   name in `Host`, so checking it is what closes DNS rebinding.
2. A per-launch random token must be present on every request. It is minted at
   startup and only ever appears in the URL the board itself opens.
3. A POST must carry `Content-Type: application/json`, which a cross-origin form
   or `<img>` cannot send without a preflight the board never answers.
4. A POST that carries an `Origin` at all must carry this board's own.

No CORS header is ever sent, so a browser will not hand a cross-origin script the
response even if it manages to make the request.
"""

from __future__ import annotations

import base64
import contextlib
import hashlib
import hmac
import json
import mimetypes
import os
import re
import secrets
import threading
import time
import traceback
from concurrent.futures import ThreadPoolExecutor
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlencode, urlparse

import account_moves
import adbpair
import attention
import backends
import backlog
import conversations
import coordinator
import devred
import labels
import sessions
import state
import terminals
import todos
import workflow
from actions import (
    RESUMABLE_KINDS,
    ActionError,
    account_action,
    attach_terminal,
    backlog_action,
    clipboard_files,
    conversation_age,
    conversation_cwd,
    conversation_file,
    list_devices,
    move_command,
    move_session,
    park_sessions,
    reap_detached,
    reprioritize,
    reveal_path,
    session_action,
    set_clipboard,
    settings_action,
    start_ask,
    start_coordinator,
    start_gate,
    start_run,
    stop_run,
    todo_action,
)
from actions import (
    consume_fresh as actions_consume_fresh,
)
from snapshot import HISTORY_LIMIT, Board, branch_history

TOKEN_HEADER = "X-Board-Token"
TOKEN_PARAM = "t"
# How often the board tidies after itself. The reaping itself lives in
# sessions.py and terminals.py; this is only the cadence.
#
# There is deliberately no idle timeout by default. A session for an open pull
# request is held state, not garbage — an address-first review's conversation
# is what /fix acts on, so reaping it for being hours idle breaks the Fix
# button and loses the findings. The bounds are the ones that mean something:
# a session never outlives its pull request, and the keep-warm count caps how
# many exist. An operator who wants an idle timeout anyway can set
# PATCHLY_BOARD_SESSION_TTL in seconds.
MAINTENANCE_INTERVAL = 300.0
# How many sessions the workflow poll reads at once. Eight because the work is
# waiting on subprocesses rather than burning CPU, and because the machine this
# runs on is usually busy with the builds the board exists to watch.
SESSION_FACT_WORKERS = 8
# How often the lane cap is put back in force. A queued build re-checks for a
# free lane every two seconds (`POLL_SECONDS` in build-slot.sh) and claims the
# lowest one, so a lane a finishing build gives up goes to whichever looks
# first. Looking several times per waiter poll is what lets the board take it.
LANE_CAP_TICK_SECONDS = 0.25
# How long a converge session may be silent before it is reported as idle
# rather than running. Generous: a Claude between agent turns can be quiet for
# a few seconds, and calling a live run idle is the worse error of the two.
CONVERGE_QUIET_SECONDS = 45.0
# How long a live converge run may go without any of its transcripts being
# written before it is reported as stalled. Its session sits silent at the
# prompt while the workflow works, so silence there is normal; its agents write
# on every reply and tool result, and a single tool call is capped well under
# this, so an hour of nothing is a run that is no longer moving.
CONVERGE_STALL_SECONDS = 3600.0
# How often sessions are checked for having outlived the macOS login. A login
# ends a few times a month, so checking on every poll would read the whole
# process table every two seconds to find nothing.
LOGIN_CHECK_SECONDS = 30.0
SESSION_TTL = float(os.environ.get("PATCHLY_BOARD_SESSION_TTL", 0)) or None
MAX_BODY_BYTES = 64 * 1024
# What one paste may carry. Comfortably above a stack trace or a log excerpt,
# and below the body cap so an oversized paste is refused with a sentence about
# pasting rather than a generic request-too-large.
MAX_PASTE_CHARS = 32 * 1024
# What one dropped or pasted file may carry. The upload is written to disk as
# it arrives and swept after `state.DROP_TTL_SECONDS`, so the cap only guards
# the disk against something truly huge, and a large log or crash dump fits.
MAX_DROP_BYTES = 1024 * 1024 * 1024
DROP_CHUNK_BYTES = 1024 * 1024
WEB = Path(__file__).resolve().parent / "web"
PAGE = WEB / "index.html"


# How often an open terminal asks whether its pane's view is frozen. Slow
# enough to cost nothing beside a stream that spins every 50ms, quick enough
# that the answer on screen is never stale for long.
COPY_MODE_POLL_SECONDS = 1.0
# How long an answer of "this pane is not in a mode" is trusted for.
#
# Derived from the poll rather than picked, because the stream loop above is
# what refreshes that answer: a window shorter than the interval refreshing it
# is stale most of the time, and every stale keystroke pays two tmux round
# trips before it reaches the pane. Typing is a queue on the page — one request
# at a time, each awaited — so a slow keystroke stalls every key behind it, and
# that is what "typing comes up laggy" was.
COPY_MODE_RECHECK_SECONDS = COPY_MODE_POLL_SECONDS * 1.5


def _copy_mode_stance(data: bytes, checked_at: float, now: float) -> str:
    """What to do about copy-mode before letting this input through.

    `check` asks tmux and cancels any mode; `skip` trusts a recent answer;
    `forget` throws that answer away without asking.

    `forget` is the case the throttle got wrong on its own. Only a wheel or an
    arrow key puts a pane into copy-mode, and those are exactly the input this
    never checks — so the board watched the one event that invalidates its
    cached answer go past and kept trusting the answer anyway. Scrolling and
    then typing inside the window left the keystrokes in copy-mode, where a
    slash opens a search prompt and everything after it disappears into that.
    """
    if not _is_typing(data):
        return "forget"
    return "check" if now - checked_at > COPY_MODE_RECHECK_SECONDS else "skip"


def _is_typing(data: bytes) -> bool:
    """Whether this input is somebody typing, rather than a key tmux should get.

    Wheel, arrow and function keys all arrive as escape sequences beginning
    `ESC [`, and those are precisely what copy-mode exists to interpret, so a
    payload that starts with one is left alone. Anything carrying a printable
    character or a return is a person entering text.
    """
    if data.startswith(b"\x1b["):
        return False
    return any(0x20 <= b <= 0x7E or b in (0x0A, 0x0D) for b in data)


def page_version() -> str:
    """A cheap fingerprint of the page as it is on disk right now.

    Size and mtime rather than a hash of the bytes: this is read on every state
    poll, and the question is only "is this a different file than the one the
    open tab was served".
    """
    try:
        st = PAGE.stat()
    except OSError:
        return "0"
    return f"{int(st.st_mtime)}-{st.st_size}"


def _without_panel_stamps(value):
    """`value` with every panel's own freshness fields dropped.

    A panel envelope, never anything inside one: `ts` on a lane event or a
    lease, and `stale` on an account's limits or a converge verdict, are all
    facts the page draws. The envelope is recognised by the two fields every
    panel has and nothing else here does.
    """
    if isinstance(value, dict):
        panel = "name" in value and "present" in value
        drop = {"ts", "stale"} if panel else set()
        return {k: _without_panel_stamps(v) for k, v in value.items() if k not in drop}
    if isinstance(value, list):
        return [_without_panel_stamps(v) for v in value]
    return value


def content_version(state: dict) -> str:
    """A fingerprint of everything on the board except how fresh each reading is.

    The ETag beside this covers the freshness stamps deliberately, so a 304 can
    promise the board has nothing newer to say at all, its own currency
    included. The cost of that promise was never traced through: the lane pool
    is on a one-second TTL and the page polls every two, so the stamp moves
    between every pair of polls and the ETag has therefore **never** matched.
    Measured over 90 polls on a 65-session fleet: not one 304, and the two
    payloads either side of a poll differed in ten leaves out of 482KB, every
    one of them a stamp. The page was rebuilding its whole deck twice a second
    to draw identical pixels, which is most of what made it unresponsive while
    the machine was loaded.

    So the page is given both. The ETag still means "nothing newer at all";
    this means "nothing you draw has moved", and lets the page repaint the
    stamps alone instead of everything.
    """
    stripped = _without_panel_stamps(state)
    body = json.dumps(stripped, separators=(",", ":"), sort_keys=True).encode("utf-8")
    return hashlib.sha256(body).hexdigest()[:32]


VENDOR = WEB / "vendor"


class BoardServer(ThreadingHTTPServer):
    """A threading server that carries the board, the token and the page."""

    daemon_threads = True
    allow_reuse_address = True

    def __init__(self, address: tuple[str, int], board: Board, token: str, once: bool) -> None:
        super().__init__(address, BoardHandler)
        self.board = board
        self.token = token
        self.once = once
        self.served = threading.Event()
        self.closed = threading.Event()
        self.terminals = terminals.Terminals()
        self.last_maintenance = 0.0
        # Sessions that printed something between the last two workflow polls.
        # Held across requests because "is it working" is a question about a
        # trend, and one request can only ever see a single moment of it.
        self.printed_last: set[str] = set()
        # How long each session has been parked waiting on a person. Held across
        # requests for the same reason: one poll sees a moment, and the question
        # is how long that moment has lasted.
        self.attention = attention.Watch()
        # Why each session still owed an account move is being left alone, as of
        # the last workflow poll, so the page can say rather than just count.
        self.move_waiting: dict[str, str] = {}
        # When sessions were last checked for having outlived the macOS login.
        self.login_checked_at = 0.0
        # What the page measured about itself in the browser actually showing
        # it. A headless render of the same markup answered "fits" while the
        # window on the desk did not, so the only trustworthy measurement is
        # one the real tab takes and posts back. Bounded and in memory: this is
        # a diagnostic, never board state.
        self.viewport_reports: list[dict] = []
        # When each session's pane was last known to be following its output,
        # so a burst of typing does not pay a tmux round trip per keystroke.
        # Written by whoever learns it: the input path when it cancels a mode,
        # and the open stream each time its poll finds the pane following. A
        # session missing from here is one nothing can currently vouch for,
        # which is the safe reading — the next keystroke asks tmux itself.
        self.copy_mode_checked: dict[str, float] = {}
        # What the browser is given to hold, derived from the token rather than
        # being the token: a cookie is the one credential that leaves this
        # process, so the token itself never has to. Deriving it rather than
        # minting a random one keeps a bookmark working across restarts, which
        # is the whole point of a stable token.
        self.session = hmac.new(
            token.encode("utf-8"), b"patchly-board-session", hashlib.sha256
        ).hexdigest()
        self.cookie = session_cookie_name(board.cfg.name)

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

    def server_close(self) -> None:
        self.closed.set()
        super().server_close()


class BoardHandler(BaseHTTPRequestHandler):
    server_version = "ops-board"
    sys_version = ""
    protocol_version = "HTTP/1.1"

    # -- plumbing ----------------------------------------------------------

    def log_message(self, fmt: str, *args) -> None:  # noqa: ARG002 - quiet by design
        """Stay quiet. A status board that narrates every 2s poll is unreadable."""

    def _send(self, status: int, body: bytes, content_type: str, extra: dict | None = None) -> None:
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Referrer-Policy", "no-referrer")
        for key, value in (extra or {}).items():
            self.send_header(key, value)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def _json(self, status: int, payload: dict, extra: dict | None = None) -> None:
        body = json.dumps(payload, separators=(",", ":")).encode("utf-8")
        self._send(status, body, "application/json; charset=utf-8", extra)

    def _error(self, status: int, message: str, retry: bool = False) -> None:
        body = {"error": message}
        if retry:
            # Marks a refusal a second press may override. The page reads
            # `res.ok` and never the status, so without this a refusal it is
            # allowed to insist past is indistinguishable from one it is not.
            body["retry"] = True
        self._json(status, body)

    # -- guards ------------------------------------------------------------

    def _authorised(self, query: dict) -> bool:
        supplied = self.headers.get(TOKEN_HEADER) or (query.get(TOKEN_PARAM) or [""])[0]
        if supplied and hmac.compare_digest(supplied, self.server.token):
            return True
        return hmac.compare_digest(self._session_cookie(), self.server.session)

    def _session_cookie(self) -> str:
        """This board's session cookie as the browser sent it, or empty."""
        raw = self.headers.get("Cookie") or ""
        for part in raw.split(";"):
            name, _, value = part.strip().partition("=")
            if name == self.server.cookie:
                return value
        return ""

    def _session_header(self) -> dict:
        """The cookie that replaces the token in the URL.

        `HttpOnly` keeps it away from page scripts, so an injected script or an
        extension reading the DOM cannot lift it. `SameSite=Strict` means it is
        never attached to a request another site started, which closes CSRF
        without relying on the Origin check alone. No `Secure`: the board is
        plain HTTP on loopback, and a `Secure` cookie would simply never be set.
        """
        return {
            "Set-Cookie": (
                f"{self.server.cookie}={self.server.session}; "
                "HttpOnly; SameSite=Strict; Path=/; Max-Age=31536000"
            )
        }

    def _host_ok(self) -> bool:
        host = (self.headers.get("Host") or "").strip().lower()
        return host in {h.lower() for h in self.server.hosts}

    def _post_ok(self, route: str) -> str | None:
        """None when the POST may proceed, otherwise the reason it may not.

        A dropped file is the one body that is not JSON, so it is allowed to be
        `application/octet-stream` instead. That keeps the guard's real
        property: an HTML form can only ever send urlencoded, multipart or
        plain text, so both of these still need a preflight this board never
        answers, and neither can be forged cross-origin.
        """
        content_type = (self.headers.get("Content-Type") or "").split(";")[0].strip().lower()
        allowed = ("application/json",)
        if route == "/api/drop":
            allowed += ("application/octet-stream",)
        if content_type not in allowed:
            return f"a POST to this board must be {' or '.join(allowed)}"
        origin = self.headers.get("Origin")
        if origin and origin not in self.server.origins:
            return "that Origin is not this board"
        return None

    # Whether anything has gone out on this connection yet. The stream route
    # sends its headers and then runs for as long as the tab is open, so a late
    # failure there must not try to prepend a second set of headers to a reply
    # already in flight.
    responded = False

    def end_headers(self) -> None:
        self.responded = True
        super().end_headers()

    def _body(self) -> dict:
        try:
            length = int(self.headers.get("Content-Length") or 0)
        except ValueError as exc:
            raise ActionError("Content-Length is not a number") from exc
        if length <= 0:
            return {}
        if length > MAX_BODY_BYTES:
            raise ActionError("the request body is too large")
        try:
            payload = json.loads(self.rfile.read(length).decode("utf-8"))
        except (ValueError, UnicodeDecodeError) as exc:
            raise ActionError(f"the request body is not JSON: {exc}") from exc
        if not isinstance(payload, dict):
            raise ActionError("the request body must be a JSON object")
        return payload

    # -- routes ------------------------------------------------------------

    def do_GET(self) -> None:  # noqa: N802 - BaseHTTPRequestHandler's contract
        parsed = urlparse(self.path)
        query = parse_qs(parsed.query)
        if not self._host_ok():
            self._error(HTTPStatus.FORBIDDEN, "unexpected Host header")
            return
        route = parsed.path.rstrip("/") or "/"
        if not self._authorised(query):
            # A browser landing on the board without its cookie is the ordinary
            # first visit and the ordinary bookmark-after-a-cookie-expired, not
            # an attack. Answering it with a JSON error is a dead end: it says
            # what is missing and nothing about how to get it. The page route
            # says what to do instead, in something a browser can render.
            if route == "/" and "text/html" in (self.headers.get("Accept") or ""):
                self._locked_page()
                return
            self._error(HTTPStatus.UNAUTHORIZED, "missing or wrong board token")
            return
        try:
            self._get_route(route, query)
        except ActionError as exc:
            self._error(exc.status, str(exc), exc.retry)
        except sessions.SessionError as exc:
            self._error(HTTPStatus.CONFLICT, str(exc))
        except Exception as exc:  # noqa: BLE001 - see the POST handler
            traceback.print_exc()
            if not self.responded:
                self._error(HTTPStatus.INTERNAL_SERVER_ERROR, f"the board hit an error: {exc}")
        self._maybe_stop()

    do_HEAD = do_GET

    def _get_route(self, route: str, query: dict) -> None:
        if route == "/":
            self._page(query=query)
        elif route.startswith("/vendor/"):
            self._vendor(route[len("/vendor/") :])
        elif route == "/api/sessions":
            self._sessions_list(query)
        elif route == "/api/workflow":
            self._workflow()
        elif route == "/api/review":
            self._review(query)
        elif route == "/api/backlog":
            self._backlog(query)
        elif route == "/api/pr-detail":
            self._pr_detail(query)
        elif route == "/api/pr-commits":
            self._pr_commits(query)
        elif route == "/api/devices":
            self._json(HTTPStatus.OK, list_devices())
        elif route == "/api/adb-pair":
            found = adbpair.status((query.get("id") or [""])[0])
            if found is None:
                self._error(HTTPStatus.NOT_FOUND, "no such pairing, or a newer one replaced it")
            else:
                self._json(HTTPStatus.OK, found)
        elif route == "/api/term":
            self._term_stream(query)
        elif route == "/api/term/history":
            self._term_history(query)
        elif route == "/api/state":
            self._state()
        elif route == "/api/history":
            self._history(query)
        elif route == "/api/viewport":
            self._json(HTTPStatus.OK, {"reports": self.server.viewport_reports})
        elif route == "/api/search":
            self._search(query)
        elif route == "/api/clipboard/files":
            # What the page is about to paste, read from the pasteboard rather
            # than from the page, which is handed a copied file's icon in place
            # of the file. Empty is the ordinary answer for a text clipboard,
            # and the page then falls back to the bytes it holds.
            self._json(HTTPStatus.OK, {"ok": True, "paths": clipboard_files()})
        elif route == "/api/healthz":
            self._json(HTTPStatus.OK, {"ok": True, "project": self.server.board.cfg.name})
        else:
            self._error(HTTPStatus.NOT_FOUND, "no such endpoint")

    def do_POST(self) -> None:  # noqa: N802 - BaseHTTPRequestHandler's contract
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
            # Ahead of `_body`, which is JSON under a small cap. A dropped file
            # is neither: it arrives as its own bytes, and a photo is orders of
            # magnitude past what a control message is allowed to be.
            if route == "/api/drop":
                self._drop(query)
                return
            payload = self._body()
            if route == "/api/reprioritize":
                self._reprioritize(payload)
            elif route == "/api/run":
                self._start_run(payload)
            elif route == "/api/run/stop":
                self._stop_run(payload)
            elif route == "/api/pr/dismiss":
                self._dismiss(payload)
            elif route == "/api/pr/pin":
                self._pin(payload)
            elif route == "/api/pr/restore":
                self._restore_pr(payload)
            elif route == "/api/pr/park":
                self._park(payload)
            elif route == "/api/backlog":
                self._backlog_post(payload)
            elif route == "/api/todo":
                self._todo(payload)
            elif route == "/api/account":
                self._account(payload)
            elif route == "/api/adb-pair":
                self._adb_pair(payload)
            elif route == "/api/settings":
                result = settings_action(payload, self.server.board.lane_pool())
                self._json(HTTPStatus.OK, {"ok": result.ok, "message": result.message})
            elif route == "/api/session":
                self._session(payload)
            elif route == "/api/ask":
                self._ask(payload)
            elif route == "/api/coordinator":
                self._coordinator(payload)
            elif route == "/api/term/input":
                self._term_input(payload)
            elif route == "/api/term/note":
                self._term_note(payload)
            elif route == "/api/term/resize":
                self._term_resize(payload)
            elif route == "/api/term/copy":
                self._term_copy(payload)
            elif route == "/api/term/resume":
                self._term_resume(payload)
            elif route == "/api/term/paste":
                self._term_paste(payload)
            elif route == "/api/gate":
                self._gate(payload)
            elif route == "/api/refresh":
                self._refresh(payload)
            elif route == "/api/viewport":
                self._viewport(payload)
            elif route == "/api/clipboard":
                result = set_clipboard(payload)
                self._json(HTTPStatus.OK, {"ok": result.ok, "message": result.message})
            elif route == "/api/reveal":
                result = reveal_path(payload)
                self._json(HTTPStatus.OK, {"ok": result.ok, "message": result.message})
            else:
                self._error(HTTPStatus.NOT_FOUND, "no such endpoint")
        except ActionError as exc:
            self._error(exc.status, str(exc), exc.retry)
        except sessions.SessionError as exc:
            # tmux refusing or not answering is an ordinary outcome here, not a
            # bug in the board, and it is not an `ActionError`, so before this it
            # escaped uncaught and the request got no reply at all.
            self._error(HTTPStatus.CONFLICT, str(exc))
        except Exception as exc:  # noqa: BLE001 - the alternative is no reply at all
            # An unexpected exception used to kill the handling thread before it
            # wrote anything, and a request that gets no response is reported by
            # the browser as a network error — the least informative thing it
            # could say, and indistinguishable from the board being down. Saying
            # what actually broke is strictly better than saying nothing.
            traceback.print_exc()
            if not self.responded:
                self._error(HTTPStatus.INTERNAL_SERVER_ERROR, f"the board hit an error: {exc}")
        self._maybe_stop()

    # -- handlers ----------------------------------------------------------

    # Deliberately does not carry the link it describes. The whole point of the
    # cookie exchange is that the token is not something an unauthenticated
    # caller can obtain, and printing it on the page anyone reaches would hand
    # it to exactly the request this is refusing.
    LOCKED = """<!doctype html><meta charset="utf-8">
<title>Patchly board — locked</title>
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

    def _page(self, *, query: dict | None = None) -> None:
        # A token in the URL is a bootstrap, not a session. It is exchanged for
        # the cookie once and then bounced to a clean address, so the secret
        # stops living in the address bar, in history, in a screen share, and in
        # anything an extension can read off the location. The board is then
        # reachable at a bare `http://127.0.0.1:<port>/`, which is what makes it
        # bookmarkable without the bookmark itself being the credential.
        query = query or {}
        if (query.get(TOKEN_PARAM) or [""])[0]:
            # Everything except the token is carried over. Dropping the whole
            # query string would break any link that says which pull request or
            # theme to open, and the bootstrap is exactly the moment such a link
            # is followed.
            rest = {k: v for k, v in query.items() if k != TOKEN_PARAM}
            tail = urlencode(rest, doseq=True)
            self.send_response(HTTPStatus.FOUND)
            self.send_header("Location", f"/?{tail}" if tail else "/")
            for name, value in self._session_header().items():
                self.send_header(name, value)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        try:
            body = PAGE.read_bytes()
        except OSError:
            self._error(HTTPStatus.INTERNAL_SERVER_ERROR, f"the page is missing at {PAGE}")
            return
        # Re-issued on every page load so a cookie that has aged out is renewed
        # by opening the board, rather than sending the reader back to find the
        # token again.
        self._send(HTTPStatus.OK, body, "text/html; charset=utf-8", self._session_header())

    def _state(self) -> None:
        """Serve the snapshot, with an ETag over everything but the clock.

        The ETag covers each panel's `ts` deliberately, so a 304 means the board
        has nothing newer to say, including about how fresh its readings are. A
        panel on a one-second TTL therefore re-reads and changes its timestamp
        every poll, and those polls do not 304. That is the honest trade: the
        alternative is a page that renders "as of 4m ago" for a pool the board
        re-read a second ago, and understating its own freshness is exactly the
        kind of quiet lie this board exists to avoid.

        What that trade cost was the part nobody measured. With the lane pool at
        a one-second TTL the ETag never matches at all, so the saving it was
        supposed to buy on the slower panels was never collected either, and the
        page repainted everything twice a second. `content_version` is the other
        half of the answer rather than a retreat from this one: the stamps stay
        in the ETag, and the page is told separately whether anything it draws
        has actually moved.
        """
        state = self.server.board.snapshot()
        # The page is long-lived: it polls for data but never re-fetches its own
        # HTML, so an edited board keeps rendering through the stylesheet the tab
        # booted with — indistinguishable from a fix that did not work, and the
        # cause of a long round of "it is still unchanged". The page compares
        # this against the version it started with and reloads itself once.
        state["page_version"] = page_version()
        volatile = state.pop("now")
        body = json.dumps(state, separators=(",", ":"), sort_keys=True).encode("utf-8")
        etag = '"' + hashlib.sha256(body).hexdigest()[:32] + '"'
        # Added after the ETag body, so what the page compares and what the
        # ETag covers stay two separate questions rather than one feeding the
        # other.
        state["content_version"] = content_version(state)
        state["now"] = volatile
        if self.headers.get("If-None-Match") == etag:
            self.send_response(HTTPStatus.NOT_MODIFIED)
            self.send_header("ETag", etag)
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            return
        self._json(HTTPStatus.OK, state, {"ETag": etag})

    def _viewport(self, payload: dict) -> None:
        """Record what the page measured about itself, in the real browser.

        Kept to the last few reports so a resize sweep is legible, and stamped
        with the page version the tab is running: a report from a stale tab
        describes a stylesheet that is no longer on disk, and reading it as
        current is the specific mistake this endpoint exists to prevent.
        """
        report = {
            "at": time.time(),
            "page_version": page_version(),
            **{k: v for k, v in payload.items() if isinstance(v, (int, float, str, bool, list))},
        }
        self.server.viewport_reports.append(report)
        del self.server.viewport_reports[:-8]
        self._json(HTTPStatus.OK, {"ok": True})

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
        """Start a device run. The build is detached, so this answers at once."""
        board = self.server.board
        cfg = board.cfg.appruns
        if cfg is None:
            raise ActionError("the app runner is not configured", 409)
        result = start_run(cfg.runner, board.cfg.repo_root, cfg.dir, payload)
        # The run writes its first status before it does anything slow, so drop
        # the cached panel and the next poll shows the slot as starting rather
        # than as whatever it held before.
        board.cache.expire("appruns")
        self._json(
            HTTPStatus.OK if result.ok else HTTPStatus.CONFLICT,
            {"ok": result.ok, "message": result.message, "command": result.command},
        )

    def _account(self, payload: dict) -> None:
        """Switch the active Claude account, or start a limits check of all of them."""
        board = self.server.board
        if board.accounts is None:
            raise ActionError("no Claude accounts are configured", 409)
        result = account_action(board.accounts, payload)
        # The next poll must show the account that is active now, not the one
        # cached before the click.
        board.cache.expire("accounts")
        self._json(HTTPStatus.OK, {"ok": result.ok, "message": result.message})

    def _stop_run(self, payload: dict) -> None:
        board = self.server.board
        cfg = board.cfg.appruns
        if cfg is None:
            raise ActionError("the app runner is not configured", 409)
        result = stop_run(cfg.dir, cfg.platforms, payload)
        board.cache.expire("appruns")
        self._json(HTTPStatus.OK, {"ok": result.ok, "message": result.message})

    def _session(self, payload: dict) -> None:
        """Open a PR's session, or type one of its commands into it."""
        board = self.server.board
        # The pull request's own worktree when the board knows one, so `/rebase`
        # and `/check` act on that branch rather than on whatever tree the board
        # itself happens to be running from.
        wanted = str(payload.get("pr", "")).strip().lstrip("#")
        tree = self._pull_worktree(board, wanted) if wanted.isdigit() else None
        pulls = board.snapshot().get("pulls") or []
        result = session_action(board.cfg.repo_root, payload, cwd=tree, pulls=pulls)
        # The live-session list is cached for ten seconds, so without this the
        # session that was just created cannot reach a card until that window
        # runs out — the board keeps answering out of the list it read before
        # the button was pressed. Every other handler that creates, ends or
        # restores a session already drops it here; this one was the exception,
        # and it is the one the operator presses most.
        board.forget_sessions()
        # The window is opened after the session is ready, and only when the
        # caller asked for one: Fix and Rebase are sent into a session the
        # operator is already looking at, so raising a second window over it
        # would be taking the screen for no reason.
        #
        # Asked for explicitly, never by default. The page has always named it
        # on every call, so the default only ever answered for something else —
        # and what it answered was a window that cannot work: the wrapper it
        # opens asks *tmux* whether the session exists, and on a backend that
        # is not tmux the answer is always no. So a caller that simply forgot
        # the field got an iTerm window over their screen saying the session it
        # had just created did not exist.
        if payload.get("attach", False):
            attach_terminal(result.command[0])
        self._json(
            HTTPStatus.OK,
            {"ok": result.ok, "message": result.message, "session": result.command[0]},
        )

    def _ask(self, payload: dict) -> None:
        """Open the ask session, starting it, or a fresh chat in it, as asked."""
        result = start_ask(self.server.board.cfg.repo_root, fresh=bool(payload.get("fresh")))
        self.server.board.forget_sessions()
        self._json(
            HTTPStatus.OK,
            {"ok": result.ok, "message": result.message, "session": result.command[0]},
        )

    def _coordinator(self, payload: dict) -> None:
        """Open the coordinator, starting it, or a fresh conversation in it, as asked.

        A session this starts is handed a pass at once, read from the same
        snapshot the supervisor uses, so pressing the button never opens one
        sitting idle until its next tick.
        """
        board = self.server.board
        cfg = board.cfg.coordinator
        if cfg is None or not cfg.enabled:
            raise ActionError("this board's config has no [coordinator] enabled", 409)
        trunk = board.cfg.github.trunk if board.cfg.github else "main"
        lines = coordinator.digest(board.snapshot().get("pulls") or [], trunk, time.time())
        prompt = coordinator.launch_message(lines, todos.main_checkout(board.cfg.repo_root))
        result = start_coordinator(
            board.cfg.repo_root, prompt, fresh=bool(payload.get("fresh")), model=cfg.model
        )
        board.forget_sessions()
        self._json(
            HTTPStatus.OK,
            {"ok": result.ok, "message": result.message, "session": result.command[0]},
        )

    def _sessions_list(self, query: dict) -> None:
        """Which sessions exist, optionally for one pull request.

        A read, so the page can show what is running and attach to it without
        having to start one to find out whether one was there.
        """
        engine = backends.current()
        wanted = str((query.get("pr") or [""])[0]).strip().lstrip("#")
        live = [
            {"name": s.name, "pr": s.pr, "kind": s.kind, "touched": s.touched}
            for s in engine.live()
            if not wanted or s.pr == wanted
        ]
        self._json(HTTPStatus.OK, {"sessions": live})

    def _todo(self, payload: dict) -> None:
        """The saved-prompt list: add, remove, or start one as a /pr session."""
        result, session = todo_action(self.server.board.cfg.repo_root, payload)
        self.server.board.forget_sessions()
        body = {"ok": result.ok, "message": result.message}
        if session:
            body["session"] = session
        if str(payload.get("action", "")) == "remove" and result.command:
            body["removed"] = result.command[0]
        self._json(HTTPStatus.OK, body)

    def _backlog(self, query: dict) -> None:
        """One session's queued prompts, read when its drawer is opened.

        A read rather than a field on the snapshot: the prompts are paragraphs,
        there is one list per session, and the page polls the snapshot every two
        seconds to render none of them. The counts ride the snapshot instead, so
        the drawer can say how many it holds without carrying what they say.
        """
        subject = (query.get("subject") or [""])[0]
        try:
            data = backlog.load(subject)
        except backlog.BacklogError as exc:
            raise ActionError(str(exc)) from exc
        self._json(HTTPStatus.OK, data)

    def _backlog_post(self, payload: dict) -> None:
        """Change a session's queue, or fire the top of it into the session."""
        try:
            result = backlog_action(payload)
        except backlog.BacklogError as exc:
            raise ActionError(str(exc)) from exc
        subject = backlog.clean_subject(payload.get("subject"))
        if str(payload.get("action", "")) == "run" and result.command:
            # The clock the "waiting" chip is drawn from counts how long a
            # session has sat at its prompt, and something was just typed into
            # this one. Left alone it would keep reporting the wait that ended
            # the moment this landed, which is the board contradicting an action
            # it took itself.
            self.server.attention.rearm(result.command[0], time.time())
        # Answered from the store rather than from what the page believed, so a
        # drawer never renders an order the disk disagrees with.
        body = {"ok": result.ok, "message": result.message}
        body.update(backlog.load(subject))
        self._json(HTTPStatus.OK, body)

    def _pin(self, payload: dict) -> None:
        """Hold a pull request at the top of its column, or let it fall back.

        A pull request is what GitHub says it is, so the pin is the board's own
        note about it and lives in the per-PR record beside the verdict and the
        gate rather than on the pull itself.
        """
        number = str(payload.get("pr", "")).strip()
        if not number.isdigit():
            raise ActionError("pr must be a pull request number")
        workflow.set_pinned(number, bool(payload.get("pinned")))
        self._json(HTTPStatus.OK, {"ok": True, "pinned": workflow.pinned(number)})

    def _dismiss(self, payload: dict) -> None:
        """Take a merged pull request off the board, reaping its sessions.

        This is the one deliberate exit for a closed pull's card: the card
        exists because sessions exist, so killing them is the removal. The
        conversations survive eviction (each session's minted id resumes), so
        this loses a screen entry, never history.
        """
        number = str(payload.get("pr", "")).strip()
        if not number.isdigit():
            raise ActionError("pr must be a pull request number")
        board = self.server.board
        engine = backends.current()
        held = [s for s in engine.live() if s.pr == number]
        names = [s.name for s in held]
        # Remembered before the kill, because after it there is nothing left to
        # read the answer off: the card is drawn from these sessions, so ending
        # them is what removes it. The conversations outlive them, so recording
        # which kinds were here is what lets the card be put back with its
        # history rather than as an empty stub.
        pull = next(
            (p for p in board.snapshot().get("pulls") or [] if str(p.get("number")) == number),
            None,
        )
        workflow.remember_dismissed(
            number,
            str(payload.get("title", "")).strip(),
            [s.kind for s in held if s.kind in RESUMABLE_KINDS],
            branch=(pull or {}).get("branch"),
        )
        for name in names:
            engine.kill(name)
        self.server.board.forget_sessions()
        # Asked again rather than assumed. The card is drawn *because* these
        # sessions are alive, so one that outlived its kill brings the card
        # back on the next poll — and the reader is told it was removed, which
        # makes the return look like the board losing track of what it was
        # asked. Saying so instead is the difference between a failure and a
        # mystery.
        left = [s.name for s in engine.live() if s.pr == number]
        if left:
            raise ActionError(
                f"#{number} still has {len(left)} session"
                f"{'s' if len(left) != 1 else ''} that would not end, "
                "so its card will come back",
                409,
            )
        suffix = f" — ended {len(names)} session{'s' if len(names) != 1 else ''}" if names else ""
        self._json(HTTPStatus.OK, {"ok": True, "message": f"#{number} removed{suffix}"})

    # kind -> the action that brings that kind back without replacing it.
    # `main` has no reopen action because its own open already resumes; the two
    # that mint a fresh id on their own buttons are exactly the two that need
    # one. A kind absent here is one whose conversation is not worth offering
    # back, so restoring simply does not reopen it.
    _RESTORE_ACTIONS = {"main": "open", "review": "reopen-review", "converge": "reopen-converge"}

    def _park(self, payload: dict) -> None:
        """End a pull request's sessions without taking its card off the board.

        The card of an open pull request is drawn from GitHub, so ending its
        sessions frees the memory and leaves everything else standing: the
        conversations resume on the next open, because the board opened them
        under ids it remembers.

        A merged or closed pull request is the one case this must refuse. Its
        card is drawn *from* those sessions, so parking them would remove it —
        which is the exit, not a park, and it reaps rather than resumes. Saying
        so is better than doing something the button does not claim to do.
        """
        number = str(payload.get("pr", "")).strip()
        if not number.isdigit():
            raise ActionError("pr must be a pull request number")
        board = self.server.board
        pull = next(
            (p for p in board.snapshot().get("pulls") or [] if str(p.get("number")) == number),
            None,
        )
        if pull is not None and pull.get("state") and pull["state"] != "OPEN":
            raise ActionError(
                f"#{number} is {str(pull['state']).lower()}, and its card is drawn from these "
                "sessions — parking them would remove it. Use Remove for that.",
                409,
            )
        engine = backends.current()
        if not engine.available():
            raise ActionError("tmux is not installed, so the board cannot hold sessions", 409)
        ended = park_sessions(engine, lambda s: s.pr == number and s.kind != sessions.WORK_KIND)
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
        """Put a dismissed pull request's card back, with its conversations.

        Restoring is not un-hiding a record: the card is drawn from live
        sessions, so it comes back by reopening the ones the dismissal ended.
        Each is reopened rather than started, so it resumes where it stopped
        instead of replacing what was there.

        A kind that will not reopen is reported and not fatal. Reopening three
        sessions and failing on the third would otherwise leave the pull request
        half restored and still in the list offering to do it again.
        """
        number = str(payload.get("pr", "")).strip()
        if not number.isdigit():
            raise ActionError("pr must be a pull request number")
        entry = next((e for e in workflow.recently_dismissed() if str(e.get("pr")) == number), None)
        if entry is None:
            raise ActionError(f"#{number} is not in the list of removed pull requests", 404)

        board = self.server.board
        tree = self._pull_worktree(board, number, str(entry.get("branch") or "").strip())
        recreated = None
        if tree is None:
            tree = recreated = self._recreate_conversation_folder(number, entry)

        opened, refused = [], []
        for kind in entry.get("kinds") or ["main"]:
            action = self._RESTORE_ACTIONS.get(kind)
            if action is None:
                continue
            try:
                session_action(board.cfg.repo_root, {"pr": number, "action": action}, cwd=tree)
                opened.append(kind)
            except ActionError as err:
                refused.append(f"{kind} ({err})")
        # Always reopen something. Every recorded kind refusing would otherwise
        # drop the entry while leaving the card gone, which is the removal all
        # over again with the undo spent.
        if not opened:
            if not refused:
                session_action(board.cfg.repo_root, {"pr": number, "action": "open"}, cwd=tree)
                opened.append("main")
            else:
                raise ActionError(f"#{number} could not be put back: {'; '.join(refused)}", 409)

        workflow.forget_dismissed(number)
        board.forget_sessions()
        note = f" — reopened {', '.join(opened)}"
        if refused:
            note += f"; {', '.join(refused)} did not reopen"
        if recreated is not None:
            note += (
                f". Its worktree went with the merge, so the conversation resumes in "
                f"{recreated} without the branch's code"
            )
        self._json(HTTPStatus.OK, {"ok": True, "message": f"#{number} is back{note}"})

    @staticmethod
    def _recreate_conversation_folder(number: str, entry: dict) -> Path | None:
        """An empty folder where a dismissed pull request's conversation ran.

        A merged pull request's worktree is torn down with its branch, and its
        card is drawn only from its sessions, so putting the card back means
        resuming a conversation whose folder is gone. Claude resumes a
        conversation only from the directory it ran in, so that directory is
        made again, empty. The conversation comes back whole; the code does not.

        Only ever a directory that does not exist: an existing one, whatever is
        in it, is never touched here.
        """
        for kind in entry.get("kinds") or []:
            cid = workflow.claude_id(number, kind)
            where = conversation_cwd(cid, existing_only=False) if cid else None
            if where is None:
                continue
            if where.exists():
                return where if where.is_dir() else None
            try:
                where.mkdir(parents=True)
            except OSError:
                return None
            return where
        return None

    def _pull_worktree(self, board, number: str, branch: str = "") -> Path | None:
        """The worktree a pull request's sessions run in, or None when it has none.

        The snapshot's open list is the cheapest answer, but it only holds pulls
        as of its last read. A pull opened a moment ago is not in it yet, and a
        dismissed one has already left it, so `converge` and `rebase`, which need
        the branch's worktree, would refuse while the tree sat on disk. The
        branch then comes from the caller (a dismissal records it), the open
        list, or GitHub's own record of the pull, and is matched first against
        the snapshot's worktrees and then against git's, since a worktree made
        with the pull is newer than the snapshot too.
        """
        snap = board.snapshot()
        for pull in snap.get("pulls") or []:
            if str(pull.get("number")) == number:
                if pull.get("worktree"):
                    return Path(pull["worktree"])
                branch = branch or str(pull.get("branch") or "").strip()
        if not branch and board.github is not None:
            branch = str((board.github.lookup(number) or {}).get("headRefName") or "").strip()
        if not branch:
            return None
        for tree in snap.get("worktrees") or []:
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

    def _maintain(self) -> None:
        """Reap what nobody can still want, on the poll the page already does.

        It rides the workflow poll because that is the one request guaranteed
        to keep arriving while anyone is looking at the board, throttled so
        the steady state stays one tmux list every few minutes. What it reaps:
        anything past the keep-warm count, abandoned terminal bridges, and the
        detached runs and gates that have exited since the last pass.
        Idle age is not on that list — an idle session for an open pull
        request is held state. Neither is a closed pull request's session: a
        merge session keeps working after the merge (rebasing stacked
        children), so its pull stays on the board as a merged card and only
        the card's dismiss button reaps it.
        """
        now = time.time()
        if now - self.server.last_maintenance < MAINTENANCE_INTERVAL:
            return
        self.server.last_maintenance = now
        engine = backends.current()
        killed = engine.reap(ttl=SESSION_TTL)
        gone = self.server.terminals.sweep()
        exited = reap_detached()
        # Backlogs whose card can no longer be put back. Keyed on the same
        # question the session pool asks, so a card in the trash keeps its
        # queue for exactly as long as the undo that would want it.
        dropped = backlog.prune(todos.remembered_ids())
        if killed or gone or exited or dropped:
            ended = killed + gone + [f"pid {pid}" for pid in exited] + dropped
            print(f"board: reaped {', '.join(ended)}", flush=True)

    def _session_facts(
        self, engine, live_sessions: list
    ) -> dict[str, tuple[bool, float | None, str]]:
        """`(exited, silent_for, screen)` per session, read concurrently.

        The work is a backend round trip per answer, so it is nearly all waiting
        and a small pool collapses it. Bounded rather than one thread per
        session: a fleet of sixty would otherwise launch sixty subprocesses at
        once on a machine already under the load that makes this slow.
        """
        if not live_sessions:
            return {}

        def read(sess) -> tuple[str, tuple[bool, float | None, str]]:
            return sess.name, (
                engine.exited(sess.name),
                engine.silent_for(sess.name),
                engine.screen(sess.name),
            )

        workers = min(SESSION_FACT_WORKERS, len(live_sessions))
        with ThreadPoolExecutor(max_workers=workers, thread_name_prefix="board-session") as pool:
            return dict(pool.map(read, live_sessions))

    def _workflow(self) -> None:
        """Where each pull request stands: reviews running, verdicts, gates.

        Pane text is only captured for review sessions that have not settled a
        verdict for the current head yet, so the steady state costs one tmux
        list per poll rather than a capture per session.
        """
        self._maintain()
        pulls = self.server.board.snapshot().get("pulls") or []
        engine = backends.current()
        live: dict[str, str] = {}
        converge: dict[str, str] = {}
        idle: set[str] = set()
        # Pull requests with a session still printing, whatever kind it is. A
        # merged card's only exit kills its sessions, and the session that
        # matters there is the merge run — which keeps working long after the
        # merge itself, rebasing stacked children and closing resolved issues.
        # Offering that exit mid-rebase is offering to kill the work, so the
        # button waits for silence. Deliberately not asked of the kind: whatever
        # is printing is work somebody is waiting on.
        #
        # "Printing" means on this poll *and* the one before, not "printed at
        # some point in the last threshold". A session that prints once is not
        # working, and one thing that prints once is opening it: attaching
        # repaints the screen, the resize announces itself, and Claude redraws
        # its prompt. Read as "printed recently" that made looking at an idle
        # session mark it busy for the whole window — so checking whether a
        # session was safe to remove was what took the button away. A working
        # Claude prints continuously, its own spinner included, so it satisfies
        # both polls and stays protected.
        busy: set[str] = set()
        printing: set[str] = set()
        work: dict[str, str] = {}
        # Todo id -> the pull request its `/pr` run opened, for the work cards
        # the page may fold into that pull request's card. Positive attribution
        # only: every way the link can fail leaves the id out of here, and the
        # page reads an absent id as "keep the work card where it is".
        folded: dict[str, str] = {}
        printed_before = self.server.printed_last
        by_pr = {str(p.get("number")): p for p in pulls}
        # Who is waiting on a person, gathered over every session the board owns
        # rather than only the ones that reach a card. A work session's card is
        # its todo, and the pull request it may also be attributed to is a
        # different card; both are answered from this one pass.
        watch = self.server.attention
        now = time.time()
        live_sessions = engine.live()
        # Every per-session fact this poll needs, read exactly once each.
        #
        # `exited` and `silent_for` were asked twice per session — once here and
        # again inside the state helper — and on this backend neither is a cheap
        # lookup: `exited` reads the whole session table and `silent_for` dumps
        # the session's entire scrollback to measure how much of it is new. At 29
        # sessions that was well over a hundred processes and a full history dump
        # per session on every poll, which is what made the board slow to answer
        # and slow to list its sessions at all.
        #
        # Gathered inside one batch and on a small pool. Each of these answers
        # costs a round trip to the backend, and on zmx two of them are answered
        # by dumping the session's scrollback — so the fleet was walked serially
        # at two dumps a session. The batch collapses that to one dump each and
        # the pool overlaps the waiting, which is nearly all of it. At 66
        # sessions the pair went from about 1.3s to under 0.2s, on a poll the
        # page repeats every two seconds.
        with engine.batch():
            facts = self._session_facts(engine, live_sessions)
        ended = {name: f[0] for name, f in facts.items()}
        quiet_for = {name: f[1] for name, f in facts.items()}
        waiting: dict[str, float | None] = {}
        for sess in live_sessions:
            watch.observe(sess.name, facts[sess.name][2], now)
            waiting[sess.name] = watch.waiting_since(sess.name, now)
        watch.forget({s.name for s in live_sessions})
        account_move = self._advance_account_move(engine, live_sessions, facts, waiting)
        work_attention = {
            s.pr: waiting[s.name]
            for s in live_sessions
            if s.kind == sessions.WORK_KIND and waiting[s.name] is not None
        }
        pr_waiting: dict[str, list[float | None]] = {}
        for sess in live_sessions:
            # Which pull request this session is really about, which for a `/pr`
            # run started from the todo list is not what it is keyed by. Resolved
            # before anything else in the loop so every answer below — busy,
            # liveness, the card's session state — is about the same pull
            # request rather than about a todo id nothing on the board matches.
            pr = self._attributed_pr(sess, by_pr)
            if pr is None:
                continue
            # A pull request may hold several sessions — its own, a converge, a
            # review — and it is only waiting on somebody when none of them is
            # working. One session still going is the pull request progressing,
            # whatever the others are parked on.
            pr_waiting.setdefault(pr, []).append(waiting[sess.name])
            quiet = quiet_for[sess.name]
            # Zero means the output grew since this was last asked, which is the
            # only reading that says anything happened *between* polls.
            if not ended[sess.name] and quiet == 0.0:
                printing.add(sess.name)
                if sess.name in printed_before:
                    busy.add(pr)
            if sess.kind == sessions.WORK_KIND:
                work[pr] = self._session_state(ended[sess.name], quiet)
                folded[sess.pr] = pr
                continue
            if sess.kind == "converge":
                state_now = self._session_state(ended[sess.name], quiet)
                if state_now == "idle" and (by_pr[pr].get("pr_run") or {}).get("running"):
                    state_now = self._quiet_run_state(workflow.claude_id(pr, "converge"), now)
                converge[pr] = state_now
                continue
            if not sess.is_review:
                continue
            record = workflow._load(pr)  # noqa: SLF001 - same package, shared store
            review = record.get("review") or {}
            head = str(by_pr[pr].get("head_sha") or "")
            if review.get("verdict") and review.get("sha") == head:
                # Settled for this head: report the record, skip the capture.
                continue
            # A session whose Claude has exited is not a review in progress.
            # Reporting one as running is how a card sat on "review running…"
            # for hours after the review had actually finished or died.
            if ended[sess.name]:
                continue
            live[pr] = engine.text(sess.name)
            # Same rule as converge: a review whose pane has stopped printing
            # is a session sitting at its prompt, not a review in progress.
            if quiet is not None and quiet >= CONVERGE_QUIET_SECONDS:
                idle.add(pr)
        # Recorded after the whole pass, so every session is compared against the
        # same previous poll rather than against a set being rewritten under it.
        self.server.printed_last = printing
        # Only where every one of the pull request's sessions is waiting, and
        # timed from the one that has waited longest, since that is how long the
        # pull request as a whole has been stalled.
        # Never a card whose converge stopped `base-broken`: its session sits at
        # its prompt because the board restarts it once dev is fixed, so there
        # is nothing for a person to answer there.
        attention_by_pr = {
            pr: min(held)
            for pr, held in pr_waiting.items()
            if held
            and all(h is not None for h in held)
            and not devred.waiting_on_dev(by_pr.get(pr))
        }
        snapshot = workflow.snapshot(pulls, live, converge, idle, work, attention_by_pr)
        self._json(
            HTTPStatus.OK,
            {
                "workflow": snapshot,
                # Read off the snapshot rather than re-opening every record: it
                # was just built from them. The page has always consumed this
                # key; nothing ever sent it, so every pin was written and then
                # dropped on the floor.
                "pins": sorted(pr for pr, entry in snapshot.items() if entry.get("pinned")),
                "busy": sorted(busy),
                "work_attention": work_attention,
                "work_folded": folded,
                "account_move": account_move,
            },
        )

    def _advance_account_move(
        self, engine, live_sessions: list, facts: dict, waiting: dict
    ) -> dict | None:
        """Move the next session that is at rest onto the account switched to.

        Rides the workflow poll because it already holds every fact the decision
        needs, read once: whether each Claude has exited, what is on its screen,
        and how long it has been at rest. One session is restarted at a time, off
        the request thread. Restarting a Claude costs a boot and a replay of its
        whole conversation, and sixty of those at once on a machine already busy
        enough to be switching accounts is exactly the load this board exists to
        warn about. One at a time, a poll apart, spreads them out.
        """
        rows = self._owe_login_restarts(engine, live_sessions)
        record = account_moves.pending()
        if record is None:
            self.server.move_waiting = {}
            return None
        owed = record["sessions"]
        if owed:
            by_name = {s.name: s for s in live_sessions}
            rows = rows or account_moves.process_table()
            repo_root = self.server.board.cfg.repo_root
            done: list[str] = []
            left: dict[str, str] = {}
            held: dict[str, str] = {}
            ready = None
            for name in owed:
                # First, because a relaunch kills the session before it starts
                # it again, and a poll in that gap finds no session at all.
                if account_moves.is_moving(name):
                    held[name] = "restarting now"
                    continue
                sess = by_name.get(name)
                if sess is None or name not in facts:
                    # Ended somewhere the board did not watch. Whatever reopens
                    # it starts a Claude, which reads the new login.
                    done.append(name)
                    continue
                launched_in, root = engine.launched(name)
                ended = facts[name][0]
                # Only a Claude positively seen to be gone is settled. A table or
                # a root that could not be read says nothing either way.
                if not ended and (rows is None or root is None):
                    held[name] = "what is running in it could not be read"
                    continue
                claude, busy_below = account_moves.claude_under(rows or [], root)
                term = self.server.terminals.get(name)
                command = launched_in and move_command(sess, launched_in, repo_root, None)
                transcript = command and conversation_file(sess, launched_in, repo_root)
                stuck = account_moves.stuck(record, name, transcript or None)
                verdict, why = account_moves.decide(
                    ended=ended,
                    running_claude=claude is not None,
                    conversation=bool(command),
                    tree=bool(command) and command[1].is_dir(),
                    reader=bool(term and term.has_readers),
                    busy_below=busy_below,
                    turn_open=account_moves.turn_open(transcript) if transcript else None,
                    screen=facts[name][2],
                    at_rest=waiting.get(name) is not None,
                    stuck=stuck,
                )
                if verdict == account_moves.DONE:
                    done.append(name)
                elif verdict == account_moves.LEAVE:
                    left[name] = why
                elif verdict == account_moves.MOVE and ready is None:
                    # The size it was judged at rest at, so the thread that
                    # kills it can tell whether it has woken since.
                    size = transcript.stat().st_size if transcript.exists() else -1
                    ready = (sess, launched_in, claude["command"], transcript, size, stuck)
                else:
                    held[name] = why or "waiting for another session to finish moving"
            account_moves.settle(done=done, left=left)
            if ready is not None and not any(account_moves.is_moving(n) for n in owed):
                self._move_in_background(*ready[:5], repo_root, ready[5])
                held[ready[0].name] = "restarting now"
            self.server.move_waiting = held
            record = account_moves.pending() or record
        return {
            "reason": record.get("reason", account_moves.ACCOUNT),
            "account": record.get("account"),
            "at": record.get("at"),
            "total": record.get("total", 0),
            "moved": len(record.get("moved", [])),
            "left": record.get("left", []),
            # Counted rather than derived from the rest: a session settled as
            # done (it exited, or ran no Claude) is in neither `moved` nor `left`.
            "owed": len(record.get("sessions", [])),
            "waiting": dict(self.server.move_waiting),
            "finished_at": record.get("finished_at"),
        }

    def _owe_login_restarts(self, engine, live_sessions: list) -> list[dict] | None:
        """Owe a restart to every session started before the current macOS login.

        Returns the process table when it was read, so the move that follows
        reuses it rather than reading it again.
        """
        now = time.time()
        if now - self.server.login_checked_at < LOGIN_CHECK_SECONDS:
            return None
        self.server.login_checked_at = now
        rows = account_moves.process_table()
        login_at = rows and account_moves.login_started(rows)
        if not login_at:
            return rows
        roots = {s.name: engine.launched(s.name)[1] for s in live_sessions}
        account_moves.owe_restart(account_moves.outlived_login(rows, roots, login_at), login_at)
        return rows

    def _move_in_background(
        self,
        sess,
        launched_in: Path,
        claude_command: str,
        transcript: Path,
        judged_size: int,
        repo_root: Path,
        stuck: bool = False,
    ) -> None:
        if not account_moves.claim(sess.name):
            return
        board = self.server.board
        term_manager = self.server.terminals

        def run() -> None:
            try:
                # Checked again at the last moment: somebody may have opened it
                # in the poll since it was judged at rest.
                term = term_manager.get(sess.name)
                if term and term.has_readers:
                    return
                # And whether it has woken. The verdict is a poll old, and a
                # background task's notification can start a turn inside that
                # gap; killing it then cuts the turn off mid-call, which is what
                # every interrupted move had in common. It stays owed, and the
                # next poll judges it afresh.
                if not account_moves.still_at_rest(transcript, judged_size, stuck):
                    return
                # A bridge nobody is reading still holds the old pane open.
                term_manager.close(sess.name)
                move_session(backends.current(), sess, repo_root, launched_in, claude_command)
                account_moves.settle(moved=[sess.name])
            except (ActionError, sessions.SessionError, OSError) as exc:
                account_moves.settle(left={sess.name: f"the restart failed: {exc}"})
            finally:
                account_moves.release(sess.name)
                board.forget_sessions()

        threading.Thread(target=run, name="board-account-move", daemon=True).start()

    @staticmethod
    def _session_state(ended: bool, quiet: float | None) -> str:
        """`running`, `idle` or `ended`, from facts the caller already has.

        The distinction the card depends on: a session existing is NOT its
        command running. Stopping converge leaves its Claude sitting at a
        prompt, which reported "running" for ever. A working Claude prints
        continuously — its spinner is output — so silence past the threshold is
        a session at its prompt.

        Takes the two readings rather than the backend, because asking for them
        here meant asking twice per session for facts the poll had already
        gathered, and on this backend neither is cheap.
        """
        if ended:
            return "ended"
        return "running" if quiet is not None and quiet < CONVERGE_QUIET_SECONDS else "idle"

    @staticmethod
    def _quiet_run_state(cid: str | None, now: float) -> str:
        """`running` or `stalled`, for a live run whose session has gone quiet.

        Only an hour of nothing written is called stalled. A transcript that
        cannot be found is no evidence, and calling a working run stuck is the
        worse error of the two.
        """
        written = conversations.last_written(cid)
        if written is not None and now - written >= CONVERGE_STALL_SECONDS:
            return "stalled"
        return "running"

    @staticmethod
    def _attributed_pr(sess: sessions.Session, by_pr: dict[str, dict]) -> str | None:
        """The pull request on the board this session belongs to, or None.

        For every kind but one that is what the session is keyed by. The
        exception is a `/pr` run started from the todo list: it is keyed by the
        todo id because no pull request existed when it began, and nothing
        re-keys it when the run opens one. So its own Claude is asked instead —
        `/pr` labels its session with the number the moment `gh pr create`
        returns, and the board already remembers which conversation that is.

        The branch is the fallback, and it is a fact rather than a guess. That
        second label is written when the worktree is made and the pull request
        one only once `gh pr create` returns, so a run that drops the later call
        leaves a session and a pull request that both name the same branch and
        nothing joining them — which is exactly what happened to the card this
        was written for. Matched only when *one* open pull request has that head
        branch: two would make it a choice, and choosing is the guessing this
        refuses to do.

        A work session naming no pull request and no branch on the board is
        attributed to nothing rather than guessed at: the card saying less is
        the state it was already in, and the card saying the wrong thing is the
        fault being fixed. Nothing is inferred from a title, a topic or a
        timestamp — a session claiming the wrong pull request is worse than one
        claiming none.

        Failing is safe because nothing is ever removed on the strength of a
        failure. The page folds a work card into a pull request's card only on
        a positive answer here, so every way this can return None — no label
        written yet, a pull request the board has not polled, a conversation id
        that no longer resolves — leaves both cards exactly where they are.
        """
        if sess.kind != sessions.WORK_KIND:
            return sess.pr if sess.pr in by_pr else None
        cid = workflow.claude_id(sess.pr, sessions.WORK_KIND)
        if not cid:
            return None
        named = next((pr for pr in labels.pull_requests(cid) if pr in by_pr), None)
        if named is not None:
            return named
        wanted = labels.branch(cid)
        if not wanted:
            return None
        on_branch = [pr for pr, pull in by_pr.items() if str(pull.get("branch") or "") == wanted]
        return on_branch[0] if len(on_branch) == 1 else None

    def _review(self, query: dict) -> None:
        """The saved output of a pull request's finished review.

        The review's session is reclaimed when it goes idle, so the findings
        outlive it here — a verdict with nothing behind it is half an answer.
        """
        pr = str((query.get("pr") or [""])[0]).strip().lstrip("#")
        if not pr.isdigit():
            self._error(HTTPStatus.BAD_REQUEST, "pr must be a pull request number")
            return
        record = workflow._load(pr)  # noqa: SLF001 - same package, shared store
        # Which conversations behind that output can still be reopened, so the
        # page only offers to bring back something that is really there.
        # Resolved against the pull request's own worktree, since that is where
        # its session ran and where Claude filed the conversation.
        #
        # Every kind, not only the review's. A converge session's own button
        # always mints a fresh conversation, so once its session is reclaimed the
        # one it was working in is on disk with nothing on the page pointing at
        # it — which is how pressing Converge cost a session pointer that had to
        # be recovered by hand.
        board = self.server.board
        tree = None
        for pull in board.snapshot().get("pulls") or []:
            if str(pull.get("number")) == pr:
                if pull.get("worktree"):
                    tree = Path(pull["worktree"])
                break
        # And the main checkout, because a `/pr` run launches there and works in
        # the worktree from there, so its conversation is filed against the
        # checkout. Asking only about the worktree is what reported "nothing to
        # bring back" over a live session and let the next press open an empty
        # conversation beside it.
        home = todos.main_checkout(board.cfg.repo_root)
        where = tree if tree and tree.is_dir() else home
        self._json(
            HTTPStatus.OK,
            {
                "review": record.get("review") or {},
                "text": workflow.review_text(pr),
                # Keyed by kind, valued in seconds since that conversation was
                # last written: the page brings a recent one back on sight and
                # leaves an old one behind a button, so the fact alone is not
                # enough to answer with.
                "resumable": {
                    kind: round(age)
                    for kind in RESUMABLE_KINDS
                    if (age := conversation_age(pr, kind, where, home)) is not None
                },
            },
        )

    def _gate(self, payload: dict) -> None:
        board = self.server.board
        wanted = str(payload.get("pr", "")).strip().lstrip("#")
        tree = None
        sha = ""
        for pull in board.snapshot().get("pulls") or []:
            if str(pull.get("number")) == wanted:
                sha = str(pull.get("head_sha") or "")
                if pull.get("worktree"):
                    tree = Path(pull["worktree"])
                break
        payload = {**payload, "sha": sha}
        result = start_gate(payload, cwd=tree)
        self._json(HTTPStatus.OK, {"ok": result.ok, "message": result.message})

    # -- terminal ----------------------------------------------------------

    def _vendor(self, name: str) -> None:
        """Serve a vendored asset.

        Resolved against the vendor directory and then checked to be inside it,
        so a traversal cannot walk out into the filesystem.
        """
        target = (VENDOR / name).resolve()
        if not str(target).startswith(str(VENDOR.resolve()) + "/") or not target.is_file():
            self._error(HTTPStatus.NOT_FOUND, "no such asset")
            return
        kind = mimetypes.guess_type(target.name)[0] or "application/octet-stream"
        self._send(HTTPStatus.OK, target.read_bytes(), kind)

    def _wanted_session(self, value: str) -> str:
        """A session name, validated as one this board owns.

        The name reaches a tmux argument, so it is rebuilt from its parts rather
        than trusted: anything that does not parse as one of ours is refused.
        """
        parsed = sessions.parse_name(str(value or "").strip())
        if not parsed:
            raise ActionError("that is not one of this board's sessions")
        return sessions.session_name(parsed[0], parsed[1])

    def _adb_pair(self, payload: dict) -> None:
        """Start a QR pairing, answering with its code, or cancel one."""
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
        """A pull request's description and linked issues, read on demand.

        Its own endpoint rather than a field on the snapshot: the snapshot is
        polled for every open pull request and this is wanted for at most one,
        when its drawer is opened. Answers `{}` rather than an error when the
        read fails, because an unreachable GitHub is a drawer that says it has
        nothing to show, not a broken board.
        """
        number = (query.get("number") or [""])[0].strip()
        # It reaches a `gh` argument, so it is a number or it is refused.
        if not number.isdigit():
            self._error(HTTPStatus.BAD_REQUEST, "that is not a pull request number")
            return
        provider = self.server.board.github
        detail = provider.detail(number) if provider is not None else None
        self._json(HTTPStatus.OK, detail or {"body": "", "issues": []})

    def _pr_commits(self, query: dict) -> None:
        """A pull request's recent commits, read from local git when its drawer opens.

        Never cached, unlike the description: a branch gains commits while its
        view is open, and the read is one local `git log`, not a GitHub call.
        """
        number = (query.get("number") or [""])[0].strip()
        board = self.server.board
        pull = next(
            (p for p in board.snapshot().get("pulls") or [] if str(p.get("number")) == number),
            None,
        )
        if pull is None:
            self._error(
                HTTPStatus.NOT_FOUND, "that pull request is not in the board's current read"
            )
            return
        commits = branch_history(board.cfg.repo_root, pull)
        self._json(HTTPStatus.OK, {"commits": commits, "limit": HISTORY_LIMIT})

    def _search(self, query: dict) -> None:
        """Issues and pull requests on GitHub matching what was typed.

        Asked only when the board's own search came back empty, which is what
        keeps this off the poll path entirely: it is a question about what is
        *not* here, and nothing on the board can answer it.

        An unreachable GitHub is an empty list rather than an error. The reader
        has already been told nothing local matched, and a red box under that
        adds a second failure to read where the honest answer is "nothing found
        anywhere".
        """
        wanted = (query.get("q") or [""])[0]
        provider = self.server.board.github
        found = provider.search(wanted) if provider is not None else []
        self._json(HTTPStatus.OK, {"ok": True, "query": wanted, "results": found})

    def _attached_terminal(self, name: str, engine) -> terminals.Terminal:
        """The pty for a session, opened if this is the first view of it.

        Shared by the history and the stream because which of the two runs
        first decided whether the reader saw their conversation or watched it
        be erased. The history's padding and its resume cursor are both
        measured against a terminal, so served without one they were simply
        absent — and on a first view there was none, because the stream that
        creates it runs second. The stream then replayed the attach's own
        `ESC[2J` straight over the transcript just written, which erases the
        viewport: the reader got their history and lost the tail of it a frame
        later. Opening here is what makes a first view behave like every later
        one. Idempotent, so the stream's own open returns this same terminal.
        """
        # The tmux server outlives board restarts, so a session created before
        # scrolling existed would otherwise stay wheel-deaf for ever. It rides
        # every attach, which it can afford to because a server already carrying
        # the settings is one cheap read rather than the whole set — and this
        # runs before the response headers, so whatever it costs is time the
        # terminal spends blank.
        engine.prepare()
        # Attach at the size the browser last reported rather than at a default,
        # so this attachment does not itself resize the window. tmux bakes the
        # width a line was written at into the scrollback and never reflows it,
        # so an attach that changes the size makes the program repaint and
        # leaves that repaint in the history beside the differently-wrapped copy
        # it replaced.
        cols, rows = engine.preferred_size()
        # Sessions made before the board pinned sizes are still on `window-size
        # latest`, where this attach would resize the window and make whatever is
        # running repaint its whole transcript into the scrollback. Pinning is
        # two tmux calls and it is what stops that, so it rides the attach until
        # every session predating it has been opened once.
        engine.pin_size(name, cols, rows)
        return self.server.terminals.open(
            name,
            engine.attach_argv(name),
            size=(rows, cols),
            strip_mouse=not engine.needs_mouse_reporting,
        )

    def _term_stream(self, query: dict) -> None:
        """Stream one session's output as server-sent events.

        The pseudo-terminal is opened on demand and shared, so two tabs on the
        same pull request watch one attachment rather than fighting over the
        session's window size.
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
        # A stream that never ends has no length to declare, so the connection is
        # closed at the end rather than kept alive waiting for one.
        self.send_header("Connection", "close")
        self.close_connection = True
        self.end_headers()

        # Base64, because terminal output is arbitrary bytes and an event stream
        # is line-delimited text: a newline in the payload would end the event
        # early and corrupt the screen.
        # Said before anything else, because the page behaves differently
        # depending on who owns the scrollback and it must not guess. The epoch
        # rides along so a page that kept its terminal across a re-attach can
        # tell whether it is still looking at the same pty: a session replaced
        # behind its name comes back under a new one, and what is on screen then
        # belongs to a terminal that no longer exists.
        # `mouse` says the far side asked to be sent mouse events, which the
        # board filtered out on this backend to keep click-and-drag selection
        # in the browser. The page still needs to know, because it is what
        # makes the wheel deliverable as the wheel rather than as a page key.
        hello = json.dumps({"kind": engine.kind, "epoch": term.epoch, "mouse": term.wants_mouse})
        self.wfile.write(f"event: backend\ndata: {hello}\n\n".encode())
        self.wfile.flush()

        # Registered for the stream's whole life, so the terminal's trim stays
        # behind this reader's position: a browser stalled a few seconds behind
        # a streaming repaint must catch up to everything, not to everything
        # minus the bytes that were cut while it was behind.
        # Where this reader had got to, if the browser is re-establishing a stream
        # it already had. An event source reconnects on its own and sends back the
        # id of the last event it saw, which is the only way the resumed stream
        # can carry on from the same byte — without it the reader restarts at
        # whatever survived the trim meanwhile, and everything in between is gone
        # from its transcript with nothing to say so.
        # Honoured only when it was measured in the pty now being read. A cursor
        # is a byte offset into one terminal's buffer and means nothing in
        # another's, so an id carried across a new pty is dropped and the reader
        # starts from the oldest byte that terminal still holds — a repaint,
        # rather than a silent skip to the live edge with everything in between
        # missing.
        #
        # An event source only sends that header when the *browser* reconnects a
        # stream it still owns. A page that closes one stream and opens another
        # for the same session sends nothing, so the reader would start again at
        # the oldest retained byte — a full repaint. That is fine for a terminal
        # being built from nothing and wrong for one being kept, which would
        # then hold the backlog twice, so the page names its position in the
        # query instead. Validated identically either way: an offset from
        # another pty is refused rather than trusted.
        cursor = term.resume_cursor(
            self.headers.get("Last-Event-ID") or (query.get("from") or [""])[0]
        )
        rid = term.register_reader(cursor)
        try:
            # Whether the pane's view is frozen at a scroll position, and when
            # that was last asked. A pane in copy-mode stops following output,
            # so the stream goes quiet and the terminal reads as stale — with
            # nothing on screen to say the view is paused rather than the work
            # stopped. Asked on an interval rather than per pass: it is a tmux
            # round trip, and the loop spins every 50ms.
            paused: bool | None = None
            asked = 0.0
            # What the hello said, so the page is told again if it stops being
            # true. A session opened from cold has produced no output yet when
            # the hello is written, so its request to be sent mouse events
            # arrives a moment later — and a page that only ever heard the
            # first answer would scroll that session by the page for as long as
            # it stayed open.
            announced_mouse = term.wants_mouse
            while term.alive:
                term.touched = time.time()
                now = time.time()
                if term.wants_mouse != announced_mouse:
                    announced_mouse = term.wants_mouse
                    again = json.dumps(
                        {"kind": engine.kind, "epoch": term.epoch, "mouse": announced_mouse}
                    )
                    self.wfile.write(f"event: backend\ndata: {again}\n\n".encode())
                    self.wfile.flush()
                if now - asked > COPY_MODE_POLL_SECONDS:
                    asked = now
                    engine = backends.current()
                    in_mode, scroll = engine.view_state(name)
                    # In a mode but sitting at the bottom is not "scrolled up",
                    # and it is also not worth being in: copy-mode stops the
                    # pane following its output, so a pane left there by a drag
                    # that only selected would freeze for no reason the reader
                    # can see. Put it back rather than reporting it.
                    if in_mode and scroll == 0:
                        engine.focus(name)
                        in_mode = False
                    # This poll is a tmux read the keystroke path would
                    # otherwise have to make for itself, so its answer is
                    # published rather than thrown away: a pane found following
                    # its output is vouched for, and one genuinely scrolled back
                    # withdraws any earlier voucher, so the next thing typed
                    # cancels the mode instead of disappearing into it.
                    if in_mode:
                        self.server.copy_mode_checked.pop(name, None)
                    else:
                        self.server.copy_mode_checked[name] = time.time()
                    live = in_mode
                    if live != paused:
                        paused = live
                        self.wfile.write(
                            f"event: paused\ndata: {json.dumps({'paused': live})}\n\n".encode()
                        )
                        self.wfile.flush()
                # A cursor behind the oldest retained byte means those bytes are
                # genuinely gone — whether the trim ran over a lagging reader or
                # over one that was mid-reconnect. Said out loud at the exact
                # spot in the stream, so the reader sees a labelled seam where
                # the loss is rather than a silent hole. This covers the resumed
                # cursor too, which is how a reconnect used to lose text without
                # anything reporting it.
                behind = cursor is not None and cursor < term.dropped
                chunk, cursor = term.read_from(cursor)
                term.update_reader(rid, cursor)
                if behind:
                    self.wfile.write(b"event: gap\ndata: {}\n\n")
                if chunk:
                    # Recorded before it is encoded, so the trace is the bytes
                    # themselves rather than this hop's rendering of them.
                    term.trace(chunk)
                    payload = base64.b64encode(chunk).decode("ascii")
                    # Stamped with the position after this chunk: an event source
                    # hands the last id it saw back on reconnect, and that is what
                    # lets the stream resume on the same byte instead of on
                    # whatever is left.
                    self.wfile.write(f"id: {term.epoch}:{cursor}\ndata: {payload}\n\n".encode())
                else:
                    # Also how an abandoned tab is noticed: this write fails as
                    # soon as the reader has gone, which ends the attachment
                    # rather than leaving a tmux client on a window nobody reads.
                    self.wfile.write(b": .\n\n")
                self.wfile.flush()
                if not chunk:
                    time.sleep(0.05)
        except (BrokenPipeError, ConnectionResetError, OSError):
            pass
        finally:
            # Certain, or a gone reader pins the buffer to the runaway cap.
            term.drop_reader(rid)

    def _term_history(self, query: dict) -> None:
        """Everything this session printed before the terminal now attached.

        The half the live stream can never send. A board terminal is a pty
        attached to the session, so it can only ever replay what the *session*
        still holds — and a session whose scrollback has rolled, or that was
        reclaimed while idle and re-attached later, has nothing older to give.
        Measured on a real report: 209 KB delivered over six hours, 22 KB left
        in the session, and the terminal showed exactly that 22 KB.

        So the board serves its own record instead, bounded above by where the
        current pty began. The stream replays from there, so the two meet
        exactly once and the reader is handed each byte a single time.
        """
        try:
            name = self._wanted_session((query.get("session") or [""])[0])
        except ActionError as exc:
            self._error(exc.status, str(exc), exc.retry)
            return
        # The conversation transcript as `claude --resume` would reprint it,
        # and the position the stream should start at so it never replays the
        # backlog behind it.
        #
        # The transcript file is the only faithful source, and every earlier
        # attempt failed by reaching for a terminal-shaped one instead. A pty's
        # scrollback cannot hold a full-screen program's long messages — the UI
        # streams them by repainting its tail region in place, so only what
        # scrolls off the top ever enters history and the middle of a long
        # message never does. Measured on a live session: the scrollback held
        # two section headers of a five-section message and none of their
        # bodies, while resuming the same conversation in iTerm showed all of
        # it, because resuming reprints from this file.
        #
        # The stream is then pointed at the live edge rather than the backlog:
        # the backlog is screen paints, and replaying paints over a rendered
        # transcript either erases it or interleaves with it. Transcript above,
        # live output below.
        parsed = sessions.parse_name(name)
        # A live session is never relaunched to answer this — opening must not
        # cost the session its process, ever. `fresh` is only ever true for a
        # pane the board itself just launched: a brought-back session whose
        # Claude had exited, which resumes and reprints from the top.
        fresh = actions_consume_fresh(name)
        if fresh:
            self.send_response(HTTPStatus.OK)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Content-Length", "0")
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            return
        # Opened here rather than left to the stream that follows. Both the
        # padding and the cursor below are measured against a terminal, and on
        # a first view there was none — so the one view that most needs them
        # was the only one served without them.
        engine = backends.current()
        term = self._attached_terminal(name, engine) if engine.available() else None
        # A session drawing on the alternate screen keeps its own history and
        # redraws all of it, so everything below is not merely unnecessary for
        # one — it is the whole defect. The record lands in the normal buffer
        # under the alternate screen, where the reader finds it by scrolling:
        # the conversation once as the board rebuilt it, the divider, and then
        # the same paragraphs again as the session drew them. Nothing here can
        # stitch that seam, because the session is not leaving a seam to stitch.
        #
        # Read from the terminal's own record of the modes the far side set,
        # which is what a fresh reader is replayed anyway, rather than from
        # anything the board was told at launch: a session's renderer is a fact
        # about the running program, not about the command that started it.
        # Asked *after* the open, waiting for the attach to speak — asked of a
        # terminal that already existed, the first view of every fullscreen
        # session read as classic and was served the record its own redraw then
        # duplicated, which is the very thing the fullscreen renderer exists to
        # end.
        if term is not None and term.on_alternate_screen(wait=1.0):
            self.send_response(HTTPStatus.OK)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Content-Length", "0")
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            return
        cid = workflow.claude_id(*parsed) if parsed else None
        # The screen the attach is about to repaint, so the record can stop
        # where it starts. Without it the reader is handed the end of the
        # conversation twice: once as saved text, once as the live repaint.
        screen = engine.screen(name) if engine.available() else ""
        if term is not None:
            # The stream replays from the terminal's last full paint, which on
            # a long-viewed session sits several screenfuls behind — so the
            # record must stop where the *replay* starts repeating it, not
            # merely where the visible screen does.
            screen = f"{screen}\n{conversations.screen_from_replay(term.replay_tail())}"
        # Wrapped to the terminal it is about to be written into, so the record
        # breaks at spaces where the live session below it does, rather than
        # being broken mid-word by the terminal's own right edge.
        cols = (term.size or (0, 0))[1] if term is not None else 0
        body = conversations.transcript_text(cid or "", screen, cols).encode("utf-8", "replace")
        if not body:
            # No transcript to read: the session's own rendered scrollback,
            # incomplete for long messages but ordered and clean.
            body = backends.current().history_above_screen(name).encode("utf-8", "replace")
        if not body and term is not None:
            # And the board's byte recording last. It carries the replay
            # hazard, so it is stripped of the sequences that would erase it —
            # imperfect, and better than blank.
            body = term.history_before_this_pty()
        if body and term is not None:
            # A screen's worth of padding under the divider, because the stream
            # opens with the current frame and a frame begins by erasing the
            # display. In the terminal that erase clears the *viewport* — the
            # last screenful of whatever was just written — so unpadded, the
            # repaint ate the tail of the transcript it was meant to sit under.
            # Padded, it eats only blank rows.
            # Rows, and the size is stored as `(rows, cols)`: taking the other
            # element padded with the *column* count, which on a normal window
            # is four screenfuls rather than one and reads as a huge blank gap
            # between the conversation and the session under it.
            rows = term.size[0] if term.size else 50
            body += b"\r\n" * max(rows, 10)
        self.send_response(HTTPStatus.OK)
        if term is not None:
            # The last full paint, not the live edge: at the live edge an idle
            # session renders as a transcript over empty space, because nothing
            # paints the input box until the program next speaks. Named per pty
            # and validated as such — an offset from a pty that has since been
            # replaced is refused rather than trusted.
            self.send_header("X-Board-Cursor", f"{term.epoch}:{term.frame_edge()}")
        self.send_header("Content-Type", "application/octet-stream")
        self.send_header("Content-Length", str(len(body)))
        # Never cached: the answer grows every time the pty behind it is
        # replaced, and a stale copy would leave a hole exactly where this
        # exists to close one.
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        with contextlib.suppress(OSError):
            self.wfile.write(body)

    def _term_input(self, payload: dict) -> None:
        name = self._wanted_session(payload.get("session", ""))
        term = self.server.terminals.get(name)
        if term is None:
            raise ActionError("that session has no terminal open", 409)
        try:
            data = base64.b64decode(str(payload.get("data", "")), validate=True)
        except (ValueError, TypeError) as exc:
            raise ActionError("input must be base64") from exc
        if len(data) > 4096:
            raise ActionError("that is too much input for one request")
        # Typing into a pane left in copy-mode is swallowed as copy-mode
        # commands, so the keystrokes never reach the program and the session
        # reads as frozen. Cancel the mode first, but only for real typing:
        # wheel and arrow keys arrive as escape sequences and are exactly what
        # copy-mode is for, so cancelling on those would make scrolling
        # impossible — they drop the cached answer instead, since they are the
        # very thing that makes it wrong.
        stance = _copy_mode_stance(data, self.server.copy_mode_checked.get(name, 0.0), time.time())
        if stance == "check":
            self.server.copy_mode_checked[name] = time.time()
            backends.current().focus(name)
        elif stance == "forget":
            self.server.copy_mode_checked.pop(name, None)
        term.write(data)
        self._json(HTTPStatus.OK, {"ok": True})

    def _term_copy(self, payload: dict) -> None:
        """Copy the pane's current selection, keeping it highlighted.

        The drag only selects (tmux's `MouseDragEnd1Pane` is bound to
        `stop-selection`), so this is the deliberate half behind Cmd+C. It
        answers `ok` whether or not anything was selected: pressing Cmd+C with
        no selection is ordinary, not an error, and the page decides what to
        say from the toast tmux's own OSC 52 raises.
        """
        name = self._wanted_session(payload.get("session", ""))
        backends.current().copy_selection(name)
        self._json(HTTPStatus.OK, {"ok": True})

    def _term_resume(self, payload: dict) -> None:
        """Drop the pane out of copy-mode, so it follows its output again.

        The same cancel typing into a scrolled-up pane already performs, offered
        as a control of its own so following the output again does not require
        putting a character into the session to get there.
        """
        name = self._wanted_session(payload.get("session", ""))
        backends.current().focus(name)
        self.server.copy_mode_checked[name] = time.time()
        self._json(HTTPStatus.OK, {"ok": True})

    def _term_paste(self, payload: dict) -> None:
        """Put clipboard text into the pane as one bracketed paste.

        Not routed through `/api/term/input`: that path cancels copy-mode on
        anything that looks like typing and is capped at a keystroke's worth of
        bytes, and a paste is neither. tmux's own buffer carries it, so the
        receiving program sees one paste event rather than a burst of keys.
        """
        name = self._wanted_session(payload.get("session", ""))
        text = str(payload.get("text", ""))
        if not text:
            raise ActionError("there is nothing to paste")
        if len(text) > MAX_PASTE_CHARS:
            raise ActionError(
                f"that is {len(text)} characters, more than the {MAX_PASTE_CHARS} a paste carries"
            )
        # `paste` leaves copy-mode itself, the same way `send` does.
        backends.current().paste(name, text)
        self._json(HTTPStatus.OK, {"ok": True, "chars": len(text)})

    def _drop(self, query: dict) -> None:
        """Store a file the page was given, and answer with its path.

        The page has a dropped or pasted file's bytes and never its location:
        a browser withholds where a dragged file came from, and a pasted
        screenshot has no file behind it at all. So the only way to hand one to
        a session is to give it somewhere on disk of its own.

        The name rides the query rather than the body, because the body is the
        file. Whatever it says is treated as untrusted and reduced to a bare
        filename by `state.store_drop`.
        """
        name = (query.get("name") or [""])[0]
        try:
            length = int(self.headers.get("Content-Length") or 0)
        except ValueError as exc:
            raise ActionError("Content-Length is not a number") from exc
        if length <= 0:
            raise ActionError("that drop had no file in it")
        if length > MAX_DROP_BYTES:
            raise ActionError(
                f"that file is {length // (1024 * 1024)}MB, "
                f"more than the {MAX_DROP_BYTES // (1024 * 1024 * 1024)}GB a drop carries"
            )

        def chunks():
            left = length
            while left:
                chunk = self.rfile.read(min(left, DROP_CHUNK_BYTES))
                if not chunk:
                    raise ActionError("the upload ended early")
                left -= len(chunk)
                yield chunk

        path = state.store_drop(name, chunks())
        self._json(HTTPStatus.OK, {"ok": True, "path": str(path)})

    def _term_note(self, payload: dict) -> None:
        """The page reporting what it did with bytes it had already been sent.

        Only ever called when the page throws something away, so it costs no
        traffic in the ordinary case. It answers the half of "where did the text
        go" that the byte trace cannot: the trace proves what left here, and a
        gap can just as easily be the reader discarding it after arrival.
        """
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
        # And remember it, because this is the only place the board ever learns
        # how wide its terminal really is. A session started while nothing is
        # attached writes its whole history at `default-size`, so a default that
        # disagrees with the browser means every one of those lines spills its
        # tail onto the next row when somebody scrolls back — tmux bakes the
        # width in and never reflows. `term.resize` already clamps, so what is
        # recorded is a size a pty accepted rather than whatever was posted.
        if term.size:
            backends.current().remember_size(term.size[1], term.size[0])
        self._json(HTTPStatus.OK, {"ok": True, "rows": rows, "cols": cols})

    def _reprioritize(self, payload: dict) -> None:
        board = self.server.board
        # A request names its queue, since a machine can run more than one. An
        # unnamed one means the default pool, which is what a single-pool board
        # and every older page send.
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
        self._json(
            HTTPStatus.OK if result.ok else HTTPStatus.CONFLICT,
            {
                "ok": result.ok,
                "exit_code": result.exit_code,
                "message": result.message,
                "command": result.command,
            },
        )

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
        self._json(HTTPStatus.OK, {"ok": True, "provider": name, "had_cache": expired})

    def _maybe_stop(self) -> None:
        if self.server.once:
            self.server.served.set()
            threading.Thread(target=self.server.shutdown, daemon=True).start()


def mint_token() -> str:
    return secrets.token_urlsafe(24)


def session_cookie_name(board: str) -> str:
    """The session cookie's name for the board called `board`.

    Cookies are scoped by host and not by port, so two boards on loopback
    sharing one name would overwrite each other's and log each other out.
    """
    return "pullman_" + re.sub(r"[^a-z0-9_]", "_", board.lower())


def serve(board: Board, port: int, *, once: bool = False, token: str | None = None) -> BoardServer:
    """Bind the board to loopback. The caller runs `serve_forever`."""
    # The lane cap is held by this process, so a restart drops it and it has to
    # be taken again. Never stopping a build to do so: the cap was set before
    # this board existed, and a build running since then is not what the
    # operator was asking to stop when they set it.
    with contextlib.suppress(OSError):
        board.apply_lane_cap()
    httpd = BoardServer(("127.0.0.1", port), board, token or mint_token(), once)
    threading.Thread(
        target=_keep_lane_cap, args=(httpd,), name="board-lane-cap", daemon=True
    ).start()
    if board.dev_red is not None and board.dev_red.cfg.lead:
        threading.Thread(
            target=_keep_dev_red, args=(httpd,), name="board-dev-red", daemon=True
        ).start()
    if board.cfg.coordinator is not None and board.cfg.coordinator.enabled:
        threading.Thread(
            target=_keep_coordinator, args=(httpd,), name="board-coordinator", daemon=True
        ).start()
    return httpd


def _keep_lane_cap(httpd: BoardServer) -> None:
    """Take each lane a capped-out build gives up, before a queued build can.

    On a timer of its own rather than on the page's poll, which backs off to
    half a minute when answers are slow and stops while no page is open: the
    pool's waiters look every two seconds, so either would hand the lane to the
    next build in the queue. Nothing is stopped here, since nothing is named.
    """
    while not httpd.closed.wait(LANE_CAP_TICK_SECONDS):
        with contextlib.suppress(OSError):
            httpd.board.apply_lane_cap()


def _keep_dev_red(httpd: BoardServer) -> None:
    """Keep one lead on a red `dev`, and wake the converges waiting on it.

    On a timer of its own rather than on the page's poll, because a red `dev`
    overnight is exactly when no page is open to drive one.
    """
    while not httpd.closed.wait(devred.TICK_SECONDS):
        try:
            devred.supervise(httpd.board)
        except Exception as exc:  # noqa: BLE001 - a dead supervisor stops fixing dev for good
            print(f"board: dev-red supervision failed: {type(exc).__name__}: {exc}", flush=True)


def _keep_coordinator(httpd: BoardServer) -> None:
    """Keep the coordinator alive, and wake it when a pull request moves."""
    while not httpd.closed.wait(coordinator.TICK_SECONDS):
        try:
            coordinator.supervise(httpd.board)
        except Exception as exc:  # noqa: BLE001 - a dead supervisor stops coordinating for good
            print(f"board: coordinator supervision failed: {type(exc).__name__}: {exc}", flush=True)
