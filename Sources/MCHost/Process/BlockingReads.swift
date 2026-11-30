import Dispatch
import Foundation
import Synchronization

/// Runs blocking file work on one serial queue of its own, with a deadline.
///
/// A file read can block for as long as the volume under it takes to answer. Done on the
/// engine's actor, that stops the host from answering approvals meanwhile; done on Swift's
/// cooperative threads, a few stuck reads starve everything else. Here the caller gets an
/// answer after `timeout` at the latest (`nil`), a read that is stuck holds only this
/// queue's one thread, and once `maxWaiting` jobs are queued behind it further ones are
/// refused at once instead of piling up.
public struct BlockingReads: Sendable {
    public static let defaultTimeout: Duration = .seconds(5)
    public static let defaultMaxWaiting = 16

    /// Where every instance's deadline fires. Not the shared pool: a held pool would keep the
    /// caller waiting past `timeout`. Its work only resumes a continuation.
    private static let deadlines = DispatchQueue(label: "octopod.blocking-reads.deadlines")

    private let queue: DispatchQueue
    private let timeout: Duration
    private let maxWaiting: Int
    private let waiting = Counter()

    public init(label: String, timeout: Duration = defaultTimeout, maxWaiting: Int = defaultMaxWaiting) {
        queue = DispatchQueue(label: label, qos: .userInitiated)
        self.timeout = timeout
        self.maxWaiting = maxWaiting
    }

    /// The result of `work`, or nil when it did not finish in time or too many jobs wait
    /// already. `work` still runs to its end in the first case; its result is dropped.
    public func run<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T? {
        guard waiting.enter(limit: maxWaiting) else { return nil }
        let waiting = waiting
        let (queue, timeout) = (queue, timeout)
        return await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
            let answer = Once(continuation)
            queue.async {
                let value = work()
                waiting.leave()
                answer.resume(value)
            }
            let (seconds, attoseconds) = timeout.components
            let nanoseconds = Int(seconds) * 1_000_000_000 + Int(attoseconds / 1_000_000_000)
            Self.deadlines.asyncAfter(deadline: .now() + .nanoseconds(nanoseconds)) { answer.resume(nil) }
        }
    }

    /// Jobs queued or running (for tests).
    var waitingCount: Int { waiting.value }

    /// How many jobs are queued or running.
    private final class Counter: Sendable {
        private let count = Mutex(0)

        var value: Int { count.withLock { $0 } }

        func enter(limit: Int) -> Bool {
            count.withLock { count in
                guard count < limit else { return false }
                count += 1
                return true
            }
        }

        func leave() {
            count.withLock { $0 -= 1 }
        }
    }

    /// Resumes a continuation with the first value it is given; later ones are dropped.
    private final class Once<T: Sendable>: Sendable {
        private let continuation: Mutex<CheckedContinuation<T?, Never>?>

        init(_ continuation: CheckedContinuation<T?, Never>) {
            self.continuation = Mutex(continuation)
        }

        func resume(_ value: T?) {
            let pending = continuation.withLock { held in
                defer { held = nil }
                return held
            }
            pending?.resume(returning: value)
        }
    }
}
