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

    /// The rail shows only the meter's value and bar.
    @Test func railUsageMeter() {
        let model = DashboardFixtures.model(.warning)
        model.show(.inbox)
        assertAppearances(of: RootView(model: model, terminalHost: nil), size: SnapshotSize.window, named: "rail-meter")
    }
}
