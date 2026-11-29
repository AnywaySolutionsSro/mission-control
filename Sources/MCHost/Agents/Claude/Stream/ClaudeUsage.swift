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

    /// The turn's numbers, over what was known before it: a number this `result` does not
    /// report keeps its last value. The cost is a list-price estimate, bounded.
    ///
    /// The context share is what the turn's last request held (`ClaudeResult.contextTokens`)
    /// over the model's context window. `modelUsage`'s own token counts are not used: they add
    /// up every request of the session, and each tool round trip counts the context again.
    static func metrics(_ result: ClaudeResult, model: String?, previous: SessionMetrics?) -> SessionMetrics {
        let cost = result.totalCostUSD.flatMap { $0 >= 0 ? min($0, maxCostUSD) : nil }
        var share: Double?
        if let tokens = result.contextTokens, let size = contextWindow(result.modelUsage, model: model) {
            share = min(100, tokens / Double(size) * 100)
        }
        return SessionMetrics(
            model: model, contextUsedPercent: share ?? previous?.contextUsedPercent, costUSD: cost ?? previous?.costUSD)
    }

    /// The context window of the session's model: its own entry, or the only entry there is.
    /// Nil when several models are listed and none is the session's: the share is then unknown.
    static func contextWindow(_ usage: [ClaudeModelUsage], model: String?) -> Int? {
        let entry = usage.first { $0.model == model } ?? (usage.count == 1 ? usage.first : nil)
        return entry?.contextWindow.flatMap { $0 > 0 ? $0 : nil }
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
