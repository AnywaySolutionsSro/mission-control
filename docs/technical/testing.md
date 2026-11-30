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

`IGNORE_REGEX` excludes four things from the gate:

- build products (`/.build/`);
- tests (`/Tests/`);
- the `@main` wiring file, `Sources/Octopod/OctopodApp.swift`;
- the broker executable's `main`, `Sources/octopod-agentd/main.swift`: two statements that call `BrokerMain.run`, which is measured.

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

### No live defaults in the host

A seam with a real default lets a test reach the real system by leaving an argument out. For the host that is not possible:

- `HostRuntime.init` (`Sources/MCUI/App/HostRuntime.swift`) and `TmuxController.init` have no default for anything that reaches the real system. The tmux server, the home, the process runners, the network, the Keychain, the login shell, power assertions, the agent runtime (`agentRuntime:`) and the process probe (`orphanProbe:`) are all named by the caller.
- The real values are put together in one file, `Sources/Octopod/OctopodApp.swift`: `HostRuntime.standard` for the windowed app and `HostRuntime.headless` for `--host-only`. `HeadlessHost.launch(makeRuntime:)` takes the factory as an argument.
- The shell's live environment, `AppEnvironment.live`, is defined in the same file. It names the standard defaults, the bundle, SSH, notifications, the login item, the updater, the Keychain, the workspace's events and AppKit's key monitors (`UndoKeyMonitor.install(for:add:)` has no default monitor). A test gives the shell an `AppEnvironment` of fakes (`ShellRig.environment()` in `Tests/MCUITests/AppShellTests.swift`): what `AppEnvironment.init` leaves out is off or empty.
- The user's home is never looked up outside that file with `homeDirectoryForCurrentUser`. `RuleEngine.init(policy:home:)`, `ArtifactService.Configuration.live(home:git:)`, `AuthorizedKeysInstaller.standard(home:)` and `ArtifactDownloader.defaultRoot(home:)` take it. `HostEngine` uses the home it was given for `~` in project sources and for its artifacts (`HostEngine.noHome`, `/var/empty`, when it was given none). The download folder reaches `AppModel` through `AppEnvironment.downloadRoot`.
- The live pieces of that environment are in `LiveSystem`, also in that file: the `ps` listing and the signal for the forwards sweep, `NWPathMonitor` and the real notification centers for `ReconnectTriggerSources.observing(workspaceCenter:appCenter:paths:)`, and the SSH setup's `AccessEnvironment` (the app's key folder, the real tools, `~/.ssh`, the general pasteboard). `ActivityMonitor.install(_:add:)` has no default monitor either. Tests pass a listing and a recorder, their own centers and path stream, a temporary `AccessEnvironment`, and a fake monitor. That file is excluded from coverage (see [What is excluded](#what-is-excluded)), and no test calls it.
- Tests build hosts with `HostRuntime.fake` (`Tests/MCUITests/FakeHostRuntime.swift`): every dependency is a fake unless the test passes its own.
- `EngineHarness` and `LifecycleHarness` give their engine a git service and a change review that run nothing (`GitService.none`, `ChangeReview.none`). A suite about real git passes its own service and opts in (below).
- Git is injected like the rest (`GitTools`, see [Git and review](git-and-review.md)): no test reaches a git looked up for the whole process. A test whose runner is a fake uses `GitTools.fake` (`Tests/MCHostTests/Support/GitFixture.swift`): `/usr/bin/git` with a made-up install (`GitInstall.fake`), so nothing runs to learn it. A suite that opts in to real processes uses `GitFixture.tools()`, whose install is learned by a real runner. A suite that drives the engine over a real repository without opting in as a whole (`AutomaticHousekeepingEngineTests`) runs git through `RealGitRunner`, which opens the tripwire only while one of its own calls runs. The opening is the process's, as every opt-in is (below): a test running beside it at that moment is not refused either.

`LiveDefaultsTests` (`Tests/MCHostTests/LiveDefaultsTests.swift`) scans the sources and fails when:

- anything in `Tests/` names `AppEnvironment.live`, `AccessEnvironment.live`, `ReconnectTriggerSources.live`, `LiveSystem.`, `OrphanedForwards.sweep()`, `OrphanedForwards.listing`, `OrphanedForwards.terminate` or `SupervisorStudioSources.live`, calls `ActivityMonitor.install(` without `add:`, calls `OrphanedForwards.sweep(` without `listing:`, calls `HostRuntime.standard(` or `HostRuntime.headless(`, calls `HeadlessHost.launch(` without `makeRuntime:`, or builds a `HostRuntime(` or a `TmuxController(` without naming `runner:` and its tmux server;
- anything in `Tests/` calls `GitTools.locate(` without `isExecutable:` (that would look at the real disk);
- anything in `Sources/` names `TerminalCommand.tmuxServer`, `SystemProcessRunner(`, `AgentRuntime.live`, `Probe.live`, `LoginShellPath.live()`, `KeychainSecretStore()`, `GitTools.locate(`, `homeDirectoryForCurrentUser` or `NSHomeDirectory()` outside the files it lists, or names `locate(lookup:` outside the composition root or `GitInstalls(runner:` outside `Sources/MCHost/Git/GitTools.swift`. The list is the composition root plus the default arguments that existed before the rule, file by file. A new use fails the test, and so does an entry that no longer applies.
- anything in `Sources/` names `ProcessInfo.processInfo.environment` outside the files it lists (the engine is handed the agents' environment, `HostEngine(agentEnvironment:)`, and never reads it itself), or `BrokerSystem = .live` anywhere (only `octopod-agentd`'s `main` names the broker's real system). `ReviewFileReader` and `HousekeepingConfig` take the home they are given: the engine's (`projectHome`), or the decoder's `HousekeepingConfig.homeKey` (`HostConfig.load(from:home:)`; without one, a `~` row stays as written and reads as damage);
- anything in `Sources/` or `Tests/` calls `setenv(`, `unsetenv(` or `putenv(` (`noCodeChangesTheProcessEnvironment`). A child started without an explicit environment, such as `GitFixture.run`'s `Process`, gets the process's own `environ`. A `setenv` or `unsetenv` on another thread can free or move that array while `posix_spawn` copies it, and the spawn then fails with `NSPOSIXErrorDomain` code 14, "Bad address". Tests run in parallel in one process, so a test that needs a variable passes an environment to its child instead.

### The tripwire for real processes

`RealProcesses` (`Sources/MCHost/Process/RealProcesses.swift`) refuses inside a test runner, unless the test opted in:

| Place | What a refusal does |
|---|---|
| `SystemProcessRunner.run` | throws `ProcessRunnerError.refusedInTests` |
| `SubprocessTransport.start` | throws `TransportFailure.spawnFailed(errno: EPERM)` |
| `Spawn.process` (also under `CheckProcessRunner`) | throws `TransportFailure.spawnFailed(errno: EPERM)` |
| `BrokerLauncher.run` | returns `.failure(.spawnFailed(errno: EPERM))` |
| `OrphanReaper.Probe.live`'s `killGroup` | does nothing |

- A test runner is known by its process name (`xctest`, `swiftpm-testing-helper`) or an `XCTest…` variable. The app and `octopod-agentd` are never refused.
- A suite or a test whose subject is a real process opts in with the trait `.realProcesses` (`RealProcessesTrait.swift` in each test target that needs it), which wraps it in `RealProcesses.allowing`. `OCTOPOD_TEST_REAL_PROCESSES=1` opts a whole run in.
- The opt-in belongs to the process, not to the task: real processes are started from threads and detached tasks that no task-local value reaches. While one suite is inside `allowing`, the tripwire is open for the tests that run beside it. It catches a mistake whenever no such suite runs at that moment, and always in a filtered run of the suite that made it.
- `RealProcesses.$decided` fixes the answer for one task. Only `RealProcessesTests` uses it.

## The fake runners

Most host tests drive the engine without a real tmux, git or agent. The process runner is replaced.

| Fake | File | What it does |
|---|---|---|
| `ScriptedRunner` | `Tests/MCHostTests/Support/EngineHarness.swift` | Answers tmux calls from a closure and records every call and its stdin, without the leading `-L <server>` |
| `EngineHarness` | `Tests/MCHostTests/Support/EngineHarness.swift` | One engine over an in-memory store, a scripted agent runtime (`ScriptedRuntime`), a fake tmux and a temporary project. Session ids count up from `DriveScripts.sessionId(1)`, which is every script's `SESSION`. No process runs, and no probe that could kill one is passed |
| `DriveScripts`, `StubAgent`, `StubDrivers` | `Tests/MCHostTests/Support/Drive/DriveScripts.swift` | Agent scripts for engine tests, the real drivers with short deadlines, and a driver whose every move a test decides |
| `StubPool`, `pendingRequest` | `DriveScripts.swift`, `EngineHarness.swift` | A stub driver for every session a harness starts (`withHarness` uses one). `pendingRequest` has a session's stub ask an `ApprovalRequest`, waits until its decision is pending, and returns what the agent is then told (`AgentVerdict`) |
| `ApprovalRig`, `Asked` | `Tests/MCHostTests/Support/Drive/ApprovalRig.swift` | A started engine with stub agents, for the approval suites (`ApprovalEngineTests`, `QuestionEngineTests`, `PlanApprovalEngineTests`, `PhoneApprovalDriveTests`): `ask`, `answered`, `decide`. `Asked` builds requests as the drivers make them |
| `FakeTmux` | `Tests/MCHostTests/Support/LifecycleHarness.swift` | A tmux whose answers can change during a test: a pane screen per session, the live sessions, the pane-dead flag |
| `CLIRunner` | `Tests/MCHostTests/Support/LifecycleHarness.swift` | Answers agent CLI calls by their full command line. An unknown command line exits 127 |
| `GateRunner`, `ActionRunner` | `Tests/MCHostTests/Support/LifecycleHarness.swift` | A runner that waits until opened; a runner that runs an action on every call |
| `FakeProcessRunner` | `Tests/MCHostTests/TmuxControllerTests.swift` | Records what `TmuxController` runs |
| `RecordingTmuxRunner` | `Tests/MCUITests/HostRuntimeTests.swift` | The same for `HostRuntime` |
| `FakeRunner` | `Tests/MCAccessTests/Support.swift` | `ssh-keygen` and `ssh-keyscan` |

Harnesses build a whole engine around them:

- `EngineHarness.swift` also has `PostRecorder` (ntfy posts), `TestDate` (a settable clock), `StreamRecorder` (collects a subscription's events) and `eventually` (polls a condition, see [Timing in tests](#timing-in-tests)).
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

## Timing in tests

The gate runs on a machine that is often busy, and Swift Testing runs a whole target's tests at once in one process. A test that passes alone can then wait minutes for its turn. So no test may fail because time passed. These are the patterns in use:

- **Waits are bounded by polls, not by a deadline.** `eventually` (`Tests/MCHostTests/Support/EngineHarness.swift`, and its copies in `MCClientTests` and `MCSocketTests`) polls a condition up to 6 000 times, 10 ms apart. A condition that holds returns at once. A busy machine stretches every poll, so the wait grows with the load.
- **Main-actor waits give the actor away.** In `MCUITests`, `eventually` and `waitUntil` (`Tests/MCUITests/AppCoordinatorTests.swift`, `ArtifactsUITests.swift`) are the same poll loop on the main actor. Every `@MainActor` test and every snapshot render share that one actor, and the renders of a full run can hold it for minutes. A wall-clock deadline can pass during a single suspension, before the awaited work had a turn; a poll count cannot.
- **Work queued on the main actor is waited for by turns.** Where everything the code under test does runs on the main actor (the approval task in `AppModel.decide`, with the `ApprovalGate` and `PresenceSigning` fakes), `DecisionReviewCardTests.afterTurns` gives the actor away with `Task.yield()` until the condition holds. Each yield queues the test behind every job already waiting, so a step needs one or two turns whatever the load; false only after 1 000 turns. Their `.timeLimit(.minutes(15))` is only a hang guard, far above that queueing.
- **A window test waits for the event, never for a time.** A view that a SwiftUI update makes (a composer's text view, the one that replaces it after a cross-fade) is waited for with `eventually`, never after a fixed sleep (`SessionIsolationTests.switchingSessionsBuildsAFreshSessionView`).
- **The keyboard's handover is read in the turn that makes it.** A switch of session gives the new composer the keyboard inside the layout that inserts it (`ComposerTextView.viewDidMoveToWindow`), and the model's `focus` names it at once. `switchingSessionsBuildsAFreshSessionView` reads both right after `layoutSubtreeIfNeeded()`; the cross-fade check that the old composer never takes the keyboard back runs over every later turn. Where the window adds nothing to what a test proves, the test builds the view's parts as the view does and calls the event itself: `MotionWindowTests.aReopenedSessionsFreshListRearmsTheFollowerItWasLeftReading` builds the list with `ConversationBody.list` and calls `ConversationList.appeared`. That SwiftUI calls it (`.onAppear`) is then not tested there.
- **Main-queue order is played by hand.** The composer's late focus reports are delivered by the test (`ComposerEditorCoordinator.deliverFocus()`), in the order the main queue would run them, with `layoutSubtreeIfNeeded()` between each: the worst place a nested runloop or an animation frame can land (`SessionIsolationTests`, "Late focus reports"). The queued deliveries that run later find nothing pending.
- **Time that runs out is moved, not waited for.** A deadline checked on the injected clock is passed by stepping that clock while no request is open (`CodexClock.step(by:)`, `CodexHistoryTests.aReadWithNoTimeLeftAsksForNoPage`), so no watchdog races the answer. A notification whose handling depends on what was read first is fed only after that is settled (`CodexLoginTests.anEndReadAfterTheStartCounts`).
- **A wait that fails stops the test.** When later lines index what the wait was for, the wait is `try #require(await waitUntil { … })`, not `#expect`.
- **Broker reads give up after 120 s.** In `Tests/MCHostTests/Broker/`, these waits go through `bounded(wake:_:)` (`BoundedRead.swift`): `BrokerClient.next` and `endsWithoutAReply`, `RawHost.endsWithoutAReply`, every `readLine` in `BrokerChannelTests` (`boundedLine`), the channel tests' `drain`, and the wait for a stuck write's deadline in `aWriteThatMakesNoProgressClosesTheConnection`. Reads of bytes already written, and the congestion tests' `drained()`, are not bounded. When a bounded wait still waits after 120 s (`brokerReadCap`), or the test is cancelled, it closes the connection and records an issue: a deadline that never fires fails the test instead of hanging the run, since a blocking read does not respond to cancellation by itself. The suites that use it (`BrokerServerTests`, `BrokerChannelTests`, `BrokerIntegrationTests`, `BrokerRoundTripTests`) have a 3-minute `.timeLimit`, above the cap.
- **Read timeouts only end a hang.** `readMessage` and `readUntil` (`Tests/MCHostTests/Support/SocketHelpers.swift`) give up after 120 s by throwing `ReadTimeout`. `nil` always means the peer closed the stream. `rawLine` in `ControlServerTests.swift` does the same for raw lines. A timeout always throws `ReadTimeout`, even when a line came in as the timer closed the connection, so it never shows up later as `SocketError.closed` on the next write.
- **Resources are counted for the code under test only.** `finishedRunsHoldNoPipes` hands its `SystemProcessRunner` a pipe factory (the internal `makePipe` initializer) that keeps a weak reference to each `Pipe`, and waits by polls until none is left. Counting the process's open descriptors would also count the pipes other tests open meanwhile.
- **Speed is tested as a ratio.** `TimelineStoreTests` compares the same work at two sizes (the fastest of 25 timings each): merging 4 000 items against 500, and appending to a store of 4 000 against one of 250. The machine's speed cancels out. Linear work can never exceed the size ratio (8×), and an append costs the same at both sizes, so quadratic work or an append that redoes work per stored item fails.
- **Cost on hostile input is counted, not timed.** `PackageCheckLimitTests.hostileEntriesCostLinearWork` reads the bytes the package-name patterns inspect through a task-local counter (`ByteScan.counter` in `Sources/MCHost/Initiative/PackageIdentifiers.swift`). Four times the entries must cost exactly four times the bytes; quadratic work costs sixteen. Other tests' parses run on other tasks and are not counted.
- **A deadline that is not the subject is a hang guard.** A full run can keep a real process from starting and ending for seconds, while a deadline set around the run (`LoginShellPath`'s own 5 s) keeps running. So `LoginShellPathResolveTests.theScriptPrintsThePathThroughARealShell` gives both the runner and the probe 120 s; `aShellThatHangsIsAbandonedAtTheDeadline` tests the probe's deadline with a fake runner.
- **A held Dispatch pool delays no deadline.** `SharedPoolTests` (`Tests/MCHostTests/SharedPoolTests.swift`) holds the pool with `PoolHold` (`Tests/MCHostTests/Support/PoolHold.swift`). `PoolHold` reads `kern.wq_max_constrained_threads` and parks 16 more blocks than that on `DispatchQueue.global()`. `requireSaturated` waits until the pool stops starting them (no new one for 50 polls) and requires that some still wait for a thread, so the test never passes on a pool with room; if it throws, cancellation included, it lets the pool go first.
  - Inside one hold, the test runs all its checks at once: a `SystemProcessRunner` run of `/bin/echo`; a `SystemProcessRunner` child that ignores SIGTERM under a 1 s deadline and 0.5 s grace; a hook killed at its 1 s limit (`SpawnedHookProcess`); a check's 1 s time limit and its 0.5 s SIGKILL grace (`CheckProcessRunner`); a `HiddenChangeScan` with a 1 s deadline; a broker deadline (`BrokerChannel.schedule`); and a stuck `BlockingReads` job with a 100 ms deadline. The children would otherwise sleep 300 s or loop forever.
  - Each check must end before any parked block gives up (60 s). The test lets the blocks go itself, so no timing is asserted; when one did wait for the pool, the failure lists how long each check took.
  - The hold lasts about 2 s, once per run. Meanwhile every other suite's work on `DispatchQueue.global()` waits; a test beside it that waits on the global queue only takes longer.
- **A deadline that is the subject is passed by the test.** `BrokerServerTests.aConnectionThatSaysNothingIsDropped` hands the server a timer of its own (`HelloDeadlines`, through `BrokerServer.Options.channel.schedule`) and a one-hour `helloTimeout`. It waits by polls until the connection's deadline is set, then lets it pass with `pass()`. The slow hello is written with plain blocking writes (`RawHost`), all but its last byte, before the deadline passes; the last byte follows the drop. An attached host's deadline is passed too, and a `ping` still gets its `pong`. No deadline in the test runs on real time, so when it passes does not depend on the load. The test once raced a 50 ms deadline against a hello sent a byte every 10 ms, and lost while the pool was held.
- **A reader that outlives its child ends with the run.** `aGrandchildHoldingThePipesKeepsNoReaderThread` (`Tests/MCHostTests/SystemProcessRunnerTests.swift`) leaves a `/bin/sleep 60` holding stdout and stderr. The run returns after its 2 s wait with what was printed, and the runner's pipes must then all be released, by polls: a reader thread holds its pipe until it ends. The test kills the grandchild after.
- **Feel budgets are counts first.** `Tests/MCUITests/Feel/` asserts spec §8a.2 with numbers no machine changes: rows built per update (`RowProbe`), row views that differ, blocks parsed and bytes read by `StreamingMarkdown`, finished cache entries made while a reply streams, measurements taken, and batches applied per frame. Frames are ended by hand (`ManualFrames`) on a clock the test moves (`FeelClock`), backwards too.
- **Latency on the host is measured on virtual time.** `Tests/MCHostTests/Engine/HostLatencyTests.swift` drives one Claude session over a `FeedTransport` (`Tests/MCHostTests/Support/Drive/LatencyRig.swift`): it answers `initialize` as the recorded turn does and delivers the lines the test feeds. The engine's clock, its flush of streamed text (`HostEngine.useFlushWait`) and the timeline service's pacing clock and tick all run on `VirtualTime`, which moves only when the test moves it. A delay is the virtual time from the cause until the result arrived. The clock stands still for 500 polls (at least 5 s of real time) before it moves, so a path that waits on the engine's clock, its flush or the service's pacing or tick shows as a delay, and a busy machine changes nothing. A real `Task.sleep` shorter than that grace would still read as zero; where the result can be checked right after the call returns (`decide`), the test does that instead. Before each step the rig waits until every scheduled wait has registered with `VirtualTime` (`settle`), so no deadline moves with the load. The cadence test feeds 200 deltas over one virtual second and waits after each until the engine took it, so its count (exactly 21 messages) is the same on every run. `AgentsViewDegradedLinkTests` adds the Agents view's Stop and task output to the degraded-link budgets of `DegradedLinkFlowTests`.
- **Streaming over a slow link is measured in bytes and lines.** `Tests/MCHostTests/Support/StreamRig.swift` runs an agent's answers through the real `TimelineService` to one watcher whose outbox is the real `OutboundScheduler` (squashing and pieces included) behind `DegradedLink`, on the link's virtual clock: the rig steps the link a millisecond at a time, sets the service's clock, ticks it and wakes its paced pushes itself (`TimelineService.pushDue`); the service's own sleeps never return. The client end decodes and applies what arrives in order and checks every append's offset. `DegradedLinkTests` asserts bytes received, lines waiting, updates per second, first-token and card percentiles; `LongLinePieceTests` asserts the card behind a diff, a logo and a large item in pieces. Nothing compares wall time. `DegradedLink(rtt:loss:kbps:)` is the plan's form of the link; `recordsLines` keeps what the client received, and a line that starts with `{` (a real message) counts as compressible JSON.
- **Keystroke counts.** `Tests/MCUITests/Feel/KeystrokeLoopTests.swift` plays each loop of spec §8a.6 through `KeyScript` on `LoopHarness` and asserts its chord count and what the host is sent. `EfficiencyLoops` reads the loop table from the spec itself.
- **Incremental Markdown is checked against the whole renderer.** `StreamingMarkdownTests` compares every prefix of its samples with `MarkdownRenderer.render`, and streams generated documents (seeded, with hostile lines mixed in) in chunks of random size.
- **Feel timings measure the thread, not the machine.** `StreamingTimingTests` measures cost as the calling thread's CPU time (`PerfHarness`, `CLOCK_THREAD_CPUTIME_ID`). Time spent waiting for a processor is not counted, so every run counts, the worst included. Budgets come from `FeelBudget`, multiplied by `FeelBudget.headroom` (5 in the gate, 1 with `OCTOPOD_PERF_STRICT=1`). Ratios compare 5 000 items with 400 and a reply of 1 000 paragraphs with 20.
- **Motion and scrolling are tested in a window.** `StreamingViewTests` hosts the real views in a window that is never shown. It compares pictures: a reply that grows inside a ten-minute animation must look settled at once (a second test proves that text outside a conversation row does animate there), and the rows a reading user sees must be drawn in the same place while the reply below grows and rows arrive above. The user's scroll is a synthetic trackpad event.
- **"Stopped early" is relative to the child.** `SystemProcessRunnerLimitsTests` starts children that would run for an hour and expects the run back within ten minutes. The escalation test's child ignores SIGTERM and never ends, so its run returning proves the SIGKILL; a lower bound proves the grace came first.
- **Fake hosts answer pings.** `ScriptedChannel` answers every `ping` with its `pong`, as a host that announces pings does. Otherwise `HostConnection`'s heartbeat declares the link dead after 30 s, which a busy run can spend inside one test.
- **Time limits are hang guards.** A `.timeLimit` also counts the time a test waits for its turn, so on `MCUITests` suites it is far above the test's own duration.
- **A stale socket file is bound, never closed after listening.** Darwin's `posix_spawn` copies every descriptor of this process into the child, close-on-exec ones included, and closes them only when the exec is done. While another test is starting a child, a listener that was just closed therefore still has a holder, and a connect to its file succeeds. A broker probe reads that as a live broker (`.alreadyRunning`). So a test that needs "a socket file nobody listens on" binds a socket and closes it without `listen` (`leaveStaleSocketFile(at:)` in `Tests/MCHostTests/Broker/BrokerTestSupport.swift`; `UnixSocketTests.replacesAStaleSocket` does the same inline). Such a file refuses every connect at once. `StaleSocketFileTests` starts `/usr/bin/true` on four threads and checks that 200 such files in a row are all removed as stale. With a closed listener in their place, 13 to 20 of the 200 read as live.
- **Connections wait for the listener one at a time.** Loopback resets a connect at once when the listener's backlog (`LoopbackListener.backlog`, 16) is full. A test that opens many connections opens the next only after the forwarder has taken the one before (`RelayPortForwarderTests.atMostMaxConnectionsPerForward`). Its fake launcher takes 20 ms per launch, as a starved accept thread would; a burst of 32 then fails every time.
- **Ports are taken by binding.** Tests that need a loopback port bind one directly (`boundLoopbackListener` in `Tests/MCClientTests/RelayPortForwarderTests.swift`), so no other run can take it between a check and the bind.

Test rigs hold themselves weakly in the closures they hand to the app (`[weak self]`, never `[unowned self]`): a closure called after its rig is gone must do nothing, not trap the whole test process.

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

## Broker smoke test: scripts/broker-smoke.sh

`OCTOPOD_BROKER_SMOKE=1 scripts/broker-smoke.sh` builds the debug `octopod-agentd`, starts it with `--detach` from a throwaway shell, kills that shell, and checks that the broker survived as a child of launchd. Then it sends `SIGTERM` and checks the final journal. It uses a private temporary data folder and `/bin/sh` as the agent. Without the variable it does nothing, and `scripts/check.sh` never runs it. See [session-broker.md](session-broker.md).

## End to end: scripts/e2e.sh

`scripts/e2e.sh` tests the built bundle. It needs `build/Octopod.app`, tmux, jq, nc and python3.

- It starts the headless host: the app's executable with `--host-only`, `MC_HOST_ROOT` set to a temporary root, `MC_TMUX_SERVER` set to a private tmux server and `MC_INITIATIVE=off`, so the supervisor's checks (brew, npm, pnpm, pip, softwareupdate) never run. `LaunchOptions` accepts those three variables only with `--host-only`; `MC_INITIATIVE` must be `on` or `off`.
- No agent runs: the config names a `claude` that does not exist. Sessions, approvals and the drivers are covered by the Swift suites with scripted agents ([session-engine-structured.md](session-engine-structured.md)).
- The script drives the control socket with `nc -U` and JSON lines.

Cases:

- the installed `mc-relay` bridges the control socket and refuses a shell command;
- `mc-relay`'s forward mode refuses a listener outside every session and a privileged port;
- the control socket sends a snapshot after `hello`, lists the configured project, and refuses an unknown session;
- after the start, the host folder holds none of the terminal engine's files (`settings`, `hook.sock`, `bin/mc-hook`);
- the bundle's `Contents/MacOS` holds exactly `Octopod`, `mc-relay` and `octopod-agentd`.

The script never touches the host's real folder or the user's own tmux servers.

`scripts/build-app.sh` also runs a launch check on the bundle it built: the headless host must load and keep running, with a private temporary root and tmux server. It also gets a temporary home (`HOME` and `CFFIXED_USER_HOME`, which Foundation's `NSHomeDirectory` honours), so it never reads or writes the real one; `MC_INITIATIVE=off`, so the supervisor's checks never run; and `BROWSER`, `GH_BROWSER`, `GIT_EDITOR`, `EDITOR`, `VISUAL` and `PAGER` set to `/usr/bin/true`, so nothing it starts can open a window. `CLAUDE_CONFIG_DIR`, `CODEX_HOME`, `ZDOTDIR` and `XDG_CONFIG_HOME` are unset. The temporary folder and the private tmux server (`mc-build-<pid>`) are removed on every exit path.

## Soak and terminal parity

Spec §7a row 10: a session that runs for hours with thousands of rows does not slow down and does not grow without bound.

### The soak tests (in the gate)

They run on a virtual clock (`VirtualClock` in `Tests/MCHostTests/Soak/SoakBroker.swift`): nothing sleeps, and eight hours of turns take seconds.

- `SoakTests.eightHoursOfTurnsStayWithinEveryCap` (`Tests/MCHostTests/Soak/`): 2 000 turns of 12 streamed replies, an approval every 25 turns, the host restarted every 400 turns and the client's link dropped every 150. The load goes through the real parts: `Journal` (on `MemoryJournalFiles`, with Claude's ephemeral prefixes and the real `JournalLimits`), behind `SoakBroker`, which journals before it delivers and takes a repeated write id once; the real `ClaudeSession` over `SoakTransport`; `LiveTimeline`; and `TimelineService`, watched by `SoakClient`. `LoadAgent.swift` writes Claude 2.1.332's lines. A host restart is `detach`, then a new host that attaches, restores from the journal and seeds its timeline with what the last one held (standing in for the transcript history). Half the restarts come with an approval open, half after its answer was written. It checks: no row lost or doubled, every decision answered once, every message read once, no journal refusal, the journal within 64 MiB + 8 MiB, the host timeline within 32 MiB and 5 000 items, no open control request or approval at the end, and no slowdown with age.
- The gate streams each reply in 6 deltas. Every line costs about 40 µs in a debug build (journal encoding, the driver's decoding), so the brief's 150 deltas take minutes; `eightHoursOfTurnsAtFullDeltasStayWithinEveryCap` runs them with `OCTOPOD_SOAK=1`.
- "No slowdown with age" is a ratio taken under the same load: at the end, 15 turns on the aged session and 15 on a fresh one, alternately. The aged median per line must be at most twice the fresh one.
- `SoakTests.twentySessionsAtOnceDoNotStarveEachOther` (`ManySessions.swift`): 20 sessions stream at once into one `TimelineService`, pushed to one client through a real `ClientOutbox` with adaptive pacing and appends. The first line of every item reaches the client the moment it arrives; no line waits longer than `DeltaPacer.slowest` and a step; no session waits longer at p95 than one session alone; the outbox is never cut off.
- `ClientSoakTests` (`Tests/MCUITests/Reliability/`): the same pace of turns, restarts and drops for one `AppModel` through `FlakyHost`, with messages typed while the link is down. The rows held must be the host's newest items, each once, with their text; every typed message reaches the agent once, in order; nothing stays held; the client stays within `FeelBudget.clientBytesPerSession`; and applying an update at the row cap costs at most twice what it costs on a fresh client.

The soak suites' `.timeLimit(.minutes(10))` is a hang guard: they are CPU-bound for seconds, and a busy gate can keep them waiting.

### scripts/soak.sh

`OCTOPOD_SOAK=1 scripts/soak.sh [--app PATH] [--minutes N]`. Without the variable it does nothing. It runs the Swift soaks at full shape, then a real-speed run (120 minutes by default): the headless host (`.build/debug/Octopod --host-only`, or the bundle's executable) with `scripts/fake-agent.py` as `claude`, streaming turns of twelve 150-word replies at about 125 words a second, and a client through `mc-relay` that sends the next message when a turn ends. Every minute it samples the host's RSS, the journal's size on disk and the rows the host holds, and fails past `SOAK_MAX_RSS_MB` (1024), `SOAK_MAX_RSS_GROWTH` (1.5, against minute 10), `SOAK_MAX_JOURNAL_MB` (72) or `SOAK_MAX_ROWS` (5000).

### scripts/terminal-parity.sh

The acceptance script. The workflows and which of them run with fakes are in [docs/notes/terminal-parity-workflows.md](../notes/terminal-parity-workflows.md). Each case runs twice on a fresh root, a control run and a disrupted one, with `fake-agent.py` as `claude` and `codex` replaying a fixture from `Tests/MCHostTests/Fixtures/agentscript/`, and every client line sent through the installed `mc-relay` (`SSH_CONNECTION` and `SSH_ORIGINAL_COMMAND` set as sshd sets them). The final timeline dumps must match byte for byte, with no row lost or doubled and no decision or message delivered twice. It runs against `swift build` products by default (`--app` for a bundle). `OCTOPOD_LIVE=1 … --live --host <studio>` only prints the md5 of the Studio's agent configs before and after the owner's live run.

### Isolation (scripts/parity-lib.sh)

Both scripts share `scripts/parity-lib.sh`:

- a temporary root (`MC_HOST_ROOT`), `HOME` and `CFFIXED_USER_HOME`, and a private tmux server `mc-<name>-<pid>`;
- `MC_INITIATIVE=off`; `BROWSER`, `GH_BROWSER`, `GIT_EDITOR`, `EDITOR`, `VISUAL` and `PAGER` set to `/usr/bin/true`; `CLAUDE_CONFIG_DIR`, `CODEX_HOME`, `ZDOTDIR` and `XDG_CONFIG_HOME` unset;
- `PATH` set to the fakes' folder and the system's folders. The host's agent inventory (`AgentInventory.locate`) searches `PATH`, `~/.local/bin`, `/opt/homebrew/bin` and `/usr/local/bin` whatever the config says, so an inherited `PATH` would lead it to the user's real `claude` and `codex`. `ph_init` refuses to run when one of the system folders holds either;
- the config names one explicit project and the fakes. A fake replays its agentscript only when a session runs it (its working directory is the run's project); it answers `--version` itself and any other probe with nothing. Each session run's exit status is recorded: 2, 3 or 4 (a malformed script, a line the script did not expect, input closed early) fails the case, so a case cannot pass by both runs going wrong the same way;
- at the end the relay and the host are stopped, and every process whose arguments name the run's folder (the brokers by `--data-root`, the agents by the fake's path) gets `SIGTERM`, then `SIGKILL`; the tmux server and the folder are removed.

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
swift build && scripts/terminal-parity.sh      # the acceptance workflows, with fakes
OCTOPOD_SOAK=1 scripts/soak.sh                 # full-shape soaks, then two hours at real speed
```
