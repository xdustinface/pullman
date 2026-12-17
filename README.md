<p align="center">
  <img src="pullman/shell/tauri/icons/128x128.png" width="88" height="88" alt="">
</p>

<h1 align="center">Pullman</h1>

<p align="center">
  <strong>See which pull requests need you and which can keep moving.</strong><br>
  A local board for GitHub pull requests, builds, and coding agents.
</p>

<p align="center">
  <a href="https://github.com/xdustinface/pullman/actions/workflows/ci.yml"><img src="https://github.com/xdustinface/pullman/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
  <a href="pyproject.toml"><img src="https://img.shields.io/badge/Python-3.11%2B-3776ab" alt="Python 3.11+"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-Apache_2.0-288564" alt="Apache 2.0 license"></a>
</p>

<p align="center">
  <a href="#quick-start"><strong>Quick start</strong></a> ·
  <a href="docs/configuration.md">Configuration</a> ·
  <a href="docs/faq.md">FAQ</a> ·
  <a href="CONTRIBUTING.md">Contribute</a>
</p>

![Pullman opens a search pagination PR, shows the review conversation, checks and Rust diff, then switches to the Work tab.](assets/tour.gif)

<p align="center">
  <em>Demo repository with the optional coordinator and local checks enabled.</em>
  <a href="assets/board.png">View still image</a>
</p>

## One board per repository

In the demo, **#405** is waiting on a decision. Should the old settings URL redirect? **#412** already has approval and passing checks. Pullman puts the question beside the work it blocks, so you can answer it without searching through terminals.

- **Review a change.** Open a card to read the discussion, inspect a failing check, or comment on a line in the diff.
- **Pick up a session.** Start work from a prompt, then return to the Claude Code or Codex conversation when it needs an answer.
- **See what’s running locally.** Find the worktree behind a branch, see which build holds a lane, and check what’s waiting to run.

## Quick start

On **macOS or Linux**, use Python 3.11+, Git, and the [GitHub CLI](https://cli.github.com/) signed in with `gh auth login`. The board uses the Python standard library. Agents are optional.

From inside the **project you want to watch**, run the following commands. If the project already has a Pullman config, skip the `init` line.

```bash
git clone https://github.com/xdustinface/pullman.git ~/pullman
python3 ~/pullman init --personal
python3 ~/pullman
```

Pullman detects the repository and default branch, saves your settings under `~/.config/pullman/`, and opens the board in your browser. Choose **Merge queue** and open a pull request to see its checks. Press `Ctrl+C` in the terminal to stop the board.

**Just exploring?** After cloning, open `~/pullman/pullman/web/index.html` in your browser and append `?fixture=1` to the address. The demo uses fictional data and works without a server or GitHub login.

## Make it yours

Start with the GitHub queue. Add sections to your TOML file and restart the board when you want more. An empty `[worktrees]` section is enough to show local checkouts and uncommitted changes.

| When you want to… | Start here |
| --- | --- |
| Share project settings and keep personal overrides | [Configuration](docs/configuration.md#where-the-file-lives) · [Example TOML](pullman/board.example.toml) |
| Run Claude Code or Codex and answer prompts in the browser | [Sessions](docs/getting-started.md#sessions) · [Pull request skills](docs/getting-started.md#pull-request-skills) |
| See local test results and manage build capacity | [Local gates](docs/configuration.md#gate) · [Build lanes and leases](docs/configuration.md#pools) |
| Coordinate reviews across open pull requests | [Coordinator](docs/configuration.md#coordinator) |
| Open a dedicated window for each project | [Desktop app](docs/getting-started.md#the-desktop-app) |

## Trust and security

Pullman listens on `127.0.0.1`. Keep the launch URL private and read a project’s `.pullman.toml` before starting its board. Configured commands and agents run with your permissions. Read the [security model](docs/security.md) or [report a vulnerability privately](SECURITY.md).

## Contributing

Try the demo, [explore the architecture](docs/architecture.md), or [run the tests](CONTRIBUTING.md#tests). The [contributor guide](CONTRIBUTING.md) covers setup, pull requests, and how to [record a fresh tour](CONTRIBUTING.md#refresh-the-readme-tour).

[Changelog](CHANGELOG.md) · [Code of Conduct](CODE_OF_CONDUCT.md) · [Apache License 2.0](LICENSE)
