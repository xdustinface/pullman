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
  <a href="#work-and-agent-sessions">Work</a> ·
  <a href="#the-merge-queue">Merge queue</a> ·
  <a href="docs/configuration.md">Configuration</a> ·
  <a href="docs/faq.md">FAQ</a> ·
  <a href="CONTRIBUTING.md">Contribute</a>
</p>

Pullman coordinates coding agents working on the same GitHub repository. It runs locally alongside your checkout and connects each task to its agent session, Git branch, and pull requests.

Suppose you’re investigating why search is slow. You start with a question on the **Work** board. The investigation leads to two changes, one to paginate the API and another to update the client. Both pull requests appear on the original card, alongside the conversation that explains why you needed them.

In the **Merge queue**, each change has its own review, checks, and discussion. You can work through them yourself or ask an agent to review and fix a branch. An optional coordinator follows the queue as a whole, requests rebases when branches conflict, and suggests which changes to merge first.

![Pullman opens a search pagination PR, shows the review conversation, checks and Rust diff, then switches to the Work tab.](assets/tour.gif)

<p align="center">
  <em>The demo shows a pull request for paginated search, its checks and the patch, then the Work board.</em>
  <a href="assets/board.png">View still image</a>
</p>

## Quick start

On **macOS or Linux**, use Python 3.11+, Git, and the [GitHub CLI](https://cli.github.com/). The board uses the Python standard library. You can browse issues and review pull requests without installing an agent.

Run these commands from a **trusted project checkout**. If the project already has a Pullman config, read it and the scripts it calls before starting the board. Some commands run on refresh. See [Reviewing outside contributions](docs/security.md#reviewing-outside-contributions) before checking out someone else's changes.

```bash
git clone https://github.com/xdustinface/pullman.git ~/pullman
python3 ~/pullman
```

The first time, Pullman opens a short setup in your browser. It connects GitHub, lets you pick your repositories, finds or makes their checkouts, and offers to add a Claude or Codex account. It saves your settings under `~/.config/pullman/` and then opens the board. If the project already has a Pullman config, the board opens right away. To add a repository later, run `python3 ~/pullman setup`.

Choose **Merge queue** and open a pull request to see its checks. Press `Ctrl+C` in the terminal to stop the board.

To try the demo after cloning, open `~/pullman/pullman/web/index.html` in your browser and append `?fixture=1` to the address. The demo uses fictional data and works without a server or GitHub login.

For agent setup, see [Sessions](docs/getting-started.md#sessions) and [Pull request skills](docs/getting-started.md#pull-request-skills). The available actions depend on the agent and installed skills. There’s also an optional [desktop app](docs/getting-started.md#the-desktop-app).

## Issues and pull requests

The **Issues** tab shows which issues have work under way, which already have a pull request, and which are still open for someone to pick up. Group them by milestone, area, or priority. You can select several issues to update their labels, move them to a milestone, or add them to **Work** for later. Related issues can share one card and session, or you can create a separate card for each.

The **Pull requests** tab lets you search across all authors, including merged and closed pull requests. Filter by author, label, draft status, review, or checks. A project can also define a [**To review** tab](docs/configuration.md#review) with its own rules for what belongs on your review list.

From an open pull request you can read the discussion, browse commits, compare files side by side or in a unified diff, and follow a review thread to the line it refers to. You can reply, resolve a thread, submit a review, or rerun a failed GitHub Actions job. Pullman uses the GitHub account signed in to `gh` for these actions.

## Work and agent sessions

**Work** keeps saved prompts and running sessions on the same board. Open a card to continue the conversation, answer a question, or inspect a command the agent wants to run. Sessions can open in an embedded terminal or in a conversation view with questions and approvals inline.

**Columns by** changes how the board groups your cards.

| View | What it shows |
| --- | --- |
| **Stage** | Planning, building, review, and merged work, with separate columns for research and unstarted tasks |
| **Category** | Columns you name and describe, such as API, mobile, or documentation. Drag cards between them as the work changes. |
| **Created** | Tasks grouped by when you added them |
| **Last opened** | Recent conversations, including older tasks you’ve just returned to |

Under **Cards show**, choose how much detail belongs on the board. A title and the last reply may be enough for research. For implementation work, you might also want the branch, linked pull requests, model, and the number of files the agent edited.

## The merge queue

A queue card shows review status, checks, and whether the branch can merge cleanly. Those are separate questions. A change can pass CI while a reviewer is still waiting for a fix. Open **Checks** for individual jobs and links to their logs.

By default, Pullman uses GitHub checks on the current commit to sort changes into **Review** and **In progress**. A request for changes keeps a pull request in progress even when all its checks pass. A project can instead use [local test results](docs/configuration.md#gate), or add its own [steps](docs/configuration.md#githubsteps) to each card.

### Converge

[Converge](plugin/skills/converge/SKILL.md) is a review workflow for a single pull request. It runs in its own session so the agent that wrote the change can move on to other work. It reviews the branch, addresses findings, and reviews the updated code. Once the review passes, it runs the project’s checks. If it runs out of review cycles or needs a decision, the session reports what’s left to resolve.

### Coordinator

The optional [coordinator](docs/configuration.md#coordinator) follows several pull requests at once. The **Coordinated** column shows which ones it looks after. It can start Converge, ask a branch’s session to rebase after a conflict, and arrange another review of the rebased code. Move a card to **WIP** to leave it out of future passes.

The coordinator’s briefing lists what it did, what it needs from you, and which changes it suggests merging first. You can answer a question once or keep the answer as a standing instruction for similar cases. Automatic merging is off by default. When enabled, the coordinator merges one pull request at a time.

## Project settings

Pullman reads `.pullman.toml` from the main checkout. You can share that file with the project and keep [personal overrides](docs/configuration.md#where-the-file-lives) in `~/.config/pullman/`. Themes, keyboard shortcuts, and the default model are available in **Settings**.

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

Try the demo, [explore the architecture](docs/architecture.md), or [run the tests](CONTRIBUTING.md#tests). The [contributor guide](CONTRIBUTING.md) covers setup, pull requests, and how to [record a fresh tour](CONTRIBUTING.md#refresh-the-readme-tour).

[Changelog](CHANGELOG.md) · [Code of Conduct](CODE_OF_CONDUCT.md) · [Apache License 2.0](LICENSE)
