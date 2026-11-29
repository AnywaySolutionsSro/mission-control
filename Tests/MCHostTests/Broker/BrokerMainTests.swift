import Darwin
import Foundation
import Synchronization
import Testing
@testable import MCHost

/// `BrokerMain` on a temporary data root, with the parts of the system a test must not use replaced.
final class MainFixture: Sendable {
    static let sessionId = "6f9619ff-8b86-d011-b42d-00c04fc964ff"

    let root: BrokerRoot
    let paths: BrokerPaths
    let agent = ScriptedAgent()
    let power = RecordingPower()
    private let captured = Mutex<(spec: TransportSpec?, terminate: (@Sendable () -> Void)?, spawns: [BrokerDetach.Request])>((nil, nil, []))

    init() throws {
        root = try BrokerRoot()
        paths = BrokerPaths(dataRoot: root.url)
    }

    var spec: TransportSpec? { captured.withLock { $0.spec } }
    var spawns: [BrokerDetach.Request] { captured.withLock { $0.spawns } }
    var folder: URL { paths.agents.appendingPathComponent(Self.sessionId, isDirectory: true) }
    var socket: String { paths.agents.appendingPathComponent("6f9619ff8b86.sock").path }
    var meta: BrokerMeta? { BrokerMeta.read(folder.appendingPathComponent("meta.json"), expecting: Self.sessionId) }

    /// Sends the broker what a `SIGTERM` sends it. False while it does not listen for one yet.
    func terminate() -> Bool {
        guard let terminate = captured.withLock({ $0.terminate }) else { return false }
        terminate()
        return true
    }

    var system: BrokerSystem {
        var system = BrokerSystem.live
        system.environment = [
            "PATH": "/usr/bin:/bin", "HOME": "/Users/someone", "ANTHROPIC_API_KEY": "sk-ant-secret", "OPENAI_API_KEY": "sk-secret",
            "CLAUDE_CONFIG_DIR": "/Users/someone/.claude-work", "CLAUDECODE": "1", "MC_SESSION_ID": "s",
        ]
        system.build = "1.4.0-312"
        system.power = power
        system.makeTransport = { [self] spec in
            captured.withLock { $0.spec = spec }
            return agent
        }
        system.onTerminate = { [self] handler in
            captured.withLock { $0.terminate = handler }
            return 0
        }
        system.spawn = { [self] request throws(TransportFailure) in
            captured.withLock { $0.spawns.append(request) }
            // The copy reports that it is ready.
            if let ready = request.ready { BrokerDetach.report(BrokerStatus.ok, to: dup(ready)) }
            return 4_711
        }
        return system
    }

    func arguments(agent: String = "/bin/sh", _ agentArguments: [String] = [], detach: Bool = false) -> BrokerArguments {
        BrokerArguments(
            sessionId: Self.sessionId, dataRoot: root.url,
            agent: TransportSpec(
                executable: URL(fileURLWithPath: agent), arguments: agentArguments, environment: [:],
                workingDirectory: URL(fileURLWithPath: "/tmp", isDirectory: true)),
            ephemeralPrefixes: [], keepAwake: false, detach: detach)
    }

    /// Runs the program on a thread of its own: `run` blocks until the agent has exited.
    func run(_ arguments: BrokerArguments, system: BrokerSystem? = nil) -> Task<Int32, Never> {
        let system = system ?? self.system
        return Task {
            await withCheckedContinuation { continuation in
                Thread.detachNewThread { continuation.resume(returning: BrokerMain.run(arguments.argv(detach: arguments.detach), system: system)) }
            }
        }
    }

    func cleanUp() { root.cleanUp() }

    /// How long a test waits for a broker's readiness byte. The wait ends the moment the byte
    /// arrives; the bound only stops a broker that never reports from hanging the run.
    static let reportWait: Duration = .seconds(120)

    /// `BrokerDetach.reportedStatus` on a thread of its own. Its `poll` blocks: on a
    /// cooperative-pool thread it would hold one of the threads the broker needs to start.
    static func reported(_ descriptor: Int32) async -> Int32 {
        await withCheckedContinuation { continuation in
            Thread.detachNewThread { continuation.resume(returning: BrokerDetach.reportedStatus(descriptor, within: reportWait)) }
        }
    }
}

@Suite struct BrokerMainTests {
    @Test func oddArgumentsEndTheProgramBeforeItDoesAnything() throws {
        let f = try MainFixture()
        defer { f.cleanUp() }
        #expect(BrokerMain.run(["octopod-agentd"], system: f.system) == BrokerStatus.usage)
        #expect(BrokerMain.run(f.arguments().argv(detach: false) + ["--listen", "0.0.0.0:1"], system: f.system) == BrokerStatus.usage)
        #expect(f.agent.startCalls == 0)
        #expect(f.spawns.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: f.paths.agents.path))
    }

    @Test func launcherModeSpawnsADetachedCopyAndExits() throws {
        let f = try MainFixture()
        defer { f.cleanUp() }
        var system = f.system
        system.executable = URL(fileURLWithPath: "/bin/sh")
        let arguments = f.arguments(["-c", "exit 0"], detach: true)
        #expect(BrokerMain.run(arguments.argv(detach: true), system: system) == BrokerStatus.ok)
        let request = try #require(f.spawns.first)
        #expect(f.spawns.count == 1)
        #expect(request.executable == "/bin/sh")
        #expect(request.arguments == arguments.argv(detach: false) + ["--report-ready"])
        #expect(!request.arguments.contains("--detach"))
        #expect(request.ready != nil)
        #expect(request.flags & POSIX_SPAWN_SETSID != 0)
        #expect(request.flags & POSIX_SPAWN_CLOEXEC_DEFAULT != 0)
        // The copy never gets what an agent must not see.
        #expect(request.environment == ["PATH": "/usr/bin:/bin", "HOME": "/Users/someone", "CLAUDE_CONFIG_DIR": "/Users/someone/.claude-work"])
        // The launcher itself starts no agent and makes no folder.
        #expect(f.agent.startCalls == 0)
        #expect(!FileManager.default.fileExists(atPath: f.paths.agents.path))
    }

    @Test func aLauncherThatCannotStartTheCopySaysSo() throws {
        let f = try MainFixture()
        defer { f.cleanUp() }
        let argv = f.arguments(detach: true).argv(detach: true)
        var system = f.system
        system.executable = nil
        #expect(BrokerMain.run(argv, system: system) == BrokerStatus.spawnFailed)
        system.executable = f.root.url
        #expect(BrokerMain.run(argv, system: system) == BrokerStatus.spawnFailed)
        #expect(f.spawns.isEmpty)
        system.executable = URL(fileURLWithPath: "/bin/sh")
        system.spawn = { _ throws(TransportFailure) in throw .spawnFailed(errno: EAGAIN) }
        #expect(BrokerMain.run(argv, system: system) == BrokerStatus.spawnFailed)
        // The copy ended without a word.
        system.spawn = { _ throws(TransportFailure) in 4_711 }
        #expect(BrokerMain.run(argv, system: system) == BrokerStatus.spawnFailed)
    }

    @Test func theLauncherReturnsWhatItsCopyReports() throws {
        let f = try MainFixture()
        defer { f.cleanUp() }
        let argv = f.arguments(detach: true).argv(detach: true)
        var system = f.system
        system.executable = URL(fileURLWithPath: "/bin/sh")
        for status in [BrokerStatus.busy, BrokerStatus.unusable, BrokerStatus.agentFailed] {
            system.spawn = { request throws(TransportFailure) in
                BrokerDetach.report(status, to: dup(request.ready ?? -1))
                return 4_711
            }
            #expect(BrokerMain.run(argv, system: system) == status)
        }
        // A copy that lives and says nothing within the time is not waited for.
        let kept = Mutex<Int32>(-1)
        system.readyTimeout = .milliseconds(50)
        system.spawn = { request throws(TransportFailure) in
            kept.withLock { $0 = dup(request.ready ?? -1) }
            return 4_711
        }
        #expect(BrokerMain.run(argv, system: system) == BrokerStatus.notReady)
        close(kept.withLock { $0 })
    }

    @Test func aStatusIsOnlyEverWrittenToAPipe() throws {
        var ends: [Int32] = [-1, -1]
        try #require(pipe(&ends) == 0)
        BrokerDetach.report(300, to: ends[1])
        #expect(BrokerDetach.reportedStatus(ends[0], within: .seconds(5)) == 255)
        // The write end was closed by the report: nothing more comes.
        #expect(BrokerDetach.reportedStatus(ends[0], within: .seconds(5)) == BrokerStatus.spawnFailed)
        close(ends[0])
        let file = open("/dev/null", O_WRONLY)
        BrokerDetach.report(0, to: file)
        // Not a pipe: neither written to nor closed.
        #expect(fcntl(file, F_GETFD) >= 0)
        close(file)
    }

    @Test func aBrokerStartedByTheLauncherReportsHowItStarted() async throws {
        // The agent runs: 0.
        let f = try MainFixture()
        defer { f.cleanUp() }
        var ends: [Int32] = [-1, -1]
        try #require(pipe(&ends) == 0)
        var system = f.system
        system.readyDescriptor = ends[1]
        let arguments = BrokerArguments(
            sessionId: MainFixture.sessionId, dataRoot: f.root.url, agent: f.arguments().agent, ephemeralPrefixes: [], keepAwake: false,
            detach: false, reportsReady: true)
        #expect(try BrokerArguments.parse(arguments.argv(detach: false)) == arguments)
        let running = f.run(arguments, system: system)
        #expect(await MainFixture.reported(ends[0]) == BrokerStatus.ok)
        #expect(f.agent.startCalls == 1)
        #expect(FileManager.default.fileExists(atPath: f.socket))
        #expect(await eventually { f.terminate() })
        #expect(await running.value == BrokerStatus.ok)
        close(ends[0])

        // Another broker has the session: 75, and the launcher's caller knows why.
        let g = try MainFixture()
        defer { g.cleanUp() }
        try FileManager.default.createDirectory(at: g.folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        chmod(g.paths.agents.path, 0o700)
        let lock = try HostLock.acquire(at: g.folder.appendingPathComponent(BrokerMain.lockName))
        try #require(pipe(&ends) == 0)
        system = g.system
        system.readyDescriptor = ends[1]
        let refused = BrokerArguments(
            sessionId: MainFixture.sessionId, dataRoot: g.root.url, agent: g.arguments().agent, ephemeralPrefixes: [], keepAwake: false,
            detach: false, reportsReady: true)
        #expect(await g.run(refused, system: system).value == BrokerStatus.busy)
        #expect(await MainFixture.reported(ends[0]) == BrokerStatus.busy)
        close(ends[0])
        withExtendedLifetime(lock) {}
    }

    @Test func aBrokerThatCannotWriteItsMetaLeavesWithoutAnAgentOrASocket() async throws {
        let f = try MainFixture()
        defer { f.cleanUp() }
        try FileManager.default.createDirectory(at: f.folder.appendingPathComponent("meta.json.tmp"), withIntermediateDirectories: true)
        chmod(f.paths.agents.path, 0o700)
        chmod(f.folder.path, 0o700)
        // The launcher is told 73, not left to read an empty pipe.
        var ends: [Int32] = [-1, -1]
        try #require(pipe(&ends) == 0)
        var system = f.system
        system.readyDescriptor = ends[1]
        let arguments = BrokerArguments(
            sessionId: MainFixture.sessionId, dataRoot: f.root.url, agent: f.arguments().agent, ephemeralPrefixes: [], keepAwake: false,
            detach: false, reportsReady: true)
        #expect(await f.run(arguments, system: system).value == BrokerStatus.unusable)
        #expect(await MainFixture.reported(ends[0]) == BrokerStatus.unusable)
        close(ends[0])
        #expect(f.agent.startCalls == 0)
        #expect(!FileManager.default.fileExists(atPath: f.socket))
    }

    @Test func theDetachedCopyLeadsItsOwnSession() async throws {
        let request = BrokerDetach.Request(executable: "/bin/sleep", arguments: ["sleep", "30"], environment: ["PATH": "/usr/bin:/bin"], flags: BrokerDetach.flags, ready: nil)
        let pid = try BrokerDetach.spawnDetached(request)
        defer {
            kill(pid, SIGKILL)
            var status: Int32 = 0
            waitpid(pid, &status, 0)
        }
        #expect(pid > 1)
        #expect(getsid(pid) == pid)
        #expect(getpgid(pid) == pid)
        #expect(getsid(pid) != getsid(0))

        // A copy that is given the pipe has it as descriptor 3, and nothing else of this process.
        var ends: [Int32] = [-1, -1]
        try #require(pipe(&ends) == 0)
        let reporter = try BrokerDetach.spawnDetached(BrokerDetach.Request(
            executable: "/bin/sh", arguments: ["sh", "-c", "printf K >&3"], environment: [:], flags: BrokerDetach.flags, ready: ends[1]))
        close(ends[1])
        #expect(await MainFixture.reported(ends[0]) == Int32(UInt8(ascii: "K")))
        close(ends[0])
        var reported: Int32 = 0
        waitpid(reporter, &reported, 0)
        // A pipe that is not there fails the start; nothing is spawned.
        #expect(throws: TransportFailure.spawnFailed(errno: EBADF)) {
            try BrokerDetach.spawnDetached(BrokerDetach.Request(
                executable: "/bin/sh", arguments: ["sh", "-c", "exit 0"], environment: [:], flags: BrokerDetach.flags, ready: -1))
        }
        #expect(throws: TransportFailure.spawnFailed(errno: ENOENT)) {
            try BrokerDetach.spawnDetached(BrokerDetach.Request(executable: "/nonexistent/agentd", arguments: ["x"], environment: [:], flags: BrokerDetach.flags, ready: nil))
        }
    }

    @Test func theBrokerRunsTheAgentBehindAPrivateFolderAndLeavesNoSocket() async throws {
        let f = try MainFixture()
        defer { f.cleanUp() }
        let running = f.run(f.arguments(agent: "/opt/agents/claude", ["-p"]))
        #expect(await eventually { f.meta != nil })
        #expect(TempDir.mode(f.paths.agents) == 0o700)
        #expect(TempDir.mode(f.folder) == 0o700)
        #expect(TempDir.mode(URL(fileURLWithPath: f.socket)) == 0o600)
        f.agent.emit("a")
        #expect(await eventually { (try? FileManager.default.contentsOfDirectory(atPath: f.folder.path).contains { $0.hasPrefix("journal-") }) == true })
        for name in try FileManager.default.contentsOfDirectory(atPath: f.folder.path) {
            #expect(TempDir.mode(f.folder.appendingPathComponent(name)) == 0o600, "\(name)")
        }
        #expect(f.meta?.build == "1.4.0-312")
        #expect(f.meta?.final == false)

        // The agent got the broker's environment without the keys, and nothing else changed.
        let spec = try #require(f.spec)
        #expect(spec.environment == ["PATH": "/usr/bin:/bin", "HOME": "/Users/someone", "CLAUDE_CONFIG_DIR": "/Users/someone/.claude-work"])
        #expect(spec.executable.path == "/opt/agents/claude")
        #expect(spec.arguments == ["-p"])
        #expect(spec.workingDirectory.path == "/tmp")

        // SIGTERM stops the agent, and the broker leaves when the journal is final.
        #expect(await eventually { f.terminate() })
        #expect(await running.value == BrokerStatus.ok)
        #expect(f.agent.stopCalls == 1)
        #expect(f.meta?.final == true)
        #expect(!FileManager.default.fileExists(atPath: f.socket))
    }

    @Test func aDataFolderThatOthersCanEnterIsNotUsed() async throws {
        let f = try MainFixture()
        defer { f.cleanUp() }
        chmod(f.root.url.path, 0o755)
        #expect(await f.run(f.arguments()).value == BrokerStatus.unusable)
        #expect(!FileManager.default.fileExists(atPath: f.paths.agents.path))
        chmod(f.root.url.path, 0o700)
        try FileManager.default.createDirectory(at: f.paths.agents, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o750])
        #expect(await f.run(f.arguments()).value == BrokerStatus.unusable)
        #expect(!FileManager.default.fileExists(atPath: f.folder.path))
        #expect(f.agent.startCalls == 0)
    }

    @Test func oneBrokerOwnsASessionsFolder() async throws {
        let f = try MainFixture()
        defer { f.cleanUp() }
        try FileManager.default.createDirectory(at: f.folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        chmod(f.paths.agents.path, 0o700)
        let lock = try HostLock.acquire(at: f.folder.appendingPathComponent(BrokerMain.lockName))
        #expect(await f.run(f.arguments()).value == BrokerStatus.busy)
        #expect(f.agent.startCalls == 0)
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.folder.path) == [BrokerMain.lockName])
        withExtendedLifetime(lock) {}
    }

    @Test func aFolderThatHoldsAnEarlierAgentsJournalIsNotContinued() async throws {
        let f = try MainFixture()
        defer { f.cleanUp() }
        try FileManager.default.createDirectory(at: f.paths.agents, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var journal = try Journal(directory: f.folder, limits: .init(), ephemeralPrefixes: [], files: SystemJournalFiles(), clock: Date.init)
        _ = try journal.append(.agentToHost, line: Data("earlier".utf8), id: nil)
        #expect(await f.run(f.arguments()).value == BrokerStatus.unusable)
        #expect(f.agent.startCalls == 0)
        #expect(JournalReader.read(directory: f.folder, limits: .init())?.records.count == 1)
    }

    @Test func aSocketAnotherBrokerListensOnStartsNoAgent() async throws {
        let f = try MainFixture()
        defer { f.cleanUp() }
        try FileManager.default.createDirectory(at: f.paths.agents, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let other = try BrokerServer.listen(f.socket)
        defer { close(other.descriptor) }
        #expect(await f.run(f.arguments()).value == BrokerStatus.busy)
        #expect(f.agent.startCalls == 0)
        #expect(FileManager.default.fileExists(atPath: f.socket))
        #expect(f.meta == nil)
    }

    @Test func startFailuresMapToAStatus() {
        #expect(BrokerMain.status(for: HostLockError.alreadyRunning) == BrokerStatus.busy)
        #expect(BrokerMain.status(for: BrokerSocketError.alreadyRunning) == BrokerStatus.busy)
        #expect(BrokerMain.status(for: HostLockError.failed("x")) == BrokerStatus.unusable)
        #expect(BrokerMain.status(for: BrokerSocketError.occupied) == BrokerStatus.unusable)
        #expect(BrokerMain.status(for: JournalFailure.insecureDirectory) == BrokerStatus.unusable)
        #expect(BrokerMain.status(for: BrokerStartFailure.journalNotEmpty) == BrokerStatus.unusable)
    }

    @Test func theBuildIsReadFromTheInstalledFileName() {
        #expect(BrokerSystem.build(of: URL(fileURLWithPath: "/data/bin/octopod-agentd-1.4.0-312")) == "1.4.0-312")
        #expect(BrokerSystem.build(of: URL(fileURLWithPath: "/repo/.build/debug/octopod-agentd")) == "dev")
        #expect(BrokerSystem.build(of: URL(fileURLWithPath: "/data/bin/octopod-agentd-")) == "dev")
        #expect(BrokerSystem.build(of: URL(fileURLWithPath: "/data/bin/octopod-agentd-a b")) == "dev")
        #expect(BrokerSystem.build(of: URL(fileURLWithPath: "/data/bin/other-1.0")) == "dev")
        #expect(BrokerSystem.build(of: nil) == "dev")
        #expect(BrokerProtocol.isBuild(BrokerSystem.live.build))
    }

    @Test func aProcessIsAliveUntilItIsCollected() throws {
        #expect(BrokerSystem.isAlive(getpid()))
        // launchd belongs to root: it exists although this user may not signal it.
        #expect(BrokerSystem.isAlive(1))
        let pid = try BrokerDetach.spawnDetached(BrokerDetach.Request(executable: "/usr/bin/true", arguments: ["true"], environment: [:], flags: BrokerDetach.flags, ready: nil))
        var status: Int32 = 0
        #expect(waitpid(pid, &status, 0) == pid)
        #expect(!BrokerSystem.isAlive(pid))
    }

    @Test func aSignalCallsTheBlockInsteadOfEndingTheProcess() async {
        let fired = Mutex(0)
        let before = signal(SIGUSR1, SIG_DFL)
        defer { signal(SIGUSR1, before) }
        let watch = BrokerSystem.watching(SIGUSR1)({ fired.withLock { $0 += 1 } })
        kill(getpid(), SIGUSR1)
        #expect(await eventually { fired.withLock { $0 } == 1 })
        withExtendedLifetime(watch) {}
    }

    @Test func theLiveSystemIsTheRealOne() async throws {
        let live = BrokerSystem.live
        #expect(live.executable != nil)
        #expect(live.files is SystemJournalFiles)
        #expect(live.power is IOKitPowerAssertions)
        let spec = TransportSpec(executable: URL(fileURLWithPath: "/usr/bin/true"), arguments: [], environment: [:], workingDirectory: URL(fileURLWithPath: "/"))
        #expect(live.makeTransport(spec) is SubprocessTransport)
        #expect(live.isAlive(getpid()))
        let pid = try live.spawn(BrokerDetach.Request(executable: "/usr/bin/true", arguments: ["true"], environment: [:], flags: BrokerDetach.flags, ready: nil))
        var status: Int32 = 0
        #expect(waitpid(pid, &status, 0) == pid)
        #expect(status == 0)
        #expect(abs(live.now().timeIntervalSinceNow) < 60)
        let before = live.clock.now()
        try await live.clock.sleep(.milliseconds(2))
        #expect(live.clock.now() - before >= .milliseconds(2))
    }
}
