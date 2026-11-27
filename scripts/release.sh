#!/usr/bin/env bash
# Turns a Developer ID signed build/Mission Control.app into a release: notarise, staple,
# zip, Sparkle-sign, write appcast.xml and SHA256SUMS, and publish them as a GitHub Release.
# The release workflow (.github/workflows/release.yml) runs exactly these commands, and
# you can run them on your own Mac too. See docs/RELEASING.md.
#
#   scripts/release.sh version <tag>                 prints MC_VERSION=… and MC_BUILD=… for a tag
#   scripts/release.sh latest-tag                    prints the highest release tag among the
#                                                    tag names on stdin (nothing if none)
#   scripts/release.sh next-version <latest> <branch>
#                                                    prints the tag a merge of <branch> into main
#                                                    releases, or nothing (no release)
#   scripts/release.sh package                       notarise, staple, zip, sign, appcast into build/release/
#   scripts/release.sh publish <tag>                 uploads build/release/ as the GitHub Release <tag>
#
# Versions: tags are vMAJOR.MINOR.PATCH with two-digit MINOR and PATCH (v1.00.00).
#   MC_VERSION = the tag without "v" (CFBundleShortVersionString, sparkle:shortVersionString)
#   MC_BUILD   = MAJOR*10000 + MINOR*100 + PATCH (CFBundleVersion, sparkle:version)
# Branch merged into main -> bump: features/* MINOR, hotfix/* and bug/* PATCH, major/* MAJOR,
# anything else no release. With no release tag yet, the first release is v1.00.00.
#
# Secrets come only from the environment or the Keychain, never from arguments:
#   MC_NOTARY_PROFILE      notarytool Keychain profile (xcrun notarytool store-credentials)
#   MC_NOTARY_KEYCHAIN     optional keychain file holding that profile (CI: the temp keychain)
#   SPARKLE_PRIVATE_ED_KEY optional; without it sign_update reads the key from your login Keychain
# Other inputs:
#   MC_VERSION, MC_BUILD   must match the bundle's Info.plist (set them for build-app.sh too)
#   MC_SPARKLE_PUBLIC_KEY  optional; if set, must equal the bundle's SUPublicEDKey
#   APPLE_TEAM_ID          optional; if set, must equal the bundle's signing team
#   SPARKLE_BIN            optional directory with sign_update; otherwise the pinned Sparkle
#                          release is downloaded and its SHA-256 checked
#   MC_RELEASE_REPO        owner/name, default AnywaySolutionsSro/mission-control
#   MC_DRY_RUN=1           skip notarisation, stapling and Developer ID checks (ad hoc bundles);
#                          a dry-run package can never be published. Refused on CI.
set -euo pipefail
set +x
umask 077

cd "$(dirname "$0")/.."

readonly APP="build/Mission Control.app"
readonly OUT_DIR="build/release"
readonly DRY_RUN_MARKER="$OUT_DIR/.dry-run"
readonly BUNDLE_ID="app.missioncontrol.MissionControl"
readonly MIN_SYSTEM_VERSION="26.0"
readonly REPO="${MC_RELEASE_REPO:-AnywaySolutionsSro/mission-control}"
readonly SPARKLE_VERSION="2.10.1"
readonly SPARKLE_SHA256="1a856d2a9edb8e628de88121d7be04cf0e2167f8641650b78fca00b14244cf27"
readonly SPARKLE_URL="https://github.com/sparkle-project/Sparkle/releases/download/$SPARKLE_VERSION/Sparkle-$SPARKLE_VERSION.tar.xz"
# MAJOR has no leading zero and at most 4 digits; MINOR and PATCH are exactly 2 digits.
readonly VERSION_RE='^(0|[1-9][0-9]{0,3})\.[0-9]{2}\.[0-9]{2}$'
readonly FIRST_TAG="v1.00.00"
readonly MAX_MAJOR=9999
readonly MAX_PART=99
# What may follow a release prefix in a branch name; anything else (spaces, newlines, $, `,
# quotes) makes the branch "other", which never releases.
readonly BRANCH_REST_RE='^[A-Za-z0-9][A-Za-z0-9._/-]{0,199}$'
readonly REPO_RE='^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$'
# Ed25519: a 32-byte public key and a 64-byte signature, base64.
readonly PUBLIC_KEY_RE='^[A-Za-z0-9+/]{43}=$'
readonly SIGNATURE_RE='^[A-Za-z0-9+/]{86}==$'

# Read the Sparkle private key once and drop it from the environment, so no child
# process (notarytool, ditto, curl, gh) ever inherits it.
ed_key="${SPARKLE_PRIVATE_ED_KEY:-}"
unset SPARKLE_PRIVATE_ED_KEY

work=""
cleanup() {
    ed_key=""
    if [[ -n "$work" ]]; then rm -rf "$work"; fi
}
trap cleanup EXIT

log() { printf 'release: %s\n' "$*"; }
fail() { printf 'release: FAILED, %s\n' "$*" >&2; exit 1; }

is_dry_run() { [[ "${MC_DRY_RUN:-0}" == "1" ]]; }

plist_value() {
    plutil -extract "$1" raw -o - "$APP/Contents/Info.plist" 2>/dev/null || true
}

# v1.02.03 -> 1.02.03, or fails.
version_from_tag() {
    local tag="$1"
    [[ "$tag" == v* ]] || fail "tag '$tag' does not start with v"
    local version="${tag#v}"
    [[ "$version" =~ $VERSION_RE ]] || fail "tag '$tag' is not vMAJOR.MINOR.PATCH with two-digit MINOR and PATCH (v1.00.00)"
    printf '%s' "$version"
}

# 1.02.03 -> 10203. MINOR and PATCH are below 100, so the order is strictly that of the versions.
build_number() {
    local major minor patch
    IFS=. read -r major minor patch <<<"$1"
    printf '%d' $((10#$major * 10000 + 10#$minor * 100 + 10#$patch))
}

cmd_version() {
    [[ $# -eq 1 ]] || fail "usage: release.sh version <tag>"
    local version
    version="$(version_from_tag "$1")"
    printf 'MC_VERSION=%s\nMC_BUILD=%s\n' "$version" "$(build_number "$version")"
}

# Highest valid release tag among the names on stdin; other names are ignored.
cmd_latest_tag() {
    [[ $# -eq 0 ]] || fail "usage: release.sh latest-tag < tag-names"
    local name best="" best_build=-1 build
    while IFS= read -r name || [[ -n "$name" ]]; do
        [[ "$name" == v* && "${name#v}" =~ $VERSION_RE ]] || continue
        build="$(build_number "${name#v}")"
        if ((build > best_build)); then
            best="$name"
            best_build="$build"
        fi
    done
    printf '%s' "$best"
}

# major | minor | patch | none
bump_kind() {
    local branch="$1" prefix rest
    prefix="${branch%%/*}"
    rest="${branch#*/}"
    [[ "$branch" == */* && "$rest" =~ $BRANCH_REST_RE ]] || { printf 'none'; return 0; }
    case "$prefix" in
    major) printf 'major' ;;
    features) printf 'minor' ;;
    hotfix | bug) printf 'patch' ;;
    *) printf 'none' ;;
    esac
}

cmd_next_version() {
    [[ $# -eq 2 ]] || fail "usage: release.sh next-version <latest-tag or \"\"> <branch>"
    local latest="$1" kind
    kind="$(bump_kind "$2")"
    [[ "$kind" != none ]] || return 0
    if [[ -z "$latest" ]]; then
        printf '%s' "$FIRST_TAG"
        return 0
    fi
    local version major minor patch
    version="$(version_from_tag "$latest")"
    IFS=. read -r major minor patch <<<"$version"
    major=$((10#$major))
    minor=$((10#$minor))
    patch=$((10#$patch))
    case "$kind" in
    major) major=$((major + 1)) minor=0 patch=0 ;;
    minor) minor=$((minor + 1)) patch=0 ;;
    patch) patch=$((patch + 1)) ;;
    esac
    ((major <= MAX_MAJOR)) || fail "MAJOR would exceed $MAX_MAJOR after $latest"
    ((minor <= MAX_PART)) || fail "MINOR would exceed $MAX_PART after $latest; release a major/* branch"
    ((patch <= MAX_PART)) || fail "PATCH would exceed $MAX_PART after $latest; release a features/* branch"
    printf 'v%d.%02d.%02d' "$major" "$minor" "$patch"
}

check_inputs() {
    [[ "$REPO" =~ $REPO_RE ]] || fail "MC_RELEASE_REPO '$REPO' is not owner/name"
    [[ "${MC_VERSION:-}" =~ $VERSION_RE ]] || fail "MC_VERSION is unset or not MAJOR.MINOR.PATCH (1.00.00)"
    [[ "${MC_BUILD:-}" == "$(build_number "$MC_VERSION")" ]] \
        || fail "MC_BUILD must be $(build_number "$MC_VERSION") for $MC_VERSION (release.sh version v$MC_VERSION)"
    if is_dry_run; then
        [[ "${GITHUB_ACTIONS:-}" != "true" ]] || fail "MC_DRY_RUN=1 is not allowed on CI"
        log "DRY RUN: no notarisation, no stapling, no Developer ID checks; never publish this"
    else
        [[ -n "${MC_NOTARY_PROFILE:-}" ]] || fail "MC_NOTARY_PROFILE is unset"
    fi
    [[ -d "$APP" ]] || fail "$APP not found, run scripts/build-app.sh first"
}

check_bundle_plist() {
    local key expected actual
    for pair in "CFBundleIdentifier=$BUNDLE_ID" "CFBundleShortVersionString=$MC_VERSION" \
        "CFBundleVersion=$MC_BUILD" "LSMinimumSystemVersion=$MIN_SYSTEM_VERSION" \
        "SUFeedURL=https://github.com/$REPO/releases/latest/download/appcast.xml"; do
        key="${pair%%=*}"
        expected="${pair#*=}"
        actual="$(plist_value "$key")"
        [[ "$actual" == "$expected" ]] || fail "Info.plist $key is '$actual', expected '$expected'"
    done
    local public_key
    public_key="$(plist_value SUPublicEDKey)"
    [[ "$public_key" =~ $PUBLIC_KEY_RE ]] || fail "Info.plist SUPublicEDKey is missing or not an Ed25519 key"
    if [[ -n "${MC_SPARKLE_PUBLIC_KEY:-}" && "$public_key" != "$MC_SPARKLE_PUBLIC_KEY" ]]; then
        fail "Info.plist SUPublicEDKey differs from MC_SPARKLE_PUBLIC_KEY"
    fi
}

check_code_signature() {
    codesign --verify --strict --deep "$APP" || fail "codesign verification failed"
    is_dry_run && return 0
    local details
    details="$(codesign --display --verbose=2 "$APP" 2>&1)"
    grep -q '^Authority=Developer ID Application: ' <<<"$details" \
        || fail "the bundle is not signed with a Developer ID Application certificate"
    grep -Eq '^CodeDirectory .*flags=0x[0-9a-f]+\(.*runtime.*\)' <<<"$details" \
        || fail "the bundle is not signed with the hardened runtime"
    if [[ -n "${APPLE_TEAM_ID:-}" ]]; then
        grep -qx "TeamIdentifier=$APPLE_TEAM_ID" <<<"$details" \
            || fail "the bundle's TeamIdentifier is not APPLE_TEAM_ID"
    fi
}

notarise() {
    local args=(--keychain-profile "$MC_NOTARY_PROFILE")
    if [[ -n "${MC_NOTARY_KEYCHAIN:-}" ]]; then args+=(--keychain "$MC_NOTARY_KEYCHAIN"); fi
    local upload="$work/notarize.zip" result status submission
    ditto -c -k --keepParent "$APP" "$upload"
    log "submitting to the Apple notary service and waiting"
    result="$(xcrun notarytool submit "$upload" "${args[@]}" --wait --timeout 60m --output-format json)" \
        || fail "notarytool submit failed"
    status="$(plutil -extract status raw -o - - <<<"$result" 2>/dev/null || true)"
    submission="$(plutil -extract id raw -o - - <<<"$result" 2>/dev/null || true)"
    if [[ "$status" != "Accepted" ]]; then
        if [[ -n "$submission" ]]; then xcrun notarytool log "$submission" "${args[@]}" >&2 || true; fi
        fail "notarisation status is '$status'"
    fi
    log "notarised (submission $submission)"
    xcrun stapler staple "$APP"
    xcrun stapler validate "$APP"
    spctl --assess --type execute --verbose=2 "$APP" || fail "Gatekeeper rejects the stapled bundle"
}

# Echoes the directory holding sign_update.
sparkle_bin() {
    if [[ -n "${SPARKLE_BIN:-}" ]]; then
        [[ -x "$SPARKLE_BIN/sign_update" ]] || fail "SPARKLE_BIN has no executable sign_update"
        printf '%s' "$SPARKLE_BIN"
        return 0
    fi
    local archive="$work/sparkle.tar.xz" actual
    curl --proto '=https' --tlsv1.2 -sSfL --retry 3 -o "$archive" "$SPARKLE_URL" \
        || fail "could not download Sparkle $SPARKLE_VERSION"
    actual="$(shasum -a 256 "$archive" | awk '{ print $1 }')"
    [[ "$actual" == "$SPARKLE_SHA256" ]] || fail "Sparkle archive SHA-256 mismatch ($actual)"
    mkdir "$work/sparkle"
    tar -xJf "$archive" -C "$work/sparkle" ./bin/sign_update
    printf '%s' "$work/sparkle/bin"
}

sparkle_sign() {
    local sign_update="$1/sign_update" archive="$2" signature
    if [[ -n "$ed_key" ]]; then
        signature="$(printf '%s' "$ed_key" | "$sign_update" --ed-key-file - -p "$archive")"
    else
        log "SPARKLE_PRIVATE_ED_KEY unset, signing with the key in your login Keychain" >&2
        signature="$("$sign_update" -p "$archive")"
    fi
    [[ "$signature" =~ $SIGNATURE_RE ]] || fail "sign_update did not return an Ed25519 signature"
    printf '%s' "$signature"
}

# Checks the signature against the public key embedded in the app, independently of
# sign_update: an update signed with any other key would be refused by every install.
verify_signature() {
    local public_key="$1" signature="$2" archive="$3"
    xcrun swift - "$public_key" "$signature" "$archive" <<'SWIFT' || fail "the update signature does not match the app's SUPublicEDKey"
import CryptoKit
import Foundation

let arguments = CommandLine.arguments
guard arguments.count == 4,
      let keyData = Data(base64Encoded: arguments[1]),
      let signature = Data(base64Encoded: arguments[2]),
      let key = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData),
      let archive = FileManager.default.contents(atPath: arguments[3])
else { exit(2) }
exit(key.isValidSignature(signature, for: archive) ? 0 : 1)
SWIFT
}

# Every value below is validated against a strict pattern first, so none needs escaping.
write_appcast() {
    local archive_name="$1" length="$2" signature="$3"
    local tag="v$MC_VERSION"
    local base="https://github.com/$REPO"
    local pub_date
    pub_date="$(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S +0000')"
    cat >"$OUT_DIR/appcast.xml" <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
    <channel>
        <title>Mission Control</title>
        <link>$base</link>
        <description>Mission Control releases</description>
        <language>en</language>
        <item>
            <title>Version $MC_VERSION</title>
            <pubDate>$pub_date</pubDate>
            <sparkle:version>$MC_BUILD</sparkle:version>
            <sparkle:shortVersionString>$MC_VERSION</sparkle:shortVersionString>
            <sparkle:minimumSystemVersion>$MIN_SYSTEM_VERSION</sparkle:minimumSystemVersion>
            <sparkle:fullReleaseNotesLink>$base/releases/tag/$tag</sparkle:fullReleaseNotesLink>
            <description sparkle:format="plain-text">Mission Control $MC_VERSION. Release notes: $base/releases/tag/$tag</description>
            <enclosure url="$base/releases/download/$tag/$archive_name" length="$length" type="application/octet-stream" sparkle:edSignature="$signature"/>
        </item>
    </channel>
</rss>
XML
    xmllint --noout "$OUT_DIR/appcast.xml" || fail "appcast.xml is not well-formed"
}

cmd_package() {
    [[ $# -eq 0 ]] || fail "usage: release.sh package"
    check_inputs
    work="$(mktemp -d "${TMPDIR:-/tmp}/mc-release.XXXXXX")"
    check_bundle_plist
    check_code_signature
    if is_dry_run; then log "DRY RUN: skipping notarisation and stapling"; else notarise; fi

    rm -rf "$OUT_DIR"
    mkdir -p "$OUT_DIR"
    local archive_name="MissionControl-$MC_VERSION.zip"
    local archive="$OUT_DIR/$archive_name"
    ditto -c -k --sequesterRsrc --keepParent "$APP" "$archive"

    local bin signature length
    bin="$(sparkle_bin)"
    signature="$(sparkle_sign "$bin" "$archive")"
    verify_signature "$(plist_value SUPublicEDKey)" "$signature" "$archive"
    length="$(stat -f '%z' "$archive")"
    write_appcast "$archive_name" "$length" "$signature"
    (cd "$OUT_DIR" && shasum -a 256 "$archive_name" appcast.xml >SHA256SUMS)
    if is_dry_run; then : >"$DRY_RUN_MARKER"; fi
    log "packaged $OUT_DIR: $archive_name ($length bytes), appcast.xml, SHA256SUMS"
}

cmd_publish() {
    [[ $# -eq 1 ]] || fail "usage: release.sh publish <tag>"
    local tag="$1" version
    version="$(version_from_tag "$tag")"
    ! is_dry_run || fail "MC_DRY_RUN=1, refusing to publish"
    [[ ! -e "$DRY_RUN_MARKER" ]] || fail "$OUT_DIR was packaged as a dry run, refusing to publish"
    [[ "$REPO" =~ $REPO_RE ]] || fail "MC_RELEASE_REPO '$REPO' is not owner/name"
    local archive="$OUT_DIR/MissionControl-$version.zip"
    for file in "$archive" "$OUT_DIR/appcast.xml" "$OUT_DIR/SHA256SUMS"; do
        [[ -f "$file" ]] || fail "$file not found, run release.sh package first"
    done
    grep -qF "<sparkle:shortVersionString>$version</sparkle:shortVersionString>" "$OUT_DIR/appcast.xml" \
        || fail "appcast.xml is not for $version"
    (cd "$OUT_DIR" && shasum -a 256 -c SHA256SUMS) || fail "SHA256SUMS does not match"

    # Draft first, then publish: releases/latest (and so every installed app) only ever
    # sees a release whose assets are all uploaded.
    gh release create "$tag" --repo "$REPO" --verify-tag --draft \
        --title "Mission Control $version" \
        --notes "Mission Control $version. Install: download MissionControl-$version.zip, unzip, move Mission Control to /Applications and open it. Installed copies update themselves." \
        "$archive" "$OUT_DIR/appcast.xml" "$OUT_DIR/SHA256SUMS"
    gh release edit "$tag" --repo "$REPO" --draft=false --latest
    log "published $tag to $REPO"
}

main() {
    [[ $# -ge 1 ]] || fail "usage: release.sh version <tag> | latest-tag | next-version <latest> <branch> | package | publish <tag>"
    local command="$1"
    shift
    case "$command" in
    version) cmd_version "$@" ;;
    latest-tag) cmd_latest_tag "$@" ;;
    next-version) cmd_next_version "$@" ;;
    package) cmd_package "$@" ;;
    publish) cmd_publish "$@" ;;
    *) fail "unknown command '$command'" ;;
    esac
}

main "$@"
