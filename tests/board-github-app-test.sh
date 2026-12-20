#!/usr/bin/env bash
# No real credential store, GitHub account, or network.
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
export PYTHONPATH="$BOARD"
section "GitHub App device login and credential boundary"
if python3 - <<'PY'; then
import json, os, subprocess, time
from pathlib import Path
from unittest.mock import patch, Mock
from pullman import github_app as app, welcome, github_login, commands
from pullman.providers import run, run_bytes

os.environ.update(PULLMAN_GITHUB_APP="pullman-test:Iv1.example", GH_TOKEN="other", GITHUB_TOKEN="other")
store = {}
def vault(client, value=None):
    if value is not None:
        store[client] = value
    return store[client]

def issued(value):
    return dict(access_token=value, refresh_token="private-refresh", expires_in=28800)

device = dict(user_code="AB12-CD34", device_code="private-device", expires_in=900, interval=5)
# Check both OS adapters without ever touching a real keychain.
for platform in ("darwin", "linux"):
    sample = json.dumps(issued("example-only"))
    with patch.object(app.sys, "platform", platform), patch.object(subprocess, "run") as call:
        call.return_value = subprocess.CompletedProcess([], 0, sample, "")
        assert app._vault("Iv1.example", sample) == sample
        write, read = call.call_args_list
        assert all("example-only" not in str(c.args) for c in (write, read))
        assert all(sample.encode().hex() not in str(c.args) for c in (write, read))
        assert (sample.encode().hex() if platform == "darwin" else sample) in write.kwargs["input"]
        assert read.kwargs["input"] is None
app._vault = vault
assert not app.active()
assert app.environment() is None
view = welcome.Welcome(Path.home())
with patch.object(welcome.shutil, "which", return_value="/fake/gh"), patch.object(welcome, "run") as call, patch.object(github_login, "check") as check:
    view.read_github()
    assert not check.called and not call.called
    assert view.snapshot()["github"]["app"] == "pullman-test"
    assert view.snapshot()["github"]["state"] == "choose"

def login_with(*responses):
    login = app.Login(app.registration())
    login.cancelled.wait = Mock(return_value=False)
    with patch.object(app, "_post", side_effect=[device, *responses]) as post:
        good = login.run()
        assert post.call_args_list[0].args == ("device/code", {"client_id": "Iv1.example"})
    return login, good

for error in ("access_denied", "expired_token", "bad_verification_code"):
    login, good = login_with({"error": error, "error_description": "private-device"})
    assert not good and login.error and "private" not in login.error and not store
login = app.Login(app.registration())
with patch.object(app, "_post", return_value=device) as post:
    login.cancel()
    assert not login.run() and not store
login, good = login_with({"error": "authorization_pending"}, {"error": "slow_down"}, issued("user-1"))
assert good, login.error
assert [c.args[0] for c in login.cancelled.wait.call_args_list] == [5,5,10]
assert login.code == device["user_code"] and login.url == "https://github.com/login/device"
assert app.active()
del os.environ["PULLMAN_GITHUB_APP"]
assert app.registration().slug == "pullman-test"
view._login = login
shown = json.dumps(view.snapshot())
assert "AB12-CD34" in shown and "private-device" not in shown and "user-1" not in shown
view._login = None
assert not any("private-refresh" in f.read_text() for f in app.folder().iterdir() if f.is_file())

def command(argv, **opts):
    env = opts.get("env")
    if argv[0] == "gh" or "clone" in argv:
        if "clone" in argv:
            assert argv[-2] == "https://github.com/org/only.git"
            assert "credential.helper=" in argv
            Path(argv[-1]).mkdir()
        assert "user-1" not in str(argv)
        assert env["GH_CONFIG_DIR"] == str(app.folder() / "gh")
        assert env["GH_TOKEN"] == "user-1" and "GITHUB_TOKEN" not in env
        assert env["GH_HOST"] == "github.com"
    else:
        assert not env or env.get("GH_TOKEN") != "user-1"
    out = "ok" if opts.get("text") else b"ok"
    return subprocess.CompletedProcess(argv, 0, out, "")
with patch.object(subprocess, "run", side_effect=command):
    assert run(["gh", "api", "user"]) == "ok"
    assert run_bytes(["gh", "api", "data"]) == b"ok"
    assert commands._output(["gh", "repo", "view"], Path.home()) == "ok"
    assert run(["other"]) == "ok"
    welcome._clone("org/only", Path.home() / "only")
    assert (Path.home() / "only").is_dir()
assert os.environ["GH_TOKEN"] == "other"

# Simultaneous boards must never exchange the same single-use refresh token twice.
with patch.object(app.time, "time", return_value=time.time()+28801), patch.object(app, "_post", return_value=issued("user-2")) as post:
    from concurrent.futures import ThreadPoolExecutor
    with ThreadPoolExecutor(4) as pool:
        assert list(pool.map(lambda _: app.environment()["GH_TOKEN"], range(4))) == ["user-2"] * 4
    assert post.call_count == 1
    assert post.call_args.args[1]["refresh_token"] == "private-refresh"

listed = dict(repo="org/only", private=True, archived=False, trunk="dev", pushed_at=None)
def api(argv):
    if "user/installations?" in argv[2]:
        return json.dumps([{"id":123, "app_slug":"pullman-test"}])
    assert argv[2].startswith("user/installations/123/repositories?")
    return json.dumps([listed])
with patch.object(welcome, "run", side_effect=api):
    view._read_repos()
    assert [r["repo"] for r in view.snapshot()["repos"]["list"]] == ["org/only"]
    assert view._rows([], [Mock(repos=("org/other",), path=Path.home(), sessions=2)]) == []
    try:
        view.set_up({"repos":[dict(repo="org/other", path="~/other")]})
    except welcome.ActionError:
        pass
    else:
        raise AssertionError("accepted an unlisted checkout")
with patch.object(app, "_vault", side_effect=RuntimeError("locked")), patch.object(subprocess, "run") as call:
    try:
        run(["gh", "api", "user"])
    except RuntimeError:
        pass
    else:
        raise AssertionError("fell back to global gh login")
    assert not call.called

# No implicit return to CLI mode when a board needs to reconnect.
with patch.object(app.time, "time", return_value=time.time()+60000), patch.object(app, "_post", return_value={"error": "bad_refresh_token"}):
    view.read_github()
    assert view.snapshot()["github"]["selected"]
    assert view.snapshot()["github"]["state"] == "error"
    for op in ("cli", "login"):
        try:
            view.github({"op": op})
        except welcome.ActionError:
            pass
        else:
            raise AssertionError("switched to CLI after a failed refresh")

# Connect from the welcome operation all the way to an installation list.
with patch.object(welcome, "_background", side_effect=lambda f: f()), patch.object(github_login, "check", return_value={"state": "ok", "login": "sam"}), patch.object(welcome, "run", side_effect=api), patch.object(app, "_post", side_effect=[device, issued("user-3")]), patch.object(app.threading.Event, "wait", return_value=False):
    view.github({"op":"app"})
    assert view.snapshot()["github"] == {"state":"ok", "login":"sam", "app":"pullman-test", "selected":True}
    assert view.snapshot()["repos"]["list"][0]["repo"] == "org/only"
PY
    pass "device login, refresh, scoped calls, installation list and fail-closed behavior"
else
    fail "GitHub App"
fi
finish
