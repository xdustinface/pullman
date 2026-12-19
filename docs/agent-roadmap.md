# More coding agents in Pullman

The first milestone is a task card that runs Gemini 4 Neon. You can see the model before sending work, read the reply as it arrives, decide whether to allow a tool, stop a turn and return to the same conversation. The other agents below are proposals. This roadmap tracks work across PRs, not installed features.

## Order of work

| Order | Agent | Why this one | What to verify before offering it |
| --- | --- | --- | --- |
| 1 | [Google Antigravity](https://antigravity.google/docs/ide/extensions/acp/) | [Gemini 4 Neon](https://blog.google/innovation-and-ai/models-and-research/gemini-models/introducing-gemini-4-neon/) is the first requested model. Google [moved development from Gemini CLI](https://developers.googleblog.com/an-important-update-transitioning-gemini-cli-to-antigravity-cli/). | Run `agy acp`. Check the selected account, the session's model options and the confirmed model before sending a prompt. Test a signed-out account and one without Neon. |
| 2 | [Meta Muse Code](https://dev.meta.ai/docs/muse-code) | The second requested agent will test how much of the Google integration is reusable. | Try `muse acp` against the same tests. Meta [marks ACP experimental](https://dev.meta.ai/docs/muse-code/changelog). Compare the versioned `muse serve` protocol only if permissions or resume fail. Record any required CLI version. |
| 3 | [GitHub Copilot CLI](https://docs.github.com/en/copilot/reference/copilot-cli-reference/acp-server) | Widest reported use among the remaining candidates. | Test `copilot --acp --stdio`, organization policy, model restrictions and tool settings fixed at process start. Keep the repo's `gh` login separate. |
| 4 | [OpenCode](https://opencode.ai/docs/cli/acp/) | One agent can use [several model providers](https://opencode.ai/docs/providers). | Test `opencode acp` with two configured providers. Keep provider and model together through selection and resume. Don't import keys or run a new server on a port. |
| 5 | [Cursor / Grok Build](https://docs.grok.com/build/whats-new) | Popular editor, with a CLI in transition. | Verify [`grok agent stdio`](https://docs.grok.com/build/cli/headless-scripting) on macOS and Linux. Establish how old Cursor sessions reopen before offering any compatibility alias. |

In the [2026 Stack Overflow Developer Survey](https://survey.stackoverflow.co/2026/ai/data/ai-code-agent), 12,255 people answered the past-year coding assistant question. Copilot reached 58.7%, Cursor 25.5%, Antigravity 16.0% and OpenCode 13.6%. Respondents could use several products across different interfaces. The survey gives no separate figure for Muse Code or for CLI use. The order above weighs direct requests and integration readiness alongside adoption.

## Google milestones

1. **Establish the account boundary.** Check [Google's authentication behavior](https://antigravity.google/docs/install/?tab=cli) on both platforms. The CLI can reuse the system keychain. A separate settings directory alone proves nothing about credentials. Start from a clean profile, verify that a signed-out session stays signed out and ensure an unrelated login is never used silently. Keep login data out of board state, logs and the browser.
2. **Drive one conversation.** Use the [Agent Client Protocol](https://agentclientprotocol.com/get-started/introduction) over the child's standard input and output. Negotiate capabilities, open in the card's checkout, verify Neon, then send the first prompt exactly once. Translate messages, tools, permission requests, cancellation and completion into the [existing driver events](agent-driver.md). Only offer decisions with the same scope as the agent's options. Cancel unknown requests.
3. **Connect the task card.** Route explicit Google selections to Agent view. Keep old Claude and Codex model values and conversation IDs readable. Preserve the selected agent on resume, even after the default changes. Hide unsupported controls. An unavailable model, missing CLI or expired login must explain how to recover before any prompt leaves the board.
4. **Prove recovery.** Restart the board between turns, then while a tool awaits approval. Reopen the saved session in the same checkout without duplicating history, replaying a prompt or granting a stale request. Surface a missing conversation. Starting over needs an explicit choice.
5. **Expand only after that path works.** Evaluate terminal sessions, managed account switching, usage limits, PR sessions and unattended workflows independently. Each needs evidence that the CLI supports the required behavior. Keep existing defaults and fixed-agent jobs unchanged.

## How to add each later agent

Start a separate branch and PR per agent after Google. Reuse the wire protocol and event translation where behavior agrees. Keep executable arguments, sign-in, model identifiers and session recovery specific to each agent. Leave Claude and Codex on their native drivers. The board's `[[providers]]` panels collect data and play no part in agent launches.

For each PR, record the CLI version, supported platforms, login method, limitations and how to opt out. Exercise a fake process in the isolated shell tests and the picker and controls in the page harness. Include malformed replies, process exit during startup, model refusal, tool denial, cancellation and a resumed second turn. Confirm with a live account in a disposable checkout before claiming live support. Disabling an agent should stop new launches while keeping its recorded history readable.
