#!/usr/bin/env bash
# scripts/check.sh, stopped from outside while its tests run, leaves no process behind and
# exits 143 on TERM and 130 on INT. Its build and test steps are replaced by a stand-in
# (MC_CHECK_BUILD, MC_CHECK_COVERAGE) that starts a child and a grandchild and waits, so no
# Swift build or test runs here.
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

fail() {
    echo "check-selftest: FAILED, $1" >&2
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
    local signal="$1" expected="$2" marker check status pid
    marker="check-selftest-$RANDOM$RANDOM"
    rm -f "$WORK"/*.pid
    # Job control gives the check a group of its own, and keeps INT deliverable to it.
    set -m
    WORK="$WORK" MC_CHECK_BUILD=true MC_CHECK_COVERAGE="$WORK/coverage.sh" SNAPSHOT_ARTIFACTS="$WORK" \
        bash scripts/check.sh "$marker" >/dev/null 2>&1 &
    check=$!
    set +m
    eventually '[[ -s "$WORK/grandchild.pid" ]]' || fail "the stand-in did not start ($signal)"
    kill "-$signal" "$check"
    status=0
    wait "$check" || status=$?
    [[ $status -eq $expected ]] || fail "check.sh exited $status on $signal, not $expected"
    for pid in "$(cat "$WORK/coverage.pid")" "$(cat "$WORK/child.pid")" "$(cat "$WORK/grandchild.pid")"; do
        eventually "! alive $pid" || fail "process $pid of the test step outlived check.sh ($signal)"
    done
    # The watchdog is a subshell of check.sh: it carries the same arguments.
    eventually "! pgrep -f '$marker' >/dev/null" || fail "the watchdog outlived check.sh ($signal)"
}

stop_with TERM 143
stop_with INT 130
echo "check-selftest: OK"
