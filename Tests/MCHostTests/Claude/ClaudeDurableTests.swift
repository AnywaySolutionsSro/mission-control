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
        #expect(transport.writes.map(\.id) == [ClaudeSession.derivedId("request", "octopod_1", "")])
        // A message: the id the client gave it.
        _ = try await session.send(H.input("go", id: R.message))
        #expect(transport.writes.last?.id == R.message)
        // An answer: made from the request's id.
        transport.send(R.initLine())
        transport.send(R.request("f1"))
        _ = await H.events(session, until: H.isApproval)
        try await session.answer(f1, with: .deny(message: nil))
        #expect(transport.writes.last?.id == D.answerId("f1", line: R.request("f1")))
        #expect(transport.writes.last?.line["response"]?["request_id"] == "f1")
        // A refusal is an answer too.
        transport.send(R.request("x1", subtype: "hook_callback", more: ""))
        await H.eventually("the refusal") { transport.writes.count == 4 }
        #expect(transport.writes.last?.id == D.answerId("x1", line: R.request("x1", subtype: "hook_callback", more: "")))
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
        let again = R.request("f1", more: #","tool_name":"Bash","input":{"command":"echo twice"}"#)
        let (session, transport) = D.make(replay: replay(turn + [
            (.agentToHost, R.request("f1")), (.hostToAgent, deny), (.agentToHost, again),
        ]))
        try await session.start()
        try await session.answer(f1, with: .deny(message: nil))
        // The broker applied the first answer's id once already: under it, this one would
        // be dropped. The id is made of the request's line too, and that is another line.
        #expect(transport.writes.map(\.id) == [D.answerId("f1", line: again)])
        #expect(D.answerId("f1", line: again) != D.answerId("f1", line: R.request("f1")))
        await session.detach()
    }

    @Test func derivedIdsAreStableAndApart() {
        let id = ClaudeSession.derivedId("answer", "f1", "ab")
        #expect(id == ClaudeSession.derivedId("answer", "f1", "ab"))
        let others = [("answer", "f1", "ac"), ("request", "f1", "ab"), ("answer", "f2", "ab"), ("answer", "", "ab"), ("answer", "f1:ab", "")]
        #expect(!others.map { ClaudeSession.derivedId($0.0, $0.1, $0.2) }.contains(id))
        // A UUID in form: version 5, the RFC's variant.
        let text = Array(id.uuidString)
        #expect(text[14] == "5" && "89AB".contains(text[19]))
        // A line's digest is 32 hex digits of its bytes, whatever they are.
        #expect(ClaudeSession.digest(of: Data()) == "e3b0c44298fc1c149afbf4c8996fb924")
        #expect(ClaudeSession.digest(of: Data([0xFF, 0x00])).count == 32)
        #expect(ClaudeSession.digest(of: Data("a".utf8)) != ClaudeSession.digest(of: Data("b".utf8)))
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
        // The engine asks through the protocol (REV1 I1).
        let erased: any AgentSession = session
        #expect(await erased.mayHaveReached(after: .notRunning))
        // A process of the host's own is gone with a failed write: only a late one may land.
        let own = H.session(HandTransport())
        let gone = await own.mayHaveLanded(.notRunning), late = await own.mayHaveLanded(.timedOut("write"))
        #expect(!gone && late)
    }

    @Test func anAnswerThatMayHaveLandedIsTheOnlyOneThatGoesAgain() async throws {
        let (session, transport) = D.make(replay: "claude/journal-open-approval")
        try await session.start()
        // The link dropped under the write: the broker may have the allow.
        transport.failWrites([.notRunning])
        await #expect(throws: AgentFailure.notRunning) { try await session.answer(f1, with: .allow(scope: .once, switchMode: nil)) }
        // A "no" now could reach a process that already has the "yes".
        await #expect(throws: AgentFailure.refused("answer pending")) { try await session.answer(f1, with: .deny(message: nil)) }
        await #expect(throws: AgentFailure.refused("answer pending")) {
            try await session.answer(f1, with: .allow(scope: .session, switchMode: nil))
        }
        #expect(transport.writes.count == 1 && transport.written.isEmpty)
        #expect(await session.openRequests == [f1])
        // The same answer goes again, under the same id, and closes the request.
        try await session.answer(f1, with: .allow(scope: .once, switchMode: nil))
        #expect(transport.writes.map(\.id) == Array(repeating: D.answerId("f1", line: String(decoding: R.replay("claude/journal-open-approval").records[5].line, as: UTF8.self)), count: 2))
        #expect(transport.writes[0].line == transport.writes[1].line)
        #expect(transport.written.count == 1)
        await #expect(throws: AgentFailure.refused("already answered")) { try await session.answer(f1, with: .deny(message: nil)) }
        await session.detach()
    }

    @Test func anAnswerThatWasRefusedOrWithdrawnLeavesTheChoiceFree() async throws {
        let (session, transport) = D.make(replay: "claude/journal-open-approval")
        try await session.start()
        // Refused: nothing reached the process, so another answer is as good.
        transport.failWrites([.writeFailed(errno: ENOSPC)])
        await #expect(throws: AgentFailure.refused("disk full")) { try await session.answer(f1, with: .allow(scope: .once, switchMode: nil)) }
        try await session.answer(f1, with: .deny(message: nil))
        // A pending answer goes with its request when the CLI withdraws it or asks anew.
        transport.send(R.request("f2"))
        _ = await H.events(session) { H.approvals([$0]).first?.id.raw == "f2" }
        let f2 = AgentRequestID(raw: "f2")
        transport.failWrites([.notRunning])
        await #expect(throws: AgentFailure.notRunning) { try await session.answer(f2, with: .allow(scope: .once, switchMode: nil)) }
        transport.send(#"{"type":"control_cancel_request","request_id":"f2"}"#)
        transport.send(R.request("f2"))
        _ = await H.events(session) { H.approvals([$0]).first?.id.raw == "f2" }
        try await session.answer(f2, with: .deny(message: nil))
        #expect(transport.written.last?["response"]?["response"]?["behavior"] == "deny")
        await session.detach()
    }

    // MARK: Refusals

    @Test func aRefusalThatCouldNotBeWrittenIsToldToTheUser() async throws {
        let (session, transport) = try await D.launched()
        transport.failWrites([.writeFailed(errno: ENOSPC)])
        transport.send(R.request("x1", subtype: "hook_callback", more: ""))
        transport.send(R.request("x2", subtype: "hook_callback", more: ""))
        await H.eventually("the second refusal") { transport.written.count == 2 }
        let events = await D.step(session, transport, to: 9)
        await session.detach()
        // The CLI still waits on the first, and this host has no other "no" for it.
        #expect(H.warnings(events).sorted() == ["unanswerable-request", "unsupported-request", "unsupported-request"])
        #expect(await session.answeredRequests == [AgentRequestID(raw: "x2")])
    }

    @Test func aFloodOfRequestsUnderABrokerWarnsAndLetsGo() async throws {
        let (session, transport) = try await D.launched()
        transport.holdWrites()
        for n in 0...(ClaudeSession.maxQueuedRefusals + 3) { transport.send(R.request("x\(n)", subtype: "hook_callback", more: "")) }
        await H.eventually("the session lets go") { transport.detachCalls == 1 }
        // The process is not this host's to stop for it.
        #expect(transport.stopCalls == 0)
        let events = await H.allEvents(session)
        #expect(H.warnings(events).filter { $0 == "unresponsive" } == ["unresponsive"])
        #expect(!events.contains { D.isExit($0) })
    }

    // MARK: Deadlines

    @Test func aRequestsDeadlineCountsFromWhenItsLineWasWritten() async throws {
        let clock = SetClock(R.hostTime)
        let (session, transport) = try await D.launched(clock: clock)
        // The write takes longer than the request may: the transport was reconnecting.
        transport.holdWrites()
        let asking = Task { await H.failure { try await session.interrupt() } }
        await H.eventually("the write is under way") { transport.heldWriteCount == 1 }
        clock.set(R.hostTime + 100)
        transport.releaseWrites()
        await H.eventually("the request is written") { transport.written.count == 2 }
        // Still open: an answer is taken.
        let id = transport.written.last?["request_id"]?.stringValue ?? ""
        transport.send(R.answer(id))
        #expect(await asking.value == nil)
        // And from then on the time runs: 30 s later the next request is late.
        let late = Task { await H.failure { try await session.interrupt() } }
        await H.eventually("the second request") { transport.written.count == 3 }
        clock.set(R.hostTime + 131)
        #expect(await late.value == .timedOut("interrupt"))
        await session.detach()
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

    @Test func aCrashFromABrokerThatIsGoneIsNotAnExit() async throws {
        // `.gone`: the stream ends with a crash that only means "the journal holds no exit".
        let (session, transport) = D.make(replay: "claude/journal-open-approval")
        try await session.start()
        transport.fail(with: .gone)
        transport.inner.live.output.yield(.exited(ClaudeSession.lostExit))
        transport.inner.live.output.finish()
        let events = await H.allEvents(session)
        #expect(events.last == .notice(.warning("broker-lost")))
        #expect(!events.contains { D.isExit($0) || H.isTurnEnd($0) || $0 == .approvalCancelled(f1) })
        // The host is told why, so it scans and reaps by identity.
        let host: any DurableSession = session
        #expect(await host.brokerFailure() == .gone)
        let open = await host.openRequests, answered = await host.answeredRequests
        // Nothing was withdrawn: the request is still open in the process.
        #expect(open == [f1] && answered.isEmpty)
        #expect(await session.stop() == ClaudeSession.lostExit)
    }

    @Test func anExitTheJournalRecordedStandsAlthoughTheBrokerIsGone() async throws {
        // A crash the journal recorded is a real exit: it is shown, and what was open is withdrawn.
        let crash = AgentExit(status: nil, signal: 9, reason: .crashed, stderrTail: "")
        let (session, transport) = D.make(replay: "claude/journal-open-approval")
        try await session.start()
        transport.fail(with: .gone)
        transport.inner.live.output.yield(.exited(crash))
        transport.inner.live.output.finish()
        let events = await H.allEvents(session)
        #expect(events.suffix(3) == [
            .approvalCancelled(f1), .turnEnded(TurnEnd(outcome: .interrupted, startedByAgent: false)), .exited(crash),
        ])
        #expect(!H.warnings(events).contains("broker-lost"))
        // So is any other exit, and a crash that names nothing when the broker is there.
        let done = AgentExit(status: 0, signal: nil, reason: .endOfStream, stderrTail: "")
        for (exit, failure) in [(done, BrokerFailure.gone), (ClaudeSession.lostExit, nil)] {
            let (other, seen) = try await D.launched()
            seen.fail(with: failure)
            seen.inner.live.output.yield(.exited(exit))
            seen.inner.live.output.finish()
            #expect(await H.allEvents(other).last == .exited(exit))
        }
    }

    @Test func aReplayWithoutAnExitFromABrokerThatIsGoneIsNotAnExitEither() async throws {
        // The journal is all there will ever be, and it holds no exit.
        let open = R.replay("claude/journal-open-approval")
        let (session, transport) = D.make(replay: TransportReplay(records: open.records, gaps: [], exit: nil))
        transport.fail(with: .gone)
        try await session.start()
        let events = await H.allEvents(session)
        // The request is shown, and not withdrawn: the process may still wait on it.
        #expect(H.approvals(events).map(\.id) == [f1])
        #expect(events.last == .notice(.warning("broker-lost")))
        #expect(!events.contains { D.isExit($0) || H.isTurnEnd($0) || $0 == .approvalCancelled(f1) })
        await #expect(throws: AgentFailure.notRunning) { try await session.answer(f1, with: .deny(message: nil)) }
        #expect(await session.brokerFailure() == .gone)
        #expect(transport.stopCalls == 0 && transport.writes.isEmpty)
    }

    @Test func aCrashTheJournalRecordedIsAnExitInAReplayToo() async throws {
        // Recorded, even when it names no status and no signal: the broker wrote it down.
        let open = R.replay("claude/journal-open-approval")
        for exit in [ClaudeSession.lostExit, AgentExit(status: nil, signal: 9, reason: .crashed, stderrTail: "")] {
            let (session, transport) = D.make(replay: TransportReplay(records: open.records, gaps: [], exit: exit))
            transport.fail(with: .gone)
            try await session.start()
            let events = await H.allEvents(session)
            #expect(events.suffix(3) == [
                .approvalCancelled(f1), .turnEnded(TurnEnd(outcome: .interrupted, startedByAgent: false)), .exited(exit),
            ])
            #expect(!H.warnings(events).contains("broker-lost"))
        }
    }

    @Test func aProcessOfTheHostsOwnHasNoBrokerToLose() async throws {
        let session = try await H.started(HandTransport())
        let host: any DurableSession = session
        #expect(await host.brokerFailure() == nil)
        #expect(!(await host.checkpoint()))
        await host.detach()
        #expect(await H.allEvents(session).last == .exited(ScriptedTransport.requestedExit))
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
        // What the process wrote meanwhile is not handled: the session was never restored.
        transport.send(R.initLine())
        transport.send(R.request("f1"))
        // The stream nobody had read is read to its end: the exit is one that was seen.
        #expect(await session.stop() == ScriptedTransport.requestedExit)
        #expect(await starting.value == .notRunning)
        #expect(transport.stopCalls == 1 && transport.writes.isEmpty)
        #expect(await H.allEvents(session) == [.exited(ScriptedTransport.requestedExit)])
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
}
