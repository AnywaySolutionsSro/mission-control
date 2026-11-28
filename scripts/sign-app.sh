#!/usr/bin/env bash
# Re-signs an already built (ad hoc) AI Mission Control.app with a Developer ID, inside out:
# Sparkle's XPC services, Autoupdate and Updater.app, each framework, the helper
# executables, the main executable, then the bundle. Hardened runtime and a secure
# timestamp throughout. Pure shell plus Apple tools: it never builds or runs project code,
# which is why the release workflow may run it next to the signing secrets.
#
#   scripts/sign-app.sh "build/AI Mission Control.app"
#
# Inputs:
#   MC_SIGN_IDENTITY   the codesign identity, e.g. "Developer ID Application: … (TEAMID)".
#                      "-" (ad hoc) only with MC_DRY_RUN=1, which is refused on CI.
#   MC_SIGN_KEYCHAIN   optional keychain file holding the identity (CI: the temporary keychain)
#   APPLE_TEAM_ID      optional; if set, every signature must carry this team
#   MC_ENTITLEMENTS    the entitlements file for the main executable and the bundle, or "none".
#                      Default: Resources/MissionControl.entitlements when it exists. The release
#                      workflow passes the file from the TAGGED commit (an app input), while this
#                      script itself always comes from main.
set -euo pipefail
set +x

cd "$(dirname "$0")/.."

readonly BUNDLE_ID="app.missioncontrol.MissionControl"
readonly MAIN_EXECUTABLE="MissionControl"
readonly DEFAULT_ENTITLEMENTS="Resources/MissionControl.entitlements"
readonly HELPER_NAME_RE='^[A-Za-z0-9][A-Za-z0-9._-]*$'

log() { printf 'sign-app: %s\n' "$*"; }
fail() { printf 'sign-app: FAILED, %s\n' "$*" >&2; exit 1; }

is_dry_run() { [[ "${MC_DRY_RUN:-0}" == "1" ]]; }

identity="${MC_SIGN_IDENTITY:-}"
entitlements_file=""
signed=()

check_inputs() {
    [[ -n "$identity" ]] || fail "MC_SIGN_IDENTITY is unset"
    if [[ "$identity" == "-" ]]; then
        is_dry_run || fail "an ad hoc identity is only allowed with MC_DRY_RUN=1"
        [[ "${GITHUB_ACTIONS:-}" != "true" ]] || fail "MC_DRY_RUN=1 is not allowed on CI"
        log "DRY RUN: ad hoc signature, no timestamp; never ship this"
    fi
    if [[ -n "${MC_SIGN_KEYCHAIN:-}" ]]; then
        [[ -f "$MC_SIGN_KEYCHAIN" ]] || fail "MC_SIGN_KEYCHAIN is not a file"
    fi
    case "${MC_ENTITLEMENTS:-}" in
    "") if [[ -f "$DEFAULT_ENTITLEMENTS" ]]; then entitlements_file="$DEFAULT_ENTITLEMENTS"; fi ;;
    none) entitlements_file="" ;;
    *)
        [[ -f "$MC_ENTITLEMENTS" && ! -L "$MC_ENTITLEMENTS" ]] || fail "MC_ENTITLEMENTS is not a file"
        entitlements_file="$MC_ENTITLEMENTS"
        ;;
    esac
    if [[ -n "$entitlements_file" ]]; then
        plutil -lint "$entitlements_file" >/dev/null || fail "$entitlements_file is not a valid plist"
        log "entitlements: $entitlements_file"
    fi
}

# The bundle must be a real .app directory whose symlinks all stay inside it.
check_bundle() {
    local app="$1" root link target
    [[ "$app" == *.app && -d "$app" && ! -L "$app" ]] || fail "'$app' is not an .app directory"
    [[ "$(plutil -extract CFBundleIdentifier raw -o - "$app/Contents/Info.plist" 2>/dev/null)" == "$BUNDLE_ID" ]] \
        || fail "'$app' is not $BUNDLE_ID"
    [[ -f "$app/Contents/MacOS/$MAIN_EXECUTABLE" ]] || fail "'$app' has no $MAIN_EXECUTABLE executable"
    root="$(cd "$app" && pwd -P)"
    while IFS= read -r -d '' link; do
        target="$(readlink "$link")"
        [[ "$target" != /* ]] || fail "absolute symlink in the bundle: ${link#"$app"/}"
        target="$(realpath "$link" 2>/dev/null)" || fail "dangling symlink in the bundle: ${link#"$app"/}"
        [[ "$target" == "$root"/* ]] || fail "symlink leaves the bundle: ${link#"$app"/}"
    done < <(find "$app" -type l -print0)
}

codesign_item() {
    local path="$1"
    shift
    local args=(--force --sign "$identity" --options runtime)
    if [[ "$identity" == "-" ]]; then args+=(--timestamp=none); else args+=(--timestamp); fi
    if [[ -n "${MC_SIGN_KEYCHAIN:-}" ]]; then args+=(--keychain "$MC_SIGN_KEYCHAIN"); fi
    codesign "${args[@]}" "$@" "$path"
    signed+=("$path")
}

# Sparkle 2: XPC services (keeping their own entitlements), Autoupdate, Updater.app, then
# the framework itself. Other frameworks are signed as a whole.
sign_framework() {
    local framework="$1" current="$1/Versions/Current" xpc
    if [[ -d "$current/XPCServices" ]]; then
        for xpc in "$current/XPCServices"/*.xpc; do
            [[ -d "$xpc" ]] || continue
            codesign_item "$xpc" --preserve-metadata=entitlements
        done
    fi
    if [[ -f "$current/Autoupdate" ]]; then codesign_item "$current/Autoupdate"; fi
    if [[ -d "$current/Updater.app" ]]; then codesign_item "$current/Updater.app"; fi
    codesign_item "$framework"
}

sign_frameworks() {
    local dir="$1/Contents/Frameworks" item
    [[ -d "$dir" ]] || return 0
    for item in "$dir"/*; do
        [[ -e "$item" ]] || continue
        case "$item" in
        *.framework) sign_framework "$item" ;;
        *.dylib) codesign_item "$item" ;;
        *) fail "unexpected item in Contents/Frameworks: ${item##*/}" ;;
        esac
    done
}

sign_executables() {
    local app="$1" helper name entitlements=()
    if [[ -n "$entitlements_file" ]]; then entitlements=(--entitlements "$entitlements_file"); fi
    for helper in "$app/Contents/MacOS"/*; do
        name="${helper##*/}"
        [[ "$name" != "$MAIN_EXECUTABLE" ]] || continue
        [[ -f "$helper" && "$name" =~ $HELPER_NAME_RE ]] || fail "unexpected item in Contents/MacOS: $name"
        codesign_item "$helper" --identifier "$BUNDLE_ID.$name"
    done
    codesign_item "$app/Contents/MacOS/$MAIN_EXECUTABLE" --identifier "$BUNDLE_ID" ${entitlements[@]+"${entitlements[@]}"}
    codesign_item "$app" --identifier "$BUNDLE_ID" ${entitlements[@]+"${entitlements[@]}"}
}

# Every signed item: valid, and with a real identity a Developer ID authority, the
# hardened runtime, a secure timestamp and (if given) the expected team.
verify() {
    local app="$1" item details
    codesign --verify --strict --deep --verbose=2 "$app" || fail "codesign verification failed"
    is_dry_run && [[ "$identity" == "-" ]] && return 0
    for item in "${signed[@]}"; do
        details="$(codesign --display --verbose=2 "$item" 2>&1)"
        grep -q '^Authority=Developer ID Application: ' <<<"$details" \
            || fail "${item#"$app"/} is not signed with a Developer ID Application certificate"
        grep -Eq '^CodeDirectory .*flags=0x[0-9a-f]+\(.*runtime.*\)' <<<"$details" \
            || fail "${item#"$app"/} lacks the hardened runtime"
        grep -q '^Timestamp=' <<<"$details" || fail "${item#"$app"/} has no secure timestamp"
        if [[ -n "${APPLE_TEAM_ID:-}" ]]; then
            grep -qx "TeamIdentifier=$APPLE_TEAM_ID" <<<"$details" \
                || fail "${item#"$app"/} is not signed by team APPLE_TEAM_ID"
        fi
    done
}

main() {
    [[ $# -eq 1 ]] || fail "usage: sign-app.sh <path to AI Mission Control.app>"
    local app="${1%/}"
    check_inputs
    check_bundle "$app"
    sign_frameworks "$app"
    sign_executables "$app"
    verify "$app"
    log "signed ${#signed[@]} items in $app"
}

main "$@"
