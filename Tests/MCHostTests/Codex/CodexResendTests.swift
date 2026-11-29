import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// X5: a message that is sent again after a restart is not written again, and a turn an
/// earlier host started under a wider policy is told.
@Suite(.timeLimit(.minutes(2)))
struct CodexResendTests {
    private typealias H = CodexHarness
    private typealias R = CodexRestore
    private typealias D = CodexDurable
    private let allow = ApprovalAnswer.allow(scope: .once, switchMode: nil)
    private static let midTurn = "codex/journal-mid-turn"
    private static let open = "codex/journal-open-approval"

    // MARK: A message that is sent again

    @Test func aMessageTheProcessAlreadyTookIsNotWrittenAgain() async throws {
        // The journal's `turn/start` carries the message's id, and was answered.
        let steered = UUID()
        let replay = R.replay(Self.midTurn, then: [(.hostToAgent, CodexLines.steer(30, steered)), (.agentToHost, ["id": 30, "result": [:]])])
        let (session, transport) = D.make(replay: replay)
        try await session.start()
        #expect(try await session.send(codexInput("go", id: R.message)) == .startedTurn)
        #expect(try await session.send(codexInput("more", id: steered)) == .injected)
        #expect(transport.writes.isEmpty)
        // Another message is written as ever.
        #expect(try await session.send(codexInput("new")) == .injected)
        #expect(transport.writes.count == 1)
        await session.detach()
    }

    @Test func aMessageWhoseStartHasNoAnswerYetWaitsForThatAnswer() async throws {
        // The journal ends at the `turn/start`, record 19.
        let (session, transport) = D.make(replay: TransportReplay(records: R.head(Self.midTurn, 19), gaps: [], exit: nil))
        let events = CodexEvents(session.events)
        try await session.start()
        // Another message that fails meanwhile does not take the turn from the user.
        transport.failWrites([.writeFailed(errno: EDQUOT)])
        await #expect(throws: AgentFailure.refused("journal full")) { _ = try await session.send(codexInput("other")) }
        let sending = Task { try await session.send(codexInput("go", id: R.message)) }
        #expect(await codexEventually { await !session.journalWaiters.isEmpty })
        #expect(transport.writes.count == 1)
        transport.live.feed(["id": 9, "result": ["turn": ["id": "turn-1"]]])
        #expect(try await sending.value == .startedTurn)
        #expect(transport.written.isEmpty)
        transport.live.feed(CodexLines.turnStart("turn-1"))
        transport.live.feed(CodexLines.turnEnd())
        #expect(await events.wait { $0.contains(.turnEnded(TurnEnd(outcome: .completed, startedByAgent: false))) })
        await session.detach()
    }

    @Test func aMessageWhoseSteerFoundNoTurnIsStartedUnderItsOwnId() async throws {
        // The session is idle. An earlier host's steer of this message was answered "no active turn".
        let message = UUID()
        let none: JSONValue = ["id": 30, "error": ["code": -32_600, "message": "no active turn to steer"]]
        let (session, transport) = D.make(replay: R.replay("codex/journal-answered-approval", then: [(.hostToAgent, CodexLines.steer(30, message)), (.agentToHost, none)]))
        try await session.start()
        #expect(try await session.send(codexInput("go", id: message)) == .startedTurn)
        // The message's own id went out with the steer: the start is another line.
        #expect(transport.writes.map(\.line["method"]) == ["turn/start"])
        #expect(transport.writes.map(\.id) == [CodexSession.derivedId("start", message.uuidString.lowercased(), "")])
        await session.detach()
    }

    @Test func aMessageThatWasRefusedOrLostIsToldSo() async throws {
        let message = UUID()
        let idle = "codex/journal-answered-approval"
        // A steer refused for another reason, and a start that was refused: nothing is written again.
        let refusals: [(JSONValue, Int)] = [
            (CodexLines.steer(30, message), -32_000),
            (["id": 30, "method": "turn/start", "params": ["clientUserMessageId": .string(message.uuidString.lowercased())]], -32_600),
        ]
        for (line, code) in refusals {
            let refused: JSONValue = ["id": 30, "error": ["code": .number(Double(code)), "message": "no active turn"]]
            let (session, transport) = D.make(replay: R.replay(idle, then: [(.hostToAgent, line), (.agentToHost, refused)]))
            try await session.start()
            await #expect(throws: AgentFailure.refused("rpc error \(code)")) { _ = try await session.send(codexInput("go", id: message)) }
            #expect(transport.writes.isEmpty)
            await session.detach()
        }
        // A start with no answer: it times out with the earlier host's requests, and a line
        // that was too long to keep may have been its answer.
        let clock = CodexSetClock(R.hostTime)
        let other = R.record(20, .hostToAgent, ["id": 40, "method": "thread/read", "params": [:]])
        let unanswered = TransportReplay(records: R.head(Self.midTurn, 19) + [other], gaps: [], exit: nil)
        let (late, transport) = D.make(replay: unanswered, clock: clock)
        try await late.start()
        let sending = Task { await D.failure { _ = try await late.send(codexInput("go", id: R.message)) } }
        #expect(await codexEventually { await !late.journalWaiters.isEmpty })
        clock.set(R.hostTime.addingTimeInterval(31))
        #expect(await sending.value == .timedOut("turn/start"))
        #expect(transport.writes.isEmpty)
        #expect(await late.journaled.isEmpty)
        #expect(!(await late.awaitingOwnTurn))
        // What became of the message is unknown now. Sent again, the same line goes out
        // under the ids it had: a broker that has the first one drops this one.
        let journaledId = try #require(R.replay(Self.midTurn).records[18].id)
        #expect(try await late.send(codexInput("go", id: R.message)) == .startedTurn)
        #expect(transport.writes.map(\.id) == [journaledId])
        #expect(transport.writes.first?.line["id"] == 9 && transport.writes.first?.line["method"] == "turn/start")
        // Accepted this time: a third send writes nothing.
        #expect(try await late.send(codexInput("go", id: R.message)) == .startedTurn)
        #expect(transport.writes.count == 1)
        await late.detach()
        // A line that was too long to keep may have been the answer: unknown at once.
        let dropped = TransportReplay(records: R.head(Self.midTurn, 19), gaps: [], drops: [JournalDrop(seq: 20, bytes: 9_000_000)], exit: nil)
        let (lost, again) = D.make(replay: dropped)
        try await lost.start()
        #expect(try await lost.send(codexInput("go", id: R.message)) == .startedTurn)
        #expect(again.writes.map(\.id) == [journaledId] && again.writes.first?.line["id"] == 9)
        // So many requests after it that the start is no longer waited for: unknown too.
        let many = (0..<CodexSession.maxJournaledRequests).map { R.record(Int64(20 + $0), .hostToAgent, ["id": .number(Double(100 + $0)), "method": "thread/read"]) }
        let (crowded, third) = D.make(replay: TransportReplay(records: R.head(Self.midTurn, 19) + many, gaps: [], exit: nil))
        try await crowded.start()
        #expect(try await crowded.send(codexInput("go", id: R.message)) == .startedTurn)
        #expect(third.writes.first?.line["id"] == 9)
        await crowded.detach()
        // A message that waits when the session lets go is told that.
        let (gone, _) = D.make(replay: unanswered)
        try await gone.start()
        let waiting = Task { await D.failure { _ = try await gone.send(codexInput("go", id: R.message)) } }
        #expect(await codexEventually { await !gone.journalWaiters.isEmpty })
        await gone.detach()
        #expect(await waiting.value == .notRunning)
        await lost.detach()
    }

    @Test func onlyTheMostRecentMessagesOfAnEarlierHostAreRemembered() {
        var sent = CodexSentMessages()
        let ids = (0...CodexSentMessages.limit).map { _ in UUID() }
        func line(_ request: Int64, _ kind: CodexSentMessage.Kind, _ id: UUID) -> CodexSentMessage {
            CodexSentMessage(requestId: request, kind: kind, writeId: id, policy: nil, outcome: nil)
        }
        for (index, id) in ids.enumerated() { sent.wrote(id, line(Int64(index), .steer(turn: "turn-1"), id)) }
        #expect(sent.count == CodexSentMessages.limit && sent.message(ids[0]) == nil)
        // The last line written for a message stands, and only its answer counts.
        sent.wrote(ids[1], line(900, .start, ids[1]))
        sent.answered(1, .result([:]))
        sent.answered(77, .result([:]))
        #expect(sent.message(ids[1]) == line(900, .start, ids[1]))
        sent.answered(900, .error(code: -32_600, message: "no active turn"))
        #expect(sent.message(ids[1])?.outcome == .refused(code: -32_600, noTurn: true))
        // A reply that is no answer leaves what became of the line unknown.
        sent.answered(2, .failed(.notRunning))
        #expect(sent.message(ids[2])?.outcome == nil)
        #expect(sent.count == CodexSentMessages.limit)
        // A line that reached nothing is forgotten; one that is not known changes nothing.
        sent.forget(2)
        sent.forget(2)
        #expect(sent.message(ids[2]) == nil && sent.count == CodexSentMessages.limit - 1)
        #expect(CodexSession.receipt(of: .queue) == .queued && CodexSession.receipt(of: .steer(turn: "t")) == .injected)
        // A request that carries a message is kept by the client's id; its write id is the
        // client's unless another is given. One without a client id, or no message, is not kept.
        let client = ids[3].uuidString.lowercased()
        let steer = CodexMethod.turnSteer(threadId: "t", expectedTurnId: "turn-1", input: [], clientId: client)
        #expect(CodexSession.sentMessage(steer, requestId: 7, writeId: ids[4])?.message == line(7, .steer(turn: "turn-1"), ids[4]))
        #expect(CodexSession.sentMessage(steer, requestId: 7, writeId: ids[4])?.client == ids[3])
        #expect(CodexSession.sentMessage(.queueAdd(threadId: "t", clientId: "not-a-uuid", input: []), requestId: 7, writeId: ids[4]) == nil)
        #expect(CodexSession.sentMessage(.turnSteer(threadId: "t", expectedTurnId: "u", input: [], clientId: nil), requestId: 7, writeId: ids[4]) == nil)
        #expect(CodexSession.sentMessage(.modelList, requestId: 7, writeId: ids[4]) == nil)
        // A line that is forgotten gives way to the one the message had before it.
        sent.wrote(ids[5], line(950, .start, ids[5]))
        sent.forget(950)
        #expect(sent.message(ids[5])?.requestId == 5 && sent.message(request: 5)?.kind == .steer(turn: "turn-1"))
        #expect(sent.message(request: 950) == nil)
        // A second line under the same ids with another policy: which one was taken is not known.
        let rules = CodexSession.AppliedPolicy(approval: .onRequest, sandbox: .workspaceWrite(network: false), collaboration: .standard)
        sent.wrote(ids[6], CodexSentMessage(requestId: 960, kind: .start, writeId: ids[6], policy: rules, outcome: nil))
        sent.retried(960, policy: rules)
        #expect(sent.message(request: 960)?.policy == rules)
        sent.retried(960, policy: nil)
        sent.retried(961, policy: nil)
        #expect(sent.message(request: 960)?.policy == nil)
    }

    @Test func aRefusedSteerThenAStartThatCouldNotBeWrittenIsDeliveredOnTheNextSend() async throws {
        // The turn the session knows is over for app-server: the steer finds no turn. The
        // start that follows is refused by the broker, so nothing reached the process.
        let (session, transport) = D.make(replay: Self.midTurn)
        try await session.start()
        let message = UUID()
        transport.live.silence()
        transport.live.onWrite { line in
            guard let id = line["id"], let method = line["method"]?.stringValue else { return nil }
            if method == "turn/steer" {
                transport.failWrites([.writeFailed(errno: EDQUOT)])
                transport.live.feed(CodexLines.turnEnd())
                transport.live.feed(["id": id, "error": ["code": -32_600, "message": "no active turn to steer"]])
            } else if method == "turn/start" {
                transport.live.feed(["id": id, "result": ["turn": ["id": "turn-2"]]])
            }
            return nil
        }
        await #expect(throws: AgentFailure.refused("journal full")) { _ = try await session.send(codexInput("go", id: message)) }
        // Sent again: the steer's refusal still stands, so the start goes out, under the id a
        // start always has. The steer had the message's own id: the two never share one.
        #expect(try await session.send(codexInput("go", id: message)) == .startedTurn)
        let startId = CodexSession.derivedId("start", message.uuidString.lowercased(), "")
        #expect(transport.writes.map(\.line["method"]) == ["turn/steer", "turn/start", "turn/start"])
        #expect(transport.writes.map(\.id) == [message, startId, startId])
        #expect(transport.written.count { $0["method"] == "turn/start" } == 1)
        // A third send writes nothing.
        #expect(try await session.send(codexInput("go", id: message)) == .startedTurn)
        #expect(transport.writes.count == 3)
        await session.detach()
    }

    @Test func aSteerAfterARefusedSteerHasAnIdOfItsOwn() async throws {
        // The steer of this message found no turn, in the journal. A turn runs now.
        let message = UUID()
        let none: JSONValue = ["id": 30, "error": ["code": -32_600, "message": "no active turn to steer"]]
        let (session, transport) = D.make(replay: R.replay(Self.midTurn, then: [(.hostToAgent, CodexLines.steer(30, message)), (.agentToHost, none)]))
        try await session.start()
        #expect(try await session.send(codexInput("go", id: message)) == .injected)
        let steer = try #require(transport.writes.first)
        #expect(steer.line["method"] == "turn/steer")
        // Neither the message's own id (the refused steer had it) nor a start's.
        #expect(steer.id != message && steer.id != CodexSession.derivedId("start", message.uuidString.lowercased(), ""))
        await session.detach()
    }

    @Test func anAnswerThatComesAfterItsRequestTimedOutIsStillWhatBecameOfTheMessage() async throws {
        let clock = CodexSetClock(R.hostTime)
        let (session, transport) = try await D.launched(clock: clock)
        transport.live.silence()
        let message = UUID()
        let sending = Task { await D.failure { _ = try await session.send(codexInput("go", id: message)) } }
        #expect(await codexEventually { transport.written.last?["method"] == "turn/start" })
        // The deadline runs from when the line was written: the clock is moved until it has passed.
        #expect(await codexEventually {
            clock.set(clock.read().addingTimeInterval(31))
            return await session.correlator.isEmpty
        })
        #expect(await sending.value == .timedOut("turn/start"))
        // The answer arrives after all: the message was taken.
        let id = try #require(transport.written.last?["id"])
        transport.live.feed(["id": id, "result": ["turn": ["id": "turn-1"]]])
        #expect(await codexEventually { await session.resent.message(message)?.outcome == .accepted })
        let written = transport.writes.count
        #expect(try await session.send(codexInput("go", id: message)) == .startedTurn)
        #expect(transport.writes.count == written)
        // And the policy it carried is the one Codex runs with.
        #expect(await session.appliedPolicy == session.currentPolicy)
        await session.detach()
    }

    // MARK: A turn with a wider policy

    @Test func aRunningTurnWithAWiderPolicyThanTheSpecsIsToldOnce() async throws {
        // The journal's turn runs in the workspace-write sandbox. Plan mode would send read-only.
        let (plan, _) = D.make(replay: R.replay(Self.midTurn), mode: .plan)
        try await plan.start()
        await plan.detach()
        #expect(D.warnings(await R.allEvents(plan)).count { $0 == CodexSession.widerTurnWarning } == 1)
        // The same mode as the turn's: nothing to say. Neither for a turn that is over.
        for (fixture, mode) in [(Self.midTurn, PermissionMode.rules), ("codex/journal-answered-approval", .plan)] {
            let (session, _) = D.make(replay: R.replay(fixture), mode: mode)
            try await session.start()
            await session.detach()
            #expect(!D.warnings(await R.allEvents(session)).contains(CodexSession.widerTurnWarning), "\(fixture)")
        }
        // A turn that asks nobody (bypass), restored in a mode that asks.
        let bypass: JSONValue = ["id": 30, "method": "turn/start", "params": ["approvalPolicy": "never", "sandboxPolicy": ["type": "workspaceWrite"]]]
        let (asks, _) = D.make(replay: R.replay("codex/journal-answered-approval", then: [(.hostToAgent, bypass)]))
        try await asks.start()
        await asks.detach()
        #expect(D.warnings(await R.allEvents(asks)).contains(CodexSession.widerTurnWarning))
    }
}
