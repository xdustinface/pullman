"""A line-oriented ACP server for the Google driver tests. No account or network."""

import json
import os
import subprocess
import sys
import time


def send(**message):
    print(json.dumps({"jsonrpc": "2.0", **message}), flush=True)


def reply(**result):
    send(id=msg["id"], result=result)


def update(event, **fields):
    send(
        method="session/update",
        params={"sessionId": sid, "update": {"sessionUpdate": event, **fields}},
    )


def config(selected):
    return [
        {
            "type": "select",
            "id": "model",
            "category": "model",
            "currentValue": selected,
            "options": [
                {
                    "group": "Gemini",
                    "options": [
                        {"value": "hydrogen", "name": "Gemini Hydrogen"},
                        *(
                            []
                            if case == "missing"
                            else [{"value": "opaque", "name": "Gemini 4 Neon"}]
                        ),
                    ],
                }
            ],
        }
    ]


sid = os.environ.get("AGY_SID", "conv-17")
case = sys.argv[1]
for line in sys.stdin:
    msg = json.loads(line)
    method = msg.get("method")
    params = msg.get("params", {})
    if method == "initialize":
        assert params["protocolVersion"] == 1
        if case == "crash":
            sys.exit("agy needs an update")
        roots = {} if os.environ.get("AGY_ONE_ROOT") else {"additionalDirectories": {}}
        reply(protocolVersion=1, agentCapabilities={"sessionCapabilities": {"resume": {}, **roots}})
    elif method in ("session/new", "session/resume"):
        assert params["cwd"] == os.getcwd() and params["mcpServers"] == []
        resumes = method == "session/resume"
        assert roots or "additionalDirectories" not in params
        if os.environ.get("AGY_ROOTS"):
            with open(os.environ["AGY_ROOTS"], "a") as f:
                f.write(json.dumps([method, params.get("additionalDirectories")]) + "\n")
        assert case == "auth" or resumes == (case in ("resume", "gone"))
        if resumes:
            assert params["sessionId"] == sid
        if case == "late":
            sys.exit("private detail")
        if case == "auth":
            send(id=msg["id"], error={"code": -32000, "message": "private detail"})
            continue
        if case == "gone":
            send(id=msg["id"], error={"code": -32002, "message": "private detail"})
            continue
        reply(sessionId=sid, configOptions=config("hydrogen"))
    elif method == "session/set_config_option":
        assert params == {"sessionId": sid, "configId": "model", "value": "opaque"}
        reply(configOptions=config("hydrogen" if case == "refused" else "opaque"))
        if case == "stuck":
            time.sleep(60)
        if case == "holds":
            subprocess.Popen([sys.executable, "-c", "import time; time.sleep(20)"])
    elif method == "session/prompt":
        assert params["sessionId"] == sid
        if case == "brief":
            brief, task = params["prompt"]
            assert "owner/repo#123" in brief["text"] and task == {"type": "text", "text": "test"}
        turn = msg["id"]
        if os.environ.get("AGY_PROMPTS"):
            with open(os.environ["AGY_PROMPTS"], "a") as f:
                f.write(json.dumps(params["prompt"]) + "\n")
        if case == "change":
            update("config_option_update", configOptions=config("hydrogen"))
            reply(stopReason="end_turn")
            continue
        if case == "exit":
            sys.exit(0)
        if case == "invalid":
            print("bad json", flush=True)
            continue
        if case == "nested":
            print("[" * 200000, flush=True)
            continue
        if case == "resume":
            reply(stopReason="end_turn")
            continue
        if case in ("expired", "broken"):
            code = -32000 if case == "expired" else -32603
            send(id=turn, error={"code": code, "message": "private detail"})
            continue
        if case == "refusal":
            reply(stopReason="refusal")
            continue
        update("agent_message_chunk", content={"type": "text", "text": "Hello "})
        update("agent_message_chunk", content={"type": "text", "text": "there"})
        tool = {"toolCallId": "a", "kind": "execute", "title": "ls"}
        update("tool_call", **tool, status="pending")
        if case == "output":
            malformed = [{"type": "content", "content": {"type": "text"}}]
            update("tool_call_update", toolCallId="a", content=malformed)
            for item, text, status in [
                ("a", "one", "in_progress"),
                ("a", "one two", "in_progress"),
                ("a", "one two", "completed"),
                ("b", "draft", "in_progress"),
                ("b", "final", "completed"),
            ]:
                content = [{"type": "content", "content": {"type": "text", "text": text}}]
                update("tool_call_update", toolCallId=item, status=status, content=content)
            reply(stopReason="end_turn")
            continue
        if case == "unknown":
            once = [{"kind": "allow_once", "optionId": "yes"}]
            refused = [
                {"toolCall": tool, "options": [{"kind": "allow_always", "optionId": "permanent"}]},
                {"toolCall": tool},
                {"toolCall": {"title": "ls"}, "options": once},
                {"toolCall": tool, "options": ["yes"]},
            ]
            for key, request in enumerate(refused, 7):
                send(
                    id=key,
                    method="session/request_permission",
                    params={"sessionId": sid, **request},
                )
            continue
        send(
            id=7,
            method="session/request_permission",
            params={
                "sessionId": sid,
                "toolCall": tool,
                "options": [
                    {"kind": "allow_always", "optionId": "permanent"},
                    {"kind": "allow_once", "optionId": "yes"},
                    {"kind": "reject_once", "optionId": "no"},
                ],
            },
        )
    elif method == "session/cancel":
        assert params["sessionId"] == sid
        if case == "quit":
            sys.exit(0)
        send(id=turn, result={"stopReason": "cancelled"})
    else:
        outcome = msg["result"]["outcome"]
        if case == "unknown":
            assert outcome == {"outcome": "cancelled"}
            if msg["id"] == 10:
                send(id=turn, result={"stopReason": "end_turn"})
            continue
        assert msg["id"] == 7
        if case in ("cancel", "quit"):
            assert outcome == {"outcome": "cancelled"}
            continue
        approved = case == "allow"
        assert outcome == {"outcome": "selected", "optionId": "yes" if approved else "no"}
        update("tool_call_update", toolCallId="a", status="completed" if approved else "failed")
        send(id=turn, result={"stopReason": "end_turn"})
