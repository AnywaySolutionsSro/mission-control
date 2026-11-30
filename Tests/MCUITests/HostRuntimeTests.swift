import Darwin
import Foundation
import MCClient
import MCHost
import MCProtocol
import ServiceManagement
import Synchronization
import Testing
@testable import MCUI

/// A tmux that has no server running (so no real tmux is ever touched).
struct NoTmuxRunner: ProcessRunning {
    func run(_ executable: URL, _ args: [String], stdin: Data?) async throws -> ProcessResult {
        ProcessResult(status: 1, stdout: Data(), stderr: Data("no server running on /tmp/x".utf8))
    }
}

/// Like `NoTmuxRunner`, and records each call's arguments.
final class RecordingTmuxRunner: ProcessRunning, Sendable {
    private let recorded = Mutex<[[String]]>([])

    var calls: [[String]] { recorded.withLock { $0 } }

    func run(_ executable: URL, _ args: [String], stdin: Data?) async throws -> ProcessResult {
        recorded.withLock { $0.append(args) }
        return ProcessResult(status: 1, stdout: Data(), stderr: Data("no server running on /tmp/x".utf8))
    }
}

struct NoHTTP: HTTPPosting {
    func post(_ url: URL, body: Data, headers: [String: String]) async throws -> Int { 200 }
}

/// A temporary host root with a ready config; removed by `cleanUp()`.
struct HostRoot {
    let base: URL
    let paths: HostPaths

    init(ntfyEnabled: Bool = false, writeConfig: Bool = true) throws {
        let tmp = String(cString: realpath(NSTemporaryDirectory(), nil))
        base = URL(fileURLWithPath: tmp).appendingPathComponent("mc-rt-" + UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        paths = HostPaths(root: base.appendingPathComponent("root"))
        guard writeConfig else { return }
        try paths.prepare()
        var config = HostConfig(
            projectRoots: [base.appendingPathComponent("projects").path],
            ntfy: NtfyConfig(topic: "mc-unused-topic", enabled: ntfyEnabled),
            claudePath: "/usr/bin/true",
            tmuxPath: "/usr/bin/false"
        )
        // `projects/demo`, which tests create when they need it, is a project (P1).
        config.setProjectSources(config.projectSources + [
            ProjectSource(path: base.appendingPathComponent("projects/demo").path, kind: .project),
        ])
        try config.save(to: paths.config)
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: base)
    }

    func mode(_ url: URL) -> mode_t {
        var info = stat()
        lstat(url.path, &info)
        return info.st_mode & 0o777
    }
}

/// A login shell that never answers: the probe falls back to `/stub/bin` plus Homebrew,
/// so tests never run the user's real shell.
struct NoShellRunner: ProcessRunning {
    func run(_ executable: URL, _ args: [String], stdin: Data?) async throws -> ProcessResult {
        throw ProcessRunnerError.timedOut
    }
}

let stubbedSessionPath = "/stub/bin:/opt/homebrew/bin:/usr/local/bin"

func stubLoginPath() -> LoginShellPath {
    LoginShellPath(runner: NoShellRunner(), shell: "/bin/zsh", currentPath: "/stub/bin")
}

@MainActor
func makeRuntime(_ root: HostRoot, hook: URL? = URL(fileURLWithPath: "/usr/bin/true"), loginItem: LoginItem? = nil) -> HostRuntime {
    HostRuntime.fake(
        paths: root.paths, hookBinary: hook, runner: NoTmuxRunner(), http: NoHTTP(), loginItem: loginItem,
        loginPath: stubLoginPath(), powerAssertions: NoPowerAssertions()
    )
}

@MainActor
@Suite(.serialized)
struct HostRuntimeTests {
    @Test(arguments: [false, true])
    func startsPrivateSocketsThatServeASnapshot(ntfy: Bool) async throws {
        let root = try HostRoot(ntfyEnabled: ntfy)
        defer { root.cleanUp() }
        let runtime = makeRuntime(root)
        try await runtime.start()
        try await runtime.start() // idempotent
        #expect(root.mode(root.paths.root) == 0o700)
        #expect(root.mode(root.paths.controlSocket) == 0o600)
        // Sessions are driven as child processes: nothing listens for hooks.
        #expect(!FileManager.default.fileExists(atPath: root.paths.root.appendingPathComponent("hook.sock").path))
        #expect(runtime.controlSocketPath == root.paths.controlSocket.path)

        let channel = try LocalSocketChannel(path: runtime.controlSocketPath)
        var lines = channel.lines().makeAsyncIterator()
        try await channel.write(LineCodec.encode(ClientMessage.hello(cursor: nil)))
        let first = try #require(try await lines.next())
        let message = try LineCodec.decode(ServerMessage.self, from: first)
        #expect(message == .event(seq: 1, .snapshot(sessions: [], pending: [])))
        await channel.close()

        runtime.stop()
        #expect(!FileManager.default.fileExists(atPath: root.paths.controlSocket.path))
        #expect(!FileManager.default.fileExists(atPath: root.paths.root.appendingPathComponent("hook.sock").path))
    }

    @Test func drivesTheNamedTmuxServer() async throws {
        let root = try HostRoot()
        defer { root.cleanUp() }
        let runner = RecordingTmuxRunner()
        let runtime = HostRuntime.fake(
            paths: root.paths, hookBinary: URL(fileURLWithPath: "/usr/bin/true"), tmuxServer: "mc-e2e-test",
            runner: runner, http: NoHTTP(), loginPath: stubLoginPath(), powerAssertions: NoPowerAssertions()
        )
        try await runtime.start()
        runtime.stop()
        #expect(runner.calls.first?.prefix(2) == ["-L", "mc-e2e-test"])
    }

    /// W4-LIVE: the host log says when the host started (and after what) and stopped.
    @Test func startAndStopAreLogged() async throws {
        let root = try HostRoot()
        defer { root.cleanUp() }
        let box = LogBox()
        let runtime = HostRuntime.fake(
            paths: root.paths, hookBinary: URL(fileURLWithPath: "/usr/bin/true"), runner: NoTmuxRunner(), http: NoHTTP(),
            loginPath: stubLoginPath(), powerAssertions: NoPowerAssertions(),
            log: { line in box.lines.withLock { $0.append(line) } })
        try await runtime.start()
        runtime.stop()
        runtime.stop() // stopping a stopped host logs nothing more
        let lines = box.lines.withLock { $0 }
        #expect(lines.contains("host: started (previous run: clean)"))
        #expect(lines.filter { $0 == "host: stopped" }.count == 1)
    }


    /// No session needs `mc-hook`: a host without one starts and serves, and only installs
    /// no relay. Stopping it stops the sessions' agents, which `sessionsStopped` waits for.
    @Test func hostRuntimeStartsWithoutAHookBinary() async throws {
        let root = try HostRoot()
        defer { root.cleanUp() }
        let box = LogBox()
        let runtime = HostRuntime.fake(
            paths: root.paths, hookBinary: nil, runner: NoTmuxRunner(), http: NoHTTP(), loginPath: stubLoginPath(),
            powerAssertions: NoPowerAssertions(), log: { line in box.lines.withLock { $0.append(line) } })
        await runtime.sessionsStopped() // nothing to wait for before any stop
        try await runtime.start()
        #expect(FileManager.default.fileExists(atPath: root.paths.controlSocket.path))
        #expect(!FileManager.default.fileExists(atPath: root.paths.root.appendingPathComponent("hook.sock").path))
        #expect(!FileManager.default.fileExists(atPath: root.paths.installedRelay.path))
        runtime.stop()
        await runtime.sessionsStopped()
        #expect(box.lines.withLock { $0 }.contains("host: let go of 0 agents for the quit"))
        #expect(!FileManager.default.fileExists(atPath: root.paths.controlSocket.path))
    }

    /// A planted link where the tmux configuration goes is neither followed nor replaced:
    /// the host starts, on tmux's own key bindings, and says so.
    @Test func aTmuxConfigurationThatCannotBeWrittenIsLogged() async throws {
        let root = try HostRoot()
        defer { root.cleanUp() }
        symlink("/etc/hosts", root.paths.tmuxConfig.path)
        let box = LogBox()
        let runtime = HostRuntime.fake(
            paths: root.paths, hookBinary: URL(fileURLWithPath: "/usr/bin/true"), runner: NoTmuxRunner(), http: NoHTTP(),
            loginPath: nil, powerAssertions: NoPowerAssertions(), log: { line in box.lines.withLock { $0.append(line) } })
        try await runtime.start()
        runtime.stop()
        await runtime.sessionsStopped()
        #expect(box.lines.withLock { $0 }.contains { $0.hasPrefix("host: could not write \(root.paths.tmuxConfig.path)") })
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: root.paths.tmuxConfig.path) == "/etc/hosts")
    }

    /// The host hands its agents the login shell's PATH, cleaned, through the agent runtime
    /// it was given; and it writes the locked tmux configuration 0600 and gives it to a
    /// server that is already running.
    @Test func agentsGetTheLoginShellsPathAndTheTmuxServerIsLocked() async throws {
        let root = try HostRoot()
        defer { root.cleanUp() }
        let project = root.base.appendingPathComponent("projects/demo")
        try FileManager.default.createDirectory(at: project.appendingPathComponent(".git"), withIntermediateDirectories: true)
        let runner = RecordingTmuxRunner()
        let asked = Mutex<[AgentLaunchSpec]>([])
        // Records what a session would be launched with, and has no driver to launch it.
        let agents = AgentRuntime(
            makeTransport: AgentRuntime.unavailable.makeTransport,
            makeSession: { spec, _ in
                asked.withLock { $0.append(spec) }
                return nil
            },
            clock: { Date() })
        let runtime = HostRuntime.fake(
            paths: root.paths, hookBinary: nil, runner: runner, loginPath: stubLoginPath(), agentRuntime: agents)
        try await runtime.start()
        defer { runtime.stop() }

        let channel = try LocalSocketChannel(path: runtime.controlSocketPath)
        try await channel.write(LineCodec.encode(ClientMessage.startSession(projectPath: project.path, prompt: nil)))
        #expect(await eventually { asked.withLock { $0.count } == 1 })
        await channel.close()
        let spec = try #require(asked.withLock { $0.first })
        #expect(spec.environment["PATH"] == SessionPath.cleaned(stubbedSessionPath))
        #expect(spec.workingDirectory.path == project.path)
        #expect(spec.gitRoot?.path == project.path)
        #expect(spec.environment.keys.allSatisfy { !$0.hasPrefix("ANTHROPIC") && !$0.hasPrefix("MC_") })

        let config = root.paths.tmuxConfig.path
        #expect(try String(contentsOfFile: config, encoding: .utf8) == TmuxLockdown.config)
        var info = stat()
        #expect(lstat(config, &info) == 0 && info.st_mode & 0o7777 == 0o600)
        #expect(runner.calls.contains { $0.suffix(2) == ["source-file", config] })
        #expect(runner.calls.allSatisfy { $0.prefix(2) == ["-L", HostRuntime.fakeTmuxServer] })
        // No session's agent ever runs in tmux.
        #expect(!runner.calls.contains { $0.contains("new-session") })
    }

    @Test func anInsecureFolderFailsWithAClearMessage() async throws {
        let root = try HostRoot(writeConfig: false)
        defer { root.cleanUp() }
        try FileManager.default.createDirectory(at: root.paths.root, withIntermediateDirectories: true)
        chmod(root.paths.root.path, 0o755)
        await #expect(throws: HostRuntimeError.failed("Its folder must be a private (0700) directory owned by you.")) {
            try await makeRuntime(root).start()
        }
    }

    /// F5: a second instance claims the host folder first and, finding it taken, opens
    /// neither the store nor tmux, so it can never expire or rewrite the running host's state.
    @Test func aSecondInstanceTouchesNothing() async throws {
        let root = try HostRoot()
        defer { root.cleanUp() }
        let first = makeRuntime(root)
        try await first.start()
        let runner = RecordingTmuxRunner()
        let second = HostRuntime.fake(
            paths: root.paths, hookBinary: URL(fileURLWithPath: "/usr/bin/true"), runner: runner, http: NoHTTP(), loginPath: stubLoginPath(), powerAssertions: NoPowerAssertions()
        )
        await #expect(throws: HostRuntimeError.alreadyRunning) {
            try await second.start()
        }
        #expect(runner.calls.isEmpty)
        #expect(HostRuntimeError.alreadyRunning.message == "Octopod is already hosting on this Mac.")
        // The running host's sockets are untouched and still serve.
        #expect(FileManager.default.fileExists(atPath: root.paths.controlSocket.path))
        second.stop()
        #expect(FileManager.default.fileExists(atPath: root.paths.controlSocket.path))
        first.stop()
        // Stopping releases the claim, so a new instance can start.
        try await second.start()
        second.stop()
    }

    @Test func startRegistersTheLoginItem() async throws {
        let root = try HostRoot()
        defer { root.cleanUp() }
        let service = FakeLoginService(status: .notRegistered)
        let runtime = makeRuntime(root, loginItem: LoginItem(service: service))
        try await runtime.start()
        runtime.stop()
        #expect(service.registrations == 1)
    }

    @Test func describesFailures() {
        #expect(HostRuntime.describe(HostConfigError.executableNotFound("claude")) == "claude isn’t installed on this Mac.")
        #expect(HostRuntime.describe(HostPathsError.insecureDirectory("/x")) == "Its folder must be a private (0700) directory owned by you.")
        #expect(HostRuntime.describe(CancellationError()) == "See Console (Octopod › host) for details.")
    }

    @Test func theAppLogTakesHostAndAppLines() throws {
        AppLog.hostMessage("host runtime test")
        AppLog.notice("app test")
    }

    @Test func hostMessagesAlsoGoToTheRotatingFileRedacted() throws {
        let root = try HostRoot()
        defer { root.cleanUp() }
        let log = AppLog.host(writingTo: root.paths.logsDir)
        log("host: posting failed, token=abc123")
        let text = try String(contentsOf: root.paths.logsDir.appendingPathComponent("host.log"), encoding: .utf8)
        #expect(text.hasSuffix(" host: posting failed, token=[redacted]\n"))
    }

    // MARK: Locating mc-hook

    @Test func findsTheHookNextToTheExecutable() {
        let exe = URL(fileURLWithPath: "/Apps/MC.app/Contents/MacOS/MissionControl")
        #expect(HostRuntime.locateHook(executable: exe, isExecutable: { $0 == "/Apps/MC.app/Contents/MacOS/mc-hook" })?.path
            == "/Apps/MC.app/Contents/MacOS/mc-hook")
        let unbundled = URL(fileURLWithPath: "/repo/.build/debug/MissionControl")
        #expect(HostRuntime.locateHook(executable: unbundled, isExecutable: { $0 == "/repo/.build/debug/mc-hook" })?.path
            == "/repo/.build/debug/mc-hook")
    }

    @Test func aMissingHookIsNil() {
        #expect(HostRuntime.locateHook(executable: nil) == nil)
        #expect(HostRuntime.locateHook(executable: URL(fileURLWithPath: "/nonexistent-mc/MissionControl")) == nil)
    }
}

/// Records login item registrations.
@MainActor
final class FakeLoginService: LoginItemService {
    var status: SMAppService.Status
    var registrations = 0
    var unregistrations = 0
    var fail = false

    struct Refused: Error {}

    init(status: SMAppService.Status) {
        self.status = status
    }

    func register() throws {
        registrations += 1
        if fail { throw Refused() }
        status = .enabled
    }

    func unregister() throws {
        unregistrations += 1
        if fail { throw Refused() }
        status = .notRegistered
    }
}

@MainActor
struct LoginItemTests {
    @Test func registersOnlyWhenNotRegistered() {
        for status in [SMAppService.Status.enabled, .requiresApproval, .notFound] {
            let service = FakeLoginService(status: status)
            LoginItem(service: service).enable()
            #expect(service.registrations == 0)
        }
        let service = FakeLoginService(status: .notRegistered)
        let item = LoginItem(service: service)
        item.enable()
        item.enable()
        #expect(service.registrations == 1)
    }

    @Test func aRefusalWithTheDefaultLogDoesNotThrow() {
        let service = FakeLoginService(status: .notRegistered)
        service.fail = true
        LoginItem(service: service).enable()
        #expect(service.registrations == 1)
    }

    @Test func aRefusalIsLogged() {
        let service = FakeLoginService(status: .notRegistered)
        service.fail = true
        var logged: [String] = []
        LoginItem(service: service, log: { logged.append($0) }).enable()
        #expect(logged == ["login item: registering failed"])
    }

    @Test func theMainAppServiceConforms() {
        let service: any LoginItemService = SMAppService.mainApp
        _ = LoginItem(service: service)
    }
}

@MainActor
@Suite(.serialized)
struct HeadlessHostTests {
    final class Exit {
        var code: Int32?
    }

    @Test func theWindowedAppIsNotHeadless() {
        let exit = Exit()
        let launched = HeadlessHost.launch(
            options: .success(LaunchOptions(hostOnly: false, hostRoot: nil)), executable: nil,
            makeRuntime: { launch, _ in HostRuntime.fake(paths: launch.paths, hookBinary: nil) },
            until: {}, report: { _ in }, exit: { exit.code = $0 }
        )
        #expect(!launched)
        #expect(exit.code == nil)
    }

    @Test func anInvalidHostRootExitsWithUsage() {
        let exit = Exit()
        var reported: [String] = []
        let launched = HeadlessHost.launch(
            options: .failure(.invalidHostRoot), executable: nil,
            makeRuntime: { launch, _ in HostRuntime.fake(paths: launch.paths, hookBinary: nil) },
            until: {}, report: { reported.append($0) }, exit: { exit.code = $0 }
        )
        #expect(launched)
        #expect(exit.code == 2)
        #expect(reported == ["octopod: MC_HOST_ROOT must be an absolute path"])
    }

    @Test func anInvalidTmuxServerExitsWithUsage() {
        let exit = Exit()
        var reported: [String] = []
        let launched = HeadlessHost.launch(
            options: .failure(.invalidTmuxServer), executable: nil,
            makeRuntime: { launch, _ in HostRuntime.fake(paths: launch.paths, hookBinary: nil) },
            until: {}, report: { reported.append($0) }, exit: { exit.code = $0 }
        )
        #expect(launched)
        #expect(exit.code == 2)
        #expect(reported == ["octopod: \(LaunchOptionsError.invalidTmuxServer.message)"])
    }

    @Test func runsUntilTerminatedThenStops() async throws {
        let root = try HostRoot()
        defer { root.cleanUp() }
        let runtime = makeRuntime(root)
        let code = await HeadlessHost.run(runtime, until: {
            #expect(FileManager.default.fileExists(atPath: root.paths.controlSocket.path))
        }, report: { _ in })
        #expect(code == 0)
        #expect(!FileManager.default.fileExists(atPath: root.paths.controlSocket.path))
    }

    @Test func aHostThatCannotStartExitsNonZero() async throws {
        // A folder that is not private stops the start before anything else is touched.
        let root = try HostRoot(writeConfig: false)
        defer { root.cleanUp() }
        try FileManager.default.createDirectory(at: root.paths.root, withIntermediateDirectories: true)
        chmod(root.paths.root.path, 0o755)
        var reported: [String] = []
        let code = await HeadlessHost.run(makeRuntime(root, hook: nil), until: {}, report: { reported.append($0) })
        #expect(code == 1)
        #expect(reported == ["octopod: host failed to start: Its folder must be a private (0700) directory owned by you."])
    }

    /// The launch builds its host through the factory it is given: the app passes the one
    /// with the real system in it, this test one with fakes. Nothing real starts here.
    @Test func hostOnlyLaunchStartsTheHostAndExitsWhenTerminated() async throws {
        let root = try HostRoot()
        defer { root.cleanUp() }
        let exit = Exit()
        let release = AsyncStream<Void>.makeStream()
        var asked: [(LaunchOptions, URL?)] = []
        let program = URL(fileURLWithPath: "/nonexistent-mc/MissionControl")
        let launched = HeadlessHost.launch(
            options: .success(LaunchOptions(hostOnly: true, hostRoot: root.paths.root, runsInitiative: false)),
            executable: program,
            makeRuntime: { launch, executable in
                asked.append((launch, executable))
                return makeRuntime(root)
            },
            until: { for await _ in release.stream {} },
            report: { _ in },
            exit: { exit.code = $0 }
        )
        #expect(launched)
        #expect(asked.count == 1 && asked.first?.0.paths == root.paths && asked.first?.1 == program)
        #expect(await eventually { FileManager.default.fileExists(atPath: root.paths.controlSocket.path) })
        #expect(exit.code == nil)
        release.continuation.finish()
        #expect(await eventually { exit.code == 0 })
        #expect(!FileManager.default.fileExists(atPath: root.paths.controlSocket.path))
    }

    @Test func reportWritesToStandardError() {
        HeadlessHost.standardError("octopod: headless report test")
    }

    @Test func aSecondSignalResumesNothing() async {
        let box = TerminationSignals.SourceBox()
        await withCheckedContinuation { continuation in
            box.fire(continuation)
            box.fire(continuation)
        }
    }

    /// SIGTERM is ignored before the first one is sent, so it never ends the test runner;
    /// its default action is restored afterwards.
    @Test func terminationSignalsEndTheWait() async throws {
        signal(SIGTERM, SIG_IGN)
        signal(SIGINT, SIG_IGN)
        defer {
            signal(SIGTERM, SIG_DFL)
            signal(SIGINT, SIG_DFL)
        }
        let finished = Flag()
        let waiter = Task { @MainActor in
            await TerminationSignals.waitForTermination()
            finished.set()
        }
        // The signal is sent again on each poll until the waiter has taken one: its source may
        // not be listening yet when the first arrives.
        #expect(await eventually {
            if !finished.value { kill(getpid(), SIGTERM) }
            return finished.value
        })
        await waiter.value
        #expect(finished.value)
    }
}

/// I6: the app runs agents under brokers only once the broker program is installed.
@Suite struct HostRuntimeBrokerTests {
    @MainActor @Test func aBrokeredRuntimeNeedsItsProgramInstalled() throws {
        let base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("i6-rt-" + UUID().uuidString.prefix(8))
        defer { try? FileManager.default.removeItem(at: base) }
        let (root, bin) = (base.appendingPathComponent("root"), base.appendingPathComponent("app"))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let lines = Mutex<[String]>([])
        let log: @Sendable (String) -> Void = { line in lines.withLock { $0.append(line) } }
        let direct = AgentRuntime(makeTransport: { _ in fatalError("never made") }, makeSession: { _, _ in nil }, clock: { Date() })
        #expect(HostRuntime.prepared(direct, dataRoot: root, nextTo: nil, build: "1.0", log: log).broker == nil)
        let brokers = BrokerRuntime(
            transport: { _, _, _, _ in fatalError("never made") }, scan: { BrokerScanReport(entries: [], skipped: 0) },
            scanSession: { _ in nil }, terminate: { _ in false }, isHeld: { _ in false }, removeFolder: { _ in false })
        let brokered = direct.brokered(by: brokers)
        // Without the program the brokers that run are still reached; only launches stop.
        #expect(HostRuntime.prepared(brokered, dataRoot: root, nextTo: nil, build: "1.0", log: log).broker?.launches == false)
        let hook = bin.appendingPathComponent("mc-hook")
        #expect(HostRuntime.prepared(brokered, dataRoot: root, nextTo: hook, build: "1.0", log: log).broker?.launches == false)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: bin.appendingPathComponent(BrokerArguments.program))
        #expect(HostRuntime.prepared(brokered, dataRoot: root, nextTo: hook, build: "1.0", log: log).broker?.launches == true)
        #expect(FileManager.default.fileExists(atPath: BrokerPaths(dataRoot: root).installedBinary(build: "1.0").path))
        let said = lines.withLock { $0 }
        #expect(said.contains { $0.contains("no broker program") })
        #expect(said.contains { $0.contains("could not install the broker program") })
        #expect(!HostRuntime.appBuild.isEmpty)
    }
}

final class Flag: Sendable {
    private let state = Mutex(false)

    var value: Bool { state.withLock { $0 } }

    func set() {
        state.withLock { $0 = true }
    }
}
