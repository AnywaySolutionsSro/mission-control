#!/usr/bin/env bash
# Turns a Developer ID signed build/AI Mission Control.app (scripts/sign-app.sh) into a
# release: notarise, staple, zip, Sparkle-sign, write appcast.xml and SHA256SUMS, and
# publish them as a GitHub Release. The release workflow (.github/workflows/release.yml)
# runs exactly these commands, and you can run them on your own Mac too. Pure shell plus
# Apple tools, curl, openssl and gh: it never builds or runs project code.
# See docs/RELEASING.md.
#
#   scripts/release.sh version <tag>                 prints MC_VERSION=… and MC_BUILD=… for a tag
#   scripts/release.sh latest-tag                    prints the highest release tag among the
#                                                    tag names on stdin (nothing if none)
#   scripts/release.sh next-version <latest> <branch>
#                                                    prints the tag a merge of <branch> into main
#                                                    releases, or nothing (no release)
#   scripts/release.sh previous-tag <tag>            prints the highest release tag on stdin that is
#                                                    lower than <tag> (nothing if none)
#   scripts/release.sh descends-from <tag> <commit>  prints yes if <tag>'s commit is an ancestor of
#                                                    <commit> (or <tag> is empty), otherwise no
#   scripts/release.sh pin-sparkle <app>             checks the app's Sparkle.framework against the
#                                                    pinned, hash-verified Sparkle release and
#                                                    replaces it with that release's copy
#   scripts/release.sh package                       notarise, staple, zip, sign, appcast (signed too)
#                                                    into build/release/
#   scripts/release.sh verify                        re-checks build/release/ (checksums, length, URL,
#                                                    the archive's and the appcast's Ed25519 signatures
#                                                    against MC_SPARKLE_PUBLIC_KEY)
#   scripts/release.sh verify-appcast <file>         checks an appcast's embedded Sparkle signature
#                                                    against MC_SPARKLE_PUBLIC_KEY
#   scripts/release.sh publish <tag>                 uploads build/release/ as a draft GitHub Release
#                                                    <tag>; publishes it only with MC_AUTO_PUBLISH=true
#                                                    and while the tag is still MC_EXPECTED_SHA; resumes
#                                                    a draft, and is a no-op for an identical published
#                                                    release
#
# Versions: tags are vMAJOR.MINOR.PATCH with two-digit MINOR and PATCH (v1.00.00).
#   MC_VERSION = the tag without "v" (CFBundleShortVersionString, sparkle:shortVersionString)
#   MC_BUILD   = MAJOR*10000 + MINOR*100 + PATCH (CFBundleVersion, sparkle:version)
# Branch merged into main -> bump: features/* MINOR, hotfix/* and bug/* PATCH, major/* MAJOR,
# anything else no release. With no release tag yet, the first release is v1.00.00.
#
# Secrets come only from the environment, files or the Keychain, never from arguments.
# Notarisation uses an App Store Connect API key, or a Keychain profile on your own Mac:
#   MC_NOTARY_KEY_PATH     the .p8 key file (mode 0600), with MC_NOTARY_KEY_ID and MC_NOTARY_ISSUER
#   MC_NOTARY_PROFILE      or a notarytool Keychain profile (xcrun notarytool store-credentials)
#   SPARKLE_PRIVATE_ED_KEY optional; without it sign_update reads the key from your login Keychain
# Other inputs:
#   MC_VERSION, MC_BUILD   must match the bundle's Info.plist (set them for build-app.sh too)
#   MC_SPARKLE_PUBLIC_KEY  optional for package (if set, must equal the bundle's SUPublicEDKey);
#                          required for verify
#   MC_OPENSSL             OpenSSL 3 or newer for the Ed25519 check (default: openssl in PATH)
#   APPLE_TEAM_ID          optional; if set, must equal the bundle's signing team
#   SPARKLE_DIST           optional extracted Sparkle release (bin/sign_update, Sparkle.framework);
#                          otherwise the pinned release is downloaded and its SHA-256 checked
#   MC_GIT_DIR             repository for previous-tag/descends-from (default: this checkout)
#   MC_RELEASE_REPO        owner/name, default AnywaySolutionsSro/mission-control
#   MC_AUTO_PUBLISH        publish: "true" publishes the draft; anything else leaves it a draft
#                          for a person to check and publish (the first signed release)
#   MC_EXPECTED_SHA        publish: the full commit SHA that was built; the tag must still
#                          resolve to it when the draft is published
#   MC_DRY_RUN=1           skip notarisation, stapling and Developer ID checks (ad hoc bundles);
#                          a dry-run package can never be published. Refused on CI.
set -euo pipefail
set +x
umask 077

# Paths given on the command line are relative to where the script was started.
readonly CALLER_DIR="$PWD"
cd "$(dirname "$0")/.."

readonly APP="build/AI Mission Control.app"
readonly OUT_DIR="build/release"
readonly DRY_RUN_MARKER="$OUT_DIR/.dry-run"
readonly BUNDLE_ID="app.missioncontrol.MissionControl"
readonly MIN_SYSTEM_VERSION="26.0"
readonly REPO="${MC_RELEASE_REPO:-AnywaySolutionsSro/mission-control}"
readonly SPARKLE_VERSION="2.10.1"
readonly SPARKLE_SHA256="1a856d2a9edb8e628de88121d7be04cf0e2167f8641650b78fca00b14244cf27"
readonly GIT_DIR_PATH="${MC_GIT_DIR:-.}"
readonly SPARKLE_URL="https://github.com/sparkle-project/Sparkle/releases/download/$SPARKLE_VERSION/Sparkle-$SPARKLE_VERSION.tar.xz"
# MAJOR is 1-9999 with no leading zero; MINOR and PATCH are exactly 2 digits.
readonly VERSION_RE='^[1-9][0-9]{0,3}\.[0-9]{2}\.[0-9]{2}$'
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
readonly SHA_RE='^[0-9a-f]{40}$'
# sign_update appends this block to a signed appcast, signing every byte before it.
readonly APPCAST_SIGNATURE_START='<!-- sparkle-signatures:'
readonly KEY_ID_RE='^[A-Z0-9]{8,12}$'
readonly ISSUER_RE='^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
# DER SubjectPublicKeyInfo header of an Ed25519 public key (RFC 8410), as printf octal escapes.
readonly ED25519_SPKI_PREFIX='\060\052\060\005\006\003\053\145\160\003\041\000'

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

# Highest release tag among the names on stdin that is lower than <tag>.
cmd_previous_tag() {
    [[ $# -eq 1 ]] || fail "usage: release.sh previous-tag <tag> < tag-names"
    local version limit name best="" best_build=-1 build
    version="$(version_from_tag "$1")"
    limit="$(build_number "$version")"
    while IFS= read -r name || [[ -n "$name" ]]; do
        [[ "$name" == v* && "${name#v}" =~ $VERSION_RE ]] || continue
        build="$(build_number "${name#v}")"
        if ((build < limit && build > best_build)); then
            best="$name"
            best_build="$build"
        fi
    done
    printf '%s' "$best"
}

# yes when <tag> (a release tag, or empty for "none") points at an ancestor of <commit>.
# A release must never come from a commit that lacks an earlier release's changes.
cmd_descends_from() {
    [[ $# -eq 2 ]] || fail "usage: release.sh descends-from <tag or \"\"> <commit>"
    local tag="$1" commit="$2" base
    if [[ -z "$tag" ]]; then
        printf 'yes'
        return 0
    fi
    version_from_tag "$tag" >/dev/null
    base="$(git -C "$GIT_DIR_PATH" rev-parse --verify --quiet "refs/tags/$tag^{commit}")" \
        || fail "tag $tag does not exist"
    git -C "$GIT_DIR_PATH" rev-parse --verify --quiet "$commit^{commit}" >/dev/null \
        || fail "commit '$commit' does not exist"
    if git -C "$GIT_DIR_PATH" merge-base --is-ancestor "$base" "$commit"; then
        printf 'yes'
    else
        printf 'no'
    fi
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
        check_notary_inputs
    fi
    [[ -d "$APP" ]] || fail "$APP not found, run scripts/build-app.sh and scripts/sign-app.sh first"
}

check_notary_inputs() {
    if [[ -n "${MC_NOTARY_KEY_PATH:-}" ]]; then
        [[ -f "$MC_NOTARY_KEY_PATH" && ! -L "$MC_NOTARY_KEY_PATH" ]] || fail "MC_NOTARY_KEY_PATH is not a file"
        [[ "$(stat -f '%Lp' "$MC_NOTARY_KEY_PATH")" == "600" ]] || fail "MC_NOTARY_KEY_PATH must have mode 0600"
        [[ "${MC_NOTARY_KEY_ID:-}" =~ $KEY_ID_RE ]] || fail "MC_NOTARY_KEY_ID is unset or malformed"
        [[ "${MC_NOTARY_ISSUER:-}" =~ $ISSUER_RE ]] || fail "MC_NOTARY_ISSUER is unset or not a UUID"
    elif [[ -z "${MC_NOTARY_PROFILE:-}" ]]; then
        fail "set MC_NOTARY_KEY_PATH, MC_NOTARY_KEY_ID and MC_NOTARY_ISSUER, or MC_NOTARY_PROFILE"
    fi
}

# One notarytool argument per line.
notary_args() {
    if [[ -n "${MC_NOTARY_KEY_PATH:-}" ]]; then
        printf '%s\n' --key "$MC_NOTARY_KEY_PATH" --key-id "$MC_NOTARY_KEY_ID" --issuer "$MC_NOTARY_ISSUER"
    else
        printf '%s\n' --keychain-profile "$MC_NOTARY_PROFILE"
    fi
}

check_bundle_plist() {
    local pair key expected actual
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
    local args=() arg
    while IFS= read -r arg; do args+=("$arg"); done < <(notary_args)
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

# Echoes an extracted Sparkle release directory (bin/sign_update, Sparkle.framework).
sparkle_dist() {
    if [[ -n "${SPARKLE_DIST:-}" ]]; then
        [[ -x "$SPARKLE_DIST/bin/sign_update" && -d "$SPARKLE_DIST/Sparkle.framework" ]] \
            || fail "SPARKLE_DIST has no bin/sign_update or Sparkle.framework"
        printf '%s' "$SPARKLE_DIST"
        return 0
    fi
    local archive="$work/sparkle.tar.xz" actual
    curl --proto '=https' --tlsv1.2 -sSfL --retry 3 -o "$archive" "$SPARKLE_URL" \
        || fail "could not download Sparkle $SPARKLE_VERSION"
    actual="$(shasum -a 256 "$archive" | awk '{ print $1 }')"
    [[ "$actual" == "$SPARKLE_SHA256" ]] || fail "Sparkle archive SHA-256 mismatch ($actual)"
    mkdir "$work/sparkle"
    tar -xJf "$archive" -C "$work/sparkle" ./bin/sign_update ./Sparkle.framework
    printf '%s' "$work/sparkle"
}

# Relative paths of the files and symlinks in a framework, without code signatures.
framework_entries() {
    (cd "$1" && find . \( -type f -o -type l \) ! -path '*/_CodeSignature/*' ! -name CodeResources | LC_ALL=C sort)
}

is_mach_o() {
    file -b "$1" | grep -q 'Mach-O'
}

# Every file the app's Sparkle.framework has must be in the pinned release: the same symlink
# target, the same bytes, or for Mach-O code (re-signed by the build, so its bytes differ)
# the same architectures. Then the pinned copy replaces it, keeping only the parts the app
# had (for example without XPCServices), so whatever the build produced, the shipped
# framework is the hash-verified release.
cmd_pin_sparkle() {
    [[ $# -eq 1 ]] || fail "usage: release.sh pin-sparkle <path to AI Mission Control.app>"
    local framework="${1%/}/Contents/Frameworks/Sparkle.framework"
    if [[ ! -e "$framework" ]]; then
        log "no Sparkle.framework in the bundle, nothing to pin"
        return 0
    fi
    [[ -d "$framework" && ! -L "$framework" ]] || fail "Sparkle.framework is not a directory"
    work="$(mktemp -d "${TMPDIR:-/tmp}/mc-release.XXXXXX")"
    local reference entry ours theirs
    reference="$(sparkle_dist)/Sparkle.framework"
    framework_entries "$framework" >"$work/app-entries"
    while IFS= read -r entry; do
        ours="$framework/$entry"
        theirs="$reference/$entry"
        [[ -e "$theirs" || -L "$theirs" ]] || fail "Sparkle.framework has $entry, which Sparkle $SPARKLE_VERSION lacks"
        if [[ -L "$ours" || -L "$theirs" ]]; then
            [[ -L "$ours" && -L "$theirs" && "$(readlink "$ours")" == "$(readlink "$theirs")" ]] \
                || fail "Sparkle.framework symlink $entry differs from Sparkle $SPARKLE_VERSION"
        elif is_mach_o "$theirs"; then
            [[ "$(lipo -archs "$ours")" == "$(lipo -archs "$theirs")" ]] \
                || fail "Sparkle.framework binary $entry has other architectures than Sparkle $SPARKLE_VERSION"
        elif [[ "$entry" == *.nib ]]; then
            # Compiled interface files, built separately for each Sparkle distribution: the
            # Swift package's differ from the .tar.xz's. Like the binaries, they are replaced
            # by the pinned copy below, so only their presence is checked.
            [[ -f "$ours" && -f "$theirs" ]] || fail "Sparkle.framework nib $entry is not a file in both"
        else
            cmp -s "$ours" "$theirs" || fail "Sparkle.framework file $entry differs from Sparkle $SPARKLE_VERSION"
        fi
    done <"$work/app-entries"

    # Rebuild it from the pinned copy, entry by entry, so only the parts the app shipped are
    # kept; sign-app.sh then signs every nested item afresh.
    local pinned="$work/Sparkle.framework"
    while IFS= read -r entry; do
        mkdir -p "$(dirname "$pinned/$entry")"
        cp -p -P "$reference/$entry" "$pinned/$entry"
    done <"$work/app-entries"
    rm -rf "$framework"
    ditto "$pinned" "$framework"
    log "Sparkle.framework checked and replaced with the pinned Sparkle $SPARKLE_VERSION"
}

sparkle_sign() {
    local sign_update="$1/bin/sign_update" archive="$2" signature
    if [[ -n "$ed_key" ]]; then
        signature="$(printf '%s' "$ed_key" | "$sign_update" --ed-key-file - -p "$archive")"
    else
        log "SPARKLE_PRIVATE_ED_KEY unset, signing with the key in your login Keychain" >&2
        signature="$("$sign_update" -p "$archive")"
    fi
    [[ "$signature" =~ $SIGNATURE_RE ]] || fail "sign_update did not return an Ed25519 signature"
    printf '%s' "$signature"
}

# Checks an Ed25519 signature with OpenSSL, independently of sign_update: an update signed
# with any key other than the app's SUPublicEDKey would be refused by every install.
verify_signature() {
    local public_key="$1" signature="$2" archive="$3" openssl="${MC_OPENSSL:-openssl}" dir
    [[ "$public_key" =~ $PUBLIC_KEY_RE ]] || fail "the public key is not an Ed25519 key"
    [[ "$signature" =~ $SIGNATURE_RE ]] || fail "the signature is not an Ed25519 signature"
    [[ "$("$openssl" version 2>/dev/null)" =~ ^OpenSSL\ ([3-9]|[1-9][0-9])\. ]] \
        || fail "the Ed25519 check needs OpenSSL 3 or newer (set MC_OPENSSL)"
    dir="$(mktemp -d "$work/ed25519.XXXXXX")"
    # shellcheck disable=SC2059 # the prefix is a fixed string of octal escapes
    printf "$ED25519_SPKI_PREFIX" >"$dir/public.der"
    printf '%s' "$public_key" | "$openssl" base64 -d -A >>"$dir/public.der"
    printf '%s' "$signature" | "$openssl" base64 -d -A >"$dir/signature"
    [[ "$(wc -c <"$dir/public.der" | tr -d ' ')" == 44 && "$(wc -c <"$dir/signature" | tr -d ' ')" == 64 ]] \
        || fail "the public key or signature has the wrong length"
    "$openssl" pkeyutl -verify -pubin -keyform DER -inkey "$dir/public.der" -rawin \
        -in "$archive" -sigfile "$dir/signature" >/dev/null \
        || fail "the update signature does not match the app's SUPublicEDKey"
}

# Signs appcast.xml in place with sign_update, which appends the signature block. Installed
# apps set SURequireSignedFeed, so they refuse an appcast without a valid one.
sparkle_sign_appcast() {
    local sign_update="$1/bin/sign_update" appcast="$2"
    if [[ -n "$ed_key" ]]; then
        printf '%s' "$ed_key" | "$sign_update" --ed-key-file - --disable-signing-warning "$appcast" >/dev/null
        # Sparkle's own check, with the same key.
        printf '%s' "$ed_key" | "$sign_update" --verify --ed-key-file - "$appcast" >/dev/null \
            || fail "sign_update cannot verify the signed appcast"
    else
        "$sign_update" --disable-signing-warning "$appcast" >/dev/null
        "$sign_update" --verify "$appcast" >/dev/null || fail "sign_update cannot verify the signed appcast"
    fi
}

# Checks the appcast's embedded signature with OpenSSL, independently of Sparkle: exactly one
# block, at the very end, in sign_update's exact format, whose length is the number of bytes
# before it, and whose signature over those bytes verifies against <public key>.
verify_appcast_signature() {
    local public_key="$1" appcast="$2" offsets offset dir signature length expected
    [[ -f "$appcast" ]] || fail "$appcast not found"
    offsets="$(grep -boF "$APPCAST_SIGNATURE_START" "$appcast" | cut -d: -f1 || true)"
    [[ -n "$offsets" && "$offsets" != *$'\n'* ]] || fail "appcast.xml has no single Sparkle signature block"
    offset="$offsets"
    dir="$(mktemp -d "$work/appcast.XXXXXX")"
    tail -c "+$((offset + 1))" "$appcast" >"$dir/block"
    signature="$(sed -n '2s/^edSignature: //p' "$dir/block")"
    length="$(sed -n '3s/^length: //p' "$dir/block")"
    [[ "$signature" =~ $SIGNATURE_RE && "$length" =~ ^[0-9]+$ ]] || fail "appcast.xml signature block is malformed"
    expected="$(printf '%s\nedSignature: %s\nlength: %s\n-->\n' "$APPCAST_SIGNATURE_START" "$signature" "$length")"
    [[ "$(cat "$dir/block"; printf x)" == "$expected"$'\n'x ]] \
        || fail "appcast.xml has something other than its signature block after the signed content"
    [[ "$length" == "$offset" ]] || fail "appcast.xml signature length does not match the signed content"
    head -c "$offset" "$appcast" >"$dir/signed"
    verify_signature "$public_key" "$signature" "$dir/signed"
}

cmd_verify_appcast() {
    [[ $# -eq 1 ]] || fail "usage: release.sh verify-appcast <appcast.xml>"
    [[ "${MC_SPARKLE_PUBLIC_KEY:-}" =~ $PUBLIC_KEY_RE ]] || fail "MC_SPARKLE_PUBLIC_KEY is unset or not an Ed25519 key"
    work="$(mktemp -d "${TMPDIR:-/tmp}/mc-release.XXXXXX")"
    local appcast="$1"
    [[ "$appcast" == /* ]] || appcast="$CALLER_DIR/$appcast"
    verify_appcast_signature "$MC_SPARKLE_PUBLIC_KEY" "$appcast"
    log "verified the appcast signature of $1"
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
    bin="$(sparkle_dist)"
    signature="$(sparkle_sign "$bin" "$archive")"
    verify_signature "$(plist_value SUPublicEDKey)" "$signature" "$archive"
    length="$(wc -c <"$archive" | tr -d ' ')"
    write_appcast "$archive_name" "$length" "$signature"
    sparkle_sign_appcast "$bin" "$OUT_DIR/appcast.xml"
    verify_appcast_signature "$(plist_value SUPublicEDKey)" "$OUT_DIR/appcast.xml"
    xmllint --noout "$OUT_DIR/appcast.xml" || fail "the signed appcast.xml is not well-formed"
    (cd "$OUT_DIR" && shasum -a 256 "$archive_name" appcast.xml >SHA256SUMS)
    if is_dry_run; then : >"$DRY_RUN_MARKER"; fi
    log "packaged $OUT_DIR: $archive_name ($length bytes), appcast.xml, SHA256SUMS"
}

# Re-checks a packaged build/release/ on any machine (the publish job runs it on Linux).
cmd_verify() {
    [[ $# -eq 0 ]] || fail "usage: release.sh verify"
    [[ "$REPO" =~ $REPO_RE ]] || fail "MC_RELEASE_REPO '$REPO' is not owner/name"
    [[ "${MC_SPARKLE_PUBLIC_KEY:-}" =~ $PUBLIC_KEY_RE ]] || fail "MC_SPARKLE_PUBLIC_KEY is unset or not an Ed25519 key"
    work="$(mktemp -d "${TMPDIR:-/tmp}/mc-release.XXXXXX")"
    local archive archive_name version signature length
    archive="$(release_archive)"
    archive_name="${archive##*/}"
    version="$(archive_version "$archive_name")"
    (cd "$OUT_DIR" && shasum -a 256 -c SHA256SUMS >/dev/null) || fail "SHA256SUMS does not match"
    signature="$(appcast_attribute 'sparkle:edSignature')"
    length="$(appcast_attribute 'length')"
    [[ "$length" == "$(wc -c <"$archive" | tr -d ' ')" ]] || fail "appcast length does not match $archive_name"
    grep -qF "url=\"https://github.com/$REPO/releases/download/v$version/$archive_name\"" "$OUT_DIR/appcast.xml" \
        || fail "appcast enclosure URL is not for $archive_name"
    grep -qF "<sparkle:shortVersionString>$version</sparkle:shortVersionString>" "$OUT_DIR/appcast.xml" \
        || fail "appcast.xml is not for $version"
    verify_signature "$MC_SPARKLE_PUBLIC_KEY" "$signature" "$archive"
    verify_appcast_signature "$MC_SPARKLE_PUBLIC_KEY" "$OUT_DIR/appcast.xml"
    log "verified $OUT_DIR: checksums, length, URL, and the archive's and appcast's Ed25519 signatures"
}

# The single MissionControl-<version>.zip in build/release/.
release_archive() {
    local found=() file
    for file in "$OUT_DIR"/MissionControl-*.zip; do
        if [[ -f "$file" ]]; then found+=("$file"); fi
    done
    [[ ${#found[@]} -eq 1 ]] || fail "expected exactly one MissionControl-*.zip in $OUT_DIR"
    [[ "$(archive_version "${found[0]##*/}")" =~ $VERSION_RE ]] || fail "unexpected archive name ${found[0]##*/}"
    printf '%s' "${found[0]}"
}

archive_version() {
    local name="${1#MissionControl-}"
    printf '%s' "${name%.zip}"
}

# The value of an attribute that appears exactly once in appcast.xml.
appcast_attribute() {
    local values
    values="$(grep -oE " $1=\"[^\"]*\"" "$OUT_DIR/appcast.xml" | sed -E 's/^[^"]*"//; s/"$//')"
    [[ -n "$values" && "$values" != *$'\n'* ]] || fail "appcast.xml has no single $1"
    printf '%s' "$values"
}

# Marks the highest published release as latest. Run after every publish, so concurrent or
# out-of-order publishes converge on the highest version. Fails if the list can't be read.
converge_latest() {
    local tags highest
    tags="$(gh release list --repo "$REPO" --exclude-drafts --limit 1000 --json tagName --jq '.[].tagName')" \
        || fail "could not list the published releases"
    highest="$(printf '%s\n' "$tags" | cmd_latest_tag)"
    [[ -n "$highest" ]] || fail "no published release found after publishing"
    gh release edit "$highest" --repo "$REPO" --latest
    log "latest release: $highest"
}

cmd_publish() {
    [[ $# -eq 1 ]] || fail "usage: release.sh publish <tag>"
    local tag="$1" version
    version="$(version_from_tag "$tag")"
    ! is_dry_run || fail "MC_DRY_RUN=1, refusing to publish"
    [[ "${MC_EXPECTED_SHA:-}" =~ $SHA_RE ]] || fail "MC_EXPECTED_SHA must be the full commit SHA that was built"
    [[ ! -e "$DRY_RUN_MARKER" ]] || fail "$OUT_DIR was packaged as a dry run, refusing to publish"
    [[ "$REPO" =~ $REPO_RE ]] || fail "MC_RELEASE_REPO '$REPO' is not owner/name"
    local archive="$OUT_DIR/MissionControl-$version.zip" file
    for file in "$archive" "$OUT_DIR/appcast.xml" "$OUT_DIR/SHA256SUMS"; do
        [[ -f "$file" ]] || fail "$file not found, run release.sh package first"
    done
    grep -qF "<sparkle:shortVersionString>$version</sparkle:shortVersionString>" "$OUT_DIR/appcast.xml" \
        || fail "appcast.xml is not for $version"
    (cd "$OUT_DIR" && shasum -a 256 -c SHA256SUMS) || fail "SHA256SUMS does not match"
    publish_assets "$tag" "$version" "$archive" "$OUT_DIR/appcast.xml" "$OUT_DIR/SHA256SUMS"
}

# Creates the draft, or resumes an existing draft, then publishes it. An already published
# release with the same SHA256SUMS is left alone, so a re-run is harmless.
publish_assets() {
    local tag="$1" version="$2" state published
    shift 2
    state="$(gh release view "$tag" --repo "$REPO" --json isDraft --jq '.isDraft' 2>/dev/null || printf 'missing')"
    case "$state" in
    missing)
        # Draft first, then publish: releases/latest (and so every installed app) only ever
        # sees a release whose assets are all uploaded.
        gh release create "$tag" --repo "$REPO" --verify-tag --draft \
            --title "Mission Control $version" \
            --notes "Mission Control $version. Install: download MissionControl-$version.zip, unzip, move Mission Control to /Applications and open it. Installed copies update themselves." \
            "$@"
        ;;
    true)
        log "resuming the existing draft release $tag"
        gh release upload "$tag" --repo "$REPO" --clobber "$@"
        ;;
    false)
        published="$(gh release download "$tag" --repo "$REPO" --pattern SHA256SUMS --output - 2>/dev/null || true)"
        [[ "$published" == "$(cat "$OUT_DIR/SHA256SUMS")" ]] \
            || fail "$tag is already published with different files; release a new version instead"
        log "$tag is already published with these files"
        converge_latest
        return 0
        ;;
    *) fail "unexpected release state '$state' for $tag" ;;
    esac

    if [[ "${MC_AUTO_PUBLISH:-}" != "true" ]]; then
        log "left $tag as a draft (MC_AUTO_PUBLISH is not true): check it, then publish it (docs/RELEASING.md)"
        return 0
    fi
    check_tag_commit "$tag"
    # Published without touching "latest", then the highest published release becomes
    # latest, so an older version finishing late never replaces a newer one.
    gh release edit "$tag" --repo "$REPO" --draft=false --latest=false
    log "published $tag to $REPO"
    converge_latest
}

# The tag must still resolve to the commit that was built: a tag moved (or deleted and
# recreated) since the build is never published under it.
check_tag_commit() {
    local tag="$1" actual
    actual="$(gh api "repos/$REPO/commits/refs/tags/$tag" --jq '.sha')" || fail "could not resolve $tag on $REPO"
    [[ "$actual" == "$MC_EXPECTED_SHA" ]] \
        || fail "$tag now resolves to '$actual', not the built commit $MC_EXPECTED_SHA; refusing to publish"
}

main() {
    [[ $# -ge 1 ]] || fail "usage: release.sh version <tag> | latest-tag | next-version <latest> <branch> | previous-tag <tag> | descends-from <tag> <commit> | pin-sparkle <app> | package | verify | verify-appcast <file> | publish <tag>"
    local command="$1"
    shift
    case "$command" in
    version) cmd_version "$@" ;;
    latest-tag) cmd_latest_tag "$@" ;;
    next-version) cmd_next_version "$@" ;;
    previous-tag) cmd_previous_tag "$@" ;;
    descends-from) cmd_descends_from "$@" ;;
    pin-sparkle) cmd_pin_sparkle "$@" ;;
    package) cmd_package "$@" ;;
    verify) cmd_verify "$@" ;;
    verify-appcast) cmd_verify_appcast "$@" ;;
    publish) cmd_publish "$@" ;;
    *) fail "unknown command '$command'" ;;
    esac
}

main "$@"
