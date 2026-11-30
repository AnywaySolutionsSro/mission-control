#!/usr/bin/env bash
# Live smoke test of the two real agent CLIs, with the owner's subscriptions:
#
#   OCTOPOD_LIVE=1 scripts/live-smoke.sh
#
# - Claude: one turn on Haiku, `claude -p` with stream-json output (the format Octopod
#   reads), in a new temporary folder.
# - Codex: one `read-only` turn, `codex exec --sandbox read-only --json`, in another new
#   temporary folder.
# - Before and after, the md5 of ~/.codex/config.toml and ~/.claude/settings.json. Both
#   must be unchanged. The files are only hashed: never read into the script, printed or
#   copied.
#
# It spends a little of each subscription, so it does nothing without OCTOPOD_LIVE=1, and
# scripts/check.sh never runs it.
#
# No API key is used. Each agent starts from an empty environment (`env -i`) with only
# HOME, USER, LOGNAME, SHELL, PATH, TMPDIR, TERM and the LANG/LC_* locale variables passed
# on, plus BROWSER, GH_BROWSER, GIT_EDITOR, EDITOR, VISUAL and PAGER set to /usr/bin/true.
# So no CLAUDE*, ANTHROPIC*, OPENAI_*, CODEX_* or other variable reaches them, and each CLI
# uses its own login under the real home. Before the turns it checks the subscriptions:
# `codex login status` must say ChatGPT, and Claude's system/init must report
# apiKeySource "none". Nothing touches Octopod's data folder or any tmux server.
#
# What the CLIs themselves leave behind, as after any run of them by hand: Claude adds an
# entry for the temporary folder to the `projects` table of ~/.claude.json and writes the
# turn's transcript under ~/.claude/projects/; Codex writes the turn's rollout under
# ~/.codex/sessions/<yyyy>/<mm>/<dd>/ (and may append to its own history and logs). The
# script does not remove them; the folders it names at the end identify them.
#
# Each agent's output lines are kept in $OCTOPOD_LIVE_OUT (default: a new temporary
# folder, named at the end) for the live checks in docs/notes/live-checks.md. They can
# hold account details: read them, never commit them.
set -euo pipefail

readonly TURN_SECONDS="${OCTOPOD_LIVE_TIMEOUT:-180}"
readonly PROMPT="Reply with the single word ok and nothing else. Do not use any tool."
readonly WATCHED=("$HOME/.codex/config.toml" "$HOME/.claude/settings.json")

log() { printf 'live-smoke: %s\n' "$*"; }
fail() { printf 'live-smoke: FAILED, %s\n' "$*" >&2; exit 1; }

if [[ "${OCTOPOD_LIVE:-}" != "1" ]]; then
    log "refused: this runs real claude and codex turns on your subscriptions; set OCTOPOD_LIVE=1 to run it" >&2
    exit 2
fi

# The md5 of each watched file, or "absent", one per line. Only the hash leaves the file.
fingerprints() {
    local file
    for file in "${WATCHED[@]}"; do
        if [[ -e "$file" ]]; then
            printf '%s %s\n' "$(md5 -q -- "$file")" "$file"
        else
            printf 'absent %s\n' "$file"
        fi
    done
}

# The agents' environment: nothing but an allowlist (see the header).
agent_env=(env -i)
for name in HOME USER LOGNAME SHELL PATH TMPDIR TERM LANG $(compgen -e | grep '^LC_' || true); do
    [[ -n "${!name:-}" ]] && agent_env+=("$name=${!name}")
done
agent_env+=(
    BROWSER=/usr/bin/true GH_BROWSER=/usr/bin/true GIT_EDITOR=/usr/bin/true
    EDITOR=/usr/bin/true VISUAL=/usr/bin/true PAGER=/usr/bin/true
)

# Runs "$@" with the agents' environment, in folder $1, for at most TURN_SECONDS.
in_folder() {
    local folder=$1
    shift
    (cd "$folder" && "${agent_env[@]}" perl -e 'alarm shift; exec @ARGV' "$TURN_SECONDS" "$@")
}

work="$(mktemp -d "${TMPDIR:-/tmp}/octopod-live.XXXXXX")"
work="$(cd "$work" && pwd -P)"
out="${OCTOPOD_LIVE_OUT:-$work/out}"
mkdir -p "$out"
cleanup() {
    # Only the two agent folders this run made; the output folder stays for the checks.
    if [[ "$(basename "$work")" == octopod-live.* ]]; then
        rm -rf -- "$work/claude" "$work/codex"
    fi
}
trap cleanup EXIT

command -v claude > /dev/null || fail "claude is not on PATH"
command -v codex > /dev/null || fail "codex is not on PATH"
command -v jq > /dev/null || fail "jq is not installed"

claude_bin="$(command -v claude)"
codex_bin="$(command -v codex)"
before="$(fingerprints)"
log "claude $("${agent_env[@]}" "$claude_bin" --version 2>/dev/null | head -n 1), codex $("${agent_env[@]}" "$codex_bin" --version 2>/dev/null | head -n 1)"

# Codex must be signed in with ChatGPT, not an API key. Only the mode is kept.
codex_login="$("${agent_env[@]}" "$codex_bin" login status 2>&1 | head -n 1 || true)"
[[ "$codex_login" == *ChatGPT* ]] || fail "codex is not signed in with a ChatGPT subscription"
log "PASS codex is signed in with ChatGPT"

# Claude: one Haiku turn.
mkdir -m 700 "$work/claude"
git -C "$work/claude" init -q
status=0
in_folder "$work/claude" "$claude_bin" -p --model haiku --output-format stream-json --verbose \
    --include-partial-messages --permission-mode default "$PROMPT" \
    < /dev/null > "$out/claude.jsonl" 2> "$out/claude.err" || status=$?
[[ $status -eq 0 ]] || fail "claude ended with status $status (see $out/claude.err)"
jq -e -s 'any(.[]; .type == "system" and .subtype == "init")' "$out/claude.jsonl" > /dev/null \
    || fail "claude sent no system/init"
jq -e -s 'any(.[]; .type == "result" and .subtype == "success" and .is_error == false)' "$out/claude.jsonl" > /dev/null \
    || fail "claude's turn did not end in success"
source="$(jq -r -s 'map(select(.type == "system" and .subtype == "init"))[0].apiKeySource // "unknown"' "$out/claude.jsonl")"
[[ "$source" == "none" ]] || fail "claude used an API key (apiKeySource $source), not the subscription"
log "PASS one Claude turn on Haiku (apiKeySource none)"

# Codex: one read-only turn.
mkdir -m 700 "$work/codex"
git -C "$work/codex" init -q
status=0
in_folder "$work/codex" "$codex_bin" exec --sandbox read-only --json "$PROMPT" \
    < /dev/null > "$out/codex.jsonl" 2> "$out/codex.err" || status=$?
[[ $status -eq 0 ]] || fail "codex ended with status $status (see $out/codex.err)"
jq -e -s 'any(.[]; (.type // "") | test("turn[./]completed"))' "$out/codex.jsonl" > /dev/null \
    || fail "codex reported no completed turn"
log "PASS one Codex read-only turn"

after="$(fingerprints)"
if [[ "$before" != "$after" ]]; then
    printf 'live-smoke: before:\n%s\nlive-smoke: after:\n%s\n' "$before" "$after" >&2
    fail "a user config file changed during the run"
fi
log "PASS ~/.codex/config.toml and ~/.claude/settings.json unchanged"
log "OK; the agents' lines are in $out"
log "the CLIs' own records of this run are under the folders $work/claude and $work/codex (now removed):"
log "  ~/.claude.json projects entry and ~/.claude/projects/ transcript; ~/.codex/sessions/ rollout"
