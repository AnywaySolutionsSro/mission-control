# shellcheck shell=bash
# What scripts/terminal-parity.sh and scripts/soak.sh share: a headless host on a temporary
# root, with its own HOME, a private tmux server and fake agents, and a client whose every
# line goes through mc-relay, as the MacBook's does.
#
# Isolation (binding, docs/technical/testing.md):
# - a temporary root, HOME and CFFIXED_USER_HOME; a private tmux server `mc-<name>-$$`;
# - MC_INITIATIVE=off; BROWSER, EDITOR, VISUAL, PAGER, GIT_EDITOR and GH_BROWSER are
#   /usr/bin/true; CLAUDE_CONFIG_DIR, CODEX_HOME, ZDOTDIR and XDG_CONFIG_HOME are unset;
# - the config names the fake `claude` and `codex`, and PATH holds only the fakes and the
#   system's folders, so the host never finds the real ones (its agent inventory searches
#   PATH and ~/.local/bin, /opt/homebrew/bin, /usr/local/bin; ph_init refuses to run when
#   one of those holds a `claude` or `codex`);
# - every process started is killed at the end: the host, the relay, and every broker and
#   agent, all of which carry the run's own folder in their arguments.
# Never touches `-L mission-control`, ~/.claude, ~/.codex or the app's data folder.
#
# The caller sets PH_NAME (a short word) and PH_APP (the Octopod executable), then calls
# ph_init, and `trap ph_cleanup EXIT`.

readonly PH_MAX_SOCKET_PATH=103
readonly PH_WAIT_SECONDS="${PH_WAIT_SECONDS:-30}"
PH_WORK=""
PH_ROOT=""
PH_SERVER=""
PH_HOST_PID=""
PH_RELAY_PID=""
PH_RELAY_SERIAL=0

ph_log() { printf '%s: %s\n' "$PH_NAME" "$*"; }

ph_fail() {
    printf '%s: FAIL: %s\n' "$PH_NAME" "$*" >&2
    if [[ -n "$PH_WORK" ]]; then
        [[ -f "$PH_WORK/host.err" ]] && { echo "--- host stderr" >&2; tail -n 20 "$PH_WORK/host.err" >&2; }
        [[ -f "$PH_WORK/out" ]] && { echo "--- last lines from the relay" >&2; tail -n 10 "$PH_WORK/out" >&2; }
    fi
    exit 1
}

ph_require() {
    local tool
    for tool in "$@"; do
        command -v "$tool" >/dev/null 2>&1 || ph_fail "$tool is not installed"
    done
}

# The run's folder: root (0700), home, projects, bin; and the private tmux server's name.
ph_init() {
    local base="${TMPDIR:-/tmp}" created
    created="$(mktemp -d "${base%/}/mc-$PH_NAME.XXXXXX")"
    PH_WORK="$(realpath "$created")"
    [[ "$(basename "$PH_WORK")" == mc-"$PH_NAME".* ]] || ph_fail "unexpected temp directory $PH_WORK"
    PH_ROOT="$PH_WORK/root"
    PH_SERVER="mc-$PH_NAME-$$"
    mkdir -m 700 "$PH_ROOT" "$PH_WORK/home" "$PH_WORK/bin"
    mkdir -p "$PH_WORK/projects"
    local dir
    for dir in /opt/homebrew/bin /usr/local/bin /usr/bin /bin /usr/sbin /sbin; do
        [[ -e "$dir/claude" || -e "$dir/codex" ]] && ph_fail "$dir holds a real claude or codex, which the host would find"
    done
    local socket="$PH_ROOT/control.sock"
    (( ${#socket} <= PH_MAX_SOCKET_PATH )) || ph_fail "temp path too long for a Unix socket: $socket"
}

# Runs "$@" in the isolated environment. PATH holds the fakes and the system's folders
# only: the host's agent inventory searches PATH (and the login shell's, which keeps it), so
# an inherited PATH would lead it to the user's real `claude` and `codex`.
ph_isolated() {
    env -u CLAUDE_CONFIG_DIR -u CODEX_HOME -u ZDOTDIR -u XDG_CONFIG_HOME \
        PATH="$PH_WORK/bin:/usr/bin:/bin:/usr/sbin:/sbin" \
        HOME="$PH_WORK/home" CFFIXED_USER_HOME="$PH_WORK/home" \
        BROWSER=/usr/bin/true GH_BROWSER=/usr/bin/true GIT_EDITOR=/usr/bin/true \
        EDITOR=/usr/bin/true VISUAL=/usr/bin/true PAGER=/usr/bin/true \
        MC_HOST_ROOT="$PH_ROOT" MC_TMUX_SERVER="$PH_SERVER" MC_INITIATIVE=off \
        "$@"
}

# A git project the sessions run in.
ph_project() {
    local path="$PH_WORK/projects/$1"
    mkdir -p "$path"
    git -C "$path" init -q
    printf 'parity fixture\n' > "$path/README.md"
    printf '%s\n' "$path"
}

# The host's config: the project $1 as its one explicit project, the fake agents by path,
# the real tmux, notifications off.
ph_write_config() {
    jq -n --arg claude "$PH_WORK/bin/claude" --arg codex "$PH_WORK/bin/codex" --arg tmux "$(command -v tmux)" \
        --arg project "$1" '{
        projectRoots: [$project], projectSourceDetails: [{path: $project, kind: "project", depth: 1}],
        explicitProjects: true,
        ntfy: {server: "https://ntfy.sh", topic: "mc-parity-unused-topic", enabled: false},
        claudePath: $claude, codexPath: $codex, tmuxPath: $tmux
    }' > "$PH_ROOT/config.json"
    chmod 600 "$PH_ROOT/config.json"
}

# Makes `$PH_WORK/bin/<claude|codex>` replay the agentscript $2 with scripts/fake-agent.py
# when a session runs it (its working directory is a project of the run). Anything else
# the host runs (the inventory's version, sign-in and model probes) gets a version or
# nothing. Each session run's exit status is appended to $PH_WORK/agent-exits: 2 (a
# malformed script), 3 (the host wrote a line the script did not expect) and 4 (input
# closed early) mean the case did not play as written.
ph_fake_agent() {
    local name=$1 script=$2 version
    [[ "$name" == claude ]] && version="2.1.332 (Claude Code)" || version="codex-cli 0.172.0"
    cat > "$PH_WORK/bin/$name" <<EOF
#!/bin/sh
case " \$* " in *" --version "*) echo '$version'; exit 0 ;; esac
case "\$PWD/" in '$PH_WORK/projects/'*) ;; *) exit 0 ;; esac
/usr/bin/python3 -I '$PWD/scripts/fake-agent.py' --script '$script' "\$@" 2>>'$PH_WORK/agent.err'
status=\$?
echo "$name \$status" >> '$PH_WORK/agent-exits'
exit \$status
EOF
    chmod 700 "$PH_WORK/bin/$name"
}

# --- the host ----------------------------------------------------------------------

ph_start_host() {
    local app=${1:-$PH_APP}
    : >> "$PH_WORK/host.err"
    rm -f "$PH_ROOT/control.sock"
    ph_isolated "$app" --host-only 2>>"$PH_WORK/host.err" &
    PH_HOST_PID=$!
    for _ in $(seq 300); do
        [[ -S "$PH_ROOT/control.sock" ]] && return 0
        kill -0 "$PH_HOST_PID" 2>/dev/null || ph_fail "the host exited during start"
        sleep 0.1
    done
    ph_fail "the control socket did not appear"
}

# Quits the host as the app quits (SIGTERM): brokers and agents run on.
ph_stop_host() {
    ph_disconnect
    [[ -n "$PH_HOST_PID" ]] || return 0
    kill -TERM "$PH_HOST_PID" 2>/dev/null || true
    for _ in $(seq 100); do
        kill -0 "$PH_HOST_PID" 2>/dev/null || break
        sleep 0.1
    done
    kill -KILL "$PH_HOST_PID" 2>/dev/null || true
    wait "$PH_HOST_PID" 2>/dev/null || true
    PH_HOST_PID=""
}

# The host dies without a word (SIGKILL).
ph_kill_host() {
    ph_disconnect
    [[ -n "$PH_HOST_PID" ]] || return 0
    kill -KILL "$PH_HOST_PID" 2>/dev/null || true
    wait "$PH_HOST_PID" 2>/dev/null || true
    PH_HOST_PID=""
}

# --- the client, through mc-relay ---------------------------------------------------

# One connection through the installed mc-relay, run as sshd runs it for the MacBook's key.
# Lines go in through a FIFO held open on fd 3; every line out is appended to $PH_WORK/out.
ph_connect() {
    local relay="$PH_ROOT/bin/mc-relay"
    [[ -x "$relay" ]] || ph_fail "the host did not install mc-relay at $relay"
    PH_RELAY_SERIAL=$((PH_RELAY_SERIAL + 1))
    rm -f "$PH_WORK/in"
    mkfifo -m 600 "$PH_WORK/in"
    SSH_CONNECTION="100.64.0.9 50000 100.64.0.1 22" SSH_ORIGINAL_COMMAND="nc -U '$PH_ROOT/control.sock'" \
        "$relay" --socket "$PH_ROOT/control.sock" < "$PH_WORK/in" >> "$PH_WORK/out" 2>>"$PH_WORK/relay.err" &
    PH_RELAY_PID=$!
    exec 3> "$PH_WORK/in"
    ph_send "{\"hello\":{\"cursor\":null,\"features\":$(ph_features)}}"
    ph_await '.event._1.snapshot' > /dev/null || ph_fail "no snapshot through mc-relay"
}

# What the client announces: the MacBook's features, timeline appends among them.
ph_features() {
    printf '%s' "${PH_FEATURES:-[\"timelineAppend\"]}"
}

# The link drops: the relay goes away mid-stream.
ph_disconnect() {
    [[ -n "$PH_RELAY_PID" ]] || return 0
    exec 3>&- || true
    kill "$PH_RELAY_PID" 2>/dev/null || true
    wait "$PH_RELAY_PID" 2>/dev/null || true
    PH_RELAY_PID=""
}

ph_send() {
    printf '%s\n' "$1" >&3
}

# Prints the first line out matching the jq filter, waiting up to $2 seconds.
ph_await() {
    local filter=$1 seconds=${2:-$PH_WAIT_SECONDS} found
    for _ in $(seq $((seconds * 10))); do
        found="$(jq -cR "fromjson? | select($filter)" "$PH_WORK/out" 2>/dev/null | head -n 1)"
        if [[ -n "$found" ]]; then
            printf '%s\n' "$found"
            return 0
        fi
        sleep 0.1
    done
    return 1
}

# Prints how many lines out match the jq filter.
ph_count() {
    jq -cR "fromjson? | select($1)" "$PH_WORK/out" 2>/dev/null | wc -l | tr -d ' '
}

# The conversation as the client holds it, from every timeline message received so far:
# rows by id in the order they first came, a reset starting over, appends applied. Times
# and durations are left out, and the ids of the user's messages (made fresh by each run) are numbered,
# so two runs of one script compare byte for byte.
ph_timeline_dump() {
    local session=$1
    jq -cR --arg s "$session" 'fromjson? | select(.timeline.sessionId == $s or .timelineAppend.sessionId == $s)' "$PH_WORK/out" \
        | jq -s -S '
            reduce .[] as $m ({order: [], rows: {}};
                if $m.timeline then
                    (if $m.timeline.reset then {order: [], rows: {}} else . end) as $base
                    | reduce $m.timeline.items[] as $i ($base;
                        (if .rows[$i.id] == null then .order += [$i.id] else . end) | .rows[$i.id] = $i)
                else
                    .rows[$m.timelineAppend.itemId].kind.text += $m.timelineAppend.text
                end)
            | [.order[] as $id | .rows[$id] | del(.at) | del(.kind.toolCall.durationMs?)]
            | [foreach .[] as $r (0; if $r.kind.kind == "userMessage" then . + 1 else . end;
                if $r.kind.kind == "userMessage" then $r + {id: "user-\(.)"} else $r end)]'
}

# Every process this run started: the relay, the host, then whatever still names the run's
# folder (brokers by --data-root, agents by the fake's path), TERM then KILL.
ph_cleanup() {
    local status=${1:-$?}
    ph_disconnect
    ph_kill_host
    if [[ -n "$PH_WORK" ]]; then
        pkill -TERM -f -- "$PH_WORK/" 2>/dev/null || true
        sleep 0.5
        pkill -KILL -f -- "$PH_WORK/" 2>/dev/null || true
    fi
    [[ -n "$PH_SERVER" ]] && tmux -L "$PH_SERVER" kill-server 2>/dev/null || true
    local tmux_socket
    tmux_socket="${TMUX_TMPDIR:-/tmp}/tmux-$(id -u)/$PH_SERVER"
    [[ -n "$PH_SERVER" && -S "$tmux_socket" ]] && rm -f -- "$tmux_socket"
    # Only ever the folder this run made.
    if [[ -n "$PH_WORK" && "$(basename "$PH_WORK")" == mc-"$PH_NAME".* && -d "$PH_WORK" && -z "${PH_KEEP:-}" ]]; then
        rm -rf -- "$PH_WORK"
    fi
    exit "$status"
}
