import Foundation
import MCProtocol

/// The subscriptions' usage windows, as the agents report them (`AgentEvent.limits`, spec
/// §6.10): Claude's become the host-wide `SubscriptionUsage` every client hears, Codex's
/// become the health sample's `CodexLimits`. One report per agent is kept, the newest.
extension HostEngine {
    /// Claude's windows by their length in minutes.
    static let fiveHourMinutes = 300
    static let sevenDayMinutes = 10_080

    /// A session of `agent` reported its subscription's windows.
    func limitsArrived(_ reported: AgentLimits, agent: AgentKind) {
        limits[agent] = reported
        guard agent == .claude else { return }
        let observed = Self.subscriptionUsage(reported)
        // No window at all (none heard yet) says nothing new.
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

    /// Claude's five-hour and seven-day windows, rounded to a tenth of a percent.
    static func subscriptionUsage(_ limits: AgentLimits) -> SubscriptionUsage {
        let five = limits.windows.first { $0.windowMinutes == fiveHourMinutes }
        let seven = limits.windows.first { $0.windowMinutes == sevenDayMinutes }
        return SubscriptionUsage(
            fiveHourPercent: five.map { rounded($0.usedPercent) }, fiveHourResetsAt: five?.resetsAt,
            sevenDayPercent: seven.map { rounded($0.usedPercent) }, sevenDayResetsAt: seven?.resetsAt,
            observedAt: limits.observedAt)
    }

    static func rounded(_ value: Double) -> Double {
        (value * 10).rounded() / 10
    }

    /// Codex's windows as a session of it last reported them, for the health sample, in the
    /// order Codex gives them (primary, secondary). Nil before any Codex session has said.
    public func codexLimits() -> CodexLimits? {
        guard let reported = limits[.codex], let primary = reported.windows.first else { return nil }
        return CodexLimits(primary: primary, secondary: reported.windows.dropFirst().first, planType: nil)
    }
}
