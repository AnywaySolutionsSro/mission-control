import Foundation
import MCProtocol

/// The numbers a Claude session reports: subscription windows from `rate_limit_event`, and a
/// turn's cost from its `result`.
enum ClaudeUsage {
    /// The windows Octopod shows, by the name the event gives them. Any other window (a
    /// per-model weekly one, overage) changes no window.
    static let windowMinutes: [String: Int] = ["five_hour": 300, "seven_day": 10_080]
    /// A reset further away than this, or not in the future, cannot be right and is dropped.
    static let maxResetAhead: TimeInterval = 31 * 24 * 60 * 60
    static let maxCostUSD = 1_000_000.0
    static let rejectedStatus = "rejected"

    /// `previous` with the event's window replaced, shortest window first. `rejected` is the
    /// newest event's word: a window is used up and overage does not cover it.
    static func limits(_ event: ClaudeRateLimit, previous: AgentLimits?, at now: Date) -> AgentLimits {
        let rejected = event.status == rejectedStatus && !event.isUsingOverage
        var windows = previous?.windows ?? []
        if let window = window(event, at: now) {
            windows.removeAll { $0.windowMinutes == window.windowMinutes }
            windows.append(window)
            windows.sort { minutes($0) < minutes($1) }
        }
        return AgentLimits(windows: windows, rejected: rejected, observedAt: now)
    }

    /// The turn's numbers. The cost is a list-price estimate, bounded.
    ///
    /// The context share is not reported: `modelUsage` adds up every request of the session
    /// (each tool round trip counts the whole context again), so it is not the context in
    /// use, and `ClaudeResult` carries no per-request usage to read it from.
    static func metrics(_ result: ClaudeResult, model: String?) -> SessionMetrics {
        let cost = result.totalCostUSD.flatMap { $0 >= 0 ? min($0, maxCostUSD) : nil }
        return SessionMetrics(model: model, contextUsedPercent: nil, costUSD: cost)
    }

    private static func window(_ event: ClaudeRateLimit, at now: Date) -> UsageWindow? {
        guard let kind = event.kind, let minutes = windowMinutes[kind],
              let used = event.utilization ?? (event.status == rejectedStatus ? 1 : nil)
        else { return nil }
        let resetsAt = event.resetsAt.flatMap { $0 > now && $0 <= now + maxResetAhead ? $0 : nil }
        return UsageWindow(usedPercent: used * 100, resetsAt: resetsAt, windowMinutes: minutes, observedAt: now)
    }

    private static func minutes(_ window: UsageWindow) -> Int {
        window.windowMinutes ?? 0
    }
}
