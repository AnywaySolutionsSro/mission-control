import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// C5: a session whose process runs under a broker. Its writes can be repeated without
/// being doubled, a slow or lost link never stops the process, the session can let go of it,
/// and only an API key or bypass stops a process that was already running.
@Suite(.timeLimit(.minutes(1)))
struct ClaudeDurableTests {
    private typealias H = SessionHarness
    private typealias R = RestoreHarness
    private typealias D = DurableHarness
    private let f1 = AgentRequestID(raw: "f1")
    private let turn: [(JournalRecord.Direction, String)] = [(.hostToAgent, RestoreHarness.userLine()), (.agentToHost, RestoreHarness.initLine())]

    private func replay(_ more: [(JournalRecord.Direction, String)], exit: AgentExit? = nil) -> TransportReplay {
        TransportReplay(records: R.journal(more), gaps: [], exit: exit)
    }

    // MARK: Write ids

    @Test func everyWriteGoesOutUnderAnIdThatARepeatWouldHaveToo() async throws {
        let (session, transport) = try await D.launched()
        #expect(transport.writes.map(\.id) == [ClaudeSession.derivedId("request", "octopod_1", 0)])
        // A message: the id the client gave it.
        _ = try await session.send(H.input("go", id: R.message))
        #expect(transport.writes.last?.id == R.message)
        // An answer: made from the request's id.
        transport.send(R.initLine())
        transport.send(R.request("f1"))
        _ = await H.events(session, until: H.isApproval)
        try await session.answer(f1, with: .deny(message: nil))
        #expect(transport.writes.last?.id == ClaudeSession.derivedId("answer", "f1", 0))
        #expect(transport.writes.last?.line["response"]?["request_id"] == "f1")
        // A refusal is an answer too.
        transport.send(R.request("x1", subtype: "hook_callback", more: ""))
        await H.eventually("the refusal") { transport.writes.count == 4 }
        #expect(transport.writes.last?.id == ClaudeSession.derivedId("answer", "x1", 0))
        // Never a write without an id, and every id is another.
        #expect(transport.plainWrites == 0)
        #expect(Set(transport.writes.map(\.id)).count == 4)
        _ = await session.stop()
    }

    @Test func anAnswerHasTheSameIdAfterARestart() async throws {
        // Two hosts, one after the other, answer the same open request: one write for the broker.
        var ids: [UUID] = []
        for _ in 0..<2 {
            let (session, transport) = D.make(replay: "claude/journal-open-approval")
            try await session.start()
            try await session.answer(f1, with: .allow(scope: .once, switchMode: nil))
            ids += transport.writes.map(\.id)
            await session.detach()
        }
        #expect(ids.count == 2 && ids[0] == ids[1])
    }

    @Test func theAnswerToAnIdTheProcessUsedAgainIsAnotherWrite() async throws {
        let deny = #"{"response":{"request_id":"f1","response":{"behavior":"deny","message":"no"},"subtype":"success"},"type":"control_response"}"#
        let (session, transport) = D.make(replay: replay(turn + [
            (.agentToHost, R.request("f1")), (.hostToAgent, deny), (.agentToHost, R.request("f1")),
        ]))
        try await session.start()
        try await session.answer(f1, with: .deny(message: nil))
        // The broker applied the first id once already: under it, this answer would be dropped.
        #expect(transport.writes.map(\.id) == [ClaudeSession.derivedId("answer", "f1", 1)])
        await session.detach()
    }

    @Test func derivedIdsAreStableAndApart() {
        let id = ClaudeSession.derivedId("answer", "f1", 0)
        #expect(id == ClaudeSession.derivedId("answer", "f1", 0))
        let others = [("answer", "f1", 1), ("request", "f1", 0), ("answer", "f2", 0), ("answer", "", 0), ("answer", "f1:0", 0)]
        #expect(!others.map { ClaudeSession.derivedId($0.0, $0.1, $0.2) }.contains(id))
        // A UUID in form: version 5, the RFC's variant.
        let text = Array(id.uuidString)
        #expect(text[14] == "5" && "89AB".contains(text[19]))
    }

    // MARK: Late and refused writes

    @Test func aWriteThatTimedOutIsRepeatedUnderItsId() async throws {
        let log = SessionLog()
        let (session, transport) = try await D.launched(log: log)
        transport.failWrites([.writeFailed(errno: ETIMEDOUT), .writeFailed(errno: ETIMEDOUT)])
        #expect(try await session.send(H.input("go", id: R.message)) == .startedTurn)
        // Three tries, one id, and the line reached the process once.
        #expect(transport.writes.dropFirst().map(\.id) == [R.message, R.message, R.message])
        #expect(transport.written.count == 2)
        #expect(log.lines.count { $0.hasSuffix("write repeated: user") } == 2)
        _ = await session.stop()
    }

    @Test func aWriteThatKeepsTimingOutFailsTheCallAndNeverStopsTheProcess() async throws {
        let (session, transport) = try await D.launched()
        transport.failWrites(Array(repeating: .writeFailed(errno: ETIMEDOUT), count: 3))
        await #expect(throws: AgentFailure.timedOut("write")) { _ = try await session.send(H.input("go", id: R.message)) }
        #expect(transport.writes.count == 4)
        // The session lives: the same message again is the same write, and goes through.
        #expect(transport.stopCalls == 0 && transport.detachCalls == 0)
        #expect(try await session.send(H.input("go", id: R.message)) == .startedTurn)
        #expect(transport.writes.last?.id == R.message)
        // It may have landed the first time, so what the process says of it is shown.
        transport.send(R.initLine())
        transport.send(#"{"type":"user","message":{"role":"user","content":"go"},"uuid":"\#(R.message.uuidString.lowercased())"}"#)
        transport.send(R.result)
        let events = await H.events(session, until: H.isTurnEnd)
        #expect(events.contains(.item(TimelineItem(id: R.message.uuidString.lowercased(), at: R.hostTime, kind: .userMessage(text: "go")))))
        #expect(!H.warnings(events).contains("unresponsive"))
        _ = await session.stop()
    }

    @Test func theSessionSetsNoShorterDeadlineThanTheTransport() async throws {
        // The session's own write timeout is 20 ms. The broker's transport takes longer: it
        // may be reconnecting, or waiting out a busy broker.
        let (session, transport) = try await D.launched(writeTimeout: .milliseconds(20))
        transport.holdWrites()
        let sending = Task { try await session.send(H.input("go", id: R.message)) }
        await H.eventually("the write is under way") { transport.heldWriteCount == 1 }
        try await Task.sleep(for: .milliseconds(200))
        #expect(transport.stopCalls == 0 && transport.detachCalls == 0)
        transport.releaseWrites()
        #expect(try await sending.value == .startedTurn)
        #expect(transport.written.count == 2)
        _ = await session.stop()
    }

    @Test func aRefusedWriteSaysWhyAndReachedNothing() async throws {
        let (session, transport) = try await D.launched()
        transport.failWrites([.writeFailed(errno: ENOSPC)])
        await #expect(throws: AgentFailure.refused("disk full")) { _ = try await session.send(H.input("go", id: R.message)) }
        #expect(transport.written.count == 1)
        // Not sent: the message is not one of the session's.
        await #expect(throws: AgentFailure.refused("unknown message")) { try await session.cancelInput(R.message) }
        // A refused answer leaves the request open.
        _ = try await session.send(H.input("go", id: R.message))
        transport.send(R.initLine())
        transport.send(R.request("f1"))
        _ = await H.events(session, until: H.isApproval)
        transport.failWrites([.writeFailed(errno: EDQUOT)])
        await #expect(throws: AgentFailure.refused("journal full")) { try await session.answer(f1, with: .deny(message: nil)) }
        #expect(await session.openRequests == [f1])
        try await session.answer(f1, with: .deny(message: nil))
        #expect(transport.stopCalls == 0)
        _ = await session.stop()
    }

    @Test func eachTransportFailureHasItsMeaning() {
        let cases: [(TransportFailure, AgentFailure)] = [
            (.writeFailed(errno: ETIMEDOUT), .timedOut("write")), (.writeFailed(errno: EALREADY), .timedOut("write")),
            (.writeFailed(errno: ENOSPC), .refused("disk full")), (.writeFailed(errno: EDQUOT), .refused("journal full")),
            (.writeFailed(errno: EPIPE), .refused("input closed")), (.writeFailed(errno: EAGAIN), .refused("not reading")),
            (.writeFailed(errno: EIO), .refused("write failed")), (.writeFailed(errno: EINVAL), .refused("write failed")),
            (.lineTooLong(bytes: 9), .refused("line too long")), (.notRunning, .notRunning), (.spawnFailed(errno: EBUSY), .notRunning),
        ]
        for (transport, expected) in cases {
            #expect(ClaudeSession.failure(ofWrite: transport) == expected, "\(transport)")
        }
    }

    @Test func aWriteLostWithTheLinkMayStillHaveLanded() async throws {
        let (session, transport) = try await D.launched()
        transport.failWrites([.notRunning])
        await #expect(throws: AgentFailure.notRunning) { _ = try await session.send(H.input("go", id: R.message)) }
        // The broker may have journaled it: the id stays the session's.
        transport.failWrites([.notRunning])
        await #expect(throws: AgentFailure.notRunning) { try await session.cancelInput(R.message) }
        _ = await session.stop()
        let lost = await session.mayHaveLanded(.notRunning), refused = await session.mayHaveLanded(.refused("disk full"))
        #expect(lost && !refused)
        // A process of the host's own is gone with a failed write: only a late one may land.
        let own = H.session(HandTransport())
        let gone = await own.mayHaveLanded(.notRunning), late = await own.mayHaveLanded(.timedOut("write"))
        #expect(!gone && late)
    }

    // MARK: Letting go

    @Test func detachingEndsTheSessionAndNothingElse() async throws {
        let (session, transport) = D.make(replay: "claude/journal-open-approval")
        try await session.start()
        await session.detach()
        await session.detach()
        #expect(transport.detachCalls == 1 && transport.stopCalls == 0)
        // Nothing was interrupted, answered or withdrawn, and nothing exited.
        #expect(transport.writes.isEmpty)
        let events = await H.allEvents(session)
        #expect(H.approvals(events).map(\.id) == [f1])
        #expect(!events.contains { D.isExit($0) || H.isTurnEnd($0) || $0 == .approvalCancelled(f1) })
        #expect(H.warnings(events).isEmpty)
        // The session is over for this host.
        await #expect(throws: AgentFailure.notRunning) { try await session.answer(f1, with: .deny(message: nil)) }
        #expect(await session.stop() == ClaudeSession.lostExit)
        #expect(transport.stopCalls == 0)
        #expect(!(await session.mayCheckpoint))
    }

    @Test func aCallThatWaitsFailsWhenTheSessionLetsGo() async throws {
        let (session, transport) = try await D.launched()
        let asking = Task { await H.failure { try await session.interrupt() } }
        await H.eventually("interrupt") { transport.writes.count == 2 }
        await session.detach()
        #expect(await asking.value == .notRunning)
    }

    @Test func aProcessOfTheHostsOwnCannotBeLetGoOf() async throws {
        let transport = HandTransport()
        let session = try await H.started(transport)
        await session.detach()
        #expect(transport.stopCalls == 1)
        #expect(await H.allEvents(session).last == .exited(ScriptedTransport.requestedExit))
    }

    @Test func aConsumerThatGoesAwayLetsGoOfAProcessUnderABroker() async throws {
        let (session, transport) = try await D.launched()
        let reading = Task {
            for await _ in session.events {}
        }
        reading.cancel()
        await reading.value
        await H.eventually("the session lets go") { transport.detachCalls == 1 }
        #expect(transport.stopCalls == 0)
    }

    // MARK: A stream that ends without an exit

    @Test func aLostBrokerIsNotAnExit() async throws {
        let (session, transport) = D.make(replay: "claude/journal-open-approval")
        try await session.start()
        transport.dropLink(.unreachable)
        let events = await H.allEvents(session)
        // The user is told; nothing says the process ended, and its request is not withdrawn.
        #expect(events.last == .notice(.warning("broker-lost")))
        #expect(!events.contains { D.isExit($0) || H.isTurnEnd($0) || $0 == .approvalCancelled(f1) })
        await #expect(throws: AgentFailure.notRunning) { _ = try await session.send(H.input("go")) }
        #expect(transport.stopCalls == 0)
    }

    @Test func aStreamThatEndsWithNoFailureSaysNothing() async throws {
        let (session, transport) = try await D.launched()
        transport.dropLink(nil)
        let events = await H.allEvents(session)
        #expect(H.warnings(events).isEmpty && !events.contains { D.isExit($0) })
    }

    @Test func aStopThatGetsNoExitProvesNothing() async throws {
        let (session, transport) = D.make(replay: "claude/journal-idle")
        try await session.start()
        transport.ignoreStops()
        // The value says nothing; the events hold no exit, and say the broker was lost.
        #expect(await session.stop() == ClaudeSession.lostExit)
        let events = await H.allEvents(session)
        #expect(!events.contains { D.isExit($0) })
        #expect(events.last == .notice(.warning("broker-lost")))
    }

    @Test func aStopThatGetsItsExitEndsTheSessionAsEver() async throws {
        let (session, transport) = D.make(replay: "claude/journal-open-approval")
        try await session.start()
        #expect(await session.stop() == ScriptedTransport.requestedExit)
        #expect(transport.stopCalls == 1 && transport.detachCalls == 0)
        #expect(await H.allEvents(session).suffix(3) == [
            .approvalCancelled(f1), .turnEnded(TurnEnd(outcome: .interrupted, startedByAgent: false)), .exited(ScriptedTransport.requestedExit),
        ])
        // Letting go afterwards changes nothing.
        await session.detach()
        #expect(transport.detachCalls == 0)
    }

    @Test func aBrokerThatRecordedNoExitGivesTheJournalsCrash() async throws {
        // `.gone`: the stream ends with a crash that means "no exit was recorded".
        let (session, transport) = try await D.launched()
        transport.fail(with: .gone)
        transport.inner.live.output.yield(.exited(ClaudeSession.lostExit))
        transport.inner.live.output.finish()
        #expect(await H.allEvents(session).last == .exited(ClaudeSession.lostExit))
        #expect(await session.stop() == ClaudeSession.lostExit)
    }

    // MARK: A restore that fails

    @Test func aRestoreThatFailsLeavesTheProcessRunning() async {
        let other = "00000000-0000-4000-8000-0000000000e2"
        let old = R.answer("octopod_1", #"{"account":{"subscriptionType":"Claude Ultra","apiProvider":"firstParty"},"claude_code_version":"2.0.9"}"#)
        let cases: [(TransportReplay, AgentFailure)] = [
            (TransportReplay(records: [], gaps: [1...9], exit: nil), .handshakeFailed("journal has no handshake")),
            (replay([(.agentToHost, R.initLine(session: other))]), .handshakeFailed("conversation mismatch")),
            (TransportReplay(records: [R.record(1, .hostToAgent, R.initialize), R.record(2, .agentToHost, old)], gaps: [], exit: nil),
             .versionUnsupported(found: "2.0.9", supported: "2.1.332 or newer")),
        ]
        for (replay, failure) in cases {
            let (session, transport) = D.make(replay: replay)
            await #expect(throws: failure) { try await session.start() }
            // That this host cannot restore it is no reason to end a turn that may be running.
            #expect(transport.stopCalls == 0 && transport.detachCalls == 1, "\(failure)")
            #expect(transport.writes.isEmpty)
            #expect(!(await H.allEvents(session)).contains { D.isExit($0) })
            await #expect(throws: AgentFailure.self) { _ = try await session.send(H.input("go")) }
        }
    }

    @Test func onlyAnApiKeyOrBypassStopsAProcessThatWasRunning() async {
        let bypass = R.initLine().replacingOccurrences(of: #""permissionMode":"default""#, with: #""permissionMode":"bypassPermissions""#)
        let bypassReply = R.initialized.replacingOccurrences(of: #""current_permission_mode":"default""#, with: #""current_permission_mode":"bypassPermissions""#)
        let cases: [(TransportReplay, AgentFailure)] = [
            (replay([(.agentToHost, R.initLine(key: "ANTHROPIC_API_KEY"))]), .apiKeyInUse),
            (replay([(.agentToHost, bypass)]), .refused("bypass not launched")),
            (TransportReplay(records: [R.record(1, .hostToAgent, R.initialize), R.record(2, .agentToHost, bypassReply)], gaps: [], exit: nil),
             .refused("bypass not launched")),
        ]
        for (replay, failure) in cases {
            let (session, transport) = D.make(replay: replay)
            await #expect(throws: failure) { try await session.start() }
            #expect(transport.stopCalls == 1 && transport.detachCalls == 0, "\(failure)")
            // The stream was read to its end: the exit is one that was seen.
            #expect(await H.allEvents(session).last == .exited(ScriptedTransport.requestedExit))
        }
        for failure in [AgentFailure.handshakeFailed("unexpected permission mode"), .timedOut("replay"), .notRunning, .refused("unknown request")] {
            #expect(!ClaudeSession.mustStop(failure))
        }
    }

    @Test func aLaunchThatFailsItsHandshakeIsStopped() async throws {
        // This host launched it, and nobody else will ever drive it.
        let (session, transport) = D.make(replay: nil)
        let starting = Task { await H.failure { try await session.start() } }
        await H.eventually("initialize") { transport.writes.count == 1 }
        transport.send(R.answer("octopod_1", #""hello""#))
        #expect(await starting.value == .handshakeFailed("unreadable reply"))
        #expect(transport.stopCalls == 1 && transport.detachCalls == 0)
        #expect(transport.pins.isEmpty)
    }

    @Test func aBrokerThatWasNeverReachedIsNotShakenHandsWith() async {
        let (session, transport) = D.make(replay: nil)
        transport.fail(with: .unreachable)
        await #expect(throws: AgentFailure.launchFailed("broker")) { try await session.start() }
        // Nothing is known about the process: nothing is written or stopped.
        #expect(transport.writes.isEmpty && transport.stopCalls == 0 && transport.detachCalls == 1)
        #expect(await H.allEvents(session).isEmpty)
    }

    @Test func theBrokersReplayIsWaitedForAsLongAsItsTransportTakes() async throws {
        // The session's request timeout is 20 ms; the transport's own bounds are longer.
        let (session, transport) = D.make(replay: R.replay("claude/journal-idle"), held: true, timeout: .milliseconds(20))
        let starting = Task { try await session.start() }
        await H.eventually("the replay is asked for") { transport.inner.replayCalls == 1 }
        try await Task.sleep(for: .milliseconds(150))
        #expect(transport.stopCalls == 0 && transport.detachCalls == 0)
        transport.inner.release()
        try await starting.value
        #expect(try await session.send(H.input("next")) == .startedTurn)
        await session.detach()
    }

    @Test func aStopWhileTheBrokersReplayIsAwaitedStands() async {
        let (session, transport) = D.make(replay: R.replay("claude/journal-idle"), held: true)
        let starting = Task { await H.failure { try await session.start() } }
        await H.eventually("the replay is asked for") { transport.inner.replayCalls == 1 }
        _ = await session.stop()
        #expect(await starting.value == .notRunning)
        #expect(transport.stopCalls == 1 && transport.writes.isEmpty)
    }

    // MARK: The pin

    @Test func theHandshakeIsPinnedAfterALaunch() async throws {
        let (session, transport) = try await D.launched(at: 2)
        #expect(transport.pins == [2])
        await session.detach()
    }

    @Test func theHandshakeIsPinnedAgainOnEveryRestore() async throws {
        // Whatever the first host did or did not get to: record 2 is the accepted reply.
        for _ in 0..<2 {
            let (session, transport) = D.make(replay: "claude/journal-idle")
            try await session.start()
            #expect(transport.pins == [2])
            await session.detach()
        }
    }

    @Test func aForksHandshakeEndsAtItsFirstInit() async throws {
        let fork = H.spec(conversation: .fork(id: H.sid, at: nil))
        // Live: pinned after the reply, and again when the init names the conversation.
        let (session, transport) = try await D.launched(spec: fork, at: 2)
        _ = try await session.send(H.input("go", id: R.message))
        transport.move(to: 5)
        transport.send(R.initLine())
        await H.eventually("the second pin") { transport.pins == [2, 5] }
        transport.move(to: 9)
        transport.send(R.result)
        transport.send(R.initLine())
        _ = await H.events(session, until: H.isTurnEnd)
        await session.detach()
        #expect(transport.pins == [2, 5])
        // Restored: the journal's first init is record 4.
        let (restored, attached) = D.make(replay: replay(turn + [(.agentToHost, R.result), (.agentToHost, R.initLine())]), spec: fork)
        try await restored.start()
        #expect(attached.pins == [4])
        await restored.detach()
    }

    // MARK: Cutting the journal

    @Test func theJournalIsCutAtTheLastPlaceOfRest() async throws {
        let (session, transport) = D.make(replay: "claude/journal-idle")
        try await session.start()
        // Not while the consumer has not taken what the journal held: a crash would lose it.
        #expect(!(await session.checkpoint()))
        transport.send(R.answer("octopod_9"))
        transport.send(#"{"type":"auth_status","isAuthenticating":true}"#)
        _ = await H.events(session) { $0 == .notice(.authRequired) }
        #expect(await session.checkpoint())
        #expect(transport.checkpoints == [14])
        // Nothing new to cut.
        #expect(!(await session.checkpoint()))
        await session.detach()
        #expect(transport.checkpoints == [14])
    }

    @Test func aRunningTurnIsNotCutUntilItEnds() async throws {
        let (session, transport) = D.make(replay: "claude/journal-mid-turn")
        try await session.start()
        transport.send(#"{"type":"auth_status","isAuthenticating":true}"#)
        _ = await H.events(session) { $0 == .notice(.authRequired) }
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

    @Test func aProcessOfTheHostsOwnHasNoJournalToCut() async throws {
        let transport = HandTransport()
        let session = try await H.started(transport)
        #expect(await session.mayCheckpoint)
        #expect(!(await session.checkpoint()))
        await session.journalFull()
        _ = await session.stop()
        #expect(H.warnings(await H.allEvents(session)).isEmpty)
    }

    @Test func aFullJournalIsCutAtOnce() async throws {
        // At rest, with a place that was not cut yet: there, and nobody needs telling.
        let (idle, resting) = D.make(replay: "claude/journal-idle")
        try await idle.start()
        resting.degrade.yield(.diskFull)
        resting.degrade.yield(nil)
        resting.degrade.yield(.journalFull)
        await H.eventually("the cut") { resting.checkpoints == [14] }
        // In the middle of a turn: where the reader is, and the user is told.
        _ = try await idle.send(H.input("go", id: R.message))
        resting.send(R.initLine())
        resting.move(to: 30)
        resting.degrade.yield(.journalFull)
        await H.eventually("the second cut") { resting.checkpoints == [14, 30] }
        await idle.detach()
        #expect(H.warnings(await H.allEvents(idle)) == ["journal-cut"])
        // A session that ended cuts nothing.
        await idle.journalFull()
        #expect(resting.checkpoints == [14, 30])
    }
}
