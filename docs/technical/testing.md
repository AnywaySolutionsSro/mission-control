# Testing

The gate is `scripts/check.sh`. It must pass, with nothing missed by coverage, before a change is merged. The working agreement is in [CLAUDE.md](../../CLAUDE.md).

## The gate: scripts/check.sh

`scripts/check.sh` runs four steps and stops at the first failure.

1. `swift build`.
2. `scripts/coverage.sh`: the whole test suite with coverage.
3. `python3 -I scripts/fake-agent.py --self-test`: the fake agent replays every `.agentscript` fixture against itself, plus each way a process ends.
4. A grep over `Sources/` that fails on `print(`, `debugPrint(`, `dump(`, `NSLog(` or the word `TODO`.

It prints `check: OK` at the end.

The script also sets `SNAPSHOT_ARTIFACTS` to a fresh temporary folder when it is not set. A failed snapshot's actual image goes there. Each run gets its own folder, so runs in parallel worktrees never overwrite each other's images.

## Coverage: scripts/coverage.sh

The script runs `swift test --enable-code-coverage --parallel` and reads the `llvm-cov` report.

**The rule is zero missed, not 100%.** Every missed count in the `TOTAL` row must be exactly 0: regions, functions, lines and branches. A percentage is rounded to two decimals, so one missed region in about 20 000 still reads "100.00%".

Other checks:

- The `TOTAL` row must have 13 columns.
- At least one region must be measured. A run where every file was ignored does not pass.

### What is excluded

`IGNORE_REGEX` excludes three things from the gate:

- build products (`/.build/`);
- tests (`/Tests/`);
- the `@main` wiring file, `Sources/Octopod/OctopodApp.swift`.

Everything else in `Sources/` is measured. That is why each executable's logic lives in a library target.

### Atomic counters

Swift Testing runs tests concurrently inside one process. By default the profile counters are bumped without synchronisation, so racing increments are lost, and a covered region can read 0 at random. The script passes `-instrprof-atomic-counter-update-all`, which makes the counts exact.

That flag is not part of SwiftPM's build signature. A build made without it would be reused silently. So coverage builds go to their own scratch path, `.build/coverage`. A stamp file records the exact flags and the compiler version. When either changes, the scratch path is wiped.

## Test targets

All tests use Swift Testing (`import Testing`). There is one test target per library target.

| Target | Covers |
|---|---|
| `MCProtocolTests` | Message coding, the line codec, sanitisers, presence statements |
| `MCSocketTests` | The Unix socket server and client |
| `MCCoreTests` | The rules engine: `RuleEngineTests.swift`, `EvasionTests.swift`, `ShellSplitterTests.swift`, `ReadScopeTests.swift`, `ArtifactScopeTests.swift`, `SensitiveNamesTests.swift` |
| `MCHostTests` | The engine, store, migrations, tmux control, parsers, git, review, supervisor, artifacts, attachments, ports, health, housekeeping, phone approvals, resilience |
| `MCHookKitTests` | `HookRunner`, the Codex hook path |
| `MCClientTests` | `HostConnection`, ssh command lines, heartbeat, reconnect triggers, the offline cache, forwards, downloads, uploads |
| `MCAccessTests` | The app key, `authorized_keys` lines, the presence key |
| `MCRelayKitTests` | `mc-relay`'s classification, bridge and forward |
| `MCUpdateTests` | `UpdateConfiguration`, `SparkleUpdater` |
| `MCUITests` | Models, the app shell, settings, and view snapshots |

## Safety rules for tests

These come from the working agreement and hold for every test:

- Tests never touch real user data.
- Tests never read or write `~/.claude` or `~/.codex`.
- Tests never touch the tmux server `-L mission-control`.
- Nothing ever modifies the user's global agent configs.

The code makes this possible through seams. Every outside effect is a protocol or a closure with a real default and a test replacement.

| Seam | Real | In tests |
|---|---|---|
| `ProcessRunning` (`Sources/MCHost/Process/ProcessRunning.swift`) | `SystemProcessRunner` | Scripted runners, see below |
| `ByteChannel` (`Sources/MCClient/ByteChannel.swift`) | `SSHChannel`, `LocalSocketChannel` | `FakeChannel`, `ScriptedChannel` |
| `ProcessLauncher`, `ForwardLaunching` | Foundation `Process` | Recording launchers |
| `HTTPPosting`, `NtfyStreaming`, `HTTPExchanging` | `URLSession` | `PostRecorder`, scripted streams |
| `APIKeyProvider`, `APIKeyStoring`, `KeychainBackend` | The Keychain | `NoAPIKey`, in-memory stores |
| `PhoneSecretStoring`, `KeychainAPI` | The Keychain | In-memory stores |
| `PresenceKeyMaterial`, `PresenceSigning` | The Secure Enclave | A software P-256 key, `FakePresenceSigner` |
| `PowerAssertions` | IOKit | `RecordingAssertions` |
| `UserNotificationCentering` | `UNUserNotificationCenter` | `FakeNotificationCenter` |
| `DeviceAuthenticating`, `LocalAuthContext` | `LAContext` | `FakeAuthContext` |
| `Updater`, `UpdateCheckGate`, `RestartPromptMaking` | Sparkle, `NSAlert` | `FakeUpdater`, `RecordingGate`, `FakePrompts` |
| `clock` closures | `Date()` | `TestDate`, `TestClock` |
| `home`, `HostPaths(root:)` | The user's folders | Temporary directories |

`HostRuntime`'s default `keys` is `NoAPIKey`. Only the app's own host is given the Keychain.

## The fake runners

Most host tests drive the engine without a real tmux, git or agent. The process runner is replaced.

| Fake | File | What it does |
|---|---|---|
| `ScriptedRunner` | `Tests/MCHostTests/Support/EngineHarness.swift` | Answers tmux calls from a closure and records every call and its stdin, without the leading `-L <server>` |
| `FakeTmux` | `Tests/MCHostTests/Support/LifecycleHarness.swift` | A tmux whose answers can change during a test: a pane screen per session, the live sessions, the pane-dead flag |
| `CLIRunner` | `Tests/MCHostTests/Support/LifecycleHarness.swift` | Answers agent CLI calls by their full command line. An unknown command line exits 127 |
| `GateRunner`, `ActionRunner` | `Tests/MCHostTests/Support/LifecycleHarness.swift` | A runner that waits until opened; a runner that runs an action on every call |
| `FakeProcessRunner` | `Tests/MCHostTests/TmuxControllerTests.swift` | Records what `TmuxController` runs |
| `RecordingTmuxRunner` | `Tests/MCUITests/HostRuntimeTests.swift` | The same for `HostRuntime` |
| `FakeRunner` | `Tests/MCAccessTests/Support.swift` | `ssh-keygen` and `ssh-keyscan` |

Harnesses build a whole engine around them:

- `EngineHarness.swift` also has `PostRecorder` (ntfy posts), `TestDate` (a settable clock), `StreamRecorder` (collects a subscription's events) and `eventually` (polls a condition for about 5 s).
- `LifecycleHarness` builds an engine with the agent lifecycle wired to fakes, a temporary home with a `codex` executable, and one scanned project, `demo`.
- `GitRepo.swift` and `GitFixture.swift` make real, throwaway git repositories in temporary directories. Git tests run the real `git` against them.

### Fixtures

`Tests/MCHostTests/Fixtures/` holds recorded files: Claude transcripts (`claude-transcript-*.jsonl`), Codex rollouts (`codex-rollout-*.jsonl`) and `ps` and `lsof` output for the port scanner. They are read from disk by path (`#filePath`), not bundled. `Package.swift` excludes the folder from the target.

`Fixtures/agentscript/` holds `.agentscript` replays of the `claude` and `codex` protocols for the structured drivers. Their format and redaction rule are in that folder's `README.md`. `ScriptedTransport` replays them in-process, `ScriptedRuntime` builds an `AgentRuntime` from them, and `HomeGuard` fails any scripted spawn that reaches the real `~/.claude`, `~/.codex` or app data (see [session-engine-structured.md](session-engine-structured.md#scripted-agents)). `python3 -I scripts/fake-agent.py` replays the same files as an executable.

### The client's fakes

`Tests/MCClientTests/Support/`:

- `FakeChannel`: an in-memory `ByteChannel`. The test plays the host.
- `ChannelScript`: hands out scripted channels or failures in order.
- `SleepRecorder`: records requested delays and returns at once.
- `TestSocketServer`: a real Unix socket server in a temporary directory.

## Snapshot tests

`MCUITests` renders views and compares them with stored images, using swift-snapshot-testing.

- `Tests/MCUITests/SnapshotSupport.swift` holds the helpers. Each view is rendered offscreen in dark and light appearance, with SwiftUI, AppKit and Core Animation animations off.
- Reference images are in `Tests/MCUITests/__Snapshots__/<suite>/`. `Package.swift` excludes the folder from the target.
- Suites are marked `@Suite(.snapshots(record: .missing))`. A missing reference is recorded. An existing one is compared.
- Some suites are `.serialized`.
- A failed comparison writes the actual image to `$SNAPSHOT_ARTIFACTS`.

Text and blur rasterise differently between macOS releases and between machines. So references are compared only on the macOS version they were recorded on (`SnapshotPolicy`).

- `Tests/MCUITests/__Snapshots__/RECORDED_ON` holds that version as "major.minor".
- Elsewhere, for example on the CI runner, every view is still rendered, so it cannot crash and stays measured by coverage. It is not compared.
- With `MC_SNAPSHOT_OUT` set, the renders are written there. CI uploads them as the `snapshots` artifact, so a reviewer can look at them.
- `MC_SNAPSHOT_RENDER_ONLY=1` forces render-only mode locally.

To change a view on purpose, delete its reference images, run the tests to record new ones, and review the images in the diff.

`Tests/MCUITests/Fixtures.swift` and the other `*Fixtures.swift` files build the models the views render.

## End to end: scripts/e2e.sh

`scripts/e2e.sh` tests the built bundle. It needs `build/Octopod.app`, tmux, jq, nc and python3.

- It starts the headless host: the app's executable with `--host-only`, `MC_HOST_ROOT` set to a temporary root and `MC_TMUX_SERVER` set to a private tmux server. `LaunchOptions` accepts those two variables only with `--host-only`.
- A fake `claude` asks permission through the real `mc-hook`.
- The script drives the control socket with `nc -U` and JSON lines.

Cases:

- the installed `mc-relay` bridges the control socket and refuses a shell command;
- a user allow;
- a rule auto-allow, where no decision is shown;
- a user deny with a message;
- `mc-relay`'s forward mode: a session's throwaway HTTP server is reachable through it, and a listener outside every session and a privileged port are not.

`MC_E2E_REAL=1` adds one run of the real `claude`: a harmless `git push --dry-run` in a scratch repository with no remote. The script asserts that a pending decision appears, and denies it.

The script never touches the host's real folder or the user's own tmux servers. It only probes the app's own tmux server read-only.

`scripts/build-app.sh` also runs a launch check on the bundle it built: the headless host must load and keep running, with a private temporary root and tmux server.

## What CI runs

| Workflow | When | What |
|---|---|---|
| `.github/workflows/ci.yml` | Every pull request, and every push except to `main` | `lint`: shellcheck, `scripts/release-selftest.sh`, actionlint. `build-and-test`: `swift build`, `swift test --parallel`, without coverage |
| `.github/workflows/merge-gate.yml` | A pull request with the `merge-gate` label, and each push while it is labelled | `scripts/check.sh`, `scripts/build-app.sh`, `scripts/e2e.sh` |

The `merge-gate` job always runs and fails unless the full `gate` job ran and passed. A skipped job would count as passing for a required check.

See [build-and-release.md](build-and-release.md) for the release workflows.

## Running tests locally

```sh
swift test --parallel                          # fast, no coverage
swift test --filter MCCoreTests                # one target
scripts/coverage.sh                            # the coverage gate
scripts/check.sh                               # the whole gate
scripts/build-app.sh && scripts/e2e.sh         # bundle and end to end
```
