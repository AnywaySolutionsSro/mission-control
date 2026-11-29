import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// The subscriptions' windows as the drivers report them, and the sign-in they need.
@Suite(.timeLimit(.minutes(1))) struct UsageEngineTests {
    private func window(_ percent: Double, minutes: Int, resets: Date? = nil, at now: Date) throws -> UsageWindow {
        try #require(UsageWindow(usedPercent: percent, resetsAt: resets, windowMinutes: minutes, observedAt: now))
    }

    @Test func claudeLimitsBecomeSubscriptionUsage() async throws {
        let (h, drivers) = try await composeHarness()
        defer { h.cleanup() }
        _ = try await h.start()
        let events = await h.subscribe()
        let now = h.clock.now
        let reset = now.addingTimeInterval(3_600)
        let limits = AgentLimits(
            windows: [try window(44.04, minutes: 300, resets: reset, at: now), try window(12, minutes: 10_080, at: now)],
            rejected: false, observedAt: now)
        drivers.last?.emit(.limits(limits))
        let expected = SubscriptionUsage(
            fiveHourPercent: 44, fiveHourResetsAt: reset, sevenDayPercent: 12, sevenDayResetsAt: nil, observedAt: now)
        #expect(await events.waitFor { $0.contains(.usage(expected)) })
        // The same limits again, and a report without the windows, say nothing new.
        drivers.last?.emit(.limits(limits))
        drivers.last?.emit(.limits(AgentLimits(windows: [try window(5, minutes: 60, at: now)], rejected: false, observedAt: now)))
        drivers.last?.emit(.limits(AgentLimits(windows: [try window(50, minutes: 300, at: now)], rejected: true, observedAt: now)))
        #expect(await events.waitFor { $0.contains { if case .usage(let usage) = $0 { usage.fiveHourPercent == 50 } else { false } } })
        #expect(events.events.filter { if case .usage = $0 { true } else { false } }.count == 2)
        // A new client hears them at once.
        let late = await h.subscribe()
        #expect(await late.waitFor { $0.contains { if case .usage(let usage) = $0 { usage.fiveHourPercent == 50 } else { false } } })
        events.cancel()
        late.cancel()
    }

    @Test func usageThatCannotBeAnnouncedIsKept() async throws {
        let lines = DriveLog()
        let drivers = ComposeDrivers()
        let h = try await EngineHarness(scripts: [:], drivers: drivers.drivers, log: lines.sink)
        defer { h.cleanup() }
        _ = try await h.start()
        try h.breakTable("events")
        let now = h.clock.now
        drivers.last?.emit(.limits(AgentLimits(windows: [try window(10, minutes: 300, at: now)], rejected: false, observedAt: now)))
        #expect(await eventually { lines.contains("announcing subscription usage failed") })
    }

    @Test func aWindowOverItsLimitReadsAHundred() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let over = try #require(UsageWindow(usedPercent: 250, resetsAt: nil, windowMinutes: 300, observedAt: now))
        #expect(HostEngine.subscriptionUsage(AgentLimits(windows: [over], rejected: true, observedAt: now)).fiveHourPercent == 100)
        #expect(UsageWindow(usedPercent: -1, resetsAt: nil, windowMinutes: 300, observedAt: now) == nil)
    }

    @Test func codexLimitsReachHealth() async throws {
        let (h, drivers) = try await composeHarness()
        defer { h.cleanup() }
        #expect(await h.engine.codexLimits() == nil)
        _ = try await h.start(agent: .codex)
        let now = h.clock.now
        drivers.last?.emit(.limits(AgentLimits(windows: [], rejected: true, observedAt: now)))
        #expect(await eventually { await h.engine.limitsCount == 1 })
        #expect(await h.engine.codexLimits() == nil)
        drivers.last?.emit(.limits(AgentLimits(
            windows: [try window(12, minutes: 300, at: now), try window(30, minutes: 10_080, at: now)], rejected: false, observedAt: now)))
        #expect(await eventually { await h.engine.codexLimits()?.primary?.usedPercent == 12 })
        #expect(await h.engine.codexLimits()?.secondary?.usedPercent == 30)
        // Codex's windows are not Claude's subscription.
        #expect(await h.engine.subscriptionUsage == nil)
    }

    @Test func theHealthSampleReadsTheEnginesCodexLimits() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let limits = CodexLimits(primary: UsageWindow(usedPercent: 7, resetsAt: nil, windowMinutes: 300, observedAt: now), secondary: nil, planType: nil)
        let sampler = HealthSampler(
            runner: NoProcessRunner(), tools: HealthSampler.Tools(),
            home: "/nowhere", sessions: { [] }, diskSpace: { nil }, codexLimits: { limits })
        #expect(await sampler.sample().codex == limits)
        let none = HealthSampler(
            runner: NoProcessRunner(), tools: HealthSampler.Tools(),
            home: "/nowhere", sessions: { [] }, diskSpace: { nil })
        #expect(await none.sample().codex == nil)
    }

    @Test func authRequiredFlagsEverySessionOfThatAgent() async throws {
        let (h, drivers) = try await composeHarness()
        defer { h.cleanup() }
        let first = try await h.start()
        let second = try await h.start()
        let codex = try await h.start(agent: .codex)
        drivers.launched[0].emit(.notice(.authRequired))
        #expect(await eventually { await h.engine.needsLogin == [first, second] })
        #expect(await !h.engine.needsLogin.contains(codex))
    }
}

extension HostEngine {
    var limitsCount: Int { limits.count }
    var subscriptionUsage: SubscriptionUsage? { usage }
    var needsLogin: Set<String> { lifecycleRuntime.needsLogin }
}
