<p align="center">
  <img src="pullman/shell/tauri/icons/128x128.png" width="88" height="88" alt="">
</p>

<h1 align="center">Pullman</h1>

<p align="center">
  <strong>Everything you build, in one window.</strong>
</p>

<p align="center">
  <a href="https://github.com/xdustinface/pullman/actions/workflows/ci.yml"><img src="https://github.com/xdustinface/pullman/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
  <a href="pyproject.toml"><img src="https://img.shields.io/badge/Python-3.11%2B-3776ab" alt="Python 3.11+"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-Apache_2.0-288564" alt="Apache 2.0 license"></a>
</p>

<p align="center">
  <a href="#quick-start"><strong>Quick start</strong></a> ·
  <a href="#agents">Agents</a> ·
  <a href="#tasks-and-sessions">Tasks and sessions</a> ·
  <a href="#pull-requests">Pull requests</a> ·
  <a href="#branches-and-files">Files</a> ·
  <a href="docs/configuration.md">Configuration</a> ·
  <a href="CONTRIBUTING.md">Contribute</a>
</p>

Pullman is an all-in-one AI development environment that runs on your own machine. Every repository, every agent session and your work on GitHub share one window. Give an agent a task, answer what it asks, review the pull request it opens and merge it, without leaving Pullman.

It works with **Claude Code**, **Codex** and **Google Antigravity**, on macOS and Linux. It is free and open source.

![A tour of Pullman. It opens pull request #412 from the merge queue, talks to its agent, reads the diff, follows the link to the task that wrote the code, shows that session as a conversation and in the terminal, and switches to the tasks of another repository.](assets/tour.gif)

<p align="center">
  <em>From the merge queue to the code, and on to the session that wrote it.</em><br>
  <a href="assets/board.png">View a still image</a> ·
  <a href="#try-the-demo">Try the demo</a> ·
  <a href="https://pullman.dustinface.me">Website</a>
</p>

## What is inside

- **Every repository at once.** Each one gets its own board on its own tab. **Needs you** collects the questions, plans and permission requests from all of them.
- **A session for every pull request.** Its agent knows the change and answers when you ask. The task that wrote the code is one click away, and it links back to every pull request it opened.
- **Sessions that stay alive.** They keep working in the background after you close the window. Read one as a conversation or in its own terminal, and switch whenever you like.
- **Tasks sorted your way.** Group them by stage, by your own categories, or by when you last opened them.
- **GitHub, built in.** Search pull requests and issues, answer comments, review a diff line by line, open the log of a failed check and run it again.
- **Every branch and file.** Browse any branch with search, an outline and the history of each line. Pictures, videos, PDFs, web pages, Markdown and code all open in the same window.
- **Help with the rest.** Ask **Chat** about the code, let **Converge** review and fix a pull request, and let the **coordinator** keep the queue moving.

## Quick start

On **macOS or Linux**, you need **Python 3.11+**, **Git** and the [GitHub CLI](https://cli.github.com/).

```bash
git clone https://github.com/xdustinface/pullman.git ~/pullman
python3 ~/pullman setup
```

Setup opens in your browser.

1. Sign in to GitHub, unless you already are.
2. Pick your repositories. **Choose only ones you trust**, because a project's `.pullman.toml` can name commands that run as you, some of them on every refresh.
3. Confirm their folders. Pullman finds your checkouts and can clone a missing one.
4. Add a Claude Code, Codex or Google Antigravity account, or choose **Continue without one** to browse issues and review pull requests.

Then your first board opens. Setup saves its settings under `~/.config/pullman/` and writes nothing into your repositories. To open a board again, run `python3 ~/pullman` from inside that project's checkout. `Ctrl+C` stops it.

[Getting started](docs/getting-started.md) · [Install the `pullman` command](docs/getting-started.md#install) · [Pull request skills](docs/getting-started.md#pull-request-skills) · [FAQ](docs/faq.md)

### Every repository in one window

With [Rust](https://rustup.rs) installed, this puts all your boards on tabs. It builds a small program the first time.

```bash
python3 ~/pullman host
```

### The desktop app

The app shows every repository in one window and brings its own Python. It runs on Macs with Apple silicon and on Linux with x86-64. Look under [Releases](https://github.com/xdustinface/pullman/releases) for the latest stable version or the experimental **Nightly**. If there is no download yet, run Pullman from source as above. [Installation and updates](docs/getting-started.md#the-desktop-app)

### Try the demo

This opens a made-up repository in your browser, without a server, a GitHub login or an agent.

```bash
python3 -m webbrowser "file://$HOME/pullman/pullman/web/index.html"
```

Open pull request `#412` to see the search change from the tour. The red warnings belong to the demo, which also plays through a failed GitHub refresh and a machine under load.

## Agents

Choose the agent, the model and the effort level for each task, or set defaults for each kind of job in **Settings → Models**. Sessions run on the accounts you add in setup or **Settings → Accounts**, on a subscription or [paying by API usage](docs/configuration.md#accounts). The status bar shows how much of each plan is used.

To run sessions, install [Claude Code](https://docs.anthropic.com/en/docs/claude-code), [Codex](https://github.com/openai/codex) or the [Antigravity CLI](https://antigravity.google/docs/cli/). Not every agent does everything yet.

| Feature | Claude Code | Codex | Google Antigravity |
| --- | --- | --- | --- |
| Tasks | Yes | Yes | Yes, with Gemini 4 Neon |
| A pull request's own session | Yes | Yes | No |
| Agent view | Yes | Yes | Yes |
| Terminal view | Yes | Yes | No |
| Converge | Yes | Yes | Yes |
| Chat and the coordinator | Yes | No | No |
| Payment | Subscription or API usage | Subscription or API usage | [Google subscription](docs/configuration.md#google-antigravity) |

The terminal view and the coordinator also need [zmx](https://github.com/neurosnap/zmx), which keeps terminals alive. Converge on Codex and Antigravity needs Node.js.

## Tasks and sessions

A **task** holds your prompt and everything that came of it: the conversation, the branch and the pull requests. If a look into slow search ends in one change to the API and another to the web app, you can follow both from the same card, and each of them leads back to it.

- **Start one** from a prompt, from issues you select in **Issues**, or from an answer in **Chat**. Run it now or save it for later.
- **Talk to it.** In **Agent view**, open a turn to inspect its commands and edits, approve a request with a button, and line up follow-ups in **Up next**. Switch to **Terminal** for the agent's own screen.
- **Find it again.** **Columns by** groups the cards by stage, category, creation date, or when you last opened them. Press `/` to search by prompt, last reply or pull request.
- **Keep what it made.** Reports, pictures and builds collect under **Artifacts** beside the session, and [most of them open right there](#branches-and-files).

## Pull requests

**Needs you** lists what waits for a decision: a question, a plan, a command to allow, or a pull request that is ready to merge. Open an item to answer it.

Beside it, the merge queue shows your open pull requests with their review, checks and merge state. By default, a reviewer's request for changes keeps a branch in **In progress** even when its checks are green. You can also use [local test results](docs/configuration.md#gate) or add [custom checks](docs/configuration.md#githubsteps).

| In an open pull request | What you can do |
| --- | --- |
| **Session** | Ask the agent that looks after this pull request, or have it fix something. |
| **Conversation** | Use `n` and `p` to move between open threads. Reply, react, resolve a thread or follow a comment to its line. |
| **Commits** | Step through the commits with their messages, checks and diffs. |
| **Checks** | Inspect individual jobs, open their logs and rerun a failed GitHub Actions job. |
| **Files changed** | Compare changes side by side or in one column, pictures, videos and PDFs included. Comment on a line, then approve or request changes. |

The buttons **Review**, **Fix**, **Converge**, **Rebase** and **Merge** hand the job to an agent. They come with Pullman's Claude Code plugin, so [set that up](docs/getting-started.md#pull-request-skills) first, or [name your own commands](docs/configuration.md#actions). [Converge on Codex or Google Antigravity](docs/getting-started.md#converge-with-codex-or-google-antigravity) works without the plugin. **Merge** stops when a check failed, a required review is missing or the branch has conflicts.

**Pull requests** and **Issues** search everything in the repository, open or closed, by any author. In an issue you can comment, change its labels and milestone, or close it. A project can also define a [**To review** tab](docs/configuration.md#review). Comments and reviews use the GitHub account signed in to `gh`.

### Chat, Converge and the coordinator

- **Chat** answers questions about your project. It reads the code, the board and the public web, and [changes nothing](docs/security.md#chat). **Turn into a task** hands an answer over to an agent.
- [**Converge**](plugin/skills/converge/SKILL.md) reviews a pull request, fixes what it finds, reviews again and runs the project's checks. If it needs a decision, its question waits in **Needs you**.
- The [**coordinator**](docs/configuration.md#coordinator) looks after the pull requests in **Coordinated**, asks for rebases and suggests a merge order. Move a card to **WIP** to keep it to yourself. It merges by itself only if you switch that on.

Converge and the coordinator start agent sessions, so [review outside contributions safely](docs/security.md#reviewing-outside-contributions) before you check out a contributor's branch.

## Branches and files

The **Branches** tab shows how far each branch has moved, what changed on it and which pull request it feeds.

- **Browse any branch.** Walk through its folders or go straight to a file. Search the code, jump to a definition, or use the outline to find your way.
- **Trace a line.** **Blame** shows which change last touched it, and why.
- **Open what an agent made.** Under [**Artifacts**](docs/getting-started.md#related-work-and-artifacts), pictures, videos, PDFs, web pages, Markdown and source code open over the whole window. Step through them with the arrows, or rest the pointer on one for a quick look.

## Several repositories

In the desktop app and with `python3 ~/pullman host`, each tab keeps its place, even if you leave a diff open to answer a question elsewhere. Switch **Needs you** between one repository and all of them, start a task in any of them, and pause one or all when you need the machine for yourself.

All repositories [share settings](docs/configuration.md#settings-every-repo-shares) such as the editor and the keyboard shortcuts. Choose the look and the models once for all of them, or differently for one. Permission prompts and coordinator merges stay with each repository. [More about the tabs](docs/getting-started.md#every-repo-on-one-page)

## Project settings

Pullman reads `.pullman.toml` from the main checkout. You can share that file with the project and keep [personal overrides](docs/configuration.md#where-the-file-lives) in `~/.config/pullman/`. [**Settings → Repository**](docs/configuration.md#edit-configuration-in-settings) edits the common settings in either file and shows the change before it saves.

For example, this adds a **Docs** step to each pull request card, using the result of an existing GitHub check named `Build documentation`.

```toml
[[github.steps]]
name = "Docs"
check = "Build documentation"
```

You can also configure [session commands and custom buttons](docs/configuration.md#actions), show [worktrees](docs/configuration.md#worktrees) and [build lanes](docs/configuration.md#pools), or [run a branch on a device or simulator](docs/configuration.md#appruns). A script that prints JSON can supply a [custom panel](docs/configuration.md#providers). The [example configuration](pullman/board.example.toml) lists everything.

## Trust and security

Pullman runs on your machine and listens on `127.0.0.1` only. There is no Pullman account and no telemetry. Keep the launch URL private and read a project's `.pullman.toml` before you start its board, because configured commands and agents run with your permissions. Read the [security model](docs/security.md) or [report a vulnerability privately](SECURITY.md).

## Contributing

[Explore the architecture](docs/architecture.md) or [run the tests](CONTRIBUTING.md#tests). The [contributor guide](CONTRIBUTING.md) covers setup, pull requests, and how to [record a fresh tour](CONTRIBUTING.md#refresh-the-readme-tour).

[Changelog](CHANGELOG.md) · [Code of Conduct](CODE_OF_CONDUCT.md) · [Apache License 2.0](LICENSE)
