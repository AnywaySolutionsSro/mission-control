import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// USG1: every agent's windows reach the clients that read them, early resets are marked,
/// and the usage probes run only when they should.
@Suite(.timeLimit(.minutes(1))) struct AgentUsageEngineTests {
    static func window(
        _ percent: Double, minutes: Int = 10_080, model: String? = nil, resets: Date? = nil, at now: Date
    ) throws -> UsageWindow {
        try #require(UsageWindow(usedPercent: percent, resetsAt: resets, windowMinutes: minutes, observedAt: now, model: model))
    }

    static func reports(_ recorder: StreamRecorder) -> [[AgentUsage]] {
        recorder.messages.compactMap { if case .agentUsage(let list) = $0 { list } else { nil } }
    }

    @Test func onlyAClientThatReadsThemHearsEveryAgentsWindows() async throws {
        let (h, drivers) = try await composeHarness()
        defer { h.cleanup() }
        let reader = StreamRecorder(await h.engine.subscribe(from: nil, features: [.agentUsage]))
        let older = await h.subscribe()
        #expect(await eventually { Self.reports(reader) == [[]] })
        _ = try await h.start()
        _ = try await h.start(agent: .codex)
        let now = h.clock.now
        let claude = AgentLimits(
            windows: [try Self.window(66.04, at: now), try Self.window(31, model: "Fable", at: now)], rejected: false,
            usingOverage: true, observedAt: now)
        drivers.launched[0].emit(.limits(claude))
        drivers.launched[1].emit(.limits(AgentLimits(windows: [try Self.window(40, at: now)], rejected: false, observedAt: now)))
        #expect(await eventually { Self.reports(reader).last?.count == 2 })
        let last = try #require(Self.reports(reader).last)
        #expect(last.map(\.agent) == [.claude, .codex])
        #expect(last[0].windows.map(\.usedPercent) == [66, 31])
        #expect(last[0].windows.map(\.model) == [nil, "Fable"])
        #expect(last[0].usingExtraUsage && !last[1].usingExtraUsage)
        // The older client hears Claude's every-model windows only, and nothing new.
        #expect(await older.waitFor { $0.contains { if case .usage(let usage) = $0 { usage.sevenDayPercent == 66 } else { false } } })
        #expect(!older.messages.contains { if case .agentUsage = $0 { true } else { false } })
        // A late reader hears them at once.
        let late = StreamRecorder(await h.engine.subscribe(from: nil, features: [.agentUsage]))
        #expect(await eventually { Self.reports(late).first?.count == 2 })
        // A reader that is gone is forgotten.
        reader.cancel()
        #expect(await eventually { await h.engine.usageReaders.count == 1 })
        older.cancel()
        late.cancel()
    }

    @Test func theSameReadingIsSentAgainOnlyOnceItIsAMinuteNewer() async throws {
        let (h, drivers) = try await composeHarness()
        defer { h.cleanup() }
        let reader = StreamRecorder(await h.engine.subscribe(from: nil, features: [.agentUsage]))
        _ = try await h.start(agent: .codex)
        let t0 = h.clock.now
        func emit(_ seconds: TimeInterval) throws {
            let at = t0.addingTimeInterval(seconds)
            drivers.last?.emit(.limits(AgentLimits(windows: [try Self.window(40, at: at)], rejected: false, observedAt: at)))
        }
        try emit(0)
        #expect(await eventually { Self.reports(reader).count == 2 })
        try emit(30)
        try emit(61)
        #expect(await eventually { Self.reports(reader).count == 3 })
        #expect(Self.reports(reader).last?.first?.windows.first?.observedAt == t0.addingTimeInterval(61))
        reader.cancel()
    }

    @Test func aSharpDropBeforeTheResetIsAnEarlyReset() async throws {
        let lines = DriveLog()
        let drivers = ComposeDrivers()
        let h = try await EngineHarness(scripts: [:], drivers: drivers.drivers, log: lines.sink)
        defer { h.cleanup() }
        let reader = StreamRecorder(await h.engine.subscribe(from: nil, features: [.agentUsage]))
        _ = try await h.start()
        let t0 = h.clock.now
        let reset = t0.addingTimeInterval(4 * 86_400)
        func emit(_ percent: Double, after seconds: TimeInterval, resets: Date? = reset) throws {
            let at = t0.addingTimeInterval(seconds)
            drivers.last?.emit(.limits(AgentLimits(
                windows: [try Self.window(percent, resets: resets, at: at)], rejected: false, observedAt: at)))
        }
        try emit(66, after: 0)
        // Down 16 points: not far enough.
        try emit(50, after: 120)
        #expect(await eventually { Self.reports(reader).last?.first?.windows.first?.usedPercent == 50 })
        #expect(Self.reports(reader).last?.first?.windows.first?.resetEarlyAt == nil)
        try emit(3, after: 240)
        #expect(await eventually { Self.reports(reader).last?.first?.windows.first?.resetEarlyAt == t0.addingTimeInterval(240) })
        #expect(lines.contains("claude's 10080-minute window reset early: 50% → 3%"))
        // It is shown for a while, then no more.
        h.clock.advance(by: UsageWindow.earlyResetShownFor + 241)
        try emit(4, after: UsageWindow.earlyResetShownFor + 300)
        #expect(await eventually { Self.reports(reader).last?.first?.windows.first?.usedPercent == 4 })
        #expect(Self.reports(reader).last?.first?.windows.first?.resetEarlyAt == nil)
        reader.cancel()
    }

    @Test func aDropAtTheScheduledResetIsNotEarly() async throws {
        let (h, drivers) = try await composeHarness()
        defer { h.cleanup() }
        _ = try await h.start(agent: .codex)
        let t0 = h.clock.now
        let reset = t0.addingTimeInterval(120)
        drivers.last?.emit(.limits(AgentLimits(windows: [try Self.window(90, resets: reset, at: t0)], rejected: false, observedAt: t0)))
        let after = reset.addingTimeInterval(-30)
        drivers.last?.emit(.limits(AgentLimits(windows: [try Self.window(1, at: after)], rejected: false, observedAt: after)))
        #expect(await eventually { await h.engine.codexLimits()?.primary?.usedPercent == 1 })
        #expect(await h.engine.agentUsageReport().first?.windows.first?.resetEarlyAt == nil)
        // Nor is a window without a known reset.
        let later = after.addingTimeInterval(60)
        drivers.last?.emit(.limits(AgentLimits(windows: [try Self.window(0, at: later)], rejected: false, observedAt: later)))
        #expect(await eventually { await h.engine.codexLimits()?.primary?.usedPercent == 0 })
        #expect(await h.engine.agentUsageReport().first?.windows.first?.resetEarlyAt == nil)
    }

    @Test func anOlderProbeReadingDoesNotReplaceANewerOne() async throws {
        let (h, _) = try await composeHarness()
        defer { h.cleanup() }
        let now = h.clock.now
        let newer = AgentLimits(windows: [try Self.window(40, at: now)], rejected: false, observedAt: now)
        await h.engine.limitsProbed(newer, agent: .codex)
        let older = now.addingTimeInterval(-60)
        await h.engine.limitsProbed(AgentLimits(windows: [try Self.window(10, at: older)], rejected: false, observedAt: older), agent: .codex)
        #expect(await h.engine.codexLimits()?.primary?.usedPercent == 40)
        #expect(await h.engine.agentUsageReport().map(\.agent) == [.codex])
        // A report of nothing at all is not sent.
        await h.engine.limitsProbed(AgentLimits(windows: [], rejected: false, observedAt: now.addingTimeInterval(1)), agent: .claude)
        #expect(await h.engine.agentUsageReport().map(\.agent) == [.codex])
        #expect(HostEngine.windowLabel(try Self.window(1, model: "Fable", at: now)) == "10080-minute Fable")
        let unknown = try #require(UsageWindow(usedPercent: 1, resetsAt: nil, windowMinutes: nil, observedAt: now))
        #expect(HostEngine.windowLabel(unknown) == "unknown")
    }

    @Test func worthAnnouncingSeesEveryChange() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let base = AgentUsage(agent: .codex, windows: [try Self.window(10, at: now)], limitReached: false, observedAt: now)
        func with(_ window: UsageWindow, reached: Bool = false, extra: Bool = false, agent: AgentKind = .codex) -> [AgentUsage] {
            [AgentUsage(agent: agent, windows: [window], limitReached: reached, usingExtraUsage: extra, observedAt: now)]
        }
        let same = try Self.window(10, at: now)
        #expect(!HostEngine.worthAnnouncing([base], over: [base]))
        #expect(HostEngine.worthAnnouncing([], over: [base]))
        #expect(HostEngine.worthAnnouncing(with(same, agent: .claude), over: [base]))
        #expect(HostEngine.worthAnnouncing(with(same, reached: true), over: [base]))
        #expect(HostEngine.worthAnnouncing(with(same, extra: true), over: [base]))
        #expect(HostEngine.worthAnnouncing([AgentUsage(agent: .codex, windows: [], limitReached: false, observedAt: now)], over: [base]))
        for changed in [
            try Self.window(11, at: now), try Self.window(10, resets: now.addingTimeInterval(60), at: now),
            try Self.window(10, minutes: 300, at: now), try Self.window(10, model: "Opus", at: now),
            try #require(UsageWindow(usedPercent: 10, resetsAt: nil, windowMinutes: 10_080, observedAt: now, resetEarlyAt: now)),
            try Self.window(10, at: now.addingTimeInterval(HostEngine.usageReannounceAfter)),
        ] {
            #expect(HostEngine.worthAnnouncing(with(changed), over: [base]))
        }
    }
}

extension HostEngine {
    var usageReaders: Set<UUID> { usageState.readers }
}
