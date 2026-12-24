---
name: converge
description: Start a pull request's review, fix and gate loop in its own Pullman board session using Codex.
---

Use the PR number after `$converge`, or get it with `gh pr view --json number --jq .number`.
Read its head branch with `gh pr view <number> --json headRefName,isCrossRepository`. When it comes
from a fork, say that forks are never converged and stop. Find the checkout of that branch with
`git worktree list`, and run the following commands from that worktree.

When `pullman` is not on `PATH`, run `plugin/bin/pullman` from the Pullman checkout three levels
above this skill's directory instead.

Read `converge.model` from `pullman context --json`. Use it as `<model>` when it is `codex` or
starts with `codex:`, and use `codex` otherwise. A model the user named always wins.

```sh
pullman request converge --pr <number> --root "$PWD" --model <model>
```

Pass `--force` only if requested.
If this is already the PR's converge session, follow the board's launch or continuation
instructions in the conversation. Never request a replacement from inside that session.

Report the command's outcome, including a skip, refusal or missing board. Leave the review
and gate to the board's session. Never merge.
