#!/usr/bin/env bash
# Stand-in for a project's gate-tier script: one `<label>\t<fast|full>\t<reason>`
# line per tiered label, from the branch's diff against origin/dev. A change
# under apps/ios/ requires the full ios tier, anything else the fast one.
set -euo pipefail

dir=.
[ "${1:-}" = --dir ] && dir=$2
base=$(git -C "$dir" merge-base HEAD origin/dev) || {
    echo "gate-tier: origin/dev cannot be read" >&2
    exit 2
}
trigger=$(git -C "$dir" diff --name-only "$base" HEAD -- apps/ios | head -n 1)
if [ -n "$trigger" ]; then
    printf 'ios\tfull\ttrigger %s\n' "$trigger"
else
    printf 'ios\tfast\tno trigger\n'
fi
printf 'android\tfast\tno trigger\n'
