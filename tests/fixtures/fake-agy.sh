#!/usr/bin/env bash
# A subscription login shared between invocations, outside the board's account folders.
set -eu
[ -z "${GEMINI_API_KEY:-}${GOOGLE_API_KEY:-}${AGY_ADC_AUTH:-}" ] || exit 3
case "$*" in
    "login --status")
        [ -z "${AGY_STATUS:-}" ] || exit "$AGY_STATUS"
        [ -f "$HOME/agy-login" ] || { echo "Error: not signed in" >&2; exit 1; }
        echo "Signed in as $(cat "$HOME/agy-login") (Google OAuth)."
        ;;
    "login --no-browser")
        echo "  https://accounts.google.com/o/oauth2/auth?client_id=test" >&2
        read -r code
        [ "$code" = "example-code" ] || { echo "$code" >&2; exit 1; }
        echo "demo@example.com" >"$HOME/agy-login"
        ;;
    "usage --json")
        echo '{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"buckets":[{"id":"gemini-5h","remaining_fraction":0.75,"reset_time":"2026-12-20T00:00:00Z"},{"id":"3p-5h","remaining_fraction":0}]}]}}}'
        ;;
    acp)
        [ -n "$PULLMAN_SESSION" ]
        printf '%s\n' "$PATH" "$PULLMAN_STATE_DIR" >"$HOME/agy-env"
        exec python3 "$FIXTURES/antigravity.py" "${AGY_CASE:-allow}"
        ;;
    *) echo "$*" >>"$HOME/unexpected-agy"; exit 2 ;;
esac
