import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

/// Answers every process after `delay`: a scan or a sample that does not finish in time.
private final class SlowRunner: ProcessRunning, Sendable {
    let delay: Duration

    init(_ delay: Duration) {
        self.delay = delay
    }

    func run(_ executable: URL, _ args: [String], stdin: Data?) async throws -> ProcessResult {
        try? await Task.sleep(for: delay)
        return ProcessResult(status: 0, stdout: Data(), stderr: Data())
    }
}

/// What the engine answers the supervisor's Studio reads: one health sample or one port scan
/// per call, of the sessions named, through the sources it is given, within their deadline.
/// Nothing starts, resumes or messages an agent.
@Suite struct SupervisorStudioReadsEngineTests {
    static let ownPID: Int32 = 900
    static let none = SupervisorPortScan(ports: [], skipped: 0)

    func sources(_ runner: any ProcessRunning, deadline: Duration = .seconds(30)) -> SupervisorStudioSources {
        SupervisorStudioSources(runner: runner, ownPID: Self.ownPID, deadline: deadline)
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
        #expect(await h.engine.supervisorPorts(sessionIds: [cold.id], using: sources(runner)) == Self.none)
        #expect(await h.engine.supervisorPorts(sessionIds: [], using: sources(runner)) == Self.none)
        #expect(await h.engine.supervisorPorts(sessionIds: ["nope"], using: sources(runner)) == Self.none)
        // No scan was started, and no agent either.
        #expect(runner.recorded.isEmpty)
        #expect(h.recorder.specs.isEmpty)
        #expect(await h.status(cold.id) == .idle)
    }

    @Test(.timeLimit(.minutes(1))) func theNamedSessionsPortsComeFromOneScan() async throws {
        let h = try await EngineHarness(scripts: DriveScripts.idle)
        defer { h.cleanup() }
        let id = try await h.start()
        try h.addSession(id: "cold", status: .idle)
        let runner = ports()
        let expected = SupervisorPortScan(
            ports: [SessionPort(sessionId: id, port: 8976, processName: "node", address: .loopbackV4)], skipped: 0)
        #expect(await h.engine.supervisorPorts(sessionIds: ["cold", id, id], using: sources(runner)) == expected)
        #expect(runner.recorded.map(\.executable) == ["/bin/ps", "/usr/sbin/lsof"])
        // lsof is asked about the agent's tree only, with the scanner's arguments.
        #expect(runner.recorded.last?.args == PortScanner.lsofArguments(pids: [4242, 4300]))
        // A session not named is not scanned.
        #expect(await h.engine.supervisorPorts(sessionIds: ["cold"], using: sources(runner)) == Self.none)
        #expect(runner.recorded.count == 2)
        await h.engine.stopAgent(of: id)
    }

    @Test(.timeLimit(.minutes(1))) func aScanThatFailsIsUnavailableAndNoListenerIsNone() async throws {
        let h = try await EngineHarness(scripts: DriveScripts.idle)
        defer { h.cleanup() }
        let id = try await h.start()
        // lsof finds nothing (exit 1): no ports. lsof fails otherwise: unavailable.
        #expect(await h.engine.supervisorPorts(sessionIds: [id], using: sources(ports(lsof: PortCommandRunner.status(1)))) == Self.none)
        #expect(await h.engine.supervisorPorts(sessionIds: [id], using: sources(ports(lsof: PortCommandRunner.status(2)))) == nil)
        let failingPS = PortCommandRunner(ps: PortCommandRunner.status(1), lsof: PortCommandRunner.ok(""))
        #expect(await h.engine.supervisorPorts(sessionIds: [id], using: sources(failingPS)) == nil)
        #expect(failingPS.recorded.count == 1)
        // The agent's process is gone from the table, or is the app itself: nothing to ask lsof.
        let gone = ports(ps: "1 0\n5000 1\n")
        #expect(await h.engine.supervisorPorts(sessionIds: [id], using: sources(gone)) == Self.none)
        #expect(gone.recorded.count == 1)
        let own = SupervisorStudioSources(runner: ports(), ownPID: 4242)
        #expect(await h.engine.supervisorPorts(sessionIds: [id], using: own) == Self.none)
        // Without a runner, or a store, there is nothing to say.
        #expect(await h.engine.supervisorPorts(sessionIds: [id], using: .none) == nil)
        try h.store.rawDatabase.execute("DROP TABLE sessions")
        #expect(await h.engine.supervisorPorts(sessionIds: [id], using: sources(ports())) == nil)
        await h.engine.stopAgent(of: id)
    }

    @Test(.timeLimit(.minutes(1))) func aTmuxThatFailsIsUnavailableNotNoPorts() async throws {
        let h = try EngineHarness(respond: { _ in ProcessResult(status: 1, stdout: Data(), stderr: Data("no".utf8)) })
        defer { h.cleanup() }
        let terminal = try h.addSession(status: .idle).with(drive: .terminal)
        try h.store.upsert(terminal)
        let runner = ports()
        #expect(await h.engine.supervisorPorts(sessionIds: [terminal.id], using: sources(runner)) == nil)
        #expect(runner.recorded.isEmpty)
        // tmux answers: the panes are the roots.
        let panes = try EngineHarness(respond: { _ in
            ProcessResult(status: 0, stdout: Data("\(terminal.name) 4242\nother 5000\n".utf8), stderr: Data())
        })
        defer { panes.cleanup() }
        try panes.store.upsert(terminal)
        #expect(await panes.engine.supervisorPorts(sessionIds: [terminal.id], using: sources(ports()))?.ports.map(\.port) == [8976])
    }

    @Test(.timeLimit(.minutes(1))) func aTerminalSessionWithoutAListedPaneHasNoProcesses() async throws {
        let h = try EngineHarness(respond: { _ in ProcessResult(status: 0, stdout: Data("other 5000\n".utf8), stderr: Data()) })
        defer { h.cleanup() }
        let terminal = try h.addSession(status: .idle).with(drive: .terminal)
        try h.store.upsert(terminal)
        #expect(await h.engine.strictRoots(of: [terminal]) == [terminal.id: []])
        let runner = ports()
        #expect(await h.engine.supervisorPorts(sessionIds: [terminal.id], using: sources(runner)) == Self.none)
        #expect(runner.recorded.isEmpty)
    }

    /// A transport that does not say which process it runs in time makes the scan
    /// unavailable; one that is gone, or says pid 0, has no processes.
    @Test(.timeLimit(.minutes(1)), arguments: [IdentityAnswer.slow, .none, .zero])
    func aTransportThatCannotSayIsUnavailable(_ answer: IdentityAnswer) async throws {
        var (runtime, _) = ScriptedRuntime.runtime(scripts: DriveScripts.idle, clock: { Date() }, drivers: DriveScripts.drivers)
        let make = runtime.makeTransport
        runtime.makeTransport = { IdentityTransport(inner: make($0), answer: answer) }
        let h = try EngineHarness(timeline: DriveScripts.timeline(), runtime: runtime)
        defer { h.cleanup() }
        try await h.engine.start()
        let id = try await h.start()
        let scan = await h.engine.supervisorPorts(sessionIds: [id], using: sources(ports()))
        #expect(scan == (answer == .slow ? nil : Self.none))
    }

    @Test(.timeLimit(.minutes(1))) func oneCallWaitsNoLongerThanItsDeadline() async throws {
        let h = try await EngineHarness(scripts: DriveScripts.idle)
        defer { h.cleanup() }
        let id = try await h.start()
        // The runner answers only after an hour, so a call that comes back at all came back at
        // its deadline. The bound on the time is generous on purpose: a busy machine stretched
        // the 200 ms deadline past 2 s in a loaded gate; two minutes is far below the hour.
        let slow = sources(SlowRunner(.seconds(3_600)), deadline: .milliseconds(200))
        let began = ContinuousClock.now
        #expect(await h.engine.supervisorPorts(sessionIds: [id], using: slow) == nil)
        #expect(await h.engine.supervisorHealth(sessionIds: [id], using: slow) == nil)
        #expect(ContinuousClock.now - began < .seconds(120))
        await h.engine.stopAgent(of: id)
    }

    @Test func oneScanSkipsAnOwnerThatDoesNotFitAndTriesTheNext() async throws {
        let many = (1...600).map { "\($0 + 10) 2" }.joined(separator: "\n")
        let lsof = "p11\ncno\u{07}de\nn127.0.0.1:3000\np3\ncnode\nn127.0.0.1:4000\n"
        let runner = ports(ps: "1 0\n2 1\n3 1\n4 1\n" + many, lsof: PortCommandRunner.ok(lsof))
        // a: 2 and its children, cut at 512; d the same again; b: 3 alone; c is gone.
        let roots: [(id: String, roots: [Int32])] = [("a", [2]), ("c", [7]), ("d", [2]), ("b", [3])]
        let result = try await PortScanner.scan(roots: roots, runner: runner, ownPID: 0, maxPIDs: 600)
        #expect(result.skipped == ["d"])
        // b was still scanned after d did not fit; a's command held a control character: unknown.
        #expect(result.ports == [
            SessionPort(sessionId: "a", port: 3000, processName: PortFilter.unknownName, address: .loopbackV4),
            SessionPort(sessionId: "b", port: 4000, processName: "node", address: .loopbackV4),
        ])
        #expect(runner.recorded.last?.args.dropLast(2).last?.split(separator: ",").count == ProcessTree.maxDescendants + 1)
        // Nothing fits: no lsof.
        let none = ports(ps: "1 0\n2 1\n" + many)
        #expect(try await PortScanner.scan(roots: [("a", [2])], runner: none, ownPID: 0, maxPIDs: 10).skipped == ["a"])
        #expect(none.recorded.count == 1)
    }

    @Test(.timeLimit(.minutes(1))) func healthIsOneFreshSampleOfTheNamedSessions() async throws {
        let h = try await EngineHarness(scripts: DriveScripts.idle)
        defer { h.cleanup() }
        let id = try await h.start()
        await h.engine.useHousekeeping(probe: .system, volume: { _ in (total: 400, free: 100) })
        let ps = "1 0 0.0 100 01:00\n4242 1 12.5 2048 00:10\n4300 4242 2.5 1024 00:05\n"
        let health = try #require(await h.engine.supervisorHealth(sessionIds: [id], using: sources(HealthProbes(ps: ps))))
        #expect(health.sessions.map(\.sessionId) == [id])
        #expect(health.sessions.first?.processCount == 2)
        // A session not named is not measured.
        #expect(await h.engine.supervisorHealth(sessionIds: ["other"], using: sources(HealthProbes(ps: ps)))?.sessions == [])
        // The disk is read only once housekeeping knows the home folder.
        #expect(health.diskFreeBytes == nil)
        await h.engine.configureHousekeeping(home: h.projectPath)
        #expect(await h.engine.supervisorHealth(sessionIds: [id], using: sources(HealthProbes(ps: ps)))?.diskFreeBytes == 100)
        #expect(await h.engine.supervisorHealth(sessionIds: [id], using: .none) == nil)
        #expect(h.recorder.specs.count == 1)
        await h.engine.stopAgent(of: id)
    }

    @Test(.timeLimit(.minutes(1))) func theAppAccessReadsThroughTheEngineAndNothingWithoutOne() async throws {
        let h = try await EngineHarness(scripts: [:])
        defer { h.cleanup() }
        let engine = h.engine
        let access = SupervisorAppAccess.reading({ engine }, studio: sources(HealthProbes(ps: "")))
        #expect(await access.health([]) != nil)
        #expect(await access.ports([]) == Self.none)
        let none = SupervisorAppAccess.reading({ engine }, studio: .none)
        #expect(await none.health([]) == nil)
        #expect(await none.ports(["s-1"]) == nil)
        let gone = SupervisorAppAccess.reading({ nil }, studio: sources(HealthProbes(ps: "")))
        #expect(await gone.health([]) == nil)
        #expect(await gone.ports([]) == nil)
        #expect(SupervisorStudioSources(runner: nil).deadline == SupervisorStudioSources.standardDeadline)
    }
}
