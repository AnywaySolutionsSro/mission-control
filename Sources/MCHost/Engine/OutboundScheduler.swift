import Foundation
import MCProtocol

/// What one client is sent next: three bounded lanes and the pongs, and for a client that
/// acknowledges what it receives (`LinkAck`), a window of bytes on the way.
///
/// Order: pongs, then `urgent`, then `normal`, then `bulk`. A lane keeps its own order. Lines
/// cannot interleave, so a line that has started is finished; what the lanes decide is which
/// line starts next. A pong always goes. Everything else waits while a window of
/// unacknowledged bytes is on the way, so megabytes never pile up between the host and the
/// client ahead of an approval. Urgent lines have a reserve on top of the window.
///
/// A value type with no clock and no I/O: `ClientWriter` drives it, tests simulate it.
struct OutboundScheduler: Sendable {
    enum Lane: Int, Sendable, CaseIterable {
        /// The event stream (decisions, session state): small, and never reordered within.
        case urgent
        /// Replies, timeline pushes and supervisor updates.
        case normal
        /// Large chunks: artifacts, file pages, diffs.
        case bulk
    }

    /// Lines a lane holds; a sender waits (`ClientWriter`) while its lane is full.
    static let laneCapacity = 32
    static let pongCapacity = 8
    /// What urgent lines may add to a full window.
    static let urgentReserveBytes = 64 * 1024
    /// Normal lines in a row after which a waiting bulk line goes.
    static let fairness = 8

    private var pongs: [Data] = []
    private var lanes: [[Data]] = Lane.allCases.map { _ in [] }
    private var normalStreak = 0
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
        lanes[lane.rawValue].count < Self.laneCapacity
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
        if let line = lanes[Lane.urgent.rawValue].first, admits(line, reserve: Self.urgentReserveBytes) {
            return lanes[Lane.urgent.rawValue].removeFirst()
        }
        let bulkWaits = !lanes[Lane.bulk.rawValue].isEmpty
        let lane: Lane = lanes[Lane.normal.rawValue].isEmpty || (bulkWaits && normalStreak >= Self.fairness) ? .bulk : .normal
        guard let line = lanes[lane.rawValue].first, admits(line, reserve: 0) else { return nil }
        normalStreak = lane == .normal && bulkWaits ? normalStreak + 1 : 0
        return lanes[lane.rawValue].removeFirst()
    }

    /// A line starts when it fits the window, or when less than one acknowledgement step is
    /// on the way: the client acknowledges every `LinkAck.ackEveryBytes`, so a host that
    /// holds a line back is always owed an acknowledgement and never waits for the heartbeat.
    private func admits(_ line: Data, reserve: Int) -> Bool {
        guard let window, !finishing else { return true }
        return inFlight < Int64(LinkAck.ackEveryBytes) || inFlight + Int64(line.count) <= Int64(window.bytes + reserve)
    }
}
