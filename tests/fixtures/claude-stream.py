#!/usr/bin/env python3
"""A stand-in for `claude -p` in stream-json that replays one exchange from `claude-stream/`.

  claude-stream.py SCRIPT [--record FILE] [--then-die TEXT] [--refuse TEXT] [--hold FILE]
      [--drop-capability NAME] [--ask-unknown] CLAUDE_ARGS...

Each script line is `{"dir": "in" | "out", "msg": ...}`. An "in" message is printed as soon as it
comes up. An "out" one is what the client must send next: the same type, the same control request
subtype, or an answer to the same request of ours. Request ids the client picks are carried into
our answers, and the conversation id and message uuids it passes replace the recorded ones. A
client message that does not match ends the run with exit status 3 and the reason on stderr.

--record appends the arguments, `PYTHONPATH` and the board's environment, then every client
message, to FILE. --then-die prints TEXT to stderr and exits 1 when the script ends, instead of
answering until stdin closes.
--refuse does that at once, as Claude does for a conversation it cannot resume.
--hold waits until FILE exists before it reads anything, as a Claude starting its MCP servers does,
and exits 1 if its parent goes first.
--drop-capability leaves NAME out of `system/init`. --ask-unknown sends a control request the
client does not handle after the `initialize` answer, and requires an error back.

A switch to `bypassPermissions` is answered at any point, outside the script. Like Claude, it is
refused unless CLAUDE_ARGS allow that mode.
"""

from __future__ import annotations

import json
import os
import sys
import time

OWN = {"--record", "--then-die", "--refuse", "--hold", "--drop-capability"}
NEVER_ASKS = "bypassPermissions"
NEVER_ASKS_REFUSED = (
    "Cannot set permission mode to bypassPermissions because the session was not launched with "
    "--dangerously-skip-permissions"
)
# The environment a session's Claude must see, recorded beside its arguments.
WATCHED_ENV = ("PULLMAN_BOARD", "PULLMAN_STATE_DIR", "PULLMAN_SESSION", "CLAUDE_CODE_CHILD_SESSION")


def die(why: str) -> None:
    print(f"fake claude: {why}", file=sys.stderr, flush=True)
    sys.exit(3)


def parse(argv: list[str]) -> tuple[dict, list[str]]:
    """Splits our own flags off the arguments meant for Claude."""
    own: dict = {}
    while argv and argv[0] in (*OWN, "--ask-unknown"):
        if argv[0] == "--ask-unknown":
            own[argv[0]], argv = True, argv[1:]
        else:
            own[argv[0]], argv = argv[1], argv[2:]
    return own, argv


def mismatch(want: dict, got: dict) -> str | None:
    """Says how the client's message differs from the one the script expects, if it does."""
    seen = json.dumps(got)[:200]
    if got.get("type") != want.get("type"):
        return f"expected {want.get('type')}, got {seen}"
    if "uuid" in want and "uuid" not in got:
        return f"expected a uuid, got {seen}"
    if (
        want["type"] == "control_request"
        and got["request"].get("subtype") != want["request"]["subtype"]
    ):
        return f"expected {want['request']['subtype']}, got {seen}"
    if want["type"] == "control_response":
        expected = want["response"]["request_id"]
        if got["response"].get("request_id") != expected:
            return f"expected an answer to {expected}, got {seen}"
    return None


def wait_for_file(path: str) -> None:
    parent = os.getppid()
    while not os.path.exists(path):
        # A check that failed before it let the start go would otherwise leave this running.
        if os.getppid() != parent or parent == 1:
            sys.exit(1)
        time.sleep(0.02)


def never_asks_answer(msg: dict, args: list[str]) -> dict | None:
    """Returns the answer to a switch to `bypassPermissions`, or None for any other message."""
    request = msg.get("request") or {}
    if request.get("subtype") != "set_permission_mode" or request["mode"] != NEVER_ASKS:
        return None
    answer = {"subtype": "success", "request_id": msg["request_id"], "response": {}}
    if {NEVER_ASKS, "--allow-dangerously-skip-permissions"} & set(args):
        return answer
    return {**answer, "subtype": "error", "error": NEVER_ASKS_REFUSED}


def main() -> None:
    own, args = parse(sys.argv[2:])
    record = own.get("--record")

    def note(value: dict) -> None:
        if record:
            with open(record, "a") as out:
                out.write(json.dumps(value) + "\n")

    env = {name: os.environ.get(name) for name in WATCHED_ENV}
    note({"argv": args, "pythonpath": os.environ.get("PYTHONPATH"), "env": env})
    if "--refuse" in own:
        print(own["--refuse"], file=sys.stderr, flush=True)
        sys.exit(1)
    if "--hold" in own:
        wait_for_file(own["--hold"])
    conversation = next(
        (args[i + 1] for i, a in enumerate(args[:-1]) if a in ("--session-id", "--resume")), None
    )
    with open(sys.argv[1]) as lines:
        steps = [json.loads(line) for line in lines if line.strip()]
    recorded = next(
        (s["msg"]["session_id"] for s in steps if s["dir"] == "in" and s["msg"].get("session_id")),
        None,
    )

    # What the client picked for itself, by what the recording holds in its place.
    picked = {recorded: conversation} if recorded and conversation else {}

    def send(msg: dict) -> None:
        text = json.dumps(msg, separators=(",", ":"))
        for old, new in picked.items():
            text = text.replace(old, new)
        sys.stdout.write(text + "\n")
        sys.stdout.flush()

    def recv() -> dict:
        line = sys.stdin.readline()
        if not line:
            sys.exit(0)
        msg = json.loads(line)
        note(msg)
        answer = never_asks_answer(msg, args)
        if answer is None:
            return msg
        send({"type": "control_response", "response": answer})
        return recv()

    ids: dict = {}
    for step in steps:
        want = step["msg"]
        if step["dir"] == "out":
            got = recv()
            if why := mismatch(want, got):
                die(why)
            if want["type"] == "control_request":
                ids[want["request_id"]] = got["request_id"]
            picked.update({want[key]: got[key] for key in ("uuid",) if key in want})
            continue
        if want.get("type") == "control_response" and want["response"]["request_id"] in ids:
            answered = {**want["response"], "request_id": ids[want["response"]["request_id"]]}
            want = {**want, "response": answered}
        if want.get("subtype") == "init" and "--drop-capability" in own:
            kept = [c for c in want["capabilities"] if c != own["--drop-capability"]]
            want = {**want, "capabilities": kept}
        send(want)
        if want.get("type") == "control_response" and own.pop("--ask-unknown", False):
            unknown = {"subtype": "elicitation"}
            send({"type": "control_request", "request_id": "unknown-1", "request": unknown})
            got = recv()
            answer = got.get("response") or {}
            if answer.get("request_id") != "unknown-1" or answer.get("subtype") != "error":
                die(f"expected an error for the unknown request, got {json.dumps(got)[:200]}")
    if "--then-die" in own:
        print(own["--then-die"], file=sys.stderr, flush=True)
        sys.exit(1)
    while True:
        got = recv()
        if got.get("type") == "control_request":
            error = {
                "subtype": "error",
                "request_id": got["request_id"],
                "error": "the script ended",
            }
            send({"type": "control_response", "response": error})


if __name__ == "__main__":
    main()
