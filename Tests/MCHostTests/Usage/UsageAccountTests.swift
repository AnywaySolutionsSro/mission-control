import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// USG1 fix round 1: what is held of an agent's windows never outlives its sign-in, and
/// Claude's two sources are not compared for an early reset.
@Suite(.timeLimit(.minutes(1))) struct UsageAccountTests {
    static func limits(_ percent: Double, resets: Date, at now: Date) throws -> AgentLimits {
        let window = try #require(UsageWindow(usedPercent: percent, resetsAt: resets, windowMinutes: 10_080, observedAt: now))
        return AgentLimits(windows: [window], rejected: false, observedAt: now)
    }

    /// Signed out and in again (maybe as someone else): the old numbers go, and the next
    /// account's lower figure is not taken for an early reset.
    @Test func aSignInChangeForgetsTheAgentsWindows() async throws {
        let h = try LifecycleHarness()
        defer { h.cleanup() }
        _ = await h.engine.handle(.listAgents)
        let reader = StreamRecorder(await h.engine.subscribe(from: nil, features: [.agentUsage]))
        let t0 = h.clock.now
        let reset = t0.addingTimeInterval(4 * 86_400)
        await h.engine.limitsProbed(try Self.limits(66, resets: reset, at: t0), agent: .codex)
        // A real early reset is marked first; the sign-out must take the mark with it.
        await h.engine.limitsProbed(try Self.limits(30, resets: reset, at: t0.addingTimeInterval(1)), agent: .codex)
        #expect(await h.engine.agentUsageReport().first?.windows.first?.resetEarlyAt != nil)
        await h.engine.limitsProbed(try Self.limits(50, resets: reset, at: t0), agent: .claude)
        #expect(await eventually { AgentUsageEngineTests.reports(reader).last?.count == 2 })
        // Codex is signed out: its windows go; Claude's stay.
        h.cli.answer([h.codex, "login", "status"], .ok(status: 1))
        _ = await h.engine.handle(.listAgents)
        #expect(await h.engine.codexLimits() == nil)
        #expect(await eventually { AgentUsageEngineTests.reports(reader).last?.map(\.agent) == [.claude] })
        // Signed in again, another account reports less: no early reset.
        LifecycleHarness.answerHealthy(h.cli, codex: h.codex)
        _ = await h.engine.handle(.listAgents)
        let later = t0.addingTimeInterval(60)
        await h.engine.limitsProbed(try Self.limits(3, resets: reset, at: later), agent: .codex)
        let codex = await h.engine.agentUsageReport().first { $0.agent == .codex }
        #expect(codex?.windows.first?.usedPercent == 3)
        #expect(codex?.windows.first?.resetEarlyAt == nil)
        #expect(await h.engine.agentUsageReport().first { $0.agent == .codex }?.windows.first?.resetEarlyAt == nil)
        // Claude signed out: its windows and its subscription usage go too.
        #expect(await h.engine.subscriptionUsage != nil)
        h.cli.answer([Fake.claude, "auth", "status", "--json"], .ok(#"{"loggedIn":false}"#, status: 1))
        _ = await h.engine.handle(.listAgents)
        #expect(await h.engine.subscriptionUsage == nil)
        #expect(await h.engine.agentUsageReport().map(\.agent) == [.codex])
        // Nothing held: nothing to forget, nothing said.
        let count = AgentUsageEngineTests.reports(reader).count
        await h.engine.forgetUsage(of: .unknown)
        #expect(AgentUsageEngineTests.reports(reader).count == count)
        reader.cancel()
    }

    /// A completed sign-in may be another account: the agent's windows are dropped.
    @Test func aCompletedSignInForgetsTheAgentsWindows() async throws {
        let (h, _) = try LoginDriveTests.harness()
        defer { h.cleanup() }
        let client = await h.subscribe()
        let now = h.clock.now
        await h.engine.limitsProbed(try Self.limits(40, resets: now.addingTimeInterval(86_400), at: now), agent: .codex)
        #expect(await h.engine.codexLimits() != nil)
        #expect(await h.engine.handle(.beginLogin(agent: .codex)).isEmpty)
        #expect(await client.waitForMessage { $0 == .loginCompleted(agent: .codex) })
        #expect(await h.engine.codexLimits() == nil)
        client.cancel()
    }

    /// Claude's live figure and `get_usage`'s need not agree: a gap between them is no reset.
    /// The same source dropping that far still is.
    @Test func claudesTwoSourcesAreNotComparedForAnEarlyReset() async throws {
        let (h, drivers) = try await composeHarness()
        defer { h.cleanup() }
        _ = try await h.start()
        let t0 = h.clock.now
        let reset = t0.addingTimeInterval(4 * 86_400)
        drivers.last?.emit(.limits(try Self.limits(66, resets: reset, at: t0)))
        #expect(await eventually { await h.engine.subscriptionUsage?.sevenDayPercent == 66 })
        await h.engine.limitsProbed(try Self.limits(3, resets: reset, at: t0.addingTimeInterval(60)), agent: .claude)
        #expect(await h.engine.agentUsageReport().first?.windows.first?.usedPercent == 3)
        #expect(await h.engine.agentUsageReport().first?.windows.first?.resetEarlyAt == nil)
        await h.engine.limitsProbed(try Self.limits(40, resets: reset, at: t0.addingTimeInterval(120)), agent: .claude)
        await h.engine.limitsProbed(try Self.limits(5, resets: reset, at: t0.addingTimeInterval(180)), agent: .claude)
        #expect(await h.engine.agentUsageReport().first?.windows.first?.resetEarlyAt == t0.addingTimeInterval(180))
    }

    /// Each window is compared only with its own last reading from the same source: a
    /// Refresh reads every window from `get_usage`; live events then name one window each.
    @Test func eachWindowIsComparedOnlyWithItsOwnSource() async throws {
        let (h, drivers) = try await composeHarness()
        defer { h.cleanup() }
        _ = try await h.start()
        let t0 = h.clock.now
        let reset = t0.addingTimeInterval(4 * 86_400)
        func window(_ percent: Double, _ minutes: Int, at seconds: TimeInterval) throws -> UsageWindow {
            try #require(UsageWindow(
                usedPercent: percent, resetsAt: reset, windowMinutes: minutes, observedAt: t0.addingTimeInterval(seconds)))
        }
        // Refresh: both windows from `get_usage`, which reads them higher than the stream does.
        await h.engine.limitsProbed(
            AgentLimits(windows: [try window(60, 300, at: 0), try window(70, 10_080, at: 0)], rejected: false, observedAt: t0),
            agent: .claude)
        // Live event A names the weekly window, event B the five-hour one.
        let a = t0.addingTimeInterval(60)
        drivers.last?.emit(.limits(AgentLimits(windows: [try window(30, 10_080, at: 60)], rejected: false, observedAt: a)))
        let b = t0.addingTimeInterval(120)
        drivers.last?.emit(.limits(AgentLimits(windows: [try window(10, 300, at: 120)], rejected: false, observedAt: b)))
        #expect(await eventually { await h.engine.agentUsageReport().first?.windows.first?.usedPercent == 10 })
        #expect(await h.engine.agentUsageReport().first?.windows.allSatisfy { $0.resetEarlyAt == nil } == true)
        // The stream itself dropping that far is an early reset.
        let c = t0.addingTimeInterval(180)
        drivers.last?.emit(.limits(AgentLimits(windows: [try window(2, 10_080, at: 180)], rejected: false, observedAt: c)))
        #expect(await eventually { await h.engine.agentUsageReport().first?.windows.last?.resetEarlyAt == c })
        #expect(await h.engine.agentUsageReport().first?.windows.first?.resetEarlyAt == nil)
    }

    /// A probe that started before a sign-in change may have read the old account: its result
    /// is dropped, and the next probe's is kept.
    @Test func aProbeFromBeforeASignInChangeIsDropped() async throws {
        let (h, _) = try await composeHarness()
        defer { h.cleanup() }
        let now = h.clock.now
        let started = await h.engine.usageGeneration(.codex)
        await h.engine.forgetUsage(of: .codex)
        await h.engine.limitsProbed(try Self.limits(40, resets: now.addingTimeInterval(86_400), at: now), agent: .codex, generation: started)
        #expect(await h.engine.codexLimits() == nil)
        let current = await h.engine.usageGeneration(.codex)
        #expect(current == started + 1)
        await h.engine.limitsProbed(try Self.limits(40, resets: now.addingTimeInterval(86_400), at: now), agent: .codex, generation: current)
        #expect(await h.engine.codexLimits()?.primary?.usedPercent == 40)
    }
}
