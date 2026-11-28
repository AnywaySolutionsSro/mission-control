# Releasing Mission Control

Mission Control ships from GitHub Releases at
<https://github.com/AnywaySolutionsSro/mission-control/releases>. Each release is signed
with a Developer ID certificate, notarised by Apple and stapled. The app updates itself
with Sparkle 2.

**The trust model.** The Sparkle EdDSA key is the trust anchor:

- Installed apps accept only an appcast signed with that key (`SURequireSignedFeed`), and
  only an update archive signed with it (`SUPublicEDKey`, checked before extraction).
- Sparkle also checks that the update's code signature is valid, but **not** that it comes
  from the same Developer ID team. Any validly signed app with a good EdDSA signature
  would be installed.
- So the private key lives only in the protected `release` environment and in your
  Keychain, and everything below about the `release` environment protects it.

This document covers:

1. [The workflows](#the-workflows)
2. [One-time setup](#one-time-setup)
3. [Cutting a release](#cutting-a-release)
4. [First install on each Mac](#first-install-on-each-mac)
5. [Troubleshooting, recovery and key loss](#troubleshooting-recovery-and-key-loss)

## The workflows

| Workflow | Trigger | What it does | Secrets |
|---|---|---|---|
| `ci.yml` | every push and pull request | Job `lint`: shellcheck, the release self-test and actionlint. Job `build-and-test`: `swift build`, then `swift test` without coverage. | none |
| `merge-gate.yml` | a PR labelled `merge-gate`, then every push while the label is on | Runs `scripts/check.sh` (the 100% coverage gate), `scripts/build-app.sh` (ad hoc) and `scripts/e2e.sh`. The job to require is `merge-gate`. | none |
| `version-and-release.yml` | a push to `main` (a merge) | Looks up the merged PR, picks the next version from its branch name (see [Versions](#versions)), tags the merge commit, and dispatches `release.yml` on `main` with that tag. | none |
| `release.yml` | `workflow_dispatch` on `main` only, with input `tag` | Runs four jobs, listed below. | `sign` job only, via the `release` environment |

The four `release.yml` jobs:

- **`resolve`:** validates the tag, and requires its commit to be on `main` and to contain the previous release. It shows these in the summary before you approve.
- **`build`:** runs the check and the ad hoc build, with no secrets.
- **`sign`:**
  - re-signs with the Developer ID using `scripts/sign-app.sh`;
  - notarises;
  - staples;
  - zips;
  - Sparkle-signs;
  - writes the appcast.

  It runs no project code.
- **`publish`:** re-verifies the files, uploads them as a **draft** GitHub Release, and publishes it only when the repository variable `MC_AUTO_PUBLISH` is `true` and the tag still points at the commit that was built (see [The first signed release](#the-first-signed-release)).

How they run:

- **Runners.** All jobs run on GitHub-hosted runners. The macOS jobs use the `xcode-27` image with Xcode 27.2 selected by `.github/actions/xcode`, which fails unless the toolchain has Swift 6.2+ and the macOS 26+ SDK. Never add a self-hosted runner to this public repository.
- **Release code is reviewed code.** The secrets are only used by `release.yml` as it exists on `main`, started by `workflow_dispatch` on `main`. The `release` environment accepts only `main`, and the version workflow runs on `push` to `main`. A tag, branch or pull request therefore can't bring its own copy of a release workflow. The release tooling (`scripts/release.sh`, `scripts/sign-app.sh`) also always comes from `main`'s commit, never from the tag.
- **No project code next to the secrets.** All Swift, the tests and the package dependencies run in the `build` job, which has no secrets. The `sign` job gets the built bundle as an artifact and runs only two pure-shell scripts that call Apple tools: `sign-app.sh` and `release.sh`.

### What runs for which change

`scripts/change-scope.sh` sorts every changed path into a level, and a change takes the highest level of any path it touches. A path it doesn't recognise counts as `app`, so new kinds of files always get the full treatment until the script is taught about them.

| Level | Paths | CI `lint` | CI `build-and-test` | `merge-gate` full check | Release on merge |
|---|---|---|---|---|---|
| `docs` | `docs/`, `LICENSE`, `*.md` at the root | yes | skipped | skipped | no |
| `ci` | `.github/` (except the three below) | yes | skipped | skipped | no |
| `code` | `Tests/`, the test and helper scripts, `.github/workflows/merge-gate.yml` | yes | yes | yes | no |
| `app` | `Sources/`, `Package.*`, `Resources/`, `scripts/build-app.sh`, `sign-app.sh`, `release.sh`, `.github/workflows/release.yml`, `.github/actions/`, and anything unknown | yes | yes | yes | yes, by branch prefix |

The `merge-gate` check still needs the label for every PR, and still fails without it. For `docs` and `ci` changes it passes without a macOS build. `lint` decides the scope itself, so a failure to decide fails `lint` instead of skipping the build.

## One-time setup

You need admin rights on the repository, the GitHub CLI (`gh auth login`), and an Apple Developer Program membership.

### 1. Repository settings

Under **Settings → Actions → General**:

- **Fork pull request workflows from outside collaborators:** "Require approval for all external contributors".
- **Workflow permissions:** "Read repository contents and packages permissions". Leave "Allow GitHub Actions to create and approve pull requests" unticked.

Under **Settings → General → Releases**, enable **Immutable releases**. After it is published, a release's assets and its tag can no longer be changed or moved, even by someone holding a stolen token. The publish step uploads everything to a draft first, so it works with immutable releases.

Under **Settings → Code security**, enable **Private vulnerability reporting**. `SECURITY.md` points reporters to it.

### 2. Code owners, review and the merge gate for `main`

`.github/CODEOWNERS` assigns `.github/`, `scripts/`, the package manifests, `Resources/` and `SECURITY.md` to the maintainer, `@JakubZak1988`.

These paths define the checks and the release pipeline. Without the code-owner rule below, a PR could change its own workflow and, for example, make `merge-gate` pass without running anything.

Code owners only take effect when GitHub can resolve them:

1. Give the owner **write** access to the repository: **Settings → Collaborators and teams**. Owners without write access are ignored.
2. After pushing CODEOWNERS, check it. The command must print `[]`:
   ```sh
   gh api repos/AnywaySolutionsSro/mission-control/codeowners/errors --jq '.errors'
   ```

GitHub never counts a PR author's own approval. While the maintainer is the only code owner, a PR they open that touches these paths needs a second person with write access to approve it.

**Switching to a team later:**

1. Create the team in the organisation (for example `maintainers`), add its members, and give the team **write** access to the repository.
2. In a PR, replace `@JakubZak1988` with `@AnywaySolutionsSro/maintainers` on every line of `.github/CODEOWNERS`. The current owner reviews that PR.
3. After the merge, run the `codeowners/errors` check above again.
4. Add the team as a required reviewer of the `release` environment (section 4).

Create the label:

```sh
gh label create merge-gate --repo AnywaySolutionsSro/mission-control \
  --color B60205 --description "Ready to merge: run the full check (coverage, bundle, e2e)"
```

Create two branch rulesets under **Settings → Rules → Rulesets → New branch ruleset**, both targeting the default branch with **Enforcement:** Active.

**`main`** (history and review):

- **Bypass list:** Repository admin, "For pull requests only", so a sole maintainer can merge their own PR without a second reviewer. Leave it empty when there is more than one maintainer.
- **Rules:**
  - Restrict deletions.
  - Block force pushes.
  - Require a pull request before merging, with:
    - **Required approvals:** 1 or more;
    - **Dismiss stale pull request approvals when new commits are pushed:** on;
    - **Require review from Code Owners:** on;
    - **Require approval of the most recent reviewable push:** on.

**`main checks`** (nobody bypasses these):

- **Bypass list:** empty.
- **Rules:** Require status checks to pass, with "Require branches to be up to date before merging" ticked.
  - Add the checks `merge-gate`, `build-and-test` and `lint`.
  - A check appears in the picker only after it has run once, so open a PR first if one is missing.

Because the checks can't be bypassed and the branch must be up to date, a merge lands exactly the code the checks tested. Nothing runs the tests again on `main`: CI skips `main`, and the release build only builds.

How a PR gets merged:

1. Review the PR, including every change under `.github/` and `scripts/`. These run on the hosted runner with the PR's own definitions.
2. When the PR is ready, a maintainer adds the `merge-gate` label. Only people with triage access or higher can add labels.
3. The gate runs again on every push while the label is on. Removing the label turns it red.
4. Merge when `merge-gate` is green and the review is approved.

Without the label, the `merge-gate` job fails with "Add the 'merge-gate' label". This is deliberate: GitHub counts a skipped job as passing for a required check, so the gate never skips.

### 3. Release tags

Create a ruleset under **Settings → Rules → Rulesets → New tag ruleset**:

- **Target:** `v*`
- **Rules:** restrict updates and restrict deletions.
- **Bypass list:** empty.

Tag creation is left open on purpose. `version-and-release.yml` creates tags with the workflow's `GITHUB_TOKEN`, and a ruleset can't restrict tag creation without also bypassing it for every workflow.

Creating a tag can't release anything by itself:

- Only `release.yml` on `main`, dispatched by a writer or by the version workflow, can release.
- The release refuses any commit that isn't on `main`.
- You approve every release after reading the tag and commit in the summary.
- `publish` re-checks, just before it publishes, that the tag still resolves to the commit that was built.

**Stray tags.** Anyone with write access can still push a `v*` tag by hand, and the ruleset then stops anyone, you included, from deleting it. A stray tag never releases anything, but the version workflow takes the highest `v*` tag as its base, so a stray `v9.00.00` would make the next automatic release `v9.01.00`. Don't push `v*` tags except through [Manual: tag and dispatch](#manual-tag-and-dispatch). If one slips in, either release it deliberately through that path, or accept that the numbering continues from it.

### 4. The `release` environment

Create the environment under **Settings → Environments → New environment**, named `release`:

- **Required reviewers:** you (or the maintainers team). Every release waits for this approval before the `sign` job, and so any secret, starts.
- **Prevent self-review:** on, if more than one maintainer can approve.
- **Allow administrators to bypass configured protection rules:** **untick it.**
- **Deployment branches and tags:** "Selected branches and tags", with the branch rule `main` and nothing else.
- **Environment secrets:** add the ones in the table below. Store them in the environment, never as repository secrets.

**Environment secrets:**

| Name | What it is |
|---|---|
| `MC_DEVELOPER_ID_P12_BASE64` | Your Developer ID Application certificate and private key, exported as `.p12` and base64-encoded. |
| `MC_DEVELOPER_ID_P12_PASSWORD` | The password you set when exporting the `.p12`. |
| `MC_SIGN_IDENTITY` | The full identity name, e.g. `Developer ID Application: Anyway Solutions s.r.o. (ABCDE12345)`. |
| `APPLE_TEAM_ID` | Your 10-character Team ID. The release fails if any signature carries another team. |
| `APPLE_API_KEY_P8_BASE64` | The App Store Connect API key (`AuthKey_XXXXXXXXXX.p8`), base64-encoded, used for notarisation. |
| `APPLE_API_KEY_ID` | That key's Key ID. |
| `APPLE_API_ISSUER_ID` | Your App Store Connect Issuer ID (a UUID). |
| `SPARKLE_PRIVATE_ED_KEY` | The Sparkle EdDSA private key, as exported by `generate_keys -x`. |

**Repository variable** (not a secret, and not in the environment, because the secret-free `build` job also needs it):

| Name | What it is |
|---|---|
| `MC_SPARKLE_PUBLIC_KEY` | The Sparkle public key (base64, 44 characters). `build-app.sh` embeds it as `SUPublicEDKey`, and the archive and appcast signatures are checked against it twice: once in `sign`, and again in `publish`. |
| `MC_AUTO_PUBLISH` | Leave it unset until the first signed release has been checked by hand (see [The first signed release](#the-first-signed-release)). Then set it to `true` so `publish` publishes releases itself. Anything else leaves each release a draft. |

**Expiry.** The Developer ID Application certificate in use (team `72K9YQF24J`) expires on **28 December 2027**. Before then, create a new one, re-export the `.p12`, and replace `MC_DEVELOPER_ID_P12_BASE64` and `MC_DEVELOPER_ID_P12_PASSWORD`. Apps already signed and notarised keep working after the certificate expires. The App Store Connect API key and the Sparkle key don't expire. Losing the Sparkle private key means installed copies can no longer verify updates, so back it up from your Keychain (account `mission-control`).

Set each secret from a file or a prompt, never as a command-line argument, so it never lands in your shell history:

```sh
gh secret set NAME --env release --repo AnywaySolutionsSro/mission-control   # prompts for the value
gh secret set NAME --env release --repo AnywaySolutionsSro/mission-control < file
```

### 5. Developer ID certificate

1. Create the certificate in either place. The certificate and its private key land in your login Keychain.
   - In Xcode: **Settings → Accounts → (your team) → Manage Certificates → + → Developer ID Application**.
   - On developer.apple.com: **Certificates**.
2. Find the exact identity name for `MC_SIGN_IDENTITY`:
   ```sh
   security find-identity -v -p codesigning
   ```
3. Export the `.p12` from Keychain Access:
   1. Open **login → My Certificates** and expand "Developer ID Application: …" so the private key shows.
   2. Select the certificate and the key, then choose **File → Export Items…** with the `.p12` format.
   3. Set a strong password: it becomes `MC_DEVELOPER_ID_P12_PASSWORD`.
4. Store the certificate, then delete the export:
   ```sh
   base64 -i DeveloperID.p12 | gh secret set MC_DEVELOPER_ID_P12_BASE64 --env release --repo AnywaySolutionsSro/mission-control
   gh secret set MC_DEVELOPER_ID_P12_PASSWORD --env release --repo AnywaySolutionsSro/mission-control
   gh secret set MC_SIGN_IDENTITY --env release --repo AnywaySolutionsSro/mission-control
   gh secret set APPLE_TEAM_ID --env release --repo AnywaySolutionsSro/mission-control
   rm DeveloperID.p12
   ```

### 6. Notarisation: App Store Connect API key

1. Create the key:
   1. In App Store Connect, open **Users and Access → Integrations → App Store Connect API → Team Keys**.
   2. Generate a key with the **Developer** role.
   3. Download `AuthKey_<KEYID>.p8`. You can download it only once.
2. Note the Key ID and the Issuer ID shown on that page.
3. Store the key, then delete the download:
   ```sh
   base64 -i AuthKey_XXXXXXXXXX.p8 | gh secret set APPLE_API_KEY_P8_BASE64 --env release --repo AnywaySolutionsSro/mission-control
   gh secret set APPLE_API_KEY_ID --env release --repo AnywaySolutionsSro/mission-control
   gh secret set APPLE_API_ISSUER_ID --env release --repo AnywaySolutionsSro/mission-control
   rm AuthKey_XXXXXXXXXX.p8
   ```

The key is scoped to App Store Connect. Unlike an Apple ID and app-specific password, it can't sign into your Apple account, and you can revoke it on its own.

In CI the job writes the key to a 0600 file in `$RUNNER_TEMP` and deletes it in an `if: always()` step.

To release from your own Mac, either:

- point `MC_NOTARY_KEY_PATH`, `MC_NOTARY_KEY_ID` and `MC_NOTARY_ISSUER` at a 0600 copy of the key; or
- store a Keychain profile once and set `MC_NOTARY_PROFILE=mc-notary`:
  ```sh
  xcrun notarytool store-credentials mc-notary --key AuthKey_XXXXXXXXXX.p8 --key-id XXXXXXXXXX --issuer <issuer-uuid>
  ```

### 7. Sparkle keys

Use the Sparkle release that `scripts/release.sh` pins (2.10.1), and check its SHA-256:

```sh
mkdir -p ~/Sparkle-2.10.1 && cd ~/Sparkle-2.10.1
curl -fLO https://github.com/sparkle-project/Sparkle/releases/download/2.10.1/Sparkle-2.10.1.tar.xz
echo "1a856d2a9edb8e628de88121d7be04cf0e2167f8641650b78fca00b14244cf27  Sparkle-2.10.1.tar.xz" | shasum -a 256 -c
tar -xJf Sparkle-2.10.1.tar.xz
```

1. Generate the key pair:
   ```sh
   ./bin/generate_keys
   ```
   The private key stays in your login Keychain. The command prints the public key, the value after `SUPublicEDKey`. Run `./bin/generate_keys -p` to print it again later.
2. Store the public key as a repository variable:
   ```sh
   gh variable set MC_SPARKLE_PUBLIC_KEY --repo AnywaySolutionsSro/mission-control --body "<public key>"
   ```
3. Export the private key for the secret, store it, then delete the file:
   ```sh
   ./bin/generate_keys -x sparkle_private_key
   gh secret set SPARKLE_PRIVATE_ED_KEY --env release --repo AnywaySolutionsSro/mission-control < sparkle_private_key
   rm sparkle_private_key
   ```
4. Back up the private key in your password manager. Every installed copy trusts only this key (see [key loss](#troubleshooting-recovery-and-key-loss)).

Use one key for Mission Control and never commit it. The public key is not secret: it ships inside every app.

## Cutting a release

### Versions

Tags are `vMAJOR.MINOR.PATCH`, with MINOR and PATCH always two digits, for example `v1.00.00`, `v1.01.00` or `v1.00.01`.

- **MINOR** goes up for a feature release, and PATCH goes back to `00`: `v1.00.00 → v1.01.00`.
- **PATCH** goes up for a hotfix: `v1.01.00 → v1.01.01`.
- **MAJOR** goes up for breaking changes: `v1.02.03 → v2.00.00`.

Limits:

- MAJOR starts at 1.
- MINOR and PATCH stop at 99. Going past 99 fails loudly; release a `major/*` (or `features/*`) branch instead.

The tag sets both versions in the app:

| Tag | `CFBundleShortVersionString`: shown, and `sparkle:shortVersionString` | `CFBundleVersion` = MAJOR×10000 + MINOR×100 + PATCH: `sparkle:version`, the number Sparkle compares |
|---|---|---|
| `v1.00.00` | `1.00.00` | `10000` |
| `v1.00.01` | `1.00.01` | `10001` |
| `v1.01.00` | `1.01.00` | `10100` |
| `v12.34.56` | `12.34.56` | `123456` |

`scripts/release.sh version v1.01.00` prints both. It is the one place that validates a tag: MAJOR 1–9999 with no leading zero, then two-digit MINOR and PATCH. `scripts/release-selftest.sh` tests it, and CI runs the self-test.

### Automatic: the branch name decides

After a PR is merged into `main`, `version-and-release.yml` looks up the merged PR's branch name:

| Merged branch | Effect | Example |
|---|---|---|
| `features/<name>` | MINOR + 1, PATCH = 00 | `v1.00.00 → v1.01.00` |
| `hotfix/<name>` or `bug/<name>` | PATCH + 1 | `v1.01.00 → v1.01.01` |
| `major/<name>` | MAJOR + 1, MINOR = PATCH = 00 | `v1.02.00 → v2.00.00` |
| anything else (`feature/x`, `docs/x`, `fix/x`, …) | no tag, no release | |

Rules for the branch name:

- `feature/` (singular) does **not** release; only `features/` does.
- `<name>` must start with a letter or digit and contain only letters, digits, `.`, `_`, `-` and `/`. Any other name counts as "anything else".
- The base is the highest existing `vMAJOR.MINOR.PATCH` tag. With no tag yet, the first release is `v1.00.00`, whichever release prefix the branch has.
- Only PRs from branches of this repository release; fork PRs and direct pushes don't. Merge fork work through a maintainer branch, or tag by hand.
- Only changes to the app release: if nothing since the latest release is an `app` change (see [What runs for which change](#what-runs-for-which-change)), the merge makes no tag. Those changes ship with the next release that changes the app.

The workflow then:

1. Creates the annotated tag on the merge commit. If two merges race for the same version, the loser computes the next version again and retries, up to 5 times.
2. Starts **Actions → Release** on `main` with that tag.

### Manual: tag and dispatch

Use this for a release that didn't come from a release branch. Tag a commit that is on `main`, push only that tag, then start the release on `main`:

```sh
git switch main && git pull --ff-only
git tag -a v1.00.00 -m "Mission Control 1.00.00" && git push origin v1.00.00
gh workflow run release.yml --repo AnywaySolutionsSro/mission-control --ref main -f tag=v1.00.00
```

Pushing a tag alone starts nothing. Don't tag by hand a version that the automatic path will produce.

### What the release does

1. **`resolve`** runs on `main`'s dispatched commit. It:
   - validates the tag with `scripts/release.sh version`;
   - resolves the tag to a commit;
   - checks that the commit is on `main`;
   - checks that the commit **contains the previous release**, the highest release tag below this one. This stops anyone from releasing an older commit under a newer version (a rollback).

   The job summary shows:
   - the tag, its commit SHA, and the version and build;
   - the `main` commit the release tooling comes from;
   - whether the commit is on `main`;
   - the previous release and its SHA, whether this commit contains it, and the number of commits since.
2. **Approve** the `release` deployment in four checks:
   1. On the run page, confirm the workflow is **Release**, the event is **workflow_dispatch** and the branch is **main**. Only then trust the summary: another workflow or branch could print a convincing summary of its own.
   2. Open the `resolve` job summary.
   3. Check that the tag, commit, previous release and commits since are what you expect, and that both checks say **yes**.
   4. Approve.

   Until you approve, no secret is used.
3. **`build`** (no secrets) checks out the tag's commit, then:
   1. runs `scripts/build-app.sh` with an ad hoc signature, without running the tests again: `main` only receives commits whose PR passed `merge-gate` on an up-to-date branch, and nobody can bypass that check;
   2. uploads the bundle, zipped with `ditto`, as a one-day artifact;
   3. records the zip's SHA-256.
4. **`sign`** (secrets, no project code). The release tooling (`scripts/release.sh`, `scripts/sign-app.sh`) comes from `main`'s dispatched commit; only `Resources/` (the entitlements) comes from the tag's commit. Then:
   1. Downloads the bundle by artifact ID, with GitHub's digest check, and requires the zip's SHA-256 to match the one the `build` job recorded.
   2. `scripts/release.sh pin-sparkle` handles the app's `Sparkle.framework`:
      - It compares the framework with the pinned, hash-verified Sparkle release. Every file must exist there, with identical resources and symlinks, and the same architectures for code.
      - It then replaces the framework with that release's copy, keeping only the parts the app shipped. Whatever the build produced, the shipped Sparkle is the verified one.
   3. Imports the certificate into a temporary keychain and writes the API key to a 0600 file.
   4. `scripts/sign-app.sh` re-signs inside out with hardened runtime and secure timestamps, in this order:
      - Sparkle's XPC services;
      - `Autoupdate`;
      - `Updater.app`;
      - `Sparkle.framework`;
      - `mc-hook`;
      - the main executable;
      - the bundle.
   5. `scripts/release.sh package` takes over:
      - checks the Info.plist and every signature;
      - notarises, staples and runs `spctl`;
      - zips and Sparkle-signs;
      - checks the signature against `SUPublicEDKey` with OpenSSL;
      - writes `appcast.xml`, then signs it with Sparkle's `sign_update`, which appends a `<!-- sparkle-signatures: … -->` block. Installed apps refuse an unsigned appcast (`SURequireSignedFeed`).
      - checks the appcast signature with `sign_update --verify`, and again with OpenSSL against `SUPublicEDKey`;
      - writes `SHA256SUMS`.
   6. Deletes the keychain and key files.
5. **`publish`** (write token, no secrets):
   1. Re-verifies the files with `scripts/release.sh verify`: checksums, length, URL, and the Ed25519 signatures of the archive and of the appcast against `MC_SPARKLE_PUBLIC_KEY`. The appcast's signature block must be the very last thing in the file, so nothing can be appended after signing.
   2. Creates a draft with three files:
      - `MissionControl-1.00.00.zip`
      - `appcast.xml`
      - `SHA256SUMS`
   3. Stops there, leaving the draft, unless the repository variable `MC_AUTO_PUBLISH` is `true`.
   4. Otherwise checks that the tag still resolves to the commit that `resolve` approved and `build` built, and refuses to publish if it moved. Then it publishes the draft.

   The release is published without changing **latest**. Then the highest published version is marked latest. Two releases that finish in any order therefore end with the higher one as latest. If the list of releases can't be read, publish fails rather than guessing.

### The first signed release

The first release that goes through Developer ID signing, notarisation and Sparkle signing is checked on a real Mac before anyone can update to it. Leave `MC_AUTO_PUBLISH` unset, so the release workflow stops at a draft.

1. Run the release as usual. When `publish` finishes, the release `vX.YY.ZZ` exists as a **draft**.
2. Download the draft's files. Drafts are visible only to people with write access:
   ```sh
   mkdir -p ~/mc-draft && cd ~/mc-draft
   gh release download vX.YY.ZZ --repo AnywaySolutionsSro/mission-control
   shasum -a 256 -c SHA256SUMS
   ```
3. On a Mac, open it:
   1. Double-click the zip and move **Mission Control** to `/Applications` (quit and replace any older copy).
   2. Open it. macOS must open it after the usual "downloaded from the Internet" confirmation, without any "cannot be verified" warning. If you get one, stop: delete the draft and investigate.
   3. Check the version under **Mission Control → About Mission Control**.
   4. Choose **Mission Control → Check for Updates…**. Sparkle's window must open. With no published release yet, it reports that it couldn't load the update feed; that is expected.
4. Check that the tag still points at the commit the workflow built. Compare with the `Commit` line of the `resolve` summary:
   ```sh
   gh api repos/AnywaySolutionsSro/mission-control/commits/refs/tags/vX.YY.ZZ --jq .sha
   ```
5. Publish the draft and mark it latest:
   ```sh
   gh release edit vX.YY.ZZ --repo AnywaySolutionsSro/mission-control --draft=false --latest
   ```
   Or use **Publish release** on the draft's page.
6. From then on, let the workflow publish by itself:
   ```sh
   gh variable set MC_AUTO_PUBLISH --repo AnywaySolutionsSro/mission-control --body true
   ```
   To go back to checking each release by hand, delete the variable (`gh variable delete MC_AUTO_PUBLISH --repo AnywaySolutionsSro/mission-control`), and repeat steps 2–5 for each draft.
6. Installed apps find the update through `https://github.com/AnywaySolutionsSro/mission-control/releases/latest/download/appcast.xml` within a day, or right away from **Check for Updates…**.

Runs for different tags proceed in parallel; they converge on the right "latest" as described above. A second run for the same tag waits for the first and is never cancelled.

### From your own Mac

Use this when GitHub Actions is unavailable. It runs the same scripts. You need:

- your Developer ID certificate in your login Keychain;
- the Sparkle private key in your login Keychain;
- notary credentials, as in step 6;
- the tag already pushed, for the publish step.

`MC_EXPECTED_SHA` must be the commit you actually built (recorded before building), never a fresh lookup of the tag: publish compares the two, so a tag moved in between is caught. In the release workflow it is the `Commit` shown in the `resolve` summary.

```sh
git switch --detach v1.00.00                # build exactly the tagged commit
built="$(git rev-parse HEAD)"               # the commit you build: publish checks the tag still points here
eval "$(scripts/release.sh version v1.00.00)"; export MC_VERSION MC_BUILD
export MC_SPARKLE_PUBLIC_KEY="<public key>" APPLE_TEAM_ID=ABCDE12345 MC_NOTARY_PROFILE=mc-notary
MC_SIGN_IDENTITY="-" scripts/build-app.sh
scripts/release.sh pin-sparkle "build/Mission Control.app"
MC_SIGN_IDENTITY="Developer ID Application: … (ABCDE12345)" scripts/sign-app.sh "build/Mission Control.app"
scripts/release.sh package                  # Sparkle-signs (archive and appcast) with the key in your login Keychain
MC_SPARKLE_PUBLIC_KEY="<public key>" scripts/release.sh verify
# Uploads a draft; publishes it only with MC_AUTO_PUBLISH=true and while the tag still points at the built commit.
MC_EXPECTED_SHA="$built" scripts/release.sh publish v1.00.00   # needs gh with write access
```

### Dry run (no Apple, no GitHub)

The dry run works on an ad hoc bundle:

```sh
scripts/release.sh pin-sparkle "build/Mission Control.app"
MC_DRY_RUN=1 MC_SIGN_IDENTITY=- scripts/sign-app.sh "build/Mission Control.app"
MC_DRY_RUN=1 scripts/release.sh package
```

It skips the Developer ID checks, notarisation and stapling. Everything else runs:

- the inside-out re-sign;
- the zip;
- the Sparkle signature and its OpenSSL check against `SUPublicEDKey`;
- the appcast, its Sparkle signature, and both checks of it (`sign_update --verify` and OpenSSL);
- the checksums.

Two guards keep dry-run output from shipping:

- It leaves a `.dry-run` marker in `build/release/`, and `release.sh publish` refuses to publish that output.
- `MC_DRY_RUN=1` is refused on CI.

To try it without touching your real key, use a throwaway key in a temporary directory:

```sh
tmp="$(mktemp -d)"; openssl genpkey -algorithm ed25519 -outform DER -out "$tmp/k.der"
tail -c 32 "$tmp/k.der" | base64 > "$tmp/private"                                       # Sparkle key format
openssl pkey -inform DER -in "$tmp/k.der" -pubout -outform DER | tail -c 32 | base64     # the public key
```

Build a bundle with that public key as `MC_SPARKLE_PUBLIC_KEY`, re-sign it as above, then run:

```sh
SPARKLE_PRIVATE_ED_KEY="$(cat "$tmp/private")" MC_DRY_RUN=1 scripts/release.sh package
```

The Ed25519 check needs OpenSSL 3 or newer. macOS's `/usr/bin/openssl` is LibreSSL, so use Homebrew's `openssl`, or set `MC_OPENSSL`.

## First install on each Mac

After this first install, every later version arrives through the app's own updater.

1. Open <https://github.com/AnywaySolutionsSro/mission-control/releases/latest> and download `MissionControl-MAJOR.MINOR.PATCH.zip`.
2. Optional: check it against `SHA256SUMS` from the same release:
   ```sh
   cd ~/Downloads && shasum -a 256 -c SHA256SUMS --ignore-missing
   ```
3. Double-click the zip to unpack it, then move **Mission Control** to **/Applications**. If an older copy from `scripts/install.sh` is already there, quit it first and replace it.
4. Open it from /Applications. It is notarised, so macOS opens it after the usual "downloaded from the Internet" confirmation. If macOS says it cannot verify the app, don't bypass the warning: delete the copy and download it again.
5. Continue with the role setup in the README (Studio: both; laptop: client).

Updates are checked once a day. **Mission Control → Check for Updates…** checks right away. Installing an update restarts the app. On the Studio, pending decisions survive the restart.

## Troubleshooting, recovery and key loss

### Re-running

Every step can be re-run safely:

- **`version-and-release.yml`:**
  - If the merge commit already has a release tag, the re-run reuses it instead of creating another, then dispatches the release again.
  - If the tag was created but the dispatch failed, re-run the job, or start the release by hand: `gh workflow run release.yml --ref main -f tag=vX.YY.ZZ`.
- **`release.yml`:**
  - **Re-run failed jobs:** this reuses the earlier jobs' artifacts. The unsigned bundle is kept for 1 day and the release files for 7.
  - **Run it again from scratch:** use the same `gh workflow run` command.
  - **`publish`** finds an existing draft and resumes it, uploading the files again and publishing. If the release is already published with the same `SHA256SUMS`, publish does nothing. If it was published with *different* files, it stops: never replace a published release, release a new version instead.
- **A broken release:**
  1. Delete the draft, or mark the bad release as not latest.
  2. Fix the problem on `main` through a `hotfix/*` or `bug/*` branch, which releases the next PATCH version.

  Never move or reuse a tag. The tag ruleset and immutable releases also prevent it.

### Errors

- **Notarisation rejected:** `release.sh` prints the notary log. Usual causes:
  - code signed without the hardened runtime or the timestamp, or unsigned nested code. `sign-app.sh` signs everything inside out and checks each item.
  - a file in the bundle that isn't code but sits where code is expected.
- **"the update signature does not match the app's SUPublicEDKey":** the `SPARKLE_PRIVATE_ED_KEY` secret and the `MC_SPARKLE_PUBLIC_KEY` variable are not a pair. Fix them before releasing: installed apps would refuse this update. The same applies to the appcast's signature.
- **"left vX.YY.ZZ as a draft":** `MC_AUTO_PUBLISH` is not `true`. That is the intended state until the first signed release was checked; see [The first signed release](#the-first-signed-release).
- **"vX.YY.ZZ now resolves to …, not the built commit":** the tag was changed after the build. Don't publish that draft: delete it, find out who moved the tag, and release a new version.
- **"… is not on main":** the tag points at a commit that never reached `main`. Delete that tag and tag a commit on `main`.
- **"tag … does not exist":** push the tag before dispatching.
- **Out-of-order releases:** when an older version is published after a newer one, the newer one stays latest. The appcast that installed apps read stays the newer one's. Re-running `publish` for any release re-applies "latest" to the highest.
- **"does not contain the previous release":** the tag points at a commit older than, or beside, the last release. Release a commit on `main` that includes it.
- **"No release: … does not contain the latest release":** the version workflow saw a merge commit that predates the newest release tag. Its changes are already in, or will ship with, a later release. Nothing to do.
- **"No release: … not the merge of exactly one same-repository PR":** a direct push, a fork PR, or GitHub's PR index not ready after 5 tries. Re-run the job, or tag by hand.
- **"Sparkle.framework … differs from Sparkle 2.10.1":** the build embedded a Sparkle that is not the pinned release, or a different version. Align Package.swift's Sparkle version with `SPARKLE_VERSION` in `scripts/release.sh`.

### Key loss and leaks

- **Sparkle private key leaked:**
  1. Treat it as an emergency. Sparkle accepts any update with a valid code signature from **any** Developer ID team, so the key is the only real barrier: whoever holds it and can serve installed apps an appcast can install their own build. Serving the appcast also needs control of this repository's releases (the feed URL is pinned), but don't rely on that.
  2. Generate a new key pair.
  3. Release a version signed with the **old** key whose `SUPublicEDKey` is the **new** public key. See Sparkle's key rotation guidance at <https://sparkle-project.org/documentation/>.
  4. Switch `SPARKLE_PRIVATE_ED_KEY` and `MC_SPARKLE_PUBLIC_KEY` to the new pair for every later release.
- **Sparkle private key lost:** read the same Sparkle guidance on whether, and how, installed copies can accept a new key. If they can't, ask users to reinstall from the Releases page.
- **Developer ID certificate leaked:**
  1. Revoke it at developer.apple.com.
  2. Create a new one.
  3. Replace the `MC_DEVELOPER_ID_P12_*` and `MC_SIGN_IDENTITY` secrets.
- **App Store Connect API key leaked:**
  1. Revoke it in App Store Connect.
  2. Create a new one.
  3. Replace the three `APPLE_API_*` secrets.
