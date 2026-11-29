import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

/// I5: the processes health and ports look under come from the session's transport, or
/// from its terminal window's panes, never from a pane of a structured session.
@Suite struct ProcessSourceTests {
    /// What `ps -A -o pid=,ppid=` shows: the agent 4242 with a dev server 4300 under it, and
    /// another program's 5000.
    static let tree = "1 0\n4242 1\n4300 4242\n5000 1\n"

    /// `lsof -F pcn` with listeners of the dev server and of the other program.
    static let listeners = "p4300\ncnode\nn127.0.0.1:8976\np5000\ncother\nn127.0.0.1:9999\n"

    @Test func aDrivenSessionsRootIsItsAgentsProcess() async throws {
        let h = try await EngineHarness(scripts: DriveScripts.idle)
        defer { h.cleanup() }
        let id = try await h.start()
        #expect(await h.engine.rootPIDs(of: id) == [ScriptedTransport.defaultIdentity.pid])
        // No tmux is asked for a driven session.
        #expect(!h.runner.calls.contains { $0.first == "list-panes" })
    }

    @Test func aTerminalSessionsRootsAreItsPanes() async throws {
        let h = try EngineHarness(respond: { args in
            ProcessResult(status: 0, stdout: Data((args.first == "list-panes" ? "77\n78\n" : "").utf8), stderr: Data())
        })
        defer { h.cleanup() }
        let session = try h.addSession(status: .idle).with(drive: .terminal)
        try h.store.upsert(session)
        #expect(await h.engine.rootPIDs(of: session.id) == [77, 78])
        #expect(h.runner.calls == [["list-panes", "-s", "-t", "=" + session.name, "-F", "#{pane_pid}"]])
    }

    @Test func aColdUnknownOrUnreadableSessionHasNoRoots() async throws {
        let h = try EngineHarness(respond: { _ in ProcessResult(status: 1, stdout: Data(), stderr: Data("no".utf8)) })
        defer { h.cleanup() }
        try h.addSession(status: .idle)
        #expect(await h.engine.rootPIDs(of: "s-1") == [])
        #expect(await h.engine.rootPIDs(of: "nope") == [])
        // A terminal session whose tmux fails has none either.
        try h.store.upsert(try #require(try h.session()).with(drive: .terminal))
        #expect(await h.engine.rootPIDs(of: "s-1") == [])
        #expect(h.runner.calls.count == 1)
    }

    @Test func aTerminalSessionsRootsAreBounded() async throws {
        let many = (1...(HostEngine.maxRootPIDs + 10)).map(String.init).joined(separator: "\n")
        let h = try EngineHarness(respond: { _ in ProcessResult(status: 0, stdout: Data(many.utf8), stderr: Data()) })
        defer { h.cleanup() }
        try h.store.upsert(try h.addSession(status: .idle).with(drive: .terminal))
        #expect(await h.engine.rootPIDs(of: "s-1").count == HostEngine.maxRootPIDs)
    }

    @Test func thePortScannerFindsAListenerUnderTheAgentsProcess() async throws {
        let h = try await EngineHarness(scripts: DriveScripts.idle)
        defer { h.cleanup() }
        let id = try await h.start()
        let runner = PortCommandRunner(ps: PortCommandRunner.ok(Self.tree), lsof: PortCommandRunner.ok(Self.listeners))
        let watcher = h.engine.makePortWatcher(runner: runner)
        let client = SentPorts()
        await watcher.watch(id, client: UUID(), send: client.send)
        #expect(await client.waitFor(1))
        #expect(client.all.first == .ports(
            sessionId: id, ports: [SessionPort(sessionId: id, port: 8976, processName: "node", address: .loopbackV4)]))
        // Only the agent's tree is asked about.
        #expect(runner.recorded.last?.args.contains("4242,4300") == true)
        await watcher.unwatch(id, client: UUID())
    }

    @Test func healthCountsEachSessionsProcesses() async throws {
        let h = try await EngineHarness(scripts: DriveScripts.idle)
        defer { h.cleanup() }
        let id = try await h.start()
        try h.addSession(id: "cold", status: .idle)
        let refs = try #require(await h.engine.healthSessions())
        #expect(Set(refs.map(\.roots)) == [[4242], []])
        #expect(refs.first { $0.id == id }?.name == (try h.session(id))?.name)
        let ps = "1 0 0.0 100 01:00\n4242 1 12.5 2048 00:10\n4300 4242 2.5 1024 00:05\n"
        let monitor = HealthMonitor.forHost(engine: h.engine, runner: HealthProbes(ps: ps), home: "/nonexistent")
        var health: StudioHealth?
        for await sample in await monitor.watch() {
            health = sample
            break
        }
        #expect(health?.agentProcessCount == 1)
        #expect(health?.sessions.map(\.sessionId) == [id])
        #expect(health?.sessions.first?.processCount == 2)
        // A store that cannot be read: no sessions and no count.
        try h.store.rawDatabase.execute("DROP TABLE sessions")
        #expect(await h.engine.healthSessions() == nil)
    }
}

extension ProcessSourceTests {
    /// Every terminal session's panes come from one tmux call, a driven session's process
    /// from its transport, and a cold session has none.
    @Test func healthAsksTmuxOnceForEveryTerminalSession() async throws {
        let h = try EngineHarness(respond: { args in
            let text = args.first == "list-panes" ? "mc-demo-a 77\nmc-demo-a 78\nmc-demo-b 90\nother 5\nbad\nmc-demo-b 0\n" : ""
            return ProcessResult(status: 0, stdout: Data(text.utf8), stderr: Data())
        })
        defer { h.cleanup() }
        for (id, name) in [("a", "mc-demo-a"), ("b", "mc-demo-b"), ("c", "mc-demo-c")] {
            let session = SessionInfo(
                id: id, name: name, projectPath: h.projectPath, status: .idle, lastActivity: h.clock.now, task: nil, agent: .claude)
            try h.store.upsert(session.with(drive: .terminal))
        }
        try h.addSession(id: "cold", status: .idle)
        let refs = try #require(await h.engine.healthSessions())
        #expect(Dictionary(uniqueKeysWithValues: refs.map { ($0.id, $0.roots) }) == ["a": [77, 78], "b": [90], "c": [], "cold": []])
        #expect(h.runner.calls == [["list-panes", "-a", "-F", "#{session_name} #{pane_pid}"]])
    }

    /// Without a terminal session tmux is not asked at all; a tmux that fails gives none.
    @Test func healthAsksNoTmuxWithoutTerminalSessions() async throws {
        let h = try EngineHarness(respond: { _ in ProcessResult(status: 1, stdout: Data(), stderr: Data()) })
        defer { h.cleanup() }
        try h.addSession(status: .idle)
        #expect(try #require(await h.engine.healthSessions()).map(\.roots) == [[]])
        #expect(h.runner.calls.isEmpty)
        try h.store.upsert(try #require(try h.session()).with(drive: .terminal))
        #expect(try #require(await h.engine.healthSessions()).map(\.roots) == [[]])
        #expect(h.runner.calls.count == 1)
    }

    /// A transport that does not say which process it runs in time (one still attaching to
    /// its broker) does not hold the sample: that session has no roots this time.
    @Test(arguments: [IdentityAnswer.slow, .none, .zero])
    func aTransportWithoutAProcessHasNoRoots(_ answer: IdentityAnswer) async throws {
        var (runtime, _) = ScriptedRuntime.runtime(scripts: DriveScripts.idle, clock: { Date() }, drivers: DriveScripts.drivers)
        let make = runtime.makeTransport
        runtime.makeTransport = { IdentityTransport(inner: make($0), answer: answer) }
        let h = try EngineHarness(timeline: DriveScripts.timeline(), runtime: runtime)
        defer { h.cleanup() }
        try await h.engine.start()
        let id = try await h.start()
        let began = ContinuousClock.now
        #expect(try #require(await h.engine.healthSessions()).first { $0.id == id }?.roots == [])
        #expect(await h.engine.rootPIDs(of: id) == [])
        #expect(ContinuousClock.now - began < .seconds(30))
    }

    @Test func theAppsScannerRunsTheRealCommands() {
        #expect(PortScanner.liveRunner() is SystemProcessRunner)
    }
}

enum IdentityAnswer: Sendable, CustomTestStringConvertible {
    case slow, none, zero
    var testDescription: String { "\(self)" }
}

/// A transport that answers `identity()` truly once (the engine records the process at
/// spawn), then late, with nothing, or with pid 0.
final class IdentityTransport: AgentTransport, Sendable {
    let inner: any AgentTransport
    let answer: IdentityAnswer
    private let asked = Mutex(0)

    init(inner: any AgentTransport, answer: IdentityAnswer) {
        self.inner = inner
        self.answer = answer
    }

    func start() throws(TransportFailure) -> AsyncStream<TransportEvent> { try inner.start() }
    func write(_ line: Data) async throws(TransportFailure) { try await inner.write(line) }
    func closeInput() async { await inner.closeInput() }
    func stop(grace: Duration) async -> AgentExit { await inner.stop(grace: grace) }

    func identity() async -> ProcessIdentity? {
        let first = asked.withLock { count in
            count += 1
            return count == 1
        }
        if first { return await inner.identity() }
        switch answer {
        case .slow:
            try? await Task.sleep(for: .seconds(60))
            return await inner.identity()
        case .none: return nil
        case .zero: return ProcessIdentity(pid: 0, pgid: 0, startedAt: Date(timeIntervalSince1970: 0))
        }
    }
}

/// Answers `ps` with a table and every other probe with a failure.
final class HealthProbes: ProcessRunning, Sendable {
    let ps: String

    init(ps: String) {
        self.ps = ps
    }

    func run(_ executable: URL, _ args: [String], stdin: Data?) async throws -> ProcessResult {
        executable.lastPathComponent == "ps"
            ? ProcessResult(status: 0, stdout: Data(ps.utf8), stderr: Data())
            : ProcessResult(status: 1, stdout: Data(), stderr: Data())
    }
}
