# shellcheck shell=bash
# Stand-in for a project's gate helper, holding the two things the board reads
# from it: the exit code a gate run uses for "never got a device", and the tree
# hash a gate artifact is keyed by.

# shellcheck disable=SC2034  # read by the tests that source this file
GATE_BLOCKED_EXIT=70

# The sha256 of the HEAD sha, then the sorted porcelain status, then the bytes of
# every changed or untracked file. On a clean tree only the first line is left.
gate_tree_hash() {
    local root=$1 status path
    status="$(git -C "$root" --no-optional-locks status --porcelain --untracked-files=all | LC_ALL=C sort)"
    {
        git -C "$root" rev-parse HEAD 2>/dev/null || true
        [ -z "$status" ] || printf '%s\n' "$status"
        printf '%s\n' "$status" | cut -c4- | while IFS= read -r path; do
            [ -f "$root/$path" ] && cat "$root/$path"
        done
    } | python3 -c 'import hashlib, sys; print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest())'
}
