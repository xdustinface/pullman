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

## Desktop releases

The [desktop workflow](.github/workflows/desktop.yml) builds Apple silicon DMGs and Linux x86-64 AppImages. Both ship the board and a pinned [standalone Python](https://github.com/astral-sh/python-build-standalone). When changing Python, update the archive version and build date, the release date in the download URL and both SHA-256 digests in `scripts/desktop-build.sh`. The stage script takes the application version from `pyproject.toml`. Local builds keep using the clone without an updater.

### One-time setup

1. Protect `main` and release tags. Create a GitHub Actions environment named `desktop` restricted to the branch `main` and tags `v*`. Only allow trusted maintainers to publish those refs. Required environment reviews will also pause nightlies.
2. With Tauri CLI 2.13.0, run `cargo tauri signer generate -w ~/.tauri/pullman.key` outside the checkout. Back up the key and password securely. Store the **contents** of the key and its password as environment secrets `TAURI_SIGNING_PRIVATE_KEY` and `TAURI_SIGNING_PRIVATE_KEY_PASSWORD`. Put the contents of the .pub file on one line in the **repository variable** `TAURI_SIGNING_PUBLIC_KEY` so the publish job can verify both signatures. Losing the key requires a manual reinstall for existing users. See the [Tauri updater guide](https://v2.tauri.app/plugin/updater/).
3. Export a Developer ID Application certificate with its private key as a password-protected .p12. Set environment secrets `DEVELOPER_ID_P12` (base64), `P12_PASSWORD`, `APPLE_ID` and `APPLE_PASSWORD` (app-specific password for notarization). Set repository variables `APPLE_SIGNING_IDENTITY` (full Developer ID Application name) and `APPLE_TEAM_ID`. See [macOS signing](https://v2.tauri.app/distribute/sign/macos/).
4. Enable Actions on hosted runners and allow the publish jobs to write releases. The rolling prerelease needs editable release assets. Set the repository variable `PUBLISH_DESKTOP=true` and dispatch **Nightly** on `main`. This publishes a real prerelease. Until enabled, nightlies skip and stable tags keep their existing Python-only release flow.

### Channels and verification

- **Nightly** runs at 03:23 UTC daily and on manual dispatch. Versions are `X.Y.Z-nightly.RUN.ATTEMPT`. The mutable `nightly` prerelease carries the current commit in its notes. Its initial tag stays fixed. Use the notes for source provenance. The workflow replaces the assets before the feed. Rerun **all jobs** together so signatures carry the same attempt number.
- **Stable** uses the tag procedure above. With desktop publishing enabled the tag must pass the wheel checks, both desktop builds and signature verification before publication. PyPI still receives only the Python artifacts. Keep desktop publishing enabled for future stable releases to keep the latest download links working.
- Each build runs setup help from the packaged runtime. The Mac job signs the nested binaries and verifies the app signature and stapled notarization ticket. The publish job checks both updater signatures with Minisign and checks their signed versions before writing `latest.json` and `SHA256SUMS`. The Mac update is an app tarball. Users download the DMG.
- Install each download on a fresh machine. Check setup, reopen the app and open a board. Publish a second nightly. Check **Later**, reopen, accept **Update and restart**, then confirm the new version and that stable stayed on stable. Check the GitHub release page, homepage buttons and checksums before announcing availability.
- If a build fails, leave the previous release in place. If a rolling upload was interrupted, rerun all jobs from the same commit. If the feed asset itself is missing, restore its last good copy before rerunning. For a broken published version, revert the change on main and ship a higher version. Installed apps reject downgrades.
