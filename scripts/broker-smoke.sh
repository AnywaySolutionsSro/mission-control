#!/usr/bin/env bash
# Smoke test for the real `octopod-agentd`: a broker started with --detach must outlive
# the process that started it, as a session outlives the app.
#
#   OCTOPOD_BROKER_SMOKE=1 scripts/broker-smoke.sh
#
# It is not part of scripts/check.sh and does nothing without OCTOPOD_BROKER_SMOKE=1. It
# builds the debug product, uses a private temporary data folder, and runs /bin/sh as the
# agent: never a real claude or codex, never the app's own data, never an app bundle.
set -euo pipefail

cd "$(dirname "$0")/.."

log() { printf 'broker-smoke: %s\n' "$*"; }
fail() { printf 'broker-smoke: FAILED, %s\n' "$*" >&2; exit 1; }

if [[ "${OCTOPOD_BROKER_SMOKE:-}" != "1" ]]; then
    log "skipped (set OCTOPOD_BROKER_SMOKE=1 to run)"
    exit 0
fi

readonly SESSION="6f9619ff-8b86-d011-b42d-00c04fc964ff"
readonly SOCKET_NAME="6f9619ff8b86.sock"

swift build --product octopod-agentd
agentd="$(swift build --show-bin-path)/octopod-agentd"
[[ -x "$agentd" ]] || fail "no executable at $agentd"

# A short path: the socket must fit sun_path.
work="$(mktemp -d /tmp/octopod-broker-smoke.XXXXXX)"
work="$(cd "$work" && pwd -P)"
chmod 700 "$work"
broker_pid=""
parent=""
cleanup() {
    if [[ -n "$broker_pid" ]]; then kill -KILL "$broker_pid" 2>/dev/null || true; fi
    # A failure before the broker's pid was read must not leave one behind: any broker on
    # this run's own data folder goes, and the parent shell with it.
    if [[ -n "$work" ]]; then pkill -KILL -f "octopod-agentd --session $SESSION --data-root $work" 2>/dev/null || true; fi
    if [[ -n "$parent" ]]; then kill -KILL "$parent" 2>/dev/null || true; fi
    if [[ -n "$work" && "$work" == /private/tmp/octopod-broker-smoke.* ]]; then rm -rf "$work"; fi
}
trap cleanup EXIT

folder="$work/agents/$SESSION"
socket="$work/agents/$SOCKET_NAME"

# The parent: a shell that starts the launcher and then waits to be killed.
(
    ANTHROPIC_API_KEY=not-a-key "$agentd" --session "$SESSION" --data-root "$work" --agent /bin/sh --cwd /tmp \
        --arg -c --arg 'echo started; env | grep -c ANTHROPIC; sleep 120' --detach
    echo "$?" > "$work/launcher.status"
    # exec: killing the parent must leave no child of its own behind.
    exec sleep 300
) > /dev/null 2>&1 &
parent=$!

for _ in $(seq 1 100); do
    [[ -f "$work/launcher.status" ]] && break
    sleep 0.1
done
[[ "$(cat "$work/launcher.status" 2>/dev/null)" == "0" ]] || fail "the launcher did not report a started broker"
[[ -S "$socket" ]] || fail "no socket at $socket"

broker_pid="$(pgrep -f "octopod-agentd --session $SESSION --data-root $work" | head -n 1)"
[[ -n "$broker_pid" ]] || fail "no broker process"
[[ "$(ps -o ppid= -p "$broker_pid" | tr -d ' ')" == "1" ]] || fail "the broker is not a child of launchd"
[[ "$(ps -o tty= -p "$broker_pid" | tr -d ' ')" == "??" ]] || fail "the broker has a terminal"
log "broker $broker_pid runs detached"

kill -KILL "$parent"
wait "$parent" 2>/dev/null || true
sleep 1
kill -0 "$broker_pid" 2>/dev/null || fail "the broker died with its parent"
[[ -S "$socket" ]] || fail "the socket went away with the parent"
grep -q '"final":false' "$folder/meta.json" || fail "meta.json does not describe a running session"
log "the broker survived its parent"

# The agent saw no API key, and its lines are in the journal.
journal="$(cat "$folder"/journal-*.jsonl)"
grep -q "\"line\":\"$(printf 'started' | base64)\"" <<<"$journal" || fail "the agent's first line is not journaled"
grep -q "\"line\":\"$(printf '0' | base64)\"" <<<"$journal" || fail "an API key reached the agent"

# SIGTERM: the agent is stopped, the journal is final, the socket is gone.
kill -TERM "$broker_pid"
for _ in $(seq 1 100); do
    kill -0 "$broker_pid" 2>/dev/null || break
    sleep 0.1
done
kill -0 "$broker_pid" 2>/dev/null && fail "the broker did not end after SIGTERM"
broker_pid=""
[[ ! -e "$socket" ]] || fail "the socket was left behind"
grep -q '"final":true' "$folder/meta.json" || fail "meta.json is not final"
grep -q '"reason":"requested"' "$folder"/journal-*.jsonl || fail "the journal has no requested exit"

log "OK"
