import Foundation
import MCProtocol

/// The numbers a Claude session reports: subscription windows from `rate_limit_event`, and a
/// turn's cost from its `result`.
enum ClaudeUsage {
    /// A reset further away than this, or not in the future, cannot be right and is dropped.
    static let maxResetAhead = ClaudeWindows.maxResetAhead
    static let maxCostUSD = 1_000_000.0
    static let rejectedStatus = "rejected"

    /// `previous` with the event's windows put in place: the one it is about
    /// (`rateLimitType`) and every one of its `unifiedWindows` (`ClaudeWindows`), shortest
    /// first. `rejected` and `usingOverage` are the newest event's word: a window is used up,
    /// and overage does not cover it, or does.
    static func limits(_ event: ClaudeRateLimit, previous: AgentLimits?, at now: Date) -> AgentLimits {
        let rejected = event.status == rejectedStatus && !event.isUsingOverage
        let unified = ClaudeWindows.windows(event.unifiedWindows, scale: 100, resetKey: "resetsAt", at: now)
        let fresh = (window(event, at: now).map { [$0] } ?? []) + unified
        let windows = ClaudeWindows.merged(fresh, into: previous?.windows ?? [])
        return AgentLimits(windows: windows, rejected: rejected, usingOverage: event.isUsingOverage, observedAt: now)
    }

    /// `get_usage`'s `rate_limits`, every window it names (`ClaudeWindows`; utilization in
    /// percent). Nil when it names none.
    static func limits(usageReply reply: JSONValue, at now: Date) -> AgentLimits? {
        let windows = ClaudeWindows.windows(reply["rate_limits"], scale: 1, resetKey: "resets_at", at: now)
        guard !windows.isEmpty else { return nil }
        return AgentLimits(windows: AgentUsage.ordered(windows), rejected: windows.contains { $0.usedPercent >= 100 }, observedAt: now)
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
        guard let kind = event.kind, let (minutes, model) = ClaudeWindows.parse(kind),
              let used = event.utilization ?? (event.status == rejectedStatus ? 1 : nil)
        else { return nil }
        let resetsAt = event.resetsAt.flatMap { $0 > now && $0 <= now + maxResetAhead ? $0 : nil }
        return UsageWindow(usedPercent: used * 100, resetsAt: resetsAt, windowMinutes: minutes, observedAt: now, model: model)
    }
}
