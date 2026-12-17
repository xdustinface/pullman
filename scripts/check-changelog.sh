#!/usr/bin/env bash
# Fails when a branch other than a release branch edits CHANGELOG.md. Every pull
# request adding to the same list conflicts with the other open ones.
set -euo pipefail

case "$(git branch --show-current)" in
chore/release-*) exit 0 ;;
esac

changed=$(git diff --name-only origin/main...HEAD -- CHANGELOG.md)
[ -z "$changed" ] && exit 0

echo "CHANGELOG.md is written when a release is cut. Undo the edit and put the entry" >&2
echo "under a '## Changelog' heading in the pull request's description." >&2
exit 1
