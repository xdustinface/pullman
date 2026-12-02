# Pullman: project instructions

Pullman is a local ops board for a GitHub repo: build lanes, the PR queue, worktrees, Claude sessions and the merge queue in one page. It is stdlib Python with no packaging. Run it from inside a project checkout with `python3 ~/GIT/pullman`, which reads that project's `.board.toml` (see `board.example.toml`). One board runs per project repo, never one board across repos.

## Working here

- **Push and open PRs freely on this repo**, overriding the global "never push without asking" rule.
- **Merge your own PRs once they are done, without asking**: nothing outstanding and the tests pass on the tree it would merge into. Squash-merge with `gh pr merge --squash`.
- One branch and one PR per issue, each in its own worktree under `.claude/worktrees/`.
- Conventional-commit types (`build chore ci docs feat fix refactor test`) as commit prefix, branch prefix and PR title.
- The page is `web/index.html` (markup only), `web/board.css` and classic scripts in `web/js/`, loaded in order by plain `<script src>` tags with no build step. Their top-level names are shared globals across the files. `web/js/fixture.js` loads only with `?fixture=1`, and the page opens from disk that way. The server sends a Content-Security-Policy with `script-src 'self'`, so no inline script and no `on…=` attribute, in markup or in HTML built by the scripts.
- Tests run the page's JavaScript through `tests/fixtures/load-page.js` (`page_js` in `tests/lib.sh`), which loads `web/js/*.js` into a node `vm` context with a stand-in DOM. A harness stubs a page name by assigning to it, never by redeclaring it. Checks that read the page as text use `$PAGE_SRC`.
- Tests are `tests/board*-test.sh`, each sourcing `tests/lib.sh`, which seals the run off from the machine (temp `HOME`, state root and temp dir, a fake `zmx`). Run them all with `bash tests/run.sh` or `pytest tests`. `PULLMAN_TEST_STRICT=1` turns a skip into a failure. Only `tests/lib.sh` knows where the code lives.

## Consumers

Patchly (`~/GIT/patchly`) is the first consumer. Its `scripts/board` is a stale copy until a Patchly PR deletes it: never change it there. Patchly's live board state sits in `~/.local/state/ops-board/patchly`, shared with `board-converge.sh` in `xdustinface/claude`, so a change to the state path or the lock file format needs a migration (#7).
