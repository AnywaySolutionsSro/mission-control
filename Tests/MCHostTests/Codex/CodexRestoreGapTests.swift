import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// X5: a journal is cut at whole segments, so what is kept can begin inside a turn. After a
/// gap the turn that runs is settled again from the lines that follow.
@Suite(.timeLimit(.minutes(2)))
struct CodexRestoreGapTests {
    private typealias H = CodexHarness
    private typealias R = CodexRestore
    private static let midTurn = "codex/journal-mid-turn"

    // MARK: Turns across a gap

    @Test func theTailOfATurnAfterACheckpointIsShownAsItsTurn() async throws {
        // The handshake is pinned, the journal was cut, and what is kept begins inside turn-7.
        let replay = CodexLines.cut([CodexLines.message("msg-9", "tail", turn: "turn-7"), CodexLines.turnEnd("turn-7")])
        let (session, transport) = R.make(replay: replay)
        try await session.start()
        // The session is idle: the next message starts a turn.
        #expect(try await session.send(codexInput("next")) == .startedTurn)
        #expect(transport.written.first?["method"] == "turn/start" && transport.written.first?["id"] == 103)
        let events = try await R.events(replay: replay)
        #expect(CodexLines.turns(events) == [.turnStarted(id: "turn-7"), .turnEnded(TurnEnd(outcome: .completed, startedByAgent: true))])
        #expect(events.compactMap(\.codexItem).map(\.kind) == [.assistantText(text: "tail")])
    }

    @Test func aJournalCutInsideARunningTurnRestoresThatTurn() async throws {
        let command = CodexLines.note("item/started", ["item": CodexMapping.command("exec-4"), "threadId": .string(H.thread), "turnId": "turn-7"])
        let (session, transport) = R.make(replay: CodexLines.cut([command]))
        CodexLines.answerOnly(transport.live, "turn/steer", with: [:])
        let events = CodexEvents(session.events)
        try await session.start()
        #expect(await session.currentTurnId == "turn-7")
        #expect(try await session.send(codexInput("more")) == .injected)
        #expect(transport.written.first { $0["method"] == "turn/steer" }?["params"]?["expectedTurnId"] == "turn-7")
        // Nobody knows who started that turn or under which policy: it is interrupted, and the user is told.
        #expect(await codexEventually { transport.written.contains { $0["method"] == "turn/interrupt" } })
        #expect(transport.written.first { $0["method"] == "turn/interrupt" }?["params"] == ["threadId": .string(H.thread), "turnId": "turn-7"])
        #expect(await events.wait { $0.contains(.notice(.warning(CodexSession.startedUnderOldMode))) })
    }

    @Test func aRequestAfterAGapBringsItsTurn() async throws {
        let ask: JSONValue = ["id": 4, "method": "item/commandExecution/requestApproval", "params": [
            "threadId": .string(H.thread), "turnId": "turn-7", "itemId": "exec-4", "kind": "command", "command": "ls", "cwd": .string(H.cwd),
            "availableDecisions": ["accept", "decline"],
        ]]
        let (session, transport) = R.make(replay: CodexLines.cut([ask]))
        transport.live.silence()
        try await session.start()
        try await session.answer(AgentRequestID(raw: "4"), with: .allow(scope: .once, switchMode: nil))
        #expect(transport.written.filter { $0["method"] == nil } == [["id": 4, "result": ["decision": "accept"]]])
        #expect(await session.currentTurnId == "turn-7")
    }

    @Test func aTurnThatEndedInAGapIsClosedAndItsRequestWithdrawn() async throws {
        // turn-1 runs with an approval open when the gap begins; after it, turn-2 is running.
        let kept = R.replay("codex/journal-open-approval").records
        let replay = TransportReplay(
            records: kept + [R.record(60, .agentToHost, CodexLines.message("msg-5", "later", turn: "turn-2"))], gaps: [24...59], exit: nil)
        let (session, transport) = R.make(replay: replay)
        CodexLines.answerOnly(transport.live, "turn/steer", with: [:])
        try await session.start()
        await #expect(throws: AgentFailure.refused("unknown request")) { try await session.answer(R.approval, with: .deny(message: nil)) }
        #expect(try await session.send(codexInput("more")) == .injected)
        #expect(transport.written.filter { $0["method"] == "turn/steer" }.map { $0["params"]?["expectedTurnId"] } == ["turn-2"])
        let events = try await R.events(replay: replay)
        let closed = try #require(events.firstIndex(of: .approvalCancelled(R.approval)))
        #expect(events[closed...].prefix(3) == [
            .approvalCancelled(R.approval), .turnEnded(TurnEnd(outcome: .interrupted, startedByAgent: false)), .turnStarted(id: "turn-2"),
        ])
        // The command that was running when the gap began is closed as failed.
        #expect(events[..<closed].last?.codexToolCall?.status == .failed)
        #expect(events.compactMap(\.codexApproval).count == 1)
    }

    @Test func theEndOfAnotherTurnAfterAGapClosesTheOneThatRanAndBeginsNone() async throws {
        let kept = R.replay(Self.midTurn).records
        let replay = TransportReplay(records: kept + [R.record(60, .agentToHost, CodexLines.turnEnd("turn-4"))], gaps: [26...59], exit: nil)
        let events = try await R.events(replay: replay)
        #expect(CodexLines.turns(events) == [.turnStarted(id: "turn-1"), .turnEnded(TurnEnd(outcome: .interrupted, startedByAgent: false))])
        // With no turn running, the end of a turn nobody saw begin changes nothing.
        let idle = try await R.events(replay: CodexLines.cut([CodexLines.turnEnd("turn-4")]))
        #expect(CodexLines.turns(idle).isEmpty)
    }

    @Test func aTurnThatStartsAfterAGapNeedsNoHelp() async throws {
        let kept = R.replay(Self.midTurn).records
        let replay = TransportReplay(
            records: kept + [R.record(60, .agentToHost, CodexLines.turnStart("turn-2")), R.record(61, .agentToHost, CodexLines.message("m", "x", turn: "turn-2"))],
            gaps: [26...59], exit: nil)
        let events = try await R.events(replay: replay)
        // The mapper ends the turn before a `turn/started` by itself; nothing is closed twice.
        #expect(CodexLines.turns(events).prefix(3) == [
            .turnStarted(id: "turn-1"), .turnEnded(TurnEnd(outcome: .interrupted, startedByAgent: false)), .turnStarted(id: "turn-2"),
        ])
        #expect(CodexLines.turns(events).count == 4)
    }

    @Test func onlyALineOfThisThreadAboutAnItemOrATurnSettlesTheTurn() async throws {
        let other = "00000000-0000-4000-8000-0000000000ff"
        let tail: [JSONValue] = [
            // Another thread's item, a line that names no turn, a turn id that is not one,
            // usage that names a turn, a line that is not JSON-RPC: none settles anything.
            CodexLines.message("sub-1", "sub", turn: "turn-9", thread: other),
            CodexLines.note("item/completed", ["item": ["type": "agentMessage", "id": "m0", "text": "a"], "threadId": .string(H.thread)]),
            CodexLines.note("item/completed", ["item": ["type": "agentMessage", "id": "m1", "text": "b"], "threadId": .string(H.thread), "turnId": "né"]),
            CodexLines.note("thread/tokenUsage/updated", ["threadId": .string(H.thread), "turnId": "turn-9", "tokenUsage": [:]]),
            CodexLines.note("item/completed", ["item": ["type": "agentMessage", "id": "m2", "text": "c"], "turnId": "turn-9"]),
            ["id": 1, "result": [:]],
            // This one does: the turn of the session's own thread.
            CodexLines.message("msg-9", "tail", turn: "turn-7"),
            // The gap is settled: a later line of another turn changes nothing.
            CodexLines.message("msg-10", "late", turn: "turn-8"),
        ]
        let (session, _) = R.make(replay: CodexLines.cut(tail))
        try await session.start()
        #expect(await session.currentTurnId == "turn-7")
    }

    @Test func aGapInsideOneTurnChangesNothingOfIt() async throws {
        // Deltas dropped from the ring: the turn before and after the gap is the same one.
        let kept = R.replay(Self.midTurn).records
        let replay = TransportReplay(
            records: kept + [R.record(40, .agentToHost, CodexLines.message("msg-1", "done", turn: "turn-1"))], gaps: [26...39], exit: nil)
        let events = try await R.events(replay: replay)
        #expect(CodexLines.turns(events).first == .turnStarted(id: "turn-1") && CodexLines.turns(events).count == 2)
        #expect(events.count { $0 == .turnStarted(id: "turn-1") } == 1)
    }
}
