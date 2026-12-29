# FAQ

## Does Pullman send anything anywhere?

No. It has no telemetry and no account of its own. Pullman talks to GitHub through your own `gh`, the page loads avatars and pictures from GitHub, and the downloaded desktop app asks GitHub whether there is a newer version. The commands your config names, and the agents in your sessions, do whatever they do.

## Do I need Claude Code to use it?

No. Without zmx and Claude Code, the board still shows the merge queue, worktrees, build lanes and every other panel you configure. Only the session buttons refuse. zmx is needed only for the terminal view, the coordinator and the trunk lead: the agent view runs sessions without it. Codex and Google Antigravity run sessions too, though Chat, the coordinator and the trunk lead always run Claude. The README lists [what works with which agent](../README.md#agents).

## Does it work without GitHub?

Yes. Leave out `[github]` and the board shows what is left: worktrees, build lanes, processes, app runs and your own panels. The other panels take the merge queue's width.

## Does it run on Windows?

Not today. Pullman runs on macOS and Linux. It relies on Unix file locks and pseudo-terminals, and the terminal view needs zmx, which has no Windows equivalent yet.

## Why is a pull request in progress when its checks are green?

A pull request sits in Review when its verdict passes and no reviewer has asked for changes. So changes requested keep it in progress even with green checks. With `required_checks`, only the named checks count. With `verdict = "artifacts"`, the local gate records decide, and GitHub's checks are shown but not counted. A pull request that has not moved in `stale_days` goes behind the Stale switch instead.

Review is not the same as ready to merge. A draft, a stacked pull request, a conflict or a review GitHub still requires holds it back from that.

## Why does the merge queue say its reading is minutes old?

`gh pr list` takes seconds, so the board refreshes it in the background every `[github] cache_seconds` and serves the last reading with its age. When a refresh fails, the merge queue keeps the last good reading and shows why it is stale. Every `[github] probe_seconds` it also asks GitHub whether anything changed, which costs no rate limit when nothing did, so a new pull request, a push or a finished check shows within seconds. The Refresh button asks for a new reading now.

## What happens to my sessions when I stop the board?

Claude and Codex keep running, in the terminal and in the agent view. The next board for the same `name` finds them again and shows the same conversation. Google Antigravity stops with the board. Its conversation is saved, and opening the card continues it. A Converge on Codex or Antigravity stops with the board too, and the next board carries on from the step it was in. If that step commits or posts to GitHub, the run cannot be resumed, so check the worktree and GitHub and start a fresh Converge from the PR card. After a crash, check the worktree and start it again.

## Can I run two boards?

Yes, one per repo. Give each a different `name` (the default is the directory name, so two different repos already differ) and each gets its own port from its name. Their sessions, state, cookies and temp files are all keyed by the name, so they never touch each other's. Two boards for the same name are refused.

## Can I open the board from my phone or another computer?

Not directly. The server listens on loopback only, by design, because the board can run commands as you. If you need it elsewhere, reach it through a tunnel you already trust, such as SSH port forwarding, and keep the token secret.

The [phone remote proposal](mobile-remote-control.md) describes a possible way to see waiting cards and answer agent questions from a phone. It is still a plan.

## Where are my saved prompts?

In the state directory, `~/.local/state/pullman/<name>/todos.json`. A removed prompt goes to `todos-removed.json` first, so you can undo the removal.

## Why is an old card's conversation gone?

Claude Code deletes conversations that were not used for 30 days. Pullman keeps only their ids, so it cannot bring one back, and it asks before starting the card again from its prompt. To keep conversations, set `"cleanupPeriodDays": 3650` in `~/.claude/settings.json`. The board's header and `pullman doctor` say so while the setting is missing.

## How do I start over?

First end the sessions that still run: **Park** is in a task card's menu and in a pull request's side panel, and deleting a recent question in **Chat** ends its session. Then stop the board and delete its state directory, `~/.local/state/pullman/<name>`. That drops saved prompts, gate results and conversation ids. Terminals you left running stay in `zmx list`, named `<name>-...`.

## What do the buttons in the pull request view type?

Whatever `[actions]` says. The `pullman` preset types the skills of [Pullman's Claude Code plugin](getting-started.md#pull-request-skills), and you can name your own commands instead. A button with no command is not drawn. See [Configuration](configuration.md#actions).

## The page is blank or says it has no cookie

The board restarted, so it has a new token and the old cookie no longer matches. Open the URL it printed last, or set `PULLMAN_TOKEN` to keep one URL across restarts.

## How do I see the page without a running board?

Open `pullman/web/index.html` straight from disk. It shows a fictional repository, including simulated failures you can explore. Add `?scenario=calm` to the address for a quieter one.
