# Contributing to Pullman

Thanks for your interest in Pullman. This guide covers the local setup, the checks a change has to pass and the rules the code follows.

By taking part you agree to the [Code of Conduct](CODE_OF_CONDUCT.md). Report a security problem privately as [SECURITY.md](SECURITY.md) describes, never in a public issue.

## Prerequisites

- Python 3.11 or newer. Pullman uses the standard library only, so there is nothing to install for it to run, except Node.js for Converge on Codex or Antigravity.
- `git` and the [GitHub CLI](https://cli.github.com/) (`gh`).
- Node.js 22 or newer. The tests run the page's JavaScript under node.
- [zmx](https://github.com/neurosnap/zmx) for the tests that drive a real session backend (`tests/board-backends-test.sh` and `tests/board-two-boards-test.sh`).
- [Codex](https://github.com/openai/codex) (`npm install -g @openai/codex`) for the test that checks the agent driver's fixtures against its schema.
- [pre-commit](https://pre-commit.com/) for the lint hooks.

## Setup

Clone the repository, then install the hooks from inside the clone:

```sh
pre-commit install --hook-type pre-commit --hook-type pre-push
```

To run the board from the clone, start it from inside the checkout of the project it should watch:

```sh
cd ~/src/rocket
python3 ~/src/pullman            # the clone's root __main__.py
~/src/pullman/bin/pullman        # the launcher, also through a symlink
```

`python3 -m pip install -e .` installs the `pullman` command from the clone, and `python3 -m pullman` then works from anywhere. The board reads the project's `.pullman.toml`, or `~/.config/pullman/<repo>.toml` for a project that keeps no file of its own. [`pullman/board.example.toml`](pullman/board.example.toml) lists every key.

Opened straight from disk, the page shows made-up demo data and needs no server. `?fixture=1` on a served page's URL does the same. Open it from disk to see the demo's changed pictures. They are `data:` URLs, which the Content-Security-Policy of a served page blocks.

### Refresh the README tour

With [uv](https://docs.astral.sh/uv/) and Google Chrome installed, run this from the Pullman clone.

```sh
uv run scripts/record-readme.py
```

The script opens the app in a headless Chrome and shows the sample repositories of [the website](website/README.md#updating-the-screens). No GitHub login, agent, or running board is needed. uv installs the recording tools in an isolated environment.

Open [the still](assets/board.png) and [the loop](assets/tour.gif) before committing them. Follow the pointer from the merge queue to pull request #412 and its diff, on to the task that wrote it in the agent view and in the terminal, and over to the tasks of another repository. If a control moves, update the selectors and hold times in `TOUR` and run the same command again.

For a video you can share separately, convert the recorded GIF with FFmpeg.

```sh
ffmpeg -i assets/tour.gif -vf "fps=30,crop=trunc(iw/2)*2:trunc(ih/2)*2,format=yuv420p" -c:v libx264 -crf 16 -movflags +faststart tour.mp4
```

### Running a pull request on your own board

**Only use Run on branches you trust.** Pullman's runner fetches the latest pull request head when you press Run. Even the startup check imports and executes that code as you. Stop restores the board's launch code but cannot undo changes the pull request made to your files. See [Reviewing outside contributions](docs/security.md#reviewing-outside-contributions).

A board for Pullman's own repo can run a pull request's code: Run on the card restarts that board in place on the pull request's head, and Stop puts it back on the code it was launched with. The board keeps its process, port and token, so the app window and the open page carry on, and the page reloads on the new code. Add this to the board's config, such as `~/.config/pullman/pullman.toml`:

```toml
[appruns]
runner = "scripts/run-board.sh"

[appruns.lanes.board]
label = "This board"
devices = [{ id = "board", name = "This board" }]
```

The runner checks the head out in `.claude/worktrees/run-board` and asks the board to restart there with `pullman restart --from <worktree>`. Before restarting, the board test-runs the new code by having it read the config, and refuses code that fails. It also refuses a head too old to hold `pullman restart`, which could never put the board back, so rebase such a pull request first. A pull request that crashes later shows the app's "board stopped" message, and opening the app again starts it on its launch code. `pullman restart` with no `--from` goes back by hand, and is also how to reload a board after pulling.

## Tests

The tests are the shell scripts `tests/board*-test.sh`. Each one sources `tests/lib.sh`, which sets up a temporary `HOME`, state directory and temp directory, and a fake `zmx`. Your real `codex` and `claude` are taken off `PATH`. These precautions keep the suite from disturbing your boards, sessions and agent logins. A pull request can change the test harness itself.

```sh
bash tests/run.sh                      # every script
bash tests/run.sh board-routes-test.sh # one script
pytest tests                           # the same scripts as pytest cases
pytest tests -k routes                 # select by name
```

A missing tool such as `node`, `zmx` or `codex` makes a check skip. `PULLMAN_TEST_STRICT=1` turns a skip into a failure. GitHub runs the full strict suite on pull requests and pushes to main. To do the same locally, use `pytest tests` or `pre-commit run tests --all-files --hook-stage manual`.

The whole suite loads a machine heavily, so `bash tests/run.sh` with no script named takes one of three slots shared by every worktree of the clone. A fourth whole-suite run waits and says whose runs it waits for. A killed run frees its slot at once. `SLOTS` in `tests/suite_lock.py` sets the number.

When `pullman-lane` is built, in this worktree's or the main checkout's `pullman/host/target/release`, or named by `PULLMAN_LANE_BINARY`, a whole-suite run first queues for a lane of the machine's `test` pool with [`pullman lane run --supersede`](docs/configuration.md#running-a-command-in-a-lane-pullman-lane), and takes a slot inside it. A waiting run then leaves the queue with exit 71 when a newer run of the same worktree arrives, or when the worktree's `HEAD` moves, which stops that run. `tests/run.sh` never compiles `pullman-lane`, and says on its first line which of the two the suite runs through. `pullman host` or `pullman lane status` in the main checkout builds it.

A whole strict run that passes on a clean worktree records its tree. A later whole-suite run of the same tree, in any worktree of the clone, skips itself and names the earlier run, so a repeated check of the same commit can reuse the result. A tree with uncommitted or untracked changes always runs. `PULLMAN_TEST_FORCE=1` runs it anyway.

### Checking for private names

On a trusted checkout, maintainers can check tracked paths and file contents against a list of private names. Keep the file outside the checkout, with one literal term per line. Matching ignores case and skips blank lines. Keep the terms and any matching paths out of public reports.

```sh
(
  terms=$(cat /path/to/private-terms) &&
    LEAK_DENYLIST="$terms" bash tests/board-names-test.sh
)
```

Without `LEAK_DENYLIST` the test exercises the check on fictional data only. The [Leak check workflow](.github/workflows/leak-check.yml) skips its private list when the secret is unavailable, including on fork pull requests.

## Lint

pre-commit runs `ruff check`, `ruff format --check` and `shellcheck` on commit and push. Pushes also check the changelog. Run the fast checks across the whole tree before your last commit and test the code you changed locally.

```sh
pre-commit run --all-files --hook-stage pre-push
```

## How the code is put together

- **Standard library only.** Pullman has no runtime dependencies. Do not add one. Converge on Codex or Antigravity is the one exception: it runs the plugin's `loop.js` under Node.js, so one loop serves every provider. Everything else works without Node.js, and starting that Converge without it is refused with a message saying so.
- **Relative imports.** The package imports itself with relative imports only, so it runs the same from the clone and from an install.
- **Package data.** Files the code reads at run time (`web/`, `prompts/`, `shell/`, `attach-session.sh`, `board.example.toml`) sit inside the `pullman` package and are listed as package data in `pyproject.toml`. A new file of that kind needs an entry there too.
- **No build step for the page.** The page is `pullman/web/index.html` (markup only), `pullman/web/board.css` and classic scripts in `pullman/web/js/`, loaded in order by plain `<script src>` tags. Their top-level names are globals shared across the files. `web/js/fixture.js` loads only with `?fixture=1` or from disk.
- **Content-Security-Policy.** The server sends `script-src 'self'`. So no inline `<script>` and no `on…=` attribute, in the markup or in HTML the scripts build. Escape any text that comes from GitHub or from a session before it reaches the page.
- **Every feature is optional.** A feature whose config section is absent is not drawn and runs no command.
- **Tests go through the public surface.** A page test loads `pullman/web/js/*.js` through `tests/fixtures/load-page.js` and stubs a page name by assigning to it, never by redeclaring it.

## The Claude Code plugin

The skills the board's buttons type live in `plugin/`, one per directory as `plugin/skills/<name>/SKILL.md`. `plugin/.claude-plugin/plugin.json` is the plugin's manifest, and `.claude-plugin/marketplace.json` at the repository root lists it, so a clone is its own marketplace.

- A skill reads the board's settings, such as the trunk and the gate command, from `pullman context --json`. It never hard-codes a project's branch, gate or paths.
- `${CLAUDE_PLUGIN_ROOT}` is replaced in a skill's text, but it is not set in the shell the Bash tool runs. A helper script goes in `plugin/bin/`, which is on that shell's `PATH` while the plugin is enabled.
- To try a change, start a session with the plugin loaded from the clone: `claude --plugin-dir plugin`. A plugin installed from a clone is read from that clone, so an edit there shows in the next session or after `/reload-plugins`. One installed from a git host is a copy.
- `plugin.json` carries the same version as `pyproject.toml`. `tests/board-plugin-test.sh` checks that, the manifests and every skill's frontmatter.

## Commits and pull requests

- One topic per pull request, on its own branch.
- Commit messages, branch names and pull request titles use [Conventional Commits](https://www.conventionalcommits.org/) with one of these types: `build`, `chore`, `ci`, `docs`, `feat`, `fix`, `refactor`, `test`. A check enforces the type on the pull request title.
- Keep the subject at about 50 characters and never over 72. Say what the change does, and leave the how and why for the body.
- Describe a change a user would notice in a `- ` line under the `## Changelog` heading of the pull request's description. Don't edit [CHANGELOG.md](CHANGELOG.md): it is written from those lines when a release is cut, and a pre-push hook fails any other branch that touches it.
- Agents must leave outside pull requests for the repository owner unless the owner explicitly authorizes merging that specific pull request at its current commit. A new commit requires fresh permission. See [Merge authority](AGENTS.md#merge-authority).
- Pull requests are squash-merged, so the title becomes the commit on `main`.

## License

Pullman is licensed under the [Apache License 2.0](LICENSE). A contribution you submit is licensed under the same terms, as section 5 of the license describes.
