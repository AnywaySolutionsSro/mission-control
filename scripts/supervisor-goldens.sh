#!/usr/bin/env bash
# Live golden tasks for the Supervisor (assistant spec §11, layer 2). Manual and opt-in: it
# calls the real Anthropic Messages API with your key and spends real money (twelve chat turns,
# at most about $0.50 each). Never part of scripts/check.sh or CI.
#
#   OCTOPOD_LIVE=1 OCTOPOD_GOLDENS_KEY=<the Supervisor's API key> scripts/supervisor-goldens.sh [api]
#
# It builds the fixture repository in a temporary folder, runs the twelve tasks on a fresh
# Supervisor each (temporary data folder, no agents, no real git), scores them with the coded
# rubric in Tests/MCHostTests/Goldens/GoldenTasks.swift and writes
# docs/research/<date>-supervisor-goldens/<brain>.md, compared with the last run's file.
# The key is read from the environment for this run only; it is never written anywhere.
set -euo pipefail

cd "$(dirname "$0")/.."

fail() {
    printf 'supervisor-goldens: %s\n' "$*" >&2
    exit 2
}

[[ "${OCTOPOD_LIVE:-}" == "1" ]] \
    || fail "refused: this calls the live API and spends money. Set OCTOPOD_LIVE=1 to opt in."
[[ -n "${OCTOPOD_GOLDENS_KEY:-}" ]] \
    || fail "set OCTOPOD_GOLDENS_KEY to the Supervisor's Anthropic API key for this run."

brain="${1:-api}"
# The owner kept the API key as the only brain (spec §16.1).
[[ "$brain" == "api" ]] || fail "unknown brain '$brain': the only brain is 'api'."

out_dir="docs/research/$(date +%Y-%m-%d)-supervisor-goldens"
mkdir -p "$out_dir"
out="$PWD/$out_dir/$brain.md"

previous=""
while IFS= read -r dir; do
    [[ "$dir" == "$out_dir" ]] && continue
    [[ -f "$dir/$brain.md" ]] && previous="$PWD/$dir/$brain.md"
done < <(find docs/research -maxdepth 1 -type d -name '*-supervisor-goldens' | sort)

# Nothing it runs may open a browser, an editor or a pager on this Mac.
export BROWSER=/usr/bin/true GH_BROWSER=/usr/bin/true GIT_EDITOR=/usr/bin/true EDITOR=/usr/bin/true VISUAL=/usr/bin/true PAGER=/usr/bin/true

OCTOPOD_GOLDENS_OUT="$out" OCTOPOD_GOLDENS_PREVIOUS="$previous" \
    swift test --filter 'GoldenLiveTests'

[[ -f "$out" ]] || fail "no results were written: the live suite did not run."
printf 'supervisor-goldens: results in %s\n' "$out_dir/$brain.md"
if grep -q 'Regression' "$out"; then
    printf 'supervisor-goldens: a golden regressed; write its reason in the file before committing it.\n' >&2
fi
