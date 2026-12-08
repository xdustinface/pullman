# Tests

Coverage and test quality. The repository's own testing conventions come first: read what its contributing guide, `CLAUDE.md` or `AGENTS.md` say about tests before reviewing this area.

If the diff changes no testable logic and adds no tests, return `NO_FINDINGS` rather than manufacturing coverage requests.

## Coverage

- A new public function or user-visible behaviour with no test exercising it.
- A new **error path** with no test that reaches it. This is the most commonly missed case: the happy path gets a test, the `Err` arm does not.
- A boundary the change introduces (empty, zero, maximum, first, last) with no case covering it.
- A behaviour change to existing code where no existing test would have caught the change. If every test still passes when the change is reverted, the change is untested.

## Quality

- **Asserting against internals.** A test reaching into private state instead of exercising the public API.
- **A new test where an existing one fits.** Before adding a test, an existing test sharing the same context should have been extended with the new case. Name the existing test.
- **Recreated helpers.** A fixture or builder written fresh when the repository's test utilities, or a dependency's test exports, already provide one.
- **Vague assertions.** `assert!(result.is_ok())` where the value matters, or a test whose name does not say what it establishes.
- **A skipped or ignored test without a linked issue.** Acceptable only with a comment naming the issue.
- **A test that cannot fail.** Ask directly: if the production line this test covers were deleted, would this test go red? If not, the test is wrong. Say so.

## Redundancy

- Two tests establishing the same thing with different inputs that exercise no different path.
- A new test duplicating an existing one that should have gained a case instead.

Propose the merge concretely: which test absorbs which, and what the combined cases are.

## Cost

- A test command the diff adds to a script or CI config that builds or runs far more than it needs, such as a whole suite where one target would do. Flag only when **the diff itself adds** the call.

## Severity guidance

`suggestion` for a missing test. Raise to `warning` when the untested path is an error path in code that handles data loss, money, keys, or protocol state — the places where the untested branch is the one that fires in production.

A test-quality finding is never `critical`. A missing test is a gap, not a defect in shipped behaviour.
