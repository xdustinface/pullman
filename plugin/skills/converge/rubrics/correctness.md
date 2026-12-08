# Correctness and Security

Bugs, security implications, and behaviour regressions. The highest-value rubric. Findings here are usually `critical` or `warning`.

Read the changed files at their post-change state. Trace the actual control flow rather than pattern-matching the diff.

## Defects

- **Unhandled absence.** A `None`, `null`, empty collection, or missing key reaching code that assumes presence.
- **Arithmetic.** Off-by-one in an index or range, unchecked add/sub/mul that can overflow, integer truncation on a cast, division by a value that can be zero.
- **Wrong referent.** The wrong variable used, arguments swapped at a call site, a field assigned from its neighbour.
- **Missing await or missing propagation.** A future never awaited, a `Result` discarded, an error swallowed by `let _ =`.
- **Panics on a reachable path.** `unwrap`, `expect`, `panic!`, slicing, or indexing in library code where the input is not provably in range.
- **Concurrency.** A race between a check and its use, a lock held across an await point, a deadlock ordering, a channel that can fill and block a caller that must not block.
- **Serialization.** A round trip that does not restore the original, a field added to one side of an encode/decode pair, byte-order assumptions.
- **FFI.** Ownership transferred without a matching free, a panic crossing the boundary, a type whose layout is not guaranteed.

## Security

- Key material, credentials, or tokens reaching a log, an error message, a serialized form, or a wider scope than needed.
- Input from outside the trust boundary used without validation, including deserialization of untrusted bytes.
- Cryptographic misuse: a nonce reused, a comparison that leaks timing, a signature verified against the wrong message, a hash used where a MAC is required.
- Protocol or consensus invariants broken in a way peers would reject or, worse, silently accept.

## Behaviour regressions

The dangerous class, because callers do not notice:

- An error path that used to surface now returns a default.
- A default value changed, so existing callers get different behaviour with no signature change.
- Cancellation, timeout, or retry semantics lost in a refactor.
- An ordering guarantee removed that a caller depends on.
- A previously synchronous effect now deferred.

For each, ask: would an existing caller compile unchanged and behave differently? If yes, it is at least a `warning`.

## Determinism

- Hardcoded parameters that should come from config or chain params.
- Iteration over an unordered collection where output order matters.
- Time, randomness, or environment read on a path expected to be reproducible.

## Dash-related repos

When the repo name contains "dash" or its `CLAUDE.md` references Dash, cross-check against the reference implementation at `/Users/kevin/GIT/dash/src/` and the DIPs at `/Users/kevin/GIT/dips/`.

Relevant areas: DIP2 and DIP3 special transactions, LLMQ formation and signing, InstantSend and ChainLock, SPV correctness, network message framing, chain params, and Dash-specific types. A divergence from the reference implementation is a finding unless the diff explains why it diverges.

## Scope

Only what the diff adds or modifies. A pre-existing `unwrap` two lines below the change is not this PR's problem unless the change made it reachable.
