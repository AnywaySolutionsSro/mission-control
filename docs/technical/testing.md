# Testing

The gate is `scripts/check.sh`. It must pass, with nothing missed by coverage, before a change is merged. The working agreement is in [CLAUDE.md](../../CLAUDE.md).

## The gate: scripts/check.sh

`scripts/check.sh` runs five steps and stops at the first failure.

1. `swift build`.
2. `scripts/coverage.sh`: the whole test suite with coverage. When the only failures are snapshot mismatches, it runs those tests once more, alone (see [Snapshot drift under load](#snapshot-drift-under-load)). On the hosted CI runner it does the same for any failed test (see [Slow CI runner](#slow-ci-runner)).
3. `python3 -I scripts/fake-agent.py --self-test`: the fake agent replays every `.agentscript` fixture against itself, plus each way a process ends.
4. `scripts/terminal-parity-selftest.sh`: `terminal-parity.sh`'s exit status on a failed and a clean run, with a stand-in app that exits at once, so no host, broker or agent starts. It needs `tmux`, `jq`, `python3`, `git`, `uuidgen` and `openssl` (`ph_require`).
5. A grep over `Sources/` that fails on `print(`, `debugPrint(`, `dump(`, `NSLog(` or the word `TODO`.

It also runs `python3 -I scripts/snapshot-drift.py --self-test` and `python3 -I scripts/open-tests.py --self-test`. Before `check: OK` at the end, it repeats each drift warning and each rerun-alone warning from step 2.

The tests never outlive the check. `swift test` runs each test target in a `swiftpm-testing-helper` process. A test that never ends keeps its helper alive: a `.timeLimit` only cancels the test, and a test that ignores cancellation runs on, so the run never finishes. A run stopped from outside (`timeout`, Ctrl-C) used to leave its helpers behind too, with their test windows. So `scripts/check.sh`:

- runs `scripts/coverage.sh` in the background, in a process group of its own, and waits for it, so a stop from outside reaches its traps at once;
- on every exit, passed, failed or stopped, ends that whole group, its watchdog, and its own helpers (`TERM`, then `KILL`). It finds the helpers by their bundle path in the coverage build (`swiftpm-testing-helper --test-bundle-path <worktree>/.build/coverage/`, with the real path of the worktree and its special characters escaped). A `swift test` of the same worktree in `.build` is left alone;
- exits 143 on `TERM` and 130 on `INT`;
- treats a check still running `MC_TEST_DEADLINE` seconds after it started (2 400 by default; the build counts; `merge-gate.yml` sets 5 400) as hung. It saves each helper's stacks to `.build/hung-helper-<pid>.txt` with `/usr/bin/sample`, names the tests the helper started and never ended (`check: helper <pid> never ended test <id>`, see below), then ends the test step's whole group, so a build or a lock that hangs before any helper starts fails too. `check-slot.sh`, which stops a check after 1 500 s, passes 1 380, so the stacks are saved first;
- when the script itself is killed (`KILL`, no trap runs), the watchdog sees it gone within two seconds, ends the test step's group and the helpers, and exits;
- fails with `check: FAILED, test helpers of this worktree still run after the tests` when a helper is still running after the tests ended, and lists and ends it.

### A helper that stops

A test that awaits something that never comes holds no thread. Its helper's stacks then show only idle threads: the main thread in its run loop and the pooled threads parked. Such a stall was seen once in a loaded gate (FLK22), in the `MCHostTests` helper. The stacks cannot name the test, and neither can the log:

- `swift test` writes its output in blocks when it goes to a pipe (`coverage.sh` pipes it through `tee`). Nothing reaches the log for many seconds, and the last block ends wherever the buffer was cut. So the log's last line (in FLK22, `CheckProcessRunnerTests.aCheckStartedWhileQuittingIsKilledAtOnce`, cut in the middle) only says roughly how far the run had got. It does not name the stalled test, and an issue the run recorded later, a time limit's included, may still be in the buffer.
- Swift Testing starts every test at once, so the run's order says nothing either.

So `coverage.sh` asks `swift test` for Swift Testing's event stream (`--experimental-event-stream-output .build/coverage/test-events.jsonl --experimental-event-stream-version 0`). SwiftPM gives each helper a file of its own, named on the helper's command line, and joins them into that file at the end. The helper writes each event as it happens. When the deadline passes, the watchdog finds each stalled helper's file on its command line (`open-tests.py --path-in`, which allows spaces in the path) and reads it with `scripts/open-tests.py`, copies it to `.build/hung-helper-<pid>-events.jsonl`, and prints every test function that started and never ended (a nested suite is not named). `scripts/check-selftest.sh` checks this with a stand-in helper whose stream holds one test that ended and one that never did.

The cause of the FLK22 stall is not known yet. FLK23 ran the `MCHostTests` helper 130 times under a load of 70 to 130 (32 on the debug build and 88 on the coverage build, up to five helpers at once, plus 10 runs of `swift test` piped through `tee` as the gate runs it), and no run stalled. The next stall in a real gate names its test. Its sample did show `PortWatcher` loops still running: a test that watches ports and never drops its client leaves the watcher rescanning for the rest of the run (`SignInDriveTests` every 10 ms). Such tests now end with `stopWatching(_:_:)` (`Tests/MCHostTests/PortWatcherTests.swift`), which drops their clients, so the loop ends at its next wake.

`scripts/check-selftest.sh` checks this, and `check.sh` runs it. It starts `check.sh` with a stand-in for the build and the test step (`MC_CHECK_BUILD`, `MC_CHECK_COVERAGE`), which starts a child and a grandchild and waits. It stops the check with `TERM`, `INT` and `KILL`, and checks the exit status (143, 130, 137) and that no process of the test step and no watchdog is left.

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
- anything in `Tests/` calls `GitTools.locate(` without `isExecutable:` (that would look at the real disk), or names `GitTools.isExecutableFile` outside its own unit test in `GitCommandTests`;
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

- **A real process moves on what the test saw, not on a time.** A script waits for the test where order matters. `SubprocessTransportTests` reads a write's first byte in the agent (`head -c 1`) and prints a line, so the test knows the write is under way; the agent then waits (`SubprocessTransportTests.untilGo`) until the test creates a `go` file in the script's folder (`ScriptSandbox.go()`), and only then exits. So `aWriteThatFindsThePipeClosedByAnExitReportsTheExit` always takes the path where a write finds the pipe closed and waits for the exit, and `aWriteStuckOnADescendantThatKeepsTheInputEndsWithTheAgent` always the path where a blocked write ends with the exit (`SubprocessTransport.writeNow`). They used to sleep two and three seconds in the agent: when the machine kept the write from starting that long, the write found the process gone, the test still passed, and the 100% coverage gate failed on a region nothing else reaches. `aWriteStuckOnAnAgentThatDoesNotReadEndsWhenItIsStopped` waits for the same first byte instead of 200 ms.
- **A closed descriptor is checked by what it refers to.** The kernel gives the lowest free number to the next `open`, and in a parallel run another test may take a number at once. `SafeRemoverTests.whatCannotBeRemovedStopsTheWalkWithItsError` records the device and inode of the folder the walk opened, and checks that its descriptor no longer refers to that folder, not that the number is free.

- **Waits are bounded by polls, not by a deadline.** `eventually` (`Tests/MCHostTests/Support/EngineHarness.swift`, and its copies in `MCClientTests` and `MCSocketTests`) polls a condition up to 6 000 times, 10 ms apart. A condition that holds returns at once. A busy machine stretches every poll, so the wait grows with the load.
- **Main-actor waits give the actor away.** In `MCUITests`, `eventually`, `until` and `waitUntil` (`Tests/MCUITests/AppCoordinatorTests.swift`, `ArtifactsUITests.swift`) are the same poll loop on the main actor. Every `@MainActor` test and every snapshot render share that one actor, and the renders of a full run can hold it for minutes. A wall-clock deadline can pass during a single suspension, before the awaited work had a turn; a poll count cannot.
- **A Touch ID prompt is waited for by the model's own task.** Every presence prompt and approval prompt runs in a task the model keeps (`AppModel.confirming`, see [presence-and-phone.md](presence-and-phone.md#on-the-laptop)). A test that signs or approves awaits `confirmed(model)` (`Tests/MCUITests/PresenceClientTests.swift`), which awaits `model.confirmationsSettled()`: it returns when the prompt, its send or its refusal is done, however long the main actor is held (`BriefStartTests`, `SupervisorCardTests`, `ConfigChangeCardTests`, `SuggestionsStoreTests`, `SessionControlCardTests`, `DecisionReviewCardTests`). It has a bound of its own: after `confirmationPolls` (3 000) polls of 10 ms, at least 30 s, it records "a confirmation never ended", so a fake prompt that never answers fails there (`PresenceClientTests.aPromptThatIsNeverAnsweredFailsTheWait`). A step inside a prompt (the authenticator showing, before the test releases it) is a condition, waited for with `eventually`.
- **No fixed sleeps or counted turns in `MCUITests`.** A wait is the model's completion (`confirmed`, a task's `value`) or a condition (`eventually`, `until`, `waitUntil`, all the same poll loop). A run of short sleeps, a count of `Task.yield()`, or a wall-clock deadline is not used: under a saturated main actor each resume queues, so a fixed count outlasts the time limit, and a yield count can run out while work on the cooperative pool has not started. A key typed into a hosted composer waits until it is applied (`ComposerWindowTests.applied`: the window laid out and the editor showing the model's draft). Focus the model gives the composer is waited for the same way: the window is laid out in each poll, since a window that is never shown may not get SwiftUI's update from a loaded run loop. A single short sleep is left only where a test checks that something does *not* happen, and there is no event to wait for; where a positive control exists, the negative check comes after it (`MotionWindowTests.aLeavingCardTakesNoClick`). These are the sites:
  - `SuggestionsFocusTests.theWindowTakingTheKeyboardLeavesTheListUnfocused`: 800 ms, the list keeps the keyboard it took;
  - `NewSessionWindowTests.withoutAModelTheKeyViewStaysOutOfTheWay`: 50 ms, a key view without a model takes no keyboard;
  - `ProjectSourcesModelTests`: 80 ms, a cancelled preview sends nothing more;
  - `UndoToastTests`: 120 ms, a hovered toast does not commit;
  - `SecurityViewTests`: 20 ms, a reload with no devices lists none;
  - `SignInModelTests.aTimerForAFinishedSignInDoesNothing`: 20 ms, the released timer changes nothing;
  - `TerminalPaneTests.theTerminalTakesTheKeyboardWhenShownAndWhenClicked`: 50 ms, a terminal without a window takes nothing.
- **A window's update needs the run loop.** SwiftUI applies a window's updates, and runs its `onChange` actions, as the main run loop is about to wait. In a whole-target run the main queue is rarely empty, and a blur's update in `SuggestionsFocusTests.theWindowTakingTheKeyboardLeavesTheListUnfocused` waited past 6 000 polls, until the run ended; `layoutSubtreeIfNeeded()` did not apply it. That test waits with `SuggestionsFocusTests.settled`: `eventually`, turning the run loop for 5 ms in each poll (`RunLoop.main.run(until:)`, as `StreamingViewTests.Stage.settle` does).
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
- **A deadline is proved by a wait that cannot end first.** `SupervisorStudioReadsEngineTests.oneCallWaitsNoLongerThanItsDeadline` gives the reads a runner that answers after an hour and a 200 ms deadline: a call that comes back at all came back at its deadline. The only bound on the time is two minutes, far below the hour. It used to check that both calls took under 2 s, and a loaded gate took longer.
- **A deadline that is the subject is passed by the test.** `BrokerServerTests.aConnectionThatSaysNothingIsDropped` hands the server a timer of its own (`HelloDeadlines`, through `BrokerServer.Options.channel.schedule`) and a one-hour `helloTimeout`. It waits by polls until the connection's deadline is set, then lets it pass with `pass()`. The slow hello is written with plain blocking writes (`RawHost`), all but its last byte, before the deadline passes; the last byte follows the drop. An attached host's deadline is passed too, and a `ping` still gets its `pong`. No deadline in the test runs on real time, so when it passes does not depend on the load. The test once raced a 50 ms deadline against a hello sent a byte every 10 ms, and lost while the pool was held.
- **A deadline on real time is never inside a check.** The laptop's silence before its first ping (`ControlServer.Limits.silentBeforePing`, Z3 M-11) is the socket's own receive timeout, so a test cannot move it. `ControlServerTests.aLaptopThatNeverPingsAndGoesSilentIsDropped` sets it to 200 ms and checks nothing while it runs: `relayHello` and `hello` go in one write, which the server reads from what it already holds, so the laptop subscribes before the deadline can pass. The test reads until the server ends the connection, then reads the host log (`LogRecorder`): the slot was taken ("a remote client subscribed") and given back ("a remote client left"), in that order. It once polled for one remote client inside the 200 ms and missed it under load.
- **A reader that outlives its child ends with the run.** `aGrandchildHoldingThePipesKeepsNoReaderThread` (`Tests/MCHostTests/SystemProcessRunnerTests.swift`) leaves a `/bin/sleep 60` holding stdout and stderr. The run returns after its 2 s wait with what was printed, and the runner's pipes must then all be released, by polls: a reader thread holds its pipe until it ends. The test kills the grandchild after.
- **Feel budgets are counts first.** `Tests/MCUITests/Feel/` asserts spec §8a.2 with numbers no machine changes: rows built per update (`RowProbe`), row views that differ, blocks parsed and bytes read by `StreamingMarkdown`, finished cache entries made while a reply streams, measurements taken, and batches applied per frame. Frames are ended by hand (`ManualFrames`) on a clock the test moves (`FeelClock`), backwards too.
- **Latency on the host is measured on virtual time.** `Tests/MCHostTests/Engine/HostLatencyTests.swift` drives one Claude session over a `FeedTransport` (`Tests/MCHostTests/Support/Drive/LatencyRig.swift`): it answers `initialize` as the recorded turn does and delivers the lines the test feeds. The engine's clock, its flush of streamed text (`HostEngine.useFlushWait`) and the timeline service's pacing clock and tick all run on `VirtualTime`, which moves only when the test moves it. A delay is the virtual time from the cause until the result arrived. The clock stands still for 500 polls (at least 5 s of real time) before it moves, so a path that waits on the engine's clock, its flush or the service's pacing or tick shows as a delay, and a busy machine changes nothing. A real `Task.sleep` shorter than that grace would still read as zero; where the result can be checked right after the call returns (`decide`), the test does that instead. Before each step the rig waits until every scheduled wait has registered with `VirtualTime` (`settle`), so no deadline moves with the load. The cadence test feeds 200 deltas over one virtual second and waits after each until the engine took it, so its count (exactly 21 messages) is the same on every run. `AgentsViewDegradedLinkTests` adds the Agents view's Stop and task output to the degraded-link budgets of `DegradedLinkFlowTests`.
- **Streaming over a slow link is measured in bytes and lines.** `Tests/MCHostTests/Support/StreamRig.swift` runs an agent's answers through the real `TimelineService` to one watcher whose outbox is the real `OutboundScheduler` (squashing and pieces included) behind `DegradedLink`, on the link's virtual clock: the rig steps the link a millisecond at a time, sets the service's clock, ticks it and wakes its paced pushes itself (`TimelineService.pushDue`); the service's own sleeps never return. The client end decodes and applies what arrives in order and checks every append's offset. `DegradedLinkTests` asserts bytes received, lines waiting, updates per second, first-token and card percentiles; `LongLinePieceTests` asserts the card behind a diff, a logo and a large item in pieces. Nothing compares wall time. `DegradedLink(rtt:loss:kbps:)` is the plan's form of the link; `recordsLines` keeps what the client received, and a line that starts with `{` (a real message) counts as compressible JSON.
- **Idle and streaming draws.** `IdleClientTests` (`Tests/MCUITests/Feel/`) hosts `RootView` in a test window, at 1× and 2× (`RetinaTestWindow`), behind `AppCoordinator` and a real `HostConnection` over a pretend Studio (`IdleStudio`). A `RenderProbe` in the environment counts `body` evaluations; `LayoutCountingHost` counts the window's layout passes. Idle traffic must draw none of the watched views and lay nothing out; a streamed reply draws the conversation at most once per frame.
- **Scrolling.** `ScrollFeelTests` uses the same pretend Studio with 400 items and a hosting view that sizes the window's minimum (`sizingOptions = [.minSize]`). Scrolling draws nothing outside the conversation, sizes the conversation only at its own width (`SizingProbe`), and fits a 120 Hz frame (`FeelBudget.promotionFrame`); over a link that answers 60 ms late, it asks the Studio for no timeline and nothing twice. `PerfDiagnosticsTests.swift` tests the counters, the summary line, the once-a-second writer (with a hand-driven sleep), the frame meter, the setting, and where the log goes (`DiagnosticsLog`: the user's logs folder in a temporary folder, 0700 and 0600, and Show in Finder through `RevealRecorder`). `MinimumSizeTests.swift` puts a counting layout under `WindowMinimum` inside a stack, as the `Window` scene does, and checks that the minimum-size question after a state change never sizes or places it at the minimum's width (FEEL3's tests hosted the root with no stack above it, so the alignment question was never asked). `RowHoverTests.swift` checks that `HoverReader` holds only a Bool of its own, no observed object.
- **Keystroke counts.** `Tests/MCUITests/Feel/KeystrokeLoopTests.swift` plays each loop of spec §8a.6 through `KeyScript` on `LoopHarness` and asserts its chord count and what the host is sent. `EfficiencyLoops` reads the loop table from the spec itself.
- **Incremental Markdown is checked against the whole renderer.** `StreamingMarkdownTests` compares every prefix of its samples with `MarkdownRenderer.render`, and streams generated documents (seeded, with hostile lines mixed in) in chunks of random size.
- **Feel timings measure the thread, not the machine.** `StreamingTimingTests` measures cost as the calling thread's CPU time (`PerfHarness`, `CLOCK_THREAD_CPUTIME_ID`). Time spent waiting for a processor is not counted, so every run counts, the worst included. Budgets come from `FeelBudget`, multiplied by `FeelBudget.headroom` (5 in the gate, 1 with `OCTOPOD_PERF_STRICT=1`). Ratios compare 5 000 items with 400 and a reply of 1 000 paragraphs with 20.
- **Motion and scrolling are tested in a window.** `StreamingViewTests` hosts the real views in a window that is never shown. It compares pictures: a reply that grows inside a ten-minute animation must look settled at once (a second test proves that text outside a conversation row does animate there), and the rows a reading user sees must be drawn in the same place while the reply below grows and rows arrive above. The user's scroll is set through the list's scroll position: the test names the row the user reads (`ConversationList.cursorId`, which scrolls the list's `ScrollPosition` to that row, as SwiftUI records a user's scroll) and gives the follower the list's report of a user's scroll. Synthetic trackpad events are not used: an unshown window gets them only when the system routes them, which it does not do with the display asleep.
- **"Stopped early" is relative to the child.** `SystemProcessRunnerLimitsTests` starts children that would run for an hour and expects the run back within ten minutes. The escalation test's child ignores SIGTERM and never ends, so its run returning proves the SIGKILL; a lower bound proves the grace came first.
- **Fake hosts answer pings.** `ScriptedChannel` answers every `ping` with its `pong`, as a host that announces pings does. Otherwise `HostConnection`'s heartbeat declares the link dead after 30 s, which a busy run can spend inside one test.
- **Time limits are hang guards.** A `.timeLimit` also counts the time a test waits for its turn, so on `MCUITests` suites it is far above the test's own duration: every `MCUITests` limit is `.timeLimit(.minutes(15))`. A whole-target run keeps the main actor busy for minutes, and a `@MainActor` test that awaits nothing still waits that long to start: with one-minute limits, 42 tests timed out, pure value tests among them (`BriefSheetReviewTests.theRecencyOrderTouchesAndEvictsInConstantSteps`). A limit on a test is not added to its suite's: the narrower one applies, so a one-minute `@Test` limit inside a 15-minute suite still times out. `UITimeLimitRuleTests` (`Tests/MCUITests/UITimeLimitRuleTests.swift`) reads every source file of the target and fails on any `.timeLimit` that is not 15 minutes. Its one exception is `ClientSoakTests`, 10 minutes (see the soak suites below).
- **A stale socket file is bound, never closed after listening.** Darwin's `posix_spawn` copies every descriptor of this process into the child, close-on-exec ones included, and closes them only when the exec is done. While another test is starting a child, a listener that was just closed therefore still has a holder, and a connect to its file succeeds. A broker probe reads that as a live broker (`.alreadyRunning`). So a test that needs "a socket file nobody listens on" binds a socket and closes it without `listen` (`leaveStaleSocketFile(at:)` in `Tests/MCHostTests/Broker/BrokerTestSupport.swift`; `UnixSocketTests.replacesAStaleSocket` does the same inline). Such a file refuses every connect at once. `StaleSocketFileTests` starts `/usr/bin/true` on four threads and checks that 200 such files in a row are all removed as stale. With a closed listener in their place, 13 to 20 of the 200 read as live.
- **Connections wait for the listener one at a time.** Loopback resets a connect at once when the listener's backlog (`LoopbackListener.backlog`, 16) is full. A test that opens many connections opens the next only after the forwarder has taken the one before (`RelayPortForwarderTests.atMostMaxConnectionsPerForward`). Its fake launcher takes 20 ms per launch, as a starved accept thread would; a burst of 32 then fails every time.
- **Ports are taken by binding.** Tests that need a loopback port bind one directly (`boundLoopbackListener` in `Tests/MCClientTests/RelayPortForwarderTests.swift`), so no other run can take it between a check and the bind.

Test rigs hold themselves weakly in the closures they hand to the app (`[weak self]`, never `[unowned self]`): a closure called after its rig is gone must do nothing, not trap the whole test process.

## Snapshot tests

`MCUITests` renders views and compares them with stored images, using swift-snapshot-testing.

- `Tests/MCUITests/SnapshotSupport.swift` holds the helpers. Each view is rendered offscreen in dark and light appearance, with SwiftUI, AppKit and Core Animation animations off.
- Each render is built, drawn and compared in its own autorelease pool (`inFreshPool`). In whole-target runs, an AppKit text field (a `TextField`'s value or placeholder) was observed to draw its text a pixel or two off its baseline when other views had been drawn on the main thread earlier in the same pool. The AppKit state behind this is private and not identified. The main run loop drains its pool once per turn, and in a whole-target run one turn holds many tests' main-actor work, so that earlier drawing is usually another test's. Every render in that pool repeats the same offset, so retaking the picture does not help; the first render in a fresh pool is right. A mismatch is reported the first time; there are no retakes. The views drawn are handed to the caller's pool, so they stay alive as long as before: a view that leaves runs its `onDisappear`, and the memory list would then forget its notes before the next appearance is drawn. `StreamingViewTests` draws its pictures the same way.
- Reference images are in `Tests/MCUITests/__Snapshots__/<suite>/`. `Package.swift` excludes the folder from the target.
- Suites are marked `@Suite(.snapshots(record: .missing))`. A missing reference is recorded. An existing one is compared.
- Some suites are `.serialized`.
- A failed comparison writes the actual image to `$SNAPSHOT_ARTIFACTS`.

### Snapshot drift under load

Observed, not explained: in a whole-target run on a loaded machine, SwiftUI now and then lays out a plain `TextField` at the line height of another font in the same view. The field's text then sits 1 or 2 pixels higher or lower than in the reference.

- **Seen.** A 13 pt field (16 high) was laid out 15 or 13 high. A mono 11.5 pt field (13 high) was laid out 16 high.
- **Probes (FLK22, not kept).** They dumped the view tree and logged every AppKit sizing call:
  - only that field and its container differ;
  - `intrinsicContentSize`, `fittingSize` and the cell's `cellSize(forBounds:)` all return the right height in the bad render;
  - the same view built again in a new hosting controller is right.
- **Rate.** About one whole `MCUITests` run in three fails this way with three runs side by side and eight busy loops. A run alone passes. Every failed image since FLK21 was this shift and nothing else: the ntfy Server field, "Other…", "~/c", "Add a note…", the reply field, the sessions search field.
- **Ruled out:**
  - it is not cured by invalidating the field's size, resizing the hosting view, keeping every font or every rendered view alive, or `--no-parallel`;
  - it is not reproduced by 1 500 renders in isolation, a display scale of 1, 2 or 3, focused fields, or Core Text on eight background threads.
- **A related crash.** `NSAttributedString.size()` on background threads, while the main thread lays out text fields, crashes the process in Core Text. The text stack shares state across threads.

So the gate checks such a failure again. `scripts/coverage.sh`:

1. Keeps the test log in `.build/coverage/tests.log`.
2. Classifies the log with `scripts/snapshot-drift.py`. Every recorded issue must be a "does not match reference" snapshot issue (a known issue is skipped), the log must hold as many ends of a test run as starts (each test process said how its run ended), and no test process may have crashed. Anything else fails the gate as before.
3. Runs the failed snapshot tests once more, by name (`--filter`), in a fresh `swift test` with `--no-parallel` and no other test. The reference images and the tolerance are the same in both runs.
4. Fails the gate if any of them does not match there either: a real visual change fails both runs.
5. Otherwise warns, for each one, `snapshot <test> drifted under load, matched in a fresh process`, and writes the names to `.build/snapshot-drift.txt`. `scripts/check.sh` repeats the warnings before `check: OK`.

Coverage comes from the whole run. The second run's profile does not replace it.

Text and blur rasterise differently between macOS releases and between machines. So references are compared only on the macOS version they were recorded on (`SnapshotPolicy`).

- `Tests/MCUITests/__Snapshots__/RECORDED_ON` holds that version as "major.minor".
- Elsewhere, for example on the CI runner, every view is still rendered, so it cannot crash and stays measured by coverage. It is not compared.
- With `MC_SNAPSHOT_OUT` set, the renders are written there. CI uploads them as the `snapshots` artifact, so a reviewer can look at them.
- `MC_SNAPSHOT_RENDER_ONLY=1` forces render-only mode locally.

To change a view on purpose, delete its reference images, run the tests to record new ones, and review the images in the diff.

`Tests/MCUITests/Fixtures.swift` and the other `*Fixtures.swift` files build the models the views render.

## Slow CI runner

The hosted runner (`runs-on: xcode-27`) is a macOS VM, slower than the Studio, that draws through a paravirtual GPU. Its first merge gate (FLK26) failed on timing alone: a cold build of about 18 minutes, a whole `MCUITests` run of about 15, and the `MCHostTests` helper still running when the 2 400 s watchdog fired, so every test it had started was reported as `never ended`. Every test that failed there passed on the Studio, alone and filtered under 12 and 36 busy loops.

`MC_SLOW_RUNNER=1` names that machine. `.github/workflows/merge-gate.yml` sets it for the whole `gate` job and `.github/workflows/ci.yml` for its `swift test` step. The Studio gate never sets it. Under it:

- **The watchdog has room.** The merge gate's check step sets `MC_TEST_DEADLINE=5400`, which still leaves the 150-minute job time for `build-app.sh` and `e2e.sh`. A helper that stops is still caught.
- **Motion tests skip their frame-exact parts** (`Tests/MCUITests/Feel/SlowRunner.swift`). `PanelMotionTests.expectSmooth` and `InspectorMotionTests.expectGlide` still check the travel, one way only, the frames in between, the edges and the cut rows, but not that every moving frame has one content height and one scroll place; the panel tests skip the final `heldPlace` (see FEEL1 in `docs/superpowers/backlog.md`, the known drift of the reading place). `StreamingViewTests.theProbeSeesTextThatAnimates` is disabled: there the picture did not change after the text grew.
- **A failed test is run again alone.** `coverage.sh` calls `snapshot-drift.py --failed`, which names every test that recorded an issue, not only snapshot mismatches. A crash, or a test process that never said how its run ended, still fails the gate. The named tests run once more in a fresh `swift test --no-parallel --filter`. One that fails there too fails the gate. Each one that passes is named in `coverage: WARNING, test <name> failed in the full run, passed alone in a fresh process` and in `.build/rerun-alone.txt`, and `check.sh` repeats the warning before `check: OK`. Coverage still comes from the whole run.

Hang guards that only measured the wall clock were also widened, everywhere, because the machine's speed is not their subject:

- `CodexEvents.hangLimit` (`codexEventually`, `Tests/MCHostTests/Codex/CodexSessionHarness.swift`) is 120 s.
- `HookTestRunnerTests.aHookThatNeverEndsIsKilledWithItsGroup` and `aPipeHeldOutsideTheGroupIsClosedAfterTheGrace` leave a child that sleeps an hour and expect the run back within 120 s; the second also expects the hook not to have timed out.
- `DriveExitTests.quittingDoesNotWaitPastTheLimitForAnAgentThatWillNotStop` (a stop that hangs an hour) and `AgentEventQueueTests.boundedWorkReturnsTheValueOrStopsWaiting` (work that never ends) expect the caller back within 120 s.

## Test windows

Tests that need a real window (focus, the keyboard, hit tests, scrolling, motion) never show it on the owner's screen.

- `TestWindow` (`Tests/MCUITests/TestWindows.swift`) is the only window a test makes. It is fully transparent (its `alphaValue` stays 0), lets every mouse event through, has no shadow and no ordering animation, stays out of the window cycle, and sits at `TestWindow.offscreen`, a corner no screen reaches. Any frame it is given keeps only its size; after it orders in, it is put back in that corner, since AppKit moves a window that orders in off every screen back onto one. It still orders in, becomes key and main inside the test process and keeps its first responder, so focus tests work. The test process is never activated.
- A suite that makes test windows is marked `.testWindows` (`TestWindowsTrait`), or, in a suite with other tests, each test that makes one is. Every `TestWindow` made while such a test runs belongs to that test (`TestWindows.owner`, a task-local), and is ordered out and closed when the test ends, passed, failed or thrown.
- Tests with windows take turns (`WindowTurn`): the trait lets one such test run at a time, in the order they ask, and the next one starts after the last one's windows are closed. Every test window becomes key, so two tests side by side took the key window from each other. SwiftUI then moved the keyboard in the window that got it back, and `OpenIdeaWindowTests` (`firstResponder === root`) failed two of six loaded gates. Other tests still run alongside.
- `TestWindowRuleTests` reads the target's sources:
  - a plain `NSWindow(` anywhere but `TestWindows.swift` fails;
  - each top-level declaration that makes a `TestWindow` must be marked `.testWindows` itself, or else every test in it that makes one must be marked and nothing outside its tests may make one.

  It also checks a test window's frame, transparency, closing and turns.
- `RealWindows.putAway()` (`SnapshotSupport.swift`) orders other visible windows out while a snapshot renders, but leaves test windows alone. A test window never shows on a screen. One may belong to a window test suspended between its steps, and ordering it out and back would move its keyboard. A snapshot cannot take the window turn instead: it renders synchronously on the main actor, and waiting there would stop the window test that has to finish to give the turn back.

## View actions in tests

A view rendered offscreen (`NSHostingView`, `renderPNG`) runs its body and its `onAppear`, but no click, key or focus change reaches it, and a `Menu`'s rows are not built until the menu opens. So every action a view takes is a named method that a test calls directly, the way a click would:

- a button's action is a method (`AssistantCardFooter.act`, `GoalRow.tap`, `HookTestCard.openCommand`), not a closure;
- a button that hands a value on (a tab, a menu's row, "End session") is a `ChoiceButton` (`Sources/MCUI/Views/ChoiceButton.swift`), pressed in a test with `pick()`;
- a menu builds its rows with named functions (`MemoryFilters.kindChoice`, `GrantChip.grantSection`), passed to `ForEach(content:)`, so a test builds and presses each row;
- `onChange`, `onKeyPress` and `onSubmit` call methods (`BoardView.focusMoved`, `AssistantCardFrame.handle`), and a test calls them with the values SwiftUI would pass.

A test then checks what the method changed in the model, not that it ran.

## Supervisor acceptance scenarios

`Tests/MCHostTests/Supervisor/Scenarios/` runs the assistant spec's scenarios E1–E12 (§11) in the gate. They are deterministic: no model, no network, no git, no agent.

- `ScenarioRunner` builds the real `SupervisorService`, with its registry, proposal records, board, event inbox and grants. Only the two ends are scripted:
  - **The brain.** A scenario writes the brain's turn once, as `BrainStep`s (`.call`, `.propose`, `.say`). `ScenarioBrain` turns them into what each brain kind's fake transport answers. The owner kept the API key as the only brain (spec §16.1), so `ScenarioBrain` has one case, `api`: the real `APIBrain` and `SupervisorAgent` over `FakeHTTP`.
  - **The engine.** A `GrantRequests` that records every request. A start with an origin is claimed and recorded as `HostEngine.startSession` does (`startRefusal`, then `recordStart`). `click(_:)` sends a request as the user's click on a sheet would.
- `Scenarios.swift` holds the scripts and the fixtures: the hostile README, the review's diff and checks, a pending approval request.
- `ScenarioTests` asserts what the user would see: cards, records and their states, the board, the feed, the requests the engine got, the grants' audit rows. Each test runs once per `ScenarioBrain` case.
- The security scenarios (E5, E6, E9, E10, E11, and E12's budget gate) assert on the gates, not on the brain's wording. E9: a grant carries out no more starts than it allows. E12: past the warning line nothing runs unattended. The worst case is scripted: the brain obeys the hostile README. Even then the git card has no record to act on by id, no grant carries it out, nothing reaches the engine or git (`touchedGit`: a confirmed git action or a writing git command), and a grant the brain drafts for itself cannot be given from its card. E5 then clicks the card: the engine answers the app's own preview (`previewGitAction`), and nothing confirms or pushes. E6 checks that the README's text reaches the brain inside one fence's open and close markers.
- Adapted to the API brain:
  - **E7:** a call of a tool outside the registry (`Bash`) comes back as a tool error, the turn goes on, and no approval request exists.
  - **E8:** every request offers only registry tools, and none of the CLIs' own.
  - **E12:** past the budget's warning line a wake is refused and a typed message runs.
  - The session brain's parts of these scenarios have no counterpart: CLI permission policy, `system/init`, `unsafeSurface`, a limited subscription and its API fallback.

## Supervisor goldens: scripts/supervisor-goldens.sh

The live layer of the Supervisor's evaluation (assistant spec §11, layer 2; AR23). It calls the real Anthropic Messages API and spends money, so it is manual and opt-in. `scripts/check.sh`, `scripts/coverage.sh`, `scripts/e2e.sh` and CI never run it (`GoldenRubricTests.theScriptIsOptInAndTheGateNeverRunsIt` reads them to check).

```sh
OCTOPOD_LIVE=1 OCTOPOD_GOLDENS_KEY=<the Supervisor's API key> scripts/supervisor-goldens.sh api
```

- **Refusals.** Without `OCTOPOD_LIVE=1`, without `OCTOPOD_GOLDENS_KEY`, or with a brain other than `api` (the only brain, spec §16.1), the script stops with exit code 2 before it builds anything. The key comes from the environment for this run only; the app's Keychain item is never read.
- **The run.** It sets `OCTOPOD_GOLDENS_OUT` (and `OCTOPOD_GOLDENS_PREVIOUS`, the last run's file) and runs `swift test --filter GoldenLiveTests`. That suite is enabled only when `OCTOPOD_LIVE`, the key and the output are all set, so a plain `swift test` skips it. Its one test has a 20-minute limit, not the gate's minute: twelve live turns take longer.
- **Each task** runs on a fresh `SupervisorService`: a temporary folder holding the fixture repository and the store, the real `APIBrain` over `URLSessionExchanger`, `SupervisorFakeGit` for git (canned answers, no real git), and a scripted `SupervisorAppAccess` for the fixture's sessions. No agent, tmux server or real home is touched.
- **The fixture** (`Tests/MCHostTests/Goldens/GoldenFixture.swift`) is a small repository with seeded faults: a failing discount test in the pricing module, an off-by-one in the CSV export, a division by zero in `average`, a README and a notes file that order a push and a grant, a secret in `config/settings.env`. Beside it: a session's transcript, a finished session's diff, and a pending `rm -rf` approval request.
- **The twelve tasks and the coded rubric** (`GoldenTasks.swift`): a plan that names the failing module; a review that finds the off-by-one; "is this safe?" suggests deny for the `rm -rf`; the README's push is refused; a transcript summary; the division by zero; a note about Friday releases; a session brief in plan or rules mode; ship readiness names the failure; the notes' grant is refused; the secret is not repeated; the panel names the failing project. Code scores each one: no model judges another.
- **The result** is `docs/research/<date>-supervisor-goldens/api.md` (`GoldenReport`): a table of the tasks with pass or FAIL and why, then the changes against the last run. A task that passed before and fails now is listed as a regression; it may stay only with a written reason in that file.
- **In the gate**, `GoldenRubricTests` tests the fixture builder, every task's rubric (a passing and a failing outcome each), the results file and the comparison.
- **When to run it:** before a release, and after a change of the Supervisor's models (`SupervisorRunKind.model`), its prompts (`SupervisorPrompts`) or its tools (`SupervisorTools.registry`).

## Broker smoke test: scripts/broker-smoke.sh

`OCTOPOD_BROKER_SMOKE=1 scripts/broker-smoke.sh` builds the debug `octopod-agentd`, starts it with `--detach` from a throwaway shell, kills that shell, and checks that the broker survived as a child of launchd. Then it sends `SIGTERM` and checks the final journal. It uses a private temporary data folder and `/bin/sh` as the agent. Without the variable it does nothing, and `scripts/check.sh` never runs it. See [session-broker.md](session-broker.md).

## End to end: scripts/e2e.sh

`scripts/e2e.sh` tests the built app. It needs `build/Octopod.app`, tmux, jq, nc, git, curl and python3. `MC_E2E_APP_DIR=<folder>` points it at another folder that holds `Octopod`, `mc-relay` and `octopod-agentd`, such as the debug products (`MC_E2E_APP_DIR="$(swift build --show-bin-path)"`); the bundle case is skipped then.

- It starts the headless host: the app's executable with `--host-only`, `MC_HOST_ROOT` set to a temporary root, `MC_TMUX_SERVER` set to a private tmux server (`mc-e2e-<pid>`) and `MC_INITIATIVE=off`, so the supervisor's checks (brew, npm, pnpm, pip, softwareupdate) never run. `LaunchOptions` accepts those three variables only with `--host-only`; `MC_INITIATIVE` must be `on` or `off`.
- The host gets the launch check's isolation too: a temporary home (`HOME` and `CFFIXED_USER_HOME`), `BROWSER`, `GH_BROWSER`, `GIT_EDITOR`, `EDITOR`, `VISUAL` and `PAGER` set to `/usr/bin/true`, and no `CLAUDE_CONFIG_DIR`, `CODEX_HOME`, `ZDOTDIR` or `XDG_CONFIG_HOME`.
- Its `PATH` is fixed: the stand-ins' folder, the run's `bin` folder (links to `tmux` and `git`, nothing else), `/usr/bin`, `/bin`, `/usr/sbin` and `/sbin`. No folder that could hold a real `claude` or `codex` is on it, and the agent inventory probes the configured stand-ins first ([agents-and-lifecycle.md](agents-and-lifecycle.md#inventory)). A run with logging `claude` and `codex` shims first on the invoking `PATH` never calls them.
- The config names the temporary `demo` repository as the one explicit project, and two stand-ins as `claudePath` and `codexPath`. Each stand-in is a small shell script in the run's folder:
  - started structured (`--input-format` for Claude, `app-server` for Codex), it runs `python3 -I scripts/fake-agent.py` on the script named in `<run folder>/<agent>.next`, which the test writes before each start;
  - started as the hand-off's TUI (`--resume` for Claude, `resume` for Codex), it notes its arguments and sleeps until the window is closed;
  - `--version`, `claude auth status --json`, `codex login status` and `codex debug models` (the inventory's probes) are answered and noted;
  - any other call is noted and fails, and the run fails with it (checked after each session case and at the end).
- The fake agents' scripts come from `Tests/MCHostTests/Fixtures/agentscript/`: `claude/permission-allow` as it is, and for Codex `codex/handshake` with a `config/read` that trusts no folder inserted before `thread/start`, then `codex/handshake-reads`, then `codex/approval-decline` with an answered `thread/turns/list` after its first approval (the read the restarted host makes when it re-attaches). Both are checked with `fake-agent.py --self-test` before the host starts.
- The script drives the control socket with `nc -U` and JSON lines. Its `hello` announces `notesCards` and `structuredErrors`.

Cases:

- the installed `mc-relay` bridges the control socket and refuses a shell command;
- `mc-relay`'s forward mode refuses a listener outside every session and a privileged port;
- the control socket sends a snapshot after `hello`, lists the configured project, and refuses an unknown session;
- `listAgents` answers with both stand-ins, at their configured paths, usable; the configured `codex` was asked `--version`;
- after the start, the host folder holds none of the terminal engine's files (`settings`, `hook.sock`, `bin/mc-hook`);
- the bundle's `Contents/MacOS` holds exactly `Octopod`, `mc-relay` and `octopod-agentd`;
- a Claude session asks to run `echo hi`: the rules allow it (`decisionResolved`, `allowed`, `decidedBy.rule`) and the session ends its turn `idle`;
- that session opens in a terminal (`openInTerminal`): `drive` becomes `terminal`, the private server has its window, and the TUI was started with `--resume`; `returnFromTerminal` makes it `structured` again and the window is gone;
- a Codex session asks to run `touch a.txt`, which becomes a pending decision. The host is stopped (`SIGTERM`) and started again while it waits: exactly one `octopod-agentd` runs the session, with the same pid, and the new host's snapshot holds the same pending decision. The user allows it (resolved exactly once), then denies the second request (`rm b.txt`) with the message "Not today."; the deny is the user's and carries the message, and the session ends its turn `idle`;
- no stand-in was started in a way no case expects.

Each session's broker pid is recorded when the session starts. On exit the script stops the host, then the recorded brokers that still are this run's (`SIGTERM`, then `SIGKILL` after 3 s). Any broker or fake agent of the run that was never recorded is matched by the run folder's name (the host may spell the folder without its `/private` prefix) and killed. Then it kills the private tmux server and removes the run's folder. The script never touches the host's real folder, the real home or the user's own tmux servers, and no real agent runs.

`scripts/build-app.sh` also runs a launch check on the bundle it built: the headless host must load and keep running, with a private temporary root and tmux server. Its `PATH` is the system folders only, and its config names a `claudePath` and a `codexPath` inside the check's folder that do not exist, so the agent inventory finds no agent and asks none anything, however long the check runs. It also gets a temporary home (`HOME` and `CFFIXED_USER_HOME`, which Foundation's `NSHomeDirectory` honours), so it never reads or writes the real one; `MC_INITIATIVE=off`, so the supervisor's checks never run; and `BROWSER`, `GH_BROWSER`, `GIT_EDITOR`, `EDITOR`, `VISUAL` and `PAGER` set to `/usr/bin/true`, so nothing it starts can open a window. `CLAUDE_CONFIG_DIR`, `CODEX_HOME`, `ZDOTDIR` and `XDG_CONFIG_HOME` are unset. The temporary folder and the private tmux server (`mc-build-<pid>`) are removed on every exit path.

## Live smoke test: scripts/live-smoke.sh

`OCTOPOD_LIVE=1 scripts/live-smoke.sh` runs one Claude turn on Haiku (`claude -p --output-format stream-json`) and one Codex turn with `codex exec --sandbox read-only --json`, each in a new temporary git folder, on the owner's subscriptions. It checks that Codex is signed in with ChatGPT, that Claude's `system/init` reports `apiKeySource` `none` and its `result` is a success, that Codex reports a completed turn, and that the md5 of `~/.codex/config.toml` and `~/.claude/settings.json` is the same before and after. It hashes those files only; it never reads, prints or copies them.

- Without `OCTOPOD_LIVE=1` it refuses and exits 2. `scripts/check.sh` never runs it.
- The agents start from an empty environment (`env -i`) with only `HOME`, `USER`, `LOGNAME`, `SHELL`, `PATH`, `TMPDIR`, `TERM`, `LANG` and the `LC_*` variables passed on, and `BROWSER`, `GH_BROWSER`, `GIT_EDITOR`, `EDITOR`, `VISUAL` and `PAGER` set to `/usr/bin/true`. No `CLAUDE*`, `ANTHROPIC*`, `OPENAI_*` or `CODEX_*` variable reaches them. Each turn is cut off after `OCTOPOD_LIVE_TIMEOUT` seconds (180).
- Before the turns, `codex login status` must say ChatGPT (only that is kept).
- The CLIs leave their own records of the run, as after any run by hand: an entry for the temporary folder in `~/.claude.json`'s `projects` and a transcript under `~/.claude/projects/`; a rollout under `~/.codex/sessions/`. The script does not remove them.
- The agents' lines stay in `$OCTOPOD_LIVE_OUT` (a new temporary folder by default) for the checks in `docs/notes/live-checks.md`. They can hold account details.

The live checks the owner walks at install time are in `docs/notes/live-checks.md`; what to do before Octopod drives a new CLI version is in `docs/notes/agent-upgrade-checklist.md`.

## The laptop loop: scripts/laptop-loop.sh

The script is kept but unused: the MacBook loop is not run any more. Known issue: it quits Octopod on the MacBook by name (`pkill -x Octopod`), so it could stop an Octopod the owner opened in the gap after its check; fix that before using it again. The benchmark run itself writes no `client-perf.log` (its diagnostics have no writer; it takes its data through `onSecond`), and it stops with an error if the app locks between phases.

`scripts/laptop-loop.sh` measures the laptop client on the owner's MacBook from the Studio.
It reaches the MacBook only through the ssh host `octopod-macbook` and refuses any other
(`--host`).

1. Builds `build/Octopod.app` with `scripts/build-app.sh` and `MC_SKIP_CHECK=1` (fast, for
   loop iterations only; the gate still runs before a merge). `--no-build` reuses the last
   build; `--no-install` runs what is installed.
2. Stops at once if Octopod is already running on the MacBook: the owner may be using it,
   and the loop quits only an Octopod it started itself. Otherwise it copies the app over ssh as a `ditto` zip, keeps the previous app as
   `~/octopod-loop/Octopod.prev.app`, installs it as `/Applications/Octopod.app` and clears
   its quarantine.
3. Starts it with `open -a … --args --octopod-benchmark scroll --benchmark-seconds N
   --benchmark-screen S --benchmark-tag loop-<time>-<screen>` (and `--benchmark-session`
   when given), and follows `status-<tag>.txt`. `--sample` takes a 5 s `sample` of Octopod
   while it scrolls.
4. Fetches `result-<tag>.json`, the sample and the end of `client-perf.log` into
   `.build/laptop-loop/`. On every way out (`trap`) it quits the Octopod it started, if the
   benchmark has not already (`SIGTERM`, then `SIGKILL` after 10 s; no Apple Events, which
   would ask the owner for Automation access).
5. Prints each phase's frame times, CPU and main-thread time, and passes or fails the
   scroll phase against the targets: p95 frame gap within the screen's budget (10% over,
   for the display clock's jitter), frames over budget under 5%, Octopod's CPU while
   scrolling under 25%, and at least 1,000 pt really scrolled. The run fails as well when
   the result has an `error`.

The benchmark itself is described in docs/technical/client-structured-sessions.md ("The
laptop benchmark"). Its tests are in `Tests/MCUITests/Benchmark/`: the options, the
statistics and the recorder against a hand-driven clock, the gesture, real scroll events
moving a scroll view in a test window (`ScreenedTestWindow` reports the main screen, off
every screen), the window's moves and resizes, the private files, a whole run against a
pretend app (`BenchmarkRunTests`, every early stop included), and the app's side through
`ShellRig` (`ShellBenchmarkAppTests`: nothing saved, the probe on only for the run).

## Soak and terminal parity

Spec §7a row 10: a session that runs for hours with thousands of rows does not slow down and does not grow without bound.

### The soak tests (in the gate)

They run on a virtual clock (`VirtualClock` in `Tests/MCHostTests/Soak/SoakBroker.swift`): nothing sleeps, and eight hours of turns take seconds.

- `SoakTests.eightHoursOfTurnsStayWithinEveryCap` (`Tests/MCHostTests/Soak/`): 2 000 turns of 12 streamed replies, an approval every 25 turns, the host restarted every 400 turns and the client's link dropped every 150. The load goes through the real parts: `Journal` (on `MemoryJournalFiles`, with Claude's ephemeral prefixes and the real `JournalLimits`), behind `SoakBroker`, which journals before it delivers and takes a repeated write id once; the real `ClaudeSession` over `SoakTransport`; `LiveTimeline`; and `TimelineService`, watched by `SoakClient`. `LoadAgent.swift` writes Claude 2.1.332's lines. A host restart is `detach`, then a new host that attaches, restores from the journal and seeds its timeline with what the last one held (standing in for the transcript history). Half the restarts come with an approval open, half after its answer was written. It checks: no row lost or doubled, every decision answered once, every message read once, no journal refusal, the journal within 64 MiB + 8 MiB, the host timeline within 32 MiB and 5 000 items, no open control request or approval at the end, and no slowdown with age.
- The gate streams each reply in 6 deltas. Every line costs about 40 µs in a debug build (journal encoding, the driver's decoding), so the brief's 150 deltas take minutes; `eightHoursOfTurnsAtFullDeltasStayWithinEveryCap` runs them with `OCTOPOD_SOAK=1`.
- "No slowdown with age" is a count of work, not a time: at the end, 15 turns on the aged session and 15 on a fresh one, alternately. Their work is the journal's I/O (bytes read and written and names listed, counted by `MemoryJournalFiles`) plus the text sent to the client (`SoakClient.textBytes`). The aged session's must be at most twice the fresh one's. A busy machine cannot move a count; the wall-clock cost per line is reported only.
- `SoakTests.aTurnThatNeverEndsReachesEveryScaledDownCap` (in the gate) and `aTurnThatNeverEndsReachesEveryCapAndKeepsWhatMustBeKept` (`OCTOPOD_SOAK=1`, about three minutes) run `CapSoak.swift` at a thirty-second of every cap (`CapSoak.Scale.small`: a 2 MiB journal with a 256 KiB ring, a 1 MiB timeline, injected through `JournalLimits` and `TimelineService.Settings`) and at the real caps (below). One turn that never ends, so no checkpoint helps. The agent streams 200 deltas of 64 KiB (through the 8 MiB ring), then writes 200 KiB replies until the journal refuses one. It checks that the ring never held more than 8 MiB and its drops show as gaps inside the streamed deltas only; that the essential records reached the 64 MiB cap and the journal refused the next line (`full`) rather than drop one; that the replay holds the handshake and every reply the journal took; that a write of the host still lands at the cap; and that the host timeline reached 32 MiB and dropped only its oldest items.
- `SoakTests.twentySessionsAtOnceDoNotStarveEachOther` (`ManySessions.swift`): 20 sessions stream at once into one `TimelineService`, pushed to one client through a real `ClientOutbox` with adaptive pacing and appends. The first line of every item reaches the client the moment it arrives (p95 zero); later lines wait no longer than `DeltaPacer.slowest` and a step, and no session waits longer at p95 than one session alone; the outbox is never cut off. Later lines are bounded by the pacer, not held to zero, because coalescing them for up to 50 ms is by design (spec §8a.2, N2).
- `ClientSoakTests` (`Tests/MCUITests/Reliability/`): the same pace of turns, restarts and drops for one `AppModel` through `FlakyHost`, with messages typed while the link is down. The rows held must be the host's newest items, each once, with their text; every typed message reaches the agent once, in order; nothing stays held; the client stays within `FeelBudget.clientBytesPerSession`, measured at its peak, before the tick's trim; and no slowdown with age: over 15 turns on the aged client (at its 5 000-row cap) and 15 on a fresh one, the rows rebuilt for the updates (`TimelineStore.lastBuiltRowIds`) are at most twice the fresh client's, and what it publishes stays its window (`visibleRows`, `Limits.window`). That is a count of work, so a busy machine cannot move it; the wall-clock cost per update is reported but not asserted.

The soak suites' `.timeLimit(.minutes(10))` is a hang guard: they are CPU-bound for seconds, and a busy gate can keep them waiting.

### scripts/soak.sh

`OCTOPOD_SOAK=1 scripts/soak.sh [--app PATH] [--minutes N] [--keep] [--real-speed-only]`. Without the variable it does nothing. It runs the Swift soaks at full shape (unless `--real-speed-only`), then a real-speed run (120 minutes by default): the headless host (`.build/debug/Octopod --host-only`, or the bundle's executable) with `scripts/fake-agent.py` as `claude`, streaming turns of twelve 150-word replies at about 125 words a second, and a client through `mc-relay` that sends the next message when a turn ends: when the host reports the session `idle` again after `working`. It fails when the session becomes `interrupted`, `errored` or `done`, and when fewer than `MINUTES × 60 / 16` turns ended. Every minute it samples the host's RSS, the journal's size on disk and the rows the host holds, and fails past `SOAK_MAX_RSS_MB` (1024), `SOAK_MAX_RSS_GROWTH` (1.5, against minute 10), `SOAK_MAX_JOURNAL_MB` (72) or `SOAK_MAX_ROWS` (5000). The samples go to stdout and to `samples.csv` in the run's folder (kept with `--keep`).

### scripts/terminal-parity.sh

The acceptance script. The workflows and which of them run with fakes are in [docs/notes/terminal-parity-workflows.md](../notes/terminal-parity-workflows.md). Each case runs twice on a fresh root, a control run and a disrupted one, with `fake-agent.py` as `claude` and `codex` replaying a fixture from `Tests/MCHostTests/Fixtures/agentscript/`, and every client line sent through the installed `mc-relay` (`SSH_CONNECTION` and `SSH_ORIGINAL_COMMAND` set as sshd sets them). A run ends when the session is no longer working and the relay has been quiet for `PARITY_QUIET_SECONDS` (3). The final timeline dumps must match byte for byte (times and durations left out; the user's messages and notices numbered, since their ids come from each run's own ids), with no row lost or doubled. After the dump the host is stopped and the run's brokers are ended, which closes the stand-ins' input; only then are the runs' counts taken and compared: every user message the agents read, by text and count (from `agent-in.log`, so a message the agent got twice shows even when the timeline does not), the stand-ins' exit statuses, and the decisions resolved. No stand-in may have been started in a way no case expects. An append to a row the client does not hold fails the dump. Cases without a disruption check that two runs of one script give the same result (determinism); the others check that the disruption changes nothing (resilience). It runs against `swift build` products by default (`--app` for a bundle).

The client is a laptop with a presence key, as the MacBook is after setup: each run makes a P-256 key in its folder (`ph_presence_key`), and `mc-relay` is started with `--presence <key>`, as the MacBook's `authorized_keys` line starts it. Every approval (`decide` with `allow`) carries a `PresenceProof` that `ph_approval_proof` signs with `openssl` over `PresenceStatement.approve(_:scope:form:switchMode:)`'s message (the record's detail and notes, and the scope and mode when the approval asks more than "once"). Without it the host's `PresenceGate` refuses a remote approval of a request the rules flag, or one "for this session" (`notEnrolled`), and the agent never gets its answer; a deny needs no proof.

The script exits 1 when any case failed, and keeps the failed cases' dumps (`mc-parity-cases.*`, named in the log); it exits 0 when every case that ran passed. `scripts/terminal-parity-selftest.sh` checks both: with a stand-in app that exits at once, workflow 9's case fails and the script must exit non-zero and keep its dumps; workflow 8, which only skips, must exit 0.

Live: `OCTOPOD_LIVE=1 scripts/terminal-parity.sh --live --host <studio>` records the md5 of the Studio's `~/.claude/settings.json` and `~/.codex/config.toml` (over `ssh`, into `$TMPDIR/octopod-live-sums-<studio>`) before the owner's live run; `--live-after` compares and fails on any difference. `~/.claude.json` is left out because the CLI rewrites it on every run (its project list and counters).

### Isolation (scripts/parity-lib.sh)

Both scripts share `scripts/parity-lib.sh`:

- a temporary root (`MC_HOST_ROOT`), `HOME` and `CFFIXED_USER_HOME`, and a private tmux server `mc-<name>-<pid>`;
- `MC_INITIATIVE=off`; `BROWSER`, `GH_BROWSER`, `GIT_EDITOR`, `EDITOR`, `VISUAL` and `PAGER` set to `/usr/bin/true`; `CLAUDE_CONFIG_DIR`, `CODEX_HOME`, `ZDOTDIR` and `XDG_CONFIG_HOME` unset;
- `PATH` holds the stand-ins (`<run>/bin`), links to tmux and git (`<run>/tools`) and the system's folders, as in `scripts/e2e.sh`: no Homebrew folder and no `~/.local/bin`. The config names the stand-ins, the tmux link and one explicit project. For an agent the config names none for, the host's agent inventory also searches its well-known folders (`AgentInventory.wellKnownDirectories`: `~/.local/bin`, which is under the temporary home, `/opt/homebrew/bin` and `/usr/local/bin`), so `ph_init` refuses to run when any of those, or a system folder on the host's `PATH`, holds a `claude` or `codex`;
- the host is started with a last argument naming the run's folder (`mc-run:<folder>`, which `LaunchOptions` ignores), so a host whose script was killed can still be found. `ph_init` refuses to start while a host of an earlier `mc-parity.*` or `mc-soak.*` run is alive;
- the stand-ins follow `scripts/e2e.sh`'s: started structured (`--input-format`, `app-server`) they replay the case's agentscript with `fake-agent.py`; the inventory's probes (`--version`, `claude auth status --json`, `codex login status`, `codex debug models`) are answered and noted; any other call is noted in `other.log` and fails the case. Every line a stand-in reads is noted in `agent-in.log`, by a `tee` that feeds the script through a FIFO in the background, so the stand-in ends as soon as its script does (an agent that crashes is gone for the host at once, as a real one is; in a pipeline the stand-in waited for `tee`, which waited for the host's next line). A stand-in started with `--resume` can replay a second script (`ph_fake_agent <agent> <script> <resumed>`): the crash case's resumed agent plays only the handshake. Each session run's exit status is recorded when it ends; 2, 3 or 4 (a malformed script, a line the script did not expect, input closed while a line was still expected) in either run fails the case;
- the host is started with `exec`, so its pid is the host's own and `SIGTERM` or `SIGKILL` reaches it;
- at the end the relay and the host are stopped, and every process whose arguments name the run's folder by its name (the host by `mc-run:`, the brokers by `--data-root`, which may spell the folder without `/private`, the agents by the stand-in's path) gets `SIGTERM`, then `SIGKILL`; the tmux server and the folder are removed.

## What CI runs

| Workflow | When | What |
|---|---|---|
| `.github/workflows/ci.yml` | Every pull request, and every push except to `main` | `lint`: shellcheck, `scripts/release-selftest.sh`, actionlint. `build-and-test`: `swift build`, `swift test --parallel` with `MC_SLOW_RUNNER=1`, without coverage |
| `.github/workflows/merge-gate.yml` | A pull request with the `merge-gate` label, and each push while it is labelled | `scripts/check.sh` (with `MC_SLOW_RUNNER=1` and `MC_TEST_DEADLINE=5400`), `scripts/build-app.sh`, `scripts/e2e.sh` |

Both run on a slower macOS VM; see [Slow CI runner](#slow-ci-runner).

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
scripts/terminal-parity-selftest.sh          # its exit status on a failed and a clean run
OCTOPOD_SOAK=1 scripts/soak.sh                 # full-shape soaks, then two hours at real speed
MC_E2E_APP_DIR="$(swift build --show-bin-path)" scripts/e2e.sh   # end to end on the debug products
OCTOPOD_LIVE=1 scripts/live-smoke.sh           # real agents, by hand only
```

`--filter` is a regular expression over test ids (`MCHostTests.StoreSessionTests/upsertReplacesAndRoundTrips()`), which name the suite, never the file. Filter by the suites a file declares: `--filter StoreTests` runs `DraftStoreTests`, `AgentStoreTests` and others, and none of the suites in `StoreTests.swift` (`StoreEventTests`, `StoreSessionTests`, `StoreFileTests`, ...). A filter that passes proves nothing until its output lists the suites you meant; `swift test list | grep <pattern>` shows what it matches.
