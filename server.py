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
import hashlib
import hmac
import json
import mimetypes
import os
import secrets
import shutil
import threading
import time
import traceback
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlencode, urlparse

import sessions
import state
import terminals
import workflow
from actions import (
    ActionError,
    attach_terminal,
    list_devices,
    reprioritize,
    resumable_conversation,
    reveal_path,
    session_action,
    set_clipboard,
    start_gate,
    start_run,
    stop_run,
    todo_action,
)
from snapshot import Board

TOKEN_HEADER = "X-Board-Token"
TOKEN_PARAM = "t"
SESSION_COOKIE = "patchly_board"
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
# How long a converge session may be silent before it is reported as idle
# rather than running. Generous: a Claude between agent turns can be quiet for
# a few seconds, and calling a live run idle is the worse error of the two.
CONVERGE_QUIET_SECONDS = 45.0
SESSION_TTL = float(os.environ.get("PATCHLY_BOARD_SESSION_TTL", 0)) or None
MAX_BODY_BYTES = 64 * 1024
# What one paste may carry. Comfortably above a stack trace or a log excerpt,
# and below the body cap so an oversized paste is refused with a sentence about
# pasting rather than a generic request-too-large.
MAX_PASTE_CHARS = 32 * 1024
# What one dropped or pasted file may carry. A screenshot or a log is well
# inside it; a video is not, and refusing that with a sentence beats writing
# hundreds of megabytes into the state directory to name one path.
MAX_DROP_BYTES = 25 * 1024 * 1024
WEB = Path(__file__).resolve().parent / "web"
PAGE = WEB / "index.html"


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
        self.terminals = terminals.Terminals()
        self.last_maintenance = 0.0
        # What the page measured about itself in the browser actually showing
        # it. A headless render of the same markup answered "fits" while the
        # window on the desk did not, so the only trustworthy measurement is
        # one the real tab takes and posts back. Bounded and in memory: this is
        # a diagnostic, never board state.
        self.viewport_reports: list[dict] = []
        # When each session's copy-mode was last checked, so a burst of typing
        # does not pay a tmux round trip per keystroke.
        self.copy_mode_checked: dict[str, float] = {}
        # What the browser is given to hold, derived from the token rather than
        # being the token: a cookie is the one credential that leaves this
        # process, so the token itself never has to. Deriving it rather than
        # minting a random one keeps a bookmark working across restarts, which
        # is the whole point of a stable token.
        self.session = hmac.new(
            token.encode("utf-8"), b"patchly-board-session", hashlib.sha256
        ).hexdigest()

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

    def _error(self, status: int, message: str) -> None:
        self._json(status, {"error": message})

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
            if name == SESSION_COOKIE:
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
                f"{SESSION_COOKIE}={self.server.session}; "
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
            self._error(exc.status, str(exc))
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
        elif route == "/api/devices":
            self._json(HTTPStatus.OK, list_devices())
        elif route == "/api/term":
            self._term_stream(query)
        elif route == "/api/state":
            self._state()
        elif route == "/api/history":
            self._history(query)
        elif route == "/api/viewport":
            self._json(HTTPStatus.OK, {"reports": self.server.viewport_reports})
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
            elif route == "/api/todo":
                self._todo(payload)
            elif route == "/api/session":
                self._session(payload)
            elif route == "/api/term/input":
                self._term_input(payload)
            elif route == "/api/term/resize":
                self._term_resize(payload)
            elif route == "/api/term/copy":
                self._term_copy(payload)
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
            self._error(exc.status, str(exc))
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
        kind of quiet lie this board exists to avoid. The saving is real on
        everything slower: the merge queue, the worktrees and the process table
        all sit still between refreshes.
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
        tree = None
        for pull in board.snapshot().get("pulls") or []:
            if str(pull.get("number")) == wanted and pull.get("worktree"):
                tree = Path(pull["worktree"])
                break
        result = session_action(board.cfg.repo_root, payload, cwd=tree)
        # The window is opened after the session is ready, and only when the
        # caller wants one: Fix and Rebase are sent into a session the operator
        # is already looking at, so raising a second window over it would be
        # taking the screen for no reason.
        if payload.get("attach", True):
            attach_terminal(result.command[0])
        self._json(
            HTTPStatus.OK,
            {"ok": result.ok, "message": result.message, "session": result.command[0]},
        )

    def _sessions_list(self, query: dict) -> None:
        """Which sessions exist, optionally for one pull request.

        A read, so the page can show what is running and attach to it without
        having to start one to find out whether one was there.
        """
        engine = sessions.Tmux()
        wanted = str((query.get("pr") or [""])[0]).strip().lstrip("#")
        live = [
            {"name": s.name, "pr": s.pr, "kind": s.kind, "touched": s.touched}
            for s in engine.sessions()
            if not wanted or s.pr == wanted
        ]
        self._json(HTTPStatus.OK, {"sessions": live, "keep": engine.keep})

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
        engine = sessions.Tmux()
        names = [s.name for s in engine.sessions() if s.pr == number]
        for name in names:
            engine.kill(name)
        self.server.board.forget_sessions()
        suffix = f" — ended {len(names)} session{'s' if len(names) != 1 else ''}" if names else ""
        self._json(HTTPStatus.OK, {"ok": True, "message": f"#{number} removed{suffix}"})

    def _maintain(self) -> None:
        """Reap what nobody can still want, on the poll the page already does.

        It rides the workflow poll because that is the one request guaranteed
        to keep arriving while anyone is looking at the board, throttled so
        the steady state stays one tmux list every few minutes. What it reaps:
        anything past the keep-warm count, and abandoned terminal bridges.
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
        engine = sessions.Tmux()
        killed = engine.reap(ttl=SESSION_TTL)
        gone = self.server.terminals.sweep()
        if killed or gone:
            print(f"board: reaped {', '.join(killed + gone)}", flush=True)

    def _workflow(self) -> None:
        """Where each pull request stands: reviews running, verdicts, gates.

        Pane text is only captured for review sessions that have not settled a
        verdict for the current head yet, so the steady state costs one tmux
        list per poll rather than a capture per session.
        """
        self._maintain()
        pulls = self.server.board.snapshot().get("pulls") or []
        engine = sessions.Tmux()
        live: dict[str, str] = {}
        converge: dict[str, str] = {}
        idle: set[str] = set()
        by_pr = {str(p.get("number")): p for p in pulls}
        for sess in engine.sessions():
            if sess.pr not in by_pr:
                continue
            if sess.kind == "converge":
                # What tmux can actually answer, read fresh on every request:
                # is the session there, and is it still printing. A session
                # existing is NOT the loop running — stopping converge leaves
                # its Claude sitting at a prompt, which reported "running" for
                # ever. A working Claude prints continuously (its spinner is
                # output), so silence past the threshold is an idle session.
                if engine.dead(sess.name):
                    converge[sess.pr] = "ended"
                else:
                    quiet = engine.quiet_for(sess.name)
                    working = quiet is not None and quiet < CONVERGE_QUIET_SECONDS
                    converge[sess.pr] = "running" if working else "idle"
                continue
            if not sess.is_review:
                continue
            record = workflow._load(sess.pr)  # noqa: SLF001 - same package, shared store
            review = record.get("review") or {}
            head = str(by_pr[sess.pr].get("head_sha") or "")
            if review.get("verdict") and review.get("sha") == head:
                # Settled for this head: report the record, skip the capture.
                continue
            # A session whose Claude has exited is not a review in progress.
            # Reporting one as running is how a card sat on "review running…"
            # for hours after the review had actually finished or died.
            if engine.dead(sess.name):
                continue
            live[sess.pr] = engine.capture(sess.name)
            # Same rule as converge: a review whose pane has stopped printing
            # is a session sitting at its prompt, not a review in progress.
            quiet = engine.quiet_for(sess.name)
            if quiet is not None and quiet >= CONVERGE_QUIET_SECONDS:
                idle.add(sess.pr)
        self._json(HTTPStatus.OK, {"workflow": workflow.snapshot(pulls, live, converge, idle)})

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
        # Whether the conversation behind that output can still be reopened, so
        # the page only offers to bring back something that is really there.
        # Resolved against the pull request's own worktree, since that is where
        # its session ran and where Claude filed the conversation.
        board = self.server.board
        tree = None
        for pull in board.snapshot().get("pulls") or []:
            if str(pull.get("number")) == pr:
                if pull.get("worktree"):
                    tree = Path(pull["worktree"])
                break
        where = tree if tree and tree.is_dir() else board.cfg.repo_root
        self._json(
            HTTPStatus.OK,
            {
                "review": record.get("review") or {},
                "text": workflow.review_text(pr),
                "resumable": resumable_conversation(pr, "review", where),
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

    def _term_stream(self, query: dict) -> None:
        """Stream one session's output as server-sent events.

        The pseudo-terminal is opened on demand and shared, so two tabs on the
        same pull request watch one attachment rather than fighting over the
        session's window size.
        """
        try:
            name = self._wanted_session((query.get("session") or [""])[0])
        except ActionError as exc:
            self._error(exc.status, str(exc))
            return
        tmux_bin = shutil.which("tmux")
        if not tmux_bin:
            self._error(HTTPStatus.CONFLICT, "tmux is not installed")
            return
        # The tmux server outlives board restarts, so a session created before
        # scrolling existed would otherwise stay wheel-deaf for ever. Idempotent
        # and cheap, so it rides every attach.
        sessions.Tmux().enable_scrolling()
        term = self.server.terminals.open(
            name, [tmux_bin, "-L", sessions.SOCKET, "attach", "-t", name]
        )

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
        try:
            cursor = None
            while term.alive:
                term.touched = time.time()
                chunk, cursor = term.read_from(cursor)
                if chunk:
                    payload = base64.b64encode(chunk).decode("ascii")
                    self.wfile.write(f"data: {payload}\n\n".encode())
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
        # impossible. Throttled on its own answer, so a burst of typing into a
        # pane that is not in a mode costs one tmux round trip, not one per key.
        if _is_typing(data) and time.time() - self.server.copy_mode_checked.get(name, 0.0) > 0.4:
            self.server.copy_mode_checked[name] = time.time()
            sessions.Tmux().leave_copy_mode(name)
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
        sessions.Tmux().copy_selection(name)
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
        sessions.Tmux().paste(name, text)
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
                f"more than the {MAX_DROP_BYTES // (1024 * 1024)}MB a drop carries"
            )
        data = self.rfile.read(length)
        if len(data) != length:
            raise ActionError("the upload ended early")
        path = state.store_drop(name, data)
        self._json(HTTPStatus.OK, {"ok": True, "path": str(path)})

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


def serve(board: Board, port: int, *, once: bool = False, token: str | None = None) -> BoardServer:
    """Bind the board to loopback. The caller runs `serve_forever`."""
    return BoardServer(("127.0.0.1", port), board, token or mint_token(), once)
