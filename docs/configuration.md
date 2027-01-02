# Configuration

Pullman reads TOML settings at startup. This page explains every section. [`pullman/board.example.toml`](../pullman/board.example.toml) holds the same keys as a commented template you can copy.

## Where the file lives

Pullman takes the first of these that exists:

1. The path `--config` names.
2. The path `PULLMAN_CONFIG` names.
3. `.pullman.toml` at the root of the main checkout.
4. `~/.config/pullman/<repo>.toml`, where `<repo>` is the directory name of the repo's main checkout.

A session that a board started is the exception. There, `pullman context`, `pullman doctor` and `pullman merge-check` read the config that board was started with, even when `PULLMAN_CONFIG` names another file. Pass `--config` to read a different one.

For the first three sources, Pullman then merges in `~/.config/pullman/<name>.toml`, named after the **board**. Set just the keys you want to override there. Only the project file can set `name` and `repo_root` when using overrides.

With no project file, the personal file is the whole config. Its filename comes from the **main checkout directory**. All linked worktrees find the same settings.

The board reads its config once, when it starts. Restart it after an edit.

### How the two files combine

- Tables merge key by key, and your personal file wins.
- These lists of tables combine entry by entry: `[[actions.buttons]]` and a lane's `devices` by `id`, and `[[github.steps]]`, `[[pools]]`, `[[providers]]` and `[[processes.interactive_apps]]` by `name`. An entry the project also has merges key by key, so name it and set only what differs. A button's `run` replaces the project's `command`, and the other way round. A new one goes after the project's.
- Any other value replaces the project's, including plain lists such as `required_checks`.

To drop an entry the project has, switch it off. An empty list, such as `buttons = []` under `[actions]`, drops them all.

```toml
# ~/.config/pullman/rocket.toml
[[actions.buttons]]
id      = "audit"
enabled = false

[[pools]]
name  = "build lanes"
total = 2
```

A step that still names a button you dropped stops the board at start, so set that step's `buttons` too. So does a button with `when = "waiting"` once you drop the last step that names it, so drop that button too.

`pullman doctor` lists the keys and sections nothing reads, with their file and the closest known name, so a typo such as `verdit` does not go unnoticed. It also lists an entry of your personal file that only says `enabled = false` and matches none of the project's. The board starts with them all the same. Keys in a section that is switched off are not checked.

## How sections turn features on

A section's presence turns its feature on. A feature whose section is absent is not drawn: no panel, no button, and the server refuses its actions. Only `[accounts]` is on without its section. A broken value stops the board at start with a message naming the file, the section and the key.

These sections also take `enabled = false`, which turns the feature off without deleting the section: `[github]`, `[worktrees]`, `[gate]`, `[processes]`, `[appruns]`, `[accounts]`, `[trunk_red]`, `[coordinator]`, `[review]`, and each entry of the lists of tables that [combine](#how-the-two-files-combine).

Paths expand `$VAR` and `~`. A relative path resolves against `repo_root`, except `[state] dir`.

## `name`

The board's name, shown in the header. It names everything the board owns: its sessions (`<name>-pr-<n>`, `<name>-work-<id>`, `<name>-ask-<id>`, ...), its state directory, its cookie and its temp directory. Two boards on one machine must have different names.

1 to 32 lowercase letters, digits or hyphens, starting with a letter or digit. Default: the repo directory's name.

## `port`

The loopback port the board serves on. `--port` overrides it for one launch, and `0` picks any free one.

Default: a port from 8700 to 8849 derived from `name`, the same on every start, so the board's URL and a `PULLMAN_TOKEN` link keep working across restarts. When that port is taken, the board tries the next ones in the range and says which it skipped. A port you set is never moved: when it is taken, the board refuses to start.

## `repo_root`

The repository the board reports on, relative to the config file. Default `.`, the file's own directory. A personal file in `~/.config/pullman/` defaults to the main checkout it is named after.

## `[state]`

Where the board keeps everything it must not lose: saved prompts and their trash, prompt backlogs, each session's conversation id and gate logs.

| Key | Default | Meaning |
|-----|---------|---------|
| `dir` | `~/.local/state/pullman/<name>` | The state directory. Use an absolute path or `~`: it is never resolved against `repo_root`, so it cannot land inside a checkout |

`--state-dir` overrides it for one launch. `PULLMAN_STATE_ROOT` moves the default root for every board.

## `[theme]`

The page's accent and fonts. The status colours (healthy, waiting, stuck) are fixed, so every board reads the same way. The accent means project identity and "running", never status.

| Key | Default | Meaning |
|-----|---------|---------|
| `accent_day` | the accent of the theme picked in Settings | The accent in day mode |
| `accent_night` | the accent of the theme picked in Settings | The accent in night mode |
| `font_ui` | system UI font | CSS font-family list for text |
| `font_mono` | system monospace font | CSS font-family list for code and numbers |
| `font_display` | system UI font | CSS font-family list for headings |

`[theme.day]` and `[theme.night]` override the page's own colour tokens per theme. A key is a custom property from `pullman/web/board.css` without its `--`, such as `bg`, `surf`, `ink`, `mut`, `line`, `ok`, `warn` or `bad`. Keep text at a 4.5:1 contrast ratio on its background. The tint behind a status follows the `ok`, `warn`, `bad` or `merged` you set, unless you also set the tint itself, such as `ok-wash`.

```toml
[theme.night]
bg = "#0f1115"
```

## `[sessions]`

| Key | Default | Meaning |
|-----|---------|---------|
| `terminal` | `"iterm"` on macOS, `"none"` on Linux | The window a session opens in when you ask for one outside the page. `"none"` hides that action. A list of arguments runs that emulator, with `"{command}"` replaced by the session's command, word for word, with no shell in between |

```toml
[sessions]
terminal = ["kitty", "{command}"]
```

## `[github]`

Open pull requests, read with `gh`, and the merge queue. Leave it out for a repo with no remote. The other panels then take its width.

| Key | Default | Meaning |
|-----|---------|---------|
| `repo` | required | `owner/name` |
| `trunk` | `"main"` | The branch a pull request's distance is measured against |
| `trunk_patterns` | `[]` | More branches a pull request may target without counting as stacked, such as `["release-*"]`. Only `*` and `?` are wildcards |
| `author` | every author | Only this author's pull requests, such as `"@me"` |
| `verdict` | see below | Where a pull request's verdict comes from: `"checks"`, `"artifacts"` or `"none"` |
| `required_checks` | every check | Names counted in the checks verdict. Each listed check must succeed before merging. |
| `required_approvers` | none | GitHub logins whose approval is required on the current head before merging |
| `cache_seconds` | `120` | How long a `gh pr list` reading is served before a background refresh |
| `probe_seconds` | `5` | How often to ask GitHub whether the open list, a running check or a check run again from the board changed. A "not modified" answer costs no rate limit, and a change refreshes the reading at once. `0` leaves the reading to `cache_seconds` |
| `stale_days` | `30` | A pull request that has not moved in this many days is stale |
| `behind_warn` | `25` | A gate that passed this many commits behind trunk needs a fresh run |
| `limit` | `100` | How many open pull requests to ask for |
| `check_noise_seconds` | `5.0` | Hide faster failures from the checks display. Merge requirements still inspect every in-scope result. |

The verdict decides which column a pull request sits in:

- `"checks"` reads its GitHub checks on the head commit. Passing is green, failing is red, and a pull request with no checks is never green. This is the default when `[gate]` names no labels.
- `"artifacts"` reads the local gate records `[gate] labels` names. This is the default when it names some, and it is refused without them.
- `"none"` gives no verdict. A pull request up for review sits in Review, and a draft or one with changes requested stays in progress.

With `"checks"` or `"none"`, GitHub's review decision counts too: a required review holds a pull request back from ready, and changes requested keep it in progress.

### Merge requirements

Set the rules in the trusted checkout or its personal config. For example, a project can require two jobs and an approval from its review app.

```toml
[github]
repo = "mintkite/rocket"
required_checks = ["lint", "test"]
required_approvers = ["review-helper[bot]"]
```

The queue shows which reviewers still need to approve the current commit. The board checks both lists live when you press **Merge**. The merge skill runs the same check again immediately before merging. To see what is missing, run this from the main checkout with the full head SHA.

```bash
pullman merge-check --repo mintkite/rocket --pr 42 --head "$sha" --json
```

Exit 0 means GitHub reports an open, mergeable, non-draft PR, the head still matches and all requirements passed. Exit 1 means blocked or unreadable. Exit 2 means a configuration or usage error. The command never merges. A caller must still pin the checked SHA with `gh pr merge --match-head-commit`.

The checks display keeps GitHub’s usual treatment of skipped and neutral jobs. Merge eligibility is stricter. Each named check needs a successful result. With an explicit list, optional jobs can be pending or failing if GitHub still allows the merge. Skipped, neutral, missing or pending results do not qualify. Without a list the command checks all reported jobs, allowing skipped jobs. Use exact GitHub logins, including `[bot]` for apps. Each listed reviewer must have a standing approval on that commit. A dismissal or request for changes cancels it. Comments and thread replies leave it in place.

Keep branch protections on GitHub too. They apply to everyone, including people using a different client. Pullman's lists can add requirements but cannot override a GitHub block. Configure a bot under `[github.review_bot]` separately if you also want Converge to ask it for reviews.

### `[github.review_bot]`

A bot that reviews every pull request on GitHub, such as Kestrel. Converge follows this bot's review instead of running its own: it waits for the bot's check on the pushed head, fixes what holds the pull request up, and gates on CI. `pullman context` prints the table for converge to read.

| Key | Default | Meaning |
|-----|---------|---------|
| `login` | required | The bot's GitHub login, such as `"kestrel-review"` |
| `check` | required | The check run the bot gives its verdict through, such as `"Kestrel"` |
| `also` | `[]` | Bots whose comments are read when they have spoken, but never waited for, such as `["coderabbitai"]` |
| `ci_skip` | `[]` | Checks the CI gate leaves out besides `check`, such as one that stays pending until a human reviews |
| `request` | none | The comment that asks the bot to review, posted when it has not reviewed the head on its own, as on a draft. Converge withholds `/manki review` because it restarts paused reviews. |

Converge puts these values in shell commands, so none of them may hold a single quote or a newline.

### `[[github.steps]]`

A step of the repo's own on every pull request card, next to the built-in Review, Checks and Merge steps, and Gate on a board whose `verdict` is `"artifacts"`. A step reads one GitHub check and, optionally, two labels. A card has room for three such steps.

| Key | Default | Meaning |
|-----|---------|---------|
| `name` | required | The step's caption on the card, at most 16 characters. It cannot be `Review`, `Gate`, `Checks` or `Merge` |
| `check` | required | The check the step reads. A failed check reads failed, a passed one done |
| `waiting_label` | none | A label that says the step waits on the author. The card reads "your turn" while it is on the pull request |
| `done_label` | none | A label that says the step is done, whatever the check says |
| `buttons` | `[]` | Ids of `[[actions.buttons]]` buttons with `run`. While the step is not done, the card offers the first one that fits the pull request (see `when`) as a press on the step |
| `in_verdict` | `true` | `false` keeps the check out of the verdict unless it failed. It needs `verdict = "checks"` and a `waiting_label`, and the check cannot also be a required check |

The card no longer shows the labels a step reads, since the step says the same.

Use `in_verdict = false` for a check that stays pending until the author does something, such as a hygiene bot that waits for a self-review. Once every other check passed, a pull request with the `waiting_label` reads "waiting on Self-review", with the step's own name, and is not ready to merge. A draft does not wait, and neither does a pull request with changes requested. The check can stay pending for other reasons, such as a missing approval, so without the label it does not hold up the verdict. The [merge requirements](#merge-requirements) still count it when `required_approvers` is set without `required_checks`. List the checks a merge needs in `required_checks` to leave it out.

```toml
[[github.steps]]
name          = "Self-review"
check         = "Author checklist"
waiting_label = "waiting-self-review"
done_label    = "ready-for-human"
buttons       = ["selfreview", "selfreviewed"]
in_verdict    = false
```

[`[[actions.buttons]]`](#actionsbuttons) shows the two buttons this step names.

This replaces the `[github.self_review]` table of older versions. A config that still has one keeps working: the board reads it as such a step, with a Self-reviewed button that posts its `comment`, and `pullman doctor` says so.

## `[review]`

Pull requests waiting on your review, in the main panel's To review tab. Needs `[github]`.

| Key | Default | Meaning |
|-----|---------|---------|
| `command` | required | A command, as a list of arguments, that prints a JSON list such as `[{"number": 412, "why": "approved, self-reviewed"}]`. `why` is optional |
| `ttl` | `300` | Seconds between runs |

The command runs in the main checkout. With `[github] author` set, each listed pull request is read on its own, so the list can show other people's work.

What makes a pull request ready is the repo's own rule, so it belongs in this command. When a bot or a workflow labels the ones that need a person, ask for that label:

```toml
[review]
command = ["gh", "pr", "list", "--repo", "owner/name", "--label", "ready-for-review", "--search", "draft:false -author:@me", "--limit", "50", "--json", "number"]
```

## `[worktrees]`

Which worktrees exist, and whether each is dirty. An empty `[worktrees]` turns it on with the defaults.

| Key | Default | Meaning |
|-----|---------|---------|
| `dirty_check` | `"background"` | `"background"` inspects each worktree off the request path. `"off"` skips it, and then no worktree is ever reported as gated |
| `cache_seconds` | `15` | How long the worktree list is cached |
| `dirty_cache_seconds` | `60` | How long each worktree's dirty state is cached. A clean worktree is read again only after five minutes, unless git, a run record or a gate record was written in it since |

## `[gate]`

What the Run gate button runs, and how gate records are read. A gate run records itself as a JSON file under `dir` in the worktree. The board calls a worktree gated once every label has a passing record for its exact tree.

| Key | Default | Meaning |
|-----|---------|---------|
| `run` | none | The command Run gate starts in the pull request's worktree, in a login shell. Without it there is no Run gate button, and the board still reads records a gate run elsewhere left |
| `dir` | `".gate-runs"` | Where a gate run records itself, relative to each worktree |
| `labels` | `[]` | The labels a worktree needs a passing record for before it counts as gated. Empty means the board never claims anything is verified |
| `tier_script` | none | A script that answers whether a fast pass is enough for a worktree. A relative path starts at the main checkout. [The tier script](contract.md#the-tier-script) says how it is called and what it prints |
| `tiered_labels` | `[]` | The labels `tier_script` judges. A fast pass of one counts only when the script says `fast` is enough. Every other pass is a plain pass |
| `push_subset_label` | none | The label a push hook also records. Such a pass ran only part of the gate, so it vouches for nothing until the gate itself runs. A [gate record](contract.md#gate-artifacts) of any label can say the same with `partial` |
| `blocked_exit` | none | The exit code (1 to 255) a gate uses to say it was refused before it ran |
| `superseded_exit` | none | The exit code (1 to 255) a gate uses to say a newer run replaced it |

Without `blocked_exit` and `superseded_exit`, every non-zero exit is a failure.

## `[actions]`

What the pull request view's buttons type into the pull request's session. A button with no command is not drawn, so with no section the view only starts a plain session.

`preset = "pullman"` types `/pullman:converge`, `/pullman:rebase {base}` and `/pullman:merge {pr}`. These are skills of the Claude Code plugin in the repo's `plugin/`, so [install it first](getting-started.md#pull-request-skills). `pullman init` sets this preset and the work prefix below when the plugin is installed, and `pullman doctor` reports the plugin as broken when the preset is set and the plugin is not installed. The built-in Converge action also runs on [Codex and Antigravity](getting-started.md#converge-with-codex-or-google-antigravity) through the board. Other plugin skills require Claude Code. For new tasks, `[work] prefix = "/pullman:pr "` types each prompt after the plugin's `pr` skill.

| Key | Meaning |
|-----|---------|
| `preset` | Fills all three buttons at once. `"pullman"` types the skills of Pullman's Claude Code plugin, `"claude-toolbox"` a set of skills of the same names without the `pullman:` prefix. A key set beside it replaces that one |
| `converge` | Converge. Runs in the branch's worktree, so it needs one |
| `rebase` | Rebase |
| `merge` | Merge. Runs in the main checkout, since merging may remove the worktree |

A command can use `{pr}` (the number), `{base}` (the branch it targets) and `{branch}` (its own branch). It must be one line. An empty string removes a button the preset would draw. A command that starts with `/` or `$` calls a skill: it is typed as `/name` into Claude and as `$name` into Codex.

```toml
[actions]
converge = "/converge"
rebase   = "/rebase {base}"
merge    = "/merge {pr}"
```

### `[[actions.buttons]]`

Buttons of your own. They stand in a row at the top of the pull request's side panel, in the order of the config. A button with `command` starts a fresh session of its own on each press, `<name>-pr-<n>-<id>`, in the main checkout and types the command into it. A button with `run` starts no session. The board runs the shell command itself in the main checkout, in a login shell, and shows whether it worked.

| Key | Meaning |
|-----|---------|
| `id` | 1 to 12 lowercase letters. It names the session, so it cannot be another button's key, `open`, `main`, `work` or a board session's name |
| `label` | The button's text |
| `command` | What it types, with the same `{pr}`, `{base}` and `{branch}` |
| `run` | Instead of `command`, a shell command the board runs, which may also name `{head}`, the pull request's head commit. `GH_REPO` is set to `[github] repo`, so `gh` acts on the board's repository |
| `when` | Optional. `"draft"` or `"ready"` draws the button only on a pull request in that state, and the board refuses it on any other. `"waiting"` draws it only on your own pull request that is not a draft, while a `[[github.steps]]` step that names the button has its `waiting_label` on, and it needs `run` |
| `confirm` | Optional question asked before a press, with the same fields as `run` |
| `hint` | Optional text shown on hover |

```toml
[[actions.buttons]]
id      = "audit"
label   = "Audit"
command = "/audit {pr}"
hint    = "Read-only audit of the change"
```

In `run`, each field reaches the shell as a variable, so a branch name can never run as code. Write a field bare or inside double quotes. Inside single quotes it stays unexpanded. The board refuses the run when the pull request got a new commit after the page showed it. For example, two buttons that post the author's self-review for the exact commit you read. The first is for a draft and takes it out of draft. The second is for a pull request whose step waits:

```toml
[[actions.buttons]]
id      = "selfreview"
label   = "Ready + self-reviewed"
run     = "gh pr ready {pr} && gh pr comment {pr} --body \"/self-reviewed {head}\""
when    = "draft"
confirm = "Mark #{pr} ready and post /self-reviewed for {head}?"

[[actions.buttons]]
id      = "selfreviewed"
label   = "Self-reviewed"
run     = "gh pr comment {pr} --body \"/self-reviewed {head}\""
when    = "waiting"
confirm = "Post /self-reviewed for {head} on #{pr}?"
```

## `[work]`

| Key | Default | Meaning |
|-----|---------|---------|
| `prefix` | none | Text typed before a new task prompt, such as a command that plans, branches and opens a pull request. With a prefix, the New dialog offers a switch to use it. Without one, a prompt goes into a plain session as it is |

A task session starts in the main checkout, so a prefix that creates its own worktree keeps the checkout clean.

## `[converge]`

How Converge runs on this repo. The board selects the model, and `pullman context` reports the `push` and `territories` set here and the model Converge would use: the Converge model picked in Settings, else the `model` set here, else the PR sessions model picked in Settings, else the default model in Settings, else `[claude] model`.

| Key | Default | Meaning |
|-----|---------|---------|
| `model` | Board default | Model for new Converge sessions, including runs requested by the coordinator. Accepts a Claude model, `codex`, `codex:<model>` or `antigravity:neon`. A Converge model picked in Settings wins over it, and `pullman request converge --model` wins over both for one run |
| `push` | `"each-fix"` | When converge pushes its fix commits. `"each-fix"` pushes after every fix, so the pull request always shows them. `"ready"` keeps them in the worktree and pushes once, after a `READY` verdict and a passing gate |
| `territories` | `[]` | Top-level directories that hold one deliverable per subdirectory, such as `["apps"]` for `apps/ios` and `apps/web`. When a fix on a branch of one reaches another, converge asks whether to keep it. Empty means converge never asks |

The board hosts `/converge` and `/pullman:converge` (also spelled with `$`) for Codex and Antigravity. This requires Node.js. The selected model handles each role in a separate conversation. A paired review runs two independent reads on that model. Claude keeps its native workflow and model tiers. A custom command keeps its own behavior and cannot use Antigravity.

Use `"ready"` when a push runs a slow hook, such as the whole test suite: the next fix usually replaces what was pushed, so each push before the last is spent for nothing. Until that one push, the fix commits exist only in the worktree, and the pull request view marks them as not pushed. A repo with `[github.review_bot]` still pushes after every fix, because the bot reviews only what is pushed.

## `[claude]`

How the board launches Claude.

| Key | Default | Meaning |
|-----|---------|---------|
| `command` | `"claude"` | The command that starts Claude, for a session and for the short calls that title a new task card, file it into your categories, review those and read what a session left unfinished. The board also starts it once a day, after an update and after a change of this command or of Claude's account or settings, to ask which effort levels its models take and which one each runs at by itself |
| `permission_mode` | none | Passed as `--permission-mode`: `default`, `acceptEdits`, `plan`, `auto`, `dontAsk` or `bypassPermissions`. Unset, Claude prompts as it normally does |
| `model` | Claude's own default | The model a session gets when neither its card nor the default model in Settings names one: `fable`, `opus`, `sonnet`, `haiku` or a full model id |
| `brief_dir` | none | A directory with your own `ask.md`, `task.md`, `pr-session.md`, `coordinator.md` or `trunk-red-lead.md`, used before the board's built-in briefs. To add to a brief, use [extra rules](#extra-rules-for-a-skill-or-a-brief) |

In conversations, Pullman links GitHub URLs and references like `owner/repo#123`. A bare `#123` stays plain text because a conversation can cover multiple repositories. If you supply your own briefs, ask agents to include the owner and repository in replies and questions.

Permission prompts in Settings overrides `permission_mode` for this board, and never for another repo's. Switching prompts off starts later sessions with `bypassPermissions`. Switching them on drops a configured `bypassPermissions`. The choice is stored in the state directory. See [Security](security.md#claude-sessions).

## Extra rules for a skill or a brief

A repo or a person can add rules to one of Pullman's skills or built-in briefs, and keep getting Pullman's own updates to it. Write them as plain Markdown in a file named after the skill or the brief:

- **Skills of the Claude Code plugin:** `check`, `converge`, `fix`, `merge`, `pr` and `rebase`.
- **Briefs of the board's own sessions:** `ask`, `coordinator`, `pr-session`, `task` and `trunk-red-lead`.

Every file that exists is used, and a later one wins where two disagree:

1. `~/.config/pullman/rules/<file>.md`: yours, for every repo.
2. `.pullman/rules/<file>.md` in the main checkout: the repo's, shared with everyone who works on it.
3. `~/.config/pullman/rules/<name>/<file>.md`: yours, for the board called `<name>`.

A repo with an app for two platforms could keep this in `.pullman/rules/check.md`:

```markdown
- When a change touches one app, say whether the other one needs it too.
- Never call a pull request ready while its screenshots show the old screen.
```

The rules add to the built-in text or change it. They are told never to loosen the safety rules, such as never merging around a failed check, or never merging an outside contribution without the owner's approval for that pull request at its current head. That is an instruction and not a lock, so keep branch protection on. The repo's rules are those of whatever the main checkout has checked out. A copy in another worktree has no effect, but a pull request checked out in the main checkout supplies the rules for its own review. So review an outside pull request in its own worktree. Pullman finds the main checkout from a linked worktree only when the repo's shared git folder is named `.git`. So a skill run in a linked worktree of a bare clone, a submodule or a repo made with `--separate-git-dir` gets no repo rules. Neither does one in a submodule or another repo inside a linked worktree.

In those setups a pull request can also switch off or swap the rules you wrote for one board. Pullman then reads the `.pullman.toml` of the branch in the worktree, and its `name` picks the folder in the third place above. The branch cannot add rules of its own this way. Keep a rule that every review must follow in `~/.config/pullman/rules/<file>.md`, which applies whatever the name is. The branch's `.pullman.toml` also picks the gate command there, so read it before you start a skill on the pull request.

A session gets the rules for its brief when it starts, and a Claude session again when it resumes. A resumed Codex or Antigravity conversation keeps the brief it started with, so a rule added or changed later reaches only new ones.

`pullman context --rules check` prints what a skill gets, and `pullman doctor` lists the files in use. A rule that every session needs belongs in `CLAUDE.md` or `AGENTS.md` instead. To replace a whole brief, use `brief_dir` in [`[claude]`](#claude).

## `[codex]`

| Key | Default | Meaning |
|-----|---------|---------|
| `command` | `"codex"` | The command that starts Codex |

With Codex installed, its models join the model picker, and a session on a Codex model runs Codex. Chat, the coordinator and the trunk lead always run Claude. Chat offers Claude models only and requires Claude Code 2.1.248 or later for restricted mode. That mode ignores a login set through `apiKeyHelper` or `env` in Claude's settings files, as [Chat permissions](security.md#chat) explains. The default effort in Settings applies to every model that has that level. Without one, or on any other model, a new session starts at the level the picker names beside Default. That is the model's default from your own Claude or Codex settings, and the board sends it, so it wins over a project's own `effortLevel` or `model_reasoning_effort`. While the picker says only Default, the agent decides. That is so where the project's own config names a model and the session names none, for every Claude model where the project's Claude settings set `CLAUDE_CODE_EFFORT_LEVEL` under `env`, which overrides any level the board sends, and for Codex whenever its config or `command` selects a profile, or its `command` sets a level or a model. Switching the model of a running session keeps its level, unless the new model does not take it. With permission prompts off in Settings, Codex starts without approvals or sandbox. Otherwise its own `~/.codex/config.toml` decides.

## `[[pools]]`

Shared resources your build scripts hand out. Each `[[pools]]` entry is one pool, of one of two kinds:

- `kind = "slots"` is a counting semaphore: a directory of `slot-N` lane files and `wait-PID` tickets that your build script writes. The first slots pool is the build lanes panel, and each further one draws beneath it as a compact strip.
- `kind = "leases"` hands out one device per holder, as `lease-<key>` files.

| Key | Kinds | Default | Meaning |
|-----|-------|---------|---------|
| `kind` | both | required | `"slots"` or `"leases"` |
| `name` | both | required | The pool's name, unique on this board |
| `dir` | both | required | The directory the pool's files live in |
| `total` | slots | required | How many lanes, at least 1 |
| `reserve` | slots | `0` | Lanes held back for interactive builds, from the top |
| `control` | slots | none | Your lane script. The queue controls appear only when it has a `reprioritize` subcommand |
| `control_pool` | slots | none | How the control script names this pool, passed as `--pool`. Without it a second pool's queue is read-only |
| `long_hold_seconds` | slots | `1800` | A lane held longer than this is flagged. Nothing is killed |
| `typical_samples` | slots | `8` | How many recent holds of a label make up its typical duration |
| `history_lines` | slots | `5000` | How many log lines to search for them |
| `key` | leases | `"key"` | What the part after `lease-` means, used as the row label |
| `fields` | leases | `[]` | The lease file's lines in order. Line one is always the owner pid |
| `queue_dir` | leases | none | Where callers queue for a device, one `wait-<pid>` or `urgent-<pid>` ticket each. Without it the pool shows no queue |
| `queue_fields` | leases | `["epoch"]` | The ticket's lines in order: any of `epoch`, `limit`, `worktree` and `kind` |
| `queue_kind` | leases | none | For a queue several pools share: only tickets whose `kind` line equals this |

A lane file holds the pid, start time, label, worktree and branch of its holder. A lease whose owner pid is dead is reported as leaked.

## `[processes]`

Build work running outside the lanes. The lane pool only bounds builds that ask it for a lane. This panel reads the process table and reports each matched build whose ancestry reaches no lane holder.

| Key | Default | Meaning |
|-----|---------|---------|
| `cache_seconds` | `10` | How long a `ps` reading is cached. It is refreshed in the background |
| `patterns` | built-in set | Replaces the build patterns. The built-in set covers rustc, clippy-driver, cargo, the Swift and Kotlin compilers, xcodebuild, the Gradle and Kotlin daemons, and Cargo's test and bench binaries |
| `extra_patterns` | `[]` | Added to the patterns |
| `daemon_patterns` | Gradle, Kotlin and sccache daemons | Build daemons that idle between builds by design, matched as substrings of the command line |
| `active_cpu_percent` | `5.0` | A process above this CPU counts as building |
| `young_seconds` | `180` | A process newer than this is not judged by CPU yet |
| `remnant_idle_seconds` | `600` | How long a quiet process may idle before it is a leftover |
| `alert_unslotted` | `3` | How many running builds outside the lanes an alarm needs |
| `alarm_load_per_core` | `4.0` | Load average per core that raises an alarm |
| `alarm_cpu_percent` | `400.0` | Total CPU outside the lanes that raises an alarm. 400 is four cores' worth |
| `alarm_rss_gb` | `8.0` | Total resident memory outside the lanes that raises an alarm |
| `alarm_pressure_level` | `4` | Memory pressure that raises an alarm: 1 normal, 2 warning, 4 critical |
| `agent_process` | `"claude"` | The agent process a build's ancestry is checked for first |
| `terminal_markers` | `/usr/bin/login`, iTerm, Terminal | How a login shell reaches a terminal on this platform |
| `gradle_markers` | `["gradle"]` | What a lane holder's process tree must mention for a busy Gradle daemon to count as working for it |
| `top` | `8` | Rows shown. The counts always cover everything |
| `wedge_cpu_percent` | `1.0` | A lane past its `long_hold_seconds` whose whole process tree is under this CPU is reported wedged |

A pattern's first word names the executable and must equal its basename, unless it contains a `/`, in which case it matches the command line as a path. Every later word must appear in the command line. So `rustc` catches any rustc and `java GradleDaemon` catches only that JVM.

An alarm needs at least `alert_unslotted` running builds and one of the load, CPU, memory or pressure signals. Parked daemons and idle leftovers never raise one.

### `[[processes.interactive_apps]]`

An app a person builds from, such as an IDE. A busy build whose ancestry reaches the app is shown in a reserved lane. None are configured by default.

| Key | Meaning |
|-----|---------|
| `name` | The app's name. Required, and not `terminal` |
| `match` | Required. Patterns that match the application itself, never a toolchain it bundles |
| `label` | The lane's label. Default `"<name> build"` |
| `services` | Processes the app builds through that match no build pattern |

```toml
[[processes.interactive_apps]]
name     = "Xcode"
match    = ["Xcode.app/Contents/MacOS/Xcode"]
services = ["XCBBuildService", "SWBBuildService"]
```

## Google Antigravity

1. Install [Antigravity CLI](https://antigravity.google/docs/cli/) and make sure Pullman can find `agy` on your PATH. Check `agy acp --help` and `agy login --status`.
2. Choose **Settings → Accounts → Google Antigravity → Add account**. You can also use `pullman accounts add antigravity`. This links the Google login already used by Antigravity on this machine. If signed out, choose your personal Google subscription in the browser and paste the authorization code into Pullman. The CLI keeps your login.
3. Create a task card and choose **Gemini 4 Neon**. Work starts in Agent view in the main checkout, without the board's work prefix. Ask for a worktree in your prompt if needed. The agent must confirm Neon before receiving the prompt. If unavailable, check `agy models` for access. The setting for default models and the agents that handle PRs stay unchanged.

The status bar shows the Gemini five-hour and weekly limits when `agy usage --json` reports them. **Sign in again** reconnects the same email. Google [shares its login across local apps](https://antigravity.google/docs/install/?tab=cli), so Pullman links one Google login at a time. If you change Google accounts, end open Google sessions, remove the old link and add the new one. Removing the link leaves Antigravity signed in.

## `[accounts]`

The agent accounts on this machine and their limits. Every board shares them, and this is on without the section. The status bar along the bottom of the page has a box for each installed agent: the account in use, the limit nearest its end, a model's own limits such as Fable's among them, and a bar segment for every limit. Holding the pointer on a box shows every limit and when it resets, and a click opens a table of that provider's accounts to switch between. Context and the cost of a conversation stay in the agent view. Settings, Accounts shows each one with its sign-in and every limit its provider reports, such as Claude's weekly Fable limit. Picking an account starts that provider's new sessions on it at once, on every board, and moves running ones over as each comes to rest, in the terminal or the agent view.

Accounts are added, signed in again and removed in Settings, Accounts, or with [`pullman accounts`](contract.md#pullman-accounts) in a terminal, not here. Sessions start only on an account added there, never on the logins your terminal has in `~/.claude` and `~/.codex`, and an agent's first account added is in use until another is picked. The board checks the account in use every 5 minutes and the others every 15. Opening the table from the status bar checks them all at once when any check is more than a minute old.

Claude and Codex each take two kinds of account, and you can add both side by side. **Add account** asks which one:

- **A subscription.** You sign in with your Claude or ChatGPT account, and sessions use what its plan includes.
- **API usage.** The provider bills what sessions use. For Claude you sign in to the [Claude Console](https://platform.claude.com), so there is no key to paste, and Pullman takes no bare Anthropic API key. For Codex you paste an [OpenAI API key](https://platform.openai.com/api-keys). Codex only finds out whether the key works when a session first uses it. After you replace a key, new sessions use it, and one that is running may have to be started again.

An account that pays by API usage has no plan limits. The status bar and Settings say so in place of the numbers. The board never offers to switch to one, because using it costs money, but you can pick it like any other account.

Under [`pullman host`](architecture.md#the-host) the host keeps the accounts once for every repo, and each repo's page reads them, and the sign-in under way, from `/host/api/accounts`. Every account action posts there: Check now posts `{"op": "refresh"}`, picking an account posts `{"op": "use", "provider": "claude", "account": "<id>"}`, and adding, signing in again, pasting a sign-in code, closing the sign-in and removing post `add`, `sign_in`, `code`, `cancel` and `remove` with the same fields as a board's `/api/account`. An `add` with `"api": true` is for an account that pays by API usage, and a pasted API key is posted with `code`, as a sign-in code is. Like every POST to the host, each needs its token, its own Origin and a JSON body. The host switches once and asks every running board to move its sessions, and its answer names a board that did not take the switch at once. That board takes it on at its next poll. A board under a host checks nothing on its own.

| Key | Default | Meaning |
|-----|---------|---------|
| `enabled` | `true` | `false` hides the accounts on this board. Its sessions still start on the account in use |

From 90% of a limit, or once a limit cuts a session off, the board offers another account with room: at most 70% of any limit used. Of those it offers the one whose weekly limit resets first, since that room is lost unused at the reset, and says when that is. Of two that reset together it offers the one with more room. It never switches by itself.

`command`, `switch_at` and `ttl` set up the external account tool of older versions. They do nothing, and `pullman doctor` names them.

## `[trunk_red]`

A broken trunk: the repo's record of claims against it, and optionally a session that fixes them.

| Key | Default | Meaning |
|-----|---------|---------|
| `script` | the built-in `ci_red.py` | A script that answers `--repo <checkout> list --json` with the open claims. It runs in the main checkout |
| `lead` | `false` | Keep one Claude session, `<name>-trunk-red-lead`, fixing every open claim. It restarts with a growing delay if it dies |
| `ttl` | `60` with the built-in script, `15` with your own | Seconds between reads |
| `session_env` | `{}` | Environment variables set on the lead's launch line, such as `{ ROCKET_TRUNK_RED = "1" }` |

With the section, the header shows a band while the trunk is red.

The built-in script reads GitHub CI through `gh`, so a repo needs no claim record of its own. Each workflow whose latest finished push run on the default branch failed is one claim, `ci-<workflow>`, listing its failed jobs. One failed run is `suspected`. Two in a row, or a failed re-run, make it `confirmed`. The claim closes once the workflow passes again. `release <id>` re-runs the failed jobs, for a failure that does not reproduce. Each read makes two GitHub calls, plus one per workflow and one per red workflow, which is why its `ttl` defaults to a minute.

## `[coordinator]`

One always-running session, `<name>-coordinator`, that steers every open pull request towards merge. It runs in the main checkout, briefed by `prompts/coordinator.md` (or your own in `[claude] brief_dir`). The board restarts it with a growing delay if it dies, and resumes its conversation unless the limits below say to start a fresh one.

| Key | Default | Meaning |
|-----|---------|---------|
| `every_minutes` | `30` | The board wakes the session when a pull request enters a state with something to do, at most this often |
| `heartbeat_minutes` | `120` | Wake it after this long with nothing to do. At least `every_minutes`. A heartbeat that follows another with nothing new in between waits a day, unless `merge` is on and a pull request is merge-ready |
| `model` | the board's default | The model it runs on |
| `merge` | `false` | Whether it merges the merge queue itself, one pull request at a time in its merge order. The switch in its view overrides this and is kept on this machine |
| `health_every_minutes` | `60` | How often the session is told about the machine's health. The button reads it every tick |
| `swap_alarm_gb` | `16` | Swap use that counts as a problem |
| `disk_alarm_gb` | `50` | Free disk below which it counts as a problem |
| `fresh_above_tokens` | `100000` | Once its conversation holds this much context, its next wake starts a fresh conversation |
| `fresh_when_idle_tokens` | `80000` | The same limit for a wake after an hour of silence. By then Claude has dropped its cache of the conversation, so resuming it pays for all of it again |

With the section, the merge queue's two middle columns say who has each pull request. The coordinator works on the ones in **Coordinated**, with those nearest to merging at the top, and leaves the ones in **WIP** alone. A pull request up for review starts in Coordinated. A draft, a stacked one, one that has not moved in a week and one without a local worktree start in WIP. One that has not moved in `stale_days` is in the Stale column until you hand it over, and goes to WIP if you take it back. Drag a card to the other column, or press **Hand over** or **Take back** on it, to change that. The choice is kept on this machine and beats the defaults, so a draft you hand over is rebased and converged like any other pull request, and the coordinator neither works on nor merges one you take back until you hand it over again. A pull request without a worktree cannot be handed over, and neither can a stacked one, whose base is another branch than the trunk or a `trunk_patterns` match. Once it targets the trunk it follows the rules above, with any choice you made before. Starting a converge through the board, from the button or with `pullman request converge`, hands the pull request over too, also a draft or one you took back before. With `merge` on it is then merged once it is ready. A converge the coordinator starts itself hands nothing over, so one you took back stays yours. The board knows it by the `from` field of its request, the coordinator's session name, which every pass tells it to send. Taking one back does not stop a session already running on it. To keep the coordinator off one that is being converged, take it back after the converge started.

A fresh conversation carries over only what the session keeps in `state.json`, so a brief of your own must have it write that file before it ends a turn. A conversation the board started fresh is replaced again only once it holds half as much again as it did at its first pass, so a session that needs most of the limit just to start is not restarted on every wake.

A health problem shows on the Coordinator button and is handed to the session when it first appears. One that clears and comes back is handed over again at most once a day. The session writes its report to `workflow/coordinator/report.json` in the state directory, and the header shows it.

The Coordinator button opens a briefing built from that report, not the session's terminal. At the top is what its last pass changed, then its questions as a card with a tab each: what it asks, the background, and answers to pick from, or a field for your own words. The same questions are listed under **Needs you** in the merge queue, and the count on the Coordinator button is how many wait. A question that a pull request's own session already asks is left to that session. One you answered waits again if the coordinator read the answer and still asks, or restarted without reading it. **Keep as a standing ruling** asks it to apply that answer to every later case like it. Below come the pull requests ready to merge in its merge order, each with why it sits there and a Merge button, then every other pull request it works on with what it waits on. Last is what it did: each pass names what woke it and lists the lines the session wrote to `workflow/coordinator/actions.log` during it, with passes that did nothing in a row as one line. A message or an answer you sent shows what the session replied, once the turn that read it has ended. The message box at the bottom sends it a message of your own with Enter. Over it stands whether the session rests or works and when it wakes next, and under it a switch for whether it merges by itself, and any problem of the machine. **Open in terminal** in the top bar shows the session itself. The Coordinator button's tooltip also says how many pull requests are in scope and how many are left alone, by reason: in draft, dormant, without a worktree, stacked on another branch or taken back. With `merge = true` it names each reviewed pull request that cannot merge, and why.

## `[appruns]`

A Run button that builds a pull request onto a device, with a menu to pick another one, and a runner page with each lane's live log. Leave it out and none of those are drawn.

| Key | Default | Meaning |
|-----|---------|---------|
| `runner` | none | Your runner script. The Run button starts it. Without it the runner page is read-only |
| `dir` | a private temp directory for the board | Where the runner records each lane |
| `ttl` | `3` | Seconds between reads |

The runner is started with `--platform <platform>`, `--pr <n>` or `--ref <ref>`, and `--device <id>` when a device was picked. `PULLMAN_RUN_LANE`, `PULLMAN_RUN_DIR`, `PULLMAN_RUN_HOME` and `PULLMAN_RUN_PYTHON` (the board's interpreter) are set. It writes `run-<lane>`, `history-<lane>` and `run-<lane>.log` into `PULLMAN_RUN_DIR`. `board.example.toml` describes their formats.

### `[appruns.lanes.<id>]`

One table per thing that can run at once, such as a phone and a desktop build. At least one is required. The id is lowercase letters, digits and hyphens.

| Key | Default | Meaning |
|-----|---------|---------|
| `label` | the id | What the runner page and the picker call the lane |
| `platform` | the id | What the runner is told to build, as `--platform` |
| `source` | `"runner"` with a runner and no listed devices | Where devices come from: `"runner"` runs `<runner> devices --json`, `"adb"` lists the phones adb has attached and this machine's emulators |
| `devices` | `[]` | Devices this lane always offers, as `{ id, name, virtual, devicectl }` tables |
| `pr_labels` | `[]` | A pull request with one of these labels runs on this lane first |
| `default` | `false` | The lane a pull request runs on otherwise. At most one |
| `pair` | `false` | Offer to pair a phone by QR code for wireless debugging. `adb` lanes only |
| `preferred` | none | Part of a device id to offer first |
| `hide_avd_prefixes` | `[]` | Emulators to leave out, by name prefix. `adb` lanes only |
| `empty_log_note` | none | What the runner page says while the app has written nothing yet |

A device `id` is 1 to 64 letters, digits or `. _ : -`. `devicectl` names an Apple device as `xcrun devicectl list devices` lists it, so its state can be read.

## `[[providers]]`

Anything else worth watching. A command that prints one JSON object becomes a panel in the machine column, in config order.

| Key | Default | Meaning |
|-----|---------|---------|
| `name` | required | The provider's name |
| `command` | required | The command, as a list of arguments. It runs from where the board was started |
| `ttl` | `300` | Seconds between runs |
| `title` | the name | The panel's title |

Every key of the output is optional:

```json
{"title": "Nightly", "status": "red", "tone": "bad",
 "summary": "Running the browser suite.",
 "rows": [{"label": "unit", "value": "green", "tone": "ok", "detail": "at 1a2b3c", "at": 1764000000}],
 "link": {"url": "https://ci.example.com/run/42", "label": "Open the run"}}
```

`tone` is `ok`, `warn` or `bad`. A row's `value` is drawn as a chip in its tone, and `at` (epoch seconds) as an age. A link must be `http` or `https`. Output in any other shape is shown as a fault, not drawn.

## Edit configuration in Settings

In **Settings → Repository**, search for a label or a key such as `github.trunk`. **Project** edits the configuration this board started from, usually `.pullman.toml`. Choose **Override for me only** on a field to use `~/.config/pullman/<name>.toml` instead. **Remove my override** restores the project value or the built-in default. If the board uses only a personal file, all edits stay there.

**Review changes** shows the destination and diff for one file. Pullman checks the combined configuration and refuses a save if either file has changed since you loaded it. **Save file** writes just that file. It never commits. Restart the board to use the saved configuration. Appearance, model preferences and other controls outside the configuration form apply separately.

The editor covers common fields on configured features. Coordinator timing, device preferences, account visibility and resource alerts always save to your personal file. When [the host reads `machine.toml`](#the-machines-file-machinetoml), process alerts are set in that file and Settings does not offer them. Continue using TOML for board identity, feature setup, provider definitions, environment variables and complex entries such as arrays with embedded comments. Only use commands and runner scripts you trust.

## Settings every repo shares

Open **Settings → Appearance** to choose a palette, mode, fonts, text sizes, card spacing and label colours. **All repos** sets your personal defaults. The repo button changes only your view of the current board. Use **Use my default** to remove an override. Neither choice writes to the checkout.

**Models** lists the jobs that can start a new conversation. A model on a card wins, followed by your choice for that job in this repo, then your choice for that job across repos. Converge and Merge follow PR sessions unless you choose their own model. The coordinator and Converge use their configured model when you have not chosen one for that job, so `[converge] model` wins over your PR sessions choice. Chat, Coordinator, trunk repair and background requests currently support Claude. Google Antigravity is for tasks and Converge in Agent view. Resuming a conversation keeps its provider.

| Setting | Where it applies |
|---------|------------------|
| Appearance and model choices by job | Personal defaults and optional overrides for each repo |
| How long dropped files are kept | Every repo |
| Shortcuts, editor, default model, default effort, session view | Across boards once a host has run |
| Permission prompts, task columns, categories, filing, coordinator merges and card fields | Your own board for this repo |

**Sessions → Keep dropped files** sets how long a board keeps its copy of a file you drop, paste or attach: a week by default, up to forever. A board deletes older copies when the next file is added to it. It deletes none while it cannot read the setting.

Personal defaults for appearance and jobs, and the time dropped files are kept, live in `.host/preferences.json` under the state root. The board keeps local choices in its own `settings.json`. Existing board palettes still apply. Hosted repo shortcuts let you reach another board’s settings from the current tab.

The host keeps its shared values, including the default mode, in `.host/settings.json` under the state root. The first host to start makes the file from what each board held, and never makes it again:

- Each value comes from the board whose settings were saved last, among the boards that had picked one.
- An explicit default mode wins. Without one the mode is kept only when every board had the same one. Otherwise every repo follows the system.
- Settings says which repo a value came from and what the others had, until you change it.
- The boards' own files are only read.

From then on every board reads and writes the shared file, also when no host runs. On a machine where no host ever ran there is no such file, and each board keeps its original settings alongside the new personal defaults. If the file is damaged, the shared settings read as not set, and a save says which file to fix or move aside. With the file gone, each board goes back to its own old values until the next host start makes it again.

## The machine's file: `machine.toml`

`pullman host` reads the machine once for every repo, from `~/.config/pullman/machine.toml`. It holds the machine's `[[pools]]` and `[processes]`, with the keys of the board sections above. Under the host, the machine on the status bar and the machine drawer show this reading instead of the repo's own board's. Without the file the host reads nothing, and each repo keeps showing its board's reading. `pullman doctor` says whether the host finds the file, which pools it lists and what is wrong with one it cannot read. It also names each `total` and `reserve` that differs from the board's own pool in the same `dir`, and each `gradle_markers` and `extra_patterns` entry the board has and this file lacks.

```toml
[[pools]]
name    = "build"
dir     = "$TMPDIR/rocket-build-slots"
total   = 6
reserve = 2

[[pools]]
name  = "test"
total = 3

[processes]
extra_patterns = ["java detekt.jar"]
```

- `kind` defaults to `"slots"`, so a lane pool can leave it out. A device pool still says `kind = "leases"`.
- A lane pool without a `dir` keeps its files in `.lanes/<name>` under the state root. A relative `dir` is read from `~/.config/pullman/`.
- A pool's `dir` must name the directory its build script already writes. That is how the host and the boards read the same lanes. A pool copied from a board's config keeps that board's `dir`.
- `enabled = false` does nothing on a pool here. Remove the pool instead.
- `control` and `control_pool` are not read here. The host reorders the queue of every lane pool this file declares, from any repo's page, through the same code as `pullman lane reprioritize`.
- No board may be called `machine`, since its personal file would be this one.
- The host reads the file on every request, so an edit shows without a restart.
- The host never writes this file. It stays yours to edit by hand, and what the host changes goes to its own state (see below).
- A file that lists no pools and no processes reads nothing, as if it were missing.

### How many lanes builds may use

Under the host, Settings > Build lanes has one row for each lane pool of `machine.toml` with at least two lanes. The count you pick there applies to every repo at once. The host holds the lanes above it by writing ordinary lane files labelled `board: lane cap N` in its own name. Every runner and every copy of a pool's build script leaves those lanes alone. Lowering the count past running builds asks which of them to stop and names each build's repo. A build you do not stop keeps its lane until it ends, and the host takes the lane then.

- The count is kept in `.host/lanes.json` under the state root, as `{"pools": {"<pool>": <count>}}`. A pool at its full `total` is not listed, so raising `total` later is not held back by an old count.
- The host puts the stored counts back in force when it starts, and four times a second after that, so it takes a freed lane before a queued build can. With no count stored it does no work at all.
- When the host stops or crashes, its lanes name a process that is gone. The next run in the pool frees them, and the next host takes them back.
- The first time a host starts, it takes over a cap a board set before, so the lanes held back stay held back.
- While a host runs, a board leaves a pool `machine.toml` declares to the host, and its own lanes setting for that pool says so. A board on its own, or a pool the file does not declare, keeps its own count as before. A board started before this change still applies its own count until it restarts, and the row names its pid.

Two host endpoints serve this, both POSTs with a JSON body. Like every POST to the host, they need its token and must come from its own Origin:

| Endpoint | Body | Answer |
|----------|------|--------|
| `/host/api/lanes` | `{"pool": "build", "lanes": 4, "stop": [3]}` | The new count, the lanes held, the builds stopped and a `message`. `stop` names lanes whose build may be stopped, and only a lane the new count takes can be stopped. |
| `/host/api/reprioritize` | `{"pool": "build", "pid": 4242, "arrival": 1766000000, "priority": "high"}` | A `message`. `arrival` must be the waiter's own, so a reused pid is never moved. |

An unknown pool answers `404`, a count or priority the pool cannot take `400`, and a change that could not be made `409`. `/host/api/machine` lists every lane pool under `lanes`, with its `dir`, current count (`lanes`), `max`, `min`, `agents`, and `others`: the pids of live holds the host did not write.

### Only in the desktop app: `[desktop]`

```toml
[desktop]
only = true
```

With `only = true`, Pullman's page opens only in the desktop app, on a board on its own, under the host and in a repo's own window. A browser gets a short page saying so, with how to change it. Only the page is refused: the API still answers its token, so `pullman context`, the plugin and `POST /api/session` work as before. Every board and the host read it when the page is asked for, so an edit counts without a restart. It is off by default, and a file that is not valid TOML leaves it off.

The app proves itself with a key it keeps in `.app-key` under the state root, readable by you only. It opens each window's first page with `app=<key>` beside the token, and the server swaps the key for a cookie of its own, as it swaps the token. This keeps a browser from opening the page by accident. It does not stop you on purpose: you hold the token and the key file anyway.

### Running a command in a lane: `pullman lane`

`pullman lane run` makes heavy work wait for a free lane of a lane pool, whichever repo it comes from, then runs it in that lane:

```bash
pullman lane run --pool test --label "test suite" -- bash tests/run.sh
```

It queues by the files a build script's pool holds (see [Build lanes](contract.md#build-lanes)), so it can share a pool with a script that already manages one. A lane held back by the lane cap counts as busy. A pool `machine.toml` does not declare has `--lanes N` lanes, or one, in `.lanes/<name>` under the state root. A declared pool's `total` always wins over `--lanes`. The line a run prints when it takes its lane says how many lanes the pool has and which of the two that number came from.

- `--priority high` puts the run ahead of `normal` ones. The queue is ordered by priority, then by when each run joined.
- A run with `CLAUDECODE` set is an agent's, and may use `total - reserve` lanes. Anything else may use all of them.
- `--wait SECONDS` gives up when no lane came free in time. Without it the run waits as long as it takes.
- `--supersede` lets a newer run of the same work replace this one while it waits. The same work means the same pool, worktree and label, with `--supersede` on both. The newer run takes the older one's place in the queue. A waiting run with `--supersede` also leaves when its worktree's `HEAD` moves, since it would then test other files than it was started for. A run that has taken its lane is never stopped.
- While it waits, a run prints its place in the queue and who holds the lanes, at the start and every 30 seconds.
- `INT`, `TERM` and `HUP` are passed on to the command's process group, and the lane is given back once the command has exited. If the run itself is killed outright, a small guard process stops the command's process group, and the next run takes the lane.
- The command sees `PULLMAN_LANE_HELD=<pool>:<lane>`. A `pullman lane run` inside it runs straight through instead of waiting for a second lane.

`pullman lane status [--pool NAME]` lists each lane's holder and the queue in order, for every pool `machine.toml` declares or for the one named. `--history [LINES]` prints the end of the pool's log. `pullman lane reprioritize --pool NAME --pid PID --arrival EPOCH --priority high|normal` moves a waiting run to another priority. It takes the arguments a pool's `control` script takes.

`pullman lane` is the Rust program `pullman-lane` in `pullman/host/`. Like `pullman host`, it is compiled the first time it runs and after it changes, so it needs Rust and a clone of Pullman. Its exit code is the command's, or one of its own, after which the command did not run:

| Exit | Meaning |
|------|---------|
| `64` | A bad argument, an unknown pool name or a `machine.toml` that does not load |
| `65` | A queue ticket is in a newer format than this `pullman-lane` reads |
| `70` | It could not queue, such as when the pool's lock stays held by a stuck process for 15 minutes |
| `71` | A newer run of the same work arrived, or `HEAD` moved, while it waited (`--supersede`) |
| `76` | `--wait` ran out |
| `126`, `127` | The command could not be started, or was not found |

## Environment variables

| Variable | Meaning |
|----------|---------|
| `PULLMAN_CONFIG` | The config file, when `--config` is not given. In a board's session, [the config that board was started with](#where-the-file-lives) comes first |
| `PULLMAN_TOKEN` | A fixed board token of at least 16 characters, so one URL keeps working across restarts |
| `PULLMAN_STATE_ROOT` | The root every board's state directory sits under. Default `~/.local/state/pullman` |
| `PULLMAN_TRACE` | `1` records every terminal stream byte for byte under the temp directory, for debugging. Off by default, because it records any secret shown in a terminal |
| `PULLMAN_PYTHON` | The interpreter the desktop app is built with |
| `PULLMAN_APP_OUT` | Where the desktop app is built |
| `PULLMAN_LANE_POLL_SECONDS` | How often a run waiting in [`pullman lane run`](#running-a-command-in-a-lane-pullman-lane) looks at the queue. Default 2 |
