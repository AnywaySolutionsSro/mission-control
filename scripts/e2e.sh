#!/usr/bin/env bash
# End-to-end test of the built app: the headless host (--host-only) with a temporary root,
# a temporary home and a private tmux server, the control socket driven with `nc -U` JSON
# lines, and scripts/fake-agent.py standing in for `claude` and `codex`.
#
# Cases: the installed mc-relay (bridges the control socket, refuses a shell command, and
# its forward mode refuses a listener outside every session and a privileged port), the
# control socket (a snapshot after hello, the configured projects, an unknown session
# refused), a start that leaves none of the terminal engine's files in the host folder, a
# bundle whose Contents/MacOS holds only the app and its two helpers, and sessions over the
# fake agents: a Claude tool use a rule allows, the conversation opened in a terminal on the
# private tmux server and returned, and a Codex turn whose first command the user allows and
# whose second the user denies with a message, with the host restarted in between while the
# turn waits and the session's broker re-attached.
#
# Needs build/Octopod.app (scripts/build-app.sh), tmux, jq, nc, git, curl and python3.
# MC_E2E_APP_DIR=<folder> runs against another folder that holds Octopod, mc-relay and
# octopod-agentd (the debug products: MC_E2E_APP_DIR="$(swift build --show-bin-path)"); the
# bundle case is skipped then.
#
# Never touches ~/Library/Application Support/Octopod (or MissionControl), the real home,
# ~/.claude, ~/.codex or your own tmux servers, and never runs a real agent. The host gets a
# temporary HOME and CFFIXED_USER_HOME, MC_INITIATIVE=off (no brew, npm, pnpm, pip or
# softwareupdate checks), BROWSER, GH_BROWSER, GIT_EDITOR, EDITOR, VISUAL and PAGER set to
# /usr/bin/true, and no CLAUDE_CONFIG_DIR, CODEX_HOME, ZDOTDIR or XDG_CONFIG_HOME. Every
# octopod-agentd started on this run's root is killed on exit.
set -euo pipefail

cd "$(dirname "$0")/.."

readonly BUNDLE_DIR="build/Octopod.app/Contents/MacOS"
readonly APP_DIR="${MC_E2E_APP_DIR:-$BUNDLE_DIR}"
readonly APP_BIN="$APP_DIR/Octopod"
readonly WAIT_SECONDS="${MC_E2E_WAIT:-20}"
readonly MAX_SOCKET_PATH=103
readonly SERVER="mc-e2e-$$"
readonly FIXTURES="Tests/MCHostTests/Fixtures/agentscript"
readonly CLIENT_FEATURES='["notesCards","structuredErrors"]'
work=""
host_pid=""
nc_pid=""
outside_pid=""

log() { printf 'e2e: %s\n' "$*"; }

fail() {
    printf 'e2e: FAIL: %s\n' "$*" >&2
    if [[ -n "$work" ]]; then
        [[ -f "$work/host.err" ]] && { echo "--- host stderr" >&2; tail -n 20 "$work/host.err" >&2; }
        [[ -f "$work/out" ]] && { echo "--- last control lines" >&2; tail -n 10 "$work/out" | cut -c 1-600 >&2; }
        [[ -s "$work/agents.err" ]] && { echo "--- fake agents' stderr" >&2; tail -n 10 "$work/agents.err" >&2; }
        [[ -s "$work/other.log" ]] && { echo "--- other agent calls" >&2; tail -n 10 "$work/other.log" >&2; }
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
        for _ in $(seq 100); do
            kill -0 "$host_pid" 2>/dev/null || break
            sleep 0.1
        done
        kill -KILL "$host_pid" 2>/dev/null || true
        wait "$host_pid" 2>/dev/null || true
        host_pid=""
    fi
}

# The command line of every broker this run started names this run's root. The host may
# spell it without the /private prefix, so only the folder's own name is matched.
brokers_pattern() {
    printf 'octopod-agentd.* --data-root [^ ]*/%s/root ' "$(basename "$work")"
}

# Whether pid $1 is still a broker of this run (a recorded pid may have been reused).
is_our_broker() {
    local args
    args="$(ps -o args= -p "$1" 2>/dev/null)" || return 1
    [[ "$args" == octopod-agentd*" --data-root "*"/$(basename "$work")/root "* ]]
}

# The brokers recorded at each session start ($work/brokers.pids) get SIGTERM, then
# SIGKILL after 3 s. Any broker or fake agent of this run that was never recorded (a
# failure before the record) is matched by this run's folder name: nothing else is.
kill_agents() {
    [[ -n "$work" ]] || return 0
    local pid pids=()
    if [[ -f "$work/brokers.pids" ]]; then
        while read -r pid; do
            is_our_broker "$pid" && pids+=("$pid")
        done < <(sort -u "$work/brokers.pids")
    fi
    for pid in "${pids[@]}"; do kill -TERM "$pid" 2>/dev/null || true; done
    for _ in $(seq 30); do
        local alive=0
        for pid in "${pids[@]}"; do kill -0 "$pid" 2>/dev/null && alive=1; done
        [[ $alive -eq 0 ]] && break
        sleep 0.1
    done
    for pid in "${pids[@]}"; do is_our_broker "$pid" && kill -KILL "$pid" 2>/dev/null; done
    pkill -KILL -f "$(brokers_pattern)" 2>/dev/null || true
    pkill -KILL -f "fake-agent.py --script [^ ]*/$(basename "$work")/" 2>/dev/null || true
}

cleanup() {
    local status=$?
    stop_host
    kill_agents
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

# The host's PATH: the stand-ins, $work/bin (links to tmux and git only), then the system
# folders. No folder that could hold a real `claude` or `codex` is on it.
host_path() {
    printf '%s:%s:/usr/bin:/bin:/usr/sbin:/sbin' "$work/agents" "$work/bin"
}

# Links to this machine's tmux and git, so the host finds them without their folders.
make_tools() {
    mkdir -m 700 "$work/bin"
    ln -s "$(command -v tmux)" "$work/bin/tmux"
    ln -s "$(command -v git)" "$work/bin/git"
}

start_host() {
    : > "$work/host.err"
    env -u CLAUDE_CONFIG_DIR -u CODEX_HOME -u ZDOTDIR -u XDG_CONFIG_HOME \
        PATH="$(host_path)" HOME="$work/home" CFFIXED_USER_HOME="$work/home" \
        BROWSER=/usr/bin/true GH_BROWSER=/usr/bin/true GIT_EDITOR=/usr/bin/true \
        EDITOR=/usr/bin/true VISUAL=/usr/bin/true PAGER=/usr/bin/true \
        MC_HOST_ROOT="$work/root" MC_TMUX_SERVER="$SERVER" MC_INITIATIVE=off \
        "$APP_BIN" --host-only 2>>"$work/host.err" &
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
    send "{\"hello\":{\"protocolVersion\":3,\"features\":$CLIENT_FEATURES}}"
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
        found="$(jq -cR "fromjson? | select($filter)" "$work/out" 2>/dev/null | head -n 1)"
        if [[ -n "$found" ]]; then
            printf '%s\n' "$found"
            return 0
        fi
        sleep 0.1
    done
    return 1
}

# --- fixtures ----------------------------------------------------------------------

# The demo folder is the one project, added explicitly as the user adds one.
write_config() {
    local project=$1
    jq -n --arg claude "$work/agents/claude" --arg codex "$work/agents/codex" \
        --arg tmux "$(command -v tmux)" --arg project "$project" '{
        projectRoots: [$project],
        projectSourceDetails: [{path: $project, kind: "project", depth: 1}],
        explicitProjects: true,
        ntfy: {server: "https://ntfy.sh", topic: "mc-e2e-unused-topic", enabled: false},
        claudePath: $claude,
        codexPath: $codex,
        tmuxPath: $tmux
    }' > "$work/root/config.json"
    chmod 600 "$work/root/config.json"
}

make_project() {
    mkdir -p "$1"
    git -C "$1" init -q
    printf 'e2e fixture\n' > "$1/README.md"
}

# The configured `claude` and `codex`, written by make_agent: the stand-in's header,
# then the case arms of $2 (the TUI and the inventory's probes), then its tail. Started
# with the structured flag ($3), it replays the script named in $work/<agent>.next with
# scripts/fake-agent.py, isolated. As the hand-off's TUI it notes its arguments in
# $work/tui.log and waits to be ended. The inventory's probes are answered and noted in
# $work/probes.log. Anything else is noted in $work/other.log and fails, and the run with it.
make_agent() {
    local name=$1 arms=$2 structured=$3 version=$4
    local python fake
    python="$(command -v python3)"
    fake="$(pwd -P)/scripts/fake-agent.py"
    {
        cat <<EOF
#!/bin/sh
# e2e stand-in for $name: never a real agent.
note() { printf '%s %s\n' "$name" "\$2" >> "$work/\$1.log"; }
for arg in "\$@"; do
    if [ "\$arg" = "--version" ]; then note probes "\$*"; echo "$version"; exit 0; fi
done
case " \$* " in
    *" $structured "*) ;;
EOF
        printf '%s\n' "$arms"
        cat <<EOF
    *) note other "\$*"; exit 1 ;;
esac
script="\$(cat "$work/$name.next")"
exec "$python" -I "$fake" --script "\$script" "\$@" 2>> "$work/agents.err"
EOF
    } > "$work/agents/$name"
    chmod 700 "$work/agents/$name"
}

# The stand-ins' own arms. Claude: the TUI is `claude --resume …`; the inventory asks
# `claude auth status --json`. Codex: the TUI is `codex resume -- …`; the inventory asks
# `codex login status` and `codex debug models` (answered with a failure: the curated
# model list is used).
readonly CLAUDE_ARMS='    *" --resume "*) note tui "$*"; exec /bin/sleep 600 ;;
    " auth status --json ") note probes "$*"; echo '"'"'{"loggedIn":true}'"'"'; exit 0 ;;'
readonly CODEX_ARMS='    " resume "*) note tui "$*"; exec /bin/sleep 600 ;;
    " login status ") note probes "$*"; echo "Logged in using ChatGPT"; exit 0 ;;
    " debug models ") note probes "$*"; exit 1 ;;'

# Fails when a stand-in was started in a way no case expects.
check_no_other_calls() {
    [[ ! -s "$work/other.log" ]] || fail "a stand-in was run unexpectedly: $(sort -u "$work/other.log" | tr '\n' ';')"
}

# A Codex session's whole conversation: the recorded start with a `config/read` that
# trusts no folder (the session runs read-only, as in a folder Codex does not trust), the
# reads after it, and the turn of `codex/approval-decline`. The host is restarted while the
# first command approval waits: the new host re-attaches the broker and reads the thread's
# history (`thread/turns/list`) before the user answers, so that read is answered there,
# with no earlier turn.
codex_script() {
    local config_read="$work/scripts/codex-config-read.part" history="$work/scripts/codex-history.part"
    cat > "$config_read" <<'EOF'
{"expect":{"method":"config/read","params":{"cwd":"${CWD}","includeLayers":true}},"capture":{"id":"id"}}
{"send":{"id":"${id}","result":{"config":{"model":"gpt-6.2-astra"},"origins":{},"layers":[]}}}
EOF
    cat > "$history" <<'EOF'
{"expect":{"method":"thread/turns/list","params":{"threadId":"${SESSION}"}},"capture":{"id":"id"}}
{"send":{"id":"${id}","result":{"data":[],"nextCursor":null,"backwardsCursor":null}}}
EOF
    awk -v part="$config_read" '/"expect":\{"method":"thread\/start"/ { while ((getline line < part) > 0) print line } { print }' \
        "$FIXTURES/codex/handshake.agentscript"
    cat "$FIXTURES/codex/handshake-reads.agentscript"
    awk -v part="$history" '{ print } /"send":\{"id":0,"method":"item\/commandExecution\/requestApproval"/ { while ((getline line < part) > 0) print line }' \
        "$FIXTURES/codex/approval-decline.agentscript"
}

make_agents() {
    mkdir -m 700 "$work/agents" "$work/scripts"
    : > "$work/agents.err"
    make_agent claude "$CLAUDE_ARMS" "--input-format" "2.1.332 (Claude Code)"
    make_agent codex "$CODEX_ARMS" "app-server" "codex-cli 0.172.0"
    cp "$FIXTURES/claude/permission-allow.agentscript" "$work/scripts/claude-rule.agentscript"
    codex_script > "$work/scripts/codex-approvals.agentscript"
    python3 -I scripts/fake-agent.py --self-test "$work/scripts/claude-rule.agentscript" \
        "$work/scripts/codex-approvals.agentscript" > /dev/null || fail "the fake agents' scripts do not replay"
}

# --- relay and control cases --------------------------------------------------------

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
    log "PASS mc-relay bridges the control socket and refuses a shell command"
}

# A free loopback port above 1023.
free_port() {
    python3 -I -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()'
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
    python3 -I -m http.server --bind 127.0.0.1 --directory "$work/projects/demo" "$outside" > /dev/null 2>&1 &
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
    await ".projects._0 // empty | map(.path) | index(\"$work/projects/demo\") != null" > /dev/null \
        || fail "the configured project was not listed"
    send '{"retire":{"sessionId":"e2e-nobody"}}'
    await '.error._0 == "unknown session" or .failure._0.message == "unknown session"' > /dev/null \
        || fail "an unknown session was not refused"
    log "PASS control socket"
}

# The agent inventory probes the configured executables, not a `claude` or `codex` found
# elsewhere, and finds both usable.
case_inventory() {
    local line
    send '{"listAgents":{}}'
    line="$(await ".agentInventory._0 // empty | select(length == 2 and all(.usable))")" \
        || fail "the agent inventory never found both stand-ins usable"
    jq -e --arg dir "$work/agents" '.agentInventory._0 | map(.path) == [$dir + "/claude", $dir + "/codex"]' \
        <<<"$line" > /dev/null || fail "the inventory probed other agents: $line"
    grep -q '^codex --version' "$work/probes.log" || fail "the configured codex was never asked"
    log "PASS the agent inventory asks the configured agents"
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
    programs="$(find "$APP_DIR" -mindepth 1 -maxdepth 1 -exec basename {} \; | LC_ALL=C sort | tr '\n' ' ')"
    [[ "$programs" == "Octopod mc-relay octopod-agentd " ]] \
        || fail "the bundle's Contents/MacOS holds: $programs"
    log "PASS the bundle holds only the app and its helpers"
}

# --- session cases -----------------------------------------------------------------

# A jq filter for the sessionUpdated events of session $1.
session_filter() {
    printf '(.event._1.sessionUpdated._0 // empty | select(.id == "%s"))' "$1"
}

# Starts a session of agent $1 in the demo project, replaying script $2, and prints its id.
start_session() {
    local agent=$1 script=$2 line
    printf '%s\n' "$script" > "$work/$agent.next"
    send "$(jq -cn --arg path "$work/projects/demo" --arg agent "$agent" \
        '{startSession: {projectPath: $path, prompt: "run the check", permissionMode: "rules", agent: $agent}}')"
    line="$(await ".event._1.sessionUpdated._0 | select(.projectPath == \"$work/projects/demo\" and .agent == \"$agent\")")" \
        || fail "no $agent session was started"
    jq -r '.event._1.sessionUpdated._0.id' <<<"$line"
}

# Records the broker of session $1 for kill_agents, once it runs.
record_broker() {
    local pid
    for _ in $(seq $((WAIT_SECONDS * 10))); do
        pid="$(broker_of "$1")"
        if [[ -n "$pid" ]]; then
            printf '%s\n' "$pid" >> "$work/brokers.pids"
            return 0
        fi
        sleep 0.1
    done
    fail "session $1 has no broker"
}

await_status() {
    local id=$1 status=$2
    await "$(session_filter "$id") | select(.status == \"$status\")" > /dev/null \
        || fail "session $id never became $status"
}

# Prints the id of a pending decision of session $1 that is not in $2 (a space-separated
# list), from a snapshot or a decisionCreated event.
await_pending() {
    local id=$1 seen=$2 pick line
    pick="[(.event._1.snapshot.pending // [])[], (.event._1.decisionCreated._0 // empty)]
        | map(select(.sessionId == \"$id\" and .status == \"pending\"
            and ((.id | tostring) as \$d | \"$seen\" | split(\" \") | any(. == \$d) | not)))"
    line="$(await "$pick | select(length > 0)")" || fail "no new pending decision for session $id"
    jq -r "$pick | .[0].id" <<<"$line"
}

await_resolved() {
    local decision=$1 status=$2
    await ".event._1.decisionResolved._0 | select(.id == \"$decision\" and .status == \"$status\")"
}

# The broker of session $1: the pid of the octopod-agentd that runs it on this run's root.
broker_of() {
    brokers_of "$1" | head -n 1
}

brokers_of() {
    pgrep -f "octopod-agentd --session $1 $(brokers_pattern | sed 's/^octopod-agentd\.\* //')" || true
}

# Claude asks to run `echo hi`; the rules allow it, and the turn ends.
case_rule_allow() {
    local id line
    id="$(start_session claude "$work/scripts/claude-rule.agentscript")"
    record_broker "$id"
    line="$(await ".event._1.decisionResolved._0 | select(.sessionId == \"$id\")")" \
        || fail "the rule's decision was never announced"
    jq -e '.event._1.decisionResolved._0 | .status == "allowed" and .decidedBy.rule != null' <<<"$line" > /dev/null \
        || fail "echo hi was not allowed by a rule: $line"
    await_status "$id" idle
    printf '%s\n' "$id" > "$work/claude.session"
    log "PASS a Claude tool use the rules allow"
}

# The Claude session's conversation opens in its TUI on the private tmux server, and
# comes back.
case_terminal() {
    local id name
    id="$(cat "$work/claude.session")"
    send "$(jq -cn --arg id "$id" '{openInTerminal: {sessionId: $id, interrupt: false}}')"
    await "$(session_filter "$id") | select(.drive == \"terminal\")" > /dev/null \
        || fail "the session did not open in a terminal"
    name="$(jq -cR "fromjson? | $(session_filter "$id") | .name" "$work/out" | tail -n 1 | jq -r .)"
    tmux -L "$SERVER" has-session -t "=$name" 2>/dev/null || fail "no window $name on $SERVER"
    grep -q -- "^claude .*--resume " "$work/tui.log" || fail "the terminal did not resume the conversation"
    : > "$work/out"
    send "$(jq -cn --arg id "$id" '{returnFromTerminal: {sessionId: $id}}')"
    await "$(session_filter "$id") | select(.drive == \"structured\")" > /dev/null \
        || fail "the session did not come back from the terminal"
    if tmux -L "$SERVER" has-session -t "=$name" 2>/dev/null; then
        fail "the window $name is still open"
    fi
    log "PASS open in terminal and return"
}

# Codex asks twice. The host is restarted while the first request waits; the broker keeps
# the agent, the new host re-attaches it and shows the request again. The user allows the
# first and denies the second with a message, and the turn ends.
case_codex_restart_and_decide() {
    local id first second broker line
    id="$(start_session codex "$work/scripts/codex-approvals.agentscript")"
    record_broker "$id"
    first="$(await_pending "$id" "")"
    broker="$(broker_of "$id")"

    stop_host
    kill -0 "$broker" 2>/dev/null || fail "the broker ended with the host"
    start_host
    connect
    [[ "$(brokers_of "$id")" == "$broker" ]] \
        || fail "the restarted host did not keep exactly broker $broker: $(brokers_of "$id" | tr '\n' ' ')"
    # The restored session keeps its request, and the decision the user is shown with it.
    [[ "$(await_pending "$id" "")" == "$first" ]] || fail "the restarted host did not keep decision $first"
    log "PASS the host restarted mid-turn and re-attached broker $broker"

    send "$(jq -cn --arg d "$first" '{decide: {id: $d, verdict: "allow"}}')"
    await_resolved "$first" allowed > /dev/null || fail "the user's allow was not recorded"
    second="$(await_pending "$id" "$first")"
    send "$(jq -cn --arg d "$second" '{decide: {id: $d, verdict: "deny", message: "Not today."}}')"
    line="$(await_resolved "$second" denied)" || fail "the user's deny was not recorded"
    jq -e '.event._1.decisionResolved._0.decidedBy.user != null' <<<"$line" > /dev/null \
        || fail "the deny is not the user's: $line"
    grep -q 'Not today\.' <<<"$line" || fail "the deny lost its message: $line"
    await_status "$id" idle
    local resolved
    resolved="$(jq -cR "fromjson? | .event._1.decisionResolved._0 // empty | select(.id == \"$first\")" "$work/out" 2>/dev/null | wc -l | tr -d ' ')"
    [[ "$resolved" == "1" ]] || fail "decision $first was resolved $resolved times"
    log "PASS a Codex command the user allows, and one the user denies with a message"
}

# --- main --------------------------------------------------------------------------

# A warning only: the app may be older than the sources it is meant to test.
warn_if_stale() {
    local newer
    newer="$(find Sources -type f -newer "$APP_BIN" -print -quit)"
    if [[ -n "$newer" ]]; then
        echo "e2e: WARNING: $APP_BIN is older than $newer; build it again" >&2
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
    [[ -x "$APP_DIR/octopod-agentd" && -x "$APP_DIR/mc-relay" ]] || fail "$APP_DIR lacks mc-relay or octopod-agentd"
    warn_if_stale

    local base="${TMPDIR:-/tmp}"
    local created
    created="$(mktemp -d "${base%/}/mc-e2e.XXXXXX")"
    work="$(realpath "$created")"
    [[ "$(basename "$work")" == mc-e2e.* ]] || fail "unexpected temp directory $work"
    local socket="$work/root/control.sock"
    (( ${#socket} <= MAX_SOCKET_PATH )) || fail "temp path too long for a Unix socket: $socket"

    mkdir -m 700 "$work/root" "$work/home"
    make_tools
    mkdir -p "$work/projects"
    make_project "$work/projects/demo"
    make_agents
    write_config "$work/projects/demo"

    start_host
    case_relay
    case_forward
    connect
    case_control
    case_inventory
    check_no_other_calls
    case_no_old_engine_files
    if [[ "$APP_DIR" == "$BUNDLE_DIR" ]]; then
        case_bundle_programs
    else
        log "SKIP the bundle's contents: $APP_DIR is not the bundle"
    fi
    case_rule_allow
    check_no_other_calls
    case_terminal
    check_no_other_calls
    case_codex_restart_and_decide
    check_no_other_calls
    log "PASS no stand-in was run unexpectedly"
    log "PASS"
}

trap cleanup EXIT
trap 'exit 130' INT TERM
main "$@"
