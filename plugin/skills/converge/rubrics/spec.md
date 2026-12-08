# Spec Adherence and Version Sweep

Whether the implementation matches the contract it claims to implement, and whether anything it moves carries a compatibility consequence.

## Spec adherence

- Follow the specs, DIPs, protocol docs, or design issues that the change or the surrounding code references. Read the referenced document rather than inferring the contract from the code.
- Where the repo records locked decisions (a `CLAUDE.md` decision log, a linked planning issue), check the change against them. A change that quietly relitigates a locked decision is a finding regardless of how good the new approach is.
- For Dash-related repos, cross-check against `/Users/kevin/GIT/dash/src/` and `/Users/kevin/GIT/dips/`.

Cite the clause. "Diverges from DIP3 section 4.2" is a finding. "Might not match the spec" is not.

## Cross-platform parity

**Applies to any repo that ships the same product on more than one platform** (on Patchly, `apps/ios/` and `apps/android/` over the shared Rust crates). Check it on every diff that fixes a defect, and say in one line when it does not apply.

A fix landed on one platform is a finding when the **defect** is shared, even if the **implementation** is not. Three questions:

1. **Could this have been fixed in shared code instead?** On Patchly that is `crates/patchly-core`, `patchly-store`, `patchly-ffi`, which reach both apps at once. A native patch that re-implements a rule the shared layer should own is a `warning`, and duplicating it a second time on the other platform later is what makes it one.
2. **Does the other platform have the same defect?** Ordering, filtering, state transitions, entitlement gating, empty and error states, navigation and sheet semantics, and user-facing copy are ported between platforms, so assume the twin exists until the tree shows otherwise. Read the other platform's file and name it. You are not given the pull request body, so it can never be your evidence.
3. **If the change is deliberately one-platform, is the other half tracked?** Fixing both in the same PR is the default, so a split needs a size justification: the second platform's half is genuinely large, not merely a second language.

   **You cannot see the issue tracker, so never say whether a twin issue exists.** The rule is "fixed on both, or the twin is filed in the same breath", and you can establish the first half from the tree and never the second. So an unfolded split is at most a `suggestion`, never a `warning`: a severity assigned on a fact you cannot check is a blocker manufactured out of a guess, and under the default `blockersOnly` a `warning` goes straight to an automated fixer.

   **The recommendation is "confirm a twin issue exists for `<platform>`, and file one if it does not". Never a port.** Whether a branch grows a second platform is a scope decision owned by whoever owns the branch, not a fix. Name the defect and the platform; do not write the implementation. A fully-specified port reads to a fixer as an ordinary specified change and gets applied, which is how a one-platform pull request silently becomes a two-platform one.

"iOS leads and is the UI source of truth" is a **new-design** rule. Do not accept it as the justification for a single-platform bug fix.

## Version sweep

**Run this sweep on every review and report the result even when it is empty**, so a reader knows it was checked rather than skipped. Each of these carries a consequence for existing installs that a reader must not miss.

| Axis | What to check |
|---|---|
| Schema migration | A new migration file, a `user_version` bump, an edit to an already-applied migration (always a finding) |
| Backup or chunk format | A format version bump, a changed record layout, a field appended mid-record rather than trailing |
| ABI | A version constant moved, a changed foreign-function signature |
| App version | A version name or build number bump |
| Dependency, toolchain, SDK pin | A pin moved, and whether every site in its lockstep set moved with it |
| API or wire format | A version prefix in a URL or payload |
| Persisted field or file format | A new or changed field that reaches disk, a cloud container, or an exported file |

For each hit, state the exact old to new value **and what it means for existing users**: "old backups still restore", "requires a matching rebuild", "forces a re-download", "an older build reading this will skip the record". A bare "bumped to 3" is not the finding, the consequence is.

## Compatibility direction

Two questions that catch most version defects:

1. **Can an older build read what this writes?** If not, was the version bumped so it fails honestly rather than misreading?
2. **Can this build read what an older one wrote?** If a reader for the old layout is required and absent, that is `critical`.

An unnecessary version bump is wasteful but safe. A missing one ships silent data loss. When genuinely unsure whether a change crosses the boundary, the finding is "bump it".

## Severity guidance

`critical` for a missing reader on an old format, an edited applied migration, or a broken lockstep set. `warning` for an undocumented consequence. `suggestion` for a bump whose rationale is unclear but whose direction is safe.
