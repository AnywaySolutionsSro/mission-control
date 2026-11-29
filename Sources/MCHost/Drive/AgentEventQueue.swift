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

    init(limit: Int) {
        self.limit = limit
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
        lock.withLock {
            abandoned = true
            events = []
            head = 0
            wakeWriters()
            wakeReaders()
        }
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
