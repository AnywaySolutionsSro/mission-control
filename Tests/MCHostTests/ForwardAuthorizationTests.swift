import Foundation
import MCProtocol
import MCSocket
import Synchronization
import Testing
@testable import MCHost

private func listener(_ number: Int, _ session: String = "s-1", _ address: ListenAddress = .loopbackV4) -> SessionPort {
    SessionPort(sessionId: session, port: number, processName: "node", address: address)
}

/// A watcher whose live sessions are `live` (resolved to tmux names) out of `known`.
private func makeAuthorizer(
    _ scanner: FakePortScanner,
    known: [String] = ["s-1", "s-2"],
    live: Set<String> = ["s-1", "s-2"],
    log: @escaping @Sendable (String) -> Void = { _ in }
) -> PortWatcher {
    PortWatcher(
        scanner: scanner,
        resolve: { live.contains($0) ? "mc-" + $0 : nil },
        sessions: { known },
        interval: .seconds(60),
        log: log)
}

/// Collected log lines.
private final class LogLines: Sendable {
    private let lines = Mutex<[String]>([])
    var all: [String] { lines.withLock { $0 } }
    var log: @Sendable (String) -> Void { { line in self.lines.withLock { $0.append(line) } } }
}

/// P2: the host decides, port by port, what `mc-relay` may forward.
struct ForwardAuthorizationTests {
    @Test func aLiveSessionsPortIsAllowedAtItsAddress() async {
        let scanner = FakePortScanner()
        scanner.set("s-1", [listener(4321)])
        scanner.set("s-2", [listener(5173, "s-2", .loopbackV6), listener(8080, "s-2", .any)])
        let watcher = makeAuthorizer(scanner)
        let client = UUID()
        #expect(await watcher.authorize(port: 4321, client: client) == .loopbackV4)
        #expect(await watcher.authorize(port: 5173, client: client) == .loopbackV6)
        #expect(await watcher.authorize(port: 8080, client: client) == .any)
        #expect(await watcher.openForwards == 3)
        // One scan of every session served all three.
        #expect(scanner.scans.sorted() == ["s-1", "s-2"])
    }

    @Test func everythingElseIsRefused() async {
        let scanner = FakePortScanner()
        // Even a scanner that reported one would not make a privileged port forwardable.
        scanner.set("s-1", [listener(4321), listener(1023)])
        scanner.set("gone", [listener(6000, "gone")])
        let logs = LogLines()
        let watcher = makeAuthorizer(scanner, known: ["s-1", "gone"], live: ["s-1"], log: logs.log)
        let client = UUID()
        for port in [80, 1023, 0, -1, 65536, 9999, 6000] {
            #expect(await watcher.authorize(port: port, client: client) == nil)
        }
        #expect(await watcher.openForwards == 0)
        // An ended session is not scanned.
        #expect(!scanner.scans.contains("gone"))
        #expect(logs.all.contains("host: refused a forward of port 9999"))
    }

    @Test func aFailedScanAllowsNothing() async {
        let scanner = FakePortScanner()
        scanner.set("s-1", [listener(4321)])
        scanner.fail()
        let logs = LogLines()
        let watcher = makeAuthorizer(scanner, known: ["s-1"], log: logs.log)
        #expect(await watcher.authorize(port: 4321, client: UUID()) == nil)
        #expect(logs.all.contains { $0.hasPrefix("host: scanning the ports of session s-1 failed") })
    }

    @Test func aRecentScanIsReusedAndAnOldOneIsNot() async throws {
        let scanner = FakePortScanner()
        scanner.set("s-1", [listener(4321)])
        let watcher = makeAuthorizer(scanner, known: ["s-1"])
        #expect(await watcher.authorize(port: 4321, client: UUID()) == .loopbackV4)
        #expect(await watcher.authorize(port: 4321, client: UUID()) == .loopbackV4)
        #expect(scanner.scans == ["s-1"])
        // The port went away; once the scan is too old, the next forward is refused.
        scanner.set("s-1", [])
        try await Task.sleep(for: PortWatcher.authorizationMaxAge + .milliseconds(200))
        #expect(await watcher.authorize(port: 4321, client: UUID()) == nil)
        #expect(scanner.scans == ["s-1", "s-1"])
    }

    @Test func atMostMaxForwardsAreOpenAndEndingAConnectionReleasesItsLeases() async {
        let scanner = FakePortScanner()
        scanner.set("s-1", [listener(4321)])
        let watcher = makeAuthorizer(scanner, known: ["s-1"])
        scanner.hold()
        // Every request waits for the same scan, and all of them are checked against the
        // limit once it is done.
        let clients = (0...PortWatcher.maxForwards).map { _ in UUID() }
        let allowed = await withTaskGroup(of: Bool.self) { group in
            for client in clients {
                group.addTask { await watcher.authorize(port: 4321, client: client) != nil }
            }
            while scanner.scans.isEmpty { await Task.yield() }
            try? await Task.sleep(for: .milliseconds(100))
            scanner.release()
            return await group.reduce(0) { $0 + ($1 ? 1 : 0) }
        }
        #expect(allowed == PortWatcher.maxForwards)
        #expect(scanner.scans == ["s-1"])
        #expect(await watcher.openForwards == PortWatcher.maxForwards)
        // Full before any scan: refused at once.
        let logs = LogLines()
        let full = makeAuthorizer(scanner, known: ["s-1"], log: logs.log)
        for _ in 0..<PortWatcher.maxForwards { _ = await full.authorize(port: 4321, client: clients[0]) }
        #expect(await full.authorize(port: 4321, client: clients[1]) == nil)
        #expect(logs.all.last == "host: refused a forward of port 4321: 32 forwards are open")
        await full.drop(client: clients[0])
        #expect(await full.openForwards == 0)
        #expect(await full.authorize(port: 4321, client: clients[1]) == .loopbackV4)
    }

    @Test func aWatcherWithoutSessionsAllowsNothing() async {
        let scanner = FakePortScanner()
        scanner.set("s-1", [listener(4321)])
        let watcher = PortWatcher(scanner: scanner, resolve: { "mc-" + $0 })
        #expect(await watcher.authorize(port: 4321, client: UUID()) == nil)
        #expect(scanner.scans.isEmpty)
    }

    @Test func theEngineAloneDoesNotAuthorize() async throws {
        let harness = try EngineHarness()
        defer { harness.cleanup() }
        #expect(await harness.engine.handle(.authorizeForward(port: 4321)) == [.error("ports not available")])
    }

    @Test func theEngineListsItsSessionsForTheWatcher() async throws {
        let harness = try EngineHarness()
        defer { harness.cleanup() }
        try harness.addSession(id: "s-1")
        try harness.addSession(id: "s-2")
        #expect(await harness.engine.sessionIds().sorted() == ["s-1", "s-2"])
        // The live watcher scans them (neither has an agent, so no processes): nothing is allowed.
        let commands = PortCommandRunner(ps: PortCommandRunner.ok(""), lsof: PortCommandRunner.ok(""))
        let watcher = harness.engine.makePortWatcher(runner: commands)
        #expect(await watcher.authorize(port: 4321, client: UUID()) == nil)
        #expect(harness.runner.calls.isEmpty)
        #expect(commands.recorded.isEmpty)
        try harness.store.rawDatabase.execute("DROP TABLE sessions")
        #expect(await harness.engine.sessionIds().isEmpty)
    }

    @Test func authorizationTravelsOverTheControlSocketAfterTheRelayHello() async throws {
        let harness = try EngineHarness()
        defer { harness.cleanup() }
        let scanner = FakePortScanner()
        scanner.set("s-1", [listener(4321, "s-1", .loopbackV6)])
        let watcher = makeAuthorizer(scanner, known: ["s-1"])
        let control = try ControlServer(
            engine: harness.engine, path: harness.paths.controlSocket.path, ports: watcher, relay: .thisProcess)
        try control.start()
        defer { control.stop() }
        let client = try await UnixSocketClient.connect(path: harness.paths.controlSocket.path)
        try await send(ClientMessage.relayHello(address: "100.64.0.9", keyFingerprint: nil), on: client)
        try await send(ClientMessage.authorizeForward(port: 4321), on: client)
        #expect(try await readMessage(ServerMessage.self, from: client) == .forwardAuthorized(port: 4321, address: .loopbackV6))
        try await send(ClientMessage.authorizeForward(port: 22), on: client)
        #expect(try await readMessage(ServerMessage.self, from: client) == .forwardAuthorized(port: 22, address: nil))
        #expect(await watcher.openForwards == 1)
        // The relay's connection is the lease: closing it releases the forward.
        await client.close()
        #expect(await eventually { await watcher.openForwards == 0 })
        #expect(await harness.engine.clients().map(\.address) == ["100.64.0.9"])
    }
}
