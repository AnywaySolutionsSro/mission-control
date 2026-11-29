import Foundation
import MCProtocol

/// Reads Codex's usage reports: the subscription's rate-limit windows and how full the
/// model's context is. The numbers are the agent's, so each is checked before it is kept.
enum CodexUsage {
    /// The windows of a `RateLimitSnapshot`, in the order they are shown.
    static let slots = ["primary", "secondary"]
    /// Set when a limit was reached: Codex refuses turns until it resets.
    static let reachedKey = "rateLimitReachedType"
    /// A window that claims to reset later than this is reported without a reset time.
    static let maxResetAhead: TimeInterval = 366 * 24 * 3_600

    /// A `RateLimitSnapshot` (`account/rateLimits/read`, `account/rateLimits/updated`) as
    /// limits. `nil` when it names no readable window and no reached limit.
    static func limits(_ snapshot: JSONValue, at now: Date) -> AgentLimits? {
        let windows = slots.compactMap { window(snapshot[$0], at: now) }
        let rejected = WireField.string(snapshot, reachedKey) != nil || windows.contains { $0.usedPercent >= 100 }
        guard !windows.isEmpty || rejected else { return nil }
        return AgentLimits(windows: windows, rejected: rejected, observedAt: now)
    }

    /// `thread/tokenUsage/updated`: the last request's tokens over the model's context
    /// window, 0 to 100. `nil` when either is missing. No cost: a subscription has no price.
    static func metrics(tokenUsage: JSONValue, model: String?) -> SessionMetrics? {
        guard case .number(let used)? = tokenUsage["last"]?["totalTokens"], case .number(let window)? = tokenUsage["modelContextWindow"],
              used >= 0, window > 0, (used / window).isFinite
        else { return nil }
        return SessionMetrics(model: model, contextUsedPercent: min(100, used / window * 100), costUSD: nil)
    }

    private static func window(_ value: JSONValue?, at now: Date) -> UsageWindow? {
        guard case .number(let used)? = value?["usedPercent"] else { return nil }
        var resetsAt: Date?
        if case .number(let seconds)? = value?["resetsAt"], seconds > 0, seconds <= now.timeIntervalSince1970 + maxResetAhead {
            resetsAt = Date(timeIntervalSince1970: seconds)
        }
        return UsageWindow(usedPercent: used, resetsAt: resetsAt, windowMinutes: WireField.int(value, "windowDurationMins"), observedAt: now)
    }
}
