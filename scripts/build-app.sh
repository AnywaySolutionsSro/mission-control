#!/usr/bin/env bash
# Builds build/Octopod.app from the SwiftPM release products, with Sparkle.framework
# embedded, and signs it inside-out.
#
# Environment (the contract with the release workflow):
#   MC_SIGN_IDENTITY       codesign identity; "-" (default) signs ad hoc for local use. Any
#                          other value is a release build: hardened runtime, secure timestamp,
#                          and MC_SPARKLE_PUBLIC_KEY becomes mandatory.
#   MC_SPARKLE_PUBLIC_KEY  the base64 EdDSA public key that updates must be signed with. Without
#                          it (ad hoc builds only) the app leaves updates off and logs why.
#   MC_VERSION             CFBundleShortVersionString, MAJOR.MINOR.PATCH with two-digit MINOR
#                          and PATCH (e.g. 1.00.00); default 0.00.00 (development).
#   MC_BUILD               CFBundleVersion, MAJOR*10000+MINOR*100+PATCH (e.g. 10000); default 0.
#   MC_DEV                 1 marks a local development build (scripts/dev.sh): it is named
#                          "Octopod Dev" and has the DEV-ribboned icon, so it cannot
#                          be mistaken for the released app. The bundle identifier stays the
#                          same, so it shares the released app's data and settings. Ad hoc only.
#
# The merge gate (scripts/check.sh) runs first and a failure stops the build.
# MC_SKIP_CHECK=1 skips it for fast local ad hoc iteration only: a signed release build
# refuses it, and install.sh never sets it.
set -euo pipefail

cd "$(dirname "$0")/.."

readonly APP_NAME="Octopod.app"
readonly BUILD_DIR="build"
readonly APP="$BUILD_DIR/$APP_NAME"
readonly INFO_PLIST="Resources/Info.plist"
readonly ENTITLEMENTS="Resources/Octopod.entitlements"
readonly ICON="Resources/AppIcon.icns"
readonly DEV_ICON="Resources/AppIcon-Dev.icns"
readonly DEV_NAME="Octopod Dev"
readonly BUNDLE_ID="app.missioncontrol.MissionControl"
readonly BINARIES=(Octopod mc-relay octopod-agentd)
readonly KEY_PLACEHOLDER="__SPARKLE_PUBLIC_ED_KEY__"
readonly FRAMEWORKS_RPATH="@executable_path/../Frameworks"
readonly LAUNCH_CHECK_SECONDS=2

readonly SIGN_IDENTITY="${MC_SIGN_IDENTITY:--}"
readonly SPARKLE_KEY="${MC_SPARKLE_PUBLIC_KEY:-}"
readonly VERSION="${MC_VERSION:-0.00.00}"
readonly BUILD="${MC_BUILD:-0}"
readonly DEV="${MC_DEV:-}"

die() {
    echo "build-app: $*" >&2
    exit 1
}

is_release() { [[ "$SIGN_IDENTITY" != "-" ]]; }
is_dev() { [[ "$DEV" == "1" ]]; }

# --- inputs, checked before anything is built ----------------------------------------

[[ -n "$SIGN_IDENTITY" ]] || die "MC_SIGN_IDENTITY is empty (use - for ad hoc)"
[[ -z "$DEV" || "$DEV" == "1" ]] || die "MC_DEV must be 1 or unset, got '$DEV'"
[[ "$VERSION" =~ ^(0|[1-9][0-9]*)\.([0-9]{2})\.([0-9]{2})$ ]] \
    || die "MC_VERSION must be MAJOR.MINOR.PATCH with two-digit MINOR and PATCH and no leading zero in MAJOR (e.g. 1.00.00), got '$VERSION'"
expected_build=$(( 10#${BASH_REMATCH[1]} * 10000 + 10#${BASH_REMATCH[2]} * 100 + 10#${BASH_REMATCH[3]} ))
[[ "$BUILD" =~ ^(0|[1-9][0-9]{0,8})$ ]] || die "MC_BUILD must be a non-negative integer, got '$BUILD'"
[[ "$BUILD" == "$expected_build" ]] \
    || die "MC_BUILD must be MAJOR*10000+MINOR*100+PATCH = $expected_build for $VERSION, got $BUILD"

if [[ -n "$SPARKLE_KEY" ]]; then
    # An Ed25519 public key: 32 bytes, so 44 base64 characters ending in one "=".
    if ! [[ "$SPARKLE_KEY" =~ ^[A-Za-z0-9+/]{43}=$ ]] \
        || [[ "$(printf '%s' "$SPARKLE_KEY" | base64 -D | wc -c | tr -d ' ')" != 32 ]]; then
        die "MC_SPARKLE_PUBLIC_KEY is not a base64 Ed25519 public key"
    fi
fi
if is_release; then
    ! is_dev || die "MC_DEV=1 is refused for a signed release build (MC_SIGN_IDENTITY must be -)"
    [[ -n "$SPARKLE_KEY" ]] || die "MC_SPARKLE_PUBLIC_KEY is required for a signed release build"
    [[ "$BUILD" != 0 ]] || die "a signed release build needs MC_VERSION and MC_BUILD"
    [[ "${MC_SKIP_CHECK:-}" != "1" ]] || die "MC_SKIP_CHECK=1 is refused for a signed release build"
fi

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
    [[ -x "$bin_path/$binary" ]] || die "missing release product $bin_path/$binary"
done
[[ -d "$bin_path/Sparkle.framework" ]] || die "missing $bin_path/Sparkle.framework"
plutil -lint "$INFO_PLIST" >/dev/null
plutil -lint "$ENTITLEMENTS" >/dev/null
[[ -s "$ICON" && -s "$DEV_ICON" ]] || die "missing $ICON or $DEV_ICON (swift scripts/make-icon.swift)"

# --- assemble ------------------------------------------------------------------------

# Everything temporary (the staging bundle, the launch check's root and host) is removed on
# any exit, including a failure or an interrupt part-way through.
staging=""
check_dir=""
check_pid=""
check_server=""
check_tmux=""
cleanup() {
    if [[ -n "$check_pid" ]]; then
        kill -TERM "$check_pid" 2>/dev/null || true
    fi
    # The launch check's private tmux server, on every exit path. Never the user's own.
    if [[ -n "$check_server" && -n "$check_tmux" ]]; then
        "$check_tmux" -L "$check_server" kill-server 2>/dev/null || true
    fi
    if [[ -n "$check_dir" ]]; then
        rm -rf "$check_dir"
    fi
    if [[ -n "$staging" ]]; then
        rm -rf "$staging"
    fi
}
trap cleanup EXIT

# Assemble in a private staging directory, then swap it into place, so a failed build
# never leaves a half-built bundle at build/Octopod.app.
mkdir -p "$BUILD_DIR"
staging="$(mktemp -d "$BUILD_DIR/.staging.XXXXXX")"
staged_app="$staging/$APP_NAME"
contents="$staged_app/Contents"

mkdir -p "$contents/MacOS" "$contents/Resources" "$contents/Frameworks"
cp "$INFO_PLIST" "$contents/Info.plist"
plutil -replace CFBundleShortVersionString -string "$VERSION" "$contents/Info.plist"
plutil -replace CFBundleVersion -string "$BUILD" "$contents/Info.plist"
if [[ -n "$SPARKLE_KEY" ]]; then
    plutil -replace SUPublicEDKey -string "$SPARKLE_KEY" "$contents/Info.plist"
else
    echo "build-app: no MC_SPARKLE_PUBLIC_KEY, this build leaves self-update off" >&2
fi
[[ "$(plutil -extract SUPublicEDKey raw "$contents/Info.plist")" != "$KEY_PLACEHOLDER" ]] || ! is_release \
    || die "the Sparkle key placeholder is still in Info.plist"
if is_dev; then
    plutil -replace CFBundleName -string "$DEV_NAME" "$contents/Info.plist"
    plutil -replace CFBundleDisplayName -string "$DEV_NAME" "$contents/Info.plist"
    cp "$DEV_ICON" "$contents/Resources/AppIcon.icns"
else
    cp "$ICON" "$contents/Resources/AppIcon.icns"
fi
# The bundle must name its icon and carry it, or Finder and the Dock show a blank app.
icon_name="$(plutil -extract CFBundleIconFile raw "$contents/Info.plist")"
[[ -s "$contents/Resources/${icon_name%.icns}.icns" ]] \
    || die "Info.plist names icon '$icon_name' but the bundle has no Resources/${icon_name%.icns}.icns"
printf 'APPL????' > "$contents/PkgInfo"
for binary in "${BINARIES[@]}"; do
    install -m 0755 "$bin_path/$binary" "$contents/MacOS/$binary"
done

# Sparkle, with its symlinks, Autoupdate and Updater.app kept inside it. Not shipped:
# headers and module maps (build inputs), and the XPC services, which only sandboxed apps
# use (Sparkle documents removing them otherwise; no SUEnable*Service key is set).
framework="$contents/Frameworks/Sparkle.framework"
ditto "$bin_path/Sparkle.framework" "$framework"
rm -rf "$framework/Headers" "$framework/PrivateHeaders" "$framework/Modules" "$framework/XPCServices" \
    "$framework/Versions/B/Headers" "$framework/Versions/B/PrivateHeaders" "$framework/Versions/B/Modules" \
    "$framework/Versions/B/XPCServices"

# The app finds Sparkle only in its own Frameworks directory.
main_binary="$contents/MacOS/Octopod"
while read -r rpath; do
    install_name_tool -delete_rpath "$rpath" "$main_binary"
done < <(otool -l "$main_binary" | awk '/cmd LC_RPATH/ { getline; getline; print $2 }')
install_name_tool -add_rpath "$FRAMEWORKS_RPATH" "$main_binary"

# --- sign, inside-out ----------------------------------------------------------------

# Every embedded piece is re-signed with the same identity. A release gets the hardened
# runtime and a secure timestamp. An ad hoc build cannot have the hardened runtime: ad hoc
# signatures carry no Team ID, and the runtime's library validation then refuses to load
# Sparkle.framework ("different Team IDs") even though it is signed ad hoc too. The only
# way around that, com.apple.security.cs.disable-library-validation, is not used.
sign_flags=(--force --sign "$SIGN_IDENTITY")
if is_release; then
    sign_flags+=(--options runtime --timestamp)
fi
sign() { codesign "${sign_flags[@]}" "$@"; }

# Sparkle's own order (sparkle-project.org/documentation/sandboxing/#code-signing), less
# the XPC services removed above.
sparkle="$framework/Versions/B"
sign "$sparkle/Autoupdate"
sign "$sparkle/Updater.app"
sign "$framework"

# The forced command behind the app's SSH key. It gets no entitlements.
sign --identifier "$BUNDLE_ID.mc-relay" "$contents/MacOS/mc-relay"
# The per-session broker that outlives the app. No entitlements either.
sign --identifier "$BUNDLE_ID.octopod-agentd" "$contents/MacOS/octopod-agentd"
sign --identifier "$BUNDLE_ID" --entitlements "$ENTITLEMENTS" "$main_binary"
sign --identifier "$BUNDLE_ID" --entitlements "$ENTITLEMENTS" "$staged_app"

codesign --verify --strict --deep "$staged_app"

# Launch check: the headless host must load (dyld, Sparkle, signatures) and keep running.
# It runs with a private temporary root and tmux server name, never the user's own, and a
# temporary home (HOME, and CFFIXED_USER_HOME, which Foundation's NSHomeDirectory honours),
# so it never reads or writes the real one. MC_INITIATIVE=off keeps the supervisor's checks
# (brew, npm, pnpm, pip, softwareupdate) from running, and BROWSER, GH_BROWSER, GIT_EDITOR,
# EDITOR, VISUAL and PAGER are /usr/bin/true, so nothing it starts can open a window, and
# CLAUDE_CONFIG_DIR, CODEX_HOME, ZDOTDIR and XDG_CONFIG_HOME are unset, so no agent or shell
# config is read from outside the temporary home. PATH is fixed to the system folders, and
# the config names `claudePath` and `codexPath` that do not exist, so no agent is ever found
# or asked anything (the inventory probes only a configured agent, AgentInventory.locate),
# however long the check runs. The temporary root, the host and the private tmux server are
# cleaned up by the EXIT trap whatever happens.
launch_check() {
    local base="${TMPDIR:-/tmp}" status=0
    local server="mc-build-$$"
    check_dir="$(mktemp -d "${base%/}/mc-build.XXXXXX")" || return 1
    mkdir -m 700 "$check_dir/root" "$check_dir/projects" "$check_dir/home" || return 1
    # The check starts no session, so it needs no agent (a build machine may not have one):
    # the host gets its own config naming agents inside the check's folder that do not
    # exist, and the real tmux.
    local tmux_bin
    tmux_bin="$(command -v tmux)" || { echo "build-app: tmux is required for the launch check" >&2; return 1; }
    check_tmux="$tmux_bin"
    check_server="$server"
    jq -n --arg tmux "$tmux_bin" --arg projects "$check_dir/projects" --arg none "$check_dir/no-agents" '{
        projectRoots: [$projects],
        ntfy: {server: "https://ntfy.sh", topic: "mc-build-unused-topic", enabled: false},
        claudePath: ($none + "/claude"),
        codexPath: ($none + "/codex"),
        tmuxPath: $tmux
    }' > "$check_dir/root/config.json"
    chmod 600 "$check_dir/root/config.json"
    env -u CLAUDE_CONFIG_DIR -u CODEX_HOME -u ZDOTDIR -u XDG_CONFIG_HOME \
        PATH="/usr/bin:/bin:/usr/sbin:/sbin" HOME="$check_dir/home" CFFIXED_USER_HOME="$check_dir/home" \
        BROWSER=/usr/bin/true GH_BROWSER=/usr/bin/true GIT_EDITOR=/usr/bin/true \
        EDITOR=/usr/bin/true VISUAL=/usr/bin/true PAGER=/usr/bin/true \
        MC_HOST_ROOT="$check_dir/root" MC_TMUX_SERVER="$server" MC_INITIATIVE=off \
        "$main_binary" --host-only 2>"$check_dir/err" &
    check_pid=$!
    sleep "$LAUNCH_CHECK_SECONDS"
    if ! kill -0 "$check_pid" 2>/dev/null; then
        wait "$check_pid" || status=$?
        check_pid=""
        echo "build-app: the bundle exited during the launch check (status $status):" >&2
        cat "$check_dir/err" >&2
        return 1
    fi
    kill -TERM "$check_pid"
    wait "$check_pid" || status=$?
    check_pid=""
    "$tmux_bin" -L "$server" kill-server 2>/dev/null || true
    [[ $status -eq 0 ]] || { echo "build-app: the host exited with $status after SIGTERM" >&2; return 1; }
}
launch_check || die "launch check failed"

if is_release; then
    # Informational: Gatekeeper rejects the bundle until it is notarised and stapled.
    spctl -a -vv "$staged_app" || echo "build-app: spctl rejects the bundle (expected before notarisation)" >&2
fi

rm -rf "$APP"
mv "$staged_app" "$APP"

kind="$(if is_dev; then echo ", dev"; fi)"
echo "build-app: built $(pwd)/$APP ($VERSION, build $BUILD, identity $SIGN_IDENTITY$kind)"
