import AppKit
import MCProtocol
import SnapshotTesting
import SwiftUI
import Testing
@testable import MCUI

/// The Dashboard in dark and light: normal, warning, critical and nothing reported, with
/// the sidebar pinned open so its usage meter shows.
@MainActor
@Suite(.snapshots(record: .missing))
struct DashboardSnapshotTests {
    static func window(_ model: AppModel) -> RootView {
        RootView(model: model, terminalHost: HostAddress("studio.local"), sidebar: SidebarLayout(isPinned: true))
    }

    @Test func dashboardNormal() {
        assertAppearances(of: Self.window(DashboardFixtures.model(.normal)), size: SnapshotSize.window, named: "dashboard-normal")
    }

    @Test func dashboardWarning() {
        assertAppearances(of: Self.window(DashboardFixtures.model(.warning)), size: SnapshotSize.window, named: "dashboard-warning")
    }

    @Test func dashboardCritical() {
        assertAppearances(of: Self.window(DashboardFixtures.model(.critical)), size: SnapshotSize.window, named: "dashboard-critical")
    }

    @Test func dashboardNoData() {
        assertAppearances(of: Self.window(DashboardFixtures.empty()), size: SnapshotSize.window, named: "dashboard-empty")
    }

    /// USG1: both agents' meters in the sidebar: Claude on extra usage, Codex's reading 20
    /// minutes old; then an installed agent with no reading yet.
    @Test func sidebarWithBothMeters() {
        let model = UsageSnapshotFixtures.model()
        let sidebar = Sidebar(model: model, hostLabel: "studio.local", layout: SidebarLayout(isPinned: true))
            .padding(Metrics.windowInset)
            .background(Palette.canvas)
        assertAppearances(of: sidebar, size: CGSize(width: 260, height: 760), named: "sidebar-usage-both")
        let unknown = Models.typical()
        unknown.apply(.agentInventory(AgentFixtures.both))
        assertAppearances(
            of: Sidebar(model: unknown, hostLabel: "studio.local", layout: SidebarLayout(isPinned: true))
                .padding(Metrics.windowInset).background(Palette.canvas),
            size: CGSize(width: 260, height: 760), named: "sidebar-usage-not-known")
    }

    /// USG1: the whole Usage card: every Claude window (5-hour, weekly, Fable and Opus weekly),
    /// an early reset, extra usage, Codex's two windows, the Supervisor's API budget and Refresh.
    @Test func dashboardUsageCard() {
        let model = UsageSnapshotFixtures.model()
        model.apply(hostFeatures: [.agentUsage])
        model.show(.dashboard)
        assertAppearances(of: Self.window(model), size: SnapshotSize.window, named: "dashboard-usage-card")
    }

    /// The rail shows only the meter's value and bar.
    @Test func railUsageMeter() {
        let model = DashboardFixtures.model(.warning)
        model.show(.inbox)
        assertAppearances(of: RootView(model: model, terminalHost: nil), size: SnapshotSize.window, named: "rail-meter")
    }
}

/// Both agents' windows for the USG1 snapshots.
@MainActor
enum UsageSnapshotFixtures {
    static func window(
        _ percent: Double, minutes: Int = 10_080, model: String? = nil, resetsIn: TimeInterval = 4 * 86_400 + 20 * 3_600,
        age: TimeInterval = 180, early: Bool = false
    ) -> UsageWindow {
        let now = DashboardFixtures.now
        return UsageWindow(
            usedPercent: percent, resetsAt: now.addingTimeInterval(resetsIn), windowMinutes: minutes,
            observedAt: now.addingTimeInterval(-age), model: model, resetEarlyAt: early ? now.addingTimeInterval(-600) : nil)!
    }

    static func model() -> AppModel {
        let model = Models.typical()
        model.apply(.agentInventory(AgentFixtures.both))
        model.apply(.supervisorBudget(DashboardFixtures.budget(.normal)))
        let now = DashboardFixtures.now
        model.apply(.agentUsage([
            AgentUsage(
                agent: .claude,
                windows: [
                    window(41, minutes: 300, resetsIn: 7_200), window(66), window(3, model: "Fable", early: true),
                    window(92, model: "Opus"),
                ],
                limitReached: false, usingExtraUsage: true, observedAt: now),
            AgentUsage(
                agent: .codex, windows: [window(12, minutes: 300, resetsIn: 3_600, age: 20 * 60), window(74, age: 20 * 60)],
                limitReached: false, observedAt: now),
        ]))
        return model
    }
}
