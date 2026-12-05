# shellcheck shell=bash
# What scripts/terminal-parity.sh and scripts/soak.sh share: a headless host on a temporary
# root, with its own HOME, a private tmux server and fake agents, and a client whose every
# line goes through mc-relay, as the MacBook's does.
#
# Isolation (binding, docs/technical/testing.md):
# - a temporary root, HOME and CFFIXED_USER_HOME; a private tmux server `mc-<name>-$$`;
# - MC_INITIATIVE=off; BROWSER, EDITOR, VISUAL, PAGER, GIT_EDITOR and GH_BROWSER are
#   /usr/bin/true; CLAUDE_CONFIG_DIR, CODEX_HOME, ZDOTDIR and XDG_CONFIG_HOME are unset;
# - the config names the stand-in `claude` and `codex`; PATH holds the stand-ins, links to
#   tmux and git and the system folders. The host's inventory also searches its well-known
#   folders (~/.local/bin under the temporary home, /opt/homebrew/bin, /usr/local/bin):
#   ph_init refuses to run when any of those, or a system folder, holds a `claude` or `codex`;
# - the host is started with an argument naming the run's folder (`mc-run:<folder>`), so a
#   host whose script was killed can still be found; ph_init refuses to start while one
#   of an earlier run is alive;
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
PH_PRESENCE=""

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
    mkdir -m 700 "$PH_ROOT" "$PH_WORK/home" "$PH_WORK/bin" "$PH_WORK/tools"
    mkdir -p "$PH_WORK/projects"
    # The host finds an agent at its configured path only; for one the config names none,
    # it searches its well-known folders (`AgentInventory.wellKnownDirectories`:
    # ~/.local/bin, /opt/homebrew/bin, /usr/local/bin) and PATH. Its ~ is the temporary
    # home, which holds no agent; the absolute well-known folders and the system folders on
    # its PATH must not either.
    local dir
    for dir in "$PH_WORK/home/.local/bin" /opt/homebrew/bin /usr/local/bin /usr/bin /bin /usr/sbin /sbin; do
        [[ -e "$dir/claude" || -e "$dir/codex" ]] && ph_fail "$dir holds a real claude or codex, which the host would find"
    done
    ph_refuse_stale_hosts
    # Links to this machine's tmux and git, so the host finds them without their folders.
    ln -s "$(command -v tmux)" "$PH_WORK/tools/tmux"
    ln -s "$(command -v git)" "$PH_WORK/tools/git"
    ph_presence_key
    local socket="$PH_ROOT/control.sock"
    (( ${#socket} <= PH_MAX_SOCKET_PATH )) || ph_fail "temp path too long for a Unix socket: $socket"
}

# Runs "$@" in the isolated environment. PATH holds the stand-ins ($PH_WORK/bin), links to
# tmux and git ($PH_WORK/tools) and the system's folders: no folder that could hold a real
# `claude` or `codex` (no Homebrew folder, no ~/.local/bin), as in scripts/e2e.sh.
# It `exec`s, so call it in the background (`ph_isolated … &`): `$!` is then the program
# itself, not a subshell, and a signal to `$!` reaches it.
ph_isolated() {
    exec env -u CLAUDE_CONFIG_DIR -u CODEX_HOME -u ZDOTDIR -u XDG_CONFIG_HOME \
        PATH="$PH_WORK/bin:$PH_WORK/tools:/usr/bin:/bin:/usr/sbin:/sbin" \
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
    jq -n --arg claude "$PH_WORK/bin/claude" --arg codex "$PH_WORK/bin/codex" --arg tmux "$PH_WORK/tools/tmux" \
        --arg project "$1" '{
        projectRoots: [$project], projectSourceDetails: [{path: $project, kind: "project", depth: 1}],
        explicitProjects: true,
        ntfy: {server: "https://ntfy.sh", topic: "mc-parity-unused-topic", enabled: false},
        claudePath: $claude, codexPath: $codex, tmuxPath: $tmux
    }' > "$PH_ROOT/config.json"
    chmod 600 "$PH_ROOT/config.json"
}

# Makes `$PH_WORK/bin/<claude|codex>` a stand-in that is never a real agent:
# - started structured (`--input-format` for Claude, `app-server` for Codex), it replays the
#   agentscript $2 with scripts/fake-agent.py, notes every line it reads in
#   $PH_WORK/agent-in.log, and appends its exit status to
#   $PH_WORK/agent-exits: 2 (a malformed script), 3 (the host wrote a line the script did not
#   expect) and 4 (input closed early) mean the case did not play as written;
# - started with `--resume` and given $3, it replays $3 instead: what the agent does when the
#   host resumes its conversation (after a crash, say);
# - the inventory's probes (`--version`, `claude auth status --json`, `codex login status`,
#   `codex debug models`) are answered and noted in $PH_WORK/probes.log;
# - anything else is noted in $PH_WORK/other.log and fails, and the case fails with it.
ph_fake_agent() {
    local name=$1 script=$2 resumed=${3:-$2} version structured arms
    if [[ "$name" == claude ]]; then
        version="2.1.332 (Claude Code)"
        structured="--input-format"
        arms='    " auth status --json ") note probes "$*"; echo '"'"'{"loggedIn":true}'"'"'; exit 0 ;;'
    else
        version="codex-cli 0.172.0"
        structured="app-server"
        arms='    " login status ") note probes "$*"; echo "Logged in using ChatGPT"; exit 0 ;;
    " debug models ") note probes "$*"; exit 1 ;;'
    fi
    {
        cat <<STANDIN
#!/bin/sh
# parity stand-in for $name: never a real agent.
note() { printf '%s %s\n' "$name" "\$2" >> "$PH_WORK/\$1.log"; }
for arg in "\$@"; do
    if [ "\$arg" = "--version" ]; then note probes "\$*"; echo '$version'; exit 0; fi
done
case " \$* " in
    *" $structured "*) ;;
STANDIN
        printf '%s\n' "$arms"
        cat <<STANDIN
    *) note other "\$*"; exit 1 ;;
esac
# Every line from the host is noted in agent-in.log on its way to the script. tee runs in
# the background through a FIFO, not as a pipeline: the stand-in then ends as soon as the
# script does (an exit, a signal), as the real agent would. In a pipeline it waited for tee,
# which waits for the host's next line, so an agent that died stayed alive to the host.
script='$script'
case " \$* " in *" --resume "*) script='$resumed' ;; esac
fifo='$PH_WORK/agent-in.'\$\$
/usr/bin/mkfifo -m 600 "\$fifo"
exec 3<&0
/usr/bin/tee -a '$PH_WORK/agent-in.log' <&3 > "\$fifo" 2>>'$PH_WORK/agent.err' &
exec 3<&-
/usr/bin/python3 -I '$PWD/scripts/fake-agent.py' --script "\$script" "\$@" < "\$fifo" 2>>'$PH_WORK/agent.err'
status=\$?
/bin/rm -f "\$fifo"
echo "$name \$status" >> '$PH_WORK/agent-exits'
exit \$status
STANDIN
    } > "$PH_WORK/bin/$name"
    chmod 700 "$PH_WORK/bin/$name"
}

# Fails when a stand-in was started in a way no case expects.
ph_check_no_other_calls() {
    [[ ! -s "$PH_WORK/other.log" ]] || ph_fail "a stand-in was run unexpectedly: $(sort -u "$PH_WORK/other.log" | tr '\n' ';')"
}

# --- the host ----------------------------------------------------------------------

# Hosts of earlier runs of these scripts still alive: they carry `mc-run:<folder>` with a
# folder named mc-parity.* or mc-soak.* (a script that was SIGKILLed never cleaned up).
ph_stale_hosts() {
    pgrep -f -- 'mc-run:.*/mc-(parity|soak)\.' || true
}

ph_refuse_stale_hosts() {
    local stale
    stale="$(ph_stale_hosts | tr '\n' ' ')"
    [[ -z "$stale" ]] || ph_fail "a host of an earlier run is still alive (pids $stale): stop it first"
}

ph_start_host() {
    local app=${1:-$PH_APP}
    : >> "$PH_WORK/host.err"
    rm -f "$PH_ROOT/control.sock"
    # The last argument names the run's folder; the app ignores it (`LaunchOptions`).
    ph_isolated "$app" --host-only "mc-run:$PH_WORK" 2>>"$PH_WORK/host.err" &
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

# The run's presence key, as the MacBook's (W4-SEC2, `PresenceStatement`): a P-256 key in
# the run's folder, whose public half mc-relay is given with `--presence`, as the MacBook's
# `authorized_keys` line gives it. The host refuses a remote approval of a request the
# rules flag, or one "for this session", unless it carries a fresh signature by this key.
ph_presence_key() {
    local pem="$PH_WORK/presence.pem"
    (umask 077; openssl ecparam -name prime256v1 -genkey -noout -out "$pem" 2>/dev/null) \
        || ph_fail "could not make a presence key"
    # The SubjectPublicKeyInfo ends with the point 04‖X‖Y; the key travels as X‖Y, base64url.
    PH_PRESENCE="$(openssl ec -in "$pem" -pubout -outform DER 2>/dev/null | tail -c 64 | base64 | tr '+/' '-_' | tr -d '=\n')"
    [[ ${#PH_PRESENCE} == 86 ]] || ph_fail "unexpected presence key: ${#PH_PRESENCE} characters"
}

# The proof (JSON) for approving decision record $1 (its JSON, as decisionCreated sent it)
# with scope $2 (once | session) and switch mode $3 (or ""), as
# `PresenceStatement.approve(_:scope:form:switchMode:)` and `message(signedAt:)` build it.
ph_approval_proof() {
    local record=$1 scope=$2 mode=$3 lines message signed_at signature
    lines="$(python3 -I -c '
import datetime, hashlib, json, sys, time
record, scope, mode = json.loads(sys.argv[1]), sys.argv[2], sys.argv[3]
signed = record["detail"] + "".join("\0" + note for note in record["notes"])
if scope == "session" or mode:
    signed += "\0".join(["\0\1extras", "session" if scope == "session" else "once", mode, ""])
seconds = int(time.time())
digest = hashlib.sha256(signed.encode("utf-8")).hexdigest()
print("|".join(["mc-presence-1", "approve", record["id"].lower(), digest, str(seconds)]))
print(datetime.datetime.fromtimestamp(seconds, datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"))
' "$record" "$scope" "$mode")" || ph_fail "could not build a presence statement"
    message="$(sed -n 1p <<<"$lines")"
    signed_at="$(sed -n 2p <<<"$lines")"
    signature="$(printf '%s' "$message" | openssl dgst -sha256 -sign "$PH_WORK/presence.pem" | base64 | tr -d '\n')"
    [[ -n "$signature" ]] || ph_fail "could not sign a presence statement"
    jq -cn --arg t "$signed_at" --arg s "$signature" '{signedAt: $t, signature: $s}'
}

# One connection through the installed mc-relay, run as sshd runs it for the MacBook's key.
# Lines go in through a FIFO held open on fd 3; every line out is appended to $PH_WORK/out.
ph_connect() {
    local relay="$PH_ROOT/bin/mc-relay"
    [[ -x "$relay" ]] || ph_fail "the host did not install mc-relay at $relay"
    PH_RELAY_SERIAL=$((PH_RELAY_SERIAL + 1))
    rm -f "$PH_WORK/in"
    mkfifo -m 600 "$PH_WORK/in"
    SSH_CONNECTION="100.64.0.9 50000 100.64.0.1 22" SSH_ORIGINAL_COMMAND="nc -U '$PH_ROOT/control.sock'" \
        "$relay" --socket "$PH_ROOT/control.sock" --presence "$PH_PRESENCE" < "$PH_WORK/in" >> "$PH_WORK/out" 2>>"$PH_WORK/relay.err" &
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
# and durations are left out, and the ids of the user's messages and of notices (made from
# each run's own session and message ids) are numbered,
# so two runs of one script compare byte for byte. An append to a row the client does not
# hold fails it.
ph_timeline_dump() {
    local session=$1
    jq -cR --arg s "$session" 'fromjson? | select(.timeline.sessionId == $s or .timelineAppend.sessionId == $s)' "$PH_WORK/out" \
        | jq -s -S '
            reduce .[] as $m ({order: [], rows: {}};
                if $m.timeline then
                    (if $m.timeline.reset then {order: [], rows: {}} else . end) as $base
                    | reduce $m.timeline.items[] as $i ($base;
                        (if .rows[$i.id] == null then .order += [$i.id] else . end) | .rows[$i.id] = $i)
                elif .rows[$m.timelineAppend.itemId] == null then
                    error("an append to a row the client does not hold: \($m.timelineAppend.itemId)")
                else
                    .rows[$m.timelineAppend.itemId].kind.text += $m.timelineAppend.text
                end)
            | [.order[] as $id | .rows[$id] | del(.at) | del(.kind.toolCall.durationMs?)]
            | [foreach .[] as $r ({};
                if $r.kind.kind == "userMessage" or $r.kind.kind == "notice" then .[$r.kind.kind] += 1 else . end;
                if $r.kind.kind == "userMessage" or $r.kind.kind == "notice"
                then $r + {id: "\($r.kind.kind)-\(.[$r.kind.kind])"} else $r end)]'
}

# Every process this run started: the relay, the host, then whatever still names the run's
# folder (brokers by --data-root, agents by the fake's path), TERM then KILL.
ph_cleanup() {
    local status=${1:-$?}
    ph_disconnect
    ph_kill_host
    if [[ -n "$PH_WORK" ]]; then
        # A host this run started under another pid (a restart) still names the folder.
        pkill -KILL -f -- "mc-run:$PH_WORK" 2>/dev/null || true
        # By the folder's name: the host may spell its path without the /private prefix.
        local folder
        folder="$(basename "$PH_WORK")"
        pkill -TERM -f -- "$folder/" 2>/dev/null || true
        sleep 0.5
        pkill -KILL -f -- "$folder/" 2>/dev/null || true
    fi
    if [[ -n "$PH_SERVER" ]]; then tmux -L "$PH_SERVER" kill-server 2>/dev/null || true; fi
    local tmux_socket
    tmux_socket="${TMUX_TMPDIR:-/tmp}/tmux-$(id -u)/$PH_SERVER"
    [[ -n "$PH_SERVER" && -S "$tmux_socket" ]] && rm -f -- "$tmux_socket"
    # Only ever the folder this run made.
    if [[ -n "$PH_WORK" && "$(basename "$PH_WORK")" == mc-"$PH_NAME".* && -d "$PH_WORK" && -z "${PH_KEEP:-}" ]]; then
        rm -rf -- "$PH_WORK"
    fi
    exit "$status"
}
