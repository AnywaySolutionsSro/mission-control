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
# worktree's coverage build, stopped whenever the check ends, and none may outlive the tests.
#
# MC_CHECK_BUILD and MC_CHECK_COVERAGE replace the build and the test step, for
# scripts/check-selftest.sh only.
TEST_DEADLINE="${MC_TEST_DEADLINE:-2400}"
BUILD_STEP="${MC_CHECK_BUILD:-swift build}"
COVERAGE_STEP="${MC_CHECK_COVERAGE:-scripts/coverage.sh}"
# The real path, with every character a regular expression gives a meaning escaped.
HELPER_ROOT="$(pwd -P | sed 's/[][\.*^$+?(){}|]/\\&/g')"
helpers() { pgrep -f "swiftpm-testing-helper --test-bundle-path $HELPER_ROOT/\\.build/coverage/" || true; }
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
# The tests a stalled helper started and never ended, from the event stream SwiftPM gave it
# (`--experimental-event-stream-output <file>` on its command line; coverage.sh asks for one).
# A test that awaits something that never comes holds no thread, so its stacks cannot name it.
name_open_tests() {
    local pid="$1" events
    events="$(python3 -I scripts/open-tests.py --path-in "$(ps -o command= -ww -p "$pid")")" || true
    if [[ -z "$events" || ! -f "$events" ]]; then
        echo "check: helper $pid has no event stream; the tests it was running are not known" >&2
        return 0
    fi
    cp "$events" ".build/hung-helper-$pid-events.jsonl" 2>/dev/null || true
    python3 -I scripts/open-tests.py "$events" | sed "s/^/check: helper $pid never ended test /" >&2 || true
}
tests=""
watchdog=""
# The test step runs in a process group of its own: ending the group ends coverage.sh,
# `swift test` and anything else it started.
stop_tests() {
    [[ -z "$watchdog" ]] || kill "$watchdog" 2>/dev/null || true
    [[ -z "$tests" ]] || kill -TERM -- "-$tests" 2>/dev/null || true
    stop_helpers
    [[ -z "$tests" ]] || kill -KILL -- "-$tests" 2>/dev/null || true
}
trap stop_tests EXIT
trap 'echo "check: stopped, ending the tests" >&2; exit 130' INT
trap 'echo "check: stopped, ending the tests" >&2; exit 143' TERM

$BUILD_STEP

# The tests run in the background, so a stop from outside reaches the traps at once. A check
# still running TEST_DEADLINE seconds after it started (`SECONDS` counts from the start of
# this script, the build included) is taken as hung: where each helper is goes to .build, then
# the test step's whole group is ended (a build or a lock that hangs has no helper) and it
# fails. When this script is gone without its traps (SIGKILL), the watchdog ends the group.
set -m
$COVERAGE_STEP &
tests=$!
set +m
(
    trap 'kill "$sleeper" 2>/dev/null; exit 0' TERM
    parent=$$
    while (( SECONDS < TEST_DEADLINE )); do
        if ! kill -0 "$parent" 2>/dev/null; then
            kill -TERM -- "-$tests" 2>/dev/null || true
            stop_helpers
            kill -KILL -- "-$tests" 2>/dev/null || true
            exit 0
        fi
        sleep 2 &
        sleeper=$!
        wait "$sleeper"
    done
    echo "check: FAILED, the check ran past ${TEST_DEADLINE}s" >&2
    for pid in $(helpers); do
        echo "check: helper $pid's stacks are in .build/hung-helper-$pid.txt" >&2
        /usr/bin/sample "$pid" 5 -file ".build/hung-helper-$pid.txt" >/dev/null 2>&1 || true
        name_open_tests "$pid"
    done
    kill -TERM -- "-$tests" 2>/dev/null || true
    stop_helpers
    kill -KILL -- "-$tests" 2>/dev/null || true
) &
watchdog=$!
status=0
wait "$tests" || status=$?
kill "$watchdog" 2>/dev/null || true
wait "$watchdog" 2>/dev/null || true
watchdog=""
# Finished: its group id may be another process's from now on.
tests=""
[[ $status -eq 0 ]] || exit "$status"

# Every helper ends with its run; one still here is a test process that would not exit.
left="$(helpers)"
if [[ -n "$left" ]]; then
    echo "check: FAILED, test helpers of this worktree still run after the tests:" >&2
    # shellcheck disable=SC2086
    ps -o pid,etime,command -p "$(echo "$left" | tr ' ' ',')" >&2 || true
    stop_helpers
    exit 1
fi

# The fake agent replays the .agentscript fixtures as an executable; it must agree with them.
python3 -I scripts/fake-agent.py --self-test
# The reader of the test log that tells snapshot drift from a real failure.
python3 -I scripts/snapshot-drift.py --self-test
python3 -I scripts/open-tests.py --self-test
# This script, stopped while its tests run, leaves nothing behind (never from inside itself).
[[ -n "${MC_CHECK_COVERAGE:-}" ]] || scripts/check-selftest.sh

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
# Tests that failed in the full run and passed alone, on the slow CI runner only (coverage.sh).
if [[ -s .build/rerun-alone.txt ]]; then
    while read -r name; do
        echo "check: WARNING, test $name failed in the full run, passed alone in a fresh process" >&2
    done < .build/rerun-alone.txt
fi

echo "check: OK"
