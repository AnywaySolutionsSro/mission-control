import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

/// What the engine answers the supervisor's Studio reads: one health sample or one port scan
/// per call, through the sources it is given, over the processes it already knows. Nothing
/// starts, resumes or messages an agent.
@Suite struct SupervisorStudioReadsEngineTests {
    static let ownPID: Int32 = 900

    func sources(_ runner: any ProcessRunning) -> SupervisorStudioSources {
        SupervisorStudioSources(runner: runner, ownPID: Self.ownPID)
    }

    func ports(ps: String = ProcessSourceTests.tree, lsof: ProcessResult = PortCommandRunner.ok(ProcessSourceTests.listeners))
        -> PortCommandRunner
    {
        PortCommandRunner(ps: PortCommandRunner.ok(ps), lsof: lsof)
    }

    @Test(.timeLimit(.minutes(1))) func aSessionWithNoProcessHasNoPorts() async throws {
        let h = try await EngineHarness(scripts: [:])
        defer { h.cleanup() }
        let cold = try h.addSession(id: "cold", status: .idle)
        let runner = ports()
        #expect(await h.engine.supervisorPorts(sessionId: cold.id, using: sources(runner)) == [])
        #expect(await h.engine.supervisorPorts(sessionId: nil, using: sources(runner)) == [])
        #expect(await h.engine.supervisorPorts(sessionId: "nope", using: sources(runner)) == [])
        // No scan was started, and no agent either.
        #expect(runner.recorded.isEmpty)
        #expect(h.recorder.specs.isEmpty)
        #expect(await h.status(cold.id) == .idle)
    }

    @Test(.timeLimit(.minutes(1))) func everySessionsPortsComeFromOneScan() async throws {
        let h = try await EngineHarness(scripts: DriveScripts.idle)
        defer { h.cleanup() }
        let id = try await h.start()
        try h.addSession(id: "cold", status: .idle)
        let runner = ports()
        let expected = [SessionPort(sessionId: id, port: 8976, processName: "node", address: .loopbackV4)]
        #expect(await h.engine.supervisorPorts(sessionId: nil, using: sources(runner)) == expected)
        #expect(runner.recorded.map(\.executable) == ["/bin/ps", "/usr/sbin/lsof"])
        // lsof is asked about the agent's tree only, with the scanner's arguments.
        #expect(runner.recorded.last?.args == PortScanner.lsofArguments(pids: [4242, 4300]))
        #expect(await h.engine.supervisorPorts(sessionId: id, using: sources(runner)) == expected)
        #expect(await h.engine.supervisorPorts(sessionId: "cold", using: sources(runner)) == [])
        #expect(runner.recorded.count == 4)
        await h.engine.stopAgent(of: id)
    }

    @Test(.timeLimit(.minutes(1))) func aScanThatFailsIsUnavailableAndNoListenerIsNone() async throws {
        let h = try await EngineHarness(scripts: DriveScripts.idle)
        defer { h.cleanup() }
        let id = try await h.start()
        // lsof finds nothing (exit 1): no ports. lsof fails otherwise: unavailable.
        #expect(await h.engine.supervisorPorts(sessionId: id, using: sources(ports(lsof: PortCommandRunner.status(1)))) == [])
        #expect(await h.engine.supervisorPorts(sessionId: id, using: sources(ports(lsof: PortCommandRunner.status(2)))) == nil)
        let failingPS = PortCommandRunner(ps: PortCommandRunner.status(1), lsof: PortCommandRunner.ok(""))
        #expect(await h.engine.supervisorPorts(sessionId: id, using: sources(failingPS)) == nil)
        #expect(failingPS.recorded.count == 1)
        // The agent's process is gone from the table, or is the app itself: nothing to ask lsof.
        let gone = ports(ps: "1 0\n5000 1\n")
        #expect(await h.engine.supervisorPorts(sessionId: id, using: sources(gone)) == [])
        #expect(gone.recorded.count == 1)
        let own = SupervisorStudioSources(runner: ports(), ownPID: 4242)
        #expect(await h.engine.supervisorPorts(sessionId: id, using: own) == [])
        // Without a runner, or a store, there is nothing to say.
        #expect(await h.engine.supervisorPorts(sessionId: id, using: .none) == nil)
        try h.store.rawDatabase.execute("DROP TABLE sessions")
        #expect(await h.engine.supervisorPorts(sessionId: nil, using: sources(ports())) == nil)
        await h.engine.stopAgent(of: id)
    }

    @Test func aScanStopsTakingSessionsAtItsProcessCap() {
        let many = (1...3_000).map { "\($0 + 10) 2" }.joined(separator: "\n")
        let tree = ProcessTree(psOutput: "1 0\n2 1\n3 1\n4 1\n" + many)
        // Session a has 512 processes (2 and its children, cut), b 1, c is gone, d 512 again.
        let roots: [String: [Int32]] = ["a": [2], "b": [3], "c": [7], "d": [2]]
        let trees = HostEngine.processTrees(["a", "c", "b", "x", "d"], roots: roots, tree: tree, ownPID: 0)
        #expect(trees.map(\.id) == ["a", "b", "d"])
        #expect(trees.map(\.pids.count) == [ProcessTree.maxDescendants, 1, ProcessTree.maxDescendants])
        let capped = (0..<10).map { "s\($0)" }
        let full = HostEngine.processTrees(capped, roots: Dictionary(uniqueKeysWithValues: capped.map { ($0, [Int32(2)]) }), tree: tree, ownPID: 0)
        #expect(full.count == HostEngine.maxScannedPIDs / ProcessTree.maxDescendants)
    }

    @Test(.timeLimit(.minutes(1))) func healthIsOneFreshSampleOfTheEnginesSessions() async throws {
        let h = try await EngineHarness(scripts: DriveScripts.idle)
        defer { h.cleanup() }
        let id = try await h.start()
        await h.engine.useHousekeeping(probe: .system, volume: { _ in (total: 400, free: 100) })
        let ps = "1 0 0.0 100 01:00\n4242 1 12.5 2048 00:10\n4300 4242 2.5 1024 00:05\n"
        let health = try #require(await h.engine.supervisorHealth(using: sources(HealthProbes(ps: ps))))
        #expect(health.sessions.map(\.sessionId) == [id])
        #expect(health.sessions.first?.processCount == 2)
        // The disk is read only once housekeeping knows the home folder.
        #expect(health.diskFreeBytes == nil)
        await h.engine.configureHousekeeping(home: h.projectPath)
        #expect(await h.engine.supervisorHealth(using: sources(HealthProbes(ps: ps)))?.diskFreeBytes == 100)
        #expect(await h.engine.supervisorHealth(using: .none) == nil)
        #expect(h.recorder.specs.count == 1)
        await h.engine.stopAgent(of: id)
    }

    @Test(.timeLimit(.minutes(1))) func theAppAccessReadsThroughTheEngineAndNothingWithoutOne() async throws {
        let h = try await EngineHarness(scripts: [:])
        defer { h.cleanup() }
        let engine = h.engine
        let access = SupervisorAppAccess.reading({ engine }, studio: sources(HealthProbes(ps: "")))
        #expect(await access.health() != nil)
        #expect(await access.ports(nil) == [])
        let none = SupervisorAppAccess.reading({ engine }, studio: .none)
        #expect(await none.health() == nil)
        #expect(await none.ports("s-1") == nil)
        let gone = SupervisorAppAccess.reading { nil }
        #expect(await gone.health() == nil)
        #expect(await gone.ports(nil) == nil)
        // The app's own sources run real processes, which tests refuse.
        #expect(SupervisorStudioSources.live().runner != nil && SupervisorStudioSources.live().ownPID == getpid())
    }
}
