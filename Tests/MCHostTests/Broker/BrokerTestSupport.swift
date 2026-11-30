import Darwin
import Foundation
import Synchronization
import Testing
@testable import MCHost

/// An agent the test scripts: the lines it writes, what is written to it, and its exit.
/// The broker pulls its events one at a time, so `pulls` shows whether it is being read.
final class ScriptedAgent: AgentTransport {
    private struct State {
        var events: [TransportEvent] = []
        var waiter: CheckedContinuation<TransportEvent?, Never>?
        var ended = false
        var pulls = 0
        var stdin: [Data] = []
        var stops: [Duration] = []
        var closeCalls = 0
        var startFailure: TransportFailure?
        var writeFailure: TransportFailure?
        var writeAttempts = 0
        var holdsWrites = false
        var heldWrites: [CheckedContinuation<Void, Never>] = []
        var exitsOnStop = true
        var startCalls = 0
        var holdsIdentity = false
        var heldIdentity: [CheckedContinuation<Void, Never>] = []
    }

    static let identity = ProcessIdentity(pid: 4_242, pgid: 4_242, startedAt: Date(timeIntervalSince1970: 1_790_000_000))
    private let state = Mutex(State())

    var stdin: [Data] { state.withLock { $0.stdin } }
    var stopCalls: Int { state.withLock { $0.stops.count } }
    var stops: [Duration] { state.withLock { $0.stops } }
    var closeCalls: Int { state.withLock { $0.closeCalls } }
    var pulls: Int { state.withLock { $0.pulls } }
    var writeAttempts: Int { state.withLock { $0.writeAttempts } }
    var startCalls: Int { state.withLock { $0.startCalls } }

    func failStart(with failure: TransportFailure) { state.withLock { $0.startFailure = failure } }
    func failWrites(with failure: TransportFailure?) { state.withLock { $0.writeFailure = failure } }
    func ignoreStops() { state.withLock { $0.exitsOnStop = false } }

    /// Writes wait until `releaseWrites()`: an agent that does not read its stdin.
    func holdWrites() { state.withLock { $0.holdsWrites = true } }

    func releaseWrites() {
        let held = state.withLock { state in
            state.holdsWrites = false
            defer { state.heldWrites = [] }
            return state.heldWrites
        }
        held.forEach { $0.resume() }
    }

    func emit(_ text: String) { push(.line(Data(text.utf8))) }
    func emit(_ event: TransportEvent) { push(event) }

    func exit(_ status: Int32) {
        push(.exited(AgentExit(status: status, signal: nil, reason: .endOfStream, stderrTail: "")))
        push(nil)
    }

    /// The stream ends without an exit: a transport that breaks its contract.
    func end() { push(nil) }

    private func push(_ event: TransportEvent?) {
        let waiter = state.withLock { state -> CheckedContinuation<TransportEvent?, Never>? in
            if event == nil { state.ended = true }
            if let waiter = state.waiter {
                state.waiter = nil
                return waiter
            }
            if let event { state.events.append(event) }
            return nil
        }
        waiter?.resume(returning: event)
    }

    private func next() async -> TransportEvent? {
        await withCheckedContinuation { continuation in
            let ready: TransportEvent?? = state.withLock { state in
                state.pulls += 1
                if !state.events.isEmpty { return .some(state.events.removeFirst()) }
                if state.ended { return .some(nil) }
                state.waiter = continuation
                return nil
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }

    func start() throws(TransportFailure) -> AsyncStream<TransportEvent> {
        let failure = state.withLock { state in
            state.startCalls += 1
            return state.startFailure
        }
        if let failure { throw failure }
        return AsyncStream(unfolding: { [self] in await next() })
    }

    func write(_ line: Data) async throws(TransportFailure) {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let held = state.withLock { state in
                state.writeAttempts += 1
                if state.holdsWrites { state.heldWrites.append(continuation) }
                return state.holdsWrites
            }
            if !held { continuation.resume() }
        }
        if let failure = state.withLock({ $0.writeFailure }) { throw failure }
        state.withLock { $0.stdin.append(line) }
    }

    func closeInput() async { state.withLock { $0.closeCalls += 1 } }

    func stop(grace: Duration) async -> AgentExit {
        let exit = AgentExit(status: nil, signal: SIGTERM, reason: .requested, stderrTail: "")
        let first = state.withLock { state in
            state.stops.append(grace)
            return state.stops.count == 1 && state.exitsOnStop
        }
        if first {
            push(.exited(exit))
            push(nil)
        }
        return exit
    }

    /// `identity()` waits until `releaseIdentity()`: the moment between start and the second `meta.json`.
    func holdIdentity() { state.withLock { $0.holdsIdentity = true } }

    func releaseIdentity() {
        let held = state.withLock { state in
            state.holdsIdentity = false
            defer { state.heldIdentity = [] }
            return state.heldIdentity
        }
        held.forEach { $0.resume() }
    }

    func identity() async -> ProcessIdentity? {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let held = state.withLock { state in
                if state.holdsIdentity { state.heldIdentity.append(continuation) }
                return state.holdsIdentity
            }
            if !held { continuation.resume() }
        }
        return Self.identity
    }
}

/// A host as the broker sees it: what it was sent, and how fast it takes it.
final class FakeHost: Sendable {
    private struct State {
        var unread: [BrokerToHost] = []
        var all: [BrokerToHost] = []
        var closed = false
        var congested = false
        var drainWaiters: [CheckedContinuation<Void, Never>] = []
        /// For each record: its number and how many appends the journal had made by then.
        var appendsAtRecord: [(seq: Int64, appends: Int)] = []
    }

    private static let ids = Mutex<UInt64>(1_000)
    let id: UInt64
    let pid: Int32?
    private let appends: @Sendable () -> Int
    private let state = Mutex(State())

    init(pid: Int32?, congested: Bool = false, appends: @escaping @Sendable () -> Int = { 0 }) {
        id = Self.ids.withLock { value in
            value += 1
            return value
        }
        self.pid = pid
        self.appends = appends
        state.withLock { $0.congested = congested }
    }

    var peer: BrokerPeer {
        BrokerPeer(
            id: id, pid: pid,
            send: { [self] message in receive(message) },
            isCongested: { [self] in state.withLock { $0.congested && !$0.closed } },
            drained: { [self] in await drained() },
            close: { [self] in close() })
    }

    var all: [BrokerToHost] { state.withLock { $0.all } }
    var unreadCount: Int { state.withLock { $0.unread.count } }
    var isClosed: Bool { state.withLock { $0.closed } }
    var drainWaiters: Int { state.withLock { $0.drainWaiters.count } }
    var appendsAtRecord: [(seq: Int64, appends: Int)] { state.withLock { $0.appendsAtRecord } }

    private func receive(_ message: BrokerToHost) {
        let made = appends()
        state.withLock { state in
            state.unread.append(message)
            state.all.append(message)
            if case .record(let record) = message { state.appendsAtRecord.append((record.seq, made)) }
        }
    }

    /// The next `count` messages, in order. Fewer when they do not arrive in about 5 s.
    func next(_ count: Int) async -> [BrokerToHost] {
        _ = await eventually { self.unreadCount >= count }
        return state.withLock { state in
            let taken = Array(state.unread.prefix(count))
            state.unread.removeFirst(taken.count)
            return taken
        }
    }

    func setCongested(_ congested: Bool) {
        let waiters = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            state.congested = congested
            guard !congested else { return [] }
            defer { state.drainWaiters = [] }
            return state.drainWaiters
        }
        waiters.forEach { $0.resume() }
    }

    func close() {
        let waiters = state.withLock { state in
            state.closed = true
            defer { state.drainWaiters = [] }
            return state.drainWaiters
        }
        waiters.forEach { $0.resume() }
    }

    private func drained() async {
        await withCheckedContinuation { continuation in
            let waits = state.withLock { state in
                guard state.congested, !state.closed else { return false }
                state.drainWaiters.append(continuation)
                return true
            }
            if !waits { continuation.resume() }
        }
    }
}

/// A clock the test moves. A sleep ends when the time passes its deadline, or its task is cancelled.
final class ManualBrokerClock: Sendable {
    private struct Sleeper {
        let deadline: Duration
        let continuation: CheckedContinuation<Void, any Error>
    }

    private struct State {
        var now: Duration = .zero
        var sleepers: [Int: Sleeper] = [:]
        var lastId = 0
    }

    private let state = Mutex(State())

    var clock: BrokerClock {
        BrokerClock(now: { [self] in state.withLock { $0.now } }, sleep: { [self] in try await sleep($0) })
    }

    var sleepers: Int { state.withLock { $0.sleepers.count } }

    func waitForSleepers(_ count: Int = 1) async -> Bool {
        await eventually { self.sleepers >= count }
    }

    func advance(by duration: Duration) {
        let due = state.withLock { state -> [Sleeper] in
            state.now += duration
            let ids = state.sleepers.filter { $0.value.deadline <= state.now }.map(\.key)
            return ids.compactMap { state.sleepers.removeValue(forKey: $0) }
        }
        due.forEach { $0.continuation.resume() }
    }

    private func sleep(_ duration: Duration) async throws {
        let id = state.withLock { state in
            state.lastId += 1
            return state.lastId
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let cancelled = Task.isCancelled
                let waits = state.withLock { state in
                    guard !cancelled, duration > .zero else { return false }
                    state.sleepers[id] = Sleeper(deadline: state.now + duration, continuation: continuation)
                    return true
                }
                if cancelled {
                    continuation.resume(throwing: CancellationError())
                } else if !waits {
                    continuation.resume()
                }
            }
        } onCancel: {
            state.withLock { $0.sleepers.removeValue(forKey: id) }?.continuation.resume(throwing: CancellationError())
        }
    }
}

/// Power assertions that only count.
final class RecordingPower: PowerAssertions {
    private struct State {
        var held: Set<UInt32> = []
        var created = 0
        var refuses = false
    }

    private let state = Mutex(State())

    var held: Int { state.withLock { $0.held.count } }
    var created: Int { state.withLock { $0.created } }
    func refuse(_ refuses: Bool) { state.withLock { $0.refuses = refuses } }

    func create(reason: String) -> UInt32? {
        state.withLock { state in
            guard !state.refuses, reason == KeepAwake.reason else { return nil }
            state.created += 1
            state.held.insert(UInt32(state.created))
            return UInt32(state.created)
        }
    }

    func release(_ id: UInt32) { state.withLock { _ = $0.held.remove(id) } }
}

/// The real files, with switchable failures, counting every append.
final class ProbedJournalFiles: JournalFiles {
    let faulty = FaultyJournalFiles()
    private let count = Mutex(0)

    var appends: Int { count.withLock { $0 } }

    func prepare(_ directory: URL) throws(JournalFailure) { try faulty.prepare(directory) }
    func list(_ directory: URL) throws(JournalFailure) -> [String] { try faulty.list(directory) }
    func create(_ file: URL) throws(JournalFailure) { try faulty.create(file) }
    func read(_ file: URL, limit: Int) throws(JournalFailure) -> Data { try faulty.read(file, limit: limit) }
    func remove(_ file: URL) throws(JournalFailure) { try faulty.remove(file) }

    func append(_ data: Data, to file: URL) throws(JournalFailure) {
        try faulty.append(data, to: file)
        count.withLock { $0 += 1 }
    }
}

/// The pids a test says are alive.
final class AlivePids: Sendable {
    private let pids = Mutex<Set<Int32>>([])
    func insert(_ pid: Int32) { pids.withLock { _ = $0.insert(pid) } }
    func remove(_ pid: Int32) { pids.withLock { _ = $0.remove(pid) } }
    func contains(_ pid: Int32) -> Bool { pids.withLock { $0.contains(pid) } }
}

/// A short temporary data root: a broker's socket path must fit `sun_path`.
struct BrokerRoot {
    let url: URL

    init() throws {
        url = URL(fileURLWithPath: realTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("b2-" + UUID().uuidString.prefix(8), isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        chmod(url.path, 0o700)
    }

    func cleanUp() { try? FileManager.default.removeItem(at: url) }
}

/// One broker over a scripted agent, a real journal in a temporary folder and a manual clock.
struct BrokerFixture {
    static let sessionId = "6f9619ff-8b86-d011-b42d-00c04fc964ff"
    static let now = Date(timeIntervalSince1970: 1_796_000_000)
    static let build = "1.4.0-312"

    let root: BrokerRoot
    let paths: BrokerPaths
    let files = ProbedJournalFiles()
    let agent: ScriptedAgent
    let clock = ManualBrokerClock()
    let power = RecordingPower()
    let alive = AlivePids()
    let arguments: BrokerArguments
    let broker: AgentBroker
    let running: Task<Int32, Never>?

    init(
        agent: ScriptedAgent = ScriptedAgent(), limits: JournalLimits = .init(), keepAwake: Bool = false,
        sessionId: String = BrokerFixture.sessionId, brokerLimits: AgentBroker.Limits = .init(), runs: Bool = true
    ) throws {
        root = try BrokerRoot()
        paths = BrokerPaths(dataRoot: root.url)
        self.agent = agent
        try FileManager.default.createDirectory(at: paths.agents, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let folder = paths.agents.appendingPathComponent(Self.sessionId, isDirectory: true)
        let journal = try Journal(directory: folder, limits: limits, ephemeralPrefixes: [], files: files) { Self.now }
        arguments = BrokerArguments(
            sessionId: sessionId, dataRoot: root.url,
            agent: TransportSpec(
                executable: URL(fileURLWithPath: "/usr/local/bin/agent"), arguments: [], environment: [:],
                workingDirectory: URL(fileURLWithPath: "/tmp", isDirectory: true)),
            ephemeralPrefixes: [], keepAwake: keepAwake, detach: false)
        let alive = alive
        let broker = AgentBroker(
            arguments: arguments, transport: agent, journal: journal, power: power,
            isAlive: { alive.contains($0) }, clock: clock.clock, build: Self.build, limits: brokerLimits)
        self.broker = broker
        running = runs ? Task { await broker.run() } : nil
    }

    var folder: URL { paths.agents.appendingPathComponent(Self.sessionId, isDirectory: true) }
    var metaURL: URL { folder.appendingPathComponent("meta.json") }
    var meta: BrokerMeta? { BrokerMeta.read(metaURL, expecting: Self.sessionId) }

    var runResult: Int32? {
        get async { await running?.value }
    }

    /// Says hello as a new host and returns what the broker answered first.
    func hello(
        pid: Int32? = 200, protocols: [Int] = [1], afterSeq: Int64? = nil, congested: Bool = false
    ) async -> (host: FakeHost, reply: BrokerToHost) {
        let files = files
        let host = FakeHost(pid: pid, congested: congested, appends: { files.appends })
        if let pid { alive.insert(pid) }
        let reply = await broker.attach(host.peer, hello: .hello(protocols: protocols, build: Self.build, afterSeq: afterSeq))
        return (host, reply)
    }

    /// Attaches a host and takes its welcome out of what it has to read.
    func attachHost(afterSeq: Int64?, pid: Int32? = 100) async throws -> (host: FakeHost, welcome: BrokerWelcome) {
        let (host, reply) = await hello(pid: pid, afterSeq: afterSeq)
        guard case .welcome(let welcome) = reply else { throw AttachRefused(reply: reply) }
        #expect(await host.next(1) == [reply])
        return (host, welcome)
    }

    /// Sends one message and returns the replies to it. A write waits for its answer.
    func send(_ message: HostToBroker, from host: FakeHost) async -> [BrokerToHost] {
        let before = host.all.count
        let replies = await broker.handle(message, from: host.peer)
        guard case .write(let id, _) = message, replies.isEmpty else {
            _ = await host.next(replies.count)
            return replies
        }
        _ = await eventually { host.all.dropFirst(before).contains { $0.answers(id) } }
        return await host.next(1)
    }

    func rec(_ seq: Int64, _ direction: JournalRecord.Direction, _ text: String, id: UUID? = nil) -> JournalRecord {
        JournalRecord(seq: seq, direction: direction, at: Self.now, id: id, line: Data(text.utf8))
    }

    /// Something in the way of `meta.json`'s temporary file: every write of it fails.
    var metaBlocker: URL { folder.appendingPathComponent("meta.json.tmp", isDirectory: true) }

    func blockMeta() throws {
        try FileManager.default.createDirectory(at: metaBlocker, withIntermediateDirectories: false)
    }

    func unblockMeta() { rmdir(metaBlocker.path) }

    /// Moves the clock one retry tick at a time until the broker has ended, and returns how many it took.
    func ticksUntilTheEnd(atMost limit: Int = 50) async -> Int {
        let done = AlivePids()
        let waiter = Task {
            _ = await runResult
            done.insert(1)
        }
        var ticks = 0
        while ticks < limit, await eventually({ done.contains(1) || self.clock.sleepers > 0 }), !done.contains(1) {
            clock.advance(by: .seconds(1))
            ticks += 1
            // Let what the tick woke run on to its next sleep, or to the end.
            for _ in 0..<200 where !done.contains(1) && clock.sleepers == 0 { try? await Task.sleep(for: .milliseconds(1)) }
        }
        await waiter.value
        return ticks
    }

    func cleanUp() { root.cleanUp() }
}

struct AttachRefused: Error {
    let reply: BrokerToHost
}

extension BrokerToHost {
    var isWelcome: Bool {
        if case .welcome = self { return true }
        return false
    }

    func answers(_ id: UUID) -> Bool {
        switch self {
        case .written(let written, _): written == id
        case .refused(let refused, _): refused == id
        default: false
        }
    }
}

/// Leaves a socket file at `path` that nobody listens on, as a broker that crashed leaves it.
///
/// The socket is bound but never listens. A listener that is closed instead still answers
/// for a moment when another test is starting a child: Darwin's `posix_spawn` copies every
/// descriptor of this process into the child, close-on-exec or not, and drops them only when
/// the exec is done. Until then the closed listener has a holder, and a probe reads it as live.
func leaveStaleSocketFile(at path: String) throws {
    let descriptor = try BrokerSocket.check(socket(AF_UNIX, SOCK_STREAM, 0), "socket")
    defer { close(descriptor) }
    try BrokerSocket.check(try BrokerSocket.withAddress(path) { Darwin.bind(descriptor, $0, $1) }, "bind")
}

/// Whether the lock of `socket`'s path is free within about 200 ms. A lock that was just let go
/// can still be held for a moment by a copy in a child that another test is spawning.
func eventuallyFree(socket: String) -> Bool {
    for _ in 0..<20 {
        if SocketPathLock.isFree(socket: socket) { return true }
        usleep(10_000)
    }
    return false
}
