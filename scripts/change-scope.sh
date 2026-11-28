#!/usr/bin/env bash
# Says what a change touches, so CI runs only what can be affected:
#
#   none  nothing changed
#   docs  docs/, LICENSE, Markdown at the root: no build, no tests
#   ci    workflow and repository settings under .github/: lint only (ci.yml)
#   code  tests, scripts, the merge gate itself: build and test, full merge gate
#   app   anything that ends up in the shipped app or decides how it is built and
#         signed: everything `code` gets, and a merge releases it
#
# Each level includes the ones above it, and a change takes the highest level of any path
# it touches. Unknown paths are `app`, so a path nobody thought of never skips a check.
#
#   scripts/change-scope.sh <base>    the change from <base> to HEAD (git diff <base>...HEAD)
#   scripts/change-scope.sh --stdin   NUL-separated paths on stdin (used by the self-test)
set -euo pipefail

path_scope() {
    local path="$1"
    case "$path" in
        docs/* | LICENSE) echo docs ;;
        # These build, sign or publish the app.
        .github/workflows/release.yml | .github/actions/*) echo app ;;
        # The merge gate runs the expensive checks: changing it must run them.
        .github/workflows/merge-gate.yml) echo code ;;
        .github/*) echo ci ;;
        Tests/* | scripts/e2e.sh | scripts/check.sh | scripts/coverage.sh \
            | scripts/install.sh | scripts/release-selftest.sh \
            | scripts/change-scope.sh | scripts/change-scope-selftest.sh) echo code ;;
        *)
            # Markdown at the root only: a .md elsewhere may be a bundled resource.
            if [[ "$path" != */* && "$path" == *.md ]]; then echo docs; else echo app; fi
            ;;
    esac
}

rank() {
    case "$1" in
        none) echo 0 ;; docs) echo 1 ;; ci) echo 2 ;; code) echo 3 ;; *) echo 4 ;;
    esac
}

classify() {
    local path scope=none candidate
    while IFS= read -r -d '' path; do
        candidate="$(path_scope "$path")"
        if (( $(rank "$candidate") > $(rank "$scope") )); then
            scope="$candidate"
        fi
    done
    echo "$scope"
}

[[ $# -eq 1 ]] || { echo "usage: change-scope.sh <base> | --stdin" >&2; exit 2; }
if [[ "$1" == --stdin ]]; then
    classify
    exit 0
fi
base="$1"
[[ "$base" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*$ ]] || { echo "change-scope: bad base '$base'" >&2; exit 2; }
# --no-renames lists a move as a deletion plus an addition, so moving code into docs/
# still counts as a code change. A failing git diff fails the script (pipefail): no
# answer is never read as "nothing changed".
paths="$(mktemp)"
trap 'rm -f "$paths"' EXIT
git diff -z --no-renames --name-only "$base...HEAD" -- >"$paths"
classify <"$paths"
