import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// X5: what a session under a broker lets its journal keep and go of. The journal is cut at
/// a place of rest, a full journal is cut for as long as it stays full and never past a
/// request that has no answer in it, and lines the live stream skips say nothing.
@Suite(.timeLimit(.minutes(2)))
struct CodexDurableJournalTests {
    private typealias H = CodexHarness
    private typealias R = CodexRestore
    private typealias D = CodexDurable
    private let allow = ApprovalAnswer.allow(scope: .once, switchMode: nil)
    private static let midTurn = "codex/journal-mid-turn"
    private static let open = "codex/journal-open-approval"

    // MARK: Cutting the journal

    @Test func theJournalIsCutAtTheLastPlaceOfRest() async throws {
        // The journal ends at a session at rest, record 27.
        let (session, transport) = D.make(replay: "codex/journal-answered-approval")
        try await session.start()
        // Nobody has taken the events yet: a crash now would lose them, so nothing is cut.
        #expect(!(await session.checkpoint()))
        let events = CodexEvents(session.events)
        #expect(await events.wait { $0.contains(where: D.isTurnEnd) })
        #expect(await codexEventually { await session.checkpoint() })
        #expect(transport.checkpoints == [27])
        #expect(!(await session.checkpoint()))
        // A turn runs and ends at record 31: the next place of rest.
        _ = try await session.send(codexInput("go"))
        #expect(!(await session.checkpoint()))
        transport.move(to: 31)
        transport.live.feed(CodexLines.turnEnd())
        #expect(await events.wait { $0.count(where: D.isTurnEnd) == 2 })
        #expect(await codexEventually { await session.checkpoint() })
        #expect(transport.checkpoints == [27, 31])
        await session.detach()
        #expect(!(await session.checkpoint()))
    }

    @Test func aSessionThatIsNotAtRestIsNotCut() async throws {
        // A turn runs; a request is open.
        for fixture in [Self.midTurn, Self.open] {
            let (session, transport) = D.make(replay: fixture)
            let events = CodexEvents(session.events)
            try await session.start()
            #expect(await events.wait { $0.contains(.turnStarted(id: "turn-1")) })
            try await Task.sleep(for: .milliseconds(20))
            #expect(!(await session.checkpoint()) && transport.checkpoints.isEmpty, "\(fixture)")
            await session.detach()
        }
    }

    @Test func nothingIsCutWhileSomethingWrittenHasNoAnswer() async throws {
        // At rest, and then: a refusal is owed, a message was written whose turn has not
        // begun, a request of an earlier host has no answer.
        let owed: JSONValue = ["id": 5, "method": "execCommandApproval", "params": [:]]
        let asked: JSONValue = ["id": 30, "method": "thread/read", "params": [:]]
        let idle = "codex/journal-answered-approval"
        let cases: [(JournalRecord.Direction, JSONValue)] = [(.agentToHost, owed), (.hostToAgent, asked)]
        for extra in cases {
            let (session, transport) = D.make(replay: R.replay(idle, then: [extra]))
            transport.holdWrites()
            let events = CodexEvents(session.events)
            try await session.start()
            #expect(await events.wait { $0.contains(where: D.isTurnEnd) })
            try await Task.sleep(for: .milliseconds(20))
            #expect(!(await session.checkpoint()) && transport.checkpoints.isEmpty)
            await session.detach()
        }
        let (session, transport) = D.make(replay: idle)
        let events = CodexEvents(session.events)
        try await session.start()
        #expect(await events.wait { $0.contains(where: D.isTurnEnd) })
        transport.live.silence()
        let sending = Task { await D.failure { _ = try await session.send(codexInput("go")) } }
        #expect(await codexEventually { transport.writes.count == 1 })
        #expect(!(await session.checkpoint()) && transport.checkpoints.isEmpty)
        await session.detach()
        #expect(await sending.value == .notRunning)
    }

    @Test func aFullJournalIsCutWhileItStaysFullAndNeverPastAnOpenRequest() async throws {
        // At rest at record 27: a full journal is cut there first, and nothing is said.
        let (session, transport) = D.make(replay: "codex/journal-answered-approval")
        let events = CodexEvents(session.events)
        try await session.start()
        // The lists that are read again after a restore are answered first.
        #expect(await codexEventually { await session.correlator.isEmpty })
        transport.degrade.yield(.journalFull)
        #expect(await codexEventually { transport.checkpoints == [27] })
        // Still full, and a turn runs: every line that is read is cut behind, and the user is told once.
        _ = try await session.send(codexInput("go"))
        transport.move(to: 31)
        transport.live.feed(CodexLines.note("warning", ["message": "one"]))
        #expect(await codexEventually { transport.checkpoints == [27, 31] })
        // A request opens at record 33: nothing at or after it is cut while it is open.
        transport.move(to: 33)
        transport.live.feed(CodexLines.ask(4))
        #expect(await codexEventually { transport.checkpoints == [27, 31, 32] })
        transport.move(to: 36)
        transport.live.feed(CodexLines.note("warning", ["message": "two"]))
        #expect(await events.wait { $0.contains(.notice(.warning("two"))) })
        #expect(transport.checkpoints == [27, 31, 32])
        // Answered: the journal is cut at once up to the last line that was handled, and
        // the next line is cut behind again.
        try await session.answer(AgentRequestID(raw: "4"), with: allow)
        #expect(transport.checkpoints == [27, 31, 32, 36])
        transport.move(to: 38)
        transport.live.feed(CodexLines.note("warning", ["message": "three"]))
        #expect(await codexEventually { transport.checkpoints == [27, 31, 32, 36, 38] })
        #expect(D.warnings(events.all).count { $0 == "journal-cut" } == 1)
        // The journal has room again: lines are no longer cut behind.
        transport.degrade.yield(nil)
        transport.degrade.yield(.diskFull)
        // The broker's states and the lines arrive on two streams. The session takes the
        // states in order and says `.diskFull` only after it took `nil`: once that is said,
        // the journal has room for the session too, and the next line is not cut behind.
        #expect(await events.wait { $0.contains(.notice(.paused(.diskFull))) })
        transport.move(to: 40)
        transport.live.feed(CodexLines.note("warning", ["message": "four"]))
        #expect(await events.wait { $0.contains(.notice(.warning("four"))) })
        try await Task.sleep(for: .milliseconds(20))
        #expect(transport.checkpoints == [27, 31, 32, 36, 38])
        // After the session let go, a full journal is no longer its to cut.
        await session.detach()
        await session.degraded(.journalFull)
        await session.floorMoved()
        #expect(transport.checkpoints == [27, 31, 32, 36, 38])
    }

    @Test func aRequestThatIsOpenInTheJournalHoldsTheCutBack() async throws {
        // Record 23 is the open request: a full journal is cut up to record 22 and no further.
        let (session, transport) = D.make(replay: Self.open)
        try await session.start()
        transport.degrade.yield(.journalFull)
        #expect(await codexEventually { transport.checkpoints == [22] })
        let events = CodexEvents(session.events)
        #expect(await events.wait { D.warnings($0).contains("journal-cut") })
        await session.detach()
    }

    // MARK: Lines the stream skips

    @Test func aLiveGapIsCountedAndSaysNothing() async throws {
        let log = CodexLog()
        let (session, transport) = D.make(replay: R.replay(Self.midTurn), log: log)
        let events = CodexEvents(session.events)
        try await session.start()
        // The replay's own gap (numbers the fold covered), then one the live stream skipped.
        transport.skip.yield(3...4)
        transport.skip.yield(26...30)
        transport.live.feed(CodexLines.note("warning", ["message": "after"]))
        #expect(await events.wait { $0.contains(.notice(.warning("after"))) })
        transport.live.end(AgentExit(status: 0, signal: nil, reason: .endOfStream, stderrTail: ""))
        await events.waitForEnd()
        #expect(!D.warnings(events.all).contains(CodexSession.incompleteHistoryWarning))
        #expect(log.lines.last?.contains(" gap=1 ") == true)
    }

    @Test func aFullJournalIsNeverCutBeyondTheLastLineThatWasHandled() async throws {
        // A turn runs, so there is no place of rest. The transport has read ahead to record
        // 40; the session has handled 25, and a request may be among the lines between.
        let (session, transport) = D.make(replay: Self.midTurn)
        let events = CodexEvents(session.events)
        try await session.start()
        transport.move(to: 40)
        transport.degrade.yield(.journalFull)
        #expect(await codexEventually { transport.checkpoints == [25] })
        #expect(await events.wait { D.warnings($0).contains("journal-cut") })
        transport.degrade.yield(.journalFull)
        try await Task.sleep(for: .milliseconds(20))
        #expect(transport.checkpoints == [25])
        await session.detach()
    }

    @Test func aRefusalThatIsNotWrittenYetHoldsTheCutBack() async throws {
        let (session, transport) = D.make(replay: "codex/journal-answered-approval")
        let events = CodexEvents(session.events)
        try await session.start()
        // The lists that are read again after a restore are answered first.
        #expect(await codexEventually { await session.correlator.isEmpty })
        transport.degrade.yield(.journalFull)
        #expect(await codexEventually { transport.checkpoints == [27] })
        // A request nobody is shown arrives at record 33, and its "no" cannot be written yet.
        transport.holdWrites()
        transport.move(to: 33)
        transport.live.feed(["id": 5, "method": "execCommandApproval", "params": [:]])
        #expect(await codexEventually { transport.heldWriteCount == 1 })
        #expect(await codexEventually { transport.checkpoints == [27, 32] })
        transport.move(to: 36)
        transport.live.feed(CodexLines.note("warning", ["message": "later"]))
        #expect(await events.wait { $0.contains(.notice(.warning("later"))) })
        try await Task.sleep(for: .milliseconds(20))
        #expect(transport.checkpoints == [27, 32])
        // Written: the request has its answer in the journal, and the cut goes on.
        transport.releaseWrites()
        #expect(await codexEventually { transport.checkpoints == [27, 32, 36] })
        #expect(await session.answeredRequests.map(\.raw).contains("5"))
        await session.detach()
    }

    @Test func aRefusalOwedByTheJournalHoldsTheCutBackToo() async throws {
        // Record 28 is a request nobody was shown, with no refusal in the journal.
        let owed: JSONValue = ["id": 5, "method": "execCommandApproval", "params": [:]]
        let (session, transport) = D.make(replay: R.replay("codex/journal-answered-approval", then: [(.agentToHost, owed)]))
        transport.holdWrites()
        try await session.start()
        transport.degrade.yield(.journalFull)
        #expect(await codexEventually { transport.checkpoints == [27] })
        await session.detach()
    }

    @Test func aFloodOfRefusalsUnderABrokerIsToldAndLetsGo() async throws {
        let (session, transport) = try await D.launched()
        let events = CodexEvents(session.events)
        transport.holdWrites()
        for id in 0...CodexSession.maxUnsentReplies + 1 {
            transport.live.feed(["id": .number(Double(100 + id)), "method": "execCommandApproval", "params": [:]])
        }
        await events.waitForEnd()
        // The process is not stopped for it: the user is told, and the session lets go.
        #expect(D.warnings(events.all).count { $0 == CodexSession.unresponsiveWarning } == 1)
        #expect(transport.detachCalls == 1 && transport.stopCalls == 0)
        #expect(!events.all.contains { D.isExit($0) })
        #expect(await session.failure == nil)
    }
}
