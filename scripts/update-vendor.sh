#!/usr/bin/env bash
# Refreshes pullman/web/vendor/ from the npm packages its README's table lists.
#
#   scripts/update-vendor.sh --check            compare each file with its listed release, write nothing
#   scripts/update-vendor.sh                    copy each file again from its listed release
#   scripts/update-vendor.sh <package>@<version> ...
#                                               move those packages to a new version, then copy
#
# Every tarball is checked against the registry's sha512 integrity, and a file
# from a release the table already lists must match the table's sha256.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
vendor="$root/pullman/web/vendor"
readme="$vendor/README.md"
registry="https://registry.npmjs.org"

check=0
bumps=""
for arg in "$@"; do
    case "$arg" in
    --check) check=1 ;;
    -h | --help)
        sed -n '2,10s/^# \{0,1\}//p' "$0"
        exit 0
        ;;
    ?*@?*) bumps+="${arg%@*} ${arg##*@}"$'\n' ;;
    *)
        echo "unknown argument: $arg" >&2
        exit 2
        ;;
    esac
done
if [ "$check" = 1 ] && [ -n "$bumps" ]; then
    echo "--check takes no <package>@<version>" >&2
    exit 2
fi

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

sha256() { shasum -a 256 "$1" | cut -d' ' -f1; }
strip() { sed -e 's/^ *`\{0,1\}//' -e 's/`\{0,1\} *$//'; }

# Prints the directory holding <package>@<version> unpacked, fetching and verifying it once.
unpacked() {
    local pkg="$1" version="$2" dir meta tarball integrity got
    dir="$tmp/$(printf '%s' "$pkg@$version" | tr '/@' '__')"
    if [ ! -d "$dir" ]; then
        meta="$(curl -fsL "$registry/$pkg/$version")" || {
            echo "$pkg@$version is not on the registry" >&2
            return 1
        }
        read -r tarball integrity < <(printf '%s' "$meta" | python3 -c \
            'import json, sys; d = json.load(sys.stdin)["dist"]; print(d["tarball"], d["integrity"])')
        curl -fsSL "$tarball" -o "$dir.tgz"
        got="sha512-$(openssl dgst -sha512 -binary "$dir.tgz" | openssl base64 -A)"
        if [ "$got" != "$integrity" ]; then
            echo "$pkg@$version: the tarball does not match the registry's integrity" >&2
            return 1
        fi
        mkdir -p "$dir"
        tar -xzf "$dir.tgz" -C "$dir"
    fi
    printf '%s\n' "$dir/package"
}

rows="$tmp/rows"
grep -E '^\| `[^`]+` \|' "$readme" >"$rows" || {
    echo "no file rows in $readme" >&2
    exit 1
}

failed=0
while read -r pkg _; do
    [ -z "$pkg" ] || grep -qF "[\`$pkg\`]" "$rows" || {
        echo "$pkg is not in the table" >&2
        failed=1
    }
done <<<"$bumps"
[ "$failed" = 0 ] || exit 1

newrows="$tmp/newrows"
copies="$tmp/copies"
: >"$newrows"
: >"$copies"
while IFS='|' read -r _ file pkgcell version path sha _; do
    file="$(printf '%s' "$file" | strip)"
    pkg="$(printf '%s' "$pkgcell" | sed -E 's/^ *\[`([^`]+)`\].*/\1/')"
    version="$(printf '%s' "$version" | strip)"
    path="$(printf '%s' "$path" | strip)"
    sha="$(printf '%s' "$sha" | strip)"

    want="$(printf '%s' "$bumps" | awk -v p="$pkg" '$1 == p { v = $2 } END { print v }')"
    new="${want:-$version}"
    dir="$(unpacked "$pkg" "$new")" || {
        failed=1
        continue
    }
    src="$dir/$path"
    if [ ! -f "$src" ]; then
        echo "$file: $pkg@$new has no $path" >&2
        failed=1
        continue
    fi
    got="$(sha256 "$src")"
    if [ "$new" = "$version" ] && [ "$got" != "$sha" ]; then
        echo "$file: $pkg@$new's $path no longer matches the sha256 the table records" >&2
        failed=1
        continue
    fi

    if [ "$check" = 1 ]; then
        if cmp -s "$src" "$vendor/$file"; then
            echo "ok  $file is $pkg@$new $path"
        else
            echo "$file differs from $pkg@$new $path" >&2
            failed=1
        fi
        continue
    fi

    printf '%s\t%s\t%s\n' "$src" "$vendor/$file" "$file <- $pkg@$new $path" >>"$copies"
    printf '%s\t| `%s` | [`%s`](https://www.npmjs.com/package/%s/v/%s) | %s | `%s` | `%s` |\n' \
        "$file" "$file" "$pkg" "$pkg" "$new" "$new" "$path" "$got" >>"$newrows"
done <"$rows"

[ "$failed" = 0 ] || exit 1
[ "$check" = 1 ] && exit 0

# Nothing is written until every file is fetched and verified.
while IFS=$'\t' read -r src dest what; do
    cp "$src" "$dest"
    echo "$what"
done <"$copies"

awk -F'\t' 'NR == FNR { row[$1] = $2; next }
    match($0, /^\| `[^`]+` \|/) { f = substr($0, 4, RLENGTH - 6); if (f in row) { print row[f]; next } }
    { print }' "$newrows" "$readme" >"$tmp/README.md"
cat "$tmp/README.md" >"$readme"
