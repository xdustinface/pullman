#!/bin/sh
# Runs a terminal session's command on the added Claude account whose id is $1.
#
# The variables are `SESSION_ENV_UNSET` and `CLAUDE_ENV_SET` in `actions/claude.py`, which says why
# each one is needed. They sit here because a terminal keeps only 1024 bytes of a typed launch line.
unset CLAUDE_CODE_CHILD_SESSION CLAUDE_CODE_SESSION_ID CLAUDE_CODE_DISABLE_ALTERNATE_SCREEN
export CLAUDE_CODE_FORCE_SESSION_PERSISTENCE=1 CLAUDE_CODE_NO_FLICKER=1 \
    CLAUDE_CODE_ALT_SCREEN_FULL_REPAINT=1 CLAUDE_CODE_DISABLE_ACCOUNT_DIALOG=1
exec sh "${0%/*}/claude-account.sh" "$@"
