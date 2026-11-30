#!/usr/bin/env bash
# Terminal-parity acceptance (spec §7a; workflows in docs/notes/terminal-parity-workflows.md).
#
# Each case runs twice on a fresh temporary root: a control run, and the run with its
# disruption (a quit host, a SIGKILL, a dropped link, a crash). Both drive the headless host
# (`--host-only`) through mc-relay, exactly as the MacBook does, with scripts/fake-agent.py
# as `claude` and `codex` replaying the case's agentscript. The final timeline dumps of the
# two runs must be the same byte for byte, and no row, message or decision may be lost or
# doubled (`lost == 0 && duplicated == 0`).
#
# Usage:
#   scripts/terminal-parity.sh [--app PATH] [--second-app PATH] [--workflow N]... [--keep]
#   OCTOPOD_LIVE=1 scripts/terminal-parity.sh --live --host <studio>        (sums before)
#   OCTOPOD_LIVE=1 scripts/terminal-parity.sh --live-after --host <studio>  (compare after)
#
# --app: the Octopod executable (default .build/debug/Octopod, a `swift build` product; the
#   installed check uses build/Octopod.app/Contents/MacOS/Octopod).
# --second-app: a second build's executable, for workflow 5 (replacing the bundle).
# Workflow 8 (a tiny disk image as the data volume) is not automated yet and is skipped.
# Cases that need something not given are listed as SKIP with the reason; they never pass.
#
# Isolation: scripts/parity-lib.sh (temp root, HOME, private tmux server, MC_INITIATIVE=off,
# no browser or editor, the agents' config variables unset, every process killed at the end).
# The live mode only runs with OCTOPOD_LIVE=1. It records the md5 of the Studio's global
# agent configs before the owner's live run and fails when they differ after; it never
# edits them.
set -euo pipefail

cd "$(dirname "$0")/.."
PH_NAME=parity
PH_APP=.build/debug/Octopod
# shellcheck source=scripts/parity-lib.sh
source scripts/parity-lib.sh

readonly FIXTURES="$PWD/Tests/MCHostTests/Fixtures/agentscript"
readonly QUIET_SECONDS="${PARITY_QUIET_SECONDS:-3}"
readonly APPROVAL_WAIT="${PARITY_APPROVAL_WAIT:-600}"
SECOND_APP=""
LIVE=0
STUDIO=""
KEEP=""
CASES=""
PROJECT=""
SESSION=""
WORKFLOWS=()
PASSED=()
SKIPPED=()
FAILED=()
FAILURES=0

# --- one run -------------------------------------------------------------------------

# A copy of fixture $1 with `delayMs` $2 on every `send` after the first user message, so a
# disruption lands mid-turn. Prints the copy's path.
slowed() {
    local fixture=$1 delay=$2 copy
    copy="$CASES/$(basename "$fixture" .agentscript)-slow-$delay.agentscript"
    python3 -I - "$fixture" "$delay" > "$copy" <<'PY'
import json, sys
seen_user = False
for raw in open(sys.argv[1], encoding="utf-8"):
    step = json.loads(raw)
    if seen_user and "send" in step:
        step["delayMs"] = int(sys.argv[2])
    if step.get("expect", {}).get("type") == "user":
        seen_user = True
    print(json.dumps(step, separators=(",", ":")))
PY
    printf '%s\n' "$copy"
}

# The session's status as the host last reported it.
status_of() {
    jq -rR --arg s "$1" 'fromjson? | .event._1.sessionUpdated._0 // empty | select(.id == $s) | .status' "$PH_WORK/out" \
        | tail -n 1
}

# Waits until the session is no longer working and no line has come from the relay for
# QUIET_SECONDS (at most $1 seconds): a slowed agent pauses between lines while it works.
settle() {
    local limit=${1:-60} size last=-1 still=0
    for _ in $(seq $((limit * 10))); do
        size="$(wc -c < "$PH_WORK/out" | tr -d ' ')"
        if [[ -n "$SESSION" && "$(status_of "$SESSION")" == working ]]; then
            still=0
        elif [[ "$size" == "$last" ]]; then
            still=$((still + 1))
            (( still >= QUIET_SECONDS * 10 )) && return 0
        else
            still=0
            last=$size
        fi
        sleep 0.1
    done
}

# Starts a session of agent $1 with prompt $2 in the run's project; prints its id. The host
# takes a start prompt of two words or more; a one-word one is the session's first message.
start_session() {
    local agent=$1 prompt=$2 project=$PROJECT start=$2 id
    [[ "$prompt" == *" "* ]] || start=""
    ph_send "$(jq -cn --arg p "$project" --arg t "$start" --arg a "$agent" \
        '{startSession: {projectPath: $p, prompt: (if $t == "" then null else $t end), agent: $a, permissionMode: "rules"}}')"
    id="$(ph_await ".event._1.sessionUpdated._0 | select(.projectPath == \"$project\")" \
        | jq -r '.event._1.sessionUpdated._0.id' | head -n 1)"
    [[ -n "$start" ]] || send_text "$id" "$prompt"
    printf '%s\n' "$id"
}

watch() {
    ph_send "$(jq -cn --arg s "$1" '{watchTimeline: {sessionId: $s, after: null}}')"
}

# The id of the first pending decision of session $1.
pending_decision() {
    ph_await ".event._1.decisionCreated._0 | select(.sessionId == \"$1\" and .status == \"pending\")" \
        | jq -r '.event._1.decisionCreated._0.id'
}

# Answers decision $1. An approval carries a presence proof signed by the run's key, as the
# MacBook's does after Touch ID: the host refuses a remote approval of a request the rules
# flag, or one "for this session", without it.
decide() {
    local id=$1 verdict=$2 message=${3:-} scope=${4:-once} mode=${5:-} proof=null record
    if [[ $verdict == allow ]]; then
        record="$(ph_await ".event._1.decisionCreated._0 | select(.id == \"$id\")" | jq -c '.event._1.decisionCreated._0')"
        [[ -n "$record" ]] || ph_fail "no decision $id to approve"
        proof="$(ph_approval_proof "$record" "$scope" "$mode")"
    fi
    ph_send "$(jq -cn --arg i "$id" --arg v "$verdict" --arg m "$message" --arg s "$scope" --arg w "$mode" \
        --argjson p "$proof" \
        '{decide: {id: $i, verdict: $v, message: (if $m == "" then null else $m end), scope: $s,
          switchMode: (if $w == "" then null else $w end), proof: $p}}')"
}

# The id of the $2-th distinct decision created for session $1 (1-based).
next_pending() {
    local n=$2 id
    for _ in $(seq $((PH_WAIT_SECONDS * 10))); do
        id="$(jq -rR --arg s "$1" 'fromjson? | .event._1.decisionCreated._0 // empty | select(.sessionId == $s) | .id' \
            "$PH_WORK/out" | awk '!seen[$0]++' | sed -n "${n}p")"
        [[ -n "$id" ]] && { printf '%s\n' "$id"; return 0; }
        sleep 0.1
    done
    return 1
}

send_text() {
    local session=$1 text=$2 client=${3:-$(uuidgen)}
    ph_send "$(jq -cn --arg s "$session" --arg t "$text" --arg c "$client" '{sendText: {sessionId: $s, text: $t, clientId: $c}}')"
}

# Runs one case once: a fresh root, the fake agent, the host, the client; then the case's
# body ($3, with $4 = "control" or "disrupted"); then the timeline dump into $2. The agent
# replays $5, or $6 when the host resumes its conversation.
run_once() {
    local agent=$1 dump=$2 body=$3 mode=$4 script=$5 resumed=${6:-$5}
    # A subshell: its own root, and its own cleanup however it ends.
    trap ph_cleanup EXIT
    ph_init
    # The host learns its projects when it starts.
    PROJECT="$(ph_project demo)"
    ph_write_config "$PROJECT"
    ph_fake_agent "$agent" "$script" "$resumed"
    ph_fake_agent "$([[ $agent == claude ]] && echo codex || echo claude)" "$FIXTURES/claude/handshake.agentscript"
    ph_start_host
    ph_connect
    "$body" "$mode" "$agent"
    settle 120
    ph_check_no_other_calls
    ph_timeline_dump "$SESSION" > "$dump"
    ph_disconnect
    ph_stop_host
    end_agents
    count_messages > "$dump.counts"
    [[ -n "$KEEP" ]] || rm -rf -- "$PH_WORK"
}

# Ends the run's brokers, which close their agents' input: a stand-in whose script still
# expected a line then exits 4, one that is done exits 0. Waits until every process that
# names the run's folder is gone, so `agent-exits` is complete.
end_agents() {
    local folder
    folder="$(basename "$PH_WORK")"
    # The brokers only: each stops its agent gracefully, and the stand-in notes how it ended.
    pkill -TERM -f -- "octopod-agentd.*$folder/" 2>/dev/null || true
    for _ in $(seq 100); do
        pgrep -f -- "$folder/" > /dev/null || return 0
        sleep 0.1
    done
    pkill -KILL -f -- "$folder/" 2>/dev/null || true
}

# What the run's agents read and decided: every user message the agents read, by text and
# count (a doubled message shows here, whatever the timeline shows); the stand-ins' exit
# statuses, read after they ended; and how many decisions were resolved allowed and denied.
# The two runs must agree.
count_messages() {
    jq -rR 'fromjson? | select(.type == "user") | .message.content
        | if type == "string" then . else tojson end' "$PH_WORK/agent-in.log" 2>/dev/null \
        | sort | uniq -c | sed 's/^ */user-line /'
    sort "$PH_WORK/agent-exits" 2>/dev/null | sed 's/^/agent-exit /'
    jq -rR 'fromjson? | .event._1.decisionResolved._0 // empty | "\(.id) \(.status)"' "$PH_WORK/out" | sort -u \
        | awk '{ n[$2]++ } END { for (s in n) print "decisions-" s, n[s] }' | sort
}

# lost: rows of the control run missing from the other; duplicated: rows the other holds
# twice (by text) or that the control run does not have.
compare() {
    local control=$1 run=$2 lost duplicated
    lost="$(jq -n --slurpfile a "$control" --slurpfile b "$run" '[$a[0][] | select(. as $r | $b[0] | index([$r]) | not)] | length')"
    duplicated="$(jq -n --slurpfile a "$control" --slurpfile b "$run" \
        '([$b[0][] | tojson] | group_by(.) | map(select(length > 1)) | length) + ([$b[0][] | select(. as $r | $a[0] | index([$r]) | not)] | length)')"
    printf 'lost=%s duplicated=%s rows=%s\n' "$lost" "$duplicated" "$(jq length "$control")"
    # An empty control run proves nothing, nor does a fake agent that left its script.
    if grep -Eq 'agent-exit [a-z]+ [234]$' "$control.counts" "$run.counts"; then
        printf 'a fake agent left its script (exit 2, 3 or 4): %s\n' "$(grep -Eh 'agent-exit' "$control.counts" "$run.counts" | tr '\n' ' ')"
        return 1
    fi
    [[ "$(jq length "$control")" -gt 0 && "$lost" == 0 && "$duplicated" == 0 ]] && cmp -s "$control" "$run" \
        && cmp -s "$control.counts" "$run.counts"
}

# A case: its name, agent, agentscript, body, and the agentscript of a resumed agent (if
# not the same). Runs control and disrupted, and records it.
case_run() {
    local name=$1 agent=$2 script=$3 body=$4 resumed=${5:-$3} out
    [[ -f "$script" ]] || { SKIPPED+=("$name: no agentscript $script"); return 0; }
    out="$(mktemp -d "$CASES/dumps.XXXXXX")"
    if (run_once "$agent" "$out/control.json" "$body" control "$script" "$resumed") \
        && (run_once "$agent" "$out/disrupted.json" "$body" disrupted "$script" "$resumed") \
        && compare "$out/control.json" "$out/disrupted.json"; then
        PASSED+=("$name")
        ph_log "PASS $name"
    else
        FAILED+=("$name (dumps in $out)")
        ph_log "FAIL $name"
        return 0
    fi
    [[ -n "$KEEP" ]] || rm -rf -- "$out"
}

skip() { SKIPPED+=("$1: $2"); ph_log "SKIP $1: $2"; }

# --- case bodies ($1: control | disrupted, $2: agent) -------------------------------------

body_prompt() {
    SESSION="$(start_session "$2" "Reply with the word hi")"
    watch "$SESSION"
}

body_reply_while_working() {
    SESSION="$(start_session "$2" "first")"
    watch "$SESSION"
    send_text "$SESSION" "also this"
}

# The fixture's agent asks to run a command and waits; the user interrupts instead.
body_interrupt() {
    body_prompt "$@"
    pending_decision "$SESSION" > /dev/null || true
    ph_send "$(jq -cn --arg s "$SESSION" '{interrupt: {sessionId: $s}}')"
}

body_resend() {
    body_prompt "$@"
    settle 30
    send_text "$SESSION" "Reply with the word hi"
}

body_approve() {
    SESSION="$(start_session "$2" "Run echo hi")"
    watch "$SESSION"
    decide "$(pending_decision "$SESSION")" allow
}

body_approve_session() {
    SESSION="$(start_session "$2" "Run echo hi")"
    watch "$SESSION"
    decide "$(pending_decision "$SESSION")" allow "" session
}

body_deny_note() {
    SESSION="$(start_session "$2" "Run echo hi")"
    watch "$SESSION"
    decide "$(pending_decision "$SESSION")" deny "not now"
}

# The fixture's question: "Which color?", answered with its first option, blue.
body_question() {
    SESSION="$(start_session "$2" "Ask me something")"
    watch "$SESSION"
    local id
    id="$(pending_decision "$SESSION")"
    ph_send "$(jq -cn --arg i "$id" '{answerQuestion: {id: $i, answers: [{selected: [0]}]}}')"
}

# The fixture asks to leave plan mode twice: the first plan is approved, continuing in
# `acceptEdits`; the second is denied.
body_plan() {
    SESSION="$(start_session "$2" "Plan it")"
    watch "$SESSION"
    decide "$(pending_decision "$SESSION")" allow "" once acceptEdits
    decide "$(next_pending "$SESSION" 2)" deny
}

# After one turn: the mode goes to plan, the model to Haiku, then to the default model at
# high effort; a passthrough slash command and a message with an @ mention follow.
body_settings() {
    body_prompt "$@"
    settle 30
    ph_send "$(jq -cn --arg s "$SESSION" '{setSessionMode: {sessionId: $s, mode: "plan"}}')"
    settle 30
    ph_send "$(jq -cn --arg s "$SESSION" '{setSessionModel: {sessionId: $s, model: "haiku", effort: null}}')"
    settle 30
    ph_send "$(jq -cn --arg s "$SESSION" '{setSessionModel: {sessionId: $s, model: "default", effort: "high"}}')"
    settle 30
    send_text "$SESSION" "/example-skill now"
    settle 30
    ph_send "$(jq -cn --arg s "$SESSION" --arg c "$(uuidgen)" \
        '{sendText: {sessionId: $s, text: "look at @README.md", clientId: $c,
          mentions: [{kind: "file", name: "README.md", path: "README.md"}]}}')"
}

body_compact() {
    SESSION="$(start_session "$2" "/compact keep the API")"
    watch "$SESSION"
}

body_approval_waits() {
    SESSION="$(start_session "$2" "Run echo hi")"
    watch "$SESSION"
    local id
    id="$(pending_decision "$SESSION")"
    [[ $1 == disrupted ]] && sleep "$APPROVAL_WAIT"
    decide "$id" allow
}

# Workflow 4: the host quits mid-turn (SIGTERM) and starts again.
body_quit_mid_turn() {
    body_prompt "$@"
    if [[ $1 == disrupted ]]; then
        ph_await '.timeline.items[]? | select(.kind.kind == "assistantText")' > /dev/null || true
        ph_stop_host
        ph_start_host
        ph_connect
        watch "$SESSION"
    fi
}

# Workflow 4: SIGKILL with an approval open; start again; approve.
body_kill_with_approval() {
    SESSION="$(start_session "$2" "Run echo hi")"
    watch "$SESSION"
    local id
    id="$(pending_decision "$SESSION")"
    if [[ $1 == disrupted ]]; then
        ph_kill_host
        ph_start_host
        ph_connect
        watch "$SESSION"
        id="$(pending_decision "$SESSION")"
    fi
    decide "$id" allow
}

# Workflow 5: a second build replaces the first while a turn runs.
body_replace_bundle() {
    body_prompt "$@"
    if [[ $1 == disrupted ]]; then
        ph_await '.timeline.items[]? | select(.kind.kind == "assistantText")' > /dev/null || true
        ph_stop_host
        ph_start_host "$SECOND_APP"
        ph_connect
        watch "$SESSION"
    fi
}

# Workflow 6: the link drops three times mid-stream; a message sent while it is down is
# sent again on return under the same id, and taken once.
# inject.agentscript, slowed: "first", then "also this" while the reply streams. In the
# disrupted run the link drops three times first, and "also this" is sent, the link
# dropped, and sent again under the same id: the agent must read it once.
body_link_drops() {
    local client
    client="$(uuidgen)"
    SESSION="$(start_session "$2" "first")"
    watch "$SESSION"
    if [[ $1 == control ]]; then
        send_text "$SESSION" "also this" "$client"
        return 0
    fi
    for _ in 1 2 3; do
        sleep 1
        ph_disconnect
        sleep 1
        ph_connect
        ph_send "$(jq -cn --arg s "$SESSION" '{watchTimeline: {sessionId: $s, after: null}}')"
    done
    send_text "$SESSION" "also this" "$client"
    ph_disconnect
    ph_connect
    watch "$SESSION"
    send_text "$SESSION" "also this" "$client"
}

body_crash_resume() {
    body_prompt "$@"
    settle 30
    ph_send "$(jq -cn --arg s "$SESSION" '{resumeSession: {sessionId: $s}}')"
}

body_end_session() {
    body_prompt "$@"
    settle 30
    ph_send "$(jq -cn --arg s "$SESSION" '{retire: {sessionId: $s}}')"
}

# --- workflows ---------------------------------------------------------------------------

# Fixture $1 with "echo hi" replaced by a command the host's rules do not allow by themselves
# (the recorded fixtures ask for `echo hi`, which the rules allow), so the user is asked.
asking() {
    local fixture=$1 copy
    copy="$CASES/$(basename "$fixture" .agentscript)-asking.agentscript"
    sed 's/echo hi/npm publish/g' "$fixture" > "$copy"
    printf '%s\n' "$copy"
}

# turn.agentscript's handshake and turn, then what workflow 3 asks of the agent: the mode
# set to plan, the model set to haiku, then to the default model and high effort, a
# passthrough slash command and a message with an @ mention, each answered.
settings_script() {
    local copy="$CASES/turn-settings.agentscript"
    python3 -I - "$1" > "$copy" <<'PY'
import json, sys
steps = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8")]
S = "${SESSION}"
def request(subtype, **fields):
    request = {"subtype": subtype}
    request.update(fields)
    return [{"expect": {"type": "control_request", "request": request}, "capture": {"r": "request_id"}},
            {"send": {"type": "control_response", "response": {"subtype": "success", "request_id": "${r}", "response": {}}}}]
def turn(content):
    return [{"expect": {"type": "user", "message": {"role": "user", "content": content}}},
            {"send": {"type": "system", "subtype": "init", "cwd": "${CWD}", "session_id": S, "mcp_servers": [],
                      "model": "claude-opus-5-5", "permissionMode": "plan", "apiKeySource": "none",
                      "claude_code_version": "2.1.332"}},
            {"send": {"type": "result", "subtype": "success", "is_error": False, "result": "ok", "session_id": S,
                      "total_cost_usd": 0.01, "stop_reason": "end_turn"}}]
out = steps[1:]
out += request("set_permission_mode", mode="plan")
out += request("set_model", model="haiku")
out += request("set_model", model="default")
out += request("apply_flag_settings")
out += turn("/example-skill now")
out += turn("look at @README.md")
for step in out:
    print(json.dumps(step, separators=(",", ":")))
PY
    printf '%s\n' "$copy"
}

# plan.agentscript with a reply before its result. The recorded plan turn shows nothing in
# the timeline (its two plans are approval cards), and an empty control run proves nothing.
plan_with_reply() {
    local copy="$CASES/plan-reply.agentscript"
    python3 -I - "$1" > "$copy" <<'PY'
import json, sys
steps = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8")]
reply = {"send": {"type": "assistant", "message": {"model": "claude-opus-5-5", "id": "msg_p1", "type": "message",
        "role": "assistant", "content": [{"type": "text", "text": "planned"}]}, "parent_tool_use_id": None,
        "session_id": "${SESSION}", "uuid": "00000000-0000-4000-8000-0000000000d1"}}
for step in steps:
    if step.get("send", {}).get("type") == "result":
        print(json.dumps(reply, separators=(",", ":")))
    print(json.dumps(step, separators=(",", ":")))
PY
    printf '%s\n' "$copy"
}

# turn.agentscript's handshake alone: the resumed agent after a crash, which the host
# starts with `--resume` and which then waits for the user.
handshake_only() {
    local copy="$CASES/turn-resumed.agentscript"
    sed -n 1,3p "$1" > "$copy"
    printf '%s\n' "$copy"
}

# turn.agentscript whose agent is killed (SIGKILL) right after the message, mid-turn.
crashing() {
    local copy="$CASES/turn-crash.agentscript"
    python3 -I - "$1" > "$copy" <<'PY'
import json, sys
for line in open(sys.argv[1], encoding="utf-8"):
    step = json.loads(line)
    print(json.dumps(step, separators=(",", ":")))
    if step.get("expect", {}).get("type") == "user":
        print(json.dumps({"signal": 9}))
        break
PY
    printf '%s\n' "$copy"
}

workflow() {
    local n=$1 c="$FIXTURES/claude" fragment="a driver-level fragment, not a whole session: covered by the Swift suites"
    case $n in
    1)
        case_run "1 start with a prompt; reply" claude "$c/turn.agentscript" body_prompt
        case_run "1 reply while working" claude "$c/inject.agentscript" body_reply_while_working
        case_run "1 interrupt" claude "$(asking "$c/interrupt.agentscript")" body_interrupt
        case_run "1 resend from history" claude "$(twice "$c/turn.agentscript")" body_resend ;;
    2)
        case_run "2 approve" claude "$(asking "$c/permission-allow.agentscript")" body_approve
        case_run "2 deny with a note" claude "$(asking "$c/permission-deny.agentscript")" body_deny_note
        case_run "2 approve for the session" claude "$(asking "$c/permission-allow.agentscript")" body_approve_session
        case_run "2 answer a question" claude "$c/question.agentscript" body_question
        case_run "2 approve a plan" claude "$(plan_with_reply "$c/plan.agentscript")" body_plan
        case_run "2 an approval that waits" claude "$(asking "$c/permission-allow.agentscript")" body_approval_waits ;;
    3)
        case_run "3 compact" claude "$c/compact.agentscript" body_compact
        skip "3 a background task ends by itself" "codex/background.agentscript is $fragment"
        case_run "3 cycle the mode; model and effort; a slash command; an @ mention" claude \
            "$(settings_script "$c/turn.agentscript")" body_settings ;;
    4)
        case_run "4 quit the host mid-turn" claude "$(slowed "$c/turn.agentscript" 1500)" body_quit_mid_turn
        case_run "4 kill -9 with an approval open" claude "$(asking "$c/permission-allow.agentscript")" body_kill_with_approval ;;
    5)
        if [[ -n "$SECOND_APP" ]]; then
            case_run "5 replace the app bundle mid-turn" claude "$(slowed "$c/turn.agentscript" 1500)" body_replace_bundle
        else
            skip "5 replace the app bundle" "requires bundle: pass --second-app (a second build's executable)"
        fi ;;
    6) case_run "6 three link drops; send while disconnected" claude "$(slowed "$c/inject.agentscript" 1500)" body_link_drops ;;
    7)
        case_run "7 the agent crashes; resume" claude "$(crashing "$c/turn.agentscript")" body_crash_resume \
            "$(handshake_only "$c/turn.agentscript")"
        skip "7 logged out; sign in; continue" "codex/login.agentscript is $fragment"
        skip "7 a rate limit; continue after" "no agentscript of a rejected rate limit yet" ;;
    8)
        skip "8 fill the journal's volume" "requires a tiny disk image for the data root; not automated yet" ;;
    9)
        skip "9 rewind" "claude/rewind.agentscript is $fragment"
        skip "9 fork" "codex/fork.agentscript is $fragment"
        case_run "9 end the session" claude "$c/turn.agentscript" body_end_session
        skip "9 open in terminal, type in the TUI, return; resume a saved conversation" \
            "requires a fake TUI for the terminal hand-off" ;;
    *) ph_fail "no workflow $n" ;;
    esac
}

# Fixture $1 with its turn played twice: the handshake once, then every later step again.
twice() {
    local fixture=$1 copy
    copy="$CASES/$(basename "$fixture" .agentscript)-twice.agentscript"
    python3 -I - "$fixture" > "$copy" <<'PY'
import json, sys
steps = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8")]
turn = next(i for i, s in enumerate(steps) if s.get("expect", {}).get("type") == "user")
for step in steps + steps[turn:]:
    print(json.dumps(step, separators=(",", ":")))
PY
    printf '%s\n' "$copy"
}

# --- live ------------------------------------------------------------------------------

# Workflows 1-4, 6 and 9 from this MacBook against the Studio's real CLIs (Haiku, and a
# read-only Codex turn) in a scratch project. The owner runs them by hand in the installed
# app; this checks that they changed none of the global agent configs:
#   OCTOPOD_LIVE=1 scripts/terminal-parity.sh --live --host <studio>        (before)
#   OCTOPOD_LIVE=1 scripts/terminal-parity.sh --live-after --host <studio>  (after)
# The first writes the md5 of the Studio's ~/.claude/settings.json and ~/.codex/config.toml
# to a file; the second compares and fails on any difference. ~/.claude.json is left out:
# the CLI itself rewrites it on every run (its project list and counters).
readonly LIVE_FILES='.claude/settings.json .codex/config.toml'

studio_sums() {
    # The remote command is fixed text; the host name is checked in live().
    # shellcheck disable=SC2016
    ssh -- "$STUDIO" 'for f in '"$LIVE_FILES"'; do if [ -e "$HOME/$f" ]; then printf "%s " "$f"; md5 -q "$HOME/$f"; else echo "$f missing"; fi; done'
}

live() {
    [[ "${OCTOPOD_LIVE:-}" == 1 ]] || ph_fail "--live needs OCTOPOD_LIVE=1"
    [[ "$STUDIO" =~ ^[A-Za-z0-9][A-Za-z0-9._@-]*$ ]] || ph_fail "--live needs --host <studio> (a plain host name)"
    local sums="${TMPDIR:-/tmp}/octopod-live-sums-$STUDIO" now
    now="$(studio_sums)" || ph_fail "could not read the Studio's config sums"
    if (( LIVE == 1 )); then
        printf '%s\n' "$now" > "$sums"
        ph_log "live: before: $(tr '\n' ' ' < "$sums")(saved in $sums)"
        ph_log "live: now run workflows 1-4, 6 and 9 by hand (docs/notes/terminal-parity-workflows.md), then --live-after"
        return 0
    fi
    [[ -f "$sums" ]] || ph_fail "no sums from before: run --live first"
    if [[ "$now" != "$(cat "$sums")" ]]; then
        ph_fail "the Studio's agent configs changed: before $(tr '\n' ' ' < "$sums"), after $(tr '\n' ' ' <<<"$now")"
    fi
    ph_log "live: PASS: the Studio's agent configs are unchanged"
}

# --- main ------------------------------------------------------------------------------

parse() {
    while (( $# )); do
        case $1 in
        --app) PH_APP=$2; shift ;;
        --second-app) SECOND_APP=$2; shift ;;
        --workflow) WORKFLOWS+=("$2"); shift ;;
        --live) LIVE=1 ;;
        --live-after) LIVE=2 ;;
        --host) STUDIO=$2; shift ;;
        --keep) KEEP=1; PH_KEEP=1 ;;
        *) ph_fail "unknown argument $1" ;;
        esac
        shift
    done
    (( ${#WORKFLOWS[@]} )) || WORKFLOWS=(1 2 3 4 5 6 7 8 9)
}

main() {
    parse "$@"
    if (( LIVE )); then
        live
        return 0
    fi
    ph_require tmux jq python3 git uuidgen openssl
    [[ -x "$PH_APP" ]] || ph_fail "$PH_APP not found: run swift build, or pass --app"
    CASES="$(realpath "$(mktemp -d "${TMPDIR:-/tmp}/mc-parity-cases.XXXXXX")")"
    local n
    for n in "${WORKFLOWS[@]}"; do workflow "$n"; done
    ph_log "passed ${#PASSED[@]}, skipped ${#SKIPPED[@]}, failed ${#FAILED[@]}"
    local line
    for line in "${SKIPPED[@]+"${SKIPPED[@]}"}"; do ph_log "skipped: $line"; done
    for line in "${FAILED[@]+"${FAILED[@]}"}"; do ph_log "failed: $line"; done
    if (( ${#FAILED[@]} )); then
        FAILURES=${#FAILED[@]}
        ph_log "FAILED: ${#FAILED[@]} case(s); their dumps are kept in $CASES"
        exit 1
    fi
}

# The cases' scratch folder goes with the run (kept with --keep); each run's own root is
# cleaned by its subshell.
finish() {
    local status=$?
    # However the script ends, a failed case makes it fail.
    (( FAILURES == 0 )) || (( status != 0 )) || status=1
    if [[ -n "$CASES" && "$(basename "$CASES")" == mc-parity-cases.* && -z "$KEEP" && $FAILURES == 0 ]]; then
        rm -rf -- "$CASES"
    fi
    ph_cleanup "$status"
}

trap finish EXIT
trap 'exit 130' INT TERM
main "$@"
