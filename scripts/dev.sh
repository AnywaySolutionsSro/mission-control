#!/usr/bin/env bash
# The fast local loop: build the app ad hoc WITHOUT the test gate, quit the running
# Octopod (this checkout's dev build, or its build from before the rename) and start the
# new build from build/. Sessions keep running: they live in tmux, not in the app.
#
#   scripts/dev.sh           build and relaunch
#   scripts/dev.sh --no-run  build only
#
# For iterating only. Before a PR, scripts/check.sh must pass (the merge gate runs it).
# The dev build is named "Octopod Dev" with a DEV-ribboned icon (MC_DEV=1), but
# shares the released app's bundle identifier, data and settings. It has no Sparkle key, so it never updates itself; reopen the copy in
# /Applications to go back to the released app.
set -euo pipefail
cd "$(dirname "$0")/.."

readonly BUNDLE_ID="app.missioncontrol.MissionControl"
readonly APP="build/Octopod.app"
readonly PROCESS="Octopod"
# This checkout's build from before the rename: quit the same way, once.
readonly LEGACY_BINARY="build/AI Mission Control.app/Contents/MacOS/MissionControl"

run=1
case "${1:-}" in
    "") ;;
    --no-run) run=0 ;;
    *) echo "usage: scripts/dev.sh [--no-run]" >&2; exit 2 ;;
esac

MC_DEV=1 MC_SKIP_CHECK=1 MC_SIGN_IDENTITY=- scripts/build-app.sh 2>&1 | grep -v '^# ' || exit 1
((run)) || exit 0

# Only this checkout's app, matched by its full binary path: headless hosts of tests, e2e
# runs and agents' worktrees share the process name and must keep running.
quit_app() {
    local binary=$1
    pgrep -f -x "$binary" >/dev/null || return 0
    osascript -e "tell application id \"$BUNDLE_ID\" to quit" >/dev/null 2>&1 || true
    for _ in $(seq 1 50); do
        pgrep -f -x "$binary" >/dev/null || return 0
        sleep 0.2
    done
    echo "dev: the app did not quit in 10 s, sending SIGTERM" >&2
    pkill -TERM -f -x "$binary" || true
    sleep 1
}
quit_app "$(pwd)/$APP/Contents/MacOS/$PROCESS"
quit_app "$(pwd)/$LEGACY_BINARY"
open "$APP"
echo "dev: running $(pwd)/$APP"
