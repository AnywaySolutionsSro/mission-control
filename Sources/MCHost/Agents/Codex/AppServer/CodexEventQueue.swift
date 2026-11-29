import Foundation

/// The bounded queue between a `CodexSession` and the one consumer of its events.
///
/// The session awaits `room()` before it takes its next line from the transport. While
/// `limit` or more events wait, it takes none: the transport's own queue fills, the pipe
/// fills, and app-server's writes block. A slow consumer slows the agent down instead of
/// growing the host's memory. `append` never waits, so the events of the one line in hand
/// always fit: the queue holds at most `limit` events plus those of one line.
final class CodexEventQueue: @unchecked Sendable {
    private let limit: Int
    private let lock = NSLock()
    /// Waiting events are `events[head...]`.
    private var events: [AgentEvent] = []
    private var head = 0
    /// The consumer, waiting for an event. Set only while no event waits.
    private var reader: CheckedContinuation<AgentEvent?, Never>?
    /// The session, waiting for room.
    private var writers: [CheckedContinuation<Void, Never>] = []
    private var finished = false
    private var draining = false
    private var abandoned = false

    init(limit: Int) {
        self.limit = limit
    }

    /// Events waiting for the consumer.
    var count: Int { lock.withLock { events.count - head } }

    /// Callers of `room()` that are waiting.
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
            var rest = ArraySlice(added)
            if let waiting = reader, let first = rest.popFirst() {
                reader = nil
                waiting.resume(returning: first)
            }
            events.append(contentsOf: rest)
        }
    }

    /// The session is stopping: `room()` no longer waits, so what the transport still holds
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
            // A consumer waits only while no event does.
            wakeReader()
        }
    }

    /// The consumer stopped listening: what waits and everything that still comes is dropped.
    func abandon() {
        lock.withLock {
            abandoned = true
            events = []
            head = 0
            wakeWriters()
            wakeReader()
        }
    }

    /// The next event, or nil once the queue finished and is empty, or was abandoned. One
    /// consumer reads: a second caller waiting at the same time gets nil.
    func next() async -> AgentEvent? {
        await withCheckedContinuation { continuation in
            lock.withLock {
                if let event = take() {
                    continuation.resume(returning: event)
                } else if finished || abandoned || reader != nil {
                    continuation.resume(returning: nil)
                } else {
                    reader = continuation
                }
            }
        }
    }

    // MARK: With the lock held

    private func take() -> AgentEvent? {
        guard head < events.count else { return nil }
        let event = events[head]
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

    private func wakeReader() {
        reader?.resume(returning: nil)
        reader = nil
    }
}
