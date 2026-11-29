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

    @Test func persistedRunsCarryOverARestart() {
        var before = CheckSchedule(intervals: ["brew": 24 * Self.hour, "disk": Self.hour], startedAt: Self.t0)
        before.ran("brew", at: at(0), failed: false)
        before.ran("disk", at: at(0.5), failed: true)
        #expect(before.lastRuns == [
            "brew": .init(at: at(0), failed: false), "disk": .init(at: at(0.5), failed: true),
        ])
        let after = CheckSchedule(
            intervals: ["brew": 24 * Self.hour, "disk": Self.hour], startedAt: at(2), lastRuns: before.lastRuns)
        #expect(after.due(at: at(2)).isEmpty)
        #expect(after.due(at: at(6.5)) == ["disk"])
        #expect(after.due(at: at(24)) == ["disk", "brew"])
    }

    @Test func aRunDatedInTheFutureCountsAsRunAtTheStartAndAnUnknownOneIsDropped() {
        let schedule = CheckSchedule(
            intervals: ["disk": Self.hour], startedAt: Self.t0,
            lastRuns: ["disk": .init(at: at(1000), failed: false), "gone": .init(at: at(0), failed: false)])
        #expect(schedule.lastRuns == ["disk": .init(at: at(0), failed: false)])
        #expect(schedule.due(at: at(1)) == ["disk"])
    }
}

/// The checks' last runs, kept in the database across restarts.
@Suite struct InitiativeRunsTests {
    @Test func savedRunsComeBackAndARepeatedIdIsReadOnce() throws {
        let store = try Store(path: ":memory:")
        let first = CheckSchedule.Run(at: Date(timeIntervalSince1970: 100), failed: true)
        let second = CheckSchedule.Run(at: Date(timeIntervalSince1970: 200), failed: false)
        try InitiativeRuns.save(["brew": first, "disk": second], to: store)
        #expect(try InitiativeRuns.load(store) == ["brew": first, "disk": second])
        // A table made without its key (an older or damaged one) may repeat an id: one row counts.
        let loose = try Store(path: ":memory:")
        try loose.withDatabase { db in
            try db.execute("CREATE TABLE supervisor_initiative_runs (id TEXT NOT NULL, at REAL NOT NULL, failed INTEGER NOT NULL) STRICT")
            try db.execute("INSERT INTO supervisor_initiative_runs (id, at, failed) VALUES ('brew', 100, 1), ('brew', 200, 0)")
        }
        let loaded = try InitiativeRuns.load(loose)
        #expect(loaded.count == 1)
        #expect([first, second].contains(try #require(loaded["brew"])))
    }
}
