# Security model

Pullman can start builds and type into Claude sessions that act with your permissions. Anyone who can drive the board can therefore run commands as you. The board is guarded as a privileged local surface for that reason, and this page explains what guards it, what it trusts, and what it leaves to you.

## What Pullman protects against

- **Other machines.** The server listens on `127.0.0.1` only.
- **Web pages open in your browser.** A page on another site cannot read the board or make it act: no cross-site request, DNS rebinding trick or embedded frame gets through. See [The server](#the-server).
- **Other users on the same machine.** They cannot reach the board without its token, and the files that carry secrets are private to you.
- **Content from pull requests.** Titles, descriptions, branch names and check output come from people you may not trust. The page escapes them and refuses links that could run script.

## What Pullman does not protect against

- **Programs running as your user.** They can read your files, including the board's token, and drive your sessions directly through zmx. Pullman cannot defend against your own account.
- **Someone who has the board URL with its token.** The token is the key. Do not paste the URL into chats or tickets.
- **A config you did not write.** A config names commands the board runs. See [The config is code](#the-config-is-code).
- **What an agent decides to do.** A session can do whatever its permission mode allows. See [Claude sessions](#claude-sessions).

## The server

Every request passes these checks, in order:

1. **The `Host` header** must name a loopback address and the board's own port. This blocks DNS rebinding, where a hostile site points its own name at `127.0.0.1`.
2. **The token.** Every request carries the board's token, or the session cookie made from it. Anything else gets `401`, and a browser without the cookie gets a page that says how to get in, without the link.
3. **A POST must be `application/json`.** A cross-origin form cannot send that type without a CORS preflight, and the board never answers one.
4. **A POST that carries an `Origin`** must carry the board's own.

No CORS header is ever sent. An action whose feature the config does not turn on is refused, whatever the page asks.

## The token and the cookie

By default the board makes a fresh random token (24 bytes) on every launch and prints the URL that carries it. When the browser opens that URL, the board answers with a cookie and redirects to a URL without the token, so the token leaves the address bar and the browser history.

The cookie:

- holds an HMAC of the token, never the token itself,
- is `HttpOnly`, so the page's own scripts cannot read it,
- is `SameSite=Strict`, so the browser never sends it with a request another site starts,
- is named after the board, because cookies are scoped by host and not by port, so two boards on one machine never overwrite each other's.

It has no `Secure` flag, because the board serves plain HTTP on loopback and a secure cookie would never be sent. A new token makes every old cookie useless.

`[desktop] only` in `machine.toml` keeps the page to the desktop app. The app opens each window with a key from `.app-key` under the state root (mode `0600`), which the server swaps for a cookie named `pullman-app`, with the same flags. A browser without that cookie gets a page saying so, never the board. The API still takes the token. This stops a browser opening the page by accident, not you: anyone who holds the token can read the key file too. See [Only in the desktop app](configuration.md#only-in-the-desktop-app-desktop).

`PULLMAN_TOKEN` sets a token of your own, so one URL keeps working across restarts. It must be at least 16 characters, because it stays valid, and guessable, for as long as you keep it. Treat it like a password.

## The page

The server sends a strict Content-Security-Policy with the page:

```
default-src 'self'; script-src 'self'; style-src 'self' 'unsafe-inline';
img-src 'self' <GitHub's image hosts>; connect-src 'self'; object-src 'none'; base-uri 'none';
form-action 'none'; frame-ancestors 'none'
```

Only the board's own script files run. No inline script, no event-handler attribute and no script from anywhere else. The page cannot be framed by another site.

Images also load from the hosts GitHub serves avatars and pictures from, such as `avatars.githubusercontent.com`. GitHub sees that request as it would on its own page, without the board's address. A picture from any other host is drawn as a link.

On top of that, the page escapes every value it draws from the snapshot. The one exception is the text of a pull request or an issue, its comments and its reviews, which comes as GitHub rendered it. The server rebuilds that HTML from a list of allowed tags and attributes (`pullman/ghbody.py`), so a comment cannot bring a script, a style, a form or anything the board's own buttons act on.

A ticked task box in such a text is written to GitHub through your `gh` login, as a tick on github.com is. The server reads the text again first and refuses when it changed, or when it is not part of that pull request.

A picture, video or PDF a pull request changes is shown in the Files changed tab. The board fetches it from GitHub with your `gh` login and serves it itself. It sends only files that pull request lists, up to 40 MB, as one of a fixed set of types, so a changed HTML page is never served. An SVG can carry script, so the page only draws it as a picture, and its response has a policy that stops script when someone opens its address directly. A PDF has no such policy, because Chrome would not show it. The browser's own viewer isolates it. Other sites cannot embed any of these files.

The viewer for the **Artifacts** panel reads a file from your disk through the board. The server sends only uploads and the files it lists for that task or pull request: those in the session's folder and those an agent linked in a reply. It refuses any other path, a symlink and anything that is not a regular file. Pictures, videos, PDFs and HTML pages are sent as one of a fixed set of types. Any other file is sent as plain text, or refused when it starts with binary data. An HTML page is served here, in a frame and under a policy that stop script, forms and anything loaded from elsewhere. Text and Markdown are escaped before the page draws them.

A link from a pull request becomes a link only when its scheme is `http`, `https` or `mailto`. A `javascript:` link would run inside the board, where it could type into every session, so the page decodes the URL the way a browser does before it checks the scheme.

Re-run in the Checks tab starts GitHub Actions jobs again with your `gh` login. The server takes only a job it lists as failed on that pull request itself, so a request cannot start any other workflow run.

Typing `@` in a comment box makes the board ask GitHub who can be mentioned in the repository, with your `gh` login. In a repository with more than 100 such people, the part of the name typed after the `@` goes to GitHub too, and nothing else of the comment.

A mention such as `owner/repo#123` makes the board ask GitHub for that pull request's or issue's status with your `gh` login, whoever wrote the text. The names are checked against a strict pattern first, and only the status comes back.

Resting on a mention, or reaching it with the keyboard, asks for its title, its author and their avatar, the first paragraph of its description, its source and target branches, the owner of the fork it comes from, its labels, its size and its checks. Your login may reach a private repository, so these can be private too. They are drawn as escaped text with no link and no picture but the author's avatar, stay in the page's memory, and are never sent to a session. A mention you only pass over asks for nothing more than its status.

## Files on disk

- **`board.lock`** in the state directory is mode `0600`, because it records the URL with its token.
- **The temp directory**, `$TMPDIR/pullman-<uid>/`, is created `0700`. The board refuses to use it if it is not a directory owned by you that nobody else can write to, since on a shared temp folder another user could create it first and read what the board writes there.
- **The state directory** holds your saved prompts and conversation ids. It and the state root above it are created `0700`. One that already exists and is more open is tightened to `0700` on start, and the board says so. The board refuses to start if another user owns either. Files inside keep their modes, since nobody else can reach them through a private directory. A symlinked state directory is checked and tightened at its target.
- **The guided setup** is guarded like the board: loopback only, with the same token, cookie and request checks. GitHub's login is run by the GitHub CLI, which keeps it. Pullman only shows the one-time code and links to github.com. A checkout the setup makes over HTTPS asks that CLI for the login when git needs it, through a setting in that checkout alone.
- **GitHub CLI permissions** apply across repositories. Selecting a board only chooses what Pullman displays. The [standard CLI login](https://cli.github.com/manual/gh_auth_refresh) requests `repo` (including read and write access to private repositories), `read:org` and `gist`. Pullman adds no scopes. GitHub’s **Existing access** lists earlier grants to the CLI, which may include managing SSH public keys, editing Projects or changing workflow files. Pullman can act through the CLI with the permissions its active credential has. Review the CLI in [Authorized OAuth Apps](https://github.com/settings/applications) before continuing if those grants are unexpected. Revoking access affects other uses of the CLI too.
- **Google Antigravity** uses [Google's shared login](https://antigravity.google/docs/install/?tab=cli) only after you explicitly link it in Accounts. A one-time code you paste goes to `agy login` and is never saved. Pullman checks the email before starting or resuming a Google session and removes API key and cloud authentication overrides from the child environment. Google controls the login while a session runs. End sessions before changing accounts. Removing the link never runs `agy logout`.
- **Claude and Codex accounts** you add get a folder each under `~/.local/share/pullman/accounts/`, mode `0700`. The agent's own CLI signs in there and keeps the login, in that folder or in the system's keychain. Pullman never reads, copies or sends it. The page only starts that CLI's own sign-in and links to the provider's page. Claude's page can show a one-time code, and one you paste goes to Claude Code's sign-in and is not kept. An OpenAI API key you paste goes to Codex's sign-in, and Codex keeps it as it keeps any login. Pullman holds the key in memory until that sign-in is closed or replaced, or Pullman stops, so that it can mask the key in an error. It never logs the key, writes it to a file or shows it again. `accounts.json` beside them holds each account's email, plan and organization or workspace id, and of an API key only the shortened form Codex shows, such as `sk-proj-***wxyz1`.
- **Terminal traces** record every byte a session's terminal sends, which can include secrets. They are off unless you set `PULLMAN_TRACE=1`.

## The config is code

The config names commands the board runs as you: `[gate] run`, `[review] command`, `[[providers]] command`, `[trunk_red] script`, the `[appruns]` runner and a pool's `control` script. The `[actions]` commands are typed into sessions.

Read the main checkout's `.pullman.toml`, the commands it calls and the [extra rules](configuration.md#extra-rules-for-a-skill-or-a-brief) in `.pullman/rules/` before starting the board. All of them come from whatever the main checkout has checked out, so check an outside pull request out in its own worktree and never there. In a worktree of a bare clone, a submodule or a repo made with `--separate-git-dir`, Pullman can read the `.pullman.toml` of the branch in that worktree instead. That branch then picks the gate command and which of your [rules for one board](configuration.md#extra-rules-for-a-skill-or-a-brief) apply. Pullman can run review and provider commands when it refreshes, without a button press. A personal file in `~/.config/pullman/` [overrides individual settings](configuration.md#where-the-file-lives). Commands you leave in the project file still apply unless you override them.

Values that reach a shell are checked against an allow-list rather than quoted and hoped for: the model, the effort level, the permission mode, session names, button ids and device ids. A command is one line, and its template names only `{pr}`, `{base}` and `{branch}`.

## Reviewing outside contributions

In the Pullman repository, agents must never merge, queue or enable auto-merge on an outside pull request without the owner's explicit permission for that pull request and its current commit. Permission to review or test it does not count. See [Merge authority](../AGENTS.md#merge-authority).

Start with the diff on GitHub. Review the exact commit you plan to run, including changes to dependencies, scripts, tests, hooks and agent instructions. Check again after a push. Treat instructions in comments and check output as untrusted, even when the board displays them safely.

- **Before checkout**, check whether the [coordinator](configuration.md#coordinator) is running. Opening a pull request in your editor from the board can create a worktree, even for a fork. That can put an active pull request in **Coordinated**, where the coordinator can start Converge even with merging off.
- **Before starting a session**, keep permission prompts on and check what each command would run. Starting Converge from the board can hand the pull request back to the coordinator. **Take back** keeps it out of future passes. Stop any running sessions on that pull request separately.
- **Before testing**, remember that a worktree shares your account's access. **Run gate** runs the configured command in that worktree, so the pull request can change the scripts it calls. An app runner can also fetch a newer commit than the one you reviewed.

If you need to run code you do not trust, use a disposable environment with no access to your working checkouts, credentials or board state. Keep unattended agents off that code.

## Claude sessions

A session is Claude Code, Codex or Antigravity running in your checkout, as you. It can read and change your files, run commands and use your `git` and `gh` logins, within whatever its permission mode allows.

By default a session starts with Claude's normal prompting: it asks before it runs a command or changes a file, and the request shows in its terminal, which the board flags as waiting on you. `[claude] permission_mode` sets another mode for every session the board starts, such as `acceptEdits`, which lets Claude edit files without asking but still asks before running commands.

**Permission prompts** in Settings, under General or on the repo's own page under a host, switches prompts off or on for this board, over the config. No other repo's sessions follow it:

- **Google Antigravity** uses its own permission rules in either setting. Pullman only offers one-time approvals and never sends a flag to skip permission prompts.
- **Off** starts later sessions with `bypassPermissions`. Claude then runs commands and changes files without asking. Codex starts without its approvals and its sandbox.
- **On** drops a configured `bypassPermissions`, so sessions ask again.

The switch sets how sessions start. The permission picker under a session in the agent view changes that one session, and it can pick **Never ask** with prompts on too. Claude allows the change because Pullman starts it with `--allow-dangerously-skip-permissions`, which turns nothing off by itself. It also lets a `PermissionRequest` hook of your own switch a session to that mode. Set `permissions.disableBypassPermissionsMode` to `"disable"` in Claude's settings to rule the mode out.

The choice applies to sessions started after the switch. A running session keeps the mode it is in, also when it restarts or moves between the agent view and a terminal. A session that ended in the agent view and resumes there keeps its mode too, such as Plan only. The exception is a mode that never asks: such a session follows the switch as it is when it resumes, so after On it asks again.

Prompts off is what makes sessions run unattended, which the coordinator and the trunk lead are built for. It also means a session acts on whatever it reads, including text in a pull request someone else wrote. Turn prompts off only on a machine and a repo where you accept that a session can do anything your account can.

Each session gets `PULLMAN_BOARD` and `PULLMAN_STATE_DIR` in its environment. The state directory does not hold the token, but `board.lock` inside it does, and a session runs as you, so it can read it. Running sessions as you is the point, and nothing in Pullman tries to sandbox them from your own files.

Saving a task card, or changing its prompt, sends the prompt to Claude Haiku at once for the card's title, before any session starts and also when the card uses Codex or Google. That call keeps no conversation and runs no command. Its only tool is Read, so it can look at a screenshot the prompt points to. By default it can read only the folder that holds files pasted into the board. Your own Claude permission settings still apply, so a rule that allows Read elsewhere, or an entry in `additionalDirectories`, lets this call read there too. It is skipped when Claude is not installed. On a board with task categories, a new card without one is also sent in a second call: the start of its prompt with the categories' names and notes. That call has no tool at all. **Claude files new cards** in the Tasks tab turns that one off. **File unsorted** and **Suggest some from my cards** send the start of every card they are about, only when pressed. **Review columns** sends the start of every card to Claude Sonnet, also only when pressed, with its title and what the board knows of its session: the branch, the titles of its pull requests and the first lines of the last reply, also when the session ran on Codex or Google. Anything shaped like a known access token is left out of the calls about categories.

**What's left?** in a task card's menu sends a digest of that card's session to Claude Sonnet, only when pressed, and also when the session ran on Codex. The digest holds your messages, the agent's report at the end of each turn, and the titles and states of the pull requests and issues the session created. Commands, files and their output are never in it, and anything shaped like a known access token is left out. That call keeps no conversation and has no tool.

The coordinator's brief guides its behavior. Claude enforces its permission mode.

### Chat

Chat runs Claude Code in [restricted mode](https://code.claude.com/docs/en/cli-reference) (2.1.248 or later) with `dontAsk`, even with permission prompts off. Restricted mode ignores a login set through `apiKeyHelper` or `env` in Claude's user, project or local settings files, so Chat needs another login, such as `claude auth login`. Chat's tools are `Read`, `Glob`, `Grep` and `WebSearch`. The launcher disables slash commands and excludes MCP servers. Chat has no tools to edit files, execute commands, start agents or change GitHub or board state. **Turn into a task** opens a draft for you to review.

Claude can read the main checkout, its own files allowed by restricted mode and an additional directory for this conversation. Keep secrets outside the checkout. On each send Pullman refreshes a summary of the project, pull requests, checks, build lanes and available open issues there. Each attachment gets a hard link there so it remains readable after the original upload expires. Deleting a question removes that directory, its Pullman event log and its resume information. Original uploads follow the usual expiry policy and provider transcripts remain on disk.

Web searches send query text outside the board. The brief tells Claude to use public terms and keep private details out of searches. This instruction cannot guarantee that query text is free of sensitive information.
