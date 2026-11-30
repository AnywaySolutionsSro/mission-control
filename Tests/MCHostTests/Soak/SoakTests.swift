import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// Spec §7a row 10: a session that runs for hours with thousands of rows does not slow
/// down and does not grow without bound. On a virtual clock: the gate's run takes seconds.
///
/// The gate streams each item in 6 deltas, not 150: every line goes through the journal and
/// the driver's JSON decoding, which a debug build does at about 40 µs a line, so the full
/// shape takes minutes. `scripts/soak.sh` (`OCTOPOD_SOAK=1`) runs the full shape.
/// The time limit is a hang guard (docs/technical/testing.md): a busy gate can keep a
/// CPU-bound test waiting for minutes.
@Suite(.timeLimit(.minutes(10)))
struct SoakTests {
    static let full = ProcessInfo.processInfo.environment["OCTOPOD_SOAK"] == "1"

    @Test func eightHoursOfTurnsStayWithinEveryCap() async throws {
        let r = try await Soak.run(
            turns: 2_000, itemsPerTurn: 12, deltasPerItem: 6, approvalsEvery: 25, hostRestartsEvery: 400, linkDropsEvery: 150)
        expectWithinEveryCap(r, turns: 2_000)
    }

    @Test(.enabled(if: SoakTests.full)) func eightHoursOfTurnsAtFullDeltasStayWithinEveryCap() async throws {
        let r = try await Soak.run(
            turns: 2_000, itemsPerTurn: 12, deltasPerItem: 150, approvalsEvery: 25, hostRestartsEvery: 400, linkDropsEvery: 150)
        expectWithinEveryCap(r, turns: 2_000)
    }

    private func expectWithinEveryCap(_ r: SoakReport, turns: Int) {
        // It ran what it says: eight hours, every interruption.
        #expect(r.virtualTime >= .seconds(8 * 3_600))
        #expect(r.hostRestarts == turns / 400)
        #expect(r.linkDrops == turns / 150)
        #expect(r.decisionsMade == (turns + Soak.probeTurns) / 25)
        // Nothing lost, nothing doubled: rows, messages, decisions.
        #expect(r.lostRows == 0)
        #expect(r.duplicatedRows == 0)
        #expect(r.badAppends == 0)
        #expect(r.answersWritten == r.decisionsMade)
        #expect(r.messagesRead == r.messagesSent)
        #expect(r.journalRefusals.isEmpty)
        #expect(r.restoreProblems.isEmpty)
        // Within every cap: the journal's (64 MiB essential + the 8 MiB ring), the host
        // timeline's (32 MiB, 5 000 items).
        #expect(r.maxJournalBytes <= 64 << 20 + 8 << 20)
        #expect(r.maxHostTimelineBytes <= 32 << 20)
        #expect(r.maxHostTimelineItems <= TimelineService.Settings().maxItems)
        // Nothing left open.
        #expect(r.openCorrelatorEntriesAtEnd == 0)
        #expect(r.pendingApprovalsAtEnd == 0)
        // No slowdown with age.
        #expect(r.lastTurnApplyMedian <= r.firstTurnApplyMedian * 2)
    }

    @Test func twentySessionsAtOnceDoNotStarveEachOther() async {
        let r = await ManySessions.run(sessions: 20, items: 6, deltas: 40)
        #expect(r.firstLineDelays.count == 20)
        for (session, delays) in r.firstLineDelays {
            // The first line of every item reaches the client the moment it arrives.
            #expect(delays.count == 6, "\(session)")
            #expect(ManySessions.percentile(delays, 0.95) == .zero, "\(session)")
        }
        for (session, delays) in r.lineDelays {
            // Later lines wait for the pace at most (`DeltaPacer.slowest` and one step).
            #expect(delays.count == 6 * 40, "\(session)")
            #expect(delays.max()! <= .milliseconds(Int(DeltaPacer.slowest * 1_000)) + ManySessions.step, "\(session)")
        }
        // No session waits longer for being one of twenty than it does alone.
        let alone = await ManySessions.run(sessions: 1, items: 6, deltas: 40)
        let control = ManySessions.percentile(alone.lineDelays.values.flatMap { $0 }, 0.95)
        for (session, delays) in r.lineDelays {
            #expect(ManySessions.percentile(delays, 0.95) <= control, "\(session)")
        }
        #expect(!r.cutOff)
        #expect(r.linesLeftWaiting == 0)
        #expect(r.maxQueued <= ClientOutbox.defaultBuffer)
        #expect(r.maxQueuedPerSession.values.allSatisfy { $0 <= OutboundScheduler.Lane.push.capacity / 2 })
    }
}
