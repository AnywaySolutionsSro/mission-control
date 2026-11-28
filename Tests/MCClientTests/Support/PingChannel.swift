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
        state.withLock { $0.closed = true }
        continuation.finish()
    }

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
}

/// A sleep the test releases by hand: each `fire()` ends the oldest pending sleep.
final class ManualTicker: Sendable {
    private struct Sleeper {
        let id: UUID
        let duration: Duration
        let continuation: CheckedContinuation<Void, any Error>
    }

    private let sleepers = Mutex<[Sleeper]>([])
    private let requested = Mutex<[Duration]>([])

    var durations: [Duration] { requested.withLock { $0 } }
    var waiting: Int { sleepers.withLock { $0.count } }

    /// Pending sleeps of `duration`.
    func waiting(for duration: Duration) -> Int {
        sleepers.withLock { $0.filter { $0.duration == duration }.count }
    }

    func sleep(_ duration: Duration) async throws {
        requested.withLock { $0.append(duration) }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                sleepers.withLock { $0.append(Sleeper(id: id, duration: duration, continuation: continuation)) }
                // Cancelled before the sleeper was registered: the handler found nothing.
                if Task.isCancelled { cancel(id) }
            }
        } onCancel: {
            cancel(id)
        }
    }

    private func cancel(_ id: UUID) {
        let sleeper = sleepers.withLock { list -> Sleeper? in
            guard let index = list.firstIndex(where: { $0.id == id }) else { return nil }
            return list.remove(at: index)
        }
        sleeper?.continuation.resume(throwing: CancellationError())
    }

    /// Ends the oldest pending sleep of `duration` (of any length when nil); false when
    /// none is pending.
    @discardableResult
    func fire(_ duration: Duration? = nil) -> Bool {
        let sleeper = sleepers.withLock { list -> Sleeper? in
            guard let index = list.firstIndex(where: { duration == nil || $0.duration == duration }) else { return nil }
            return list.remove(at: index)
        }
        sleeper?.continuation.resume()
        return sleeper != nil
    }
}

/// Counts calls of an async hook.
final class CallCounter: Sendable {
    private let count = Mutex(0)
    var value: Int { count.withLock { $0 } }
    func call() { count.withLock { $0 += 1 } }
}
