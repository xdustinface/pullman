# The Pullman contract, version 1

This is what tools outside Pullman can rely on: the files a run writes for the board to read, how the board finds and identifies itself, the one HTTP route a tool may call, and the `pullman` subcommands with their exit codes. The Claude Code plugin is written against it, and so can any other tool.

How the board drives an agent inside a session is a separate document, [The agent driver](agent-driver.md).

## Version and compatibility

This is version 1. A run record says which version it follows in its `schema` field.

Within version 1, Pullman only adds. It may add a field to a file or a reply, a stop reason, a subcommand, a flag or a session kind. So a reader must ignore fields it does not know, and treat an unknown stop reason as "stopped" rather than fail. Four parts were dropped before the first release:

- The external accounts tool behind `[accounts] command`, which Pullman now does itself.
- The accounts `claude` and `codex` for the logins in `~/.claude` and `~/.codex`.
- The `review`, `fix` and `reopen-review` actions of `/api/session`, which `converge` replaces.
- The verdict lines the board read from a review session's screen, which the `verdict` of a run record replaces.

Anything else is a new version: removing or renaming a field, changing what a field or an exit code means, moving a file, or changing a session name. A new version is announced in the changelog.

## Run records

A run record says what a pull request's run is doing: planning, implementing, converging or publishing, and how it ended. The run writes it, and the board reads it to draw the run on the pull request's card. A record is advisory. It never proves that anything passed.

### Where it lives

One file per branch, in the branch's worktree:

```
<worktree>/.pr-runs/<branch>.json
```

`/` in the branch name becomes `__`, so `feat/search` is `.pr-runs/feat__search.json`. A detached HEAD is named `detached-<short sha>`. The board also reads `.converge-runs/` when `.pr-runs/` has no record for the branch.

The file is rewritten whole on every update. Write it atomically (to a temporary file, then rename) so the board never reads half a record. `pullman stamp` does this, and adds `.pr-runs/` to the repo's `info/exclude` so the record never makes the worktree dirty.

### Fields

| Field | Type | Meaning |
|-------|------|---------|
| `schema` | integer | `1`. The board ignores a record with any other value |
| `branch` | string | The branch, as git names it. The board ignores a record whose `branch` is not the worktree's branch |
| `head_sha` | string | The commit the run last saw |
| `tree_hash` | string | The [tree hash](#the-tree-hash) of the worktree when the record was written |
| `stage` | string | `plan`, `implement`, `converge` or `publish` |
| `phase` | string | Where the run is within its stage. See below |
| `cycle` | integer or null | The converge cycle the run is in |
| `budget` | integer or null | How many cycles the run may spend before it asks |
| `gate_kind` | string or null | `ci` when the run's gate is the pull request's CI on GitHub, `local` when it is a build on this machine. Null or absent means `local`. The board then names the gate CI on the card |
| `stop` | string or null | Why the run stopped. Null while it runs. See [Stop reasons](#stop-reasons) |
| `owner_pid` | integer | The process whose death means the run died |
| `started_at` | string | When the run started, ISO 8601 in UTC, such as `2026-12-08T14:32:10Z` |
| `updated_at` | string | When the record was last written, in the same form |
| `finished_at` | string or null | When the run stopped |
| `review_scope` | string or null | What the run reviews, in words |
| `areas_reviewed` | list of strings | The review areas the run covered |
| `classification` | object or null | How the areas were chosen. See below |
| `verdict` | string or null | The review verdict: `READY` or `ADDRESS_FIRST` |
| `summary` | string or null | The verdict's summary |
| `blockers` | list | What stands between the branch and `READY`, each `{"summary", "file", "line"}`. `file` and `line` may be null. The board reads them but does not show them |
| `needs_input` | list | Questions the run needs a person to answer, each an object with a `title` or `question` |
| `pending` | list of strings | Work the run left open |
| `history` | list of strings | One line per thing the run did |
| `gate` | object or null | The gate's result: `passed`, `summary`, `failures`, and `trunkRedClaims`, the ids of the broken-trunk claims it hit. `devRedClaims` is the older name for the same list. The board reads it when `trunkRedClaims` is absent or empty, and `pullman stamp` writes both |
| `commits` | list | Commits the run made |
| `skipped` | list | Findings the run chose not to act on |

`pullman stamp` also writes `what_this_does`, `versions` and `what_to_test` from the verdict, and `result_error` when it could not read the result file it was given. The board does not read them.

`classification` is `{"source", "reviewed", "skipped", "paired_correctness", "summary"}`. A `source` of `"classifier"` means a classifier chose the areas. `reviewed` lists the areas it chose, and `skipped` lists the ones it left out, each `{"key", "why"}`. Any other `source` means the run reviewed everything by default.

The phases `pullman stamp` knows, with the stage each belongs to:

| Phase | Stage |
|-------|-------|
| `planning`, `awaiting-approval` | `plan` |
| `implementing` | `implement` |
| `review`, `fix`, `gate`, `verdict` | `converge` |
| `pushing`, `done` | `publish` |

A run may use another phase name. The board shows it as written. From a run record it reads one phase by name: `awaiting-approval`, which it lists as a plan waiting for approval. On a task card the plan is listed once the card's session has stopped for a minute, so a session that stamps the phase and works on is not shown as waiting. It ends once the user answers in the card's session, so a session that still waits after an answer stamps `awaiting-approval` again. A task card's stage also reads `planning`, `awaiting-approval`, `implementing` and `pushing` by name, from what `pullman stamp` told the card.

### Running, finished or dead

The board decides a run's state from `stop` and `owner_pid`:

- **Running**: `stop` is null and `owner_pid` is a live process.
- **Finished**: `stop` is set. `owner_pid` no longer matters.
- **Dead**: `stop` is null and `owner_pid` is not a live process. The run died without saying why, so the board asks you to look at the worktree before running anything again.

A record with no `owner_pid` is neither running nor dead. Keep `owner_pid` on the process that lives as long as the run, not on a short helper.

### Stale records

A record is judged only once the run is finished or dead. A running run commits fixes, so its tree moves all the time.

A finished or dead record is **stale** when the worktree no longer has the tree the record names:

- The worktree's tree hash differs from `tree_hash`. The board says the tree has moved since the run finished, or died.
- The board has not read the worktree, so it has no hash to compare. The board says so. When HEAD is still the record's `head_sha` and no uncommitted edits are known, the record counts as current instead.

The board hashes a dirty worktree only when it holds a run record, during its background status scan. A stale record still shows, marked stale, and its verdict no longer counts.

A stale record has also **moved** when the worktree's HEAD is no longer the record's `head_sha`: the branch was committed past the run. A record without `head_sha` counts any hash change as moved. In a worktree the board has not read, only a different `head_sha` counts, and a dead run never does. A dead run over uncommitted edits or new files has not moved, since it may have committed one fix and died in the next. A stop short of ready keeps its question or warning until the run has moved, because uncommitted edits settle nothing. Once a run with a verdict or a `cycle` has moved, the coordinator asks for a new converge. After `needs-input`, `needs-approval` and `not-converging` it repeats what the run waited on instead, and says the board no longer asks.

A fresh `READY` or `ADDRESS_FIRST` verdict in a finished record is the pull request's review verdict.

### Stop reasons

`stop` is a short kebab-case word. The board shows any value. It acts on these:

| Stop | What the board does |
|------|---------------------|
| `ready` | Shows beside the review tick how many review areas the run covered: all of them, `k of N`, or that the scope was not recorded. The `verdict` says whether the branch is ready, not the stop |
| `needs-input` | Flags the card: the run waits on a decision. The first `needs_input` question is shown |
| `needs-approval` | Flags the card: the run spent its cycle budget short of `READY` |
| `not-converging` | Flags the card as stuck when a full set of problems returns after a fix attempt |
| `gate-blocked` | Shows that the gate could not run, and never calls the pull request ready to merge until a gate passed or a new commit landed. The coordinator reports it too |
| `bot-pending` | An unanswered item, unverified reply or changed review requires a fresh check. A green bot check alone cannot clear this stop. |
| `bot-held`, `bot-silent` | Shows that the review bot has not approved or never answered, and never calls the pull request ready to merge until the bot's check passed on the head commit, the worktree is at that commit, and a gate passed there. CI counts as that gate, without the bot's own check and those in `ci_skip`. The coordinator holds it back the same way |
| `base-broken` | The run stopped because the trunk itself is broken. The header band counts it. With a trunk lead, the board restarts the converge once every claim it waits on is fixed |

A `base-broken` record names the claims it waits on in `gate.trunkRedClaims`, or in `pending` lines that start `claimed as <id>, <id>:`. A record that names none waits on every open claim.

The converge run in the plugin also stops with `base-conflict`, `decision-unapplied`, `fix-failed`, `gate-failed` and `verdict-failed`. The board shows them as written. A stamp from the `planning`, `awaiting-approval`, `implementing` or `pushing` phase, or with `stop = pr-opened`, is not written over a record a converge has filled, so a late stamp from before review cannot erase a verdict.

## The tree hash

The tree hash names one exact state of a worktree. A run record and a gate artifact carry it, so the board can tell whether they still describe the tree on disk.

It is the SHA-256, in lowercase hex, of these three parts, concatenated:

1. The output of `git rev-parse HEAD`: the sha and a newline.
2. The lines of `git status --porcelain --untracked-files=all`, sorted bytewise, each ending in a newline.
3. One line per changed or untracked path, sorted bytewise by path: `<blob id> <path>\n` for a file, where the blob id is what `git hash-object` gives, or `symlink <target> <path>\n` for a symbolic link. The paths come from `git status --porcelain -z --untracked-files=all`, which writes them unquoted. For a rename or a copy only the new path is listed. A deleted path has no line here, since its status line already carries it.

A clean worktree has no parts 2 and 3, so its hash is `sha256("<HEAD sha>\n")`. Gitignored paths are left out, so build output never moves the hash. Run `git status` with `--no-optional-locks`, so hashing never takes the index lock from a concurrent commit.

Pullman's implementation is `tree_hash` in `pullman/providers/worktrees.py`. The reference vectors, one per kind of change, are in [`tests/board-tree-hash-test.sh`](../tests/board-tree-hash-test.sh). Check another implementation against those, not against digests copied elsewhere.

## `board.lock`

A running board holds an exclusive `flock` on `board.lock` in its state directory, and writes one JSON object into it:

| Field | Type | Meaning |
|-------|------|---------|
| `pid` | integer | The board's process id |
| `started_at` | number | When it started, in seconds since the epoch |
| `url` | string or null | The URL it serves, with its token as the `t` query parameter. Null for a moment while it starts |
| `name` | string | The board's name |
| `root` | string | The repo's main checkout, as an absolute resolved path |
| `home` | string | The folder holding the `pullman` package the board runs, as an absolute resolved path. `pullman restart --from` changes it |
| `launch_home` | string | The folder holding the `pullman` package the board was launched with, as an absolute resolved path. `pullman restart --from` leaves it, except that the repo's main checkout becomes the new launch code. Absent for a board running an older Pullman |
| `repo` | string | The repo's `org/repo` on GitHub. Absent for a board without `[github]` |
| `config` | string or null | The config file `--config` or `PULLMAN_CONFIG` named when the board started, as an absolute path. Null when the board found its config from the repo. Absent for a board running an older Pullman |

The lock decides whether a board runs, not the pid, since a pid left by a crash can be reused. To check, open the file and try a non-blocking exclusive `flock`. If it fails, a board holds it and the file's content is current. If it succeeds, no board runs: release it and ignore the content, which is the last board's. Only `pullman context`, `pullman doctor` and `pullman merge-check` still read its `config` then, in a session that outlives its board. A board that restarts in place lets go of the lock for a moment, so ask again for a few seconds before you act on a missing board. `pullman locate --json` makes this check once and does not wait.

The file is mode `0600` because the URL carries the token.

## `POST /api/session`

The one route a tool may call. It does what a pull request's button does: opens the pull request's session, or starts one of its actions in it.

### Finding and calling the board

Read the URL from `board.lock`, or from `pullman locate`. Send:

```
POST <scheme>://<host>:<port>/api/session
Content-Type: application/json
X-Board-Token: <the t parameter of the URL>

{"pr": 412, "action": "converge"}
```

- `Content-Type` must be `application/json`.
- `X-Board-Token` carries the token. A `?t=<token>` query parameter works too, but keeps the token in logs.
- The `Host` header must be the host and port of the URL. An HTTP client sets it right when it uses the URL as given.
- Leave out `Origin`. When it is present, it must be the board's own.
- Bypass any HTTP proxy. The board listens on loopback.
- `[desktop] only` in [`machine.toml`](configuration.md#only-in-the-desktop-app-desktop) keeps the page (`GET /`) to the desktop app, and never refuses this route. A browser that `pullman` or `pullman open` starts then shows a page saying so.

### Payload

| Field | Default | Meaning |
|-------|---------|---------|
| `pr` | required | The pull request's number, as a number or a string, with or without a leading `#` |
| `action` | `"open"` | `open`, `converge`, `rebase`, `merge`, `reopen-converge`, or the `id` of a button in `[[actions.buttons]]` that has a `command` |
| `attach` | `false` | Also open the session in a terminal window, as `[sessions] terminal` says. A tool should leave it false |
| `force` | `false` | Replace the session even when it is busy or still runs something in the background. For `converge`, also start beside an agent of a crashed run that could not be stopped, once an earlier request was refused because of that agent. Until then a request with `force` is refused too, with `retry` |
| `in_kind` | none | For `merge`: the live session kind to type the merge into, when it is live |
| `cid` | none | A conversation id this session replaced earlier, to bring that conversation back |
| `text` | none | For `open` and `reopen-converge`: the first message to start the session on. A running session gets it as a message |
| `model` | none | For the same actions and `converge`: the model to start on, as the model pickers name it. The board's default, or the one the conversation last ran on, otherwise. `converge` also takes `antigravity:neon`. Its default is the Converge model picked in Settings, then `[converge] model`. A running session keeps its own |
| `effort` | none | For the same actions: the effort level to start at, one the model takes, or an empty one for the default: the board's for a new conversation, the agent's own for a resumed one. The board's default, or the one the conversation last ran at, otherwise. A new conversation the board has no default for starts at the model's own default, where the board knows it. A level the model lacks is dropped |
| `mode` | none | For the same actions: the permission mode to start in, `{"permission_mode": "plan"}` for Claude, or `{"approval_policy": "on-request", "sandbox": "read-only"}` for Codex. Settings decides otherwise |
| `new` | `false` | For `open`: start a new conversation instead of resuming the last one. The old one is kept, and `cid` brings it back |
| `resume` | `false` | For `open`: refuse the request when nothing runs and the last conversation cannot continue, instead of starting a new one |
| `from` | none | For `converge`: the session asking, by name. When it is one of the pull request's sessions holding the worktree, the board parks it to make way instead of refusing the request |

`open` attaches to the pull request's main session, starting it if needed. The other actions type the command `[actions]` names for them. `converge` and a configured button start a fresh conversation, and `rebase` resumes the one there. `merge` types into a live session of the pull request when there is one, and starts a fresh one otherwise. It never types into an Antigravity session or a Codex Converge, and it is refused while a Codex or Antigravity Converge runs or its agent is busy. A session runs in the pull request's worktree when it has one, and in the main checkout otherwise. Every action that resumes a saved conversation (`open`, `rebase` and `reopen-converge`) first checks the folder that conversation ran in, when it is under `.claude/worktrees/`. A conversation that ran in a folder elsewhere resumes there without this check while the folder exists. For a merged pull request, the action checks out the merge commit when the folder is gone. This can take minutes. When the folder cannot be used again, such as when another worktree occupies it, `open` starts a new conversation and `message` says so. The other actions are refused. An open or closed pull request is held to the same rule, and its new conversation starts in its own worktree when it has one. `converge` needs the worktree. `merge` and configured buttons always start in the main checkout.

### Reply

Success is `200` with:

```json
{"ok": true, "message": "converge on #412", "session": "rocket-pr-412-converge"}
```

A refusal is a non-2xx status with `{"error": "<why, in words>"}`, plus `"retry": true` when sending the same request again with `"force": true` would override it. Nothing has run when the board refuses, except for four kinds of `409`. A zmx failure can come after the session was restarted. A `text` that did not reach a running terminal session may still sit in its input box. An agent of a crashed Converge that cannot be stopped is found only after the board ended the pull request's converge session, if that ran in Agent view. The other sessions in the worktree keep running. When a recreated worktree cannot be moved to an open pull request's newest commit, its idle session may already have ended.

| Status | Why |
|--------|-----|
| `400` | `pr` is not a number, `action` is unknown, the body is not a JSON object, `text`, `model`, `effort`, `mode` or `new` is sent with an action that types its own command (except `model` with `converge`), `new` is sent with anything but `open`, `model` or `effort` is not one the board knows, or `mode` is not an object of strings or not a mode the agent has |
| `401` | The token is missing or wrong |
| `403` | The `Host`, `Content-Type` or `Origin` is not acceptable |
| `404` | The config gives the action no command |
| `409` | The board will not do it now. The `error` says why: the repo is paused or still resuming (`force` does not override it), zmx is not installed, the pull request is stacked on another open one (converge only), it has no worktree (converge only), another of its sessions already works in that worktree, the command needs a branch the board has not read yet, a session is moving to another account, there is no saved conversation to bring back, the worktree of a pull request's conversation could not be verified or checked out, or its folder cannot be used again (`open` only with `resume` or `cid`), `cid` names a conversation this session never replaced, `model` belongs to another agent than the conversation's, `text` did not reach the running terminal session, zmx failed, Node.js is missing for a Converge on Codex or Antigravity, `antigravity:neon` is used with a Converge command other than the built-in one, the saved record of a Converge cannot be read (`reopen-converge` only), a Codex or Antigravity Converge is running or its agent is busy (merge only), the session is busy or still runs something in the background (with `retry`), or an agent of a crashed Converge could not be stopped (with `retry`) |
| `500` | The board hit an error of its own |

## Session environment

Every session the board starts has these in its environment:

| Variable | Meaning |
|----------|---------|
| `PULLMAN_BOARD` | The board's name |
| `PULLMAN_STATE_DIR` | The board's state directory, an absolute path. Its `board.lock` finds the board |
| `PULLMAN_SESSION` | The session's name, in the agent view only. The terminal view has zmx's `ZMX_SESSION` instead |

A tool running inside a session should find its board through `PULLMAN_STATE_DIR` first, and from the config only when that finds no board. A tool learns which session it runs in from `PULLMAN_SESSION`, which the board sets to the session's name in the agent view, and otherwise from `ZMX_SESSION`, which zmx sets to it in the terminal view.

The file `launch-code` in the state directory says how to run the board's own [`pullman` command](#the-pullman-command) without one on `PATH`. Its first line is the folder holding the `pullman` package the board was launched with, as `launch_home` in [`board.lock`](#boardlock). Its second line is the Python that runs the board. `PYTHONPATH="<first line>" "<second line>" -P -m pullman` runs the command. The file stays when the board stops, so check that both paths still exist. A board running an older Pullman writes none.

## Session names

zmx lists every board's sessions, so each name starts with the board's name:

| Session | Name |
|---------|------|
| A pull request's main session | `<name>-pr-<n>` |
| Another session of a pull request | `<name>-pr-<n>-<kind>` |
| A task started from a prompt | `<name>-work-<id>` |
| A Chat conversation | `<name>-ask-<12 hex digits>` |
| Earlier shared Chat history | `<name>-ask` |
| The coordinator | `<name>-coordinator` |
| The trunk lead | `<name>-trunk-red-lead` |

- `<name>` is the board's name: 1 to 32 lowercase letters, digits or hyphens, starting with a letter or digit.
- `<n>` is the pull request's number.
- `<kind>` is 1 to 12 lowercase letters. The board's own kinds are `converge` and `merge`. Any other kind is the `id` of a configured button. `main`, `work` and the fixed names above are never a kind.
- `<id>` is 4 to 32 lowercase letters or digits.

A board touches only sessions whose names it parses as its own. A tool should not start a session with a name of this shape, since the board treats it as its own.

## The `pullman` command

`pullman` with no subcommand serves the board. Every subcommand that finds a board takes `--config <path>` and `--state-dir <path>`, and finds it the way serving it would. Errors and warnings go to standard error, prefixed `pullman:`, or `pullman stamp:` from `pullman stamp`. Everything else goes to standard output: output meant for a program, and the lines `init`, `stop` and `request converge` print to say what they did, prefixed `pullman:`. That includes why `request converge` skipped (exit `3`).

### `pullman` (serve)

| Exit | Meaning |
|------|---------|
| `0` | The board stopped normally |
| `2` | The config does not load, the state directory cannot be used, the port is taken, or `PULLMAN_TOKEN` is too short |
| `3` | Another board already holds this name or state directory |

### `pullman setup`

Serves the guided setup on loopback and prints `pullman: setup on <url>` to standard error. Plain `pullman` does the same when it finds no config, none was named by `--config` or `PULLMAN_CONFIG`, and it runs in a terminal or was started with `--exit-with-parent`. Any other launch without a config exits `2`, as do `--dump-state` and `--once`. The setup writes personal configs only. The process then becomes the board of the first repo picked, on the same port, and exits as a board does. When that board already runs, the page goes to it and the setup keeps running.

### `pullman init`

Writes a config for the repo it runs in: `.pullman.toml`, or `~/.config/pullman/<repo>.toml` with `--personal`. `--yes` takes every default, `--permission-mode` sets `[claude] permission_mode`, and `--force` overwrites.

| Exit | Meaning |
|------|---------|
| `0` | Written |
| `1` | A config already exists, or a board started here already reads another one, and `--force` was not given |
| `2` | Not inside a git checkout, the config it would write does not load, or it cannot be written |

### `pullman doctor`

Says which features are on, off or broken. It reads the config [`pullman context`](#pullman-context) reads. `--json` prints `{"config", "sources", "name", "repo_root", "state_dir", "permission_mode", "ok", "checks"}`, where each check is `{"name", "state", "detail"}` and `state` is `on`, `off`, `broken` or `unknown`. Only `broken` makes `ok` false and the exit code 1. `unknown` means doctor could not tell, such as whether the Claude Code plugin is installed (the `plugin` check). The `conversations` check is `off` while Claude Code deletes unused conversations by its default, because `cleanupPeriodDays` is not set. The `config` check is always `on`, and its `detail` names the config keys nothing reads and the personal entries that switch off nothing. The `machine` check's `detail` also names where `machine.toml` and the board's own config differ. The `converge_gate` check, listed when the `converge` action is one of Pullman's own commands, names what a converge verifies before it calls a branch ready. It is `off` when that is nothing but the review.

| Exit | Meaning |
|------|---------|
| `0` | Nothing is broken |
| `1` | Something is broken, or the config does not load |

### `pullman context`

Prints what the config says about this repo, for a tool that needs the trunk or the gate without parsing TOML. `--json` prints:

```json
{
  "name": "rocket",
  "state_dir": "/home/you/.local/state/pullman/rocket",
  "root": "/home/you/src/rocket",
  "trunk": "main",
  "trunk_patterns": [],
  "required_checks": [],
  "required_approvers": [],
  "gate": {"run": null, "labels": []},
  "trunk_red": {"script": null},
  "review_bot": {
    "repo": "you/rocket",
    "login": "kestrel-review",
    "check": "Kestrel",
    "also": ["coderabbitai"],
    "ci_skip": [],
    "request": "/kestrel review"
  },
  "converge": {"model": null, "push": "each-fix", "territories": []},
  "sources": ["/home/you/src/rocket/.pullman.toml"]
}
```

`root` is the main checkout. `trunk` is null without `[github]`. `review_bot` is null without a `[github.review_bot]` table, and a reader then runs its own review. Otherwise it carries that table's keys plus `repo` from `[github]`, and `request` is null when the table sets none. `converge.model` is the Converge model picked in Settings, else the one from `[converge] model`, else the PR sessions model picked in Settings, else the default model in Settings, else `[claude] model`, and null when none is set. Inside a session, `state_dir` and the Settings picks come from the board `PULLMAN_STATE_DIR` names, when it is running for this repo and neither `--config` nor `--state-dir` is given. The config is the one that board was started with, also after it stopped, and `PULLMAN_CONFIG` does not replace it. `converge.push` is `each-fix` or `ready`, from `[converge] push`, and `each-fix` without the table. `converge.territories` is the list from `[converge] territories`, empty when unset. Without `--json` it prints one `key: value` line per field, with nested fields as `gate.run`.

| Exit | Meaning |
|------|---------|
| `0` | Printed |
| `2` | The config does not load |

### `pullman merge-check`

Run `pullman merge-check --repo OWNER/REPO --pr NUMBER --head FULL_SHA --json` from the trusted checkout. It reads the [merge requirements](configuration.md#merge-requirements), from the config `pullman context` reads, and the live GitHub state without changing the PR. With `--json`, a completed check prints a result like this.

```json
{
  "repo": "you/rocket",
  "pr": "42",
  "head": "0123456789abcdef0123456789abcdef01234567",
  "ready": false,
  "blockers": ["missing check: lint"]
}
```

| Exit | Meaning |
|------|---------|
| `0` | Ready on this commit, with an empty `blockers` list |
| `1` | Blocked or GitHub could not be read |
| `2` | Invalid arguments or configuration, including a repository mismatch. Read stderr instead of parsing JSON. |

A successful check grants no authority to merge. Recheck after a wait and pin the same SHA with `gh pr merge --match-head-commit`.

### `pullman locate`, `open` and `stop`

`locate` prints the running board's URL, or with `--json` the content of `board.lock`. `open` opens the URL in a browser. `stop` sends the board `SIGTERM` and waits up to 10 seconds for it to release its lock. `open` and `stop` look for a board for up to 5 seconds, so they find one that is restarting. `locate` answers at once, so ask it again.

| Exit | Meaning |
|------|---------|
| `0` | Done |
| `1` | No board runs, the board has no URL yet, no browser could be opened (`open`), or the board did not stop in time (`stop`) |
| `2` | The config does not load, or `board.lock` cannot be read |

### `pullman restart`

```
pullman restart [--from <worktree>]
```

Restarts the running board in place, so it keeps its process, its URL and its token. With `--from`, the board runs the Pullman in that worktree of its own repo, which must hold `pullman/restart.py`. Without it, the board goes back to the code it was launched with. Restarting from the repo's main checkout counts as a new launch, so the board goes back there from then on. It waits up to 60 seconds for the board to serve again. A board in the middle of another restart is waited for first.

A board never restarts by itself. After its code was updated, for example by a `git pull` in the clone it runs from, its page says so and offers the same restart. Until then the board runs the code it started with, while a page that is reloaded comes from the updated files.

| Exit | Meaning |
|------|---------|
| `0` | The board serves again |
| `1` | The board refused the restart, did not come back in time, or `board.lock` cannot be read |
| `2` | The config does not load |
| `4` | No board runs for this repo |

### `pullman app`

```
pullman app build [--out <dir>] [--open]
pullman app open [--out <dir>]
```

`build` builds the repo's desktop app with `shell/tauri/build.sh`, which only a clone of Pullman holds, and prints `pullman: the app is at <path>`. Before building, it checks for the toolchain the `app` check of `pullman doctor` reports, and names whatever is missing. `open` launches the app a build left there, and `--open` does so after a build. `--out` is the directory the app is built into, default `$PULLMAN_APP_OUT`, else a `build` directory beside the build script. The app runs on the interpreter that ran `pullman` unless `PULLMAN_PYTHON` names another.

| Exit | Meaning |
|------|---------|
| `0` | The app was built, or opened |
| `1` | A tool or the build script is missing, the config does not load, the build failed, the app is not built yet, or it could not be opened |
| `2` | No action was given |

### `pullman lane`

```
pullman lane run --pool <name> [--label <text>] [--priority high|normal] [--wait <seconds>] [--lanes <n>] [--supersede] -- <command...>
pullman lane status [--pool <name>] [--history [<lines>]]
pullman lane reprioritize --pool <name> --pid <pid> --arrival <epoch> --priority high|normal
```

`run` waits for a lane of a [lane pool](#build-lanes), runs the command in it and exits with the command's code. Its own exit codes and its options are in [the machine's file](configuration.md#running-a-command-in-a-lane-pullman-lane). `reprioritize` takes the arguments a pool's `control` script takes, exits `0` once the ticket is rewritten, `1` when the waiter cannot be moved, and `64` for a bad argument.

### `pullman stamp`

Writes the branch's [run record](#run-records) in a worktree. In a task session of a board it also tells the session's task card the phase and the branch, which is where the card's stage comes from before a pull request exists. Without `--root` it tells only the card, so a run can say it is planning before it has a worktree.

```
pullman stamp --root <worktree> --phase <phase> [options]
pullman stamp --root <worktree> --clear
pullman stamp --phase <phase> [--pid <pid>] [--stop <reason>]
pullman stamp --clear
```

| Flag | Meaning |
|------|---------|
| `--root` | The worktree the run works in. Without it no run record is written |
| `--phase` | Where the run is. Required unless `--clear` |
| `--stage` | The stage. Default: the one `--phase` belongs to, else `unknown` |
| `--cycle` | The converge cycle |
| `--budget` | The cycle budget. Default: the one already recorded |
| `--gate-kind` | `ci` or `local`, what the run's gate is. Default: the one already recorded |
| `--pid` | The process whose death means the run died. Default: the process that ran `pullman stamp` |
| `--scope` | What the run reviews, in words |
| `--areas` | The areas it reviews, comma-separated |
| `--stop` | Why the run stopped. A stop marks the run finished |
| `--result` | A JSON file holding the converge workflow's result, merged into the record |
| `--clear` | Remove the branch's record and what the task card was told instead. Without `--root`, only the latter |

Each stamp writes a whole new record. It always keeps `started_at`, `budget` and `gate_kind` from the previous one. While the run goes on (the previous record has no `stop` and the same `owner_pid`), it also keeps `cycle`, `review_scope`, `areas_reviewed`, `result_error` and every field a `--result` sets, unless this stamp sets them again. A `--result` replaces all the result fields at once.

The `--result` file is the workflow's result object. Every field is optional:

| Field | Goes to |
|-------|---------|
| `verdict.verdict`, `verdict.summary`, `verdict.whatThisDoes`, `verdict.versions`, `verdict.whatToTest` | `verdict`, `summary`, `what_this_does`, `versions`, `what_to_test` |
| `verdict.blockers` | `blockers`. A blocker may be an object `{"summary", "file", "line"}` (`title` stands in for `summary`) or a string, whose leading `path:line` becomes `file` and `line` |
| `reviewScope` | `review_scope` |
| `classification.areas` (each `{"key", "include", "why"}`), `classification.pairCorrectness`, `classification.summary` | `classification`, with `source` `"classifier"`. The included areas also become `areas_reviewed` |
| `areasReviewed` | `areas_reviewed`, when the classification named none |
| `pending`, `history`, `needsInput`, `commits`, `skipped` | `pending`, `history`, `needs_input`, `commits`, `skipped` |
| `cycles`, `budget` | `cycle`, `budget` |
| `gateKind` | `gate_kind`, when it is `ci` or `local` |
| `gate.passed`, `gate.summary`, `gate.failures`, `gate.trunkRedClaims` (or its older name `gate.devRedClaims`) | `gate` |

| Exit | Meaning |
|------|---------|
| `0` | Written or removed. Also `0`, with a warning, when there is no `--root` and no task session to tell, the tree could not be hashed, or the stamp is from before a converge that already filled the record. Bookkeeping never fails a run |
| `1` | The record could not be written or removed |
| `2` | `--root` is not a directory, or `--phase` is missing |

### `pullman accounts`

Lists the agent accounts on this machine, which every board shares, and picks the one sessions start on. It needs no board and no config.

```
pullman accounts [--json]
pullman accounts add claude|codex|antigravity
pullman accounts add claude|codex --api
pullman accounts use <account>
pullman accounts login <account>
pullman accounts remove <account>
```

`<account>` is the account's `id`, or its email when only one account has it. `add` and `login` run the provider's own sign-in in the terminal. With `--api`, `add` is for an account that [pays by API usage](configuration.md#accounts) instead of a subscription. Claude then signs in to the Claude Console. Codex takes an OpenAI API key, which is asked for without showing it, or read from standard input when that is not a terminal. `login` asks for the same kind again. Antigravity has no such account and refuses. `use` starts every later session on that account, and every running board moves its sessions over as each comes to rest. Claude and Codex each have an account in use of their own: the one picked, or the first one added until one is. Pullman never lists or uses the logins in `~/.claude` and `~/.codex`, so an agent's sessions start only once an account of it is added. `remove` refuses an unknown account. It also refuses the account in use while another account could take over, and one a session still runs on, such as a session that has not moved over yet after a switch.

`--json` prints `{"accounts": [...]}`. Each entry has:

| Field | Meaning |
|-------|---------|
| `account` | `provider`, `id`, `email`, `plan` and `added_at`. The `plan` of an account that pays by API usage is `API billing` for Claude and `API key` for Codex. An API key has no email, so `email` is the key as Codex shortens it, such as `sk-proj-***wxyz1` |
| `state` | `ok`, `expiring` (the sign-in ends within 3 days), `signed_out` (also when the sign-in has ended), `no_plan` or `unknown` (the provider's CLI did not answer) |
| `expires_at` | When the sign-in ends or ended, in epoch seconds, or null when the provider does not say |
| `subscribed_at` | When the subscription began, in epoch seconds, or null when the provider does not say |
| `usage` | `updated_at`, `limits`, `reset_credits` and `credits_expire_at`, or null when there are no numbers. Each limit has `id`, `label`, `used_percentage`, `resets_at` and `model`, which is null for a limit on every model. `limits` is empty for an account that pays by API usage |
| `error` | Why something could not be read, or empty |

| Exit | Meaning |
|------|---------|
| `0` | Done |
| `1` | The sign-in did not finish, what was given is not a whole API key, the account is already added or unknown, `remove` refused it, or the list could not be read |

### `pullman antigravity`

Runs `agy` with the supplied arguments after checking the email against the one linked by `pullman accounts add antigravity`. A different or missing Google login prevents launch. For this provider, `remove` only unlinks the account. See [Google Antigravity](configuration.md#google-antigravity).

### `pullman claude` and `pullman codex`

Run Claude Code or Codex on the account in use, with whatever arguments follow. Each exits with 1 while its agent has no account added. Plain `claude` and `codex` keep using the logins in `~/.claude` and `~/.codex`.

```
pullman claude [<claude arguments>...]
pullman codex [<codex arguments>...]
```

The exit status is the agent's own, or `1` when the account could not be used.

### `pullman request converge`

Asks the running board to start a converge on a pull request, exactly as its Converge button does, after checking that the pull request is worth one.

```
pullman request converge --pr <n> [--root <worktree>] [--base <branch>]
                         [--model <model>] [--max-lines 20] [--max-files 3] [--force] [--dry-run]
```

It finds the board through `PULLMAN_STATE_DIR` first, then from the config in `--root`. It reads the pull request with `gh`, and requires `--root` (default: the current directory) to be on the pull request's branch. Then it skips the pull request when:

- it is not open,
- it is a draft (unless `--force`),
- its base is the branch of another open pull request, so it is stacked (even with `--force`),
- its diff against `origin/<base>` only moves files, only touches documentation, or changes at most `--max-lines` lines across at most `--max-files` files (unless `--force`).

Otherwise it posts to [`/api/session`](#post-apisession) with `"attach": false` and `from` set to the asking session's name (`$PULLMAN_SESSION`, else `$ZMX_SESSION`), so a session of the pull request that asks from its worktree is parked to make way. A `--model` is posted as `model` and overrides `[converge] model` for that run. Every `gh` call reads the repo at `--root`, even when the caller sets `GH_REPO`. `--dry-run` decides and reports, and posts nothing. Run from inside that pull request's own converge session, it refuses, since the board would answer by restarting that same session.

| Exit | Meaning |
|------|---------|
| `0` | Started, or with `--dry-run`, it would be |
| `1` | Refused: a bad `--pr` or `--root`, the worktree is on another branch, GitHub or `board.lock` could not be read, the request came from that pull request's converge session, or the board refused |
| `3` | Skipped on purpose. The message says why |
| `4` | No board runs for this repo, or it is still starting |

## Not used by the plugin yet

These are part of version 1 too, but no plugin skill reads or writes them yet. They are how the board reads tools you configure.

### Build lanes

A `kind = "slots"` pool is a directory your build script manages. The board reads it without taking the script's lock, so every file must parse while half written, and an unreadable lane counts as held.

- `slot-<n>`, for `n` from 1 to `total`, exists while lane `n` is held. Its lines: holder pid, start epoch, label, worktree, branch, the holder's share of compile jobs, and its kind (`agent`, `human` or `app`). Every line after the second may be empty. A label starting `board: lane cap` is a lane held back on purpose, by a board or by the host.
- `wait-<pid>` is a queued build. Its lines: pid, arrival epoch, label, priority, worktree, branch, the lane cap the waiter sees, `v=2` when the waiter re-reads its priority, optionally the epoch it ranks from, optionally `supersede` when a newer run of the same work may replace it, and optionally `picks` when the waiter ranks by [`.next`](#choosing-what-builds-next). A line left out before a later one stays empty. Priority is `trunk-red`, `high` or `normal`, or `2`, `1` or `0`. A writer stores the digit. A newer format would change the marker, and `pullman lane` refuses a marker it does not know rather than misread the queue.
- `history.log` gets one line per event: `<YYYY-MM-DDTHH:MM:SS> <event> key=value ...`, local time. A `label=` runs to the end of the line, or to a following ` branch=`. Values like `90s` read as seconds. The board reads `release` events for each label's typical hold. `pullman lane` writes `acquire`, `release`, `giveup`, `superseded`, `preempted` and `reprioritize`. `preempted` stands in for `release` when the build was stopped on request, so a stopped build never counts toward a label's typical hold.
- `.preempt-<pid>` asks the lane script with that pid to report its build as stopped, not failed. Its lines: the writer's pid, a readable name for it such as `Pullman` or `the board`, and `stopped` when a person stopped the build. An app run that takes the lane writes only the first two. See [Stopping a build](#stopping-a-build).
- `.lock/` is the pool's mutex, taken with `mkdir`. Its holder writes `ts`, `nonce` and then `pid`, and anything that writes a lane or a ticket holds it. A lock whose holder died, or that never got a `pid` and is over 120 seconds old, is removed under the second mutex `.lock-steal/`, and only if it still names the same pid and nonce.
- Files are written whole under a name outside `slot-*` and `wait-*`, such as `.publish-<pid>`, then renamed into place.

`pullman lane run` (see [the machine's file](configuration.md#running-a-command-in-a-lane-pullman-lane)) queues and claims lanes by these files, as a build script does, so both can share a pool.

With `control`, the board calls `<control> reprioritize [--pool <control_pool>] --pid <pid> --arrival <epoch> --priority <priority>` to reorder the queue, and shows its last output line. It offers this only when the script's text contains `reprioritize`, and for a second pool only when it also takes `--pool`.

#### Choosing what builds next

`.next` in the pool's directory lists the worktrees a person picked to build next, in order, one `<worktree><tab><epoch last seen>` line each. It names worktrees, not builds, so a branch that queues its builds one after the other keeps its place.

- A lane script that ranks by the list creates the file, empty, when it first runs. Without the file, the page does not offer to order the queue.
- Waiters rank by: `trunk-red` first, then the picks in order, then priority, the epoch each ranks from, and the pid. Every waiter must come to the same order.
- A pick counts only for a ticket whose eleventh line is `picks`. A waiter from an older script cannot see the list, so a pick of it is ignored. Otherwise two waiters could each wait for the other while a lane stands free.
- A pick ends after two hours in which its worktree queued nothing. A waiting run renews the epoch of its own worktree's pick.
- The host replaces the whole list under the pool's `.lock`, with [`/host/api/next`](configuration.md#how-many-lanes-builds-may-use). Stopping a build in a lane takes its worktree out of the list, so a build that starts again does not take the lane straight back.

`pullman lane run` follows these rules. Only the host writes the list, so a board without a host never offers it.

#### Stopping a build

Under `pullman host`, the page can stop the build in a lane. `POST /host/api/stop` with `{"pool", "lane", "pid", "since"}` names the build by what its lane file says, and a lane whose `pid` or `since` has changed answers `409`. The host then, in this order:

1. writes `.preempt-<pid>` in the pool's directory with the third line `stopped`, `<pid>` being the lane's holder,
2. pauses every process under the holder with `STOP`, so none can start another while they are being ended, then sends each `TERM` and `CONT`, the deepest first, and `KILL` to what is left 2 seconds later. It never signals the holder itself,
3. waits up to 5 seconds more for the lane to be given back.

A lane script that supports this looks for its marker once its build has ended. If it finds one, it removes the marker, gives the lane back and exits with `75`, whatever the build's own code was. `75` means that the build was ended on purpose and neither passed nor failed, so whoever started it can run it again. The marker's third line says where in the queue: with `stopped`, a person wanted the lane for something else, so a script that starts the build again itself should join at the end of the queue. Without it, an app run took the lane, and the build can go back to its old place. `pullman lane run` does all of this, except that it never starts the command again itself. It prints which of the two happened. A script that does not look gives its lane back as it always does, and its caller sees a build that failed. It should also remove a marker for its own pid before it takes a lane, since one left for an earlier process with that pid is not meant for it. Markers of dead processes are removed by the host at the next stop and by `pullman lane run`.

A holder that runs nothing under itself has nothing to stop, and answers `409`. So does one that still holds its lane after all its processes have ended, with its pid in the answer. The host leaves both running.

Lowering the lane count writes the same marker for each build it stops, but it also signals the holder, since a lane script that keeps its lane must still give it up. A board that keeps the count itself does the same, as `the board`.

`POST /host/api/stop` with `{"pid", "started", "command"}` stops a build that runs without a lane, with everything under it. The three must match a build the `processes` panel of `/host/api/machine` lists under `unslotted`, which the host reads again for each request. Anything else answers `409`, including a daemon working for a build that holds a lane and a build with a lane holder under it. No marker is written, since no lane script waits for it.

### Leases

A `kind = "leases"` pool holds one `lease-<key>` file per lease. Its lines are the pool's `fields`, `["pid", "epoch"]` by default. The `pid` field is the owner, and a lease whose owner is not a live process is leaked. Other fields are shown as they are.

With `queue_dir`, the pool also lists who waits for a lease. Each waiter writes one ticket in that directory: `wait-<pid>`, or `urgent-<pid>` for one the board reads as `trunk-red` priority and lists first. The waiter deletes its ticket once it is admitted. The board reads tickets without a lock, so a ticket must parse while half written. Its lines are the pool's `queue_fields`, `["epoch"]` by default:

- `epoch` is when the waiter joined, in epoch seconds.
- `limit` is how many seconds the waiter waits before giving up.
- `worktree` ties the waiter to a pull request. It must be the worktree's path exactly as `git worktree list` prints it, with no symlink or trailing slash.
- `kind` is compared with the pool's `queue_kind`. A ticket whose `kind` differs is ignored.

### Gate artifacts

A gate run records itself as one JSON file in `[gate] dir` (default `.gate-runs/`) in the worktree. Any file name ending `.json` works. The board reads these fields:

| Field | Meaning |
|-------|---------|
| `label` | Which gate this is. Required |
| `tree_hash` | The [tree hash](#the-tree-hash) the gate ran on |
| `post_run_tree_hash` | The tree hash after it ran. When it differs, the gate changed the tree it was testing |
| `head_sha` | The commit it ran on |
| `end_ts` | When it ended, as text that sorts by time |
| `exit_code` | Its exit code. `0` or absent passes |
| `could_not_run` | True when it never got to test anything |
| `outcome` | `"superseded"` when a newer run replaced it |
| `reason` | Why it could not run or was replaced, as one short sentence. The board shows it with those two verdicts |
| `partial` | True when it covers only part of the gate, false when it covers all of it. Absent, the board takes a passing `push_subset_label` record as partial when its `command` contains `--hook-stage pre-push` |
| `skipped` | True when it had nothing in scope |
| `skipped_hooks` | Hooks that matched no file |
| `gate_tier` | `fast` or `full`, for a tiered label. Absent means `full` |
| `command` | The command it ran |

For each label in `[gate] labels`, the board looks for a record whose `tree_hash` is the clean worktree's hash. With no record for the label at all, the label is unverified. With records, but none for this tree, it is stale. When several match this tree, the newest by `end_ts` that settles the matter (`mutated`, `failed` or `verified`) is used, and the newest of all when none does. When the newest of all is `blocked` or `superseded`, its `reason` is shown beside the older result. A newer pass of the same partial or fast run, meaning the same `partial`, `gate_tier` and `command`, clears its older `failed` or `mutated` result, unless that pass was `skipped`. A pass without a `command` clears nothing, so such a failure stays until a full run passes. A matching record is judged in this order: `mutated`, `blocked` (`could_not_run`), `superseded`, `failed` (a non-zero `exit_code`), unverified (`partial`), `skipped`, unverified (a fast pass the tier script says is not enough), then `verified`. A worktree with any uncommitted or untracked file is unverified.

#### The tier script

A gate can have a quick run and a complete one, and record which it was in `gate_tier`. For a label in `[gate] tiered_labels`, a passing `fast` record counts only when `[gate] tier_script` says that is enough for the worktree's changes. The board does not take the record's word for it. A `full` pass always counts, and the script is not asked.

The board runs `bash <tier_script> --dir <worktree>` and gives it 30 seconds. It prints one line per tiered label, with a tab between the fields:

```
<label>	<fast|full>	<reason>
```

`fast` means a fast pass is enough. `full` means the label needs the full tier, and the board shows the reason with it. Lines with any other tier are ignored. A label the script leaves out, a non-zero exit or a timeout means the tier is unknown, and then a fast pass is unverified.

The board keeps the answer until the worktree's `HEAD` moves, so it must depend only on what is committed.

### App runs

The `[appruns]` runner is started as `<runner> --platform <platform> (--pr <n> | --ref <ref>) [--device <id>]`, with these in its environment:

| Variable | Meaning |
|----------|---------|
| `PULLMAN_RUN_DIR` | Where it writes its files |
| `PULLMAN_RUN_LANE` | The lane it runs for |
| `PULLMAN_RUN_HOME` | The runner's own directory. The board runs a copy, so this is where its siblings are |
| `PULLMAN_RUN_LOG_ATTACHED` | `1`: its standard output already is the log |
| `PULLMAN_RUN_PYTHON` | The board's Python interpreter, for a runner that calls `pullman` |

Per lane, it writes into `PULLMAN_RUN_DIR`:

- `run-<lane>`: one line each, in this order: pid, start epoch, pr, sha, branch, device, worktree, config, phase, step. `-` or an empty line means none. The phases `failed`, `closed` and `stopped` end a run. A run whose pid is dead in any other phase except `running` is shown as abandoned.
- `history-<lane>`: one line per finished run, `epoch|pr|sha|branch|ok`, with `ok` `1` for success.
- `run-<lane>.log`: the log. A line starting `app-run: streaming` marks where the build ends and the app's own output starts. A line holding `vitals cpu=<n> mem=<n> avail=<n> threads=<n> thermal=<word>` is charted.

Stop sends `SIGTERM` to the process group of the pid in `run-<lane>`.

`<runner> devices --json` prints a JSON array of devices, each `{"id", "name", "platform", "state"}`, optionally with `virtual` and `lane`. `id` is 1 to 64 letters, digits or `. _ : -`. `state` is `available`, `unavailable` or `unknown`.
