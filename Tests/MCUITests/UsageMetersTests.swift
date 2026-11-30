import AppKit
import Foundation
import SwiftUI
import MCProtocol
import Testing
@testable import MCUI

/// USG1: the Usage card's agent rows and the sidebar's meters, from every window each agent
/// reports, with their freshness, an early reset and extra usage.
@MainActor
struct UsageMetersTests {
    let now = DashboardFixtures.now

    func window(
        _ percent: Double, minutes: Int? = 10_080, model: String? = nil, resetsIn: TimeInterval? = 4 * 86_400 + 20 * 3_600,
        age: TimeInterval = 180, early: TimeInterval? = nil
    ) -> UsageWindow {
        UsageWindow(
            usedPercent: percent, resetsAt: resetsIn.map { now.addingTimeInterval($0) }, windowMinutes: minutes,
            observedAt: now.addingTimeInterval(-age), model: model, resetEarlyAt: early.map { now.addingTimeInterval(-$0) })!
    }

    /// Both agents' windows as a host that announces `agentUsage` sends them.
    var reports: [AgentUsage] {
        [
            AgentUsage(
                agent: .claude,
                windows: [window(66), window(12, minutes: 300, resetsIn: 7_200), window(31, model: "Fable"), window(8, model: "Opus")],
                limitReached: false, usingExtraUsage: true, observedAt: now),
            AgentUsage(agent: .codex, windows: [window(12, minutes: 300, resetsIn: 3_600), window(40)], limitReached: false, observedAt: now),
        ]
    }

    func model(inventory: [AgentStatus]? = AgentFixtures.both) -> AppModel {
        let model = Models.typical()
        model.apply(.connected)
        if let inventory { model.apply(.agentInventory(inventory)) }
        model.apply(.agentUsage(reports))
        return model
    }

    @Test func everyWindowEachAgentReportsIsARowWithItsResetAndAge() throws {
        let dashboard = model().dashboard
        #expect(dashboard.usage.map(\.id) == [
            "claude-5h", "claude-weekly", "claude-weekly-fable", "claude-weekly-opus", "codex-5h", "codex-weekly", "supervisor",
        ])
        #expect(dashboard.usage.map(\.title) == [
            "Claude 5-hour", "Claude weekly", "Fable weekly", "Opus weekly", "Codex 5-hour", "Codex weekly", "Supervisor API budget",
        ])
        let weekly = try #require(dashboard.usage.first { $0.id == "claude-weekly" })
        #expect(weekly.value == "66 %")
        // Extra usage shows on the agent's headline row only.
        #expect(weekly.caption == "using extra usage · resets in 4d 20h · as of 3m ago")
        #expect(dashboard.usage.first?.caption == "resets in 2h 0m · as of 3m ago")
        #expect(dashboard.usage.first { $0.id == "codex-weekly" }?.caption == "resets in 4d 20h · as of 3m ago")
        // The sidebar shows each agent's weekly row, the very same rows.
        #expect(dashboard.sidebar.map(\.id) == ["claude-weekly", "codex-weekly"])
        #expect(dashboard.sidebar[0] == weekly)
    }

    @Test func anAgentThatIsNotInstalledIsNotShown() {
        let dashboard = model(inventory: [AgentFixtures.claude(), AgentFixtures.codex(installed: false)]).dashboard
        #expect(!dashboard.usage.contains { $0.id.hasPrefix("codex") })
        #expect(dashboard.sidebar.map(\.id) == ["claude-weekly"])
    }

    @Test func anInstalledAgentWithNoReadingIsNotKnownYetNeverZero() {
        let model = Models.typical()
        model.apply(.agentInventory(AgentFixtures.both))
        let dashboard = model.dashboard
        #expect(dashboard.sidebar.map(\.title) == ["Claude weekly", "Codex weekly"])
        #expect(dashboard.sidebar.allSatisfy { $0.value == "—" && $0.fraction == nil && $0.caption == "not known yet" })
        #expect(dashboard.usage.map(\.id) == ["claude-weekly", "codex-weekly", "supervisor"])
    }

    @Test func aReadingFromAnOlderHostStillShows() {
        // No `agentUsage`: Claude's from `HostEvent.usage`, Codex's from the health sample.
        let model = DashboardFixtures.model(.normal)
        model.apply(.agentInventory(AgentFixtures.both))
        #expect(model.dashboard.sidebar.map(\.value) == ["36 %", "20 %"])
        // Once the host sends them, its report is what counts.
        model.apply(.agentUsage(reports))
        #expect(model.dashboard.sidebar.map(\.value) == ["66 %", "40 %"])
        // An agent the host no longer reports falls back to the older source.
        model.apply(.agentUsage([reports[1]]))
        #expect(model.dashboard.sidebar.map(\.value) == ["36 %", "40 %"])
    }

    @Test func anEarlyResetIsShownOnItsRowForAWhile() {
        let reset = window(3, early: 600)
        #expect(UsageMeters.row(reset, id: "w", title: "W", extra: false, now: now).caption
            == "Reset early, now 3 % · resets in 4d 20h · as of 3m ago")
        let old = window(3, early: UsageWindow.earlyResetShownFor)
        #expect(UsageMeters.row(old, id: "w", title: "W", extra: false, now: now).caption == "resets in 4d 20h · as of 3m ago")
    }

    /// Past its reset the window was emptied: the old share is not shown as current.
    @Test func aWindowPastItsResetIsNotKnownYet() {
        let expired = UsageMeters.row(window(80, resetsIn: -600, age: 3_600), id: "w", title: "Claude weekly", extra: true, now: now)
        #expect(expired.value == "—" && expired.fraction == nil && expired.level == .unavailable)
        #expect(expired.caption == "not known yet · reset 10m ago")
        let model = Models.typical()
        model.apply(.agentInventory(AgentFixtures.both))
        model.apply(.agentUsage([AgentUsage(agent: .codex, windows: [window(80, resetsIn: -60)], limitReached: false, observedAt: now)]))
        #expect(model.dashboard.sidebar.last?.value == "—")
        #expect(model.dashboard.sidebar.last?.caption == "not known yet · reset 1m ago")
    }

    @Test func aStaleReadingSaysHowOldItIs() {
        let stale = UsageMeters.row(window(50, age: 20 * 60), id: "w", title: "W", extra: false, now: now)
        #expect(stale.isStale)
        #expect(stale.caption == "resets in 4d 20h · as of 20m ago")
        #expect(!UsageMeters.row(window(50), id: "w", title: "W", extra: false, now: now).isStale)
    }

    @Test func windowsAreNamedByLengthAndModel() {
        #expect(UsageMeters.lengthName(10_080) == "weekly")
        #expect(UsageMeters.lengthName(300) == "5-hour")
        #expect(UsageMeters.lengthName(120) == "2-hour")
        #expect(UsageMeters.lengthName(45) == "45-minute")
        #expect(UsageMeters.lengthName(nil) == "limit")
        #expect(UsageMeters.rowId(.codex, window(1, minutes: 45)) == "codex-45m")
        // Two windows that would share an id keep apart.
        let rows = UsageMeters.rows(.codex, .init(windows: [window(1, minutes: nil), window(2, minutes: nil)], usingExtraUsage: false), now: now)
        #expect(rows.map(\.id) == ["codex-limit", "codex-limit-1"])
    }

    @Test func theHeadlineRowIsTheWeeklyEveryModelWindow() {
        #expect(UsageMeters.primaryIndex([window(1, minutes: 300), window(2)]) == 1)
        #expect(UsageMeters.primaryIndex([window(1, model: "Fable"), window(2, minutes: 300)]) == 1)
        #expect(UsageMeters.primaryIndex([window(1, model: "Fable"), window(2, minutes: 300, model: "Opus")]) == 0)
    }

    @Test func reportsAreBoundedAndUnknownAgentsDropped() {
        let model = Models.typical()
        let unknown = AgentUsage(agent: .unknown, windows: [window(1)], limitReached: false, observedAt: now)
        model.apply(.agentUsage([unknown] + reports + reports))
        #expect(Set(model.dashboardData.agentUsage.keys) == [.claude, .codex])
        #expect(model.dashboardData.agentUsage[.codex] == reports[1])
    }

    // MARK: Refresh on click

    @Test func refreshAsksForEachShownAgentOnlyFromAHostThatServesItOnceAMinute() {
        let sent = SentMessages()
        let model = Models.typical()
        model.onSend = { sent.record($0) }
        model.apply(.agentInventory(AgentFixtures.both))
        // An older host does not read usage on request: nothing is offered or sent.
        #expect(!model.offersUsageRefresh)
        model.refreshUsage()
        #expect(sent.all.isEmpty)
        model.apply(hostFeatures: [.agentUsage])
        #expect(model.offersUsageRefresh && !model.usageRefreshWaits)
        model.refreshUsage()
        #expect(sent.all == [.refreshUsage(agent: .claude), .refreshUsage(agent: .codex)])
        #expect(model.usageRefreshWaits)
        model.refreshUsage()
        #expect(sent.all.count == 2)
        // Only installed agents are asked about.
        model.apply(.agentInventory([AgentFixtures.claude(), AgentFixtures.codex(installed: false)]))
        model.lastUsageRefresh = model.now.addingTimeInterval(-AppModel.usageRefreshEvery)
        model.refreshUsage()
        #expect(sent.all.suffix(1) == [.refreshUsage(agent: .claude)])
        #expect(AppModel.usageRefreshHelp.contains("SessionStart hooks"))
    }

    @Test func theRefreshControlsDrawAndAct() {
        let sent = SentMessages()
        let model = self.model()
        model.onSend = { sent.record($0) }
        model.apply(hostFeatures: [.agentUsage])
        let size = CGSize(width: 260, height: 40)
        #expect(renderPNG(NSHostingController(rootView: UsageRefreshButton(model: model)), size: size) != nil)
        let menu = SidebarUsageMeter(model: model, isExpanded: true).menu()
        #expect(renderPNG(NSHostingController(rootView: menu), size: size) != nil)
        model.refreshUsage()
        #expect(sent.all.count == 2)
        // Waiting, and from an older host: drawn disabled, or not at all.
        #expect(renderPNG(NSHostingController(rootView: UsageRefreshMenu(model: model)), size: size) != nil)
        model.apply(hostFeatures: [])
        #expect(renderPNG(NSHostingController(rootView: UsageRefreshButton(model: model)), size: size) != nil)
        #expect(renderPNG(NSHostingController(rootView: UsageRefreshMenu(model: model)), size: size) != nil)
    }
}
