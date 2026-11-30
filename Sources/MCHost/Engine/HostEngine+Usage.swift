import Foundation
import MCProtocol

/// What the engine keeps of the subscriptions' usage besides each agent's windows (`limits`).
struct UsageState {
    /// The clients that announced `ClientFeature.agentUsage`.
    var readers: Set<UUID> = []
    /// What those clients last heard.
    var announced: [AgentUsage] = []
    /// When a window was seen to reset early, by agent, length and model.
    var earlyResets: [WindowKey: Date] = [:]
    /// The usage probes under way, and when each agent's last one started.
    var probing: Set<AgentKind> = []
    var lastProbe: [AgentKind: Date] = [:]
    /// When the user last asked for each agent's usage (`refreshUsage`).
    var lastRefresh: [AgentKind: Date] = [:]
    /// Whether each window held now was last read by a probe (true) or a live session.
    var probedWindows: [WindowKey: Bool] = [:]
    /// Bumped whenever an agent's usage is forgotten (`forgetUsage`): a probe started before
    /// that may have read another account, and its result is dropped.
    var generations: [AgentKind: Int] = [:]

    struct WindowKey: Hashable {
        let agent: AgentKind
        let minutes: Int?
        let model: String?

        init(_ agent: AgentKind, _ window: UsageWindow) {
            self.agent = agent
            minutes = window.windowMinutes
            model = window.model
        }
    }
}

/// The subscriptions' usage windows, as the agents report them (`AgentEvent.limits`, spec
/// §6.10) and as the usage probes read them (`HostEngine+UsageProbe`). Each agent's newest are
/// kept in `limits`. Every client hears Claude's every-model windows as `SubscriptionUsage`
/// (`HostEvent.usage`), and the health sample carries Codex's (`CodexLimits`). A client that
/// announced `ClientFeature.agentUsage` hears every window of both (`ServerMessage.agentUsage`).
extension HostEngine {
    /// Claude's windows by their length in minutes.
    static let fiveHourMinutes = 300
    static let sevenDayMinutes = 10_080
    /// A window whose share falls by this many points or more before its scheduled reset was
    /// reset early (a provider's one-off reset). Usage within a window only grows, and the
    /// agents round to a point at most, so ordinary readings never fall this far.
    static let earlyResetDrop = 20.0
    /// A reading this close to the scheduled reset is the reset itself, not an early one.
    static let resetMargin: TimeInterval = 60
    /// A reading this much newer than the one clients heard is sent again, unchanged or not,
    /// so their "as of" stays true.
    static let usageReannounceAfter: TimeInterval = 60

    /// A session of `agent` (or, `probed`, a usage probe) reported its subscription's windows.
    func limitsArrived(_ reported: AgentLimits, agent: AgentKind, probed: Bool = false) {
        let previous = limits[agent]
        // Claude reports a window at a time: what it did not name this time stands.
        let windows = agent == .claude
            ? ClaudeWindows.merged(reported.windows, into: previous?.windows ?? []) : reported.windows
        noteEarlyResets(agent, from: previous?.windows ?? [], to: reported.windows, probed: probed, at: reported.observedAt)
        let kept = AgentLimits(
            windows: windows, rejected: reported.rejected, usingOverage: reported.usingOverage, observedAt: reported.observedAt)
        limits[agent] = kept
        if agent == .claude { announceSubscriptionUsage(Self.subscriptionUsage(kept)) }
        announceAgentUsage()
    }

    /// A probe read `agent`'s windows. Kept unless a newer reading arrived meanwhile, or the
    /// agent's sign-in changed since the probe started (`generation`, nil: now).
    func limitsProbed(_ probed: AgentLimits, agent: AgentKind, generation: Int? = nil) {
        if let generation, generation != usageGeneration(agent) {
            log("host: a \(agent.rawValue) usage reading from before its sign-in changed was dropped")
            return
        }
        if let current = limits[agent], current.observedAt >= probed.observedAt { return }
        limitsArrived(probed, agent: agent, probed: true)
    }

    func usageGeneration(_ agent: AgentKind) -> Int {
        usageState.generations[agent, default: 0]
    }

    /// `agent`'s sign-in changed (signed out, signed in again, or maybe another account): what
    /// is held of its windows may be another account's, so it is dropped with its early resets,
    /// and readers hear the agent has none. An older client keeps Claude's last
    /// `HostEvent.usage`, which has no form for "none".
    func forgetUsage(of agent: AgentKind) {
        usageState.generations[agent] = usageGeneration(agent) + 1
        guard limits[agent] != nil else { return }
        limits[agent] = nil
        usageState.probedWindows = usageState.probedWindows.filter { $0.key.agent != agent }
        usageState.earlyResets = usageState.earlyResets.filter { $0.key.agent != agent }
        if agent == .claude { usage = nil }
        log("host: \(agent.rawValue)'s sign-in changed; its usage is no longer known")
        announceAgentUsage()
    }

    private func announceSubscriptionUsage(_ observed: SubscriptionUsage) {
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

    /// Claude's five-hour and seven-day windows (those every model counts toward), rounded to
    /// a tenth of a percent.
    static func subscriptionUsage(_ limits: AgentLimits) -> SubscriptionUsage {
        let five = limits.windows.first { $0.windowMinutes == fiveHourMinutes && $0.model == nil }
        let seven = limits.windows.first { $0.windowMinutes == sevenDayMinutes && $0.model == nil }
        return SubscriptionUsage(
            fiveHourPercent: five.map { rounded($0.usedPercent) }, fiveHourResetsAt: five?.resetsAt,
            sevenDayPercent: seven.map { rounded($0.usedPercent) }, sevenDayResetsAt: seven?.resetsAt,
            observedAt: limits.observedAt)
    }

    static func rounded(_ value: Double) -> Double {
        (value * 10).rounded() / 10
    }

    /// Codex's windows as a session or the probe last reported them, for the health sample, in
    /// the order Codex gives them (primary, secondary). Nil before any has said.
    public func codexLimits() -> CodexLimits? {
        guard let reported = limits[.codex], let primary = reported.windows.first else { return nil }
        return CodexLimits(primary: primary, secondary: reported.windows.dropFirst().first, planType: nil)
    }

    // MARK: Early resets

    /// Marks and logs each reported window whose share fell by `earlyResetDrop` points or more
    /// while its scheduled reset was more than `resetMargin` ahead. A Claude window is compared
    /// only with its own last reading from the same source (`rate_limit_event` or `get_usage`):
    /// the two figures need not agree, and a gap between them is no reset. Each reported
    /// window's source is recorded.
    private func noteEarlyResets(
        _ agent: AgentKind, from old: [UsageWindow], to reported: [UsageWindow], probed: Bool, at now: Date
    ) {
        let source = agent == .claude && probed
        for window in reported {
            let key = UsageState.WindowKey(agent, window)
            let sameSource = usageState.probedWindows[key] == source
            usageState.probedWindows[key] = source
            guard sameSource, let before = old.first(where: { UsageState.WindowKey(agent, $0) == key }),
                  let scheduled = before.resetsAt, now < scheduled - Self.resetMargin,
                  before.usedPercent - window.usedPercent >= Self.earlyResetDrop
            else { continue }
            usageState.earlyResets[key] = now
            log("host: \(agent.rawValue)'s \(Self.windowLabel(window)) window reset early: "
                + "\(Int(before.usedPercent.rounded()))% → \(Int(window.usedPercent.rounded()))%")
        }
    }

    /// "10080-minute Fable", for the log.
    static func windowLabel(_ window: UsageWindow) -> String {
        let length = window.windowMinutes.map { "\($0)-minute" } ?? "unknown"
        return window.model.map { length + " " + $0 } ?? length
    }

    // MARK: Announcing

    /// Each agent's windows as clients hear them: rounded to a tenth of a percent, with an
    /// early reset marked for `UsageWindow.earlyResetShownFor` after it was seen.
    func agentUsageReport() -> [AgentUsage] {
        let now = clock()
        usageState.earlyResets = usageState.earlyResets.filter {
            now.timeIntervalSince($0.value) < UsageWindow.earlyResetShownFor
        }
        return [AgentKind.claude, .codex].compactMap { agent in
            guard let reported = limits[agent], !reported.windows.isEmpty || reported.rejected else { return nil }
            let windows = reported.windows.compactMap { window in
                UsageWindow(
                    usedPercent: Self.rounded(window.usedPercent), resetsAt: window.resetsAt, windowMinutes: window.windowMinutes,
                    observedAt: window.observedAt, model: window.model,
                    resetEarlyAt: usageState.earlyResets[UsageState.WindowKey(agent, window)])
            }
            return AgentUsage(
                agent: agent, windows: windows, limitReached: reported.rejected, usingExtraUsage: reported.usingOverage,
                observedAt: reported.observedAt)
        }
    }

    /// Sends the report to the clients that read it, when it says something new: a changed
    /// window or flag, or a reading `usageReannounceAfter` newer.
    func announceAgentUsage() {
        let report = agentUsageReport()
        guard Self.worthAnnouncing(report, over: usageState.announced) else { return }
        usageState.announced = report
        broadcast(.agentUsage(report), only: usageState.readers)
    }

    static func worthAnnouncing(_ new: [AgentUsage], over old: [AgentUsage]) -> Bool {
        guard new.count == old.count else { return true }
        return zip(new, old).contains { fresh, heard in
            fresh.agent != heard.agent || fresh.limitReached != heard.limitReached
                || fresh.usingExtraUsage != heard.usingExtraUsage || fresh.windows.count != heard.windows.count
                || zip(fresh.windows, heard.windows).contains { a, b in
                    a.usedPercent != b.usedPercent || a.resetsAt != b.resetsAt || a.windowMinutes != b.windowMinutes
                        || a.model != b.model || a.resetEarlyAt != b.resetEarlyAt
                        || a.observedAt.timeIntervalSince(b.observedAt) >= usageReannounceAfter
                }
        }
    }
}
