import Darwin
import Foundation
import Synchronization
import Testing
@testable import MCHost

/// On Darwin a connect to a Unix socket whose listen backlog is full fails at once with
/// `ECONNREFUSED`, the same answer as a file nobody listens on. A live broker must never be
/// taken for a dead one that way: its socket stays for as long as it holds its path's lock.
@Suite(.timeLimit(.minutes(1))) struct FullBacklogTests {
    typealias F = OldJournals

    /// Connects without waiting until a connect fails; the clients that got in are returned
    /// with that failure's `errno`. At most `limit` tries.
    static func fill(_ path: String, limit: Int = 256) throws -> (clients: [Int32], refusal: Int32) {
        var clients: [Int32] = []
        for _ in 0..<limit {
            let client = try BrokerSocket.stream()
            _ = fcntl(client, F_SETFL, O_NONBLOCK)
            let code = try BrokerSocket.withAddress(path) { Darwin.connect(client, $0, $1) == 0 ? 0 : errno }
            guard code == 0 else {
                close(client)
                return (clients, code)
            }
            clients.append(client)
        }
        return (clients, 0)
    }

    /// A listener with a backlog of one that never accepts, filled: what a busy broker looks like.
    static func busyListener(at path: String) throws -> (listener: Int32, clients: [Int32]) {
        let listener = try BrokerSocket.stream()
        try BrokerSocket.check(try BrokerSocket.withAddress(path) { Darwin.bind(listener, $0, $1) }, "bind")
        try BrokerSocket.check(Darwin.listen(listener, 1), "listen")
        let (clients, refusal) = try fill(path)
        #expect(refusal == ECONNREFUSED)
        return (listener, clients)
    }

    static func identity(_ path: String) -> SafeRemover.Identity? { SafeRemover.identity(of: path) }

    @Test func aFullBacklogAnswersAsIfNobodyListened() throws {
        let f = try F()
        defer { f.cleanUp() }
        let path = f.root + "/0123456789ab.sock"
        let (listener, clients) = try Self.busyListener(at: path)
        defer { ([listener] + clients).forEach { close($0) } }
        // The probe alone cannot tell this live listener from a dead one.
        #expect(OwnedCaches.nobodyListens(path))
        #expect(throws: Never.self) { try BrokerServer.checkProbe(ECONNREFUSED) }
    }

    @Test func aLiveBrokerWithAFullBacklogKeepsItsSocket() async throws {
        let b = try BrokerFixture()
        let path = try b.paths.socket(BrokerFixture.sessionId).path
        // Accepting waits until the gate opens: the backlog fills up.
        let gate = DispatchSemaphore(value: 0)
        var options = BrokerServer.Options()
        options.accept = { listener in
            gate.wait()
            gate.signal()
            return BrokerServer.systemAccept(listener)
        }
        let live = BrokerServer(path: path, broker: b.broker, options: options)
        try live.start()
        #expect(!SocketPathLock.isFree(socket: path))
        let (clients, refusal) = try Self.fill(path)
        #expect(refusal == ECONNREFUSED)
        let before = Self.identity(path)
        // A second broker on the same path waits for the lock, then leaves the socket alone.
        #expect(throws: BrokerSocketError.alreadyRunning) { try BrokerServer(path: path, broker: b.broker).start() }
        #expect(Self.identity(path) == before && before != nil)
        clients.forEach { close($0) }
        gate.signal()
        // (The clients that gave up are accepted first and may fill every slot for a moment.)
        #expect(await eventually { (try? await BrokerClient(path: path).hello())??.isWelcome == true })
        await live.stop()
        // Stopped: the lock is free and the path is claimed as usual.
        #expect(eventuallyFree(socket: path))
        let next = BrokerServer(path: path, broker: b.broker)
        try next.start()
        #expect(try await BrokerClient(path: path).hello()?.isWelcome == true)
        await next.stop()
        await b.shutDown()
    }

    @Test func aDeadBrokersSocketIsReplacedAtOnce() async throws {
        let b = try BrokerFixture()
        let path = try b.paths.socket(BrokerFixture.sessionId).path
        // A broker that died left its socket and its lock file; the kernel let go of the lock.
        _ = try SocketPathLock.claim(socket: path)
        try leaveStaleSocketFile(at: path)
        #expect(eventuallyFree(socket: path))
        let started = ContinuousClock.now
        let server = BrokerServer(path: path, broker: b.broker)
        try server.start()
        // Guards against the ~2 s wait of a held lock (`SocketPathLock.attempts` × 10 ms), not speed.
        #expect(ContinuousClock.now - started < .seconds(SocketPathLock.attempts / 100))
        #expect(try await BrokerClient(path: path).hello()?.isWelcome == true)
        await server.stop()
        await b.shutDown()
    }

    // MARK: Housekeeping

    @Test func housekeepingKeepsTheSocketOfABusyBrokerThatHoldsItsLock() throws {
        let f = try F()
        defer { f.cleanUp() }
        let path = f.root + "/0123456789ab.sock"
        let held = try SocketPathLock.claim(socket: path)
        let (listener, clients) = try Self.busyListener(at: path)
        defer { ([listener] + clients).forEach { close($0) } }
        try FileManager.default.setAttributes([.modificationDate: F.now.addingTimeInterval(-30 * 86_400)], ofItemAtPath: path)
        #expect(f.listed().isEmpty)
        #expect(OwnedCaches.brokerJournal(at: path, f.facts()) == nil)
        // Even a socket already judged is not deleted while the lock is held.
        let identity = try #require(Self.identity(path))
        #expect(throws: SafeRemover.Failure.failed(errno: EBUSY)) { try SafeRemover.removeSocket(at: path, expected: identity, inside: f.root) }
        #expect(Self.identity(path) == identity)
        withExtendedLifetime(held) {}
    }

    @Test func housekeepingRemovesADeadSocketWhoseLockIsFreeOrMissing() throws {
        let f = try F()
        defer { f.cleanUp() }
        try f.socket("0123456789ab.sock")
        try f.socket("0123456789ac.sock")
        _ = try SocketPathLock.claim(socket: f.root + "/0123456789ac.sock")
        #expect(eventuallyFree(socket: f.root + "/0123456789ac.sock"))
        #expect(f.listed() == ["0123456789ab.sock", "0123456789ac.sock"].map { f.root + "/" + $0 })
        // A lock path that is no lock file of ours counts as held.
        #expect(mkfifo(SocketPathLock.path(forSocket: f.root + "/0123456789ab.sock"), 0o600) == 0)
        #expect(!SocketPathLock.isFree(socket: f.root + "/0123456789ab.sock"))
        #expect(f.listed() == [f.root + "/0123456789ac.sock"])
        let path = f.root + "/0123456789ac.sock"
        let identity = try #require(Self.identity(path))
        try SafeRemover.removeSocket(at: path, expected: identity, inside: f.root)
        #expect(Self.identity(path) == nil)
        #expect(Self.identity(SocketPathLock.path(forSocket: path)) == nil, "its lock file went with it")
        // A removal that fails leaves no lock file of its own where no socket is.
        #expect(throws: SafeRemover.Failure.changed) { try SafeRemover.removeSocket(at: path, expected: identity, inside: f.root) }
        #expect(Self.identity(SocketPathLock.path(forSocket: path)) == nil)
    }

    /// Housekeeping judged a socket dead; then a broker started on its path. The new socket stays.
    @Test func aBrokerThatStartsAfterTheScanKeepsItsSocket() async throws {
        let b = try BrokerFixture()
        let agents = b.paths.agents.path
        let path = try b.paths.socket(BrokerFixture.sessionId).path
        try leaveStaleSocketFile(at: path)
        let judged = try #require(Self.identity(path))
        let server = BrokerServer(path: path, broker: b.broker)
        try server.start()
        #expect(throws: SafeRemover.Failure.failed(errno: EBUSY)) { try SafeRemover.removeSocket(at: path, expected: judged, inside: agents) }
        #expect(try await BrokerClient(path: path).hello()?.isWelcome == true)
        await server.stop()
        // Stopped, it took its socket away; the judged one is long gone.
        #expect(throws: SafeRemover.Failure.changed) { try SafeRemover.removeSocket(at: path, expected: judged, inside: agents) }
        await b.shutDown()
    }
}
