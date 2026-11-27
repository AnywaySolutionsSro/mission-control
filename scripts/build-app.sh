#!/usr/bin/env bash
# Builds build/Mission Control.app from the SwiftPM release products and signs it ad hoc.
#
# The merge gate (scripts/check.sh) runs first and a failure stops the build.
# MC_SKIP_CHECK=1 skips it for fast local iteration only; install.sh never sets it.
set -euo pipefail

cd "$(dirname "$0")/.."

readonly APP_NAME="Mission Control.app"
readonly BUILD_DIR="build"
readonly APP="$BUILD_DIR/$APP_NAME"
readonly INFO_PLIST="Resources/Info.plist"
readonly BUNDLE_ID="app.missioncontrol.MissionControl"
readonly BINARIES=(MissionControl mc-hook)

if [[ "${MC_SKIP_CHECK:-}" == "1" ]]; then
    {
        echo "##############################################################"
        echo "# WARNING: MC_SKIP_CHECK=1, the merge gate (check.sh) is SKIPPED."
        echo "# This bundle is untested. Do not install or share it."
        echo "##############################################################"
    } >&2
else
    scripts/check.sh
fi

swift build -c release
bin_path="$(swift build -c release --show-bin-path)"

for binary in "${BINARIES[@]}"; do
    if [[ ! -x "$bin_path/$binary" ]]; then
        echo "build-app: missing release product $bin_path/$binary" >&2
        exit 1
    fi
done
plutil -lint "$INFO_PLIST" >/dev/null

# Assemble in a private staging directory, then swap it into place, so a failed build
# never leaves a half-built bundle at build/Mission Control.app.
mkdir -p "$BUILD_DIR"
staging="$(mktemp -d "$BUILD_DIR/.staging.XXXXXX")"
trap 'rm -rf "$staging"' EXIT
staged_app="$staging/$APP_NAME"

mkdir -p "$staged_app/Contents/MacOS" "$staged_app/Contents/Resources"
cp "$INFO_PLIST" "$staged_app/Contents/Info.plist"
printf 'APPL????' > "$staged_app/Contents/PkgInfo"
for binary in "${BINARIES[@]}"; do
    install -m 0755 "$bin_path/$binary" "$staged_app/Contents/MacOS/$binary"
done

# Ad hoc signatures, helper first, then the bundle (which seals the helper and Info.plist).
# Hardened runtime is kept: both binaries link only system libraries.
codesign --force --sign - --options runtime --identifier "$BUNDLE_ID.mc-hook" \
    "$staged_app/Contents/MacOS/mc-hook"
codesign --force --sign - --options runtime --identifier "$BUNDLE_ID" \
    "$staged_app/Contents/MacOS/MissionControl"
codesign --force --sign - --options runtime --identifier "$BUNDLE_ID" "$staged_app"
codesign --verify --strict --deep "$staged_app"

rm -rf "$APP"
mv "$staged_app" "$APP"

echo "build-app: built $(pwd)/$APP"
