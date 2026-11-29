# Targets and modules

`Package.swift` declares one package, `Octopod`, for macOS 26, in Swift 6 language mode. It has ten library targets, three executables and ten test targets.

## Dependency graph

An arrow means "depends on".

```
Octopod (app) ──► MCUI ──► MCClient ──► MCSocket ──► MCProtocol
     │             │  ├──► MCHost ───► MCCore ─────► MCProtocol
     │             │  │        └─────► MCSocket
     │             │  ├──► MCAccess ─► MCHost, MCProtocol
     │             │  ├──► MCUpdate ─► Sparkle
     │             │  └──► SwiftTerm
     └──► MCHost

mc-hook  ──► MCHookKit  ──► MCSocket, MCProtocol
mc-relay ──► MCRelayKit ──► MCProtocol
octopod-agentd ──► MCHost
```

Rules the graph keeps:

- `MCProtocol` depends on nothing in the package.
- `MCCore` has no knowledge of sockets, processes or the UI.
- `MCClient` does not depend on `MCHost`. The laptop's link code never links the host.
- `MCRelayKit` depends only on `MCProtocol`. The forced command stays small.
- `MCUpdate` depends only on Sparkle.

## External packages

All three are pinned to an exact version.

| Package | Version | Used by |
|---|---|---|
| SwiftTerm | 1.99.4 | `MCUI`, for the live terminal pane |
| Sparkle | 2.10.1 | `MCUpdate` |
| swift-snapshot-testing | 1.19.7 | `MCUITests` only |

## Library targets

### MCProtocol

`Sources/MCProtocol/`. The wire protocol and the types both sides share. No dependencies.

| Types | File |
|---|---|
| `ClientMessage`, `ServerMessage`, `HostEvent`, `HookEnvelope`, `HookReply`, `HookKind`, `ProtocolVersion` | `Messages.swift` |
| `LineCodec`, `LineCodecError` | `LineCodec.swift` |
| `HostFeature`, `LineCodec.decodeKnown` | `HostFeature.swift` |
| `SessionInfo`, `SessionStatus`, `AgentKind`, `PermissionMode`, `DecisionRecord`, `DecidedBy`, `Verdict`, `ProjectInfo`, `ConnectionState` | `Models.swift` |
| `PresenceProof`, `PresenceStatement`, `PresenceKeyText` | `Presence.swift` |
| `ClientDevice`, `HostAddress` | `ClientDevice.swift`, `HostAddress.swift` |
| `TimelineItem`, `ToolCall`, `PlanStep` | `Timeline.swift` |
| `QuestionPrompt`, `QuestionAnswer`, `QuestionLimits` | `Questions.swift`, `Questions+Parse.swift` |
| `GitInfo`, `GitTarget`, `GitAction`, `SessionIsolation`, `GitHubURL` | `Git.swift` |
| `ReviewBase`, `ChangeList`, `FileDiff`, `FileChunk`, `ReviewLimits` | `Review.swift` |
| `ArtifactInfo`, `ArtifactKind`, `ArtifactLimits`, `PreparedDownload` | `Artifacts.swift` |
| `AttachmentLimits`, `AttachmentStored`, `AttachmentPrompt` | `Attachments.swift` |
| `SessionPort`, `ListenAddress`, `SignInLink` | `Ports.swift`, `SignIn.swift` |
| `StudioHealth`, `SessionLoad`, `CodexLimits`, `SubscriptionUsage` | `Health.swift`, `SubscriptionUsage.swift` |
| `HousekeepingReport`, `HousekeepingItem`, `HousekeepingResult` | `Housekeeping.swift` |
| `SupervisorIdea`, `ThreadMessage`, `ThreadAction`, `SupervisorBudget`, `SupervisorContext`, `StartOrigin` | `Supervisor.swift`, `SupervisorContext.swift`, `ProposalStarts.swift` |
| `SessionBrief`, `DelegationWorkflow`, `ManualStatus`, `DerivedStatus`, `MemoryKind`, `MemoryScope`, `BrainChoice`, `SupervisorProposal`, `BoardLimits` | `SupervisorAssistant.swift` |
| `Goal`, `GoalStep`, `GoalWithSteps`, `PlanDraft`, `DraftStep` | `SupervisorBoard.swift` |
| `SupervisorGrant`, `GrantDraft` | `SupervisorGrants.swift` |
| `AgentStatus`, `ConversationSummary`, `SessionLifecycleState` | `Lifecycle.swift` |
| `AttentionKind`, `AttentionCoalescer` | `Attention.swift` |
| `ProjectSource`, `ProjectSourceStatus`, `ProjectLogo` | `ProjectSources.swift`, `ProjectLogos.swift` |
| `TextSanitizer`, `ScalarFilter`, `EscapeSequence`, `ShellQuote`, `SessionTitle`, `MentionedPaths`, `JSONValue` | Files of the same names |
| `HookFields`, `LifecycleReport`, `StatusReport` | `HookFields.swift`, `HookReports.swift` |

See [wire-protocol.md](wire-protocol.md).

### MCSocket

`Sources/MCSocket/`. Unix domain sockets with JSON-lines framing. Depends on `MCProtocol`.

- `UnixSocketServer` (`UnixSocketServer.swift`): binds a socket with mode 0600 in a 0700 directory, accepts only peers with this user's uid, and caps the number of connections (64 by default).
- `UnixSocketClient`, `LineConnection` (`UnixSocketClient.swift`): connect, read and write lines. `LineConnection.peerExecutable` names the process on the other end.
- `PeerCredentials`, `ProcessIdentity` (`PeerCredentials.swift`): `getpeereid`, `LOCAL_PEERPID`, `proc_pidpath`.
- `SocketError`.

### MCCore

`Sources/MCCore/`. The deterministic rules. Depends on `MCProtocol`.

- `RuleEngine`, `RuleOutcome` (`RuleEngine.swift`).
- `Policy`, `CommandPattern`, `ArgumentRule`, `ClosedArguments` (`Policy.swift`).
- `ShellSplitter` (`ShellSplitter.swift`), `CommandNormalizer` (`CommandRules.swift`).
- `ReadScope` (`ReadScope.swift`, `ReadScope+Review.swift`), `ArtifactScope` (`ArtifactScope.swift`), `SensitiveNames` (`SensitiveNames.swift`).

See [rules-and-decisions.md](rules-and-decisions.md).

### MCHost

`Sources/MCHost/`. The host. Depends on `MCProtocol`, `MCSocket`, `MCCore`.

| Folder | Main types |
|---|---|
| `Engine/` | `HostEngine`, `ControlServer`, `HookIntake`, `ClientOutbox`, `DecisionWaiters`, `HostPaths`, `HostConfig`, `HostLock`, `PresenceGate`, `RelayPeerCheck`, `NewDeviceLimiter`, `Headline`, `HealthWatch`, `DataFolderMigration` |
| `Store/` | `Store`, `SQLiteDatabase`, `Migrations` |
| `Sessions/` | `TmuxController`, `TmuxLockdown`, `KeystrokeQueue`, `DialogWatcher`, `DialogTable`, `ClaudeCommand`, `CodexCommand`, `WorkerSettings`, `ProjectScanner`, `ProjectSourceGuard`, `SessionNaming` |
| `Timeline/` | `TimelineService`, `TranscriptTailer`, `TimelineStore`, `BackgroundTaskWatch`, `ClaudeTranscriptPath`, `CodexRolloutPath` |
| `Agents/` | `TimelineParser`, `ClaudeTranscriptParser`, `CodexRolloutParser` and their helpers |
| `Lifecycle/` | `AgentLifecycle`, `AgentInventory`, `ModelCatalog`, `LaunchFlags`, `LoginCoordinator`, `ConversationIndex` |
| `Resilience/` | `RunMarker`, `LaunchRecord`, `ResumeCommand`, `KeepAwake`, `RelaunchAgent`, `ReadinessProbe`, `ResilienceConfig` |
| `Git/` | `GitService`, `GitRunner`, `HardenedGit`, `GitCommands`, `GitHardening`, `GitConfirmations`, `WorktreeRegistry` |
| `Review/` | `ChangeReview`, `GitChangeParser`, `ReviewFileReader`, `ReviewStartStore` |
| `Supervisor/` | `SupervisorService`, `SupervisorAgent`, `AnthropicClient`, `SupervisorStore`, `BudgetPolicy`, `SupervisorTools`, `KeychainAPIKeyStore` |
| `Artifacts/` | `ArtifactService`, `ArtifactLister`, `ArtifactPacker`, `ArtifactRoots` |
| `Attachments/` | `AttachmentService`, `AttachmentImage`, `AttachmentFiles` |
| `Ports/` | `PortWatcher`, `PortScanner`, `ListenerParser`, `ProcessTree` |
| `Health/` | `HealthMonitor`, `HealthSampler`, `HealthParsers`, `CodexLimitsReader` |
| `Housekeeping/` | `LeftoverScanner`, `CleanupClass`, `HousekeepingSchedule`, `LeftoverCleaner`, `SafeRemover`, `HiddenChangeScan`, `HousekeepingWire`, `CleanupLog`, `OwnedCaches`, `LoadProbe`, `DiskScope` |
| `Notify/` | `NtfyNotifier`, `NtfyConfig`, `NtfySubscriber`, `PhoneApprovals`, `PhoneTokenSigner`, `PhoneScope`, `KeychainSecretStore` |
| `Attention/` | `AttentionPush`, `PushGate` |
| `Logos/` | `LogoFinder`, `LogoRasterizer`, `ProjectLogoStore` |
| `Logging/` | `RotatingLogFile`, `LogRedaction` |
| `Process/` | `ProcessRunning`, `SystemProcessRunner`, `BlockingReads`, `PathGuard`, `LoginShellPath`, `SessionPath` |

See [host-engine.md](host-engine.md) for the engine's extensions.

### MCHookKit

`Sources/MCHookKit/`. The logic of `mc-hook`. Depends on `MCProtocol`, `MCSocket`.

- `HookRunner` (`HookRunner.swift`): validates a hook's input, relays it, turns the reply into output.
- `CodexHookRunner`, `CodexHookPayload`: the same for Codex hooks.
- `HookTransport`, `UnixSocketHookTransport` (`HookTransport.swift`).
- `HookOutput` (`HookOutput.swift`), `StatusLine` (`StatusLine.swift`).

This target belongs to the tmux session engine. See [session-engine-tmux.md](session-engine-tmux.md).

### MCClient

`Sources/MCClient/`. The client's link to a host, without any UI. Depends on `MCProtocol`, `MCSocket`.

| Area | Main types |
|---|---|
| Link | `HostConnection`, `ByteChannel`, `LocalSocketChannel`, `SSHChannel`, `SSHCommand`, `SSHIdentity`, `Backoff`, `LineBuffer` |
| `Network/` | `Heartbeat`, `ReconnectTriggers`, `SSHOptions`, `SSHMaster`, `SSHControlDirectory` |
| `Offline/` | `OfflineCache`, `OfflineCacheStore`, `CachedState`, `TimelineRecorder` |
| `Artifacts/` | `ArtifactDownloader`, `DittoExtractor` |
| `Attachments/` | `AttachmentUploader` |
| `Ports/` | `AutoPortForwarder`, `PortForwarder`, `RelayPortForwarder`, `PortForwardCommand`, `LoopbackListener`, `OrphanedForwards` |

### MCAccess

`Sources/MCAccess/`. The app's own restricted SSH key. Depends on `MCProtocol`, `MCHost`.

- `AppKeyStore`, `AppKeyPaths` (`AppKeyStore.swift`): the laptop's Ed25519 key.
- `HostKeyPinner` (`HostKeyPinner.swift`): the pinned host key.
- `AuthorizedKeyLine`, `ForwardingAccess` (`AuthorizedKeyLine.swift`), `AuthorizedKeysInstaller` (`AuthorizedKeysInstaller.swift`): the Studio's `authorized_keys` line.
- `PresenceKeyStore` (`PresenceKeyStore.swift`): the Secure Enclave approval key.
- `SSHPublicKey` (`SSHPublicKey.swift`), `SecureFiles` (`SecureFiles.swift`).

### MCRelayKit

`Sources/MCRelayKit/`. The logic of `mc-relay`. Depends on `MCProtocol`.

- `Relay` (`Relay.swift`): the entry point, `Relay.run`.
- `RelayConfig`, `RelayRequest` (`RelayRequest.swift`).
- `RelayBridge` (`RelayBridge.swift`), `RelayForward` (`RelayForward.swift`).

See [architecture.md](architecture.md#mc-relay).

### MCUpdate

`Sources/MCUpdate/`. Updates through Sparkle. Depends on Sparkle.

- `Updater` (`Updater.swift`): the protocol the UI talks to.
- `SparkleUpdater` (`SparkleUpdater.swift`), `UpdateConfiguration` (`UpdateConfiguration.swift`), `UpdateNotice` (`UpdateNotice.swift`).

See [updates.md](updates.md).

### MCUI

`Sources/MCUI/`. The SwiftUI app without its `@main`. Depends on `MCProtocol`, `MCClient`, `MCHost`, `MCUpdate`, `MCAccess`, SwiftTerm.

| Folder | Content |
|---|---|
| `App/` | `AppShell`, `AppCoordinator`, `HostRuntime`, `HeadlessHost`, `LaunchOptions`, `RoleStore`, `AppLock`, `AccessSetup`, `NotificationRouter`, `StudioResilience`, `HostSettings`, `AppPreferences`, `OfflineCacheKeeper`, `PresenceSigner`, `AppLog` |
| `Model/` | `AppModel` and its extensions, `TimelineStore`, `AttentionQueue`, `DashboardModel`, `ReviewModel`, `GitPanelModel`, `ProjectPageStore`, `SupervisorPanelStore`, `AgentStore`, `OfflineQueue`, `KeyMap`, the Markdown renderer, `Feel/` (`FeelBudget`, `FeelSignpost`) |
| `Views/` | The window: sidebar, inbox, session view, composer, review, Git panel, artifacts, ports, dashboard, project page, supervisor panel, settings, `TerminalPane` |
| `Theme/` | `Palette`, `Typography`, `Metrics`, `Motion`, `Layers`, `BrandMark` (and its menu bar template image) |

`MCUI` holds `HostRuntime`, so the host runs inside the app's process. See [architecture.md](architecture.md).

## Executables

| Product | Target | Source | Depends on |
|---|---|---|---|
| `Octopod` | `Octopod` | `Sources/Octopod/OctopodApp.swift` | `MCUI`, `MCHost` |
| `mc-hook` | `mc-hook` | `Sources/mc-hook/main.swift` | `MCHookKit` |
| `mc-relay` | `mc-relay` | `Sources/mc-relay/main.swift` | `MCRelayKit` |
| `octopod-agentd` | `octopod-agentd` | `Sources/octopod-agentd/main.swift` | `MCHost` |

Each `main` is wiring only. The logic lives in a library target so it can be tested.

- `OctopodApp.swift` moves the renamed data folder, tries the headless host, then starts the SwiftUI app. It is excluded from the coverage gate, and so is `octopod-agentd/main.swift`.
- `mc-hook/main.swift` calls `HookRunner.runCommand` and exits with its code.
- `mc-relay/main.swift` ignores `SIGPIPE` and calls `Relay.run`.
- `octopod-agentd/main.swift` ignores `SIGPIPE` and calls `BrokerMain.run` (`Sources/MCHost/Broker/BrokerMain.swift`). See [session-broker.md](session-broker.md#the-broker-process-octopod-agentd).

## Test targets

One per library target: `MCProtocolTests`, `MCSocketTests`, `MCCoreTests`, `MCHostTests`, `MCHookKitTests`, `MCClientTests`, `MCAccessTests`, `MCRelayKitTests`, `MCUpdateTests`, `MCUITests`.

- `MCHostTests` excludes `Fixtures/`. Fixtures are read from disk by path.
- `MCUITests` excludes `__Snapshots__/` and depends on swift-snapshot-testing.

See [testing.md](testing.md).

## Resources

`Resources/` is not a SwiftPM resource folder. `scripts/build-app.sh` copies it into the bundle.

- `Info.plist`: the bundle's metadata and the Sparkle settings.
- `Octopod.entitlements`: empty. No App Sandbox and no hardened-runtime exceptions.
- `AppIcon.icns`, `AppIcon-Dev.icns`.
