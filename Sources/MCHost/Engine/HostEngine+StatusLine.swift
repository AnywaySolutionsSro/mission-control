import Foundation
import MCProtocol

/// Claude Code's status line, relayed by `mc-hook statusline`: per session the model,
/// context used and cost estimate; host-wide the subscription's 5-hour and 7-day limits.
/// It runs on every change and every `WorkerSettings.statusLineRefreshSeconds`, so only
/// real changes are stored and broadcast.
extension HostEngine {
    /// A reset time further from now than these is not believed.
    static let resetPast: TimeInterval = 24 * 60 * 60
    static let resetFuture: TimeInterval = 31 * 24 * 60 * 60

    func statusLine(_ envelope: HookEnvelope) {
        let report = StatusReport(payload: envelope.payload)
        do {
            // Unknown sessions report nothing, not even the shared limits.
            guard let session = try session(envelope.sessionId) else { return }
            try updateMetrics(of: session, from: report)
        } catch {
            log("host: storing a session's status line failed: \(error)")
            return
        }
        updateUsage(from: report)
    }

    private func updateMetrics(of session: SessionInfo, from report: StatusReport) throws {
        let context = report.contextUsedPercent.map { Self.rounded($0, places: 1) }
        let cost = report.costUSD.map { Self.rounded($0, places: 2) }
        guard report.model != session.model || context != session.contextUsedPercent || cost != session.costUSD
        else { return }
        let updated = session.with(model: report.model, contextUsedPercent: context, costUSD: cost)
        try store.upsert(updated)
        try emit(.sessionUpdated(updated))
    }

    private func updateUsage(from report: StatusReport) {
        let now = clock()
        let observed = SubscriptionUsage(
            fiveHourPercent: report.fiveHourPercent.map { Self.rounded($0, places: 1) },
            fiveHourResetsAt: Self.resetDate(report.fiveHourResetsAt, now: now),
            sevenDayPercent: report.sevenDayPercent.map { Self.rounded($0, places: 1) },
            sevenDayResetsAt: Self.resetDate(report.sevenDayResetsAt, now: now),
            observedAt: now
        )
        // No limits at all (an API-key login, or none heard yet) says nothing new.
        guard observed.fiveHourPercent != nil || observed.sevenDayPercent != nil else { return }
        let changed = usage.map { !$0.sameLimits(as: observed) } ?? true
        usage = observed
        guard changed else { return }
        do {
            try emit(.usage(observed))
        } catch {
            log("host: announcing subscription usage failed: \(error)")
        }
    }

    static func resetDate(_ seconds: Double?, now: Date) -> Date? {
        guard let seconds else { return nil }
        let date = Date(timeIntervalSince1970: seconds)
        return (-resetPast...resetFuture).contains(date.timeIntervalSince(now)) ? date : nil
    }

    static func rounded(_ value: Double, places: Int) -> Double {
        let scale = pow(10, Double(places))
        return (value * scale).rounded() / scale
    }
}
