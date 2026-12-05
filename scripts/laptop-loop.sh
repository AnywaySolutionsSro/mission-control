#!/usr/bin/env bash
# The laptop loop (LOOP1): builds Octopod on the Studio, installs it on the MacBook, runs the
# benchmark there (`--octopod-benchmark scroll`), fetches its result into .build/laptop-loop/
# and prints pass or fail against the targets.
#
# Usage: scripts/laptop-loop.sh [--screen current|builtin|external] [--seconds N]
#                               [--session ID] [--sample] [--sample-phase PHASE]
#                               [--no-build] [--no-install]
#
# What it may do on the MacBook, and nothing else (the owner's permission, 2026-12-05):
# replace /Applications/Octopod.app (keeping the previous one as ~/octopod-loop/Octopod.prev.app,
# quarantine cleared), start Octopod with benchmark arguments, read ~/octopod-loop/ and
# ~/Library/Logs/Octopod/, take a `sample` of Octopod, and quit Octopod.
#
# Loop iterations build with MC_SKIP_CHECK=1 (fast); the full gate still runs before a merge.
set -euo pipefail

cd "$(dirname "$0")/.."

readonly HOST="octopod-macbook"
readonly REMOTE_DIR="octopod-loop"
readonly APP_PATH="/Applications/Octopod.app"
readonly LOCAL_OUT=".build/laptop-loop"
readonly SSH=(ssh -o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=10 "$HOST")
# Targets: p95 frame time within the budget, frames over budget under 5%, CPU under 25%.
readonly MAX_OVER_PERCENT=5
readonly MAX_CPU_PERCENT=25

screen="current"
seconds=20
session=""
sample=0
sample_phase="scroll"
build=1
install=1

die() {
    echo "laptop-loop: $*" >&2
    exit 1
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --screen) screen="${2:-}"; shift 2 ;;
        --seconds) seconds="${2:-}"; shift 2 ;;
        --session) session="${2:-}"; shift 2 ;;
        --sample) sample=1; shift ;;
        --sample-phase) sample=1; sample_phase="${2:-}"; shift 2 ;;
        --no-build) build=0; shift ;;
        --no-install) install=0; shift ;;
        --host) [[ "${2:-}" == "$HOST" ]] || die "refusing host '${2:-}': only $HOST"; shift 2 ;;
        *) die "unknown argument '$1'" ;;
    esac
done
[[ "$screen" =~ ^(current|builtin|external)$ ]] || die "--screen must be current, builtin or external"
if ! [[ "$seconds" =~ ^[0-9]+$ ]] || (( seconds < 5 || seconds > 300 )); then die "--seconds must be 5 to 300"; fi
[[ "$sample_phase" =~ ^(idle|scroll|sessionList|sidebar|resize)$ ]] || die "--sample-phase must be a benchmark phase"
[[ -z "$session" || "$session" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]{0,63}$ ]] || die "--session is not a plain id"

remote() {
    timeout "${REMOTE_TIMEOUT:-60}" "${SSH[@]}" "$@"
}

# Quits Octopod on the MacBook: only an Octopod this run started (the benchmark quits the
# app itself; this is the fallback: SIGTERM, then SIGKILL after 10 s). No Apple Events: they
# would ask the owner for Automation access. An Octopod the owner opened is never touched.
started=0
quit_ours() {
    (( started )) || return 0
    quit_app
}

quit_app() {
    remote 'pgrep -x Octopod >/dev/null || exit 0
        pkill -TERM -x Octopod || true
        for _ in 1 2 3 4 5 6 7 8 9 10; do pgrep -x Octopod >/dev/null || exit 0; sleep 1; done
        pkill -KILL -x Octopod || true' || echo "laptop-loop: could not quit Octopod on $HOST" >&2
}

remote true || die "cannot reach $HOST over ssh"
mkdir -p "$LOCAL_OUT"
tag="loop-$(date -u +%Y%m%d-%H%M%S)-$screen"
trap quit_ours EXIT

# The owner may be using Octopod: then this run stops before building, installing or starting.
refuse_if_running() {
    if remote 'pgrep -x Octopod >/dev/null'; then
        die "Octopod is running on $HOST and this run did not start it: leaving it alone"
    fi
}
refuse_if_running

if (( build )); then
    MC_SKIP_CHECK=1 scripts/build-app.sh >"$LOCAL_OUT/build-$tag.log" 2>&1 || {
        tail -20 "$LOCAL_OUT/build-$tag.log" >&2
        die "build failed"
    }
fi
[[ -d build/Octopod.app ]] || die "no build/Octopod.app"

if (( install )); then
    refuse_if_running
    zip="$LOCAL_OUT/Octopod-$tag.zip"
    ditto -c -k --keepParent build/Octopod.app "$zip"
    remote "mkdir -p ~/$REMOTE_DIR && chmod 700 ~/$REMOTE_DIR"
    REMOTE_TIMEOUT=300 "${SSH[@]}" "cat > ~/$REMOTE_DIR/Octopod.zip" <"$zip"
    rm -f "$zip"
    remote "set -e
        cd ~/$REMOTE_DIR
        rm -rf staged && mkdir staged && ditto -x -k Octopod.zip staged && rm -f Octopod.zip
        [ -d staged/Octopod.app ]
        if [ -d $APP_PATH ]; then rm -rf Octopod.prev.app && mv $APP_PATH Octopod.prev.app; fi
        mv staged/Octopod.app $APP_PATH && rmdir staged
        xattr -dr com.apple.quarantine $APP_PATH 2>/dev/null || true
        xattr -dr com.apple.quarantine Octopod.prev.app 2>/dev/null || true"
    echo "laptop-loop: installed $(git rev-parse --short HEAD) on $HOST"
fi

refuse_if_running
args=(--octopod-benchmark scroll --benchmark-seconds "$seconds" --benchmark-screen "$screen" --benchmark-tag "$tag")
[[ -n "$session" ]] && args+=(--benchmark-session "$session")
started=1
remote "open -a $APP_PATH --args ${args[*]}"
echo "laptop-loop: benchmark $tag started on $HOST"

# Wait for the result: setup can take up to ~3 minutes (connecting, choosing), then the run.
deadline=$(( $(date +%s) + 240 + seconds + 60 ))
sampled=0
while :; do
    status="$(remote "cat ~/$REMOTE_DIR/status-$tag.txt 2>/dev/null" || true)"
    if [[ "$status" == "done" ]]; then break; fi
    if (( sample && !sampled )) && [[ "$status" == "$sample_phase" ]]; then
        sampled=1
        remote "sample Octopod 4 -file ~/$REMOTE_DIR/sample-$tag.txt >/dev/null 2>&1" || true
    fi
    (( $(date +%s) < deadline )) || die "no result within the time limit (last phase: ${status:-none})"
    sleep 2
done

remote "cat ~/$REMOTE_DIR/result-$tag.json" >"$LOCAL_OUT/result-$tag.json"
if (( sampled )); then
    REMOTE_TIMEOUT=120 remote "cat ~/$REMOTE_DIR/sample-$tag.txt" >"$LOCAL_OUT/sample-$tag.txt" || true
fi
remote "tail -n 400 ~/Library/Logs/Octopod/client-perf.log 2>/dev/null" >"$LOCAL_OUT/client-perf-$tag.log" || true
echo "laptop-loop: result in $LOCAL_OUT/result-$tag.json"

python3 -I - "$LOCAL_OUT/result-$tag.json" "$MAX_OVER_PERCENT" "$MAX_CPU_PERCENT" <<'PY'
import json, sys
path, max_over, max_cpu = sys.argv[1], float(sys.argv[2]), float(sys.argv[3])
r = json.load(open(path))
if r.get("error"):
    print(f"FAIL: the run stopped: {r['error']}")
    sys.exit(2)
env, s = r["environment"], r["summary"]
budget = env["budgetMs"]
f = s["frames"]
print(f"screen: {env['screenName']} ({'built-in' if env['builtInScreen'] else 'external'}) "
      f"{env['refreshHz']} Hz @{env['scale']:g}x, window {env['windowWidth']:.0f}x{env['windowHeight']:.0f}, "
      f"link {env['link']}, pointer over conversation: {env['pointerOverConversation']}")
print(f"session rows {r['scroll']['rows']}, scrolled {r['scroll']['distancePt']:.0f} pt in {r['scroll']['events']} events")
for p in r["phases"]:
    pf = p["frames"]
    print(f"  {p['phase']:<12} p50 {pf['p50Ms']:6.2f}  p95 {pf['p95Ms']:6.2f}  p99 {pf['p99Ms']:6.2f}  "
          f"over {pf['overBudget']:4d} ({pf['overBudgetPercent']:5.1f}%)  longest {pf['longestMs']:7.1f} ms  "
          f"cpu {p['cpuPercent']:5.1f}%  main {p['mainBusyMsPerSecond']:5.0f} ms/s  "
          f"layouts {p['probe']['layouts']}  minSizes {p['probe']['minSizes']}")
checks = [
    (f"p95 {f['p95Ms']:.2f} ms within budget {budget:.2f} ms", f["p95Ms"] <= budget * 1.1),
    (f"over budget {f['overBudgetPercent']:.1f}% < {max_over:g}%", f["overBudgetPercent"] < max_over),
    (f"scroll CPU {s['cpuPercent']:.1f}% < {max_cpu:g}%", s["cpuPercent"] < max_cpu),
    (f"it really scrolled ({r['scroll']['distancePt']:.0f} pt)", r["scroll"]["distancePt"] > 1000),
]
ok = all(passed for _, passed in checks)
for text, passed in checks:
    print(("  pass " if passed else "  FAIL ") + text)
print("PASS" if ok else "FAIL")
sys.exit(0 if ok else 1)
PY
