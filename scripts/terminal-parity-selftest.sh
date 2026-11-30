#!/usr/bin/env bash
# Checks scripts/terminal-parity.sh's exit status, which callers and CI read: non-zero when
# any case fails, zero when every case that ran passed (or was skipped).
#
# A stand-in for the app that exits at once makes every case that runs fail fast, with no
# host, broker or agent started. Workflow 9 holds a case that runs; workflow 8 only skips.
#
# Usage: scripts/terminal-parity-selftest.sh
set -euo pipefail

cd "$(dirname "$0")/.."
work="$(mktemp -d "${TMPDIR:-/tmp}/mc-parity-selftest.XXXXXX")"
trap 'rm -rf -- "$work"' EXIT
printf '#!/bin/sh\nexit 3\n' > "$work/app"
chmod 700 "$work/app"

fail() { printf 'parity self-test: FAIL: %s\n' "$*" >&2; exit 1; }

# A case that fails: the script must fail, and say which.
if scripts/terminal-parity.sh --app "$work/app" --workflow 9 > "$work/failing.log" 2>&1; then
    cat "$work/failing.log" >&2
    fail "a failed case left the exit status 0"
fi
grep -q 'failed 1' "$work/failing.log" || { cat "$work/failing.log" >&2; fail "the failed case was not reported"; }
# Its dumps are kept for a look, named in the log; remove them here.
cases="$(sed -n 's/.*their dumps are kept in \(.*mc-parity-cases\.[A-Za-z0-9]*\)$/\1/p' "$work/failing.log")"
[[ -n "$cases" && -d "$cases" ]] || fail "the failed case's dumps were not kept"
rm -rf -- "$cases"

# Nothing fails: the script passes.
scripts/terminal-parity.sh --app "$work/app" --workflow 8 > "$work/passing.log" 2>&1 \
    || { cat "$work/passing.log" >&2; fail "a run with no failed case exited non-zero"; }

echo "parity self-test: ok"
