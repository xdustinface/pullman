<h1 align="center">Pullman</h1>

<p align="center">
  <a href="https://github.com/xdustinface/pullman/actions/workflows/ci.yml"><img src="https://github.com/xdustinface/pullman/actions/workflows/ci.yml/badge.svg" alt="CI" /></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-Apache--2.0-blue.svg" alt="License: Apache-2.0" /></a>
  <img src="https://img.shields.io/badge/python-3.11%2B-blue.svg" alt="Python 3.11+" />
</p>

<p align="center"><strong>One page for everything your repo has in flight.</strong> A local ops board for a GitHub repo: the pull request queue, build lanes, worktrees, Claude sessions and the merge queue, side by side.</p>

Pullman runs on your own machine, next to your checkout. It reads your open pull requests with the GitHub CLI, watches the builds your machine is running, and keeps one long-lived Claude Code session per pull request that you can open, drive and hand commands to from the page. It is a single stdlib Python program with no dependencies to install, and every feature beyond the pull request queue is a config section you turn on when you want it.

<p align="center">
  <img src="assets/board.png" alt="The Pullman board for a demo repo: the header with the machine, the accounts and the coordinator, and the merge queue with its Needs you, Coordinated and WIP columns, beside the Issues and Work tabs" width="800" />
</p>

## Why Pullman

- **One overview, always on screen.** Which pull requests are ready to merge, which are still in progress and why, which builds hold a lane and which are waiting. The detail folds behind a click.
- **A session per pull request.** Review, Fix, Converge, Rebase and Merge type the command you configure into that pull request's own Claude session, so a review and the fix that follows share one conversation. The terminal opens in the page.
- **Work from a prompt.** Write a prompt, save it, and start it as a session when you are ready. A running session that waits on you is flagged.
- **Honest about what it knows.** A provider that failed, is still loading or is not configured is shown as exactly that, never as a guess. A stale reading carries its age.
- **Several boards, no crosstalk.** Each board is keyed by its `name`: sessions, state, cookie and temp files never touch another board's.
- **Nothing to install but Python.** The server, the page and the terminal run from the standard library and a few vendored files. No build step, no runtime dependencies.

## Quick start

You need Python 3.11 or newer, `git`, and the [GitHub CLI](https://cli.github.com/) logged in with `gh auth login`. Sessions also need [Claude Code](https://docs.anthropic.com/en/docs/claude-code), and [zmx](https://github.com/neurosnap/zmx) when they run in a terminal rather than the agent view. Pullman runs on macOS and Linux.

1. **Get Pullman.** Clone it anywhere:

   ```bash
   git clone https://github.com/xdustinface/pullman.git ~/pullman
   ```

2. **Configure your repo.** In your project's checkout, create `.pullman.toml`:

   ```toml
   name = "rocket"

   [github]
   repo = "acme/rocket"
   trunk = "main"
   ```

3. **Run it** from inside that checkout:

   ```bash
   python3 ~/pullman
   ```

   Pullman prints a URL with a token and opens it in your browser. The browser swaps the token for a cookie, so the plain URL keeps working in that browser while the board runs. The port comes from the board's name, so it stays the same across restarts. The token is new on every launch unless you set `PULLMAN_TOKEN`.

Prefer a `pullman` command on your `PATH`? Install the clone with `pipx install ~/pullman`, or link `~/pullman/bin/pullman` into a directory on your `PATH`. Full walkthrough: **[Getting started](docs/getting-started.md)**.

## How it works

```mermaid
flowchart LR
    subgraph sources[Your machine]
        gh[gh: pull requests and checks]
        git[git: worktrees]
        fs[lane files, gate records, ps]
        cmd[your scripts]
    end
    sources --> providers[Providers, each cached and refreshed in the background]
    providers --> snapshot[One snapshot]
    snapshot --> page[The page, polling every 2 seconds]
    page -- actions --> server[Loopback server]
    server --> zmx[zmx sessions running Claude or Codex]
    zmx -- terminal stream --> page
```

The board is a small HTTP server bound to `127.0.0.1`. Each config section turns on a provider: GitHub, worktrees, build lanes, processes, app runs and so on. Each provider reads its source on its own schedule, off the request path, and the board joins their readings into one snapshot that the page polls. A slow source such as `gh pr list` is served from cache with its age shown.

Sessions live in [zmx](https://github.com/neurosnap/zmx), so they outlive the board and the browser tab. The page attaches to one through a terminal (xterm.js) that streams over the same server. Everything the board must keep, such as saved prompts, conversation ids and review verdicts, sits in its state directory, `~/.local/state/pullman/<name>`.

More in [Architecture](docs/architecture.md).

## Features

Every feature but the core is a config section. A feature whose section is absent is not drawn at all: no panel, no button, and its routes refuse.

| Feature | What you get | Section |
|---------|--------------|---------|
| Merge queue | Open pull requests sorted into Review and In progress, with their checks, distance from trunk, conflicts and staleness | `[github]` |
| Pull requests | Every author's pull requests, open, merged or closed, a page at a time, filtered by author, review, checks, label and drafts | `[github]` |
| Pull request view | The PR's details, checks, commits and its session terminal, plus the buttons below | `[github]` |
| Session buttons | Review, Fix, Converge, Rebase, Merge and buttons of your own, each typing a command into the PR's session | `[actions]` |
| Work | Saved prompts that start as sessions, with an optional prefix such as a planning command | `[work]` |
| Ask | One standing session for quick questions about the repo | always on |
| To review | The pull requests waiting on your review, from a command of your own | `[review]` |
| Worktrees | Which worktrees exist and whether each is dirty | `[worktrees]` |
| Gate | A Run gate button and verdicts read from local gate records | `[gate]` |
| Build lanes | A counting semaphore's lanes, their holders and the wait queue, reorderable when your lane script supports it | `[[pools]]` |
| Leases | One device per holder, such as simulators, with leaked leases flagged | `[[pools]]` |
| Builds outside the lanes | Compilers and build daemons found in the process table, and an alarm when they overload the machine | `[processes]` |
| App runs | A Run button that builds a pull request onto a phone, simulator or desktop, with a live log | `[appruns]` |
| Accounts | Several Claude and Codex accounts with one of each in use, added by signing in from the page, every limit your providers report, and an offer to switch before one runs out | always on |
| Red trunk | A band when trunk is broken, and optionally a lead session that fixes it | `[trunk_red]` |
| Coordinator | One always-running session that steers every open pull request towards merge | `[coordinator]` |
| Custom panels | Any command that prints JSON becomes a panel | `[[providers]]` |

The page also has keyboard shortcuts (`Cmd+K` or `Ctrl+K` asks a question, `Cmd+N` or `Ctrl+N` writes a new prompt) and a Settings screen with themes, a day and night mode, rebindable shortcuts and the default model for new sessions. On macOS and Linux, `pullman app build` wraps the board in a native app, one per project.

## Configure

Pullman reads `.pullman.toml` at the root of your checkout. A repo that should not hold the file can keep it in `~/.config/pullman/<repo>.toml` instead, named after the main checkout's directory. Every key and its default is in [`pullman/board.example.toml`](pullman/board.example.toml). As shipped it turns on one thing, the merge queue. Uncomment a section to turn its feature on, or set `enabled = false` in it to turn it off again without deleting it.

```toml
name = "rocket"

[github]
repo = "acme/rocket"
trunk = "main"

[worktrees]

[actions]
review = "/check {pr}"
rebase = "/rebase {base}"

[claude]
permission_mode = "acceptEdits"
```

See [Configuration](docs/configuration.md) for every section.

## The Claude Code plugin

Pullman ships the skills its buttons and its New dialog type as a Claude Code plugin. Each skill in `plugin/skills/` runs as `/pullman:<name>`. Install it from your clone:

```bash
claude plugin marketplace add ~/pullman
claude plugin install pullman@pullman
```

Its skills are namespaced, so they never clash with your own. Point the buttons at them with the `pullman` preset, and new work at `/pullman:pr`:

```toml
[actions]
preset = "pullman"

[work]
prefix = "/pullman:pr "
```

`pullman init` writes these lines when the plugin is installed, so new work goes through the plugin's `pr` skill. `pullman doctor` warns when the preset is there and the plugin is not.

The skills read the project's trunk and gate with `pullman context --json`, so they need a `pullman` command on your `PATH` (`pipx install ~/pullman` or the `bin/pullman` link above).

The install is a copy. After you pull a new Pullman, run `claude plugin marketplace update pullman` and `claude plugin update pullman@pullman`.

### The pull request skill in Codex

In a Pullman checkout, Codex discovers the pull request skill through `.agents/skills/pr`. Type `$pr` in a Codex session to use it.

One `[work] prefix` serves both agents, and Pullman only swaps its leading `/` for `$` in a Codex session. So `"/pullman:pr "` reaches the skill in Claude but not in Codex, and `"/pr "` reaches it in Codex but not in Claude, where the plugin ships only `/pullman:pr`. Set `"/pr "` only on a board whose work sessions all run Codex.

To use the skill in other repositories, link the clone's `.agents/skills/pr` directory at `~/.agents/skills/pr`. The skill needs the `pullman` command on your PATH.

## Security

The board can start builds and type into Claude sessions that act with your permissions, so it is guarded as a privileged local surface. It listens on loopback only, checks the `Host` header, needs a per-launch token or the cookie made from it on every request, refuses cross-origin writes, and serves the page under a strict Content-Security-Policy. Claude sessions start with Claude's normal permission prompts unless you turn them off. See the [Security model](docs/security.md).

## Contributing

Pullman is plain Python with a classic-script page, so there is nothing to build. Run the tests with `bash tests/run.sh` (or `pytest tests`), and the same checks CI runs with `pre-commit run --all-files --hook-stage pre-push`. Questions are answered in the [FAQ](docs/faq.md).

## License

[Apache-2.0](LICENSE)
