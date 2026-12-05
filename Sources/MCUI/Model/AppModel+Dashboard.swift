import Foundation
import MCProtocol

/// The Dashboard: health is watched only while it shows, and watched again on every new
/// connection (each starts with a snapshot) so a reconnect resumes the samples.
extension AppModel {
    /// The dashboard as it reads now (countdowns follow `now`).
    public var dashboard: DashboardModel {
        DashboardModel.make(dashboardData, sessions: sessions, installed: installedAgents, now: now)
    }

    /// The agents the inventory found installed; nil before it is known.
    var installedAgents: Set<AgentKind>? {
        agents.inventory.isEmpty ? nil : Set(agents.inventory.filter(\.installed).map(\.agent))
    }

    static let usageRefreshEvery: TimeInterval = 60
    static let usageRefreshHelp = "Reads Claude's and Codex's limits now. It starts each agent briefly in an empty "
        + "folder of Octopod's; starting Claude runs your SessionStart hooks, plugins and user MCP servers. "
        + "Once a minute at most."

    /// The Studio reads the agents' usage on request (`ClientMessage.refreshUsage`).
    public var offersUsageRefresh: Bool { hostFeatures.contains(.agentUsage) }

    /// A refresh was asked for less than `usageRefreshEvery` ago.
    public var usageRefreshWaits: Bool {
        lastUsageRefresh.map { now.timeIntervalSince($0) < Self.usageRefreshEvery } ?? false
    }

    /// Asks the Studio to read each shown agent's usage now, on the user's click. Claude is read
    /// only this way while none of its sessions runs.
    public func refreshUsage() {
        guard offersUsageRefresh, !usageRefreshWaits else { return }
        lastUsageRefresh = now
        for agent in UsageMeters.shownAgents(dashboardData, installed: installedAgents) {
            onSend(.refreshUsage(agent: agent))
        }
    }

    func healthAreaChanged(from old: AppArea) {
        let showing = Self.watchesHealth(selection.area)
        guard showing != Self.watchesHealth(old) else { return }
        onSend(showing ? .watchHealth : .unwatchHealth)
    }

    func rewatchHealth() {
        if Self.watchesHealth(selection.area) {
            onSend(.watchHealth)
        }
    }

    /// The Dashboard and Home (whose usage card shows Codex's limits, which come with health).
    static func watchesHealth(_ area: AppArea) -> Bool {
        area == .dashboard || area == .home
    }

    /// The host's subscription limits (`HostEvent.usage`) as the dashboard's windows.
    func applySubscriptionUsage(_ usage: SubscriptionUsage) {
        func window(_ percent: Double?, _ resetsAt: Date?, minutes: Int) -> UsageWindow? {
            percent.flatMap {
                UsageWindow(usedPercent: $0, resetsAt: resetsAt, windowMinutes: minutes, observedAt: usage.observedAt)
            }
        }
        applyClaudeUsage(ClaudeUsage(
            weekly: window(usage.sevenDayPercent, usage.sevenDayResetsAt, minutes: 7 * 24 * 60),
            fiveHour: window(usage.fiveHourPercent, usage.fiveHourResetsAt, minutes: 5 * 60)))
    }

    /// Each agent's windows (`ServerMessage.agentUsage`): the full set, so an agent the host no
    /// longer reports is forgotten.
    func applyAgentUsage(_ reports: [AgentUsage]) {
        var byAgent: [AgentKind: AgentUsage] = [:]
        for report in AgentUsage.bounded(reports) { byAgent[report.agent] = report }
        dashboardData.agentUsage = byAgent
    }

    /// A session's context and cost as its row reports them (the status line's values); a
    /// row without either leaves what is known.
    func noteSessionUsage(_ session: SessionInfo) {
        guard session.contextUsedPercent != nil || session.costUSD != nil else { return }
        applySessionUsage(
            SessionUsage(contextPercent: session.contextUsedPercent, costUSD: session.costUSD), for: session.id)
    }

    /// The Claude limits from a worker's status line.
    public func applyClaudeUsage(_ usage: ClaudeUsage) {
        dashboardData.claude = usage
    }

    /// A session's context and cost from its status line.
    public func applySessionUsage(_ usage: SessionUsage, for sessionId: String) {
        dashboardData.sessionUsage[sessionId] = usage
    }
}
