#!/usr/bin/env bash
# Codex sessions: which agent a model names, the models offered, the launch and resume
# lines, and how a Codex launch learns its conversation id.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "$0")/lib.sh"

probe() {
    local what="$1" script="$2" out
    out=$(PYTHONPATH="$BOARD" python3 -c "$HARNESS
$script" 2>&1)
    if [ "$out" = "ok" ]; then pass "$what"; else fail "$what (got: $out)"; fi
}

# Fakes Codex's store under a throwaway home. The agent commands print the words they
# were handed, so a launch line can be run and read back.
HARNESS='
import json, pathlib, subprocess, tempfile, time, uuid
import pullman.actions.claude
from pullman import actions, agents, conversations, sessions, settings, state, workflow
from pullman.config import ClaudeConfig, CodexConfig

sessions.adopt("rocket")
home = pathlib.Path(tempfile.mkdtemp())
state.adopt(home / "state")
agents.CODEX_HOME = home / ".codex"
PRINT = "python3 -c \"import json, sys; print(json.dumps(sys.argv[1:]))\""
actions.claude.adopt(ClaudeConfig(command=PRINT + " claude"), (), CodexConfig(command=PRINT + " codex"))
tree = home / "tree"
tree.mkdir()

def run(line, where=tree):
    out = subprocess.run(["bash", "-c", line], capture_output=True, text=True, cwd=where).stdout
    return json.loads(out)

def rollout(cwd, prompt, started=None, thread=None, more=()):
    """Writes a Codex conversation started in `cwd` on `prompt`, then `more` records, returning its stored id."""
    thread = thread or str(uuid.uuid4())
    started = time.time() if started is None else started
    day = agents._sessions_dir() / time.strftime("%Y/%m/%d", time.localtime(started))
    day.mkdir(parents=True, exist_ok=True)
    stamp = time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime(started))
    lines = [
        {"type": "session_meta", "payload": {"id": thread, "cwd": str(cwd), "timestamp": stamp + ".000Z"}},
        {"type": "response_item", "payload": {"type": "message", "role": "user",
            "content": [{"type": "input_text", "text": "<environment_context>x</environment_context>"}]}},
        {"type": "response_item", "payload": {"type": "message", "role": "user",
            "content": [{"type": "input_text", "text": prompt}]}},
        *more,
    ]
    path = day / ("rollout-" + stamp.replace(chr(58), "-") + "-" + thread + ".jsonl")
    path.write_text("".join(json.dumps(line) + "\n" for line in lines))
    return agents.CODEX_PREFIX + thread

def live(pr, kind):
    return sessions.Session(sessions.session_name(pr, kind), pr, kind, 0.0)
'

section "a model names its agent"

probe "Codex values pass the allow-list in full, and nothing else does" '
for good in ("codex", "codex:gpt-6-luna", "codex:gpt-5.6-terra", "opus", "claude-opus-5-5"):
    if settings.clean_model(good) != good:
        raise SystemExit("refused " + good)
for bad in ("codex:", "codex:GPT 6", "codex:x;rm -rf ~", "codex:$(id)", "gpt-6-luna", "codex-luna"):
    if settings.clean_model(bad) is not None:
        raise SystemExit("accepted " + repr(bad))
if (agents.of_model("codex"), agents.of_model("codex:gpt-6-luna"), agents.of_model("opus")) != ("codex", "codex", "claude"):
    raise SystemExit("a model names the wrong agent")
if agents.codex_model("codex") is not None or agents.codex_model("codex:gpt-6-luna") != "gpt-6-luna":
    raise SystemExit("the model passed to Codex is wrong")
print("ok")'

probe "the pickers always offer Claude, and Codex with its catalog only when installed" '
(agents.CODEX_HOME).mkdir()
(agents.CODEX_HOME / "models_cache.json").write_text(json.dumps({"models": [
    {"slug": "gpt-6-luna", "display_name": "GPT-6-Luna", "visibility": "list"},
    {"slug": "gpt-reserve", "display_name": "Hidden", "visibility": "hide"},
    {"slug": "bad slug; rm", "display_name": "Bad", "visibility": "list"},
]}))
def offered(claude, codex):
    agents.adopt(claude, codex)
    return [c["id"] for c in settings.model_choices()], settings.default_label()
both = offered("python3", "python3")
if both != (list(settings.MODELS) + ["codex", "codex:gpt-6-luna"], "Claude default"):
    raise SystemExit("with both installed: " + repr(both))
if settings.model_label("codex:gpt-6-luna") != "Codex · GPT-6-Luna":
    raise SystemExit("the catalog name is not shown: " + settings.model_label("codex:gpt-6-luna"))
only = offered("no-such-claude-here", "python3")
if only != both or agents.of_model(None) != "claude":
    raise SystemExit("a missed Claude moved the board to Codex: " + repr(only))
neither = offered("no-such-claude-here", "no-such-codex-here")
if neither != (list(settings.MODELS), "Claude default"):
    raise SystemExit("with neither found, the board stopped offering Claude: " + repr(neither))
bin_dir = home / "bin"
bin_dir.mkdir()
cli = bin_dir / "codex-cli"
cli.write_text("#!/bin/sh\necho codex-cli 0.162.0\n")
cli.chmod(0o755)
def catalog_from(client):
    (agents.CODEX_HOME / "models_cache.json").write_text(json.dumps({"client_version": client, "models": [
        {"slug": "gpt-6-luna", "display_name": "GPT-6-Luna", "visibility": "list"}]}))
    return offered("python3", str(cli))[0][-1]
if catalog_from("0.174.0") != "codex":
    raise SystemExit("a catalog a newer Codex wrote offered models the installed CLI cannot run")
if catalog_from("0.162.0") != "codex:gpt-6-luna" or catalog_from("0.150.1") != "codex:gpt-6-luna":
    raise SystemExit("a catalog the installed CLI can run was dropped")
(agents.CODEX_HOME / "models_cache.json").write_text("not json")
agents.adopt("python3", "python3")
if [c["id"] for c in settings.model_choices()][-1] != "codex":
    raise SystemExit("an unreadable catalog should still offer the Codex default")
print("ok")'

probe "a skill call is written the way each agent calls skills, and a plain prompt is left alone" '
cases = [
    ("/converge 12", "codex", "$converge 12"), ("$converge 12", "claude", "/converge 12"),
    ("/check 7", "claude", "/check 7"), ("fix the build", "codex", "fix the build"),
    ("/", "codex", "/"), ("/ spaced", "codex", "/ spaced"), ("$5 tip", "codex", "$5 tip"),
]
for text, agent, want in cases:
    if agents.skill_call(text, agent) != want:
        raise SystemExit(repr(text) + " for " + agent + " became " + repr(agents.skill_call(text, agent)))
print("ok")'

section "launching and resuming Codex"

probe "a Codex model starts Codex on the prompt once, with its model and the board identity, and records the launch" '
settings.set_model("codex:gpt-6-luna")
line, where = actions.claude._claude_command("7", "main", tree, False, prompt="$check 7")
if where != tree or run(line) != ["codex", "--no-alt-screen", "--no-daemon", "-m", "gpt-6-luna", "--", "$check 7"]:
    raise SystemExit("launched " + repr(run(line)))
if "PULLMAN_BOARD=rocket" not in line or "PULLMAN_STATE_DIR=" not in line:
    raise SystemExit("the board identity is missing: " + line[:100])
if run(line) != ["codex", "--no-alt-screen", "--no-daemon", "-m", "gpt-6-luna"]:
    raise SystemExit("a replay from the shell history sent the first prompt again")
launch = workflow.codex_launch("7", "main")
if not launch or launch["cwd"] != str(tree) or launch["probe"] != "$check 7":
    raise SystemExit("the launch was not recorded: " + repr(launch))
if actions.claude.session_agent("7", "main") != "codex":
    raise SystemExit("the session is not known to run Codex")
settings.set_model("codex")
bare, _ = actions.claude._claude_command("8", "main", tree, False)
if run(bare) != ["codex", "--no-alt-screen", "--no-daemon"]:
    raise SystemExit("the Codex default passed flags: " + repr(run(bare)))
print("ok")'

probe "prompts off starts Codex without approvals, and the board sessions stay on Claude" '
settings.set_model("codex")
settings.set_prompts("off")
line, _ = actions.claude._claude_command("7", "main", tree, True)
if run(line) != ["codex", "--no-alt-screen", "--no-daemon", "--dangerously-bypass-approvals-and-sandbox"]:
    raise SystemExit("prompts off: " + repr(run(line)))
settings.set_model("codex:gpt-6-luna")
ask, _ = actions.claude._claude_command(sessions.ASK_ID, sessions.ASK_KIND, tree, True)
got = run(ask)
if got[0] != "claude" or any("codex" in word for word in got):
    raise SystemExit("the ask session ran " + repr(got))
print("ok")'

probe "the poll finds a launch its conversation, and the next open resumes it in Codex whatever is picked" '
settings.set_model("codex")
line, _ = actions.claude._claude_command("7", "main", tree, False, prompt="ship it")
if conversations.follow([live("7", "main")]):
    raise SystemExit("an id was claimed before Codex wrote one")
other = home / "elsewhere"
other.mkdir()
rollout(other, "ship it")
rollout(tree, "ship it", started=time.time() - 3600)
cid = rollout(tree, "ship it")
moved = conversations.follow([live("7", "main")])
if moved != {"rocket-pr-7": cid} or workflow.claude_id("7", "main") != cid:
    raise SystemExit("followed " + repr(moved))
if workflow.codex_launch("7", "main") is not None:
    raise SystemExit("the launch still waits after its id was found")
settings.set_model("opus")
line, where = actions.claude._claude_command("7", "main", home, False)
if where != tree or run(line, where) != ["codex", "resume", "--no-alt-screen", "--no-daemon", cid.split(":")[1]]:
    raise SystemExit("resumed " + repr(run(line, where)) + " in " + str(where))
if actions.claude.conversation_age("7", "main", tree) is None or not actions.claude.conversation_exists(cid):
    raise SystemExit("the Codex conversation is not seen as resumable")
print("ok")'

probe "two launches in one directory each claim the conversation holding their own prompt" '
settings.set_model("codex")
actions.claude._claude_command("a1b2c3d4e5f6", "work", tree, False, prompt="first task")
actions.claude._claude_command("f6e5d4c3b2a1", "work", tree, False, prompt="second task")
second = rollout(tree, "second task")
first = rollout(tree, "first task", started=time.time() + 1)
conversations.follow([live("a1b2c3d4e5f6", "work"), live("f6e5d4c3b2a1", "work")])
got = (workflow.claude_id("a1b2c3d4e5f6", "work"), workflow.claude_id("f6e5d4c3b2a1", "work"))
if got != (first, second):
    raise SystemExit("swapped: " + repr(got))
print("ok")'

probe "a launch with no prompt never takes a conversation a parked session already holds" '
settings.set_model("codex")
actions.claude._claude_command("b0b0b0b0b0b0", "work", tree, False)
time.sleep(0.01)
actions.claude._claude_command("a0a0a0a0a0a0", "work", tree, False, prompt="task a")
held = rollout(tree, "task a")
conversations.follow([live("a0a0a0a0a0a0", "work")])
if workflow.claude_id("a0a0a0a0a0a0", "work") != held:
    raise SystemExit("the prompted launch did not learn its id")
line, _ = actions.claude._claude_command("b0b0b0b0b0b0", "work", tree, False)
if workflow.claude_id("b0b0b0b0b0b0", "work") == held or run(line) != ["codex", "--no-alt-screen", "--no-daemon"]:
    raise SystemExit("took the parked session conversation: " + repr(run(line)))
print("ok")'

probe "an older launch with no prompt never takes the conversation a newer prompted launch started" '
settings.set_model("codex")
actions.claude._claude_command("c0c0c0c0c0c0", "work", tree, False)
time.sleep(0.01)
actions.claude._claude_command("d0d0d0d0d0d0", "work", tree, False, prompt="task d")
held = rollout(tree, "task d")
if actions.claude.resumable_conversation("c0c0c0c0c0c0", "work", tree):
    raise SystemExit("the unprompted launch would resume the prompted launch conversation")
conversations.follow([live("c0c0c0c0c0c0", "work"), live("d0d0d0d0d0d0", "work")])
if workflow.claude_id("d0d0d0d0d0d0", "work") != held:
    raise SystemExit("the prompted launch did not learn its id")
if workflow.claude_id("c0c0c0c0c0c0", "work") or workflow.codex_launch("c0c0c0c0c0c0", "work") is None:
    raise SystemExit("the unprompted launch stopped waiting")
print("ok")'

probe "a launch not yet written starts Codex again from its first launch time, never a stale resume" '
settings.set_model("codex")
actions.claude._claude_command("9", "main", tree, False)
at = workflow.codex_launch("9", "main")["at"]
time.sleep(0.01)
settings.set_model("codex:gpt-6-luna")
line, _ = actions.claude._claude_command("9", "main", tree, False)
if run(line) != ["codex", "--no-alt-screen", "--no-daemon", "-m", "gpt-6-luna"] or workflow.codex_launch("9", "main")["at"] != at:
    raise SystemExit("relaunched " + repr(run(line)) + " and moved the launch time")
cid = rollout(tree, "late first message")
settings.set_model("opus")
line, _ = actions.claude._claude_command("9", "main", tree, False)
if run(line) != ["codex", "resume", "--no-alt-screen", "--no-daemon", cid.split(":")[1]]:
    raise SystemExit("the written conversation was not resumed: " + repr(run(line)))
print("ok")'

probe "a work start resumes a Codex conversation the poll has not claimed yet, without its prompt" '
import pullman.actions.work
from pullman import todos
class Engine:
    def available(self): return True
    def ensure(self, pr, cwd, cmd, kind):
        self.cmd, self.cwd = cmd, cwd
        return ("rocket-work-" + pr, True)
engine = Engine()
actions.work.backends.current = lambda: engine
settings.set_model("codex")
item = todos.add("open the search pull request")
actions.work.todo_action(tree, {"action": "start", "id": item["id"]})
cid = rollout(tree, "open the search pull request")
res, _ = actions.work.todo_action(tree, {"action": "start", "id": item["id"]})
got = run(engine.cmd, engine.cwd)
if got != ["codex", "resume", "--no-alt-screen", "--no-daemon", cid.split(":")[1]] or not res.message.startswith("brought back"):
    raise SystemExit("restarted with " + repr(got) + ": " + res.message)
print("ok")'

probe "a launch Codex never wrote gives way to a new Claude conversation once Claude is picked" '
older = str(uuid.uuid4())
workflow.set_claude_id("12", "main", older)
transcript = actions.claude._conversation_path(tree, older)
transcript.parent.mkdir(parents=True, exist_ok=True)
transcript.write_text("{}\n")
settings.set_model("codex")
actions.claude._claude_command("12", "main", tree, True)
if workflow.codex_launch("12", "main") is None:
    raise SystemExit("the Codex launch was not recorded")
settings.set_model("opus")
if actions.claude.next_agent("12", "main", None) != "claude":
    raise SystemExit("the next launch is still taken for Codex")
line, _ = actions.claude._claude_command("12", "main", tree, False)
cid = workflow.claude_id("12", "main")
if workflow.codex_launch("12", "main") is not None or cid == older or older in line:
    raise SystemExit("launched " + line[-160:])
if "--session-id " + cid not in line or run(line)[0] != "claude":
    raise SystemExit("no new Claude conversation: " + line[-160:])
print("ok")'

probe "a Codex conversation that is gone gives way to a new Claude one, never a Claude id that names Codex" '
gone = agents.CODEX_PREFIX + str(uuid.uuid4())
workflow.set_claude_id("11", "main", gone)
settings.set_model("opus")
line, _ = actions.claude._claude_command("11", "main", tree, False)
cid = workflow.claude_id("11", "main")
if cid == gone or cid.startswith("codex") or "--session-id " + cid not in line:
    raise SystemExit("launched " + line[-160:])
if gone not in workflow.superseded_ids("11", "main"):
    raise SystemExit("the Codex conversation was not kept as replaced")
print("ok")'

section "reading a Codex conversation"

# Invented records in the shapes Codex writes, with a helper per kind.
CODEX_RECORDS='
def said(role, *texts, phase=None):
    kind = "output_text" if role == "assistant" else "input_text"
    payload = {"type": "message", "role": role, "content": [{"type": kind, "text": t} for t in texts]}
    if phase:
        payload["phase"] = phase
    return {"type": "response_item", "payload": payload}

def event(kind, **fields):
    return {"type": "event_msg", "payload": {"type": kind, **fields}}

def counted(total, inp=0):
    usage = {"input_tokens": inp, "cached_input_tokens": 0, "output_tokens": total - inp, "total_tokens": total}
    return event("token_count", info={"total_token_usage": usage, "last_token_usage": usage, "model_context_window": 258400})
'

probe "a Codex transcript shows what was said and hides Codex context, tools and turns taken back" "$CODEX_RECORDS"'
records = [
    said("developer", "<permissions instructions>secret rules</permissions instructions>"),
    said("user", "# AGENTS.md instructions for /tree\n\n<INSTRUCTIONS>house rules</INSTRUCTIONS>"),
    event("user_message", message="the first ask"),
    {"type": "response_item", "payload": {"type": "reasoning", "summary": [], "encrypted_content": "zzz"}},
    said("assistant", "looking around first", phase="commentary"),
    {"type": "response_item", "payload": {"type": "function_call", "name": "exec_command", "arguments": "{\"cmd\": \"ls\"}", "call_id": "c1"}},
    {"type": "response_item", "payload": {"type": "function_call_output", "call_id": "c1", "output": "tool noise"}},
    {"type": "response_item", "payload": {"type": "custom_tool_call", "name": "exec", "input": "more noise", "call_id": "c2"}},
    said("assistant", "the **first** answer", phase="final_answer"),
    said("user", "<image name=[Image #1] path=\"/tmp/x.png\">", "</image>", "a regretted ask"),
    {"type": "response_item", "payload": {"type": "message", "role": "user", "content": [{"type": "input_image", "image_url": "data:"}]}},
    said("assistant", "a regretted answer"),
    event("thread_rolled_back", num_turns=1),
    said("user", "<turn_aborted>\nThe user interrupted.\n</turn_aborted>"),
    said("user", "#5192 needs a look"),
    "not json",
    said("assistant", "the last word"),
]
cid = rollout(tree, "the first ask", more=records)
t = conversations.transcript_text(cid)
order = [t.find(s) for s in ("❯ the first ask", "looking around first", " answer", "❯ #5192 needs a look", "the last word")]
if min(order) < 0 or order != sorted(order):
    raise SystemExit("said, in order: " + repr(order) + " " + repr(t))
hidden = ("environment_context", "AGENTS.md", "house rules", "secret rules", "tool noise", "more noise", "exec_command",
          "zzz", "Image #1", "regretted", "interrupted", "**")
if any(h in t for h in hidden):
    raise SystemExit("leaked " + repr([h for h in hidden if h in t]))
if t.count("the first ask") != 1 or "saved conversation above" not in t or "\n" in t.replace("\r\n", ""):
    raise SystemExit("not drawn for the terminal: " + repr(t))
for bad in (agents.CODEX_PREFIX + str(uuid.uuid4()), "codex:../../etc/passwd", "codex:"):
    if conversations.transcript_text(bad) != "":
        raise SystemExit("rendered " + repr(bad))
print("ok")'

probe "a Codex context is its last count, and a count with nothing counted yet is passed over" "$CODEX_RECORDS"'
import os
fresh = rollout(tree, "hello", more=[event("token_count", info=None, rate_limits={})])
if conversations.context_tokens(fresh) is not None:
    raise SystemExit("a count with no info read as " + repr(conversations.context_tokens(fresh)))
used = rollout(tree, "hello", more=[counted(900, 800), said("assistant", "hi"), counted(1500, 1400), event("token_count", info=None)])
if conversations.context_tokens(used) != 1500:
    raise SystemExit("context " + repr(conversations.context_tokens(used)))
squeezed = rollout(tree, "hello", more=[counted(90000, 89000), {"type": "compacted", "payload": {"message": ""}}, counted(23164)])
if conversations.context_tokens(squeezed) != 23164:
    raise SystemExit("after compacting " + repr(conversations.context_tokens(squeezed)))
if conversations.context_tokens(agents.CODEX_PREFIX + str(uuid.uuid4())) is not None:
    raise SystemExit("a missing rollout has a context")
path = agents.codex_rollout(used)
os.utime(path, (1000.0, 1000.0))
if conversations.last_written(used) != 1000.0:
    raise SystemExit("last written " + repr(conversations.last_written(used)))
print("ok")'

section "typing into Codex"

probe "the board reads Codex input line, and never takes a menu for a ready prompt" '
idle = "  >_ OpenAI Codex (v0.162.0)\n\n› Ask Codex to do anything\n\n  GPT-6 medium · ~/tree\n  ? for shortcuts\n"
typed = idle.replace("Ask Codex to do anything", "$check 7")
if sessions.input_line(typed) != "› $check 7":
    raise SystemExit("input line: " + repr(sessions.input_line(typed)))
inline = idle.replace("? for shortcuts", "").replace("~/tree", "~/tree · ← for agents")
if not all(any(m in screen for m in sessions.READY_MARKERS) for screen in (idle, inline)):
    raise SystemExit("an idle Codex is not seen as ready")
menu = "  Trust this folder?\n\n› 1. Trust and continue\n  2. Quit\n\n  enter continue · esc quit\n"
if any(m in menu for m in sessions.READY_MARKERS):
    raise SystemExit("a Codex menu is taken for a ready prompt")
print("ok")'

section "a Codex session waiting on a person"

# Screens as Codex 0.162 draws them, captured from a live session or its own snapshots.
SCREENS='
from pullman import attention
FOOTER = "\n  GPT-6-Astra low · ~/tree · Create note.txt with hi\n  ← for agents · ? for shortcuts\n"
IDLE = """› Create note.txt containing hi.

• Created note.txt containing hi.

  Worked for 21s • 12:55 AM


› Ask Codex to do anything
""" + FOOTER
# Codex keeps its shortcut hint while a turn runs, so only the status row tells the two apart.
WORKING = """› Create note.txt containing hi.


• Working (1s • esc to interrupt)


› Ask Codex to do anything
""" + FOOTER
QUEUED = """› Create note.txt containing hi.

• Investigating rendering code (1h 02m 05s • esc to interrupt)

• Queued follow-up inputs
  ↳ $check 7
  ↳ Also look at the tests.
  ↳ And the docs.
  ↳ Then stop.
    ⇧← edit last queued message

› Ask Codex to do anything
""" + FOOTER
DRAFT = IDLE.replace("› Ask Codex to do anything", "› $check 7").replace("  ← for agents · ? for shortcuts\n", "")
# With `--no-alt-screen` the hints join the status line, and only an empty input gets the agents
# hint. A streaming reply can hide the status row, but the status line spinner stays.
INLINE = "\n  GPT-6-Astra low · ~/tree · Create note2.txt · ← for agents\n"
INLINE_IDLE = IDLE.replace(FOOTER, INLINE)
INLINE_STREAMING = """• I will run sleep 15, then create


› Ask Codex to do anything

  GPT-6-Astra low · ~/tree · ⠸ · ← for agents
"""
INLINE_QUEUED = QUEUED.replace(FOOTER, INLINE)
INLINE_DRAFT = IDLE.replace("› Ask Codex to do anything", "› a draft").replace(
    FOOTER, "\n  GPT-6-Astra low · ~/tree · Create note2.txt             Plan mode\n")
APPROVAL = """• Running touch note.txt


  Would you like to run the following command?

  Environment: local

  Reason: The workspace is read-only, so this command requires write approval.

  $ touch note.txt


› 1. Yes, proceed (y)
  2. Yes, and do not ask again for commands that start with `touch note.txt` (p)
  3. No, and tell Codex what to do differently (esc)

  Press enter to confirm or esc to cancel
"""
QUESTION = """› Ask me whether the plan should use red or blue.



  Question 1/1 (1 unanswered)
  Should the plan use red or blue?

  › 1. Red                Use red for the plan.
    2. Blue               Use blue for the plan.
    3. None of the above  Optionally, add details in notes (tab)

  tab to add notes | enter to submit answer | esc to interrupt
"""
FREEFORM = """  Question 2/2 (2 unanswered)
  Share details.
  › Type your answer (optional)
  enter to submit all | ⌃p / ⌃n change question | esc to interrupt
"""
FORM = """  Field 1/1
  Allow Calendar to create an event
  › 1. Allow   Run the tool and continue
    2. Cancel  Cancel this tool call
  enter to submit | esc to cancel
"""
PLAN = """• Proposed Plan

  1. Append bye as a new line at the end of README.md.

  Worked for 4s • 12:56 AM


  Implement this plan?


› 1. Yes, implement this plan          Switch to Default and start coding
  2. Yes, clear context and implement  Start a fresh thread (current context: 2% used)
  3. No, stay in Plan mode             Continue planning with the model

  enter select · esc back
"""
TRUST = """  Trust this folder? Codex can read, edit, and run files here, subject to your permission settings.

› 1. Trust and continue
  2. Back to Agent Command Center

  enter continue · esc back
"""
'

probe "Codex at its prompt reads as waiting on either screen, and a running turn never does" "$SCREENS"'
for name, screen in (("idle", IDLE), ("idle inline", INLINE_IDLE),
                     ("idle titled inline", INLINE_IDLE.replace("Create note2.txt", "Press enter to submit the search form"))):
    if attention.ready_for_a_prompt(screen, agents.CODEX) != (True, ""):
        raise SystemExit("an " + name + " Codex reads as busy")
for name, screen in (("working", WORKING), ("queued", QUEUED), ("drafting", DRAFT),
                     ("streaming inline", INLINE_STREAMING), ("queued inline", INLINE_QUEUED),
                     ("drafting inline", INLINE_DRAFT),
                     ("titled", WORKING.replace("Create note.txt with hi", "Add a button to submit the form")),
                     ("titled inline", INLINE_QUEUED.replace("Create note2.txt", "Add a button to submit the form")),
                     ("menu-titled inline", INLINE_QUEUED.replace("Create note2.txt", "Press enter to submit the search form"))):
    if attention.waiting_for_a_human(screen, agents.CODEX):
        raise SystemExit("a " + name + " Codex reads as waiting")
    if attention.ready_for_a_prompt(screen, agents.CODEX) != (False, "it is working"):
        raise SystemExit("a " + name + " Codex is not refused as working")
print("ok")'

probe "an approval, a question, a form, a plan popup and the trust screen wait on a choice a prompt must not answer" "$SCREENS"'
for name, screen in (("approval", APPROVAL), ("question", QUESTION), ("free-form question", FREEFORM),
                     ("form", FORM), ("plan popup", PLAN), ("trust screen", TRUST)):
    if not attention.waiting_for_a_human(screen, agents.CODEX):
        raise SystemExit("a Codex " + name + " does not read as waiting")
    ok, why = attention.ready_for_a_prompt(screen, agents.CODEX)
    if ok or "choice" not in why:
        raise SystemExit("a Codex " + name + " would take a prompt: " + repr((ok, why)))
print("ok")'

probe "a screen is read the way its session agent draws it, and the poll asks the session which agent it runs" "$SCREENS"'
for screen in (IDLE, APPROVAL, PLAN):
    if attention.waiting_for_a_human(screen):
        raise SystemExit("a Codex screen read as Claude claims a wait: " + screen[-60:])
claude_menu = "  4. Type something.\nEnter to select · ↑/↓ to navigate · Esc to cancel\n"
if attention.waiting_for_a_human(WORKING.replace("• Created", claude_menu), agents.CODEX):
    raise SystemExit("Claude menu text in a Codex transcript reads as a Codex choice")
if attention.waiting_for_a_human(claude_menu, agents.CODEX) or not attention.waiting_for_a_human(claude_menu):
    raise SystemExit("a Claude menu is read the Codex way")
w = attention.Watch(idle_seconds=60.0)
w.observe("s", IDLE, 1000.0, agent=agents.CODEX)
w.observe("t", IDLE, 1000.0)
if w.waiting_since("s", 1061.0) != 1000.0 or w.waiting_since("t", 1061.0) is not None:
    raise SystemExit("the watch did not read each screen by its agent")
from pullman import workflow_poll
workflow.set_claude_id("12", "main", rollout(tree, "hi"))
workflow.set_codex_launch("13", "review", time.time(), tree, "hi")
workflow.set_claude_id("14", "main", str(uuid.uuid4()))
got = [workflow_poll.drawn_by(live(pr, kind)) for pr, kind in (("12", "main"), ("13", "review"), ("14", "main"), ("15", "main"))]
if got != ["codex", "codex", "claude", "claude"]:
    raise SystemExit("drawn by " + repr(got))
print("ok")'

finish
