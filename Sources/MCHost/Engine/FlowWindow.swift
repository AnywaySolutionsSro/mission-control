import Foundation
import MCProtocol

/// How many unacknowledged bytes the host keeps on the way to one client: about a fifth of
/// a second of what the link has been delivering, so an urgent line never waits long behind
/// what was already sent, and a fast link is not held to a slow one's window.
///
/// The rate is what the client acknowledged over at least `sampleInterval`, and the best of
/// the last `samplesKept` samples counts: a quiet moment does not shrink the window, a link
/// that slowed down does within a few samples.
struct FlowWindow: Sendable, Equatable {
    /// Never less than this: twice the client's acknowledgement step, so a host that waits
    /// for the window is always owed an acknowledgement.
    static let minimumBytes = 2 * LinkAck.ackEveryBytes
    static let maximumBytes = 1024 * 1024
    /// The delivery time the window is sized for.
    static let horizon: Duration = .milliseconds(200)
    static let sampleInterval: Duration = .milliseconds(200)
    static let samplesKept = 5

    /// At the floor, what non-urgent lines may have on the way: this much of the link's time
    /// (`admissionBytes`).
    static let admissionHorizon: Duration = .milliseconds(400)
    static let floorHorizon: Duration = .milliseconds(500)
    /// The smallest piece a long line is cut into at the floor.
    static let minimumPieceBytes = 512

    private(set) var bytes = FlowWindow.minimumBytes
    /// The best delivery rate of the last samples taken while lines waited for the window, in
    /// bytes per second: what the link carries. Nil before the first such sample. A sample
    /// in which nothing waited says how much there was to send, not what the link carries,
    /// so a fast link that is idle is never taken for a slow one.
    var rate: Double? { heldSamples.max() }
    private var heldSamples: [Double] = []
    /// What was on the way when the current sample started.
    private var markedOnTheWay: Int64 = 0

    /// The link carries less than `minimumBytes` in `floorHorizon`: a window of
    /// `minimumBytes` would hold over half a second of it, so non-urgent lines are admitted
    /// by time instead (`admissionBytes`) and long lines go in pieces of `pieceBytes`. Below
    /// about 32 KB/s; the degraded link of spec §8a.1 (about 100 KB/s) never is.
    var isAtFloor: Bool {
        rate.map { $0 * (Self.floorHorizon / .seconds(1)) < Double(Self.minimumBytes) } ?? false
    }

    /// What non-urgent lines may have on the way at the floor: `admissionHorizon` of the link
    /// plus one piece (`pieceBytes`), never more than the window. The piece keeps the next
    /// line going while the acknowledgement of the last is on its way back: without it, the
    /// host would wait for each acknowledgement, deliver less than the link carries, and the
    /// link would sit idle.
    var admissionBytes: Int {
        min(Int((rate ?? 0) * (Self.admissionHorizon / .seconds(1))) + pieceBytes, bytes)
    }

    /// How long a line may be before it is cut (`LineParts`): `horizon` of the link at the
    /// floor, at least `minimumPieceBytes`; `LineParts.splitAbove` otherwise.
    var pieceBytes: Int {
        guard isAtFloor, let rate else { return LineParts.splitAbove }
        return min(max(Int(rate * (Self.horizon / .seconds(1))), Self.minimumPieceBytes), LineParts.splitAbove)
    }
    private var markedAt: ContinuousClock.Instant
    private var markedTotal: Int64
    /// Delivery rates in bytes per second, oldest first.
    private var samples: [Double] = []

    init(acknowledged total: Int64, at now: ContinuousClock.Instant) {
        markedAt = now
        markedTotal = total
    }

    /// Notes that the client has now received `total` bytes in all, with `onTheWay` bytes
    /// still on the way. The link limited the sample (`rate`) when lines waited for the window
    /// (`held`), or when more was on the way than twice what the sample delivered both at its
    /// start and at its end: a queue stood in front of the link all through it, not a burst
    /// that just left.
    mutating func acknowledged(
        _ total: Int64, at now: ContinuousClock.Instant, held: Bool = false, onTheWay: Int64 = 0
    ) {
        let elapsed = now - markedAt
        guard elapsed >= Self.sampleInterval else { return }
        let delivered = total - markedTotal
        let sample = Double(delivered) / (elapsed / .seconds(1))
        samples.append(sample)
        samples = Array(samples.suffix(Self.samplesKept))
        let queued = onTheWay >= 2 * delivered && markedOnTheWay >= 2 * delivered
        markedOnTheWay = onTheWay
        // At the floor, lines also wait for the host's own admission: such a sample may raise
        // the rate but never lower it, or the host would take its throttling for the link and
        // shrink. Only a standing queue says the link is slower.
        let selfLimited = if held, !queued, isAtFloor, let rate { sample < rate } else { false }
        if (held || queued) && !selfLimited {
            heldSamples.append(sample)
            heldSamples = Array(heldSamples.suffix(Self.samplesKept))
        }
        markedAt = now
        markedTotal = total
        let target = samples.reduce(0, max) * (Self.horizon / .seconds(1))
        bytes = min(max(Int(target), Self.minimumBytes), Self.maximumBytes)
    }
}
