import Foundation
import MCProtocol
import Synchronization
@testable import MCClient

/// A fake host link for heartbeat tests: answers hello with a snapshot line (announcing
/// ping, or an older host's without features), and answers pings as told.
final class PingChannel: ByteChannel {
    enum Pongs: Sendable {
        case answer
        case ignore
    }

    static let snapshot = ServerMessage.event(seq: 1, .snapshot(sessions: [], pending: []))
    /// An older host's snapshot: no `features`.
    static let olderSnapshot = Data(#"{"event":{"seq":1,"_1":{"snapshot":{"sessions":[],"pending":[]}}}}"#.utf8)

    private struct State {
        var written: [ClientMessage] = []
        var closed = false
        var pongs: Pongs
        var failWrites = false
        var stalled = false
        var stalledWrites: [CheckedContinuation<Void, any Error>] = []
    }

    private let stream: AsyncThrowingStream<Data, any Error>
    private let continuation: AsyncThrowingStream<Data, any Error>.Continuation
    private let state: Mutex<State>
    private let greeting: Data

    init(pongs: Pongs = .answer, olderHost: Bool = false) {
        (stream, continuation) = AsyncThrowingStream.makeStream()
        state = Mutex(State(pongs: pongs))
        greeting = olderHost ? Self.olderSnapshot : try! LineCodec.encode(Self.snapshot).dropLast()
    }

    func lines() -> AsyncThrowingStream<Data, any Error> { stream }

    func write(_ data: Data) async throws {
        let message = try LineCodec.decode(ClientMessage.self, from: data.dropLast())
        // A full pipe: the write does not return until the pipe drains or the link closes.
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            let wait = state.withLock { state in
                if state.stalled, !state.closed { state.stalledWrites.append(continuation) }
                return state.stalled && !state.closed
            }
            if !wait { continuation.resume() }
        }
        let (fail, pongs) = state.withLock { state in
            if !state.failWrites { state.written.append(message) }
            return (state.failWrites, state.pongs)
        }
        if fail { throw FakeError() }
        switch message {
        case .hello: continuation.yield(greeting)
        case .ping(let nonce) where pongs == .answer: serve(.pong(nonce: nonce))
        default: break
        }
    }

    func close() async {
        let stalled = state.withLock { state in
            state.closed = true
            defer { state.stalledWrites = [] }
            return state.stalledWrites
        }
        stalled.forEach { $0.resume(throwing: ChannelError.closed) }
        continuation.finish()
    }

    /// From now on a write hangs, the way a write to a full ssh pipe does.
    func stallWrites() {
        state.withLock { $0.stalled = true }
    }

    /// The pipe drains: hanging writes complete in order.
    func releaseWrites() {
        let stalled = state.withLock { state in
            state.stalled = false
            defer { state.stalledWrites = [] }
            return state.stalledWrites
        }
        stalled.forEach { $0.resume() }
    }

    var stalledWrites: Int { state.withLock { $0.stalledWrites.count } }

    func serve(_ message: ServerMessage) {
        continuation.yield(try! LineCodec.encode(message).dropLast())
    }

    func serveRaw(_ json: String) {
        continuation.yield(Data(json.utf8))
    }

    func set(pongs: Pongs) {
        state.withLock { $0.pongs = pongs }
    }

    func failWrites() {
        state.withLock { $0.failWrites = true }
    }

    var isClosed: Bool { state.withLock { $0.closed } }
    var sent: [ClientMessage] { state.withLock { $0.written } }
    var pings: [Int64] {
        sent.compactMap { if case .ping(let nonce) = $0 { nonce } else { nil } }
    }
    /// The bytes each ping acknowledged (`LinkAck`).
    var acknowledged: [Int64] { pings.compactMap(LinkAck.received) }
    /// The bytes of the snapshot line this channel greets with, newline included.
    var greetingBytes: Int64 { Int64(greeting.count) + 1 }
}

/// A clock the test moves by hand. `sleep` ends when `advance` reaches its deadline, so
/// heartbeats, probes and deadlines run on virtual time: 60 s pass in microseconds.
final class VirtualClock: Sendable {
    private struct Sleeper {
        let id: UUID
        let duration: Duration
        let deadline: ContinuousClock.Instant
        let continuation: CheckedContinuation<Void, any Error>
    }

    private struct State {
        var now = ContinuousClock.now
        var sleepers: [Sleeper] = []
    }

    private let state = Mutex(State())
    let start: ContinuousClock.Instant

    init() {
        start = state.withLock { $0.now }
    }

    var now: ContinuousClock.Instant { state.withLock { $0.now } }
    var elapsed: Duration { now - start }
    var waiting: Int { state.withLock { $0.sleepers.count } }

    /// Pending sleeps of `duration`.
    func waiting(for duration: Duration) -> Int {
        state.withLock { $0.sleepers.filter { $0.duration == duration }.count }
    }

    func sleep(_ duration: Duration) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                state.withLock {
                    $0.sleepers.append(Sleeper(id: id, duration: duration, deadline: $0.now + duration, continuation: continuation))
                }
                // Cancelled before the sleeper was registered: the handler found nothing.
                if Task.isCancelled { cancel(id) }
            }
        } onCancel: {
            cancel(id)
        }
    }

    private func cancel(_ id: UUID) {
        let sleeper = state.withLock { state -> Sleeper? in
            guard let index = state.sleepers.firstIndex(where: { $0.id == id }) else { return nil }
            return state.sleepers.remove(at: index)
        }
        sleeper?.continuation.resume(throwing: CancellationError())
    }

    /// Moves the clock forward and ends every sleep whose deadline has come, earliest first.
    func advance(_ duration: Duration) {
        let due = state.withLock { state -> [Sleeper] in
            state.now += duration
            let due = state.sleepers.filter { $0.deadline <= state.now }.sorted { $0.deadline < $1.deadline }
            state.sleepers.removeAll { $0.deadline <= state.now }
            return due
        }
        due.forEach { $0.continuation.resume() }
    }
}

/// Counts calls of an async hook.
final class CallCounter: Sendable {
    private let count = Mutex(0)
    var value: Int { count.withLock { $0 } }
    func call() { count.withLock { $0 += 1 } }
}
