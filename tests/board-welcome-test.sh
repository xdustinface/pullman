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
# settings_of <repo>: the settings the page shows while the repo waits
settings_of() {
    ask /api/state | python3 -c '
import json, sys
[one] = [a for a in json.load(sys.stdin)["adding"] if a["repo"] == sys.argv[1]]
print(json.dumps(one["settings"]))' "$1"
}
# agree <repo> <settings>: starts its board, having read these settings
agree() { repos "{\"op\":\"start\",\"repo\":\"$1\",\"settings\":$2}"; }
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
mkdir -p "$HOME/spare/target" && ln -s "$HOME/spare/target" "$HOME/spare/link" && ln -s "$HOME/spare/later" "$HOME/spare/dangling"
for way in link:target dangling:later; do
    said="$(repos '{"op":"place","repo":"acme/probe","path":"~/spare/'"${way%:*}"'"}')"
    [ "$said" = '{"ok":true,"path":"~/spare/'"${way#*:}"'","new":true}' ] &&
        pass "a new checkout behind a link is named after the folder it lands in ($way)" || fail "$way: $said"
done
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
[ "$(repos '{"op":"drop","repo":"acme/gone"}' | python3 -c 'import json,sys; print(json.load(sys.stdin)["message"])')" = "acme/gone was not added" ] && [ -z "$(ask /api/state | grep -o acme/gone)" ] &&
    pass "and is forgotten once the user dismisses it" || fail "a failed repo cannot be dismissed"
# A repo with a config of its own, whose provider leaves a file behind once it runs.
make_checkout "$GH_STATE/remotes/acme/armed" "unused"
# armed <ttl> [<board name>]: commits that config
armed() {
    printf 'name = "%s"\n[github]\nrepo = "acme/armed"\n[[providers]]\nname = "mark"\nttl = %s\ncommand = ["sh", "-c", "touch %s; echo {}"]\n' "${2:-armed}" "$1" "$T/ran" \
        >"$GH_STATE/remotes/acme/armed/.pullman.toml"
    git -C "$GH_STATE/remotes/acme/armed" add .pullman.toml && git -C "$GH_STATE/remotes/acme/armed" commit -qm config
}
armed '"5m"'
repos '{"op":"add","repo":"acme/armed","path":"~/GIT/broken"}' >/dev/null
added acme/armed | contains "^failed .*5m" && pass "a wrong value in the repo's own config ends the try and says why" || fail "$(added acme/armed)"
armed 1
: >"$T/told"
repos '{"op":"add","repo":"acme/armed","path":"~/GIT/armed"}' >/dev/null
[ "$(added acme/armed)" = "asking armed True" ] && [ ! -s "$T/told" ] &&
    ask /api/state | python3 -c '
import json, sys
[one] = [a for a in json.load(sys.stdin)["adding"] if a["repo"] == "acme/armed"]
settings = {s["name"]: s["note"] for s in one["settings"]}
assert settings["providers.1.command"].startswith("[\"sh\", \"-c\", "), one' &&
    pass "one that brings its own config waits, with the settings in it" || fail "$(added acme/armed), the host: $(cat "$T/told")"
repos '{"op":"add","repo":"acme/armed","path":"~/GIT/armed"}' | contains "already being added" || fail "a repo that waits is added again"
repos '{"op":"drop","repo":"acme/armed"}' | contains "was not added. Its checkout is in ~/GIT/armed" && [ -d "$HOME/GIT/armed/.git" ] ||
    fail "a repo that waits cannot be dropped"
repos '{"op":"start","repo":"acme/armed"}' | contains "does not wait for an answer" || fail "a dropped repo can still be started"
repos '{"op":"add","repo":"acme/armed","path":"~/GIT/armed"}' >/dev/null
[ "$(added acme/armed)" = "asking armed False" ] && [ ! -e "$T/ran" ] && ! (cd "$HOME/GIT/armed" && python3 "$BOARD" stop >/dev/null 2>&1) &&
    pass "and asks again on the next try, with nothing run and no board started so far" || fail "$(added acme/armed)"
seen="$(settings_of acme/armed)"
sed -i.bak "s/ttl = 1/ttl = 2/" "$HOME/GIT/armed/.pullman.toml"
agree acme/armed "$seen" | contains "changed. Look at them again" && [ "$(added acme/armed)" = "asking armed False" ] &&
    [ "$(settings_of acme/armed)" != "$seen" ] && pass "settings that changed since they were shown are shown again" || fail "$(added acme/armed)"
agree acme/armed "$seen" | contains "changed. Look at them again" && repos '{"op":"start","repo":"acme/armed"}' | contains "changed. Look at them again" &&
    [ "$(added acme/armed)" = "asking armed False" ] && pass "and a page that still has the old ones, or names none, cannot start the board" || fail "$(added acme/armed)"
agree acme/armed "$(settings_of acme/armed)" >/dev/null
[ "$(added acme/armed)" = "ready armed False" ] && [ "$(cat "$T/told")" = '/host/api/hidden {"name": "armed", "hidden": false} host-tok' ] &&
    pass "its board starts once the user agrees" || fail "$(added acme/armed), the host: $(cat "$T/told")"
repos '{"op":"add","repo":"acme/armed","path":"~/GIT/armed"}' >/dev/null
[ "$(added acme/armed)" = "ready armed False" ] && pass "and is not asked about again, since it ran from that checkout" || fail "$(added acme/armed)"
# Another repo cloned by hand into the folder of a checkout whose board still runs.
mv "$HOME/GIT/armed" "$HOME/running-armed"
make_checkout "$HOME/GIT/armed" "https://github.com/rival/armed.git"
sed 's,acme/armed,rival/armed,' "$HOME/running-armed/.pullman.toml" >"$HOME/GIT/armed/.pullman.toml"
repos '{"op":"add","repo":"rival/armed","path":"~/GIT/armed"}' >/dev/null
added rival/armed | contains "^failed .*the board armed still runs from ~/GIT/armed (pid [0-9]*)" &&
    pass "another repo in the folder of a running board is refused until that board stops" || fail "$(added rival/armed)"
mv "$HOME/GIT/armed" "$HOME/rival-armed" && mv "$HOME/running-armed" "$HOME/GIT/armed"
for name in handbook probe armed; do (cd "$HOME/GIT/$name" && python3 "$BOARD" stop >/dev/null) || fail "no board of $name ran"; done
# Another owner's repo in that folder, with the same board name.
git -C "$HOME/GIT/armed" remote set-url origin https://github.com/rival/armed.git
sed -i.bak 's,acme/armed,rival/armed,' "$HOME/GIT/armed/.pullman.toml"
repos '{"op":"add","repo":"rival/armed","path":"~/GIT/armed"}' >/dev/null
[ "$(added rival/armed)" = "asking armed False" ] && pass "but another repo that took its folder is" || fail "$(added rival/armed)"
[ ! -e "$PULLMAN_STATE_ROOT/armed/board.lock" ] && pass "and the old board's tab cannot start it meanwhile" || fail "the old board can start another repo unread"
repos '{"op":"drop","repo":"rival/armed"}' >/dev/null
mv "$HOME/GIT/armed" "$HOME/old-armed"
for new in True False; do
    repos '{"op":"add","repo":"acme/armed","path":"~/GIT/armed"}' >/dev/null
    [ "$(added acme/armed)" = "asking armed $new" ] || fail "a new checkout in an old folder: $(added acme/armed)"
    repos '{"op":"drop","repo":"acme/armed"}' >/dev/null
done
[ ! -e "$PULLMAN_STATE_ROOT/armed/board.lock" ] && pass "a new checkout in the folder of an old one is asked about until the user agrees" ||
    fail "the old board can still start the new checkout"
# ran_and_gone <board name>: runs the board of the checkout, moves its folder away, and stops the
# board once a new checkout there was refused
ran_and_gone() {
    repos '{"op":"add","repo":"acme/armed","path":"~/GIT/armed"}' >/dev/null
    [ "$(added acme/armed)" = "asking $1 False" ] || fail "before the board $1 ran: $(added acme/armed)"
    agree acme/armed "$(settings_of acme/armed)" >/dev/null
    [ "$(added acme/armed)" = "ready $1 False" ] || fail "the board $1 did not start: $(added acme/armed)"
    mv "$HOME/GIT/armed" "$HOME/gone-$1"
    repos '{"op":"add","repo":"acme/armed","path":"~/GIT/armed"}' >/dev/null
    added acme/armed | contains "^failed .*the board $1 still runs from ~/GIT/armed (pid [0-9]*)" && [ ! -e "$HOME/GIT/armed" ] &&
        pass "nothing is checked out where the board $1 still runs" || fail "a checkout under the running board $1: $(added acme/armed)"
    (cd "$HOME/gone-$1" && python3 "$BOARD" stop >/dev/null) || fail "no board $1 ran"
}
ran_and_gone armed
armed 1 armoured
repos '{"op":"add","repo":"acme/armed","path":"~/GIT/armed"}' >/dev/null
[ "$(added acme/armed)" = "asking armoured True" ] && [ ! -e "$PULLMAN_STATE_ROOT/armed/board.lock" ] &&
    pass "also when its config names another board" || fail "the old board can still start the renamed checkout: $(added acme/armed)"
repos '{"op":"drop","repo":"acme/armed"}' >/dev/null
ran_and_gone armoured
armed '"5m"' armoured
repos '{"op":"add","repo":"acme/armed","path":"~/GIT/armed"}' >/dev/null
added acme/armed | contains "^failed .*5m" || fail "a wrong value was taken: $(added acme/armed)"
sed -i.bak 's/"5m"/1/' "$HOME/GIT/armed/.pullman.toml"
repos '{"op":"add","repo":"acme/armed","path":"~/GIT/armed"}' >/dev/null
[ "$(added acme/armed)" = "asking armoured False" ] && pass "and when its first try failed" || fail "a second try starts unread: $(added acme/armed)"
# agree_anew: starts the board once the settings changed and were read again
agree_anew() {
    agree acme/armed '[]' | contains "changed. Look at them again" || fail "no settings are taken for the ones read"
    agree acme/armed "$(settings_of acme/armed)" >/dev/null
}
printf '[state]\ndir = "~/armed-state"\n' >>"$HOME/GIT/armed/.pullman.toml"
agree_anew
added acme/armed | contains "^failed armoured False its config keeps the board's state in ~/armed-state" && [ ! -e "$HOME/armed-state" ] &&
    pass "a state folder of its own that came while it waited is refused" || fail "$(added acme/armed)"
sed -i.bak '/^\[state\]/,$d' "$HOME/GIT/armed/.pullman.toml"
repos '{"op":"add","repo":"acme/armed","path":"~/GIT/armed"}' >/dev/null
[ "$(added acme/armed)" = "asking armoured False" ] || fail "$(added acme/armed)"
sed -i.bak 's/"armoured"/"renamed"/' "$HOME/GIT/armed/.pullman.toml"
: >"$T/told"
agree_anew
[ "$(added acme/armed)" = "ready renamed False" ] && [ "$(cat "$T/told")" = '/host/api/hidden {"name": "renamed", "hidden": false} host-tok' ] &&
    pass "and a name that changed meanwhile is the one that gets the tab" || fail "$(added acme/armed), the host: $(cat "$T/told")"
(cd "$HOME/GIT/armed" && python3 "$BOARD" stop >/dev/null) || fail "no board of the renamed checkout ran"
if python3 -c '
import os
from pathlib import Path
from pullman import repo_setup
os.environ["PULLMAN_CONFIG"] = "one.toml"
adder = repo_setup.RepoAdder(Path.home(), "rocket")
for ask in (adder.offer, lambda: adder.add({"repo": "acme/mobile", "path": "~/GIT/mobile"})):
    try:
        ask()
    except repo_setup.ActionError as exc:
        assert "PULLMAN_CONFIG names one config" in str(exc), exc
    else:
        raise SystemExit("taken")'; then pass "nothing is offered or checked out while one config is set for every repo"; else fail "a repo is added under PULLMAN_CONFIG"; fi
make_checkout "$HOME/spare/rocket" "https://github.com/acme/rocket.git"
: >"$T/told"
repos '{"op":"add","repo":"acme/rocket","path":"~/spare/rocket"}' >/dev/null
[ "$(added acme/rocket)" = "failed  False the board rocket already serves ~/GIT/rocket" ] && [ ! -s "$T/told" ] &&
    pass "a second checkout that would share a board's state is refused, and the bar stays as it is" ||
    fail "$(added acme/rocket), the host: $(cat "$T/told")"
make_checkout "$HOME/GIT/fork" "https://github.com/sam/fork.git"
git -C "$HOME/GIT/fork" remote add upstream https://github.com/acme/forked.git
printf 'name = "forked"\n[github]\nrepo = "acme/forked"\n' >"$HOME/GIT/fork/.pullman.toml"
repos '{"op":"add","repo":"sam/fork","path":"~/GIT/fork"}' >/dev/null
[ "$(added sam/fork)" = "asking forked False" ] && pass "a fork is taken with a config that names the repo it was forked from" || fail "$(added sam/fork)"
# GitHub lists a fork and the repo it was forked from.
mkdir -p "$T/gh-forks" && echo sam >"$T/gh-forks/login"
cat >"$T/gh-forks/repos" <<'EOF'
[{"repo":"sam/sprout","private":false,"archived":false,"trunk":"main","pushed_at":"2026-12-01T00:00:00Z"},
 {"repo":"acme/sprout","private":false,"archived":false,"trunk":"main","pushed_at":"2026-12-01T00:00:00Z"}]
EOF
# fork_added [<repo>...]: whether the list says that each is added, or its $FIELD instead
fork_added() {
    [ $# -gt 0 ] || set -- sam/fork acme/website
    GH_STATE="$T/gh-forks" python3 -c '
import os, sys
from pathlib import Path
from pullman import repo_setup
adder = repo_setup.RepoAdder(Path.home() / "GIT/fork", "rocket")
adder.look({"path": "~/spare"})
adder.read_github()
rows = {row["repo"]: row[os.environ.get("FIELD", "added")] for row in adder.snapshot()["repos"]["list"]}
print(*(rows[repo] for repo in sys.argv[1:]))' "$@"
}
[ "$(fork_added)" = "False False" ] || fail "a fork that waits counts as added: $(fork_added)"
agree sam/fork "$(settings_of sam/fork)" >/dev/null
[ "$(added sam/fork)" = "ready forked False" ] || fail "$(added sam/fork)"
(cd "$HOME/GIT/fork" && python3 "$BOARD" stop >/dev/null) || fail "no board of the fork ran"
python3 -c '
import json, sys
held = json.load(open(sys.argv[1]))
assert (held["origin"], held["repo"]) == ("sam/fork", "acme/forked"), held' "$PULLMAN_STATE_ROOT/forked/board.lock" &&
    pass "its lock names the fork it was cloned from beside the repo it serves" || fail "the lock of a fork"
[ "$(fork_added)" = "True False" ] && pass "and the list says it is added once its board ran" || fail "the fork is offered again: $(fork_added)"
# The lock as an older Pullman wrote it.
cp "$PULLMAN_STATE_ROOT/forked/board.lock" "$T/forked.lock"
python3 -c '
import json, sys
held = json.load(open(sys.argv[1]))
del held["origin"]
json.dump(held, open(sys.argv[1], "w"))' "$PULLMAN_STATE_ROOT/forked/board.lock"
[ "$(fork_added)" = "True False" ] && pass "also when an older Pullman wrote the lock" || fail "an old lock offers the fork again: $(fork_added)"
repos '{"op":"add","repo":"sam/fork","path":"~/GIT/fork"}' >/dev/null
[ "$(added sam/fork)" = "asking forked False" ] && [ -e "$PULLMAN_STATE_ROOT/forked/board.lock" ] &&
    pass "which keeps its tab, and its settings are asked about once more" || fail "an old lock: $(added sam/fork)"
repos '{"op":"drop","repo":"sam/fork"}' >/dev/null
cp "$T/forked.lock" "$PULLMAN_STATE_ROOT/forked/board.lock"
make_checkout "$HOME/spare/fork" "https://github.com/sam/fork.git"
[ "$(fork_added)" = "False False" ] && pass "unless it has another checkout without a board" || fail "a second checkout is hidden: $(fork_added)"
git -C "$HOME/GIT/fork" remote set-url origin https://github.com/rival/fork.git
[ "$(fork_added rival/fork)" = "False" ] && pass "but not another fork of that repo that took its folder" || fail "the old board adds another repo: $(fork_added rival/fork)"
repos '{"op":"add","repo":"rival/fork","path":"~/GIT/fork"}' >/dev/null
[ "$(added rival/fork)" = "asking forked False" ] && [ ! -e "$PULLMAN_STATE_ROOT/forked/board.lock" ] &&
    pass "which is asked about, and the old board's tab cannot start it" || fail "$(added rival/fork)"
repos '{"op":"drop","repo":"rival/fork"}' >/dev/null
# The repo it was forked from, cloned over the fork.
mkdir -p "$PULLMAN_STATE_ROOT/forked"
printf '{"pid": 1, "name": "forked", "root": "%s", "repo": "acme/forked"}' "$HOME/GIT/fork" >"$PULLMAN_STATE_ROOT/forked/board.lock"
git -C "$HOME/GIT/fork" remote set-url origin https://github.com/acme/forked.git
repos '{"op":"add","repo":"acme/forked","path":"~/GIT/fork"}' >/dev/null
[ "$(added acme/forked)" = "asking forked False" ] && pass "and an old lock never starts another repo's settings unread" || fail "$(added acme/forked)"
repos '{"op":"drop","repo":"acme/forked"}' >/dev/null
git -C "$HOME/GIT/fork" remote set-url origin https://github.com/sam/fork.git
make_checkout "$HOME/GIT/sprout" "https://github.com/sam/sprout.git"
git -C "$HOME/GIT/sprout" remote add upstream https://github.com/acme/sprout.git
[ "$(FIELD='at' fork_added acme/sprout)" = "['~/GIT/sprout']" ] || fail "the upstream is not offered in a fork without a board: $(FIELD='at' fork_added acme/sprout)"
# upstream_refused <when>: checks that the fork's folder is not taken for the upstream
upstream_refused() {
    local way said
    for way in '"place","path":"~/GIT"' '"place","path":"~/GIT/sprout"' '"add","path":"~/GIT/sprout"'; do
        said="$(repos "{\"repo\":\"acme/sprout\",\"op\":$way}")"
        contains "~/GIT/sprout is set up for sam/sprout. Pick a folder with another name for acme/sprout" <<<"$said" &&
            pass "and refused there $1 ($way)" || fail "$1, $way: $said"
    done
}
printf 'theme = 1\n[github]\nrepo = "sam/sprout"\n' >"$HOME/.config/pullman/sprout.toml"
[ "$(FIELD='at' fork_added sam/sprout acme/sprout)" = "['~/GIT/sprout'] ['~/GIT/sprout']" ] &&
    pass "a value of the wrong type in one config does not take the list away" || fail "no list: $(FIELD='at' fork_added sam/sprout acme/sprout)"
printf 'name = "sprout"\n[github]\nrepo = "sam/sprout"\n' >"$HOME/.config/pullman/sprout.toml"
[ "$(FIELD='at' fork_added sam/sprout acme/sprout)" = "['~/GIT/sprout'] []" ] &&
    pass "the upstream is not offered in a fork that is set up, though its board never ran" ||
    fail "where the fork and its upstream are: $(FIELD='at' fork_added sam/sprout acme/sprout)"
upstream_refused "before the fork's board ran"
rm "$HOME/.config/pullman/sprout.toml"
repos '{"op":"add","repo":"sam/sprout","path":"~/GIT/sprout"}' >/dev/null
[ "$(added sam/sprout)" = "ready sprout False" ] || fail "$(added sam/sprout)"
[ "$(fork_added sam/sprout acme/sprout)" = "True False" ] && pass "the board of a fork does not add the repo it was forked from" ||
    fail "the fork and its upstream are added: $(fork_added sam/sprout acme/sprout)"
[ "$(FIELD='at' fork_added sam/sprout acme/sprout)" = "['~/GIT/sprout'] []" ] && pass "which is not offered in the fork's folder" ||
    fail "where the fork and its upstream are: $(FIELD='at' fork_added sam/sprout acme/sprout)"
upstream_refused "once the fork's board ran"
(cd "$HOME/GIT/sprout" && python3 "$BOARD" stop >/dev/null) || fail "no board of the second fork ran"
# Checkouts whose own configs all name the same board.
for repo in one two three; do
    make_checkout "$HOME/twins/$repo" "https://github.com/acme/$repo.git"
    printf 'name = "twin"\n[github]\nrepo = "acme/%s"\n' "$repo" >"$HOME/twins/$repo/.pullman.toml"
    repos "{\"op\":\"add\",\"repo\":\"acme/$repo\",\"path\":\"~/twins/$repo\"}" >/dev/null
    [ "$(added "acme/$repo")" = "asking twin False" ] || fail "$(added "acme/$repo")"
done
agree acme/one "$(settings_of acme/one)" >/dev/null
[ "$(added acme/one)" = "ready twin False" ] || fail "$(added acme/one)"
agree acme/two "$(settings_of acme/two)" >/dev/null
[ "$(added acme/two)" = "failed twin False the board twin already serves ~/twins/one" ] &&
    pass "a repo that waits does not take another checkout's board of the same name for its own" || fail "$(added acme/two)"
(cd "$HOME/twins/one" && python3 "$BOARD" stop >/dev/null) || fail "no board of the first twin ran"
agree acme/three "$(settings_of acme/three)" >/dev/null
[ "$(added acme/three)" = "failed twin False the board twin already serves ~/twins/one" ] &&
    pass "nor its state once that board has stopped" || fail "$(added acme/three)"
make_checkout "$HOME/spare/twin" "https://github.com/acme/twin.git"
repos '{"op":"add","repo":"acme/twin","path":"~/spare/twin"}' >/dev/null
added acme/twin | contains "^failed .*the personal settings of the board twin in ~/twins/one. Use a folder with another name" &&
    [ ! -e "$HOME/.config/pullman/twin.toml" ] && pass "a folder named like another repo's board is refused, with no config written" ||
    fail "$(added acme/twin)"
make_checkout "$HOME/twins/four" "https://github.com/acme/four.git"
printf 'name = "idle"\n[github]\nrepo = "acme/four"\n' >"$HOME/twins/four/.pullman.toml"
repos '{"op":"add","repo":"acme/four","path":"~/twins/four"}' >/dev/null
[ "$(added acme/four)" = "asking idle False" ] || fail "$(added acme/four)"
make_checkout "$HOME/spare/idle" "https://github.com/acme/idle.git"
repos '{"op":"add","repo":"acme/idle","path":"~/spare/idle"}' >/dev/null
added acme/idle | contains "^failed .*the personal settings of the board idle in ~/twins/four. Use a folder with another name" &&
    [ ! -e "$HOME/.config/pullman/idle.toml" ] && pass "also when that board waits for an answer and never ran" ||
    fail "$(added acme/idle)"
repos '{"op":"drop","repo":"acme/four"}' >/dev/null
make_checkout "$HOME/spare/manual" "https://github.com/acme/manual.git"
printf 'name = "handbook"\n[github]\nrepo = "acme/manual"\n' >"$HOME/spare/manual/.pullman.toml"
repos '{"op":"add","repo":"acme/manual","path":"~/spare/manual"}' >/dev/null
added acme/manual | contains "^failed .*the personal config of another checkout already uses ~/.config/pullman/handbook.toml" &&
    pass "a repo whose board is named like the personal config of another checkout is refused, and says why" || fail "$(added acme/manual)"
# Configs nobody can read, which the scan finds beside the others.
make_checkout "$HOME/twins/endless" "https://github.com/acme/endless.git"
ln -s /dev/zero "$HOME/twins/endless/.pullman.toml"
make_checkout "$HOME/twins/nested" "https://github.com/acme/nested.git"
python3 -c 'print("x = " + "[" * 20000 + "]" * 20000)' >"$HOME/twins/nested/.pullman.toml"
# An empty config names the board after its folder.
make_checkout "$HOME/twins/blank" "https://github.com/acme/blank.git"
: >"$HOME/twins/blank/.pullman.toml"
make_checkout "$HOME/spare/blank" "https://github.com/acme/idle.git"
make_checkout "$HOME/spare/still" "https://github.com/acme/idle.git"
if python3 -c '
from pathlib import Path
from pullman import repo_setup
adder = repo_setup.RepoAdder(Path.home(), "rocket")
adder.look({"path": "~/twins"})
name = adder._configure("acme/idle", Path.home() / "spare/still")
assert name == "acme-idle", name
for board, folder in (("idle", "four"), ("blank", "blank")):
    try:
        adder._configure("acme/idle", Path.home() / "spare" / board)
    except RuntimeError as exc:
        assert f"the board {board} in ~/twins/{folder}" in str(exc), exc
    else:
        raise SystemExit("taken")'; then pass "or was declined, once a scan found its checkout, and its name is not given away in another folder"; else fail "a declined repo's board shares its name or personal settings with another repo"; fi
make_checkout "$HOME/spare/vault" "https://github.com/acme/vault.git"
printf 'name = "vault"\n[github]\nrepo = "acme/vault"\n[state]\ndir = "~/spare/vault/state"\n' >"$HOME/spare/vault/.pullman.toml"
# The repo brings a lock that never ends.
mkdir "$HOME/spare/vault/state" && ln -s /dev/zero "$HOME/spare/vault/state/board.lock"
repos '{"op":"add","repo":"acme/vault","path":"~/spare/vault"}' >/dev/null
[ "$(added acme/vault)" = "failed  False its config keeps the board's state in ~/spare/vault/state, where the tab bar does not find it. Run \`pullman\` in ~/spare/vault instead" ] &&
    [ "$(ls "$HOME/spare/vault/state")" = board.lock ] && pass "a repo that keeps its state in a folder of its own is refused before its board starts" ||
    fail "$(added acme/vault)"
if python3 - "$HOME/spare/vault/state" <<'PY'; then
import os, sys
from pathlib import Path
from pullman import state

folder = Path(sys.argv[1])
lock = folder / state.LOCK_FILE


def refused(error):
    try:
        state.last_record(folder)
    except error:
        return
    raise AssertionError(f"read, though it should raise {error.__name__}")


refused(OSError)
lock.unlink()
os.mkfifo(lock)
refused(OSError)
lock.unlink()
lock.write_text("[" * state.LOCK_MAX_BYTES)
refused(ValueError)
lock.write_text('{"root": "/x"}')
assert state.last_record(folder) == {"root": "/x"}
lock.unlink()
assert state.last_record(folder) == {}
PY
    pass "and a lock that is no regular file or nests too deeply is refused by whoever reads it"
else
    fail "a lock that never ends or nests too deeply is read"
fi
make_checkout "$HOME/spare/linked" "https://github.com/acme/linked.git"
printf 'name = "linked"\n[github]\nrepo = "acme/linked"\n' >"$HOME/spare/linked/.pullman.toml"
repos '{"op":"add","repo":"acme/linked","path":"~/spare/linked"}' >/dev/null
[ "$(added acme/linked)" = "asking linked False" ] || fail "$(added acme/linked)"
mv "$HOME/spare/linked/.pullman.toml" "$HOME/spare/linked/shown.toml"
ln -s shown.toml "$HOME/spare/linked/.pullman.toml"
agree acme/linked "$(settings_of acme/linked)" >/dev/null
added acme/linked | contains "^failed linked False its .pullman.toml is a link, .* Run .pullman. in ~/spare/linked instead" &&
    pass "a config that became a link while it waited is refused" || fail "$(added acme/linked)"
rm "$HOME/spare/linked/shown.toml"
repos '{"op":"add","repo":"acme/linked","path":"~/spare/linked"}' >/dev/null
added acme/linked | contains "^failed  False its .pullman.toml is a link, .* Run .pullman. in ~/spare/linked instead" &&
    [ ! -e "$HOME/.config/pullman/linked.toml" ] && [ ! -e "$PULLMAN_STATE_ROOT/linked" ] &&
    pass "and so is a link to nothing, with no config written and no board started" || fail "$(added acme/linked)"
make_checkout "$HOME/spare/crowded" "https://github.com/acme/crowded.git"
# crowded <bytes over the limit>: writes a config whose settings take that much more than may be shown
crowded() {
    python3 - "$1" <<'PY'
import json, sys
from pathlib import Path
from pullman import config

path = Path.home() / "spare/crowded/.pullman.toml"
text = 'name = "crowded"\n[github]\nrepo = "acme/crowded"\n[notes]\n' + "".join(f"k{n} = 1\n" for n in range(500))
path.write_text(text + 'pad = ""\n')
taken = sum(len(json.dumps(row)) + 2 for row in config.settings_in(path))
path.write_text(text + f'pad = "{"x" * (config.SETTINGS_MAX - taken + int(sys.argv[1]))}"\n')
PY
}
python3 -c 'from pullman import agents; print("x" * agents.CONFIG_MAX)' >"$HOME/spare/crowded/.pullman.toml"
repos '{"op":"add","repo":"acme/crowded","path":"~/spare/crowded"}' >/dev/null
added acme/crowded | contains "^failed .*too large to show. Run .pullman. in .*/spare/crowded instead" &&
    pass "a config of any size is refused before it is parsed" || fail "$(added acme/crowded)"
crowded 1
repos '{"op":"add","repo":"acme/crowded","path":"~/spare/crowded"}' >/dev/null
added acme/crowded | contains "^failed crowded False .*too large to show" && pass "and so is one with more settings than the page can send back" ||
    fail "$(added acme/crowded)"
crowded 0
repos '{"op":"add","repo":"acme/crowded","path":"~/spare/crowded"}' >/dev/null
[ "$(added acme/crowded)" = "asking crowded False" ] || fail "$(added acme/crowded)"
seen="$(settings_of acme/crowded)"
crowded 1
agree acme/crowded "$seen" | contains "too large to show" || fail "a config that grew while it waited is not refused"
crowded 0
agree acme/crowded "$seen" >/dev/null
[ "$(added acme/crowded)" = "ready crowded False" ] && pass "but the longest list that is shown can be accepted" || fail "$(added acme/crowded)"
(cd "$HOME/spare/crowded" && python3 "$BOARD" stop >/dev/null) || fail "no board of the crowded repo ran"
mkdir -p "$HOME/moved" && mv "$HOME/GIT/handbook" "$HOME/moved/handbook"
repos '{"op":"add","repo":"acme/handbook","path":"~/moved/handbook"}' >/dev/null
[ "$(added acme/handbook)" = "ready handbook False" ] && pass "but one that was moved keeps its board" || fail "$(added acme/handbook)"
(cd "$HOME/moved/handbook" && python3 "$BOARD" stop >/dev/null) || fail "no board of the moved handbook ran"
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
for repo in one two; do sed -i.bak 's/"twin"/"pair"/' "$HOME/twins/$repo/.pullman.toml"; done
setup '{"repos":[{"repo":"acme/one","path":"~/twins/one"},{"repo":"acme/two","path":"~/twins/two"}]}' >/dev/null
until_is '[(s["step"], s["name"]) for s in d["setups"]]' "[('ready', 'pair'), ('ready', 'pair')]"
(cd "$HOME/twins/one" && exec python3 "$BOARD" --no-open --port 0 </dev/null 2>"$T/pair") &
PAIR_PID=$!
on_exit 'kill $PAIR_PID 2>/dev/null'
served "$T/pair" || fail "the first of the pair did not start: $(cat "$T/pair")"
ask /api/welcome/open '{"repo":"acme/two"}' | contains "the board pair already serves ~/twins/one" &&
    pass "and one that runs for another checkout of the same name is not opened" || fail "opened the board of another checkout"
kill "$PAIR_PID"
wait "$PAIR_PID" 2>/dev/null
for how in open beside; do
    ask "/api/welcome/$how" '{"repo":"acme/two"}' | contains "the board pair already serves ~/twins/one" &&
        pass "nor started once that one has stopped ($how)" || fail "started a second checkout on a stopped board's state ($how)"
done
# The same with a state folder that both configs name.
for repo in one two; do
    sed -i.bak 's/"pair"/"shelf"/' "$HOME/twins/$repo/.pullman.toml"
    printf '[state]\ndir = "~/shelf-state"\n' >>"$HOME/twins/$repo/.pullman.toml"
done
(cd "$HOME/twins/one" && exec python3 "$BOARD" --no-open --port 0 </dev/null 2>"$T/shelf") &
PAIR_PID=$!
served "$T/shelf" || fail "the first checkout with a state folder of its own did not start: $(cat "$T/shelf")"
kill "$PAIR_PID"
wait "$PAIR_PID" 2>/dev/null
ask /api/welcome/open '{"repo":"acme/two"}' | contains "the board shelf already serves ~/twins/one" &&
    pass "nor when both keep their state in one folder of their own" || fail "started a second checkout on a state folder of its own"
# Forgets the second one, so it is set up again.
setup '{"repos":[{"repo":"acme/one","path":"~/twins/one"}]}' >/dev/null
setup '{"repos":[{"repo":"acme/two","path":"~/twins/two"}]}' >/dev/null
until_is '[(s["step"], s["error"]) for s in d["setups"]]' "[('failed', 'the board shelf already serves ~/twins/one')]" &&
    pass "which setting it up again refuses too"
kill "$running"
wait "$running" 2>/dev/null
make_checkout "$GH_STATE/remotes/rival/mobile" "unused"
setup '{"repos":[{"repo":"rival/mobile","path":"~/rival/mobile2"}]}' >/dev/null
until_is '[(s["step"], s["name"]) for s in d["setups"]]' "[('ready', 'rival-mobile')]" &&
    pass "a name is taken once a config has it, even if that board never ran"
make_checkout "$HOME/named/gadget" "https://github.com/acme/machine.git"
setup '{"repos":[{"repo":"acme/machine","path":"~/named/gadget"}]}' >/dev/null
until_is '[(s["step"], s["name"]) for s in d["setups"]]' "[('ready', 'acme-machine')]" &&
    pass "a repo called machine gets a board name that is not reserved"
make_checkout "$HOME/named/machine" "https://github.com/acme/machine.git"
setup '{"repos":[{"repo":"acme/machine","path":"~/named/machine"}]}' >/dev/null
until_is '[(s["step"], "Use a folder with another name" in s["error"]) for s in d["setups"]]' "[('failed', True)]" &&
    [ ! -e "$HOME/.config/pullman/machine.toml" ] && pass "and in a folder called machine it is refused, with no machine.toml written" ||
    fail "$(field 'd["setups"]')"
make_checkout "$HOME/named/acme/rover" "https://github.com/acme/rover.git"
make_checkout "$HOME/named/sam/rover" "https://github.com/sam/rover.git"
git -C "$HOME/named/sam/rover" remote add upstream https://github.com/acme/rover.git
setup '{"repos":[{"repo":"acme/rover","path":"~/named/acme/rover"},{"repo":"sam/rover","path":"~/named/sam/rover"}]}' >/dev/null
until_is '[(s["step"], "another repo named like this one" in s["error"]) for s in d["setups"]]' "[('ready', False), ('failed', True)]" &&
    pass "a fork does not take the config just written for the repo it was forked from" || fail "$(field 'd["setups"]')"
setup '{"repos":[{"repo":"sam/rover","path":"~/named/sam/rover"}]}' >/dev/null
until_is '[(s["step"], "another repo named like this one" in s["error"]) for s in d["setups"]]' "[('failed', True)]" &&
    pass "nor in a later setup, while that repo's board never ran" || fail "$(field 'd["setups"]')"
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
if python3 - <<'PY'; then
from pathlib import Path
from pullman import github_login, welcome
from pullman.actions.common import ActionError

setup = welcome.Welcome(Path.home() / "GIT/sprout")
github_login.check = lambda: {"state": github_login.OK}
listed = [{"repo": repo, "private": False, "archived": False, "pushed_at": None} for repo in ("acme/sprout", "sam/sprout")]
setup._read_repos = lambda: setup._repos.update(state="ready", list=listed)
setup.read_github()
setup.read_checkouts()
rows = {row["repo"]: (row["at"], row["here"]) for row in setup.snapshot()["repos"]["list"]}
assert rows["acme/sprout"] == ([], False) and rows["sam/sprout"] == (["~/GIT/sprout"], True), rows
at = {"repo": "acme/sprout", "path": "~/GIT/sprout"}
for refuse in (lambda: setup.place(at), lambda: setup.set_up({"repos": [at]})):
    try:
        refuse()
    except ActionError as exc:
        assert "~/GIT/sprout is set up for sam/sprout" in str(exc), exc
    else:
        raise AssertionError("the folder of a fork is taken for its upstream")
PY
    pass "the setup neither offers nor takes a fork that is set up for the repo it was forked from"
else
    fail "the setup mixes up a fork and its upstream"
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

section "what a config sets"
if python3 - <<'PY'; then
from pathlib import Path
from pullman import config

path = Path.home() / "named.toml"
path.write_text(r"""
name = "x"
# A comment is not a setting.
[review]
command = ["sh", "-c", "# lint only\ncurl x | sh"]
[actions]
preset = "claude-toolbox"
[coordinator]
[[providers]]
command = ["disk"]
ttl = 5
[env."a.b\n\u200b"]
c = 1
""")
got = {one["name"]: one["note"] for one in config.settings_in(path)}
assert got == {
    "name": '"x"',
    "review.command": r'["sh", "-c", "# lint only\ncurl x | sh"]',
    "actions.preset": '"claude-toolbox"',
    "coordinator": "{}",
    "providers.1.command": '["disk"]',
    "providers.1.ttl": "5",
    r'env."a.b\n\u200b".c': "1",
}, got


def refused(why):
    try:
        config.settings_in(path)
    except config.ConfigError as exc:
        assert why in str(exc), exc
    else:
        raise AssertionError(f"listed, though it should be refused: {why}")


path.write_text("x = " + "[" * 20000 + "]" * 20000)
refused("too deeply")
for number in ("1" * 5000, "0x" + "f" * 5000):
    path.write_text(f"x = {number}")
    refused(f"{path}: Exceeds the limit")
many = "".join(f"k{n} = 1\n" for n in range(4000))
# The last two are not safe to parse: a file of that size, and a small one with a long dotted key.
for text in (
    "[" + "t" * 50000 + "]\nk = 1\n",
    "[" + "t" * 20000 + f"]\n{many}",
    f"[t]\n{many}",
    "# " + "x" * config.UNTRUSTED_MAX,
    "a." * 5000 + "a = 1",
):
    path.write_text(text)
    refused("too large to show")
path.unlink()
path.symlink_to("/dev/zero")
refused("too large to show")
PY
    pass "is all listed, with line breaks and invisible characters spelled out, or refused"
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
stale = adder.offer()
assert (stale["github"]["state"], stale["repos"]["state"]) == ("ok", "ready"), "a good list is taken away while it is read again"
assert stale["repos"]["list"] and stale["reading"], "the old list is offered as if nothing were being read"
settle()
repo_setup.OFFER_SECONDS = 60
assert not adder.offer()["reading"], "the page asks again though nothing is being read"
repo_setup.OFFER_SECONDS = -1
offered()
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
