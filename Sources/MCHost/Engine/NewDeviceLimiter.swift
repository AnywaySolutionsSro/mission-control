import Foundation

/// How many devices never seen before may be recorded (G5-4 / W4-SEC2).
///
/// Each new (address, key) pair adds a row to `clients` and sends a push, so a burst of
/// them would grow the table without bound and flood the phone. At most `maxPerWindow`
/// new devices are recorded per `window`; past that they are dropped, and the user hears
/// once per window that something keeps trying. Devices already known are never limited.
struct NewDeviceLimiter {
    static let maxPerWindow = 5
    static let window: TimeInterval = 60 * 60

    private var admitted: [Date] = []
    private var warnedAt: Date?

    enum Verdict: Equatable {
        case record
        /// Over the limit: drop it, and warn the user (the first refusal in a window).
        case refuse(warn: Bool)
    }

    mutating func admit(at now: Date) -> Verdict {
        let start = now.addingTimeInterval(-Self.window)
        admitted = admitted.filter { $0 > start }
        guard admitted.count >= Self.maxPerWindow else {
            admitted.append(now)
            return .record
        }
        let warn = warnedAt.map { $0 <= start } ?? true
        if warn { warnedAt = now }
        return .refuse(warn: warn)
    }
}
