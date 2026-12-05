#!/usr/bin/env bash
# scripts/check.sh, stopped from outside while its tests run, leaves no process behind and
# exits 143 on TERM and 130 on INT; killed (KILL), its watchdog ends what it started. Its
# build and test steps are replaced by a stand-in (MC_CHECK_BUILD, MC_CHECK_COVERAGE) that
# starts a child and a grandchild and waits, so no Swift build or test runs here.
set -euo pipefail

cd "$(dirname "$0")/.."

WORK="$(mktemp -d "${TMPDIR:-/tmp}/mc-check-selftest.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

cat > "$WORK/coverage.sh" <<'EOF'
#!/bin/sh
echo $$ > "$WORK/coverage.pid"
sleep 300 &
echo $! > "$WORK/child.pid"
sh -c 'sleep 300 & echo $! > "$WORK/grandchild.pid"; wait' &
wait
EOF
chmod +x "$WORK/coverage.sh"

check=""
fail() {
    echo "check-selftest: FAILED, $1" >&2
    # A check that did not stop is stopped here, and so is the stand-in it started, so a
    # failed self-test leaves nothing behind either.
    [[ -z "$check" ]] || kill -KILL -- "-$check" 2>/dev/null || true
    for file in "$WORK"/*.pid; do
        if [[ -s "$file" ]]; then kill -KILL "$(cat "$file")" 2>/dev/null || true; fi
    done
    exit 1
}

# True once `condition` holds, polling up to 30 s.
eventually() {
    local tries=300
    until eval "$1"; do
        tries=$((tries - 1))
        [[ $tries -gt 0 ]] || return 1
        sleep 0.1
    done
}

alive() { kill -0 "$1" 2>/dev/null; }

# One stop: starts check.sh with the stand-in, sends `signal` once the stand-in's grandchild
# runs, and checks the exit status and that nothing it started is left.
stop_with() {
    local signal="$1" expected="$2" marker status pid
    marker="check-selftest-$RANDOM$RANDOM"
    rm -f "$WORK"/*.pid
    # Job control gives the check a group of its own. INT is set back to its default first:
    # a gate started in the background (check-slot.sh from a script) inherits INT ignored,
    # and bash cannot trap a signal that was ignored when it started.
    set -m
    export WORK
    MC_CHECK_BUILD=true MC_CHECK_COVERAGE="$WORK/coverage.sh" SNAPSHOT_ARTIFACTS="$WORK" \
        python3 -I -c 'import os, signal, sys; signal.signal(signal.SIGINT, signal.SIG_DFL); os.execvp(sys.argv[1], sys.argv[1:])' \
        bash scripts/check.sh "$marker" >/dev/null 2>&1 &
    check=$!
    set +m
    # shellcheck disable=SC2016 # eventually evaluates the expression itself, later.
    eventually '[[ -s "$WORK/grandchild.pid" ]]' || fail "the stand-in did not start ($signal)"
    kill "-$signal" "$check"
    status=0
    # (The shell's own "Killed" notice is not wanted in the gate's output.)
    { wait "$check"; } 2>/dev/null || status=$?
    [[ $status -eq $expected ]] || fail "check.sh exited $status on $signal, not $expected"
    for pid in "$(cat "$WORK/coverage.pid")" "$(cat "$WORK/child.pid")" "$(cat "$WORK/grandchild.pid")"; do
        eventually "! alive $pid" || fail "process $pid of the test step outlived check.sh ($signal)"
    done
    # The watchdog is a subshell of check.sh: it carries the same arguments.
    eventually "! pgrep -f '$marker' >/dev/null" || fail "the watchdog outlived check.sh ($signal)"
}

# A stalled test step: a stand-in helper (its command line as SwiftPM starts one, with an event
# stream in which one test started and never ended) outlives the deadline. The watchdog must
# fail the check, end the stand-in and name that test from the stream.
stalled() {
    local log="$WORK/stalled.log" status=0 helper
    cat > "$WORK/events.jsonl" <<'EOF'
{"kind":"event","version":0,"payload":{"kind":"runStarted","instant":{"since1970":100.0}}}
{"kind":"event","version":0,"payload":{"kind":"testStarted","testID":"M.S/ends()/F.swift:1:2","instant":{"since1970":100.5}}}
{"kind":"event","version":0,"payload":{"kind":"testStarted","testID":"M.S/neverEnds()/F.swift:3:4","instant":{"since1970":101.0}}}
{"kind":"event","version":0,"payload":{"kind":"testEnded","testID":"M.S/ends()/F.swift:1:2","instant":{"since1970":102.0}}}
EOF
    cat > "$WORK/stalled.sh" <<EOF
#!/bin/sh
sh -c 'echo \$\$ > "$WORK/helper.pid"; sleep 300' swiftpm-testing-helper --test-bundle-path "$(pwd -P)/.build/coverage/stand-in" \
    --experimental-event-stream-output "$WORK/events.jsonl" &
wait
EOF
    chmod +x "$WORK/stalled.sh"
    MC_TEST_DEADLINE=3 MC_CHECK_BUILD=true MC_CHECK_COVERAGE="$WORK/stalled.sh" SNAPSHOT_ARTIFACTS="$WORK" \
        bash scripts/check.sh > "$log" 2>&1 || status=$?
    [[ -s "$WORK/helper.pid" ]] || fail "the stalled stand-in did not start"
    helper="$(cat "$WORK/helper.pid")"
    [[ $status -ne 0 ]] || fail "a stalled test step passed the check"
    grep -q "check: helper $helper never ended test M.S/neverEnds()/F.swift:3:4" "$log" || fail "the stalled test was not named: $(cat "$log")"
    ! grep -q "ends()/F.swift:1:2" "$log" || fail "a test that ended was named as stalled"
    eventually "! alive $helper" || fail "the stalled stand-in helper outlived the check"
    # Its stacks and events, saved by the watchdog, are this self-test's own.
    rm -f ".build/hung-helper-$helper.txt" ".build/hung-helper-$helper-events.jsonl"
}

stalled
stop_with TERM 143
stop_with INT 130
# KILL runs no trap: the watchdog sees the script gone and ends the test step.
stop_with KILL 137
echo "check-selftest: OK"
