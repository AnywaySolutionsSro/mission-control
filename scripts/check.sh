#!/usr/bin/env bash
# The merge gate: build, 100% coverage, and no print( or TODO in Sources/.
set -euo pipefail

cd "$(dirname "$0")/.."

swift build
scripts/coverage.sh

if grep -rnE 'print\(|TODO' Sources/; then
    echo "check: FAILED, remove print( and TODO from Sources/" >&2
    exit 1
fi

echo "check: OK"
