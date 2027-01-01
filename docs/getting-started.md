# Getting started

This guide takes you from nothing to a running board for one repo. The examples use a repo `mintkite/rocket` with its trunk on `main`, checked out at `~/src/rocket`.

## Requirements

- **Python 3.11 or newer.** Pullman uses only the standard library.
- **git.**
- **The [GitHub CLI](https://cli.github.com/)**. The setup logs it in for you, or run `gh auth login` yourself. The merge queue reads your pull requests through it.
- **macOS or Linux.**

For coding agent sessions, install the agent you want to use.

- **[zmx](https://github.com/neurosnap/zmx)** on your `PATH`, for the terminal view, the coordinator and the trunk lead. It holds each session in a terminal, so a session outlives the board and the browser tab. The agent view, under **Session view** in Settings, runs sessions without it.
- **[Claude Code](https://docs.anthropic.com/en/docs/claude-code)** or **[Codex](https://github.com/openai/codex)**, installed and signed in. Choose the model for a session on the board. Sessions run on an account you add to Pullman in Settings, Accounts, or with `pullman accounts add claude` or `add codex`, never on the login your terminal has. A subscription works, and so does [paying by API usage](configuration.md#accounts).
- **[Google Antigravity](configuration.md#google-antigravity)** for Gemini 4 Neon on task cards. Link your personal subscription in **Settings → Accounts**.

Without zmx, sessions open in the agent view unless you choose the terminal in Settings. A terminal launch refuses.

## Install

Clone Pullman anywhere:

```bash
git clone https://github.com/xdustinface/pullman.git ~/pullman
```

That is all Pullman needs. You can run it straight from the clone with `python3 ~/pullman`. If you want a `pullman` command on your `PATH`, pick one:

- `pipx install ~/pullman` installs it as a command of its own.
- `ln -s ~/pullman/bin/pullman ~/.local/bin/pullman` links the clone's launcher, so a `git pull` in the clone updates it.

The rest of this guide writes `pullman`. Read it as `python3 ~/pullman` if you did neither.

## The guided setup

Run `pullman` in a terminal, in a folder that no config covers, and it opens the setup in your browser, one question at a time:

1. **GitHub.** It uses the login the GitHub CLI has. Without one, it shows the code GitHub asks for and opens the page to enter it on.
2. **Repos.** Pick the ones you work on. Those you had Claude or Codex sessions in lately are picked already.
3. **Folders.** It looks for checkouts and fills in what it finds. A repo that is not on your machine is checked out into a folder you choose. A checkout that is there stays as it is.
4. **Accounts.** Add a Claude or Codex account with a separate login, on a subscription or paying by API usage, or explicitly link the Google login shared by your Antigravity apps.

Each repo gets a personal config in `~/.config/pullman/`, so nothing is written into the repo. The setup then becomes the first repo's board, at the same address, and starts the others when you ask for them. Sessions on those boards start in Claude's default permission mode, which asks before it acts. Change `permission_mode` under `[claude]` in the config for another.

`pullman setup` opens the same setup at any time. A repo that has a config keeps it. In the desktop app and under `pullman host` you can also [add a repo from the board](#every-repo-on-one-page).

## Write the config yourself

You can also skip the setup. From the project you want to watch, run `pullman init --personal` to detect the repository and default branch and write `~/.config/pullman/rocket.toml`. Press Enter to keep the default Claude permission prompts. Run `pullman doctor` to check your setup.

To share the config with your team, use `pullman init` without `--personal` instead. You can also write a minimal `.pullman.toml` in the root of the main checkout yourself.

```toml
name = "rocket"

[github]
repo = "mintkite/rocket"
trunk = "main"
```

- `name` names the board. It shows in the header and keys everything the board owns: its sessions, its state directory, its cookie and its temp files. Use lowercase letters, digits and hyphens, at most 32. Leave it out and the checkout's directory name is used.
- `[github]` turns on the merge queue. `repo` is the `owner/name` the pull requests come from, and `trunk` the branch they merge into.

Commit the file if your team shares it, or keep it out of the repo. Pullman looks for its config in this order and takes the first one it finds:

1. The file `--config` names.
2. The file `PULLMAN_CONFIG` names.
3. `.pullman.toml` at the root of the main checkout.
4. `~/.config/pullman/<repo>.toml`, where `<repo>` is the directory name of the repo's main checkout, here `~/.config/pullman/rocket.toml`.

When a shared config exists, Pullman merges [personal overrides](configuration.md#where-the-file-lives) over it. A standalone personal file in `~/.config/pullman/` configures the main checkout it is named after, so a board started from any linked worktree of that repo finds it too.

[`pullman/board.example.toml`](../pullman/board.example.toml) lists every key with its default and what it does. [Configuration](configuration.md) explains each section.

## Run it

From inside the checkout:

```bash
cd ~/src/rocket
pullman
```

The board prints where its state lives and the URL it serves:

```
pullman: state in /home/you/.local/state/pullman/rocket
pullman: rocket on http://127.0.0.1:8839/?t=<token>
```

and opens that URL in your browser. The page trades the token for a cookie and drops it from the address bar. From then on `http://127.0.0.1:8839/` works in that browser for as long as the board runs.

The port comes from the board's `name`, so `rocket` gets 8839 on every start and on every machine, and two boards almost never pick the same one. When that port is taken, the board takes the next free one from 8700 to 8849 and says so. Set `port` in the config or pass `--port` to choose one yourself.

The token is new on every launch, so the cookie stops working when the board restarts. Open the newly printed URL, or set `PULLMAN_TOKEN` to a secret of your own (at least 16 characters) to keep one URL across restarts:

```bash
export PULLMAN_TOKEN="$(python3 -c 'import secrets; print(secrets.token_urlsafe(24))')"
```

Stop the board with `Ctrl+C`. [Claude and Codex sessions keep running](faq.md#what-happens-to-my-sessions-when-i-stop-the-board), and the next board picks them up.

### Command line options

| Option | What it does |
|--------|--------------|
| `--config <path>` | Read this config instead of searching for one |
| `--state-dir <path>` | Keep state here for this launch, over `[state] dir` |
| `--port <n>` | Listen on this loopback port, over `port` in the config. Default: one derived from `name` in 8700 to 8849. `0` picks any free one |
| `--no-open` | Do not open a browser |
| `--dump-state` | Print one snapshot as JSON and exit, refreshing every provider first. It works beside a running board |
| `--once` | Serve one request, then exit |
| `--exit-with-parent` | Stop when the process that started the board goes away |

## What you see

With only `[github]` configured, the board has four parts:

- **The header** names the board, the repo and its trunk, and holds Settings and New task. App runner, Coordinator and Chat share the tab row with Tasks and Issues. Settings holds the default model and effort, permission prompts, the editor, build lanes, the theme and the shortcuts.
- **The merge queue** sorts every open pull request into **Review** (ready for a look) and **In progress** (still moving). A card shows the checks, how far behind trunk the branch is, conflicts and labels. Click a card for the [pull request view](#the-pull-request-view). The footer of a card lists the tasks that opened the pull request or work on its branch, and a click on one opens its session. **Cards show** picks what the cards and their footers say. With a [coordinator](configuration.md#coordinator), the columns say who has each pull request instead: **Coordinated** or **WIP**. The **Issues** tab beside it lists the repo's issues, with filters and grouping, and opens each one the same way. **Needs you** lists what waits on you, such as a question, an approval or a pull request ready to merge, and a row opens the session that asks. The coordinator's own questions are listed there too, and open on its page. A converge run that stopped on a question opens on its converge session, where you answer it and the run carries on. When that session no longer asks, because it ended or the question was closed, the click has it ask again first.
- **The Tasks tab** lists the prompts you saved and the sessions they started, in a column per stage: planning, building, in review, merged, questions and research, and not started. **Columns by** sorts them by when you last opened them instead, or into categories of your own. Add a column, click its name to rename it, describe it or move it, and drag cards between the columns. Claude Haiku files new cards into your categories, never adds one and never moves a card you placed. What it is unsure of stays under **Unsorted**, and **Claude files new cards** turns it off. Since work drifts, **Review columns** has Claude Sonnet read what every card turned into and suggest which cards to move and which columns to add, rename, merge or remove, each with its reason. Untick what you disagree with and apply the rest at once, with an Undo. It never suggests a move for a card you placed. A card shows what its session asks or said last, every pull request it opened and the one on the branch it works on, and **Cards show** picks what else is on it. **What's left?** in a card's ⋯ menu has Claude read the session and list what it left unfinished, each with the words that show it. The box above finds a card by its name, its prompt, the last reply, or the number or title of one of its pull requests.
- **The status bar** along the bottom of the page has a unit for Claude and one for Codex, each with the account in use and the limit nearest its end. Holding the pointer on a unit shows every limit, and a click opens that provider's accounts to switch between. See [Configuration](configuration.md#accounts). With [`[[pools]]`](configuration.md#pools) or [`[processes]`](configuration.md#processes), the machine shows at its left too: busy lanes, waiting builds and how busy the cores are, and a click opens the machine drawer.

Which pull requests count as ready depends on the verdict source, `[github] verdict`. By default it is the pull request's GitHub checks on its head commit: all passing is green. See [Configuration](configuration.md#github).

## Sessions

A session is a conversation with a coding agent. The board can display it in a terminal or in Agent view. Every pull request gets one long-lived session, named `<name>-pr-<number>`, that you open from its card. A task you start from a prompt gets a session of its own, `<name>-work-<id>`, in the main checkout. In **Chat**, each **New question** starts a separate conversation when you send the first message.

Open **Chat** to browse recent questions, or press **⌘K** (Ctrl+K on other platforms) to ask over the current screen. App runner keeps that shortcut for Run a PR. Press Enter to send or Shift+Enter for a new line. Escape closes Quick chat and leaves the conversation running. **Open in Chat** carries the draft into the tab. Paste text, screenshots or copied files, drag files into the prompt or use the paperclip. Chat keeps a copy of each attached file. You can paste up to 32 Finder files totaling 1 GiB at a time. Choose a Claude model in the composer. Replies continue the selected conversation, even if you change models.

Search questions and answers in the sidebar. Select a conversation to continue it or use the trash button to delete it. Deleting stops a running reply and removes the conversation from Pullman. Claude keeps its own transcript. Earlier shared history opens read only.

Chat can read project files, inspect attached files and board status, and search the public web. See [Chat permissions](security.md#chat) before sharing sensitive material. **Turn into a task** copies just the selected question and answer into an editable New task dialog. Review it before saving or starting a separate task.

To ask a session something without distracting it, press **⌘;** (Ctrl+; on other platforms) or the speech bubbles in its header. A pane opens beside the conversation with a field of its own. The session keeps working, and the question and its answer stay out of its context. It answers from what it already knows, so it opens no files and runs nothing. Ask follow-ups in the same pane, or press **New** to start over. **Send to session** passes an answer on when the session should know about it. This works for Claude and Codex in Agent view.

In Terminal view, zmx keeps the session alive when you close the board. The terminal opens inside the page. On macOS the board can also open it in an iTerm window. On Linux, name your terminal emulator in `[sessions] terminal` to get the same.

By default a session starts with Claude's normal permission prompts: it asks before it runs a command or changes a file. **Permission prompts** in Settings switches that off or on for the sessions this board starts next. Read [Security](security.md#claude-sessions) before you switch prompts off.

**Session view** in Settings, under Sessions, chooses how the sessions started next show. **Terminal**, the default, shows the agent's own terminal. **Agent view** has the board run the agent through its programmatic interface and draw the conversation on the page, with each approval and question as buttons. A session already running keeps the view it started in, and **Terminal** or **Agent** beside the opened session moves it to the other one on the same conversation. Chat always uses its own restricted view. The coordinator and the trunk-red lead always run in a terminal.

### The pull request view

A pull request, a task or an issue opens under the board's tabs, so another tab stays one click or key away. Each tab keeps what you have open on it, so it is still there when you come back. Press the lit tab to go back to its list.

The top row names the pull request and says when it is ready to merge or conflicts with its base. **Run** puts it on the device its labels point to, and the arrow beside it picks another one. The button names the device, on narrow screens only when you hover over it. **Merge** or, on a conflict, **Rebase** comes next, with the other one behind its arrow. The filled button is what the pull request needs next. When that is Converge, it is the one in the side panel.

The tabs below hold the session, the conversation, the commits, the checks and the changed files. **Checks** counts how many checks passed. The number is green when all did, orange while some still run and red once one failed.

The side panel says how Converge went and has a row for each fact, with the button that changes it: the branch and its editor, the last commit, whether it is a draft, the gate, the coordinator and the session. Your own [buttons](configuration.md#actionsbuttons) stand above the rows. The panel button in the top row folds it to a slim strip that keeps Converge, the gate, your buttons, the editor and Park. On narrow screens it starts folded.

A task has its branch, what the agent does right now and **Remove** in the same panel. An issue shows whether someone works on it, with **Start task** in the top row.

### Related work and artifacts

Open a task to see the pull requests it opened in the side panel. The first five appear in order. Choose **Show all** to see the rest or **Show less** to return to five. Open a pull request to see the tasks linked to it. The folded panel keeps the PR numbers or short session names in reach while you read. Empty sections stay hidden.

**Artifacts** collects uploads, local files such as reports and images linked in agent replies, and links to failed checks. Select a picture, video, PDF, web page, Markdown or text file, such as source code, to open it over the whole window, and use the arrows to step through the others. The arrows skip a text file with an unusual name ending, or with none. A web page runs without its scripts and loads nothing else, so only a self-contained one looks as intended. A text over 1 MB shows its start. Any other file, such as an archive or an installer, is shown in its folder. Rest the pointer on a file for a small preview with its full path. The **⋯** menu beside each file shows it in its folder or copies its path.

Each task and PR session has a folder under `<board state directory>/artifacts/<session name>/`. For example, a build for a task might live in `~/.local/state/pullman/rocket/artifacts/rocket-work-abcd/1.2/linux/app.deb`. The folder stays with the session across restarts and survives worktree and card removal. Remove old outputs yourself when you no longer need them.

Pullman asks agents to save each deliverable there as soon as it is worth looking at, without waiting for the rest of the task, and gives each session access to its own folder. A read-only Codex session still cannot write to it. A Codex terminal session does not get access either when the project's `.codex/config.toml` mentions `writable_roots`, even in a comment, or when the system's Codex config sets it and yours does not, because Pullman leaves that list as it is. The same happens when Pullman refuses to read one of these Codex configs, such as one over 1 MiB or one that is not a regular file. It also happens when the `command` under `[codex]` in the board's config mentions `writable_roots` or selects a Codex profile. A Codex config that sets `default_permissions` rules out access too, because Codex then uses its own permission profile instead of the workspace sandbox settings. If a build tool writes elsewhere, ask the agent to copy the files into the session folder. Older conversations may need that instruction too. Pullman also recognizes links to local installers in older replies. It does not search command output or move existing files.

When the folder contains files, expand it under **Artifacts** and choose **Reveal folder** on desktop or **Show path** in a browser. The list skips hidden files and symbolic links and shows app bundles and Xcode archives as single items. It checks up to 1,000 entries and 12 folder levels per session. Use the folder itself for larger collections.

**Remove** in a task's side panel removes the saved card after confirmation. A running session keeps running.

## Turn on more

Each feature is a config section. Add one, restart the board, and its panel or buttons appear. A few to start with:

```toml
# Show which worktrees exist and which are dirty.
[worktrees]

# The pull request buttons type the skills of Pullman's Claude Code plugin.
[actions]
preset = "pullman"

# Type every new task prompt after the plugin's skill that opens a pull request.
[work]
prefix = "/pullman:pr "
```

A button types its command into the pull request's session exactly as written, so the commands must exist for the agent you run. The `pullman` preset needs the plugin.

To turn a feature off again without deleting its section, set `enabled = false` in it. See [Configuration](configuration.md) for every section.

## Pull request skills

### Claude Code

Install the plugin from your clone. Its skills use the `/pullman:` namespace.

```bash
claude plugin marketplace add ~/pullman
claude plugin install pullman@pullman
```

The setup and `pullman init` turn the skills on when the plugin is already installed, and `pullman doctor` says whether it is. For a board you set up before, open **Actions** in Settings, choose `pullman` under **PR commands** and enter `/pullman:pr` and a space as the **Task prefix**. Then save the file and restart the board. You can also write both into its config [as shown above](#turn-on-more), or name your own commands instead, one per button, such as `converge = "/converge"`. `{pr}`, `{base}` and `{branch}` are filled in from the pull request.

The skills read the project's trunk and gate with `pullman context --json`. The plugin brings its own `pullman` command for that. It runs the Pullman of the board that started the session, else a `pullman` on your `PATH`, else the clone you installed the plugin from.

A plugin installed from a clone is read from that clone, so a `git pull` updates it for the next session.

### Codex

In a Pullman checkout, Codex discovers the pull request skill through `.agents/skills/pr`. Type `$pr` in a Codex session to use it.

Claude and Codex share one `[work] prefix`. Google task cards send plain prompts without this prefix. For Codex, Pullman replaces the leading `/` with `$` and keeps the rest. Use `"/pr "` for a Codex-only board. The Claude plugin uses `"/pullman:pr "`, which becomes `$pullman:pr` in Codex. On a mixed board, leave the prefix unset and choose the skill for each prompt.

To use the skill in other repositories, link the clone's `.agents/skills/pr` directory at `~/.agents/skills/pr`. It runs the `pullman` on your `PATH`, else the one in the clone's `plugin/bin`.

### Converge with Codex or Google Antigravity

Link the provider in Settings → Accounts and put Node.js on the board's PATH. Both built-in action presets include Converge. To enable just that button and select Google for this repo, use the following configuration.

```toml
[actions]
converge = "/converge"

[converge]
model = "antigravity:neon"
```

In a Pullman checkout, `$converge 42` asks the board to run PR #42 in Codex. For other repositories, link `.agents/skills/converge` at `~/.agents/skills/converge`.

Use `model = "codex"` for the default Codex model. To choose a provider for one run, use `pullman request converge --pr 42 --model codex` from the branch's worktree. The **Converge** button and CLI both open Agent view for these providers. Pullman supplies the loop and rubrics. No Claude installation or separate Codex skill is needed for that button.

Follow the pinned card for findings, fixes and gate progress. Answer permission prompts or review questions in the same session. A READY review can still be waiting for the gate. Check the final outcome before merging.

## Several boards

Run one board per repo. Each reads its own config, keeps its own state in `~/.local/state/pullman/<name>`, and names its sessions after itself, so two boards on one machine never touch each other's. Each also gets its own port from its name, so their URLs differ without any setup.

A second board for the same `name` refuses to start, and says which process holds it.

## Every repo on one page

This is a preview of one Pullman for every repo on the machine ([#356](https://github.com/xdustinface/pullman/issues/356)). It puts each board under one address, with the repos as tabs across the top of the page and Settings at their right. A tab shows its repo's org on the open tab, and on any tab whose repo name another repo shares. ⌘1 to ⌘9 show the repos in the tabs' order in the desktop app, where no browser holds those keys. The button beside the tabs opens the one on screen in a window of its own, for another screen. That window keeps the tabs. Each repo on the bar shows how many asks wait in it. A switch at the top of Needs you picks what it lists: the asks of the repo on screen only, or those of all repos, with a section for each repo. The repo on screen comes first, then the others, the one whose oldest ask has waited longest first. It starts on the repo on screen. Once you pick all repos, that stays as you move between tabs, until you close the window. Opening an ask shows its repo on the pull request or session that asks, and has a converge ask its question again there when it no longer does. A click on a link to a pull request or issue of another repo with a tab opens it in that repo's board. Hold ⌘ to open it on GitHub instead. The New task dialog has a tab for each running repo on the bar. Picking one shows the prompt in that repo's colours and sends the card to that repo's board.

**Move to repo…** in a task card's ⋯ menu moves the task to another running repo. It opens the prompt with a tab per repo, and **Save** or **Start** makes the card there, with its model, effort and queued prompts, and removes it here. A task that already started gets a new session, since a running one can't change repos: the old session ends, and the new one is told where to read its conversation, its branch and the files it saved. Those stay where they are, so code on a branch of the old repo has to be built again in the new one. A Google session keeps no conversation Pullman can read, so its task starts without it. A note at the end of a prompt with numbers in it says that issue numbers without a repo belong to the old one, except for those you type in the sheet. A card with a pull request has no such entry, because the pull request belongs to its repo. A moved card stays in Recently deleted, which says where it went.

```bash
pullman host
```

It serves every board that has run on this machine at `http://127.0.0.1:8699/`, or another free port if that one is taken, and opens the page. Each repo is at `/b/<name>/`. When the host starts, it starts every stopped board on the bar from its checkout, so each repo's asks reach Needs you, and the page opens on a running repo, or else on the one that started last. Picking a stopped repo on the bar starts it and marks it starting, and the page switches to it once it answers. Opening a stopped repo's address starts it too, on a page that reloads until the board answers. The host has a token of its own. Its first link swaps the token for a cookie, as a board's does. The browser holds only that cookie, and the host adds each board's token when it passes a request on.

The bar shows every repo whose board has run on this machine, found from the `board.lock` each board keeps under the state root. The menu beside the tabs lists them all. A click on a repo opens it, and the pin at the end of its row keeps it on the bar or takes it off. A repo off the bar also leaves Needs you and the counts.

Opening a repo that is off the bar gives it a tab for now, at the end of the bar, with a dashed edge, a name in italics and no key. It stays while you move between repos, and its asks count in Needs you meanwhile. The pin on it keeps it on the bar, and the × closes it. There is one such tab at a time, the same in every window, so opening another repo that is off the bar replaces it. It is gone once the host restarts.

**Add a repo…** at the end of the menu, or Settings, Repos, adds one to Pullman. The dialog lists the checkouts it finds on this computer and what GitHub lists for you. You can also paste an `owner/name`, a GitHub link or a folder. A repo that is not on this computer is checked out into the folder you choose, and a checkout that is there stays as it is. It gets a personal config in `~/.config/pullman/`, as in the setup, unless it has one. Untick **Keep on the bar** to give it a tab only for now. Its tab says how far it got, and you can go on working meanwhile. When it fails, the tab says **not added** and gives the reason while you rest on it. A click tries again with the same choices, and the × takes the tab away.

A repo can bring its own `.pullman.toml`, which can run commands as you. The dialog reads that file from GitHub, or from the checkout that is here, and shows it before anything is checked out. **Agree and add** goes on with exactly that text. If the checkout turns out to hold another one, the repo is not added, and a click on its tab shows the new text. A folder has one board, so a checkout that has one is in Pullman already.

The host keeps the names that are off the bar in `.host/hidden.json` under the state root (`~/.local/state/pullman/` by default), as `{"hidden": ["name"]}`, which you can also edit by hand.

Drag a tab to put the repos in your own order, or press ⌥← and ⌥→ while a tab has the focus. ⌘1 to ⌘9 follow the order, and so do the tabs of the New task dialog, where the same keys pick a repo. Every window shows the same order, except that a window of one repo keeps that repo first. The host keeps it in `.host/order.json` under the state root, as `{"order": ["name"]}`. A repo the list does not name comes after the others, by name.

The tabs stay in sight above an open pull request, session, issue, the App runner and Settings. Each repo keeps what it has open while you look at another one. Clicking the open repo's tab, or pressing its key, goes back to its board.

The host is a small Rust program in `pullman/host/`. `pullman host` compiles it the first time, and again after it changes, so it needs Rust and a clone of Pullman. A board started on its own with `pullman` works as before.

The host reads the machine itself, once for every repo, when `~/.config/pullman/machine.toml` lists its lane pools and process rules. The machine on the status bar and the machine drawer then show that reading in every repo. Without the file each repo shows its own board's, as before. See [the machine's file](configuration.md#the-machines-file-machinetoml).

Settings lists the machine's pages first: the repos and which of them keep a tab, the default model and effort, the session view, the editor, build lanes, accounts, day or night, and the shortcuts. A change there applies in every repo. Below them each repo on the bar has a page with its theme, permission prompts, Tasks tab and coordinator. The first time the host starts, it takes the shared settings over from the boards. See [the settings every repo shares](configuration.md#settings-every-repo-shares).

`pullman lane run` makes a command wait for a free lane of one of the machine's pools, whichever repo it comes from, and runs it there. Pullman's own test suite runs through it once it is built. See [Running a command in a lane](configuration.md#running-a-command-in-a-lane-pullman-lane).

The desktop app can run the host for you, in a window of its own. See [One app for every repo](#one-app-for-every-repo).

### Pause one repo or all repos

The open repo’s tab always shows its pause button. Hover or focus another tab to pause it without switching repos. A paused repo keeps an amber pause mark. **Pause all** beside Settings applies to every board using the same state root, including hidden boards and boards started later. **Resume all** preserves individual pauses. Both switches survive a restart. A standalone board shows both controls in its header.

During **Pausing…**, Pullman blocks new work, holds queued prompts, stops refreshing GitHub and waits for outstanding requests. It interrupts active agent turns, asks supported background tasks to stop, suspends the board’s terminal sessions and stops builds and gates launched by this board process, also before it restarted in place. You can still read the cached board and agent history, and copy text from a terminal. A request already sent to GitHub can finish. External processes, remote CI and work outside Pullman’s control can keep running.

You can still paste screenshots and attach files in **New task** while paused. The board where you opened the dialog stores uploads. You can save or start the task in any running repo that isn’t paused.

**Resuming…** stays visible while Pullman continues the terminals and waits for interrupted conversations to acknowledge a new turn. Sessions waiting for your answer stay that way. Hover over the spinner for details. If an agent does not confirm after 20 seconds, you can take over its restart manually. Stopped builds, gates and independent background tasks need restarting separately, and so does a Converge on Codex or Antigravity.

## The desktop app

Open [Releases](https://github.com/xdustinface/pullman/releases) and choose the latest stable version or **Nightly** for experimental changes. The downloads bundle Python. Install Git and the [GitHub CLI](https://cli.github.com/) to connect a repository. Agent tools and zmx are separate installs.

- **macOS 13+ on Apple silicon** — Open `Pullman-macOS-arm64.dmg`, drag the app to Applications, then launch it from there.
- **Linux x86-64** — Save `Pullman-linux-x86_64.AppImage` in a writable folder, run `chmod +x Pullman-linux-x86_64.AppImage` there and open the file. AppImages need FUSE support.

On a new machine the app opens guided setup. Choose trusted repositories and check their configuration before opening them. Reopen the app to see the multi-repo host. Existing installations open the host directly.

Downloaded apps check GitHub for a newer version on the same channel at launch, about every 15 minutes and after a sleep gap. **Later** skips that version until you reopen the app. **Update and restart** downloads and verifies the signed update before restarting. Running host boards can outlive the app and keep their previous code until they restart. Stable and Nightly share board state. Quit one before opening the other.

### Reclaim disk space after updates

Pullman keeps a copy of the board for every version you run so older boards can keep working. Each channel shares one Python copy across builds until the bundled interpreter changes. These copies accumulate, especially if you update Nightly often.

To reclaim the space, quit both apps and stop all running boards first. Then delete only the channel's `runtime` folder. Pullman recreates what it needs on the next launch.

- **macOS** — `~/Library/Application Support/dev.pullman.host/runtime`
- **Linux** — `$XDG_DATA_HOME/dev.pullman.host/runtime`, usually `~/.local/share/dev.pullman.host/runtime`

For Nightly, replace `dev.pullman.host` with `dev.pullman.nightly`.

### Build a local app from source

On macOS and Linux, Pullman can wrap a board in a small native window, one app per project. It is built with Tauri, so it needs Rust and the Tauri CLI (`cargo install tauri-cli --version '^2' --locked`). On macOS it also needs the Xcode command line tools (`xcode-select --install`), and on Linux the WebKitGTK 4.1 development packages. `pullman doctor` says whether this machine can build it, and what is missing if not.

Build it from inside the project's checkout:

```bash
cd ~/src/rocket
pullman app build
```

On macOS this builds `Pullman · rocket.app`. On Linux it builds `pullman-rocket.deb` and `pullman-rocket.AppImage`. The command prints where the app landed, by default a `build/` directory beside Pullman's `pullman/shell/tauri/build.sh`. Pass `--out` (or set `PULLMAN_APP_OUT`) to build it elsewhere, such as `/Applications`. `pullman app open`, or `pullman app build --open`, starts it.

The app starts the board on a free port and stops it when you quit. It has the paths to the clone, the checkout and the Python interpreter built in, so rebuild it if you move any of them. It runs on the interpreter that ran `pullman app build`, and `PULLMAN_PYTHON` picks another. The build needs Pullman's `shell/` sources, so run it from a clone of Pullman rather than an installed package.

On macOS the build signs the app with a self-signed certificate of its own, so macOS keeps the app's permissions across rebuilds. The first build creates it and asks once to trust it for code signing. These variables change where it lives. Set them before you build if you already have an identity, because an app signed with a new one has to be granted its permissions again.

| Variable | Default | What it sets |
|---|---|---|
| `PULLMAN_SIGN_NAME` | `Pullman (local)` | The certificate's name |
| `PULLMAN_SIGN_KEYCHAIN` | `~/Library/Keychains/pullman.keychain-db` | The keychain that holds it |
| `PULLMAN_SIGN_PASS_FILE` | `~/.local/state/pullman/board-signing.pass` | The file with that keychain's password, created with mode 0600 if missing |

If no identity can be made, the build signs ad hoc instead, and macOS asks for the app's permissions again after every rebuild.

### One app for every repo

`--host` builds one app for every repo on the machine instead of one per project. Run it from anywhere:

```bash
pullman app build --host --open
```

On macOS this builds `Pullman.app`, and on Linux `pullman.deb` and `pullman.AppImage`. The app runs the host of [Every repo on one page](#every-repo-on-one-page) itself and shows it in its main window. When `pullman host` already runs, the app shows that host instead, and its pages stop answering once that host stops. Quitting the app stops the host but leaves the boards it started running.

The pop-out button on a repo's bar opens that repo in a window of its own, which you can move to another screen. Clicking the repo again brings that window forward. In a repo's own window, another repo on the bar shows in the main window. Each window keeps its own size and place.

## Troubleshooting

**`no board config found`.** The file that `--config` or `PULLMAN_CONFIG` names does not exist, you ran a command such as `--dump-state` that cannot open the setup, or something other than a terminal or the desktop app started Pullman. Pullman lists every path it tried. Run `pullman setup`, or create `.pullman.toml` in the checkout.

**`port 8839 is not available`.** Another board or program has the port you chose with `--port` or `port`. Pass `--port` with another number, or `--port 0`. A port the board derived itself never stops it: it moves on to the next free one.

**The board says it is already running.** A board with the same `name` holds the state directory. The message names its process and URL. Open that one, or stop it first.

**The merge queue is empty or shows an error.** Run `gh pr list --repo mintkite/rocket` yourself. If that fails, log in with `gh auth login`. The board shows the last good reading with its age while `gh` fails.

**A session button does nothing.** Check that the agent, such as `claude` or `codex`, is on the `PATH` of the shell you started the board from. The terminal view also needs `zmx` there.

**The page says it has no cookie.** The board restarted with a new token. Open the URL it printed last, or set `PULLMAN_TOKEN`.
