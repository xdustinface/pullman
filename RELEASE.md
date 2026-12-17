# Releasing Pullman

Pullman follows [Semantic Versioning](https://semver.org/spec/v2.0.0.html). The version lives in `pyproject.toml`, and the plugin's `plugin.json` carries the same number. A release is a `vX.Y.Z` tag on `main` whose number matches it.

## Cut a release

1. **Pick the number.** In the 0.x series a release that changes config keys or behaviour a user relies on bumps the minor version. A release of fixes only bumps the patch version.
2. **Collect the changelog entries** from the descriptions of the pull requests merged since the last release. For the first release, leave out `--search`.
   ```sh
   gh pr list --state merged --base main --limit 1000 --json number,body \
     --search "merged:>$(git log -1 --format=%cI vLAST)" \
     --jq '.[] | .number as $n | .body | gsub("\r"; "") | split("\n## Changelog\n")[1] // empty | split("\n## ")[0] | gsub("(?s)<!--.*?-->"; "") | select(test("\\S")) | "#\($n)\n\(.)"'
   ```
3. **Open a release pull request** from a branch named `chore/release-X.Y.Z`, the only kind of branch the pre-push hook lets edit `CHANGELOG.md`, with:
   - `version = "X.Y.Z"` in `pyproject.toml` and `"version": "X.Y.Z"` in `plugin/.claude-plugin/plugin.json`,
   - the collected entries, and any already under `## [Unreleased]`, in `CHANGELOG.md` under a new `## [X.Y.Z] - YYYY-MM-DD` heading, with an empty `## [Unreleased]` left above it.

   Title it `chore: release X.Y.Z`. Once CI is green, run the command from step 2 again, add the entry of any pull request merged since, and then merge. The next release only collects what is merged after this one's tag.
4. **Tag the merge commit** of the release pull request, not whatever `main` points at by then, and push the tag:
   ```sh
   git switch main && git pull --ff-only
   git tag -a vX.Y.Z -m "Pullman X.Y.Z" MERGE_COMMIT
   git push origin vX.Y.Z
   ```
5. **Check the release.** The tag starts the `Release` workflow, which:
   - fails when the tag does not match the version in `pyproject.toml`,
   - builds the sdist and the wheel with `python -m build`,
   - installs the wheel and runs `pullman --help` from outside the checkout, so missing package data fails the release,
   - creates the GitHub release for the tag with both files attached and the version's `CHANGELOG.md` section as its notes.

If the workflow fails, fix the cause on `main` with a pull request from another `chore/release-X.Y.Z-*` branch. Right before merging it, run the command from step 2 again and add the entry of any pull request merged since the release pull request to the `## [X.Y.Z]` section. Then delete the tag locally and on GitHub, and tag the new merge commit. Never move a tag that has a published release.

## PyPI

Pullman is published to PyPI as `pullman-board`, because the name `pullman` is taken there. The command it installs is still `pullman`.

The `Release` workflow holds a `pypi` job that stays switched off until the project is published. It runs only when the repository variable `PUBLISH_PYPI` is `true`. It uses [trusted publishing](https://docs.pypi.org/trusted-publishers/), so no API token is stored anywhere. To switch it on:

1. On PyPI, add a trusted publisher for `pullman-board`: this repository, workflow `release.yml`, environment `pypi`. For the first release add it as a pending publisher, which creates the project on first upload.
2. In the repository settings, create the `pypi` environment and limit it to tags matching `v*`. Add required reviewers if a person should approve each upload.
3. In the repository settings, under **Secrets and variables**, **Actions**, **Variables**, set `PUBLISH_PYPI` to `true`.

From then on each release tag uploads the same files to PyPI that it attaches to the GitHub release. PyPI never accepts the same version twice, so a broken upload needs a new patch release.
