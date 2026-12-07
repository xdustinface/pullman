# Pullman: project instructions

Pullman is a local ops board for a GitHub repo: build lanes, the PR queue, worktrees, Claude sessions and the merge queue in one page. It is stdlib Python with no runtime dependencies, in the `pullman` package (distribution `pullman-board` in `pyproject.toml`, console script `pullman`). Run it from inside a project checkout with `python3 ~/GIT/pullman` (the root `__main__.py`), `bin/pullman` or `python3 -m pullman`, which reads the main checkout's `.pullman.toml` with the personal `~/.config/pullman/<name>.toml` merged over it, or `~/.config/pullman/<repo>.toml` alone for a repo that holds no file of its own (see `pullman/board.example.toml`). One board runs per project repo, never one board across repos.

## Working here

- **Push and open PRs freely on this repo**, overriding the global "never push without asking" rule.
- **Merge your own PRs once they are done, without asking**: nothing outstanding and the tests pass on the tree it would merge into. Squash-merge with `gh pr merge --squash`.
- One branch and one PR per issue, each in its own worktree under `.claude/worktrees/`.
- Conventional-commit types (`build chore ci docs feat fix refactor test`) as commit prefix, branch prefix and PR title.
- The code imports itself with relative imports only, so it runs the same from the clone and from an install. Files the code reads at run time (`web/`, `prompts/`, `shell/`, `attach-session.sh`, `board.example.toml`) sit inside the package and are listed as package data.
- The page is `pullman/web/index.html` (markup only), `pullman/web/board.css` and classic scripts in `pullman/web/js/`, loaded in order by plain `<script src>` tags with no build step. Their top-level names are shared globals across the files. `web/js/fixture.js` loads only with `?fixture=1`, and the page opens from disk that way. The server sends a Content-Security-Policy with `script-src 'self'`, so no inline script and no `on…=` attribute, in markup or in HTML built by the scripts.
- Tests run the page's JavaScript through `tests/fixtures/load-page.js` (`page_js` in `tests/lib.sh`), which loads `pullman/web/js/*.js` into a node `vm` context with a stand-in DOM. A harness stubs a page name by assigning to it, never by redeclaring it. Checks that read the page as text use `$PAGE_SRC`.
- Tests are `tests/board*-test.sh`, each sourcing `tests/lib.sh`, which seals the run off from the machine (temp `HOME`, state root and temp dir, a fake `zmx`). Run them all with `bash tests/run.sh` or `pytest tests`. `PULLMAN_TEST_STRICT=1` turns a skip into a failure. Only `tests/lib.sh` knows where the code lives: test Python imports `from pullman import ...` with `PYTHONPATH="$BOARD"`, and reads files under `$PKG`.

## Consumers

Patchly (`~/GIT/patchly`) is the first consumer. Its `scripts/board` is a stale copy until a Patchly PR deletes it: never change it there. Patchly's live board state sits in `~/.local/state/pullman/patchly`. The first start after the rename moves it there from `~/.local/state/ops-board/patchly` and leaves a link at the old path.

`board-converge.sh` in `xdustinface/claude` finds a running board through two things, so a change to either is a contract change:

- `board.lock` in the state directory: `pid`, `started_at`, `url`, `name` (the board's name) and `root` (the resolved main checkout).
- `PULLMAN_BOARD` (the board's name) and `PULLMAN_STATE_DIR` (its absolute state directory) in the environment of every session the board launches.

The old names are still read until publication: `.board.toml`, `~/.config/ops-board/`, `OPS_BOARD_CONFIG`, the `PATCHLY_BOARD_*` variables, the move out of `~/.local/state/ops-board/`, and the trunk-red lead's old session `<board>-dev-red-lead` (kind `devred`), record `dev-red.json` and slot priority word `dev-red`. Each reader says so in a comment.
