@AGENTS.md

## Working here

- **Push and open PRs freely on this repo**, overriding the global "never push without asking" rule.
- **Merge your own PRs once they are done, without asking**: nothing outstanding and the tests pass on the tree it would merge into. Squash-merge with `gh pr merge --squash`.

## Consumers

Patchly (`~/GIT/patchly`) is the first consumer. Its `scripts/board` is a stale copy until a Patchly PR deletes it: never change it there. Patchly's live board state sits in `~/.local/state/pullman/patchly`. The first start after the rename moves it there from `~/.local/state/ops-board/patchly` and leaves a link at the old path.

`board-converge.sh` in `xdustinface/claude` finds a running board through two things, so a change to either is a contract change:

- `board.lock` in the state directory: `pid`, `started_at`, `url`, `name` (the board's name) and `root` (the resolved main checkout).
- `PULLMAN_BOARD` (the board's name) and `PULLMAN_STATE_DIR` (its absolute state directory) in the environment of every session the board launches.

The old names are still read until publication: `.board.toml`, `~/.config/ops-board/`, `OPS_BOARD_CONFIG`, the `PATCHLY_BOARD_*` variables, the move out of `~/.local/state/ops-board/`, and the trunk-red lead's old session `<board>-dev-red-lead` (kind `devred`), record `dev-red.json` and slot priority word `dev-red`. Each reader says so in a comment.
