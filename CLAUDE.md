@AGENTS.md

## Working here

- **Push and open PRs freely on this repo**, overriding the global "never push without asking" rule.
- **Merge your own PRs once they are done, without asking**: nothing outstanding and the tests pass on the tree it would merge into. Squash-merge with `gh pr merge --squash`.

## Consumers

Patchly (`~/GIT/patchly`) is the first consumer. Its `just board` runs Pullman from this clone, and its live board state sits in `~/.local/state/pullman/patchly`.

`board-converge.sh` in `xdustinface/claude` finds a running board through two things, so a change to either is a contract change:

- `board.lock` in the state directory: `pid`, `started_at`, `url`, `name` (the board's name) and `root` (the resolved main checkout).
- `PULLMAN_BOARD` (the board's name) and `PULLMAN_STATE_DIR` (its absolute state directory) in the environment of every session the board launches.

`/converge` in `xdustinface/claude` reads `review_bot` from `pullman context --json` to decide between following a review bot on GitHub and running its own review, so a change to that field or to `[github.review_bot]` is a contract change too.

A few old names stay until publication. The trunk-red lead's old session `<board>-dev-red-lead` (kind `devred`), record `dev-red.json` and slot priority word `dev-red` are still read. The app runner still gets the `PATCHLY_APP_RUN_*` names beside `PULLMAN_RUN_*`. `pullman/shell/signing.sh` keeps its signing identity and the old password path, since a new identity makes macOS forget the app's permissions.
