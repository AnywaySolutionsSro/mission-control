# Releasing Mission Control

Mission Control is shipped from GitHub Releases at
<https://github.com/AnywaySolutionsSro/mission-control/releases>. Each release is signed
with a Developer ID certificate, notarised by Apple and stapled. The app updates itself
with Sparkle 2, which accepts only updates that pass two checks: an EdDSA signature from
your Sparkle key, and a code signature from the same Developer ID team.

This document covers:

1. [The workflows](#the-workflows)
2. [One-time setup](#one-time-setup)
3. [Cutting a release](#cutting-a-release)
4. [First install on each Mac](#first-install-on-each-mac)
5. [Troubleshooting and key loss](#troubleshooting-and-key-loss)

## The workflows

| Workflow | Runs on | What it does | Secrets |
|---|---|---|---|
| `.github/workflows/ci.yml` | every push and pull request | Lints with shellcheck and actionlint (job `lint`), then runs `swift build` and `swift test` without coverage (job `build-and-test`). | none |
| `.github/workflows/merge-gate.yml` | a PR labelled `merge-gate`, then every push while the label is on | Runs `scripts/check.sh` (the 100% coverage gate), `scripts/build-app.sh` (ad hoc) and `scripts/e2e.sh`. The job to require is `merge-gate`. | none |
| `.github/workflows/version-and-release.yml` | a PR merged into `main` | Picks the next version from the merged branch's name (see [Versions](#versions)), creates the annotated tag on the merge commit, and starts `release.yml` on that tag. | none |
| `.github/workflows/release.yml` | a tag `vMAJOR.MINOR.PATCH` pushed by hand, or started by `version-and-release.yml` | Validates the tag, runs `scripts/check.sh`, then the Developer ID build, notarisation, stapling, zip, Sparkle signature and appcast, then publishes the GitHub Release. | `release` environment only |

How they run:

- **Runners.** All jobs run on GitHub-hosted runners. The macOS jobs use the `xcode-27` image with Xcode 27.2 selected by `.github/actions/xcode`, which fails unless the toolchain has Swift 6.2+ and the macOS 26+ SDK. Never add a self-hosted runner to this public repository.
- **Merge gate.** A maintainer adds the `merge-gate` label when a PR is ready to merge. The gate runs again on every new push while the label is on. Removing the label turns the check red.
  - Without the label, the `merge-gate` job fails with "Add the 'merge-gate' label". This is deliberate: GitHub counts a skipped job as passing for a required check, so the gate is never skipped.

## One-time setup

You need admin rights on the repository, the GitHub CLI (`gh auth login`), and an Apple Developer Program membership.

### 1. Repository settings

Under **Settings → Actions → General**:

- **Fork pull request workflows from outside collaborators:** "Require approval for all external contributors".
- **Workflow permissions:** "Read repository contents and packages permissions". Leave "Allow GitHub Actions to create and approve pull requests" unticked.

Under **Settings → Code security**, enable **Private vulnerability reporting**. `SECURITY.md` points reporters to it.

### 2. The `merge-gate` label and branch protection for `main`

Create the label:

```sh
gh label create merge-gate --repo AnywaySolutionsSro/mission-control \
  --color B60205 --description "Ready to merge: run the full check (coverage, bundle, e2e)"
```

Open **Settings → Rules → Rulesets → New branch ruleset** and create a ruleset with:

- **Name:** `main`
- **Enforcement:** Active
- **Bypass list:** empty
- **Target:** the default branch
- **Rules:**
  - Restrict deletions.
  - Block force pushes.
  - Require a pull request before merging.
  - Require status checks to pass, with "Require branches to be up to date before merging" ticked. Add the checks `merge-gate`, `build-and-test` and `lint`. Each check only appears in the picker after it has run once, so open a PR first if it's missing.

Only people with triage access or higher can add labels, so only maintainers can start the merge gate. When a PR is reviewed and ready, add the label. Merge when `merge-gate` is green.

### 3. Protect release tags

Create a **tag ruleset** under **Settings → Rules → Rulesets → New tag ruleset** with:

- **Target:** `v*`
- **Rules:** restrict creations, updates and deletions.
- **Bypass list:** you (or a maintainers team), plus the **GitHub Actions** app, for creations only.

This stops anyone else from pushing a release tag. `version-and-release.yml` creates tags with the workflow token, so it needs the GitHub Actions bypass. Only workflows that run in this repository with `contents: write` can use that token: `pull_request` runs from forks get a read-only token.

### 4. The `release` environment

Under **Settings → Environments → New environment**, create `release` and set:

- **Required reviewers:** you. Every release then waits for your approval before any secret is released to the job.
- **Deployment branches and tags:** "Selected branches and tags", then add a **tag** rule `v*`.
- **Environment secrets and variables:** add the ones in the tables below. Store them in the environment, never as repository secrets.

The workflow also refuses a tag whose commit is not on `main`, and it runs only in `AnywaySolutionsSro/mission-control`.

**Environment secrets:**

| Name | What it is |
|---|---|
| `MC_DEVELOPER_ID_P12_BASE64` | Your Developer ID Application certificate and private key, exported as `.p12` and base64-encoded. |
| `MC_DEVELOPER_ID_P12_PASSWORD` | The password you set when exporting the `.p12`. |
| `MC_SIGN_IDENTITY` | The full identity name, e.g. `Developer ID Application: Anyway Solutions s.r.o. (ABCDE12345)`. |
| `APPLE_ID` | The Apple ID email used for notarisation. |
| `APPLE_TEAM_ID` | Your 10-character Team ID. The release fails if the bundle's signing team differs. |
| `APPLE_APP_PASSWORD` | An app-specific password for that Apple ID. |
| `SPARKLE_PRIVATE_ED_KEY` | The Sparkle EdDSA private key, as exported by `generate_keys -x`. |

**Environment variable (not a secret):**

| Name | What it is |
|---|---|
| `MC_SPARKLE_PUBLIC_KEY` | The Sparkle public key (base64, 44 characters). `build-app.sh` embeds it as `SUPublicEDKey`, and `release.sh` checks that the update signature verifies against it. |

Set each secret from a file or a prompt, never as a command-line argument, so it never lands in your shell history:

```sh
gh secret set NAME --env release --repo AnywaySolutionsSro/mission-control   # prompts for the value
gh secret set NAME --env release --repo AnywaySolutionsSro/mission-control < file
```

### 5. Developer ID certificate

1. Create the certificate:
   - In Xcode, open **Settings → Accounts → (your team) → Manage Certificates → + → Developer ID Application**.
   - Or use developer.apple.com → Certificates. The certificate and its private key land in your login Keychain.
2. Find the exact identity name for `MC_SIGN_IDENTITY`:
   ```sh
   security find-identity -v -p codesigning
   ```
3. Export the certificate as `.p12`:
   - Open **Keychain Access → login → My Certificates**.
   - Expand "Developer ID Application: …" so the private key shows.
   - Select the certificate and the key, then choose **File → Export Items…** and the `.p12` format.
   - Set a strong password: it becomes `MC_DEVELOPER_ID_P12_PASSWORD`.
4. Store the certificate, then delete the export:
   ```sh
   base64 -i DeveloperID.p12 | gh secret set MC_DEVELOPER_ID_P12_BASE64 --env release --repo AnywaySolutionsSro/mission-control
   gh secret set MC_DEVELOPER_ID_P12_PASSWORD --env release --repo AnywaySolutionsSro/mission-control
   gh secret set MC_SIGN_IDENTITY --env release --repo AnywaySolutionsSro/mission-control
   rm DeveloperID.p12
   ```

### 6. Notarisation credentials

1. Create an app-specific password: go to <https://account.apple.com>, then **Sign-In and Security → App-Specific Passwords**.
2. Look up your Team ID at developer.apple.com under **Membership details**.
3. Store the secrets:
   ```sh
   gh secret set APPLE_ID --env release --repo AnywaySolutionsSro/mission-control
   gh secret set APPLE_TEAM_ID --env release --repo AnywaySolutionsSro/mission-control
   gh secret set APPLE_APP_PASSWORD --env release --repo AnywaySolutionsSro/mission-control
   ```

To release from your own Mac as well, store the same credentials once as a Keychain profile. `notarytool` asks for the password itself:

```sh
xcrun notarytool store-credentials mc-notary --apple-id you@example.com --team-id ABCDE12345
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
   The private key stays in your login Keychain. The command prints the public key (the value after `SUPublicEDKey`). Run `./bin/generate_keys -p` to print it again later.
2. Store the public key as an environment variable:
   ```sh
   gh variable set MC_SPARKLE_PUBLIC_KEY --env release --repo AnywaySolutionsSro/mission-control --body "<public key>"
   ```
3. Export the private key for the secret, store it, then delete the file:
   ```sh
   ./bin/generate_keys -x sparkle_private_key
   gh secret set SPARKLE_PRIVATE_ED_KEY --env release --repo AnywaySolutionsSro/mission-control < sparkle_private_key
   rm sparkle_private_key
   ```
4. Back up the private key in your password manager. Every installed copy trusts only this key, so losing it means installed apps can no longer update themselves (see [key loss](#troubleshooting-and-key-loss)).

Use one key for Mission Control and never commit it. The public key is not secret: it ships inside every app.

## Cutting a release

### Versions

Tags are `vMAJOR.MINOR.PATCH`, with MINOR and PATCH always two digits: `v1.00.00`, `v1.01.00`, `v1.00.01`.

- **MINOR** goes up for a feature release (`v1.00.00 → v1.01.00`, PATCH back to `00`).
- **PATCH** goes up for a hotfix (`v1.01.00 → v1.01.01`).
- **MAJOR** goes up for breaking changes (`v1.02.03 → v2.00.00`).

MINOR and PATCH stop at 99. Going past that fails loudly; release a `major/*` (or `features/*`) branch instead.

The tag sets both versions in the app:

| Tag | `CFBundleShortVersionString` (shown, `sparkle:shortVersionString`) | `CFBundleVersion` = MAJOR×10000 + MINOR×100 + PATCH (`sparkle:version`, what Sparkle compares) |
|---|---|---|
| `v1.00.00` | `1.00.00` | `10000` |
| `v1.00.01` | `1.00.01` | `10001` |
| `v1.01.00` | `1.01.00` | `10100` |
| `v12.34.56` | `12.34.56` | `123456` |

`scripts/release.sh version v1.01.00` prints both. `release.yml` refuses any tag that doesn't match `^v[0-9]+\.[0-9]{2}\.[0-9]{2}$`. `release.sh` is a little stricter: MAJOR has no leading zero and at most 4 digits.

### Automatic: the branch name decides

When a PR is merged into `main`, `version-and-release.yml` reads the name of the merged branch:

| Merged branch | Effect | Example |
|---|---|---|
| `features/<name>` | MINOR + 1, PATCH = 00 | `v1.00.00 → v1.01.00` |
| `hotfix/<name>` or `bug/<name>` | PATCH + 1 | `v1.01.00 → v1.01.01` |
| `major/<name>` | MAJOR + 1, MINOR = PATCH = 00 | `v1.02.00 → v2.00.00` |
| anything else (`feature/x`, `docs/x`, `fix/x`, …) | no tag, no release | |

Rules for the branch name:

- `feature/` (singular) does **not** release; only `features/` does.
- `<name>` must start with a letter or digit and may contain only letters, digits, `.`, `_`, `-` and `/`. Any other name (spaces, quotes, `$`, …) counts as "anything else".
- The base is the highest existing `vMAJOR.MINOR.PATCH` tag. When there is none, the first release is `v1.00.00`, whichever of the release prefixes the branch has.
- PRs from forks never release. Merge them through a maintainer branch, or tag by hand.

When a release is due, the workflow:

1. creates the annotated tag on the merge commit;
2. starts **Actions → Release** on that tag.

You then approve the `release` deployment, as in step 3 below.

### Manual: push a tag

Manual tags still work, for example for the first release or for a fork PR. Tag a commit that is on `main`, and push only that tag:

```sh
git switch main && git pull --ff-only
git tag -a v1.00.00 -m "Mission Control 1.00.00" && git push origin v1.00.00
```

Don't tag a version that the automatic path will also produce. Its tag creation fails if the tag already exists.

### What the release does

1. `release.yml` validates the tag, then checks that the tagged commit is on `main`.
2. Before any secret is released, it waits for a reviewer to approve the `release` deployment.
3. In **Actions → Release**, review and approve the deployment.
4. The `build` job then:
   - runs `check.sh`;
   - imports the certificate into a temporary keychain;
   - builds with `build-app.sh`;
   - notarises and staples;
   - zips, Sparkle-signs and writes `appcast.xml`;
   - deletes the temporary keychain.
5. The `publish` job, which has no secrets, creates the release as a draft, uploads three files, then publishes it:
   - `MissionControl-1.00.00.zip`
   - `appcast.xml`
   - `SHA256SUMS`
6. Installed apps find the update through `https://github.com/AnywaySolutionsSro/mission-control/releases/latest/download/appcast.xml` within a day, or right away from **Check for Updates…**.

### From your own Mac

Use this path when GitHub Actions is unavailable. It runs the same scripts. Your Developer ID certificate, the `mc-notary` profile and the Sparkle private key must all be in your login Keychain. The tag must already be pushed for the publish step.

```sh
eval "$(scripts/release.sh version v1.00.00)"; export MC_VERSION MC_BUILD
export MC_SIGN_IDENTITY="Developer ID Application: … (ABCDE12345)"
export MC_SPARKLE_PUBLIC_KEY="<public key>" APPLE_TEAM_ID=ABCDE12345 MC_NOTARY_PROFILE=mc-notary
scripts/build-app.sh
scripts/release.sh package          # signs with the Sparkle key in your login Keychain
scripts/release.sh publish v1.00.00   # needs gh logged in with write access
```

### Dry run (no Apple, no GitHub)

`MC_DRY_RUN=1 scripts/release.sh package` works on an ad hoc bundle. It skips notarisation, stapling and the Developer ID checks, but runs everything else: the zip, the Sparkle signature with its independent check against the app's `SUPublicEDKey`, the appcast and the checksums.

- It leaves a `.dry-run` marker in `build/release/`, and `release.sh publish` refuses to publish that output.
- `MC_DRY_RUN=1` is refused on CI.

To try it without touching your real key, use a throwaway key in a temporary directory:

```sh
tmp="$(mktemp -d)"; openssl genpkey -algorithm ed25519 -outform DER -out "$tmp/k.der"
tail -c 32 "$tmp/k.der" | base64 > "$tmp/private"                                       # Sparkle key format
openssl pkey -inform DER -in "$tmp/k.der" -pubout -outform DER | tail -c 32 | base64     # the public key
```

Build a bundle with that public key as `MC_SPARKLE_PUBLIC_KEY`, then run:

```sh
SPARKLE_PRIVATE_ED_KEY="$(cat "$tmp/private")" MC_DRY_RUN=1 scripts/release.sh package
```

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

## Troubleshooting and key loss

- **Notarisation rejected:** `release.sh` prints the notary log. The usual causes are a binary missing the hardened runtime or the timestamp, or an unsigned nested binary in Sparkle.framework. Both are handled by `build-app.sh`.
- **"the update signature does not match the app's SUPublicEDKey":** the `SPARKLE_PRIVATE_ED_KEY` secret and the `MC_SPARKLE_PUBLIC_KEY` variable are not a pair. Fix them before releasing: installed apps would refuse this update.
- **"is not on main":** tag a commit that is on `main`.
- **Sparkle private key lost or leaked:** follow Sparkle's key rotation guidance (<https://sparkle-project.org/documentation/>). Rotating needs one release that installed apps still trust and that carries the new public key. If the key leaked, the Developer ID signature still stops a forged update, so revoke nothing in a hurry. Do rotate it promptly.
- **Developer ID certificate leaked:** revoke it at developer.apple.com, create a new one and replace the `MC_DEVELOPER_ID_P12_*` and `MC_SIGN_IDENTITY` secrets.
