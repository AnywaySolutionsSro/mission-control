import Foundation

/// The feel budgets of spec §8a.1–8a.2, in one place. Tests assert against these, never
/// against numbers of their own.
///
/// A wall-clock assertion multiplies its budget by `headroom`: 5 in the gate, where
/// coverage instrumentation and parallel tests make timings loose, and 1 when
/// `OCTOPOD_PERF_STRICT=1` (the final walk, in a release build). Every budget also has a
/// count assertion that does not depend on the machine (spec R19).
public enum FeelBudget {
    /// One frame at 60 Hz.
    public static let frame: Duration = .microseconds(16_667)
    /// One frame at 120 Hz (a ProMotion MacBook Pro): what a scroll frame's main-thread
    /// work must fit (FEEL3).
    public static let promotionFrame: Duration = .microseconds(8_333)
    /// Main-thread cost of applying one timeline update at the item cap.
    public static let applyUpdateMedian: Duration = .milliseconds(4)
    public static let applyUpdateWorst: Duration = .milliseconds(8)
    public static let warmSwitch: Duration = .milliseconds(100)
    public static let coldSwitch: Duration = .milliseconds(300)
    public static let paletteOpen: Duration = .milliseconds(50)
    public static let filterKeystroke: Duration = .milliseconds(8)
    public static let approvalCard: Duration = .milliseconds(100)
    public static let hostAnswer: Duration = .milliseconds(20)
    public static let firstToken: Duration = .milliseconds(50)
    /// What one session's conversation may hold in the client, as `TimelineMemory` counts it.
    public static let clientBytesPerSession = 40 << 20
    /// A session neither shown nor watched for this long keeps only its last window.
    public static let idleTimeline: Duration = .seconds(600)

    /// The environment variable that turns the headroom off.
    public static let strictVariable = "OCTOPOD_PERF_STRICT"
    static let gateHeadroom = 5

    /// `budget` with the headroom wall-clock assertions allow.
    public static func allowed(_ budget: Duration) -> Duration {
        budget * headroom
    }

    /// What wall-clock assertions multiply their budget by.
    public static var headroom: Int {
        headroom(environment: ProcessInfo.processInfo.environment)
    }

    static func headroom(environment: [String: String]) -> Int {
        environment[strictVariable] == "1" ? 1 : gateHeadroom
    }
}

extension Duration {
    /// The duration in seconds, for `Date` arithmetic.
    var timeInterval: TimeInterval {
        TimeInterval(components.seconds) + TimeInterval(components.attoseconds) / 1e18
    }
}
