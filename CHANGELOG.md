# Changelog

All notable changes to Pullman are recorded in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html). Until 1.0.0 a minor release may change config keys or behaviour, and its entry says how to migrate.

## [Unreleased]

The first release will be 0.1.0. It contains everything below.

### Added

- The agent view's work between your message and Claude's answer reads more easily. Claude's notes and its answer sit on soft cards at the same left edge as your message, and the steps under each note are smaller and fainter, with no time beside them. A finished stretch keeps its notes in sight: with more than five it shows the first two and last two, and a row such as "Show 7 more notes · 23 steps" opens the rest.
- The agent view asks its questions in the conversation, where the agent asked them, as the terminal does: a tab per question and a Review tab, each option with its description, your own words as the last option, and number and arrow keys. The message box hides until you answer or stop the turn, and the top bar points to the questions.
- A pasted screenshot or copied file reaches the message box about a second sooner: the board reads the clipboard in one quick call instead of up to four slow ones. Until its path is typed, the box shows a sweeping bar and a busy cursor. In a terminal a pasted file now types its path too, where a screenshot did nothing and a file copied in the Finder typed only its name.
- The pull request view keeps its header to two slim rows, so the conversation gets most of the screen. The top row names the pull request with its branch, diff, state, checks strip and a chip saying whether its newest commit is pushed. The description, history, stack and backlog open from a Details menu and float over the conversation. The second row holds the session's actions in groups. A work session's view uses the same top row. Both rows keep room to breathe, and the session's buttons are full size, the same as the links above them.
- The pull request and session view closes from an × at the right end of its top bar, in place of the Board button at the left.
- A new pull request, a push or a finished check shows on the board within seconds instead of up to `cache_seconds` later. Every `[github] probe_seconds` the board asks GitHub whether anything changed, which costs no rate limit when nothing did, and it keeps reading again while GitHub search still lacks a pull request it has just opened.
- Up and Down in the agent view's message box bring back the messages you sent in that session, as in Claude's terminal. Down past the newest gives back what you were typing.
- A bare `#123` in an agent message or a pull request description is a link, as on GitHub. A pull request on the board opens in its own view, and anything else, or a cmd-click, opens GitHub. Code and existing links are left alone.
- A local ops board for one GitHub repo in a single page: build lanes, the pull request queue, worktrees, agent sessions, the pull requests waiting for review, and recently merged and closed pull requests.
- A Needs you column in the merge queue: every pull request or work session stopped until you act (a converge question, a spent cycle budget, a menu or permission prompt, a plan to approve) and every pull request ready to merge, longest waiting first, each with the one button that answers it.
- The machine panel folds into one line in the top band, a cell per build lane and its state in words, red when a lane is wedged. Clicking it opens the full panel as a drawer over the board.
- `examples/review-self-reviewed.py`, a `[review]` command for the To review switch: other people's pull requests a review bot approved and their author self-reviewed, leaving out one you already approved or sent back with changes requested on its head commit.
- Pull request cards with each check as a strip that unfolds, the last commit, the author when several people have pull requests open, the self-review and converge states, and a Mark ready button for drafts.
- The lines a pull request adds and removes, in green and red like GitHub's count, on its card and in its view.
- Buttons on a card that type a configured command into the pull request's session, with `{pr}`, `{base}` and `{branch}` filled in. A button without a command is not shown.
- A `[github.review_bot]` table naming a bot that reviews every pull request on GitHub, such as Manki, which `pullman context` prints so converge can follow that bot's review instead of running its own.
- A Claude Code plugin in `plugin/`, installable from the clone, with skills for those buttons and for the New dialog's `[work] prefix`. Converge reviews and fixes a pull request in the background until the verdict is READY and the configured gate passes. `/pullman:pr` plans a change, builds it in its own worktree, opens the pull request and hands it to the board's converge.
- Codex sessions in a Pullman checkout discover `$pr`, so the Agent View composer can use the shared pull request skill. A board whose work sessions all run Codex can start work through it with `[work] prefix = "/pr "`.
- Agent sessions in Claude Code or Codex, kept alive by zmx: one per pull request, work sessions started from a prompt, an Ask session and an optional coordinator. The page shows each session's transcript and context size.
- A model for each work prompt, each agent view session and the board's default, picked from a menu that groups the models by agent: Claude's, and Codex's own when Codex is installed.
- Converge parks the pull request's other sessions in its worktree before it starts, so pressing Converge with the main session open works. A busy session is parked only on a second press, or when the converge was asked for from that session.
- Several Claude Code accounts, with a session moved to another account when it hits a usage limit. A moved session resumes without stopping on Claude's "This session belongs to another account" dialog.
- Codex's 5-hour and weekly usage beside the Claude accounts, read from Codex's own session files under `CODEX_HOME` and checked live by the refresh button. A Codex session that hits its usage limit is reported as cut off.
- Open a worktree in a chosen editor from the pull request view's top bar, beside the GitHub link, and check a pull request out first when it has no worktree.
- The agent view, a choice under Session view in Settings: the board runs Claude or Codex through its programmatic interface and draws the conversation on the page, with each approval and question as buttons. The terminal stays the default.
- The agent view fills the session box, and its finished turns sit above the current one in the same scroller, so they show only when you scroll back up.
- The agent view's open turn sets what the agent reported to you apart from its work. A report reads in full under the agent's name and the time. The steps and short notes between two reports fold into one line saying how long the work took, what it did and whether a step failed, and it opens in place.
- The agent view's open turn hangs on one rail. A gutter on the left names who each entry is from and when, and stays in sight while a long message or report scrolls past. The rail is heavier beside your message or a report than beside work, and each has its own mark. Opened work puts its notes and steps on the same rail with their times.
- A message another session sent shows in the agent view under that session's name with only its words, without the tag and the caution Claude wraps around it. A long message to the agent shows its first three lines with Show all.
- In the agent view, Ctrl+B or the Background button beside Interrupt moves Claude's running command or subagent to the background, as Ctrl+B does in the terminal view. The turn goes on, and Claude is told when the command ends.
- The agent view says when a Claude session runs older Pullman code than the board, which happens to a session started before an update or before the board restarted on another folder's code. Its Restart button resumes the same conversation on the current code. Background shows only for a session whose host takes it.
- A message you send in the agent view shows as the turn's prompt at once, rather than reading "No prompt recorded." until Claude echoes it back seconds later.
- The agent view writes out a pause: how long the session waited for you or sat idle before a turn, and a silence of four minutes or more inside one.
- Open in terminal and Open in agent view in the pull request view's top bar, beside the GitHub link, which move a session between the two views on the same conversation.
- A session opened in or moved to the agent view shows there and in the session lists at once, reading `starting` while its agent starts, rather than after the agent has started. A message sent meanwhile goes out once it runs, and a start that fails says why in the view.
- Reloading the page on an agent view session shows it in the agent view again. It used to attach a terminal first, which left an empty shell under the session's name that hid the conversation for good.
- A Claude session that moves to the agent view, or is resumed there, shows the turns it had before, read back from Claude's transcript, as a Codex session already did. Turns read back this way keep the time they ran and how long they took.
- An account switch moves agent view sessions too. A Claude session in the agent view is restarted on the new account once at rest, or at once when a usage limit cut it off, and resumes the same conversation. A Codex session in the agent view that hits its limit is reported as cut off.
- The ask session follows Session view in Settings, so it runs in the agent view when that is chosen and moves between the two views like a pull request's session.
- Sessions in the agent view run without zmx, which only the terminal view needs. `pullman doctor` lists `terminal_view` as off without it, and the board says so at startup.
- A file path in an agent view message is a link that shows the file in the file manager, as a path in the terminal view already was.
- The agent view shows a Codex subagent's steps when Codex starts it through its collab tool, and a restarted board follows the subagents that started before it, with each one's answer on its call.
- Opening a session in the agent view puts the caret in its composer, after any unsent draft, as the terminal view already did. A caret you have put somewhere yourself, the composer included, stays there. A session waiting on your answer leaves the caret out of the composer, so its single keys still answer.
- The agent view's composer offers the session's own skills after `/` for Claude or `$` for Codex, as the agent lists them, and Claude's slash commands under their own heading. The list follows a skill added while the session runs.
- A turn's line in the agent view is headed by what you asked, open or folded, with its skill as a token. A folded turn shows up to two lines of it with each file path cut to the file name. An open one shows all of it with each path a link and its text free to select, and the open turn's rail starts with what came after it. Under it the line says what a running turn is doing, or why a turn stopped short, and no longer repeats what the agent said last.
- What you type into the agent view's message box and have not sent stays with its session when you close the view, open another session or reload the page.
- Optional features, each turned on by its own config section and invisible without it: a gate with its verdicts, GitHub checks as the verdict, a trunk-red lead, build pools and leases, app runs on devices, process and machine vitals, custom providers, and the coordinator.
- A device pool with a `queue_dir` lists who waits for a device, how long, and when each gives up. A card whose run is queued for one says "waiting for simulators 55m" rather than reading as idle or stalled.
- `[coordinator] merge = true` lets the coordinator merge what the board's merge queue holds, one pull request at a time, instead of leaving every merge to you.
- The Coordinator button shows memory pressure, swap and free disk as they stand, read every minute. The session is still told about a machine problem only every `health_every_minutes`.
- The coordinator spends far fewer tokens while little is happening. A wake after an hour of silence starts a fresh conversation once it holds `fresh_when_idle_tokens` (80000), since Claude has dropped its cache by then and resuming pays for the whole conversation again. `fresh_above_tokens` defaults to 100000. A heartbeat that follows another with nothing new in between waits a day, and a machine problem that comes and goes is told at most once a day. The session is told to keep `state.json` small.
- The coordinator's brief says what to do about every line the board sends it. It starts the converge of a pull request that has none yet, asks for more cycles while a converge's open work is shrinking, and waits for one merge to land before it starts the next.
- `pullman stamp`, which records what a branch's PR or converge run is doing in `.pr-runs/<branch>.json`, so its card shows the run's phase, verdict and blockers. A run that began with a record under the older `.converge-runs/` name keeps its cycle budget, gate kind and start time.
- A run record's `gate_kind` and `pullman stamp --gate-kind`. A converge whose gate is the pull request's CI on GitHub shows CI on its card and in the coordinator's lines, never a local gate.
- Config in `.pullman.toml` at the project root or in `~/.config/pullman/<repo>.toml`. `pullman/board.example.toml` lists every key with its default.
- Per-board names, so several boards on one machine keep separate sessions, state, cookies and temp files. State lives in `~/.local/state/pullman/<name>`.
- Memory, swap, clipboard and reveal support on macOS and Linux, and a neutral theme with a configurable accent and fonts.
- Seven colour themes beside Pullman's own, picked in Settings: Moss, GitHub, Graphite, High contrast, Nord, Colour-blind safe and Fern, each with a day and a night version that keeps text at WCAG AA.
- An optional native app per project around the same server, built with Tauri for macOS and Linux. `pullman app build` builds it for the repo it runs in and says what to install when a tool is missing, `pullman app open` launches it, and `pullman doctor` says whether this machine can build it.
- On macOS the app is signed with a local identity of its own, so it keeps its permissions across rebuilds. `PULLMAN_SIGN_NAME`, `PULLMAN_SIGN_KEYCHAIN` and `PULLMAN_SIGN_PASS_FILE` keep an identity that already exists.
- A `pullman` command, `python3 -m pullman` and `bin/pullman`, on Python 3.11 or newer with no runtime dependencies.
- `[actions] preset = "pullman"`, whose buttons type the plugin's skills. `pullman init` sets it, and `[work] prefix = "/pullman:pr "`, when the plugin is installed, and `pullman doctor` reports whether it is, broken when the preset needs it.
- A contract for outside tools in `docs/contract.md`: run records, `board.lock`, `POST /api/session`, session names and environment, and the `pullman` subcommands with their exit codes.
- `pullman restart` restarts a running board in place, on its launch code or with `--from` on a worktree's Pullman, keeping its URL and its app window. `scripts/run-board.sh` uses it to run a Pullman pull request on Pullman's own board from the Run button.
- Dropping or pasting a file onto the new work prompt, a session's terminal or the agent view's message box types the file's path there. In the desktop app the window no longer takes the drop before the page sees it.
- A file dropped right after a word is typed with a space before it, so its path is not run into that word and still reads as a link.
- Every pull request merged since the board started keeping them gets a merged card that stays until you remove it, including ones merged by the coordinator or outside the board. Its sessions still end once they are at rest.
- A run started from a pull request says once that it reached its device or why it failed, and the pull request view's Run button reads Stop while that pull request runs on the picked device. A board that is briefly unreachable, as while it restarts in place, reads as reconnecting rather than as down, and keys typed into a session meanwhile arrive once it is back.

### Security

- The server binds to loopback only. Every request needs the board token or a session cookie derived from it, the `Host` header must name the board, and a write must be JSON and may come only from the board's own origin.
- The page runs under a Content-Security-Policy that allows only the board's own scripts, and links taken from pull request text are checked before they render.
