import Foundation

/// The Claude subscription's rolling limits, as Claude Code's status line last reported
/// them. Every limit is optional: an API-key login has none, and a window Claude has not
/// heard about yet is absent. Percentages are 0...100.
public struct SubscriptionUsage: Codable, Sendable, Hashable {
    public let fiveHourPercent: Double?
    public let fiveHourResetsAt: Date?
    public let sevenDayPercent: Double?
    public let sevenDayResetsAt: Date?
    /// When the host last heard these values.
    public let observedAt: Date

    public init(
        fiveHourPercent: Double?,
        fiveHourResetsAt: Date?,
        sevenDayPercent: Double?,
        sevenDayResetsAt: Date?,
        observedAt: Date
    ) {
        self.fiveHourPercent = fiveHourPercent
        self.fiveHourResetsAt = fiveHourResetsAt
        self.sevenDayPercent = sevenDayPercent
        self.sevenDayResetsAt = sevenDayResetsAt
        self.observedAt = observedAt
    }

    /// True when both report the same limits, whenever they were observed.
    public func sameLimits(as other: SubscriptionUsage) -> Bool {
        fiveHourPercent == other.fiveHourPercent && fiveHourResetsAt == other.fiveHourResetsAt
            && sevenDayPercent == other.sevenDayPercent && sevenDayResetsAt == other.sevenDayResetsAt
    }
}
