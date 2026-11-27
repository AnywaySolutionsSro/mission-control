#!/usr/bin/env bash
# Runs the test suite with coverage and fails unless every TOTAL column
# (regions, functions, lines, branches) is 100.00%.
set -euo pipefail

cd "$(dirname "$0")/.."

# Files excluded from the gate: build products, tests, and the @main wiring file.
IGNORE_REGEX='(\.build|Tests|MissionControlApp\.swift)'

swift test --enable-code-coverage --parallel

CODECOV_JSON="$(swift test --show-codecov-path)"
PROFDATA="$(dirname "$CODECOV_JSON")/default.profdata"
BIN_DIR="$(swift build --show-bin-path)"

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

# Percent columns, in order: regions, functions, lines, branches.
# llvm-cov prints "-" for a column with nothing to count, which is not a miss.
read -r -a PERCENTS <<<"$(awk '{ for (i = 2; i <= NF; i++) if ($i ~ /%$/ || $i == "-") printf "%s ", $i }' <<<"$TOTAL")"
if [[ ${#PERCENTS[@]} -ne 4 ]]; then
    echo "$REPORT"
    echo "coverage: expected 4 percent columns in TOTAL row, got ${#PERCENTS[@]}" >&2
    exit 1
fi

for percent in "${PERCENTS[@]}"; do
    if [[ "$percent" != "100.00%" && "$percent" != "-" ]]; then
        echo "$REPORT"
        echo "coverage: FAILED, TOTAL is not 100.00% (regions functions lines branches: ${PERCENTS[*]})" >&2
        exit 1
    fi
done

echo "$TOTAL"
echo "coverage: OK, 100.00% regions, functions, lines and branches"
