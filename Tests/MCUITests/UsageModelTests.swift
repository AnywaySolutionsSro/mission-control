import Foundation
import MCProtocol
import Testing
@testable import MCUI

@MainActor
struct UsageModelTests {
    @Test func theLatestLimitsAreKept() {
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        #expect(model.usage == nil)
        let first = SubscriptionUsage(
            fiveHourPercent: 10, fiveHourResetsAt: Fixtures.now, sevenDayPercent: nil, sevenDayResetsAt: nil,
            observedAt: Fixtures.now)
        let second = SubscriptionUsage(
            fiveHourPercent: 20, fiveHourResetsAt: Fixtures.now, sevenDayPercent: 3, sevenDayResetsAt: nil,
            observedAt: Fixtures.now)
        model.apply(.usage(first))
        model.apply(.usage(second))
        #expect(model.usage == second)
        #expect(model.sessions.isEmpty)
    }
}
