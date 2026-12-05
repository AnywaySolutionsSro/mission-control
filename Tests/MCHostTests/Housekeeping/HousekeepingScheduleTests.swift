import Foundation
import Testing
@testable import MCHost

private extension HousekeepingSchedule.Conditions {
    func with(free: Int64?) -> Self {
        var copy = self
        copy.freeBytes = free
        return copy
    }
}

/// When housekeeping runs, on a fake clock: no timer, no disk, no load probe.
@Suite struct HousekeepingScheduleTests {
    typealias Conditions = HousekeepingSchedule.Conditions

    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let low: Int64 = 10_000_000_000
    let calm = Conditions(anySessionWorking: false, loadPerCore: 0.2, thermalIsCalm: true, freeBytes: 500_000_000_000, totalBytes: 2_000_000_000_000)
    var busy: Conditions {
        var copy = calm
        copy.anySessionWorking = true
        return copy
    }
    /// A schedule whose first run is due.
    var dueAt: Date { t0 + 600 }

    @Test func theFirstRunIsTenMinutesAfterStartThenEverySixHours() {
        var s = HousekeepingSchedule(startedAt: t0)
        #expect(s.decide(at: t0 + 599, calm, lowDiskBytes: low) == .wait(until: t0 + 600))
        #expect(s.decide(at: t0 + 600, calm, lowDiskBytes: low) == .run(.normal))
        s.finished(at: t0 + 640)
        #expect(s.decide(at: t0 + 641, calm, lowDiskBytes: low) == .wait(until: t0 + 640 + 6 * 3600))
        #expect(s.decide(at: t0 + 640 + 6 * 3600, calm, lowDiskBytes: low) == .run(.normal))
    }

    @Test func aNewIntervalKeepsWhatWasAlreadyDue() {
        // Before the first run: the start run stays where it was when that is sooner.
        var s = HousekeepingSchedule(startedAt: t0)
        s.changeInterval(to: 3600, at: t0 + 60)
        #expect(s.decide(at: t0 + 61, calm, lowDiskBytes: low) == .wait(until: t0 + 600))
        #expect(s.decide(at: t0 + 600, calm, lowDiskBytes: low) == .run(.normal))
        s.finished(at: t0 + 700)
        // A session ended: its run, due in five minutes, stays due when the interval changes.
        s.sessionsChanged(from: 2, to: 1, at: t0 + 1_000)
        s.changeInterval(to: 24 * 3600, at: t0 + 1_100)
        #expect(s.decide(at: t0 + 1_101, calm, lowDiskBytes: low) == .wait(until: t0 + 1_300))
        #expect(s.decide(at: t0 + 1_300, calm, lowDiskBytes: low) == .run(.normal))
        // Changed during a run: the run ends with the new interval; the low-disk pause holds.
        s.changeInterval(to: 2 * 3600, at: t0 + 1_400)
        s.finished(at: t0 + 1_500)
        #expect(s.decide(at: t0 + 1_501, calm, lowDiskBytes: low) == .wait(until: t0 + 1_500 + 2 * 3600))
        #expect(s.decide(at: t0 + 1_600, calm.with(free: 1), lowDiskBytes: low) == .wait(until: t0 + 1_500 + 3600))
        // With nothing pending: one new interval from the change. Out of range is kept in range.
        s.changeInterval(to: 0, at: t0 + 2_000)
        #expect(s.decide(at: t0 + 2_001, calm, lowDiskBytes: low) == .wait(until: t0 + 2_000 + 3600))
        s.changeInterval(to: .infinity, at: t0 + 2_100)
        #expect(s.decide(at: t0 + 2_101, calm, lowDiskBytes: low) == .wait(until: t0 + 2_100 + 24 * 3600))
        // A session that ended during a run is still queued after a change.
        _ = s.decide(at: t0 + 2_100 + 24 * 3600, calm, lowDiskBytes: low)
        s.sessionsChanged(from: 1, to: 0, at: t0 + 90_000)
        s.changeInterval(to: 6 * 3600, at: t0 + 90_010)
        s.finished(at: t0 + 90_100)
        #expect(s.decide(at: t0 + 90_101, calm, lowDiskBytes: low) == .wait(until: t0 + 90_300))
        s.changeInterval(to: 3 * 3600, at: t0 + 90_200)
        #expect(s.decide(at: t0 + 90_201, calm, lowDiskBytes: low) == .wait(until: t0 + 90_300))
    }

    @Test func aWorkingSessionOrALoadedOrHotStudioDefersByFiveMinutes() {
        let t = dueAt + 60
        var loaded = calm
        loaded.loadPerCore = 0.7
        var unknownLoad = calm
        unknownLoad.loadPerCore = .nan
        var hot = calm
        hot.thermalIsCalm = false
        for conditions in [busy, loaded, unknownLoad, hot] {
            var due = HousekeepingSchedule(startedAt: t0)
            #expect(due.decide(at: t, conditions, lowDiskBytes: low) == .wait(until: t + 300))
        }
        // Just under the limit is quiet; an unknown amount of free space is not low disk.
        var quiet = calm
        quiet.loadPerCore = 0.69
        var due = HousekeepingSchedule(startedAt: t0)
        #expect(due.decide(at: t, quiet.with(free: nil), lowDiskBytes: low) == .run(.normal))
    }

    @Test func afterTwelveHoursOfWaitingItRunsInTheBackground() {
        var due = HousekeepingSchedule(startedAt: t0)
        #expect(due.decide(at: dueAt + 12 * 3600 - 1, busy, lowDiskBytes: low) == .wait(until: dueAt + 12 * 3600 + 299))
        #expect(due.decide(at: dueAt + 12 * 3600, busy, lowDiskBytes: low) == .run(.background))
    }

    @Test func oneRunAtATime() {
        var s = HousekeepingSchedule(startedAt: t0)
        #expect(s.decide(at: dueAt, calm, lowDiskBytes: low) == .run(.normal))
        // Until it is told the run finished, nothing else starts: not even for low disk.
        #expect(s.decide(at: dueAt + 1, calm, lowDiskBytes: low) == .wait(until: dueAt + 301))
        #expect(s.decide(at: dueAt + 2, calm.with(free: low - 1), lowDiskBytes: low) == .wait(until: dueAt + 302))
        s.finished(at: dueAt + 3)
        #expect(s.decide(at: dueAt + 4, calm, lowDiskBytes: low) == .wait(until: dueAt + 3 + 6 * 3600))
    }

    @Test func lowDiskRunsAtOnceEvenWhenBusyButNotTwiceInARow() {
        var fresh = HousekeepingSchedule(startedAt: t0)
        #expect(fresh.decide(at: t0 + 1, busy.with(free: low - 1), lowDiskBytes: low) == .run(.lowDisk))
        // Exactly at the threshold is not under it.
        var edge = HousekeepingSchedule(startedAt: t0)
        #expect(edge.decide(at: t0 + 1, busy.with(free: low), lowDiskBytes: low) == .wait(until: t0 + 600))

        var s = fresh
        let t = t0 + 30
        s.finished(at: t)
        #expect(s.decide(at: t + 1, busy.with(free: low - 1), lowDiskBytes: low) == .wait(until: t + 3600))   // at most hourly
        #expect(s.decide(at: t + 3600, busy.with(free: low - 1), lowDiskBytes: low) == .run(.lowDisk))
        // A regular run that is due sooner than the hour is what it waits for.
        s.finished(at: t + 3700)
        s.sessionsChanged(from: 2, to: 1, at: t + 3700)
        #expect(s.decide(at: t + 3701, calm.with(free: low - 1), lowDiskBytes: low) == .wait(until: t + 4000))
        #expect(s.decide(at: t + 4000, busy.with(free: low - 1), lowDiskBytes: low) == .wait(until: t + 4300))
    }

    @Test func aSessionEndingMakesARunDueInFiveMinutesAndAStartDoesNot() {
        var s = HousekeepingSchedule(startedAt: t0)
        #expect(s.decide(at: dueAt, calm, lowDiskBytes: low) == .run(.normal))
        s.finished(at: dueAt)
        let t = dueAt + 1_000
        let regular = dueAt + 6 * 3600
        s.sessionsChanged(from: 2, to: 3, at: t)
        s.sessionsChanged(from: 3, to: 3, at: t)
        #expect(s.decide(at: t, calm, lowDiskBytes: low) == .wait(until: regular))
        s.sessionsChanged(from: 3, to: 2, at: t)
        #expect(s.decide(at: t + 1, calm, lowDiskBytes: low) == .wait(until: t + 300))
        // A later end never pushes a due run back.
        s.sessionsChanged(from: 2, to: 1, at: t + 200)
        #expect(s.decide(at: t + 300, calm, lowDiskBytes: low) == .run(.normal))
        // One that ends while a run is going makes the next one due five minutes after it.
        s.sessionsChanged(from: 1, to: 0, at: t + 310)
        s.finished(at: t + 320)
        #expect(s.decide(at: t + 321, calm, lowDiskBytes: low) == .wait(until: t + 610))
        #expect(s.decide(at: t + 610, calm, lowDiskBytes: low) == .run(.normal))
        s.finished(at: t + 620)
        #expect(s.decide(at: t + 621, calm, lowDiskBytes: low) == .wait(until: t + 620 + 6 * 3600))
    }

    @Test func theLowDiskThresholdIsTheLargerOfTenGigabytesAndFivePercent() {
        #expect(HousekeepingSchedule.lowDiskThreshold(totalBytes: 100_000_000_000) == 10_000_000_000)
        #expect(HousekeepingSchedule.lowDiskThreshold(totalBytes: 2_000_000_000_000) == 100_000_000_000)
        #expect(HousekeepingSchedule.lowDiskThreshold(totalBytes: nil) == 10_000_000_000)
        #expect(HousekeepingSchedule.lowDiskThreshold(totalBytes: -1) == 10_000_000_000)
    }

    @Test func theIntervalStaysBetweenOneAndTwentyFourHours() {
        var settings = HousekeepingSchedule.Settings()
        #expect(settings.interval == 6 * 3600 && settings.startDelay == 600 && settings.afterSession == 300)
        #expect(settings.recheck == 300 && settings.longestWait == 12 * 3600)
        let cases: [(asked: TimeInterval, used: TimeInterval)] = [(0, 3600), (-5, 3600), (.nan, 3600), (2 * 3600, 2 * 3600), (1e9, 24 * 3600)]
        for (asked, used) in cases {
            settings.interval = asked
            var s = HousekeepingSchedule(startedAt: t0, settings: settings)
            #expect(s.decide(at: dueAt, calm, lowDiskBytes: low) == .run(.normal))
            s.finished(at: dueAt)
            #expect(s.decide(at: dueAt, calm, lowDiskBytes: low) == .wait(until: dueAt + used))
        }
    }

    @Test func delaysThatMakeNoSenseAreReplaced() {
        var odd = HousekeepingSchedule.Settings()
        odd.startDelay = -1
        odd.afterSession = .nan
        odd.recheck = 0
        odd.longestWait = .infinity
        var s = HousekeepingSchedule(startedAt: t0, settings: odd)
        #expect(s == HousekeepingSchedule(startedAt: t0, settings: HousekeepingSchedule.Settings(recheck: 60)))
        // Never a busy loop: a busy Studio is asked again in a minute at the soonest.
        #expect(s.decide(at: dueAt - 1, busy, lowDiskBytes: low) == .wait(until: dueAt))
        #expect(s.decide(at: dueAt, busy, lowDiskBytes: low) == .wait(until: dueAt + 60))
        #expect(s.decide(at: dueAt + 12 * 3600, busy, lowDiskBytes: low) == .run(.background))
        s.finished(at: dueAt)
        s.sessionsChanged(from: 1, to: 0, at: dueAt)
        #expect(s.decide(at: dueAt, calm, lowDiskBytes: low) == .wait(until: dueAt + 300))

        var long = HousekeepingSchedule.Settings()
        long.recheck = .nan
        long.startDelay = 8 * 86_400
        long.longestWait = 3600
        long.afterSession = 0
        var kept = HousekeepingSchedule(startedAt: t0, settings: long)
        #expect(kept.decide(at: dueAt, busy, lowDiskBytes: low) == .wait(until: dueAt + 60))
        #expect(kept.decide(at: dueAt + 3600, busy, lowDiskBytes: low) == .run(.background))
        long.recheck = 1e12
        var slow = HousekeepingSchedule(startedAt: t0, settings: long)
        #expect(slow.decide(at: dueAt, busy, lowDiskBytes: low) == .wait(until: dueAt + 24 * 3600))
        // The longest wait is never so short that a busy Studio is not given one quiet check.
        long.recheck = 60
        long.longestWait = 0
        var patient = HousekeepingSchedule(startedAt: t0, settings: long)
        #expect(patient.decide(at: dueAt, busy, lowDiskBytes: low) == .wait(until: dueAt + 60))
        #expect(patient.decide(at: dueAt + 60, busy, lowDiskBytes: low) == .run(.background))
        // Sensible values are kept as they are.
        var own = HousekeepingSchedule.Settings()
        own.startDelay = 0
        own.recheck = 120
        var asked = HousekeepingSchedule(startedAt: t0, settings: own)
        #expect(asked.decide(at: t0, busy, lowDiskBytes: low) == .wait(until: t0 + 120))
    }
}
