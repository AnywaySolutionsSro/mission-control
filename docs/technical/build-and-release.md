# Build, dev install and release

Octopod is a SwiftPM package. The app bundle is assembled by shell scripts in `scripts/`, not by an Xcode project.

**Releasing is documented in [docs/RELEASING.md](../RELEASING.md).** That document covers the workflows, the one-time setup, signing, notarisation, the Sparkle keys, cutting a release and recovery. This page does not repeat it. It covers the build, the local scripts, and a map of the release pieces.

## Requirements

- macOS 26 on Apple silicon.
- Xcode 27 (Swift 6.2 or newer, the macOS 26 SDK). `Package.swift` declares `swift-tools-version: 6.2`.
- For `scripts/e2e.sh`: tmux, jq, nc, git, curl and python3.

## Plain SwiftPM

```sh
swift build                 # debug build of every target
swift build -c release      # what the app bundle uses
swift test --parallel       # the tests, without coverage
swift run Octopod           # run from the build directory
```

`HostRuntime.helperFolder` names the executable's own directory as the place of the helpers, `mc-relay` and `octopod-agentd`. That is `Contents/MacOS` in a bundle and the build products directory under `swift run`.

A build without a Sparkle public key leaves updates off and logs why. See [updates.md](updates.md).

## Scripts

| Script | Purpose |
|---|---|
| `scripts/check.sh` | The merge gate: build, coverage, and the debug-output grep. See [testing.md](testing.md) |
| `scripts/coverage.sh` | The test suite with coverage; fails unless nothing is missed |
| `scripts/build-app.sh` | Builds `build/Octopod.app` |
| `scripts/dev.sh` | The fast local loop: build without the gate and relaunch |
| `scripts/install.sh` | Builds with the gate and installs, on this Mac or on another over ssh |
| `scripts/e2e.sh` | End-to-end test of the built bundle, with fake agents. See [testing.md](testing.md#end-to-end-scriptse2esh) |
| `scripts/live-smoke.sh` | One real Claude and one real Codex turn, by hand with `OCTOPOD_LIVE=1` only. See [testing.md](testing.md#live-smoke-test-scriptslive-smokesh) |
| `scripts/supervisor-goldens.sh` | The Supervisor's live golden tasks: manual, opt-in (`OCTOPOD_LIVE=1`), spends API money, never in the gate. See [testing.md](testing.md#supervisor-goldens-scriptssupervisor-goldenssh) |
| `scripts/sign-app.sh` | Re-signs a built bundle with a Developer ID |
| `scripts/release.sh` | Version logic, notarisation, packaging, the appcast, publishing |
| `scripts/release-selftest.sh` | Self-test of `release.sh` |
| `scripts/make-icon.swift` | Renders `Resources/AppIcon.icns` and `Resources/AppIcon-Dev.icns` from the SVG sources in `docs/design/app-icon/` |

Each script's header comment is its reference. The summaries below state what the scripts do today.

### scripts/build-app.sh

Builds `build/Octopod.app` from the SwiftPM release products.

1. Runs `scripts/check.sh` first. A failure stops the build.
2. `swift build -c release`, and checks that the three products `Octopod`, `mc-relay` and `octopod-agentd` exist.
3. Lints `Resources/Info.plist` and `Resources/Octopod.entitlements`.
4. Assembles the bundle in a private staging directory, then swaps it into place. A failed build never leaves a half-made bundle.
5. Writes the version into `Info.plist`.
6. Copies the icon.
7. Embeds `Sparkle.framework` in `Contents/Frameworks` and adds the rpath, so the app finds Sparkle only in its own bundle.
8. Signs every embedded piece inside-out with one identity. `mc-relay` and `octopod-agentd` get no entitlements. `scripts/sign-app.sh` signs every helper it finds in `Contents/MacOS`, so it needs no list.
9. Verifies the signature (`codesign --verify --strict --deep`).
10. Runs a launch check: the headless host must load and keep running, with a private temporary root and tmux server. Its `PATH` is `/usr/bin:/bin:/usr/sbin:/sbin`, and its config names a `claudePath` and a `codexPath` that do not exist, so no agent is found or asked anything (`AgentInventory.locate` probes only a configured agent). It also gets a temporary home (`HOME` and `CFFIXED_USER_HOME`, which Foundation's `NSHomeDirectory` honours), so it never reads or writes the real one; `MC_INITIATIVE=off`, so the supervisor's checks never run; and `BROWSER`, `GH_BROWSER`, `GIT_EDITOR`, `EDITOR`, `VISUAL` and `PAGER` set to `/usr/bin/true`, so nothing it starts can open a window. `CLAUDE_CONFIG_DIR`, `CODEX_HOME`, `ZDOTDIR` and `XDG_CONFIG_HOME` are unset. The temporary folder and the private tmux server (`mc-build-<pid>`) are removed on every exit path.

Environment:

| Variable | Meaning |
|---|---|
| `MC_SIGN_IDENTITY` | The codesign identity. `-` (the default) signs ad hoc. Any other value is a release build: hardened runtime, a secure timestamp, and `MC_SPARKLE_PUBLIC_KEY` becomes mandatory |
| `MC_SPARKLE_PUBLIC_KEY` | The base64 EdDSA public key updates must be signed with. It replaces `__SPARKLE_PUBLIC_ED_KEY__` in `Info.plist` |
| `MC_VERSION` | `CFBundleShortVersionString`, `MAJOR.MINOR.PATCH` with two-digit `MINOR` and `PATCH`. Default `0.00.00` |
| `MC_BUILD` | `CFBundleVersion`, `MAJOR*10000 + MINOR*100 + PATCH`. Default `0` |
| `MC_DEV` | `1` marks a development build: named "Octopod Dev", with the DEV-ribboned icon. Ad hoc only |
| `MC_SKIP_CHECK` | `1` skips the gate, for local ad hoc iteration only. A signed release build refuses it |

### scripts/dev.sh

The fast local loop. It builds the app ad hoc **without** the test gate, quits the running Octopod and starts the new build from `build/`.

```sh
scripts/dev.sh            # build and relaunch
scripts/dev.sh --no-run   # build only
```

- Sessions keep running across the relaunch. They live in tmux, not in the app.
- The dev build is named "Octopod Dev" (`MC_DEV=1`). It shares the released app's bundle identifier, data and settings.
- It has no Sparkle key, so it never updates itself.
- It is for iterating only. Before a pull request, `scripts/check.sh` must pass.

### scripts/install.sh

Builds the app with the full gate and installs it.

```sh
scripts/install.sh --local             # this Mac: /Applications, or ~/Applications
scripts/install.sh --to <laptop-host>  # another Mac over ssh: ~/Applications there
```

Both flags may be given together. The host is checked the way `HostAddress` checks it. A copy from before the rename, with the same bundle identifier, is replaced.

### scripts/sign-app.sh

Re-signs an already built, ad hoc bundle with a Developer ID, inside-out: Sparkle's XPC services, `Autoupdate` and `Updater.app`, each framework, the helper executables, the main executable, then the bundle. Hardened runtime and a secure timestamp throughout.

It is pure shell plus Apple tools. It never builds or runs project code. That is why the release workflow may run it next to the signing secrets.

### scripts/release.sh

Turns a signed bundle into a release. Its subcommands are `version`, `latest-tag`, `next-version`, `previous-tag`, `descends-from`, `pin-sparkle`, `package`, `verify`, `verify-appcast` and `publish`. [docs/RELEASING.md](../RELEASING.md) explains how and when they run.

`scripts/release-selftest.sh` tests its version logic, the appcast signature check and the publish gate against a fake `gh`. CI runs it in the `lint` job.

## The bundle

```
Octopod.app/Contents/
  Info.plist
  MacOS/Octopod          the app
  MacOS/mc-relay         the forced command for the app's SSH key
  MacOS/octopod-agentd   the per-session broker (see session-broker.md)
  Frameworks/Sparkle.framework
  Resources/AppIcon.icns
```

- The bundle identifier is `app.missioncontrol.MissionControl`. It was kept across the rename, so settings, Keychain items, notification permission and the login item carry over.
- `Resources/Octopod.entitlements` is empty. There is no App Sandbox, because the app runs the agents, tmux and ssh for the user. There are no hardened-runtime exceptions, and library validation stays on.
- At start the host copies `mc-relay` into `bin/` in its folder, and removes the hook relay copy an earlier build put there (the bundle no longer has a hook relay). See [resilience.md](resilience.md) and [session-engine-tmux.md](session-engine-tmux.md#what-the-old-engine-left-in-the-data-folder).

## Versions

A version is `MAJOR.MINOR.PATCH` with two-digit `MINOR` and `PATCH`, for example `1.02.00`. The tag is `v1.02.00`. The build number is `MAJOR*10000 + MINOR*100 + PATCH`.

A merge into `main` is tagged by the name of the merged branch (`.github/workflows/version-and-release.yml`, `scripts/release.sh next-version`):

| Branch | Bump |
|---|---|
| `features/*` | `MINOR + 1`, `PATCH = 00` |
| `hotfix/*`, `bug/*` | `PATCH + 1` |
| `major/*` | `MAJOR + 1`, `MINOR = PATCH = 00` |
| Anything else | No tag, no release |

The base is the highest existing release tag. With none, the first release is `v1.00.00`.

## CI workflows

| Workflow | Trigger | What it does |
|---|---|---|
| `.github/workflows/ci.yml` | Every pull request, and every push except to `main` | `lint` and `build-and-test` |
| `.github/workflows/merge-gate.yml` | A pull request labelled `merge-gate` | `scripts/check.sh`, `scripts/build-app.sh`, `scripts/e2e.sh` |
| `.github/workflows/version-and-release.yml` | A push to `main` | Tags the merge and dispatches the release |
| `.github/workflows/release.yml` | `workflow_dispatch` on `main`, with a tag | Jobs `resolve`, `build`, `sign`, `publish` |

Shared properties, stated in the workflow files:

- GitHub-hosted runners only. The macOS jobs use the `xcode-27` image through `.github/actions/xcode`.
- Third-party actions are pinned by commit SHA.
- `ci.yml` and `merge-gate.yml` run with a read-only token and no secrets, on `pull_request`, never `pull_request_target`.
- In `release.yml`, all project code runs in the `build` job, which has no secrets. The `sign` job has the secrets and runs no project code.
- `.github/CODEOWNERS` and `.github/actionlint.yaml` support review and linting.

The release's trust model, the `release` environment, the required repository settings and what to do when a key is lost are all in [docs/RELEASING.md](../RELEASING.md).

## Commits

Commits are `<type>: <description>`. They stay local. Nothing is pushed without the owner's go-ahead. See [CLAUDE.md](../../CLAUDE.md).
