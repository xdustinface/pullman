#!/usr/bin/env bash
# Agent accounts: who each one is signed in as, its limits, and adding, signing in again and
# removing one, against stand-ins for both CLIs.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "$0")/lib.sh"

# shellcheck source=tests/fixtures/agent-fakes.sh
. "$(dirname "$0")/fixtures/agent-fakes.sh"

# These checks add every account themselves, from none.
rm -r "$HOME/.local/share/pullman"

probe() {
    local what="$1" script="$2" out
    out=$(PYTHONPATH="$BOARD" python3 -c "$HARNESS
$script" 2>&1)
    if [ "$out" = "ok" ]; then pass "$what"; else fail "$what (got: $out)"; fi
}

HARNESS='
import json, os, pathlib, shutil
from pullman import accounts
from pullman.accounts import store
home = pathlib.Path.home()
claude, codex = accounts.PROVIDERS["claude"], accounts.PROVIDERS["codex"]
def same(got, want, what):
    if got != want:
        raise SystemExit(what + ": " + repr(got))
def refused(call, why):
    try:
        call()
    except accounts.ProviderError as exc:
        if why not in str(exc):
            raise SystemExit("refused for another reason: " + str(exc))
        return
    raise SystemExit("not refused: " + why)
def rows(limits):
    return [(l.id, l.label, l.used_percentage, l.resets_at, l.model) for l in limits]
def loose(provider):
    # An account off the list whose folder is the CLI folder, for the checks of a single login.
    account = store.Account(provider, provider + "-loose")
    account.home.parent.mkdir(parents=True, exist_ok=True)
    if not account.home.is_symlink():
        account.home.symlink_to(home / ("." + provider))
    return account
def signs_in_as(email):
    def sign_in(provider, account):
        (account.home / ".login").write_text(email)
        shutil.copy((home / (".claude" if provider.id == "claude" else ".codex")) / ".usage.json", account.home)
    return sign_in
'

section "limits and logins"

probe "Claude's weekly limit and each model's own one are read, and a field that moved is left out" '
os.environ["CLAUDE_CODE_SESSION_ID"] = "the-session-the-board-runs-in"
usage = claude.usage(home / ".claude")
same(rows(usage.limits), [("seven_day", "Weekly", 13.0, 1893456000.0, None),
    ("seven_day:fable", "Weekly, Fable", 91.5, None, "Fable"),
    ("seven_day:sonnet", "Weekly, Sonnet", 6.0, None, "Sonnet"), ("seven_day:opus", "Weekly, Opus", 40.0, None, "Opus")], "limits")
login = claude.login(home / ".claude")
same((login.signed_in, login.email, login.plan, login.expires_at), (True, "own@example.org", "Max 20x", 1893542400.0), "login")
if "the-session" in (home / "heard").read_text():
    raise SystemExit("Claude was told it runs inside another session")
print("ok")'

probe "a Claude that cannot report its limits is an error, never an empty limit or a signed-out account" '
for mode, why in (("old", "does not report its limits"), ("exit", "closed before")):
    os.environ["FAKE"] = mode
    refused(lambda: claude.usage(home / ".claude"), why)
    report = accounts.check(loose("claude"))
    same((report.state, report.usage, bool(report.error)), (accounts.OK, None, True), mode)
os.environ["FAKE"] = "garbled"
same(accounts.check(loose("claude")).state, accounts.UNKNOWN, "garbled status")
loose("claude").home.unlink()
from pullman.accounts.claude import usage_of
for empty in ({}, {"rate_limits": None}, {"rate_limits": {"seven_day": {"utilization": None}}}):
    refused(lambda: usage_of(empty, 0), "limits")
print("ok")'

probe "Codex's limits are named by length and meter, its own first, with the reset credits" '
usage = codex.usage(home / ".codex")
same(rows(usage.limits), [("seven_day", "Weekly", 2.0, 1900000000.0, None), ("five_hour", "5 hours", 3.0, None, None),
    ("seven_day:gpt-spark", "Weekly, Spark", 50.0, 1900000000.0, "Spark")], "limits")
same((usage.reset_credits, usage.credits_expire_at), (2, 1800000200), "credits")
login = codex.login(home / ".codex")
same((login.email, login.plan, login.identity), ("own@example.org", "Pro", "w1:own@example.org"), "login")
(home / ".codex/.login").rename(home / ".codex/.away")
same(codex.login(home / ".codex").signed_in, False, "signed out")
(home / ".codex/.away").rename(home / ".codex/.login")
print("ok")'

probe "an account is expiring, signed out or without a plan when its CLI says so" '
own = loose("claude")
end = 1893542400.0
same([accounts.check(own, now=at).state for at in (end - 4 * 86400, end - 2 * 86400, end + 86400)],
    [accounts.OK, accounts.EXPIRING, accounts.SIGNED_OUT], "expiry")
status = home / ".claude/.status.json"
status.write_text(json.dumps({"planTier": None}))
same(accounts.check(own).state, accounts.NO_PLAN, "no plan")
status.unlink()
(home / ".claude/.login").rename(home / ".claude/.away")
same(accounts.check(own).state, accounts.SIGNED_OUT, "signed out")
(home / ".claude/.away").rename(home / ".claude/.login")
own.home.unlink()
print("ok")'

probe "an account that pays by API usage has no limits, and nobody asks for them" '
(home / "heard").write_text("")
(home / ".claude/.status.json").write_text(json.dumps({"planTier": None, "authMethod": "api_key"}))
(home / ".codex/.login").rename(home / ".codex/.away")
def checked(key):
    (home / ".codex/.key").write_text(key)
    return accounts.check(loose("codex"))
for report, plan, name in (
    (accounts.check(loose("claude")), "API billing", "own@example.org"),
    (checked("sk-proj-fake000000000wxyz1"), "API key", "sk-proj-***wxyz1"),
    # Codex shows nothing of a short key, and two of them are not one account.
    (checked("sk-short"), "API key", ""),
):
    same((report.state, report.error, report.usage.limits, report.account.plan, report.account.email),
        (accounts.OK, "", (), plan, name), plan)
    same(accounts.on_api(report.account), True, plan)
same(accounts.on_api(store.Account("claude", "x", plan="Max 20x")), False, "a subscription")
same("claude -p" in (home / "heard").read_text(), False, "asked for limits")
(home / ".codex/.key").unlink()
(home / ".codex/.away").rename(home / ".codex/.login")
(home / ".claude/.status.json").unlink()
for provider in ("claude", "codex"):
    loose(provider).home.unlink()
print("ok")'

section "adding"

probe "an added account gets a private folder of its own and keeps its name once signed out" '
added = accounts.add("claude", signs_in_as("work@example.org"))
same(added.home.stat().st_mode & 0o777, 0o700, "mode")
same([a.id for a in accounts.listed("claude")], [added.id], "listed, without the terminal login")
same((home / ".claude/.login").read_text(), "own@example.org", "the terminal login")
(added.home / ".login").unlink()
report = accounts.check(accounts.listed("claude")[0])
same((report.state, report.account.email), (accounts.SIGNED_OUT, "work@example.org"), "signed out")
# A login in the environment never signs in an added account.
for name in ("ANTHROPIC_API_KEY", "ANTHROPIC_PROFILE", "CLAUDE_CODE_USE_MANTLE"):
    os.environ[name] = "1"
    report = accounts.check(accounts.listed("claude")[0])
    same((report.state, report.account.email), (accounts.SIGNED_OUT, "work@example.org"), "signed out beside " + name)
    del os.environ[name]
# Nor does a variable that points Claude at the terminal login, which a failed add leaves signed in.
for folder in ("", str(home / ".claude")):
    os.environ["CLAUDE_SECURESTORAGE_CONFIG_DIR"] = folder
    report = accounts.check(accounts.listed("claude")[0])
    same((report.state, report.account.email), (accounts.SIGNED_OUT, "work@example.org"), "signed out beside the terminal login")
    refused(lambda: accounts.add("claude", lambda provider, account: None), "nobody signed in")
    same((home / ".claude/.login").exists(), True, "the terminal login after a failed add")
del os.environ["CLAUDE_SECURESTORAGE_CONFIG_DIR"]
# Nor does a shared Anthropic profile, which signs in a folder without a login.
profile = home / ".config/anthropic/profile"
profile.parent.mkdir(parents=True)
profile.touch()
report = accounts.check(accounts.listed("claude")[0])
same((report.state, report.account.email), (accounts.SIGNED_OUT, "work@example.org"), "signed out beside a profile")
profile.unlink()
# Nor does the project the caller stands in.
os.chdir(home / "checkout")
report = accounts.check(accounts.listed("claude")[0])
same((report.state, report.account.email), (accounts.SIGNED_OUT, "work@example.org"), "signed out in a checkout")
accounts.sign_in_again(added, signs_in_as("work@example.org"))
same(accounts.check(added).state, accounts.OK, "signed in again")
known = accounts.listed("claude")[0]
(added.home / ".status.json").write_text(json.dumps({"email": None}))
same((accounts.check(known).account, accounts.listed("claude")[0]), (known, known), "kept beside an unnamed login")
(added.home / ".status.json").unlink()
print("ok")'

probe "a sign-in nobody finished, or on an account already added, leaves nothing behind" '
before = accounts.listed()
folders = lambda: sorted(p.name for p in (store.root() / "accounts/claude").iterdir())
kept = folders()
def walked_away(provider, account):
    raise KeyboardInterrupt
refused(lambda: accounts.add("claude", lambda provider, account: None), "nobody signed in")
refused(lambda: accounts.add("claude", signs_in_as("work@example.org")), "already added")
# The account the terminal is signed in to gets a sign-in of its own.
accounts.remove(accounts.add("claude", signs_in_as("own@example.org")))
try:
    accounts.add("claude", walked_away)
except KeyboardInterrupt:
    pass
path, os.environ["PATH"] = os.environ["PATH"], str(home)
refused(lambda: accounts.add("claude", signs_in_as("late@example.org")), "not installed")
os.environ["PATH"] = path
same((accounts.listed(), folders()), (before, kept), "left behind")
# A login that could not be signed out keeps its folder, which the error names.
os.environ["FAKE"] = "stuck"
refused(lambda: accounts.add("claude", signs_in_as("work@example.org")), str(store.root() / "accounts/claude/claude-"))
del os.environ["FAKE"]
(stuck,) = set(folders()) - set(kept)
same(accounts.listed(), before, "listed while stuck")
shutil.rmtree(store.root() / "accounts/claude" / stuck)
# The same address at another provider is another account.
accounts.add("codex", signs_in_as("new@example.org"))
print("ok")'

probe "a Codex login in the environment never signs in an added account" '
os.environ["CODEX_ACCESS_TOKEN"] = "broken"
(added,) = (accounts.check(a) for a in accounts.listed("codex"))
same((added.state, added.account.email), (accounts.OK, "new@example.org"), "the added account")
print("ok")'

section "shared folders"

probe "an added account shares conversations and settings, and keeps its login and state apart" '
own = home / ".claude"
(own / "settings.json").write_text("{}")
(own / "backups").mkdir()
(home / ".claude.json").write_text(json.dumps({"theme": "dark", "oauthAccount": {"emailAddress": "own@example.org"},
    "projects": {"/repo": {"hasTrustDialogAccepted": True, "lastCost": 3}}}))
work = accounts.listed("claude")[0]
accounts.prepare(work)
same(sorted(p.name for p in work.home.iterdir() if p.is_symlink()),
    ["file-history", "plans", "projects", "session-env", "sessions", "settings.json", "tasks"], "linked")
state = json.loads((work.home / ".claude.json").read_text())
same(state, {"theme": "dark", "projects": {"/repo": {"hasTrustDialogAccepted": True}}}, "state")
(work.home / ".claude.json").write_text(json.dumps({**state, "oauthAccount": {"emailAddress": "work@example.org",
    "subscriptionCreatedAt": "2026-01-31T00:00:00Z"}}))
(work.home / "settings.json").unlink()
(work.home / "settings.json").write_text("its own")
(own / "new-folder").mkdir()
(work.home / "old").symlink_to(own / "elsewhere")
accounts.prepare(work)
same((work.home / "settings.json").read_text(), "its own", "a real file it already has")
same((work.home / "new-folder").resolve(), (own / "new-folder").resolve(), "a later entry")
same(json.loads((work.home / ".claude.json").read_text())["oauthAccount"]["emailAddress"], "work@example.org", "its own login")
same(claude.login(work.home).subscribed_at, 1769817600.0, "subscribed")
same(json.loads((home / ".claude.json").read_text())["oauthAccount"]["emailAddress"], "own@example.org", "the own state")
# Claude writes false and empty values for a project nobody answered about.
unanswered = {"hasTrustDialogAccepted": False, "allowedTools": [], "mcpServers": {}}
answered = {"hasTrustDialogAccepted": True, "allowedTools": ["Bash"], "mcpServers": {"its": {}}}
before = {path: path.read_text() for path in (home / ".claude.json", work.home / ".claude.json")}
def shared(own, held):
    for path, entry in zip(before, (own, held)):
        path.write_text(json.dumps({"mcpServers": entry["mcpServers"], "projects": {"/repo": entry}}))
    accounts.prepare(work)
    state = json.loads((work.home / ".claude.json").read_text())
    return state["mcpServers"], state["projects"]["/repo"]
same(shared(unanswered, answered), (answered["mcpServers"], answered), "answers given on the account")
same(shared(answered, unanswered), (answered["mcpServers"], answered), "answers given on the own login")
same(shared({**answered, "allowedTools": ["Read"], "mcpServers": {"own": {}}}, answered),
    ({"own": {}, "its": {}}, {**answered, "allowedTools": ["Bash", "Read"], "mcpServers": {"own": {}, "its": {}}}), "both")
refusing = {**unanswered, "disabledMcpServers": ["tools"], "disabledMcpjsonServers": ["approved", "other"]}
same(shared(refusing, unanswered)[1], refusing, "servers refused on the own login")
allowing = {**answered, "disabledMcpServers": [], "enabledMcpjsonServers": ["approved"]}
same(shared(refusing, allowing)[1], {**allowing, "disabledMcpjsonServers": ["other"]}, "servers allowed on the account")
allowing["disabledMcpjsonServers"] = []
same(shared(refusing, allowing)[1], allowing, "servers allowed again on the account")
for path, text in before.items():
    path.write_text(text)
(work.home / "settings.json").unlink()
print("ok")'

probe "a state file Claude is rewriting, or one that cannot be read, is left alone" '
work = accounts.listed("claude")[0]
path, lock = work.home / ".claude.json", work.home / ".claude.json.lock"
before = path.read_text()
(home / ".claude.json").write_text(json.dumps({"theme": "light"}))
lock.mkdir()
accounts.prepare(work)
same((path.read_text(), lock.exists()), (before, True), "written while locked")
os.utime(lock, (1, 1))
accounts.prepare(work)
same((json.loads(path.read_text())["theme"], lock.exists()), ("light", False), "a lock left behind")
path.write_text("{ torn")
accounts.prepare(work)
same(path.read_text(), "{ torn", "a torn state")
path.write_text(before)
print("ok")'

section "the account in use"

probe "sessions start on the picked account, and on the first one added until one is picked" '
from pullman.actions import claude as launch, haiku
from pullman.actions.common import ActionError
from pullman import sessions, state
sessions.adopt("rocket")
state.adopt(home / "state")
work = accounts.listed("claude")[0]
now = accounts.in_use("claude")
same((now.account.id, now.switched_at), (work.id, None), "at first")
accounts.use(work)
same(accounts.in_use("claude").switched_at, None, "picking the one in use again is no switch")
same(f"claude-session.sh {work.id} claude" in launch._claude_launch("main"), True, "a terminal session")
spare = accounts.add("claude", signs_in_as("spare@example.org"))
refused(lambda: accounts.remove(work), "is in use")
accounts.use(spare)
now = accounts.in_use("claude")
same((now.account.id, now.switched_at > 0), (spare.id, True), "picked")
accounts.use(work)
accounts.remove(spare)
argv = launch.claude_argv("main", None, "rocket-pr-1")
same(argv[argv.index("sh") + 2:][:2], [work.id, "claude"], "an agent view session")
asked = home / "asked"
asked.mkdir()
(asked / "claude").write_text("#!/bin/sh\necho \"$CLAUDE_CONFIG_DIR\"\n")
(asked / "claude").chmod(0o755)
path = os.environ["PATH"]
os.environ["PATH"] = f"{asked}:{path}"
same(haiku.ask("Name it.", "a card"), str(work.home), "a title or category")
os.environ["PATH"] = path
# Both run in the environment a check of the account does, whatever login the shell exports.
for name in claude.login_env:
    os.environ[name] = "1"
import subprocess, sys
words = [*claude.launch_words(work.home), sys.executable, "-c", "import json, os; print(json.dumps(dict(os.environ)))"]
ran, checked = json.loads(subprocess.check_output(words)), claude.env(work.home)
same([n for n in (*claude.login_env, "CLAUDE_CONFIG_DIR", "ANTHROPIC_CONFIG_DIR") if ran.get(n) != checked.get(n)], [], "its environment")
same([n for n in claude.login_env if n in ran], [], "logins the shell exports")
for name in claude.login_env:
    del os.environ[name]
# Neither a board started inside a session nor a folder the shell picks moves a session off it.
for inherited in (work.home / "other", home / "custom"):
    os.environ["CLAUDE_CONFIG_DIR"] = str(inherited)
    same(launch.account_words()[-1], work.id, "beside " + str(inherited))
del os.environ["CLAUDE_CONFIG_DIR"]
shutil.move(work.home, home / "away")
try:
    launch._claude_launch("main")
    raise SystemExit("a session started on an account whose folder is gone")
except ActionError as exc:
    same("could not be set up" in str(exc), True, str(exc))
shutil.move(home / "away", work.home)
listing = store.root() / "accounts.json"
good = listing.read_text()
listing.write_text("{")
try:
    launch._claude_launch("main")
    raise SystemExit("a session started without knowing the account in use")
except ActionError as exc:
    same(str(listing) in str(exc), True, str(exc))
listing.write_text(good)
print("ok")'

probe "Codex sessions start on the picked Codex account, which shares everything but the login" '
import subprocess, sys
from pullman import sessions, state
from pullman.actions import claude as launch
from pullman.codex_driver import CodexDriver
sessions.adopt("rocket")
state.adopt(home / "state")
codex = accounts.PROVIDERS["codex"]
own = home / ".codex"
for name in ("config.toml", "state_5.sqlite", "state_5.sqlite-wal", "models_cache.json", "auth.json", "log"):
    (own / name).touch()
(own / "app-server-control").mkdir()
first = accounts.listed("codex")[0]
other = accounts.add("codex", signs_in_as("codex-work@example.org"))
same(sorted(p.name for p in other.home.iterdir() if p.is_symlink()), ["archived_sessions", "config.toml", "plugins", "rules",
    "sessions", "shell_snapshots", "skills", "state_5.sqlite", "thread-writer-locks"], "linked")
same(f"codex-account.sh {first.id} codex" in launch._codex_launch(), True, "the first one added")
accounts.use(other)
same(f"codex-account.sh {other.id} codex" in launch._codex_launch(resume="x"), True, "a terminal session")
same(other.id in launch._claude_launch("main"), False, "a Claude session")
class Started:
    def launch(self, *args, **kwargs): return kwargs
asked = launch.launch_driver(Started(), launch.Launch("1", "main", "codex", home, None))
same(asked["home"], str(other.home), "an agent view session")
for name in codex.login_env:
    os.environ[name] = "1"
words = [*codex.launch_words(other.home), sys.executable, "-c", "import json, os; print(json.dumps(dict(os.environ)))"]
ran = json.loads(subprocess.check_output(words))
same((ran["CODEX_HOME"], [n for n in codex.login_env if n in ran]), (str(other.home), []), "its environment")
for name in codex.login_env:
    del os.environ[name]
# A board started inside a session on that account still shares the files of `~/.codex`.
out = subprocess.check_output([sys.executable, "-c", "from pullman import agents; print(agents.CODEX_HOME)"],
    env={**os.environ, "CODEX_HOME": str(other.home)}, text=True)
same(out.strip(), str(own), "an inherited account folder")
accounts.use(first)
accounts.remove(other)
same((own / "config.toml").exists(), True, "the shared settings")
print("ok")'

probe "sessions start on an account that pays by API usage as on any other, in the terminal and the agent view" '
from pullman import sessions, state
from pullman.actions import claude as launch
sessions.adopt("rocket")
state.adopt(home / "state")
class Started:
    def launch(self, *args, **kwargs): return kwargs
def signs_in(provider, account):
    if provider.id == "codex":
        (account.home / ".key").write_text("sk-proj-fake000000000wxyz1")
        return
    signs_in_as("console@example.org")(provider, account)
    (account.home / ".status.json").write_text(json.dumps({"planTier": None, "authMethod": "api_key"}))
starts = {
    "claude": lambda: (launch._claude_launch("main"), launch.claude_argv("main", None, "rocket-pr-1")),
    "codex": lambda: (launch._codex_launch(), launch.launch_driver(Started(), launch.Launch("1", "main", "codex", home, None))),
}
for provider, started in starts.items():
    before = accounts.current(provider)
    billed = accounts.add(provider, signs_in, api=True)
    accounts.use(billed)
    same([billed.id in str(how) for how in started()], [True, True], provider)
    accounts.use(before)
    accounts.remove(billed)
print("ok")'

probe "an account no session could run on is refused, and the one in use stays" '
work = accounts.listed("claude")[0]
(work.home / ".login").rename(work.home / ".away")
refused(lambda: accounts.use(work), "is signed out")
(work.home / ".away").rename(work.home / ".login")
(work.home / ".status.json").write_text(json.dumps({"planTier": None}))
refused(lambda: accounts.use(work), "no paid plan")
(work.home / ".status.json").unlink()
os.environ["FAKE"] = "garbled"
refused(lambda: accounts.use(work), "could not be checked")
same(accounts.in_use("claude").account.id, work.id, "in use")
print("ok")'

section "checks"

probe "checks are kept for every board, an old one is run again, and a failed one keeps the last limits" '
import fcntl, time
from pullman.accounts import checks
from pullman.providers.accounts import AccountsProvider
work = accounts.listed("claude")[0]
provider = AccountsProvider()
panel = provider.read()
same(panel["checking"] and not provider.refresh(), True, "a first look starts a check")
provider.checker._thread.join()
(store.root() / "checks.json").unlink()
same([a["state"] for p in panel["providers"] for a in p["accounts"]], ["unchecked"] * 2, "before any check")
checks.run_round(force=True)
first = checks.read()
same(sorted(first), sorted(a.id for a in accounts.listed()), "checked")
now = first[work.id]["checked_at"]
same(checks.due(now + 10), [], "fresh")
same([a.id for a in checks.due(now + 400)], [work.id, accounts.listed("codex")[0].id], "the accounts in use")
same(len(checks.due(now + 1000)), 2, "all of them")
os.environ["FAKE"] = "exit"
checks.run_round(force=True)
kept = checks.read()[work.id]
same((kept["usage"], "closed before" in kept["error"]), (first[work.id]["usage"], True), "a failed check")
del os.environ["FAKE"]
(work.home / ".login").rename(work.home / ".away")
checks.run_round(force=True)
gone = checks.read()[work.id]
same((gone["state"], gone["email"], gone["plan"]), ("signed_out", "work@example.org", "Max 20x"), "signed out")
(work.home / ".login").write_text("other@example.org")
os.environ["FAKE"] = "exit"
checks.run_round(force=True)
same((checks.read()[work.id]["email"], checks.read()[work.id]["usage"]), ("other@example.org", None), "somebody else")
del os.environ["FAKE"]
(work.home / ".away").rename(work.home / ".login")
held = os.open(store.root() / "checks.lock", os.O_RDWR)
fcntl.flock(held, fcntl.LOCK_EX)
checks.run_round(force=True)
same(checks.read()[work.id]["email"], "other@example.org", "another board is checking")
os.close(held)
checks.run_round(force=True)
row = AccountsProvider().read()["providers"][0]
same((row["id"], row["in_use"], [(a["id"], a["email"]) for a in row["accounts"]]),
    ("claude", work.id, [(work.id, "work@example.org")]), "panel")
same("identity" in row["accounts"][0], False, "the identity stays out")
(store.root() / "checks.json").write_text("{")
same(checks.read(), {}, "a torn cache")
print("ok")'

probe "a board leaves the checks to a running host and only reads them" '
import fcntl
from pullman import hosting, state
from pullman.accounts import checks
from pullman.providers.accounts import AccountsProvider
(store.root() / "checks.json").unlink()
lock = state.state_root() / state.HOST_DIR / hosting.HOST_LOCK
lock.parent.mkdir(parents=True, exist_ok=True)
held = os.open(lock, os.O_RDWR | os.O_CREAT, 0o600)
fcntl.flock(held, fcntl.LOCK_EX)
board = AccountsProvider()
panel = board.read()
same((board.checker.running(), panel["checking"], (store.root() / "checks.json").exists()), (False, False, False), "under a host")
same([a["state"] for p in panel["providers"] for a in p["accounts"]], ["unchecked"] * 2, "still read")
os.close(held)
same(board.read()["checking"], True, "on its own again")
board.checker._thread.join()
same(sorted(checks.read()) == sorted(a.id for a in accounts.listed()), True, "checked")
print("ok")'

probe "an account removed while it is checked stays removed" '
from pullman.accounts import checks
before = accounts.listed()
late = accounts.add("claude", signs_in_as("late@example.org"))
real = accounts.check_all
def removed_meanwhile(found):
    reports = real(found)
    accounts.remove(late)
    store.note(late, "late@example.org", "changed", "Pro")
    return reports
accounts.check_all = removed_meanwhile
checks.run_round(force=True)
same((accounts.listed(), late.id in checks.read()), (before, False), "listed")
print("ok")'

section "offering another account"

probe "another account is offered near a limit, cut off or signed out, and only one with room" '
from pullman.accounts.offer import offer
now = 1000.0
def row(name, state="ok", week=0, fable=None, resets=None, hours=None, fable_resets=None):
    limits = [{"id": "seven_day", "label": "Weekly", "used_percentage": week, "resets_at": resets, "model": None}]
    if hours is not None:
        limits.append({"id": "five_hour", "label": "5 hours", "used_percentage": 0, "resets_at": hours, "model": None})
    if fable is not None:
        limits.append({"id": "f", "label": "Weekly, Fable", "used_percentage": fable, "resets_at": fable_resets, "model": "Fable"})
    return {"id": name, "state": state, "usage": None if week is None else {"limits": limits}}
def says(rows, cut_off=False):
    found = offer(rows, "a", cut_off, now)
    return found and (found["why"], found["account"])
same(says([row("a", week=89), row("b")]), None, "below the mark")
same(says([row("a", week=90), row("b", week=50), row("c", week=20)]), ("it used 90% of its weekly limit", "c"), "the most room")
same(says([row("a", week=95, resets=999), row("b")]), None, "a limit that has reset")
same(says([row("a", week=95), row("b", week=71), row("c", "signed_out"), row("d", "no_plan"), row("e", week=None)]),
    ("it used 95% of its weekly limit", None), "nobody has room")
same(says([row("a", week=10, fable=95), row("b", week=10), row("c", week=30, fable=40), row("d", fable=80)]),
    ("it used 95% of its weekly Fable limit", "c"), "room for that model")
same(says([row("a", week=95, fable=100), row("b", week=10, fable=90)]), ("it used 95% of its weekly limit", "b"),
    "the limit on everything comes first")
same(says([row("a", week=40), row("b")], cut_off=True), ("a session ran into its usage limit", "b"), "cut off")
same(says([row("a", "signed_out", week=10), row("b")]), ("it is signed out", "b"), "signed out")
same(says([row("a", "unchecked", week=None), row("b")]), None, "not checked yet")
same(offer([row("b")], "a", False, now), None, "the account in use is not listed")
# Moving to an account that pays by API usage costs money, so the operator picks it unasked.
paying = {"id": "p", "state": "ok", "usage": {"limits": []}}
same(says([row("a", week=95), paying]), ("it used 95% of its weekly limit", None), "one that pays by usage")
same(offer([paying, row("b")], "p", False, now), None, "while one that pays by usage is in use")
# The room of the account whose weekly limit resets first is lost unused first, so it is used first.
def picks(*rows, model=None):
    found = offer([row("a", week=10 if model else 95, fable=95 if model else None), *rows], "a", False, now)
    return found["account"], found["resets_at"]
same(picks(row("b", week=10, resets=9000), row("c", week=13, resets=5000)), ("c", 5000), "the sooner reset")
same(picks(row("b", week=10, resets=9000), row("c", week=95, resets=2000)), ("b", 9000), "but never a full one")
same(picks(row("b", week=30, resets=5000), row("c", week=20, resets=5000)), ("c", 5000), "of two together, more room")
same(picks(row("b", week=60), row("c", week=5)), ("c", None), "with no reset known, more room")
same(picks(row("b", week=10), row("c", week=60, resets=9000)), ("c", 9000), "a known reset before none")
same(picks(row("b", week=10, resets=9000), row("c", week=10, resets=500, hours=1200)), ("b", 9000),
    "a weekly reset that has passed starts a fresh week, never the five-hour one")
same(picks(row("b", week=10, resets=9000, hours=1200), row("c", week=10, resets=5000, hours=4000)), ("c", 5000),
    "the weekly reset, not the five-hour one")
same(picks(row("b", week=10, fable=10, fable_resets=9000), row("c", week=10, fable=10, fable_resets=5000), model="Fable"),
    ("c", 5000), "the reset of the model that ran out")
print("ok")'

section "removing"

probe "removing an account signs it out and deletes its folder, but nothing its links point to" '
work = accounts.listed("claude")[0]
shared = home / ".claude/projects"
(work.home / "projects/talk.jsonl").write_text("{}")
os.environ["FAKE"] = "stuck"
refused(lambda: accounts.remove(work), "could not be signed out")
same((work.home.exists(), accounts.listed("claude")[0].id), (True, work.id), "kept while still signed in")
del os.environ["FAKE"]
# A session keeps the account it started on until it is moved. `ps` lists its environment.
listing = home / "bin/ps"
no_sessions = listing.read_text()
def running(*found):
    lines = [f"{command} HOME=/x CLAUDE_CONFIG_DIR={folder} TERM=xterm" for command, folder in found]
    listing.write_text("\n".join(["#!/bin/sh", "cat <<END", *lines, "END", ""]))
    listing.chmod(0o755)
running(("/opt/bin/claude --resume x", work.home))
refused(lambda: accounts.remove(work), "Claude still runs on work@example.org")
same((work.home / ".login").exists(), True, "signed in while a session runs")
listing.write_text("#!/bin/sh\nexit 1\n")
refused(lambda: accounts.remove(work), "could not be read")
# Neither a session on another account nor a build a session left behind keeps it.
running(("claude --resume x", f"{work.home}0"), ("java -jar build.jar", work.home))
(home / "heard").write_text("")
os.environ["CLAUDE_SECURESTORAGE_CONFIG_DIR"] = ""
accounts.remove(work)
del os.environ["CLAUDE_SECURESTORAGE_CONFIG_DIR"]
listing.write_text(no_sessions)
same((work.home.exists(), (shared / "talk.jsonl").exists()), (False, True), "folder")
same((home / ".claude/.login").exists(), True, "the own login")
if "claude auth logout " + work.id not in (home / "heard").read_text():
    raise SystemExit("it was not signed out")
same([a.id for a in accounts.listed("claude")], [], "listed")
# With none left no session starts, and the page still offers to add one.
from pullman import sessions, state
from pullman.actions import claude as launch
from pullman.actions.common import ActionError
from pullman.providers.accounts import AccountsProvider
sessions.adopt("rocket")
state.adopt(home / "state")
same(accounts.in_use("claude"), None, "in use")
try:
    launch._claude_launch("main")
    raise SystemExit("a session started with no account")
except ActionError as exc:
    same("no Claude account is added yet" in str(exc), True, str(exc))
row = AccountsProvider().read()["providers"][0]
same((row["id"], row["in_use"], row["accounts"]), ("claude", None, []), "panel")
print("ok")'

probe "an account whose folder is gone can be signed in again, and still be removed" '
def sign_in(provider, account):
    # Claude makes its own folder for conversations when none is linked by now.
    if provider.id == "claude":
        (account.home / "projects").mkdir(exist_ok=True)
    signs_in_as("gone@example.org")(provider, account)
for provider in ("codex", "claude"):
    gone = accounts.add(provider, sign_in)
    shutil.rmtree(gone.home)
    accounts.sign_in_again(gone, sign_in)
    same((accounts.check(gone).state, gone.home.stat().st_mode & 0o777), (accounts.OK, 0o700), "signed in again")
    same((gone.home / "projects").is_symlink(), provider == "claude", "shared conversations")
    shutil.rmtree(gone.home)
    accounts.remove(gone)
    same((gone.home.exists(), gone.id in [a.id for a in accounts.listed(provider)]), (False, False), "removed")
print("ok")'

probe "an unreadable list is reported and never overwritten" '
from pullman.providers import UnreadableState
path = store.root() / "accounts.json"
good = path.read_text()
homes = lambda: list((store.root() / "accounts/claude").iterdir())
for bad in ("{", json.dumps({"accounts": [{"name": "x"}]})):
    path.write_text(bad)
    for call in (accounts.listed, lambda: accounts.add("claude", signs_in_as("late@example.org"))):
        try:
            call()
            raise SystemExit("an unreadable list was read")
        except UnreadableState:
            pass
    same((path.read_text(), homes()), (bad, []), "overwritten, or a folder left behind")
path.write_text(good)
print("ok")'

section "signing in from the page"

# Codex's page is opened by Pullman, and this notes it. Claude opens its own.
printf '#!/bin/sh\necho "$@" >>"$HOME/opened"\n' >"$HOME/bin/browser"
chmod +x "$HOME/bin/browser"
export BROWSER="$HOME/bin/browser"

PAGE='
import time
from pullman.accounts import checks, sign_ins
from pullman.actions.accounts import account_action
from pullman.actions.common import ActionError
from pullman.providers.accounts import AccountsProvider
from pullman import state
state.adopt(home / "state")
os.environ["FAKE"] = "browser"
page = AccountsProvider()
changed = []
page.sign_ins.changed = lambda: changed.append(1)
def until(call, what):
    for _ in range(500):
        if found := call():
            return found
        time.sleep(0.02)
    raise SystemExit("never: " + what + ": " + repr(page.sign_ins.shown()))
def step(name):
    return until(lambda: (s := page.sign_ins.shown()) and s["step"] == name and s, name)
def asked(**payload):
    return account_action(page, payload).message
def turned_down(why, **payload):
    try:
        asked(**payload)
    except ActionError as exc:
        same(why in str(exc), True, str(exc))
        return
    raise SystemExit("not turned down: " + why)
def homes(provider):
    return sorted(p.name for p in (store.root() / "accounts" / provider).glob("*"))
'

SIGN_IN_AS=page@example.org probe "Claude's sign-in shows its page, takes the pasted code and adds the account with its limits" "$PAGE"'
had = homes("claude")
same(asked(op="add", provider="claude"), "finish signing in to Claude in your browser", "the answer")
at = until(lambda: (s := page.sign_ins.shown())["takes_code"] and s, "a page that takes a code")
same((at["step"], at["url"], at["account"]), ("waiting", "https://claude.example/code", None), "waiting")
turned_down("not a sign-in code", op="code", code="two\nlines")
asked(op="code", code=" right ")
done = step("done")
same(done["email"], "page@example.org", "who signed in")
row = until(lambda: checks.read().get(done["signed"]), "its first check")
same((row["state"], row["email"]), ("ok", "page@example.org"), "the check")
turned_down("no sign-in is waiting", op="code", code="right")
asked(op="cancel")
same(page.sign_ins.shown(), None, "closed")
same(done["signed"] in {a.id for a in accounts.listed()}, True, "listed")
same(len(homes("claude")), len(had) + 1, "its folder")
same(bool(changed), True, "the page is told")
asked(op="remove", provider="claude", account=done["signed"])
same(homes("claude"), had, "removed again")
print("ok")'

SIGN_IN_AS=own@example.org probe "a refused code, an account already added and a cancel leave no account, no folder and no old check" "$PAGE"'
own = accounts.add("claude", signs_in_as("own@example.org"))
had = homes("claude"), accounts.listed()
asked(op="add", provider="claude")
until(lambda: page.sign_ins.shown()["takes_code"], "a code")
asked(op="code", code="wrong")
same(step("failed")["error"], "That code was not accepted.", "why")
asked(op="add", provider="claude")
until(lambda: page.sign_ins.shown()["takes_code"], "a code")
asked(op="code", code="repeat-fake-code#fake-state")
same(step("failed")["error"], "[sign-in code] ([sign-in code]) was not accepted.", "a repeated code")
same("fake-" in repr(page.sign_ins.shown()), False, "a code in what the page reads")
asked(op="add", provider="claude")
until(lambda: page.sign_ins.shown()["takes_code"], "a code")
asked(op="code", code="right")
same(step("already_added")["error"], "own@example.org is already added", "why")
renewed = accounts.add("claude", signs_in_as("renewed@example.org"))
checks.run_one(renewed)
same(checks.read()[renewed.id]["state"], "ok", "before the renewal")
asked(op="sign_in", provider="claude", account=renewed.id)
until(lambda: page.sign_ins.shown()["takes_code"], "a code")
asked(op="code", code="right")
step("already_added")
until(lambda: checks.read()[renewed.id]["state"] == "signed_out", "a new check")
asked(op="remove", provider="claude", account=renewed.id)
asked(op="add", provider="claude")
until(lambda: len(homes("claude")) > len(had[0]), "a folder")
page.close()
same((homes("claude"), accounts.listed()), had, "left behind")
accounts.remove(own)
print("ok")'

SIGN_IN_AS=page@example.org probe "Codex opens ChatGPT's own page, and an ended sign-in is renewed in place" "$PAGE"'
opened = home / "opened"
def finish(error):
    # Renamed into place, since the stand-in would take a file not written yet for a success.
    (home / "finishing").write_text(error)
    (home / "finishing").rename(home / "finish")
asked(op="add", provider="codex")
at = until(lambda: (s := page.sign_ins.shown())["url"] and s, "the page")
same((at["url"], at["takes_code"]), ("https://chatgpt.example/sign-in", False), "the page")
same(until(lambda: opened.exists() and opened.read_text(), "opened"), "https://chatgpt.example/sign-in\n", "opened")
finish("")
added = step("done")["signed"]
asked(op="sign_in", provider="codex", account=added)
until(lambda: page.sign_ins.shown()["url"], "the page again")
finish("access denied")
same(step("failed")["error"], "access denied", "why")
(store.root() / "accounts/codex" / added / ".login").unlink()
until(lambda: not page.checker.running(), "no check")
checks.run_one(next(a for a in accounts.listed() if a.id == added))
same(checks.read()[added]["state"], "signed_out", "ended")
asked(op="sign_in", provider="codex", account=added)
until(lambda: page.sign_ins.shown()["url"], "the page again")
finish("")
same(step("done")["account"], added, "the same account")
until(lambda: checks.read()[added]["state"] != "signed_out", "a new check")
asked(op="remove", provider="codex", account=added)
turned_down("not in the list", op="remove", provider="codex", account=added)
turned_down("not in the list", op="remove", provider="codex", account="codex")
turned_down("not installed", op="add", provider="gemini")
print("ok")'
export BROWSER=true

SIGN_IN_AS=console@example.org probe "Claude signs in to the Claude Console for an account that pays by API usage" "$PAGE"'
had = homes("claude")
same(asked(op="add", provider="claude", api=True), "finish signing in to Claude in your browser", "the answer")
at = until(lambda: (s := page.sign_ins.shown())["takes_code"] and s, "a page that takes a code")
same((at["api"], at["takes_key"], at["url"]), (True, False, "https://claude.example/code"), "waiting")
asked(op="code", code="right")
added = step("done")["signed"]
row = until(lambda: checks.read().get(added), "its first check")
same((row["state"], row["email"], row["plan"], row["usage"]["limits"], row["error"]),
    ("ok", "console@example.org", "API billing", [], ""), "the check")
# Signing in to it again asks for the same kind.
asked(op="sign_in", provider="claude", account=added)
until(lambda: page.sign_ins.shown()["takes_code"], "a code")
same(page.sign_ins.shown()["api"], True, "the kind of an account signed in to again")
asked(op="cancel")
asked(op="remove", provider="claude", account=added)
same(homes("claude"), had, "removed again")
asked(op="add", provider="claude", api="yes")
same(page.sign_ins.shown()["api"], False, "only a true asks for it")
page.close()
print("ok")'

probe "Codex takes an API key, says so when it is no whole one, and keeps none that was refused" "$PAGE"'
had = homes("codex"), accounts.listed()
def waits():
    return until(lambda: (s := page.sign_ins.shown())["takes_key"] and s, "a key")
def left_by(key):
    return [str(p) for p in home.rglob("*") if p.is_file() and not p.is_symlink() and key.encode() in p.read_bytes()]
first, second, refused_one = "sk-proj-fake000000000first", "sk-proj-fake00000000second", "sk-refused-fake00000000000"
same(asked(op="add", provider="codex", api=True), "paste an API key to sign in to Codex", "the answer")
at = waits()
same((at["step"], at["api"], at["takes_code"], at["url"]), ("waiting", True, True, "https://platform.openai.com/api-keys"), "waiting")
for shown in ("sk-proj-...first", "sk-proj-***first", "sk-proj-…first"):
    turned_down("that key is shortened", op="code", code=shown)
for other in ("two words", "sk-ключ"):
    turned_down("that is not an API key", op="code", code=other)
same(page.sign_ins.shown()["step"], "waiting", "still waiting")
asked(op="code", code=f" {first} ")
done = step("done")
same((done["email"], done["takes_key"]), ("sk-proj-***first", False), "its name")
same((first in repr(page.sign_ins.shown()), first in repr(page.read())), (False, False), "the key in what the page reads")
key = store.root() / "accounts/codex" / done["signed"] / ".key"
same((key.read_text(), left_by(first)), (first, [str(key)]), "where Codex keeps it, and nowhere else")
row = until(lambda: checks.read().get(done["signed"]), "its first check")
same((row["state"], row["plan"], row["usage"]["limits"], row["error"]), ("ok", "API key", [], ""), "the check")
# The same key again is no second account, and a refused one leaves nothing.
for pasted, ended, why in ((first, "already_added", "sk-proj-***first is already added"),
        (refused_one, "failed", "Codex refused: [API key] is not allowed")):
    asked(op="add", provider="codex", api=True)
    waits()
    asked(op="code", code=pasted)
    same(step(ended)["error"], why, "why")
same((homes("codex"), left_by(refused_one)), (sorted([*had[0], done["signed"]]), []), "left behind")
# A new key takes the place of the old one, which a cancel keeps.
asked(op="sign_in", provider="codex", account=done["signed"])
waits()
asked(op="cancel")
asked(op="sign_in", provider="codex", account=done["signed"])
waits()
same(key.read_text(), first, "kept until another is pasted")
slow = key.with_name(".slow")
slow.touch()
asked(op="code", code=second)
# Nothing takes it back from here on.
at = page.sign_ins.shown()
same((at["step"], at["takes_code"], at["takes_key"], at["url"]), ("waiting", False, False, "https://platform.openai.com/api-keys"), "on its way in")
turned_down("the key is already being stored", op="cancel")
turned_down("the key is already being stored", op="add", provider="codex", api=True)
turned_down("the key is already being stored", op="sign_in", provider="codex", account=done["signed"])
turned_down("no sign-in is waiting", op="code", code=first)
slow.unlink()
same((step("done")["email"], key.read_text()), ("sk-proj-***econd", second), "replaced")
same([a.email for a in accounts.listed("codex") if a.id == done["signed"]], ["sk-proj-***econd"], "listed")
# The daemon that runs the sessions gets it too, or they would go on with the old one.
daemon = key.with_name(".daemon")
daemon.write_text(second)
for pasted, ended, held in ((refused_one, "failed", second), (first, "done", first)):
    asked(op="sign_in", provider="codex", account=done["signed"])
    waits()
    asked(op="code", code=pasted)
    same((step(ended)["error"], key.read_text(), daemon.read_text()),
        ("" if ended == "done" else "Codex refused: [API key] is not allowed", held, held), ended)
# A daemon that does not answer as one keeps its key, so none is stored past it.
key.with_name(".deaf").touch()
asked(op="sign_in", provider="codex", account=done["signed"])
waits()
asked(op="code", code=second)
same((step("failed")["error"], key.read_text(), daemon.read_text()),
    ("Codex\u0027s daemon could not be asked: the proxy answered \u0027HTTP/1.1 400 Bad Request\u0027", first, first), "a deaf daemon")
# A key another account has is refused before it takes the place of the one held here.
asked(op="add", provider="codex", api=True)
waits()
asked(op="code", code=second)
other = step("done")["signed"]
held = [key.parent.with_name(other) / name for name in (".key", ".daemon")]
held[1].write_text(second)
asked(op="sign_in", provider="codex", account=other)
waits()
asked(op="code", code=first)
same((step("already_added")["error"], [f.read_text() for f in held]), ("sk-proj-***first is already added", [second, second]), "a key of another account")
asked(op="remove", provider="codex", account=other)
asked(op="remove", provider="codex", account=done["signed"])
same(((homes("codex"), accounts.listed()), left_by(first), left_by(second)), (had, [], []), "removed again")
print("ok")'

probe "a provider that offers no accounts that pay by API usage refuses to add one" '
class Free(type(claude)):
    label, api_plan = "Free", ""
accounts.PROVIDERS["claude"] = Free()
before = sorted((store.root() / "accounts/claude").iterdir())
refused(lambda: accounts.add("claude", signs_in_as("own@example.org"), api=True), "Free has no accounts that pay by API usage")
same(sorted((store.root() / "accounts/claude").iterdir()), before, "left behind")
from pullman.providers.accounts import AccountsProvider
same([(p["id"], p["api_plan"]) for p in AccountsProvider().read()["providers"]], [("claude", ""), ("codex", "API key")], "panel")
print("ok")'

section "pullman accounts"

# Run from inside a project, as it usually is.
pullman() { (cd "$HOME/checkout" && PYTHONPATH="$BOARD" python3 -m pullman accounts "$@" 2>&1); }

out=$(CLAUDE_CODE_OAUTH_REFRESH_TOKEN=once SIGN_IN_AS=cli@example.org pullman add claude)
[ "$out" = "pullman: added cli@example.org" ] && pass "add runs the provider's own sign-in, never one by an exported token" || fail "add said: $out"
printf '%s' "$USAGE" >"$(find "$HOME/.local/share/pullman/accounts/claude" -mindepth 1 -maxdepth 1)/.usage.json"
out=$(pullman)
if contains "Weekly, Fable: 92% used" <<<"$out" && contains "2 unused limit reset" <<<"$out" &&
    contains "cli@example.org, Max 20x" <<<"$out"; then
    pass "the list shows every account with each of its limits"
else
    fail "the list said: $out"
fi
out=$(pullman --json)
if python3 -c '
import json, sys
rows = json.load(sys.stdin)["accounts"]
assert [r["state"] for r in rows] == ["ok"] * 2, rows
assert "identity" not in rows[0]["account"]
' <<<"$out"; then pass "--json lists the same accounts"; else fail "--json said: $out"; fi
out=$(pullman use cli@example.org)
[ "$out" = "pullman: Claude sessions now start on cli@example.org" ] && pass "use takes an email" || fail "use said: $out"
CLI_HOME=$(find "$HOME/.local/share/pullman/accounts/claude" -mindepth 1 -maxdepth 1)
out=$(PYTHONPATH="$BOARD" python3 -m pullman claude --run --resume x 2>&1)
[ "$out" = "ran --run --resume x $CLI_HOME" ] && pass "pullman claude runs Claude on the account in use, with its arguments" ||
    fail "pullman claude said: $out"
SIGN_IN_AS=spare@example.org pullman add claude >/dev/null
out=$(pullman remove cli@example.org) && fail "removed the account in use: $out" || pass "the account in use is not removed ($out)"
pullman use spare@example.org >/dev/null
CODEX_ACCOUNT=$(find "$HOME/.local/share/pullman/accounts/codex" -mindepth 1 -maxdepth 1)
out=$(PYTHONPATH="$BOARD" python3 -m pullman codex --run --resume x 2>&1)
[ "$out" = "ran --run --resume x $CODEX_ACCOUNT" ] && pass "pullman codex runs Codex on the account in use, with its own arguments" ||
    fail "pullman codex said: $out"
# Through the plugin's command, in a folder with a CLI of its own on a relative PATH entry.
VIA="$HOME/via-plugin"
mkdir -p "$VIA/bin" "$VIA/cli" "$VIA/state"
printf '%s\n' "$BOARD" "$(python3 -c 'import sys; print(sys.executable)')" >"$VIA/state/launch-code"
for cli in claude codex; do
    printf '#!/bin/sh\necho "ran the one in the current directory"\n' >"$VIA/bin/$cli"
    printf '#!/bin/sh\necho "$PATH $PYTHONPATH$PULLMAN_CALLER_PATH$PULLMAN_CALLER_PYTHONPATH"\n' >"$VIA/cli/$cli"
    chmod +x "$VIA/bin/$cli" "$VIA/cli/$cli"
    out=$(cd "$VIA" && PULLMAN_STATE_DIR="$VIA/state" PATH="bin:$VIA/cli:$PATH" PYTHONPATH=src "$ROOT/plugin/bin/pullman" "$cli" 2>&1)
    [ "$out" = "bin:$VIA/cli:$PATH src" ] &&
        pass "the plugin's pullman $cli finds $cli outside the current directory, and gives it the caller's PATH and PYTHONPATH" ||
        fail "the plugin's pullman $cli said: $out"
done
out=$(pullman add claude) && fail "a sign-in that did not finish passed" || pass "a sign-in that did not finish fails ($out)"
out=$(pullman remove nobody@example.org) && fail "an unknown account was removed" || pass "an unknown account is refused ($out)"
for own in claude codex; do
    out=$(pullman remove $own) && fail "removed the $own login: $out" || pass "the terminal's own $own login is no account ($out)"
done
SIGN_IN_AS=new@example.org pullman add claude >/dev/null
out=$(pullman remove new@example.org)
if contains "several accounts are called new@example.org" <<<"$out"; then
    pass "an email two accounts share is refused as ambiguous"
else
    fail "remove by a shared email said: $out"
fi
pullman remove "$(pullman --json | python3 -c 'import json, sys
print(next(r["account"]["id"] for r in json.load(sys.stdin)["accounts"]
    if r["account"]["provider"] == "claude" and r["account"]["email"] == "new@example.org"))')" >/dev/null
out=$(pullman remove cli@example.org)
[ "$out" = "pullman: removed cli@example.org" ] && pass "remove takes an email" || fail "remove said: $out"
pullman remove spare@example.org >/dev/null
out=$(PYTHONPATH="$BOARD" python3 -m pullman claude --run 2>&1) && fail "Claude ran with no account: $out" ||
    { contains "no Claude account is added yet" <<<"$out" && pass "pullman claude refuses to run with no account" ||
        fail "pullman claude said: $out"; }

KEY=sk-proj-fake00000000000pipe1
out=$(SIGN_IN_AS=console@example.org pullman add claude --api) || fail "add claude --api said: $out"
[ "$out" = "pullman: added console@example.org" ] && pass "add --api signs in to Claude's Console" || fail "add claude --api said: $out"
out=$(pullman add codex --api <<<"$KEY")
[ "$out" = "pullman: added sk-proj-***pipe1" ] && pass "add --api reads a piped key for Codex" || fail "add codex --api said: $out"
out=$(pullman)
if contains "console@example.org, API billing" <<<"$out" && contains -F "sk-proj-***pipe1, API key" <<<"$out" &&
    [ "$(grep -c "pays by API usage, so it has no limits" <<<"$out")" = 2 ] && ! contains "$KEY" <<<"$out"; then
    pass "the list says which accounts pay by API usage, and shows no key"
else
    fail "the list said: $out"
fi
out=$(pullman add codex --api <<<"sk-proj-***pipe1") && fail "a shortened key was taken" ||
    { contains "that key is shortened" <<<"$out" && pass "a shortened key is refused" || fail "a shortened key said: $out"; }
out=$(pullman add codex --api <<<"") && fail "an empty key was taken" ||
    { contains "that is not an API key" <<<"$out" && pass "an empty key is refused" || fail "an empty key said: $out"; }
out=$(pullman add codex --api <<<"sk-refused-fake000000000000") && fail "a refused key was taken" ||
    { [ "$out" = "pullman: Codex refused: [API key] is not allowed" ] && pass "a key Codex refuses is not repeated" || fail "a refused key said: $out"; }
# Typed on a terminal, where the prompt must not show it. The daemon that runs the sessions gets it.
DAEMON=$(dirname "$(grep -rl "$KEY" "$HOME/.local/share/pullman/accounts/codex")")/.daemon
printf '%s' "$KEY" >"$DAEMON"
out=$(cd "$HOME/checkout" && PYTHONPATH="$BOARD" python3 -c '
import os, pty, sys
pid, screen = pty.fork()
if pid == 0:
    os.execvp("python3", ["python3", "-m", "pullman", "accounts", "login", "sk-proj-***pipe1"])
said = b""
while True:
    try:
        said += (part := os.read(screen, 1024))
    except OSError:
        break
    if not part:
        break
    if said.endswith(b"API key for Codex: "):
        os.write(screen, b"sk-proj-fake0000000000typed\n")
print(said.decode())
sys.exit(os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1]))' 2>&1)
if contains -F "signed in to sk-proj-***typed" <<<"$out" && ! contains "sk-proj-fake" <<<"$out" &&
    [ "$(cat "$DAEMON")" = sk-proj-fake0000000000typed ]; then
    pass "login asks for a new key without showing it, and hands it to the running daemon"
else
    fail "login with a typed key said: $out"
fi
pullman remove "sk-proj-***typed" >/dev/null && pullman remove console@example.org >/dev/null || fail "the accounts that pay by usage stay"
grep -rq "sk-proj-fake" "$HOME" 2>/dev/null && fail "a key is left in: $(grep -rl "sk-proj-fake" "$HOME")" || pass "removing the account leaves no key"
if contains "claude auth login" <"$HOME/heard" && contains "claude auth logout" <"$HOME/heard" &&
    ! contains "$HOME/checkout" <"$HOME/heard"; then
    pass "no sign-in, sign-out or check runs inside the project"
else
    fail "claude ran in: $(cat "$HOME/heard")"
fi

finish
