#!/usr/bin/env bash
# Tests scripts/change-scope.sh: which checks and releases each kind of change gets.
set -euo pipefail
cd "$(dirname "$0")/.."

failures=0
checks=0
expect() {
    local want="$1" got
    shift
    if (($# > 0)); then
        got="$(printf '%s\0' "$@" | scripts/change-scope.sh --stdin)"
    else
        got="$(scripts/change-scope.sh --stdin </dev/null)"
    fi
    checks=$((checks + 1))
    if [[ "$got" != "$want" ]]; then
        echo "FAIL: [$*] -> $got, want $want" >&2
        failures=$((failures + 1))
    fi
}

expect none
expect docs README.md
expect docs SECURITY.md LICENSE docs/RELEASING.md docs/notes/mockups/direction-a.png
expect ci .github/workflows/ci.yml
expect ci .github/workflows/version-and-release.yml .github/CODEOWNERS
expect ci docs/RELEASING.md .github/workflows/ci.yml
expect code .github/workflows/merge-gate.yml
expect code Tests/MCUITests/__Snapshots__/ViewSnapshotTests/inboxTypical.inbox-dark.png
expect code scripts/e2e.sh README.md
expect code scripts/change-scope.sh
expect app Sources/MCHost/Engine/HostEngine.swift
expect app Package.swift
expect app Package.resolved
expect app Resources/Info.plist
expect app scripts/build-app.sh
expect app scripts/sign-app.sh
expect app scripts/release.sh
expect app .github/workflows/release.yml
expect app .github/actions/xcode/action.yml
expect app README.md Sources/MCCore/ReadScope.swift docs/x.md
# Fail closed: anything unknown is treated as part of the app.
expect app Makefile
expect app scripts/new-script.sh
expect app Sources/MCUI/Resources/notes.md
expect app .swift-version
# Odd names are paths like any other.
expect app $'Sources/a\nb.swift'
expect docs $'docs/a\nb.md'
expect app "docs"
expect app "-rf"

# The git mode: a move out of Sources/ into docs/ is still an app change.
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
(
    cd "$tmp"
    git init -q -b main
    git config user.email selftest@example.invalid
    git config user.name selftest
    mkdir -p Sources docs
    echo a >Sources/a.swift
    echo d >docs/d.md
    git add . && git commit -q -m base
    git switch -q -c topic
    git mv Sources/a.swift docs/a.swift
    git commit -q -m move
)
checks=$((checks + 1))
got="$(cd "$tmp" && "$OLDPWD/scripts/change-scope.sh" main)"
[[ "$got" == app ]] || { echo "FAIL: a move out of Sources/ -> $got, want app" >&2; failures=$((failures + 1)); }

checks=$((checks + 1))
if (cd "$tmp" && "$OLDPWD/scripts/change-scope.sh" no-such-branch >/dev/null 2>&1); then
    echo "FAIL: an unknown base must fail, not report a scope" >&2
    failures=$((failures + 1))
fi

checks=$((checks + 1))
if scripts/change-scope.sh "--output=x" >/dev/null 2>&1; then
    echo "FAIL: an option-like base must be refused" >&2
    failures=$((failures + 1))
fi

if ((failures > 0)); then
    echo "change-scope-selftest: $failures of $checks checks FAILED" >&2
    exit 1
fi
echo "change-scope-selftest: OK ($checks checks)"
