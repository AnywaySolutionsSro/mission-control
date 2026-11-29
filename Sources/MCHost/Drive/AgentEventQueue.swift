import Foundation

/// The bounded queue between a driver and the one consumer of its events.
///
/// A driver awaits `room()` before it takes its next line from the transport. While `limit`
/// or more events wait, it takes none: the transport's own queue fills, the pipe fills, and
/// the agent's writes block. A slow consumer slows the agent down instead of growing the
/// host's memory. `append` never waits, so the events of the one line in hand always fit.
final class AgentEventQueue: @unchecked Sendable {
    private let limit: Int
    private let lock = NSLock()
    /// Waiting events are `events[head...]`; a slot is cleared when its event is taken.
    private var events: [AgentEvent?] = []
    private var head = 0
    /// Consumers waiting for an event. Not empty only while no event waits.
    private var readers: [CheckedContinuation<AgentEvent?, Never>] = []
    /// The driver, waiting for room.
    private var writers: [CheckedContinuation<Void, Never>] = []
    private var finished = false
    private var draining = false
    private var abandoned = false
    private var onAbandon: (@Sendable () -> Void)?

    init(limit: Int) {
        self.limit = limit
    }

    /// What `abandon` runs, once: the driver stops its agent when nobody listens any more.
    func whenAbandoned(_ handler: @escaping @Sendable () -> Void) {
        lock.withLock { onAbandon = handler }
    }

    /// Events waiting for the consumer.
    var count: Int { lock.withLock { events.count - head } }

    /// Callers of `room()` that are waiting (for tests).
    var waitingWriters: Int { lock.withLock { writers.count } }

    /// Returns once fewer than `limit` events wait, or at once after `drain`, `finish` or
    /// `abandon`.
    func room() async {
        await withCheckedContinuation { continuation in
            lock.withLock {
                if events.count - head < limit || draining || finished || abandoned {
                    continuation.resume()
                } else {
                    writers.append(continuation)
                }
            }
        }
    }

    /// Adds events without waiting. Nothing is added after `finish` or `abandon`.
    func append(_ added: [AgentEvent]) {
        lock.withLock {
            guard !finished, !abandoned else { return }
            for event in added {
                if readers.isEmpty {
                    events.append(event)
                } else {
                    readers.removeFirst().resume(returning: event)
                }
            }
        }
    }

    /// The driver is stopping: `room()` no longer waits, so what the transport still holds
    /// (a bounded amount) is read to its end.
    func drain() {
        lock.withLock {
            draining = true
            wakeWriters()
        }
    }

    /// No event follows: the consumer's stream ends after what still waits.
    func finish() {
        lock.withLock {
            finished = true
            wakeWriters()
            wakeReaders()
        }
    }

    /// The consumer stopped listening: what waits and everything that still comes is dropped.
    func abandon() {
        let handler = lock.withLock { () -> (@Sendable () -> Void)? in
            abandoned = true
            events = []
            head = 0
            wakeWriters()
            wakeReaders()
            defer { onAbandon = nil }
            return onAbandon
        }
        handler?()
    }

    /// The next event, or nil once the queue finished and is empty, or was abandoned.
    func next() async -> AgentEvent? {
        await withCheckedContinuation { continuation in
            lock.withLock {
                if let event = take() {
                    continuation.resume(returning: event)
                } else if finished || abandoned {
                    continuation.resume(returning: nil)
                } else {
                    readers.append(continuation)
                }
            }
        }
    }

    // MARK: With the lock held

    private func take() -> AgentEvent? {
        guard head < events.count, let event = events[head] else { return nil }
        events[head] = nil
        head += 1
        // Taken slots are cut off once they are at least half of the array: constant work
        // per event on average.
        if head * 2 >= events.count {
            events.removeFirst(head)
            head = 0
        }
        if events.count - head < limit { wakeWriters() }
        return event
    }

    private func wakeWriters() {
        for writer in writers { writer.resume() }
        writers = []
    }

    private func wakeReaders() {
        for reader in readers { reader.resume(returning: nil) }
        readers = []
    }
}

/// Runs work that may never finish, and stops waiting for it after a bound in real time.
enum BoundedWork {
    enum Outcome<Value: Sendable>: Sendable {
        case finished(Value)
        /// Not finished within the bound. The work goes on in its own task.
        case late
    }

    /// Resumes one continuation, once: with the work's value or with `late`, whichever is first.
    private final class Gate<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var waiter: CheckedContinuation<Outcome<Value>, Never>?

        init(_ waiter: CheckedContinuation<Outcome<Value>, Never>) {
            self.waiter = waiter
        }

        func open(_ outcome: Outcome<Value>) {
            let waiting = lock.withLock { () -> CheckedContinuation<Outcome<Value>, Never>? in
                defer { waiter = nil }
                return waiter
            }
            waiting?.resume(returning: outcome)
        }
    }

    /// Waits on a `SuspendingClock`: the time the Mac sleeps does not count, so work that is
    /// under way when the Studio sleeps is not `late` the moment it wakes.
    static let suspendingSleep: @Sendable (Duration) async throws -> Void = { try await SuspendingClock().sleep(for: $0) }

    /// `work`'s value, or `late` once `limit` of awake time has passed (`sleep`, by default
    /// `suspendingSleep`). The caller is never held longer than that, even by work that
    /// ignores cancellation.
    static func run<Value: Sendable>(
        within limit: Duration, sleep: @escaping @Sendable (Duration) async throws -> Void = suspendingSleep,
        _ work: @escaping @Sendable () async -> Value
    ) async -> Outcome<Value> {
        await withCheckedContinuation { continuation in
            let gate = Gate(continuation)
            let timer = Task {
                // Cancelled when the work finished first: then there is nothing to say.
                guard (try? await sleep(limit)) != nil else { return }
                gate.open(.late)
            }
            Task {
                gate.open(.finished(await work()))
                timer.cancel()
            }
        }
    }
}
