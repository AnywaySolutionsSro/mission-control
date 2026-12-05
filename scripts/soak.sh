#!/usr/bin/env bash
# The soak (spec §7a row 10), opt-in: OCTOPOD_SOAK=1 scripts/soak.sh [--app PATH] [--minutes N] [--keep]
#                                                [--real-speed-only]
#
# 1. The Swift soaks at their full shape: `SoakTests` with 150 deltas an item (the gate
#    streams 6) and at the real caps, and `ClientSoakTests`.
# 2. Real speed: the headless host (`--host-only`, default .build/debug/Octopod; the
#    installed check passes build/Octopod.app/Contents/MacOS/Octopod) with
#    scripts/fake-agent.py as `claude`, streaming turns of twelve replies of 150 words at
#    about 125 words a second, and a client through mc-relay that sends the next message
#    when a turn ends. Every minute it samples the host's RSS, the journal's size on disk
#    and the rows the host holds for the session, and fails when one passes its threshold:
#      SOAK_MAX_RSS_MB (1024), SOAK_MAX_RSS_GROWTH (1.5: the last sample against the one at
#      minute 10), SOAK_MAX_JOURNAL_MB (72: 64 MiB essential + the 8 MiB ring),
#      SOAK_MAX_ROWS (5000).
#
# A turn ends when the host reports the session idle again after it worked; the run fails
# when fewer than MINUTES*60/16 turns ended (a turn streams for about 14 s).
#
# Isolation: scripts/parity-lib.sh. Samples go to stdout and to samples.csv in the run's
# folder (kept with --keep).
set -euo pipefail

cd "$(dirname "$0")/.."
PH_NAME=soak
PH_APP=.build/debug/Octopod
# shellcheck source=scripts/parity-lib.sh
source scripts/parity-lib.sh

MINUTES="${SOAK_MINUTES:-120}"
readonly MAX_RSS_MB="${SOAK_MAX_RSS_MB:-1024}"
readonly MAX_RSS_GROWTH="${SOAK_MAX_RSS_GROWTH:-1.5}"
readonly MAX_JOURNAL_MB="${SOAK_MAX_JOURNAL_MB:-72}"
readonly MAX_ROWS="${SOAK_MAX_ROWS:-5000}"
SAMPLES=""
SWIFT=1
SEEN_LINES=0
LAST_STATUS=""

# An agentscript of `turns` turns: the handshake of the recorded fixture, then per turn the
# message, `init`, twelve streamed replies and the result, paced with delayMs.
write_script() {
    local turns=$1 path=$2
    python3 -I - "$turns" "Tests/MCHostTests/Fixtures/agentscript/claude/turn.agentscript" > "$path" <<'PY'
import json, sys
turns, fixture = int(sys.argv[1]), sys.argv[2]
steps = [json.loads(line) for line in open(fixture, encoding="utf-8")]
out = steps[1:3]  # expect initialize, send its reply
S = "${SESSION}"
def send(obj, delay=None):
    step = {"send": obj}
    if delay is not None:
        step["delayMs"] = delay
    out.append(step)
for turn in range(1, turns + 1):
    out.append({"expect": {"type": "user"}, "capture": {"u": "uuid"}})
    for state in ("queued", "started"):
        send({"type": "command_lifecycle", "command_uuid": "${u}", "state": state, "session_id": S})
    send(steps[6]["send"])  # init
    for item in range(12):
        mid = f"msg_{turn}_{item}"
        tag = f"[t{turn}.i{item}]"
        send({"type": "stream_event", "event": {"type": "message_start", "message": {"model": "claude-opus-5-5", "id": mid, "type": "message", "role": "assistant", "content": []}}, "session_id": S, "parent_tool_use_id": None})
        send({"type": "stream_event", "event": {"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": ""}}, "session_id": S, "parent_tool_use_id": None, "api_message_id": mid})
        for piece in range(150):
            text = tag if piece == 0 else " word"
            send({"type": "stream_event", "event": {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": text}}, "session_id": S, "parent_tool_use_id": None, "api_message_id": mid}, 8)
        send({"type": "assistant", "message": {"model": "claude-opus-5-5", "id": mid, "type": "message", "role": "assistant", "content": [{"type": "text", "text": tag + " word" * 149}]}, "parent_tool_use_id": None, "session_id": S})
        send({"type": "stream_event", "event": {"type": "message_stop"}, "session_id": S, "parent_tool_use_id": None, "api_message_id": mid})
    send({"type": "result", "subtype": "success", "is_error": False, "result": "done", "session_id": S, "total_cost_usd": 0.01, "stop_reason": "end_turn"})
for step in out:
    print(json.dumps(step, separators=(",", ":")))
PY
}

# The rows the host holds for the session: the items a fresh watch is sent. That answer is
# whole items in `timeline` messages (`reset` first); appends only follow later growth.
host_rows() {
    local mark
    mark="$(wc -l < "$PH_WORK/out" | tr -d ' ')"
    ph_send "$(jq -cn --arg s "$SESSION" '{unwatchTimeline: {sessionId: $s}}')"
    ph_send "$(jq -cn --arg s "$SESSION" '{watchTimeline: {sessionId: $s, after: null}}')"
    sleep 3
    tail -n +"$((mark + 1))" "$PH_WORK/out" | jq -cR --arg s "$SESSION" 'fromjson? | select(.timeline.sessionId == $s) | .timeline.items[].id' \
        | sort -u | wc -l | tr -d ' '
}

sample() {
    local minute=$1 rss journal rows
    rss=$(( $(ps -o rss= -p "$PH_HOST_PID" | tr -d ' ') / 1024 ))
    journal=$(( $(du -sk "$PH_ROOT/agents" 2>/dev/null | awk '{print $1}') / 1024 ))
    rows="$(host_rows)"
    printf '%s,%s,%s,%s\n' "$minute" "$rss" "$journal" "$rows" | tee -a "$SAMPLES"
    (( rss <= MAX_RSS_MB )) || ph_fail "host RSS ${rss} MB over ${MAX_RSS_MB} MB at minute $minute"
    (( journal <= MAX_JOURNAL_MB )) || ph_fail "journal ${journal} MB over ${MAX_JOURNAL_MB} MB at minute $minute"
    (( rows <= MAX_ROWS )) || ph_fail "host holds $rows rows, over $MAX_ROWS, at minute $minute"
    [[ $minute == 10 ]] && BASE_RSS=$rss
    if [[ -n "${BASE_RSS:-}" ]]; then
        awk -v now="$rss" -v base="$BASE_RSS" -v max="$MAX_RSS_GROWTH" 'BEGIN { exit !(now <= base * max) }' \
            || ph_fail "host RSS grew from ${BASE_RSS} MB to ${rss} MB by minute $minute"
    fi
}

# Reads the lines that came since the last call (whole lines only) and keeps the session's
# latest status in LAST_STATUS.
poll_status() {
    local total status
    total="$(wc -l < "$PH_WORK/out" | tr -d ' ')"
    (( total > SEEN_LINES )) || return 0
    status="$(sed -n "$((SEEN_LINES + 1)),${total}p" "$PH_WORK/out" \
        | jq -rR --arg s "$SESSION" 'fromjson? | .event._1.sessionUpdated._0 // empty | select(.id == $s) | .status' | tail -n 1)"
    SEEN_LINES=$total
    [[ -z "$status" ]] || LAST_STATUS=$status
}

real_speed() {
    ph_init
    SAMPLES="$PH_WORK/samples.csv"
    # The host learns its projects when it starts.
    local project
    project="$(ph_project soak)"
    ph_write_config "$project"
    write_script $(( MINUTES * 60 / 14 + 10 )) "$PH_WORK/soak.agentscript"
    ph_fake_agent claude "$PH_WORK/soak.agentscript"
    ph_fake_agent codex "$PWD/Tests/MCHostTests/Fixtures/agentscript/claude/handshake.agentscript"
    # shellcheck disable=SC2119 # ph_start_host takes no arguments here.
    ph_start_host
    ph_connect
    local turn=1 ended=0 worked=0 started next_sample=1 wanted=$(( MINUTES * 60 / 16 ))
    ph_send "$(jq -cn --arg p "$project" '{startSession: {projectPath: $p, prompt: "Turn 1", agent: "claude", permissionMode: "rules"}}')"
    SESSION="$(ph_await ".event._1.sessionUpdated._0 | select(.projectPath == \"$project\")" | jq -r '.event._1.sessionUpdated._0.id')"
    [[ -n "$SESSION" ]] || ph_fail "the session did not start"
    ph_send "$(jq -cn --arg s "$SESSION" '{watchTimeline: {sessionId: $s, after: null}}')"
    echo "minute,rss_mb,journal_mb,rows" > "$SAMPLES"
    started=$SECONDS
    while (( SECONDS - started < MINUTES * 60 )); do
        poll_status
        case $LAST_STATUS in
        working) worked=1 ;;
        idle)
            if (( worked )); then
                ended=$((ended + 1))
                worked=0
                turn=$((turn + 1))
                ph_send "$(jq -cn --arg s "$SESSION" --arg t "Turn $turn" --arg c "$(uuidgen)" '{sendText: {sessionId: $s, text: $t, clientId: $c}}')"
            fi ;;
        interrupted | errored | done) ph_fail "the session became $LAST_STATUS after $ended turns" ;;
        esac
        if (( SECONDS - started >= next_sample * 60 )); then
            sample "$next_sample"
            next_sample=$((next_sample + 1))
        fi
        kill -0 "$PH_HOST_PID" 2>/dev/null || ph_fail "the host exited"
        sleep 1
    done
    (( ended >= wanted )) || ph_fail "only $ended turns ended in $MINUTES minutes; at least $wanted were due"
    ph_log "PASS real speed: $ended turns ended in $MINUTES minutes"
    cat "$SAMPLES"
}

main() {
    [[ "${OCTOPOD_SOAK:-}" == 1 ]] || { echo "soak: opt-in only: OCTOPOD_SOAK=1 $0" >&2; exit 2; }
    while (( $# )); do
        case $1 in
        --app) PH_APP=$2; shift ;;
        --minutes) MINUTES=$2; shift ;;
        --keep) PH_KEEP=1 ;;
        --real-speed-only) SWIFT=0 ;;
        *) ph_fail "unknown argument $1" ;;
        esac
        shift
    done
    ph_require tmux jq python3 git uuidgen openssl
    [[ -x "$PH_APP" ]] || ph_fail "$PH_APP not found: run swift build, or pass --app"
    if (( SWIFT )); then
        ph_log "1/2 the Swift soaks at full shape"
        OCTOPOD_SOAK=1 swift test --filter 'SoakTests|ClientSoakTests'
    fi
    ph_log "2/2 $MINUTES minutes at real speed"
    real_speed
}

trap ph_cleanup EXIT
trap 'exit 130' INT TERM
main "$@"
