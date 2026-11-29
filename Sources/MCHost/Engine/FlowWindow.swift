import Foundation
import MCProtocol

/// How many unacknowledged bytes the host keeps on the way to one client: about a quarter
/// second of what the link has been delivering, so an urgent line never waits long behind
/// what was already sent, and a fast link is not held to a slow one's window.
///
/// The rate is what the client acknowledged over at least `sampleInterval`, and the best of
/// the last `samplesKept` samples counts: a quiet moment does not shrink the window, a link
/// that slowed down does within a few samples.
struct FlowWindow: Sendable, Equatable {
    /// Never less than this: several of the client's acknowledgement steps, so a host that
    /// waits for the window is always owed an acknowledgement.
    static let minimumBytes = 4 * LinkAck.ackEveryBytes
    static let maximumBytes = 1024 * 1024
    /// The delivery time the window is sized for.
    static let horizon: Duration = .milliseconds(250)
    static let sampleInterval: Duration = .milliseconds(200)
    static let samplesKept = 5

    private(set) var bytes = FlowWindow.minimumBytes
    private var markedAt: ContinuousClock.Instant
    private var markedTotal: Int64
    /// Delivery rates in bytes per second, oldest first.
    private var samples: [Double] = []

    init(acknowledged total: Int64, at now: ContinuousClock.Instant) {
        markedAt = now
        markedTotal = total
    }

    /// Notes that the client has now received `total` bytes in all.
    mutating func acknowledged(_ total: Int64, at now: ContinuousClock.Instant) {
        let elapsed = now - markedAt
        guard elapsed >= Self.sampleInterval else { return }
        samples.append(Double(total - markedTotal) / (elapsed / .seconds(1)))
        samples = Array(samples.suffix(Self.samplesKept))
        markedAt = now
        markedTotal = total
        let target = samples.reduce(0, max) * (Self.horizon / .seconds(1))
        bytes = min(max(Int(target), Self.minimumBytes), Self.maximumBytes)
    }
}
