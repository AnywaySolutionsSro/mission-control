#!/usr/bin/env bash
# End-to-end test of the built bundle: the headless host (--host-only) with a temporary
# root and a private tmux server, and the control socket driven with `nc -U` JSON lines.
# No agent runs: sessions are driven through the agents' structured protocols, which the
# Swift suites cover with scripted agents.
#
# Cases: the installed mc-relay (bridges the control socket, refuses a shell command, and
# its forward mode refuses a listener outside every session and a privileged port), the
# control socket (a snapshot after hello, the configured projects, an unknown session
# refused), a start that leaves none of the terminal engine's files in the host folder, and
# a bundle whose Contents/MacOS holds only the app and its two helpers.
#
# Needs build/Octopod.app (scripts/build-app.sh), tmux, jq, nc and python3.
# Never touches ~/Library/Application Support/Octopod (or MissionControl) or your own tmux servers.
# MC_INITIATIVE=off keeps the supervisor's checks (brew, npm, pnpm, pip, softwareupdate) from running.
set -euo pipefail

cd "$(dirname "$0")/.."

readonly APP_BIN="build/Octopod.app/Contents/MacOS/Octopod"
readonly WAIT_SECONDS="${MC_E2E_WAIT:-20}"
readonly MAX_SOCKET_PATH=103
readonly SERVER="mc-e2e-$$"
work=""
host_pid=""
nc_pid=""
outside_pid=""

log() { printf 'e2e: %s\n' "$*"; }

fail() {
    printf 'e2e: FAIL: %s\n' "$*" >&2
    if [[ -n "$work" ]]; then
        [[ -f "$work/host.err" ]] && { echo "--- host stderr" >&2; tail -n 20 "$work/host.err" >&2; }
        [[ -f "$work/out" ]] && { echo "--- last control lines" >&2; tail -n 10 "$work/out" >&2; }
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

make_project() {
    mkdir -p "$1"
    git -C "$1" init -q
    printf 'e2e fixture\n' > "$1/README.md"
}

# --- cases -------------------------------------------------------------------------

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

# A listener that belongs to no session is refused, as is a privileged port.
case_forward() {
    local outside status
    outside="$(free_port)"
    python3 -m http.server --bind 127.0.0.1 --directory "$work/projects/demo" "$outside" > /dev/null 2>&1 &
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
    log "PASS mc-relay refuses a port of no session and a privileged port"
}

# The control socket answers: the configured project, and an unknown session refused.
case_control() {
    send '{"listProjects":{}}'
    await ".projects._0 | map(.path) | index(\"$work/projects/demo\") != null" > /dev/null \
        || fail "the configured project was not listed"
    send '{"retire":{"sessionId":"e2e-nobody"}}'
    await '.error._0 == "unknown session" or .failure._0.message == "unknown session"' > /dev/null \
        || fail "an unknown session was not refused"
    log "PASS control socket"
}

# The host folder has none of the terminal engine's files after a start.
case_no_old_engine_files() {
    local name
    for name in settings hook.sock bin/mc-hook; do
        [[ ! -e "$work/root/$name" ]] || fail "the host folder has the terminal engine's $name"
    done
    log "PASS no terminal-engine files in the host folder"
}

# The bundle ships the app, mc-relay and octopod-agentd, and nothing else.
case_bundle_programs() {
    local programs
    programs="$(find "$(dirname "$APP_BIN")" -mindepth 1 -maxdepth 1 -exec basename {} \; | LC_ALL=C sort | tr '\n' ' ')"
    [[ "$programs" == "Octopod mc-relay octopod-agentd " ]] \
        || fail "the bundle's Contents/MacOS holds: $programs"
    log "PASS the bundle holds only the app and its helpers"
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

    local base="${TMPDIR:-/tmp}"
    local created
    created="$(mktemp -d "${base%/}/mc-e2e.XXXXXX")"
    work="$(realpath "$created")"
    [[ "$(basename "$work")" == mc-e2e.* ]] || fail "unexpected temp directory $work"
    local socket="$work/root/control.sock"
    (( ${#socket} <= MAX_SOCKET_PATH )) || fail "temp path too long for a Unix socket: $socket"

    mkdir -m 700 "$work/root"
    mkdir -p "$work/projects"
    make_project "$work/projects/demo"
    # A path that does not exist: no agent may ever run in this test.
    write_config "$work/no-agent/claude" "$work/projects"

    start_host
    case_relay
    case_forward
    connect
    case_control
    case_no_old_engine_files
    case_bundle_programs
    log "PASS"
}

trap cleanup EXIT
trap 'exit 130' INT TERM
main "$@"
