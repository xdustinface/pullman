# Architecture

Pullman is one Python process per repo. It reads the state of your repo and your machine through providers, joins their readings into one snapshot, and serves that snapshot and a page to your browser over loopback. Most sessions run outside the process, so they [survive the board](faq.md#what-happens-to-my-sessions-when-i-stop-the-board).

```mermaid
flowchart LR
    subgraph board[pullman process]
        providers[Providers] --> cache[Cache]
        cache --> snapshot[Snapshot]
        snapshot --> server[HTTP server on 127.0.0.1]
        server --> actions[Actions]
    end
    gh[gh] --> providers
    git[git] --> providers
    files[lane, lease and run files] --> providers
    ps[ps] --> providers
    scripts[your scripts] --> providers
    server <--> page[Page in the browser]
    actions --> zmx[zmx sessions]
    zmx --> server
    board --> state[(State directory)]
```

## The code

Everything is in the `pullman` package:

- `cli.py` parses the command line, loads the config, claims the state directory and starts the server.
- `config.py` reads and validates the TOML file into frozen dataclasses. `features.py` turns the config into the map of features that are on.
- `accounts/` holds the agent accounts: one module per agent provider behind `accounts/base.py`, and the list every board shares in `accounts/store.py`. An account is a folder the provider's CLI signs in to. Pullman passes the folder on and never reads the login in it. Almost everything else in an added folder links to `~/.claude` or `~/.codex`, so conversations and settings are one set. `accounts/checks.py` keeps every account's state fresh and `accounts/offer.py` decides when to offer another. `accounts/sign_ins.py` runs the sign-in started from the page. A new provider is a `base.Provider` listed in `PROVIDERS`, and a mark in `PROVIDER_LOGOS` in `web/js/marks.js`. One whose accounts can also pay by API usage has an `api_plan`, and its words for the page in `PAY_WAYS` in `web/js/ways.js`.
- `welcome.py` serves the guided setup, a page of its own (`web/welcome.html`) for a machine where no config is found. `checkouts.py` finds the repos already on disk, and `github_login.py` runs the GitHub CLI's login. It writes a personal config per repo, then the same process becomes the first repo's board.
- `providers/` holds one module per source: GitHub, worktrees, slots and leases pools, processes, app runs, accounts, the trunk-red record, the review list and command providers.
- `digest.py` condenses a conversation to what the person said, what the agent reported and how its pull requests stand, for **What's left?** in `actions/whats_left.py`.
- `snapshot.py` builds the snapshot from the providers and joins them: a pull request's verdict, its distance from trunk, its column.
- `server.py` is the HTTP surface. `actions/` holds what a button does: start a session, run a gate, reorder the queue, switch an account.
- `backends.py` and `sessions.py` drive zmx and name the sessions. `terminals.py` attaches a pseudo-terminal to a session for the page.
- `web/` is the page: `index.html`, `board.css` and classic scripts in `web/js/`, loaded in order with no build step. `web/vendor/` holds xterm.js.
- `prompts/` holds the built-in briefs for the chat, coordinator and trunk lead sessions.
- `shell/` holds the desktop app: a Tauri project in `shell/tauri/`, and the scripts its build shares for naming and signing the app.

## Providers and the cache

Each config section that turns on a feature adds a provider. A provider reads one source, such as `gh pr list`, `git worktree list`, a directory of lane files or the process table.

Providers never run on the request path. The cache refreshes each one in a background thread pool once its reading is older than its time to live, and the request is answered with the last reading and its age. A slow source therefore makes the board stale, never slow. Readings are also saved to disk in the board's temp directory, so a restarted board shows the last state at once.

A provider that is absent, still loading or failing is reported as exactly that. The page draws an absent feature as nothing, a loading one as loading, and a failing one with its error and the age of its last good reading. It never fills a gap with an invented value.

## The snapshot

The snapshot is one JSON document: the board's name and features, every panel's reading with its timestamp, the pull requests with their columns, the worktrees, the task cards and the sessions. `pullman --dump-state` prints it.

The page polls `/api/state` every two seconds. The server sends an `ETag`, so an unchanged board answers `304 Not Modified` and costs almost nothing. Some parts, such as the conversations that can be brought back and a pull request's detail, have routes of their own.

## The page

The page is static: markup, one stylesheet and plain scripts that share globals, with no framework and no bundler. It renders the snapshot into the header and the main panel's tabs (the merge queue, the issues and the task cards), and opens the pull request view, the runner page and dialogs over them.

With `?fixture=1`, or opened straight from disk, the page loads `web/js/fixture.js`, a made-up board, instead of polling. That is how it is styled and screenshotted without a live board.

## Sessions

In the agent view, the board runs an agent through [a driver](agent-driver.md). In the terminal view, a session is a Claude Code or Codex process that [zmx](https://github.com/neurosnap/zmx) holds. zmx keeps one small daemon per session behind a plain byte pipe, so a session keeps running when the board stops or the browser tab closes.

Sessions are named after the board:

| Session | Name |
|---------|------|
| A pull request's main session | `<name>-pr-<n>` |
| A pull request's converge, merge or custom button session | `<name>-pr-<n>-<kind>` |
| A task started from a prompt | `<name>-work-<id>` |
| A Chat conversation | `<name>-ask-<12 hex digits>` |
| Earlier shared Chat history | `<name>-ask` |
| The coordinator | `<name>-coordinator` |
| The trunk lead | `<name>-trunk-red-lead` |

zmx lists every board's sessions, so the name is what tells them apart. A board only ever touches sessions that carry its own name.

To start a session, the board runs the agent in a login shell through `zmx run`. A task prompt is handed to the agent on its command line. A button's command is typed into the session once its input box is drawn. The board records each session's conversation id, so a later press resumes the same conversation. It also sets `PULLMAN_BOARD` (the board's name) and `PULLMAN_STATE_DIR` (its state directory) in the session's environment, so tools the session runs can find the board.

The page shows a session through a pseudo-terminal the board opens on `zmx attach`. Output goes to the browser as server-sent events, keystrokes come back as POSTs, and xterm.js draws the screen. Closing the view only detaches. The board also reads each session's screen to tell when it is waiting on you, and flags it.

## The state directory

Everything the board must not lose sits in one directory, `~/.local/state/pullman/<name>` by default. It is outside every checkout, so a board started from any worktree finds the same state.

| File | What it holds |
|------|---------------|
| `board.lock` | The running board: see below |
| `launch-code` | The folder of the Pullman code the board was launched with and the Python that runs it, one per line, for the plugin's `pullman` command |
| `pool.lock` | Held while a board owns this name's sessions |
| `todos.json` | Saved task prompts, with the issues each was made from, the title typed for it, its automatic one, from Claude Haiku or its issue, and its category |
| `todos-removed.json` | Removed prompts, for undo, and the board each moved one went to |
| `backlog/` | Prompts queued behind a running session |
| `workflow/` | Gate runs, conversation ids and who has it (the coordinator or the operator) per pull request, the pull requests each task card opened in `workflow/opened-prs.json`, the last `pullman stamp` of each task card's session in `workflow/stamps/`, and the coordinator's report and state in `workflow/coordinator/` |
| `launch-prompts/` | The prompt each session was started with |
| `briefs/` | The briefs sessions start with: one per task or pull request session, which names its artifacts folder and, for a pull request's session, the pull request, and one each for Chat and the coordinator |
| `artifacts/` | The files each task and pull request session saved, one folder per session. Never removed automatically |
| `drops/` | Files dropped or pasted into a prompt or a session's terminal, removed again after the time chosen in **Settings → Sessions**, a week by default |
| `settings.json` | Settings changed on the page, such as permission prompts, the theme, what the Tasks tab shows and its categories. Also the [shared settings](configuration.md#settings-every-repo-shares) while no host has run on the machine |
| `account-*.json` | Account switches in progress |
| `paused` | Exists while this repo is paused. Pause all has its own `paused` file in `.host` under the state root |
| `pause.json` | What a pause interrupted and Resume has to continue: agent turns, stopped terminal processes and queue countdowns. Removed once everything resumed |
| `paused-filing.json` | The cards whose automatic category waits for Resume |
| `skills-*.json` | The commands and skills each agent last listed, offered by the New task dialog. Kept here rather than in the temp directory so the list survives a reboot |
| `claude-efforts.json` | The effort levels each Claude model takes and the one it runs at by itself, as the installed Claude told them. The board asks again after an update or a change of the `[claude]` `command` or of Claude's account or settings, and once the answer is a day old |
| `zmx-size.json` | The terminal size the browser last reported |

Settings live on the server, not in the browser, so the page, the app and every tab see one value. The ones that belong to the person or the machine sit in one file for every repo, `.host/settings.json` under the state root, once a host has made it. `settings.py` reads and writes that file in each board and checks every value it reads, since the model reaches a shell. The host only makes the file (`pullman/host/src/settings.rs`), so a page saves through its board, under a host too.

Caches that are safe to lose (provider readings, transcripts, app run records) go to a temp directory private to your user, `$TMPDIR/pullman-<uid>/<name>/`.

## `board.lock`

A running board holds an exclusive lock on `board.lock` for its whole life, and writes into it, as JSON:

| Key | Meaning |
|-----|---------|
| `pid` | The board's process id |
| `started_at` | When it started, in epoch seconds |
| `url` | The URL it serves, with its token |
| `name` | The board's name |
| `root` | The repo's main checkout |
| `home` | The folder of the Pullman code it runs, which `pullman restart --from` changes |
| `launch_home` | The folder of the Pullman code it was launched with, which the host starts it from again |
| `repo` | The repo's `org/repo` on GitHub, when the board has `[github]` |
| `config` | The config file `--config` or `PULLMAN_CONFIG` named when the board started, or null when it found one from the repo |

The kernel releases the lock when the process dies, so a crash never leaves the directory stuck. A second board on the same directory, or for the same name, is refused and told who holds it. The file is readable only by you, because the URL carries the token.

Other tools find a running board through this file, or through `PULLMAN_BOARD` and `PULLMAN_STATE_DIR` inside a session the board started. [The contract](contract.md) describes both for tools that rely on them.

## The host

`pullman host` runs `pullman/host/`, a Rust program that serves every board on the machine from one loopback port. It finds the boards from the `board.lock` files under the state root, so it knows each board's checkout and, while the lock is held, its URL and token. The page of board `<name>` is at `/b/<name>/`. It names its routes relative to its own path, so its requests come back under the same prefix, and the host forwards them to the board with the board's token, `Host` and `Origin`.

The host checks its own token or cookie, `Host` and `Origin` first, as a board does. It drops a board's cookie from the answers, since the browser holds only the host's. A stopped board starts when its page is opened, with the Pullman code it was last launched with. The host keeps its token in `.host/host.json` and its own lock in `.host/host.lock` under the state root, both readable by their owner only. A board's name never starts with a dot, so the directory is never a board's.

The host reads the machine itself at `/host/api/machine`, from the pools and process rules of `~/.config/pullman/machine.toml`. `pullman/host/src/machine/` holds the Rust counterparts of `providers/slots.py`, `providers/leases.py`, `providers/processes.py` and the machine panels of `snapshot.py`, and answers in the same panel shape, so the page draws either. It runs `ps` once per `[processes] cache_seconds` for every repo. On its own it also reads the memory in use and swapped (`memory`), splits the CPU into builds, work without a lane, agents and the rest (`cpu_split`), and samples CPU and swap every 10 s for the last ten minutes (`vitals`). A value the system does not give is null. Without the file it answers `{"machine": null}` and the page keeps its board's panels. The boards still read the machine themselves for now. The host also keeps each declared lane pool's lane cap (`machine/lane/cap.rs`), the Rust counterpart of `lanes.py`, serves the queue's reorder, and stops a build on request (`machine/lane/stop.rs`). A board leaves such a pool to a running host.

The host lists the machine's device pools, the `kind = "leases"` pools of `machine.toml`, with who holds and who waits for each device. What a run can target stays with each board, at `/api/devices`, because it comes from the repo's own `[appruns]`: its runner script, the device ids that script understands, and the emulators it hides. A page asks for that list when it loads, when the App runner opens and after a phone is paired. While the App runner is open it asks again every 10 s, but only while the page is on screen.

The host keeps the agent accounts once for every repo, at `/host/api/accounts`, in the shape of a board's `accounts` panel. `pullman/host/src/accounts/` holds the Rust counterparts of `accounts/`: the list, the checks, how Claude and Codex are asked, how an added account's folder is linked to the CLI's own (`prepare`), and adding, signing in again and removing an account (`sign_ins.rs`). The host and the boards share the accounts' files under `~/.local/share/pullman` and change them under the same `flock` locks: `accounts.json` under `accounts.lock`, and `checks.json` under `checks.lock`. Each file is replaced whole by a temporary 0600 file moved over it. A round of checks takes `checks.lock` without waiting, so whoever holds it checks and the others leave the round alone, and the host and a board never ask a CLI at once. A board leaves the timed rounds to a running host and only reads the files. Like a board, the host starts a round only when a page reads the accounts and a check is due, so nothing is checked while no page is open. A switch writes the pick to `accounts.json`, then asks every running board at once, with the token in its `board.lock`, to move its own sessions through `POST /api/account/moved` (`{"provider", "previous"}`). A board answers how many sessions move. A board that is down or takes more than 5 s to answer takes the switch on from `accounts.json` at its next poll, as it does for a switch made with `pullman accounts use`. The answer to the page names such a board, and a board that refused with its reason. The host runs one sign-in at a time, as a board does, and the page reads where it stands from the `sign_in` field of `/host/api/accounts`. A code or an API key pasted on the page goes in the JSON body of `POST /host/api/accounts`, stays in the host's memory, and is written to the CLI's stdin. It is never logged, written to a file or sent back, and a failure message in which the CLI repeats it shows `[sign-in code]` in place of a code and `[API key]` in place of a key. A host that stops, or the desktop app that serves it when it quits, cancels a sign-in still waiting and gives it up to 5 s to sign out and delete the half-added folder.

## The desktop app

`pullman/shell/tauri/build.sh` builds a small Tauri app around one board. It starts `pullman --no-open --port 0 --exit-with-parent` with the clone, the checkout and the interpreter it was built with, and shows the page in a web view. The board watches the pipe it was started with and stops when the app goes away, even after a crash.
