import Darwin
import Foundation
import Synchronization
import Testing
@testable import MCHost

/// A host's end of a broker's socket.
final class BrokerClient: Sendable {
    let channel: BrokerChannel

    init(path: String, limits: BrokerChannel.Limits = .init()) throws {
        channel = try BrokerChannel.connect(path: path, limits: limits)
    }

    func send(_ message: HostToBroker) throws {
        channel.send(try BrokerLine.encode(message, maxBytes: .max))
    }

    func sendRaw(_ bytes: Data) { channel.send(bytes) }

    /// The next message; nil when the connection has ended or the line does not decode.
    func next() async -> BrokerToHost? {
        guard let line = await boundedLine(channel) else { return nil }
        return try? BrokerLine.decode(BrokerToHost.self, from: line, maxBytes: .max)
    }

    func next(_ count: Int) async -> [BrokerToHost] {
        var messages: [BrokerToHost] = []
        while messages.count < count, let message = await next() { messages.append(message) }
        return messages
    }

    func hello(afterSeq: Int64? = nil, protocols: [Int] = [1]) async throws -> BrokerToHost? {
        try send(.hello(protocols: protocols, build: BrokerFixture.build, afterSeq: afterSeq))
        return await next()
    }

    var endsWithoutAReply: Bool {
        get async { await boundedLine(channel) == nil }
    }
}

/// A broker over a scripted agent, served on a real socket in a temporary folder.
struct ServedBroker {
    let b: BrokerFixture
    let path: String
    let server: BrokerServer

    init(_ options: BrokerServer.Options = .init(), limits: JournalLimits = .init()) throws {
        b = try BrokerFixture(limits: limits)
        // The test's own process plays the host: it is alive.
        b.alive.insert(getpid())
        path = try b.paths.socket(BrokerFixture.sessionId).path
        server = BrokerServer(path: path, broker: b.broker, options: options)
        try server.start()
    }

    func client() throws -> BrokerClient { try BrokerClient(path: path) }

    func shutDown() async {
        await server.stop()
        await b.shutDown()
    }
}

/// Hello deadlines that pass only when the test calls `pass()`. Every other scheduled check
/// (a write's `sendTimeout`) is kept and never run.
private final class HelloDeadlines: Sendable {
    /// Far beyond any test: only `pass()` ends it.
    static let timeout: Duration = .seconds(3_600)

    private let scheduled = Mutex<[(delay: Duration, work: @Sendable () -> Void)]>([])

    var schedule: @Sendable (Duration, @escaping @Sendable () -> Void) -> Void {
        { [self] delay, work in scheduled.withLock { $0.append((delay, work)) } }
    }

    /// Hello deadlines that are set and have not passed.
    var armed: Int { scheduled.withLock { $0.filter { $0.delay == Self.timeout }.count } }

    /// Every armed hello deadline passes now.
    func pass() {
        let due = scheduled.withLock { list -> [@Sendable () -> Void] in
            defer { list.removeAll { $0.delay == Self.timeout } }
            return list.filter { $0.delay == Self.timeout }.map(\.work)
        }
        due.forEach { $0() }
    }
}

/// A host's end of the socket, written byte by byte with plain blocking writes: what was
/// written is in the broker's socket when `write` returns.
private struct RawHost {
    let descriptor: Int32

    init(path: String) throws {
        descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(descriptor >= 0)
        var one: Int32 = 1
        _ = setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        let connected = try BrokerSocket.withAddress(path) { Darwin.connect(descriptor, $0, $1) }
        try #require(connected == 0)
    }

    /// False when the broker has closed its end.
    func write(_ bytes: [UInt8]) -> Bool { Darwin.write(descriptor, bytes, bytes.count) == bytes.count }

    /// The broker closed the connection without a byte, read off the cooperative pool.
    /// Bounded: giving up shuts this end down, which ends the read.
    var endsWithoutAReply: Bool {
        get async {
            await bounded(wake: { [descriptor] in _ = shutdown(descriptor, SHUT_RDWR) }) {
                await withCheckedContinuation { done in
                    Thread.detachNewThread { [descriptor] in
                        var byte: UInt8 = 0
                        done.resume(returning: Darwin.read(descriptor, &byte, 1) <= 0)
                    }
                }
            }
        }
    }

    func close() { Darwin.close(descriptor) }
}

@Suite(.timeLimit(.minutes(3))) struct BrokerServerTests {
    @Test func aHostTalksToTheBrokerOverItsSocket() async throws {
        let served = try ServedBroker()
        #expect(TempDir.mode(URL(fileURLWithPath: served.path)) == 0o600)
        let client = try served.client()
        guard case .welcome(let welcome)? = try await client.hello() else {
            Issue.record("no welcome")
            return
        }
        #expect(welcome.sessionId == BrokerFixture.sessionId)
        #expect(served.server.connectionCount == 1)
        served.b.agent.emit("a")
        #expect(await client.next() == .record(served.b.rec(1, .agentToHost, "a")))
        let id = UUID()
        try client.send(.write(id: id, line: BrokerFixture.answer))
        #expect(await client.next() == .written(id: id, seq: 2))
        #expect(served.b.agent.stdin == [BrokerFixture.answer])
        try client.send(.ping)
        #expect(await client.next() == .pong)
        client.channel.close()
        #expect(await eventually { await !served.b.broker.isAttached })
        #expect(await eventually { served.server.connectionCount == 0 })
        await served.shutDown()
    }

    @Test func aPeerOfAnotherUserIsClosedBeforeAnyLine() async throws {
        for uid in [getuid() + 1, nil] {
            var options = BrokerServer.Options()
            options.peerUid = { _ in uid }
            let served = try ServedBroker(options)
            let client = try served.client()
            try client.send(.hello(protocols: [1], build: BrokerFixture.build, afterSeq: nil))
            #expect(await client.endsWithoutAReply)
            #expect(await !served.b.broker.isAttached)
            #expect(served.server.connectionCount == 0)
            await served.shutDown()
        }
    }

    @Test func aSecondHostIsToldBusyAndTheFirstStaysAttached() async throws {
        let served = try ServedBroker()
        let first = try served.client()
        #expect(try await first.hello()?.isWelcome == true)
        let second = try served.client()
        #expect(try await second.hello() == .busy)
        #expect(await second.endsWithoutAReply)
        let old = try served.client()
        #expect(try await old.hello(protocols: [7]) == .unsupported(protocols: [1]))
        #expect(await old.endsWithoutAReply)
        try first.send(.ping)
        #expect(await first.next() == .pong)
        await served.shutDown()
    }

    @Test func oversizedOrMalformedHostLinesCloseThatConnectionOnly() async throws {
        var options = BrokerServer.Options()
        options.channel.maxLineBytes = 4_096
        let served = try ServedBroker(options)
        let hostile: [Data] = [
            Data("not json\n".utf8), Data(#"{"write":{"id":"x","line":"AA=="}}"#.utf8) + [0x0A], Data([0xFF, 0xFE, 0x0A]),
            Data(repeating: 120, count: 5_000) + [0x0A], Data(#"{"stop":{"graceMs":-1}}"#.utf8) + [0x0A],
        ]
        for line in hostile {
            let client = try served.client()
            #expect(try await client.hello()?.isWelcome == true)
            client.sendRaw(line)
            #expect(await client.endsWithoutAReply)
            #expect(await eventually { await !served.b.broker.isAttached })
        }
        // A first line that is no hello gets no answer at all.
        for line in [Data(#"{"ping":{}}"#.utf8) + [0x0A], Data("hello\n".utf8), Data(repeating: 120, count: 5_000) + [0x0A]] {
            let client = try served.client()
            client.sendRaw(line)
            #expect(await client.endsWithoutAReply)
        }
        // The agent ran on through all of it, and a new host can attach.
        #expect(served.b.agent.stopCalls == 0)
        #expect(await served.b.broker.result == nil)
        served.b.agent.emit("a")
        let client = try served.client()
        #expect(try await client.hello()?.isWelcome == true)
        #expect(await client.next() == .record(served.b.rec(1, .agentToHost, "a")))
        await served.shutDown()
    }

    @Test func aHostThatReadsSlowlyHoldsTheAgentBackAndLosesNothing() async throws {
        var options = BrokerServer.Options()
        options.channel.highWater = 1_024
        let served = try ServedBroker(options)
        let client = try served.client()
        #expect(try await client.hello()?.isWelcome == true)
        let line = String(repeating: "x", count: 100 << 10)
        for _ in 1...60 { served.b.agent.emit(line) }
        // Nothing is read on the host's side: the broker stops asking the agent for more.
        #expect(await eventually { await !served.b.broker.isReadingAgent })
        #expect(await served.b.broker.lastSeq < 60)
        #expect(await client.next(60).compactMap(\.record).map(\.seq) == Array(1...60))
        await served.shutDown()
    }

    @Test func aHostWhoseProcessIsGoneLosesItsConnectionToTheNext() async throws {
        let served = try ServedBroker()
        let first = try served.client()
        #expect(try await first.hello()?.isWelcome == true)
        served.b.alive.remove(getpid())
        let second = try served.client()
        #expect(try await second.hello()?.isWelcome == true)
        #expect(await first.endsWithoutAReply)
        try second.send(.ping)
        #expect(await second.next() == .pong)
        await served.shutDown()
    }

    @Test func aRecordThatDoesNotFitALineClosesTheConnectionInsteadOfBeingSkipped() async throws {
        var options = BrokerServer.Options()
        options.channel.maxLineBytes = 1_024
        let served = try ServedBroker(options)
        let client = try served.client()
        #expect(try await client.hello()?.isWelcome == true)
        served.b.agent.emit(String(repeating: "x", count: 2_000))
        #expect(await client.endsWithoutAReply)
        #expect(await served.b.journaled(1))
        await served.shutDown()
    }

    /// The hello deadline is the test's (`HelloDeadlines`): it passes when the test says so,
    /// never because the machine is busy, so nothing here races real time.
    @Test func aConnectionThatSaysNothingIsDropped() async throws {
        let deadlines = HelloDeadlines()
        var options = BrokerServer.Options()
        options.helloTimeout = HelloDeadlines.timeout
        options.channel.schedule = deadlines.schedule
        let served = try ServedBroker(options)
        let silent = try served.client()
        try #require(await eventually { deadlines.armed == 1 })
        deadlines.pass()
        #expect(await silent.endsWithoutAReply)
        // The time is for the whole hello: one that has all arrived but its last byte when
        // the time is up is dropped, and the last byte comes too late.
        let slow = try RawHost(path: served.path)
        defer { slow.close() }
        try #require(await eventually { deadlines.armed == 1 })
        let hello = try BrokerLine.encode(HostToBroker.hello(protocols: [1], build: BrokerFixture.build, afterSeq: nil), maxBytes: .max)
        for byte in hello.dropLast() { try #require(slow.write([byte])) }
        deadlines.pass()
        #expect(await slow.endsWithoutAReply)
        _ = slow.write([try #require(hello.last)])
        #expect(await !served.b.broker.isAttached)
        // Once attached, a host may stay silent for as long as it likes: its deadline passes
        // and nothing happens.
        let client = try served.client()
        #expect(try await client.hello()?.isWelcome == true)
        #expect(deadlines.armed == 1)
        deadlines.pass()
        try client.send(.ping)
        #expect(await client.next() == .pong)
        await served.shutDown()
    }

    @Test func connectionsBeyondTheLimitAreClosed() async throws {
        var options = BrokerServer.Options()
        options.maxConnections = 1
        let served = try ServedBroker(options)
        let first = try served.client()
        #expect(try await first.hello()?.isWelcome == true)
        let second = try served.client()
        try second.send(.hello(protocols: [1], build: BrokerFixture.build, afterSeq: nil))
        #expect(await second.endsWithoutAReply)
        await served.shutDown()
    }

    @Test func acceptingPausesAfterAFailureAndGoesOn() async throws {
        let failures = Mutex<[Int32]>([EMFILE, EINTR])
        var options = BrokerServer.Options()
        options.acceptBackoff = .milliseconds(20)
        options.accept = { listener in
            if let code = failures.withLock({ $0.isEmpty ? nil : $0.removeFirst() }) { return (-1, code) }
            return BrokerServer.systemAccept(listener)
        }
        let served = try ServedBroker(options)
        let client = try served.client()
        #expect(try await client.hello()?.isWelcome == true)
        #expect(failures.withLock { $0.isEmpty })
        await served.shutDown()
    }

    @Test func stoppingSendsWhatIsQueuedAndRemovesTheSocket() async throws {
        let served = try ServedBroker()
        let client = try served.client()
        #expect(try await client.hello()?.isWelcome == true)
        for index in 1...50 { served.b.agent.emit("line \(index)") }
        #expect(await served.b.journaled(50))
        await served.server.stop()
        #expect(await client.next(51).count == 50)
        #expect(!FileManager.default.fileExists(atPath: served.path))
        await served.server.stop()
        await served.b.shutDown()
    }

    @Test func aSocketFileThatIsNoLongerTheServersIsLeftAlone() async throws {
        let served = try ServedBroker()
        unlink(served.path)
        try Data("mine".utf8).write(to: URL(fileURLWithPath: served.path))
        await served.server.stop()
        #expect(try Data(contentsOf: URL(fileURLWithPath: served.path)) == Data("mine".utf8))
        await served.b.shutDown()
    }

    @Test func aSocketNameThatIsTakenIsHandled() async throws {
        let served = try ServedBroker()
        // Another broker listens there: it keeps its socket.
        let rival = BrokerServer(path: served.path, broker: served.b.broker)
        #expect(throws: BrokerSocketError.alreadyRunning) { try rival.start() }
        await rival.stop()
        #expect(try await served.client().hello()?.isWelcome == true)
        await served.shutDown()

        // A dead broker's socket file is replaced.
        let b = try BrokerFixture()
        let path = try b.paths.socket(BrokerFixture.sessionId).path
        try leaveStaleSocketFile(at: path)
        #expect(FileManager.default.fileExists(atPath: path))
        let server = BrokerServer(path: path, broker: b.broker)
        try server.start()
        #expect(try await BrokerClient(path: path).hello()?.isWelcome == true)
        await server.stop()

        // Anything else at the path is not ours to remove.
        try Data("mine".utf8).write(to: URL(fileURLWithPath: path))
        #expect(throws: BrokerSocketError.occupied) { try BrokerServer(path: path, broker: b.broker).start() }
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == Data("mine".utf8))
        await b.shutDown()
    }

    /// Two sessions whose ids share their first 12 hex digits share a socket path, but not a
    /// folder, so not a `broker.lock`. While one broker binds there, the other must not take
    /// the half-made socket for a stale one: the socket path has a lock of its own.
    @Test func twoSessionsThatShareASocketPathNeverBindItTogether() async throws {
        let b = try BrokerFixture()
        let first = BrokerFixture.sessionId
        let second = "6f9619ff-8b86-0000-0000-000000000001"
        let path = try b.paths.socket(first).path
        #expect(try b.paths.socket(second).path == path)
        // The first broker is between its bind and its listen: it holds the path's lock.
        do {
            let held = try HostLock.acquire(at: URL(fileURLWithPath: SocketPathLock.path(forSocket: path)))
            let bound = try BrokerSocket.stream()
            try BrokerSocket.check(try BrokerSocket.withAddress(path) { Darwin.bind(bound, $0, $1) }, "bind")
            let rival = BrokerServer(path: path, broker: b.broker)
            #expect(throws: BrokerSocketError.alreadyRunning) { try rival.start() }
            #expect(FileManager.default.fileExists(atPath: path))
            close(bound)
            withExtendedLifetime(held) {}
        }
        // Once the lock is let go, the path is claimed as usual.
        unlink(path)
        let server = BrokerServer(path: path, broker: b.broker)
        try server.start()
        #expect(try await BrokerClient(path: path).hello()?.isWelcome == true)
        await server.stop()
        await b.shutDown()
    }

    @Test func aSocketPathWhoseLockIsNoFileOfOursIsLeftAlone() async throws {
        let b = try BrokerFixture()
        let path = try b.paths.socket(BrokerFixture.sessionId).path
        let lock = SocketPathLock.path(forSocket: path)
        #expect(lock.hasSuffix("/." + URL(fileURLWithPath: path).lastPathComponent + ".lock"))
        #expect(mkfifo(lock, 0o600) == 0)
        #expect(throws: BrokerSocketError.occupied) { try BrokerServer(path: path, broker: b.broker).start() }
        var info = stat()
        #expect(lstat(lock, &info) == 0 && info.st_mode & S_IFMT == S_IFIFO)
        #expect(!FileManager.default.fileExists(atPath: path))
        await b.shutDown()
    }

    @Test func aSocketFileIsOnlyRemovedWhenNobodyListens() throws {
        #expect(throws: BrokerSocketError.alreadyRunning) { try BrokerServer.checkProbe(0) }
        try BrokerServer.checkProbe(ECONNREFUSED)
        try BrokerServer.checkProbe(ENOENT)
        // Any other answer says nothing about who is there: the file stays.
        for code in [EACCES, ETIMEDOUT, EPROTOTYPE] {
            #expect(throws: BrokerSocketError.system(call: "connect", code: code)) { try BrokerServer.checkProbe(code) }
        }
    }

    @Test func aPathThatCannotBeBoundFailsCleanly() async throws {
        let b = try BrokerFixture()
        let missing = b.root.url.appendingPathComponent("missing/a.sock").path
        #expect(throws: BrokerSocketError.system(call: "open", code: ENOENT)) { try BrokerServer(path: missing, broker: b.broker).start() }
        #expect(throws: BrokerSocketError.invalidPath) { try BrokerServer(path: "relative.sock", broker: b.broker).start() }
        let long = "/" + String(repeating: "s", count: BrokerPaths.maxSocketPath)
        #expect(throws: BrokerSocketError.invalidPath) { try BrokerServer(path: long, broker: b.broker).start() }
        #expect(throws: BrokerSocketError.invalidPath) { try BrokerChannel.connect(path: "a\0b") }
        #expect(throws: BrokerSocketError.system(call: "connect", code: ENOENT)) { try BrokerChannel.connect(path: missing) }
        await b.shutDown()
    }

    @Test func aClientRefusesABrokerOfAnotherUser() async throws {
        let served = try ServedBroker()
        #expect(throws: BrokerSocketError.peerRejected) { try BrokerChannel.connect(path: served.path, peerUid: { _ in getuid() + 1 }) }
        #expect(throws: BrokerSocketError.peerRejected) { try BrokerChannel.connect(path: served.path, peerUid: { _ in nil }) }
        await served.shutDown()
    }
}

/// The connection itself, over a socket pair.
@Suite(.timeLimit(.minutes(3))) struct BrokerChannelTests {
    /// A channel and the raw descriptor of its other end.
    private func pair(_ limits: BrokerChannel.Limits = .init()) throws -> (channel: BrokerChannel, other: Int32) {
        var ends: [Int32] = [-1, -1]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0)
        return (BrokerChannel(descriptor: ends[0], limits: limits), ends[1])
    }

    private func write(_ text: String, to descriptor: Int32) {
        let bytes = Array(text.utf8)
        _ = Darwin.write(descriptor, bytes, bytes.count)
    }

    /// Reads the other end until it closes, off the cooperative pool. Bounded: giving up
    /// shuts that end down.
    private func drain(_ descriptor: Int32) async -> Int {
        await bounded(wake: { _ = shutdown(descriptor, SHUT_RDWR) }) { await readToTheEnd(descriptor) }
    }

    private func readToTheEnd(_ descriptor: Int32) async -> Int {
        await withCheckedContinuation { continuation in
            Thread.detachNewThread {
                var total = 0
                var buffer = [UInt8](repeating: 0, count: 64 << 10)
                while case let count = read(descriptor, &buffer, buffer.count), count > 0 { total += count }
                continuation.resume(returning: total)
            }
        }
    }

    @Test func linesAreReadOneAtATimeUpToTheFirstThatIsTooLong() async throws {
        let (channel, other) = try pair(.init(maxLineBytes: 8))
        defer { close(other) }
        write("a\nbb\n\n" + String(repeating: "x", count: 9) + "\nc\n", to: other)
        #expect(await boundedLine(channel) == Data("a".utf8))
        #expect(await boundedLine(channel) == Data("bb".utf8))
        #expect(await boundedLine(channel) == Data())
        #expect(await boundedLine(channel) == nil)
        #expect(await boundedLine(channel) == nil)
    }

    @Test func theEndOfTheStreamEndsReadingAndAnUnfinishedLineIsNotALine() async throws {
        let (channel, other) = try pair()
        write("whole\nhalf", to: other)
        close(other)
        #expect(await boundedLine(channel) == Data("whole".utf8))
        #expect(await boundedLine(channel) == nil)
    }

    @Test func aSlowReaderIsCongestionAndReadingEndsIt() async throws {
        let (channel, other) = try pair(.init(highWater: 1_024))
        #expect(!channel.isCongested)
        await channel.drained()
        let megabyte = Data(repeating: 120, count: 1 << 20)
        channel.send(megabyte)
        channel.send(megabyte)
        #expect(channel.isCongested)
        async let total = drain(other)
        await channel.drained()
        #expect(!channel.isCongested)
        await channel.finish()
        #expect(await total == 2 * megabyte.count)
        close(other)
        // After the end nothing is queued and nobody waits.
        channel.send(megabyte)
        #expect(!channel.isCongested)
        await channel.drained()
    }

    @Test func moreThanTheQueueMayHoldClosesTheConnection() async throws {
        let (channel, other) = try pair(.init(highWater: 1_024, maxPending: 2 << 20))
        defer { close(other) }
        channel.send(Data(repeating: 120, count: 1 << 20))
        channel.send(Data(repeating: 120, count: 1 << 20))
        #expect(channel.isCongested)
        // The third megabyte would pass the cap: the reader is too far behind to keep.
        channel.send(Data(repeating: 120, count: 1 << 20))
        #expect(!channel.isCongested)
        #expect(await boundedLine(channel) == nil)
    }

    @Test func aMessageHasADeadlineNotAnIdleTime() async throws {
        // The clock and the timer are the test's: nothing here waits for real time.
        let now = Mutex(ContinuousClock.now)
        let scheduled = Mutex<[(delay: Duration, work: @Sendable () -> Void)]>([])
        var limits = BrokerChannel.Limits(highWater: 1_024, sendTimeout: .seconds(10))
        limits.now = { now.withLock { $0 } }
        limits.schedule = { delay, work in scheduled.withLock { $0.append((delay, work)) } }
        let (channel, other) = try pair(limits)
        defer { close(other) }
        func fire() -> Int {
            let work = scheduled.withLock { queue -> (@Sendable () -> Void)? in queue.isEmpty ? nil : queue.removeFirst().work }
            work?()
            return scheduled.withLock { $0.count }
        }

        // A small message is written at once. Its check finds no write under way and schedules nothing.
        channel.send(Data("small\n".utf8))
        #expect(await eventually { scheduled.withLock { $0.count } == 1 })
        #expect(scheduled.withLock { $0.first?.delay } == .seconds(10))
        var byte: UInt8 = 0
        while byte != 0x0A { #expect(read(other, &byte, 1) == 1) }
        await channel.drained()
        now.withLock { $0 += .seconds(10) }
        #expect(fire() == 0)

        // A message the reader does not take: a check that comes 4 s into it waits the other 6 s.
        channel.send(Data(repeating: 120, count: 4 << 20))
        #expect(await eventually { scheduled.withLock { $0.count } == 1 })
        now.withLock { $0 += .seconds(4) }
        #expect(fire() == 1)
        #expect(scheduled.withLock { $0.first?.delay } == .seconds(6))
        #expect(channel.isCongested)
        // The reader takes a byte now and then: that does not move the deadline.
        #expect(read(other, &byte, 1) == 1)
        now.withLock { $0 += .seconds(6) }
        #expect(fire() == 0)
        #expect(!channel.isCongested)
        #expect(await boundedLine(channel) == nil)
        // A check that comes after the connection closed does nothing.
        channel.send(Data("late\n".utf8))
        #expect(scheduled.withLock { $0.isEmpty })
    }

    /// A deadline's check runs on the broker's own timer queue, never on Dispatch's shared
    /// pool: a full pool (`SharedPoolTests` holds it) would otherwise hold back
    /// the hello deadline until a slow hello has landed in full.
    @Test func aDeadlineRunsOnItsOwnQueue() async {
        let label = await withCheckedContinuation { (done: CheckedContinuation<String, Never>) in
            BrokerChannel.schedule(.zero) { done.resume(returning: String(cString: __dispatch_queue_get_label(nil))) }
        }
        #expect(label == "octopod.broker.timer")
    }

    @Test func aWriteThatMakesNoProgressClosesTheConnection() async throws {
        let (channel, other) = try pair(.init(highWater: 1_024, sendTimeout: .milliseconds(100)))
        defer { close(other) }
        channel.send(Data(repeating: 120, count: 4 << 20))
        channel.send(Data("never written\n".utf8))
        #expect(channel.isCongested)
        // Only the deadline ends the wait: bounded, so a deadline that never fires fails here.
        await bounded(wake: { channel.close() }) { await channel.drained() }
        #expect(!channel.isCongested)
        #expect(await boundedLine(channel) == nil)
    }

    @Test func aWriteToAPeerThatLeftClosesTheConnection() async throws {
        let (channel, other) = try pair()
        close(other)
        channel.send(Data("anyone?\n".utf8))
        await channel.finish()
        #expect(await boundedLine(channel) == nil)
    }

    @Test func closingWakesAPendingReadAndAWaitingSender() async throws {
        let (channel, other) = try pair(.init(highWater: 16))
        defer { close(other) }
        channel.send(Data(repeating: 120, count: 4 << 20))
        async let line = boundedLine(channel)
        async let waited: Void = channel.drained()
        try await Task.sleep(for: .milliseconds(50))
        channel.close()
        channel.close()
        #expect(await line == nil)
        await waited
    }

    @Test func aSocketNamesItsPeerAndAnythingElseDoesNot() async throws {
        let (channel, other) = try pair()
        defer { close(other) }
        #expect(BrokerSocket.uid(of: other) == getuid())
        #expect(channel.peerPid == nil || channel.peerPid == getpid())
        let file = open("/dev/null", O_RDONLY)
        defer { close(file) }
        #expect(BrokerSocket.uid(of: file) == nil)
        #expect(BrokerSocket.pid(of: file) == nil)
        #expect(throws: BrokerSocketError.system(call: "close", code: EBADF)) { try BrokerSocket.check(close(-1), "close") }
    }

    @Test func everySocketOfTheBrokerIsCloseOnExec() throws {
        let made = try BrokerSocket.stream()
        defer { close(made) }
        #expect(fcntl(made, F_GETFD) & FD_CLOEXEC != 0)
        let root = try BrokerRoot()
        defer { root.cleanUp() }
        let listener = try BrokerServer.listen(root.url.appendingPathComponent("b.sock").path)
        defer { close(listener.descriptor) }
        #expect(fcntl(listener.descriptor, F_GETFD) & FD_CLOEXEC != 0)
    }

    @Test func aSocketThatCannotBeBoundSaysWhy() throws {
        let root = try BrokerRoot()
        defer { root.cleanUp() }
        let missing = root.url.appendingPathComponent("gone/b.sock").path
        #expect(throws: BrokerSocketError.system(call: "bind", code: ENOENT)) { _ = try BrokerServer.listen(missing) }
        #expect(throws: BrokerSocketError.invalidPath) { _ = try BrokerServer.listen("relative.sock") }
    }
}
