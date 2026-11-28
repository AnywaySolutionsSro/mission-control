import Foundation
import MCProtocol

/// The Dashboard: health is watched only while it shows, and watched again on every new
/// connection (each starts with a snapshot) so a reconnect resumes the samples.
extension AppModel {
    /// The dashboard as it reads now (countdowns follow `now`).
    public var dashboard: DashboardModel {
        DashboardModel.make(dashboardData, sessions: sessions, now: now)
    }

    func healthAreaChanged(from old: AppArea) {
        let showing = selection.area == .dashboard
        guard showing != (old == .dashboard) else { return }
        onSend(showing ? .watchHealth : .unwatchHealth)
    }

    func rewatchHealth() {
        if selection.area == .dashboard {
            onSend(.watchHealth)
        }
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
