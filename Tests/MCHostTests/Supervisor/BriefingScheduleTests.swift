import Foundation
import Testing
@testable import MCHost

/// A14: when a briefing is due. 2027-01-14 is a Thursday, 2027-01-18 a Monday.
@Suite struct BriefingScheduleTests {
    static let on = BriefingConfig(enabled: true, dailyHour: 8, weeklyDay: 2)

    static func at(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        TestCalendar.date(2027, 1, day, hour, minute)
    }

    static func due(
        _ now: Date, daily: Date? = nil, weekly: Date? = nil, config: BriefingConfig = on, client: Bool = true
    ) -> BriefingSchedule.Due? {
        BriefingSchedule.due(
            now: now, lastDaily: daily, lastWeekly: weekly, config: config, calendar: TestCalendar.utc, clientActive: client)
    }

    @Test func theDailyBriefingIsDueOnFirstUseAfterTheHour() {
        let yesterday = Self.at(13, 8, 10)
        #expect(Self.due(Self.at(14, 8, 10), daily: yesterday) == .daily)
        #expect(Self.due(Self.at(14, 8, 0), daily: yesterday) == .daily)
        #expect(Self.due(Self.at(14, 7, 59), daily: yesterday) == nil)
        // Never one before: due all the same.
        #expect(Self.due(Self.at(14, 23, 59)) == .daily)
        // Once it started today, no other today.
        #expect(Self.due(Self.at(14, 9), daily: Self.at(14, 8, 10)) == nil)
        // A later hour set after today's ran does not run a second.
        var later = Self.on
        later.dailyHour = 10
        #expect(Self.due(Self.at(14, 10, 5), daily: Self.at(14, 8, 10), config: later) == nil)
    }

    @Test func noBriefingWithoutAClient() {
        #expect(Self.due(Self.at(14, 8, 10), daily: Self.at(13, 8), client: false) == nil)
    }

    @Test func switchedOffOrWithUnusableTimesNothingIsDue() {
        #expect(Self.due(Self.at(14, 9), config: .standard) == nil)
        #expect(!BriefingConfig.standard.enabled && BriefingConfig.standard.dailyHour == 8 && BriefingConfig.standard.weeklyDay == 2)
        for config in [
            BriefingConfig(enabled: true, dailyHour: 24, weeklyDay: 2), BriefingConfig(enabled: true, dailyHour: -1, weeklyDay: 2),
            BriefingConfig(enabled: true, dailyHour: 8, weeklyDay: 0), BriefingConfig(enabled: true, dailyHour: 8, weeklyDay: 8),
            BriefingConfig(enabled: true, dailyHour: Int.max, weeklyDay: Int.min),
        ] {
            #expect(config.problem != nil)
            #expect(Self.due(Self.at(14, 23), config: config) == nil)
        }
    }

    @Test func missedDaysAreNotCaughtUp() {
        // Away for three days: one daily the morning back, and its news reaches back one day only.
        let last = Self.at(10, 8, 30)
        let now = Self.at(14, 9)
        #expect(Self.due(now, daily: last) == .daily)
        #expect(BriefingSchedule.since(.daily, now: now, lastDaily: last, lastWeekly: nil) == Self.at(13, 9))
        // The day before it ran: its news starts there.
        #expect(BriefingSchedule.since(.daily, now: now, lastDaily: Self.at(13, 10), lastWeekly: Self.at(11, 8)) == Self.at(13, 10))
        #expect(BriefingSchedule.since(.daily, now: now, lastDaily: nil, lastWeekly: Self.at(13, 20)) == Self.at(13, 20))
        // A weekly reaches back a week at most, to the last weekly.
        let monday = Self.at(18, 8, 5)
        #expect(BriefingSchedule.since(.weekly, now: monday, lastDaily: Self.at(17, 8), lastWeekly: nil) == Self.at(11, 8, 5))
        #expect(BriefingSchedule.since(.weekly, now: monday, lastDaily: Self.at(17, 8), lastWeekly: Self.at(12, 8)) == Self.at(12, 8))
        // A last run dated after now (the clock went back) is no start in the future, and no briefing today.
        #expect(BriefingSchedule.since(.daily, now: now, lastDaily: Self.at(20, 8), lastWeekly: nil) == now)
        #expect(Self.due(now, daily: Self.at(20, 8)) == nil)
        #expect(Self.due(now, weekly: Self.at(20, 8)) == nil)
    }

    @Test func theWeeklyOneReplacesThatDaysDaily() {
        let monday = Self.at(18, 8, 10)
        #expect(Self.due(monday, daily: Self.at(17, 8), weekly: Self.at(11, 8)) == .weekly)
        // Either kind today ends the day's briefings.
        #expect(Self.due(Self.at(18, 12), daily: Self.at(17, 8), weekly: monday) == nil)
        #expect(Self.due(Self.at(18, 12), daily: monday, weekly: Self.at(11, 8)) == nil)
        // The day after, a daily again.
        #expect(Self.due(Self.at(19, 8, 1), daily: Self.at(17, 8), weekly: monday) == .daily)
        // Another weekday for the weekly one.
        var friday = Self.on
        friday.weeklyDay = 6
        #expect(Self.due(Self.at(15, 8, 10), config: friday) == .weekly)
        #expect(Self.due(monday, config: friday) == .daily)
        #expect(BriefingSchedule.Due.allCases.map(\.window) == [86_400, 7 * 86_400])
    }
}
