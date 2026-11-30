#!/usr/bin/env bash
# The merge gate: build, 100% coverage, and no debug output or TODO in Sources/.
set -euo pipefail

cd "$(dirname "$0")/.."

# A failed snapshot's actual image goes to $SNAPSHOT_ARTIFACTS: one folder per run, so
# runs in parallel worktrees never overwrite each other's (the default is shared /tmp).
if [[ -z "${SNAPSHOT_ARTIFACTS:-}" ]]; then
    SNAPSHOT_ARTIFACTS="$(mktemp -d "${TMPDIR:-/tmp}/mc-snapshots.XXXXXX")"
    export SNAPSHOT_ARTIFACTS
    echo "check: failed snapshots go to $SNAPSHOT_ARTIFACTS"
fi

# `swift test` runs each test target in a `swiftpm-testing-helper`. A test that never ends
# (a time limit only cancels it, and a test that ignores cancellation runs on) keeps its helper
# alive, and a run stopped from outside (`timeout`, Ctrl-C) leaves its helpers behind, with any
# test windows they opened. So this run's helpers are found by their bundle path in this
# worktree, stopped whenever the check ends, and none may outlive the tests.
TEST_DEADLINE="${MC_TEST_DEADLINE:-2400}"
helpers() { pgrep -f "swiftpm-testing-helper --test-bundle-path $PWD/.build/coverage/" || true; }
stop_helpers() {
    local running
    running="$(helpers)"
    [[ -z "$running" ]] && return 0
    # shellcheck disable=SC2086
    kill $running 2>/dev/null || true
    sleep 2
    running="$(helpers)"
    # shellcheck disable=SC2086
    [[ -z "$running" ]] || kill -9 $running 2>/dev/null || true
}
trap stop_helpers EXIT
trap 'echo "check: stopped, ending the test helpers" >&2; [[ -z "${tests:-}" ]] || kill "$tests" 2>/dev/null; exit 130' INT TERM

swift build

# The tests run in the background, so a stop from outside reaches the traps at once. A run
# past TEST_DEADLINE seconds is taken as hung: where each helper is goes to .build, then the
# helpers are ended and the coverage step fails.
scripts/coverage.sh &
tests=$!
(
    trap 'kill "$sleeper" 2>/dev/null; exit 0' TERM
    sleep "$TEST_DEADLINE" &
    sleeper=$!
    wait "$sleeper"
    for pid in $(helpers); do
        echo "check: FAILED, the tests ran past ${TEST_DEADLINE}s; helper $pid's stacks are in .build/hung-helper-$pid.txt" >&2
        /usr/bin/sample "$pid" 5 -file ".build/hung-helper-$pid.txt" >/dev/null 2>&1 || true
    done
    stop_helpers
) &
watchdog=$!
status=0
wait "$tests" || status=$?
kill "$watchdog" 2>/dev/null || true
wait "$watchdog" 2>/dev/null || true
[[ $status -eq 0 ]] || exit "$status"

# Every helper ends with its run; one still here is a test process that would not exit.
left="$(helpers)"
if [[ -n "$left" ]]; then
    echo "check: FAILED, test helpers of this worktree still run after the tests:" >&2
    # shellcheck disable=SC2086
    ps -o pid,etime,command -p $(echo $left | tr ' ' ',') >&2 || true
    stop_helpers
    exit 1
fi

# The fake agent replays the .agentscript fixtures as an executable; it must agree with them.
python3 -I scripts/fake-agent.py --self-test
# The reader of the test log that tells snapshot drift from a real failure.
python3 -I scripts/snapshot-drift.py --self-test

# terminal-parity.sh's exit status, which callers read: a stand-in app that exits at once, so
# no host, broker or agent starts (needs tmux, jq, python3, git, uuidgen and openssl).
scripts/terminal-parity-selftest.sh

# grep exits 0 on a match, 1 on no match, and 2 or more on an error. TODO is matched as a
# word, so identifiers such as CLAUDE_CODE_ENABLE_TODO_TOOLS are not markers.
status=0
grep -rnE '\b(print|debugPrint|dump|NSLog)\(|\bTODO\b' Sources/ || status=$?
if [[ $status -eq 0 ]]; then
    echo "check: FAILED, remove print(, debugPrint(, dump(, NSLog( and TODO from Sources/" >&2
    exit 1
elif [[ $status -ne 1 ]]; then
    echo "check: FAILED, grep exited with $status" >&2
    exit 1
fi

# Snapshots that drifted under load and matched when run alone (scripts/coverage.sh).
if [[ -s .build/snapshot-drift.txt ]]; then
    while read -r name; do
        echo "check: WARNING, snapshot $name drifted under load, matched in a fresh process" >&2
    done < .build/snapshot-drift.txt
fi

echo "check: OK"
