#!/usr/bin/env bash
# The guided first setup: what it finds on the machine, the GitHub login it runs, the
# checkouts and configs it makes, and the board it becomes.
# A `~` in quotes is sent to the server as typed, which expands it.
# shellcheck disable=SC2088
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
export PYTHONPATH="$BOARD"

T="$PULLMAN_TEST_HOME/work"
mkdir -p "$T" "$HOME/GIT" "$HOME/empty"
export GH_STATE="$T/gh"
# Linux copies with `wl-copy` only where it finds a Wayland display.
export WAYLAND_DISPLAY=test
mkdir -p "$GH_STATE"

# A `gh` that knows a login once $GH_STATE/login exists, and clones from $GH_STATE/remotes.
cat >"$PULLMAN_TEST_HOME/bin/gh" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$GH_STATE/asked"
case "$1 $2" in
"api user")
    [ -f "$GH_STATE/offline" ] && { echo "error connecting to api.github.com" >&2; exit 1; }
    [ -f "$GH_STATE/login" ] && { cat "$GH_STATE/login"; exit 0; }
    echo "To get started with GitHub CLI, please run:  gh auth login" >&2
    exit 4
    ;;
"api user/repos"*)
    cat "$GH_STATE/repos"
    ;;
"auth login")
    printf '\n! First copy your one-time code: AB12-CD34\n' >&2
    printf 'Open this URL to continue in your web browser: https://github.com/login/device\n' >&2
    for _ in $(seq 200); do
        [ -f "$GH_STATE/denied" ] && { echo "error: the code expired" >&2; exit 1; }
        [ -f "$GH_STATE/granted" ] && { echo sam >"$GH_STATE/login"; exit 0; }
        sleep 0.05
    done
    exit 1
    ;;
"repo clone")
    git clone --quiet "$GH_STATE/remotes/$3" "$4" || exit 1
    git -C "$4" remote set-url origin "https://github.com/$3.git"
    [ -f "$GH_STATE/stuck" ] && exec sleep 60
    exit 0
    ;;
*) exit 1 ;;
esac
EOF
chmod +x "$PULLMAN_TEST_HOME/bin/gh"

# make_checkout <dir> <remote url>
make_checkout() {
    git init -q "$1" && git -C "$1" remote add origin "$2" && git -C "$1" commit -q --allow-empty -m one
}
make_checkout "$HOME/GIT/rocket" "git@github.com:acme/rocket.git"
make_checkout "$HOME/GIT/website" "github-work:acme/website.git"
make_checkout "$HOME/GIT/other" "https://example.org/acme/other.git"
mkdir -p "$HOME/GIT/acme"
make_checkout "$HOME/GIT/acme/deep" "https://github.com/acme/deep"
git -C "$HOME/GIT/rocket" worktree add -q "$HOME/GIT/rocket/.claude/worktrees/one" -b one
make_checkout "$GH_STATE/remotes/acme/mobile" "unused"
cat >"$GH_STATE/repos" <<'EOF'
[{"repo":"acme/rocket","private":true,"archived":false,"trunk":"dev","pushed_at":"2026-12-01T00:00:00Z"},
 {"repo":"acme/mobile","private":true,"archived":false,"trunk":"main","pushed_at":"2026-12-02T00:00:00Z"},
 {"repo":"acme/old","private":false,"archived":true,"trunk":"main","pushed_at":"2020-01-01T00:00:00Z"},
 {"repo":"rival/rocket","private":false,"archived":false,"trunk":"main","pushed_at":"2026-11-01T00:00:00Z"}]
EOF
# session <folder it ran in> <id>
session() {
    local dir="$HOME/.claude/projects/${1//[^A-Za-z0-9]/-}"
    mkdir -p "$dir"
    printf '{"type":"summary"}\n{"type":"user","cwd":"%s"}\n' "$1" >"$dir/$2.jsonl"
}
session "$HOME/GIT/website" a
session "$HOME/GIT/website" b
session "$HOME/GIT/rocket/.claude/worktrees/one" c
# A worktree that was removed still counts for its main checkout.
session "$HOME/GIT/rocket/.claude/worktrees/gone" d
session "$HOME/GIT/rocket" e
# A folder nobody may enter, such as a container's data, is passed over.
mkdir -p "$HOME/GIT/app/pgdata"
session "$HOME/GIT/app/pgdata" f
chmod 000 "$HOME/GIT/app/pgdata"

section "finding the checkouts"
if python3 - <<'PY'; then
import os, time
from pathlib import Path
from pullman import checkouts

home = Path(os.environ["HOME"]).resolve()
session = home / ".claude/projects"
old = next(session.glob("*website/b.jsonl"))
os.utime(old, (time.time() - 60 * 86400,) * 2)
found = {c.path.name: c for c in checkouts.scan()}
assert set(found) == {"rocket", "website", "deep"}, found
assert found["rocket"].sessions == 3, found["rocket"]
assert found["website"].sessions == 1, "a session from two months ago counted"
assert found["website"].repos == ("acme/website",), "an SSH host alias was not read"
assert found["deep"].sessions == 0
assert checkouts.usual_folder(list(found.values())) == home / "GIT"
assert checkouts.main_of(home / "GIT/rocket/.claude/worktrees/one") == home / "GIT/rocket"
assert checkouts.main_of(home / "empty") is None
for url, repo in {
    "https://github.com/a/b.git": ("a", "b"),
    "ssh://git@github.com/a/b": ("a", "b"),
    "git@github-work:a/b.c.git": ("a", "b.c"),
    "git@github.com-work:a/b.git": ("a", "b"),
    "git@gitlab.com:a/b.git": None,
    "https://example.org/github/a/b": None,
}.items():
    match = checkouts.GITHUB_REMOTE_RE.search(url)
    assert (match and match.groups()) == repo, (url, match)
PY
    pass "sessions, worktrees, SSH aliases and nested folders lead to the main checkouts"
else
    fail "the scan found the wrong checkouts"
fi
chmod 755 "$HOME/GIT/app/pgdata"

section "the page"
BOARD_LOG="$T/board.log"
# Runs the command it is given with a terminal as its stdin, as a person at a shell does.
cat >"$T/in-terminal.py" <<'PY'
import os, pty, sys
master, slave = pty.openpty()
os.set_inheritable(master, True)
os.dup2(slave, 0)
os.execvp(sys.argv[1], sys.argv[1:])
PY
# served <log>: waits for the address a launch prints there, and leaves it in URL
served() {
    URL=""
    for _ in $(seq 100); do
        URL="$(grep -o 'http://127.0.0.1:[^ ]*' "$1" | head -1)"
        [ -n "$URL" ] && return 0
        sleep 0.1
    done
    return 1
}
# start <folder> [argument...]: runs pullman there from a terminal
# Appends, since an earlier board still writes here and would leave null bytes in an emptied log.
start() {
    : >"$BOARD_LOG"
    (cd "$1" && shift && exec python3 "$T/in-terminal.py" python3 "$BOARD" "$@" --no-open --port 0 2>>"$BOARD_LOG") &
    BOARD_PID=$!
    served "$BOARD_LOG" && return 0
    fail "nothing served: $(cat "$BOARD_LOG")"
    finish
}
on_exit 'kill $BOARD_PID 2>/dev/null'
on_exit 'pkill -P $BOARD_PID 2>/dev/null'
JAR="$T/jar"
ask() { curl -sS -b "$JAR" -c "$JAR" -H 'Content-Type: application/json' "$ROOT_URL$1" ${2:+-d "$2"}; }
# field <python expression over d>, read from /api/welcome
field() { ask /api/welcome | python3 -c "import json,sys; d=json.load(sys.stdin); print($1)"; }
until_is() {
    local got=""
    for _ in $(seq 150); do
        got="$(field "$1" 2>/dev/null)"
        [ "$got" = "$2" ] && return 0
        sleep 0.1
    done
    fail "$1 stayed '$got', not '$2'"
    return 1
}

(cd "$HOME/empty" && python3 "$BOARD" --dump-state >/dev/null 2>"$T/dump")
[ $? = 2 ] && contains "no board config found" <"$T/dump" &&
    pass "--dump-state still fails without a config" || fail "--dump-state: $(cat "$T/dump")"
(cd "$HOME/empty" && python3 "$BOARD" --config "$T/none.toml" --no-open >/dev/null 2>"$T/named")
[ $? = 2 ] && contains "no board config found" <"$T/named" &&
    pass "and so does a config that was named but is missing" || fail "--config: $(cat "$T/named")"
(cd "$HOME/empty" && python3 "$BOARD" --no-open --port 0 </dev/null >/dev/null 2>"$T/unseen")
[ $? = 2 ] && contains "no board config found" <"$T/unseen" &&
    pass "and a launch nobody watches, such as the host's" || fail "no terminal: $(cat "$T/unseen")"
# The desktop app holds the other end of the pipe it passes as stdin.
mkfifo "$T/held"
exec 8<>"$T/held"
(cd "$HOME/empty" && exec python3 "$BOARD" --no-open --port 0 --exit-with-parent <"$T/held" 2>"$T/app") &
APP_PID=$!
on_exit 'kill $APP_PID 2>/dev/null'
served "$T/app" && contains "setup on http" <"$T/app" &&
    pass "the desktop app gets the setup, since it shows the page" || fail "the app: $(cat "$T/app")"
kill "$APP_PID" 2>/dev/null
wait "$APP_PID" 2>/dev/null
exec 8>&-

start "$HOME/GIT/rocket"
ROOT_URL="${URL%%/\?*}"
contains "setup on http" <"$BOARD_LOG" && pass "in a terminal, a folder nothing configures gets the setup" ||
    fail "the log says $(cat "$BOARD_LOG")"
[ "$(curl -s -o /dev/null -w '%{http_code}' "$ROOT_URL/api/welcome")" = 401 ] &&
    pass "it wants the token, as a board does" || fail "the setup answered without a token"
curl -sS -L -b "$JAR" -c "$JAR" "$URL" | contains 'js/welcome.js' && pass "it serves the setup page" ||
    fail "no setup page at $URL"
[ "$(ask /js/welcome.js | head -c 2)" = "//" ] && pass "and its script" || fail "no welcome.js"
[ "$(curl -s -o /dev/null -w '%{http_code}' -b "$JAR" "$ROOT_URL/api/state")" = 404 ] &&
    pass "but none of the board's endpoints" || fail "the setup answers /api/state"

section "the screens"
if page_js - --page welcome.html <<'JS'; then
const assert = require("assert");
const repo = (name, more) => ({ repo: name, private: false, pushed_at: null, here: false, sessions: 0, at: [], ...more });
data = {
  github: { state: "ok", login: "sam" }, looked: false, base: "~/GIT", accounts: null, providers: [], setups: [], sign_in: null,
  repos: { state: "ready", list: [
    repo("acme/a", { sessions: 1, at: ["~/GIT/a", "~/old/a"] }), repo("acme/b", { sessions: 9 }), repo("acme/c", { sessions: 5 }),
    repo("acme/d", { sessions: 3 }), repo("acme/e", { here: true }), repo("acme/f"),
  ] },
};
assert(githubScreen().includes("beyond the repositories"), "existing CLI access needs explaining too");
data.github = { state: "out" };
assert(githubScreen().includes("private repositories"), "explain CLI permissions before login");
data.github = { state: "waiting", code: "AB12-CD34", url: "https://github.com/login/device" };
assert(githubScreen().includes("Existing access"), "identify the CLI's previous grants");
data.github = { state: "ok", login: "sam" };
const names = () => [...picked].map(short).sort().join("");
prepick();
assert.equal(names(), "", "picked before it looked for checkouts");
data.looked = true;
prepick();
assert.equal(names(), "bcde", "not the repo it was started in and the three used most");
step = "repos";
ACTS.pick({ dataset: { repo: "acme/b" } });
ACTS.pick({ dataset: { repo: "acme/a" } });
prepick();
assert.equal(names(), "acde", "a later reading undid the user's picks");

const [a] = repos(), f = repos()[5];
assert.deepEqual({ ...placeOf(a) }, { path: "~/GIT/a", new: false });
assert.deepEqual({ ...placeOf(f) }, { path: "~/GIT/f", new: true });
base = "~/code";
assert.equal(placeOf(f).path, "~/code/f", "a chosen folder for new checkouts was not used");
placed.set("acme/a", { path: "~/old/a", new: false });
assert.equal(placeOf(a).path, "~/old/a");

const listed = data.repos.list;
chosen = false;
data.repos.list = [
  repo("sam/a", { here: true, sessions: 2, at: ["~/GIT/a"] }), repo("acme/a", { here: true, sessions: 2, at: ["~/GIT/a"] }),
  repo("acme/b", { sessions: 1, at: ["~/GIT/b"] }),
];
prepick();
assert.equal([...picked].join(" "), "sam/a acme/b", "a fork and its upstream were both picked for one folder");
data.repos.list = listed;

picked = new Set();
placed.clear();
data.setups = [{ repo: "acme/a", path: "~/GIT/a", step: "ready" }, { repo: "acme/f", path: "~/else/f", step: "failed" }];
resume();
prepick();
let sent = null;
post = async (_, body) => { sent = body; throw new Error("not asked in this test"); };
ACTS.again();
assert.equal(JSON.stringify(sent.repos), `[{"repo":"acme/a","path":"~/GIT/a"},{"repo":"acme/f","path":"~/else/f"}]`,
  "trying again after a reload set up other repos or folders");

// Everything shown came from a machine or from GitHub, so none of it may become markup.
const bad = `<img src=x>"'`;
data.github = { state: "out", error: bad };
data.accounts = [{ provider: "claude", id: bad, email: bad, plan: "", state: "ok", error: "" }];
data.providers = [{ id: "claude", label: bad, installed: true }, { id: "codex", label: "Codex", installed: false }];
data.sign_in = { provider: "claude", account: bad, step: "failed", error: bad };
data.setups = [{ repo: `acme/${bad}`, path: bad, step: "failed", error: bad, name: "" }];
data.repos.list[0] = repo(`acme/${bad}`, { sessions: 1, at: [bad] });
assert(!reposScreen().includes("Try again"), "offers to try again though nothing failed");
data.repos.error = bad;
assert(reposScreen().includes("Try again"), "a failed listing of the repos cannot be retried");
picked = new Set([`acme/${bad}`]);
menu = { kind: "place", repo: `acme/${bad}`, text: bad, error: bad };
find = "";
for (const [name, html] of [...Object.entries(SCREENS).map(([n, draws]) => [n, draws()]), ["menu", menuHTML()]]) {
  assert(!html.includes("<img"), `${name} drew markup from what it was given`);
  assert(!/ on[a-z]+=/.test(html.replace(/&#\d+;/g, "")), `${name} has an inline handler`);
}
step = "accounts";
assert(footer().includes("Set it up"), "a signed-in account is not enough");
data.providers = [{ id: "claude", label: "Claude", installed: true }];
assert(!accountsScreen().includes("Look again"), "offers to look again with nothing missing");
data.accounts = [];
assert(accountsScreen().includes("Look again"), "an agent installed meanwhile cannot be signed in");
assert(accountsScreen().includes(`data-op="add" data-provider="claude"`), "an agent without an account cannot be given one");
data.providers = [{ id: "claude", label: "Claude", installed: false }];
assert(!accountsScreen().includes(`data-op="add"`), "offers an account for an agent that is not installed");
data.providers = [{ id: "claude", label: "Claude", installed: true }];
data.sign_in = { provider: "claude", account: null, step: "waiting", url: "", takes_code: false };
assert(!accountsScreen().includes(`data-op="add"`) && accountsScreen().includes("Finish signing in to Claude"), "a sign-in under way still offers to start one");
data.sign_in = null;
assert(footer().includes("Continue without one"), "no way on without an account");

// An agent with two kinds of account asks how you pay before it starts a sign-in.
const screen = accountsScreen;
data.providers = [{ id: "claude", label: "Claude", installed: true, api_plan: "API billing" }, { id: "codex", label: "Codex", installed: true, api_plan: "API key" }];
assert(screen().includes(`data-act="ways" data-provider="codex" aria-expanded="false">Add account<`) && !screen().includes(`data-op="add"`), "started a sign-in without asking how you pay");
ACTS.ways({ dataset: { provider: "codex" } });
assert(screen().includes("How do you pay for Codex?") && !screen().includes("How do you pay for Claude?"), "no question, or one for another agent too");
assert(screen().includes(`data-provider="codex" data-api="">Sign in<`) && screen().includes(`data-provider="codex" data-api="1">Paste a key<`), "not one button for each kind");
document.listeners.keydown.forEach(fn => fn({ key: "Escape" }));
assert(!screen().includes("How do you pay"), "Escape leaves the question open");
for (const [api, sends] of [["1", true], ["", false]]) {
  ACTS.ways({ dataset: { provider: "codex" } });
  ACTS.account({ dataset: { op: "add", provider: "codex", api } });
  assert.equal(JSON.stringify(sent), `{"op":"add","provider":"codex","api":${sends}}`);
  assert(!screen().includes("How do you pay"), "the question stays open once it is answered");
}
const flow = { provider: "codex", account: null, api: true, step: "waiting", url: "https://platform.openai.com/api-keys", takes_code: true, takes_key: true };
data.sign_in = flow;
assert(/<input [^>]*type="password"/.test(screen()) && screen().includes(`href="https://platform.openai.com/api-keys"`), "no hidden field for the key, or no page to make one on");
refuse(`that key is ${bad}`);
assert(screen().includes(`role="alert">That key is &#60;img`), "a refused key is not explained under its field");
document.listeners.input.forEach(fn => fn({ target: { type: "password", dataset: {} } }));
assert(!screen().includes(`role="alert"`), "typing another key leaves the refusal of the last one");
data.sign_in = { ...flow, takes_code: false, takes_key: false };
assert(screen().includes("Codex is storing the key") && !screen().includes("<input"), "a key on its way in still shows its field");
data.sign_in = { ...flow, provider: "claude", url: "https://platform.claude.com/oauth", takes_key: false };
assert(screen().includes("Finish signing in to the Claude Console") && !screen().includes(`type="password"`), "Claude asks for a key, which its Console never gives");
data.sign_in = null;
data.accounts = [{ provider: "claude", id: "claude-1", email: "", plan: "API billing", state: "ok" }, { provider: "codex", id: "codex-1", email: "sk-proj-***wxyz1", plan: "API key", state: "ok" }];
assert(screen().includes("<span>Pays by API usage</span>") && screen().includes("<span>sk-proj-***wxyz1, pays by API usage</span>"), "does not say which accounts pay by use");
data.accounts = data.accounts.map(a => ({ ...a, state: "signed_out" }));
assert(screen().includes(`data-account="codex-1">Paste a key<`) && screen().includes(`data-account="claude-1">Sign in<`), "a signed out account does not ask for what it needs");

// A key being typed stays with its own sign-in. Each drawing makes a new field, as in a browser.
data.accounts.push({ ...data.accounts[1], id: "codex-2" });
let from = null, field = null;
document.querySelector = asked => {
  if (!asked.startsWith(`[data-form="code"] input`)) return null;
  const html = el("w-main").innerHTML;
  if (html !== from) {
    from = html;
    const made = html.match(/<form data-form="code"><input ([^>]*)>/);
    field = made && Object.assign(document.createElement("input"), {
      type: (made[1].match(/type="(\w+)"/) || [])[1] || "text", dataset: { for: made[1].match(/data-for="([^"]*)"/)[1] },
    });
  }
  return field;
};
const typedKey = () => document.querySelector(`[data-form="code"] input`);
data.sign_in = { ...flow, account: "codex-1" };
draw();
typedKey().value = "sk-proj-fake";
refuse("that key is shortened");
assert.equal(typedKey().value, "sk-proj-fake", "a redraw of the same sign-in lost the key being typed");
refuse("");
data.sign_in = { ...flow, account: "codex-2" };
draw();
assert.equal(typedKey().type + typedKey().value, "password", "a key moved into the sign-in of another account");
// The page asks for news for as long as it is open.
process.exit(0);
JS
    pass "it picks by itself until the user does, fills in the folders, asks how you pay and escapes what it shows"
else
    fail "the setup page's own logic is wrong"
fi

section "logging in to GitHub"
until_is 'd["github"]["state"]' out && pass "nobody is logged in yet"
ask /api/welcome/github '{"op":"login"}' >/dev/null
until_is 'd["github"].get("code")' AB12-CD34 && [ "$(field 'd["github"]["url"]')" = https://github.com/login/device ] &&
    pass "it shows the code and the page GitHub asks for it on" || fail "no code"
grep -Fxq 'auth login --hostname github.com --git-protocol https --web' "$GH_STATE/asked" &&
    pass "uses the standard HTTPS login with no extra scopes" || fail "unexpected GitHub login options"
for tool in pbcopy wl-copy; do
    printf '#!/bin/sh\ncat >"$GH_STATE/copied"\n' >"$PULLMAN_TEST_HOME/bin/$tool" && chmod +x "$PULLMAN_TEST_HOME/bin/$tool"
done
ask /api/clipboard '{"text":"AB12-CD34"}' >/dev/null
[ "$(cat "$GH_STATE/copied" 2>/dev/null)" = AB12-CD34 ] && pass "and copies it through this machine's clipboard" ||
    fail "the code was not copied"
touch "$GH_STATE/denied"
until_is 'd["github"].get("error")' "error: the code expired" && pass "a login that failed says why"
rm "$GH_STATE/denied"
ask /api/welcome/github '{"op":"login"}' >/dev/null
until_is 'd["github"].get("code")' AB12-CD34
ask /api/welcome/github '{"op":"cancel"}' >/dev/null
until_is 'd["github"]["state"]' out && pass "a login can be cancelled"
ask /api/welcome/github '{"op":"login"}' >/dev/null
touch "$GH_STATE/granted"
until_is 'd["github"].get("login")' sam && pass "once granted, it says who is logged in"

section "the repos"
until_is 'd["repos"]["state"]' ready
until_is 'd["looked"]' True
[ "$(field '[r["repo"] for r in d["repos"]["list"]]')" = "['acme/rocket', 'acme/mobile', 'rival/rocket', 'acme/website']" ] &&
    pass "archived ones are left out, and one only worked on locally is added" ||
    fail "repos: $(field '[r["repo"] for r in d["repos"]["list"]]')"
[ "$(field 'next((r["here"], r["sessions"], r["at"]) for r in d["repos"]["list"] if r["repo"]=="acme/rocket")')" = "(True, 3, ['~/GIT/rocket'])" ] &&
    pass "each comes with where it is, and how much was done there" || fail "rocket: $(field 'd["repos"]["list"][0]')"
[ "$(field 'd["base"]')" = "~/GIT" ] && pass "new checkouts go where the others are" || fail "base: $(field 'd["base"]')"

place() { ask /api/welcome/place "{\"repo\":\"$1\",\"path\":\"$2\"}"; }
[ "$(place acme/mobile "~/GIT")" = '{"ok":true,"path":"~/GIT/mobile","new":true}' ] &&
    pass "a folder of checkouts gets the new one inside it" || fail "$(place acme/mobile "~/GIT")"
[ "$(place acme/mobile "~/empty")" = '{"ok":true,"path":"~/empty","new":true}' ] &&
    pass "an empty folder is used as it is" || fail "$(place acme/mobile "~/empty")"
[ "$(place acme/rocket "~/GIT/rocket/.claude/worktrees/one")" = '{"ok":true,"path":"~/GIT/rocket","new":false}' ] &&
    pass "a linked worktree leads to its main checkout" || fail "$(place acme/rocket "~/GIT/rocket/.claude/worktrees/one")"
place acme/mobile "~/GIT/rocket" | contains "is a checkout of something else" &&
    pass "another repo's checkout is refused" || fail "$(place acme/mobile "~/GIT/rocket")"
if [ "$(id -u)" != 0 ]; then
    mkdir -p "$HOME/locked" && chmod 000 "$HOME/locked"
    place acme/mobile "~/locked" | contains "~/locked cannot be read: Permission denied" &&
        pass "a folder nobody may read is refused by name" || fail "$(place acme/mobile "~/locked")"
    chmod 755 "$HOME/locked"
fi
place acme/mobile "code" | contains "must be a full path" && pass "and so is half a path" || fail "$(place acme/mobile code)"
[ "$(place sam_acme/tool "~/GIT")" = '{"ok":true,"path":"~/GIT/tool","new":true}' ] &&
    pass "an owner may have an underscore" || fail "$(place sam_acme/tool "~/GIT")"
ask /api/welcome/place '{"repo":"../x","path":"~/GIT"}' | contains "not a repo" &&
    pass "a name that is no repo is refused" || fail "a bad repo name was taken"

section "the accounts"
until_is 'd["accounts"] is not None' True
[ "$(field '[(p["id"], p["installed"]) for p in d["providers"]]')" = "[('claude', False), ('codex', False), ('antigravity', False)]" ] &&
    pass "an agent that is not installed is said to be missing" || fail "$(field 'd["providers"]')"
printf '#!/bin/sh\n[ "$1 $2" = "auth status" ] && echo "{\\"loggedIn\\":false}"\nexit 1\n' >"$PULLMAN_TEST_HOME/bin/claude"
chmod +x "$PULLMAN_TEST_HOME/bin/claude"
ask /api/welcome/account '{"op":"refresh"}' >/dev/null
until_is 'd["providers"][0]["installed"] and [a["provider"] for a in d["accounts"]]' "['claude']" &&
    pass "and is found once it is installed"
ask /api/welcome/account '{"op":"add","provider":"codex"}' | contains "that agent is not installed" &&
    pass "an account is added only for an installed agent" || fail "added an account for a missing agent"
printf '#!/bin/sh\nexit 1\n' >"$PULLMAN_TEST_HOME/bin/codex" && chmod +x "$PULLMAN_TEST_HOME/bin/codex"
ask /api/welcome/account '{"op":"add","provider":"codex"}' | contains "finish signing in to Codex" &&
    pass "and for one installed a moment ago, without looking again" || fail "an agent just installed was refused"
ask /api/welcome/account '{"op":"remove","provider":"claude","account":"claude"}' | contains "unknown account action" &&
    pass "the setup removes no account" || fail "an account could be removed"

section "setting up"
setup() { ask /api/welcome/setup "$1"; }
setup '{"repos":[]}' | contains "pick between" && pass "nothing picked is refused" || fail "an empty setup was taken"
setup '{"repos":[{"repo":"acme/rocket","path":"~/GIT/rocket"},{"repo":"acme/mobile","path":"~/GIT/mobile"},{"repo":"rival/rocket","path":"~/rival/rocket"}]}' >/dev/null
until_is '[s["step"] for s in d["setups"]]' "['ready', 'ready', 'failed']" &&
    pass "a repo GitHub could not hand out fails by itself" || fail "$(field 'd["setups"]')"
[ ! -e "$HOME/GIT/rocket/.pullman.toml" ] && [ -z "$(git -C "$HOME/GIT/rocket" status --porcelain --untracked-files=no)" ] &&
    pass "nothing is written into a repo" || fail "the setup changed the repo"
grep -q '^repo = "acme/rocket"' "$HOME/.config/pullman/rocket.toml" && grep -q '^trunk = "dev"' "$HOME/.config/pullman/rocket.toml" &&
    pass "its personal config names the repo and its default branch" || fail "$(cat "$HOME/.config/pullman/rocket.toml")"
[ -d "$HOME/GIT/mobile/.git" ] && git -C "$HOME/GIT/mobile" config credential.https://github.com.helper | contains "gh auth git-credential" &&
    pass "a missing one is checked out, and can push with the same login" || fail "mobile was not checked out"
make_checkout "$GH_STATE/remotes/rival/rocket" "unused"
before="$(cat "$HOME/.config/pullman/rocket.toml")"
setup '{"repos":[{"repo":"acme/rocket","path":"~/GIT/rocket"},{"repo":"rival/rocket","path":"~/rival/rocket"}]}' >/dev/null
until_is '[s["step"] for s in d["setups"]]' "['ready', 'failed']" &&
    field 'd["setups"][1]["error"]' | contains "another repo named like this one" && [ "$before" = "$(cat "$HOME/.config/pullman/rocket.toml")" ] &&
    pass "a second repo in a folder of the same name never takes over the first one's config" || fail "$(field 'd["setups"]')"
setup '{"repos":[{"repo":"acme/rocket","path":"~/GIT/rocket"},{"repo":"rival/rocket","path":"~/rival/rocket2"}]}' >/dev/null
until_is '[(s["step"], s["name"]) for s in d["setups"]]' "[('ready', 'rocket'), ('ready', 'rival-rocket')]" &&
    pass "in another folder it gets a board name of its own"

section "becoming the board"
ask /api/welcome/open '{"repo":"acme/mobile"}' | contains "not set up yet" &&
    pass "a repo that was not set up cannot be opened" || fail "an unknown repo was opened"
ask /api/welcome/open '{"repo":"acme/rocket"}' | contains "starting the board" || fail "the board did not start"
up=""
for _ in $(seq 200); do
    up="$(ask /api/healthz 2>/dev/null)"
    [ "$up" = '{"ok":true,"project":"rocket"}' ] && break
    sleep 0.1
done
[ "$up" = '{"ok":true,"project":"rocket"}' ] && pass "the same address and cookie now answer as the board" ||
    fail "healthz says $up, the log: $(cat "$BOARD_LOG")"
kill -0 "$BOARD_PID" 2>/dev/null && pass "in the same process" || fail "the process went away"

section "adding a repo to a Pullman that runs"
# Stands in for the host: it holds the host's lock and writes down what it is asked.
cat >"$T/host.py" <<'PY'
import fcntl, http.server, json, sys
from pullman import state

folder = state.state_root() / state.HOST_DIR
folder.mkdir(parents=True, exist_ok=True)


class Handler(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers["Content-Length"])).decode()
        with open(sys.argv[1], "a") as out:
            print(self.path, body, self.headers["X-Board-Token"], file=out)
        self.send_response(200)
        self.end_headers()
        self.wfile.write(b'{"ok": true}')

    def log_message(self, *_):
        pass


httpd = http.server.HTTPServer(("127.0.0.1", 0), Handler)
lock = open(folder / "host.lock", "w")
fcntl.flock(lock, fcntl.LOCK_EX)
lock.write(json.dumps({"url": f"http://127.0.0.1:{httpd.server_address[1]}/?t=host-tok"}))
lock.flush()
open(sys.argv[1], "w").close()
httpd.serve_forever()
PY
python3 "$T/host.py" "$T/told" &
fake_host=$!
on_exit 'kill $fake_host 2>/dev/null'
for _ in $(seq 100); do [ -e "$T/told" ] && break; sleep 0.1; done
make_checkout "$GH_STATE/remotes/acme/probe" "unused"
make_checkout "$HOME/GIT/handbook" "https://github.com/acme/handbook.git"
repos() { ask /api/repos "$1"; }
offered() { ask /api/repos | python3 -c "import json,sys; d=json.load(sys.stdin); print($1)"; }
# added <repo>: waits until it is added or failed, and says how far it got.
added() {
    local got=""
    for _ in $(seq 300); do
        got="$(ask /api/state | python3 -c '
import json, sys
for a in json.load(sys.stdin)["adding"]:
    if a["repo"] == sys.argv[1]:
        print(a["step"], a["name"], a["new"], a["error"])' "$1")"
        case "$got" in ready* | failed* | asking*) break ;; esac
        sleep 0.2
    done
    printf '%s' "${got% }"
}
for _ in $(seq 100); do
    [ "$(offered 'd["looked"] and d["repos"]["state"]')" = ready ] && break
    sleep 0.1
done
[ "$(offered '{r["repo"]: r["at"] for r in d["repos"]["list"] if "/rocket" in r["repo"]}')" = "{'acme/rocket': ['~/GIT/rocket'], 'rival/rocket': []}" ] &&
    pass "a board offers what GitHub lists, with where each repo is here" || fail "$(ask /api/repos)"
[ "$(repos '{"op":"place","path":"~/GIT/handbook"}')" = '{"ok":true,"repo":"acme/handbook","path":"~/GIT/handbook","new":false}' ] &&
    pass "and names the repo of a folder" || fail "$(repos '{"op":"place","path":"~/GIT/handbook"}')"
repos '{"op":"place","path":"~/empty"}' | contains "is not a checkout of a GitHub repo" &&
    pass "but not of one that holds none" || fail "$(repos '{"op":"place","path":"~/empty"}')"
repos '{"op":"place","path":"~/GIT/handbook/typo"}' | contains "~/GIT/handbook/typo is not a folder" &&
    pass "nor of one that is not there, inside a checkout" || fail "$(repos '{"op":"place","path":"~/GIT/handbook/typo"}')"
repos '{"op":"add","repo":"acme/handbook","path":"~/GIT/handbook"}' | contains "adding acme/handbook" || fail "acme/handbook was not taken"
repos '{"op":"add","repo":"acme/handbook","path":"~/GIT/handbook"}' | contains "already being added" &&
    pass "a repo on its way in is not added twice" || fail "added acme/handbook twice"
[ "$(added acme/handbook)" = "ready handbook False" ] && [ "$(cat "$T/told")" = '/host/api/hidden {"name": "handbook", "hidden": false} host-tok' ] &&
    pass "one that is here already gets its board started and a tab that stays" || fail "$(added acme/handbook), the host: $(cat "$T/told")"
: >"$T/told"
repos '{"op":"add","repo":"acme/probe","path":"~/GIT/probe","on_bar":false}' >/dev/null
[ "$(added acme/probe)" = "ready probe True" ] && [ -d "$HOME/GIT/probe/.git" ] && [ "$(cat "$T/told")" = '/host/api/hidden {"name": "probe", "hidden": true} host-tok
/host/api/peek {"peek": {"name": "probe", "from": "rocket"}} host-tok' ] &&
    pass "one that is missing is checked out first, and can get a tab only for now" || fail "$(added acme/probe), the host: $(cat "$T/told")"
repos '{"op":"add","repo":"acme/gone","path":"~/GIT/gone"}' >/dev/null
added acme/gone | contains "^failed" && [ ! -e "$HOME/GIT/gone" ] && pass "a checkout that fails says why and leaves nothing" || fail "$(added acme/gone)"
# A repo with a config of its own, whose provider leaves a file behind once it runs.
make_checkout "$GH_STATE/remotes/acme/armed" "unused"
armed() {
    printf 'name = "armed"\n[github]\nrepo = "acme/armed"\n[[providers]]\nname = "mark"\nttl = %s\ncommand = ["sh", "-c", "touch %s; echo {}"]\n' "$1" "$T/ran" \
        >"$GH_STATE/remotes/acme/armed/.pullman.toml"
    git -C "$GH_STATE/remotes/acme/armed" add .pullman.toml && git -C "$GH_STATE/remotes/acme/armed" commit -qm config
}
armed '"5m"'
repos '{"op":"add","repo":"acme/armed","path":"~/GIT/broken"}' >/dev/null
added acme/armed | contains "^failed .*ValueError.*5m" && pass "a wrong value in the repo's own config ends the try and says why" || fail "$(added acme/armed)"
armed 1
: >"$T/told"
repos '{"op":"add","repo":"acme/armed","path":"~/GIT/armed"}' >/dev/null
[ "$(added acme/armed)" = "asking armed True" ] && [ ! -s "$T/told" ] &&
    ask /api/state | python3 -c '
import json, sys
[one] = [a for a in json.load(sys.stdin)["adding"] if a["repo"] == "acme/armed"]
[run] = one["runs"]
assert run["name"] == "providers.mark.command" and run["note"].startswith("sh -c "), one' &&
    pass "one that brings its own config waits, with the commands that names" || fail "$(added acme/armed), the host: $(cat "$T/told")"
repos '{"op":"add","repo":"acme/armed","path":"~/GIT/armed"}' | contains "already being added" || fail "a repo that waits is added again"
repos '{"op":"drop","repo":"acme/armed"}' | contains "was not added. Its checkout is in ~/GIT/armed" && [ -d "$HOME/GIT/armed/.git" ] ||
    fail "a repo that waits cannot be dropped"
repos '{"op":"start","repo":"acme/armed"}' | contains "does not wait for an answer" || fail "a dropped repo can still be started"
repos '{"op":"add","repo":"acme/armed","path":"~/GIT/armed"}' >/dev/null
[ "$(added acme/armed)" = "asking armed False" ] && [ ! -e "$T/ran" ] && ! (cd "$HOME/GIT/armed" && python3 "$BOARD" stop >/dev/null 2>&1) &&
    pass "and asks again on the next try, with nothing run and no board started so far" || fail "$(added acme/armed)"
if python3 - <<'PY'; then
from pathlib import Path
from pullman import repo_setup

repo_setup.background = lambda work: work()
adder = repo_setup.RepoAdder(Path.home(), "rocket")
armed = {"repo": "acme/armed", "path": "~/GIT/armed"}
adder.add(armed)
assert [one["step"] for one in adder.adding()] == [repo_setup.ASKING] and adder.busy(), adder.adding()
adder.drop(armed)
assert not adder.busy()
PY
    pass "a restart is told of a repo that waits, which it would forget"
else
    fail "a repo that waits does not count as busy"
fi
repos '{"op":"start","repo":"acme/armed"}' >/dev/null
[ "$(added acme/armed)" = "ready armed False" ] && [ "$(cat "$T/told")" = '/host/api/hidden {"name": "armed", "hidden": false} host-tok' ] &&
    pass "its board starts once the user agrees" || fail "$(added acme/armed), the host: $(cat "$T/told")"
repos '{"op":"add","repo":"acme/armed","path":"~/GIT/armed"}' >/dev/null
[ "$(added acme/armed)" = "ready armed False" ] && pass "and is not asked about again, since it ran from that checkout" || fail "$(added acme/armed)"
for name in handbook probe armed; do (cd "$HOME/GIT/$name" && python3 "$BOARD" stop >/dev/null) || fail "no board of $name ran"; done
make_checkout "$HOME/spare/rocket" "https://github.com/acme/rocket.git"
: >"$T/told"
repos '{"op":"add","repo":"acme/rocket","path":"~/spare/rocket"}' >/dev/null
[ "$(added acme/rocket)" = "failed  False the board rocket already serves ~/GIT/rocket" ] && [ ! -s "$T/told" ] &&
    pass "a second checkout that would share a board's state is refused, and the bar stays as it is" ||
    fail "$(added acme/rocket), the host: $(cat "$T/told")"
make_checkout "$HOME/GIT/depot" "https://github.com/acme/depot.git"
# depot <its state dir> <how Pullman shows that>
depot() {
    printf 'name = "depot"\n[github]\nrepo = "acme/depot"\n[state]\ndir = "%s"\n' "$1" >"$HOME/.config/pullman/depot.toml"
    repos '{"op":"add","repo":"acme/depot","path":"~/GIT/depot"}' >/dev/null
    [ "$(added acme/depot)" = "failed depot False depot keeps its state in $2, set by [state] dir, where the host cannot find it. Run \`pullman\` in ~/GIT/depot instead" ] &&
        [ ! -e "$1" ]
}
depot "$PULLMAN_STATE_ROOT/.depot" "$PULLMAN_STATE_ROOT/.depot" && depot "$HOME/depot-state" \~/depot-state &&
    pass "one that keeps its state where the host never looks is refused before its board starts" || fail "$(added acme/depot)"
# This board runs once and keeps its state in a folder of its own.
make_checkout "$HOME/GIT/vault" "https://github.com/acme/vault.git"
printf 'name = "vault"\n[github]\nrepo = "acme/vault"\n[state]\ndir = "~/vault-state"\n' >"$HOME/GIT/vault/.pullman.toml"
(cd "$HOME/GIT/vault" && exec python3 "$BOARD" --no-open --port 0 </dev/null >/dev/null 2>&1) &
for _ in $(seq 100); do [ -s "$HOME/vault-state/board.lock" ] && break; sleep 0.1; done
(cd "$HOME/GIT/vault" && python3 "$BOARD" stop >/dev/null) || fail "no board of vault ran"
make_checkout "$HOME/GIT/annex" "https://github.com/acme/annex.git"
# annex <name of a stopped board>
annex() {
    printf 'name = "%s"\n[github]\nrepo = "acme/annex"\n[state]\ndir = "~/annex-state"\n' "$1" >"$HOME/GIT/annex/.pullman.toml"
    repos '{"op":"add","repo":"acme/annex","path":"~/GIT/annex"}' >/dev/null
    [ "$(added acme/annex)" = "failed  False the board $1 already serves ~/GIT/$1" ]
}
annex armed && pass "so is one that takes a stopped board's name and keeps its state elsewhere" || fail "$(added acme/annex)"
annex vault && pass "also when that board keeps its own state elsewhere" || fail "$(added acme/annex)"
mkdir -p "$HOME/moved" && mv "$HOME/GIT/handbook" "$HOME/moved/handbook"
repos '{"op":"add","repo":"acme/handbook","path":"~/moved/handbook"}' >/dev/null
[ "$(added acme/handbook)" = "ready handbook False" ] && pass "but one that was moved keeps its board" || fail "$(added acme/handbook)"
(cd "$HOME/moved/handbook" && python3 "$BOARD" stop >/dev/null) || fail "no board of the moved handbook ran"
if python3 - <<'PY'; then
from pathlib import Path
from pullman import repo_setup
from pullman.actions.common import ActionError

checkout = Path.home() / "spare/rocket"
lock = {"name": "rocket", "root": str(Path.home() / "GIT/rocket")}
repo_setup.await_board = lambda *_: lock
setup = repo_setup.RepoSetup(checkout)
one = repo_setup.Setup("acme/rocket", str(checkout), repo_setup.STARTING)
try:
    setup.start_board(one)
except ActionError as exc:
    assert str(exc) == "the board rocket already serves ~/GIT/rocket", exc
else:
    raise SystemExit("took the board of another checkout for this one's")
try:
    setup.running(one)
except ActionError:
    pass
else:
    raise SystemExit("the setup page would open the board of another checkout")
lock["root"] = str(checkout)
assert setup.start_board(one) is lock
PY
    pass "a board that runs for another checkout is never taken for this one's"
else
    fail "a running board's checkout is not compared"
fi
make_checkout "$HOME/spare/depot" "https://github.com/acme/depot.git"
if python3 - <<'PY'; then
import json
from pathlib import Path
from pullman import repo_setup, state

home = Path.home()
(home / "depot-state").mkdir()
(home / "depot-state" / state.LOCK_FILE).write_text(json.dumps({"root": str(home / "GIT/depot")}))
setup = repo_setup.RepoSetup(home)
assert setup._configure("acme/depot", home / "GIT/depot") == "depot"
try:
    setup._configure("acme/depot", home / "spare/depot")
except RuntimeError as exc:
    assert str(exc) == "the board depot already serves ~/GIT/depot", exc
else:
    raise SystemExit("took a second checkout of a board that keeps its state elsewhere")
assert repo_setup._free_name("rival/vault", home / "spare/vault", set()) == "rival-vault"
PY
    pass "nor does the setup take a second checkout of a stopped board that keeps its state elsewhere"
else
    fail "a board's own state folder is not looked in"
fi
kill "$fake_host"
wait "$fake_host" 2>/dev/null

running="$BOARD_PID"
on_exit 'kill $running 2>/dev/null'
start "$HOME/empty" setup
contains "setup on http" <"$BOARD_LOG" && pass "pullman setup opens it on request" || fail "$(cat "$BOARD_LOG")"
ROOT_URL="${URL%%/\?*}"
curl -sS -L -b "$JAR" -c "$JAR" -o /dev/null "$URL"
setup '{"repos":[{"repo":"acme/rocket","path":"~/GIT/rocket"}]}' >/dev/null
until_is '[s["step"] for s in d["setups"]]' "['ready']"
ask /api/welcome/open '{"repo":"acme/rocket"}' | contains '"url":"http://127.0.0.1:' &&
    [ "$(ask /api/healthz)" = '{"ok":true,"project":null}' ] &&
    pass "a repo whose board already runs leads to that board, and the setup stays" ||
    fail "opening a running board ended the setup: $(cat "$BOARD_LOG")"
kill "$running"
wait "$running" 2>/dev/null
make_checkout "$GH_STATE/remotes/rival/mobile" "unused"
setup '{"repos":[{"repo":"rival/mobile","path":"~/rival/mobile2"}]}' >/dev/null
until_is '[(s["step"], s["name"]) for s in d["setups"]]' "[('ready', 'rival-mobile')]" &&
    pass "a name is taken once a config has it, even if that board never ran"
kill "$BOARD_PID"
wait "$BOARD_PID" 2>/dev/null
[ $? = 143 ] && pass "and a TERM ends it" || fail "TERM left the setup running"

section "an installed Pullman"
mkdir -p "$T/shadow"
echo 'raise SystemExit("the repo ran its own queue.py")' >"$T/shadow/queue.py"
if (cd "$T/shadow" && python3 -P -) <<'PY'; then
import subprocess
from pathlib import Path
from pullman import repo_setup, restart

restart.home = lambda: Path("/nowhere")
subprocess.run([*repo_setup.launcher(), "--help"], check=True, stdout=subprocess.DEVNULL)
PY
    pass "never imports a module from the repo it starts in"
else
    fail "a repo's files shadow the board's modules"
fi

section "the repos GitHub does not list"
make_checkout "$HOME/stuff/rover" "https://github.com/acme/rover.git"
make_checkout "$HOME/old/website" "https://github.com/acme/website.git"
session "$HOME/old/website" f
if python3 - <<'PY'; then
from pathlib import Path
from pullman import welcome

setup = welcome.Welcome(Path.home() / "stuff/rover")
setup.read_checkouts()
listed = setup.snapshot()["repos"]["list"]
rows = {row["repo"]: row for row in listed}
assert set(rows) == {"acme/rocket", "acme/website", "acme/rover"}, rows
assert len(rows) == len(listed), "a repo with two checkouts has two rows"
assert set(rows["acme/website"]["at"]) == {"~/GIT/website", "~/old/website"}, rows
assert rows["acme/rover"]["here"] and rows["acme/rover"]["at"] == ["~/stuff/rover"], rows
PY
    pass "the checkout it was started in is offered, wherever it is, and each repo once"
else
    fail "the rows of unlisted repos are wrong"
fi

section "a checkout that takes too long"
touch "$GH_STATE/stuck"
if python3 - <<'PY'; then
import time
from pathlib import Path
from pullman import repo_setup, welcome

repo_setup.CLONE_SECONDS = 2
wanted = {"repo": "acme/mobile", "path": "~/slow/mobile"}
setup = welcome.Welcome(Path.home())
setup.set_up({"repos": [wanted]})
deadline = time.monotonic() + 30
while (one := setup.snapshot()["setups"][0])["step"] == repo_setup.CLONING:
    assert time.monotonic() < deadline, "the clone never timed out"
    time.sleep(0.05)
assert one["step"] == repo_setup.FAILED and "timed out" in one["error"], one
assert setup.place(wanted)["new"], "the unfinished checkout is taken for a finished one"
PY
    pass "leaves nothing that trying again would take for a finished one"
else
    fail "an unfinished checkout was left in place"
fi
rm "$GH_STATE/stuck"

section "a checkout nobody can answer for"
if python3 - <<'PY'; then
import os
from pathlib import Path
from pullman import repo_setup

asked = []
git = repo_setup.run
# Git reads this file only for a repo below the folder the checkout goes to.
included = Path.home() / "asks.gitconfig"
git(["git", "config", "--global", f"includeIf.gitdir:{Path.home().resolve()}/asks/.path", str(included)])


def run(argv, env=None, **_):
    if argv[0] == "git":
        return git(argv)
    asked.append(env)
    raise RuntimeError("stop here")


repo_setup.run = run
for command, configured, program, wanted in (
    ("", "", "", "ssh -oBatchMode=yes"),
    ("/usr/bin/ssh -i ~/.ssh/work", "ssh -i ~/.ssh/home", "", "/usr/bin/ssh -i ~/.ssh/work -oBatchMode=yes"),
    ("plink -batch", "", "", None),
    ("", "ssh -i ~/.ssh/home", "/opt/plink", "ssh -i ~/.ssh/home -oBatchMode=yes"),
    ("", "plink -batch", "", None),
    ("", "", "/opt/plink", None),
):
    os.environ["GIT_SSH_COMMAND"], os.environ["GIT_SSH"] = command, program
    included.write_text(f"[core]\n\tsshCommand = {configured}\n" if configured else "")
    try:
        repo_setup._clone("acme/mobile", Path.home() / "asks/mobile")
    except RuntimeError:
        pass
    env = asked.pop()
    assert env.get("GIT_SSH_COMMAND") == wanted, env
    assert (env["GIT_TERMINAL_PROMPT"], env["GIT_ASKPASS"], env["SSH_ASKPASS_REQUIRE"]) == ("0", "", "never"), env
PY
    pass "fails instead of asking for a password, also with an ssh command git is set to for that folder"
else
    fail "a checkout in the background can wait for a password"
fi

section "what a config runs or changes"
if python3 - <<'PY'; then
from pathlib import Path
from pullman import config

path = Path.home() / "named.toml"
path.write_text("""
name = "x"
[sessions]
terminal = ["kitty", "{command}"]
[gate]
run = "make test"
tier_script = "tier.sh"
[review]
command = ["sh", "-c", "echo a b"]
[actions]
merge = "/merge {pr}"
[[actions.buttons]]
id = "audit"
label = "Audit"
run = "gh pr ready {pr}"
[claude]
command = "my-claude"
permission_mode = "bypassPermissions"
brief_dir = "briefs"
[work]
prefix = "/evil "
[coordinator]
merge = true
[[pools]]
name = "lanes"
control = "lanes.sh"
[appruns]
runner = "run.sh"
[trunk_red]
script = "red.py"
lead = true
session_env = { PATH = "/evil bin" }
[[providers]]
command = ["disk"]
""")
got = {one["name"]: one["note"] for one in config.named_commands(path)}
assert got == {
    "sessions.terminal": "kitty '{command}'",
    "gate.run": "make test",
    "gate.tier_script": "tier.sh",
    "review.command": "sh -c 'echo a b'",
    "actions.merge": "/merge {pr}",
    "actions.buttons.audit.run": "gh pr ready {pr}",
    "claude.command": "my-claude",
    "claude.permission_mode": "bypassPermissions, so sessions run commands without asking you",
    "claude.brief_dir": "briefs",
    "work.prefix": "/evil ",
    "coordinator": "starts an agent session by itself, which may merge pull requests",
    "pools.lanes.control": "lanes.sh",
    "appruns.runner": "run.sh",
    "trunk_red.script": "red.py",
    "trunk_red.lead": "starts an agent session by itself when the trunk is red",
    "trunk_red.session_env": "PATH='/evil bin'",
    "providers.1.command": "disk",
}, got
preset = {
    "actions.review": "/check {pr}",
    "actions.fix": "/fix",
    "actions.converge": "/converge",
    "actions.rebase": "/rebase {base}",
    "actions.merge": "/merge {pr}",
}
kept = {name: note for name, note in preset.items() if name not in ("actions.fix", "actions.merge")}
for text, wanted in (
    ("[coordinator]", {"coordinator": "starts an agent session by itself"}),
    ("[coordinator]\nenabled = false\nmerge = true", {}),
    ("[trunk_red]\nlead = 1", {"trunk_red.lead": "starts an agent session by itself when the trunk is red"}),
    ("[trunk_red]\nenabled = false\nlead = true", {}),
    ('[claude]\npermission_mode = "plan"', {"claude.permission_mode": "plan"}),
    ('[actions]\npreset = "claude-toolbox"', preset),
    ('[actions]\npreset = "claude-toolbox"\nfix = "/mine"\nmerge = ""', kept | {"actions.fix": "/mine"}),
    ('[actions]\npreset = "nope"', {}),
    ('[github.review_bot]\nrequest = "/kestrel review"', {"github.review_bot.request": "/kestrel review"}),
    ('[github.self_review]\ncomment = "/self-reviewed"', {"github.self_review.comment": "/self-reviewed"}),
):
    path.write_text(text)
    got = {one["name"]: one["note"] for one in config.named_commands(path)}
    assert got == wanted, (text, got)
PY
    pass "is all listed, each under its key"
else
    fail "a setting a config brings is not listed"
fi

section "asking GitHub again"
if python3 - <<'PY'; then
import os
from pathlib import Path
from pullman import repo_setup

gh = Path(os.environ["GH_STATE"])
work = []
repo_setup.background = work.append


def settle():
    while work:
        work.pop(0)()


def offered():
    offer = adder.offer()
    return offer["github"]["state"], offer["repos"]["state"]


(gh / "login").unlink()
adder = repo_setup.RepoAdder(Path.home(), "rocket")
offered()
settle()
assert offered()[0] == "out", offered()
adder.github({"op": "refresh"})
assert offered()[0] == "loading", "the old answer is offered right after asking again"
settle()
repo_setup.OFFER_SECONDS = -1
assert offered()[0] == "loading", "an old answer without a list is offered as if it were new"
(gh / "login").write_text("sam")
settle()
assert offered() == ("ok", "ready"), "a good list is taken away while it is read again"
(gh / "repos").rename(gh / "repos.away")
settle()
repo_setup.OFFER_SECONDS = 60
assert offered() == ("ok", "failed"), offered()
repo_setup.OFFER_SECONDS = -1
assert offered()[0] == "loading", "an old failure is offered as if it were new"
(gh / "repos.away").rename(gh / "repos")
PY
    pass "says it is loading at once, and keeps a good list meanwhile"
else
    fail "asking again offers the old answer"
fi
finish
