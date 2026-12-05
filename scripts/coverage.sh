#!/usr/bin/env bash
# Runs the test suite with coverage and fails unless nothing is missed: every TOTAL
# missed count (regions, functions, lines, branches) is exactly 0. A percentage alone
# is rounded to two decimals, so 1 missed region in ~20,000 still read "100.00%".
set -euo pipefail

cd "$(dirname "$0")/.."

# Files excluded from the gate: build products, tests, the @main wiring file, and the
# broker executable's few lines of main (its logic is in MCHost and is measured).
# Anchored on path separators so a source path merely containing "Tests" is still measured.
IGNORE_REGEX='(/\.build/|/Tests/|/OctopodApp\.swift$|/octopod-agentd/main\.swift$)'

# Swift Testing runs tests concurrently inside one process, and by default the profile
# counters are bumped with plain load/add/store. Racing increments are lost, and because
# llvm-cov derives many region counts by subtracting counters, a lost increment makes a
# covered region read 0 (or an unreachable one read nonzero) at random. Atomic counter
# updates make the counts exact.
#
# The flag is not part of SwiftPM's build signature, so a build made without it would be
# reused silently. A dedicated scratch path holds only builds made here, and a stamp of the
# exact flags and compiler wipes it whenever either changes.
SCRATCH_PATH=".build/coverage"
ATOMIC_FLAGS=(-Xswiftc -Xllvm -Xswiftc -instrprof-atomic-counter-update-all)
COVERAGE_FLAGS=(--scratch-path "$SCRATCH_PATH" "${ATOMIC_FLAGS[@]}")
STAMP="${ATOMIC_FLAGS[*]} | $(swift --version 2>&1 | tr '\n' ' ')"
STAMP_FILE="$SCRATCH_PATH/coverage.stamp"

if [[ ! -f "$STAMP_FILE" || "$(cat "$STAMP_FILE")" != "$STAMP" ]]; then
    rm -rf "$SCRATCH_PATH"
    mkdir -p "$SCRATCH_PATH"
    printf '%s' "$STAMP" > "$STAMP_FILE"
fi

CODECOV_JSON="$(swift test --show-codecov-path --scratch-path "$SCRATCH_PATH")"
PROFDATA="$(dirname "$CODECOV_JSON")/default.profdata"
BIN_DIR="$(swift build --show-bin-path --scratch-path "$SCRATCH_PATH")"

# Everything read below must come from the scratch path, never from another build.
for path in "$CODECOV_JSON" "$BIN_DIR"; do
    [[ "$path" == "$PWD/$SCRATCH_PATH"/* ]] || {
        echo "coverage: $path is outside $PWD/$SCRATCH_PATH" >&2
        exit 1
    }
done

# Stale profiles from an earlier run must never be merged into this one.
find "$(dirname "$CODECOV_JSON")" -maxdepth 1 \( -name '*.profraw' -o -name 'default.profdata' \) -delete 2>/dev/null || true

# Snapshot drift (docs/technical/testing.md, "Snapshot drift under load"): under load a
# whole-target run now and then lays out an AppKit text field at another font's line height.
# When the only failures are snapshot mismatches, those tests run once more, alone, in a fresh
# process with nothing in parallel. A test passes only if it matches there; each one that does
# is named in a warning (and in .build/snapshot-drift.txt for check.sh). A real change fails
# both runs. The reference images and the tolerance are the same in both.
#
# On the slow CI runner (MC_SLOW_RUNNER=1, testing.md "Slow CI runner") the same rule covers
# every failed test, not only snapshots: one that fails in the full run and passes alone is
# named in a warning (and in .build/rerun-alone.txt). One that fails alone too fails the gate,
# and so does a crash or a test process that never said how its run ended.
TEST_LOG="$SCRATCH_PATH/tests.log"
DRIFT_FILE=".build/snapshot-drift.txt"
RERUN_FILE=".build/rerun-alone.txt"
rm -f "$DRIFT_FILE" "$RERUN_FILE"
DRIFT_ARGS=()
DRIFT_KIND="snapshots"
if [[ "${MC_SLOW_RUNNER:-}" == "1" ]]; then
    DRIFT_ARGS=(--failed)
    DRIFT_KIND="tests"
fi
tests_status=0
# The run's Swift Testing events (testing.md, "A helper that stops"): SwiftPM hands each helper
# a file of its own and joins them here at the end. While the run goes on, check.sh's watchdog
# reads a stalled helper's own file and names the tests that started and never ended.
EVENTS="$SCRATCH_PATH/test-events.jsonl"
rm -f "$EVENTS"
swift test --enable-code-coverage --parallel "${COVERAGE_FLAGS[@]}" \
    --experimental-event-stream-output "$EVENTS" --experimental-event-stream-version 0 2>&1 | tee "$TEST_LOG" || tests_status=$?
if [[ $tests_status -ne 0 ]]; then
    drift_status=0
    DRIFTED="$(python3 -I scripts/snapshot-drift.py ${DRIFT_ARGS[@]+"${DRIFT_ARGS[@]}"} "$TEST_LOG")" || drift_status=$?
    if [[ $drift_status -ne 3 ]]; then
        echo "coverage: FAILED, the tests failed" >&2
        exit 1
    fi
    echo "coverage: only $DRIFT_KIND failed; running them again alone: $DRIFTED" >&2
    # The coverage of the whole run is kept outside the codecov folder, which the second run
    # empties, and put back after it.
    if [[ ! -f "$PROFDATA" ]]; then
        xcrun llvm-profdata merge -sparse "$(dirname "$CODECOV_JSON")"/*.profraw -o "$PROFDATA"
    fi
    cp "$PROFDATA" "$SCRATCH_PATH/whole.profdata"
    if ! swift test --enable-code-coverage --no-parallel "${COVERAGE_FLAGS[@]}" --filter "$DRIFTED"; then
        echo "coverage: FAILED, $DRIFT_KIND that fail in a fresh process too: $DRIFTED" >&2
        exit 1
    fi
    mkdir -p "$(dirname "$PROFDATA")"
    mv "$SCRATCH_PATH/whole.profdata" "$PROFDATA"
    drifted="${DRIFTED//\\/}"
    if [[ "$DRIFT_KIND" == "tests" ]]; then
        tr '|' '\n' <<<"$drifted" > "$RERUN_FILE"
        while read -r name; do
            echo "coverage: WARNING, test $name failed in the full run, passed alone in a fresh process" >&2
        done < "$RERUN_FILE"
    else
        tr '|' '\n' <<<"$drifted" > "$DRIFT_FILE"
        while read -r name; do
            echo "coverage: WARNING, snapshot $name drifted under load, matched in a fresh process" >&2
        done < "$DRIFT_FILE"
    fi
fi

if [[ ! -f "$PROFDATA" ]]; then
    echo "coverage: profile data not found at $PROFDATA" >&2
    exit 1
fi

# The executables holding instrumented code. The native build system links all
# tests into one <Package>PackageTests.xctest; Swift Build makes one bundle per
# test target. Bundles are taken from Tests/ so stale bundles are never read.
bundle_binary() {
    local bundle="$1"
    local binary
    binary="$bundle/Contents/MacOS/$(basename "$bundle" .xctest)"
    if [[ ! -f "$binary" ]]; then
        echo "coverage: test binary not found at $binary" >&2
        exit 1
    fi
    echo "$binary"
}

BINARIES=()
COMBINED="$(find "$BIN_DIR" -maxdepth 1 -name '*PackageTests.xctest' -type d | head -n 1)"
if [[ -n "$COMBINED" ]]; then
    BINARIES+=("$(bundle_binary "$COMBINED")")
else
    for test_dir in Tests/*/; do
        BINARIES+=("$(bundle_binary "$BIN_DIR/$(basename "$test_dir").xctest")")
    done
fi

OBJECT_ARGS=()
for binary in "${BINARIES[@]:1}"; do
    OBJECT_ARGS+=(-object "$binary")
done

REPORT="$(xcrun llvm-cov report "${BINARIES[0]}" ${OBJECT_ARGS[@]+"${OBJECT_ARGS[@]}"} \
    -instr-profile "$PROFDATA" \
    -show-branch-summary \
    -ignore-filename-regex "$IGNORE_REGEX")"

TOTAL="$(grep '^TOTAL' <<<"$REPORT" || true)"
if [[ -z "$TOTAL" ]]; then
    echo "$REPORT"
    echo "coverage: no TOTAL row in llvm-cov report" >&2
    exit 1
fi

# TOTAL columns: 2 regions, 3 missed, 4 %; 5 functions, 6 missed, 7 %; 8 lines, 9 missed,
# 10 %; 11 branches, 12 missed, 13 %.
read -r FIELDS REGIONS REGION_PCT FUNCTION_PCT LINE_PCT BRANCH_PCT <<<"$(awk '{ print NF, $2, $4, $7, $10, $13 }' <<<"$TOTAL")"
read -r MISSED_REGIONS MISSED_FUNCTIONS MISSED_LINES MISSED_BRANCHES <<<"$(awk '{ print $3, $6, $9, $12 }' <<<"$TOTAL")"

fail() {
    echo "$REPORT"
    echo "coverage: FAILED, $1" >&2
    exit 1
}

[[ "$FIELDS" == 13 ]] || fail "expected 13 columns in TOTAL row, got $FIELDS"
# Nothing measured (for example every file ignored) must not pass.
[[ "$REGIONS" =~ ^[0-9]+$ && "$REGIONS" -gt 0 ]] || fail "no regions measured"
# Exact counts, not rounded percentages: nothing may be missed.
for missed in "$MISSED_REGIONS" "$MISSED_FUNCTIONS" "$MISSED_LINES" "$MISSED_BRANCHES"; do
    [[ "$missed" == 0 ]] \
        || fail "not everything is covered: $MISSED_REGIONS regions, $MISSED_FUNCTIONS functions, $MISSED_LINES lines, $MISSED_BRANCHES branches missed"
done
for percent in "$REGION_PCT" "$FUNCTION_PCT" "$LINE_PCT"; do
    [[ "$percent" == "100.00%" ]] \
        || fail "TOTAL is not 100.00% (regions $REGION_PCT, functions $FUNCTION_PCT, lines $LINE_PCT, branches $BRANCH_PCT)"
done
# Swift emits no branch regions, so "-" (nothing to count) is accepted here only.
[[ "$BRANCH_PCT" == "100.00%" || "$BRANCH_PCT" == "-" ]] || fail "branch coverage is $BRANCH_PCT"

echo "$TOTAL"
echo "coverage: OK, 100.00% regions, functions, lines and branches"
