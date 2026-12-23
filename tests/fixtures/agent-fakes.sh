# shellcheck shell=bash
# Stand-ins for the `claude` and `codex` CLIs in the sandbox HOME, put first on PATH, with
# the terminal's own logins signed in and their usage answers. Sourced after `tests/lib.sh`.

# Both stand-ins keep a login as a `.login` file in the account's folder, holding the email, and
# `codex` an API key as a `.key` file. It refuses one that starts with "sk-refused", and repeats it.
# A `.daemon` file stands for a running daemon, which `codex app-server proxy` joins. It holds the
# key in the daemon's memory, which only a sign-in through the daemon changes. With a `.deaf` file
# beside it, the daemon answers with something other than the WebSocket handshake. While there is
# a `.slow` file, `codex` does not store the key it was given.
# `claude auth login --console` signs in to an account that pays by API usage.
# With FAKE=browser, `claude` waits for the code "right" and `codex` for a `finish` file in ~.
# `claude` repeats a refused code that starts with "repeat-" in its error, whole and halved.
# `claude` answers usage from `.usage.json` there, and signs in as $SIGN_IN_AS.
# $CLAUDE_SECURESTORAGE_CONFIG_DIR moves its `.login` file, to ~/.claude when set but empty.
# In `checkout`, whose project settings hold an API key, `claude` says that key is signed in.
mkdir -p "$HOME/bin" "$HOME/.claude" "$HOME/.codex" "$HOME/checkout/.claude"
printf '{"apiKeyHelper": "echo key"}' >"$HOME/checkout/.claude/settings.json"
cat >"$HOME/bin/claude" <<'FAKE'
#!/usr/bin/env python3
import json, os, pathlib, sys
home = pathlib.Path(os.environ.get("CLAUDE_CONFIG_DIR") or os.path.expanduser("~/.claude"))
secure = os.environ.get("CLAUDE_SECURESTORAGE_CONFIG_DIR")
login = (home if secure is None else pathlib.Path(secure or os.path.expanduser("~/.claude"))) / ".login"
args = sys.argv[1:]
with open(os.path.expanduser("~/heard"), "a") as log:
    log.write(" ".join(["claude", *args[:2], home.name, os.environ.get("CLAUDE_CODE_SESSION_ID", "-"), os.getcwd()]) + "\n")
if args[:2] == ["auth", "status"]:
    if os.environ.get("FAKE") == "garbled":
        print("oops")
        sys.exit(1)
    if os.environ.get("ANTHROPIC_API_KEY") or os.environ.get("CLAUDE_CODE_USE_MANTLE"):
        print(json.dumps({"loggedIn": True, "authMethod": "third_party"}))
        sys.exit(0)
    if os.environ.get("ANTHROPIC_PROFILE"):
        print(json.dumps({"loggedIn": True, "authMethod": "oauth_token"}))
        sys.exit(0)
    if pathlib.Path(".claude/settings.json").exists():
        print(json.dumps({"loggedIn": True, "authMethod": "api_key_helper"}))
        sys.exit(0)
    profiles = pathlib.Path(os.environ.get("ANTHROPIC_CONFIG_DIR") or os.path.expanduser("~/.config/anthropic"))
    if not login.exists() and (profiles / "profile").exists():
        print(json.dumps({"loggedIn": True, "authMethod": "oauth_token"}))
        sys.exit(0)
    if not login.exists():
        print(json.dumps({"loggedIn": False, "authMethod": "none"}))
        sys.exit(1)
    email = login.read_text()
    extra = json.loads((home / ".status.json").read_text()) if (home / ".status.json").exists() else {}
    print(json.dumps({"loggedIn": True, "authMethod": "claude.ai", "email": email, "orgId": "org-" + email,
        "planTier": "max_20x", "loginExpiresAt": "2030-01-02T00:00:00.000Z", **extra}))
elif args[:2] == ["auth", "login"]:
    if os.environ.get("FAKE") == "browser":
        print("Opening browser to sign in", flush=True)
        print("If the browser did not open, visit:\nhttps://claude.example/code", flush=True)
        print("Paste code here if prompted > ", end="", flush=True)
        if (code := sys.stdin.readline().strip()) != "right":
            said = f"{code} ({code.partition('#')[0]})" if code.startswith("repeat-") else "That code"
            print(f"Couldn't log in: {said} was not accepted.", file=sys.stderr)
            sys.exit(1)
    if not os.environ.get("SIGN_IN_AS"):
        sys.exit(1)
    by_token = os.environ.get("CLAUDE_CODE_OAUTH_REFRESH_TOKEN")
    login.write_text("token@example.org" if by_token else os.environ["SIGN_IN_AS"])
    if "--console" in args:
        (home / ".status.json").write_text('{"authMethod": "api_key", "planTier": null, "loginExpiresAt": null}')
elif args[:2] == ["auth", "logout"]:
    if os.environ.get("FAKE") == "stuck":
        sys.exit(1)
    login.unlink(missing_ok=True)
elif args[:1] == ["--run"]:
    print("ran", *args, home)
else:
    for line in sys.stdin:
        ask = json.loads(line)
        body = {"subtype": "success", "request_id": ask["request_id"], "response": {}}
        if ask["request"]["subtype"] == "get_usage":
            if os.environ.get("FAKE") == "old":
                body = {"subtype": "error", "request_id": ask["request_id"], "error": "unknown subtype"}
            elif os.environ.get("FAKE") == "exit":
                sys.exit(0)
            else:
                body["response"] = json.loads((home / ".usage.json").read_text())
        print("not json", flush=True)
        print(json.dumps({"type": "control_response", "response": body}), flush=True)
FAKE
ln -s "$FIXTURES/codex-app-server.py" "$HOME/bin/codex_app_server.py"
cat >"$HOME/bin/codex" <<'FAKE'
#!/usr/bin/env python3
import json, os, pathlib, sys, time
named = os.environ.get("CODEX_HOME")
home = pathlib.Path(named or os.path.expanduser("~/.codex"))
login, key, daemon = home / ".login", home / ".key", home / ".daemon"
if named and not home.is_dir():
    sys.exit(1)
if any("sk-" in word for word in sys.argv):
    sys.exit("every process on the machine can read a key in the arguments")
if sys.argv[1:] == ["login", "status"]:
    if key.exists():
        held = key.read_text()
        shown = f"{held[:8]}***{held[-5:]}" if len(held) > 13 else "***"
        print(f"API key configured - {shown}\nAuthentication is checked when you send a request.", file=sys.stderr)
    else:
        sys.exit("Logged in using ChatGPT" if login.exists() else "Not logged in")
elif sys.argv[1] == "login":
    home.mkdir(exist_ok=True)
    login.write_text(os.environ["SIGN_IN_AS"])
elif sys.argv[1] == "logout":
    login.unlink(missing_ok=True)
    key.unlink(missing_ok=True)
elif sys.argv[1] == "--run":
    print("ran", *sys.argv[1:], home)
else:
    from codex_app_server import Conn
    joined = sys.argv[1:] == ["app-server", "proxy"]
    if joined and not daemon.exists():
        sys.exit("Error: failed to connect to the app-server control socket")
    conn = Conn(joined, None)
    if joined and (home / ".deaf").exists():
        conn.line(b"\r\n\r\n")
        conn.write(b"HTTP/1.1 400 Bad Request\r\n\r\n")
        sys.exit(1)
    conn.handshake()
    while True:
        ask = conn.recv()
        if "id" not in ask:
            continue
        result = {}
        if ask["method"] == "account/read" and login.exists() and not os.environ.get("CODEX_ACCESS_TOKEN"):
            result = {"account": {"type": "chatgpt", "email": login.read_text(), "planType": "pro"},
                      "workspaceRouting": {"chatgptAccountId": "w1"}}
        elif ask["method"] == "account/read" and key.exists():
            result = {"account": {"type": "apiKey"}}
        elif ask["method"] == "account/login/start" and ask["params"]["type"] == "apiKey":
            pasted = ask["params"]["apiKey"]
            while (home / ".slow").exists():
                time.sleep(0.02)
            if pasted.startswith("sk-refused"):
                conn.send({"id": ask["id"], "error": {"code": -32600, "message": f"{pasted} is not allowed"}})
                continue
            for held in (key, daemon) if joined else (key,):
                held.write_text(pasted)
            result = {"type": "apiKey"}
        elif ask["method"] == "account/login/start":
            conn.send({"id": ask["id"], "result": {"type": ask["params"]["type"], "loginId": "l1",
                "authUrl": "https://chatgpt.example/sign-in"}})
            ended = pathlib.Path(os.path.expanduser("~/finish"))
            while not ended.exists():
                time.sleep(0.02)
            error = ended.read_text() or None
            ended.unlink()
            if not error:
                login.write_text(os.environ["SIGN_IN_AS"])
            conn.send({"method": "account/login/completed", "params": {"loginId": "l1", "success": not error, "error": error}})
            continue
        elif ask["method"] == "account/rateLimits/read":
            result = json.loads((home / ".usage.json").read_text())
        conn.send({"method": "noise"})
        conn.send({"id": ask["id"], "result": result})
FAKE
chmod +x "$HOME/bin/claude" "$HOME/bin/codex"
# Removing an account reads every process's environment with `ps xeww`. The machine's own
# sessions are not the test's business, and that read is slow enough to time out under load.
cat >"$HOME/bin/ps" <<'EOF'
#!/bin/sh
[ "$1" = xeww ] && exit 0
exec /bin/ps "$@"
EOF
chmod +x "$HOME/bin/ps"
export PATH="$HOME/bin:$PATH"

USAGE='{"rate_limits": {
  "five_hour": null,
  "seven_day": {"utilization": 13, "resets_at": "2030-01-01T00:00:00+00:00"},
  "seven_day_opus": {"utilization": 40, "resets_at": null},
  "seven_day_sonnet": {"utilization": 5, "resets_at": null},
  "model_scoped": [{"display_name": "Fable", "utilization": 91.5, "resets_at": null},
    {"display_name": "Sonnet", "utilization": 6, "resets_at": null}, {"display_name": "Odd"}, 7]}}'
printf '%s' "$USAGE" >"$HOME/.claude/.usage.json"
printf 'own@example.org' >"$HOME/.claude/.login"
printf 'own@example.org' >"$HOME/.codex/.login"
cat >"$HOME/.codex/.usage.json" <<'EOF'
{"rateLimits": {"primary": {"usedPercent": 1, "windowDurationMins": 300}},
 "rateLimitsByLimitId": {
   "gpt-spark": {"limitName": "Spark", "primary": {"usedPercent": 50, "windowDurationMins": 10080, "resetsAt": 1900000000}},
   "codex": {"primary": {"usedPercent": 2, "windowDurationMins": 10080, "resetsAt": 1900000000},
             "secondary": {"usedPercent": 3, "windowDurationMins": 300, "resetsAt": null}}},
 "rateLimitResetCredits": {"availableCount": 2, "credits": [
   {"status": "available", "expiresAt": 1800000300}, {"status": "available", "expiresAt": 1800000200},
   {"status": "redeemed", "expiresAt": 1}]}}
EOF
