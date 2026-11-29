import Foundation
import Testing
@testable import MCHost

@Suite struct CheckScheduleTests {
    static let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    static let hour: TimeInterval = 3600

    func at(_ hours: Double) -> Date { Self.t0.addingTimeInterval(hours * Self.hour) }

    @Test func checksComeDueByTheirOwnIntervalAndAFailureWaitsSixHours() {
        var schedule = CheckSchedule(intervals: ["brew": 24 * Self.hour, "disk": Self.hour], startedAt: Self.t0)
        #expect(schedule.due(at: at(0)) == ["brew", "disk"])
        schedule.ran("brew", at: at(0), failed: false)
        schedule.ran("disk", at: at(0), failed: false)
        #expect(schedule.due(at: at(0.5)).isEmpty)
        #expect(schedule.due(at: at(1)) == ["disk"])
        schedule.ran("disk", at: at(1), failed: true)
        #expect(schedule.due(at: at(6.9)).isEmpty)
        #expect(schedule.due(at: at(7)) == ["disk"])
        #expect(schedule.due(at: at(30)) == ["disk", "brew"])
        schedule.ran("brew", at: at(30), failed: true)
        #expect(schedule.due(at: at(53.9)) == ["disk"])
        #expect(schedule.due(at: at(54)) == ["disk", "brew"])
    }

    @Test func anUnknownIdAndAnUnusableIntervalAreIgnored() {
        var schedule = CheckSchedule(
            intervals: ["zero": 0, "negative": -1, "nan": .nan, "forever": .infinity, "ok": Self.hour],
            startedAt: Self.t0)
        #expect(schedule.due(at: at(0)) == ["ok"])
        let before = schedule
        schedule.ran("zero", at: at(0), failed: false)
        schedule.ran("missing", at: at(0), failed: true)
        #expect(schedule == before)
    }

    @Test func nothingIsDueBeforeTheStart() {
        let schedule = CheckSchedule(intervals: ["disk": Self.hour], startedAt: Self.t0)
        #expect(schedule.due(at: at(-1)).isEmpty)
    }
}
