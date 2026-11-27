import Foundation
import MCProtocol
import Synchronization
@testable import MCClient

struct FakeError: Error, Equatable {}

/// An in-memory `ByteChannel`: the test plays the host by calling `serve`/`drop`.
final class FakeChannel: ByteChannel {
    enum WriteBehaviour: Sendable {
        case succeed
        case fail
        /// Suspends until the writing task is cancelled, then succeeds.
        case waitForCancellation
    }

    private struct State {
        var written: [Data] = []
        var closed = false
    }

    private let stream: AsyncThrowingStream<Data, any Error>
    private let continuation: AsyncThrowingStream<Data, any Error>.Continuation
    private let state = Mutex(State())
    private let writeBehaviour: WriteBehaviour

    init(write: WriteBehaviour = .succeed) {
        (stream, continuation) = AsyncThrowingStream.makeStream()
        writeBehaviour = write
    }

    func lines() -> AsyncThrowingStream<Data, any Error> { stream }

    func write(_ data: Data) async throws {
        switch writeBehaviour {
        case .succeed: break
        case .fail: throw FakeError()
        case .waitForCancellation: try? await Task.sleep(for: .seconds(3600))
        }
        state.withLock { $0.written.append(data) }
    }

    func close() async {
        state.withLock { $0.closed = true }
        continuation.finish()
    }

    func serve(_ message: ServerMessage) throws {
        serveRaw(try LineCodec.encode(message).dropLast())
    }

    func serveRaw(_ line: Data) {
        continuation.yield(line)
    }

    func drop() {
        continuation.finish()
    }

    var isClosed: Bool { state.withLock { $0.closed } }

    var sent: [ClientMessage] {
        get throws {
            try state.withLock { $0.written }.map { try LineCodec.decode(ClientMessage.self, from: $0) }
        }
    }
}

/// Hands out scripted channels (or failures) in order, then hangs until cancelled.
actor ChannelScript {
    enum Step {
        case channel(FakeChannel)
        case failure
    }

    private var steps: [Step]
    private(set) var calls = 0

    init(_ steps: [Step]) {
        self.steps = steps
    }

    func make() async throws -> any ByteChannel {
        calls += 1
        guard !steps.isEmpty else {
            try await Task.sleep(for: .seconds(3600))
            throw FakeError()
        }
        switch steps.removeFirst() {
        case .channel(let channel): return channel
        case .failure: throw FakeError()
        }
    }
}

/// Records requested delays and returns at once.
final class SleepRecorder: Sendable {
    private let delays = Mutex<[Duration]>([])

    var recorded: [Duration] { delays.withLock { $0 } }

    func sleep(_ duration: Duration) async throws {
        delays.withLock { $0.append(duration) }
    }
}

extension AsyncStream.Iterator {
    /// The next `count` elements, or fewer if the stream ends. (Dropping an AsyncStream
    /// iterator cancels the stream, so tests keep one iterator per stream.)
    mutating func next(_ count: Int) async -> [Element] {
        var result: [Element] = []
        while result.count < count, let element = await next() {
            result.append(element)
        }
        return result
    }
}
