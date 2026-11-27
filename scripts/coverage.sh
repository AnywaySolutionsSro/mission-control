#!/usr/bin/env bash
# Runs the test suite with coverage and fails unless every TOTAL column
# (regions, functions, lines, branches) is 100.00%.
set -euo pipefail

cd "$(dirname "$0")/.."

# Files excluded from the gate: build products, tests, and the @main wiring file.
# Anchored on path separators so a source path merely containing "Tests" is still measured.
IGNORE_REGEX='(/\.build/|/Tests/|/MissionControlApp\.swift$)'

# Swift Testing runs tests concurrently inside one process, and by default the profile
# counters are bumped with plain load/add/store. Racing increments are lost, and because
# llvm-cov derives many region counts by subtracting counters, a lost increment makes a
# covered region read 0 (or an unreachable one read nonzero) at random. Atomic counter
# updates make the counts exact.
#
# The flag is not part of SwiftPM's build signature, so a build made without it would be
# reused silently. A dedicated scratch path guarantees every object here was built with it.
SCRATCH_PATH=".build/coverage"
COVERAGE_FLAGS=(
    --scratch-path "$SCRATCH_PATH"
    -Xswiftc -Xllvm -Xswiftc -instrprof-atomic-counter-update-all
)

swift test --enable-code-coverage --parallel "${COVERAGE_FLAGS[@]}"

CODECOV_JSON="$(swift test --show-codecov-path --scratch-path "$SCRATCH_PATH")"
PROFDATA="$(dirname "$CODECOV_JSON")/default.profdata"
BIN_DIR="$(swift build --show-bin-path --scratch-path "$SCRATCH_PATH")"

if [[ ! -f "$PROFDATA" ]]; then
    echo "coverage: profile data not found at $PROFDATA" >&2
    exit 1
fi

# The executables holding instrumented code. The native build system links all
# tests into one <Package>PackageTests.xctest; Swift Build makes one bundle per
# test target. Bundles are taken from Tests/ so stale bundles are never read.
bundle_binary() {
    local bundle="$1"
    local binary="$bundle/Contents/MacOS/$(basename "$bundle" .xctest)"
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

# TOTAL columns: 2 regions, 4 regions %, 7 functions %, 10 lines %, 13 branches %.
read -r FIELDS REGIONS REGION_PCT FUNCTION_PCT LINE_PCT BRANCH_PCT <<<"$(awk '{ print NF, $2, $4, $7, $10, $13 }' <<<"$TOTAL")"

fail() {
    echo "$REPORT"
    echo "coverage: FAILED, $1" >&2
    exit 1
}

[[ "$FIELDS" == 13 ]] || fail "expected 13 columns in TOTAL row, got $FIELDS"
# Nothing measured (for example every file ignored) must not pass.
[[ "$REGIONS" =~ ^[0-9]+$ && "$REGIONS" -gt 0 ]] || fail "no regions measured"
for percent in "$REGION_PCT" "$FUNCTION_PCT" "$LINE_PCT"; do
    [[ "$percent" == "100.00%" ]] \
        || fail "TOTAL is not 100.00% (regions $REGION_PCT, functions $FUNCTION_PCT, lines $LINE_PCT, branches $BRANCH_PCT)"
done
# Swift emits no branch regions, so "-" (nothing to count) is accepted here only.
[[ "$BRANCH_PCT" == "100.00%" || "$BRANCH_PCT" == "-" ]] || fail "branch coverage is $BRANCH_PCT"

echo "$TOTAL"
echo "coverage: OK, 100.00% regions, functions, lines and branches"
