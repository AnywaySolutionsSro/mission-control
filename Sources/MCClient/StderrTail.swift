import Foundation
import MCProtocol
import Synchronization

/// The last `capacity` bytes of a child's stderr, for a short error summary.
struct StderrTail {
    static let summaryLength = 300

    let capacity: Int
    private(set) var bytes = Data()

    init(capacity: Int = 4096) {
        self.capacity = capacity
    }

    mutating func append(_ chunk: Data) {
        bytes = Data((bytes + chunk).suffix(capacity))
    }

    /// The tail as sanitized single-line text of at most 300 characters, or nil if it is empty.
    var summary: String? {
        let text = TextSanitizer.plain(String(decoding: bytes, as: UTF8.self), maxLength: Self.summaryLength)
        return text.isEmpty ? nil : text
    }
}

/// Drains a stderr descriptor on its own thread into a `StderrTail`, then closes it.
/// Draining also keeps the child from blocking on a full stderr pipe.
final class StderrCollector: Sendable {
    private struct State {
        var tail = StderrTail()
        var finished = false
    }

    private let state = Mutex(State())

    init(fd: Int32) {
        Thread { [self] in
            // A read error ends collection like end of file: this text is advisory only.
            _ = LinePump.drain(
                read: { buffer in retryingOnInterrupt { read(fd, buffer.baseAddress, buffer.count) } },
                chunk: { chunk in state.withLock { $0.tail.append(chunk) } }
            )
            _ = close(fd)
            state.withLock { $0.finished = true }
        }.start()
    }

    /// Waits up to `grace` (less if the task is cancelled) for end of file, then returns
    /// the summary collected so far.
    func summary(grace: Duration) async -> String? {
        let deadline = ContinuousClock.now + grace
        while !state.withLock({ $0.finished }), ContinuousClock.now < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(10))
        }
        return state.withLock { $0.tail.summary }
    }
}
