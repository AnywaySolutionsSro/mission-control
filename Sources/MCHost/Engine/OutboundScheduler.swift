import Foundation
import MCProtocol

/// What one client is sent next: bounded lanes and the pongs, and for a client that
/// acknowledges what it receives (`LinkAck`), a window of bytes on the way.
///
/// Order: pongs, then the lanes in the order of `Lane`. A lane keeps its own order. Lines
/// cannot interleave, so a line that has started is finished; what the lanes decide is which
/// line starts next. A pong always goes. Everything else waits while a window of
/// unacknowledged bytes is on the way, so megabytes never pile up between the host and the
/// client ahead of an approval. Urgent and interactive lines have a reserve on top of the
/// window.
///
/// A value type with no clock and no I/O: `ClientWriter` drives it, tests simulate it.
struct OutboundScheduler: Sendable {
    enum Lane: Int, Sendable, CaseIterable {
        /// The event stream (decisions, session state): small, and never reordered within.
        case urgent
        /// Replies to what a person is waiting on: deciding, interrupting, sending, watching.
        case interactive
        /// What the host pushes later than a reply: timeline and supervisor updates.
        case push
        /// Replies to slow requests, health samples, port lists.
        case normal
        /// Large chunks: artifacts, file pages, diffs.
        case bulk

        /// Lines the lane holds. The first three are filled without waiting, and a client
        /// that lets one overflow is cut off (`ClientWriter.offer`): their sizes are the
        /// buffers the event stream and `ClientOutbox` had. A sender to the last two waits
        /// (`ClientWriter.send`).
        var capacity: Int {
            switch self {
            case .urgent: 1_024
            case .interactive: 64
            case .push: 256
            case .normal, .bulk: 32
            }
        }

        /// What the lane's lines may add to a full window.
        var reserveBytes: Int {
            switch self {
            case .urgent, .interactive: OutboundScheduler.urgentReserveBytes
            case .push, .normal, .bulk: 0
            }
        }
    }

    static let pongCapacity = 8
    /// What urgent and interactive lines may add to a full window.
    static let urgentReserveBytes = 16 * 1024
    /// Other lines in a row after which a waiting bulk line goes.
    static let fairness = 8

    private var pongs: [Data] = []
    private var lanes: [[Data]] = Lane.allCases.map { _ in [] }
    private var streak = 0
    private var finishing = false
    /// Bytes handed out by `next()`.
    private(set) var written: Int64 = 0
    /// Bytes the client says it received.
    private(set) var acknowledged: Int64 = 0
    /// Nil until the client's first acknowledgement: an older client is never held back.
    private(set) var window: FlowWindow?

    var inFlight: Int64 { written - acknowledged }
    var isEmpty: Bool { pongs.isEmpty && lanes.allSatisfy(\.isEmpty) }

    func hasRoom(in lane: Lane) -> Bool {
        lanes[lane.rawValue].count < lane.capacity
    }

    /// Queues a line (newline included). The caller checks `hasRoom(in:)` first.
    mutating func enqueue(_ line: Data, in lane: Lane) {
        lanes[lane.rawValue].append(line)
    }

    /// Queues the answer to a ping; only the newest `pongCapacity` are kept, since any of
    /// them proves the link and only the newest is timed.
    mutating func enqueuePong(_ line: Data) {
        pongs.append(line)
        pongs = Array(pongs.suffix(Self.pongCapacity))
    }

    /// The client received `received` bytes in all. The value comes from the client, so one
    /// that goes backwards or beyond what was written is ignored (false).
    @discardableResult
    mutating func acknowledge(_ received: Int64, at now: ContinuousClock.Instant) -> Bool {
        guard received >= acknowledged, received <= written else { return false }
        acknowledged = received
        if window == nil {
            window = FlowWindow(acknowledged: received, at: now)
        } else {
            window?.acknowledged(received, at: now)
        }
        return true
    }

    /// Drops everything queued and, with `final`, queues that one line: the connection is
    /// ending and `final` says why. The window no longer applies.
    mutating func finish(with final: Data?) {
        pongs = []
        lanes = Lane.allCases.map { _ in [] }
        finishing = true
        if let final { lanes[Lane.urgent.rawValue].append(final) }
    }

    /// The line to write now, or nil when nothing is queued or the window is full.
    mutating func next() -> Data? {
        guard let line = take() else { return nil }
        written += Int64(line.count)
        return line
    }

    private mutating func take() -> Data? {
        if !pongs.isEmpty { return pongs.removeFirst() }
        let bulkWaits = !lanes[Lane.bulk.rawValue].isEmpty
        // Bulk takes a turn after `fairness` lines of the lanes it yields to.
        let order: [Lane] = bulkWaits && streak >= Self.fairness
            ? [.urgent, .bulk, .interactive, .push, .normal] : Lane.allCases
        for lane in order {
            guard let line = lanes[lane.rawValue].first else { continue }
            // A lane whose first line must wait for the window does not let a later lane
            // overtake it with a line that would fit: the window is for what comes first.
            guard admits(line, reserve: lane.reserveBytes) else { return nil }
            if lane == .bulk || !bulkWaits {
                streak = 0
            } else if lane != .urgent {
                streak += 1
            }
            return lanes[lane.rawValue].removeFirst()
        }
        return nil
    }

    /// A line starts when it fits the window, or when less than one acknowledgement step is
    /// on the way: the client acknowledges every `LinkAck.ackEveryBytes`, so a host that
    /// holds a line back is always owed an acknowledgement and never waits for the heartbeat.
    private func admits(_ line: Data, reserve: Int) -> Bool {
        guard let window, !finishing else { return true }
        return inFlight < Int64(LinkAck.ackEveryBytes) || inFlight + Int64(line.count) <= Int64(window.bytes + reserve)
    }
}
