import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// Spec §7a row 8: the subscription's limit is hit. The turn fails with the reset time,
/// nothing retries by itself, and the next message works.
@Suite(.timeLimit(.minutes(1))) struct RateLimitTests {
    @Test func aRateLimitFailsTheTurnWithItsResetTimeAndRetriesNothing() async throws {
        let stub = StubAgent()
        let h = try await stubHarness([stub])
        defer { h.cleanup() }
        let events = await h.subscribe()
        defer { events.cancel() }
        let id = try await h.start()
        #expect(await h.engine.handle(.sendText(sessionId: id, text: "go")) == [])
        let userLinesBefore = stub.calls.sends.count
        let reset = h.clock.now.addingTimeInterval(3_600)
        stub.emit(.turnStarted(id: "t1"))
        let window = try #require(UsageWindow(usedPercent: 100, resetsAt: reset, windowMinutes: 300, observedAt: h.clock.now))
        stub.emit(.limits(AgentLimits(windows: [window], rejected: true, observedAt: h.clock.now)))
        // The agent's own words for the failure are never shown as the host's.
        stub.emit(.turnEnded(TurnEnd(outcome: .failed(.usageLimit, "\u{1B}[31mlimit\u{202E} reached"), startedByAgent: false)))
        #expect(await eventually { await h.status(id) == .idle })
        let usage = SubscriptionUsage(
            fiveHourPercent: 100, fiveHourResetsAt: reset, sevenDayPercent: nil, sevenDayResetsAt: nil, observedAt: h.clock.now)
        #expect(await events.waitFor { $0.contains(.usage(usage)) })
        #expect(await h.timelineItems(id).map(\.kind) == [.notice(text: HostEngine.failureNotice(.usageLimit))])

        // An hour passes: nothing was sent again by itself.
        h.clock.advance(by: 3_600)
        try await Task.sleep(for: .milliseconds(50))
        #expect(stub.calls.sends.count == userLinesBefore)
        #expect(stub.calls.starts == 1)
        // After the reset the next message goes to the same agent.
        #expect(await h.engine.handle(.sendText(sessionId: id, text: "again")) == [])
        #expect(stub.calls.sends == ["go", "again"])
    }
}
