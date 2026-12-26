"""Scripted app-server and ACP peers for the driver-hosted workflow."""

import json
import os
import sys
import uuid

sid = str(uuid.uuid4())
google = sys.argv[1] == "antigravity"


def send(**message):
    print(json.dumps({"jsonrpc": "2.0", **message}), flush=True)


def answer(text):
    if text.startswith("Run Pullman Converge"):
        return 'PULLMAN_CONVERGE {"base":"origin/main"}'
    if text.startswith("Pullman's Converge workflow returned"):
        return "Reported."
    schema = json.loads(text.splitlines()[-1])
    if "trivial" in schema["required"]:
        return '{"trivial":true,"subtle":false,"paired":false,"why":"docs"}'
    if "findings" in schema["required"]:
        if google:
            send(
                id=7,
                method="session/request_permission",
                params={
                    "sessionId": sid,
                    "toolCall": {"toolCallId": "test", "title": "Read diff"},
                    "options": [{"kind": "allow_once", "optionId": "yes"}],
                },
            )
            approval = json.loads(sys.stdin.readline())
            assert approval["result"]["outcome"]["optionId"] == "yes"
        return '{"findings":[]}'
    assert "verdict" in schema["required"]
    return (
        '{"verdict":"READY","summary":"fine","whatThisDoes":"x","whatToTest":"y","head":"c0ffee"}'
    )


for line in sys.stdin:
    msg = json.loads(line)
    method, params = msg["method"], msg.get("params", {})
    key = msg.get("id")
    if method == "initialize":
        send(id=key, result={"protocolVersion": 1})
    elif method == "session/new":
        send(
            id=key,
            result={
                "sessionId": sid,
                "configOptions": [
                    {
                        "id": "model",
                        "currentValue": "neon",
                        "options": [{"value": "neon", "name": "Gemini 4 Neon"}],
                    }
                ],
            },
        )
    elif method == "session/prompt":
        value = answer(params["prompt"][-1]["text"])
        send(
            method="session/update",
            params={
                "sessionId": sid,
                "update": {
                    "sessionUpdate": "agent_message_chunk",
                    "content": {"type": "text", "text": value},
                },
            },
        )
        send(id=key, result={"stopReason": "end_turn"})
    elif method == "thread/start":
        assert params["cwd"] == os.getcwd() and params["model"] == "gpt-5"
        send(id=key, result={"thread": {"id": sid, "status": {"type": "idle"}}})
    elif method == "turn/start":
        value = answer(params["input"][0]["text"])
        turn = {"id": str(uuid.uuid4()), "status": "completed"}
        send(id=key, result={"turn": turn})
        send(method="turn/started", params={"threadId": sid, "turn": turn})
        send(
            method="item/completed",
            params={
                "threadId": sid,
                "turnId": turn["id"],
                "item": {"id": "m", "type": "agentMessage", "text": value},
            },
        )
        send(method="turn/completed", params={"threadId": sid, "turn": turn})
    elif key is not None:
        send(id=key, result={})
