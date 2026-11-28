import Foundation

/// How the link to the host feels, from the round-trip time of its last ping.
struct LinkQuality: Equatable {
    /// Below this the link feels instant; below `fairLimit` it is usable; above, slow.
    static let goodLimit: Duration = .milliseconds(150)
    static let fairLimit: Duration = .milliseconds(500)

    let label: String
    /// For the signal bars: 1 good, 0.66 fair, 0.33 slow.
    let strength: Double
    let tone: ConnectionDescription.Tone

    init(latency: Duration) {
        let milliseconds = Int((latency / .milliseconds(1)).rounded())
        label = milliseconds < 1 ? "<1 ms" : "\(milliseconds) ms"
        if latency < Self.goodLimit {
            (strength, tone) = (1, .good)
        } else if latency < Self.fairLimit {
            (strength, tone) = (0.66, .pending)
        } else {
            (strength, tone) = (0.33, .bad)
        }
    }
}
