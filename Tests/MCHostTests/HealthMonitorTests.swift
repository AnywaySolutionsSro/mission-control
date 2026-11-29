import Foundation
import MCProtocol
import MCSocket
import Synchronization
import Testing
@testable import MCHost

/// Answers each probe by its executable's name.
private final class ProbeRunner: ProcessRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [[String]] = []
    let outputs: [String: ProcessResult]

    init(_ outputs: [String: String], failing: Set<String> = []) {
        var results: [String: ProcessResult] = [:]
        for (name, text) in outputs {
            results[name] = ProcessResult(status: failing.contains(name) ? 1 : 0, stdout: Data(text.utf8), stderr: Data())
        }
        self.outputs = results
    }

    var recorded: [[String]] { lock.withLock { calls } }

    func run(_ executable: URL, _ args: [String], stdin: Data?) async throws -> ProcessResult {
        lock.withLock { calls.append([executable.lastPathComponent] + args) }
        guard let result = outputs[executable.lastPathComponent] else { throw ProcessRunnerError.timedOut }
        return result
    }
}

private let tools = HealthSampler.Tools()
private let at = Date(timeIntervalSince1970: 1_794_700_000)

private func sampler(_ runner: ProcessRunning, sessions: [HealthSessionRef]? = [], codex: CodexLimits? = nil) -> HealthSampler {
    HealthSampler(
        runner: runner, tools: tools, home: "/nonexistent", sessions: { sessions }, clock: { at },
        thermalState: { 2 }, diskSpace: { (free: 50, total: 200) }, codexLimits: { codex })
}

@Suite(.realProcesses) struct HealthSamplerTests {
    @Test func aSampleCombinesEveryProbe() async throws {
        let runner = ProbeRunner(["sysctl": HealthFixtures.sysctl, "vm_stat": HealthFixtures.vmStat, "ps": HealthFixtures.ps])
        let codex = CodexLimits(primary: UsageWindow(usedPercent: 3, resetsAt: nil, windowMinutes: nil, observedAt: at), secondary: nil, planType: nil)
        // s-1's agent runs as 100; s-2's process (404) is gone; s-3 has no agent.
        let sessions = [
            HealthSessionRef(id: "s-1", name: "mc-a", roots: [100]), HealthSessionRef(id: "s-2", name: "mc-gone", roots: [404]),
            HealthSessionRef(id: "s-3", name: "mc-cold", roots: []),
        ]
        let health = await sampler(runner, sessions: sessions, codex: codex).sample()
        #expect(health.sampledAt == at)
        #expect(abs((health.cpuPercent ?? 0) - 132.7 / 18) < 1e-9)
        #expect(health.memoryTotalBytes == 137_438_953_472)
        #expect(health.memoryUsedBytes == HealthParsers.memoryUsed(vmStat: HealthFixtures.vmStat))
        #expect(health.memoryPressure == .warning)
        #expect(health.diskFreeBytes == 50)
        #expect(health.diskTotalBytes == 200)
        #expect(health.thermal == .serious)
        #expect(health.uptimeSeconds == 32_558.0)
        #expect(health.agentProcessCount == 1)
        #expect(health.sessions.map(\.sessionId) == ["s-1"])
        #expect(health.sessions.first?.processCount == 3)
        #expect(health.codex == codex)
        #expect(runner.recorded.contains(["ps", "-axo", "pid=,ppid=,pcpu=,rss=,etime="]))
        // No tmux is asked: the sessions' processes come with them.
        #expect(runner.recorded.map(\.first) == ["sysctl", "vm_stat", "ps"])
    }

    @Test func failingProbesLeaveTheirPartOut() async {
        let runner = ProbeRunner(["sysctl": HealthFixtures.sysctl, "ps": ""], failing: ["sysctl"])
        let health = await sampler(runner).sample()
        #expect(health.cpuPercent == nil)
        #expect(health.memoryUsedBytes == nil)
        #expect(health.memoryTotalBytes == nil)
        #expect(health.memoryPressure == .unknown)
        #expect(health.uptimeSeconds == nil)
        #expect(health.agentProcessCount == nil)
        #expect(health.sessions.isEmpty)
    }

    @Test func sessionsThatCannotBeReadAreNotCounted() async {
        let runner = ProbeRunner(["ps": HealthFixtures.ps])
        let health = await sampler(runner, sessions: nil).sample()
        #expect(health.cpuPercent == nil)
        #expect(health.agentProcessCount == nil)
        #expect(health.sessions.isEmpty)
        // With the sessions read, a root named twice is one process.
        let twice = [HealthSessionRef(id: "s-1", name: "a", roots: [100, 100]), HealthSessionRef(id: "s-2", name: "b", roots: [100])]
        #expect(await sampler(runner, sessions: twice).sample().agentProcessCount == 1)
    }

    @Test func theLiveDefaultsReadThisMac() async throws {
        let live = HealthSampler(runner: ProbeRunner([:]), tools: tools, home: realTemporaryDirectory(), sessions: { [] })
        let health = await live.sample()
        #expect(health.thermal != .unknown)
        let free = try #require(health.diskFreeBytes)
        #expect(free <= (health.diskTotalBytes ?? 0))
        #expect(HealthSampler.diskSpace(home: "/nonexistent/folder") == nil)
    }

    @Test func theRealProbesRunOnThisMac() async throws {
        let real = HealthSampler(runner: SystemProcessRunner(), tools: tools, home: realTemporaryDirectory(), sessions: { [] }, codexLimits: { nil })
        let health = await real.sample()
        #expect(health.cpuPercent != nil)
        #expect(health.memoryUsedBytes != nil)
        #expect(health.memoryPressure != .unknown)
        #expect((health.uptimeSeconds ?? 0) > 0)
    }
}

/// A sampler that counts its samples.
private final class Counter: Sendable {
    let value = Mutex(0)

    func next() -> StudioHealth {
        let count = value.withLock { count in
            count += 1
            return count
        }
        return StudioHealth(sampledAt: Date(timeIntervalSince1970: Double(count)))
    }
}

struct HealthMonitorTests {
    /// Takes `count` samples from a new watch, then stops watching.
    private static func take(_ count: Int, from monitor: HealthMonitor) async -> [StudioHealth] {
        var taken: [StudioHealth] = []
        for await health in await monitor.watch() {
            taken.append(health)
            if taken.count == count { break }
        }
        return taken
    }

    @Test func samplesWhileWatchedAndStopsAfterTheLastWatcher() async throws {
        let counter = Counter()
        let monitor = HealthMonitor(interval: .milliseconds(5)) { counter.next() }
        #expect(await !monitor.isSampling)
        let long = Task { await Self.take(1_000_000, from: monitor) }
        #expect(await eventually { await monitor.latest != nil })
        // A newcomer gets the latest sample at once.
        let latest = await monitor.latest
        let first = await Self.take(1, from: monitor).first
        #expect(first != nil)
        #expect(first?.sampledAt ?? .distantFuture <= (latest?.sampledAt ?? .distantPast).addingTimeInterval(1))
        #expect(await Self.take(2, from: monitor).count == 2)
        long.cancel()
        _ = await long.value
        #expect(await eventually { await monitor.watcherCount == 0 })
        #expect(await !monitor.isSampling)
        #expect(await monitor.latest == nil)
        let taken = counter.value.withLock { $0 }
        try await Task.sleep(for: .milliseconds(30))
        #expect(counter.value.withLock { $0 } <= taken + 1)
    }

    @Test func theDefaultSleepIsUsedForTheInterval() async {
        let monitor = HealthMonitor(sampler: sampler(ProbeRunner([:])), interval: .milliseconds(1))
        #expect(await Self.take(2, from: monitor).map(\.sampledAt) == [at, at])
    }

    @Test func theHostMonitorMeasuresTheEnginesSessions() async throws {
        try await withHarness { h in
            let session = try h.addSession()
            // A session without an agent has no processes to measure.
            #expect(await h.engine.healthSessions() == [HealthSessionRef(id: "s-1", name: session.name, roots: [])])
            let monitor = HealthMonitor.forHost(engine: h.engine, runner: ProbeRunner(["ps": "1 0 5.0 100 00:10"]), home: "/nonexistent")
            let health = await Self.take(1, from: monitor).first
            #expect(health?.sessions == [])
            #expect(health?.agentProcessCount == 0)
            try h.store.rawDatabase.execute("DROP TABLE sessions")
            #expect(await h.engine.healthSessions() == nil)
        }
    }
}

struct HealthWatchServerTests {
    private func withServer(
        health: HealthMonitor?, _ body: (EngineHarness, LineConnection) async throws -> Void
    ) async throws {
        let harness = try EngineHarness()
        let control = try ControlServer(engine: harness.engine, path: harness.paths.controlSocket.path, health: health)
        try control.start()
        defer {
            control.stop()
            harness.cleanup()
        }
        let client = try await UnixSocketClient.connect(path: harness.paths.controlSocket.path)
        try await body(harness, client)
        await client.close()
    }

    @Test func watchingStreamsSamplesUntilUnwatched() async throws {
        let counter = Counter()
        let monitor = HealthMonitor(interval: .milliseconds(5)) { counter.next() }
        try await withServer(health: monitor) { _, client in
            try await send(ClientMessage.watchHealth, on: client)
            try await send(ClientMessage.watchHealth, on: client)
            guard case .health? = try await readMessage(ServerMessage.self, from: client) else {
                Issue.record("expected a health sample")
                return
            }
            #expect(await monitor.watcherCount == 1)
            try await send(ClientMessage.unwatchHealth, on: client)
            #expect(await eventually { await monitor.watcherCount == 0 })
        }
    }

    @Test func closingTheConnectionStopsWatching() async throws {
        let monitor = HealthMonitor(interval: .milliseconds(5)) { StudioHealth(sampledAt: at) }
        try await withServer(health: monitor) { _, client in
            try await send(ClientMessage.watchHealth, on: client)
            _ = try await readMessage(ServerMessage.self, from: client)
            await client.close()
            #expect(await eventually { await monitor.watcherCount == 0 })
        }
    }

    @Test func withoutAMonitorHealthIsNotAvailable() async throws {
        try await withServer(health: nil) { h, client in
            try await send(ClientMessage.watchHealth, on: client)
            #expect(try await readMessage(ServerMessage.self, from: client) == .error(HealthWatch.unavailable))
            #expect(await h.engine.handle(.watchHealth) == [.error(HealthWatch.unavailable)])
            #expect(await h.engine.handle(.unwatchHealth) == [.error(HealthWatch.unavailable)])
        }
    }
}
