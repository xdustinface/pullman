#!/bin/sh
# Runs a command on the added Codex account whose id is $1.
#
# A login in the environment would win over the account's own, so each one is dropped. The names
# are those of `CodexAccounts.login_env`, and the folder is `Account.home`.
unset CODEX_ACCESS_TOKEN OPENAI_FEDERATION_RULE_ID OPENAI_IDENTITY_TOKEN_FILE \
    OPENAI_IDENTITY_TOKEN_SOURCE OPENAI_SPIFFE_AUDIENCE OPENAI_SPIFFE_ID \
    OPENAI_WORKLOAD_IDENTITY_CONTEXT
export CODEX_HOME="$HOME/.local/share/pullman/accounts/codex/$1"
shift
exec "$@"
