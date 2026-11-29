import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// A13: a wake only for a followed, active goal, within the budget, at most once in five
/// minutes per goal and 24 times a day.
@Suite struct WakePolicyTests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)

    static func goal(follows: Bool = true, status: Goal.Status = .active) -> Goal {
        Goal(id: UUID(), title: "Goal", projectPath: "/p", status: status, follows: follows, createdAt: now)
    }

    static func decide(_ goal: Goal = goal(), lastWake: Date? = nil, today: Int = 0, budget: BudgetView = .active) -> Bool {
        WakePolicy.decide(goal: goal, lastWake: lastWake, wakesToday: today, budget: budget, now: now)
    }

    @Test func aFollowedActiveGoalWithinTheBudgetWakes() {
        #expect(Self.decide())
        #expect(Self.decide(lastWake: Self.now.addingTimeInterval(-WakePolicy.minimumGap)))
        #expect(Self.decide(today: WakePolicy.maxPerDay - 1))
    }

    @Test func noWakeForAGoalThatIsNotFollowedOrNotActive() {
        #expect(!Self.decide(Self.goal(follows: false)))
        for status in [Goal.Status.paused, .done, .dropped] { #expect(!Self.decide(Self.goal(status: status))) }
    }

    @Test func noWakeWhileLimitedOrStopped() {
        #expect(!Self.decide(budget: .limited))
        #expect(!Self.decide(budget: .stopped))
    }

    @Test func atMostOneWakeInFiveMinutesAndTwentyFourADay() {
        #expect(WakePolicy.minimumGap == 300 && WakePolicy.maxPerDay == 24)
        #expect(!Self.decide(lastWake: Self.now.addingTimeInterval(-WakePolicy.minimumGap + 1)))
        #expect(!Self.decide(today: WakePolicy.maxPerDay))
        // A last wake after now (the clock went back) is too recent.
        #expect(!Self.decide(lastWake: Self.now.addingTimeInterval(60)))
    }
}
