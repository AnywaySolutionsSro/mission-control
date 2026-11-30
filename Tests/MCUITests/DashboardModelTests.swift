import AppKit
import Foundation
import SwiftUI
import MCProtocol
import Testing
@testable import MCUI

@MainActor
struct DashboardWatchTests {
    @Test func healthIsWatchedOnlyWhileTheDashboardShows() {
        let sent = SentMessages()
        let model = Models.typical()
        model.onSend = { sent.record($0) }
        model.show(.dashboard)
        model.show(.dashboard)
        model.selection.decisionId = UUID()
        model.show(.inbox)
        model.show(.sessions)
        #expect(sent.all == [.watchHealth, .unwatchHealth])
    }

    @Test func aNewConnectionWatchesAgainOnlyOnTheDashboard() {
        let sent = SentMessages()
        let model = Models.typical()
        model.onSend = { sent.record($0) }
        model.apply(.event(seq: 2, .snapshot(sessions: [], pending: [])))
        #expect(sent.all.isEmpty)
        model.show(.dashboard)
        model.apply(.event(seq: 3, .snapshot(sessions: [], pending: [])))
        #expect(sent.all == [.watchHealth, .watchHealth])
    }

    @Test func healthAndBudgetAreKept() {
        let model = DashboardFixtures.model(.normal)
        #expect(model.dashboardData.health == DashboardFixtures.health(.normal))
        #expect(model.dashboardData.budget == DashboardFixtures.budget(.normal))
        #expect(model.dashboardData.claude == DashboardFixtures.claude(.normal))
        #expect(model.dashboardData.sessionUsage["s-9b10"]?.costUSD == 4.2)
    }

    /// The host's own messages feed the dashboard: the subscription limits and each
    /// session's context and cost.
    @Test func theHostsUsageReachesTheDashboard() {
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        func session(_ id: String, context: Double?, cost: Double?) -> SessionInfo {
            SessionInfo(
                id: id, name: "demo-" + id, projectPath: "/Users/me/code/demo", status: .working,
                lastActivity: Fixtures.now, task: nil, contextUsedPercent: context, costUSD: cost)
        }
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: [session("a", context: 41, cost: 1.5), session("b", context: nil, cost: nil)], pending: [])))
        #expect(model.dashboardData.sessionUsage == ["a": SessionUsage(contextPercent: 41, costUSD: 1.5)])

        model.apply(.event(seq: 2, .sessionUpdated(session("b", context: 12, cost: nil))))
        #expect(model.dashboardData.sessionUsage["b"] == SessionUsage(contextPercent: 12, costUSD: nil))
        // A row without values (an older host, a status line not yet heard) keeps what is known.
        model.apply(.event(seq: 3, .sessionUpdated(session("b", context: nil, cost: nil))))
        #expect(model.dashboardData.sessionUsage["b"]?.contextPercent == 12)
        model.apply(.event(seq: 4, .sessionRemoved(id: "a")))
        #expect(model.dashboardData.sessionUsage["a"] == nil)

        let reset = Fixtures.now.addingTimeInterval(3_600)
        model.apply(.event(seq: 5, .usage(SubscriptionUsage(
            fiveHourPercent: 30, fiveHourResetsAt: reset, sevenDayPercent: 62, sevenDayResetsAt: nil, observedAt: Fixtures.now))))
        #expect(model.dashboardData.claude == ClaudeUsage(
            weekly: UsageWindow(usedPercent: 62, resetsAt: nil, windowMinutes: 10_080, observedAt: Fixtures.now),
            fiveHour: UsageWindow(usedPercent: 30, resetsAt: reset, windowMinutes: 300, observedAt: Fixtures.now)))
        // A window the host has not heard stays empty.
        model.apply(.event(seq: 6, .usage(SubscriptionUsage(
            fiveHourPercent: nil, fiveHourResetsAt: nil, sevenDayPercent: 70, sevenDayResetsAt: nil, observedAt: Fixtures.now))))
        #expect(model.dashboardData.claude.fiveHour == nil)
        #expect(model.dashboardData.claude.weekly?.usedPercent == 70)
    }

    @Test func aStaleSidebarMeterStillDraws() {
        let model = Models.typical()
        model.applyClaudeUsage(ClaudeUsage(weekly: DashboardFixtures.window(50, age: 3_600)))
        #expect(model.dashboard.sidebar.first?.isStale == true)
        #expect(model.dashboard.sidebar.first?.caption == "resets in 3d 4h · as of 1h 0m ago")
        let controller = NSHostingController(rootView: SidebarUsageMeter(model: model, isExpanded: true))
        #expect(renderPNG(controller, size: CGSize(width: Metrics.sidebarWidth, height: 60)) != nil)
    }

    @Test func theSidebarMeterOpensTheDashboard() {
        let model = DashboardFixtures.model(.normal)
        model.show(.inbox)
        SidebarUsageMeter(model: model, isExpanded: true).open()
        #expect(model.selection.area == .dashboard)
        SidebarItem(model: model, area: .dashboard, count: 0, isSelected: true, isExpanded: true).select()
        #expect(model.decidableCard == nil)
        model.moveSelection(by: 1)
        #expect(model.selection.area == .dashboard)
    }
}

@MainActor
struct DashboardModelTests {
    let now = DashboardFixtures.now

    func meter(_ dashboard: DashboardModel, _ id: String) -> MeterModel? {
        (dashboard.usage + dashboard.health).first { $0.id == id }
    }

    @Test func levelsFollowTheThresholds() {
        #expect(UsageLevel.of(nil, warning: 70, critical: 90) == .unavailable)
        #expect(UsageLevel.of(69.9, warning: 70, critical: 90) == .normal)
        #expect(UsageLevel.of(70, warning: 70, critical: 90) == .warning)
        #expect(UsageLevel.of(90, warning: 70, critical: 90) == .critical)
        #expect(MemoryPressure.allCases.map(Thresholds.memory) == [.normal, .warning, .critical, .unavailable])
        #expect(ThermalLevel.allCases.map(Thresholds.thermal) == [.normal, .normal, .warning, .critical, .unavailable])
        #expect(UsageLevel.allCases.sorted() == [.unavailable, .normal, .warning, .critical])
    }

    @Test func normalReadsCalm() throws {
        let dashboard = DashboardFixtures.model(.normal).dashboard
        #expect(dashboard.usage.map(\.id) == ["claude-weekly", "claude-weekly-fable", "codex-weekly", "supervisor"])
        let weekly = try #require(meter(dashboard, "claude-weekly"))
        #expect(weekly.value == "36 %")
        #expect(weekly.fraction == 0.36)
        #expect(weekly.caption == "resets in 3d 4h · as of 1m ago")
        #expect(weekly.level == .normal)
        #expect(meter(dashboard, "claude-weekly-fable")?.title == "Fable weekly")
        #expect(meter(dashboard, "codex-weekly")?.title == "Codex weekly")
        #expect(meter(dashboard, "supervisor")?.title == "Supervisor API budget")
        #expect(meter(dashboard, "supervisor")?.value == "$41.20 / $200.00")
        #expect(meter(dashboard, "supervisor")?.caption == "resets in 12d 0h")
        #expect(dashboard.health.allSatisfy { $0.level == .normal })
        #expect(meter(dashboard, "memory")?.value == "82.0 GB / 128.0 GB")
        #expect(meter(dashboard, "disk")?.caption == "40 % of 1000.0 GB used")
        #expect(meter(dashboard, "thermal")?.value == "nominal")
        #expect(dashboard.healthFacts == "Up 13d 21h · 5 agent processes · sampled <1m ago")
        #expect(!dashboard.healthIsStale)
        // The sidebar shows the same rows the card heads each agent with.
        #expect(dashboard.sidebar == [weekly, meter(dashboard, "codex-weekly")])
        #expect(dashboard.sessions.first?.id == "s-9b10")
        #expect(dashboard.sessions.first?.cost == "≈ $4.20")
        #expect(dashboard.sessions.count == Fixtures.sessions.count)
    }

    @Test func warningAndCriticalTurnAmberAndRed() throws {
        let warning = DashboardFixtures.model(.warning).dashboard
        #expect(warning.usage.map(\.id) == ["claude-5h", "claude-weekly", "claude-weekly-fable", "codex-weekly", "supervisor"])
        #expect(warning.usage.filter { $0.id != "claude-5h" }.allSatisfy { $0.level == .warning })
        #expect(warning.health.map(\.level) == [.warning, .warning, .warning, .warning])
        let busy = try #require(warning.sessions.first)
        #expect(busy.cpuLevel == .warning)
        #expect(busy.isLongRunning)
        #expect(busy.contextLevel == .warning)
        #expect(warning.sessions[1].memoryLevel == .warning)

        let critical = DashboardFixtures.model(.critical).dashboard
        #expect(critical.usage.map(\.id) == ["claude-weekly", "claude-weekly-fable", "codex-weekly", "codex-5h", "supervisor"])
        #expect(critical.usage.allSatisfy { $0.level == .critical })
        #expect(critical.health.map(\.level) == [.critical, .critical, .critical, .critical])
        #expect(meter(critical, "codex-5h")?.title == "Codex 5-hour")
        let fable = try #require(meter(critical, "claude-weekly-fable"))
        #expect(fable.isStale)
        #expect(fable.caption == "resets in 3d 4h · as of 20m ago")
        #expect(critical.sessions.first?.level == .critical)
        #expect(critical.sessions.first?.memoryLevel == .critical)
    }

    @Test func nothingReportedReadsAsNotKnownYet() {
        let dashboard = DashboardFixtures.empty().dashboard
        #expect(dashboard.usage.allSatisfy { $0.level == .unavailable && $0.fraction == nil })
        // Before the inventory is known: Claude, not known yet; Codex only once it reports.
        #expect(dashboard.usage.map(\.id) == ["claude-weekly", "supervisor"])
        #expect(dashboard.usage.first?.caption == "not known yet")
        #expect(dashboard.usage.first?.value == "—")
        #expect(dashboard.health.map(\.caption) == ["no sample", "no sample", "no sample", "no sample"])
        #expect(dashboard.healthFacts == "Waiting for the first sample from the Studio")
        #expect(dashboard.sidebar.isEmpty)
        #expect(dashboard.sessions.isEmpty)
    }

    @Test func partialHealthLeavesEachMissingPartOut() {
        var data = DashboardData()
        data.health = StudioHealth(sampledAt: now.addingTimeInterval(-120), memoryUsedBytes: 1, diskFreeBytes: 1, agentProcessCount: 1)
        let dashboard = DashboardModel.make(data, sessions: [], now: now)
        #expect(dashboard.health.allSatisfy { $0.level == .unavailable })
        #expect(dashboard.healthIsStale)
        #expect(dashboard.healthFacts == "1 agent process · sampled 2m ago")
        // A host from before structured sessions counted tmux sessions, and says so.
        let legacy = StudioHealth(sampledAt: now.addingTimeInterval(-120), agentProcessCount: 3, countsTmuxSessions: true)
        data.health = legacy
        #expect(DashboardModel.make(data, sessions: [], now: now).healthFacts == "3 tmux sessions · sampled 2m ago")
        data.health = StudioHealth(sampledAt: now.addingTimeInterval(-120), agentProcessCount: 1, countsTmuxSessions: true)
        #expect(DashboardModel.make(data, sessions: [], now: now).healthFacts == "1 tmux session · sampled 2m ago")
        data.health = StudioHealth(sampledAt: now, memoryUsedBytes: 1, memoryTotalBytes: 2)
        #expect(DashboardModel.make(data, sessions: [], now: now).health[1].caption == "pressure unknown")
    }

    @Test func codexFromAnOlderHostsHealthIsNamedByItsWindows() {
        var data = DashboardData()
        data.health = StudioHealth(
            sampledAt: now,
            codex: CodexLimits(primary: DashboardFixtures.window(10, minutes: 60), secondary: DashboardFixtures.window(5, minutes: nil), planType: nil))
        let dashboard = DashboardModel.make(data, sessions: [], now: now)
        #expect(dashboard.sidebar.map(\.id) == ["codex-60m"])
        #expect(dashboard.usage.filter { $0.id.hasPrefix("codex") }.map(\.title) == ["Codex 1-hour", "Codex limit"])
        data.health = StudioHealth(sampledAt: now, codex: CodexLimits(primary: nil, secondary: nil, planType: nil))
        #expect(!DashboardModel.make(data, sessions: [], now: now).usage.contains { $0.id.hasPrefix("codex") })
    }

    @Test func usageWindowsWithoutAResetShowWhenTheyWereSeen() throws {
        let window = try #require(UsageWindow(usedPercent: 5, resetsAt: nil, windowMinutes: nil, observedAt: now.addingTimeInterval(-300)))
        #expect(UsageMeters.row(window, id: "w", title: "W", extra: false, now: now).caption == "as of 5m ago")
        let past = try #require(UsageWindow(usedPercent: 5, resetsAt: now.addingTimeInterval(-1), windowMinutes: nil, observedAt: now))
        #expect(UsageMeters.row(past, id: "w", title: "W", extra: false, now: now).caption == "not known yet · reset <1m ago")
    }

    @Test(arguments: [
        (SupervisorBudget.State.notConfigured, 200.0, 0.0),
        (.active, 0, 0),
        (.active, .nan, 0),
        (.active, 200, -1),
        (.active, 200, .infinity),
    ])
    func unusableBudgetsAreNotConfigured(_ state: SupervisorBudget.State, _ cap: Double, _ spent: Double) {
        let budget = SupervisorBudget(state: state, monthlyCapUSD: cap, spentUSD: spent, periodStart: now, periodEnd: now, reason: nil)
        let meter = DashboardModel.budget(budget, now: now)
        #expect(meter.level == .unavailable)
        #expect(meter.caption == "not configured")
    }

    @Test func budgetReasonIsSanitizedAndBlankOnesDropped() {
        let hostile = SupervisorBudget(
            state: .active, monthlyCapUSD: 200, spentUSD: 10, periodStart: now, periodEnd: now.addingTimeInterval(-5),
            reason: "\u{1B}[2J")
        #expect(DashboardModel.budget(hostile, now: now).caption == "reset due")
        #expect(DashboardModel.budget(nil, now: now).caption == "not reported")
    }

    @Test func sessionRowsPutTroubleFirstAndAreBounded() {
        let sessions = (0..<12).map { n in
            SessionInfo(id: "s-\(n)", name: "mc-\(n)", projectPath: "/p", status: .working, lastActivity: now, task: nil)
        }
        var data = DashboardData()
        data.health = StudioHealth(sampledAt: now, sessions: [
            DashboardFixtures.load("s-3", cpu: 20, rssGiB: 1, hours: 1),
            DashboardFixtures.load("s-5", cpu: 50, rssGiB: 1, hours: 1),
        ])
        data.sessionUsage["s-9"] = SessionUsage(contextPercent: 99, costUSD: .nan)
        let rows = DashboardModel.make(data, sessions: sessions, now: now).sessions
        #expect(rows.count == DashboardModel.maxSessionRows)
        #expect(rows.prefix(3).map(\.id) == ["s-9", "s-5", "s-3"])
        #expect(rows[0].cost == nil)
        #expect(rows[0].cpu == "—")
        #expect(rows[0].uptime == nil)
        #expect(rows[3].id == "s-0")
        #expect(SessionUsage(contextPercent: -1, costUSD: 5e9).contextPercent == nil)
        #expect(SessionUsage(contextPercent: nil, costUSD: 5e9).costUSD == 1_000_000)
    }

    @Test func duplicateLoadsKeepTheBusiest() {
        var data = DashboardData()
        data.health = StudioHealth(sampledAt: now, sessions: [
            DashboardFixtures.load("s-1", cpu: 10, rssGiB: 1, hours: 1),
            DashboardFixtures.load("s-1", cpu: 50, rssGiB: 1, hours: 1),
        ])
        let session = SessionInfo(id: "s-1", name: "mc-1", projectPath: "/p", status: .working, lastActivity: now, task: nil)
        #expect(DashboardModel.make(data, sessions: [session], now: now).sessions.first?.cpu == "50 %")
    }

    @Test func formatting() {
        #expect(DashboardFormat.bytes(512) == "0.5 KB")
        #expect(DashboardFormat.bytes(UInt64(3) << 40) == "3.0 TB")
        #expect(DashboardFormat.bytes(UInt64(1) << 62) == "4096.0 PB")
        #expect(DashboardFormat.duration(-5) == "<1m")
        #expect(DashboardFormat.duration(59) == "<1m")
        #expect(DashboardFormat.duration(61) == "1m")
        #expect(DashboardFormat.duration(3_660) == "1h 1m")
        #expect(DashboardFormat.duration(90_000) == "1d 1h")
        #expect(DashboardFormat.resets(at: nil, now: now) == nil)
        #expect(MeterModel(id: "m", title: "M", value: "v", fraction: 3, level: .normal, caption: "").fraction == 1)
        #expect(MeterModel(id: "m", title: "M", value: "v", fraction: -3, level: .normal, caption: "").fraction == 0)
    }
}
