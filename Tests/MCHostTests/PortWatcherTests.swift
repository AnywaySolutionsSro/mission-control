import Foundation
import MCProtocol
import MCSocket
import Synchronization
import Testing
@testable import MCHost

/// Answers scans from a settable table; can hold scans until released, or fail them.
final class FakePortScanner: PortScanning, Sendable {
    private struct State {
        var results: [String: [SessionPort]] = [:]
        var scans: [String] = []
        var held = false
        var waiting: [CheckedContinuation<Void, Never>] = []
        var fails = false
    }

    private let state = Mutex(State())

    var scans: [String] { state.withLock { $0.scans } }

    func set(_ sessionId: String, _ ports: [SessionPort]) {
        state.withLock { $0.results[sessionId] = ports }
    }

    func fail() { state.withLock { $0.fails = true } }
    func hold() { state.withLock { $0.held = true } }

    func release() {
        let waiting = state.withLock { state in
            state.held = false
            defer { state.waiting = [] }
            return state.waiting
        }
        waiting.forEach { $0.resume() }
    }

    func scan(sessionId: String, tmuxName: String) async throws -> [SessionPort] {
        state.withLock { $0.scans.append(sessionId) }
        await withCheckedContinuation { continuation in
            let held = state.withLock { state in
                if state.held { state.waiting.append(continuation) }
                return state.held
            }
            if !held { continuation.resume() }
        }
        return try state.withLock { state in
            if state.fails { throw PortScanError.commandFailed("boom") }
            return state.results[sessionId] ?? []
        }
    }
}

/// What one client was sent.
final class SentPorts: Sendable {
    private let messages = Mutex<[ServerMessage]>([])

    var all: [ServerMessage] { messages.withLock { $0 } }

    var send: PortWatcher.Send {
        { message in self.messages.withLock { $0.append(message) } }
    }

    func waitFor(_ count: Int) async -> Bool {
        await eventually { self.all.count >= count }
    }
}

private func port(_ number: Int, _ session: String = "s-1") -> SessionPort {
    SessionPort(sessionId: session, port: number, processName: "node", address: .loopbackV4)
}

/// Drops `clients`, so the watcher's loop ends at its next wake instead of rescanning for the
/// rest of the run: a loop left behind keeps pooled threads busy in every later test (FLK23).
func stopWatching(_ watcher: PortWatcher, _ clients: [UUID]) async {
    for client in clients { await watcher.drop(client: client) }
    #expect(await watcher.watchedSessions.isEmpty)
}

private func makeWatcher(
    _ scanner: FakePortScanner,
    sessions: Set<String> = ["s-1", "s-2"],
    interval: Duration = .milliseconds(20),
    sleep: (@Sendable (Duration) async throws -> Void)? = nil,
    log: @escaping @Sendable (String) -> Void = { _ in }
) -> PortWatcher {
    PortWatcher(
        scanner: scanner,
        resolve: { sessions.contains($0) ? "mc-" + $0 : nil },
        interval: interval,
        sleep: sleep ?? { try await Task.sleep(for: $0) },
        log: log)
}

struct PortWatcherTests {
    @Test func aWatchReportsTheScanAndThenOnlyChanges() async {
        let scanner = FakePortScanner()
        scanner.set("s-1", [port(4321)])
        let watcher = makeWatcher(scanner)
        let client = SentPorts()
        let id = UUID()
        await watcher.watch("s-1", client: id, send: client.send)
        #expect(await client.waitFor(1))
        #expect(client.all == [.ports(sessionId: "s-1", ports: [port(4321)])])
        // Rescans with the same result say nothing.
        #expect(await eventually { scanner.scans.count >= 3 })
        #expect(client.all.count == 1)
        scanner.set("s-1", [port(4321), port(5173)])
        #expect(await client.waitFor(2))
        #expect(client.all.last == .ports(sessionId: "s-1", ports: [port(4321), port(5173)]))
        await watcher.drop(client: id)
        #expect(await eventually { await !watcher.isRunning })
    }

    @Test func aSecondWatcherGetsTheLastResultAtOnce() async {
        let scanner = FakePortScanner()
        scanner.set("s-1", [port(3000)])
        let watcher = makeWatcher(scanner, interval: .seconds(60))
        let first = SentPorts()
        let (one, two) = (UUID(), UUID())
        await watcher.watch("s-1", client: one, send: first.send)
        #expect(await first.waitFor(1))
        let scansBefore = scanner.scans.count
        let second = SentPorts()
        await watcher.watch("s-1", client: two, send: second.send)
        #expect(second.all == [.ports(sessionId: "s-1", ports: [port(3000)])])
        #expect(scanner.scans.count == scansBefore)
        await stopWatching(watcher, [one, two])
    }

    @Test func everyWatcherHearsOfAChange() async {
        let scanner = FakePortScanner()
        let watcher = makeWatcher(scanner, interval: .seconds(60))
        let (a, b) = (SentPorts(), SentPorts())
        let (one, two) = (UUID(), UUID())
        await watcher.watch("s-1", client: one, send: a.send)
        #expect(await a.waitFor(1))
        await watcher.watch("s-1", client: two, send: b.send)
        scanner.set("s-1", [port(8080)])
        await watcher.refresh("s-1")
        #expect(a.all.last == .ports(sessionId: "s-1", ports: [port(8080)]))
        #expect(b.all == [.ports(sessionId: "s-1", ports: []), .ports(sessionId: "s-1", ports: [port(8080)])])
        await stopWatching(watcher, [one, two])
    }

    @Test func scansOfOneSessionNeverOverlap() async {
        let scanner = FakePortScanner()
        scanner.hold()
        let watcher = makeWatcher(scanner, interval: .seconds(60))
        let client = SentPorts()
        let id = UUID()
        await watcher.watch("s-1", client: id, send: client.send)
        #expect(await eventually { scanner.scans.count == 1 })
        await watcher.refresh("s-1")
        await watcher.refresh("s-1")
        #expect(scanner.scans.count == 1)
        scanner.release()
        #expect(await client.waitFor(1))
        await stopWatching(watcher, [id])
    }

    @Test func anUnwatchedSessionIsNotScannedOrReported() async {
        let scanner = FakePortScanner()
        scanner.hold()
        let watcher = makeWatcher(scanner, interval: .seconds(60))
        let client = SentPorts()
        let id = UUID()
        await watcher.watch("s-1", client: id, send: client.send)
        #expect(await eventually { scanner.scans.count == 1 })
        await watcher.unwatch("s-1", client: id)
        scanner.release()
        await watcher.refresh("s-1")
        try? await Task.sleep(for: .milliseconds(50))
        #expect(client.all.isEmpty)
        #expect(scanner.scans.count == 1)
        #expect(await watcher.watchedSessions.isEmpty)
        // Unwatching what was never watched is harmless.
        await watcher.unwatch("s-9", client: id)
    }

    @Test func anEndedSessionIsReportedEmptyOnceAndForgotten() async {
        let scanner = FakePortScanner()
        let watcher = makeWatcher(scanner, sessions: [])
        let client = SentPorts()
        await watcher.watch("s-1", client: UUID(), send: client.send)
        #expect(await client.waitFor(1))
        #expect(client.all == [.ports(sessionId: "s-1", ports: [])])
        #expect(await eventually { await watcher.watchedSessions.isEmpty })
        #expect(await eventually { await !watcher.isRunning })
        #expect(scanner.scans.isEmpty)
    }

    @Test func aFailedScanIsLoggedAndReportsNoPorts() async {
        let scanner = FakePortScanner()
        scanner.fail()
        let logged = Mutex<[String]>([])
        let watcher = makeWatcher(scanner, interval: .seconds(60), log: { line in logged.withLock { $0.append(line) } })
        let client = SentPorts()
        let (one, two) = (UUID(), UUID())
        await watcher.watch("s-2", client: one, send: client.send)
        #expect(await client.waitFor(1))
        #expect(client.all == [.ports(sessionId: "s-2", ports: [])])
        #expect(logged.withLock { $0.first?.contains("session s-2 failed") } == true)
        // Without a log, a failure is still reported (and logged nowhere).
        let quiet = PortWatcher(scanner: scanner, resolve: { _ in "mc-s" })
        let other = SentPorts()
        await quiet.watch("s-3", client: two, send: other.send)
        #expect(await other.waitFor(1))
        await stopWatching(watcher, [one])
        await stopWatching(quiet, [two])
    }

    @Test func aClientWatchesAtMostMaxSessions() async {
        let scanner = FakePortScanner()
        let all = Set((0...PortWatcher.maxWatchesPerClient).map { "s-\($0)" } + ["s-extra"])
        let watcher = makeWatcher(scanner, sessions: all, interval: .seconds(60))
        let client = SentPorts()
        let id = UUID()
        for index in 0..<PortWatcher.maxWatchesPerClient {
            await watcher.watch("s-\(index)", client: id, send: client.send)
        }
        // Watching one of them again is fine; a new one is refused.
        await watcher.watch("s-0", client: id, send: client.send)
        // The refusal names the watch it answers (OLD3); a client's writer sends it in its form.
        let refusal = ServerMessage.failure(HostError(
            .busy, message: PortWatcher.tooManyWatches,
            subject: HostErrorSubject(request: "watchPorts", sessionId: "s-extra")))
        #expect(!client.all.contains(refusal))
        await watcher.watch("s-extra", client: id, send: client.send)
        #expect(client.all.contains(refusal))
        #expect(await !watcher.watchedSessions.contains("s-extra"))
        await watcher.drop(client: id)
        #expect(await watcher.watchedSessions.isEmpty)
    }

    @Test func droppingAClientKeepsOtherWatchers() async {
        let scanner = FakePortScanner()
        let watcher = makeWatcher(scanner, interval: .seconds(60))
        let (a, b) = (UUID(), UUID())
        await watcher.watch("s-1", client: a, send: SentPorts().send)
        await watcher.watch("s-1", client: b, send: SentPorts().send)
        await watcher.watch("s-2", client: a, send: SentPorts().send)
        await watcher.drop(client: a)
        #expect(await watcher.watchedSessions == ["s-1"])
        await stopWatching(watcher, [b])
    }

    @Test func theLoopStopsWhenSleepingFails() async {
        let scanner = FakePortScanner()
        let watcher = makeWatcher(scanner, sleep: { _ in throw CancellationError() })
        let client = SentPorts()
        await watcher.watch("s-1", client: UUID(), send: client.send)
        #expect(await eventually { await !watcher.isRunning })
        #expect(await watcher.watchedSessions == ["s-1"])
    }
}

/// `watchPorts` over the control socket, the engine's own answer, and the live wiring.
struct PortServingTests {
    @Test func watchesTravelOverTheControlSocketAndEndWithIt() async throws {
        let harness = try EngineHarness()
        defer { harness.cleanup() }
        let scanner = FakePortScanner()
        scanner.set("s-1", [port(4321)])
        let watcher = makeWatcher(scanner, interval: .seconds(60))
        let control = try ControlServer(engine: harness.engine, path: harness.paths.controlSocket.path, ports: watcher)
        try control.start()
        defer { control.stop() }
        let client = try await UnixSocketClient.connect(path: harness.paths.controlSocket.path)
        try await send(ClientMessage.watchPorts(sessionId: "s-1"), on: client)
        #expect(try await readMessage(ServerMessage.self, from: client) == .ports(sessionId: "s-1", ports: [port(4321)]))
        try await send(ClientMessage.unwatchPorts(sessionId: "s-1"), on: client)
        #expect(await eventually { await watcher.watchedSessions.isEmpty })
        try await send(ClientMessage.watchPorts(sessionId: "s-2"), on: client)
        #expect(await eventually { await watcher.watchedSessions == ["s-2"] })
        await client.close()
        #expect(await eventually { await watcher.watchedSessions.isEmpty })
    }

    @Test func theEngineAloneDoesNotServePorts() async throws {
        let harness = try EngineHarness()
        defer { harness.cleanup() }
        #expect(await harness.engine.handle(.watchPorts(sessionId: "s-1")) == [.error("ports not available")])
        #expect(await harness.engine.handle(.unwatchPorts(sessionId: "s-1")) == [.error("ports not available")])
    }

    @Test func theLiveWatcherScansTheEnginesSessions() async throws {
        // A session without an agent has no processes, so nothing is scanned for it.
        let harness = try EngineHarness()
        defer { harness.cleanup() }
        try harness.addSession()
        #expect(await harness.engine.sessionName(of: "s-1") == SessionNaming.name(project: "demo", id: "s-1"))
        #expect(await harness.engine.sessionName(of: "nope") == nil)
        let commands = PortCommandRunner(ps: PortCommandRunner.ok(""), lsof: PortCommandRunner.ok(""))
        let watcher = harness.engine.makePortWatcher(runner: commands)
        let live = SentPorts()
        let (one, two) = (UUID(), UUID())
        await watcher.watch("s-1", client: one, send: live.send)
        #expect(await live.waitFor(1))
        #expect(live.all == [.ports(sessionId: "s-1", ports: [])])
        #expect(harness.runner.calls.isEmpty)
        #expect(commands.recorded.isEmpty)
        let gone = SentPorts()
        await watcher.watch("nope", client: two, send: gone.send)
        #expect(await gone.waitFor(1))
        #expect(await eventually { await !watcher.watchedSessions.contains("nope") })
        await stopWatching(watcher, [one, two])
    }

}
