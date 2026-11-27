#!/usr/bin/env bash
# Self-test of the version logic in scripts/release.sh: tag -> MC_VERSION/MC_BUILD,
# the highest release tag, and the branch-name bump. Needs only bash; CI runs it in `lint`.
set -euo pipefail

cd "$(dirname "$0")/.."

readonly RELEASE=scripts/release.sh
failures=0

check() {
    local name="$1" expected="$2" actual="$3"
    if [[ "$actual" == "$expected" ]]; then
        printf 'ok    %s\n' "$name"
    else
        printf 'FAIL  %s: expected [%s], got [%s]\n' "$name" "$expected" "$actual" >&2
        failures=$((failures + 1))
    fi
}

# Runs release.sh and prints its stdout, or ERROR if it exits non-zero.
run() {
    "$RELEASE" "$@" 2>/dev/null || printf 'ERROR'
}

nl=$'\n'

# version <tag>
check "v1.00.00" "MC_VERSION=1.00.00${nl}MC_BUILD=10000" "$(run version v1.00.00)"
check "v1.01.00" "MC_VERSION=1.01.00${nl}MC_BUILD=10100" "$(run version v1.01.00)"
check "v1.00.01" "MC_VERSION=1.00.01${nl}MC_BUILD=10001" "$(run version v1.00.01)"
check "v12.34.56" "MC_VERSION=12.34.56${nl}MC_BUILD=123456" "$(run version v12.34.56)"
check "v1.08.09 (not octal)" "MC_VERSION=1.08.09${nl}MC_BUILD=10809" "$(run version v1.08.09)"
check "v9999.99.99" "MC_VERSION=9999.99.99${nl}MC_BUILD=99999999" "$(run version v9999.99.99)"
for bad in v1.0.0 1.00.00 v1.00.000 v01.00.00 v1.00 v1.00.00-rc1 'v1.00.00;x' "v1.00.00${nl}v2.00.00" '' v12345.00.00 v0.99.99 v0.00.00; do
    check "version rejects [${bad//$nl/\\n}]" "ERROR" "$(run version "$bad")"
done

# latest-tag
check "latest-tag picks the highest" "v1.10.00" \
    "$(printf 'v1.02.00\nv1.10.00\nv1.09.99\nv0.99.99\n' | run latest-tag)"
check "latest-tag ignores other names" "v1.00.01" \
    "$(printf 'v1.0.0\nv9.9\nv1.00.01\nnightly\nv2.00.00-rc1\n' | run latest-tag)"
check "latest-tag with no release tag" "" "$(printf 'v1.0.0\n' | run latest-tag)"
check "latest-tag with no input" "" "$(run latest-tag </dev/null)"
check "latest-tag ignores MAJOR 0" "" "$(printf 'v0.99.99\n' | run latest-tag)"
check "major/x after v9999.00.00 overflows" "ERROR" "$(run next-version v9999.00.00 major/x)"

# next-version <latest> <branch>
check "features/x after v1.00.00" "v1.01.00" "$(run next-version v1.00.00 features/x)"
check "hotfix/y after v1.01.00" "v1.01.01" "$(run next-version v1.01.00 hotfix/y)"
check "bug/y after v1.01.00" "v1.01.01" "$(run next-version v1.01.00 bug/y)"
check "features/z after v1.01.01" "v1.02.00" "$(run next-version v1.01.01 features/z)"
check "major/q after v1.02.00" "v2.00.00" "$(run next-version v1.02.00 major/q)"
check "features/a/b nested" "v1.01.00" "$(run next-version v1.00.00 features/a/b)"
check "hotfix after v1.08.09" "v1.08.10" "$(run next-version v1.08.09 hotfix/x)"
check "feature/x (singular) does not release" "" "$(run next-version v1.00.00 feature/x)"
check "docs/a does not release" "" "$(run next-version v1.00.00 docs/a)"
check "main does not release" "" "$(run next-version v1.00.00 main)"
check "features/ alone does not release" "" "$(run next-version v1.00.00 features/)"
check "Features/x (case) does not release" "" "$(run next-version v1.00.00 Features/x)"
check "hotfix/b with no tag" "v1.00.00" "$(run next-version '' hotfix/b)"
check "features/b with no tag" "v1.00.00" "$(run next-version '' features/b)"
check "docs/b with no tag" "" "$(run next-version '' docs/b)"
check "features/c after v1.99.00 overflows" "ERROR" "$(run next-version v1.99.00 features/c)"
check "hotfix/c after v1.05.99 overflows" "ERROR" "$(run next-version v1.05.99 hotfix/c)"
check "major/c after v1.99.99" "v2.00.00" "$(run next-version v1.99.99 major/c)"
check "invalid latest tag" "ERROR" "$(run next-version v1.0.0 features/x)"

# previous-tag <tag>: the highest release tag lower than <tag>
tags=$'v1.00.00\nv1.01.00\nv1.03.00\nv0.99.00\nv1.0.0'
check "previous-tag of v1.02.00" "v1.01.00" "$(printf '%s\n' "$tags" | run previous-tag v1.02.00)"
check "previous-tag of v1.03.00" "v1.01.00" "$(printf '%s\n' "$tags" | run previous-tag v1.03.00)"
check "previous-tag of v9.00.00" "v1.03.00" "$(printf '%s\n' "$tags" | run previous-tag v9.00.00)"
check "previous-tag of the first release" "" "$(printf '%s\n' "$tags" | run previous-tag v1.00.00)"
check "previous-tag of an invalid tag" "ERROR" "$(printf '%s\n' "$tags" | run previous-tag v1.0.0)"

# descends-from <tag> <commit>, in a throwaway repository:
#   c1 (v1.00.00) -- c2 (v1.01.00) -- c3      main
#     \-- s1                                  a side branch without v1.01.00's changes
repo="$(mktemp -d)"
git_t() { git -C "$repo" -c user.name=selftest -c user.email=selftest@invalid \
    -c commit.gpgsign=false -c tag.gpgsign=false "$@"; }
git_t init -q -b main
git_t commit -q --allow-empty -m c1 && git_t tag v1.00.00
git_t commit -q --allow-empty -m c2 && git_t tag v1.01.00
git_t commit -q --allow-empty -m c3
c3="$(git_t rev-parse HEAD)"
git_t switch -q -c side v1.00.00
git_t commit -q --allow-empty -m s1
s1="$(git_t rev-parse HEAD)"
rd() { MC_GIT_DIR="$repo" run descends-from "$@"; }
check "descends: v1.01.00 -> c3" "yes" "$(rd v1.01.00 "$c3")"
check "descends: v1.00.00 -> c3" "yes" "$(rd v1.00.00 "$c3")"
check "descends: v1.01.00 -> its own commit" "yes" "$(rd v1.01.00 v1.01.00)"
check "descends: v1.01.00 -> side commit (rollback)" "no" "$(rd v1.01.00 "$s1")"
check "descends: v1.00.00 -> side commit" "yes" "$(rd v1.00.00 "$s1")"
check "descends: no previous tag" "yes" "$(rd '' "$s1")"
check "descends: missing tag" "ERROR" "$(rd v7.00.00 "$c3")"
check "descends: invalid tag" "ERROR" "$(rd 'v1.0.0' "$c3")"
check "descends: missing commit" "ERROR" "$(rd v1.00.00 0123456789abcdef0123456789abcdef01234567)"
check "descends: option-like commit" "ERROR" "$(rd v1.00.00 --all)"
rm -rf "$repo"

# Hostile branch names are "other": no release, and nothing in them is ever executed.
canary="$(mktemp -d)/canary"
for hostile in \
    "features/x y" \
    "features/\$(touch $canary)" \
    "features/\`touch $canary\`" \
    "features/x${nl}hotfix/y" \
    "hotfix/y;touch $canary" \
    "bug/'quoted'" \
    "major/-" \
    "features/../x\"" ; do
    check "hostile branch [${hostile//$nl/\\n}]" "" "$(run next-version v1.00.00 "$hostile")"
done
check "no hostile branch name was executed" "absent" "$([[ -e "$canary" ]] && echo present || echo absent)"
rm -rf "$(dirname "$canary")"

if ((failures > 0)); then
    echo "release-selftest: $failures FAILED" >&2
    exit 1
fi
echo "release-selftest: OK"
