#!/usr/bin/env bash
# The merge gate: build, 100% coverage, and no debug output or TODO in Sources/.
set -euo pipefail

cd "$(dirname "$0")/.."

# A failed snapshot's actual image goes to $SNAPSHOT_ARTIFACTS: one folder per run, so
# runs in parallel worktrees never overwrite each other's (the default is shared /tmp).
if [[ -z "${SNAPSHOT_ARTIFACTS:-}" ]]; then
    SNAPSHOT_ARTIFACTS="$(mktemp -d "${TMPDIR:-/tmp}/mc-snapshots.XXXXXX")"
    export SNAPSHOT_ARTIFACTS
    echo "check: failed snapshots go to $SNAPSHOT_ARTIFACTS"
fi

swift build
scripts/coverage.sh

# The fake agent replays the .agentscript fixtures as an executable; it must agree with them.
python3 -I scripts/fake-agent.py --self-test

# terminal-parity.sh's exit status, which callers read: a stand-in app that exits at once, so
# no host, broker or agent starts (needs tmux, jq, python3, git, uuidgen and openssl).
scripts/terminal-parity-selftest.sh

# grep exits 0 on a match, 1 on no match, and 2 or more on an error. TODO is matched as a
# word, so identifiers such as CLAUDE_CODE_ENABLE_TODO_TOOLS are not markers.
status=0
grep -rnE '\b(print|debugPrint|dump|NSLog)\(|\bTODO\b' Sources/ || status=$?
if [[ $status -eq 0 ]]; then
    echo "check: FAILED, remove print(, debugPrint(, dump(, NSLog( and TODO from Sources/" >&2
    exit 1
elif [[ $status -ne 1 ]]; then
    echo "check: FAILED, grep exited with $status" >&2
    exit 1
fi

echo "check: OK"
