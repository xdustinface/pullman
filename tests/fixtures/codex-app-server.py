#!/usr/bin/env python3
"""A stand-in for `codex app-server` that replays one exchange from `codex-app-server/`.

  codex-app-server.py SCRIPT [--ws] [--refuse] [--needs FILE] [--then-exit] [--record FILE]

Each script line is `{"dir": "in" | "out", "msg": ...}`. An "in" message is sent as soon as it
comes up. An "out" one is what the client must send next: the same method, or for an answer to
one of our requests the same id. Request ids the client picks are carried into our responses. A
client message that does not match ends the run with a non-zero exit and the reason on stderr.
Requests for skills or background terminals outside the script are refused, as on older
servers without these methods. A turn the script lists is sent without its items to a client
that asks for none, and `thread/items/list` outside the script then pages through them.

--ws speaks WebSocket, as the daemon's socket does through `codex app-server proxy`. It pings
once after the handshake and splits long messages into two frames. --refuse fails at once, like
a proxy with no daemon to reach, and --needs does so only while FILE is missing. --then-exit
exits when the script ends, with an error and its causes on stderr as Codex prints them, instead
of answering every later request with an error. --record
appends every client message to FILE.
"""

from __future__ import annotations

import argparse
import base64
import hashlib
import json
import os
import struct
import sys

GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
SPLIT_OVER = 300


class Conn:
    def __init__(self, ws: bool, record: str | None):
        self.ws, self.record, self.buf = ws, record, b""

    def fill(self) -> None:
        chunk = os.read(0, 65536)
        if not chunk:
            sys.exit(0)
        self.buf += chunk

    def take(self, size: int) -> bytes:
        while len(self.buf) < size:
            self.fill()
        data, self.buf = self.buf[:size], self.buf[size:]
        return data

    def line(self, sep: bytes) -> bytes:
        while sep not in self.buf:
            self.fill()
        data, _, self.buf = self.buf.partition(sep)
        return data

    def write(self, data: bytes) -> None:
        while data:
            data = data[os.write(1, data) :]

    def note(self, value: dict) -> None:
        if self.record:
            with open(self.record, "a") as out:
                out.write(json.dumps(value) + "\n")

    def handshake(self) -> None:
        if not self.ws:
            return
        head = self.line(b"\r\n\r\n").decode("latin-1").split("\r\n")
        if self.buf:
            die("a message came before the handshake was answered")
        headers = {k.strip().lower(): v.strip() for k, _, v in (h.partition(":") for h in head[1:])}
        key = headers.get("sec-websocket-key", "")
        digest = hashlib.sha1((key + GUID).encode()).digest()  # noqa: S324 - RFC 6455
        accept = base64.b64encode(digest).decode()
        self.write(
            b"HTTP/1.1 101 Switching Protocols\r\nconnection: Upgrade\r\nupgrade: websocket\r\n"
            + f"sec-websocket-accept: {accept}\r\n\r\n".encode()
        )
        self.frame(0x9, b"are you there")

    def frame(self, opcode: int, payload: bytes, fin: bool = True) -> None:
        size = len(payload)
        head = bytes([(0x80 if fin else 0) | opcode])
        if size < 126:
            head += bytes([size])
        elif size < 1 << 16:
            head += bytes([126]) + struct.pack(">H", size)
        else:
            head += bytes([127]) + struct.pack(">Q", size)
        self.write(head + payload)

    def send(self, msg: dict) -> None:
        data = json.dumps(msg, separators=(",", ":")).encode()
        if not self.ws:
            self.write(data + b"\n")
        elif len(data) > SPLIT_OVER:
            self.frame(0x1, data[:SPLIT_OVER], fin=False)
            self.frame(0x0, data[SPLIT_OVER:])
        else:
            self.frame(0x1, data)

    def recv(self) -> dict:
        if not self.ws:
            msg = json.loads(self.line(b"\n"))
            self.note(msg)
            return msg
        while True:
            first, second = self.take(2)
            if not second & 0x80:
                die("a client frame came unmasked")
            size = second & 0x7F
            if size == 126:
                (size,) = struct.unpack(">H", self.take(2))
            elif size == 127:
                (size,) = struct.unpack(">Q", self.take(8))
            key = self.take(4)
            payload = bytes(b ^ key[i % 4] for i, b in enumerate(self.take(size)))
            opcode = first & 0x0F
            if opcode == 0x8:
                sys.exit(0)
            if opcode == 0xA:
                self.note({"pong": payload.decode()})
                continue
            msg = json.loads(payload)
            self.note(msg)
            return msg


def die(why: str) -> None:
    print(f"fake app-server: {why}", file=sys.stderr, flush=True)
    sys.exit(3)


def without_items(reply: dict, listed: dict) -> dict:
    """Returns a `thread/turns/list` reply without items, and keeps those in `listed` by turn."""
    result = reply.get("result")
    if not result:
        return reply
    listed.update({turn["id"]: turn.get("items") or [] for turn in result["data"]})
    bare = [{**turn, "items": [], "itemsView": "notLoaded"} for turn in result["data"]]
    return {**reply, "result": {**result, "data": bare}}


def items_page(params: dict, listed: dict) -> dict:
    """Returns the page of a turn's items that `thread/items/list` asks for."""
    items, start = listed[params["turnId"]], int(params.get("cursor") or 0)
    end = start + params["limit"]
    entries = [{"turnId": params["turnId"], "item": item} for item in items[start:end]]
    return {"data": entries, "nextCursor": str(end) if end < len(items) else None}


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("script")
    parser.add_argument("--ws", action="store_true")
    parser.add_argument("--refuse", action="store_true")
    parser.add_argument("--needs")
    parser.add_argument("--then-exit", action="store_true")
    parser.add_argument("--record")
    args = parser.parse_args()
    if args.refuse or (args.needs and not os.path.exists(args.needs)):
        die("failed to connect to the app-server control socket")
    conn = Conn(args.ws, args.record)
    conn.handshake()
    ids: dict = {}
    bare: set = set()
    listed: dict = {}
    with open(args.script) as script:
        steps = [json.loads(line) for line in script if line.strip()]
    for step in steps:
        want = step["msg"]
        if step["dir"] == "in":
            if "id" in want and "method" not in want:
                want = {**want, "id": ids[want["id"]]}
                if want["id"] in bare:
                    want = without_items(want, listed)
            conn.send(want)
            continue
        got = conn.recv()
        optional = ("skills/list", "thread/backgroundTerminals/list", "thread/items/list")
        while got.get("method") in optional and want.get("method") != got["method"]:
            if got["method"] == "thread/items/list" and got["params"]["turnId"] in listed:
                conn.send({"id": got["id"], "result": items_page(got["params"], listed)})
            else:
                error = {"code": -32601, "message": "not in the script"}
                conn.send({"id": got["id"], "error": error})
            got = conn.recv()
        if (got.get("params") or {}).get("itemsView") == "notLoaded":
            bare.add(got["id"])
        if "method" in want:
            if got.get("method") != want["method"]:
                die(f"expected {want['method']}, got {json.dumps(got)[:200]}")
            if "id" in want:
                if "id" not in got:
                    die(f"{want['method']} came without an id")
                ids[want["id"]] = got["id"]
        elif got.get("id") != want["id"] or ("error" in want) != ("error" in got):
            die(f"expected an answer to request {want['id']}, got {json.dumps(got)[:200]}")
    if args.then_exit:
        error = ["Error: the proxy stopped", "", "Caused by:", "    0: could not write to it"]
        print(*error, "    1: Broken pipe (os error 32)", sep="\n", file=sys.stderr, flush=True)
        sys.exit(1)
    while True:
        got = conn.recv()
        if "method" in got and "id" in got:
            error = {"code": -32601, "message": "the script has ended"}
            conn.send({"id": got["id"], "error": error})


if __name__ == "__main__":
    main()
