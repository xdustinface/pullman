## Summary

<!-- What this changes and why. Link the issue it closes, e.g. "Closes #12". -->

## What to test

<!-- How a reviewer can see it work: the config, the steps and what to look for. -->

## Changelog

<!-- For a change a user would notice: one `- ` line saying what changed for them. It is copied into CHANGELOG.md at the next release. Otherwise delete this section. -->

## Checklist

- [ ] The title uses a Conventional Commits type (`build`, `chore`, `ci`, `docs`, `feat`, `fix`, `refactor`, `test`).
- [ ] `pre-commit run --all-files --hook-stage pre-push` passes.
- [ ] Tests cover the change, or the summary says why none are needed.
- [ ] The Changelog section above has a line for a change a user would notice, and `CHANGELOG.md` is untouched.
- [ ] No inline script or `on…=` attribute in the page, and no new runtime dependency.
