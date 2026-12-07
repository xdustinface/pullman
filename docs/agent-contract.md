# The agent contract

A second way to show a session (issue #61): the board drives the agent through its programmatic interface and draws the conversation itself, instead of showing the agent's terminal. This document is the contract between the board and the page for that view. One contract covers both agents, so the page never needs to know which one it talks to, except where the agents really differ (see the end).

The code is `pullman/agent_driver.py` (the `AgentDriver` protocol, the names below, the event log) and `pullman/codex_driver.py` (the Codex driver). Nothing is wired into the page or the settings yet.

## Events to the page

Every event is one JSON object with the same envelope:

```json
{"seq": 12, "at": 1796650004.512, "session": "rocket-pr-7", "type": "message", "...": "..."}
```

- `seq` numbers the session's events from 1, without gaps, and keeps counting across board restarts. The page asks for history after the last `seq` it holds.
- `at` is the time the board logged the event, in seconds since the epoch.
- `session` is the board's session name.
- `turn` and `item` name the agent's own turn and item ids wherever an event belongs to one. They group deltas with the event that completes them.

| Event | Fields | Meaning |
| --- | --- | --- |
| `state` | `state` | The conversation's state changed. Sent only on a change. |
| `turn.start` | `turn` | The agent started working on a prompt. |
| `turn.end` | `turn`, `status`, `error`?, `backfill`? | The turn ended: `completed`, `interrupted` or `failed`. |
| `message.delta` | `turn`, `item`, `text` | A piece of a message still being written. |
| `message` | `turn`, `item`, `role`, `text`, `phase`?, `backfill`? | A whole message. `role` is `user` or `assistant`. Codex marks assistant messages `commentary` or `final_answer` in `phase`. |
| `tool.start` | `turn`, `item`, `kind`, `title`, details | The agent started a tool call. |
| `tool.output` | `turn`, `item`, `text` | Output the tool printed so far. |
| `tool.end` | `turn`, `item`, `kind`, `title`, `status`, details, `backfill`? | The tool call ended: `completed`, `failed` or `declined`. |
| `approval.request` | `request`, `kind`, `turn`, `item`, `title`, `choices`, `reason`?, details | The agent waits for a person. Answer with `approve`. A `request` key is never reused within a session. |
| `approval.resolved` | `request`, `decision` | The request was answered or can no longer be. `decision` is null when it was answered somewhere else, such as the agent's terminal, or when the connection to the agent closed first. |
| `usage` | `tokens`, `last`, `context_window` or `limits` | Token use after a step, or the account's plan limits. |
| `notice` | `level`, `text` | Something to show that is not part of the conversation. `level` is `info`, `warning` or `error`. |

The states are:

- `working`: a turn runs.
- `waiting_approval`: the agent waits for an `approval.request` of kind `command`, `file_change` or `permissions`.
- `waiting_input`: the agent waits for an answer to a question (`approval.request` of kind `question`).
- `idle`: nothing runs and the agent takes a prompt.
- `exited`: the conversation's process is gone. Opening it again resumes it.
- `error`: the agent reported that it cannot go on.

Tool kinds are `command` (details `cwd`, and on `tool.end` also `exit_code` and `output`), `file_change` (details `changes`, each `{path, change}`), `mcp`, `tool`, `web_search`, `agent` and `image`.

Approval kinds are `command` (details `cwd`), `file_change` (detail `grant_root`), `permissions` (detail `permissions`, as the agent asked for them) and `question` (detail `questions`, each `{id, header, question, options, other, secret}`). `choices` lists the decisions the agent offers, from `accept`, `accept_session`, `decline` and `cancel`.

## Commands from the page

Each command is one JSON object with `command` naming it. `dispatch` in `agent_driver.py` runs it on the session's driver, and a refused command raises `AgentError` with a message meant for the page.

| Command | Arguments | Effect |
| --- | --- | --- |
| `open` | `cwd`, `conversation`?, `model`?, `mode`? | Starts a conversation in `cwd`, or resumes `conversation`. Answers the conversation id, in the board's form (`codex:<id>` for Codex). |
| `send` | `text`, `skill`? | Starts a turn on `text`. A named `skill` is called the way the agent calls skills (`$name` for Codex, `/name` for Claude), and so is text that already starts with one. |
| `steer` | `text` | Adds `text` to the running turn. |
| `interrupt` | | Stops the running turn. |
| `approve` | `request`, `decision`, `answers`? | Answers an `approval.request` with `accept`, `accept_session`, `decline` or `cancel`. A question takes `answers` as `{question id: answer or list of answers}`. |
| `set_model` | `model` | Picks the model for the next turn, as the board names models (`codex`, `codex:<model>`, or a Claude model). |
| `set_mode` | `mode` | Changes how the agent asks for permission, from the next turn on (see below). |
| `detach` | | Stops listening and leaves the conversation where it is. The next `open` of the session reattaches. A Codex session on its own private app-server has no daemon to keep the conversation, so its process ends, a running turn is lost and the state becomes `exited`. |
| `stop` | | Ends the conversation's process. The state becomes `exited`. |
| `history` | `after`? | Answers the logged events whose `seq` is above `after`. |

## Where the agents differ

The contract keeps these differences instead of hiding them:

- **Usage.** Claude reports a cost per turn (`usage` with `cost_usd`, step 3). Codex reports token counts (`tokens`, `last`, `context_window`) and the plan's limits (`limits`, with `plan` and `primary` and `secondary` windows of `used_percent`, `window_minutes` and `resets_at`).
- **Modes.** Claude has permission modes (`mode` as `{"permission_mode": ...}`, step 3). Codex has an approval policy and a sandbox: `{"approval_policy": "untrusted" | "on-request" | "never", "sandbox": "read-only" | "workspace-write" | "danger-full-access"}`. The board's prompts setting maps to these when it opens a conversation.
- **Steering.** Codex adds `steer` text to the running turn. Claude queues it as the next message.

## The event log

Every event is appended to `agents/<session>.ndjson` in the board's state directory before the page sees it, one JSON object per line. The log is the history: `history` reads it, and a board that restarts opens the same file and keeps numbering after its last `seq`. A line cut short by a crash is skipped, and the next event starts on a line of its own.

Beside the log, `agents/<session>.json` records what a reattach needs: the agent, its conversation id, the directory, the model and the mode. `CodexDriver.reattach(session)` reads it and resumes the conversation.

While no board listened, the conversation may have gone on, for example in Codex's own terminal. On reattach, the driver logs every finished message and tool call of the turns the log never saw end, and the end of each such turn that has finished, all marked `backfill: true`. Any of these that also arrives live while the history is read is logged once, without the mark. A turn ended this way is not read again on the next reattach. Deltas from that time are not recovered. Opening a conversation the log has never seen replays its recent turns the same way.

Codex saves a conversation only once it has had a turn, so one opened and left without a prompt cannot be resumed.

## Codex

The driver speaks JSON-RPC to `codex app-server`. It joins the shared daemon (one per `CODEX_HOME`, the same one Codex's terminal uses) through `codex app-server proxy`. The proxy relays the daemon's control socket byte for byte, and the socket speaks WebSocket, so the driver sends WebSocket frames over the proxy's stdio. When the proxy cannot connect, the driver starts a private `codex app-server`, which speaks one JSON message per line over stdio, and logs a `notice` saying why.

| Codex message | Contract |
| --- | --- |
| `initialize`, then `initialized` | sent on connecting |
| `thread/start`, `thread/resume` | `open` |
| `thread/turns/list` | the backfill on resume, newest first, after resuming with `excludeTurns` |
| `turn/start`, `turn/steer`, `turn/interrupt` | `send`, `steer`, `interrupt` |
| `model/list` | the models a picker offers, hidden ones left out |
| `thread/unsubscribe` | `stop` |
| `thread/status/changed` | `state`: `idle` and `notLoaded` are `idle`, `active` is `working` unless flagged `waitingOnApproval` or `waitingOnUserInput`, `systemError` is `error` |
| `thread/closed` | `state` `exited` |
| `turn/started`, `turn/completed` | `turn.start`, `turn.end` |
| `item/agentMessage/delta` | `message.delta` |
| `item/completed` for `userMessage` and `agentMessage` | `message` |
| `item/started`, `item/completed` for tool items | `tool.start`, `tool.end` |
| `item/commandExecution/outputDelta`, `item/fileChange/outputDelta` | `tool.output` |
| `item/commandExecution/requestApproval`, `item/fileChange/requestApproval`, `item/permissions/requestApproval`, `item/tool/requestUserInput` | `approval.request`, answered by `approve` |
| `serverRequest/resolved` | `approval.resolved` with no decision, when another client answered first |
| `thread/tokenUsage/updated`, `account/rateLimits/updated` | `usage` |
| `error`, `warning`, `configWarning`, `deprecationNotice` | `notice` |

Any other request Codex sends (`item/tool/call`, `mcpServer/elicitation/request` and the account requests) is refused with JSON-RPC error `-32601` and a `notice`, so Codex never waits on an answer that cannot come.

### Fixtures and the schema check

`tests/fixtures/codex-app-server/` holds exchanges recorded from a real app-server, with the content replaced by invented text and ids. Each line is `{"dir": "in" | "out", "msg": ...}`: `in` is what Codex sends, `out` what the client sends.

- `turn.ndjson`: a new thread and one turn, with a command approval, command output, usage and plan limits.
- `resume.ndjson`: resuming that thread and reading back a turn made elsewhere, a file change approval, a question, a permissions request, a request the board does not handle, an approval answered elsewhere, steering and an interrupt.
- `models.ndjson`: a model list over two pages, and a resume Codex refuses.

`tests/board-agent-driver-test.sh` checks every fixture message against the schema the installed Codex generates (`codex app-server generate-json-schema`), so a protocol change shows up as a failing test rather than a broken view. It then drives `CodexDriver` against `tests/fixtures/codex-app-server.py`, a stand-in app-server that replays a fixture, so the tests need neither Codex nor a network.
