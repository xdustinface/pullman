<p align="center">
  <img src="pullman/shell/tauri/icons/128x128.png" width="88" height="88" alt="">
</p>

<h1 align="center">Pullman</h1>

<p align="center">
  <a href="https://github.com/xdustinface/pullman/actions/workflows/ci.yml"><img src="https://github.com/xdustinface/pullman/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
  <a href="pyproject.toml"><img src="https://img.shields.io/badge/Python-3.11%2B-3776ab" alt="Python 3.11+"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-Apache_2.0-288564" alt="Apache 2.0 license"></a>
</p>

<p align="center">
  <a href="#quick-start"><strong>Quick start</strong></a> ·
  <a href="#tasks-and-agent-sessions">Agent sessions</a> ·
  <a href="#the-merge-queue">Merge queue</a> ·
  <a href="#multiple-repositories">Multiple repositories</a> ·
  <a href="docs/configuration.md">Configuration</a> ·
  <a href="CONTRIBUTING.md">Contribute</a>
</p>

Pullman is a local dashboard for GitHub pull requests, Claude Code, and Codex. See which branches are ready for review, answer an agent’s question, and open the conversation that led to a change.

Each repository gets its own board. If you work across several, **Needs you** can collect questions, approvals, and pull requests ready to merge from all of them.

![Pullman opens PR #412 from the merge queue, follows the conversation and checks, browses changed files, shows a Rust diff, and switches to Tasks.](assets/tour.gif)

<p align="center">
  <em>From the merge queue to the code behind paginated search.</em><br>
  <a href="assets/board.png">View a still image</a> ·
  <a href="#try-the-demo">Try the demo locally</a> ·
  <a href="https://pullman.dustinface.me">Website</a>
</p>

## Quick start

**[Desktop downloads](https://github.com/xdustinface/pullman/releases)** · [Installation and updates](docs/getting-started.md#the-desktop-app)

Choose the latest stable release or the experimental **Nightly** prerelease. Desktop builds include Python. Look for the Apple silicon DMG or Linux x86-64 AppImage under **Assets**. If no desktop build is published yet, use the source instructions below.

### Run from source

On **macOS or Linux**, you need **Python 3.11+** and **Git**. The board runs from the clone with the Python standard library.

```bash
git clone https://github.com/xdustinface/pullman.git ~/pullman
```

### Try the demo

Explore a fictional repository in your browser without a server, a GitHub login, or a coding agent.

```bash
python3 -m webbrowser "file://$HOME/pullman/pullman/web/index.html?fixture=1"
```

Open PR `#412` in the **Merge queue** to see the search pagination change from the tour. Under **Files changed**, switch between a unified and a split diff. The demo enables optional features so you can try them before configuring your board.

### Connect a GitHub repository

Install the [GitHub CLI](https://cli.github.com/). Choose a **trusted checkout** and review its `.pullman.toml` and any scripts it calls before starting a board. Some commands run on refresh.

```bash
python3 ~/pullman setup
```

1. Sign in to GitHub if prompted, then choose your repositories and checkout folders. Pullman can clone a repository for you.
2. Add a Claude Code, Codex, or Google Antigravity account, or choose **Continue without one** to browse issues and review pull requests.
3. Open your board and select a pull request to see its conversation, checks, and changed files.

Setup saves personal settings under `~/.config/pullman/`. To reopen a board, run `python3 ~/pullman` from inside that project’s checkout. Press `Ctrl+C` in the terminal to stop the board.

[Getting started](docs/getting-started.md) · [Install the `pullman` command](docs/getting-started.md#install) · [Desktop app](docs/getting-started.md#the-desktop-app) · [FAQ](docs/faq.md)

## Tasks and agent sessions

A **Task** card links your original prompt to the conversation and the pull requests it produced. If an investigation into slow search leads to separate API and client changes, you can follow both branches from the same card.

- **Start from an issue.** Select issues in **Issues** and add them to **Tasks**. Give each its own card or group related issues into one conversation. You can also save a new prompt for later.
- **Pick up a conversation.** In **Agent view**, read your messages and the agent’s answers. Expand a turn to inspect commands and edits, approve a request inline, or add a follow-up to **Up next**.
- **Find a task again.** Use **Columns by** to group cards by stage, category, creation date, or when you last opened them. Press `/` in **Tasks** to search by prompt, last reply, or pull request.

For [agent sessions](docs/getting-started.md#sessions), install the Claude Code or Codex CLI and add an account in setup or **Settings → Accounts**, on a subscription or [paying by API usage](docs/configuration.md#accounts). Pullman uses accounts you add there. The status bar shows the active account and its usage limits. Only the embedded terminal requires [zmx](https://github.com/neurosnap/zmx).

For **Gemini 4 Neon**, install [Antigravity CLI](https://antigravity.google/docs/cli/), link your Google subscription in **Settings → Accounts**, then choose **Gemini 4 Neon** when you create a task card. [Google setup and limits](docs/configuration.md#google-antigravity)

## The merge queue

**Needs you** shows where work is waiting for a decision. Open an item to answer a session’s question, inspect a command awaiting approval, or review a pull request that’s ready to merge.

Each pull request card tracks review, checks, and merge conflicts separately. By default, a reviewer’s request for changes keeps a branch in **In progress** even when CI is green. You can also use [local test results](docs/configuration.md#gate) or add [custom checks](docs/configuration.md#githubsteps).

### Review a change

The **Pull requests** tab lets you search open, merged, and closed pull requests across all authors. A project can also define a [**To review** tab](docs/configuration.md#review).

| In an open pull request | What you can do |
| --- | --- |
| **Conversation** | Use `n` and `p` to move between open threads. Follow a comment to the line it refers to, reply, or resolve it. |
| **Checks** | Inspect individual jobs, open their logs, and rerun a failed GitHub Actions job. |
| **Files changed** | Compare changes side by side or in one column, pictures, videos and PDFs included. For a large diff, choose **Show it** to reveal the patch. |

Reviews and replies use the GitHub account signed in to `gh`.

### Optional automation

[**Converge**](plugin/skills/converge/SKILL.md) reviews one branch in a separate agent session, fixes findings, and runs the project’s checks. If it needs a decision, you can return to the question from **Needs you**. See [pull request skills](docs/getting-started.md#pull-request-skills) for setup.

The [**coordinator**](docs/configuration.md#coordinator) follows the branches in **Coordinated**, requests rebases, and suggests a merge order. Move a card to **WIP** to leave it out of future passes. Automatic merging is off by default. The coordinator can still start sessions, so [review outside contributions safely](docs/security.md#reviewing-outside-contributions) before checking out a contributor’s branch.

## Multiple repositories

The optional [multi-repository host](docs/getting-started.md#every-repo-on-one-page) puts your boards in one window. This preview needs **Rust** and a Pullman clone. It builds on first use and starts the boards shown on the tab bar.

```bash
python3 ~/pullman host
```

Drag tabs to reorder repositories. Each tab keeps your place, even if you leave a diff open while you answer a question elsewhere. Switch **Needs you** between the current repository and all repositories, or choose a destination repo when creating a new task.

The host [shares settings](docs/configuration.md#settings-every-repo-shares) such as the default model and effort, editor, and keyboard shortcuts. Set your appearance and model defaults across repos or override them per board. Permissions and coordinator merges stay local to each board.

## Project settings

Pullman reads `.pullman.toml` from the main checkout. You can share that file with the project and keep [personal overrides](docs/configuration.md#where-the-file-lives) in `~/.config/pullman/`.

For example, this adds a **Docs** step to each pull request card, using the result of an existing GitHub check named `Build documentation`.

```toml
[[github.steps]]
name = "Docs"
check = "Build documentation"
```

You can also configure [session commands and custom buttons](docs/configuration.md#actions), show [worktrees](docs/configuration.md#worktrees) and [build lanes](docs/configuration.md#pools), or [run a branch on a device or simulator](docs/configuration.md#appruns). A script that prints JSON can supply a [custom panel](docs/configuration.md#providers).

See the [example configuration](pullman/board.example.toml) for the full list.

## Trust and security

Pullman listens on `127.0.0.1`. Keep the launch URL private and read a project’s `.pullman.toml` before starting its board. Configured commands and agents run with your permissions. Read the [security model](docs/security.md) or [report a vulnerability privately](SECURITY.md).

## Contributing

[Explore the architecture](docs/architecture.md) or [run the tests](CONTRIBUTING.md#tests). The [contributor guide](CONTRIBUTING.md) covers setup, pull requests, and how to [record a fresh tour](CONTRIBUTING.md#refresh-the-readme-tour).

[Changelog](CHANGELOG.md) · [Code of Conduct](CODE_OF_CONDUCT.md) · [Apache License 2.0](LICENSE)
