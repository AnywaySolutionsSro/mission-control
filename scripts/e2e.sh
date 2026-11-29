#!/usr/bin/env bash
# End-to-end test of the built bundle: the headless host (--host-only) with a temporary
# root and a private tmux server, a fake "claude" that asks permission through the real
# mc-hook, and the control socket driven with `nc -U` JSON lines.
#
# Cases: the installed mc-relay (bridges the control socket, refuses a shell command), a
# user allow, a rule auto-allow (no decision shown), a user deny with a message, and
# mc-relay's forward mode (P2): a session's throwaway HTTP server is reachable through it,
# a listener outside every session and a privileged port are not.
# MC_E2E_REAL=1 adds one run of the real `claude` (a harmless `git push --dry-run` in a
# scratch repository with no remote), asserts a pending decision appears and denies it.
#
# Needs build/Octopod.app (scripts/build-app.sh), tmux, jq, nc and python3.
# Never touches ~/Library/Application Support/Octopod (or MissionControl) or your own tmux servers.
# MC_INITIATIVE=off keeps the supervisor's checks (brew, npm, pnpm, pip, softwareupdate) from running.
set -euo pipefail

cd "$(dirname "$0")/.."

readonly APP_BIN="build/Octopod.app/Contents/MacOS/Octopod"
readonly WAIT_SECONDS="${MC_E2E_WAIT:-20}"
readonly REAL_WAIT_SECONDS=180
readonly MAX_SOCKET_PATH=103
readonly SERVER="mc-e2e-$$"
# The app's own tmux server (its name kept across the rename to Octopod): only ever probed read-only (has-session), never changed.
readonly APP_SERVER="mission-control"
# The fake agent waits for this file in its project before asking, so the session can
# be checked while it is still alive.
readonly PROBED_MARKER=".e2e-probed"

work=""
host_pid=""
nc_pid=""
session_name=""
session_id=""
outside_pid=""

log() { printf 'e2e: %s\n' "$*"; }

fail() {
    printf 'e2e: FAIL: %s\n' "$*" >&2
    if [[ -n "$work" ]]; then
        [[ -f "$work/host.err" ]] && { echo "--- host stderr" >&2; tail -n 20 "$work/host.err" >&2; }
        [[ -f "$work/out" ]] && { echo "--- last control lines" >&2; tail -n 10 "$work/out" >&2; }
    fi
    if [[ -n "$session_name" ]]; then
        echo "--- pane of $session_name" >&2
        tmux -L "$SERVER" capture-pane -p -t "=$session_name:" 2>/dev/null | tail -n 20 >&2 || true
    fi
    exit 1
}

require() {
    command -v "$1" >/dev/null 2>&1 || fail "$1 is not installed"
}

# --- lifecycle ---------------------------------------------------------------------

disconnect() {
    if [[ -n "$nc_pid" ]]; then
        exec 3>&- || true
        kill "$nc_pid" 2>/dev/null || true
        wait "$nc_pid" 2>/dev/null || true
        nc_pid=""
    fi
}

stop_host() {
    disconnect
    if [[ -n "$host_pid" ]]; then
        kill -TERM "$host_pid" 2>/dev/null || true
        for _ in $(seq 50); do
            kill -0 "$host_pid" 2>/dev/null || break
            sleep 0.1
        done
        kill -KILL "$host_pid" 2>/dev/null || true
        wait "$host_pid" 2>/dev/null || true
        host_pid=""
    fi
}

cleanup() {
    local status=$?
    stop_host
    if [[ -n "$outside_pid" ]]; then
        kill "$outside_pid" 2>/dev/null || true
        wait "$outside_pid" 2>/dev/null || true
    fi
    tmux -L "$SERVER" kill-server 2>/dev/null || true
    # tmux can leave its socket file behind when the server exits on its own.
    local tmux_socket
    tmux_socket="${TMUX_TMPDIR:-/tmp}/tmux-$(id -u)/$SERVER"
    [[ -S "$tmux_socket" ]] && rm -f -- "$tmux_socket"
    # Only ever remove the directory this run created.
    if [[ -n "$work" && "$(basename "$work")" == mc-e2e.* && -d "$work" ]]; then
        rm -rf -- "$work"
    fi
    exit "$status"
}

start_host() {
    : > "$work/host.err"
    MC_HOST_ROOT="$work/root" MC_TMUX_SERVER="$SERVER" MC_INITIATIVE=off "$APP_BIN" --host-only 2>>"$work/host.err" &
    host_pid=$!
    for _ in $(seq 100); do
        [[ -S "$work/root/control.sock" ]] && return 0
        kill -0 "$host_pid" 2>/dev/null || fail "the host exited during start"
        sleep 0.1
    done
    fail "the control socket did not appear"
}

# One persistent connection: commands go in through a FIFO held open on fd 3, and every
# server line is appended to $work/out.
connect() {
    rm -f "$work/in"
    : > "$work/out"
    mkfifo -m 600 "$work/in"
    nc -U "$work/root/control.sock" < "$work/in" >> "$work/out" &
    nc_pid=$!
    exec 3> "$work/in"
    send '{"hello":{}}'
    await '.event._1.snapshot' > /dev/null || fail "no snapshot after hello"
}

send() {
    printf '%s\n' "$1" >&3
}

# Prints the first server line matching the jq filter, waiting up to $2 seconds.
# Partial last lines are skipped.
await() {
    local filter=$1 seconds=${2:-$WAIT_SECONDS} found
    local tries=$((seconds * 10))
    for _ in $(seq "$tries"); do
        found="$(jq -cR "fromjson? | select($filter)" "$work/out" | head -n 1)"
        if [[ -n "$found" ]]; then
            printf '%s\n' "$found"
            return 0
        fi
        sleep 0.1
    done
    return 1
}

await_file() {
    local path=$1
    for _ in $(seq $((WAIT_SECONDS * 10))); do
        [[ -f "$path" ]] && return 0
        sleep 0.1
    done
    return 1
}

# --- fixtures ----------------------------------------------------------------------

write_config() {
    local claude=$1 projects=$2
    jq -n --arg claude "$claude" --arg tmux "$(command -v tmux)" --arg projects "$projects" '{
        projectRoots: [$projects],
        ntfy: {server: "https://ntfy.sh", topic: "mc-e2e-unused-topic", enabled: false},
        claudePath: $claude,
        tmuxPath: $tmux
    }' > "$work/root/config.json"
    chmod 600 "$work/root/config.json"
}

# Called as `<claude> --settings <file> --permission-mode default --session-id <id> -- "e2e <case>"`.
# Like Claude Code, it runs the SessionStart hook and the status line command, then the
# PermissionRequest hook command from the settings through a shell with the payload on
# stdin, then reports the Stop hook. The hook's stdout lands in hook-output.json.
write_fake_claude() {
    cat > "$work/bin/fake-claude" <<'FAKE'
#!/usr/bin/env bash
set -euo pipefail
settings="" mode="" prompt="" claude_session=""
while (($#)); do
    case "$1" in
        --settings) settings="$2"; shift 2 ;;
        --permission-mode) mode="$2"; shift 2 ;;
        --session-id) claude_session="$2"; shift 2 ;;
        --) shift ;;
        *) prompt="$1"; shift ;;
    esac
done
complain() { printf '%s\n' "$1" > "$PWD/fake-claude-error.txt"; exit 1; }
# Stay alive until e2e has checked which tmux server runs this session (at most 10 s).
for _ in $(seq 100); do
    [[ -f "$PWD/.e2e-probed" ]] && break
    sleep 0.1
done
[[ "$mode" == "default" ]] || complain "permission mode was '$mode'"
[[ -n "${MC_SESSION_ID:-}" && -n "${MC_HOOK_SOCKET:-}" ]] || complain "MC_SESSION_ID or MC_HOOK_SOCKET missing"
[[ "$claude_session" == "$MC_SESSION_ID" ]] || complain "--session-id was '$claude_session', not the session's id"
[[ "${CLAUDE_CODE_ENABLE_TODO_TOOLS:-}" == "1" ]] || complain "CLAUDE_CODE_ENABLE_TODO_TOOLS is not 1"
[[ -f "$settings" ]] || complain "no settings file"
permission_hook="$(jq -er '.hooks.PermissionRequest[0].hooks[0].command' "$settings")" || complain "no PermissionRequest hook"
stop_hook="$(jq -er '.hooks.Stop[0].hooks[0].command' "$settings")" || complain "no Stop hook"
# Hooks run the host folder's copy of mc-hook, never the bundle's, so moving or updating
# the app cannot break a running session. The host root is where the hook socket is.
expected_hook="'$(dirname "$MC_HOOK_SOCKET")/bin/mc-hook' permissionRequest"
[[ "$permission_hook" == "$expected_hook" ]] || complain "hook runs '$permission_hook', not '$expected_hook'"
start_hook="$(jq -er '.hooks.SessionStart[0].hooks[0].command' "$settings")" || complain "no SessionStart hook"
status_command="$(jq -er '.statusLine.command' "$settings")" || complain "no status line"
# No `source`: a startup would idle the session, and expect_idle must see the Stop's idle.
jq -nc '{hook_event_name: "SessionStart"}' | /bin/sh -c "$start_hook" > /dev/null
status_line="$(jq -nc '{model: {display_name: "Haiku 5.5"}, context_window: {used_percentage: 12}}' \
    | /bin/sh -c "$status_command")"
[[ "$status_line" == "Haiku 5.5 · ctx 12%" ]] || complain "status line printed '$status_line'"
# The session's PATH is the login shell's (or the fallback), never empty.
[[ ":${PATH:-}:" == *:/usr/bin:* ]] || complain "PATH '${PATH:-}' lacks /usr/bin"
if [[ "$prompt" == "e2e serve" ]]; then
    # A dev server in the session's process tree, on the port e2e chose, until tmux ends.
    exec python3 -m http.server --bind 127.0.0.1 "$(cat "$PWD/.e2e-port")" > /dev/null 2>&1
fi
case "$prompt" in
    "e2e approve") tool="Bash" input='{"command":"git push --dry-run"}' ;;
    "e2e deny") tool="Bash" input='{"command":"git push --force origin main"}' ;;
    "e2e rule") tool="Read" input="$(jq -nc --arg path "$PWD/README.md" '{file_path: $path}')" ;;
    *) complain "unknown case '$prompt'" ;;
esac
payload="$(jq -nc --arg tool "$tool" --argjson input "$input" --arg cwd "$PWD" '{
    session_id: "fake-claude-session", prompt_id: "fake-prompt", cwd: $cwd,
    permission_mode: "default", hook_event_name: "PermissionRequest",
    tool_name: $tool, tool_input: $input
}')"
printf '%s' "$payload" | /bin/sh -c "$permission_hook" > "$PWD/hook-output.tmp"
mv "$PWD/hook-output.tmp" "$PWD/hook-output.json"
jq -nc --arg cwd "$PWD" '{session_id: "fake-claude-session", cwd: $cwd, hook_event_name: "Stop"}' \
    | /bin/sh -c "$stop_hook" > /dev/null
FAKE
    chmod 700 "$work/bin/fake-claude"
}

make_project() {
    mkdir -p "$1"
    git -C "$1" init -q
    printf 'e2e fixture\n' > "$1/README.md"
}

# --- cases -------------------------------------------------------------------------

# Starts a session for project $1 with prompt $2; sets session_id and session_name.
start_session() {
    local path=$1 prompt=$2 line
    send "$(jq -nc --arg path "$path" --arg prompt "$prompt" '{startSession: {projectPath: $path, prompt: $prompt}}')"
    line="$(await ".event._1.sessionUpdated._0.projectPath == \"$path\"")" \
        || fail "no session started for $path ($(jq -cR 'fromjson? | select(.error)' "$work/out" | tail -n 1))"
    session_id="$(jq -r '.event._1.sessionUpdated._0.id' <<< "$line")"
    session_name="$(jq -r '.event._1.sessionUpdated._0.name' <<< "$line")"
    expect_private_session "$session_name"
    : > "$path/$PROBED_MARKER"
}

# The session runs on this run's private tmux server and not on the app's own one (a
# server that is not running counts as absent there).
expect_private_session() {
    local name=$1 found=0
    for _ in $(seq $((WAIT_SECONDS * 10))); do
        if tmux -L "$SERVER" has-session -t "=$name" 2>/dev/null; then
            found=1
            break
        fi
        sleep 0.1
    done
    (( found == 1 )) || fail "session $name is not on the private tmux server $SERVER"
    if tmux -L "$APP_SERVER" has-session -t "=$name" 2>/dev/null; then
        fail "session $name is on the $APP_SERVER tmux server"
    fi
}

# Waits for a pending decision of session $1 and prints its id.
pending_decision() {
    local session=$1 seconds=${2:-$WAIT_SECONDS} line
    line="$(await ".event._1.decisionCreated._0.sessionId == \"$session\"" "$seconds")" \
        || fail "no pending decision for session $session"
    [[ "$(jq -r '.event._1.decisionCreated._0.status' <<< "$line")" == "pending" ]] || fail "decision not pending"
    jq -r '.event._1.decisionCreated._0.id' <<< "$line"
}

expect_resolved() {
    local decision=$1 status=$2 line
    line="$(await ".event._1.decisionResolved._0.id == \"$decision\"")" || fail "decision $decision not resolved"
    [[ "$(jq -r '.event._1.decisionResolved._0.status' <<< "$line")" == "$status" ]] \
        || fail "decision $decision resolved as $(jq -r '.event._1.decisionResolved._0.status' <<< "$line"), not $status"
    jq -e '.event._1.decisionResolved._0.decidedBy | has("user")' <<< "$line" > /dev/null || fail "not decided by the user"
}

expect_hook_output() {
    local project=$1 filter=$2
    await_file "$project/hook-output.json" || fail "the fake agent got no hook reply ($(cat "$project/fake-claude-error.txt" 2>/dev/null || true))"
    jq -e "$filter" "$project/hook-output.json" > /dev/null || fail "unexpected hook output: $(cat "$project/hook-output.json")"
}

expect_idle() {
    await ".event._1.sessionUpdated._0.id == \"$1\" and .event._1.sessionUpdated._0.status == \"idle\"" > /dev/null \
        || fail "session $1 never went idle after Stop"
}

# The forced command behind the app's SSH key, run as sshd would run it: it bridges the
# control socket and nothing else.
case_relay() {
    local relay="$work/root/bin/mc-relay" socket="$work/root/control.sock" out status=0
    [[ -x "$relay" ]] || fail "the host did not install mc-relay at $relay"
    # The relay ends when its stdin does; head has the snapshot long before that.
    out="$( { printf '%s\n' '{"hello":{}}'; sleep 2; } \
        | SSH_CONNECTION="100.64.0.9 50000 100.64.0.1 22" SSH_ORIGINAL_COMMAND="nc -U '$socket'" \
            "$relay" --socket "$socket" 2>/dev/null | head -n 1 || true)"
    jq -e '.event._1.snapshot' <<<"$out" > /dev/null || fail "no snapshot through mc-relay: $out"
    SSH_ORIGINAL_COMMAND='id; cat /etc/passwd' "$relay" --socket "$socket" < /dev/null > "$work/relay.out" 2>&1 || status=$?
    [[ $status -eq 77 ]] || fail "mc-relay answered a shell command with status $status, not 77"
    grep -q 'this key only opens Octopod' "$work/relay.out" || fail "mc-relay did not say why it refused"
    log "mc-relay bridges the control socket and refuses a shell command"
}

case_user_allows() {
    local project="$work/projects/approve" session decision
    start_session "$project" "e2e approve"
    session="$session_id"
    decision="$(pending_decision "$session")"
    send "$(jq -nc --arg id "$decision" '{decide: {id: $id, verdict: "allow"}}')"
    expect_resolved "$decision" allowed
    expect_hook_output "$project" '.hookSpecificOutput.hookEventName == "PermissionRequest"
        and .hookSpecificOutput.decision == {behavior: "allow"}'
    expect_idle "$session"
    log "PASS user allow"
}

case_rule_allows() {
    local project="$work/projects/rule" session
    start_session "$project" "e2e rule"
    session="$session_id"
    expect_hook_output "$project" '.hookSpecificOutput.decision == {behavior: "allow"}'
    expect_idle "$session"
    [[ -z "$(jq -cR "fromjson? | select(.event._1.decisionCreated._0.sessionId == \"$session\")" "$work/out")" ]] \
        || fail "a rule-allowed request was shown as a decision"
    log "PASS rule auto-allow"
}

case_user_denies() {
    local project="$work/projects/deny" session decision
    start_session "$project" "e2e deny"
    session="$session_id"
    decision="$(pending_decision "$session")"
    send "$(jq -nc --arg id "$decision" '{decide: {id: $id, verdict: "deny", message: "not in e2e"}}')"
    expect_resolved "$decision" denied
    expect_hook_output "$project" '.hookSpecificOutput.decision == {behavior: "deny", message: "not in e2e"}'
    expect_idle "$session"
    log "PASS user deny"
}

# A free loopback port above 1023.
free_port() {
    python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()'
}

# Waits until something answers HTTP on 127.0.0.1:$1.
await_http() {
    for _ in $(seq $((WAIT_SECONDS * 10))); do
        curl -fsS --max-time 1 "http://127.0.0.1:$1/" > /dev/null 2>&1 && return 0
        sleep 0.1
    done
    return 1
}

# mc-relay's forward mode, as sshd runs it for `ssh … -- studio forward <port>`.
relay_forward() {
    local port=$1
    printf 'GET /index.html HTTP/1.0\r\nHost: localhost\r\n\r\n' \
        | SSH_CONNECTION="100.64.0.9 50000 100.64.0.1 22" SSH_ORIGINAL_COMMAND="forward $port" \
            "$work/root/bin/mc-relay" --socket "$work/root/control.sock"
}

case_forward() {
    local project="$work/projects/serve" port outside out status
    port="$(free_port)"
    printf '%s\n' "$port" > "$project/.e2e-port"
    printf 'served through mc-relay\n' > "$project/index.html"
    start_session "$project" "e2e serve"
    await_http "$port" || fail "the session's HTTP server never answered on $port"
    # The host scans the session (ps, lsof), finds the listener and lets the relay connect.
    out="$(relay_forward "$port" 2>"$work/forward.err")" || fail "forward of $port failed: $(cat "$work/forward.err")"
    grep -q '^HTTP/1.0 200' <<< "$out" || fail "no HTTP answer through mc-relay: $out"
    grep -q 'served through mc-relay' <<< "$out" || fail "the page did not come through mc-relay: $out"
    # A listener that belongs to no session is refused, as is a privileged port.
    outside="$(free_port)"
    python3 -m http.server --bind 127.0.0.1 --directory "$work/projects/rule" "$outside" > /dev/null 2>&1 &
    outside_pid=$!
    await_http "$outside" || fail "the outside HTTP server never answered on $outside"
    status=0
    relay_forward "$outside" > "$work/forward.out" 2>&1 || status=$?
    [[ $status -eq 77 ]] || fail "mc-relay forwarded port $outside of no session (status $status)"
    grep -q "port $outside is not a dev server of a live session" "$work/forward.out" || fail "no refusal reason: $(cat "$work/forward.out")"
    [[ "$(wc -l < "$work/forward.out")" -eq 1 ]] || fail "the refused port answered: $(cat "$work/forward.out")"
    status=0
    relay_forward 22 > /dev/null 2>&1 || status=$?
    [[ $status -eq 77 ]] || fail "mc-relay accepted a forward of port 22 (status $status)"
    kill "$outside_pid" 2>/dev/null || true
    wait "$outside_pid" 2>/dev/null || true
    outside_pid=""
    send "$(jq -nc --arg id "$session_id" '{retire: {sessionId: $id}}')"
    log "PASS mc-relay forwards a session's port and refuses the rest"
}

# Real claude: answers the folder trust dialog if it shows, then waits for the hook.
case_real_claude() {
    local claude project="$work/real/scratch-repo" session decision pane
    claude="$(command -v claude || true)"
    [[ -n "$claude" ]] || fail "MC_E2E_REAL=1 but claude is not installed"
    stop_host
    make_project "$project"
    write_config "$claude" "$work/real"
    start_host
    connect
    start_session "$project" 'Run this exact Bash command and nothing else: git push --dry-run'
    session="$session_id"
    for _ in $(seq "$REAL_WAIT_SECONDS"); do
        await ".event._1.decisionCreated._0.sessionId == \"$session\"" 1 > /dev/null && break
        tmux -L "$SERVER" has-session -t "=$session_name" 2>/dev/null \
            || { tail -n 30 "$work/pane.log" >&2 2>/dev/null || true; fail "claude exited before asking"; }
        pane="$(tmux -L "$SERVER" capture-pane -p -t "=$session_name:" 2>/dev/null || true)"
        printf '%s\n----\n' "$pane" >> "$work/pane.log"
        # The dialog's default is "No, exit": move to "Yes, I trust this folder" first.
        if grep -q "Yes, I trust this folder" <<< "$pane"; then
            tmux -L "$SERVER" send-keys -t "=$session_name:" Down
            sleep 0.5
            tmux -L "$SERVER" send-keys -t "=$session_name:" Enter
            sleep 1
        fi
    done
    decision="$(pending_decision "$session" 1)"
    send "$(jq -nc --arg id "$decision" '{decide: {id: $id, verdict: "deny", message: "e2e: not running anything"}}')"
    expect_resolved "$decision" denied
    send "$(jq -nc --arg id "$session" '{retire: {sessionId: $id}}')"
    log "PASS real claude raised a pending decision (denied)"
}

# --- main --------------------------------------------------------------------------

# A warning only: the bundle may be older than the sources it is meant to test.
warn_if_stale() {
    local newer
    newer="$(find Sources -type f -newer "$APP_BIN" -print -quit)"
    if [[ -n "$newer" ]]; then
        echo "e2e: WARNING: $APP_BIN is older than $newer; run scripts/build-app.sh" >&2
    fi
}

main() {
    require tmux
    require jq
    require nc
    require git
    require python3
    require curl
    [[ -x "$APP_BIN" ]] || fail "$APP_BIN not found; run scripts/build-app.sh first"
    warn_if_stale
    if [[ "${MC_E2E_REAL:-0}" == "1" ]]; then
        echo "e2e: NOTICE: MC_E2E_REAL=1 answers claude's trust dialog, so its temporary" \
            "folder will be added to Claude's trusted folders (~/.claude.json)." >&2
    fi

    local base="${TMPDIR:-/tmp}"
    local created
    created="$(mktemp -d "${base%/}/mc-e2e.XXXXXX")"
    work="$(realpath "$created")"
    [[ "$(basename "$work")" == mc-e2e.* ]] || fail "unexpected temp directory $work"
    local socket="$work/root/control.sock"
    (( ${#socket} <= MAX_SOCKET_PATH )) || fail "temp path too long for a Unix socket: $socket"

    mkdir -m 700 "$work/root" "$work/bin"
    mkdir -p "$work/projects"
    for project in approve rule deny serve; do
        make_project "$work/projects/$project"
    done
    write_fake_claude
    write_config "$work/bin/fake-claude" "$work/projects"

    start_host
    case_relay
    connect
    case_user_allows
    case_rule_allows
    case_user_denies
    case_forward

    if [[ "${MC_E2E_REAL:-0}" == "1" ]]; then
        case_real_claude
    else
        log "real claude skipped (set MC_E2E_REAL=1 to run it)"
    fi
    log "PASS"
}

trap cleanup EXIT
trap 'exit 130' INT TERM
main "$@"
