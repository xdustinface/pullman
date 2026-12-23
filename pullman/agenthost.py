"""The host process of one Claude session: runs its `claude -p` and serves a unix socket.

  python3 -m pullman.agenthost --state-dir DIR --session NAME --cwd DIR [--conversation ID]
      [--model MODEL] [--effort LEVEL] [--mode JSON] [--claude JSON] [--timeout SECONDS]

The board starts one host per session and talks to it over `agents/<session>.sock`, so the
conversation goes on while the board restarts. The host logs every event itself. It prints one
line once it is up, `ready <conversation>` or `error: <reason>`, and exits once Claude has.

Each message on the socket is one JSON object per line. The board sends `{"id", "command", ...}`
and gets `{"id", "result"}` or `{"id", "error"}` back. `attach` subscribes the connection to the
events, which then arrive as `{"event": ...}`. While the disk is full, `held` beside the event
lists the events the log could not write since the last message. An `attach` is followed by a
message with `held` alone when the log holds any. While the disk has not taken the session's
settings, `unsaved` beside the event holds them.
"""

from __future__ import annotations

import argparse
import contextlib
import json
import os
import queue
import signal
import socket
import sys
import threading
from pathlib import Path

from . import restart, state
from .agent_driver import (
    PAGE_COMMANDS,
    AgentError,
    WrongTurn,
    code_stamps,
    dispatch,
    hold_lock,
    lock_path,
    socket_path,
    unsaved_meta,
)
from .claude_driver import (
    CLAUDE_ARGV,
    HOST_PYTHONPATH,
    REQUEST_TIMEOUT,
    WIRE_LIMIT,
    ClaudeSession,
)

# Events held for a connection that reads too slowly, before it is dropped.
BACKLOG = 10000
# How long a closing host waits for the answers still being worked out.
DRAIN_TIMEOUT = 10.0
# What `Host._run` returns for an answer it has already queued itself.
_QUEUED = object()


def _line(message: dict) -> bytes:
    """Returns `message` as sent on the socket, with a stand-in for one over `WIRE_LIMIT`."""
    line = json.dumps(message, separators=(",", ":")).encode() + b"\n"
    if len(line) <= WIRE_LIMIT:
        return line
    if "event" not in message:
        return _line({"id": message.get("id"), "error": "the answer is too large to send"})
    event = {key: message["event"].get(key) for key in ("seq", "at", "session")}
    text = "An event was too large to show live. Reopen the session to read it."
    notice = {**event, "type": "notice", "level": "warning", "text": text}
    return _line({"event": notice, **({"held": [notice]} if "held" in message else {})})


class _Client:
    """One connection to the board, written by its own thread so a slow reader blocks nobody."""

    def __init__(self, conn: socket.socket):
        self.conn = conn
        # The last event sent as held.
        self.held_seq = 0
        self.outbox: queue.Queue = queue.Queue(BACKLOG)
        self.writer = threading.Thread(target=self._write, daemon=True)
        self.writer.start()

    def put(self, message: dict | None) -> bool:
        try:
            self.outbox.put_nowait(message)
        except queue.Full:
            self.close()
            return False
        return True

    def _write(self) -> None:
        while (message := self.outbox.get()) is not None:
            try:
                self.conn.sendall(_line(message))
            except OSError:
                break
        self.close()

    def close(self) -> None:
        with contextlib.suppress(OSError):
            self.conn.shutdown(socket.SHUT_RDWR)
        self.conn.close()


class Host:
    def __init__(self, session: ClaudeSession, path: Path):
        self.session = session
        self.path = path
        # Taken once, so the board can tell when the package changed under this host.
        self.code = code_stamps()
        self.server: socket.socket | None = None
        self._lock = threading.Lock()
        self._clients: list[_Client] = []
        self._subscribed: set[_Client] = set()
        self._busy = 0
        self._idle = threading.Condition(self._lock)
        session.listener = self.broadcast

    def listen(self) -> None:
        self.path.unlink(missing_ok=True)
        server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        server.bind(str(self.path))
        self.path.chmod(0o600)
        server.listen()
        self.server = server

    def serve(self) -> None:
        """Answers the board until Claude has exited."""
        threading.Thread(target=self._accept, daemon=True).start()
        self.session.exited.wait()
        with self._idle:
            self._idle.wait_for(lambda: self._busy == 0, DRAIN_TIMEOUT)
            clients, self._clients = self._clients, []
            self._subscribed.clear()
        self.path.unlink(missing_ok=True)
        if self.server is not None:
            self.server.close()
        for client in clients:
            client.put(None)
        for client in clients:
            client.writer.join(DRAIN_TIMEOUT)

    def broadcast(self, event: dict) -> None:
        # Sent under the lock, so a client gets the held events in the order of the log.
        with self._lock:
            message = {"event": event}
            # Claude changes some settings by itself, which the board never asked for.
            if unsaved := unsaved_meta(self.session.session):
                message["unsaved"] = unsaved
            sent = {
                client: client.put({**message, **self._held(client)}) for client in self._subscribed
            }
        for client, taken in sent.items():
            if not taken:
                self._forget(client)

    def _held(self, client: _Client) -> dict:
        """Returns the `held` part of the next message to `client`, empty when none is held."""
        held = self.session.log.held_after(client.held_seq)
        if held is None:
            return {}
        if held:
            client.held_seq = held[-1]["seq"]
        return {"held": held}

    def info(self) -> dict:
        session = self.session
        return {
            "conversation": session.conversation,
            "state": session.state(),
            "cwd": str(session.cwd),
            "model": session.model,
            "effort": session.effort,
            "mode": session.mode,
            "seq": session.log.seq,
            "pid": os.getpid(),
            "code": self.code,
            "commands": list(PAGE_COMMANDS),
            "home": str(restart.home()),
            "unsaved": unsaved_meta(session.session),
        }

    def _accept(self) -> None:
        while True:
            try:
                conn, _ = self.server.accept()
            except OSError:
                return
            client = _Client(conn)
            with self._lock:
                self._clients.append(client)
            threading.Thread(target=self._handle, args=(client,), daemon=True).start()

    def _handle(self, client: _Client) -> None:
        with client.conn.makefile("rb") as lines:
            try:
                for line in lines:
                    self._answer(client, line)
            except OSError:
                pass
        self._forget(client)
        client.put(None)

    def _answer(self, client: _Client, line: bytes) -> None:
        try:
            message = json.loads(line)
        except ValueError:
            return
        if not isinstance(message, dict):
            return
        with self._lock:
            self._busy += 1
        try:
            result = self._run(client, message)
            reply = None if result is _QUEUED else {"id": message.get("id"), "result": result}
        except AgentError as exc:
            reply = {"id": message.get("id"), "error": str(exc)}
            if isinstance(exc, WrongTurn):
                reply["wrong_turn"] = True
        except Exception as exc:  # noqa: BLE001 - the board gets every failure as an answer
            reply = {"id": message.get("id"), "error": f"the Claude host failed: {exc}"}
        if reply is not None:
            client.put(reply)
        with self._idle:
            self._busy -= 1
            self._idle.notify_all()

    def _run(self, client: _Client, message: dict):
        command = message.get("command")
        if command == "attach":
            # Queued under the lock, so every event broadcast to the client comes after it.
            with self._lock:
                self._subscribed.add(client)
                client.put({"id": message.get("id"), "result": self.info()})
                if held := self._held(client):
                    client.put(held)
            return _QUEUED
        if command == "info":
            return self.info()
        if command == "models":
            return self.session.models()
        if command in PAGE_COMMANDS:
            return dispatch(self.session, message)
        raise AgentError(f"the Claude host does not take {command!r}")

    def _forget(self, client: _Client) -> None:
        with self._lock:
            self._subscribed.discard(client)
            if client in self._clients:
                self._clients.remove(client)


def _restore_pythonpath() -> None:
    """Gives Claude, and every command it runs, the board's `PYTHONPATH` rather than the host's."""
    board = os.environ.pop(HOST_PYTHONPATH, None)
    if board:
        os.environ["PYTHONPATH"] = board
    elif board is not None:
        os.environ.pop("PYTHONPATH", None)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="pullman.agenthost")
    parser.add_argument("--state-dir", required=True)
    parser.add_argument("--session", required=True)
    parser.add_argument("--cwd", required=True)
    parser.add_argument("--conversation")
    parser.add_argument("--model")
    parser.add_argument("--effort")
    parser.add_argument("--mode", type=json.loads)
    parser.add_argument("--claude", type=json.loads, default=list(CLAUDE_ARGV))
    parser.add_argument("--timeout", type=float, default=REQUEST_TIMEOUT)
    args = parser.parse_args(argv)
    state.adopt(Path(args.state_dir))
    _restore_pythonpath()
    try:
        path = socket_path(args.session)
        path.parent.mkdir(parents=True, exist_ok=True)
        lock = hold_lock(lock_path(args.session))
        if lock is None:
            raise AgentError(f"a Claude host already runs for {args.session}")
        session = ClaudeSession(args.session, claude=args.claude, timeout=args.timeout)
        host = Host(session, path)
        conversation = session.open(
            Path(args.cwd), args.conversation, args.model, args.mode, args.effort
        )
        host.listen()
    except (AgentError, OSError) as exc:
        print(f"error: {exc}", flush=True)
        return 1
    # The board stops reading once the host is up, and may be gone long before the host is.
    print(f"ready {conversation}", flush=True)
    with open(os.devnull, "w") as devnull:
        os.dup2(devnull.fileno(), sys.stdout.fileno())
    signal.signal(signal.SIGTERM, lambda *_: threading.Thread(target=session.stop).start())
    signal.signal(signal.SIGHUP, signal.SIG_IGN)
    host.serve()
    lock.close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
