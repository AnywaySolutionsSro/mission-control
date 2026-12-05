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
        /// What the host pushes later than a reply: timeline and supervisor updates, health
        /// samples and port lists.
        case push
        /// Replies to slow requests.
        case normal
        /// Large chunks: artifacts, file pages, diffs.
        case bulk

        /// Lines the lane holds. The first three are filled without waiting, and a client
        /// that lets one overflow is cut off (`ClientWriter.push`): their sizes are the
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

    /// What became of an acknowledgement.
    enum Acknowledgement: Sendable, Equatable {
        case accepted
        /// It went backwards: ignored.
        case ignored
        /// It claimed more than was written: taken as "everything written". The two sides
        /// count differently, which is worth a log line.
        case clamped
    }

    static let pongCapacity = 8
    /// Acknowledging pings in a row that brought nothing new while lines waited for the
    /// window. A client pings every 2 s and its acknowledgement counts the bytes of a line
    /// still arriving, so this is 30 s in which not one byte more arrived although the
    /// link is alive: the two sides disagree about what arrived, and only a fresh
    /// connection fixes that.
    static let stalledPingLimit = 15
    /// What urgent and interactive lines may add to a full window.
    static let urgentReserveBytes = 16 * 1024
    /// Other lines in a row after which a waiting bulk line goes.
    static let fairness = 8

    /// A line waiting in a lane, and the message it encodes when that message may still be
    /// squashed (`OutboxSquash`).
    struct Queued: Sendable {
        var line: Data
        let message: ServerMessage?
        /// The pieces after `line` when the line was cut (`cutLongLines`): one entry in its
        /// lane all the same, so pieces never take another message's room.
        var rest: ArraySlice<Data> = []
    }

    /// The client joins pieces (`ClientFeature.lineParts`): a line of a lane other than
    /// `urgent` that is longer than the window's `pieceBytes` is cut when it is next to go.
    var cutsLongLines = false
    /// The client acknowledges by time (`ClientFeature.adaptiveAck`): only then are lines
    /// admitted by time and cut to the link at the floor. An older client keeps the window's
    /// rule and 32 KiB pieces.
    var adaptsToSlowLinks = false

    /// How long a line may be before it is cut: `LineParts.unmeasuredPieceBytes` until the link
    /// has been measured, then the window's `pieceBytes` for a client that adapts, else
    /// `LineParts.splitAbove`.
    var pieceLimit: Int {
        guard let window, window.rate != nil else { return LineParts.unmeasuredPieceBytes }
        return adaptsToSlowLinks ? window.pieceBytes : LineParts.splitAbove
    }

    private var pongs: [Data] = []
    private var lanes: [[Queued]] = Lane.allCases.map { _ in [] }
    private var streak = 0
    private var finishing = false
    private var stalledPings = 0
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
        lanes[lane.rawValue].append(Queued(line: line, message: nil))
    }

    /// Queues `message` (encoded as `line`) squashed into what waits in `lane`
    /// (`OutboxSquash`); a message the squash changed is encoded again with `encode`. When
    /// one cannot be, or would come out longer than `line` and `LineParts.splitAbove`, the
    /// lane is left as it was and `line` queued at its end. The caller checks `hasRoom(in:)`.
    mutating func enqueue(
        squashing message: ServerMessage, line: Data, in lane: Lane, encode: (ServerMessage) -> Data?
    ) {
        // Nothing to squash it with or into: queued as it is, without rebuilding the lane.
        guard message.isSquashable else {
            lanes[lane.rawValue].append(Queued(line: line, message: message))
            return
        }
        let queued = lanes[lane.rawValue]
        var slots = queued.enumerated().map { index, entry in
            // A line already cut, or started, is opaque: nothing is squashed across it.
            OutboxSquash.Slot(message: entry.rest.isEmpty ? entry.message : nil, origin: .queued(index))
        }
        OutboxSquash.enqueue(message, into: &slots)
        let longest = max(line.count, LineParts.splitAbove)
        var rebuilt: [Queued] = []
        rebuilt.reserveCapacity(slots.count)
        for slot in slots {
            switch slot.origin {
            case .queued(let index):
                rebuilt.append(queued[index])
            case .incoming:
                rebuilt.append(Queued(line: line, message: message))
            case .changed:
                guard let changed = slot.message, let data = encode(changed), data.count <= longest else {
                    lanes[lane.rawValue].append(Queued(line: line, message: message))
                    return
                }
                rebuilt.append(Queued(line: data, message: changed))
            }
        }
        lanes[lane.rawValue] = rebuilt
    }

    /// Pongs to a client that adapts, while other lines are on the way, at most this often.
    static let pongInterval: Duration = .seconds(2)
    private var lastPong: ContinuousClock.Instant?

    /// Whether to answer a ping now. A client that adapts acknowledges every
    /// `Pinger.ackPoll` while bytes arrive; a pong for each would take a fifth of a slow link.
    /// So a ping that acknowledges, from such a client, gets no pong within `pongInterval` of
    /// the last one while more than `LinkAck.minimumAckBytes` or a queued line is still on
    /// its way: those lines prove the link as well (`Pinger.heard`). Every other ping is
    /// answered: an idle link always answers, so a probe is never left unanswered.
    mutating func answersPing(acknowledging: Bool, at now: ContinuousClock.Instant) -> Bool {
        let busy = inFlight > Int64(LinkAck.minimumAckBytes) || lanes.contains { !$0.isEmpty }
        if adaptsToSlowLinks, acknowledging, busy, let lastPong, now - lastPong < Self.pongInterval {
            return false
        }
        lastPong = now
        return true
    }

    /// Queues the answer to a ping; only the newest `pongCapacity` are kept, since any of
    /// them proves the link and only the newest is timed.
    mutating func enqueuePong(_ line: Data) {
        pongs.append(line)
        pongs = Array(pongs.suffix(Self.pongCapacity))
    }

    /// True when the window has stayed shut through `stalledPingLimit` acknowledgements
    /// that brought nothing new: the stream is mute and the connection should end.
    var isMute: Bool { stalledPings >= Self.stalledPingLimit }

    func count(in lane: Lane) -> Int { lanes[lane.rawValue].count }

    /// The client received `received` bytes in all. The value comes from the client. One
    /// that goes backwards is ignored. One beyond what was written cannot be true either,
    /// but ignoring it would shut the window for good, so it counts as "everything
    /// written": the worst a client gains by lying is no flow control for itself.
    @discardableResult
    mutating func acknowledge(_ received: Int64, at now: ContinuousClock.Instant) -> Acknowledgement {
        guard received >= acknowledged else { return .ignored }
        let value = min(received, written)
        // Whether the link limited what went out since the last acknowledgement.
        let held = isHeldByWindow
        stalledPings = value == acknowledged && held ? stalledPings + 1 : 0
        acknowledged = value
        if window == nil {
            window = FlowWindow(acknowledged: value, at: now)
        } else {
            window?.acknowledged(value, at: now, held: held, onTheWay: written - value)
        }
        return received > written ? .clamped : .accepted
    }

    /// Drops everything queued and, with `final`, queues that one line: the connection is
    /// ending and `final` says why. The window no longer applies.
    mutating func finish(with final: Data?) {
        pongs = []
        lanes = Lane.allCases.map { _ in [] }
        finishing = true
        if let final { lanes[Lane.urgent.rawValue].append(Queued(line: final, message: nil)) }
    }

    /// The line to write now, or nil when nothing is queued or the window is full.
    mutating func next() -> Data? {
        cutLongLines()
        guard let line = take() else { return nil }
        written += Int64(line.count)
        return line
    }

    /// Lines wait, and none of them may start: the window is what holds them.
    private var isHeldByWindow: Bool {
        lanes.contains { !$0.isEmpty } && laneToServe() == nil
    }

    private mutating func take() -> Data? {
        if !pongs.isEmpty { return pongs.removeFirst() }
        guard let lane = laneToServe() else { return nil }
        if lane == .bulk || lanes[Lane.bulk.rawValue].isEmpty {
            streak = 0
        } else if lane != .urgent {
            streak += 1
        }
        var first = lanes[lane.rawValue][0]
        guard let piece = first.rest.first else { return lanes[lane.rawValue].removeFirst().line }
        let line = first.line
        first.line = piece
        first.rest = first.rest.dropFirst()
        lanes[lane.rawValue][0] = first
        return line
    }

    /// Cuts the first line of each lane but `urgent` into pieces of the window's
    /// `pieceBytes` when it is longer, for a client that joins them. It happens when the
    /// line is next, so the pieces fit the link as it is then, and a line still waiting can
    /// still be squashed whole.
    private mutating func cutLongLines() {
        guard cutsLongLines else { return }
        let limit = pieceLimit
        for lane in Lane.allCases where lane != .urgent {
            guard let first = lanes[lane.rawValue].first, first.rest.isEmpty, first.line.count > limit,
                  let pieces = LineParts.split(first.line, id: UUID(), above: limit, textBytes: LineParts.textBytes(for: limit))?
                      .compactMap({ try? LineCodec.encode($0) }), let head = pieces.first
            else { continue }
            lanes[lane.rawValue][0] = Queued(line: head, message: nil, rest: pieces.dropFirst())
        }
    }

    /// The lane whose first line starts next, or nil when nothing waits or the window holds
    /// it back.
    private func laneToServe() -> Lane? {
        // Bulk takes a turn after `fairness` lines of the lanes it yields to.
        let bulkWaits = !lanes[Lane.bulk.rawValue].isEmpty
        let order: [Lane] = bulkWaits && streak >= Self.fairness
            ? [.urgent, .bulk, .interactive, .push, .normal] : Lane.allCases
        guard let lane = order.first(where: { !lanes[$0.rawValue].isEmpty }) else { return nil }
        // A lane whose first line must wait for the window does not let a later lane
        // overtake it with a line that would fit: the window is for what comes first.
        return admits(lanes[lane.rawValue][0].line, reserve: lane.reserveBytes) ? lane : nil
    }

    /// A line starts when it fits the window, or when less than one acknowledgement step is
    /// on the way: the client acknowledges every `LinkAck.ackEveryBytes`, so a host that
    /// holds a line back is always owed an acknowledgement and never waits for the heartbeat.
    ///
    /// At the floor (`FlowWindow.isAtFloor`) a line of a lane without a reserve is admitted
    /// by time instead: when it fits `admissionBytes`, or when less than
    /// `LinkAck.minimumAckBytes` is on the way (a pong, the tail of a line). The client
    /// acknowledges in steps of a tenth of a second of the link, and every `Pinger.ackPoll`
    /// what arrived, a line still arriving included, so the host is never left waiting for
    /// the heartbeat (`ClientFeature.adaptiveAck`). So on a link slower than
    /// what is sent, an approval waits behind at most `admissionHorizon` of the link plus one
    /// piece, never behind `minimumBytes` of history.
    private func admits(_ line: Data, reserve: Int) -> Bool {
        guard let window, !finishing else { return true }
        if adaptsToSlowLinks, window.isAtFloor, reserve == 0 {
            return inFlight < Int64(LinkAck.minimumAckBytes) || inFlight + Int64(line.count) <= Int64(window.admissionBytes)
        }
        return inFlight < Int64(LinkAck.ackEveryBytes) || inFlight + Int64(line.count) <= Int64(window.bytes + reserve)
    }
}
