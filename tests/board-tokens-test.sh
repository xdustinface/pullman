#!/usr/bin/env bash
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

PYTHONPATH="$BOARD" python3 - <<'PY' && pass "local token profiles" || fail "local token profiles"
import contextlib
import io
import json
from pathlib import Path
from pullman import agents, commands, conversations

root = Path.home() / "board"
a = "00000000-1111-2222-3333-444444444444"
b = "11111111-1111-2222-3333-444444444444"
def write(path, *rows):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("".join(json.dumps(x)+"\n" for x in rows))
def profile(*args, code=0):
    out=io.StringIO()
    with contextlib.redirect_stdout(out):
        assert commands.main(["tokens","--state-dir",str(root),"--since","2020-01-01",
                              "--until","2020-01-02","--json",*args])==code
    assert "sensitive" not in out.getvalue()
    if not code:
        return json.loads(out.getvalue())
write(root/"agents/a.json",{"conversation":a})
write(root/"agents/b.json",{"conversation":"codex:"+b})
write(root/"agents/c.json",{"conversation":"antigravity:neon"})
write(root/"workflow/pr-1.json",{"claude":{"review":a}})
parent=conversations.PROJECTS_DIR/"demo"/(a+".jsonl")
ts="2020-01-01T00:00:00"
usage=dict(input_tokens=2,cache_creation_input_tokens=11,cache_read_input_tokens=100,output_tokens=4)
event=dict(type="assistant",timestamp=ts,message=dict(model="opus",id="m",usage=usage,
           content=[dict(type="tool_use",name="Read",id="tool")]))
result=dict(type="user",timestamp=ts,message=dict(content=[dict(type="tool_result",
           tool_use_id="tool",content="sensitive")]))
write(parent,event,event,result,dict(event,timestamp="2020-01-02",message=dict(event["message"],id="x")),
      dict(type="api-request-blob",usage=usage),dict(event,message=dict(event["message"],model="<synthetic>",id="s")))
worker=parent.with_suffix("")/"subagents/workflows/w/agent-one.jsonl"
write(worker,dict(event,message=dict(event["message"],id="w")))
write(worker.with_suffix(".meta.json"),dict(inWorkflowRun=True,description="scan:sensitive"))
with worker.open("a") as f:
    f.write('{"usage":')
c=profile("a","--weights","1","2","3")["sessions"][0]
assert c["session"]=="a" and c["requests"]==2 and c["writes"]==22 and c["total"]==234
assert c["workers"][0]["largest_results"]==[dict(chars=9,at=c["last"],tool="Read")]
assert c["workers"][1]["stage"]=="scan" and c["skipped"]==1
assert c["estimated_points"]==0.0 and c["workers"][1]["peak_context"]==113
assert profile(a)["sessions"][0]["fresh"]==4
card=profile("--pr","1")
assert len(card["sessions"])==1 and sum(r["writes"] for r in card["stages"])==22
profile("--pr","2",code=2)
assert profile("--provider","antigravity")["unsupported"]==["antigravity"]
rollout=agents.CODEX_HOME/"sessions/2020/01/01"/("rollout-2020-"+b+".jsonl")
info=dict(total_token_usage={"total_tokens":105},last_token_usage=dict(input_tokens=100,cached_input_tokens=75,output_tokens=5))
ev=dict(timestamp=ts,type="event_msg",payload=dict(type="token_count",info=info))
write(rollout,ev,dict(ev,timestamp="2020-01-01T00:01:00"))
c=profile("--provider","codex")["sessions"][0]
assert c["total"]==105 and c["fresh"]==25 and c["reads"]==75 and c["requests"]==1
assert len(profile()["sessions"])==2
profile("unknown",code=2)
profile("--weights","nan","1","2",code=2)
PY
finish
