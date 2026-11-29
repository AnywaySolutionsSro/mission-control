import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// C5: what a session under a broker does about its journal: where it may be cut, what a
/// full journal makes it do, and the ranges a live stream skips.
@Suite(.timeLimit(.minutes(1)))
struct ClaudeDurableJournalTests {
    private typealias H = SessionHarness
    private typealias R = RestoreHarness
    private typealias D = DurableHarness
    private let f1 = AgentRequestID(raw: "f1")
    private let turn: [(JournalRecord.Direction, String)] = [(.hostToAgent, RestoreHarness.userLine()), (.agentToHost, RestoreHarness.initLine())]
    private let piece = #"{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"x"}},"parent_tool_use_id":null}"#

    private func replay(_ more: [(JournalRecord.Direction, String)]) -> TransportReplay {
        TransportReplay(records: R.journal(more), gaps: [], exit: nil)
    }

    // MARK: Cutting at rest

    @Test func theJournalIsCutAtTheLastPlaceOfRest() async throws {
        let (session, transport) = D.make(replay: "claude/journal-idle")
        try await session.start()
        // Not while the consumer has not taken what the journal held: a crash would lose it.
        #expect(!(await session.checkpoint()))
        await D.step(session, transport, to: 14)
        #expect(await session.checkpoint())
        #expect(transport.checkpoints == [14])
        // Nothing new to cut.
        #expect(!(await session.checkpoint()))
        await session.detach()
        #expect(!(await session.checkpoint()))
        #expect(transport.checkpoints == [14])
    }

    @Test func aRunningTurnIsNotCutUntilItEnds() async throws {
        let (session, transport) = D.make(replay: "claude/journal-mid-turn")
        try await session.start()
        await D.step(session, transport, to: 14)
        #expect(!(await session.checkpoint()))
        // The turn ends at record 20: the reader has taken that line and asked for no other.
        transport.move(to: 20)
        transport.send(R.result)
        _ = await H.events(session, until: H.isTurnEnd)
        await H.eventually("the place of rest") { await session.rest?.seq == 20 }
        #expect(await session.checkpoint())
        #expect(transport.checkpoints == [20])
        await session.detach()
    }

    @Test func aWrittenMessageHoldsTheCutUntilTheProcessNamesIt() async throws {
        let (session, transport) = D.make(replay: "claude/journal-idle")
        try await session.start()
        await D.step(session, transport, to: 14)
        // The turn the journal held has ended, and a new message is on its way: between the
        // two, nothing but the write's record says that the message is this session's.
        transport.send(R.initLine())
        _ = try await session.send(H.input("more", id: R.second))
        transport.move(to: 17)
        transport.send(R.result)
        _ = await H.events(session, until: H.isTurnEnd)
        #expect(!(await session.mayCheckpoint))
        #expect(!(await session.checkpoint()))
        // The process names it, and its turn runs and ends.
        transport.send(R.lifecycle("started", id: R.second))
        transport.send(R.initLine())
        transport.move(to: 22)
        transport.send(R.result)
        _ = await H.events(session, until: H.isTurnEnd)
        await H.eventually("the place of rest") { await session.rest?.seq == 22 }
        #expect(await session.checkpoint())
        #expect(transport.checkpoints == [22])
        await session.detach()
    }

    @Test func aMessageTheProcessNeverNamesIsWaitedForTwoTurns() async throws {
        let (session, transport) = D.make(replay: "claude/journal-mid-turn")
        try await session.start()
        _ = try await session.send(H.input("more", id: R.second))
        transport.send(R.result)
        _ = await H.events(session, until: H.isTurnEnd)
        #expect(!(await session.mayCheckpoint))
        transport.send(R.initLine())
        transport.send(R.result)
        _ = await H.events(session, until: H.isTurnEnd)
        #expect(await session.mayCheckpoint)
        // A message that was taken back is not waited for either.
        _ = try await session.send(H.input("again", id: R.message))
        let cancelling = Task { try await session.cancelInput(R.message) }
        await H.eventually("the cancel") { transport.writes.last?.line["request"]?["subtype"] == "cancel_async_message" }
        let id = transport.writes.last?.line["request_id"]?.stringValue ?? ""
        transport.send(R.answer(id, #"{"cancelled":true}"#))
        try await cancelling.value
        #expect(await session.unacked.isEmpty)
        await session.detach()
    }

    @Test func aRefusalThatIsOwedHoldsThePlaceOfRest() async throws {
        // The journal ends with a request this host cannot show, unanswered: not at rest.
        let (session, transport) = D.make(replay: replay([(.agentToHost, R.request("x1", subtype: "hook_callback", more: ""))]))
        transport.holdWrites()
        try await session.start()
        #expect(await session.rest == nil)
        transport.releaseWrites()
        await H.eventually("the refusal") { transport.written.count == 1 }
        await D.step(session, transport, to: 4)
        #expect(await session.rest?.seq == 4)
        await session.detach()
    }

    // MARK: A full journal

    @Test func aFullJournalIsCutAgainAfterEveryLineUntilTheBrokerSaysOtherwise() async throws {
        let (session, transport) = D.make(replay: "claude/journal-idle")
        try await session.start()
        // At rest: cut there, at once, and nobody needs telling.
        transport.degrade.yield(.journalFull)
        await H.eventually("the first cut") { transport.checkpoints == [14] }
        // A turn begins. The state holds: every handled line is cut behind, and the user
        // is told once that a cut was inside a turn.
        _ = try await session.send(H.input("go", id: R.second))
        transport.move(to: 16)
        transport.send(R.initLine())
        await H.eventually("the second cut") { transport.checkpoints == [14, 16] }
        var events = await D.step(session, transport, to: 17)
        events += await D.step(session, transport, to: 18)
        #expect(transport.checkpoints == [14, 16, 17, 18])
        // A reader that takes nothing new cuts nothing new.
        events += await D.step(session, transport, to: 18)
        #expect(transport.checkpoints == [14, 16, 17, 18])
        // The broker recovered (or a welcome said nothing of it): no more cuts.
        transport.degrade.yield(nil)
        await H.eventually("the state is lifted") { !(await session.journalIsFull) }
        events += await D.step(session, transport, to: 30)
        // Another degradation is not the session's to mend.
        transport.degrade.yield(.diskFull)
        transport.degrade.yield(.unknown)
        events += await D.step(session, transport, to: 31)
        #expect(transport.checkpoints == [14, 16, 17, 18])
        await session.detach()
        #expect(H.warnings(events + (await H.allEvents(session))) == ["journal-cut"])
    }

    @Test func aFirstTurnThatFillsTheJournalIsCutBehindTheReader() async throws {
        // A fresh launch: the only place of rest is the handshake, which is pinned.
        let (session, transport) = try await D.launched(at: 2)
        _ = try await session.send(H.input("go", id: R.message))
        transport.move(to: 4)
        transport.send(R.initLine())
        _ = await H.events(session, until: H.isTurnStart)
        transport.move(to: 900)
        transport.degrade.yield(.journalFull)
        // Outside the reading task the reader's last line may still be in hand: one before it.
        await H.eventually("the cuts") { transport.checkpoints == [2, 899] }
        #expect(transport.pins == [2])
        await session.detach()
        #expect(H.warnings(await H.allEvents(session)) == ["journal-cut"])
    }

    @Test func aReaderThatLagsIsCutOnlyAsFarAsItRead() async throws {
        // The broker has journaled far ahead; the reader is at 20 and takes one line at a time.
        let (session, transport) = D.make(replay: "claude/journal-mid-turn")
        try await session.start()
        transport.move(to: 20)
        transport.degrade.yield(.journalFull)
        await H.eventually("the first cut") { transport.checkpoints == [19] }
        await D.step(session, transport, to: 21)
        #expect(transport.checkpoints == [19, 21])
        await session.detach()
    }

    @Test func aFullJournalIsNeverCutPastARequestThatNeedsItsAnswer() async throws {
        let (session, transport) = D.make(replay: replay(turn))
        try await session.start()
        transport.degrade.yield(.journalFull)
        await H.eventually("the first cut") { transport.checkpoints == [3] }
        // The process asks at record 10, and writes on.
        transport.move(to: 10)
        transport.send(R.request("f1"))
        _ = await H.events(session, until: H.isApproval)
        await H.eventually("the cut before the request") { transport.checkpoints == [3, 9] }
        await D.step(session, transport, to: 30)
        await D.step(session, transport, to: 31)
        #expect(transport.checkpoints == [3, 9])
        // Answered: nothing holds the cut any more, and it is made at once. A process the
        // full journal paused writes no line that would bring it about.
        try await session.answer(f1, with: .deny(message: nil))
        #expect(transport.checkpoints == [3, 9, 30])
        await D.step(session, transport, to: 32)
        #expect(transport.checkpoints == [3, 9, 30, 32])
        await session.detach()
    }

    @Test func aFullJournalThatComesWhileARequestIsBeingPlacedIsCutBeforeIt() async throws {
        let (session, transport) = D.make(replay: replay(turn))
        try await session.start()
        // The request's line (record 10) is handled, and the session asks where the reader is.
        transport.holdPositions()
        transport.move(to: 10)
        transport.send(R.request("f1"))
        await H.eventually("the place is asked for") { transport.heldPositionCount == 1 }
        // Before the answer, the broker says its journal is full, and the cut asks too.
        transport.degrade.yield(.journalFull)
        await H.eventually("the cut asks for the reader") { transport.heldPositionCount == 2 }
        transport.releasePositions()
        // Whichever is answered first: the cut stays before the request's own line.
        await H.eventually("the cut") { !transport.checkpoints.isEmpty }
        await D.step(session, transport, to: 12)
        #expect(transport.checkpoints == [9])
        #expect(await session.places["f1"] == 10)
        await session.detach()
    }

    @Test func aFullJournalIsNeverCutPastARefusalThatIsNotWrittenYet() async throws {
        let (session, transport) = D.make(replay: replay(turn))
        try await session.start()
        transport.holdWrites()
        transport.move(to: 10)
        transport.send(R.request("x1", subtype: "hook_callback", more: ""))
        await H.eventually("the refusal is under way") { transport.heldWriteCount == 1 }
        transport.move(to: 20)
        transport.degrade.yield(.journalFull)
        await H.eventually("the cut before the request") { transport.checkpoints == [9] }
        // The refusal is written: the cut goes on without a further line.
        transport.releaseWrites()
        await H.eventually("the cut after the refusal") { transport.checkpoints == [9, 19] }
        await D.step(session, transport, to: 21)
        #expect(transport.checkpoints == [9, 19, 21])
        await session.detach()
    }

    @Test func aWithdrawnRequestNoLongerHoldsTheCut() async throws {
        let (session, transport) = D.make(replay: "claude/journal-open-approval")
        try await session.start()
        transport.move(to: 40)
        transport.degrade.yield(.journalFull)
        await H.eventually("the cut before the request") { transport.checkpoints == [5] }
        // The CLI takes its request back: that line is handled, and the cut goes on behind it.
        transport.move(to: 41)
        transport.send(#"{"type":"control_cancel_request","request_id":"f1"}"#)
        await H.eventually("the cut after the withdrawal") { transport.checkpoints == [5, 41] }
        await session.detach()
    }

    @Test func aRestoredOpenRequestHoldsTheCutAtItsRecord() async throws {
        // Record 6 of the journal is the request.
        let (session, transport) = D.make(replay: "claude/journal-open-approval")
        try await session.start()
        transport.move(to: 40)
        transport.degrade.yield(.journalFull)
        await H.eventually("the cut before the request") { transport.checkpoints == [5] }
        await session.detach()
        // A session that ended cuts nothing.
        await session.degraded(true)
        #expect(transport.checkpoints == [5])
    }

    // MARK: Gaps of the live stream

    @Test func aLiveGapIsTreatedAsAReplayedOne() async throws {
        let (session, transport) = D.make(replay: "claude/journal-mid-turn")
        try await session.start()
        // The replay's own gaps come first on the stream: the fold has handled those.
        transport.missing.yield(3...5)
        transport.missing.yield(14...19)
        await H.eventually("the gap is noted") { await session.liveGaps == [14...19] }
        // The reader is not past it yet: a piece still joins the message that streams.
        transport.move(to: 14)
        transport.send(piece)
        transport.move(to: 20)
        transport.send(piece)
        transport.send(piece)
        transport.send(R.result)
        let events = await H.events(session, until: H.isTurnEnd)
        // After the gap a piece that names no message belongs to none.
        #expect(events.compactMap { if case .textDelta(_, let text) = $0 { text } else { nil } } == ["h", "i", "x"])
        // A gap is not a loss of history.
        #expect(H.warnings(events).isEmpty)
        #expect(await session.liveGaps.isEmpty)
        await session.detach()
    }

    @Test func onlySoManyLiveGapsAreRemembered() async throws {
        let (session, transport) = try await D.launched()
        for start in 0..<Int64(ClaudeSession.maxLiveGaps + 1) { transport.missing.yield((10 * start + 10)...(10 * start + 11)) }
        await H.eventually("the newest are kept") { await session.liveGaps.last == 650...651 }
        #expect(await session.liveGaps.count == ClaudeSession.maxLiveGaps)
        #expect(await session.liveGaps.first == 20...21)
        await session.detach()
    }
}
