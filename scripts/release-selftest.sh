#!/usr/bin/env bash
# Self-test of scripts/release.sh: the version logic (tag -> MC_VERSION/MC_BUILD, the
# highest release tag, the branch-name bump), the appcast signature check, and publish's
# draft gate and tag re-check (against a fake gh). Needs bash and OpenSSL 3; CI runs it in `lint`.
set -euo pipefail

cd "$(dirname "$0")/.."

readonly RELEASE=scripts/release.sh
failures=0

check() {
    local name="$1" expected="$2" actual="$3"
    if [[ "$actual" == "$expected" ]]; then
        printf 'ok    %s\n' "$name"
    else
        printf 'FAIL  %s: expected [%s], got [%s]\n' "$name" "$expected" "$actual" >&2
        failures=$((failures + 1))
    fi
}

# Runs release.sh and prints its stdout, or ERROR if it exits non-zero.
run() {
    "$RELEASE" "$@" 2>/dev/null || printf 'ERROR'
}

nl=$'\n'

# version <tag>
check "v1.00.00" "MC_VERSION=1.00.00${nl}MC_BUILD=10000" "$(run version v1.00.00)"
check "v1.01.00" "MC_VERSION=1.01.00${nl}MC_BUILD=10100" "$(run version v1.01.00)"
check "v1.00.01" "MC_VERSION=1.00.01${nl}MC_BUILD=10001" "$(run version v1.00.01)"
check "v12.34.56" "MC_VERSION=12.34.56${nl}MC_BUILD=123456" "$(run version v12.34.56)"
check "v1.08.09 (not octal)" "MC_VERSION=1.08.09${nl}MC_BUILD=10809" "$(run version v1.08.09)"
check "v9999.99.99" "MC_VERSION=9999.99.99${nl}MC_BUILD=99999999" "$(run version v9999.99.99)"
for bad in v1.0.0 1.00.00 v1.00.000 v01.00.00 v1.00 v1.00.00-rc1 'v1.00.00;x' "v1.00.00${nl}v2.00.00" '' v12345.00.00 v0.99.99 v0.00.00; do
    check "version rejects [${bad//$nl/\\n}]" "ERROR" "$(run version "$bad")"
done

# latest-tag
check "latest-tag picks the highest" "v1.10.00" \
    "$(printf 'v1.02.00\nv1.10.00\nv1.09.99\nv0.99.99\n' | run latest-tag)"
check "latest-tag ignores other names" "v1.00.01" \
    "$(printf 'v1.0.0\nv9.9\nv1.00.01\nnightly\nv2.00.00-rc1\n' | run latest-tag)"
check "latest-tag with no release tag" "" "$(printf 'v1.0.0\n' | run latest-tag)"
check "latest-tag with no input" "" "$(run latest-tag </dev/null)"
check "latest-tag ignores MAJOR 0" "" "$(printf 'v0.99.99\n' | run latest-tag)"
check "major/x after v9999.00.00 overflows" "ERROR" "$(run next-version v9999.00.00 major/x)"

# next-version <latest> <branch>
check "features/x after v1.00.00" "v1.01.00" "$(run next-version v1.00.00 features/x)"
check "hotfix/y after v1.01.00" "v1.01.01" "$(run next-version v1.01.00 hotfix/y)"
check "bug/y after v1.01.00" "v1.01.01" "$(run next-version v1.01.00 bug/y)"
check "features/z after v1.01.01" "v1.02.00" "$(run next-version v1.01.01 features/z)"
check "major/q after v1.02.00" "v2.00.00" "$(run next-version v1.02.00 major/q)"
check "features/a/b nested" "v1.01.00" "$(run next-version v1.00.00 features/a/b)"
check "hotfix after v1.08.09" "v1.08.10" "$(run next-version v1.08.09 hotfix/x)"
check "feature/x (singular) does not release" "" "$(run next-version v1.00.00 feature/x)"
check "docs/a does not release" "" "$(run next-version v1.00.00 docs/a)"
check "main does not release" "" "$(run next-version v1.00.00 main)"
check "features/ alone does not release" "" "$(run next-version v1.00.00 features/)"
check "Features/x (case) does not release" "" "$(run next-version v1.00.00 Features/x)"
check "hotfix/b with no tag" "v1.00.00" "$(run next-version '' hotfix/b)"
check "features/b with no tag" "v1.00.00" "$(run next-version '' features/b)"
check "docs/b with no tag" "" "$(run next-version '' docs/b)"
check "features/c after v1.99.00 overflows" "ERROR" "$(run next-version v1.99.00 features/c)"
check "hotfix/c after v1.05.99 overflows" "ERROR" "$(run next-version v1.05.99 hotfix/c)"
check "major/c after v1.99.99" "v2.00.00" "$(run next-version v1.99.99 major/c)"
check "invalid latest tag" "ERROR" "$(run next-version v1.0.0 features/x)"

# previous-tag <tag>: the highest release tag lower than <tag>
tags=$'v1.00.00\nv1.01.00\nv1.03.00\nv0.99.00\nv1.0.0'
check "previous-tag of v1.02.00" "v1.01.00" "$(printf '%s\n' "$tags" | run previous-tag v1.02.00)"
check "previous-tag of v1.03.00" "v1.01.00" "$(printf '%s\n' "$tags" | run previous-tag v1.03.00)"
check "previous-tag of v9.00.00" "v1.03.00" "$(printf '%s\n' "$tags" | run previous-tag v9.00.00)"
check "previous-tag of the first release" "" "$(printf '%s\n' "$tags" | run previous-tag v1.00.00)"
check "previous-tag of an invalid tag" "ERROR" "$(printf '%s\n' "$tags" | run previous-tag v1.0.0)"

# descends-from <tag> <commit>, in a throwaway repository:
#   c1 (v1.00.00) -- c2 (v1.01.00) -- c3      main
#     \-- s1                                  a side branch without v1.01.00's changes
repo="$(mktemp -d)"
git_t() { git -C "$repo" -c user.name=selftest -c user.email=selftest@invalid \
    -c commit.gpgsign=false -c tag.gpgsign=false "$@"; }
git_t init -q -b main
git_t commit -q --allow-empty -m c1 && git_t tag v1.00.00
git_t commit -q --allow-empty -m c2 && git_t tag v1.01.00
git_t commit -q --allow-empty -m c3
c3="$(git_t rev-parse HEAD)"
git_t switch -q -c side v1.00.00
git_t commit -q --allow-empty -m s1
s1="$(git_t rev-parse HEAD)"
rd() { MC_GIT_DIR="$repo" run descends-from "$@"; }
check "descends: v1.01.00 -> c3" "yes" "$(rd v1.01.00 "$c3")"
check "descends: v1.00.00 -> c3" "yes" "$(rd v1.00.00 "$c3")"
check "descends: v1.01.00 -> its own commit" "yes" "$(rd v1.01.00 v1.01.00)"
check "descends: v1.01.00 -> side commit (rollback)" "no" "$(rd v1.01.00 "$s1")"
check "descends: v1.00.00 -> side commit" "yes" "$(rd v1.00.00 "$s1")"
check "descends: no previous tag" "yes" "$(rd '' "$s1")"
check "descends: missing tag" "ERROR" "$(rd v7.00.00 "$c3")"
check "descends: invalid tag" "ERROR" "$(rd 'v1.0.0' "$c3")"
check "descends: missing commit" "ERROR" "$(rd v1.00.00 0123456789abcdef0123456789abcdef01234567)"
check "descends: option-like commit" "ERROR" "$(rd v1.00.00 --all)"
rm -rf "$repo"

# Hostile branch names are "other": no release, and nothing in them is ever executed.
canary="$(mktemp -d)/canary"
for hostile in \
    "features/x y" \
    "features/\$(touch $canary)" \
    "features/\`touch $canary\`" \
    "features/x${nl}hotfix/y" \
    "hotfix/y;touch $canary" \
    "bug/'quoted'" \
    "major/-" \
    "features/../x\"" ; do
    check "hostile branch [${hostile//$nl/\\n}]" "" "$(run next-version v1.00.00 "$hostile")"
done
check "no hostile branch name was executed" "absent" "$([[ -e "$canary" ]] && echo present || echo absent)"
rm -rf "$(dirname "$canary")"

# verify-appcast: the appcast's embedded Sparkle signature (sign_update's
# "<!-- sparkle-signatures: ... -->" block), checked with OpenSSL against the public key.
openssl_bin="${MC_OPENSSL:-openssl}"
[[ "$("$openssl_bin" version 2>/dev/null)" =~ ^OpenSSL\ ([3-9]|[1-9][0-9])\. ]] \
    || { echo "release-selftest: needs OpenSSL 3 or newer (set MC_OPENSSL)" >&2; exit 1; }
keys="$(mktemp -d)"
"$openssl_bin" genpkey -algorithm ed25519 -out "$keys/k.pem" 2>/dev/null
"$openssl_bin" genpkey -algorithm ed25519 -out "$keys/other.pem" 2>/dev/null
public_of() { "$openssl_bin" pkey -in "$1" -pubout -outform DER | tail -c 32 | base64; }
public="$(public_of "$keys/k.pem")"
other_public="$(public_of "$keys/other.pem")"
content='<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0"><channel><title>Octopod</title></channel></rss>
'
# Writes <file> as <content> plus a signature block made with <key> over <signed> bytes.
signed_appcast() {
    local file="$1" key="$2" body="$3" signed="${4:-$3}" length="${5:-}" sig
    printf '%s' "$signed" >"$keys/signed"
    sig="$("$openssl_bin" pkeyutl -sign -inkey "$key" -rawin -in "$keys/signed" | base64 | tr -d '\n')"
    length="${length:-$(printf '%s' "$body" | wc -c | tr -d ' ')}"
    printf '%s<!-- sparkle-signatures:\nedSignature: %s\nlength: %s\n-->\n' "$body" "$sig" "$length" >"$file"
}
va() { MC_SPARKLE_PUBLIC_KEY="${2:-$public}" "$RELEASE" verify-appcast "$1" >/dev/null 2>&1 && echo OK || echo ERROR; }
signed_appcast "$keys/good.xml" "$keys/k.pem" "$content"
check "verify-appcast accepts a signed appcast" "OK" "$(va "$keys/good.xml")"
check "verify-appcast accepts a path relative to the caller" "OK" \
    "$(cd "$keys" && MC_SPARKLE_PUBLIC_KEY="$public" "$OLDPWD/$RELEASE" verify-appcast good.xml >/dev/null 2>&1 && echo OK || echo ERROR)"
check "verify-appcast rejects another key" "ERROR" "$(va "$keys/good.xml" "$other_public")"
check "verify-appcast rejects a malformed key" "ERROR" "$(va "$keys/good.xml" "not-a-key")"
printf '%s' "$content" >"$keys/unsigned.xml"
check "verify-appcast rejects an unsigned appcast" "ERROR" "$(va "$keys/unsigned.xml")"
signed_appcast "$keys/tampered.xml" "$keys/k.pem" "${content/Octopod/Evil Pod}" "$content"
check "verify-appcast rejects a changed appcast" "ERROR" "$(va "$keys/tampered.xml")"
signed_appcast "$keys/length.xml" "$keys/k.pem" "$content" "$content" 10
check "verify-appcast rejects a wrong length" "ERROR" "$(va "$keys/length.xml")"
cp "$keys/good.xml" "$keys/appended.xml"
printf '<rss><channel><item/></channel></rss>\n' >>"$keys/appended.xml"
check "verify-appcast rejects data after the signature" "ERROR" "$(va "$keys/appended.xml")"
cat "$keys/good.xml" "$keys/good.xml" >"$keys/twice.xml"
check "verify-appcast rejects two signature blocks" "ERROR" "$(va "$keys/twice.xml")"
check "verify-appcast rejects a missing file" "ERROR" "$(va "$keys/none.xml")"
rm -rf "$keys"

# publish: a copy of release.sh in a scratch tree, with a fake gh that records its calls.
# The release stays a draft unless MC_AUTO_PUBLISH is true, and is un-drafted only while
# the tag still resolves to the commit that was built (MC_EXPECTED_SHA).
tree="$(mktemp -d)"
mkdir -p "$tree/scripts" "$tree/bin" "$tree/build/release"
cp "$RELEASE" "$tree/scripts/release.sh"
built_sha="0123456789abcdef0123456789abcdef01234567"
cat >"$tree/bin/gh" <<'GH'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$FAKE_GH_LOG"
case "$1 $2" in
"release view") exit 1 ;;
"api repos/o/r/commits/refs/tags/v1.00.00") printf '%s\n' "$FAKE_TAG_SHA" ;;
"release list") printf 'v1.00.00\n' ;;
esac
exit 0
GH
chmod +x "$tree/bin/gh"
(cd "$tree/build/release" && printf 'zip' >Octopod-1.00.00.zip \
    && printf '<sparkle:shortVersionString>1.00.00</sparkle:shortVersionString>\n' >appcast.xml \
    && shasum -a 256 Octopod-1.00.00.zip appcast.xml >SHA256SUMS)
publish() {
    : >"$tree/gh.log"
    env PATH="$tree/bin:$PATH" FAKE_GH_LOG="$tree/gh.log" FAKE_TAG_SHA="$2" MC_RELEASE_REPO=o/r \
        MC_AUTO_PUBLISH="$1" MC_EXPECTED_SHA="$3" "$tree/scripts/release.sh" publish v1.00.00 >/dev/null 2>&1 \
        && echo OK || echo ERROR
}
undrafted() { grep -c -- '--draft=false' "$tree/gh.log" || true; }
check "publish without MC_AUTO_PUBLISH succeeds" "OK" "$(publish "" "$built_sha" "$built_sha")"
check "publish without MC_AUTO_PUBLISH leaves a draft" "0" "$(undrafted)"
check "publish with MC_AUTO_PUBLISH=false leaves a draft" "OK 0" "$(publish false "$built_sha" "$built_sha") $(undrafted)"
check "publish with MC_AUTO_PUBLISH=true publishes" "OK 1" "$(publish true "$built_sha" "$built_sha") $(undrafted)"
check "publish refuses a tag that moved" "ERROR 0" \
    "$(publish true "fedcba9876543210fedcba9876543210fedcba98" "$built_sha") $(undrafted)"
check "publish needs the built commit" "ERROR 0" "$(publish true "$built_sha" "") $(undrafted)"
check "publish refuses a malformed built commit" "ERROR 0" "$(publish true "$built_sha" "HEAD") $(undrafted)"
publish true "$built_sha" "$built_sha" >/dev/null
check "publish names the release Octopod" "1" "$(grep -c -- '--title Octopod 1.00.00' "$tree/gh.log" || true)"
check "publish uploads Octopod-<version>.zip" "1" "$(grep -c 'build/release/Octopod-1.00.00.zip' "$tree/gh.log" || true)"
rm -rf "$tree"

# The repository after the rename to Octopod: the release default, the feed every
# installed app reads, and the workflows' own-repository guards all name it.
readonly REPOSITORY="AnywaySolutionsSro/octopod"
readonly FEED="https://github.com/$REPOSITORY/releases/latest/download/appcast.xml"
check "release.sh publishes to $REPOSITORY by default" "$REPOSITORY" \
    "$(sed -nE 's/^readonly REPO="\$\{MC_RELEASE_REPO:-([^}]*)\}"$/\1/p' "$RELEASE")"
check "Info.plist reads the feed from $REPOSITORY" "$FEED" \
    "$(sed -nE '/<key>SUFeedURL<\/key>/{n;s/.*<string>(.*)<\/string>.*/\1/p;}' Resources/Info.plist)"
check "the updater's fallback feed is $REPOSITORY's" "1" \
    "$(grep -cF "\"$FEED\"" Sources/MCUpdate/UpdateConfiguration.swift || true)"
for workflow in release version-and-release; do
    check "$workflow.yml runs only in $REPOSITORY" "1" \
        "$(grep -cF "github.repository == '$REPOSITORY'" ".github/workflows/$workflow.yml" || true)"
done
old_repository="AnywaySolutionsSro/mission""-control"
check "nothing names the repository's old name" "" \
    "$(grep -rlF "$old_repository" .github scripts Resources Sources || true)"

if ((failures > 0)); then
    echo "release-selftest: $failures FAILED" >&2
    exit 1
fi
echo "release-selftest: OK"
