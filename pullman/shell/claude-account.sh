#!/bin/sh
# Runs a command on the added Claude account whose id is $1.
#
# A login in the environment would win over the account's own, so each one is dropped. The names
# are those of `ClaudeAccounts.login_env`, and the folder is `Account.home`. They sit here because
# a terminal keeps only 1024 bytes of a typed launch line.
unset ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN ANTHROPIC_FEDERATION_RULE_ID \
    ANTHROPIC_IDENTITY_TOKEN ANTHROPIC_IDENTITY_TOKEN_FILE ANTHROPIC_PROFILE \
    CLAUDE_CODE_API_KEY_FILE_DESCRIPTOR CLAUDE_CODE_OAUTH_REFRESH_TOKEN CLAUDE_CODE_OAUTH_TOKEN \
    CLAUDE_CODE_OAUTH_TOKEN_FILE_DESCRIPTOR CLAUDE_CODE_USE_ANTHROPIC_AWS \
    CLAUDE_CODE_USE_ANTHROPIC_GOOGLE_CLOUD CLAUDE_CODE_USE_BEDROCK CLAUDE_CODE_USE_FOUNDRY \
    CLAUDE_CODE_USE_MANTLE CLAUDE_CODE_USE_VERTEX CLAUDE_SECURESTORAGE_CONFIG_DIR
export CLAUDE_CONFIG_DIR="$HOME/.local/share/pullman/accounts/claude/$1"
export ANTHROPIC_CONFIG_DIR="$CLAUDE_CONFIG_DIR/anthropic"
shift
exec "$@"
