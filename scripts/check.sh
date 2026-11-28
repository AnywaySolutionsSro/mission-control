#!/usr/bin/env bash
# The merge gate: build, 100% coverage, and no debug output or TODO in Sources/.
set -euo pipefail

cd "$(dirname "$0")/.."

swift build
scripts/coverage.sh

# grep exits 0 on a match, 1 on no match, and 2 or more on an error.
status=0
grep -rnE '\b(print|debugPrint|dump|NSLog)\(|TODO' Sources/ || status=$?
if [[ $status -eq 0 ]]; then
    echo "check: FAILED, remove print(, debugPrint(, dump(, NSLog( and TODO from Sources/" >&2
    exit 1
elif [[ $status -ne 1 ]]; then
    echo "check: FAILED, grep exited with $status" >&2
    exit 1
fi

echo "check: OK"
