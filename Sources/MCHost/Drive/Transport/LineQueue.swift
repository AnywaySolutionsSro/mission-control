import Foundation

/// The bounded queue between the thread that reads an agent's stdout and the driver.
///
/// `push` blocks the reading thread while the queue is full. A blocked reader stops reading,
/// the pipe fills, and the agent's own writes block: a slow driver slows the agent down
/// instead of growing the host's memory. `next` never blocks a thread.
final class LineQueue: @unchecked Sendable {
    private let maxLines: Int
    private let maxBytes: Int
    /// Guards everything below, and wakes a blocked `push`.
    private let condition = NSCondition()
    /// Waiting events are `events[head...]`; a slot is cleared when its event is taken.
    private var events: [TransportEvent?] = []
    private var head = 0
    private var bytes = 0
    /// Readers waiting for an event. Not empty only while no event waits.
    private var readers: [CheckedContinuation<TransportEvent?, Never>] = []
    private var finished = false
    private var abandoned = false

    init(maxLines: Int, maxBytes: Int) {
        self.maxLines = maxLines
        self.maxBytes = maxBytes
    }

    /// Events waiting for the driver.
    var count: Int { condition.withLock { events.count - head } }

    /// Readers waiting for an event (for tests).
    var waitingReaders: Int { condition.withLock { readers.count } }

    /// Adds an event, waiting for room first. One event always fits an empty queue, so a
    /// single line larger than `maxBytes` cannot block forever.
    func push(_ event: TransportEvent) {
        condition.withLock {
            let size = Self.size(of: event)
            while !abandoned, events.count > head, events.count - head >= maxLines || bytes + size > maxBytes {
                condition.wait()
            }
            deliver(event, size: size)
        }
    }

    /// Adds the last event without waiting for room, and ends the queue after it.
    func finish(with event: TransportEvent) {
        let waiting = condition.withLock {
            deliver(event, size: Self.size(of: event))
            finished = true
            defer { readers = [] }
            return readers
        }
        for reader in waiting { reader.resume(returning: nil) }
    }

    /// The driver stopped listening: drop what waits and everything that still comes, so
    /// the reading thread never blocks again and the agent's exit is still seen.
    func abandon() {
        let waiting = condition.withLock {
            abandoned = true
            events = []
            head = 0
            bytes = 0
            condition.broadcast()
            defer { readers = [] }
            return readers
        }
        for reader in waiting { reader.resume(returning: nil) }
    }

    /// The next event, or nil once the queue ended or was abandoned.
    func next() async -> TransportEvent? {
        await withCheckedContinuation { continuation in
            condition.withLock {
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

    private func deliver(_ event: TransportEvent, size: Int) {
        guard !abandoned else { return }
        if readers.isEmpty {
            events.append(event)
            bytes += size
        } else {
            readers.removeFirst().resume(returning: event)
        }
    }

    private func take() -> TransportEvent? {
        guard head < events.count, let event = events[head] else { return nil }
        events[head] = nil
        head += 1
        bytes -= Self.size(of: event)
        // Taken slots are cut off once they are at least half of the array: constant work
        // per event on average, without moving the whole queue for each one.
        if head * 2 >= events.count {
            events.removeFirst(head)
            head = 0
        }
        condition.broadcast()
        return event
    }

    private static func size(of event: TransportEvent) -> Int {
        guard case .line(let data) = event else { return 0 }
        return data.count
    }
}
