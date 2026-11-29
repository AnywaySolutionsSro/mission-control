# Updates

The app updates itself with Sparkle 2. This page covers what the app does at run time. How a release is built, signed and published is in [docs/RELEASING.md](../RELEASING.md).

Code: `Sources/MCUpdate/`. Sparkle is pinned to 2.10.1 in `Package.swift`.

## Parts

| Type | File | Role |
|---|---|---|
| `Updater` | `Updater.swift` | The protocol the UI talks to |
| `SparkleUpdater` | `SparkleUpdater.swift` | Sparkle's `SPUUpdater` with its standard UI |
| `UpdateConfiguration` | `UpdateConfiguration.swift` | The policy, checked against `Info.plist` |
| `UpdateNotice` | `UpdateNotice.swift` | The pending-decisions line for the update prompt |

`SparkleUpdater` uses `SPUUpdater` directly instead of `SPUStandardUpdaterController`. Its `start()` throws instead of showing the user an alert.

## The policy check

Sparkle is started only when the app's `Info.plist` passes `UpdateConfiguration.validate`. A development build, or a weakened build, never updates. The reason is logged.

| Key | Required |
|---|---|
| `SUPublicEDKey` | Present, not the placeholder `__SPARKLE_PUBLIC_ED_KEY__`, and a 32-byte EdDSA key in base64 |
| `SUFeedURL` | HTTPS, and exactly `UpdateConfiguration.feedURL` |
| `SUEnableAutomaticChecks` | `true` |
| `SUAutomaticallyUpdate` | `false` |
| `SUAllowsAutomaticUpdates` | `false` |
| `SUVerifyUpdateBeforeExtraction` | `true` |
| `SURequireSignedFeed` | `true` |
| `SUScheduledCheckInterval` | 86 400 (one day) |
| `SUPublicDSAKey`, `SUPublicDSAKeyFile`, `SUEnableJavaScript` | Absent |

`UpdateConfigurationError` names what failed. `Tests/MCUpdateTests/InfoPlistTests.swift` checks the shipped `Resources/Info.plist` against the policy.

What the settings mean together:

- Sparkle refuses an update whose archive is not EdDSA-signed by `SUPublicEDKey`.
- Sparkle refuses an unsigned appcast.
- Nothing is ever installed without asking.

`scripts/build-app.sh` replaces the placeholder with `MC_SPARKLE_PUBLIC_KEY`. A build without it has no key and leaves updates off.

## The feed is pinned

`SparkleDelegate` always returns `UpdateConfiguration.feedURL` as the feed. Neither a `-SUFeedURL` launch argument nor a `defaults write` can point the updater elsewhere. A feed URL left in user defaults by an old API is dropped at start.

## Checks

- Sparkle checks once a day.
- **Octopod → Check for Updates…** checks at once.
- `UpdateCheckGate` may refuse a check before anything is fetched. The app's gate, `AllowUpdateChecks`, allows every check. Tests refuse all.

## Updating a host with pending decisions

Installing an update restarts the app. On a Mac that runs the host, sessions keep running in tmux, and pending decisions are in the store.

- `UpdateNotice.pendingDecisions` writes the line added to the update prompt, for example "2 decisions are pending — they will survive the restart."
- With decisions pending, the restart always waits for the user. `RestartAlerts` shows an alert with two buttons: one installs and restarts now, the other leaves the update to be installed when the app quits.

What happens to sessions and decisions across the restart is in [resilience.md](resilience.md).

## Updating the agents

Updating the `claude` and `codex` CLIs is a separate feature. See [agents-and-lifecycle.md](agents-and-lifecycle.md#updating-an-agent).
