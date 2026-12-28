# The agent driver

See the [coding agent roadmap](agent-roadmap.md) for proposed integrations and their acceptance tests.

A second way to show a session (issue #61): the board drives the agent through its programmatic interface and draws the conversation itself, instead of showing the agent's terminal. This document is the contract between the board and the page for that view. One contract covers the agents, so the page never needs to know which one it talks to, except where the agents really differ (see the end).

The code is `pullman/agent_driver.py` (the `AgentDriver` protocol, the names below, the event log), `pullman/codex_driver.py` (the Codex driver), `pullman/claude_driver.py` (the Claude driver), `pullman/workflow_run.py` (what a background workflow came to), `pullman/agenthost.py` (the host process a Claude conversation runs in) and `pullman/drivers.py` (the board's driver sessions). The page's view of a session is `pullman/web/js/agent.js`, and `pullman/web/js/agentflow.js` draws the card of a background workflow. **Session view** in Settings chooses it for the sessions the board starts next (see [On the board](#on-the-board)). The page's fixture opens it too, with `?fixture=1&agent=claude#pr=431`, or `agent=codex`. `&flow=1` and `&flow=done` add a converge run to the Claude one, `&flow=again` adds two, and `&tasks=1` two agents and a command running in the background, and `&watch=1` a release Claude is left to watch, with the turns it starts itself.

## Google Antigravity driver

[Link the machine’s Google Antigravity subscription](configuration.md#google-antigravity) to choose Gemini 4 Neon on task cards. New and resumed sessions check the linked email before launching. Google runs in Agent view regardless of the preferred session view.

`pullman/antigravity_driver.py` runs one `agy acp` process per conversation. It finds Gemini Neon in the [session model options](https://antigravity.google/docs/ide/extensions/acp/), selects the value Google returned and checks the result before accepting a prompt. A model change away from Neon blocks the next prompt. The board records `antigravity:<sessionId>` and resumes the same conversation without replaying prompts. If Antigravity answers that the conversation no longer exists, the card shows it as not found, and opening the card again asks before it sends the original prompt to a new conversation. It never copies the process environment to the event log or session metadata.

Only one-time tool decisions appear. An ACP grant that persists past the session would exceed the scope of Pullman's session approval. A request with no one-time options is cancelled. The driver accepts plain text, interruption and stop. It declines skills, steering, background work and changes to the model, effort level or permission mode.

Run `bash tests/board-antigravity-test.sh` to exercise the protocol with a scripted child process. It needs no Google account.

## Events to the page

Every event is one JSON object with the same envelope:

```json
{"seq": 12, "at": 1796650004.512, "session": "rocket-pr-7", "type": "message", "...": "..."}
```

- `seq` numbers the session's events from 1, without gaps, and keeps counting across board restarts. The page asks for history after the last `seq` it holds.
- `at` is when the event happened, in seconds since the epoch. A live event carries the time the board logged it. A `backfill` event carries the time Claude's transcript or Codex's history gives it, when either does, so its `at` can be earlier than that of an event with a lower `seq`.
- `session` is the board's session name.
- `turn` and `item` name the agent's own turn and item ids wherever an event belongs to one. They group deltas with the event that completes them.

| Event | Fields | Meaning |
| --- | --- | --- |
| `state` | `state` | The conversation's state changed. Sent only on a change. |
| `turn.start` | `turn`, `prompt`?, `backfill`? | The agent started working on a prompt. `prompt` is the text the driver sent for the turn, when it knows it. The page shows it until the turn's user `message` takes its place, which Claude sends only after any compaction. Antigravity leaves it out, since its user `message` follows at once. |
| `turn.end` | `turn`, `status`, `error`?, `lost`?, `backfill`? | The turn ended: `completed`, `interrupted` or `failed`. `lost` marks a turn that failed because its agent exited or the connection broke, not because of an API error. For Codex, a later `backfill` replaces it when Codex had completed the turn. |
| `message.delta` | `turn`, `item`, `text` | A piece of a message still being written. |
| `message` | `turn`, `item`, `role`, `text`, `phase`?, `origin`?, `backfill`? | A whole message. `role` is `user` or `assistant`. Codex marks assistant messages `commentary` or `final_answer` in `phase`. `origin` is `task` on a user message the agent wrote itself when a background task ended, and `text` is then the task's summary. A task that reported while still running has such a message only as `backfill`. |
| `tool.start` | `turn`, `item`, `kind`, `title`, `parent`?, details, `backfill`? | The agent started a tool call. A second one for the same `item` says that a call from before an `exited` still runs. |
| `tool.output` | `turn`, `item`, `text`, `parent`? | Output the tool printed so far. |
| `tool.end` | `turn`, `item`, `kind`, `title`, `status`, `parent`?, `output`?, `background`?, details, `backfill`? | The tool call ended: `completed`, `failed` or `declined`. `background` is true on an `agent` call that ended while its subagent works on. |
| `approval.request` | `request`, `kind`, `turn`, `item`, `title`, `choices`, `parent`?, `reason`?, `description`?, `scope`?, details | The agent waits for a person. Answer with `approve`. A `request` key is never reused within a session. `reason` is why the agent's safety check asks. `description` is the agent's own words for what a command does (Claude only). `scope` is what `accept_session` would allow, such as a command prefix (Claude only). |
| `approval.resolved` | `request`, `decision` | The request was answered or can no longer be. `decision` is null when it was answered somewhere else, such as the agent's terminal, or when the connection to the agent closed first. |
| `usage` | `turn`?, `last`?, `tokens`?, `context_window`?, `cost_usd`?, `total_cost_usd`? or `limits` | Token use after a request or a turn, or the account's plan limits (see [Where the agents differ](#where-the-agents-differ)). |
| `notice` | `level`, `text`, `retry`? | Something to show that is not part of the conversation. `level` is `info`, `warning` or `error`. `retry` is true when the agent retries the request by itself, and `retry.over` follows once the service answers. |
| `retry.over` | `turn` | The agent's service answers again after a `notice` that it retries. Logged once, as the reply begins. |
| `skills` | `skills` | What the agent can be called with, each `{name, description, kind?}`. The latest replaces any before it. |
| `workflow` | `turn`, `item`, `run`, `name`, `status`, `started`, `ended`, `earlier`, `outcome`, `phases`, `steps`, `findings`?, `budget`?, `bot`? | Where a background workflow stands (see [Background workflows](#background-workflows)). The latest for a `run` replaces any before it. |
| `workflow.now` | `turn`, `item`, `run`, `text` | The latest tool call of one of the workflow's agents, in a few words. |
| `tasks` | `tasks`, `reset`? | What still runs in the background, each `{task_id?, item, kind, title, started}`: Claude's own id for the task, the tool call that started it (null until the agent says which), `agent`, `command` or `task`, its description, and when it started. The latest replaces any before it, and an empty list says nothing runs. `reset` marks the empty list a new Codex conversation starts with. A workflow has its own `workflow` events and is not listed. The page counts and names them on one line above the message box, opens it to a list with each one's step and Stop, and says on the line of the turn that started them how many still work. An `exited` state ends them all. |
| `queued` | `messages` | The messages sent while a turn runs that the agent has not taken yet, oldest first, each `{item, text}`. The latest replaces any before it, and an empty list says none waits. The page lists them above the composer, each with Remove. An `exited` state drops them all. The board logs one after `starting` for the prompt a launch sends once the agent runs, with an `item` of null, so it has no Remove. It becomes the prompt of the next turn until that turn's user `message` takes its place, and an `exited` before any turn keeps it on show until the next `starting`. |
| `aside` | `aside`, `thread`, `question` or `answer` or `error` | A question asked on the side (see [Side questions](#side-questions)). The first event of an `aside` id holds the `question`, and one more ends it with the `answer` or the `error`. |

The states are:

- `starting`: the board is starting the agent. Only the board logs it, never a driver.
- `working`: a turn runs.
- `waiting_approval`: the agent waits for an `approval.request` of kind `command`, `file_change` or `permissions`.
- `waiting_input`: the agent waits for an answer to a question (`approval.request` of kind `question`).
- `idle`: nothing runs and the agent takes a prompt.
- `exited`: the conversation's process is gone. Opening it again resumes it. The page shows a tool call that never got its `tool.end` as failed from here on, unless one arrives later. A later `tool.start` or `tool.output` for the call or one of its steps shows it as running again.
- `error`: the agent reported that it cannot go on.

Tool kinds are `command` (details `cwd`, and on `tool.end` also `exit_code` and `output`), `file_change` (details `changes`, each `{path, change, added?, removed?, diff?}`), `mcp`, `tool`, `web_search`, `agent` and `image`.

A file change carries `diff` and the `added` and `removed` line counts wherever the agent says what it changes, which is every change from Codex and Claude's `Edit`, `MultiEdit` and `Write`. `diff` is the hunks of a unified diff, from the first `@@` line on, without file headers. An added file is all `+` lines and a deleted one all `-` lines. Claude's edits name the text they replace rather than its lines, so their hunks count lines from the start of that text. A `Write` over an existing file is diffed against the file as it was when the call started.

An `agent` tool call runs a subagent. Its `tool.end` may carry `output`, the subagent's answer. One with `background` says only that the subagent was started or moved to the background, as a Codex `spawnAgent` call and a Claude background subagent do. No second `tool.end` follows when that subagent is done, so the page shows the call as neither running nor passed while none of its steps run, unless the latest `tasks` lists it as still running. A tool event or `approval.request` with `parent` is one of the subagent's own steps, and `parent` is the `item` of the `agent` call that started it. The page draws those steps inside that call's block. The subagent's messages, turns and states stay out of the conversation, and its steps carry the `turn` of the conversation's own turn.

The agent reports its `skills` as a conversation opens and again whenever the list changes, and only names it reports itself are listed. A `description` is one line. `kind` is `skill` or `command`, since Claude takes both after a `/`. Codex has only skills. Claude says which is which only as a turn starts, so its first list, sent before any turn, has no `kind`, and neither has a command it adds until the next turn begins. The page offers the list in the composer, behind `$` for Codex and `/` for Claude.

Approval kinds are `command` (details `cwd`), `file_change` (detail `grant_root` from Codex, `changes` from Claude), `permissions` (detail `permissions`, as the agent asked for them) and `question` (detail `questions`, each `{id, header, question, options, other, secret}`, with `options` a list of `{label, description}`, the description left out when the agent gave none, and `multiple` from Claude when more than one option may be picked. A log written before options carried descriptions holds plain label strings, which the page still reads). `choices` lists the decisions the agent offers, from `accept`, `accept_session`, `decline` and `cancel`.

### Board-hosted Converge

The built-in action starts a dedicated Codex or Antigravity conversation in Agent view. The parent handles the skill prologue, questions and final report. After preflight it ends a turn with `PULLMAN_CONVERGE {"base":"origin/main"}` using the PR’s actual base. The board refuses a base that differs from the one it read for the pull request, and refuses to run when it could not read one. Only a completed assistant turn in the bound conversation can request a run. The board supplies the worktree, branch file list, gate, review bot and push policy.

`converge.mjs` runs the bundled plugin loop under Node. Each role travels over a private pipe to `converge.py` with its prompt, label, phase and schema. A fresh driver runs it on the selected provider. Its permission requests go to the parent card with unique request IDs. Pullman checks each reply against the role schema and asks once for a correction. A role that still fails goes to the loop as an agent without an answer, except a finder, whose failure ends the run. The board uses `WorkflowRun.snapshot` to draw the same steps and findings as Claude. The JS process owns the progress stamps so a shared Codex daemon cannot keep a dead run alive.

The board saves the original arguments and completed replies under the board’s `agents/converge` directory. On continuation, the worktree must still match, and the branch must not conflict with its base. Reverting work the user left out of scope changes the worktree, so it needs a fresh Converge. A run that stopped with `decision-unapplied` needs one too. The report tells the agent to say so. A run that stopped with questions or for more cycles resumes only after the user has replied to its report, and one approval adds at most five cycles. An answer to a question the run never raised is refused. Only the unchanged prefix of calls is reused. A blocked gate runs again. Stopping the workflow ends its workers. A board that restarts stops the run, and the next one resumes it by itself under the same checks. The step that was running starts again. A step that commits or posts to GitHub is not repeated unasked, whether it was cut off or had finished after a step that has to run again. The run then waits for **Carry on**. So does a run whose session the next board could not reconnect to, or one that finds the board paused. A board that died mid-run requires a fresh Converge after inspecting the worktree. A Codex role’s turn in the shared daemon survives a board crash, so the board records each open role there and stops it when it is back. A role it cannot stop gets a notice, also when the daemon cannot be reached. The same holds for a role whose turn did not end during a run, such as after a lost connection. If that role cannot be stopped, it stays recorded, the run ends, and a resume is refused until the role is stopped. Every fresh Converge from the PR card, on any agent, command or view, first stops the roles its earlier runs left recorded. It does so once a busy session was confirmed to end. It reaches each role through the Codex account it ran on. While one may still be running, the start is refused with the reason. Only pressing again after that refusal starts anyway, and the role stays recorded. A role on a private Codex server ends with the board and is not recorded. The conversation id of every Codex role is also kept for good, apart from that record, so a Codex session of the pull request still looking for its own conversation never takes a role’s. A start line from a turn that ended while the board was down starts nothing, and the board says so in a notice. A result the board could not send before it stopped is sent once it is back. No result is sent when the worktree changed after the run, and the board says so in a notice.

When the disk does not take the record of a finished run, the result still goes to the agent at once. The board keeps the record in memory and tries again every 5 seconds. If the board stops before the disk has space, the next one can show the finished run as interrupted or send its result again.

While the disk is full, a new Codex role is refused before its prompt is sent. Its conversation id could not be kept, and the board could not stop a role in the shared daemon after a crash. A refused finder ends the run, and any other refused role counts as failed. An Antigravity role ends with the board and needs no such record, so it goes on.

### Background workflows

Claude can run a workflow: a script that starts agents of its own, while the conversation is idle. The tool call `item` in `turn` started it, and `run` names the run. A resumed run keeps its `run` with a new `item` and `turn`, and `earlier` counts the seconds its earlier launches took. A `workflow` event is logged when one of the agents starts or ends, and never twice in a row with the same fields.

- `status` is `running`, `completed`, `failed` or `stopped`. A run ends with its process, so the page shows one still `running` at `exited` as stopped.
- `started` and `ended` are in seconds since the epoch, with `ended` null while the run goes on.
- `outcome` is the `stop` of the object the script returned, which follows `completed` in an event of its own, or `user` for a run `stop_workflow` ended, or `interrupted` for a board-hosted run whose board died, which cannot be resumed. It is null otherwise.
- `phases` lists the script's phases. `steps` holds those that began, each `{cycle, phase, models, agents, state, seconds, result, hold, why}`. `state` is `running`, `done`, `failed` or `stopped`, and `seconds` is null while it is unknown.

A workflow named `converge`, the plugin's own or a copy that labels its agents the same way, is read further. `cycle` numbers its rounds of review and fixing, out of `budget`. `result` says in a few words what a step came to, and `hold` is true on a verdict or gate that sends the branch back for a fix. `why` lists the reasons a gate gave for failing or not running, as Markdown: its failures, or its summary when it listed none. It is empty for every other step. `bot` is true when a bot on GitHub does the reviews. `findings` holds every problem raised, each `{id, title, file, line, severity, cycle, by, state, why, ruled, commit}`:

| `state` | Meaning |
| --- | --- |
| `checking` | A reviewer raised it and no judge has ruled on it yet. |
| `open` | It is to be fixed, or the run ended before it was. |
| `fixing` | The fixer works on it. |
| `fixed` | The fixer dealt with it, in `commit` when that is known. |
| `later` | It does not hold the branch, or the fixer skipped it. `ruled` says why. |
| `rejected` | The judge found it wrong. `ruled` says why. |
| `ask` | The fixer needs a person's decision. `ruled` holds the question. |
| `settled` | It was an `ask`, and the run went on with the answer. |

### Side questions

**Ask on the side** in the header of an open session (**⌘;**, or Ctrl+; elsewhere) asks the agent something without joining its conversation. A running turn goes on, and neither the question nor the answer enters the session's context. The agent answers from what the conversation holds and can read or run nothing.

- One question is open at a time per session. An agent that takes longer than 120 seconds gets an `error`.
- A follow-up carries the latest 20 answered questions of its `thread`.
- The events are in the session's log, so the questions survive a reload and a board restart. An `exited` ends a question still open. So does a board restart for Codex, with an `error`.
- **Send to session** sends the question and its answer as an ordinary message, since the session knows of neither.

## Commands from the page

Each command is one JSON object with `command` naming it. `dispatch` in `agent_driver.py` runs it on the session's driver, and a refused command raises `AgentError` with a message meant for the page.

| Command | Arguments | Effect |
| --- | --- | --- |
| `open` | `cwd`, `conversation`?, `model`?, `mode`?, `effort`? | Starts a conversation in `cwd`, or resumes `conversation`. A resumed one keeps its effort level when none is named, and an empty one asks for the agent's own. Answers the conversation id, in the board's form (`codex:<id>` for Codex). |
| `send` | `text`, `skill`? | Starts a turn on `text`. A named `skill` is called the way the agent calls skills (`$name` for Codex, `/name` for Claude), and so is text that already starts with one. |
| `steer` | `text` | Adds `text` to the running turn, or to the one a `send` is starting. |
| `unqueue` | `item` | Withdraws one message of the last `queued` event, so it never runs. Refused once the agent has taken it. Codex refuses it. |
| `interrupt` | | Stops the running turn. |
| `background` | | Moves the running turn's commands and subagents to the background, as Ctrl+B does in Claude's terminal. The turn goes on, and each call ends with a result saying it was moved. Codex refuses it. |
| `stop_workflow` | `item` | Stops the background workflow the tool call `item` started. What its agents had in hand is lost. Does nothing once the run has ended. Codex and Antigravity take it only for a board-hosted Converge run. |
| `stop_task` | `item` | Stops the background command, subagent or workflow the tool call `item` started. `item` can also be `task:<task_id>`, for a Claude task whose tool call is not known yet. Codex can stop background terminal commands. Its Stop all sends the selected tool call IDs in `items` in place of `item`, sharing one lookup and deadline. Codex remembers the most recent 1,024 task IDs for repeat stops. Unknown IDs are refused. Does nothing once the task has ended. |
| `approve` | `request`, `decision`, `answers`? | Answers an `approval.request` with `accept`, `accept_session`, `decline` or `cancel`. A question takes `answers` as `{question id: answer or list of answers}`. |
| `aside` | `text`, `thread` | Asks `text` on the side. Answers at once, and an `aside` event brings the answer. `thread` is a name of up to 64 letters, digits, `-` or `_` that the page picks, and questions with the same one are follow-ups. Refused while another side question is open or no agent runs. Antigravity refuses it. |
| `set_model` | `model` | Picks the model for the next turn, as the board names models (`codex`, `codex:<model>`, or a Claude model). |
| `set_effort` | `effort`? | Picks the effort level for the next turn, one of those the agent lists for the model. Without one, the agent's own level comes back. |
| `set_mode` | `mode` | Changes how the agent asks for permission, from the next turn on (see below). |
| `detach` | | Stops listening and leaves the conversation where it is. The next `open` of the session reattaches. A Codex session on its own private app-server has no daemon to keep the conversation, so its process ends, a running turn is lost and the state becomes `exited`. A Claude session goes on in its host. |
| `stop` | | Ends the conversation's process. The state becomes `exited`. |
| `history` | `after`? | Answers the logged events whose `seq` is above `after`. |

## Where the agents differ

**Up next** belongs to Pullman. **Later** (⌘Enter on macOS, Ctrl+Enter elsewhere by default) queues a separate turn in saved tasks for all three providers. In a pull request’s main session it works with Claude and Codex. Antigravity supports saved tasks only. After a completed turn the board waits five seconds before sending the next prompt. Hold pauses automatic sends. Failed, interrupted and replayed turns leave the queue alone. Converge sessions never send their messages into the main session through Later.

Internally a successful driver `send` returns the new `turn` ID for Codex and Antigravity, or the user `message` UUID that Claude replays when it takes the prompt. Up next saves that identity for the transcript label and Sent link. When no identity is available, including terminal sends, older hosts and older records, matching by time and prompt text can be ambiguous for repeated prompts.

**Enter** during a turn uses the provider’s own input mechanism. Claude holds the message until its next step, so you can withdraw it or move it to **After this turn** while it waits. Codex steers the current turn immediately and offers no recall. Antigravity accepts only Later while busy.

- **Steering.** Claude and Codex take `steer` while a turn runs or starts. A `send` or `steer` that does not fit the turn is refused with `WrongTurn`, and the board then tries the other one, so a message from the page is never lost to a turn that began or ended meanwhile. Up next never steers unless you press **Send now**. Antigravity takes no message during a turn. The page puts the words of a refused message back in the message box. Only Claude emits a native queue of messages you can withdraw with `unqueue`. It logs a `message` when it takes the text. If it takes several messages together at the end of a turn, it combines their text and uses the last message’s ID.
- **Usage.** Claude and Codex report how full the context is: `last` holds the tokens of the latest request to the model and `context_window` the model's window, so `last.total` over `context_window` is the share in use. Codex sends this after each step, with `tokens` counting the whole thread. Claude sends it once per request, and ends each turn with one more `usage` holding what the turn cost (`cost_usd`), the conversation's cost so far as Claude reports it (`total_cost_usd`, which counts from zero again after a resume where Claude does not restore the saved cost) and the turn's `tokens`, summed over its requests. Claude's window comes from the `modelUsage` of its `result`, and before the first result from the table `CONTEXT_WINDOWS` in `claude_driver.py`, since nothing else names it.
- **Limits.** Claude and Codex report the plan's limits as `limits`, with the windows named `five_hour` and `seven_day`, each `{used_percentage, resets_at}`. Codex adds the `plan`. Codex reports them as a conversation opens and whenever the daemon pushes them, keeping only the account's own meter, and names each window by its length, since which slot holds which window changed between versions. Claude reports them from its `rate_limit_event`, and a window an event leaves out keeps its last reading. Claude sends them only when they change.
- **Accounts.** A Claude or Codex account is on a subscription or pays by API usage. A session runs the same on both, but the second kind has no plan limits to report. Antigravity runs on the Google login of the machine and has no account that pays by API usage, so `pullman accounts add antigravity --api` is refused and the page does not offer it.
- **Modes.** Claude has permission modes: `{"permission_mode": "default" | "acceptEdits" | "plan" | "auto" | "dontAsk" | "bypassPermissions"}`. Codex has an approval policy and a sandbox: `{"approval_policy": "untrusted" | "on-request" | "never", "sandbox": "read-only" | "workspace-write" | "danger-full-access"}`. The board's prompts setting maps to these when it opens a conversation. Claude's `set_mode` needs a `permission_mode`, since a running Claude cannot drop its mode. Claude also refuses a switch to `bypassPermissions` unless that mode was allowed when it started. So every session that starts in another mode gets `--allow-dangerously-skip-permissions`, which permits that mode without turning it on. As root the flag is left out, since Claude refuses to start with it there, and so is the switch. A setting that disables the mode still wins.
- **Artifacts folder.** Each task and pull request session may write to its own folder under `artifacts/`, on new and resumed conversations. No other permission changes. Claude gets it as `--add-dir`. Codex gets it as a workspace root, which counts only in its workspace sandbox, so a read-only session still cannot write there. A Codex terminal session does not get access when the project's `.codex/config.toml` mentions `writable_roots`, even in a comment, or when the system's Codex config sets it and yours does not, because Pullman leaves that list as it is. The same happens when Pullman refuses to read one of these Codex configs, such as one over 1 MiB or one that is not a regular file. It also happens when the `command` under `[codex]` in the board's config mentions `writable_roots` or selects a Codex profile. A Codex config that sets `default_permissions` rules out access too, because Codex then uses its own permission profile instead of the workspace sandbox settings. Antigravity gets it as ACP's `additionalDirectories`, only when it advertises that field.
- **Effort.** Neither Claude nor Codex refuses a level it does not know, so the board checks a pick against what the agent lists for the model. Each driver also refuses to switch to a level none of its agent's models has. The Codex driver skips that check while the catalog cannot be read. Claude lists the levels in its `initialize` answer. It tells the level a model runs at by itself in `get_settings`, as `applied.effort`, once `set_model` switched to that model. Asked before any `set_model`, it tells the level of the model the user's settings pick, which a session that names no model runs. `actions/claude_levels.py` asks for both once a day, after an update and after a change of the `[claude]` `command` or of Claude's account or settings. Codex lists the levels and each model's default in its model catalog, and a level in its config replaces that default. A Codex thread keeps the last level it was sent, so clearing a pick looks up `model_reasoning_effort` in Codex's config, else the model's default level, and sends that.
- **Job models.** Settings can choose a model per job. Tasks and Converge take Claude, Codex and Antigravity. PR sessions and Merge take Claude and Codex. Chat, the coordinator, trunk repair, titles, filing and What’s left? take Claude only.
- **The `pullman` command.** Claude Code puts the plugin's own `pullman` on the `PATH` of its commands. The Codex skills run it by its path in the Pullman checkout when `pullman` is not on `PATH`. Antigravity has no skill that names that path, so its sessions need `pullman` on the board's `PATH`. A Converge the board hosts does not need it, since the board supplies the settings.
- **Background.** Claude can move a running command or subagent to the background, where it keeps running and Claude is told when it ends. Codex and Antigravity expose no equivalent operation. Leaving Agent view keeps the session running on every provider.
- **Workflows.** Claude runs native background workflows. For Codex and Antigravity, the board supplies Converge events and handles `stop_workflow` for that run. The Converge card in a pull request's side panel stops a run of any of the three through `stop_workflow`, on a second press. A Claude or Codex Converge in a terminal has no such command, so its card shows the run without Stop.
- **Background tasks.** Claude reports commands and subagents. The board polls Codex’s `thread/backgroundTerminals/list` for commands and emits `tasks` when the list changes. Stop looks up the selected tool call in that thread and uses `thread/backgroundTerminals/terminate` with its current process ID. Both requests require experimental API support. The server checks independently of browser requests, once on open and after each turn, then every three seconds while busy or tracking commands. On a transient failure it marks the last list `stale` and retries after 30 seconds. An unsupported list method clears restored tasks. A listing over 256 commands is rejected as a whole. Titles are limited to 512 characters. Codex subagent steps appear in the transcript only. Antigravity supplies no task list. A pause of the board stops the background work of Claude and Codex, and a Converge the board hosts as Stop does. For Codex it also asks for the commands the subagents left running, and ends all of a thread's commands with `thread/backgroundTerminals/clean`. A Codex version without these requests keeps them running during the pause.
- **Questions.** Claude and Codex can both display a question card. Codex must request user input through its tool. Questions it writes as ordinary text stay in the conversation. Antigravity supports one-time tool approvals.
- **What a running turn is on.** While a turn runs, the page ends the history with one word and its time: Running, Writing, Thinking or Trying again. The drivers log nothing between two steps, so Thinking also covers writing the next call, waiting for the API and compacting. Trying again comes from the retry notices of Claude and Codex, and `retry.over` ends it. Antigravity logs neither, so its retries read as Thinking. It also closes a message only at the next step or the end of the turn, so a silence after its words reads as Writing. Codex's list of background commands also names those it still waits on, so a listed command reads as Running until the agent's next step or message.
- **Side questions.** Claude and Codex take `aside`. Claude answers within its own process, usually in a few seconds. Codex answers from a temporary copy of the conversation, which takes a little longer and works only once the conversation has had a message. Both count toward the account's usage. Antigravity has no way to ask beside a conversation, so it refuses `aside` and the page shows no button. A session in Terminal view has no button either. Claude's own `/btw` does the same there.
- **Recovery.** Claude and Codex can rejoin a running conversation after a board restart. Antigravity reopens the saved conversation without replaying an interrupted prompt or pending approvals.
- **Move to repo.** A task card moved to another repo's board starts a new session there. For Claude and Codex, its prompt names the file with the earlier conversation. Antigravity keeps no conversation file Pullman can point to, so the new session is told only the branch and the saved files.

## The event log

Every event is appended to `agents/<session>.ndjson` in the board's state directory before the page sees it, one JSON object per line. When the disk takes no more, the driver holds up to 10,000 events or 16 MB of them and the session goes on. Past that it first drops the streamed pieces that a later event holds whole, then other pieces, then the oldest events. A `notice` in the log says how many were lost. The driver writes the held events in order with the next event, or on a retry every 5 seconds. The page and the cards show held events too, so an approval can be answered meanwhile. A Claude host sends the board the events it holds. Events still held when the driver's process ends are lost, unless the board has copies of a Claude host's, which it writes when the session starts again. A page that showed lost events must be reloaded, since the next ones reuse their numbers. Starting a session, or sending a message to one that exited, still fails with an error while the disk is full, for every provider. A Codex or Antigravity session the board rejoins as it restarts is not affected. The log is the history: `history` reads it, and a board that restarts opens the same file and keeps numbering after its last `seq`. A line cut short by a crash is skipped, and the next event starts on a line of its own.

Beside the log, `agents/<session>.json` records what a reattach needs: the agent, its conversation id, the directory, the model, the effort level, the mode, for Codex and Antigravity the artifacts folder and, for Codex, the subagents still running and, under `finished_subagents`, those that ended but may have left a command running. When the disk does not take a change of these settings, the driver keeps it in memory and tries again every 5 seconds. A Claude host also gives the board the settings it could not save, when the board attaches or sets one and with each event, so the board reads the new ones, also when Claude changed one by itself. A change still unsaved when the driver's process ends is lost, unless the board has a copy of a Claude host's. The session then resumes with its older settings. `CodexDriver.reattach(session)` and `ClaudeDriver.reattach(session)` read it and resume the conversation. `ClaudeDriver.rejoin(session)` only joins a host that still runs, and logs the session `exited` when none does.

While no board listened, the conversation may have gone on, for example in Codex's own terminal. On reattach, the driver logs the start of each turn the log does not hold, a new start of each turn the log left open before a `starting` or `exited`, every finished message and tool call of the turns the log never saw end, and the end of each such turn that has finished, all marked `backfill: true` and dated by the times Codex's history gives them. Any of these that also arrives live while the history is read is logged once, without the mark. The start of a turn heard live only after it began still carries the mark, and an older turn whose start was missed then gets none. A turn ended this way is not read again on the next reattach. A tool call still running in a turn that goes on gets a `tool.start` with the mark when the log holds none since its last `exited`. Deltas from that time are not recovered. Opening a conversation the log has never seen replays its recent turns the same way.

Codex saves a conversation only once it has had a turn, so one opened and left without a prompt cannot be resumed.

A Claude conversation is logged by its host, which runs on while no board listens, so nothing is missed while a host runs. A conversation that went on while no host ran, such as in Claude's own terminal before a move to the agent view, is read back from Claude's transcript when a host resumes it. The host logs the turns after the last one the log holds, at most the newest 100, before Claude starts: each prompt, the assistant's text, each finished tool call and the turn's end, all marked `backfill: true` and dated as the transcript records them. A `Write` is diffed against the file it replaced as the transcript records it. Tool calls that never finished are left out, and every such turn ends, `interrupted` where the person stopped it, else `completed`.

## On the board

`Drivers` in `pullman/drivers.py` holds the board's driver sessions. As the board starts, it joins every session in `agents/` whose log does not end in `exited`: a Claude session's running host by its socket, and a Codex thread through the shared daemon with `thread/resume`. A Claude session whose host is gone, or a Codex thread that cannot be resumed, gets `exited` logged and is not held. Where the attempt failed, the reason is logged before it as an error `notice` and kept in `lost-sessions.json` in the state directory, and the task card shows it until the session runs again. While a Claude host holds `agents/<session>.lock`, only the host writes the log, so the board never logs `exited` for it. Until a session has been tried, opening its view and sending it a message wait for that, so a page opened during a restart never attaches a terminal to it. The wait is at most 15 seconds. A message to a session that has still not been tried is refused. Running its next queued prompt, parking it, removing its pull request's card and moving it to the other view are refused without a wait, and so is a button that starts a session: a pull request's buttons, starting a task card and Chat. Converge, merge and the other built-in buttons of a pull request, and moving one of its sessions, are refused until all of its built-in sessions have been tried, since one of them may already work in the same worktree.

Three routes serve the page, behind the same guards as every other route: the board's token or cookie, and for a POST a JSON body and no foreign `Origin`.

- `GET /api/agent?session=<name>&after=<seq>` streams the session's events as server-sent events. It sends the logged events after `after`, then each new one as it is logged. Every event is one `data:` line with the event's JSON, and its `id:` is the event's `seq`, so a browser that reconnects sends `Last-Event-ID` and gets what it missed. The stream reads the log itself, so it holds events in order and never twice, including those of a session no driver runs. The events already logged as the stream opens are its history, which is trimmed (see [The trimmed history](#the-trimmed-history)). Later events are sent whole. Once the logged events are sent, an `event: ready` line marks the end of that history, even an empty one, so a page can draw the history once instead of as it arrives. A reconnect gets its own `ready`.
- `GET /api/agent/output?session=<name>&seq=<seq>` answers `{"ok": true, "output": ...}` with the whole output of the `tool.end` numbered `seq`, or 404 when the log holds none.
- `POST /api/agent` with `{"session", "command", ...}` runs `send`, `steer`, `unqueue`, `interrupt`, `background`, `stop_workflow`, `stop_task`, `approve`, `set_model`, `set_effort`, `set_mode` or `stop` on the session's driver and answers `{"ok": true, "result": ...}`. A refused command, another command, or a session with no agent running is answered 409 with the reason. A `send` to a session whose agent exited first resumes its saved conversation through a driver, as a launch would, so a message in the agent view brings it back. A `send` goes in as a `steer` while a turn runs, since the page can send before it has read the session's state. Its skill then leads the text as `/skill`. A `steer` goes in as a `send` when no turn runs, also while the session waits on a request between turns. When a turn starts or ends just before the command arrives, the other command is tried. Antigravity takes no message during a turn, so it refuses one. `move` with `view` set to `terminal` or `agent` moves the session to that view (see [Moving between views](#moving-between-views)) and answers with the view it shows in now. `restart` does the same for a session already in the agent view: its host ends and the conversation resumes in a new one.

### The trimmed history

The log of a long session grows past 100 MB, so its history leaves out what the page would not draw:

- A `tool.output` is left out when a later `tool.end` of the same `item` carries `output`, and a `message.delta` when the agent's whole `message` of the same `item` follows. The first event of each `item` always stays, and so does its first after a `state`, a `notice` or a `turn.end`, since that one can revive a lost call or take a notice into its turn. A call that still runs, or ended without `output`, keeps all its pieces.
- A command's `output` longer than 2,000 characters is cut to its start, and `cut` gives its full length in characters. The page fetches the whole of it from `/api/agent/output` once its step is open. The `output` of an `agent` call is never cut, since the page shows it as text.

So `seq` can skip numbers. Everything left out is replaced by an event with a higher `seq` that is always sent, so a stream resumed after any `seq` misses nothing. The conversation of a session no agent runs, from `/api/saved`, is trimmed the same way, but the output of a turn the log lacks stays whole. The Chat tab reads the same history and draws only its messages.

The page follows a session through `GET /api/agent` and sends each command through `POST /api/agent`. A stream the browser gave up on is opened again after the last event the page holds. The workflow poll names the sessions the page shows in the agent view, with their agent, model and mode, in `agent_sessions`, with `outdated` set when a Claude host runs older code than the board's package (see [Claude](#claude)), with `commands`, the page's commands a Claude host takes, and with `hosted` set when the board runs the session's Converge. So do `/api/sessions` and the answer to a launch, with `view` set to `agent` or `terminal`.

### Launching

With **Agent view** chosen in Settings, the pull request's buttons (open, rebase, converge, merge and the configured ones) and a task card's start run their session through a driver instead of a terminal. `plan_launch` in `pullman/actions/claude.py` decides the agent, the directory, the conversation to resume or start and the model, for both views alike, and `launch_driver` opens it:

- Claude runs as the terminal line runs it: the same environment (`PULLMAN_BOARD`, `PULLMAN_STATE_DIR` and the variables that keep its transcript saved, plus `PULLMAN_SESSION` with its name, since no zmx sets `ZMX_SESSION`), the same brief and `--name`, the model, and `--permission-mode` from the board's prompts setting.
- Codex runs through the shared daemon, which runs the conversation's commands in its own environment. So the board sets `PULLMAN_BOARD`, `PULLMAN_STATE_DIR` and `PULLMAN_SESSION` through the thread's config (`shell_environment_policy.set`), records them in `agents/<session>.json` for a reattach, and opens the thread with the model. Prompts off opens it with approval policy `never` and sandbox `danger-full-access`.
- A first prompt or a button's command is sent as the conversation's first message. A command for a session already working is added to its turn with `steer`. So is a first prompt when a resumed Claude opened a turn of its own first.

`launch_driver` returns as soon as the driver exists, because an agent takes seconds to start: Claude answers `initialize` only once its MCP servers have started. Until then the board logs the session `starting`, holds it as `Starting` and shows it in the agent view and the session lists. The first prompt and the button's command go out once the agent runs. A command from the page waits for the start and reaches the agent after them, and a message it sent joins the turn of the first prompt, even before the agent reports that turn. Antigravity refuses it, since it cannot add to a turn. A start that fails, including one whose launch could not be recorded or whose first prompt could not be sent, stops the agent and logs its reason as an error `notice` and `exited`. A board that restarts and finds a log ending in `starting` settles it the same way rather than rejoining it, since that launch was never recorded or prompted.

A running session stays in the view it runs in: a button that adds to it (open, rebase) goes to that view, whichever Settings now chooses. A button that replaces it (converge, merge, a configured one) ends it and starts the new session in the chosen view. Converge parks the driver sessions in its worktree as it parks terminal ones, and Park and Remove end them too. Stopping a Claude session waits until its host has exited, so a conversation is never held by two processes. The Chat tab and Quick chat post `list`, `send`, `stop` and `delete` actions to `/api/ask`. Listing and searching read local driver logs. Only a send without a session starts a new conversation. Sending to an existing question continues or resumes it. Board maintenance parks Chat processes after 15 idle minutes and keeps the history. Chat streams events through `/api/agent` and refuses its generic commands, including permission changes and moves to Terminal. The coordinator and the trunk-red lead always run in a terminal, because they run unattended and the board briefs and watches them there.

Opening a merged card shows the saved conversation without starting an agent. If the merge removed the worktree, sending a reply, switching the view or restoring the card recreates it at the original path under `.claude/worktrees/`. Pullman checks out GitHub’s merge commit with a detached HEAD and resumes the same conversation, whichever agent holds it. If it cannot verify the commit or the path, the reply stays unsent and can be sent again. Opening the main session without a reply is refused then too. It starts a new conversation only when the folder can never be used again, such as one another worktree took over. Restoring the removed card of an open or closed pull request checks out its head commit the same way, except for a fork, whose code may be unreviewed. That card gets a new session in the main checkout. An Antigravity Converge resumes in the pull request's current worktree instead when there is one. When an open pull request gets new commits, resuming its conversation first moves the recreated worktree to the newest one. A worktree that holds local work, is on a branch or has another session in it stays as it is. So does one whose own session is busy when an earlier conversation is brought back. An idle session is ended before its worktree moves. If the move is interrupted, the conversation is refused until the changes left in the worktree are discarded.

These checks cover folders under `.claude/worktrees/`. A conversation that ran in a folder elsewhere resumes there while the folder exists, whichever branch it holds.

Park leaves the worktree in place, and so does idle shutdown while the merged card stays. Remove ends the card’s sessions and removes a worktree Pullman recreated only if it is still detached at the commit Pullman last checked out there and clean, including untracked and ignored files. Pullman records the commit in `pullman-merged-<number>` in the worktree’s private Git directory so a replacement checkout at the same path is left alone. The same cleanup runs when idle shutdown ends the sessions of a closed or unlisted merged pull request, whose card disappears with them.

Only the terminal view needs zmx. Without it, sessions in the agent view open, take commands, park and move as they do with it. A terminal launch and a move into a terminal are refused with "zmx is not installed", and so are the coordinator and the trunk-red lead, with "no session backend is installed". The board says at startup that only the terminal view needs zmx, and `pullman doctor` lists `terminal_view` as `off` rather than broken.

### Moving between views

The **Agent** and **Terminal** controls show the current view and let you switch to the other one. They sit in a task's header and at the right of a pull request's tabs. `switch_view` in `pullman/actions/pr_sessions.py` ends the process the session runs in now and waits until it is gone: a Claude host until it releases its lock, a terminal until zmx no longer holds it. Only then does it resume the same conversation id in the other view, planned by `plan_launch` as any launch is. So a conversation never has two processes writing to it. A session that is starting, working, waiting on a person or still running something in the background is refused until a second press, as a replacing button is. So is `restart`. Antigravity reports no background work and no timers in the agent view, so there such a session is never asked about either. A move or `restart` of an agent view session also asks for a second press when the session set itself a timer. A terminal session gets no such warning. The board cannot tell whether that timer has fired, so it may ask without need. A replacing button does not ask about timers. The move answers once the old process is gone, while the new one is still `starting`. A session with no conversation yet, the coordinator and the trunk-red lead are refused. So is moving an Antigravity session or a board-hosted Codex Converge to a terminal.

A driver session's card shows it waiting on a person from its `state`, the way a terminal session's card reads it from the screen. `idle`, `waiting_approval`, `waiting_input` and `error` count as waiting, as a screen at rest or at a choice does, and `working` counts as printing. The board's attention watch times both kinds of session alike. While a driver runs a session, a terminal left under its name is ignored, and it ends when the session moves or ends.

## Codex

The driver speaks JSON-RPC to `codex app-server`. It joins the daemon of the account the conversation runs on (one per `CODEX_HOME`, so one per account folder) through `codex app-server proxy`. The proxy relays the daemon's control socket byte for byte, and the socket speaks WebSocket, so the driver sends WebSocket frames over the proxy's stdio. When the proxy cannot connect, as after a reboot, the driver runs `codex app-server daemon start` and tries once more. The daemon outlives the board and keeps the environment it starts in, so it is started without the board's `PULLMAN_*`, `CLAUDE*` and `ZMX_*` variables. A daemon that was never installed (no `packages/app-server-daemon/current` in `CODEX_HOME`) is left alone, since starting it would install one. Failing all that, the driver starts a private `codex app-server`, which speaks one JSON message per line over stdio, and logs a `notice` saying why. That server ends with the board, so a board restart cuts off its running turn.

Every conversation runs on an account added with `pullman accounts`, never on the login in `~/.codex`. The account's folder links `packages` from `~/.codex`, so an installed daemon serves every account, and each account starts its own from it with its own login and control socket. A running daemon keeps sending the API key it holds in memory, so a new key is stored through the daemon and its sessions use it at once. `agents/<session>.json` records the folder as `home` for a reattach. A record without one comes from before, when Codex ran on the terminal's login, and is not reattached: opening the session again resumes its conversation on the account in use.

Only one Codex process can hold a conversation at a time, and the daemon keeps one for 30 minutes after its last listener left. So the driver opens each thread with `thread_unload_delay_secs` set to 5. A board that stays down for longer therefore ends a command an idle conversation left running. Moving a session to a terminal or another account waits until `thread/loaded/list` no longer names it.

| Codex message | Contract |
| --- | --- |
| `initialize`, then `initialized` | sent on connecting |
| `thread/start`, `thread/resume` | `open` |
| `thread/turns/list` | the backfill on resume, newest first, after resuming with `excludeTurns` |
| `turn/start`, `turn/steer`, `turn/interrupt` | `send`, `steer`, `interrupt` |
| `config/read` for the MCP servers to switch off, `thread/fork`, then `turn/start` and `thread/unsubscribe` on the copy | `aside`. The copy is `ephemeral`, so Codex saves nothing of it |
| `model/list` | the models a picker offers, hidden ones left out |
| `thread/unsubscribe` | `stop` |
| `thread/status/changed` | `state`: `idle` and `notLoaded` are `idle`, `active` is `working` unless flagged `waitingOnApproval` or `waitingOnUserInput`, `systemError` is `error` |
| `thread/closed` | `state` `exited` |
| `turn/started`, `turn/completed` | `turn.start`, `turn.end`. `prompt` is set when the turn is the one Codex named in its reply to `turn/start`. |
| `item/agentMessage/delta` | `message.delta` |
| `item/completed` for `userMessage` and `agentMessage` | `message` |
| `item/started`, `item/completed` for tool items | `tool.start`, `tool.end` |
| `item/started` for a `subAgentActivity` of kind `started` | `tool.start` of kind `agent`, named after the subagent's `agentPath`, with `detached` true since the main agent works on beside it |
| a `subAgentActivity` of kind `completed` or `interrupted` | `tool.end` of that `agent` call, with the subagent's last message as `output` |
| a `collabAgentToolCall` | `tool.start` and `tool.end` of kind `agent`, named after its `tool`. A `spawnAgent` call is the `parent` of the subagents it starts, and a call that waited on subagents ends with what each said last as `output` |
| the tool items, output and approval requests on a subagent's own thread | the same events, with `parent` |
| `item/commandExecution/outputDelta`, `item/fileChange/outputDelta` | `tool.output` |
| `item/commandExecution/requestApproval`, `item/fileChange/requestApproval`, `item/permissions/requestApproval`, `item/tool/requestUserInput` | `approval.request`, answered by `approve` |
| `serverRequest/resolved` | `approval.resolved` with no decision, when another client answered first |
| `thread/tokenUsage/updated` | `usage` with `tokens`, `last` and `context_window` |
| `account/rateLimits/read` after `open`, `account/rateLimits/updated` | `usage` with `limits` |
| `skills/list` for the thread's directory after `open`, and again on `skills/changed` | `skills`, the enabled ones once each, described by their `interface.shortDescription`, `shortDescription` or `description` |
| `error`, `warning`, `configWarning`, `deprecationNotice` | `notice` |
| the main thread's next `item/started` of any type after an `error` with `willRetry` | `retry.over` |

Any other request Codex sends (`item/tool/call`, `mcpServer/elicitation/request` and the account requests) is refused with JSON-RPC error `-32601` and a `notice`, so Codex never waits on an answer that cannot come.

The copy that answers a side question gets a read-only sandbox, the approval policy `never`, and no shell, web search, image viewer, subagents, apps, plugins or MCP servers. The driver switches off each MCP server that `config/read` names, and a failed read ends the question. Codex still offers it a few tools of its own, such as `apply_patch`, which the sandbox keeps from writing. Whatever the copy asks for is refused. A copy made during a turn reads that turn as interrupted, so the question tells it that the session is still working. The copy's messages reach the driver on the same connection, and none of them is logged except the answer.

A Codex subagent runs in a thread of its own. Codex 0.174 names it in one of two ways, depending on the tool the model used: a `subAgentActivity` item, or a `spawnAgent` collab tool call with the thread in `receiverThreadIds`. The driver follows the threads both name, and a subagent waiting on a person makes the session wait too.

The daemon reports a subagent's thread only to the connection that spawned it. So a reattach reads each subagent its backfill finds, and each one `agents/<session>.json` records under `subagents`. The driver records a subagent there when it starts or is messaged again, and drops it once it is known to have ended, so a subagent still running from a turn the log saw end is followed too. A finished one ends its open `agent` call with its last message as `output`, read with `thread/turns/list` on its thread, and the steps it finished unheard are logged inside that call. A running one is resumed with `thread/resume` on its thread, which sends its events to the new connection. Its `agent` call, if still open, and the step it is on each get a `tool.start` again when the log holds an `exited` since their last one, and the steps it finished unheard are logged inside its call. One that finished, was messaged again and still runs is resumed too. Its open `agent` call ends without `output`, and the message stands for the call that ends with the new answer. The same goes for one that another subagent started and messaged again, whose new call has that subagent's call as its `parent`. A step the log holds open from before is looked for in the subagent's earlier turns too, and ends `failed` when no turn shows it finished or still running. A recorded subagent whose thread Codex no longer has is dropped, and its open `agent` call and steps end `failed`. So do the open steps of one that finished but cannot be read.

When a subagent ends, it moves from `subagents` to `finished_subagents`. It is dropped there once Codex lists no command for it when a restart, a move or a replace asks. A subagent that ended before the reattach is not followed until the agent messages it again. Then the driver resumes its thread. Once a subagent whose `agent` call has ended does something with a message, that message stands for an `agent` call of its own, which holds the new steps and ends with the new answer. A message that gave its subagent no work gets no call, also when a reattach finds it.

### Fixtures and the schema check

`tests/fixtures/codex-app-server/` holds exchanges recorded from a real app-server, with the content replaced by invented text and ids. Each line is `{"dir": "in" | "out", "msg": ...}`: `in` is what Codex sends, `out` what the client sends.

- `turn.ndjson`: a new thread, its plan limits read beside a second meter, and one turn, with a command approval, command output, usage and plan limits.
- `resume.ndjson`: resuming that thread and reading back a turn made elsewhere, a file change approval, a question, a permissions request, a request the board does not handle, an approval answered elsewhere, steering and an interrupt.
- `models.ndjson`: a model list over two pages, and a resume Codex refuses.
- `subagent.ndjson`: recorded from Codex 0.174 with multi-agent on, a turn that spawns a subagent to run a command, waits for it, then adds one file and changes another.
- `reattach-subagent.ndjson`: built from the messages of `resume.ndjson` and `subagent.ndjson`. A reattach during a turn with one subagent that finished unheard and one still running, then a subagent spawned through the collab tool and a wait that reads its answer.
- `reattach-ended-turn.ndjson`: built from the same two. A reattach after the turn that spawned a subagent ended with the subagent still running, so only the record in `agents/<session>.json` names it.
- `skills.ndjson`: recorded from Codex 0.174, the skills of a new thread's directory, then a repo skill added and the list read again after `skills/changed`. A disabled skill and a name listed twice are made up.
- `aside.ndjson`: built from `turn.ndjson`. Three side questions during a turn: one whose copy asks to run a command, a follow-up, and one that fails on the usage limit.

The other fixtures were made before the driver asked for skills, so the stand-in app-server refuses a `skills/list` its script does not expect, as a Codex without it would.

`tests/board-agent-driver-test.sh` checks every fixture message against the schema the installed Codex generates (`codex app-server generate-json-schema`), so a protocol change shows up as a failing test rather than a broken view. It then drives `CodexDriver` against `tests/fixtures/codex-app-server.py`, a stand-in app-server that replays a fixture, so the tests need neither Codex nor a network.

## Claude

A Claude conversation runs in a host process per session, `python3 -m pullman.agenthost`, so it outlives the board. The board puts its package root on the host's `PYTHONPATH`, and the host gives Claude the board's own `PYTHONPATH` back, so Claude's commands see the same environment as a terminal session. The host runs `claude -p --input-format stream-json --output-format stream-json --verbose --include-partial-messages --replay-user-messages --permission-prompt-tool stdio`, with `--session-id` for a new conversation or `--resume`, and `--model` and `--permission-mode` when set. `--bare` is never passed, since it drops the user's hooks and skills. A conversation Claude has no transcript of yet is started under its id, since Claude saves a conversation only once it has had a turn.

The host writes the event log itself and serves `agents/<session>.sock` in the state directory. `agents/<session>.lock` keeps a second host off the session, and the host's own errors go to `agents/<session>.host.log`. It prints `ready <conversation>` or `error: <reason>` once, and exits when Claude does. `ClaudeDriver` is the board's side: `open` joins the host that runs, or starts one, and every command goes over the socket. On the socket each message is one JSON object per line: `{"id", "command", ...}` from the board, `{"id", "result"}` or `{"id", "error"}` back, and `{"event": ...}` for each event once the board has sent `attach`. While the disk is full, `held` beside `event`, or alone after the answer to `attach`, lists the events the host holds and has not sent as held before. While the disk has not taken the session's settings, `unsaved` beside `event` holds them as in the answer to `attach`. The answer to `attach` includes `home`, the folder holding the package the host runs, `code`, the size and modification time of each file of the package the host loaded, `commands`, the page's commands it takes, and `unsaved`, null or the settings the disk has not taken with the stamp of the file they replace. The answer to `info` holds the same. The page shows Background only for a host whose `commands` holds `background`, and a host that sends no `commands` predates the list and counts as taking none of them. A host keeps the code it started with until its session restarts. So `ClaudeDriver.outdated` counts a host as outdated when its `home` is not the board's, as after `pullman restart --from`, or when a file in `code` differs on disk now. A host that sends neither predates the check and counts as outdated.

The board restarts an outdated host by itself (`code_restart.py`), one session at a time, on the same conversation, permission mode, model and effort level. It waits until the session has rested at its prompt for three minutes with nothing running in the background. A host too old to log its background work is judged by its transcripts and processes alone. It leaves alone a session that set itself a timer, since Claude can hold that timer only in its own process, and one that an account move, a usage limit or an API error still concerns. It also waits until the board itself runs the code on disk, so after a `git pull` the sessions follow once the board restarts. Each session is tried once per board run, and a session that does not start again stops the rest from being tried. The check rides the workflow poll, so it runs only while a page is open.

| Claude message | Contract |
| --- | --- |
| `control_request` `initialize` | sent on starting, answered with the models, the version and the slash commands, which become the first `skills`. Each is described by its `menuDescription`, else by its `description` without the `descriptionEnding` that names where it comes from. |
| a `user` line | `send`, and `steer` while a turn runs, which gives the line a `uuid` |
| `control_request` `interrupt`, `cancel_async_message`, `background_tasks`, `stop_task`, `set_model`, `apply_flag_settings` with an `effortLevel`, `set_permission_mode` | `interrupt`, `unqueue`, `background`, `stop_workflow` and `stop_task`, `set_model`, `set_effort`, `set_mode` |
| `control_request` `side_question` with the `question` and the `history` of its thread | `aside`. Claude answers with a `response`, and `synthetic` marks words of its own in place of an answer, which become an `error`. The request is not part of Claude's documented interface, so a version without it refuses and the page shows why. |
| `command_lifecycle` | `queued`, when a message sent with a `uuid` joins Claude's queue or leaves it. Those `started` between two turns are the `prompt` of the next `turn.start`. |
| closing stdin | `stop` |
| `system/init` | `turn.start`, since Claude sends it as each turn begins. Its `uuid` is the turn's id. The first is checked for `capabilities`. Its `skills` and `slash_commands` give each entry of `skills` its `kind`. |
| `system/commands_changed` | `skills`, from its `commands` |
| a replayed `user` message (`isReplay`) | `message` with role `user`. Claude first replays the parts of a joined prompt on their own, before its turn starts, and those are skipped. |
| `system/status` with a `permissionMode` | no event. The mode is saved as the session's, since Claude also changes it by itself, such as when a plan is approved, and a restart starts Claude in the saved mode. |
| `system/task_notification` | `message` with role `user` and `origin` `task`, from its `summary`. Claude sends it only when a task ends, so a live turn started by an event of a running Monitor carries no user message. It comes before the turn Claude starts for the task, and Claude replays no prompt for that turn, so the message is logged in that turn once its first other message arrives. A notice from before a turn whose prompt is replayed started no turn of its own and is dropped. One that arrives between `system/init` and the replayed prompt is logged after the prompt. A notice for a tool call still waiting for its result, such as a foreground subagent, is skipped, since the result reports its end. In a transcript a task that ended or reported is a `<task-notification>` user entry, whose `summary` and any `event` become the text. |
| the `tool_use_result` of a `Workflow` call, with `taskType` `local_workflow` | the first `workflow` of its run |
| `system/task_progress` for that call | `workflow` when it carries `workflow_progress`, and `workflow.now` when it counts an agent's tool calls. The agents' answers come from the run's `journal.jsonl`, and the tool call from the end of the agent's transcript, since the stream holds neither. |
| `system/task_notification` for that call | the run's end. Its `outcome` comes from the run's file, which Claude writes a moment later. |
| `system/background_tasks_changed` | `tasks`, from its `tasks` without the workflows, when they differ from the last logged |
| `system/task_started` | which tool call (`tool_use_id`) started the task (`task_id`), so `tasks` can name it and `stop_task` find it |
| `system/task_notification` with `owned_by_subagent` | nothing, since the task belongs to an agent and not to the conversation |
| `stream_event` text deltas | `message.delta`, with the item `<message id>:<block index>` |
| `assistant` text blocks | `message` with role `assistant` |
| `assistant` `tool_use` blocks, `user` `tool_result` blocks | `tool.start`, `tool.end` (`declined` when the person refused it) |
| the same with `parent_tool_use_id`, from a subagent | the same events, with that id as `parent`. The subagent's text stays out. |
| the `tool_use_result` of an `Agent` or `Task` call | that call's `output`, from its `content` |
| `control_request` `can_use_tool` | `approval.request`, answered by `approve` with a `control_response` |
| `control_cancel_request` | `approval.resolved` with no decision |
| `assistant` messages, once per message | `usage` with `last` and `context_window` |
| `rate_limit_event` | `usage` with `limits` |
| `result` | `usage` with the turn's cost, then `turn.end` |
| `system/compact_boundary`, `system/api_retry` | `notice` |
| the next `stream_event` `message_start` after a `system/api_retry` | `retry.over` |

The state comes from the stream: a turn running is `working`, an open question is `waiting_input`, any other open request is `waiting_approval`, and the end of a turn is `idle`. `AskUserQuestion` reaches the board as an approval of kind `question` rather than as a tool call. Its answer goes back as the tool's input with `answers`, keyed by the question's text. `accept_session` allows the tool with the rules Claude suggests, kept to the session, and `cancel` refuses it and stops the turn. Any other request Claude sends is refused with an error and a `notice`.

Claude Code asks about a shell command it could not parse even when every call is allowed, because it cannot rule out a dangerous removal. The driver declines the first such request in a turn itself, with a `notice` and no `approval.request`, and tells Claude to send the command again in plain syntax or to ask before deleting anything. A second one in the same turn goes to the person as usual. The driver tells the request apart only by the start of Claude's `decision_reason`, since Claude sends no code for it.

The control protocol is not documented as public. The first `system/init` lists Claude's `capabilities`, and a `notice` names any the driver relies on that this Claude lacks.

### Fixtures

`tests/fixtures/claude-stream/` holds exchanges recorded from Claude Code 2.1.339 with the haiku model in an empty directory, with ids, paths and the account replaced and the lists trimmed. Each line is `{"dir": "in" | "out", "msg": ...}`: `in` is what Claude sends, `out` what the host sends.

- `turn.ndjson`: a new conversation with two turns, a command approved and a command declined, and a rate limit event per turn. The second, nearing the five-hour limit, is made up, since the account recorded on has no five-hour window.
- `ask.ndjson`: a question answered.
- `interrupt.ndjson`: `set_model`, `apply_flag_settings`, `set_permission_mode`, a message queued while a turn runs, an interrupt, and the queued message running next. The `apply_flag_settings` exchange and the effort levels are added from Claude Code 2.1.353.
- `unparsed.ndjson`: two commands Claude Code could not parse in one turn, the first declined by the driver and the second by the person. It is built from `background.ndjson`, since a real one cannot be produced on demand.
- `queue.ndjson`: four messages queued while a turn runs, one of them withdrawn with `cancel_async_message`, and the other three taken as one prompt when the turn ends, recorded from Claude Code 2.1.351.
- `resume.ndjson`: resuming the conversation from `turn.ndjson` for one more turn.
- `wake.ndjson`: a command run in the background, and the turn Claude starts by itself when it ends, recorded from Claude Code 2.1.346.
- `background.ndjson`: a command approved and then moved to the background while it runs, recorded from Claude Code 2.1.346.
- `subagent.ndjson`: a subagent that reads a file, edits it and writes another, each edit approved, then a command in the conversation itself.
- `skills.ndjson`: two turns, with a project skill added between them, which Claude reports in `system/commands_changed` during the second. The commands are replaced by a few of each kind.
- `lost.ndjson`: a resume after Claude ended while a background agent worked, which opens and ends an empty turn, then one more turn. The notice and the empty turn's result are recorded from Claude Code 2.1.346.
- `limit.ndjson`: a turn cut off by the weekly limit, its error ending the turn. It is made up after the limit entry of a terminal session's transcript, since a limit cannot be hit on demand.
- `workflow.ndjson`: a workflow of two phases that runs to its end in the background, then is resumed and replays every agent, recorded from Claude Code 2.1.346.
- `workflow-stop.ndjson`: the same kind of workflow stopped with `stop_task` while its second agent works, recorded from Claude Code 2.1.346.

`tests/fixtures/claude-stream.py` is a stand-in `claude` that replays one of them. It can also refuse a resume, die once its script ends, leave out a capability or send a request the host does not handle.

### Profiling local token use

Run `pullman tokens` in a project for a five-hour lookback across accounts. Use
`--since` and `--until` with ISO timestamps for a specific window, inclusive
at the start and exclusive at the end. Naive times use the local timezone.
A session name or conversation ID selects matching records. `--pr NUMBER`
includes direct card sessions and their retained predecessors. It also includes
candidate task conversations indexed by PR number in `workflow/opened-prs.json`,
flagged as `candidate_task` in JSON. This local scan cannot verify GitHub creation
times or infer branch-only links. A task can span several PRs. Totals include
its whole interval, so do not add overlapping reports together. Unlinked work
has no reliable PR attribution. Stage totals stay separate by provider. `--json` includes
worker and stage labels, first, peak and last input size, and the five largest
Claude text results per worker by character count. It excludes prompt and result
bodies. The last response time does not establish that a session is still running.

This is an on-demand scan of local transcripts referenced by the board, including
retained previous conversations. Deleted or detached sessions can be missing.
An account switch within a session does not split the row. Claude message IDs
deduplicate streamed blocks. Codex uses the last request at each change of
cumulative counters, including identifiable workers. A bare UUID matches a retained
Codex thread as well as a Claude conversation. The board records the parent,
session and stage of new Codex Converge roles in `workflow/codex-role-index.jsonl`.
Older roles without that information appear as unassigned in board totals and
cannot be included in a card or session subtotal. Codex has no separate cache
write counter. Antigravity exposes no
token counts. A zero in an unavailable category carries no information.

Raw volume includes cache reads. For a locally calibrated approximation only,
`--weights NEW READ OUT` applies the supplied allowance points per million fresh
input plus cache writes, cache reads, and output tokens respectively to Claude
rows. The tool has no built-in rate and cannot determine provider billing.
